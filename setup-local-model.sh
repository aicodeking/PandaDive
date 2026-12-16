#!/bin/sh
set -eu
cd "$(dirname "$0")"

download=yes
start=no
target=
while [ $# -gt 0 ]; do
    case "$1" in
        --skip-download) download=no ;;
        --start) start=yes ;;
        --target) [ $# -ge 2 ] || { echo "--target needs a directory" >&2; exit 2; }
                  target=$2; shift ;;
        -h|--help) echo "Usage: $0 [--skip-download] [--start] [--target DIR]"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

# The app parses these lines for its progress ring.
progress() { echo "PROGRESS $1 $2"; }

if [ -n "$target" ]; then
    # Self-contained install (used by PandaDive.app): copy the runtime next to its own venv.
    progress 0.02 "Copying model files…"
    mkdir -p "$target"
    rm -f "$target/.installed"
    for f in brain.py owl_lora.py local_vmodel.py owl_lora_metrics.json owl_lora.safetensors; do
        cp "$f" "$target/$f"
    done
    cd "$target"
fi

venv=.venv-local
python="$venv/bin/python"
set -- 'torch>=2.8' 'torchvision>=0.23' 'transformers==4.57.3' 'huggingface-hub==0.36.0' \
    safetensors pillow accelerate numpy
progress 0.05 "Creating Python environment…"
if command -v uv >/dev/null 2>&1; then
    if [ ! -x "$python" ]; then
        uv venv --python 3.12 "$venv"
    fi
    progress 0.15 "Installing PyTorch and Transformers…"
    uv pip install --python "$python" "$@"
else
    if [ ! -x "$python" ]; then
        python3 -m venv "$venv"
    fi
    progress 0.15 "Installing PyTorch and Transformers…"
    "$python" -m pip install "$@"
fi

progress 0.75 "Verifying trained adapter…"
"$python" -B owl_lora.py --verify
if [ "$download" = yes ]; then
    progress 0.80 "Downloading GUI-Owl 1.5 (reuses the Hugging Face cache)…"
    "$python" -B - <<'PY'
from pathlib import Path
from huggingface_hub import snapshot_download
import brain
try:
    path = snapshot_download(repo_id=brain.MODEL, revision=brain.REVISION, local_files_only=True)
    cached = (Path(path) / "model.safetensors").is_file()
except Exception:
    cached = False
if not cached:
    snapshot_download(repo_id=brain.MODEL, revision=brain.REVISION)
PY
fi
progress 1.0 "Installed"
[ -z "$target" ] || touch .installed

if [ "$start" = yes ]; then
    # Never fetch weights implicitly, even with --skip-download --start.
    export HF_HUB_OFFLINE=1
    exec "$python" -B local_vmodel.py
fi

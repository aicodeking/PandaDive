#!/bin/bash
# Builds pandadive-transcribe and tests its JSON-lines protocol.
# Protocol tests need no network or model. Unless SKIP_MODELS=1, a real smoke test then
# downloads parakeet-tdt-0.6b-v3 and openai_whisper-base into a temp dir, transcribes short and
# long (>60 s) speech with both, and deletes them again.
set -euo pipefail
cd "$(dirname "$0")"

echo "== swift build -c release"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/pandadive-transcribe"
[ -x "$BIN" ] || { echo "binary not found at $BIN"; exit 1; }
echo "binary: $BIN ($(stat -f %z "$BIN") bytes)"

WORK="$(mktemp -d /tmp/pd-transcribe-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

if [ "${SKIP_MODELS:-0}" != "1" ]; then
    echo "== generating speech"
    say -o /tmp/pd-stt.aiff "hello from panda dive, this is a dictation test"
    afconvert -f WAVE -d LEF32@16000 -c 1 /tmp/pd-stt.aiff /tmp/pd-stt.wav
    {
        echo "This is the beginning of the long recording."
        for i in 1 2 3 4 5 6 7; do
            echo "Paragraph number $i. The quick brown fox jumps over the lazy dog while the panda climbs a tall bamboo tree. Weather today is sunny with a gentle breeze, and the river flows quietly past the old stone bridge."
        done
        echo "This is the end of the long recording. Goodbye."
    } > "$WORK/long.txt"
    say -o "$WORK/long.aiff" -f "$WORK/long.txt"
    afconvert -f WAVE -d LEF32@16000 -c 1 "$WORK/long.aiff" "$WORK/long.wav"
fi

BIN="$BIN" WORK="$WORK" SKIP_MODELS="${SKIP_MODELS:-0}" python3 - <<'PY'
import json, os, re, subprocess, sys, time

BIN, WORK = os.environ["BIN"], os.environ["WORK"]
SKIP_MODELS = os.environ["SKIP_MODELS"] == "1"
passed, failed = 0, 0

def check(name, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS {name}")
    else:
        failed += 1
        print(f"FAIL {name} {detail}")

class Helper:
    def __init__(self, models):
        self.log = open(os.path.join(WORK, "stderr.log"), "a")
        self.p = subprocess.Popen([BIN, "--models", models], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=self.log, text=True, bufsize=1)
        self.next_id = 100

    def raw(self, line):
        self.p.stdin.write(line + "\n")
        self.p.stdin.flush()
        return json.loads(self.p.stdout.readline())

    def call(self, op, engine, model, **extra):
        """Sends one request; returns (final response, progress values, seconds)."""
        self.next_id += 1
        rid = self.next_id
        req = {"id": rid, "op": op, "engine": engine, "model": model, **extra}
        start = time.time()
        self.p.stdin.write(json.dumps(req) + "\n")
        self.p.stdin.flush()
        progress = []
        while True:
            line = self.p.stdout.readline()
            if not line:
                raise RuntimeError(f"helper exited during {req}")
            msg = json.loads(line)
            assert msg.get("id") == rid, f"unexpected id in {msg} for {req}"
            if "progress" in msg and "ok" not in msg:
                progress.append(msg["progress"])
                continue
            return msg, progress, time.time() - start

    def close(self, timeout=60):
        self.p.stdin.close()
        rest = self.p.stdout.read()
        code = self.p.wait(timeout=timeout)
        self.log.close()
        return code, rest

# ---------- protocol tests (no network, no model) ----------
print("== protocol tests")
empty = os.path.join(WORK, "empty-models")
h = Helper(empty)
r = h.raw("this is not json")
check("bad JSON -> error with id 0", r == {"id": 0, "ok": False, "error": r.get("error")} and r.get("error"), r)
r = h.raw('{"id": 7, "op": "fly", "engine": "parakeet", "model": "parakeet-tdt-0.6b-v3"}')
check("unknown op -> error", r.get("id") == 7 and r.get("ok") is False and "unknown op" in r.get("error", ""), r)
r = h.raw('{"id": 8, "op": "status", "engine": "parakeet", "model": "parakeet-tdt-9b"}')
check("unknown parakeet id -> error", r.get("id") == 8 and r.get("ok") is False, r)
r = h.raw('{"id": 9, "op": "download", "engine": "whisper", "model": "../evil"}')
check("malformed whisper name -> error", r.get("id") == 9 and r.get("ok") is False, r)
r = h.raw('{"id": 10, "op": "status", "engine": "sphinx", "model": "x"}')
check("unknown engine -> error", r.get("id") == 10 and r.get("ok") is False, r)
r = h.raw('{"id": 11, "op": "status", "engine": "parakeet", "model": "parakeet-tdt-0.6b-v3"}')
check("status missing parakeet -> downloaded=false", r == {"id": 11, "ok": True, "downloaded": False, "bytes": None}, r)
r = h.raw('{"id": 12, "op": "status", "engine": "whisper", "model": "openai_whisper-base"}')
check("status missing whisper -> downloaded=false", r == {"id": 12, "ok": True, "downloaded": False, "bytes": None}, r)
r = h.raw('{"id": 13, "op": "transcribe", "engine": "parakeet", "model": "parakeet-tdt-0.6b-v3", "wav": "/nonexistent/x.wav"}')
check("transcribe missing wav -> error", r.get("id") == 13 and r.get("ok") is False, r)
r = h.raw('{"id": 14, "op": "delete", "engine": "whisper", "model": "openai_whisper-tiny"}')
check("delete missing model -> ok", r == {"id": 14, "ok": True}, r)
r = h.raw('[1, 2]')
check("non-object JSON -> error with id 0", r.get("id") == 0 and r.get("ok") is False, r)
code, rest = h.close(timeout=10)
check("EOF on stdin exits 0", code == 0, f"exit={code}")
check("no extra stdout after EOF", rest == "", repr(rest))
check("models dir untouched by protocol tests", not os.path.exists(os.path.join(empty, "parakeet")))

# ---------- real smoke test ----------
if not SKIP_MODELS:
    print("== smoke test (network + models)")
    models = os.path.join(WORK, "models")
    short, short_aiff, long_wav = "/tmp/pd-stt.wav", "/tmp/pd-stt.aiff", os.path.join(WORK, "long.wav")
    PK, WH = ("parakeet", "parakeet-tdt-0.6b-v3"), ("whisper", "openai_whisper-base")
    h = Helper(models)
    sizes, transcripts, timings = {}, [], []

    def words(text):
        return text.lower()

    for engine, model in (PK, WH):
        r, prog, secs = h.call("download", engine, model)
        check(f"{model}: download ok", r == {"id": h.next_id, "ok": True}, r)
        check(f"{model}: progress 0..1 reported", len(prog) >= 2 and prog[0] == 0 and prog[-1] == 1
              and prog == sorted(prog), prog[:5] + ["..."] + prog[-3:])
        timings.append((model, "download+load", secs))
        r, _, _ = h.call("status", engine, model)
        check(f"{model}: status downloaded=true", r.get("downloaded") is True and (r.get("bytes") or 0) > 0, r)
        sizes[model] = r.get("bytes")

        r, prog, secs = h.call("transcribe", engine, model, wav=short)
        text = r.get("text", "")
        transcripts.append((model, "short 16k wav", text))
        timings.append((model, "transcribe short (loaded)", secs))
        check(f"{model}: short transcript has 'panda' and 'dictation'",
              r.get("ok") is True and "panda" in words(text) and "dictation" in words(text), r)
        check(f"{model}: no progress when already downloaded", prog == [], prog)

        r, _, secs = h.call("transcribe", engine, model, wav=short_aiff)
        text = r.get("text", "")
        transcripts.append((model, "short 22.05k int16 aiff (converted)", text))
        check(f"{model}: converted AIFF transcript has 'dictation'", "dictation" in words(text), r)

        r, _, secs = h.call("transcribe", engine, model, wav=long_wav)
        text = r.get("text", "")
        transcripts.append((model, "long ~94 s wav", text))
        timings.append((model, "transcribe long ~94 s", secs))
        lw = words(text)
        check(f"{model}: long transcript covers start and end",
              r.get("ok") is True and "beginning" in lw and "goodbye" in lw and lw.count("bamboo") >= 5,
              f"bamboo={lw.count('bamboo')} text={text[:200]}...")

    # Switching back forces a reload from disk: measures pure load time and the one-model policy.
    for engine, model in (PK, WH):
        r, prog, secs = h.call("transcribe", engine, model, wav=short)
        timings.append((model, "reload + transcribe short", secs))
        check(f"{model}: transcribe after model switch", "dictation" in words(r.get("text", "")), r)

    for engine, model in (PK, WH):
        r, _, _ = h.call("delete", engine, model)
        check(f"{model}: delete ok", r == {"id": h.next_id, "ok": True}, r)
        r, _, _ = h.call("status", engine, model)
        check(f"{model}: status after delete downloaded=false", r.get("downloaded") is False and r.get("bytes") is None, r)
        check(f"{model}: model dir removed", not os.path.exists(os.path.join(models, engine, model)))
    code, _ = h.close()
    check("smoke session exits 0 on EOF", code == 0, f"exit={code}")

    print("\n== transcripts")
    for model, kind, text in transcripts:
        print(f"[{model}] {kind}: {text}")
    print("\n== timings (wall clock seen by the client)")
    for model, kind, secs in timings:
        print(f"{model:24s} {kind:28s} {secs:7.2f}s")
    print("\n== helper load/transcribe log")
    with open(os.path.join(WORK, "stderr.log")) as f:
        for line in f:
            if re.search(r"loaded .* in|transcribed", line):
                print(line.rstrip())
    print("\n== model sizes on disk")
    for model, size in sizes.items():
        print(f"{model}: {size} bytes ({size / 1e6:.1f} MB)")
else:
    print("== smoke test skipped (SKIP_MODELS=1)")

print(f"\nRESULT: {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY

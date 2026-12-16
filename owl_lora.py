"""Research-only GUI-Owl coordinate completion. No desktop actions.

python3 -B owl_lora.py --verify checks the returned pair offline.
With the pinned processor and unmodified model loaded as in experiment(),
call load_candidate(model) once, then candidate(image, instruction, processor, model).
"""
import argparse
import hashlib
import io
import json
import math
from pathlib import Path
import random
import re
import statistics
import time

import brain

ROOT = Path(__file__).resolve().parent
WEIGHTS = ROOT / "owl_lora.safetensors"
METRICS = ROOT / "owl_lora_metrics.json"
DATA = "HongxinLi/ScreenSpot_v2"
PIN = "7386eb340a78e29c44add97a5958915864e7f3af"
SHARDS = [
    "f28b470234079fa0473e9c97bf6471eab548d517883b82b6eca926a25785e00c",
    "e41f2cbc0fc036f5fa51297219b1e183ac5a175e7cdc6b27f9b267bca0fdf4a5",
]
SEED = 91731
RANK = 8
LAYERS = range(16, 24)
BATCH = 12
COUNT = 3840
PREFIX = ('Action: Click the requested element.\n<tool_call>\n'
          '{"name":"computer_use","arguments":{"action":"left_click","coordinate":[')
GROUPS = (
    "Open|Open as|Open all|Open recent|Close|Close all",
    "Save|Save as|Save all|Save copy|Save draft|Discard",
    "Reply|Reply all|Forward|Forward as|Send|Send later",
    "Find|Find next|Find all|Replace|Replace all|Search",
    "New file|New folder|New tab|New window|New page|New item",
    "Zoom in|Zoom out|Fit width|Fit page|Actual size|Reset zoom",
    "Add row|Add column|Remove row|Remove col|Move up|Move down",
    "Copy|Copy link|Copy path|Paste|Paste text|Cut",
    "Sign in|Sign out|Sign up|Log in|Log out|Join",
    "Export|Export PDF|Import|Import CSV|Print|Print setup",
    "View cart|View list|View map|View all|Add to cart|Add to list",
    "Sort A-Z|Sort Z-A|Filter|Filters|Reset|Clear filters",
    "Play|Play next|Play all|Pause|Stop|Replay",
    "Next|Next page|Previous|First page|Last page|Back",
    "Settings|Site settings|Edit profile|Edit page|Profile|Account",
    "Today|Day|Week|Month|Next week|Next month",
    "Left|Right|Center|Top|Bottom|Middle",
    "Enable|Disable|Enable all|Disable all|Select|Select all",
    "Share|Share link|Share file|Download|Upload|Upload file",
    "Delete|Delete all|Restore|Restore all|Archive|Unarchive",
)
TEMPLATES = ("Click the {} button.", "Select {}", "Choose '{}' from the menu",
             "Click on {}", "Locate the control labeled {}", "Press {}")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def render(index, validation=False):
    from PIL import Image, ImageDraw, ImageFont
    rng = random.Random(SEED + index + validation * 1000000)
    groups = GROUPS[-4:] if validation else GROUPS[:-4]
    family = rng.choice(groups).split("|")
    label = rng.choice(family)
    cols, rows = rng.randint(2, 5), rng.randint(3, 7)
    w, h = rng.choice([(768, 448), (640, 448), (736, 512), (800, 416)])
    others = [s for g in GROUPS[:16] for s in g.split("|") if s not in family]
    labels = family + rng.sample(others, cols*rows-6)
    rng.shuffle(labels)
    bg, panel, ink = rng.choice([("#182234", "#344359", "white"),
                                 ("#171717", "#333333", "#eeeeee"),
                                 ("#faf9f6", "#e3e0d7", "#232323"),
                                 ("#e7ecf2", "white", "#172233")])
    accent = rng.choice(["#235993", "#5b3690", "#146756", "#a63833"])
    im = Image.new("RGB", (w, h), bg)
    draw = ImageDraw.Draw(im)
    header = rng.randint(32, 67)
    draw.rectangle((0, 0, w, header-6), fill=panel)
    draw.text((16, header//2), rng.choice(["Workspace", "Dashboard", "Messages",
              "Library", "Documents", "Projects", "Preferences"]),
              font=ImageFont.load_default(size=20), anchor="lm", fill=ink)
    for k in range(3):
        x = w-24-22*k
        draw.ellipse((x, header//2-6, x+8, header//2+2), fill=ink)
    cw, ch = (w-16)//cols, (h-header-8)//rows
    style = rng.choice(["flat", "outline", "mixed", "filled"])
    for i, text in enumerate(labels):
        font = ImageFont.load_default(size=rng.randint(14, min(23, cw//6)))
        tw = int(draw.textlength(text, font))
        if tw > cw-18:
            font = ImageFont.load_default(size=13)
            tw = int(draw.textlength(text, font))
        width = rng.randint(min(tw+14, cw-6), cw-6)
        height = rng.randint(28, min(70, ch-4))
        x = 8+i%cols*cw+rng.randint(2, cw-width-2)
        y = header+i//cols*ch+rng.randint(2, ch-height-2)
        box = (x, y, x+width, y+height)
        fill = rng.choice([panel, accent]) if style == "mixed" else (
            panel if style == "filled" else bg)
        if style != "flat":
            draw.rounded_rectangle(box, rng.choice([0, 4, 8, 14]), fill=fill,
                                   outline=ink if style == "outline" else None)
        draw.text((x+width//2, y+height//2), text, anchor="mm", font=font,
                  fill="white" if fill == accent else ink)
        if text == label:
            if style == "flat":
                box = (x+(width-tw)//2-3, y+height//2-13,
                       x+(width+tw)//2+3, y+height//2+13)
            target = [v / (w if j%2 == 0 else h) for j, v in enumerate(box)]
    return im, rng.choice(TEMPLATES).format(label), target


def source_files():
    # Dataset download helper used only when retraining the adapter.
    import requests
    import hashlib
    import json
    import pyarrow.parquet as pq
    from pathlib import Path
    root = Path("/benchmark")
    root.mkdir()
    url = f"https://huggingface.co/api/datasets/{DATA}/revision/{PIN}"
    response = requests.get(url, timeout=45)
    response.raise_for_status()
    info = response.json()
    names = sorted(s["rfilename"] for s in info["siblings"]
                   if s["rfilename"].endswith(".parquet"))
    assert info["sha"] == PIN and len(names) == 2, names
    manifest = []
    for i, name in enumerate(names):
        path = root / f"{i}.parquet"
        sha = hashlib.sha256()
        with requests.get(f"https://huggingface.co/datasets/{DATA}/resolve/{PIN}/{name}",
                          timeout=120, stream=True) as r:
            r.raise_for_status()
            with path.open("wb") as f:
                for chunk in r.iter_content(1024*1024):
                    sha.update(chunk)
                    f.write(chunk)
        table = pq.ParquetFile(path)
        print(name, table.schema, table.metadata.num_rows, flush=True)
        manifest.append(dict(path=name, sha256=sha.hexdigest(), rows=table.metadata.num_rows))
    (root/"manifest.json").write_text(json.dumps(manifest))


def platform(row):
    desc = " ".join(str(row.get(k, "")) for k in
                    ("platform", "data_source", "source", "img_filename", "file_name", "filename", "category")).lower()
    if "web" in desc:
        return "web"
    if any(k in desc for k in ("desktop", "windows", "macos", "mac_", "linux", "ubuntu")):
        return "desktop"
    return None


def select(groups):
    rng = random.Random(SEED)
    return [(kind, i) for kind in ("desktop", "web")
            for i in rng.sample([i for i, g in enumerate(groups) if g == kind], 64)]


def normalized(box, size, xywh):
    x, y, a, b = map(float, box)
    w, h = size if max(x, y, a, b) > 1 else (1, 1)
    out = [x/w, y/h, (a+x if xywh else a)/w, (b+y if xywh else b)/h]
    check_box(out)
    return out


def check_box(b):
    if len(b) != 4 or not (0 <= b[0] < b[2] <= 1 and 0 <= b[1] < b[3] <= 1):
        raise ValueError(f"invalid normalized box {b}")


def benchmark():
    import pyarrow.parquet as pq
    from PIL import Image
    root = Path("/benchmark")
    files = json.loads((root/"manifest.json").read_text())
    rows = []
    for i in range(len(files)):
        table = pq.ParquetFile(root/f"{i}.parquet")
        for batch in table.iter_batches(batch_size=32):
            rows.extend(batch.to_pylist())
    print("columns", rows[0].keys(), flush=True)
    groups = [platform(row) for row in rows]
    print("platform counts", {g:groups.count(g) for g in set(groups)}, flush=True)
    chosen = select(groups)
    # Corner coordinates always have strictly increasing x and y.
    boxes = [r["bbox"] for r in rows]
    xywh = any(x >= a or y >= b for x, y, a, b in boxes)
    samples = []
    for group, idx in chosen:
        row = rows[idx]
        image = row["image"]
        raw = image["bytes"] if isinstance(image, dict) else image
        im = Image.open(io.BytesIO(raw))
        box = normalized(row["bbox"], im.size, xywh)
        task = row["instruction"]
        samples.append((raw, "Click on "+task, dict(group=group, index=idx, box=box,
                        image=digest(raw), instruction=digest(task.encode()), size=im.size)))
    return samples, dict(dataset=DATA, revision=PIN, files=files, groups=groups,
                         input_format="xywh" if xywh else "xyxy",
                         normalization="pixel coordinates divided by original width/height if >1, stored as xyxy")


def attach(model):
    import torch
    from torch import nn

    class LowRank(nn.Module):
        def __init__(self, linear):
            super().__init__()
            self.base = linear
            self.enabled = True
            self.A = nn.Parameter(torch.empty(RANK, linear.in_features, device=linear.weight.device))
            self.B = nn.Parameter(torch.zeros(linear.out_features, RANK, device=linear.weight.device))
            nn.init.kaiming_uniform_(self.A, a=math.sqrt(5))

        def forward(self, x):
            y = self.base(x)
            if self.enabled:
                delta = (x @ self.A.to(x.dtype).T) @ self.B.to(x.dtype).T
                y = y + delta * 2
            return y

    model.requires_grad_(False)
    params = {}
    modules = []
    for i in LAYERS:
        attn = model.model.language_model.layers[i].self_attn
        for name in ("q_proj", "v_proj"):
            layer = LowRank(getattr(attn, name))
            setattr(attn, name, layer)
            modules.append(layer)
            for key in ("A", "B"):
                params[f"{i}.{name}.{key}"] = getattr(layer, key)
    return params, modules


def restore(params, data):
    import torch
    from safetensors.torch import load
    tensors = load(data)
    if tensors.keys() != params.keys():
        raise ValueError("unexpected delta keys")
    with torch.no_grad():
        for name, param in params.items():
            tensor = tensors[name]
            if tensor.shape != param.shape or tensor.dtype != torch.float32 or not tensor.isfinite().all():
                raise ValueError("invalid delta")
            param.copy_(tensor)


def load_candidate(model):
    data = WEIGHTS.read_bytes()
    verify(data, json.loads(METRICS.read_text()))
    params, _ = attach(model)
    restore(params, data)
    return model.eval()


def inputs(frames, tasks, processor, device):
    prompts = []
    for task in tasks:
        content = [{"type":"text", "text":"Goal: "+task.replace("<|", "< |")+"\nLatest screen:"},
                   {"type":"image"}]
        prompts.append(processor.apply_chat_template(
            [{"role":"system", "content":brain.SYSTEM}, {"role":"user", "content":content}],
            tokenize=False, add_generation_prompt=True) + PREFIX)
    processor.tokenizer.padding_side = "left"
    return processor(text=prompts, images=frames, padding=True, return_tensors="pt").to(device)


def parse(text):
    m = re.match(r"\s*([0-9]{1,3})\s*,\s*([0-9]{1,3})\s*\]", text)
    return [int(v)/1000 for v in m.groups()] if m else None


def candidate(frame, instruction, processor, model):
    import torch
    with torch.inference_mode():
        im = frame.convert("RGB")
        im.thumbnail((1344, 1024))
        batch = inputs([im], [instruction], processor, model.device)
        result = model.generate(**batch, max_new_tokens=10, do_sample=False)
        return parse(processor.decode(result[0, batch.input_ids.shape[1]:], skip_special_tokens=False))


def loss_for(samples, processor, model):
    import torch
    frames, tasks, boxes = zip(*samples)
    batch = inputs(list(frames), tasks, processor, model.device)
    targets = [f"{round((x+a)*500)},{round((y+b)*500)}]" for x,y,a,b in boxes]
    token = processor.tokenizer
    token.padding_side = "right"
    suffix = token(targets, padding=True, add_special_tokens=False, return_tensors="pt").to(model.device)
    for key in ("input_ids", "attention_mask"):
        batch[key] = torch.cat([batch[key], suffix[key]], 1)
    states = model.model(**batch, use_cache=False, return_dict=True).last_hidden_state
    mask = suffix.attention_mask.bool()
    logits = model.lm_head(states[:, -mask.shape[1]-1:-1][mask])
    return torch.nn.functional.cross_entropy(logits.float(), suffix.input_ids[mask])


def report(rows):
    result = {}
    for key in ("base", "adapted"):
        errors, times = [], []
        hits = 0
        for r in rows:
            check_box(r["box"])
            x, y, a, b = r["box"]
            ms = r[key+"_ms"]
            if not math.isfinite(ms) or ms <= 0:
                raise ValueError("invalid timing")
            times.append(ms)
            point = r[key]
            if point is None:
                continue
            u, v = point
            if not (0 <= u < 1 and 0 <= v < 1):
                raise ValueError("point out of bounds")
            hits += int(x <= u <= a and y <= v <= b)
            errors.append(math.hypot(u-(x+a)/2, v-(y+b)/2))
        n = len(rows)
        invalid = n-len(errors)
        result[key] = dict(n=n, hits=hits, hit_rate=round(hits/n, 5), invalid=invalid,
                           invalid_rate=round(invalid/n, 5), median_ms=round(statistics.median(times), 2),
                           mean_valid_error=round(statistics.mean(errors), 6) if errors else None)
    return result


def summary(rows):
    return {k: report([r for r in rows if r["group"] == k or
                       (k == "real" and r["group"] in ("desktop", "web"))])
            for k in ("desktop", "web", "real", "synthetic")}


def experiment():
    import torch
    import transformers
    from PIL import Image
    from safetensors.torch import save
    from transformers import AutoProcessor, Qwen3VLForConditionalGeneration
    start = time.monotonic()
    torch.manual_seed(SEED)
    torch.set_num_threads(4)
    samples, manifest = benchmark()
    processor = AutoProcessor.from_pretrained("/owl")
    model = Qwen3VLForConditionalGeneration.from_pretrained(
        "/owl", dtype=torch.bfloat16, attn_implementation="sdpa").to("cuda").eval()
    params, modules = attach(model)
    optimizer = torch.optim.AdamW(params.values(), lr=0.00006, fused=True)
    losses = []
    for i in range(0, COUNT, BATCH):
        optimizer.zero_grad(set_to_none=True)
        loss = loss_for([render(j) for j in range(i, i+BATCH)], processor, model)
        loss.backward()
        torch.nn.utils.clip_grad_norm_(list(params.values()), 1., error_if_nonfinite=True)
        optimizer.step()
        losses.append(round(loss.item(), 6))
        elapsed = time.monotonic()-start
        if i % (BATCH*40) == 0:
            print("examples", i+BATCH, "loss", losses[-1], "seconds", round(elapsed), flush=True)
        if elapsed > 1180:
            break
    data = save({k:v.detach().cpu().contiguous() for k,v in params.items()})
    with torch.no_grad():
        for p in params.values():
            p.zero_()
    restore(params, data)
    from safetensors.torch import load
    original = load(data)
    if not all(torch.equal(p.cpu(), original[k]) for k,p in params.items()):
        raise ValueError("reload failed")
    print("reloaded", len(data), flush=True)
    rows = []
    for i in range(len(samples)+48):
        if i < len(samples):
            raw, task, row = samples[i]
            frame = Image.open(io.BytesIO(raw)).convert("RGB")
        else:
            j = i-len(samples)
            frame, task, box = render(j, True)
            row = dict(group="synthetic", index=j, box=box)
        for key in (("base", "adapted") if i%2 == 0 else ("adapted", "base")):
            for layer in modules:
                layer.enabled = key == "adapted"
            torch.cuda.synchronize()
            before = time.monotonic()
            row[key] = candidate(frame, task, processor, model)
            torch.cuda.synchronize()
            row[key+"_ms"] = round((time.monotonic()-before)*1000, 3)
        rows.append(row)
        if i % 32 == 0:
            print("evaluated", len(rows), "seconds", round(time.monotonic()-start), flush=True)
    return data, dict(schema="owl-lora-v1", model=brain.MODEL, revision=brain.REVISION,
        seed=SEED, rank=RANK, alpha=16, layers=list(LAYERS), projections=["q_proj","v_proj"],
        train=len(losses)*BATCH, batch=BATCH, losses=losses, optimizer="AdamW 6e-5 clip 1",
        training="render(index) from 0 to train exclusive. Last four families held out as targets.",
        sampling="Concatenated sorted shards, Python Random(seed) sample 64 desktop then 64 web",
        protocol="Greedy 10 tokens after fixed click prefix. First closed coordinate /1000. Inclusive hit. Euclidean normalized center error. Single-image synchronized end-to-end inference, alternating order.",
        projection_widths=[m.B.shape[0] for m in modules[:2]], sha256=digest(data), reload=True, rows=rows, benchmark=manifest, metrics=summary(rows),
        seconds=round(time.monotonic()-start, 2), torch=str(torch.__version__),
        transformers=transformers.__version__, gpu=torch.cuda.get_device_name())


def verify(data, meta):
    from safetensors.numpy import load
    import numpy as np
    if not (len(data) < 100000000 and digest(data) == meta["sha256"] and
            meta["schema"] == "owl-lora-v1" and meta["revision"] == brain.REVISION and
            meta["model"] == brain.MODEL and meta["seed"] == SEED and meta["reload"] is True
            and meta["rank"] == RANK and meta["alpha"] == 16 and meta["layers"] == list(LAYERS)
            and meta["projection_widths"] == [2048, 1024] and meta["projections"] == ["q_proj", "v_proj"]):
        raise ValueError("invalid manifest")
    tensors = load(data)
    shapes = {f"{i}.{p}.{s}": (RANK, 2048) if s == "A" else (dim, RANK)
              for i in LAYERS for p, dim in zip(meta["projections"], meta["projection_widths"], strict=True)
              for s in ("A", "B")}
    if tensors.keys() != shapes.keys() or any(
        v.shape != shapes[k] or v.dtype != np.float32 or not np.isfinite(v).all() or not v.any()
        for k,v in tensors.items()):
        raise ValueError(f"invalid tensor shapes {[(k,v.shape) for k,v in tensors.items()][:4]}")
    m = meta["benchmark"]
    if (m["dataset"] != DATA or m["revision"] != PIN or len(m["files"]) != 2 or
        [f["sha256"] for f in m["files"]] != SHARDS or m["input_format"] != "xyxy" or
        [f["rows"] for f in m["files"]] != [636, 636] or len(m["groups"]) != 1272 or
        meta["train"] != len(meta["losses"])*BATCH or meta["batch"] != BATCH or
        not 0 < meta["train"] <= COUNT or not all(math.isfinite(v) for v in meta["losses"])):
        raise ValueError("invalid training or dataset manifest")
    rows = meta["rows"]
    if [(r["group"], r["index"]) for r in rows] != select(m["groups"])+[
            ("synthetic", i) for i in range(48)] or summary(rows) != meta["metrics"]:
        raise ValueError("split or scores mismatch")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true", required=True)
    parser.parse_args()
    metrics = json.loads(METRICS.read_text())
    verify(WEIGHTS.read_bytes(), metrics)
    print("verified", metrics["sha256"], "trained", metrics["train"])
    for name, pair in metrics["metrics"].items():
        print(name, *(f"{key} {r['hits']}/{r['n']} invalid={r['invalid']} median={r['median_ms']}ms"
                      for key, r in pair.items()))

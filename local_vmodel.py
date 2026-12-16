"""Loopback PandaDive server. Run setup-local-model.sh --start for GUI-Owl.

To use another local vision model, pass --openai-upstream http://127.0.0.1:8000/v1
and --openai-model MODEL. The upstream must support image_url chat content and
follow the computer_use prompt. --mock only needs Pillow and returns a fixed reply.
"""
import argparse
import base64
import http.client
import json
import os
import re
import signal
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

import brain

HOST = "127.0.0.1"
PORT = 8788


def mock_generate(messages, images):
    return ('Action: Reply offline.\n<tool_call>{"name":"computer_use","arguments":'
            '{"action":"answer","text":"PandaDive mock response."}}</tool_call>')


def local_device():
    # Set before importing torch so unsupported MPS kernels can run on CPU.
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
    import torch

    if torch.backends.mps.is_available():
        return "mps"
    return "cuda" if torch.cuda.is_available() else "cpu"


def local_model_source():
    from huggingface_hub import constants, snapshot_download

    if not constants.HF_HUB_OFFLINE:
        return brain.MODEL

    # With a repo ID, the tokenizer can query Hub metadata even in offline mode.
    remedy = (f"Offline cache for {brain.MODEL} at {brain.REVISION} is missing or incomplete. "
              "Run ./setup-local-model.sh --start online with offline mode disabled.")
    try:
        snapshot = snapshot_download(repo_id=brain.MODEL, revision=brain.REVISION, local_files_only=True)
    except OSError as exc:
        raise ValueError(remedy) from exc
    for name in ("config.json", "tokenizer.json", "preprocessor_config.json", "model.safetensors"):
        path = Path(snapshot) / name
        if not path.is_file() or not path.stat().st_size:
            raise ValueError(remedy)
    return str(snapshot)


class OpenAIBridge:
    def __init__(self, url, model):
        parts = urlsplit(url)
        if (parts.scheme not in ("http", "https") or parts.username is not None
                or parts.hostname not in (HOST, "::1", "localhost")
                or parts.query or parts.fragment or parts.port == 0):
            raise ValueError("Use a loopback HTTP(S) URL without credentials, query or fragment")
        self.connection = http.client.HTTPSConnection if parts.scheme == "https" else http.client.HTTPConnection
        self.host, self.port = parts.hostname, parts.port
        self.path = parts.path.rstrip("/") or "/v1"
        if not self.path.endswith("/chat/completions"):
            self.path += "/chat/completions"
        self.model = model

    def generate(self, messages, images):
        frames = iter(images)
        content = []
        for item in messages[1]["content"]:
            if item["type"] == "image":
                data = base64.b64encode(brain._jpeg(next(frames), (1344, 1024))).decode()
                item = {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + data}}
            content.append(item)
        body = json.dumps({"model": self.model, "temperature": 0, "max_tokens": 160,
                           "messages": [messages[0], {"role": "user", "content": content}]})
        # Never follow redirects or proxy screenshots through an environment HTTP proxy.
        client = self.connection(self.host, self.port, timeout=120)
        try:
            client.request("POST", self.path, body, {"Content-Type": "application/json"})
            response = client.getresponse()
            if response.status != 200:
                raise ValueError("upstream error")
            result = json.loads(response.read(256 * 1024))
            return result["choices"][0]["message"]["content"]
        finally:
            client.close()


class Handler(BaseHTTPRequestHandler):
    timeout = 15

    def log_message(self, *args):
        # Keep request data out of local logs.
        pass

    def reply(self, status, data):
        payload = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def send_error(self, code, message=None, explain=None):
        self.reply(code, {"error": self.responses.get(code, ("HTTP error",))[0]})

    def do_GET(self):
        if self.path != "/healthz":
            return self.send_error(404)
        self.reply(200, {"ok": True, "model": brain.STEP_MODEL, "mode": self.server.mode})

    def do_POST(self):
        if self.path != brain.STEP_PATH:
            return self.send_error(404)
        if self.headers.get("Origin") or self.headers.get("Host", "").split(":")[0] not in (HOST, "localhost"):
            return self.send_error(403)
        if self.headers.get("Transfer-Encoding") or len(self.headers.get_all("Content-Length", [])) != 1:
            return self.send_error(400)
        raw = self.headers["Content-Length"]
        if not re.fullmatch("[0-9]{1,10}", raw):
            return self.send_error(400)
        size = int(raw)
        if size > brain.MAX_BODY:
            return self.send_error(413)
        if self.headers.get_content_type() != "application/json":
            return self.send_error(415)
        try:
            body = self.rfile.read(size)
        except TimeoutError:
            return self.send_error(408)
        if len(body) != size:
            return self.send_error(400)
        if not self.server.available.acquire(blocking=False):
            return self.send_error(503)
        try:
            status, result = brain.serve_step(body, self.server.generate)
        finally:
            self.server.available.release()
        self.reply(status, result)


def make_server(generate, *, port=PORT, mode="local"):
    server = ThreadingHTTPServer((HOST, port), Handler)
    server.generate = generate
    server.mode = mode
    server.available = threading.Lock()
    return server


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=PORT)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--mock", action="store_true")
    modes.add_argument("--openai-upstream")
    parser.add_argument("--openai-model", default=brain.MODEL)
    args = parser.parse_args()
    if not 0 <= args.port <= 65535:
        parser.error("invalid port")
    if args.mock:
        generate, mode = mock_generate, "mock"
    elif args.openai_upstream is not None:
        try:
            generate = OpenAIBridge(args.openai_upstream, args.openai_model).generate
        except ValueError as exc:
            parser.error(str(exc))
        mode = "openai"
    else:
        try:
            source = local_model_source()
        except ValueError as exc:
            parser.error(str(exc))
        mode = local_device()
        generate = brain.Owl(mode, source=source).generate

    signal.signal(signal.SIGTERM, signal.default_int_handler)
    with make_server(generate, port=args.port, mode=mode) as server:
        print(f"PandaDive ({mode}) listening on http://{HOST}:{server.server_port}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()

"""Offline step protocol checks. Only loopback sockets and synthetic pixels."""
import base64
import http.client
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import json
import os
from pathlib import Path
import select
import subprocess
import sys
from tempfile import TemporaryDirectory
import threading
from types import ModuleType
import unittest
from unittest.mock import MagicMock, patch

from PIL import Image

import brain
import local_vmodel as local
import owl_lora

ROOT = Path(__file__).resolve().parent


def frame(size):
    buf = io.BytesIO()
    Image.new("RGB", size, "blue").save(buf, "JPEG")
    return base64.b64encode(buf.getvalue()).decode()


def payload():
    return {"goal": "Describe the window", "image_b64": frame((800, 400)),
            "prior_image_b64": frame((600, 300)), "history": ["Wait"],
            "screen": {"width": 1600, "height": 800}, "active_app": "Preview",
            "window_title": "A document", "step": 2}


class LocalTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        proc = subprocess.Popen([sys.executable, "-B", "local_vmodel.py", "--mock", "--port", "0"],
                                cwd=ROOT, stdout=subprocess.PIPE, text=True,
                                env={**os.environ, "HF_HUB_OFFLINE": "1"})
        cls.addClassCleanup(cls.stop_server, proc)
        if not select.select([proc.stdout], [], [], 10)[0]:
            raise RuntimeError("mock startup timed out")
        cls.port = int(proc.stdout.readline().strip().rsplit(":", 1)[-1])

    @staticmethod
    def stop_server(proc):
        proc.terminate()
        try:
            if proc.wait(timeout=5) != 0:
                raise AssertionError("mock shutdown failed")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            proc.stdout.close()

    def request(self, path, body=None, headers=None, status=200):
        client = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            client.request("GET" if body is None else "POST", path, body,
                           {"Content-Type": "application/json", **(headers or {})})
            response = client.getresponse()
            self.assertEqual(response.status, status)
            self.assertEqual(response.headers.get_content_type(), "application/json")
            result = json.load(response)
            if status >= 400:
                self.assertIn("error", result)
            return result
        finally:
            client.close()

    def test_health_and_mock_step(self):
        self.assertEqual(self.request("/healthz"), {"ok": True, "model": "pandadive-v1", "mode": "mock"})
        body = json.dumps(payload())
        step = self.request("/v1/pandadive/step", body)
        self.assertEqual(step, {"model": "pandadive-v1", "thought": "Reply offline.",
                                "action": {"kind": "answer", "text": "PandaDive mock response."}})
        self.assertEqual(self.request(brain.STEP_PATH, body), step)

    def test_bad_requests(self):
        for body in (b"{", b"\xff", b'{"goal":"a","goal":"b"}', b'[]', b'{}',
                     json.dumps({**payload(), "goal": "  "}),
                     json.dumps({**payload(), "history": "text"}),
                     json.dumps({**payload(), "image_b64": "abcd"}),
                     json.dumps({**payload(), "prior_image_b64": "!"})):
            self.request(brain.STEP_PATH, body, status=400)
        self.request("/missing", status=404)
        self.request(brain.STEP_PATH, "{}", {"Content-Type": "text/plain"}, status=415)
        self.request(brain.STEP_PATH, "{}", {"Origin": "https://example.org"}, status=403)

    def test_reject_large_body_before_reading(self):
        self.request(brain.STEP_PATH, b"", {"Content-Length": str(4 * 1024 * 1024 + 1)}, status=413)
        self.request(brain.STEP_PATH, b"", {"Content-Length": "-1"}, status=400)
        self.assertTrue(self.request("/healthz")["ok"])


class StartupTests(unittest.TestCase):
    required = ("config.json", "tokenizer.json", "preprocessor_config.json", "model.safetensors")

    def setUp(self):
        hub = ModuleType("huggingface_hub")
        hub.constants = ModuleType("huggingface_hub.constants")
        hub.constants.HF_HUB_OFFLINE = True
        hub.errors = ModuleType("huggingface_hub.errors")
        hub.errors.LocalEntryNotFoundError = FileNotFoundError
        hub.snapshot_download = MagicMock()
        self.hub = hub
        self.owl = MagicMock()
        self.server = MagicMock()

    def start(self, *args):
        modules = {m.__name__: m for m in (self.hub, self.hub.constants, self.hub.errors)}
        with patch.dict(sys.modules, modules), patch.object(sys, "argv", ["local_vmodel.py", *args]), \
             patch.object(local, "local_device", return_value="cpu"), patch.object(local.signal, "signal"), \
             patch.object(brain, "Owl", self.owl), patch.object(local, "make_server", self.server), \
             patch.object(sys, "stdout", io.StringIO()):
            local.main()

    def snapshot(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        for name in self.required:
            (Path(directory.name) / name).write_bytes(b"{}")
        self.hub.snapshot_download.return_value = directory.name
        return Path(directory.name)

    def test_cached_startup(self):
        path = self.snapshot()
        self.start()
        self.hub.snapshot_download.assert_called_once_with(
            repo_id=brain.MODEL, revision=brain.REVISION, local_files_only=True)
        self.owl.assert_called_once_with("cpu", source=str(path))
        self.server.assert_called_once_with(self.owl.return_value.generate, port=local.PORT, mode="cpu")

    def test_online_startup(self):
        self.hub.constants.HF_HUB_OFFLINE = False
        self.start()
        self.hub.snapshot_download.assert_not_called()
        self.owl.assert_called_once_with("cpu", source=brain.MODEL)

    def assert_cache_error(self):
        with patch.object(sys, "stderr", io.StringIO()) as stderr, self.assertRaises(SystemExit) as exit_info:
            self.start()
        self.assertEqual(exit_info.exception.code, 2)
        self.assertIn("./setup-local-model.sh --start", stderr.getvalue())
        self.assertIn("online", stderr.getvalue().lower())
        self.owl.assert_not_called()
        self.server.assert_not_called()

    def test_missing_snapshot(self):
        self.hub.snapshot_download.side_effect = self.hub.errors.LocalEntryNotFoundError("cache miss")
        self.assert_cache_error()
        self.hub.snapshot_download.assert_called_once_with(
            repo_id=brain.MODEL, revision=brain.REVISION, local_files_only=True)

    def test_incomplete_snapshot(self):
        path = self.snapshot()
        for name in self.required:
            file = path / name
            file.unlink()
            self.assert_cache_error()
            file.touch()
            self.assert_cache_error()
            file.write_bytes(b"{}")

    def test_loader_errors_propagate(self):
        self.snapshot()
        self.owl.side_effect = ValueError("loader failure")
        with self.assertRaisesRegex(ValueError, "loader failure"):
            self.start()

    def test_other_modes_bypass_cache(self):
        self.start("--mock")
        self.start("--openai-upstream", "http://127.0.0.1:8000/v1")
        self.hub.snapshot_download.assert_not_called()
        self.owl.assert_not_called()


class ServingTests(unittest.TestCase):
    def test_pinned_load_and_greedy_generation(self):
        torch, transformers = MagicMock(), MagicMock()
        model_class = transformers.Qwen3VLForConditionalGeneration
        processor_class = transformers.AutoProcessor
        with patch.dict(sys.modules, torch=torch, transformers=transformers), \
             patch.object(owl_lora, "load_candidate") as attach:
            owl = brain.Owl("cpu")
            processor_class.from_pretrained.assert_called_once_with(brain.MODEL, revision=brain.REVISION)
            model_class.from_pretrained.assert_called_once_with(
                brain.MODEL, revision=brain.REVISION, dtype=torch.float32, attn_implementation="sdpa")
            attach.assert_called_once_with(model_class.from_pretrained.return_value.to.return_value)
            owl.processor.decode.return_value = local.mock_generate([], []) + "<|im_end|>"
            body = json.dumps(payload()).encode()
            status, result = brain.serve_step(body, owl.generate)
            self.assertEqual(status, 200)
            self.assertEqual(result["action"]["kind"], "answer")
            owl.model.generate.assert_called_once_with(max_new_tokens=160, do_sample=False)
            self.assertEqual(owl.processor.apply_chat_template.call_args.args[0][0]["content"],
                             brain.STEP_SYSTEM)

    def test_loopback_openai_bridge(self):
        received = []

        class Upstream(BaseHTTPRequestHandler):
            def do_POST(self):
                received.append((self.path, json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
                reply = {"choices": [{"message": {"content": local.mock_generate([], [])}}]}
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps(reply).encode())

            def log_message(self, *args):
                pass

        with HTTPServer(("127.0.0.1", 0), Upstream) as upstream:
            upstream.timeout = 3
            thread = threading.Thread(target=upstream.handle_request)
            thread.start()
            try:
                bridge = local.OpenAIBridge(f"http://127.0.0.1:{upstream.server_port}/v1", "local-vision")
                status, step = brain.serve_step(json.dumps(payload()).encode(), bridge.generate)
            finally:
                thread.join(5)
        self.assertEqual(status, 200)
        self.assertEqual(step["action"]["kind"], "answer")
        (path, body), = received
        self.assertEqual((path, body["model"]), ("/v1/chat/completions", "local-vision"))
        self.assertEqual(body["messages"][0]["content"], brain.STEP_SYSTEM)
        parts = body["messages"][1]["content"]
        self.assertEqual([p["type"] for p in parts], ["text", "image_url", "text", "image_url"])
        self.assertTrue(parts[-1]["image_url"]["url"].startswith("data:image/jpeg;base64,"))
        for bad in ("http://example.org/v1", "http://localhost@example.org", "file:///test"):
            with self.assertRaises(ValueError):
                local.OpenAIBridge(bad, "local-vision")

    def test_setup_script(self):
        script = ROOT / "setup-local-model.sh"
        self.assertTrue(os.access(script, os.X_OK))
        subprocess.run(["sh", "-n", script], check=True)

#!/usr/bin/env python3
"""Tests for the portable Linux/OrbStack notch CLI shim against a mock bridge."""

import base64
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SHIM = os.path.join(ROOT, "Tools", "notch-cli", "notch-linux.py")


class MockBridgeHandler(BaseHTTPRequestHandler):
    token = "test-token"

    def log_message(self, fmt, *args):
        pass

    def _json(self, code, obj=None):
        body = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(code)
        if obj is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _body(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b""
        return json.loads(raw.decode()) if raw else {}

    def _auth(self):
        return self.headers.get("Authorization") == f"Bearer {self.token}"

    @property
    def state(self):
        return self.server.state

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/v1/hello":
            if self.headers.get("X-Notch-Client") != "cli":
                return self._json(403, {"ok": False, "error": "forbidden"})
            return self._json(200, {"ok": True, "port": self.server.server_port, "token": self.token})
        if path == "/v1/health":
            return self._json(200, {"ok": True, "app": "boringNotch", "version": "test"})
        if not self._auth():
            return self._json(401, {"ok": False, "error": "unauthorized"})
        if path == "/v1/widgets":
            return self._json(200, {"widgets": [{"id": "agent", "title": "AI Agents", "enabled": True}], "states": self.state["widgets"]})
        if path == "/v1/agents/sessions":
            return self._json(200, {"sessions": list(self.state["sessions"].values())})
        if path == "/v1/usage":
            return self._json(200, {"usage": list(self.state["usage"].values())})
        return self._json(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        if not self._auth():
            return self._json(401, {"ok": False, "error": "unauthorized"})
        parsed = urlparse(self.path)
        path = parsed.path
        body = self._body()
        if path == "/v1/notify":
            self.state["notifications"].append(body)
            return self._json(200, {"ok": True, "id": "notif-1"})
        if path == "/v1/agents/sessions":
            sid = body.get("id")
            if not sid:
                return self._json(400, {"ok": False, "error": "missing id"})
            session = self.state["sessions"].get(sid, {"id": sid, "state": "working"})
            session.update(body)
            if "state" in session:
                session["state"] = session["state"].lower()
            self.state["sessions"][sid] = session
            return self._json(200, session)
        if path == "/v1/usage":
            source = body.get("source")
            self.state["usage"][source] = body
            return self._json(200, body)
        if path.startswith("/v1/widgets/") and path.endswith("/state"):
            wid = unquote(path.split("/")[3])
            self.state["widgets"][wid] = body
            return self._json(200, {"ok": True, "id": wid, "state": body})
        if path == "/v1/shelf/add":
            added = 0
            failed = []
            for item in body.get("files", []):
                name = item.get("name")
                if not name:
                    failed.append(str(name))
                    continue
                try:
                    self.state["shelf"][name] = base64.b64decode(item.get("data", ""))
                    added += 1
                except Exception:
                    failed.append(name)
            return self._json(200, {"ok": not failed, "added": added, "failed": failed})
        if path == "/v1/shelf/remove":
            removed = 0
            for name in body.get("names", []):
                if name in self.state["shelf"]:
                    del self.state["shelf"][name]
                    removed += 1
            return self._json(200, {"ok": True, "removed": removed})
        return self._json(404, {"ok": False, "error": "not found"})

    def do_DELETE(self):
        if not self._auth():
            return self._json(401, {"ok": False, "error": "unauthorized"})
        path = urlparse(self.path).path
        parts = [unquote(p) for p in path.split("/") if p]
        if len(parts) == 4 and parts[:3] == ["v1", "agents", "sessions"]:
            self.state["sessions"].pop(parts[3], None)
            return self._json(200, {"ok": True})
        if len(parts) == 3 and parts[:2] == ["v1", "usage"]:
            self.state["usage"].pop(parts[2], None)
            return self._json(200, {"ok": True})
        if len(parts) == 4 and parts[:2] == ["v1", "widgets"] and parts[3] == "state":
            self.state["widgets"].pop(parts[2], None)
            return self._json(200, {"ok": True})
        return self._json(404, {"ok": False, "error": "not found"})


class ShimTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), MockBridgeHandler)
        cls.server.state = {"sessions": {}, "usage": {}, "widgets": {}, "notifications": [], "shelf": {}}
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        self.server.state["sessions"].clear()
        self.server.state["usage"].clear()
        self.server.state["widgets"].clear()
        self.server.state["notifications"].clear()
        self.server.state["shelf"].clear()

    def run_shim(self, *args, extra_env=None):
        env = dict(os.environ)
        env.pop("BORINGNOTCH_BRIDGE_FILE", None)
        env["NOTCH_BRIDGE_HOST"] = "127.0.0.1"
        env["NOTCH_BRIDGE_PORT"] = str(self.server.server_port)
        env["NOTCH_AGENT_HOST"] = "w-m-test"
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [sys.executable, SHIM, *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def test_status_handshake(self):
        result = self.run_shim("status")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("OK (version test)", result.stdout)
        self.assertIn(str(self.server.server_port), result.stdout)
        self.assertIn("AI Agents [enabled]", result.stdout)

    def test_agent_lifecycle(self):
        result = self.run_shim(
            "agent", "start", "ses_a", "--title", "Fix tests", "--project", "/tmp/proj",
            "--agent", "opencode", "--message", "working", "--focus-path", "/tmp/proj",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        session = self.server.state["sessions"]["ses_a"]
        self.assertEqual(session["state"], "working")
        self.assertEqual(session["host"], "w-m-test")
        self.assertEqual(session["title"], "Fix tests")

        self.assertEqual(self.run_shim("agent", "state", "ses_a", "--state", "waiting_permission", "--message", "Allow?").returncode, 0)
        self.assertEqual(self.server.state["sessions"]["ses_a"]["state"], "waiting_permission")

        result = self.run_shim("agent", "list")
        self.assertEqual(result.returncode, 0)
        self.assertIn("waiting_permission", result.stdout)
        self.assertIn("@w-m-test", result.stdout)

        result = self.run_shim("agent", "end", "ses_a", "--state", "error", "--message", "boom")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.server.state["sessions"]["ses_a"]["state"], "error")
        self.assertIn("endedAt", self.server.state["sessions"]["ses_a"])

        self.assertEqual(self.run_shim("agent", "mute", "ses_a").returncode, 0)
        self.assertTrue(self.server.state["sessions"]["ses_a"]["muted"])

        self.assertEqual(self.run_shim("agent", "clear").returncode, 0)
        self.assertNotIn("ses_a", self.server.state["sessions"])

    def test_notify_and_widget_and_usage(self):
        result = self.run_shim(
            "notify", "Build finished", "--title", "CI", "--sound",
            "--duration", "3.5", "--priority", "high", "--action", "url:https://example.com",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        note = self.server.state["notifications"][-1]
        self.assertEqual(note["title"], "CI")
        self.assertEqual(note["body"], "Build finished")
        self.assertTrue(note["sound"])
        self.assertEqual(note["priority"], "high")
        self.assertEqual(note["action"], {"type": "openURL", "value": "https://example.com"})

        self.assertEqual(self.run_shim("widget", "set", "demo", '{"ok":true}', "--ttl", "30").returncode, 0)
        self.assertEqual(self.server.state["widgets"]["demo"], {"payload": {"ok": True}, "ttl": 30.0})
        self.assertEqual(self.run_shim("widget", "clear", "demo").returncode, 0)
        self.assertNotIn("demo", self.server.state["widgets"])

        self.assertEqual(self.run_shim("usage", "set", "go week", "--percent", "42.5", "--label", "↻5d").returncode, 0)
        self.assertEqual(self.server.state["usage"]["go week"]["percent"], 42.5)
        result = self.run_shim("usage", "list")
        self.assertEqual(result.returncode, 0)
        self.assertIn("go week", result.stdout)
        self.assertEqual(self.run_shim("usage", "clear", "go week").returncode, 0)
        self.assertNotIn("go week", self.server.state["usage"])

    def test_shelf_add_remove(self):
        with tempfile.NamedTemporaryFile("w", delete=False) as handle:
            handle.write("hello shelf")
            path = handle.name
        try:
            result = self.run_shim("shelf", "add", path)
            self.assertEqual(result.returncode, 0, result.stderr)
            name = os.path.basename(path)
            self.assertEqual(self.server.state["shelf"][name], b"hello shelf")
            result = self.run_shim("shelf", "remove", name)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(name, self.server.state["shelf"])
        finally:
            os.unlink(path)

    def test_missing_bridge_reports_error(self):
        env = dict(os.environ)
        env.pop("BORINGNOTCH_BRIDGE_FILE", None)
        env["NOTCH_BRIDGE_HOST"] = "127.0.0.1"
        # Pick a port where nothing is listening.
        import socket
        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        free_port = sock.getsockname()[1]
        sock.close()
        env["NOTCH_BRIDGE_PORT"] = str(free_port)
        result = subprocess.run([sys.executable, SHIM, "status"], env=env, capture_output=True, text=True, timeout=15)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not reachable", result.stderr)


if __name__ == "__main__":
    unittest.main()

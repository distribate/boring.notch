#!/usr/bin/env python3
"""Tests for the OpenCode Go usage -> Boring Notch sync script."""

import datetime
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(ROOT, "Tools", "integrations", "usage", "opencode-go-usage-notch.py")


def iso_in(seconds):
    return (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=seconds)).strftime(
        "%Y-%m-%dT%H:%M:%S.000Z"
    )


USAGE_PAYLOAD = {
    "usage": {
        "rolling": {"status": "ok", "percent": 1.6, "resetsAt": iso_in(3 * 3600 + 60)},
        "weekly": {"status": "ok", "percent": 9, "resetsAt": iso_in(5 * 86400 + 2 * 3600)},
        "monthly": {"status": "ok", "percent": 36.4, "resetsAt": iso_in(18 * 86400 + 3 * 3600)},
    }
}


class UsageHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        body = json.dumps(USAGE_PAYLOAD).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class UsageSyncTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), UsageHandler)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.usage_url = f"http://127.0.0.1:{cls.server.server_port}/usage"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tempdir.cleanup)
        self.db_path = os.path.join(self.tempdir.name, "opencode.db")
        self.log_path = os.path.join(self.tempdir.name, "args.jsonl")
        self.notch_path = os.path.join(self.tempdir.name, "notch")
        with open(self.notch_path, "w") as fh:
            fh.write(
                "#!/usr/bin/env python3\n"
                "import json, os, sys\n"
                "with open(os.environ['NOTCH_ARGS_LOG'], 'a') as f:\n"
                "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n"
            )
        os.chmod(self.notch_path, 0o755)
        self._create_db()

    def _create_db(self, rows=()):
        con = sqlite3.connect(self.db_path)
        con.execute(
            "create table credential (id text primary key, integration_id text, label text not null,"
            " value text not null, connector_id text, method_id text, active integer,"
            " time_created integer not null, time_updated integer not null)"
        )
        for idx, (integration_id, value, active) in enumerate(rows):
            con.execute(
                "insert into credential values (?,?,?,?,?,?,?,?,?)",
                (f"cred_{idx}", integration_id, "label", json.dumps(value), None, None, active, 1, 1),
            )
        con.commit()
        con.close()

    def run_sync(self):
        env = dict(os.environ)
        env.update(
            {
                "OPENCODE_DB": self.db_path,
                "OPENCODE_GO_USAGE_URL": self.usage_url,
                "NOTCH_CLI": self.notch_path,
                "NOTCH_ARGS_LOG": self.log_path,
            }
        )
        env.pop("OPENCODE_GO_USAGE_FIXTURE", None)
        return subprocess.run([sys.executable, SCRIPT], env=env, capture_output=True, text=True, timeout=15)

    def calls(self):
        if not os.path.exists(self.log_path):
            return []
        with open(self.log_path) as fh:
            return [json.loads(line) for line in fh if line.strip()]

    def test_opencode_go_key_row_is_pushed(self):
        # setUp created an empty DB; recreate with the OpenCode v2 credential shape.
        os.unlink(self.db_path)
        self._create_db([("opencode-go", {"type": "key", "key": "secret-key"}, 1)])
        result = self.run_sync()
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[0][:6], ["usage", "set", "go 5h", "--percent", "2", "--label"])
        self.assertTrue(calls[0][6].startswith("↻"))
        self.assertEqual(calls[1][:5], ["usage", "set", "go week", "--percent", "9"])
        self.assertEqual(calls[2][:5], ["usage", "set", "go month", "--percent", "36"])
        self.assertIn("pushed:", result.stderr)

    def test_legacy_opencode_access_row(self):
        os.unlink(self.db_path)
        self._create_db([("opencode", {"access": "legacy-token"}, 1)])
        result = self.run_sync()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.calls()), 3)

    def test_inactive_and_missing_credentials_fail(self):
        os.unlink(self.db_path)
        self._create_db([("opencode-go", {"key": "inactive"}, 0)])
        result = self.run_sync()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no OpenCode Go credential", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_notch_failure_is_reported(self):
        os.unlink(self.db_path)
        self._create_db([("opencode-go", {"key": "secret"}, 1)])
        with open(self.notch_path, "w") as fh:
            fh.write("#!/bin/sh\necho 'bridge down' >&2\nexit 1\n")
        result = self.run_sync()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("notch usage set failed", result.stderr)


if __name__ == "__main__":
    unittest.main()

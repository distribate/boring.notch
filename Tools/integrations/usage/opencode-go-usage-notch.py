#!/usr/bin/env python3
"""Push OpenCode Go plan usage (5h / week / month) to the Boring Notch AI Agents widget.

Reads the credential from the local OpenCode SQLite database (supports both the
legacy `opencode` OAuth row and the OpenCode v2 `opencode-go` key row), calls the
usage endpoint, and updates the notch usage footer via `notch usage set`.

The token is never printed or logged.
"""

import datetime
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request

DB_PATH = os.environ.get("OPENCODE_DB", os.path.expanduser("~/.local/share/opencode/opencode.db"))
USAGE_URL = os.environ.get("OPENCODE_GO_USAGE_URL", "https://opencode.ai/zen/go/v1/usage")
FIXTURE = os.environ.get("OPENCODE_GO_USAGE_FIXTURE", "")
_DEFAULT_NOTCH = os.path.expanduser("~/.local/bin/notch")
NOTCH = (
    os.environ.get("NOTCH_CLI")
    or (_DEFAULT_NOTCH if os.path.exists(_DEFAULT_NOTCH) else shutil.which("notch"))
    or _DEFAULT_NOTCH
)


def log(message: str) -> None:
    stamp = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{stamp}] {message}", file=sys.stderr, flush=True)


def read_token() -> str:
    if not os.path.exists(DB_PATH):
        raise RuntimeError(f"OpenCode database not found: {DB_PATH}")
    try:
        con = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True, timeout=2)
    except Exception as exc:
        raise RuntimeError(f"cannot open OpenCode database: {exc}")
    try:
        rows = con.execute(
            "select integration_id, value from credential where active=1 and integration_id in ('opencode-go','opencode')"
        ).fetchall()
        # Prefer the OpenCode Go key row.
        rows.sort(key=lambda r: 0 if r[0] == "opencode-go" else 1)
        for integration_id, raw in rows:
            try:
                value = json.loads(raw)
            except Exception:
                continue
            token = value.get("key") or value.get("access")
            if token:
                return token
    finally:
        con.close()
    raise RuntimeError("no OpenCode Go credential found (open OpenCode and sign in / refresh the token)")


def fetch_usage():
    if FIXTURE:
        with open(FIXTURE, "r", encoding="utf-8") as fh:
            return json.load(fh)
    token = read_token()
    req = urllib.request.Request(
        USAGE_URL,
        headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "User-Agent": "boringnotch-usage-sync/1.0",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            payload = json.load(resp)
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"usage endpoint returned HTTP {exc.code}")
    except Exception as exc:
        raise RuntimeError(f"usage endpoint unavailable: {type(exc).__name__}")
    return payload


def short_reset(iso_value):
    if not iso_value:
        return ""
    try:
        raw = iso_value.replace("Z", "+00:00")
        reset = datetime.datetime.fromisoformat(raw)
        now = datetime.datetime.now(datetime.timezone.utc)
        seconds = int((reset - now).total_seconds())
    except Exception:
        return ""
    if seconds <= 0:
        return "now"
    minutes = seconds // 60
    days, rem = divmod(minutes, 1440)
    hours, mins = divmod(rem, 60)
    if days > 0:
        return f"↻{days}d"
    if hours > 0:
        return f"↻{hours}h"
    return f"↻{mins}m"


def push_usage(entries):
    if not os.path.exists(NOTCH) and not shutil.which(NOTCH):
        raise RuntimeError(f"notch CLI not found at {NOTCH}")
    for source, percent, label in entries:
        cmd = [NOTCH, "usage", "set", source, "--percent", str(percent)]
        if label:
            cmd.extend(["--label", label])
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        if proc.returncode != 0:
            raise RuntimeError(f"notch usage set failed: {proc.stderr.strip() or proc.stdout.strip()}")


def main() -> int:
    try:
        payload = fetch_usage()
        usage = payload.get("usage") or {}
        entries = []
        mapping = (("go 5h", "rolling"), ("go week", "weekly"), ("go month", "monthly"))
        for source, key in mapping:
            item = usage.get(key) or {}
            percent = item.get("percent")
            if percent is None:
                continue
            try:
                value = int(round(float(percent)))
            except Exception:
                continue
            entries.append((source, value, short_reset(item.get("resetsAt"))))
        if not entries:
            raise RuntimeError("usage response contained no percentages")
        push_usage(entries)
        log("pushed: " + ", ".join(f"{src}={pct}% {label}".strip() for src, pct, label in entries))
        return 0
    except Exception as exc:
        log(f"error: {exc}")
        return 1


if __name__ == "__main__":
    sys.exit(main())

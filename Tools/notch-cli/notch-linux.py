#!/usr/bin/env python3
"""notch — portable CLI for the Boring Notch local bridge.

Works on Linux/OrbStack machines (e.g. w-m) that can reach the Mac host.
Defaults to http://host.orb.internal:45821; override with NOTCH_BRIDGE_HOST / NOTCH_BRIDGE_PORT.
"""

import base64
import datetime
import json
import mimetypes
import os
import socket
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid


class CLIError(Exception):
    def __init__(self, message, exit_code=1):
        super().__init__(message)
        self.message = message
        self.exit_code = exit_code


def iso_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def default_host():
    if os.environ.get("NOTCH_BRIDGE_HOST"):
        return os.environ["NOTCH_BRIDGE_HOST"]
    if sys.platform.startswith("linux"):
        return "host.orb.internal"
    return "127.0.0.1"


def parse_args(args, value_opts=(), flag_opts=()):
    value_opts = set(value_opts)
    flag_opts = set(flag_opts)
    positionals = []
    options = {}
    flags = set()
    literal = False
    i = 0
    while i < len(args):
        arg = args[i]
        if literal:
            positionals.append(arg)
            i += 1
            continue
        if arg == "--":
            literal = True
            i += 1
            continue
        if arg.startswith("--"):
            name = arg[2:]
            if name in value_opts:
                if i + 1 >= len(args):
                    raise CLIError(f"Missing value for --{name}")
                options[name] = args[i + 1]
                i += 2
                continue
            if name in flag_opts:
                flags.add(name)
                i += 1
                continue
            raise CLIError(f"Unknown option --{name}")
        positionals.append(arg)
        i += 1
    return positionals, options, flags


class Bridge:
    def __init__(self):
        self.config = None

    def _load_override(self):
        path = os.environ.get("BORINGNOTCH_BRIDGE_FILE")
        if not path:
            return None
        try:
            with open(path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            return {"host": data.get("host", default_host()), "port": int(data["port"]), "token": data["token"]}
        except Exception as exc:
            raise CLIError(f"Invalid bridge file: {exc}")

    def discover(self):
        if self.config is not None:
            return self.config
        override = self._load_override()
        if override:
            self.config = override
            return override
        host = default_host()
        base_port = int(os.environ.get("NOTCH_BRIDGE_PORT", "45821"))
        for port in range(base_port, base_port + 20):
            req = urllib.request.Request(
                f"http://{host}:{port}/v1/hello",
                headers={"X-Notch-Client": "cli"},
                method="GET",
            )
            try:
                with urllib.request.urlopen(req, timeout=0.5) as resp:
                    if resp.status != 200:
                        continue
                    data = json.loads(resp.read().decode("utf-8"))
                    if data.get("token"):
                        self.config = {"host": host, "port": int(data.get("port", port)), "token": data["token"]}
                        return self.config
            except Exception:
                continue
        raise CLIError(
            f"Boring Notch is not reachable at {host}:{base_port}-{base_port + 19}. "
            "Make sure the app is running with the local bridge enabled."
        )

    def request(self, method, path, body=None, auth=True, timeout=20):
        cfg = self.discover()
        data = None
        headers = {"Content-Type": "application/json"}
        if body is not None:
            if isinstance(body, (bytes, bytearray)):
                data = bytes(body)
            elif isinstance(body, str):
                data = body.encode("utf-8")
            else:
                data = json.dumps(body).encode("utf-8")
        if auth:
            headers["Authorization"] = f"Bearer {cfg['token']}"
        url = f"http://{cfg['host']}:{cfg['port']}{path}"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.status, resp.read()
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read()
        except Exception as exc:
            raise CLIError(f"Boring Notch request failed: {exc}")

    def request_json(self, method, path, body=None, auth=True):
        status, data = self.request(method, path, body=body, auth=auth)
        if not (200 <= status < 300):
            message = data.decode("utf-8", "replace")
            try:
                parsed = json.loads(data.decode("utf-8"))
                message = parsed.get("error", message)
            except Exception:
                pass
            raise CLIError(f"Request failed (HTTP {status}): {message}")
        return data


def pretty(data):
    try:
        return json.dumps(json.loads(data.decode("utf-8")), indent=2, ensure_ascii=False)
    except Exception:
        return data.decode("utf-8", "replace")


def enc(value):
    return urllib.parse.quote(value, safe="")


def cmd_status(bridge):
    cfg = bridge.discover()
    status, data = bridge.request("GET", "/v1/health", auth=False)
    if status != 200:
        raise CLIError("Bridge health check failed")
    health = json.loads(data.decode())
    print(f"Boring Notch bridge: OK (version {health.get('version', '?')}) at {cfg['host']}:{cfg['port']}")
    try:
        widgets = json.loads(bridge.request_json("GET", "/v1/widgets").decode())
        items = [f"{w.get('title', w.get('id'))} [{'enabled' if w.get('enabled') else 'disabled'}]" for w in widgets.get("widgets", [])]
        print("Widgets: " + (", ".join(items) if items else "none"))
    except CLIError:
        pass
    try:
        sessions = json.loads(bridge.request_json("GET", "/v1/agents/sessions").decode()).get("sessions", [])
        active_states = {"working", "running", "waiting_permission", "waiting_input", "idle"}
        attention_states = {"waiting_permission", "waiting_input"}
        active = sum(1 for s in sessions if str(s.get("state", "")).lower() in active_states)
        attention = sum(1 for s in sessions if str(s.get("state", "")).lower() in attention_states)
        print(f"Agent sessions: {len(sessions)} total, {active} active, {attention} need attention")
    except CLIError:
        pass


def cmd_notify(bridge, args):
    positionals, options, flags = parse_args(
        args,
        value_opts={"title", "icon", "duration", "priority", "action", "id"},
        flag_opts={"sound"},
    )
    message = " ".join(positionals)
    if not message and "title" not in options:
        raise CLIError("Usage: notch notify <message> [--title T] [--sound]")
    payload = {}
    if "title" in options:
        payload["title"] = options["title"]
    if message:
        payload["body"] = message
    if "icon" in options:
        payload["icon"] = options["icon"]
    if "sound" in flags:
        payload["sound"] = True
    if "duration" in options:
        try:
            payload["duration"] = float(options["duration"])
        except ValueError:
            raise CLIError("Invalid --duration")
    if "priority" in options:
        payload["priority"] = options["priority"]
    if "id" in options:
        payload["id"] = options["id"]
    if "action" in options:
        raw = options["action"]
        if ":" not in raw:
            raise CLIError("Invalid --action. Use url:https://... or path:/some/file")
        kind, value = raw.split(":", 1)
        typ = {"url": "openURL", "openurl": "openURL", "open": "openURL", "path": "openPath", "openpath": "openPath", "file": "openPath"}.get(kind.lower(), kind)
        payload["action"] = {"type": typ, "value": value}
    data = json.loads(bridge.request_json("POST", "/v1/notify", payload).decode())
    print(f"Notification sent ({data.get('id', '')})")


AGENT_VALUE_OPTS = {
    "id", "title", "project", "agent", "model", "state", "message", "host",
    "focus-url", "focus-path", "focus-session", "focus-kind", "muted",
}


def build_agent_payload(sid, options, flags, with_host=True):
    payload = {"id": sid}
    for key in ("title", "project", "agent", "model", "message", "host"):
        if key in options:
            payload[key] = options[key]
    if "state" in options:
        payload["state"] = options["state"].lower()
    focus = {}
    for opt, key in (("focus-kind", "kind"), ("focus-session", "session"), ("focus-url", "url"), ("focus-path", "path")):
        if opt in options:
            focus[key] = options[opt]
    if focus:
        payload["focus"] = focus
    if "muted" in flags:
        payload["muted"] = True
    if "unmuted" in flags:
        payload["muted"] = False
    if with_host and "host" not in payload:
        payload["host"] = os.environ.get("NOTCH_AGENT_HOST") or socket.gethostname()
    return payload


def cmd_agent(bridge, args):
    if not args:
        raise CLIError("Usage: notch agent start|state|end|list|mute|unmute|remove|clear")
    sub, rest = args[0], args[1:]

    if sub in ("start", "state", "end", "update"):
        positionals, options, flags = parse_args(rest, value_opts=AGENT_VALUE_OPTS, flag_opts={"muted", "unmuted"})
        sid = positionals[0] if positionals else options.get("id")
        if not sid:
            raise CLIError(f"Missing session id. Usage: notch agent {sub} <id> ...")
        payload = build_agent_payload(sid, options, flags)
        if sub == "start" and "state" not in payload:
            payload["state"] = "working"
        if sub == "end":
            payload.setdefault("state", "done")
            payload["endedAt"] = iso_now()
        data = json.loads(bridge.request_json("POST", "/v1/agents/sessions", payload).decode())
        print(f"{sid}: {data.get('state', '?')}")
        return

    if sub == "list":
        sessions = json.loads(bridge.request_json("GET", "/v1/agents/sessions").decode()).get("sessions", [])
        if not sessions:
            print("No agent sessions.")
            return
        for s in sessions:
            state = s.get("state", "?")
            sid = s.get("id", "?")
            title = s.get("title") or "Agent session"
            meta = [v for v in (s.get("project"), ("@" + s["host"]) if s.get("host") else None, s.get("agent")) if v]
            line = f"{state:<18} {sid}  {title}"
            if meta:
                line += " [" + " · ".join(meta) + "]"
            if s.get("message"):
                line += " — " + s["message"]
            print(line)
        return

    if sub in ("mute", "unmute"):
        if not rest:
            raise CLIError(f"Usage: notch agent {sub} <id>")
        sid = rest[0]
        bridge.request_json("POST", "/v1/agents/sessions", {"id": sid, "muted": sub == "mute"})
        print(f"{sid}: {'muted' if sub == 'mute' else 'unmuted'}")
        return

    if sub == "remove":
        if not rest:
            raise CLIError("Usage: notch agent remove <id>")
        bridge.request_json("DELETE", f"/v1/agents/sessions/{enc(rest[0])}")
        print(f"Removed {rest[0]}")
        return

    if sub == "clear":
        _, _, flags = parse_args(rest, flag_opts={"all"})
        sessions = json.loads(bridge.request_json("GET", "/v1/agents/sessions").decode()).get("sessions", [])
        completed = {"done", "error", "cancelled", "stale"}
        removed = 0
        for s in sessions:
            if "all" in flags or str(s.get("state", "")).lower() in completed:
                if s.get("id"):
                    bridge.request_json("DELETE", f"/v1/agents/sessions/{enc(s['id'])}")
                    removed += 1
        print(f"Removed {removed} session(s)")
        return

    raise CLIError(f"Unknown agent subcommand '{sub}'")


def cmd_usage(bridge, args):
    if not args:
        raise CLIError("Usage: notch usage set|list|clear")
    sub, rest = args[0], args[1:]
    if sub == "set":
        positionals, options, _ = parse_args(rest, value_opts={"source", "percent", "label", "detail"})
        source = positionals[0] if positionals else options.get("source")
        if not source:
            raise CLIError("Usage: notch usage set <source> --percent N [--label L]")
        payload = {"source": source}
        if "percent" in options:
            try:
                payload["percent"] = float(options["percent"])
            except ValueError:
                raise CLIError("Invalid --percent")
        if "label" in options:
            payload["label"] = options["label"]
        if "detail" in options:
            payload["detail"] = options["detail"]
        bridge.request_json("POST", "/v1/usage", payload)
        print(f"Updated usage for {source}")
    elif sub == "list":
        print(pretty(bridge.request_json("GET", "/v1/usage")))
    elif sub == "clear":
        if not rest:
            raise CLIError("Usage: notch usage clear <source>")
        bridge.request_json("DELETE", f"/v1/usage/{enc(rest[0])}")
        print(f"Cleared usage for {rest[0]}")
    else:
        raise CLIError(f"Unknown usage subcommand '{sub}'")


def cmd_widget(bridge, args):
    if not args:
        raise CLIError("Usage: notch widget list|set|clear")
    sub, rest = args[0], args[1:]
    if sub == "list":
        print(pretty(bridge.request_json("GET", "/v1/widgets")))
    elif sub == "set":
        positionals, options, _ = parse_args(rest, value_opts={"ttl"})
        if len(positionals) < 2:
            raise CLIError("Usage: notch widget set <id> <json> [--ttl SECONDS]")
        wid = positionals[0]
        raw = " ".join(positionals[1:])
        try:
            value = json.loads(raw)
        except Exception:
            raise CLIError("Invalid JSON value")
        if "ttl" in options:
            payload = {"payload": value, "ttl": float(options["ttl"])}
        else:
            payload = value
        bridge.request_json("POST", f"/v1/widgets/{enc(wid)}/state", payload)
        print(f"Updated widget {wid}")
    elif sub == "clear":
        if not rest:
            raise CLIError("Usage: notch widget clear <id>")
        bridge.request_json("DELETE", f"/v1/widgets/{enc(rest[0])}/state")
        print(f"Cleared widget {rest[0]}")
    else:
        raise CLIError(f"Unknown widget subcommand '{sub}'")


def cmd_shelf(bridge, args):
    if not args or args[0] not in ("add", "remove"):
        raise CLIError("Usage: notch shelf add <files...> | notch shelf remove <names...>")
    sub, rest = args[0], args[1:]
    if not rest:
        raise CLIError(f"Usage: notch shelf {sub} ...")
    if sub == "remove":
        data = json.loads(bridge.request_json("POST", "/v1/shelf/remove", {"names": rest}).decode())
        print(f"Removed {data.get('removed', 0)} shelf item(s)")
        return
    uploads = []
    errors = []
    for raw in rest:
        path = os.path.abspath(os.path.expanduser(raw))
        if not os.path.exists(path):
            errors.append(f"{raw}: not found")
            continue
        if os.path.isdir(path):
            errors.append(f"{raw}: folders are not supported")
            continue
        try:
            with open(path, "rb") as fh:
                data = fh.read()
            uploads.append({"name": os.path.basename(path), "data": base64.b64encode(data).decode("ascii")})
        except Exception as exc:
            errors.append(f"{raw}: {exc}")
    if not uploads:
        raise CLIError("Nothing to add: " + "; ".join(errors))
    result = json.loads(bridge.request_json("POST", "/v1/shelf/add", {"files": uploads}).decode())
    print(f"Added {result.get('added', 0)} file(s) to shelf")
    for err in errors:
        print(f"notch: {err}", file=sys.stderr)
    for failure in result.get("failed", []):
        print(f"notch: failed to add {failure}", file=sys.stderr)
    if result.get("added", 0) < len(uploads):
        raise CLIError("Some files could not be added to the shelf", exit_code=2)


USAGE = """notch (portable bridge CLI for Boring Notch)

USAGE
  notch status
  notch notify <message> [--title T] [--sound] [--duration SEC] [--priority normal|high] [--action url:URL|path:PATH]
  notch agent start <id> [--title T] [--project P] [--agent A] [--model M] [--state ST] [--message M] [--host H]
                       [--focus-url URL] [--focus-path PATH]
  notch agent state <id> [--state ST] [--message M] [--title T] [--host H]
  notch agent end <id> [--state done|error|cancelled] [--message M]
  notch agent list | mute <id> | unmute <id> | remove <id> | clear [--all]
  notch usage set <source> --percent N [--label L] | list | clear <source>
  notch widget list | set <id> <json> [--ttl SEC] | clear <id>
  notch shelf add <files...> | remove <names...>

ENV
  NOTCH_BRIDGE_HOST   Host running Boring Notch (default: host.orb.internal on Linux, 127.0.0.1 otherwise)
  NOTCH_BRIDGE_PORT   Starting port to probe (default 45821)
  NOTCH_AGENT_HOST    Host label stored on agent sessions (default: system hostname)
"""


def main():
    args = sys.argv[1:]
    if not args or args[0] in ("help", "-h", "--help"):
        print(USAGE)
        return 0
    command, rest = args[0], args[1:]
    bridge = Bridge()
    try:
        if command == "status":
            cmd_status(bridge)
        elif command == "notify":
            cmd_notify(bridge, rest)
        elif command == "agent":
            cmd_agent(bridge, rest)
        elif command == "usage":
            cmd_usage(bridge, rest)
        elif command == "widget":
            cmd_widget(bridge, rest)
        elif command == "shelf":
            cmd_shelf(bridge, rest)
        else:
            raise CLIError(f"Unknown command '{command}'. Run 'notch help'.")
        return 0
    except CLIError as exc:
        print(f"notch: {exc.message}", file=sys.stderr)
        return exc.exit_code


if __name__ == "__main__":
    sys.exit(main())

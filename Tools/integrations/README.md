# Boring Notch integrations

These scripts feed the **AI Agents** widget over the local `notch` CLI.

## 1. Install the CLI

```bash
cd Tools/notch-cli
./install.sh            # builds release binary and copies it to ~/.local/bin/notch
```

Make sure `~/.local/bin` is in your `PATH`.

## 2. OpenCode plugin

Copy `opencode/notch-bridge.ts` into your OpenCode plugins directory:

```bash
mkdir -p ~/.config/opencode/plugins/notch-bridge
cp Tools/integrations/opencode/notch-bridge.ts ~/.config/opencode/plugins/notch-bridge/index.ts
```

Restart OpenCode. The plugin pushes session events to the notch:

- execution started → `working`
- text response → last message preview (truncated)
- permission asked / replied → `waiting_permission` / `working` (shows a notification banner)
- idle → `done` (notification)
- failed / interrupted → `error` / `cancelled`
- deleted → removes the session

The CLI is looked up at `~/.local/bin/notch`, override with `NOTCH_CLI=/path/to/notch`.

## 3. Agents inside OrbStack VM (w-m / Linux)

The VM has no access to the Mac sandbox container, but OrbStack exposes the Mac loopback
through `host.orb.internal`. Confirmed working: `http://host.orb.internal:45821/v1/health` → 200.

Install the portable Python shim and plugin inside the VM:

```bash
orb -m w-m sh -lc 'mkdir -p ~/.local/bin ~/.config/opencode/plugins/notch-bridge'
base64 < Tools/notch-cli/notch-linux.py | orb -m w-m sh -lc 'base64 -d > ~/.local/bin/notch && chmod +x ~/.local/bin/notch'
base64 < Tools/integrations/opencode/notch-bridge.ts | orb -m w-m sh -lc 'base64 -d > ~/.config/opencode/plugins/notch-bridge/index.ts'
orb -m w-m ~/.local/bin/notch status
```

The shim defaults to `host.orb.internal:45821` on Linux; override with `NOTCH_BRIDGE_HOST` /
`NOTCH_BRIDGE_PORT`. Sessions report a host label (`@w-m` / `@mac`), visible in the widget and
`notch agent list`. The OpenCode plugin is the single source of notifications for OpenCode
sessions on both hosts — Rex is not used for OpenCode sessions, so there are no duplicates.

## 4. Automatic OpenCode Go usage

`usage/install-usage-sync.sh` installs a LaunchAgent (`local.boringnotch.usage-sync`) that runs
every 5 minutes:

- reads the active `opencode-go` (or legacy `opencode`) credential from `~/.local/share/opencode/opencode.db`;
- calls the OpenCode Go usage endpoint;
- pushes `go 5h`, `go week`, `go month` percentages + reset countdowns into the notch usage footer
  via `notch usage set`.

```bash
Tools/integrations/usage/install-usage-sync.sh
# manual run:
~/.local/bin/opencode-go-usage-notch
cat ~/.local/state/boringnotch-usage-sync.log
```

## 5. Generic wrapper (Rex, builds, scripts)

```bash
chmod +x Tools/integrations/notch-agent-run.sh
Tools/integrations/notch-agent-run.sh --agent rex --title "Rex task" -- rex run ...
```

Or simply use `notch run` for build/deploy notifications:

```bash
notch run --title "Build" -- make build
```

## Manual examples

```bash
notch agent start demo --title "Refactor widget" --project ~/project --agent opencode --focus-path ~/project
notch agent state demo --state waiting_permission --message "Allow git push?"
notch agent state demo --state working --message "Running tests"
notch agent end demo --state done --message "All checks passed"
notch usage set opencode --percent 42 --label "Weekly"
notch agent list
```

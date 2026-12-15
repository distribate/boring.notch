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

## 3. Generic wrapper (Rex, builds, scripts)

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

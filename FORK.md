# Boring Notch fork — LocalSend, widgets, AI agents & weather

This fork of [TheBoredTeam/boring.notch](https://github.com/TheBoredTeam/boring.notch) adds:

- **LocalSend as the default Quick Share provider** (replaces AirDrop in the shelf drop zone).
- **Widget system** with a registry, state store, notch slots and a Settings → **Widgets** pane.
- **Local bridge** (`127.0.0.1:45821`) + **`notch` CLI** for notifications, agent sessions, usage, shelf files and generic widget state.
- **AI Agents widget**: compact live activity, Agents tab, notifications, usage footer; works with **OpenCode** on the Mac and inside the OrbStack **`w-m`** VM.
- **Rex integration**: Session titles and **Open** button that switches Rex to the hosting session (local or remote hosts).
- **Automatic OpenCode Go usage sync** (5h / week / month + reset countdowns) via LaunchAgent.
- **Weather widget** (Open-Meteo, no API key) with persisted city search; default **Волжский**.
- **Configurable closed-notch activity**: Auto, Now Playing, Agents, Weather (icon + temperature / feels-like / wind), Face, None.

## Build & install (local macOS)

Requirements: Xcode, macOS 14+.

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project boringNotch.xcodeproj -scheme boringNotch \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$TMPDIR/opencode/boringnotch-dd" \
  ONLY_ACTIVE_ARCH=YES ENABLE_HARDENED_RUNTIME=NO build
```

`ENABLE_HARDENED_RUNTIME=NO` is needed for ad-hoc signed local builds because the bundled
`MediaRemoteAdapter.framework` cannot pass library validation otherwise.

Install the result as `/Applications/boringNotch.app`.

## CLI & bridge

```bash
cd Tools/notch-cli && ./install.sh     # installs ~/.local/bin/notch
notch status
notch notify "Build finished" --title CI --sound
notch agent start demo --title "My task" --project ~/project --agent opencode
notch agent state demo --state waiting_permission --message "Allow git push?"
notch agent end demo --state done
notch usage set opencode --percent 42 --label Weekly
```

The bridge listens only on `127.0.0.1` and requires a bearer token for everything except
`/v1/health` and the loopback `/v1/hello` CLI handshake. Configure it in **Settings → Widgets**.

## Integrations

See [`Tools/integrations/README.md`](Tools/integrations/README.md):

- OpenCode plugin (`Tools/integrations/opencode/notch-bridge.ts`)
- Portable Linux/OrbStack CLI shim (`Tools/notch-cli/notch-linux.py`) for `w-m`
- OpenCode Go usage LaunchAgent (`Tools/integrations/usage/`)
- Generic command wrapper (`Tools/integrations/notch-agent-run.sh`)

## Tests

```bash
Tools/tests/run-tests.sh          # unit tests: CLI shim + usage sync
Tools/tests/run-tests.sh --live   # + live smoke test against running app/bridge
```

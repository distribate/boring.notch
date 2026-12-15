#!/usr/bin/env bash
# Install/update the OpenCode Go usage -> Boring Notch LaunchAgent (every 5 minutes).
set -euo pipefail

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BIN_DIR="${HOME}/.local/bin"
AGENTS_DIR="${HOME}/Library/LaunchAgents"
STATE_DIR="${HOME}/.local/state"
LABEL="local.boringnotch.usage-sync"
PLIST="${AGENTS_DIR}/${LABEL}.plist"
SCRIPT="${BIN_DIR}/opencode-go-usage-notch"

mkdir -p "${BIN_DIR}" "${AGENTS_DIR}" "${STATE_DIR}"
install -m 0755 "${REPO_DIR}/opencode-go-usage-notch.py" "${SCRIPT}"

PYTHON3="/usr/bin/python3"
if [ ! -x "${PYTHON3}" ]; then
  PYTHON3=$(command -v python3)
fi

cat > "${PLIST}" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${PYTHON3}</string>
    <string>${SCRIPT}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${BIN_DIR}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StartInterval</key>
  <integer>300</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>ProcessType</key>
  <string>Background</string>
  <key>StandardOutPath</key>
  <string>${STATE_DIR}/boringnotch-usage-sync.log</string>
  <key>StandardErrorPath</key>
  <string>${STATE_DIR}/boringnotch-usage-sync.log</string>
</dict>
</plist>
PLIST_EOF

UID_NUM=$(id -u)
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
launchctl bootstrap "gui/${UID_NUM}" "${PLIST}"
launchctl kickstart -k "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true

echo "Installed ${SCRIPT}"
echo "Installed ${PLIST}"
echo "Log: ${STATE_DIR}/boringnotch-usage-sync.log"
echo "Run now: ${SCRIPT}"

#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

DEV_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if [ ! -d "$DEV_DIR" ]; then
  echo "Xcode not found at $DEV_DIR; install Xcode or set DEVELOPER_DIR." >&2
  exit 1
fi

DEVELOPER_DIR="$DEV_DIR" swift build -c release

DEST="${1:-$HOME/.local/bin}"
mkdir -p "$DEST"
cp ".build/release/notch" "$DEST/notch"
chmod +x "$DEST/notch"
echo "Installed $DEST/notch"
case ":$PATH:" in
  *":$DEST:"*) ;;
  *) echo "Note: $DEST is not in your PATH. Add: export PATH=\"$DEST:\$PATH\"" ;;
esac

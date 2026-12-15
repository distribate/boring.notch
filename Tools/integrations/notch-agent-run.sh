#!/usr/bin/env bash
# Wrap any long-running command (OpenCode, Rex, builds, deploys) and report its
# lifecycle to the Boring Notch AI Agents widget.
#
# Usage:
#   notch-agent-run.sh [--title "Task title"] [--agent opencode|rex|custom] [--project DIR] -- <command...>
#
# Requires `notch` in ~/.local/bin or NOTCH_CLI set.

set -uo pipefail

NOTCH="${NOTCH_CLI:-$HOME/.local/bin/notch}"
TITLE=""
AGENT="cli"
PROJECT="$(pwd)"
FOCUS_PATH="$PROJECT"

while [ $# -gt 0 ]; do
  case "$1" in
    --title) TITLE="${2:-}"; shift 2 ;;
    --agent) AGENT="${2:-cli}"; shift 2 ;;
    --project) PROJECT="${2:-$PROJECT}"; shift 2 ;;
    --focus-path) FOCUS_PATH="${2:-$FOCUS_PATH}"; shift 2 ;;
    --) shift; break ;;
    *) break ;;
  esac
done

if [ $# -eq 0 ]; then
  echo "Usage: notch-agent-run.sh [--title T] [--agent A] [--project DIR] -- <command...>" >&2
  exit 2
fi

ID="ses_$(date +%s)_$$"
if [ -z "$TITLE" ]; then
  TITLE="$*"
fi

if [ -x "$NOTCH" ] || command -v "$NOTCH" >/dev/null 2>&1; then
  "$NOTCH" agent start "$ID" \
    --title "$TITLE" \
    --project "$PROJECT" \
    --agent "$AGENT" \
    --state working \
    --message "$*" \
    --focus-path "$FOCUS_PATH" >/dev/null 2>&1 || true
fi

START=$(date +%s)
"$@"
STATUS=$?
END=$(date +%s)
ELAPSED=$((END - START))

if [ -x "$NOTCH" ] || command -v "$NOTCH" >/dev/null 2>&1; then
  if [ $STATUS -eq 0 ]; then
    "$NOTCH" agent end "$ID" --state done --message "Finished in ${ELAPSED}s" >/dev/null 2>&1 || true
  else
    "$NOTCH" agent end "$ID" --state error --message "Failed with exit $STATUS after ${ELAPSED}s" >/dev/null 2>&1 || true
  fi
fi

exit $STATUS

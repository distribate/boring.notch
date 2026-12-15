#!/usr/bin/env bash
# Run unit tests for the bridge shim and usage sync.
# Pass --live to also run a smoke test against the currently running Boring Notch app.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "${ROOT}"

python3 -m unittest discover -s Tools/tests -p 'test_*.py' -v

if [ "${1:-}" = "--live" ]; then
  if ! command -v notch >/dev/null 2>&1; then
    echo "notch CLI not found in PATH" >&2
    exit 1
  fi
  notch status >/dev/null
  ID="selftest_$$"
  notch agent start "${ID}" --title "Self test" --project /tmp --agent selftest --host mac --message "live test" >/dev/null
  notch agent state "${ID}" --state waiting_permission --message "check" >/dev/null
  notch agent list | grep -q "${ID}"
  notch agent end "${ID}" --state done --message "ok" >/dev/null
  notch agent remove "${ID}" >/dev/null

  notch widget set selftest "{\"ok\":true}" --ttl 30 >/dev/null
  notch widget list | grep -q '"selftest"'
  notch widget clear selftest >/dev/null

  notch usage set selftest --percent 12 --label test >/dev/null
  notch usage list | grep -q '"selftest"'
  notch usage clear selftest >/dev/null

  TMP_FILE=$(mktemp "${TMPDIR:-/tmp}/notch-selftest.XXXXXX")
  echo "shelf live test" > "${TMP_FILE}"
  NAME=$(basename "${TMP_FILE}")
  notch shelf add "${TMP_FILE}" >/dev/null
  notch shelf remove "${NAME}" >/dev/null
  rm -f "${TMP_FILE}"

  echo "Live smoke test passed"
fi

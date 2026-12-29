#!/bin/bash
# Removes GateFS from this Mac without touching flags GateFS did not set.
#
#   bash Scripts/uninstall.sh [--remove-app]
#
# GATEFS_APP       path to the bundle (default: ./GateFS.app)
# GATEFS_STATE_DIR state directory     (default: ~/Library/Application Support/GateFS)
set -euo pipefail
cd "$(dirname "$0")/.."

REMOVE_APP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --remove-app)
      REMOVE_APP=1
      shift
      ;;
    -h|--help)
      echo "Usage: bash Scripts/uninstall.sh [--remove-app]"
      echo
      echo "Releases every lock GateFS applied, unregisters the login item, and removes the state"
      echo "directory. Pass --remove-app to also delete the GateFS.app bundle."
      echo
      echo "Environment:"
      echo "  GATEFS_APP        path to the bundle (default: ./GateFS.app)"
      echo "  GATEFS_STATE_DIR  state directory (default: ~/Library/Application Support/GateFS)"
      exit 0
      ;;
    *)
      echo "uninstall: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

APP="${GATEFS_APP:-$PWD/GateFS.app}"
STATE="${GATEFS_STATE_DIR:-$HOME/Library/Application Support/GateFS}"
[ -x "$APP/Contents/MacOS/GateFSApp" ] || { echo "error: $APP/Contents/MacOS/GateFSApp not found; build it with ./Scripts/package_app.sh or set GATEFS_APP" >&2; exit 3; }

# Stop a running instance with SIGTERM: the app handles it and cleans up endpoint.json.
# pkill -x matches every GateFSApp process on this Mac, so do not run this e2e in parallel with other tests.
if pgrep -x GateFSApp >/dev/null 2>&1; then
  pkill -TERM -x GateFSApp || true
  for _ in $(seq 1 100); do pgrep -x GateFSApp >/dev/null 2>&1 || break; sleep 0.1; done
  if pgrep -x GateFSApp >/dev/null 2>&1; then
    echo "error: GateFS is still running; quit it and run this again" >&2; exit 3
  fi
fi

# Release only the flags GateFS applied, through the engine's own records (identity-checked,
# appliedMask only). Never `chflags -R nouchg`: that would also clear flags the user set.
if ! "$APP/Contents/MacOS/GateFSApp" --uninstall --state-dir "$STATE"; then
  echo "GateFS could not release every lock. Nothing was deleted; the lock records stay in" >&2
  echo "$STATE so each item can be repaired individually." >&2
  exit 6
fi

if [ -d "$STATE" ]; then
  case "$STATE" in
    */GateFS|*/GateFS/)
      echo "Removing the state directory deletes every baseline copy; restores are no longer possible afterwards."
      rm -rf "$STATE"
      echo "State directory removed: $STATE"
      ;;
    *)
      echo "error: refusing to remove $STATE (expected a directory named GateFS)" >&2
      exit 2
      ;;
  esac
else
  echo "State directory not present: $STATE"
fi

if [ "$REMOVE_APP" = 1 ]; then
  rm -rf "$APP"
  echo "Removed $APP"
fi

echo "Done. Protected files keep their current content."

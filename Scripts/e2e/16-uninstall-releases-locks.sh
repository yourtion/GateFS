#!/bin/bash
# Verifies `GateFSApp --uninstall` and `Scripts/uninstall.sh`: only the flags GateFS applied are
# released, the user's own flags stay, residual locks stop the state directory from being removed
# (reflected in the command's exit code), and the script refuses a state directory not named GateFS.
#
# Runs against the real headless binary rather than the lab: the lab's release-all is a different path.
# uninstall.sh kills GateFSApp processes with pkill -x GateFSApp, so this script must not run in
# parallel with other e2e runs (run-all.sh runs them serially).
# Step 5 uses a second state directory because releaseAllLocks keeps rules registered, so the same
# state directory cannot register the rule again.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
BIN_DIR="$(cd "$REPO" && swift build --show-bin-path)"
APP_BIN="$BIN_DIR/GateFSApp"
root="$(mktemp -d /private/tmp/gatefs-e2e-16.XXXXXX)"
trap 'chflags -R nouchg "$root" 2>/dev/null || true; pkill -TERM -f "$root/GateFS" 2>/dev/null || true; pkill -TERM -f "$root/live/" 2>/dev/null || true; rm -rf "$root"' EXIT
state="$root/GateFS"          # must end in GateFS so uninstall.sh accepts it
cfg="$root/cfg"
mkdir -p "$cfg"
printf 'a\n' > "$cfg/a.txt"
printf 'b\n' > "$cfg/b.txt"
chflags uchg "$cfg/b.txt"    # the user's own flag, present before GateFS ever ran
flags() { stat -f '%Sf' "$1"; }

# 1. A block rule locks a.txt; b.txt was already locked by the user so GateFS leaves appliedMask 0.
"$APP_BIN" --headless --state-dir "$state" --rule "$cfg:directory:block" &
pid=$!
for _ in $(seq 1 100); do [ -f "$state/endpoint.json" ] && break; sleep 0.1; done
test -f "$state/endpoint.json"
flags "$cfg/a.txt" | grep -q uchg
flags "$cfg/b.txt" | grep -q uchg

# 2. SIGTERM quits the service and removes endpoint.json; locks survive the exit (PRD 4.1).
kill -TERM "$pid"; wait "$pid" 2>/dev/null || true
test ! -e "$state/endpoint.json"
flags "$cfg/a.txt" | grep -q uchg

# 3. --uninstall refuses while a live instance holds the state directory, but a stale
#    endpoint.json without a running instance must not block it.
live="$root/live/GateFS"
mkdir -p "$root/live"
live_target="$root/live-target.txt"
printf 'live\n' > "$live_target"
"$APP_BIN" --headless --state-dir "$live" --rule "$live_target:file:block" &
livepid=$!
for _ in $(seq 1 100); do [ -f "$live/endpoint.json" ] && break; sleep 0.1; done
test -f "$live/endpoint.json"
flags "$live_target" | grep -q uchg
if "$APP_BIN" --uninstall --state-dir "$live" 2>"$root/live.err"; then echo "SHOULD HAVE REFUSED"; exit 1; fi
grep -q 'service-unavailable' "$root/live.err"
grep -q 'endpoint.json is present' "$root/live.err"
test -f "$live/endpoint.json"          # the live instance was not disturbed
flags "$live_target" | grep -q uchg
kill -TERM "$livepid"; wait "$livepid" 2>/dev/null || true
test ! -e "$live/endpoint.json"
# And a stale endpoint.json without a live instance must NOT block the uninstall.
printf '{}' > "$live/endpoint.json"
"$APP_BIN" --uninstall --state-dir "$live" >"$root/stale.log"   # must succeed
grep -q '^released: 1$' "$root/stale.log"
flags "$live_target" | grep -vq uchg
rm -f "$live/endpoint.json"

# 4. --uninstall releases GateFS's bit only, and is idempotent.
"$APP_BIN" --uninstall --state-dir "$state" | tee "$root/uninstall.log"
# A directory rule locks the root directory itself as well as a.txt, so two entries are released.
grep -q '^released: 2$' "$root/uninstall.log"
grep -q '^skipped: 1$' "$root/uninstall.log"
flags "$cfg/a.txt" | grep -vq uchg       # GateFS's bit gone
flags "$cfg" | grep -vq uchg             # root directory's bit gone too
flags "$cfg/b.txt" | grep -q uchg        # user's bit kept
printf 'c\n' > "$cfg/a.txt"              # writable again
"$APP_BIN" --uninstall --state-dir "$state" >"$root/uninstall2.log"   # second run must succeed
grep -q '^released: 0$' "$root/uninstall2.log"
grep -q '^skipped: 1$' "$root/uninstall2.log"

# 5. Scripts/uninstall.sh against a fake bundle: releases, then removes the state directory.
fake="$root/GateFS-fake.app"
mkdir -p "$fake/Contents/MacOS"; cp "$APP_BIN" "$fake/Contents/MacOS/GateFSApp"
# releaseAllLocks keeps rules registered, so re-lock through a fresh state directory.
state2="$root/second/GateFS"
mkdir -p "$root/second"
"$fake/Contents/MacOS/GateFSApp" --headless --state-dir "$state2" --rule "$cfg:directory:block" &
pid=$!
for _ in $(seq 1 100); do [ -f "$state2/endpoint.json" ] && break; sleep 0.1; done
test -f "$state2/endpoint.json"
flags "$cfg/a.txt" | grep -q uchg
GATEFS_APP="$fake" GATEFS_STATE_DIR="$state2" bash "$REPO/Scripts/uninstall.sh" --remove-app | tee "$root/script.log"
test ! -d "$state2"
test ! -e "$fake"
flags "$cfg/a.txt" | grep -vq uchg
flags "$cfg/b.txt" | grep -q uchg
grep -q '^released: 2$' "$root/script.log"
# The script refuses a state directory not named GateFS.
fake2="$root/GateFS-fake2.app"
mkdir -p "$fake2/Contents/MacOS"; cp "$APP_BIN" "$fake2/Contents/MacOS/GateFSApp"
mkdir -p "$root/other"
if GATEFS_APP="$fake2" GATEFS_STATE_DIR="$root/other" bash "$REPO/Scripts/uninstall.sh" 2>"$root/refuse.err"; then echo "SHOULD HAVE REFUSED"; exit 1; fi
grep -q 'refusing to remove' "$root/refuse.err"
test -d "$root/other"
test -d "$fake2"
echo "PASS 16-uninstall-releases-locks.sh"

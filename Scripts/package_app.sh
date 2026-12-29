#!/bin/bash
# Builds GateFS.app in place.
#
# Signing tiers, picked automatically:
#   1. Developer ID Application certificate present -> hardened-runtime signature.
#   2. Nothing present -> ad-hoc signature. Runs on this Mac only.
#
# The read-only gatefs CLI is embedded at Contents/MacOS/gatefs. It is signed before the app so the
# app's own signature records its cdhash; at runtime the app trusts exactly that cdhash.
set -euo pipefail
cd "$(dirname "$0")/.."

# Prefer a full Xcode toolchain: CommandLineTools alone lacks the SwiftUI macro plugin.
if [[ "$(xcode-select -p)" == *CommandLineTools* ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

CONFIG=${CONFIG:-release}
# SwiftPM 6.2 only honours the last --product, so build the two products separately.
swift build -c "$CONFIG" --product gatefs
swift build -c "$CONFIG" --product GateFSApp
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

APP=GateFS.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/GateFSApp" "$APP/Contents/MacOS/GateFSApp"
cp "$BIN/gatefs" "$APP/Contents/MacOS/gatefs"
cp Sources/GateFSApp/Resources/Info.plist "$APP/Contents/Info.plist"
# Stamp when this bundle was assembled, before signing so the signature covers it.
/usr/libexec/PlistBuddy -c "Add :GateFSBuildDate string \"$(date '+%Y-%m-%d %H:%M')\"" \
  "$APP/Contents/Info.plist"

# The developer lab tool must never ship in the release bundle.
if find "$APP" -name '*lab*' | grep -q .; then
  echo "error: GateFS.app contains gatefs-lab" >&2
  rm -rf "$APP"
  exit 1
fi

# ---- Sign -------------------------------------------------------------------

# SIGN_ID may name an identity explicitly; otherwise take the first Developer ID.
SIGN_ID="${SIGN_ID:-}"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep 'Developer ID Application' | head -1 | sed -E 's/.*"(.*)".*/\1/' || true)"
fi

# Sign the embedded CLI first, then the app without --deep: --deep would re-sign
# the nested binary and change the cdhash the app records as its allow-list.
if [ -n "$SIGN_ID" ]; then
  echo "Signing as: $SIGN_ID"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" \
    "$APP/Contents/MacOS/gatefs"
  codesign --force --options runtime --timestamp \
    --entitlements Sources/GateFSApp/Resources/GateFS.entitlements \
    --sign "$SIGN_ID" "$APP"
  SIGNED_PROPERLY=1
else
  echo "No Developer ID certificate found — falling back to ad-hoc (this Mac only)."
  codesign --force --sign - "$APP/Contents/MacOS/gatefs"
  codesign --force --sign - "$APP"
  SIGNED_PROPERLY=0
fi

codesign --verify --deep --strict --verbose=2 "$APP"

# ---- Smoke test -------------------------------------------------------------

SMOKE="$(mktemp -d /tmp/gatefs-smoke.XXXXXX)"
APP_PID=""
cleanup() {
  if [ -n "$APP_PID" ]; then kill "$APP_PID" 2>/dev/null || true; fi
  rm -rf "$SMOKE"
}
trap cleanup EXIT

"$APP/Contents/MacOS/GateFSApp" --snapshot "$SMOKE/snap"
SNAP_COUNT="$(ls "$SMOKE/snap"/*.png | wc -l | tr -d ' ')"
if [ "$SNAP_COUNT" -lt 6 ]; then
  echo "error: expected at least 6 snapshots, got $SNAP_COUNT" >&2
  exit 1
fi

mkdir "$SMOKE/cfg"
printf 'A\n' > "$SMOKE/cfg/a.txt"
"$APP/Contents/MacOS/GateFSApp" --headless \
  --state-dir "$SMOKE/state" --rule "$SMOKE/cfg:directory:manual" &
APP_PID=$!

for _ in $(seq 1 100); do
  [ -f "$SMOKE/state/endpoint.json" ] && break
  sleep 0.1
done
if [ ! -f "$SMOKE/state/endpoint.json" ]; then
  echo "error: headless app did not write endpoint.json" >&2
  exit 1
fi

# Proves the embedded CLI is trusted through the app's cdhash allow-list.
"$APP/Contents/MacOS/gatefs" --state-dir "$SMOKE/state" status --json \
  | python3 -c 'import json,sys; assert json.load(sys.stdin)["schemaVersion"]==1'

kill "$APP_PID"
wait "$APP_PID" 2>/dev/null || true
APP_PID=""

# ---- Report -----------------------------------------------------------------

echo
if spctl -a -vv "$APP" 2>&1 | grep -q accepted; then
  echo "Gatekeeper: accepted"
elif [ "$SIGNED_PROPERLY" = "1" ]; then
  echo "Gatekeeper: signed with Developer ID but not notarized."
  echo "Others will see that Apple cannot check it; notarize before sharing."
else
  echo "Ad-hoc signed — runs on this Mac only"
  echo "Others will see that GateFS is damaged and cannot be opened."
fi
echo "Built $APP — run: open $APP"

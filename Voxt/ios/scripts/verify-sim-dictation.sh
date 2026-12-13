#!/usr/bin/env bash
# Mandatory iOS Simulator E2E gate for TestFlight releases.
# Verifies that:
#   1. Launching Voxt with keyboard.ready=true brings DictationHost to phase=ready in foreground.
#   2. Switching away to another app (backgrounding Voxt) keeps phase=ready and actively advances
#      the App Group heartbeat (aliveUntil) for >=5s — preventing silent-audio suspension regressions.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIM_UDID="${SIM_UDID:-$(xcrun simctl list devices booted | awk -F '[()]' '/Booted/{print $2; exit}')}"
if [ -z "$SIM_UDID" ]; then
  echo "ERROR: no booted iOS Simulator found. Boot one before running verify-sim-dictation.sh." >&2
  exit 1
fi

DD="${VOXT_SIM_DERIVED_DATA:-/Volumes/Lexar SSD NM790 4TB/voxt-builds/DerivedData-Sim}"
mkdir -p "$DD"

xcodebuild \
  -project "$ROOT/App/Voxt.xcodeproj" \
  -scheme Voxt \
  -configuration Debug \
  -destination "platform=iOS Simulator,id=$SIM_UDID" \
  -derivedDataPath "$DD" \
  build >/dev/null

APP_PATH="$DD/Build/Products/Debug-iphonesimulator/Voxt.app"
xcrun simctl terminate "$SIM_UDID" io.jingtao.voxtmobile 2>/dev/null || true
xcrun simctl install "$SIM_UDID" "$APP_PATH"
xcrun simctl privacy "$SIM_UDID" grant microphone io.jingtao.voxtmobile || true

DATA_DIR="$(xcrun simctl get_app_container "$SIM_UDID" io.jingtao.voxtmobile data)"
mkdir -p "$DATA_DIR/Library/Application Support/Voxt"
cat > "$DATA_DIR/Library/Application Support/Voxt/settings.json" <<'JSON'
{"version":2,"keyboard":{"ready":true}}
JSON

xcrun simctl launch "$SIM_UDID" io.jingtao.voxtmobile >/dev/null
sleep 3

GROUP_DIR="$(xcrun simctl get_app_container "$SIM_UDID" io.jingtao.voxtmobile groups | awk '{print $2; exit}')"
STATE_FILE="$GROUP_DIR/Dictation/state.json"
if [ ! -f "$STATE_FILE" ]; then
  echo "FAIL: Dictation/state.json was not created in App Group ($GROUP_DIR)" >&2
  exit 1
fi

T1="$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d['phase'], d['aliveUntil'])")"
xcrun simctl launch "$SIM_UDID" com.apple.Preferences >/dev/null
sleep 5
T2="$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d['phase'], d['aliveUntil'])")"

python3 - "$T1" "$T2" <<'PY'
import sys
p1, a1 = sys.argv[1].split()
p2, a2 = sys.argv[2].split()
delta = float(a2) - float(a1)
print(f"[verify-sim-dictation] foreground={p1} ({a1}) -> background+5s={p2} ({a2}) delta={delta:+.2f}s")
assert p1 == "ready", f"FAIL: expected phase=ready in foreground, got {p1}"
assert p2 == "ready", f"FAIL: expected phase=ready in background, got {p2}"
assert delta > 1.5, f"FAIL: background heartbeat stalled (delta={delta:.2f}s)"
print("[verify-sim-dictation] PASS")
PY

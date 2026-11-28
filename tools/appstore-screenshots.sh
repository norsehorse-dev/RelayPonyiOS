#!/usr/bin/env bash
# Captures raw App Store screenshots from a Debug simulator build, one set per language, into
# build/screenshots/iphone/<locale>/. tools/frame-screenshots.py then turns them into the framed
# images under fastlane/screenshots/<locale>/ that deliver uploads.
#
# Usage: tools/appstore-screenshots.sh [lang ...]        (default: all seven)
#   SIM_IPHONE="iPhone 17 Pro Max" tools/appstore-screenshots.sh
#   DEMO_APPEARANCE=light tools/appstore-screenshots.sh   (default: dark)
set -euo pipefail

cd "$(dirname "$0")/.."
BUNDLE=com.relaypony.app
SCHEME=RelayPony
OUT=build/screenshots
DERIVED=build/DerivedData
APP="$DERIVED/Build/Products/Debug-iphonesimulator/RelayPony.app"
SIM_IPHONE="${SIM_IPHONE:-iPhone 17 Pro Max}"
APPEARANCE="${DEMO_APPEARANCE:-dark}"
SCREENS="home sendto transfer received pair word"
LANGS="${*:-en de es fr hi ja pt-BR}"

store_locale() {
  case "$1" in
    en) echo en-US ;; de) echo de-DE ;; es) echo es-ES ;; fr) echo fr-FR ;;
    hi) echo hi ;; ja) echo ja ;; pt-BR) echo pt-BR ;;
    *) echo "unknown language: $1" >&2; exit 1 ;;
  esac
}

udid_for() {
  xcrun simctl list devices available -j | python3 -c '
import json, sys
want = sys.argv[1]
data = json.load(sys.stdin)
for runtime, devices in data["devices"].items():
    if "iOS" not in runtime:
        continue
    for d in devices:
        if d["name"] == want:
            print(d["udid"]); sys.exit(0)
sys.exit("no available simulator named %r (xcrun simctl list devices)" % want)
' "$1"
}

echo "building $SCHEME for the simulator"
xcodebuild -project RelayPony.xcodeproj -scheme "$SCHEME" -configuration Debug \
  -destination "generic/platform=iOS Simulator" -derivedDataPath "$DERIVED" build -quiet

capture_device() {
  local kind="$1" name="$2"
  local udid
  udid=$(udid_for "$name")
  echo "$kind: $name ($udid)"
  xcrun simctl boot "$udid" 2>/dev/null || true
  xcrun simctl bootstatus "$udid" -b >/dev/null
  xcrun simctl ui "$udid" appearance "$APPEARANCE"
  xcrun simctl status_bar "$udid" override --time 9:41 --batteryState charged --batteryLevel 100 \
    --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 --operatorName ""
  xcrun simctl install "$udid" "$APP"

  for lang in $LANGS; do
    local locale dir n
    locale=$(store_locale "$lang")
    dir="$OUT/$kind/$locale"
    mkdir -p "$dir"
    n=1
    for screen in $SCREENS; do
      xcrun simctl terminate "$udid" "$BUNDLE" 2>/dev/null || true
      xcrun simctl launch "$udid" "$BUNDLE" -demoLang "$lang" -demoScreen "$screen" >/dev/null
      sleep 4
      local file="$dir/${n}_${screen}.png"
      xcrun simctl io "$udid" screenshot --type png "$file" >/dev/null
      echo "$file"
      n=$((n + 1))
    done
  done

  xcrun simctl terminate "$udid" "$BUNDLE" 2>/dev/null || true
  xcrun simctl status_bar "$udid" clear
}

capture_device iphone "$SIM_IPHONE"

# iPad: the 13-inch class App Store Connect asks for. Set SIM_IPAD to pick another, or SIM_IPAD=none to skip.
if [ "${SIM_IPAD:-}" != "none" ]; then
  ipad="${SIM_IPAD:-}"
  if [ -z "$ipad" ]; then
    for candidate in "iPad Pro 13-inch (M5)" "iPad Pro 13-inch (M4)" "iPad Pro (12.9-inch) (6th generation)"; do
      if xcrun simctl list devices available | grep -q "$candidate ("; then ipad="$candidate"; break; fi
    done
  fi
  if [ -n "$ipad" ]; then
    capture_device ipad "$ipad"
  else
    echo "no 13-inch iPad simulator found; create one in Xcode or set SIM_IPAD" >&2
  fi
fi

echo "raw captures in $OUT; now: python3 tools/frame-screenshots.py --platform ios"

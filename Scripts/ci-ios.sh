#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
artifacts="$PWD/Artifacts"
mkdir -p "$artifacts"
exec > >(tee "$artifacts/runner.log") 2>&1

xcodebuild -version
xcrun simctl list devices available
device="$(
    xcrun simctl list devices available --json | python3 -c '
import json
import sys

devices = json.load(sys.stdin)["devices"]
runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
matches = [device for device in devices.get(runtime, []) if device["name"] == "iPhone 17"]
if len(matches) != 1:
    sys.exit("Expected exactly one iPhone 17 simulator running iOS 26.5.")
print(matches[0]["udid"], matches[0]["state"])
'
)"
read -r udid state <<< "$device"
if [[ "$state" == "Shutdown" ]]; then
    xcrun simctl boot "$udid"
fi
xcrun simctl bootstatus "$udid" -b
if ! xcrun simctl status_bar "$udid" override --time '9:41' --dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState discharging --batteryLevel 100; then
    echo "Warning: could not override the simulator status bar." >&2
fi

destination="platform=iOS Simulator,id=$udid"
common=(-project Browlingo.xcodeproj -scheme Browlingo -destination "$destination" -derivedDataPath "$PWD/DerivedData" CODE_SIGNING_ALLOWED=NO)
xcodebuild "${common[@]}" -configuration Release build 2>&1 | tee "$artifacts/release-build.log"

release_app="$PWD/DerivedData/Build/Products/Release-iphonesimulator/Browlingo.app"
test -f "$release_app/Reading.js"
for fixture in TestPage.html TestDestination.html TestDictionary.zip MalformedDictionary.zip; do
    if [[ -e "$release_app/$fixture" ]]; then
        echo "Unexpected test fixture in Release app ($fixture)."
        exit 1
    fi
done

result="$artifacts/Browlingo.xcresult"
if [[ -e "$result" ]]; then
    result="$(mktemp -d "$artifacts/run.XXXXXX")/Browlingo.xcresult"
fi
xcodebuild "${common[@]}" -parallel-testing-enabled NO -resultBundlePath "$result" test 2>&1 | tee "$artifacts/test.log"

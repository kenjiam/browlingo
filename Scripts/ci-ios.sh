#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mode=${1:-all}
test_args=()
shard=all
lookup_test=""
case "$mode:$#" in
    all:0|all:1) ;;
    build:1) test_args+=("-only-testing:BrowlingoTests") ;;
    ui:2)
        shard=$2
        selectors="$(python3 Scripts/ios-ui-shards.py selectors "$shard")"
        while IFS= read -r selector; do test_args+=("$selector"); done <<< "$selectors"
        ;;
    *)
        echo "Usage: $0 [all | build | ui <browser|study|library>]" >&2
        exit 2
        ;;
esac
if [[ "${LOOKUP_UI_ONLY:-false}" == "true" ]]; then
    if [[ "$mode:$shard" != "ui:study" ]]; then exit 2; fi
    lookup_test="testEnglishPackIsDeliberateAndWorksAfterOfflineRelaunch"
    test_args=("-only-testing:BrowlingoUITests/BrowlingoUITests/$lookup_test")
fi
python3 Scripts/ios-ui-shards.py validate
mkdir -p "$PWD/Artifacts"
artifacts="$(mktemp -d "$PWD/Artifacts/run.XXXXXX")"
exec > >(tee "$artifacts/runner.log") 2>&1

xcodebuild -version
xcrun simctl list devices available
device_name="iPhone 17"
if [[ "$shard" == "study" ]]; then
    device_name="iPhone 17e"
fi
device="$(
    xcrun simctl list devices available --json | python3 -c '
import json
import sys

devices = json.load(sys.stdin)["devices"]
runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
name = sys.argv[1]
matches = [device for device in devices.get(runtime, []) if device["name"] == name]
if len(matches) != 1:
    sys.exit(f"Expected exactly one {name} simulator running iOS 26.5.")
print(matches[0]["udid"], matches[0]["state"])
' "$device_name"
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
if [[ "$mode" != "ui" ]]; then
xcodebuild "${common[@]}" -configuration Release build 2>&1 | tee "$artifacts/release-build.log"

release_app="$PWD/DerivedData/Build/Products/Release-iphonesimulator/Browlingo.app"
python3 Scripts/ios-release.py "$release_app"
fi

result="$artifacts/Browlingo.xcresult"
test_status=0
xcodebuild "${common[@]}" -parallel-testing-enabled NO -resultBundlePath "$result" \
    ${test_args[@]+"${test_args[@]}"} test 2>&1 | tee "$artifacts/test.log" || test_status=$?

# Unit-only jobs produce an xcresult but have no UI screenshots.
if [[ "$mode" == "build" ]]; then exit "$test_status"; fi

attachments="$artifacts/attachments"
export_status=0
if [[ -d "$result" ]]; then
    mkdir -p "$attachments"
    xcrun xcresulttool export attachments --path "$result" --output-path "$attachments" || export_status=$?
fi
if (( test_status != 0 )); then
    if (( export_status == 0 )) && [[ -f "$attachments/manifest.json" ]]; then
        python3 Scripts/ios-ui-shards.py export "$shard" "$attachments" --passing-test-log "$artifacts/test.log" \
            || echo "Could not verify named screenshots from the passing UI tests." >&2
    fi
    exit "$test_status"
fi
(( export_status == 0 )) || exit "$export_status"

if [[ -n "$lookup_test" ]]; then
    python3 Scripts/ios-ui-shards.py export "$shard" "$attachments" --test "$lookup_test"
else
    python3 Scripts/ios-ui-shards.py export "$shard" "$attachments"
fi

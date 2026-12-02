#!/usr/bin/env bash
set +x
set -euo pipefail
export LC_ALL=C

cd "$(dirname "$0")/.."

fail() {
    echo "TestFlight: $*" >&2
    exit 1
}

[[ "${GITHUB_EVENT_NAME:-}" == workflow_dispatch && "${GITHUB_REF:-}" == refs/heads/main ]] \
    || fail "Run this workflow manually from main."
[[ "${TESTFLIGHT_BUILD_NUMBER:-}" =~ ^[1-9][0-9]{0,3}$ ]] \
    || fail "build_number must be a positive integer from 1 through 9999."
[[ "${APPLE_TEAM_ID:-}" =~ ^[A-Z0-9]{10}$ ]] || fail "Set APPLE_TEAM_ID in the TestFlight environment."
[[ "${ASC_KEY_ID:-}" =~ ^[A-Z0-9]{10}$ ]] || fail "Set ASC_KEY_ID to the App Store Connect team key ID."
[[ "${ASC_ISSUER_ID:-}" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] \
    || fail "Set ASC_ISSUER_ID to the App Store Connect team key issuer UUID."

testflight_key_material="${ASC_PRIVATE_KEY:-}"
unset ASC_PRIVATE_KEY
testflight_key_material="${testflight_key_material//$'\r'/}"
[[ "$testflight_key_material" == '-----BEGIN PRIVATE KEY-----'$'\n'*$'\n''-----END PRIVATE KEY-----'* ]] \
    || fail "Set ASC_PRIVATE_KEY to the complete .p8 file contents."
[[ "${RUNNER_TEMP:-}" == /* && -d "$RUNNER_TEMP" ]] || fail "An absolute runner temp directory is required."
[[ -d "${DEVELOPER_DIR:-/nonexistent}/Platforms/iPhoneOS.platform" ]] \
    || fail "The selected Xcode installation does not have the physical iOS platform."

xcodebuild -version
sdk="$(xcrun --sdk iphoneos --show-sdk-version)"
[[ "$sdk" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] && (( ${sdk%%.*} >= 26 )) \
    || fail "The upload requires the iOS 26 SDK or later."
help="$(xcodebuild -help 2>&1)"
for option in -allowProvisioningUpdates -authenticationKeyPath -authenticationKeyID \
    -authenticationKeyIssuerID app-store-connect testFlightInternalTestingOnly; do
    [[ "$help" == *"$option"* ]] || fail "Xcode does not advertise $option."
done

umask 077
work="$(mktemp -d "$RUNNER_TEMP/browlingo-testflight.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
key="$work/AuthKey_${ASC_KEY_ID}.p8"
printf '%s\n' "$testflight_key_material" > "$key"
unset testflight_key_material

auth=(-allowProvisioningUpdates -authenticationKeyPath "$key"
      -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
archive="$work/Browlingo.xcarchive"
options="$work/ExportOptions.plist"

cat > "$options" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>destination</key>
    <string>upload</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>teamID</key>
    <string>$APPLE_TEAM_ID</string>
    <key>manageAppVersionAndBuildNumber</key>
    <false/>
    <key>testFlightInternalTestingOnly</key>
    <true/>
</dict>
</plist>
EOF
plutil -lint "$options" App/PrivacyInfo.xcprivacy

xcodebuild -project Browlingo.xcodeproj -scheme Browlingo -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -archivePath "$archive" -derivedDataPath "$work/DerivedData" \
    "DEVELOPMENT_TEAM=$APPLE_TEAM_ID" "CURRENT_PROJECT_VERSION=$TESTFLIGHT_BUILD_NUMBER" "${auth[@]}" archive

app="$archive/Products/Applications/Browlingo.app"
info="$app/Info.plist"
[[ -f "$info" && -f "$app/PrivacyInfo.xcprivacy" ]] || fail "App or privacy manifest is missing from the archive."
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$info")" == org.browlingo.browlingo ]] \
    || fail "Unexpected archived bundle identifier."
[[ "$(plutil -extract DTPlatformName raw -o - "$info")" == iphoneos ]] \
    || fail "The archive must target a physical iPhone."
[[ "$(plutil -extract CFBundleVersion raw -o - "$info")" == "$TESTFLIGHT_BUILD_NUMBER" ]] \
    || fail "The archive has a different build number."
[[ "$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw -o - "$info")" == AppIcon ]] \
    || fail "The archive is missing the AppIcon catalog."
codesign --verify --strict "$app"

xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$options" \
    -exportPath "$work/export" "${auth[@]}"
printf 'Upload completed. Track build %s in App Store Connect → TestFlight.\n' "$TESTFLIGHT_BUILD_NUMBER"

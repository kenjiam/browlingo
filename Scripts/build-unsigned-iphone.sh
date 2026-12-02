#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

derived="$PWD/DerivedData/unsigned-iphone"
xcodebuild -version
xcodebuild -project Browlingo.xcodeproj -scheme Browlingo -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
    'OTHER_LDFLAGS=$(inherited) -lsqlite3 -lz -Wl,-no_adhoc_codesign' build

python3 Scripts/ios-release.py "$derived/Build/Products/Release-iphoneos/Browlingo.app" \
    --unsigned-ipa "$PWD/Artifacts/unsigned-iphone"

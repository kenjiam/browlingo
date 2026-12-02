#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p "$PWD/Artifacts"
artifacts="$(mktemp -d "$PWD/Artifacts/run.XXXXXX")"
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
test -f "$release_app/PageAnalysis.js"
test -f "$release_app/TranslatePage.js"
for fixture in TestPage.html TestTranslationPage.html TestDestination.html TestDictionary.zip MalformedDictionary.zip \
        TestJapanesePage.html TestJapaneseDictionary.zip TestJapaneseSecondDictionary.zip \
        TestEnglishInflectionPage.html TestEnglishInflectionDictionary.zip \
        TestReader.pdf TestSubtitleVideo.mp4 TestSubtitleTrack.vtt \
        TestReader.epub TestReader2.epub TestMokuro TestStudyIndexDictionary.zip TestStudyIndexPage.html; do
    if [[ -e "$release_app/$fixture" ]]; then
        echo "Unexpected test fixture in Release app ($fixture)."
        exit 1
    fi
done

python3 - "$release_app" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

packs = Path("LanguagePacks")
catalog = json.loads((packs / "catalog.json").read_bytes())
for release in catalog["packs"]:
    asset = packs / f'{release["language"]}-v{release["version"]}.json'
    data = asset.read_bytes()
    if len(data) != release["size"] or hashlib.sha256(data).hexdigest() != release["sha256"]:
        sys.exit(f"Catalog does not match {asset}.")
published = {path.name for path in packs.glob("*.json")}
for file in Path(sys.argv[1]).rglob("*.json"):
    if file.name in published:
        sys.exit(f"Production language pack or catalog found in Release app: {file.name}")
    try:
        value = json.loads(file.read_bytes())
    except (ValueError, OSError):
        continue
    if isinstance(value, dict) and {"format", "language", "version", "classes", "rules"} <= value.keys():
        sys.exit(f"Language rules found in Release app: {file.name}")
PY

result="$artifacts/Browlingo.xcresult"
test_status=0
xcodebuild "${common[@]}" -parallel-testing-enabled NO -resultBundlePath "$result" test 2>&1 | tee "$artifacts/test.log" || test_status=$?

attachments="$artifacts/attachments"
export_status=0
if [[ -d "$result" ]]; then
    mkdir -p "$attachments"
    xcrun xcresulttool export attachments --path "$result" --output-path "$attachments" || export_status=$?
fi
(( test_status == 0 )) || exit "$test_status"
(( export_status == 0 )) || exit "$export_status"

python3 - "$attachments" <<'PY'
import json
import re
import shutil
import sys
from pathlib import Path

attachments = Path(sys.argv[1])
manifest = attachments / "manifest.json"
if not manifest.is_file():
    sys.exit("Missing xcresult attachment manifest.")

expected = {
    "browser-reading-page",
    "browsing-link-destination",
    "dictionaries-after-import",
    "learning-after-relaunch",
    "learning-decks",
    "learning-review-back",
    "learning-review-front",
    "learning-shared-decks",
    "learning-new-language-deck",
    "learning-assign-deck-language",
    "language-pack-management",
    "profile-dictionary-settings",
    "settings-study-languages",
    "settings-translation",
    "browser-selection-translation",
    "browser-page-translation",
    "settings-language-search",
    "profiles-search-settings",
    "settings-profile-management",
    "settings-profile-menu",
    "settings-dictionary-file-picker",
    "reading-dictionary-popup",
    "reading-link-destination",
    "reading-japanese-deinflection",
    "reading-english-deinflection",
    "reader-epub-dictionary",
    "reader-epub-highlights",
    "reader-mokuro-vertical-dictionary",
    "reader-mokuro-highlights",
    "reading-vocabulary-highlights",
    "reading-page-analysis",
    "reading-list-saved-pages",
    "reader-pdf-text",
    "reader-pdf-ocr",
    "reader-video-subtitles",
    "reader-standalone-transcript",
    "browser-address-bar",
    "browser-menu",
    "browser-tabs",
    "library-home",
    "settings-home",
    "learning-index-english",
    "learning-index-japanese",
    "learning-index-chinese",
    "browser-manual-word-lookup",
}
screenshots = attachments.parent / "screenshots"
screenshots.mkdir()
found = set()
for group in json.loads(manifest.read_text(encoding="utf-8")):
    for attachment in group.get("attachments", []):
        name = attachment.get("suggestedHumanReadableName") or ""
        scene = re.split(r"[._\s]", name, maxsplit=1)[0]
        if scene not in expected:
            continue
        source = attachments / attachment["exportedFileName"]
        if not source.is_file():
            sys.exit(f"Missing exported screenshot for {scene}: {source.name}")
        with source.open("rb") as image:
            if image.read(8) != b"\x89PNG\r\n\x1a\n":
                sys.exit(f"Invalid PNG screenshot for {scene}: {source.name}")
        shutil.copyfile(source, screenshots / f"{scene}.png")
        found.add(scene)

if missing := expected - found:
    sys.exit("Missing required PNG screenshots: " + ", ".join(sorted(missing)))
print(f"Verified {len(found)} named PNG screenshots in {screenshots}")
PY

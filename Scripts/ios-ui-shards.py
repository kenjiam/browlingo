#!/usr/bin/env python3
"""Map the iPhone test suite to jobs and verify each job's named attachments."""

import argparse
from collections import Counter
import json
from pathlib import Path
import re
import shutil

ROOT = Path(__file__).resolve().parent.parent
UI_SOURCE = ROOT / "UITests" / "BrowlingoUITests.swift"

SHARDS = {
    "browser": {
        "testBrowserChromeTabsBookmarkHistoryAndPrivateRelaunch": (
            "browser-address-bar", "browser-menu", "browser-tabs", "library-home", "settings-home",
        ),
        "testBrowsingFollowsLinkOnSingleTap": ("browsing-link-destination",),
        "testClearedHistoryStaysEmptyWhenRestoringATab": (),
        "testPageAnalysisPrivateHighlightsAndReadingList": (
            "reading-vocabulary-highlights", "reading-page-analysis", "reading-list-saved-pages",
            "learning-assign-deck-language",
        ),
        "testReadingLookupSaveAndPersistence": (
            "dictionaries-after-import", "browser-reading-page", "reading-dictionary-popup",
            "reading-link-destination", "learning-after-relaunch", "learning-review-front",
            "learning-review-back", "learning-decks", "learning-new-language-deck",
        ),
        "testReadingModeShowsAndRestoresInlineTranslationsUsingFixtureEngine": (
            "settings-translation", "browser-selection-translation", "browser-page-translation",
        ),
    },
    "study": {
        "testEnglishPackIsDeliberateAndWorksAfterOfflineRelaunch": (
            "language-pack-management", "reading-english-deinflection",
        ),
        "testProfilesPersistSearchSettingsAndDictionaryUse": (
            "settings-profile-menu", "profiles-search-settings", "profile-dictionary-settings",
            "settings-study-languages", "settings-profile-management", "learning-shared-decks",
            "settings-language-search", "settings-dictionary-file-picker",
        ),
        "testReadingModeLooksUpJapaneseInflectionFromStemAndSuffix": ("reading-japanese-deinflection",),
        "testWordsUseExplicitIndexLanguageWithBaiduAndInflectionOff": (
            "browser-manual-word-lookup", "learning-index-english", "learning-index-chinese",
            "learning-index-japanese",
        ),
    },
    "library": {
        "testLibraryReadsStandaloneTranscriptWithoutPlayback": ("reader-standalone-transcript",),
        "testPDFReaderLooksUpSelectableTextAndRecognizesImagePage": ("reader-pdf-text", "reader-pdf-ocr"),
        "testReaderOpensEPUBInSpineOrderAndSavesWordToReview": ("reader-epub-dictionary", "reader-epub-highlights"),
        "testReaderOpensMokuroAndLooksUpVerticalOCRText": ("reader-mokuro-vertical-dictionary", "reader-mokuro-highlights"),
        "testVideoPlaybackUpdatesTappableSubtitlesAndSavesWord": ("reader-video-subtitles",),
    },
}


def require_partition(label, declared, assigned):
    missing = set(declared) - set(assigned)
    extra = set(assigned) - set(declared)
    duplicates = {name for names in (declared, assigned) for name, count in Counter(names).items() if count > 1}
    if missing or extra or duplicates:
        raise SystemExit(
            f"{label} must be assigned once to the iPhone shards. "
            f"Missing: {sorted(missing)}; unexpected: {sorted(extra)}; repeated: {sorted(duplicates)}"
        )


def verify_coverage():
    source = UI_SOURCE.read_text(encoding="utf-8")
    tests = re.findall(r"^\s*func (test\w+)\(", source, flags=re.MULTILINE)
    scenes = re.findall(r'\battach\("([a-z0-9-]+)"', source)
    require_partition("UI tests", tests, [name for shard in SHARDS.values() for name in shard])
    require_partition("Named screenshots", scenes, [
        scene for shard in SHARDS.values() for case_scenes in shard.values() for scene in case_scenes
    ])


def export_screenshots(attachments, expected):
    manifest = attachments / "manifest.json"
    if not manifest.is_file():
        raise SystemExit("Missing xcresult attachment manifest.")
    sources = {}
    for group in json.loads(manifest.read_text(encoding="utf-8")):
        for attachment in group.get("attachments", []):
            name = attachment.get("suggestedHumanReadableName") or ""
            scene = re.split(r"[._\s]", name, maxsplit=1)[0]
            if scene not in expected:
                continue
            if scene in sources:
                raise SystemExit(f"Repeated PNG attachment for {scene}.")
            source = attachments / attachment["exportedFileName"]
            if not source.is_file():
                raise SystemExit(f"Missing exported screenshot for {scene}: {source.name}")
            with source.open("rb") as image:
                if image.read(8) != b"\x89PNG\r\n\x1a\n":
                    raise SystemExit(f"Invalid PNG screenshot for {scene}: {source.name}")
            sources[scene] = source

    if missing := expected - sources.keys():
        raise SystemExit("Missing required PNG screenshots: " + ", ".join(sorted(missing)))
    screenshots = attachments.parent / "screenshots"
    screenshots.mkdir()
    for scene, source in sources.items():
        shutil.copyfile(source, screenshots / f"{scene}.png")
    print(f"Verified {len(sources)} named PNG screenshots in {screenshots}")


def main():
    cli = argparse.ArgumentParser()
    commands = cli.add_subparsers(dest="command", required=True)
    commands.add_parser("validate")
    selectors = commands.add_parser("selectors")
    selectors.add_argument("shard", choices=SHARDS)
    export = commands.add_parser("export")
    export.add_argument("shard", choices=["all", *SHARDS])
    export.add_argument("attachments", type=Path)
    args = cli.parse_args()

    verify_coverage()
    if args.command == "selectors":
        for test in SHARDS[args.shard]:
            print(f"-only-testing:BrowlingoUITests/BrowlingoUITests/{test}")
    elif args.command == "export":
        groups = SHARDS.values() if args.shard == "all" else [SHARDS[args.shard]]
        expected = {scene for group in groups for scenes in group.values() for scene in scenes}
        export_screenshots(args.attachments, expected)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Map the iPhone test suite to jobs and verify each job's named attachments."""

import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import re
import shutil

ROOT = Path(__file__).resolve().parent.parent
UI_SOURCE = ROOT / "UITests" / "BrowlingoUITests.swift"

SHARDS = {
    "browser": {
        "testBrowserCookiesAcrossTabsProfilesAndRelaunch": (),
        "testBrowserChromeTabsBookmarkHistoryAndPrivateRelaunch": (
            "browser-address-bar", "browser-address-placeholder", "browser-menu", "browser-tabs",
            "library-home", "settings-home",
        ),
        "testBrowserSharesLoadedPageAndOmitsShareOnANewTab": (),
        "testBrowsingFollowsLinkOnSingleTap": ("browsing-link-destination",),
        "testClearedHistoryStaysEmptyWhenRestoringATab": (),
        "testPageAnalysisPrivateHighlightsAndReadingList": (
            "reading-vocabulary-highlights", "reading-page-analysis", "reading-list-saved-pages",
            "learning-assign-deck-language",
        ),
        "testReadingModeShowsAndRestoresInlineTranslationsUsingFixtureEngine": (
            "settings-translation", "browser-selection-translation", "browser-page-translation",
            "browser-page-translation-structure", "browser-page-translation-discussion", "browser-scroll-edges",
        ),
        "testReadingTranslationOnLiveFixtureThread": (
            "browser-live-translation-stale", "browser-live-translation-refreshed",
        ),
        "testEnglishLookupShowsPackStateAndKeepsExactSensesFirst": (
            "reading-inflection-compact", "reading-inflection-expanded", "settings-inflection-readiness-japanese",
        ),
    },
    "study": {
        "testTextImportPickerPreviewReviewAndRepeat": (
            "learning-text-import-preview", "learning-text-import-results",
        ),
        "testEnglishPackIsDeliberateAndWorksAfterOfflineRelaunch": (
            "language-pack-management", "reading-english-deinflection", "reading-dictionary-details",
            "reading-dictionary-bottom",
        ),
        "testProfilesPersistSearchSettingsAndDictionaryUse": (
            "settings-profile-switch-closed", "settings-profile-menu", "settings-inflected-lookup-menu",
            "profiles-search-settings", "profile-dictionary-settings",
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
        # Keep the dictionary import and lookup flows on iPhone 17 while balancing browser runtime.
        "testFirstReadingLookupImportsDictionaryFromFiles": (
            "reading-first-use-dictionary-import", "reading-definition-after-dictionary-import",
        ),
        "testReadingLookupSaveAndPersistence": (
            "dictionaries-after-import", "browser-reading-page", "reading-dictionary-popup",
            "reading-link-destination", "learning-after-relaunch", "learning-review-front",
            "learning-review-back", "learning-decks", "learning-new-language-deck",
        ),
        "testReadingLookupOpensCurrentProfileDictionaryAssignments": (),
        "testEPUBLookupOverlayFollowsFontReflowScrollAndZoomAndClears": (),
        "testLibraryReadsStandaloneTranscriptWithoutPlayback": ("reader-standalone-transcript",),
        "testPDFReaderLooksUpSelectableTextAndRecognizesImagePage": (
            "reader-pdf-direction", "reader-pdf-word-hit", "reader-pdf-text", "reader-pdf-ocr", "reader-pdf-ocr-resumed",
        ),
        "testPDFReaderResumesVisibleAreaAfterClosingAndRelaunching": ("reader-pdf-resumed-position",),
        "testReaderOpensEPUBInSpineOrderAndSavesWordToReview": ("reader-epub-dictionary", "reader-epub-highlights"),
        "testReaderOpensMokuroAndLooksUpVerticalOCRText": ("reader-mokuro-vertical-dictionary", "reader-mokuro-highlights"),
        "testReaderResumesEPUBTextAfterClosingAndRelaunching": ("reader-epub-resumed-text",),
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


def passing_cases(test_log):
    outcomes = defaultdict(set)
    pattern = r"^\s*Test Case '-\[BrowlingoUITests\.BrowlingoUITests (test\w+)\]' (passed|failed|skipped)\b"
    for test, outcome in re.findall(pattern, test_log.read_text(encoding="utf-8", errors="replace"), flags=re.MULTILINE):
        outcomes[test].add(outcome)
    return {test for test, results in outcomes.items() if results == {"passed"}}


def export_screenshots(attachments, cases):
    expected = {scene for scenes in cases.values() for scene in scenes}
    if not expected:
        print("No named screenshots from completed passing UI tests to export.")
        return
    manifest = attachments / "manifest.json"
    if not manifest.is_file():
        raise SystemExit("Missing xcresult attachment manifest.")
    sources = {}
    for group in json.loads(manifest.read_text(encoding="utf-8")):
        test = group.get("testIdentifier", "").rsplit("/", maxsplit=1)[-1].removesuffix("()")
        if test not in cases:
            continue
        for attachment in group.get("attachments", []):
            name = attachment.get("suggestedHumanReadableName") or ""
            scene = re.split(r"[._\s]", name, maxsplit=1)[0]
            if scene not in cases[test]:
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
    export.add_argument("--passing-test-log", type=Path)
    args = cli.parse_args()

    verify_coverage()
    if args.command == "selectors":
        for test in SHARDS[args.shard]:
            print(f"-only-testing:BrowlingoUITests/BrowlingoUITests/{test}")
    elif args.command == "export":
        groups = SHARDS.values() if args.shard == "all" else [SHARDS[args.shard]]
        cases = {test: scenes for group in groups for test, scenes in group.items()}
        if args.passing_test_log:
            verified = passing_cases(args.passing_test_log)
            cases = {test: scenes for test, scenes in cases.items() if test in verified}
        export_screenshots(args.attachments, cases)


if __name__ == "__main__":
    main()

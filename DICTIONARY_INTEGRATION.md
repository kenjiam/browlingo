# Independent dictionary integration

This candidate statically links the independent BrowLingoCore Swift engine. Its language-specific rules are downloaded individually from the first-party catalog. The package archive was verified at 45,368 bytes and SHA-256 `a1a801488a0b0132bd989a4c315589133eb624c45203d3f4334264c56119ba40`. The original contract, creation record, and measurements remain under `Packages/BrowLingoIndependent/Docs`. The Linux helper scripts were excluded from the iOS checkout. The iOS adapter uses normalized database keys, a profile language filter for morphology, and a glossary source kind.

## Storage and lookup

- Format 3 ZIP import, profile membership, dictionary enablement and order, and saved definitions and reviews continue to use the existing library. Schema version 10 adds explicit spellings keyed by dictionary, term, and reading. Dictionary replacement updates these records in the same transaction as the imported definitions. The existing saved word fields and identifiers retain their storage format.
- The auxiliary SQLite cache has a common exact index and a separate index for each selected downloadable rules revision. Startup, imports, and rules or profile changes schedule background transactions of at most 256 definitions each. The cursor survives cancellation and relaunch. Definition deletion cascades to cached keys, and reuse of a SQLite row ID rewinds the cursor. Exact matching remains available during rules indexing. Older revisions within that language's downloaded index are reclaimed in small batches after the new index is complete.
- The independent engine queries bounded batches from a single SQLite read snapshot. It uses enabled dictionaries whose app source language or profile assignment has primary language English, Japanese, Korean, or Chinese. Source title and reading travel with each definition, and homonyms with distinct readings or glosses remain selectable. Dictionary assignment and order are applied from the current profile.
- **Exact matches only** is the default. Morphology requires both a downloaded English, Japanese or Korean pack and an explicit language selection in the profile. Chinese longest matching and explicit spelling aliases are available without a pack. A previously selected language stays selected across upgrades. Until its independent rules are installed and indexed, searches use exact matching.
- The existing search supplies the full result when source context is absent, indexing is incomplete, an independent lookup fails, or there is no independent hit. Otherwise, independent definitions come first and the existing exact lookup supplies remaining definitions by row ID across pages. Installed legacy packs are outside all search paths, including when the index is preparing. This keeps unassigned and unsupported dictionaries available. The adapter uses the archive's flattened gloss and reading. The format 3 path does not infer part of speech, linked dictionary references, frequency, or attachments from that text.

## Explicit alternate spellings

A format 3 author can opt in by putting `browlingoAliases` in `index.json`. Each record uses an exact term and its exact reading from the same archive. Use an empty reading only for a row whose reading is empty. An invalid or unmatched record rolls back the import. Ordinary format 3 archives continue to import as before. The app does not generate unlisted simplified or traditional forms.

```json
{
  "title": "Example Dictionary",
  "revision": "1",
  "format": 3,
  "sourceLanguage": "zh-Hans",
  "browlingoAliases": [
    {"term": "图书馆", "reading": "tu2 shu1 guan3", "aliases": ["圖書館"]}
  ]
}
```

## Reader positions

| Entry | Source and display |
| --- | --- |
| Browser, EPUB and Mokuro | Tap context is a bounded UTF-16 window in the exact hit text node. The returned segments paint only when the node, its text, and its tap and reading revisions still match. Ruby annotation text and cross-node phrases stay outside that mapping. |
| PDF text | The tap starts at PDFKit's verified glyph position. A returned range paints only when PDFKit and the extracted UTF-16 text agree on its text and single-line geometry. The existing hit selection remains available when the larger range cannot be confirmed. |
| PDF OCR | The engine receives the recognized line and a per-recognition unit ID. A returned range maps to existing Vision boxes when complete words and their intervening whitespace account for the range. Otherwise the existing tapped box is retained. |
| PDF transcript and subtitles | A paragraph or cue provides the UTF-16 source. Subtitle highlighting is limited to whole rendered word labels covered by the returned range in the tapped cue view. Track replacement updates the document ID. |
| Glossary and lookup field | The glossary supplies the tapped UTF-16 position and the field supplies the text entered. The lookup card uses the original matched text and retains its existing save and back actions. |

## Verification on the existing iOS entry points

The project keeps `Scripts/ci-ios.sh build` and the existing browser, study and library UI shards. The added XCTest methods belong to `BrowlingoTests`. They cover format 3 explicit spellings, replacement and saved word persistence, profile ranking and fallback pagination, the exact/inflected mode, original English/Japanese/Korean ranges, and PDFKit geometry for repeated text.

Use the existing Browser lookup, EPUB/Mokuro, PDF/OCR and subtitle test paths for device reproduction. Choose a profile with the relevant dictionaries enabled, exercise exact mode, then select the target inflection language. Include `world’s`, `she’d`, `became`, `spilled the beans`, `逃げなかった` and decomposed `걸었어요`. In the Chinese fixture, tap `錶` in `去鐘錶店取表`, verify the longer explicit spelling and its source above the shorter `錶店`, and verify the second homonym by inputting `钟表店`. Repeat after dictionary replacement and confirm the saved card still opens. For a repeated word, verify the second occurrence alone is painted. Change a chapter, a PDF page, or a subtitle track during a pending lookup and check that the previous result is dismissed. Exercise the same app paths with the device offline. The existing unsigned build entry is `Scripts/build-unsigned-iphone.sh`. Its release check validates the independent distribution manifest and rejects language packs in the release bundle. The fixture, code-signing and executable checks still apply.

To measure user-facing latency, record a device video that shows the tap or field submission and the first frame in which a definition can be selected or saved. Confirm that the first interaction succeeds. Measure from those frames, with the recording frame rate reported. Use the same device and OS, dictionary content and profile order, and base and candidate release builds. Record at least 20 attempts per route and report median and p95 separately for first use, warm lookups, and while indexing. Record import completion and cache completion separately. An index query or isolated engine timing does not include gesture handling, recognition, the WebKit bridge, or rendering.

Windows verification covers the JavaScript tests, the SQLite statements, fixture integrity, the CI shard manifest, and release resource validation with a synthetic bundle. The migration's release check validates independent distribution bytes and rejects legacy or independent language data embedded in the app. Xcode builds and XCTest execution, physical iOS behavior, practical dictionary coverage, unsigned IPA creation, and tap-to-select latency remain to be verified.

Before a main release, validate the candidate catalog with the existing release checker and use the existing UI test's offline transport for the download, selection and relaunch flow. The test supplies the exact candidate bytes without changing the production URL. If the owner has already made the candidate available at a review commit, a separate HTTPS check can fetch the raw catalog and each digest-named asset at that commit and compare their byte counts and SHA-256 hashes. Verify the production main URLs once the owner publishes those same bytes. The standard iOS scripts require no alternate endpoint.

## iOS simulator lookup measurement

The Debug XCTest `LibraryTests/testMeasureIntegratedDictionaryLookup` runs in the existing iPhone 17 unit job, `bash Scripts/ci-ios.sh build`. Run only the measurement on a Mac with the same Xcode and iOS 26.5 runtime as follows. Retain the Xcode version, host architecture, and exact Swift app commit with the results.

```sh
xcodebuild -version
uname -m
git rev-parse HEAD
xcodebuild -project Browlingo.xcodeproj -scheme Browlingo -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5' \
  -parallel-testing-enabled NO -resultBundlePath DictionaryPerformance.xcresult \
  CODE_SIGNING_ALLOWED=NO \
  -only-testing:BrowlingoTests/LibraryTests/testMeasureIntegratedDictionaryLookup test
xcrun xcresulttool export attachments --path DictionaryPerformance.xcresult --output-path DictionaryPerformanceAttachments
```

The test creates three independently generated format 3 ZIPs with four banks of 850 rows each, for 10,200 definitions total. The generated archives are temporary and construction is outside the timing windows. The test uses the app's ZIP import, exact SQLite batch index followed by the installed English rules' batch index, and the same first-page lookup and saved-deck read used by the lookup card. The English pack is loaded from the existing verified test resource. Every lookup checks the top headword, dictionary order, and original UTF-16 selection.

- Import elapsed is recorded per dictionary. Exact and English index elapsed are recorded separately for one fresh database. The index times cover the real batch commits and actor calls, with the app's 15 ms background scheduling delay excluded.
- The 24 cold-connection queries each reopen the already indexed database and include connection setup. The 96 warm queries reuse one primed connection. OS file caches and the process are shared. This separates indexed first access from index construction and says nothing about an app cold launch.
- Query elapsed starts at the original UTF-16 input and ends when the first page, mapped range, and saved-deck data are available to the caller. The report includes raw nanoseconds and nearest-rank p50 and p95. Correctness is asserted without a timing threshold.
- Memory reports the Darwin process lifetime peak resident set before import and after all measurements, and their difference when available. A zero difference can reflect an earlier, higher peak. This is a process-wide high-water delta and cannot assign a peak to an individual phase.

Read the `BROWLINGO_DICTIONARY_PERFORMANCE` line in the unit job's `test.log` or the `dictionary-performance.json` attachment in the result bundle. The existing run for `87e4f4d` contains suite times and correctness results. This test is needed to obtain the per-path measurements. The simulator sample excludes gesture delivery, rendering, and time until a person can select or save a result. It supplies no physical-device measurements or cross-product comparison.

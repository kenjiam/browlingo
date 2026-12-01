# Browlingo

Browlingo is a native iOS browser for looking up words while reading. It uses SwiftUI, Apple’s Liquid Glass controls, and WebKit. Imported dictionaries and saved definitions are stored on the device.

## Run on an iPhone simulator

Use Xcode 26.5 with the iOS 26.5 simulator runtime. Open `Browlingo.xcodeproj`, choose the shared **Browlingo** scheme and **iPhone 17**, then run the app. The deployment target is iOS 26.0.

1. In **Dictionaries**, choose **Import ZIP** and select a Yomitan format 3 dictionary in Files.
2. Open an HTTP or HTTPS address or submit search keywords in **Browser**. The mode button switches between **Browsing Mode** and **Reading Mode**.
3. In Reading Mode, tap a word to look it up. Tap twice on the same link within about half a second to follow it. In Browsing Mode, a single tap follows a link.
4. Tap the bookmark next to a definition to add it to the selected deck. Use **Save to** in the popup to change the destination.

## Review saved words

Open **Learning** to create or select a deck and see its due cards. Existing saved words appear in **General**. Choose **Review now**, recall the meaning, and tap **Show answer** to check it. Rate the recall **Again**, **Hard**, **Good**, or **Easy** to schedule the next review. New cards are due as soon as you save them. Review dates, deck selection and saved definitions persist on the device.

## Study profiles

Create or switch profiles in **Profiles**. Each profile keeps its own dictionaries, search preferences, decks and review schedule. **Default** keeps your original dictionaries and Learning state after an update. A new profile has an empty **General** deck and lets you enable any dictionaries already imported on the device.

In **Dictionaries**, turn dictionaries on or off and use the arrows to set their lookup priority. A new import is enabled for the current profile and appears at the end of each profile’s list. Reimporting updates the shared dictionary and keeps each profile’s settings.

Choose Google, Naver or Baidu in **Profiles**. Google supports a results-language filter. Naver and Baidu use the provider’s defaults. The browser opens addresses directly and sends submitted keywords to the selected engine.

## Page tools and Reading List

In **Browser**, open **Page tools** to view **Page Analysis** or **Reading List**. In Reading Mode the same menu turns **Word Highlights** on or off. The legend shows the three saved-word states with different line patterns. Highlighting starts off and is drawn by the app over the web view. The visited page receives no learning-state styles, markup, or storage entries.

Page Analysis estimates the share of rendered word occurrences marked known by review, including repeats and below-the-fold prose. The total includes learning, saved but unreviewed and untracked occurrences. Untracked words may already be familiar. A word is known by review when at least one card for it in the active profile has a most recent rating of Good or Easy and a scheduled interval of at least seven days. A previously reviewed card that falls short of that rule counts as learning. Cards saved before review ratings were recorded will qualify after a new eligible review. Difficulty uses known words plus half of learning words, with Easy at 90% or higher, Moderate at 70% or higher, and Hard below 70%. It estimates familiarity with the page.

Use **Save page** in the toolbar to keep an HTTP or HTTPS page in your active profile. Browlingo stores its title, address and save date, plus the estimated known coverage at that moment when available. Partial samples are labeled. Saving a page again keeps the original snapshot. Remove a page from **Reading List** to take a fresh snapshot later. Opening a saved entry loads its address directly without a search request. Saved pages and estimates are local.

Analysis works on rendered main-document text, with limits of 12,000 nodes, 120,000 UTF-16 units and 15,000 word occurrences. It skips navigation, forms, editable content, hidden text and embedded frames. The app reports empty, unavailable and partial results separately. Highlighting samples up to 2,000 text ranges and displays up to 240 visible boxes. It can omit text with complex clipping or transforms, and it hides during zoom or when the native content viewport and page coordinates cannot be aligned. Hit testing can miss visually opaque overlays that ignore pointer events. Page or profile limits may reduce a sample. Page analysis and highlighting use review history from the active profile only.

## Dictionary compatibility

- Import supports ZIP archives with `index.json` and one or more `term_bank_N.json` files at the archive root. Selected files use stored or DEFLATE compression. The importer accepts sparse positive bank numbers and reads banks in numeric order.
- Text, typed text and supported structured content are displayed as plain text. The importer decompresses only the index and term banks and never extracts files to disk. Selected entries have bounded sizes and verified checksums. A failed import rolls back the entire change.
- Search matches normalized headwords or readings. Reading Mode tries longer Japanese spans around the tap and prefers an exact match for the same span. Headword matches precede reading matches, and your profile’s enabled dictionary order sets priority within each group. Saved definitions retain their original text.
- Each ZIP can be up to 256 MiB. The index can be up to 1 MiB, each bank up to 32 MiB, and the combined expanded data up to 384 MiB. The importer accepts up to 1,024 banks and 1.5 million term rows. Each entry keeps up to 12,000 bytes of glossary text.
- ZIP64, split or encrypted ZIPs, formats 1 and 2, embedded media, styled glossaries and dictionary links, and frequency and pitch metadata are outside the current scope. Taps in embedded frames and non-web link schemes are outside the browser’s current scope.

Dictionary format references are the published [index schema](https://github.com/yomidevs/yomitan/blob/master/ext/data/schemas/dictionary-index-schema.json) and [term bank v3 schema](https://github.com/yomidevs/yomitan/blob/master/ext/data/schemas/dictionary-term-bank-v3-schema.json). The importer and fixtures were written independently.

### Inflected forms and language packs

Exact lookup works by default. To enable inflected lookup, open **Profiles → Language packs**, download Japanese or English, and select it under **Inflected lookup** in the current profile. Packs contain language rules. Import dictionaries separately for definitions. An installed pack works offline, including after relaunch. Updates are checked deliberately. If an update fails, the installed version stays available. Packs can be removed from the same screen.

The selected pack applies only to enabled dictionaries for that language. Browlingo uses the dictionary’s declared term language. For dictionaries without a declaration, use **Term language** on the Dictionaries tab to assign it in the current profile. Exact matches remain available across all enabled dictionaries. A proposed lemma requires a compatible term-bank class, or compatible definition tags when the rules field is empty.

Japanese supports common verb and i-adjective forms, including 食べなかった → 食べる and 行った → 行く, plus some progressive, passive and causative chains. English supports common verbs and plurals, including went → go, running → run and children → child. Ambiguous forms can match more than one entry. Japanese tap recovery is limited to a bounded span within one text node. Entries without usable class metadata still support exact lookup.

Older builds that saved Japanese class bits can reuse them after you enable the Japanese pack and assign unlabeled dictionaries. Dictionaries from builds that discarded class metadata need reimporting for inflected lookup. Existing dictionary settings, saved definitions and review schedules are retained. Pack requests contain a fixed catalog or asset path. Lookup terms and page text stay on the device.

The Swift evaluator and rule assets were authored independently. [Pack format and publication](LanguagePacks/README.md) · [Yomitan’s documented lookup behavior](https://github.com/yomidevs/yomitan/blob/master/docs/development/language-features.md) · [Japan Foundation grammar notes](https://marugoto.jpf.go.jp/assets/docs/teacher/resource/elementary2_c/elementary2_competences_teachers_notes.pdf) · [Cambridge English noun forms](https://dictionary.cambridge.org/us/grammar/british-grammar/nouns-form)

## Tests

In Xcode, choose **Product → Test**. To reproduce CI on macOS with Xcode 26.5 selected, run:

```sh
bash Scripts/ci-ios.sh
```

The GitHub Actions workflow builds Release, checks that the app bundle excludes packs and fixtures, and runs unit and UI tests on an iPhone 17 with iOS 26.5. The simulator tests use local fixtures for pack delivery and exercise Japanese and English lookups, including offline relaunch. The `browlingo-ios` artifact includes logs, the `.xcresult` and named PNGs under `run.*/screenshots/` for pack management and each lookup example. The UI tests use a Debug-only import button that calls the same importer as the Files picker.

Run the reading and page analysis tests with Node:

```sh
node --test Tests/Reading.test.cjs Tests/PageAnalysis.test.cjs
```

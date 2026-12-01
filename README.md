# Browlingo

Browlingo is a native iOS browser for looking up words while reading. It uses SwiftUI, Apple’s Liquid Glass controls, and WebKit. Imported dictionaries and saved definitions are stored on the device.

## Run on an iPhone simulator

Use Xcode 26.5 with the iOS 26.5 simulator runtime. Open `Browlingo.xcodeproj`, choose the shared **Browlingo** scheme and **iPhone 17**, then run the app. The deployment target is iOS 26.0.

1. In **Dictionaries**, choose **Import ZIP** and select a Yomitan format 3 dictionary in Files.
2. Open an HTTP or HTTPS address in **Browser**. The mode button switches between **Browsing Mode** and **Reading Mode**.
3. In Reading Mode, tap a word to look it up. Tap twice on the same link within about half a second to follow it. In Browsing Mode, a single tap follows a link.
4. Tap the bookmark next to a definition to add it to the selected deck. Use **Save to** in the popup to change the destination.

## Review saved words

Open **Learning** to create or select a deck and see its due cards. Existing saved words appear in **General**. Choose **Review now**, recall the meaning, and tap **Show answer** to check it. Rate the recall **Again**, **Hard**, **Good**, or **Easy** to schedule the next review. New cards are due as soon as you save them. Review dates, deck selection and saved definitions persist on the device.

## Dictionary compatibility

- Import supports ZIP archives with `index.json` and one or more `term_bank_N.json` files at the archive root. Selected files use stored or DEFLATE compression. The importer accepts sparse positive bank numbers and reads banks in numeric order.
- Text, typed text and supported structured content are displayed as plain text. The importer decompresses only the index and term banks and never extracts files to disk. Selected entries have bounded sizes and verified checksums. A failed import rolls back the entire change.
- Search matches normalized headwords or readings. Reading Mode uses word boundaries and tries longer Japanese candidates before shorter ones. Multiple dictionaries can coexist. Headword matches precede reading matches, and older imports have priority within each group. Reimporting the same title updates that dictionary. Saved definitions retain their original text.
- Each ZIP can be up to 256 MiB. The index can be up to 1 MiB, each bank up to 32 MiB, and the combined expanded data up to 384 MiB. The importer accepts up to 1,024 banks and 1.5 million term rows. Each entry keeps up to 12,000 bytes of glossary text.
- ZIP64, split or encrypted ZIPs, formats 1 and 2, embedded media, styled glossaries and dictionary links, frequency and pitch metadata, and deinflection are outside the current scope. Dictionary ordering follows import order. Taps in embedded frames and non-web link schemes are outside the browser’s current scope. Profile management, highlighting, page analysis and reading lists are future work.

Dictionary format references are the published [index schema](https://github.com/yomidevs/yomitan/blob/master/ext/data/schemas/dictionary-index-schema.json) and [term bank v3 schema](https://github.com/yomidevs/yomitan/blob/master/ext/data/schemas/dictionary-term-bank-v3-schema.json). The importer and fixtures were written independently.

## Tests

In Xcode, choose **Product → Test**. To reproduce CI on macOS with Xcode 26.5 selected, run:

```sh
bash Scripts/ci-ios.sh
```

The GitHub Actions workflow runs on pushes, pull requests and manual dispatch. It builds Release, verifies the Release bundle excludes test fixtures, and runs unit and UI tests on an iPhone 17 with iOS 26.5. Tests use local fixtures to check dictionary import, link gestures, saving to a deck, review and relaunch persistence. The `browlingo-ios` artifact includes logs, the `.xcresult` and named PNGs under `run.*/screenshots/`, including the deck list and both sides of a review card. The UI tests use a Debug-only import button that calls the same importer as the Files picker.

The reading script has additional portable tests:

```sh
node --test Tests/Reading.test.cjs
```

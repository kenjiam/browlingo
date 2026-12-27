# Browlingo

Browlingo is a native iOS browser for looking up words while reading. It uses SwiftUI, Apple’s Liquid Glass controls, and WebKit. Imported dictionaries and saved definitions are stored on the device.

## Run on an iPhone simulator

Use Xcode 26.5 with the iOS 26.5 simulator runtime. Open `Browlingo.xcodeproj`, choose the shared **Browlingo** scheme and **iPhone 17**, then run the app. The deployment target is iOS 26.0.

1. Choose **Settings → Import Dictionary…** and select a Yomitan format 3 dictionary in Files.
2. Open an HTTP or HTTPS address or submit search keywords in **Browser**. Use **…** to switch between **Browsing Mode** and **Reading Mode**.
3. In Reading Mode, tap a word to look it up. Tap twice on the same link within about half a second to follow it. In Browsing Mode, a single tap follows a link.
4. Tap the bookmark next to a definition to add it to the selected deck. Use **Save to** in the popup to change the destination.

## Browser, Library, Learning and Settings

The Browser puts back and forward, the address field and the **…** menu on one row. Swipe down on the address field to manage tabs, or open **… → Tabs**. Use **…** for bookmarks, history, Reading List, Page Analysis, and the Reading Mode controls. Bookmarks and history hold up to 200 addresses each. Open up to 12 normal tabs and 12 private tabs per profile. Normal tabs reopen their last pages after relaunch. Back and forward lists are available while a tab stays open in the current session.

Use **… → Share Page** to send the current page address through the iOS share sheet or copy its link. This works in a private tab when you explicitly choose to share. The command is available once a web page has loaded.

Tabs, bookmarks and history are stored on the device per study profile. WebKit uses a profile-specific website data store. Private tabs use a separate in-memory store and do not write their visits or addresses to history, tabs, bookmarks or Reading List. The private store is discarded when the last private tab closes or the profile changes. An explicit **Save word** still writes the dictionary definition to the selected study deck. Search providers and sites receive ordinary navigation requests.

In a normal Browser tab, **Save word** in Reading Mode keeps a short excerpt around the tap when there is useful visible context. The card can also include the page title as a plain-text label. A save from a private tab contains only the dictionary entry. The excerpt is captured from text already available at the tap and stored on-device with that card when you save it.

Watch YouTube through Browser with its normal site controls. Automatic caption lookup is unavailable under the supported access model. To check a word you heard or read, enter it in **… → Look Up Word** for an on-device dictionary check. Library’s video reader supports local videos and direct HTTPS media paired with files you provide. [YouTube Terms of Service](https://www.youtube.com/t/terms)

## Read EPUB or Mokuro offline

Open **Library → EPUB & Mokuro → Open Files**. Select a DRM-free EPUB 2 or EPUB 3 file. The reader follows the book’s spine order and supports reflowable XHTML text, local stylesheets, static PNG/JPEG/WebP/GIF images and unencrypted WOFF/WOFF2 fonts. Use **Previous page** and **Next page**, or swipe horizontally at normal zoom when the content fits the screen width. Use **Reading direction** to choose left to right or right to left for that file. Double-tap a link to another included chapter. Books with DRM or no supported chapters show a message. Interactive content, fixed-layout rendering, SVG, audio, video, publisher scripts and remote resources are outside this reader’s scope.

For Mokuro, select the folder containing one **.mokuro** file and its companion images. With a separately stored **.mokuro** file, open it first, then choose the folder containing the images. Relative image paths are resolved inside the selected folder. The reader also checks a same-named subfolder. It keeps the original bitmap and positions selectable OCR text over it, including vertical Japanese. Lookup uses the supplied OCR text, so missing or misaligned OCR can affect taps. This feature reads OCR results produced elsewhere and uses rectangular text blocks. It does not include an OCR engine.

Tap a word to use the current profile’s dictionaries. Save a definition to a deck to review it in **Learning**. Use the highlighter button in **Library** to mark saved, learning and known words. It shares the browser’s review rules and draws over EPUB text or the Mokuro OCR text boxes that WebKit can align. Scroll, zoom, complex layout and missing OCR can affect what is highlighted. Browser Page Analysis and Reading List apply to web pages.

After relaunch, open **Library → EPUB & Mokuro → Resume** to reopen the current profile’s most recent bookmarked publication. An unchanged EPUB can reopen at the saved text location within its chapter. If the text location is unavailable or no longer matches, as with older saved entries or a changed EPUB file, the reader starts at the beginning of the chapter it opens. Mokuro resumes at the saved manga page. Browlingo saves reading positions and Files bookmarks and reopens the originals on demand. It stores no publication copy. If Files revokes access, the file or folder is unavailable, or the provider cannot save a bookmark, open the originals again through Files to start at the first page.

The importer caps input and expanded publication data at 96 MiB each, images at 16 MiB and 32 million pixels, and Mokuro OCR JSON at 8 MiB and 600 pages. It rejects paths that escape the chosen folder, unsafe ZIP members and XML entity declarations. EPUB ZIP members are read in memory. WebKit runs Browlingo’s tap handler in its own script world and blocks publication navigation and resources outside the local reader.

The EPUB reader follows the [EPUB 3.3 publication format](https://www.w3.org/TR/epub-33/) and [EPUB reading systems specification](https://www.w3.org/TR/epub-rs-33/). Mokuro support follows the [publicly described OCR and image workflow](https://pypi.org/project/mokuro/) and independently authored sample data. The implementations and test publications were written for Browlingo.

## Review saved words

When a card has an original excerpt, **Show answer** reveals it below the definition. Older cards and cards saved without useful context display the definition as usual. EPUB text, subtitles, standalone transcripts, and PDF **Page text** use the same excerpt behavior. Direct PDF taps can keep context from a verified text line or a single recognized OCR line. Mokuro taps currently save the dictionary entry.

Open **Learning** to create or select a deck and see its due cards. New decks require one front language. Definitions on the back can use any language. Existing decks and scheduled reviews remain available. Assign a front language to older unassigned decks in Learning or when first saving a word. Choose **Review now**, recall the meaning, and tap **Show answer** to check it. Rate the recall **Again**, **Hard**, **Good**, or **Easy** to schedule the next review. New cards are due as soon as you save them. Review dates, deck selection and saved definitions persist on the device. Open **Words** to browse the selected deck. Choose English A–Z, Japanese 五十音 or Chinese Pinyin with **Index language**. The choice is per profile and independent of web search and inflection settings. Tap or drag the right-side index to jump. VoiceOver can adjust the index between populated groups. Japanese uses the reading stored on each card or a kana headword, so two readings of the same word can appear in different groups. Indexing does not depend on a dictionary title. Chinese uses the stored reading when available and otherwise transliterates on device. Entries without a usable index key appear under **#**.

### Import study text from Files

Save a UTF-8 tab-separated `.txt` or `.tsv` file on your iPhone through Files. In **Learning → Import text**, pick the file, select an existing deck with a front language, and map the word, definition and optional original sentence. Check the two-note preview and any skipped rows, then tap **Import**. Each imported note becomes a card due now. From desktop Anki, choose **Notes in Plain Text** and export one note type at a time. [Anki text export](https://docs.ankiweb.net/exporting.html)

Files can contain up to 2 MiB, 5,000 rows, 64 columns and 16 KiB of UTF-8 text per cell. The first data row is a note. Quoted fields can include tabs, newlines and doubled quotation marks. Leading `#separator:tab`, `#html:true` or `#html:false`, and the 1-based `#guid column:N`, `#notetype column:N`, `#deck column:N` and `#tags column:N` directives are recognized. Note type, source deck and tags are excluded from the study fields. Browlingo reduces declared markup to plain text and handles numeric and common named character references. It imports no media, deck packages or schedules. [Anki text format](https://docs.ankiweb.net/importing/text-files.html)

Repeated imports into a deck skip matching GUIDs and preserve the existing cards and reviews. When the GUID is absent or empty, Browlingo compares the exact mapped word, definition and sentence after plain-text conversion. Changing that text or the mapping can create a new card. Separate GUIDs can share the same word.

## Study profiles

In the **Profile** section at the top of **Settings**, use **Current Profile** to switch profiles. Open **Manage Profiles** to create or rename a profile. The active choice persists across launches. **Default** keeps your original dictionary assignments and Learning state after an update. A new profile can enable dictionaries already on the device and access the shared collection of decks.

In **Dictionary assignments**, turn dictionaries on or off and use the arrows to set their lookup priority for the current profile. For a dictionary that does not declare a term language, choose one here if needed for inflected lookup. **Installed Dictionaries** manages the shared dictionary files for the device. A new import is enabled for the current profile and appears at the end of each profile’s list. Reimporting updates the shared dictionary and keeps each profile’s settings.

Choose Google, Naver or Baidu under **Web search**. Google supports a results-language filter. Naver and Baidu use the provider’s defaults. **Search by Language** lets you register shared language-and-engine options and enable one per language for the current profile. All options can be off. Browlingo checks keyword language on-device after distinguishing a URL from a search. A confident match uses the enabled option for that tag or its base language. Short, mixed or uncertain queries use the profile default. Only the search provider receives submitted keywords. Results-language filters are available for Google. **Inflected lookup** selects the shared language pack to use for the current profile. **Word index** sets the same per-profile language as **Learning → Words → Index language**.

**Learning** groups all decks by direct link to the current profile, matching study language, then other decks. Use **Related Decks Only** to hide the final group, or sort within each group. Opening a deck keeps the current profile. Cards and progress belong to the deck. Use **Manage Deck** to link or unlink it for this profile. Removing a link keeps the deck and progress. Deleting the deck removes it from the shared collection. Page Analysis and highlights use only directly linked decks. Reading List, normal browser tabs, history, bookmarks and the most recent EPUB or Mokuro resume position remain profile-specific. The app shares installed dictionaries and language pack files across profiles. Reading Mode and word highlighting controls apply to the current browser or reader session.

## Inline translation

In Reading Mode, use **… → Translation → Translate Selection** after selecting text on the page, or choose **Translate Page**. Pick a target language from the system language, app display language and languages from current or past dictionaries supported by Apple. In **Settings → Translation Settings**, choose the default display separately for page and selection translation and opt in to automatic page translation for each study language or for other languages as a group. The app detects the page language on-device. Automatic translation starts only when the sample identifies a language confidently and there is a target for it.

In **Original and Translation**, each translated paragraph or comparable text block appears directly below its source. A paragraph goes to the translator as one unit, including linked and emphasized text. Translations stay inside their own list item or table cell and follow the page’s light or dark colors. The original remains available for Reading Mode dictionary taps and link navigation. **… → Translation → Restore Original** removes the temporary translation. You can change the current display in the same menu. Restore the original before translating a different scope.

**Translation Only** replaces the visible text of eligible plain blocks. For selections, only the selected text is eligible. If hiding the original would hide a link or separately formatted text, Browlingo keeps that original visible and shows the translation below it. The bridge handles visible main-document text and scans up to 8,000 nodes, with a maximum of 320 units, 1,400 UTF-16 units per block, and 30,000 per request. It skips code, controls, editable content, embedded frames, protected video pages, and layouts where inserting a separate block could disrupt the page. Stale responses are discarded, and edits to a displayed source block remove its translation. Restore and translate again to include newly loaded content.

Apple Translation processes the text on-device. When a supported language pair needs data, use **Download Language Data** and respond to the Apple prompt. These models are shared by the OS. You can return to reading while the OS proceeds where supported. Dictionary import may suggest a missing pair under **Translation Settings**. The iPhone simulator uses a separate synthetic translator to exercise the inline UI and reading gestures.

With Playwright WebKit installed separately, run `node Tests/TranslatePage.webkit.cjs` to exercise the same HTML fixture with touch input in light and dark modes. Set `BROWLINGO_WEBKIT_SCREENSHOTS` to an output directory to save browser-only fixture images.

## Page tools and Reading List

In **Browser**, open **Page tools** to view **Page Analysis** or **Reading List**. In Reading Mode the same menu turns **Word Highlights** on or off. The legend shows the three saved-word states with different line patterns. Highlighting starts off and is drawn by the app over the web view. The visited page receives no learning-state styles, markup, or storage entries.

Page Analysis estimates the share of rendered word occurrences marked known by review, including repeats and below-the-fold prose. The total includes learning, saved but unreviewed and untracked occurrences. Untracked words may already be familiar. A word is known by review when at least one card for it in the active profile has a most recent rating of Good or Easy and a scheduled interval of at least seven days. A previously reviewed card that falls short of that rule counts as learning. Cards saved before review ratings were recorded will qualify after a new eligible review. Difficulty uses known words plus half of learning words, with Easy at 90% or higher, Moderate at 70% or higher, and Hard below 70%. It estimates familiarity with the page.

Use **Save page** in the toolbar to keep an HTTP or HTTPS page in your active profile. Browlingo stores its title, address and save date, plus the estimated known coverage at that moment when available. Partial samples are labeled. Saving a page again keeps the original snapshot. Remove a page from **Reading List** to take a fresh snapshot later. Opening a saved entry loads its address directly without a search request. Saved pages and estimates are local.

Analysis works on rendered main-document text, with limits of 12,000 nodes, 120,000 UTF-16 units and 15,000 word occurrences. It skips navigation, forms, editable content, hidden text and embedded frames. The app reports empty, unavailable and partial results separately. Highlighting samples up to 2,000 text ranges and displays up to 240 visible boxes. It can omit text with complex clipping or transforms, and it hides during zoom or when the native content viewport and page coordinates cannot be aligned. Hit testing can miss visually opaque overlays that ignore pointer events. Page or profile limits may reduce a sample. Page analysis and highlighting use review history from the active profile only.

## PDF and subtitle readers

Open **Library → PDF Reader** to choose a PDF in Files. Tap a word on a text page to look it up. **Page text** offers the same lookup through accessible word buttons. The page shows saved words from the active profile. For an image-only page, tap **Recognize this page** to run Apple Vision on-device, then tap a recognized word on the page or in **Page text**. The app leaves the PDF unchanged and cancels recognition when you change pages or leave the reader. Locked PDFs are unsupported. Files are limited to 96 MiB and 2,000 pages. OCR processes one page at a time and limits the raster to 2,400 pixels on its longest side and the result to 600 words. Poor scans, unusual layouts and some languages may yield partial results.

Open **Library → Video & Subtitles** to choose a video in Files or use **Open HTTPS Video** for a direct AVPlayer-compatible media or HLS URL. Import a UTF-8 SRT or WebVTT file you have permission to use. **Current subtitles** follow playback. Tap a transcript timestamp to seek or tap a word to pause and look it up. Subtitle layout and formatting are reduced to readable text. The reader accepts up to 2 MiB and 5,000 cues, and displays up to four overlapping cues at once. A UTF-8 TXT file is available as a standalone transcript. PDF files, OCR text and imported subtitle text are processed locally, including dictionary lookup and saving definitions to the selected Learning deck. The remote media host receives playback requests when you open its URL.

For a standalone transcript, import a UTF-8 SRT, WebVTT or TXT file in **Library → Video & Subtitles**. Standalone transcripts support word lookup without playback synchronization.

## Dictionary compatibility

- Import supports ZIP archives with `index.json` and one or more `term_bank_N.json` files at the archive root. Selected files use stored or DEFLATE compression. The importer accepts sparse positive bank numbers and reads banks in numeric order.
- Text, typed text and supported structured content are displayed as plain text. The importer decompresses only the index and term banks and never extracts files to disk. Selected entries have bounded sizes and verified checksums. A failed import rolls back the entire change.
- Search matches normalized headwords or readings. Reading Mode tries longer Japanese spans around the tap and prefers an exact match for the same span. Headword matches precede reading matches, and your profile’s enabled dictionary order sets priority within each group. Saved definitions retain their original text.
- Each ZIP can be up to 256 MiB. The index can be up to 1 MiB, each bank up to 32 MiB, and the combined expanded data up to 384 MiB. The importer accepts up to 1,024 banks and 1.5 million term rows. Each entry keeps up to 12,000 bytes of glossary text.
- ZIP64, split or encrypted ZIPs, formats 1 and 2, embedded media, styled glossaries and dictionary links, and frequency and pitch metadata are outside the current scope. Taps in embedded frames and non-web link schemes are outside the browser’s current scope.

Dictionary format references are the published [index schema](https://github.com/yomidevs/yomitan/blob/master/ext/data/schemas/dictionary-index-schema.json) and [term bank v3 schema](https://github.com/yomidevs/yomitan/blob/master/ext/data/schemas/dictionary-term-bank-v3-schema.json). The importer and fixtures were written independently.

### Inflected forms and language packs

Exact lookup works by default. For inflected lookup, open **Settings → Language packs**, download English, Japanese, or Korean, and select it under **Inflected lookup** in the current profile. An installed pack works offline after its index is prepared. Updates are checked deliberately. A failed update keeps the verified installed pack. Removing the rules returns profiles using that language to exact lookup until a pack is reinstalled. [Independent pack distribution](IndependentLanguagePacks/README.md)

In Browser Reading Mode, tap a word to open a short definition preview beside its line. Use **Show all definitions** for the full text and examples the imported dictionary provides. Tap a word in a definition to look it up and use **Previous lookup** to return. The view loads more results when requested.

The selected pack applies only to enabled dictionaries for that language. Browlingo reads the optional term and definition language metadata from imported dictionaries. **Settings → Dictionary Assignments** lets you assign a language where metadata is missing, and **Settings → Study Languages** lists the term languages of enabled dictionaries.

The independently authored packs cover selected forms, including English *went* → *go* and *became* → *become*, Japanese *食べなかった* → *食べる*, and Korean *걸었어요* → *걷다*. Ambiguous forms can match more than one entry. Chinese longest matching and explicitly declared alternate spellings work with the common exact engine. Existing dictionaries, saved words, profile choices and review schedules are retained during the migration.

Pack requests use fixed catalog and asset paths. Lookup terms and page text stay on the device. [Independent pack provenance and versions](IndependentLanguagePacks/README.md)

## Install on iPhone

Download the unsigned physical-iPhone IPA from GitHub Actions and sign it locally with a free Apple Account. [Windows installation guide](SIDELOAD.md)

## Tests

In Xcode, choose **Product → Test**. To reproduce CI on macOS with Xcode 26.5 selected, run:

```sh
bash Scripts/ci-ios.sh
```

The GitHub Actions workflow builds Release, checks that the app bundle excludes packs and fixtures, and runs unit and UI tests on an iPhone 17 with iOS 26.5. The simulator tests use local fixtures for pack delivery, Japanese and English lookups, and media imports. Debug-only buttons use the same import paths as the Files pickers. Release and unit tests run alongside three independent UI jobs for the browser, study settings and library. The workflow summary requires all four jobs to pass. Download `browlingo-ios-build` for Release and unit results. The `browlingo-ios-ui-browser`, `browlingo-ios-ui-study` and `browlingo-ios-ui-library` artifacts contain their logs, `.xcresult` files and verified named PNGs under `run.*/screenshots/`. A failed UI job still exports named PNGs from cases recorded as passing. Screenshots from failed cases are kept in the diagnostic attachments. Settings captures show the profile menu, the system dictionary file picker, profile search and dictionary preferences, and profile management. Reader scenes cover EPUB and vertical Mokuro lookup and highlights, PDF text selection, on-device OCR, synchronized subtitles and a standalone transcript. The EPUB UI test resumes its chapter after relaunch.

Run the reading and page analysis tests with Node:

```sh
node --test Tests/Reading.test.cjs Tests/PageAnalysis.test.cjs
```

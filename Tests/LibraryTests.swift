import Foundation
import SQLite3
import UIKit
import WebKit
import XCTest
@testable import Browlingo

final class LibraryTests: XCTestCase {
    func testDeckCountCatalogUsesLocalizedPluralRules() throws {
        func counts(in language: String) throws -> [String] {
            let directory = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: directory))
            return [0, 1, 2].map { count in
                String(localized: "\(count) cards", table: "DeckCounts", bundle: bundle,
                       locale: Locale(identifier: language))
            }
        }

        XCTAssertEqual(try counts(in: "en"), ["0 cards", "1 card", "2 cards"])
        XCTAssertEqual(try counts(in: "ja"), ["0枚", "1枚", "2枚"])
    }

    func testBrowserArchiveKeepsProfilesSeparateAndValidatesAddresses() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let primary = root.appending(path: "Browser-default.json")
        let other = root.appending(path: "Browser-test-profile.json")
        let tab = BrowserTab(id: UUID(), page: nil)
        var archive = BrowserArchive()
        archive.tabs = [tab]
        archive.selected = tab.id
        let url = try XCTUnwrap(URL(string: "https://example.invalid/reading"))
        let entry = try XCTUnwrap(BrowserEntry(url: url, title: " Reading "))
        XCTAssertTrue(archive.record(entry, in: tab.id))
        XCTAssertFalse(archive.record(entry, in: tab.id))
        archive.bookmarks = [entry]
        try archive.save(to: primary)

        let restored = try BrowserArchive.load(from: primary)
        XCTAssertEqual(restored.selected, tab.id)
        XCTAssertEqual(restored.tabs.first?.page?.name, "Reading")
        XCTAssertEqual(restored.history, [entry])
        XCTAssertEqual(restored.bookmarks, [entry])
        XCTAssertTrue(try BrowserArchive.load(from: other).tabs.isEmpty)
        XCTAssertNil(BrowserEntry(url: URL(fileURLWithPath: "/example"), title: "Local"))
        let credentialURL = try XCTUnwrap(URL(string: "https://example-user@example.invalid/reading"))
        XCTAssertNil(BrowserEntry(url: credentialURL, title: "Credential"))
    }

    func testRestoringATabUpdatesItsPageWithoutRecreatingHistory() throws {
        let tab = BrowserTab(id: UUID(), page: nil)
        let startURL = try XCTUnwrap(URL(string: "https://example.invalid/start"))
        let redirectURL = try XCTUnwrap(URL(string: "https://example.invalid/redirected"))
        let initial = try XCTUnwrap(BrowserEntry(url: startURL, title: "Start"))
        let redirected = try XCTUnwrap(BrowserEntry(url: redirectURL, title: "Redirected"))
        var archive = BrowserArchive()
        archive.tabs = [tab]
        XCTAssertTrue(archive.record(initial, in: tab.id))
        archive.history.removeAll()

        XCTAssertTrue(archive.record(redirected, in: tab.id, recordsHistory: false))
        XCTAssertEqual(archive.tabs.first?.page, redirected)
        XCTAssertTrue(archive.history.isEmpty)
        XCTAssertFalse(archive.record(redirected, in: tab.id, recordsHistory: false))
        XCTAssertTrue(archive.record(redirected, in: tab.id))
        XCTAssertEqual(archive.history, [redirected])
    }

    func testLateBrowserTitleUpdatesExistingHistoryWithoutRecreatingIt() throws {
        let firstTab = BrowserTab(id: UUID(), page: nil)
        let secondTab = BrowserTab(id: UUID(), page: nil)
        let firstURL = try XCTUnwrap(URL(string: "https://example.invalid/first"))
        let secondURL = try XCTUnwrap(URL(string: "https://example.invalid/second"))
        let untitled = try XCTUnwrap(BrowserEntry(url: firstURL, title: ""))
        let titled = try XCTUnwrap(BrowserEntry(url: firstURL, title: "First page"))
        let second = try XCTUnwrap(BrowserEntry(url: secondURL, title: "Second page"))
        var archive = BrowserArchive()
        archive.tabs = [firstTab, secondTab]
        XCTAssertTrue(archive.record(untitled, in: firstTab.id))
        XCTAssertTrue(archive.record(second, in: secondTab.id))

        XCTAssertFalse(archive.updateTitle(titled, in: secondTab.id))
        XCTAssertTrue(archive.updateTitle(titled, in: firstTab.id))
        XCTAssertFalse(archive.updateTitle(untitled, in: firstTab.id))
        XCTAssertEqual(archive.tabs.first?.page, titled)
        XCTAssertEqual(archive.history, [second, titled])

        archive.history.removeAll()
        XCTAssertTrue(archive.record(untitled, in: firstTab.id, recordsHistory: false))
        XCTAssertTrue(archive.updateTitle(titled, in: firstTab.id))
        XCTAssertEqual(archive.tabs.first?.page, titled)
        XCTAssertTrue(archive.history.isEmpty)
        XCTAssertTrue(archive.record(second, in: firstTab.id))
        XCTAssertEqual(archive.history, [second])
    }

    func testStudyWordIndexUsesMetadataAndLocalLanguageRules() {
        func section(_ language: StudyIndexLanguage, _ term: String, reading: String = "") -> String {
            language.section(for: language.sortKey(term: term, reading: reading))
        }
        XCTAssertEqual(section(.english, "Éclair"), "E")
        XCTAssertEqual(section(.english, "Ａpple"), "A")
        XCTAssertEqual(section(.english, "東京"), "#")
        XCTAssertEqual(section(.japanese, "学校", reading: "ガッコウ"), "か")
        XCTAssertEqual(section(.japanese, "パンダ"), "は")
        XCTAssertEqual(section(.japanese, "東京"), "#")
        XCTAssertEqual(section(.japanese, "生物", reading: "せいぶつ"), "さ")
        XCTAssertEqual(section(.japanese, "生物", reading: "なまもの"), "な")
        XCTAssertEqual(section(.chinese, "重庆", reading: "chóng qìng"), "C")
        XCTAssertEqual(section(.chinese, "重慶", reading: "Chóngqìng"), "C")
        XCTAssertEqual(section(.chinese, "北京"), "B")
        XCTAssertEqual(section(.chinese, "123"), "#")
    }
    func testEPUB2And3UseSpineOrderAndKeepOnlyLocalContent() throws {
        for name in ["TestReader", "TestReader2"] {
            let url = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: name, withExtension: "epub"))
            let book = try EPUBPublication.open(url)
            XCTAssertEqual(book.title, "A window above the harbor")
            XCTAssertEqual(book.pages, ["OEBPS/chapters/chapter-2.xhtml", "OEBPS/chapters/chapter-1.xhtml"])
            let markup = try textAsset(book, path: book.pages[0])
            XCTAssertTrue(markup.contains("<span>cedar</span>"))
            XCTAssertTrue(markup.contains("browlingo-reader://local-publication/OEBPS/art/window.png"))
            XCTAssertTrue(markup.contains("browlingo-reader://local-publication/OEBPS/styles/main.css"))
            XCTAssertTrue(markup.contains("browlingo-reader://local-publication/OEBPS/chapters/chapter-1.xhtml#harbor"))
            XCTAssertTrue(markup.contains("script-src 'none'"))
            XCTAssertFalse(markup.contains("SCRIPT SHOULD NOT RUN"))
            XCTAssertFalse(markup.contains("onclick"))
            XCTAssertFalse(markup.contains("example.invalid"))
            XCTAssertFalse(markup.contains("<iframe"))
            XCTAssertEqual(book.assets["OEBPS/art/window.png"]?.mimeType, "image/png")
        }
    }

    @MainActor
    func testEPUBTypographyUsesClearFontsWhileSkippingDeclaredFont() async throws {
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "TestReaderTypography", withExtension: "epub"))
        let book = try EPUBPublication.open(fixture)
        let path = try XCTUnwrap(book.pages.first)
        for (ext, mime) in [("woff", "font/woff"), ("woff2", "font/woff2"), ("ttf", "font/ttf"), ("otf", "font/otf")] {
            XCTAssertEqual(book.assets["EPUB/Fonts/Clear.\(ext)"]?.mimeType, mime)
        }
        for name in ["Declared Unsupported.woff", "Mismatched.woff2", "Truncated.ttf", "WrongMedia.otf",
                     "WrongDecodedSize.woff", "Unlisted.woff"] {
            XCTAssertNil(book.assets["EPUB/Fonts/\(name)"], name)
        }
        let markup = try textAsset(book, path: path)
        for token in ["discard-literal", "discard-nested", "discard-oversize", "Discarded script text.",
                      "discard-local-import", "discard-split-import", "discard-escaped-import", "discard-escaped-middle",
                      "discard-simple-escape", "discard-six-digits", "discard-unclosed-comment", "discard-bad-string",
                      "discard-bad-url", "discard-bad-escape",
                      "example.invalid"] {
            XCTAssertFalse(markup.contains(token), token)
        }
        for token in [#"font-family: "Fixture\20 Safe""#, "/* Mention @import in a comment. */",
                      #"content:"Literal \"@import\" in text""#, #"@m\65 dia all"#, "url(../art/@import.png)",
                      "@importable;"] {
            XCTAssertTrue(markup.contains(token), token)
        }
        XCTAssertTrue(markup.contains("font-src browlingo-reader:; script-src 'none'; connect-src 'none'"))

        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        window.addSubview(host)
        defer { host.removeFromSuperview() }
        let saved = try await checkTypographyAndClose(book, at: path, in: host)
        let reopened = try await openTypographyChapter(EPUBPublication.open(fixture), at: path, in: host, restoring: saved)
        let restored = try await captureTypographyPosition(in: reopened, at: path)
        XCTAssertEqual(restored.text.nodePath, saved.text.nodePath)
        XCTAssertEqual(restored.text.offset, saved.text.offset)
        XCTAssertLessThanOrEqual(abs(restored.text.lineTop - saved.text.lineTop), 1)
    }

    @MainActor
    private func openTypographyChapter(_ book: LocalPublication, at path: String, in host: UIView,
                                       restoring position: EPUBReadingPosition? = nil) async throws -> BrowserController {
        let browser = BrowserController(publication: PublicationSchemeHandler(book))
        browser.webView.frame = host.bounds
        host.addSubview(browser.webView)
        try await browser.preparePublication()
        browser.openPublicationPage(path, restoring: position)
        for _ in 0..<100 {
            if browser.page != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(browser.page?.url, PublicationPath.url(path))
        return browser
    }

    @MainActor
    private func checkTypographyAndClose(_ book: LocalPublication, at path: String, in host: UIView) async throws -> EPUBReadingPosition {
        let browser = try await openTypographyChapter(book, at: path, in: host)
        defer {
            browser.stopForClosedTab()
            browser.webView.removeFromSuperview()
        }
        let world = WKContentWorld.world(name: "BrowLingoEPUBTypographyTest")
        let result = try await browser.webView.callAsyncJavaScript(
            """
            await document.fonts.ready;
            const fonts = ["Fixture Wide", "Fixture WOFF", "Fixture TTF", "Fixture OTF"];
            const loads = await Promise.all(fonts.map(async name =>
                (await document.fonts.load('28px "' + name + '"', "HHHH")).filter(face => face.status === "loaded").length
            ));
            const blocked = await document.fonts.load('28px "Fixture Declared"', "HHHH").then(() => false, () => true);
            const sample = document.querySelector("#sample");
            const style = getComputedStyle(sample);
            const width = id => {
                const range = document.createRange();
                range.selectNodeContents(document.getElementById(id));
                return range.getBoundingClientRect().width;
            };
            return { family: style.fontFamily, size: style.fontSize, whiteSpace: style.whiteSpace, loads, blocked,
                wide: width("wide"), fallback: width("fallback"), declared: width("declared"), text: sample.textContent,
                language: document.documentElement.lang, italic: getComputedStyle(sample.querySelector("em")).fontStyle,
                bold: getComputedStyle(sample.querySelector("strong")).fontWeight };
            """,
            arguments: [:], in: nil, contentWorld: world
        )
        let metrics = try XCTUnwrap(result as? [String: Any])
        XCTAssertTrue((metrics["family"] as? String)?.contains("Fixture Wide") == true)
        XCTAssertEqual(metrics["size"] as? String, "28px")
        XCTAssertEqual(metrics["whiteSpace"] as? String, "pre-wrap")
        XCTAssertEqual(metrics["language"] as? String, "en")
        XCTAssertEqual(metrics["loads"] as? [Int], [1, 1, 1, 1])
        XCTAssertEqual(metrics["blocked"] as? Bool, true)
        XCTAssertEqual(metrics["text"] as? String, "H  H\nH H")
        XCTAssertEqual(metrics["italic"] as? String, "italic")
        XCTAssertEqual(metrics["bold"] as? String, "700")
        let wide = try XCTUnwrap(metrics["wide"] as? Double)
        let fallback = try XCTUnwrap(metrics["fallback"] as? Double)
        XCTAssertEqual(wide, 201.6, accuracy: 1)
        XCTAssertGreaterThan(wide, fallback * 1.5)
        XCTAssertEqual(try XCTUnwrap(metrics["declared"] as? Double), fallback, accuracy: 0.5)

        _ = try await browser.webView.callAsyncJavaScript(
            """
            const range = document.createRange();
            range.selectNodeContents(document.getElementById("late"));
            window.scrollTo({top: scrollY + range.getBoundingClientRect().top - 24, behavior: "instant"});
            """, arguments: [:], in: nil, contentWorld: world
        )
        let saved = try await captureTypographyPosition(in: browser, at: path)
        let element = try await browser.webView.callAsyncJavaScript(
            "return nodePath.reduce((parent, index) => parent.childNodes[index], document.body).parentElement.id;",
            arguments: ["nodePath": saved.text.nodePath], in: nil, contentWorld: world
        )
        XCTAssertEqual(element as? String, "late")
        return saved
    }

    @MainActor
    private func captureTypographyPosition(in browser: BrowserController, at path: String) async throws -> EPUBReadingPosition {
        var captured: EPUBReadingPosition?
        browser.onEPUBPosition = { currentPath, position in
            if path == currentPath, let position { captured = position }
        }
        defer { browser.onEPUBPosition = nil }
        for _ in 0..<20 {
            browser.saveEPUBPosition(immediately: true)
            try await Task.sleep(for: .milliseconds(500))
            if let captured { return captured }
        }
        return try XCTUnwrap(captured, "The reader did not capture a glyph position after EPUB layout settled.")
    }

    func testEPUBProtectionManifestRejectsAmbiguousOrUnsupportedDeclarations() throws {
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "TestEPUBProtectionCases", withExtension: "zip"))
        let cases = try BoundedZIP(bytes: Data(contentsOf: fixture), expandedLimit: 2_000_000, entryLimit: 64) { _ in 150_000 }
        XCTAssertEqual(cases.names.count, 35)
        for name in cases.names.sorted() {
            let data = try cases.read(name)
            if name == "valid-legacy-adobe.epub" {
                let book = try EPUBPublication.open(data, fallbackTitle: name)
                XCTAssertNotNil(book.assets["EPUB/Fonts/Clear.woff2"])
                XCTAssertNil(book.assets["EPUB/Fonts/Declared Unsupported.woff"])
            } else if name == "oversize-clear-font.epub" {
                let book = try EPUBPublication.open(data, fallbackTitle: name)
                let chapter = try XCTUnwrap(book.pages.first)
                XCTAssertTrue(try textAsset(book, path: chapter).contains("End of the typography fixture."))
                XCTAssertNotNil(book.assets["EPUB/Fonts/Clear.woff2"])
                XCTAssertNil(book.assets["EPUB/Fonts/Large.ttf"])
                XCTAssertNil(book.assets["EPUB/Fonts/Large.otf"])
                let cap = 4 * 1_024 * 1_024
                let zip = try BoundedZIP(bytes: data, expandedLimit: cap * 3, entryLimit: 64,
                                         retainOversizeMember: { _ in true }) { _ in cap }
                XCTAssertTrue(zip.contains("EPUB/Fonts/Large.ttf"))
                XCTAssertThrowsError(try zip.read("EPUB/Fonts/Large.ttf")) {
                    guard case DictionaryImportError.limitsExceeded = $0 else {
                        return XCTFail("Expected the retained font to be unreadable, got \($0)")
                    }
                }
                XCTAssertThrowsError(try BoundedZIP(bytes: data, expandedLimit: cap * 2, entryLimit: 64,
                                                    retainOversizeMember: { _ in true }) { _ in cap }) {
                    guard case DictionaryImportError.limitsExceeded = $0 else {
                        return XCTFail("Expected the retained fonts to count toward the archive limit, got \($0)")
                    }
                }
            } else {
                XCTAssertThrowsError(try EPUBPublication.open(data, fallbackTitle: name), name) {
                    guard case PublicationError.protectedEPUB = $0 else {
                        return XCTFail("Expected unsupported protection for \(name), got \($0)")
                    }
                }
            }
        }
    }

    func testReaderArchiveAndXMLRejectUnsafeInput() throws {
        let url = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "TestReader", withExtension: "epub"))
        var bytes = try Data(contentsOf: url)
        XCTAssertThrowsError(try BoundedZIP(bytes: bytes, expandedLimit: 100, entryLimit: 15) { _ in 10_000 }) {
            guard case DictionaryImportError.limitsExceeded = $0 else { return XCTFail("Expected ZIP size limit: \($0)") }
        }
        let entry = Data("OEBPS/art/window.png".utf8)
        let traversal = Data("../PS/art/window.png".utf8)
        let name = try XCTUnwrap(bytes.range(of: entry, options: .backwards))
        bytes.replaceSubrange(name, with: traversal)
        XCTAssertThrowsError(try EPUBPublication.open(bytes, fallbackTitle: "test")) {
            guard case PublicationError.unsafePath = $0 else { return XCTFail("Expected unsafe path: \($0)") }
        }
        let external = """
            <!DOCTYPE html SYSTEM "https://example.invalid/dtd"><html><body>cedar</body></html>
            """
        var text = ""
        let xml = PublicationXML()
        xml.text = { text += $0 }
        try xml.read(Data(external.utf8))
        XCTAssertEqual(text, "cedar")
        let entity = "<!DOCTYPE root [<!ENTITY example 'ignored'>]><root>&example;</root>"
        XCTAssertThrowsError(try PublicationXML().read(Data(entity.utf8)))
        let deep = String(repeating: "<item>", count: 65) + String(repeating: "</item>", count: 65)
        XCTAssertThrowsError(try PublicationXML().read(Data(deep.utf8)))
        let href = PublicationPath.resolve("../art/some%20picture.png#caption", from: "OEBPS/chapters/one.xhtml")
        XCTAssertEqual(href?.path, "OEBPS/art/some picture.png")
        XCTAssertEqual(href?.fragment, "caption")
        XCTAssertNil(PublicationPath.resolve("../../../private.png", from: "OEBPS/chapters/one.xhtml"))
        XCTAssertNil(PublicationPath.resolve("%2f%2fexample.invalid/image", from: "OEBPS/one.xhtml"))
        XCTAssertNil(PublicationPath.resolve("https://example.invalid/image", from: "OEBPS/one.xhtml"))
        let custom = try XCTUnwrap(href.flatMap { PublicationPath.url($0.path, fragment: $0.fragment) })
        XCTAssertEqual(PublicationPath.path(of: custom), href?.path)
    }

    func testMokuroReadsIndependentCompanionFolderAndPreservesImageBytes() throws {
        let folder = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "TestMokuro", withExtension: nil))
        let book = try MokuroPublication.open(folder: folder)
        XCTAssertEqual(book.title, "Fixture manga")
        XCTAssertEqual(book.pages, ["manga/page-1.html", "manga/page-2.html"])
        let file = folder.appending(path: "Demo/page-1.png")
        XCTAssertEqual(book.assets["manga/image-1"]?.data, try Data(contentsOf: file))
        let markup = try textAsset(book, path: book.pages[0])
        XCTAssertTrue(markup.contains("writing-mode: vertical-rl"))
        XCTAssertTrue(markup.contains("user-select: text"))
        XCTAssertTrue(markup.contains("class=\"ocr vertical\""))
        XCTAssertTrue(markup.contains(">坂で雲を待つ</span>"))
        XCTAssertTrue(markup.contains(">影が来たよ</span>"))
        XCTAssertTrue(markup.contains("left:74.0%;top:22.36842105263158%"))
        let horizontal = try textAsset(book, path: book.pages[1])
        XCTAssertFalse(horizontal.contains("class=\"ocr vertical\""))
        XCTAssertTrue(horizontal.contains(">花びらが回る。</span>"))
        XCTAssertTrue(horizontal.contains(">風の入口だ。</span>"))
        XCTAssertTrue(horizontal.contains("left:22.900000000000002%;top:18.815789473684212%"))
        XCTAssertEqual(book.assets["manga/image-2"]?.data,
                       try Data(contentsOf: folder.appending(path: "Demo/page-2.png")))
        let descriptor = try MokuroPublication.descriptor(at: folder.appending(path: "Demo.mokuro"))
        let companion = try MokuroPublication.open(folder: file.deletingLastPathComponent(), descriptor: descriptor, name: "Demo")
        XCTAssertEqual(companion.assets["manga/image-1"]?.data, book.assets["manga/image-1"]?.data)
    }

    func testMokuroRejectsEscapingMissingOrMismatchedCompanionImages() throws {
        let folder = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "TestMokuro", withExtension: nil))
        func document(path: String, width: Int = 1000) -> Data {
            Data("""
                {"pages":[{"img_path":"\(path)","img_width":\(width),"img_height":760,"blocks":[]}]}
                """.utf8)
        }
        for name in ["../outside.png", "/private/outside.png", "https://example.invalid/outside.png"] {
            XCTAssertThrowsError(try MokuroPublication.render(document(path: name), name: "Demo", folder: folder)) {
                guard case PublicationError.unsafePath = $0 else { return XCTFail("Expected unsafe path: \($0)") }
            }
        }
        XCTAssertThrowsError(try MokuroPublication.render(document(path: "missing.png"), name: "Demo", folder: folder)) {
            guard case PublicationError.missingImage("missing.png") = $0 else { return XCTFail("Expected missing image: \($0)") }
        }
        XCTAssertThrowsError(try MokuroPublication.render(document(path: "page-1.png", width: 300), name: "Demo", folder: folder)) {
            guard case PublicationError.mismatchedImage("page-1.png") = $0 else { return XCTFail("Expected mismatched image: \($0)") }
        }
    }

    func testPublicationPathRejectsSymlinkedCompanionImage() throws {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let selected = temporary.appending(path: "Selected", directoryHint: .isDirectory)
        try manager.createDirectory(at: selected, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temporary) }
        let outside = temporary.appending(path: "outside.png")
        try Data([0]).write(to: outside)
        let link = selected.appending(path: "linked.png")
        try manager.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertThrowsError(try PublicationPath.file("linked.png", under: selected)) {
            guard case PublicationError.unsafePath = $0 else { return XCTFail("Expected unsafe path: \($0)") }
        }
    }

    @MainActor
    func testMigratedPublicationResumeReopensSeparateMokuroFilesAtTheSavedPage() async throws {
        let fixtures = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "TestMokuro", withExtension: nil))
        let descriptor = fixtures.appending(path: "Demo.mokuro")
        let images = fixtures.appending(path: "Demo", directoryHint: .isDirectory)
        let item = PublicationResume(kind: .mokuroFiles, source: try PublicationResume.bookmark(for: descriptor),
                                     images: try PublicationResume.bookmark(for: images), title: "Fixture manga",
                                     index: 1, path: "manga/page-2.html")
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let record = temporary.appending(path: "Reader.plist")
        try item.save(to: record)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.path), ["Reader.plist"])
        let catalog = ReaderLibrary(resumeFile: record)
        XCTAssertNil(catalog.issue)
        XCTAssertEqual(catalog.entries.count, 1)
        let migrated = try XCTUnwrap(catalog.entries.first)
        XCTAssertEqual(migrated.kind, .mokuroFiles)
        XCTAssertEqual(migrated.source, item.source)
        XCTAssertEqual(migrated.companion, item.images)
        let book = try await PublicationImporter().reopen(migrated)
        XCTAssertEqual(migrated.position(in: book.pages), 1)
        XCTAssertEqual(book.title, item.title)
        let reordered = LocalPublication(title: book.title, pages: Array(book.pages.reversed()), assets: book.assets)
        XCTAssertEqual(migrated.position(in: reordered.pages), 0)
        XCTAssertEqual(ReaderLibrary(resumeFile: record).entries, [migrated])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path)), ["Reader.plist", "Reader.media"])
        let incomplete = PublicationResume(kind: .mokuroFiles, source: item.source, images: nil,
                                           title: item.title, index: item.index, path: item.path)
        XCTAssertThrowsError(try incomplete.save(to: record))
        XCTAssertEqual(PublicationResume.load(from: record)?.index, 1)
    }

    private func textAsset(_ book: LocalPublication, path: String) throws -> String {
        let data = try XCTUnwrap(book.assets[path]?.data)
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    func testEnglishPackFindsRegularAndIrregularFormsAndRespectsDictionaryLanguage() async throws {
        try await withLibrary { directory, library in
            let english = try await library.importArchive(at: fixture("TestEnglishInflectionDictionary"))
            let japanese = try await library.importArchive(at: fixture("TestJapaneseDictionary"))
            let pack = try InflectionPack(data: asset("en-v1"))
            let profiles = try await library.profiles()
            XCTAssertNil(profiles.active.inflectionLanguage)
            let exactOnly = try await library.lookup(["went"], pack: pack)
            XCTAssertTrue(exactOnly.isEmpty)
            try await library.setInflectionLanguage(.english)
            do {
                try await library.assignDictionaryLanguage(english.id, language: .japanese)
                XCTFail("A declared English dictionary cannot be reassigned.")
            } catch ProfileError.dictionaryUnavailable {}

            for (form, lemma) in [("went", "go"), ("gone", "go"), ("became", "become"), ("walked", "walk"), ("WALKING", "walk"),
                                  ("studied", "study"), ("running", "run"), ("children", "child"),
                                  ("mice", "mouse"), ("boxes", "box")] {
                let result = try await library.lookup([form], pack: pack)
                XCTAssertEqual(result.first?.term, lemma, form)
            }
            let became = try await library.lookup(["became"], pack: pack)
            XCTAssertEqual(became.map(\.term), ["become"])
            XCTAssertTrue(became.first?.text.contains("Example: Clear water becomes cloudy when chalk is stirred in.") == true)
            for surface in ["world’s", "world's"] {
                let lookup = try await library.lookup([surface], pack: pack)
                XCTAssertEqual(lookup.map(\.term), ["world"])
            }
            let exactPossessive = try await library.lookup(["owner’s"], pack: pack)
            XCTAssertEqual(exactPossessive.map(\.term), ["owner's"])
            let withoutPack = try await library.lookup(["owner’s"])
            XCTAssertEqual(withoutPack.map(\.term), ["owner's"])
            let noPossessiveFallback = try await library.lookup(["world’s"])
            XCTAssertTrue(noPossessiveFallback.isEmpty)
            for form in ["made", "it's"] {
                let invalid = try await library.lookup([form], pack: pack)
                XCTAssertTrue(invalid.isEmpty, form)
            }
            let phrase = try await library.lookup(["looked after", "after"], pack: pack)
            XCTAssertEqual(phrase.map(\.term), ["look after"])
            let exactPhrase = try await library.lookup(["look after", "after"])
            XCTAssertEqual(exactPhrase.map(\.term), ["look after"])
            let single = try await library.lookup(["moved after", "after"], pack: pack)
            XCTAssertEqual(single.map(\.term), ["after"])
            let head = try await library.lookup(["multipage", "after"])
            let tail = try await library.lookup(["multipage", "after"], offset: head.count)
            XCTAssertEqual(head.map(\.text), (0..<8).map { "Practice meaning 0\($0)." })
            XCTAssertEqual(tail.map(\.text), ["Practice meaning 08.", "Practice meaning 09."])

            let unrelatedClass = try await library.lookup(["wishing"], pack: pack)
            XCTAssertTrue(unrelatedClass.isEmpty)
            let exact = try await library.lookup(["wished"], pack: pack)
            XCTAssertEqual(exact.map(\.term), ["wished"])
            let japaneseExact = try await library.lookup(["食べる"], pack: pack)
            XCTAssertEqual(japaneseExact.first?.dictionary, japanese.title)
            let wrongPack = try InflectionPack(data: asset("ja-v1"))
            try await library.assignDictionaryLanguage(japanese.id, language: .japanese)
            let wrongProfileLanguage = try await library.lookup(["食べなかった"], pack: wrongPack)
            XCTAssertTrue(wrongProfileLanguage.isEmpty)

            try await library.createProfile("Separate")
            let active = try await library.profiles()
            let separate = LocalLibrary(directory: directory, learningProfile: active.active.id)
            try await separate.setDictionary(japanese.id, enabled: true)
            try await separate.setInflectionLanguage(.japanese)
            let notAssigned = try await separate.lookup(["食べなかった"], pack: wrongPack)
            XCTAssertTrue(notAssigned.isEmpty)
            try await separate.assignDictionaryLanguage(japanese.id, language: .japanese)
            let assigned = try await separate.lookup(["食べなかった"], pack: wrongPack)
            XCTAssertEqual(assigned.map(\.term), ["食べる"])
        }
    }

    func testLatinTapCandidatesContainTheHitAndStopAtPunctuationAndLineBreaks() {
        let text = "after. Look after\nnext"
        XCTAssertEqual(LatinTapContext(text: text, offset: 2).candidates(), ["after"])
        XCTAssertEqual(LatinTapContext(text: text, offset: 14).candidates(), ["Look after", "after"])
        XCTAssertEqual(LatinTapContext(text: "world’s", offset: 5).candidates(), ["world’s"])
        XCTAssertTrue(LatinTapContext(text: "after. next", offset: 5).candidates().isEmpty)
    }

    func testPackSchemaRejectsUnknownOperationsMalformedAndUnboundedData() throws {
        let bytes = try asset("en-v1")
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let base = try XCTUnwrap(original["rules"] as? [[String: Any]])
        var bad = original
        func reject(_ value: [String: Any]) throws {
            XCTAssertThrowsError(try InflectionPack(data: JSONSerialization.data(withJSONObject: value)))
        }
        for fields: [String: Any] in [
            ["execute": "return fetch()"], ["suffix": ".*"], ["suffix": ""],
            ["replacement": "<script>"], ["wordClass": "not-declared"], ["next": "surface"],
            ["minStem": -1], ["stages": ["surface", "surface"]],
        ] {
            bad["rules"] = [base[0].merging(fields) { _, new in new }]
            try reject(bad)
        }
        bad["rules"] = Array(repeating: base[0], count: 513)
        try reject(bad)
        bad = original
        bad["language"] = "../en"
        try reject(bad)
        let duplicate = String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: #""format":1"#, with: #""format":1,"format":1"#)
        XCTAssertThrowsError(try InflectionPack(data: Data(duplicate.utf8)))
        XCTAssertThrowsError(try InflectionPack(data: Data(repeating: 32, count: InflectionPack.byteLimit + 1)))
        XCTAssertThrowsError(try LanguagePackCatalog.read(Data(#"{"format":1,"packs":[{"url":"https://example.invalid"}]}"#.utf8)))

        let cyclic = Data("""
            {"format":1,"language":"xx","version":1,"classes":[{"id":"noun","tags":["n"]}],
             "rules":[{"suffix":"a","replacement":"o","next":"base","wordClass":"noun"},
                      {"suffix":"o","replacement":"a","stages":["base"],"next":"base","wordClass":"noun"}]}
            """.utf8)
        let pack = try InflectionPack(data: cyclic)
        XCTAssertEqual(pack.analyses(of: "pa").map(\.word), ["po"])
        XCTAssertTrue(pack.analyses(of: String(repeating: "a", count: 33)).isEmpty)
    }

    func testPackDownloadIsDeliberateAtomicAndRetainedOfflineAfterFailedUpdate() async throws {
        try await withLibrary { directory, _ in
            let legacy = directory.appending(path: "InstalledLanguagePacks", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            let legacyFile = legacy.appending(path: "en.json")
            let legacyData = Data("""
                {"format":1,"language":"en","version":1,"classes":[{"id":"verb","tags":["v"]}],
                 "rules":[{"suffix":"skipped","replacement":"stroll","wordClass":"verb","whole":true}]}
                """.utf8)
            XCTAssertEqual(try InflectionPack(data: legacyData).analyses(of: "skipped").first?.word, "stroll")
            let legacySentinel = try JSONSerialization.data(withJSONObject: [
                "release": ["language": "en", "version": 1, "size": legacyData.count,
                            "sha256": LanguagePackRelease.digest(legacyData)],
                "data": legacyData.base64EncodedString()
            ], options: .sortedKeys)
            try legacySentinel.write(to: legacyFile)
            let first = try syntheticIndependentPack(revision: 1)
            let transport = RecordingPackTransport()
            let release = try await transport.offer(first, language: .english, revision: 1)
            let store = LanguagePackStore(directory: directory, transport: transport)
            let initial = await store.installed()
            let initialRequests = await transport.requests
            XCTAssertTrue(initial.isEmpty)
            XCTAssertTrue(initialRequests.isEmpty)
            try await store.install(.english)
            let installed = await store.installed()
            XCTAssertEqual(installed[.english]?.release.revision, 1)
            XCTAssertEqual(try Data(contentsOf: legacyFile), legacySentinel)
            let requests = await transport.requests
            XCTAssertEqual(requests.map(\.lastPathComponent), ["catalog.json", release.filename])
            XCTAssertTrue(requests.allSatisfy { $0.scheme == "https" && $0.host == "raw.githubusercontent.com"
                && $0.path.hasPrefix("/kenjiam/browlingo/main/IndependentLanguagePacks/")
                && $0.query == nil && $0.fragment == nil })

            let next = try syntheticIndependentPack(revision: 2)
            try await transport.offer(next, language: .english, revision: 2, delivered: Data("corrupt".utf8))
            do {
                try await store.install(.english)
                XCTFail("A corrupted update should fail.")
            } catch LanguagePackError.invalidData {}
            let offline = RecordingPackTransport()
            let reopened = LanguagePackStore(directory: directory, transport: offline)
            let retained = await reopened.installed()
            XCTAssertEqual(retained[.english]?.release.revision, 1)
            let offlineRequests = await offline.requests
            XCTAssertTrue(offlineRequests.isEmpty)

            let wrongLanguage = try syntheticIndependentPack(revision: 2, profileLanguage: "ja")
            try await transport.offer(wrongLanguage, language: .english, revision: 2)
            do {
                try await store.install(.english)
                XCTFail("The declared language must match the rules profile.")
            } catch {}
            let stillInstalled = await reopened.installed()
            XCTAssertEqual(stillInstalled[.english]?.release.revision, 1)

            try await transport.offer(next, language: .english, revision: 2)
            try await store.install(.english)
            let updated = await reopened.installed()
            XCTAssertEqual(updated[.english]?.release.revision, 2)
            try await transport.offer(first, language: .english, revision: 1)
            do {
                try await store.install(.english)
                XCTFail("A downgrade should fail.")
            } catch LanguagePackError.changedRelease {}
            let keptUpdate = await store.installed()
            XCTAssertEqual(keptUpdate[.english]?.release.revision, 2)

            let cache = directory.appending(path: "IndependentLanguagePacks/en.json")
            var damaged = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cache)) as? [String: Any])
            damaged["payload"] = "invalid base64!"
            try JSONSerialization.data(withJSONObject: damaged).write(to: cache, options: .atomic)
            let damagedPacks = await reopened.installed()
            XCTAssertTrue(damagedPacks.isEmpty)
            do {
                try await store.install(.english)
                XCTFail("A damaged payload must not reset the revision floor.")
            } catch LanguagePackError.changedRelease {}
            try await transport.offer(next, language: .english, revision: 2)
            try await store.install(.english)
            let repaired = await reopened.installed()
            XCTAssertEqual(repaired[.english]?.release.revision, 2)

            try await store.remove(.english)
            let removed = await reopened.installed()
            XCTAssertTrue(removed.isEmpty)
            try await transport.offer(first, language: .english, revision: 1)
            do {
                try await store.install(.english)
                XCTFail("Removal must not reset the revision floor.")
            } catch LanguagePackError.changedRelease {}
            let changedAtSameRevision = try syntheticIndependentPack(revision: 2, origin: "different bytes")
            try await transport.offer(changedAtSameRevision, language: .english, revision: 2)
            do {
                try await store.install(.english)
                XCTFail("The same revision with different bytes must fail.")
            } catch LanguagePackError.changedRelease {}
            let untrustedRecord = Data("unreadable revision record".utf8)
            try untrustedRecord.write(to: cache, options: .atomic)
            try await transport.offer(next, language: .english, revision: 2)
            do {
                try await store.install(.english)
                XCTFail("Unreadable release metadata must fail closed.")
            } catch {}
            XCTAssertEqual(try Data(contentsOf: cache), untrustedRecord)
            XCTAssertEqual(try Data(contentsOf: legacyFile), legacySentinel)
        }
    }

    private func syntheticIndependentPack(revision: Int, profileLanguage: String = "en",
                                          origin: String = "Browlingo synthetic test") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "family": "browlingo-independent", "language": "en", "version": 1, "revision": revision,
            "origin": origin, "profiles": [["languages": [profileLanguage], "normalization": ["case"],
                "rules": [["id": "synthetic-past", "type": "exact", "from": "skipped", "to": "skip"]]]]
        ], options: .sortedKeys)
    }

    private actor RecordingPackTransport: LanguagePackTransport {
        private(set) var requests: [URL] = []
        private var files: [String: Data] = [:]

        func fetch(_ url: URL, limit: Int) async throws -> Data {
            requests.append(url)
            guard let data = files[url.lastPathComponent], data.count <= limit else { throw LanguagePackError.unavailable }
            return data
        }

        @discardableResult
        func offer(_ data: Data, language: InflectionLanguage, revision: Int, delivered: Data? = nil) throws -> LanguagePackRelease {
            let release = LanguagePackRelease(language: language, schema: 1, revision: revision, size: data.count,
                                              sha256: LanguagePackRelease.digest(data))
            let catalog = LanguagePackCatalog(family: LanguagePackRelease.family, format: 1, packs: [release])
            files["catalog.json"] = try JSONEncoder().encode(catalog)
            files[release.filename] = delivered ?? data
            return release
        }
    }

    func testJapaneseDeinflectionUsesVerbClassesAndRecognizesChains() async throws {
        try await withLibrary { _, library in
            let dictionary = try await library.importArchive(at: fixture("TestJapaneseDictionary"))
            let pack = try await configureJapanese(library, dictionaries: [dictionary.id])
            for (inflected, headword) in [
                ("食べなかった", "食べる"), ("書いて", "書く"), ("行った", "行く"),
                ("読みました", "読む"), ("勉強した", "勉強する"), ("来なかった", "来る"),
                ("高くなかった", "高い"), ("食べさせられなかった", "食べる"),
                ("読んでいませんでした", "読む"), ("読みたくなかった", "読む"),
                ("泳いだ", "泳ぐ"), ("遊んで", "遊ぶ"), ("買わなかった", "買う"),
                ("話しました", "話す"), ("よかった", "よい"), ("読めば", "読む"),
                ("たべなかった", "食べる"), ("来られなかった", "来る"),
            ] {
                let results = try await library.lookup([inflected], pack: pack)
                XCTAssertEqual(results.first?.term, headword, inflected)
                XCTAssertFalse(results.contains { $0.text.hasPrefix("Fixture decoy:") }, inflected)
            }
            let godanReading = try await library.lookup(["きって"], pack: pack)
            XCTAssertEqual(godanReading.map(\.term), ["切る"])
            let ichidanReading = try await library.lookup(["きて"], pack: pack)
            XCTAssertTrue(ichidanReading.contains { $0.term == "着る" })
            XCTAssertFalse(ichidanReading.contains { $0.term == "切る" })
            let irregularMismatch = try await library.lookup(["行いた"], pack: pack)
            XCTAssertTrue(irregularMismatch.isEmpty)
            let exactPotential = try await library.lookup(["読める"], pack: pack)
            XCTAssertEqual(exactPotential.map(\.term), ["読める"])
        }
    }

    func testJapaneseTapSpansRecoverInflectionBeforeShorterExactEntry() async throws {
        try await withLibrary { _, library in
            let dictionary = try await library.importArchive(at: fixture("TestJapaneseDictionary"))
            let pack = try await configureJapanese(library, dictionaries: [dictionary.id])
            let text = "駅に行った"
            let stem = try await library.lookup(["行った", "行っ", "行"],
                                                japanese: JapaneseTapContext(text: text, offset: 2), pack: pack)
            XCTAssertEqual(stem.map(\.term), ["行く"])
            let suffix = try await library.lookup(["った", "っ"],
                                                  japanese: JapaneseTapContext(text: text, offset: 3), pack: pack)
            XCTAssertEqual(suffix.map(\.term), ["行く"])
            let standalone = try await library.lookup(["行"], japanese: JapaneseTapContext(text: "行", offset: 0), pack: pack)
            XCTAssertEqual(standalone.map(\.term), ["行"])
        }
    }

    func testJapaneseLookupPrioritizesExactSpanAndUsesEnabledProfileDictionaryOrder() async throws {
        try await withLibrary { directory, library in
            let first = try await library.importArchive(at: fixture("TestJapaneseDictionary"))
            let second = try await library.importArchive(at: fixture("TestJapaneseSecondDictionary"))
            let pack = try await configureJapanese(library, dictionaries: [first.id, second.id])
            let exact = try await library.lookup(["書いて", "書い"], pack: pack)
            XCTAssertEqual(exact.map(\.term), ["書いて"])
            XCTAssertEqual(exact.first?.dictionary, second.title)
            let initial = try await library.lookup(["書きました"], pack: pack)
            XCTAssertEqual(initial.map(\.dictionary), [first.title, second.title])
            try await library.moveDictionary(second.id, up: true)
            let reordered = try await library.lookup(["書きました"], pack: pack)
            XCTAssertEqual(reordered.map(\.dictionary), [second.title, first.title])

            try await library.createProfile("Japanese study")
            let profiles = try await library.profiles()
            let alternate = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let disabled = try await alternate.lookup(["書いて"], pack: pack)
            XCTAssertTrue(disabled.isEmpty)
            try await alternate.setDictionary(first.id, enabled: true)
            _ = try await configureJapanese(alternate, dictionaries: [first.id])
            let isolated = try await alternate.lookup(["書いて"], pack: pack)
            XCTAssertEqual(isolated.map(\.term), ["書く"])
            XCTAssertEqual(isolated.first?.dictionary, first.title)
        }
    }

    func testDiscardedInflectionMetadataRequiresReimportAndPreservesReviews() async throws {
        try await withLibrary { directory, library in
            let archive = try fixture("TestJapaneseDictionary")
            let imported = try await library.importArchive(at: archive)
            let values = try await library.lookup(["食べる"])
            let saved = try XCTUnwrap(values.first)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let cards = try await library.learningOverview(now: now)
            let deck = try XCTUnwrap(cards.selectedDeck)
            try await library.assignDeckLanguage(deck.id, language: try XCTUnwrap(LanguageTag("ja")))
            try await library.save(saved, to: deck.id, now: now)
            let pending = try await library.nextReview(in: deck.id, now: now)
            let reviewed = try XCTUnwrap(pending)
            let due = try await library.grade(reviewed, as: .good, now: now)
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                ALTER TABLE definitions DROP COLUMN inflection_classes;
                ALTER TABLE definitions DROP COLUMN inflection_tags;
                ALTER TABLE definitions DROP COLUMN structured_pos;
                ALTER TABLE dictionaries DROP COLUMN source_language;
                ALTER TABLE study_profiles DROP COLUMN inflection_language;
                ALTER TABLE profile_dictionaries DROP COLUMN inflection_language;
                DROP TABLE dictionary_language_history;
                ALTER TABLE dictionaries DROP COLUMN target_language;
                ALTER TABLE profile_dictionaries DROP COLUMN target_language;
                DROP TABLE learning_profile_decks;
                ALTER TABLE learning_decks DROP COLUMN language_tag;
                DROP TABLE profile_language_search;
                DROP TABLE language_search_options;
                ALTER TABLE study_profiles DROP COLUMN translation_settings;
                ALTER TABLE learning_cards DROP COLUMN study_excerpt;
                ALTER TABLE learning_cards DROP COLUMN study_source_label;
                DROP INDEX learning_import_key;
                ALTER TABLE learning_cards DROP COLUMN import_key;
                PRAGMA user_version = 3;
                """)

            let migrated = LocalLibrary(directory: directory)
            let pack = try await configureJapanese(migrated, dictionaries: [imported.id])
            let exact = try await migrated.lookup(["食べる"])
            XCTAssertEqual(exact, [saved])
            let unavailable = try await migrated.lookup(["食べなかった"], pack: pack)
            XCTAssertTrue(unavailable.isEmpty)
            let unchanged = try await migrated.learningOverview(now: now)
            XCTAssertEqual(unchanged.selectedDeck?.cardCount, 1)
            XCTAssertEqual(unchanged.selectedDeck?.nextReview, due)
            let reimported = try await migrated.importArchive(at: archive)
            XCTAssertEqual(reimported.id, imported.id)
            let inflected = try await migrated.lookup(["食べなかった"], pack: pack)
            XCTAssertEqual(inflected.first?.term, "食べる")
            let retained = try await migrated.nextReview(in: deck.id, now: due)
            XCTAssertEqual(retained?.word, reviewed.word)
            XCTAssertEqual(retained?.intervalSeconds, 86_400)
        }
    }

    func testJapaneseV4ClassBitsStillWorkAfterPackOptIn() async throws {
        try await withLibrary { directory, library in
            let imported = try await library.importArchive(at: fixture("TestJapaneseDictionary"))
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                UPDATE definitions SET inflection_classes = 1 WHERE term = '食べる';
                ALTER TABLE definitions DROP COLUMN inflection_tags;
                ALTER TABLE definitions DROP COLUMN structured_pos;
                ALTER TABLE dictionaries DROP COLUMN source_language;
                ALTER TABLE study_profiles DROP COLUMN inflection_language;
                ALTER TABLE profile_dictionaries DROP COLUMN inflection_language;
                DROP TABLE dictionary_language_history;
                ALTER TABLE dictionaries DROP COLUMN target_language;
                ALTER TABLE profile_dictionaries DROP COLUMN target_language;
                DROP TABLE learning_profile_decks;
                ALTER TABLE learning_decks DROP COLUMN language_tag;
                DROP TABLE profile_language_search;
                DROP TABLE language_search_options;
                ALTER TABLE study_profiles DROP COLUMN translation_settings;
                ALTER TABLE learning_cards DROP COLUMN study_excerpt;
                ALTER TABLE learning_cards DROP COLUMN study_source_label;
                DROP INDEX learning_import_key;
                ALTER TABLE learning_cards DROP COLUMN import_key;
                PRAGMA user_version = 4;
                """)
            let migrated = LocalLibrary(directory: directory)
            let exact = try await migrated.lookup(["食べる"])
            XCTAssertEqual(exact.first?.term, "食べる")
            let before = try await migrated.lookup(["食べなかった"])
            XCTAssertTrue(before.isEmpty)
            let pack = try await configureJapanese(migrated, dictionaries: [imported.id])
            let after = try await migrated.lookup(["食べなかった"], pack: pack)
            XCTAssertEqual(after.map(\.term), ["食べる"])
        }
    }

    private func asset(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    private func configureJapanese(_ library: LocalLibrary, dictionaries: [Int64]) async throws -> InflectionPack {
        try await library.setInflectionLanguage(.japanese)
        for dictionary in dictionaries { try await library.assignDictionaryLanguage(dictionary, language: .japanese) }
        return try InflectionPack(data: asset("ja-v1"))
    }

    private func assignGeneralLanguage(_ library: LocalLibrary) async throws {
        let overview = try await library.learningOverview()
        let id = try XCTUnwrap(overview.selectedDeckID)
        try await library.assignDeckLanguage(id, language: try XCTUnwrap(LanguageTag("en")))
    }

    private func withLibrary(_ body: (URL, LocalLibrary) async throws -> Void) async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory, LocalLibrary(directory: directory))
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: name, withExtension: "zip"))
    }

    func testImportAcrossBanksAndSearchByTermOrReading() async throws {
        try await withLibrary { _, library in
            let info = try await library.importArchive(at: fixture("TestDictionary"))
            XCTAssertEqual(info.title, "Browlingo Test Dictionary")
            XCTAssertEqual(info.count, 3)

            let first = try await library.lookup(["unlisted", "ＣＥＤＡＲ"])
            XCTAssertEqual(first.first?.term, "cedar")
            XCTAssertEqual(first.first?.text, "A conifer with aromatic timber.\nThe wood has a distinctive scent.")

            let second = try await library.lookup(["harbor"])
            XCTAssertEqual(second.first?.text, "A protected stretch of water where vessels can moor.\nCheck the tide chart.")
            XCTAssertFalse(second.first?.text.contains("example.invalid") ?? true)

            let byReading = try await library.lookup(["たより"])
            XCTAssertEqual(byReading.first?.term, "便り")
            let noMatch = try await library.lookup(["missing"])
            XCTAssertTrue(noMatch.isEmpty)
        }
    }

    func testIndependentDictionaryImportsExplicitChineseSpellingsAndReplacesTheirIndex() async throws {
        try await withLibrary { directory, library in
            let archive = try fixture("TestExplicitChineseDictionary")
            let original = try await library.importArchive(at: archive)
            let surface = "🌱 去鐘錶店取表"
            let selected = (surface as NSString).range(of: "鐘錶店")
            let input = try XCTUnwrap(DictionaryInput.tap(in: surface, at: selected.location + 1, kind: .epub,
                                                         documentID: "book", revision: 2, unitID: "chapter"))
            let request = LookupRequest(candidates: ["鐘錶店"], upperHalf: true, japanese: nil, dictionaryInput: input)
            let before = try await library.lookupPage(request, progress: nil, pageSize: 8)
            XCTAssertTrue(before.definitions.isEmpty)
            XCTAssertNil(before.selection)

            try await finishDictionaryIndex(library)
            let match = try await library.lookupPage(request, progress: nil, pageSize: 8)
            XCTAssertEqual(match.definitions.map(\.term), ["钟表店", "錶店"])
            XCTAssertEqual(match.definitions.first?.reading, "zhong1 biao3 dian4")
            XCTAssertEqual(match.definitions.first?.dictionary, original.title)
            XCTAssertEqual(match.selection?.text, "鐘錶店")
            XCTAssertEqual(match.selection?.segments, [selected])

            let typed = LookupRequest(candidates: ["钟表店"], upperHalf: true, japanese: nil,
                                      dictionaryInput: .field("钟表店"))
            let homonyms = try await library.lookupPage(typed,
                                                         progress: nil, pageSize: 8)
            // Equal independent matches in one dictionary retain term-bank insertion order.
            XCTAssertEqual(homonyms.definitions.map(\.reading), ["zhong4 biao3 dian4", "zhong1 biao3 dian4"])
            let unpaired = LookupRequest(candidates: ["舊報"], upperHalf: true, japanese: nil,
                                         dictionaryInput: .field("舊報"))
            let noAlias = try await library.lookupPage(unpaired,
                                                        progress: nil, pageSize: 8)
            XCTAssertTrue(noAlias.definitions.isEmpty)

            let overview = try await library.learningOverview()
            let deck = try XCTUnwrap(overview.selectedDeckID)
            try await library.assignDeckLanguage(deck, language: try XCTUnwrap(LanguageTag("zh")))
            let word = try XCTUnwrap(match.definitions.first)
            try await library.save(word, to: deck)

            let reimported = try await library.importArchive(at: fixture("TestExplicitChineseReplacement"))
            XCTAssertEqual(reimported.id, original.id)
            let reopening = LocalLibrary(directory: directory)
            try await finishDictionaryIndex(reopening)
            let after = try await reopening.lookupPage(request, progress: nil, pageSize: 8)
            XCTAssertEqual(after.definitions.map(\.term), ["錶店"])
            let typedAfter = try await reopening.lookupPage(typed, progress: nil, pageSize: 8)
            let saved = try await reopening.savedDecks(for: typedAfter.definitions)
            XCTAssertEqual(saved[try XCTUnwrap(typedAfter.definitions.first).id], Set([deck]))
        }
    }

    func testIndependentDictionaryRespectsModeAndMapsOriginalInflectedRanges() async throws {
        try await withLibrary { directory, library in
            _ = try await library.dictionaries()
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                INSERT INTO dictionaries(id, title, revision, count, source_language) VALUES
                    (1, 'English', '1', 5, 'en-US'), (2, 'Japanese', '1', 1, 'ja'), (3, 'Korean', '1', 1, 'ko');
                INSERT INTO profile_dictionaries(profile_key, dictionary_id, enabled, position)
                    VALUES ('default',1,1,0), ('default',2,1,1), ('default',3,1,2);
                INSERT INTO definitions(dictionary_id, term, reading, term_key, reading_key, text, score) VALUES
                    (1,'become','','become','','Change state.',1), (1,'spill the beans','','spill the beans','','Share a secret.',1),
                    (1,'world','','world','','Earth.',1), (1,'she had','','she had','','Past.',1),
                    (1,'she would','','she would','','Conditional.',1), (2,'逃げる','','逃げる','','Escape.',1),
                    (3,'걷다','','걷다','','Walk.',1);
                """)
            try await finishDictionaryIndex(library)
            let cases: [(String, String, String, String)] = [
                ("en", "became", "became", "become"),
                ("en", "She spilled the beans.", "spilled the beans", "spill the beans"),
                ("en", "The world’s oceans.", "world’s", "world"),
                ("ja", "逃げなかった。", "逃げなかった", "逃げる"),
                ("ko", "걸었어요".decomposedStringWithCanonicalMapping,
                 "걸었어요".decomposedStringWithCanonicalMapping, "걷다")
            ]
            for (code, source, span, word) in cases {
                let rules = try independentFixture(code)
                try await finishDictionaryIndex(library, using: IndependentDictionary(pack: rules))
                let text = "🌱 " + source
                let range = (text as NSString).range(of: span)
                let input = try XCTUnwrap(DictionaryInput.tap(in: text, at: range.location, kind: .subtitles,
                                                              documentID: "track", unitID: code))
                let request = LookupRequest(candidates: [span], upperHalf: true, japanese: nil, dictionaryInput: input)
                let exact = try await library.lookupPage(request, progress: nil, pageSize: 8)
                XCTAssertFalse(exact.definitions.contains { $0.term == word }, code)
                let match = try await library.lookupPage(request, rules: rules,
                                                         progress: nil, pageSize: 8)
                XCTAssertEqual(match.definitions.first?.term, word, code)
                XCTAssertEqual(match.selection?.segments, [range], code)
                XCTAssertEqual(match.selection?.text, span, code)
            }
            let contraction = LookupRequest(candidates: ["she’d"], upperHalf: true, japanese: nil,
                                            dictionaryInput: .field("she’d"))
            let ambiguous = try await library.lookupPage(contraction, rules: try independentFixture("en"),
                                                             progress: nil, pageSize: 8)
            XCTAssertEqual(Set(ambiguous.definitions.map(\.term)), ["she had", "she would"])
            XCTAssertEqual(ambiguous.selection?.segments, [NSRange(location: 0, length: 5)])
        }
    }

    func testEnglishStructuredPartsAndIndexReadinessOnFieldAndTapRoutes() async throws {
        try await withLibrary { directory, library in
            let dictionary = try await library.importArchive(at: fixture("TestEnglishInflectionDictionary"))
            let rules = try independentFixture("en")
            let bruising = LookupRequest(candidates: ["bruising"], upperHalf: true, japanese: nil,
                                         dictionaryInput: .field("bruising"))
            let sentence = "🌱 The lawmakers arrived."
            let span = (sentence as NSString).range(of: "lawmakers")
            let input = try XCTUnwrap(DictionaryInput.tap(in: sentence, at: span.location + 2, kind: .web,
                                                         documentID: "fixture", unitID: "one"))
            let lawmakers = LookupRequest(candidates: ["lawmakers"], upperHalf: true, japanese: nil, dictionaryInput: input)
            let exactGlosses = ["Relentless and exhausting in effect.", "Discoloration left by an impact."]
            let exact = try await library.lookupPage(bruising, progress: nil, pageSize: 8)
            XCTAssertEqual(exact.definitions.map(\.text), exactGlosses)
            XCTAssertNil(exact.inflectionIndexReady)
            try await library.setInflectionLanguage(.english)
            try await finishDictionaryIndex(library)
            let preparing = try await library.lookupPage(lawmakers, rules: rules, progress: nil, pageSize: 8)
            XCTAssertEqual(preparing.inflectionIndexReady, false)
            XCTAssertTrue(preparing.definitions.isEmpty)
            try await finishDictionaryIndex(library, using: IndependentDictionary(pack: rules))

            let first = try await library.lookupPage(bruising, rules: rules, progress: nil, pageSize: 1)
            XCTAssertEqual(first.inflectionIndexReady, true)
            XCTAssertEqual(first.definitions.map(\.text), [exactGlosses[0]])
            XCTAssertEqual(first.selection?.text, "bruising")
            let rest = try await library.lookupPage(bruising, rules: rules, progress: first.progress, pageSize: 8)
            let additional = [exactGlosses[1], "To injure tissue by impact.", "An untagged injury with discoloration."]
            XCTAssertEqual(rest.definitions.map(\.text), additional)
            for line in ["The tool is bruising the fruit.", "They had a bruising debate."] {
                let range = (line as NSString).range(of: "bruising")
                let tap = try XCTUnwrap(DictionaryInput.tap(in: line, at: range.location + 2, kind: .web,
                                                           documentID: "fixture", unitID: "two"))
                let request = LookupRequest(candidates: ["bruising"], upperHalf: true, japanese: nil, dictionaryInput: tap)
                let match = try await library.lookupPage(request, rules: rules, progress: nil, pageSize: 8)
                XCTAssertEqual(match.definitions.map(\.text), [exactGlosses[0]] + additional)
                XCTAssertEqual(match.selection?.segments, [range])
            }

            let reopened = LocalLibrary(directory: directory)
            let active = try await reopened.profiles().active
            XCTAssertEqual(active.inflectionLanguage, .english)
            let plural = try await reopened.lookupPage(lawmakers, rules: rules, progress: nil, pageSize: 8)
            XCTAssertEqual(plural.inflectionIndexReady, true)
            XCTAssertEqual(plural.selection?.segments, [span])
            XCTAssertEqual(plural.definitions.map(\.text), [
                "A legislator in a second synthetic entry.", "A person who helps make laws.",
                "An entry with an unsupported rule label.", "An entry with mixed uncertain coverage.",
            ])
            let exactNoun = LookupRequest(candidates: ["bruise"], upperHalf: true, japanese: nil,
                                           dictionaryInput: .field("bruise"))
            let base = try await reopened.lookupPage(exactNoun, rules: rules, progress: nil, pageSize: 8)
            XCTAssertTrue(base.definitions.contains { $0.text == "A noun-only mark from impact." })
            try await reopened.setDictionary(dictionary.id, enabled: false)
            let disabled = try await reopened.lookupPage(lawmakers, rules: rules, progress: nil, pageSize: 8)
            XCTAssertTrue(disabled.definitions.isEmpty)
            XCTAssertEqual(disabled.setup, .dictionaryAssignments)
        }
    }

    func testIndependentJapaneseVoiceFromReaderTap() async throws {
        try await withLibrary { directory, library in
            _ = try await library.profiles()
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                INSERT INTO dictionaries (id, title, revision, count, source_language)
                VALUES (1, 'Reader voice fixture', '1', 265, 'ja'), (2, 'Secondary voice fixture', '1', 2, 'ja');
                INSERT INTO profile_dictionaries (profile_key, dictionary_id, enabled, position)
                VALUES ('default', 1, 1, 0), ('default', 2, 1, 1);
                WITH RECURSIVE filler(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM filler WHERE n < 256)
                INSERT INTO definitions (dictionary_id, term, reading, term_key, reading_key, text, score)
                SELECT 1, '索引標本' || n, '', '索引標本' || n, '', 'Index fixture row', 0 FROM filler;
                INSERT INTO definitions
                    (dictionary_id, term, reading, term_key, reading_key, text, score, structured_pos, inflection_tags)
                VALUES (1, '囲む', 'かこむ', '囲む', 'かこむ', 'Surround', 0, 'v5m', ''),
                       (1, '囲む', 'かこむ', '囲む', 'かこむ', 'Form a ring', 0, 'v5', ''),
                       (1, '囲む', 'かこむ', '囲む', 'かこむ', 'Wrong class', 0, 'v1', ''),
                       (1, '囲む', 'かこむ', '囲む', 'かこむ', 'Nonverb', 0, 'n', ''),
                       (1, '囲む', 'かこむ', '囲む', 'かこむ', 'Unknown migrated class', 0, NULL, ' v1 '),
                       (1, '重ねる', 'かさねる', '重ねる', 'かさねる', 'Stack up', 0, 'v1', ''),
                       (1, '重ねる', 'かさねる', '重ねる', 'かさねる', 'Rejected adjective', 0, 'adj-i', ''),
                       (1, '重ねる', 'カサネル', '重ねる', 'カサネル', 'Another reading', 0, 'v1', ''),
                       (1, '重ねる', 'かさねる', '重ねる', 'かさねる', 'Migrated noun label', 0, NULL, ' noun '),
                       (2, '囲む', 'かこむ', '囲む', 'かこむ', 'Encircle', 0, 'v5', ''),
                       (2, '囲まれました', '', '囲まれました', '', 'Recorded full form', 0, '', '');
                """)
            let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self)
                .url(forResource: "TestJapaneseVoicePack", withExtension: "json"))
            let bytes = try Data(contentsOf: fixture)
            let release = LanguagePackRelease(language: .japanese, schema: 1, revision: 2,
                                              size: bytes.count, sha256: LanguagePackRelease.digest(bytes))
            let rules = try release.checkedPack(bytes)
            let revisionOne = try independentFixture("ja")
            try await library.setInflectionLanguage(.japanese)
            try await finishDictionaryIndex(library)
            try await finishDictionaryIndex(library, using: IndependentDictionary(pack: revisionOne))

            let form = "囲まれました"
            let prefix = "🧵\(form)。第3"
            let surrounding = String(repeating: "景", count: 40)
            let line = prefix + form + surrounding
            let start = prefix.utf16.count
            let offset = 400
            let input = try XCTUnwrap(DictionaryInput.tap(in: line, at: start + 2, kind: .web,
                documentID: "voice", unitID: "p", sourceOffset: offset))
            let request = LookupRequest(candidates: [form], upperHalf: true, japanese: nil,
                                        dictionaryInput: input)
            let old = try await library.lookupPage(request, rules: revisionOne, progress: nil, pageSize: 8)
            XCTAssertEqual(old.definitions.map(\.text), ["Recorded full form"])
            let simpleForm = "重ねました"
            let simple = LookupRequest(candidates: [simpleForm], upperHalf: true, japanese: nil,
                                       dictionaryInput: .field(simpleForm))
            let originalSimple = try await library.lookupPage(simple, rules: revisionOne, progress: nil, pageSize: 8)
            let priorPolicy = ["Stack up", "Rejected adjective", "Another reading", "Migrated noun label"]
            XCTAssertEqual(originalSimple.definitions.map(\.text), priorPolicy)

            let revisionTwoIndex = IndependentDictionary(pack: rules)
            let more = try await library.prepareDictionaryIndexBatch(using: revisionTwoIndex)
            XCTAssertTrue(more)
            // The first revision 2 batch indexed only filler rows. The exact index still has the full form.
            let fallbackTap = try XCTUnwrap(DictionaryInput.tap(in: line, at: start, kind: .web,
                documentID: "voice", unitID: "pending-index", sourceOffset: offset))
            let fallbackRequest = LookupRequest(candidates: [form], upperHalf: true, japanese: nil,
                                                dictionaryInput: fallbackTap)
            let pending = try await library.lookupPage(fallbackRequest, rules: rules, progress: nil, pageSize: 8)
            XCTAssertEqual(pending.inflectionIndexReady, false)
            XCTAssertEqual(pending.definitions.map(\.text), ["Recorded full form"])
            XCTAssertEqual(pending.selection?.segments, [NSRange(location: offset + start, length: form.utf16.count)])

            try await finishDictionaryIndex(library, using: revisionTwoIndex)
            let page = try await library.lookupPage(request, rules: rules, progress: nil, pageSize: 8)
            XCTAssertEqual(page.inflectionIndexReady, true)
            XCTAssertEqual(page.definitions.map(\.text),
                           ["Recorded full form", "Surround", "Form a ring", "Unknown migrated class", "Encircle"])
            XCTAssertEqual(page.selection?.text, form)
            XCTAssertEqual(page.selection?.segments, [NSRange(location: offset + start, length: form.utf16.count)])

            let causative = "重ねさせなかった"
            let field = LookupRequest(candidates: [causative], upperHalf: true, japanese: nil,
                                      dictionaryInput: .field(causative))
            let derived = try await library.lookupPage(field, rules: rules, progress: nil, pageSize: 8)
            XCTAssertEqual(derived.definitions.map(\.text), ["Stack up", "Another reading"])
            let newSimple = try await library.lookupPage(simple, rules: rules, progress: nil, pageSize: 8)
            XCTAssertEqual(newSimple.definitions.map(\.text), priorPolicy)

            let mixedForm = "重ねｻｾﾅｶｯﾀ"
            let mixedPrefix = "🪜階４"
            let mixedStart = mixedPrefix.utf16.count
            let mixedInput = try XCTUnwrap(DictionaryInput.tap(in: mixedPrefix + mixedForm + surrounding,
                at: mixedStart + 4, kind: .web, documentID: "voice", unitID: "mixed"))
            let mixed = LookupRequest(candidates: [mixedForm], upperHalf: true, japanese: nil, dictionaryInput: mixedInput)
            let mixedPage = try await library.lookupPage(mixed, rules: rules, progress: nil, pageSize: 8)
            XCTAssertEqual(mixedPage.definitions.map(\.text), ["Stack up", "Another reading"])
            XCTAssertEqual(mixedPage.selection?.text, mixedForm)
            XCTAssertEqual(mixedPage.selection?.segments, [NSRange(location: mixedStart, length: mixedForm.utf16.count)])
            try await library.setInflectionLanguage(nil)
            let disabled = try await library.lookupPage(field, progress: nil, pageSize: 8)
            XCTAssertTrue(disabled.definitions.isEmpty)
        }
    }

    func testVersionTwelveDictionaryKeepsReadyIndexAndReviewAfterPOSMigration() async throws {
        try await withLibrary { directory, library in
            let dictionary = try await library.importArchive(at: fixture("TestEnglishInflectionDictionary"))
            let rules = try independentFixture("en")
            try await library.setInflectionLanguage(.english)
            try await finishDictionaryIndex(library)
            try await finishDictionaryIndex(library, using: IndependentDictionary(pack: rules))
            let saved = try await library.lookup(["lawmaker"])
            let definition = try XCTUnwrap(saved.first)
            var overview = try await library.learningOverview()
            let deck = try XCTUnwrap(overview.selectedDeckID)
            try await library.assignDeckLanguage(deck, language: try XCTUnwrap(LanguageTag("en")))
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            try await library.save(definition, to: deck, now: now)
            let due = try await library.nextReview(in: deck, now: now)
            let next = try await library.grade(try XCTUnwrap(due), as: .good, now: now)
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                ALTER TABLE definitions DROP COLUMN structured_pos;
                PRAGMA user_version = 12;
                """)

            let reopened = LocalLibrary(directory: directory)
            let imported = try await reopened.dictionaries()
            XCTAssertEqual(imported, [dictionary])
            let profile = try await reopened.profiles().active
            XCTAssertEqual(profile.inflectionLanguage, .english)
            let request = LookupRequest(candidates: ["bruising"], upperHalf: true, japanese: nil,
                                        dictionaryInput: .field("bruising"))
            let match = try await reopened.lookupPage(request, rules: rules, progress: nil, pageSize: 8)
            XCTAssertEqual(match.inflectionIndexReady, true)
            XCTAssertFalse(match.definitions.contains { $0.text == "A noun-only mark from impact." })
            XCTAssertTrue(match.definitions.contains { $0.text == "An untagged injury with discoloration." })
            XCTAssertTrue(match.definitions.contains { $0.text == "To injure tissue by impact." },
                          "A discarded legacy verb label leaves the entry usable as unknown.")
            let base = LookupRequest(candidates: ["bruise"], upperHalf: true, japanese: nil,
                                     dictionaryInput: .field("bruise"))
            let exact = try await reopened.lookupPage(base, rules: rules, progress: nil, pageSize: 8)
            XCTAssertTrue(exact.definitions.contains { $0.text == "A noun-only mark from impact." })
            let lawmakers = LookupRequest(candidates: ["lawmakers"], upperHalf: true, japanese: nil,
                                           dictionaryInput: .field("lawmakers"))
            let plural = try await reopened.lookupPage(lawmakers, rules: rules, progress: nil, pageSize: 8)
            XCTAssertFalse(plural.definitions.contains { $0.text == "An incompatible adjective entry." })
            XCTAssertTrue(plural.definitions.contains { $0.text == "An entry with mixed uncertain coverage." })
            overview = try await reopened.learningOverview(now: now)
            XCTAssertEqual(overview.selectedDeckID, deck)
            let reviewed = try await reopened.nextReview(in: deck, now: next)
            XCTAssertEqual(reviewed?.word.term, "lawmaker")
            XCTAssertEqual(reviewed?.intervalSeconds, 86_400)
        }
    }

    func testIndependentDictionaryKeepsProfilePriorityAndLegacyPagination() async throws {
        try await withLibrary { directory, library in
            let legacy = try await library.importArchive(at: fixture("TestDictionary"))
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                INSERT INTO dictionaries(id, title, revision, count, source_language) VALUES
                    (20,'Candidate One','1',2,'en'), (21,'Candidate Two','1',1,'en');
                INSERT INTO profile_dictionaries(profile_key, dictionary_id, enabled, position)
                    VALUES ('default',20,1,2),('default',21,1,1);
                INSERT INTO definitions(dictionary_id, term, reading, term_key, reading_key, text, score) VALUES
                    (20,'cedar','cedar','cedar','cedar','A first sense.',1),
                    (20,'cedar','cedar','cedar','cedar','A second sense.',2),
                    (21,'cedar','','cedar','','An earlier dictionary.',1);
                """)
            try await finishDictionaryIndex(library)
            let request = LookupRequest(candidates: ["cedar"], upperHalf: true, japanese: nil,
                                        dictionaryInput: .field("cedar"))
            let page = try await library.lookupPage(request, progress: nil, pageSize: 2)
            XCTAssertEqual(page.definitions.map(\.dictionary), ["Candidate Two", "Candidate One"])
            XCTAssertTrue(page.hasMore)
            let tail = try await library.lookupPage(request,
                                                     progress: page.progress, pageSize: 2)
            XCTAssertEqual(tail.definitions.map(\.dictionary), ["Candidate One", legacy.title])
            XCTAssertFalse(tail.hasMore)
            XCTAssertEqual(Set((page.definitions + tail.definitions).map(\.id)).count, 4)

            try await library.setDictionary(21, enabled: false)
            let disabled = try await library.lookupPage(request, progress: nil, pageSize: 8)
            XCTAssertEqual(disabled.definitions.map(\.dictionary), ["Candidate One", "Candidate One", legacy.title])
        }
    }

    private func independentFixture(_ code: String) throws -> InstalledLanguageRules {
        let root = try XCTUnwrap(Bundle(for: LibraryTests.self).resourceURL)
            .appending(path: "IndependentLanguagePacks", directoryHint: .isDirectory)
        let catalog = try LanguagePackCatalog.read(Data(contentsOf: root.appending(path: "catalog.json")))
        let release = try XCTUnwrap(catalog.packs.first { $0.language.rawValue == code })
        return try release.checkedPack(Data(contentsOf: root.appending(path: release.filename)))
    }

    private func finishDictionaryIndex(_ library: LocalLibrary, using index: IndependentDictionary = .exact) async throws {
        for _ in 0..<20 {
            if !(try await library.prepareDictionaryIndexBatch(using: index)) { return }
        }
        XCTFail("The bounded fixture index did not finish")
    }

    func testRejectCorruptOrNonZIP() throws {
        XCTAssertThrowsError(try DictionaryArchive(bytes: Data("bad archive".utf8)))
        var bytes = try Data(contentsOf: fixture("TestDictionary"))
        // Corrupt the first stored member's data while preserving both headers.
        let nameLength = Int(bytes[26]) + 256 * Int(bytes[27])
        let extraLength = Int(bytes[28]) + 256 * Int(bytes[29])
        bytes[30 + nameLength + extraLength] ^= 1
        let archive = try DictionaryArchive(bytes: bytes)
        XCTAssertThrowsError(try archive.read("index.json"))
    }

    func testFailedReplacementRollsBackBothBanks() async throws {
        try await withLibrary { _, library in
            let original = try await library.importArchive(at: fixture("TestDictionary"))
            let malformed = try fixture("MalformedDictionary")
            XCTAssertEqual(try DictionaryArchive(url: malformed).banks, ["term_bank_7.json", "term_bank_12.json"])
            do {
                _ = try await library.importArchive(at: malformed)
                XCTFail("Expected the malformed second bank to fail.")
            } catch DictionaryImportError.invalidData {}
            let dictionaries = try await library.dictionaries()
            let definitions = try await library.lookup(["cedar"])
            let otherBank = try await library.lookup(["harbor"])
            let rolledBack = try await library.lookup(["driftmarker"])
            XCTAssertEqual(dictionaries, [original])
            XCTAssertEqual(definitions.first?.text, "A conifer with aromatic timber.\nThe wood has a distinctive scent.")
            XCTAssertEqual(otherBank.first?.text,
                           "A protected stretch of water where vessels can moor.\nCheck the tide chart.")
            XCTAssertTrue(rolledBack.isEmpty)
        }
    }

    func testTextImportMapsMetadataAndPreservesReviewAndEditsAcrossReimports() async throws {
        try await withLibrary { directory, library in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let url = try XCTUnwrap(Bundle.main.url(forResource: "LearningNotes", withExtension: "tsv"))
            let document = try StudyTextImport.read(url)
            XCTAssertEqual(document.columns, [4, 5, 6])
            XCTAssertEqual(document.metadata, [.guid: 0, .notetype: 1, .deck: 2, .tags: 3])
            XCTAssertEqual(document.ignoredHeaderCount, 1)
            XCTAssertNil(document.suggestedMapping.sentence)
            var mapping = document.suggestedMapping
            mapping.sentence = 6
            let preview = try XCTUnwrap(document.preview(mapping))
            XCTAssertEqual(preview.notes.map(\.word), ["bank", "bank"])
            XCTAssertEqual(preview.notes.map(\.definition), ["川の岸", "銀行"])
            XCTAssertEqual(Set(preview.notes.map(\.key)).count, 2)
            XCTAssertEqual(preview.notes.first?.sentence, "She said \"stay here\".\nWe waited by the bank.")
            XCTAssertEqual(preview.notes.last?.sentence, "")
            XCTAssertEqual(preview.issues.map(\.line), [11, 12])
            XCTAssertEqual(preview.issues.map(\.reason), [.quotes, .missingRequiredText])

            let language = try XCTUnwrap(LanguageTag("en"))
            try await library.createLearningDeck("Phone Notes", language: language)
            let phoneOverview = try await library.learningOverview(now: now)
            let phone = try XCTUnwrap(phoneOverview.selectedDeckID)
            try await library.createLearningDeck("Desktop Notes", language: language)
            let initial = try await library.learningOverview(now: now)
            let desktop = try XCTUnwrap(initial.selectedDeckID)
            XCTAssertNotEqual(phone, desktop)

            let count = try await library.importStudyText(preview, to: phone, now: now)
            XCTAssertEqual(count, 2)
            let imported = try await library.learningOverview(now: now)
            XCTAssertEqual(imported.selectedDeckID, phone)
            XCTAssertEqual(imported.selectedDeck?.language, language)
            XCTAssertEqual(imported.selectedDeck?.dueCount, 2)
            XCTAssertEqual(imported.decks.first { $0.id == desktop }?.cardCount, 0)
            let first = try await library.nextReview(in: phone, now: now)
            let river = try XCTUnwrap(first)
            XCTAssertEqual(river.word.text, "川の岸")
            XCTAssertEqual(river.studyContext?.excerpt, preview.notes.first?.sentence)
            let due = try await library.grade(river, as: .good, now: now)

            let second = try await library.nextReview(in: phone, now: now)
            let money = try XCTUnwrap(second)
            XCTAssertNotEqual(money.word.id, river.word.id)
            XCTAssertEqual(money.word.text, "銀行")
            XCTAssertNil(money.studyContext)
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                UPDATE saved SET text = '川辺' WHERE id = \(river.word.id);
                """)
            // The same GUID with revised source fields must still resolve to the rated card.
            let changed = try StudyTextImport(data: Data("#guid column:1\n\"shoal\"\"14\"\tbank revised\t川岸".utf8))
            let changedPreview = try XCTUnwrap(changed.preview(changed.suggestedMapping))
            XCTAssertEqual(changedPreview.notes.first?.key, preview.notes.first?.key)
            let reopened = LocalLibrary(directory: directory)
            let changedCount = try await reopened.importStudyText(changedPreview, to: phone, now: now)
            let repeated = try await reopened.importStudyText(preview, to: phone, now: now)
            XCTAssertEqual(changedCount, 0)
            XCTAssertEqual(repeated, 0)
            let afterRepeat = try await reopened.learningOverview(now: now)
            XCTAssertEqual(afterRepeat.selectedDeck?.cardCount, 2)
            XCTAssertEqual(afterRepeat.selectedDeck?.dueCount, 1)
            XCTAssertEqual(afterRepeat.selectedDeck?.nextReview, due)
            _ = try await reopened.grade(money, as: .easy, now: now)
            let rated = try await reopened.nextReview(in: phone, now: due)
            XCTAssertEqual(rated?.word.id, river.word.id)
            XCTAssertEqual(rated?.word.text, "川辺")
            XCTAssertEqual(rated?.revision, 1)
            XCTAssertEqual(rated?.intervalSeconds, 86_400)
            let otherDeck = try await reopened.importStudyText(preview, to: desktop, now: now)
            XCTAssertEqual(otherDeck, 2)
        }
    }

    func testSimpleTextImportDeduplicatesOnlyExactMappedTextAndRollsBackOnWriteFailure() async throws {
        try await withLibrary { directory, library in
            let document = try StudyTextImport(data: Data("\u{FEFF}桜\tCherry blossom\r\n桜\tCherry tree\t\r\n桜\tCherry blossom\r\n".utf8))
            XCTAssertEqual(document.columns, [0, 1, 2])
            XCTAssertTrue(document.metadata.isEmpty)
            let preview = try XCTUnwrap(document.preview(.init(word: 0, definition: 1, sentence: 2)))
            XCTAssertEqual(preview.notes.map(\.definition), ["Cherry blossom", "Cherry tree", "Cherry blossom"])
            XCTAssertTrue(preview.notes.allSatisfy { $0.sentence.isEmpty })
            try await assignGeneralLanguage(library)
            let overview = try await library.learningOverview()
            let deck = try XCTUnwrap(overview.selectedDeckID)
            let url = directory.appending(path: "library.sqlite")
            try seedLibrary(at: url, sql: """
                CREATE TRIGGER fail_second_import BEFORE INSERT ON learning_cards
                WHEN EXISTS (SELECT 1 FROM saved WHERE id = NEW.word_id AND text = 'Cherry tree')
                BEGIN SELECT RAISE(ABORT, 'Injected write failure'); END;
                """)
            do {
                _ = try await library.importStudyText(preview, to: deck)
                XCTFail("Expected the second card to fail.")
            } catch {
                let db = try Database(url: url)
                for table in ["saved", "learning_cards"] {
                    let count = try db.evaluate("SELECT COUNT(*) FROM \(table)") {
                        let statement = $0
                        return try Database.rows(statement) { sqlite3_column_int64(statement, 0) }.first
                    }
                    XCTAssertEqual(count, 0, "The failed import must roll back \(table).")
                }
            }
            try seedLibrary(at: url, sql: "DROP TRIGGER fail_second_import")
            let count = try await library.importStudyText(preview, to: deck)
            let repeatCount = try await library.importStudyText(preview, to: deck)
            XCTAssertEqual(count, 2)
            XCTAssertEqual(repeatCount, 0)
        }
    }

    func testTextImportRejectsAnUnclosedQuoteBeforePreviewOrWrites() async throws {
        try await withLibrary { directory, library in
            try await assignGeneralLanguage(library)
            let original = try await library.learningOverview()
            let deck = try XCTUnwrap(original.selectedDeckID)
            let url = directory.appending(path: "Unclosed.tsv")
            let text = """
                #separator:tab
                first\tFirst definition
                second\tSecond definition
                broken\t"Multiline
                definition"\t"Unclosed sentence
                later\tAnother definition
                """
            try Data(text.utf8).write(to: url)
            do {
                let document = try StudyTextImport.read(url)
                let preview = try XCTUnwrap(document.preview(document.suggestedMapping))
                _ = try await library.importStudyText(preview, to: deck)
                XCTFail("An unclosed quoted field must prevent preview and import.")
            } catch {
                XCTAssertEqual(error as? StudyTextImportError, .unterminatedQuote(5))
            }
            let after = try await library.learningOverview()
            XCTAssertEqual(after.selectedDeckID, original.selectedDeckID)
            XCTAssertEqual(after.decks, original.decks)
            let db = try Database(url: directory.appending(path: "library.sqlite"))
            let savedCount = try db.evaluate("SELECT COUNT(*) FROM saved") { statement in
                try Database.rows(statement) { sqlite3_column_int64(statement, 0) }.first
            }
            XCTAssertEqual(savedCount, 0)
        }
    }

    func testTextImportReadsAnkiNotesInPlainTextExport() throws {
        // Anki 26.09.5 exported these synthetic notes with HTML, GUID, note type, deck, and tags enabled.
        let export = """
            #separator:tab
            #html:true
            #guid column:1
            #notetype column:2
            #deck column:3
            #tags column:6
            "cdk#M$jcU!"\tBasic\tDefault\tharbor-fixture\t船を停める場所<br>Test line 2\t
            Bn)M,6+V*]\tBasic\tDefault\tcypress-fixture\t糸杉 &amp; test text\t

            """
        let document = try StudyTextImport(data: Data(export.utf8))
        XCTAssertEqual(document.metadata, [.guid: 0, .notetype: 1, .deck: 2, .tags: 5])
        XCTAssertEqual(document.columns, [3, 4])
        let preview = try XCTUnwrap(document.preview(document.suggestedMapping))
        XCTAssertTrue(preview.issues.isEmpty)
        XCTAssertEqual(preview.notes.map(\.word), ["harbor-fixture", "cypress-fixture"])
        XCTAssertEqual(preview.notes.map(\.definition), ["船を停める場所\nTest line 2", "糸杉 & test text"])
    }

    func testTextImportReportsInvalidHeadersAndBoundsAndTreatsHTMLAsPlainText() throws {
        func parse(_ text: String) throws -> StudyTextImport { try StudyTextImport(data: Data(text.utf8)) }

        let invalid: [(String, StudyTextImportError)] = [
            ("#separator:comma\na,b", .invalidHeader(1)),
            ("#html:maybe\na\tb", .invalidHeader(1)),
            ("#guid column:0\na\tb", .invalidHeader(1)),
            ("#guid column:65\na\tb", .invalidHeader(1)),
            ("#guid column:3\na\tb", .missingColumn),
            ("#guid column:1\n#tags column:1\na\tb", .invalidHeader(2)),
            ("#notetype column:1\nOne\ta\tb\nTwo\tb\ta", .mixedNoteTypes),
            (String(repeating: "a\tb\n", count: 5_001), .rowLimit),
            (String(repeating: "a\t", count: 64) + "b", .columnLimit),
            (String(repeating: "a", count: 16_385) + "\tb", .cellLimit),
            (String(repeating: "x", count: StudyTextImport.fileLimit + 1), .fileSize),
        ]
        for (text, expected) in invalid {
            XCTAssertThrowsError(try parse(text)) { XCTAssertEqual($0 as? StudyTextImportError, expected) }
        }
        XCTAssertThrowsError(try StudyTextImport(data: Data([0xFF]))) {
            XCTAssertEqual($0 as? StudyTextImportError, .encoding)
        }
        let html = try parse("""
            #html:true
            harbor\t<a href='https://example.invalid/' onclick='never()'>港 &amp; 湾</a><br>&#x6d77;<script>never()</script><img src='https://example.invalid/a.png'>[sound:never.mp3]\t
            """)
        let preview = try XCTUnwrap(html.preview(html.suggestedMapping))
        XCTAssertEqual(preview.notes.first?.definition, "港 & 湾\n海")
        XCTAssertNil(html.preview(.init(word: 0, definition: 0)))
        let literal = try parse("#html:false\nless\t<b>小さい</b>")
        XCTAssertEqual(literal.preview(literal.suggestedMapping)?.notes.first?.definition, "<b>小さい</b>")
    }

    func testSavedDefinitionSurvivesReopenWithoutDuplicates() async throws {
        try await withLibrary { directory, library in
            _ = try await library.importArchive(at: fixture("TestDictionary"))
            let matches = try await library.lookup(["cedar"])
            let definition = try XCTUnwrap(matches.first)
            try await assignGeneralLanguage(library)
            try await library.save(definition)
            try await library.save(definition)

            let reopened = LocalLibrary(directory: directory)
            let overview = try await reopened.learningOverview()
            let deck = try XCTUnwrap(overview.selectedDeck)
            let due = try await reopened.nextReview(in: deck.id)
            let dictionary = try await reopened.dictionaries()
            XCTAssertEqual(deck.cardCount, 1)
            XCTAssertEqual(deck.dueCount, 1)
            XCTAssertEqual(due?.word.term, "cedar")
            XCTAssertEqual(due?.word.text, definition.text)
            XCTAssertNil(due?.studyContext)
            XCTAssertEqual(dictionary.first?.count, 3)
        }
    }

    func testStudyContextUsesTheTappedSentenceAndKeepsOriginalPunctuation() throws {
        let texts = [
            ("Cedar grows here. She pointed to the cedar by the path!", "cedar",
             "She pointed to the cedar by the path!"),
            ("まず本文。彼は「学校に行った。」次の文。", "行った", "彼は「学校に行った。」"),
            ("今天下雨。明天去公園！後天見。", "公園", "明天去公園！"),
            ("وصل القطار؟ رأيت نخلة هناك! انتهى.", "نخلة", "رأيت نخلة هناك!"),
            ("There were 2.5 rows of trees. Next came a field.", "trees", "There were 2.5 rows of trees."),
        ]
        for (text, tapped, expected) in texts {
            let offset = (text as NSString).range(of: tapped, options: .backwards).location
            let context = try XCTUnwrap(StudyContext.atTap(in: text, offset: offset, sourceLabel: "  Field notes  "))
            XCTAssertEqual(context.excerpt, expected)
            XCTAssertEqual(context.sourceLabel, "Field notes")
        }
        XCTAssertNil(StudyContext.atTap(in: "“cedar!”", offset: 3, sourceLabel: "Title only"))
        XCTAssertNil(StudyContext.atTap(in: "cedar. Other words.", offset: 3))
        XCTAssertNil(StudyContext.atTap(in: "The cedar path.", offset: 99))
    }

    func testStudyContextClipsOnWordBoundariesAroundTheTap() throws {
        let text = String(repeating: "walk along the narrow path ", count: 30) +
            "a cedar grew " + String(repeating: "beside the old stone wall ", count: 30)
        let offset = (text as NSString).range(of: "cedar").location + 2
        let context = try XCTUnwrap(StudyContext.atTap(in: text, offset: offset))
        XCTAssertLessThanOrEqual(context.excerpt.utf16.count, 160)
        XCTAssertTrue(context.excerpt.contains("a cedar grew"))
        XCTAssertTrue(context.excerpt.hasPrefix("…"))
        XCTAssertTrue(context.excerpt.hasSuffix("…"))
        let complete = Set(text.split(separator: " "))
        XCTAssertTrue(context.excerpt.dropFirst().dropLast().split(separator: " ").allSatisfy { complete.contains($0) })
        XCTAssertNil(context.sourceLabel)
    }

    func testLookupContextPersistsPerCardWithoutReplacingAnExistingReview() async throws {
        try await withLibrary { directory, library in
            _ = try await library.importArchive(at: fixture("TestDictionary"))
            try await assignGeneralLanguage(library)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let general = try await library.learningOverview(now: now).selectedDeckID
            let publicDeck = try XCTUnwrap(general)
            let text = "We followed the cedar path."
            let offset = (text as NSString).range(of: "cedar").location
            let input = DictionaryInput.tap(in: text, at: offset, kind: .web, documentID: "fixture", unitID: "path")
            let request = LookupRequest(candidates: ["cedar"], upperHalf: true, japanese: nil, dictionaryInput: input,
                                        studyContext: StudyContext.atTap(in: text, offset: offset, sourceLabel: "Field notes"))
            let page = try await library.lookupPage(request, progress: nil, pageSize: 8)
            let definition = try XCTUnwrap(page.definitions.first)
            try await library.save(definition, to: publicDeck, studyContext: request.studyContext, now: now)
            let first = try await library.nextReview(in: publicDeck, now: now)
            let card = try XCTUnwrap(first)
            let due = try await library.grade(card, as: .good, now: now)
            try await library.save(definition, to: publicDeck, now: now)

            try await library.createLearningDeck("Other", language: try XCTUnwrap(LanguageTag("en")))
            let other = try await library.learningOverview(now: now).selectedDeckID
            let contextlessDeck = try XCTUnwrap(other)
            try await library.save(definition, to: contextlessDeck, now: now)
            let reopened = LocalLibrary(directory: directory)
            let scheduled = try await reopened.nextReview(in: publicDeck, now: due)
            let contextless = try await reopened.nextReview(in: contextlessDeck, now: now)
            XCTAssertEqual(scheduled?.word, contextless?.word)
            XCTAssertEqual(scheduled?.word.text, definition.text)
            XCTAssertEqual(scheduled?.studyContext?.excerpt, text)
            XCTAssertEqual(scheduled?.studyContext?.sourceLabel, "Field notes")
            XCTAssertEqual(scheduled?.intervalSeconds, 86_400)
            XCTAssertEqual(scheduled?.revision, 1)
            XCTAssertNotNil(contextless)
            XCTAssertNil(contextless?.studyContext)
            let overview = try await reopened.learningOverview(now: now)
            XCTAssertEqual(overview.decks.first { $0.id == publicDeck }?.nextReview, due)
        }
    }

    func testLegacySavedWordsMigrateOnceIntoGeneralDeck() async throws {
        try await withLibrary { directory, library in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try seedLegacyLibrary(at: directory.appending(path: "library.sqlite"))

            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let overview = try await library.learningOverview(now: now)
            let deck = try XCTUnwrap(overview.selectedDeck)
            XCTAssertEqual(deck.name, "General")
            XCTAssertEqual(deck.cardCount, 1)
            XCTAssertEqual(deck.dueCount, 1)
            let next = try await library.nextReview(in: deck.id, now: now)
            let card = try XCTUnwrap(next)
            XCTAssertEqual(card.word, SavedWord(id: 7, term: "cedar", reading: "see-der",
                                                text: "An evergreen tree.", dictionary: "Legacy Fixture"))
            XCTAssertNil(card.studyContext)
            let due = try await library.grade(card, as: .good, now: now)

            let reopened = LocalLibrary(directory: directory)
            let persisted = try await reopened.learningOverview(now: now)
            XCTAssertEqual(persisted.selectedDeck?.cardCount, 1)
            XCTAssertEqual(persisted.selectedDeck?.dueCount, 0)
            XCTAssertEqual(persisted.selectedDeck?.nextReview, due)
            let revisited = try await reopened.nextReview(in: deck.id, now: due)
            XCTAssertEqual(revisited?.word, card.word)
            XCTAssertEqual(revisited?.intervalSeconds, 86_400)
        }
    }

    func testDeckSelectionAndReviewHistoryAreIndependentAcrossDecksAndProfiles() async throws {
        try await withLibrary { directory, library in
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let original = try await library.learningOverview(now: now)
            let general = try XCTUnwrap(original.selectedDeck)
            let language = try XCTUnwrap(LanguageTag("en"))
            try await library.assignDeckLanguage(general.id, language: language)
            try await library.createLearningDeck("  English  ", language: language)
            let afterCreation = try await library.learningOverview(now: now)
            let english = try XCTUnwrap(afterCreation.selectedDeck)
            XCTAssertEqual(english.name, "English")
            XCTAssertEqual(afterCreation.decks.map(\.name), ["General", "English"])
            do {
                try await library.createLearningDeck("ｅｎｇｌｉｓｈ", language: language)
                XCTFail("Expected duplicate deck name to be rejected.")
            } catch LearningError.duplicateDeckName {}

            let definition = Definition(id: 1, term: "cedar", reading: "", text: "An evergreen tree.", dictionary: "Fixture")
            try await library.save(definition, to: general.id, now: now)
            try await library.save(definition, now: now)
            let destinations = try await library.savedDecks(for: [definition])
            XCTAssertEqual(destinations[definition.id], Set([general.id, english.id]))
            let next = try await library.nextReview(in: english.id, now: now)
            let card = try XCTUnwrap(next)
            let due = try await library.grade(card, as: .easy, now: now)
            XCTAssertEqual(due, now.addingTimeInterval(4 * 86_400))
            try await library.save(definition, to: english.id, now: now)
            do {
                _ = try await library.grade(card, as: .again, now: due)
                XCTFail("A stale card must not be graded twice.")
            } catch LearningError.reviewChanged {}

            let reopened = LocalLibrary(directory: directory)
            let persisted = try await reopened.learningOverview(now: now)
            XCTAssertEqual(persisted.selectedDeckID, english.id)
            XCTAssertEqual(persisted.decks.map(\.cardCount), [1, 1])
            XCTAssertEqual(persisted.decks.map(\.dueCount), [1, 0])
            XCTAssertEqual(persisted.selectedDeck?.nextReview, due)
            let ready = try await reopened.nextReview(in: english.id, now: due)
            XCTAssertEqual(ready?.word, card.word)

            try await reopened.createProfile("Other")
            let profiles = try await reopened.profiles()
            let other = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let visible = try await other.learningOverview(now: now)
            XCTAssertEqual(visible.decks.map(\.id), [general.id, english.id])
            XCTAssertNil(visible.selectedDeck)
            XCTAssertTrue(visible.decks.allSatisfy { !$0.directlyLinked })
            try await other.selectLearningDeck(english.id)
            let independentSelection = try await other.learningOverview(now: now)
            XCTAssertEqual(independentSelection.selectedDeckID, english.id)
            let unlinkedVocabulary = try await other.pageVocabulary()
            XCTAssertTrue(unlinkedVocabulary.entries.isEmpty)
            try await other.setDeckLinked(english.id, linked: true)
            let afterLink = try await other.learningOverview(now: now)
            XCTAssertTrue(afterLink.selectedDeck?.directlyLinked == true)
            let readyInOther = try await other.nextReview(in: english.id, now: due)
            XCTAssertEqual(readyInOther, ready)
            let nextDue = try await other.grade(try XCTUnwrap(readyInOther), as: .good, now: due)
            let reflected = try await reopened.learningOverview(now: due)
            XCTAssertEqual(reflected.selectedDeck?.nextReview, nextDue)
            try await other.setDeckLinked(english.id, linked: false)
            let afterUnlink = try await other.learningOverview(now: due)
            XCTAssertFalse(afterUnlink.selectedDeck?.directlyLinked == true)
            XCTAssertEqual(afterUnlink.selectedDeck?.cardCount, 1)
            XCTAssertEqual(afterUnlink.selectedDeck?.nextReview, nextDue)
            let theirProfile = try await other.profiles()
            XCTAssertEqual(theirProfile.active.id, profiles.active.id)
        }
    }

    func testReviewRatingsSetDistinctIntervalsAndPriorIntervalAffectsScheduling() {
        XCTAssertEqual(ReviewRating.allCases.map { $0.interval(after: 0) }, [600, 21_600, 86_400, 345_600])
        XCTAssertEqual(ReviewRating.again.interval(after: 345_600), 600)
        XCTAssertEqual(ReviewRating.good.interval(after: 345_600), 691_200)
        XCTAssertEqual(ReviewRating.easy.interval(after: 365 * 86_400), 365 * 86_400)
    }

    func testVersionOneLibraryKeepsDefaultDictionariesAndScheduledCards() async throws {
        try await withLibrary { directory, library in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try seedVersionOneLibrary(at: directory.appending(path: "library.sqlite"))
            let now = Date(timeIntervalSince1970: 1_800_000_000)

            let migrated = try await library.profiles()
            XCTAssertEqual(migrated.profiles.map(\.id), [LocalLibrary.defaultLearningProfile])
            XCTAssertEqual(migrated.active.name, "Default")
            let original = try await library.profileDictionaries()
            XCTAssertEqual(original.map(\.enabled), [true, true])
            let first = try await library.lookup(["cedar"])
            XCTAssertEqual(first.map(\.text), ["A cedar from First.", "A cedar from Second.", "A reading from First."])
            let learning = try await library.learningOverview(now: now)
            XCTAssertEqual(learning.selectedDeck?.name, "Previously selected")
            XCTAssertEqual(learning.selectedDeck?.cardCount, 1)
            XCTAssertEqual(learning.selectedDeck?.dueCount, 0)
            XCTAssertEqual(learning.selectedDeck?.nextReview, now.addingTimeInterval(3_600))
            XCTAssertTrue(learning.selectedDeck?.directlyLinked == true)
            XCTAssertNil(learning.selectedDeck?.language)
            let migratedDeckID = try XCTUnwrap(learning.selectedDeckID)
            let pending = try await library.nextReview(in: migratedDeckID, now: now.addingTimeInterval(3_600))
            XCTAssertNotNil(pending)
            let duplicate = Definition(id: 77, term: "cedar", reading: "", text: "Legacy", dictionary: "Fixture")
            do {
                try await library.save(duplicate, to: migratedDeckID, now: now)
                XCTFail("An unassigned deck must prompt before accepting new cards.")
            } catch LearningError.deckLanguageRequired {}

            try await library.moveDictionary(original[1].id, up: true)
            let reordered = try await library.lookup(["cedar"])
            XCTAssertEqual(reordered.map(\.text), ["A cedar from Second.", "A cedar from First.", "A reading from First."])
            try await library.setDictionary(original[1].id, enabled: false)
            let filtered = try await library.lookup(["cedar"])
            XCTAssertEqual(filtered.map(\.text), ["A cedar from First.", "A reading from First."])

            try await library.createProfile("  日本語  ")
            let created = try await library.profiles()
            XCTAssertEqual(created.active.name, "日本語")
            let japanese = LocalLibrary(directory: directory, learningProfile: created.active.id)
            let japaneseDictionaries = try await japanese.profileDictionaries()
            XCTAssertEqual(japaneseDictionaries.map(\.id), original.map(\.id))
            XCTAssertEqual(japaneseDictionaries.map(\.enabled), [false, false])
            let withoutDictionaries = try await japanese.lookup(["cedar"])
            XCTAssertTrue(withoutDictionaries.isEmpty)
            let independent = try await japanese.learningOverview(now: now)
            XCTAssertNil(independent.selectedDeck)
            XCTAssertEqual(independent.decks.map(\.id), learning.decks.map(\.id))
            XCTAssertTrue(independent.decks.allSatisfy { !$0.directlyLinked })
            let settings = SearchSettings(engine: .google, language: .japanese)
            try await japanese.setSearch(settings)
            try await japanese.setDictionary(original[1].id, enabled: true)
            let isolatedResults = try await japanese.lookup(["cedar"])
            XCTAssertEqual(isolatedResults.map(\.text), ["A cedar from Second."])

            let reopened = LocalLibrary(directory: directory)
            let persisted = try await reopened.profiles()
            XCTAssertEqual(persisted.active.id, created.active.id)
            XCTAssertEqual(persisted.active.search, settings)
            try await reopened.selectProfile(migrated.active.id)
            let restored = try await reopened.profiles()
            XCTAssertEqual(restored.active.search, SearchSettings(engine: .google, language: .automatic))
            let priorities = try await reopened.profileDictionaries()
            XCTAssertEqual(priorities.map(\.id), [original[1].id, original[0].id])
            XCTAssertEqual(priorities.map(\.enabled), [false, true])
            let restoredLearning = try await reopened.learningOverview(now: now)
            XCTAssertEqual(restoredLearning.selectedDeck, learning.selectedDeck)
        }
    }

    func testLookupReportsAssignmentReadFailureWhenThereIsNoMatch() async throws {
        try await withLibrary { directory, library in
            _ = try await library.importArchive(at: fixture("TestDictionary"))
            let database = try Database(url: directory.appending(path: "library.sqlite"))
            try database.execute("ALTER TABLE profile_dictionaries RENAME COLUMN target_language TO unavailable_language")

            let cedar = LookupRequest(candidates: ["cedar"], upperHalf: true, japanese: nil)
            let known = try await library.lookupPage(cedar, progress: nil, pageSize: 8)
            XCTAssertEqual(known.definitions.first?.term, "cedar")

            let unknown = LookupRequest(candidates: ["driftmarker"], upperHalf: true, japanese: nil)
            do {
                _ = try await library.lookupPage(unknown, progress: nil, pageSize: 8)
                XCTFail("Expected the lookup to report that dictionary assignments could not be read.")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Browlingo couldn’t access the local library.")
            }
        }
    }

    func testNewImportEnablesOnlyImportingProfileAndReimportKeepsChoices() async throws {
        try await withLibrary { directory, library in
            try await library.createProfile("Island study")
            do {
                try await library.createProfile("ISLAND STUDY")
                XCTFail("Expected a duplicate profile name to be rejected.")
            } catch ProfileError.duplicateName {}
            let profiles = try await library.profiles()
            let island = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let cedar = LookupRequest(candidates: ["cedar"], upperHalf: true, japanese: nil)
            let uninstalled = try await island.lookupPage(cedar, progress: nil, pageSize: 8)
            XCTAssertEqual(uninstalled.setup, .importDictionary)
            let archive = try fixture("TestDictionary")
            let imported = try await island.importArchive(at: archive)
            let enabled = try await island.profileDictionaries()
            let inactive = try await library.profileDictionaries()
            XCTAssertEqual(enabled, [ProfileDictionary(dictionary: imported, enabled: true)])
            XCTAssertEqual(inactive, [ProfileDictionary(dictionary: imported, enabled: false)])
            let reimported = try await library.importArchive(at: archive)
            XCTAssertEqual(reimported.id, imported.id)
            let unchanged = try await library.profileDictionaries()
            XCTAssertEqual(unchanged, inactive)
            let noDefinition = try await library.lookup(["cedar"])
            XCTAssertTrue(noDefinition.isEmpty)
            let disabled = try await library.lookupPage(cedar, progress: nil, pageSize: 8)
            XCTAssertEqual(disabled.setup, .dictionaryAssignments)
            let matched = try await island.lookupPage(cedar, progress: nil, pageSize: 8)
            XCTAssertEqual(matched.definitions.first?.term, "cedar")
            XCTAssertNil(matched.setup)
            let unknown = LookupRequest(candidates: ["driftmarker"], upperHalf: true, japanese: nil)
            let noMatch = try await island.lookupPage(unknown, progress: nil, pageSize: 8)
            XCTAssertTrue(noMatch.definitions.isEmpty)
            XCTAssertNil(noMatch.setup)

            let id = profiles.active.id
            try await library.renameProfile(id, to: "  ISLAND STUDY  ")
            do {
                try await library.renameProfile(id, to: " default ")
                XCTFail("Expected a duplicate profile name to be rejected.")
            } catch ProfileError.duplicateName {}
            do {
                try await library.renameProfile(id, to: " ")
                XCTFail("Expected an empty profile name to be rejected.")
            } catch ProfileError.invalidName {}
            do {
                try await library.renameProfile("missing", to: "Another")
                XCTFail("Expected a missing profile to be rejected.")
            } catch ProfileError.unavailable {}

            let reopened = LocalLibrary(directory: directory)
            let restored = try await reopened.profiles()
            XCTAssertEqual(restored.active.id, id)
            XCTAssertEqual(restored.active.name, "ISLAND STUDY")
            XCTAssertEqual(restored.profiles.first?.name, "Default")
            let renamedProfile = LocalLibrary(directory: directory, learningProfile: id)
            let assignments = try await renamedProfile.profileDictionaries()
            XCTAssertEqual(assignments, enabled)
        }
    }

    func testLanguageTagNormalization() {
        XCTAssertEqual(LanguageTag("  ZH_hant_tw  ")?.rawValue, "zh-Hant-TW")
        XCTAssertEqual(LanguageTag("eng_US"), LanguageTag("en-US"))
        XCTAssertEqual(LanguageTag("JPN"), LanguageTag("ja"))
        XCTAssertNotEqual(LanguageTag("zh"), LanguageTag("zh-Hant"))
        for invalid in ["", "und", "mul", "en--US", "ja-JP-extra-extra", "日本語", "en\u{0}", "en,ja"] {
            XCTAssertNil(LanguageTag(invalid), invalid)
        }
    }

    func testStudyLanguagesFollowEnabledDictionarySourcesAndKeepHistory() async throws {
        try await withLibrary { directory, library in
            let english = try XCTUnwrap(LanguageTag("en"))
            let japanese = try XCTUnwrap(LanguageTag("ja"))
            let french = try XCTUnwrap(LanguageTag("fr"))
            let archive = try fixture("TestJapaneseDictionary")
            let declared = try await library.importArchive(at: fixture("TestEnglishInflectionDictionary"))
            let missing = try await library.importArchive(at: archive)
            let before = try await library.profileDictionaries()
            XCTAssertEqual(before.first?.sourceLanguage, english)
            XCTAssertEqual(before.first?.definitionLanguage, english)
            XCTAssertEqual(ProfileDictionary.studyLanguages(in: before), [english])
            try await library.setDictionaryLanguage(missing.id, language: japanese, definitions: false)
            try await library.setDictionaryLanguage(missing.id, language: french, definitions: true)
            let configured = try await library.profileDictionaries()
            XCTAssertEqual(ProfileDictionary.studyLanguages(in: configured), [english, japanese])
            do {
                try await library.setDictionaryLanguage(declared.id, language: japanese, definitions: true)
                XCTFail("Declared metadata must be preferred.")
            } catch ProfileError.dictionaryUnavailable {}
            try await library.setDictionary(missing.id, enabled: false)
            try await library.setDictionaryLanguage(missing.id, language: english, definitions: true)
            let reimported = try await library.importArchive(at: archive)
            XCTAssertEqual(reimported.id, missing.id)
            let disabled = try await library.profileDictionaries()
            XCTAssertEqual(ProfileDictionary.studyLanguages(in: disabled), [english])
            XCTAssertEqual(disabled.last?.assignedLanguage, japanese)
            let historical = try await library.dictionaryLanguageHistory()
            XCTAssertEqual(historical, [english, french, japanese])
            try await library.createProfile("Separate")
            let profiles = try await library.profiles()
            let other = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let separate = try await other.profileDictionaries()
            XCTAssertTrue(ProfileDictionary.studyLanguages(in: separate).isEmpty)
            XCTAssertNil(separate.last?.assignedLanguage)
            try seedLibrary(at: directory.appending(path: "library.sqlite"), sql: """
                PRAGMA foreign_keys = ON;
                DELETE FROM dictionaries WHERE id = \(missing.id);
                """)
            let reopened = LocalLibrary(directory: directory)
            let retained = try await reopened.dictionaryLanguageHistory()
            XCTAssertEqual(retained, [english, french, japanese])
        }
    }

    func testLanguageSearchOptionsShareCandidatesWithoutSharingSelection() async throws {
        try await withLibrary { directory, library in
            let tag = try XCTUnwrap(LanguageTag("ko"))
            let defaultSearch = SearchSettings(engine: .baidu, language: .automatic)
            try await library.setSearch(defaultSearch)
            try await library.addLanguageSearchCandidate(tag: tag, engine: .google)
            try await library.addLanguageSearchCandidate(tag: tag, engine: .naver)
            let options = try await library.languageSearchCandidates()
            let google = try XCTUnwrap(options.first { $0.engine == .google })
            let naver = try XCTUnwrap(options.first { $0.engine == .naver })
            try await library.setLanguageSearchCandidate(google.id, enabled: true)
            try await library.setCandidateResultsLanguage(google.id, language: .korean)
            let first = try await library.languageSearchCandidates()
            XCTAssertEqual(first.first?.activeSettings, SearchSettings(engine: .google, language: .korean))
            try await library.createProfile("Other")
            let overview = try await library.profiles()
            let other = LocalLibrary(directory: directory, learningProfile: overview.active.id)
            let shared = try await other.languageSearchCandidates()
            XCTAssertEqual(shared.map(\.id), options.map(\.id))
            XCTAssertTrue(shared.allSatisfy { $0.activeSettings == nil })
            try await other.setLanguageSearchCandidate(naver.id, enabled: true)
            let alternate = try await other.languageSearchCandidates()
            XCTAssertEqual(LanguageSearchCandidate.settings(for: tag, options: alternate, default: defaultSearch).engine, .naver)
            let untouched = try await library.languageSearchCandidates()
            XCTAssertEqual(untouched.first?.activeSettings, first.first?.activeSettings)
            try await library.setLanguageSearchCandidate(naver.id, enabled: true)
            let replacement = try await library.languageSearchCandidates()
            XCTAssertEqual(replacement.compactMap(\.activeSettings).map(\.engine), [.naver])
            try await library.setLanguageSearchCandidate(naver.id, enabled: false)
            let off = try await library.languageSearchCandidates()
            XCTAssertEqual(LanguageSearchCandidate.settings(for: tag, options: off, default: defaultSearch), defaultSearch)
        }
    }

    func testSearchDetectionFallbackAndExplicitURLBypass() throws {
        let en = try XCTUnwrap(LanguageTag("en"))
        let ko = try XCTUnwrap(LanguageTag("ko"))
        XCTAssertNil(SearchLanguageDetection.language(for: "hello") { _ in en })
        XCTAssertNil(SearchLanguageDetection.language(for: "English words 전혀 다른 문자입니다") { _ in en })
        XCTAssertNil(SearchLanguageDetection.language(for: "this query is difficult to identify") { _ in nil })
        XCTAssertEqual(SearchLanguageDetection.language(for: "several independent English words") { _ in en }, en)
        XCTAssertNil(SearchLanguageDetection.language(for: "these four words here other words are mixed") { value in
            value.hasPrefix("other") ? ko : en
        })
        var checked = false
        let url = try BrowserAddress.resolve("https://example.org/some-words") { _ in
            checked = true
            return nil
        }
        XCTAssertFalse(checked)
        XCTAssertEqual(url?.host, "example.org")
        let search = try BrowserAddress.resolve("these are search keywords") { _ in
            SearchSettings(engine: .naver, language: .automatic)
        }
        XCTAssertEqual(search?.host, "m.search.naver.com")
    }

    func testAutomaticTranslationResolvesEquivalentStudyTagsBeforeOtherLanguages() throws {
        let traditional = try XCTUnwrap(LanguageTag("zh-Hant"))
        let taiwan = try XCTUnwrap(LanguageTag("zh-TW"))
        let expandedTraditional = try XCTUnwrap(LanguageTag("zh-Hant-TW"))
        let simplified = try XCTUnwrap(LanguageTag("zh-Hans"))
        let china = try XCTUnwrap(LanguageTag("zh-CN"))
        let explicitSimplifiedInTaiwan = try XCTUnwrap(LanguageTag("zh-Hans-TW"))
        let generic = try XCTUnwrap(LanguageTag("zh"))
        let english = try XCTUnwrap(LanguageTag("en"))
        let japanese = try XCTUnwrap(LanguageTag("ja"))
        let french = try XCTUnwrap(LanguageTag("fr"))

        var preferences = WebTranslationPreferences(otherTarget: "en")
        XCTAssertNil(preferences.target(for: taiwan, studyLanguages: [traditional]))
        XCTAssertNil(preferences.target(for: china, studyLanguages: [simplified]))
        XCTAssertEqual(preferences.target(for: taiwan, studyLanguages: [explicitSimplifiedInTaiwan]), english)

        preferences.studyTargets = ["zh-Hant": "ja", "zh": "fr"]
        XCTAssertEqual(preferences.target(for: taiwan, studyLanguages: [traditional]), japanese)
        XCTAssertEqual(preferences.target(for: taiwan, studyLanguages: [generic, traditional]), japanese)
        XCTAssertEqual(preferences.target(for: china, studyLanguages: [traditional]), english)
        XCTAssertEqual(preferences.target(for: simplified, studyLanguages: [traditional]), english)
        XCTAssertEqual(preferences.target(for: explicitSimplifiedInTaiwan, studyLanguages: [traditional]), english)
        XCTAssertEqual(preferences.target(for: china, studyLanguages: [generic, traditional]), french)
        XCTAssertEqual(preferences.target(for: taiwan, studyLanguages: [expandedTraditional, traditional]), japanese)

        XCTAssertNil(preferences.target(for: taiwan, studyLanguages: [traditional, taiwan]))
        preferences.studyTargets[taiwan.rawValue] = french.rawValue
        XCTAssertEqual(preferences.target(for: taiwan, studyLanguages: [traditional, taiwan]), french)
    }

    func testTranslationRulesKeepScopeDisplaysAndProfilesIndependent() async throws {
        let en = try XCTUnwrap(LanguageTag("en"))
        let ja = try XCTUnwrap(LanguageTag("ja"))
        let fr = try XCTUnwrap(LanguageTag("fr"))
        try await withLibrary { directory, library in
            let initial = try await library.webTranslationPreferences()
            XCTAssertEqual(initial, WebTranslationPreferences())
            let configured = WebTranslationPreferences(pageDisplay: .parallel, selectionDisplay: .translationOnly,
                                                       studyTargets: ["ja": "fr"], otherTarget: "en")
            try await library.setWebTranslationPreferences(configured)
            let reopened = LocalLibrary(directory: directory)
            let result = try await reopened.webTranslationPreferences()
            XCTAssertEqual(result.display(for: .page), .parallel)
            XCTAssertEqual(result.display(for: .selection), .translationOnly)
            XCTAssertEqual(result.target(for: ja, studyLanguages: [ja, fr]), fr)
            XCTAssertNil(result.target(for: fr, studyLanguages: [ja, fr]))
            XCTAssertEqual(result.target(for: ja, studyLanguages: [fr]), en)
            try await reopened.createProfile("Other")
            let profiles = try await reopened.profiles()
            let other = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let off = try await other.webTranslationPreferences()
            XCTAssertFalse(off.hasAutomaticTargets)
        }
    }

    func testDeckRelevanceChoosesExactlyOneGroup() throws {
        let ja = try XCTUnwrap(LanguageTag("ja"))
        let source = [ja]
        let linked = LearningDeck(id: 1, name: "One", cardCount: 0, dueCount: 0, nextReview: nil,
                                  language: ja, directlyLinked: true)
        let matching = LearningDeck(id: 2, name: "Two", cardCount: 0, dueCount: 0, nextReview: nil,
                                    language: ja, directlyLinked: false)
        let other = LearningDeck(id: 3, name: "Three", cardCount: 0, dueCount: 0, nextReview: nil,
                                 language: nil, directlyLinked: false)
        XCTAssertEqual([linked, matching, other].map { DeckRelevance.classify($0, languages: source) }, [.linked, .language, .other])
    }

    func testVocabularyKnownRequiresSuccessfulMatureReviewInActiveProfile() async throws {
        try await withLibrary { directory, library in
            let term = Definition(id: 1, term: "cedar", reading: "", text: "Evergreen", dictionary: "Fixture")
            let start = Date(timeIntervalSince1970: 1_000_000)
            try await assignGeneralLanguage(library)
            try await library.save(term, now: start)
            let overview = try await library.learningOverview(now: start)
            let deck = try XCTUnwrap(overview.selectedDeckID)
            var clock = start
            let new = try await library.pageVocabulary()
            XCTAssertEqual(new.entries, [.init(term: "cedar", status: .unlearned)])

            for expected in [WordStudyStatus.learning, .known] {
                let next = try await library.nextReview(in: deck, now: clock)
                let card = try XCTUnwrap(next)
                clock = try await library.grade(card, as: .easy, now: clock)
                let vocabulary = try await library.pageVocabulary()
                XCTAssertEqual(vocabulary.entries, [.init(term: "cedar", status: expected)])
            }
            let next = try await library.nextReview(in: deck, now: clock)
            let mature = try XCTUnwrap(next)
            _ = try await library.grade(mature, as: .hard, now: clock)
            let afterHard = try await library.pageVocabulary()
            XCTAssertEqual(afterHard.entries, [.init(term: "cedar", status: .learning)])

            try await library.createProfile("Japanese")
            let profiles = try await library.profiles()
            let other = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let otherVocabulary = try await other.pageVocabulary()
            XCTAssertTrue(otherVocabulary.entries.isEmpty)
        }
    }

    func testReadingListPersistsOriginalSnapshotAndKeepsProfilesSeparate() async throws {
        try await withLibrary { directory, library in
            let url = "https://example.invalid/reading?edition=2#term"
            let date = Date(timeIntervalSince1970: 12345)
            let coverage = try XCTUnwrap(PageCoverage(known: 3, total: 5, partial: true))
            try await library.savePage(url: url, title: "First title", coverage: coverage, now: date)
            try await library.savePage(url: url, title: "Changed", coverage: nil, now: date.addingTimeInterval(60))
            let reopened = LocalLibrary(directory: directory)
            let pages = try await reopened.readingList()
            let original = try XCTUnwrap(pages.first)
            XCTAssertEqual(pages.count, 1)
            XCTAssertEqual(original.title, "First title")
            XCTAssertEqual(original.savedAt, date)
            XCTAssertEqual(original.coverage, coverage)
            XCTAssertEqual(original.url.absoluteString, url)

            try await library.createProfile("French")
            let profiles = try await library.profiles()
            let other = LocalLibrary(directory: directory, learningProfile: profiles.active.id)
            let empty = try await other.readingList()
            XCTAssertTrue(empty.isEmpty)
            try await other.removePage(original.id)
            let stillSaved = try await reopened.readingList()
            XCTAssertEqual(stillSaved, pages)
            try await other.savePage(url: url, title: "", coverage: nil, now: date)
            let otherPages = try await other.readingList()
            XCTAssertEqual(otherPages.first?.title, "example.invalid")
            XCTAssertNil(otherPages.first?.coverage)
            try await reopened.removePage(original.id)
            let removed = try await reopened.readingList()
            XCTAssertTrue(removed.isEmpty)
        }
    }

    func testReadingListAddressesRequireExplicitHTTPWithoutCredentials() throws {
        XCTAssertEqual(try BrowserAddress.explicitPageURL("https://example.invalid/path?q=a%20b").host, "example.invalid")
        for invalid in ["look this up", "example.invalid", "//example.invalid", "https://user:pass@example.invalid",
                        "file:///private.html", "javascript:alert(1)", "https://example.invalid:99999",
                        "https://example.invalid/spaced path"] {
            XCTAssertThrowsError(try BrowserAddress.explicitPageURL(invalid), invalid)
        }
    }

    func testAddressFieldPreservesExplicitAndBareWebAddresses() throws {
        let search = SearchSettings(engine: .naver, language: .automatic)
        for (input, expected) in [
            (" http://example.invalid:8080/a?q=b#c ", "http://example.invalid:8080/a?q=b#c"),
            ("example.invalid/read?q=cedar#note", "https://example.invalid/read?q=cedar#note"),
            ("//example.invalid/path", "https://example.invalid/path"),
            ("[::1]:8080/read", "https://[::1]:8080/read"),
            ("localhost:8080/read", "https://localhost:8080/read"),
            ("intranet:8080/read", "https://intranet:8080/read"),
        ] {
            XCTAssertEqual(try BrowserAddress.resolve(input, search: search)?.absoluteString, expected, input)
        }
        XCTAssertNotNil(try BrowserAddress.resolve("https://例え.テスト/辞書", search: nil))
        XCTAssertNil(try BrowserAddress.resolve("   ", search: search))
        for invalid in ["file:///private/data", "javascript: alert(1)", "data:text/plain,hello", "https:",
                        "https:80", "https://", "https://user:pass@example.invalid", "/private/file", "foo\nbar"] {
            XCTAssertThrowsError(try BrowserAddress.resolve(invalid, search: search), invalid)
        }
        XCTAssertThrowsError(try BrowserAddress.resolve("cedar tree", search: nil))
    }

    func testKeywordSearchEncodesMultilingualTermsAndUsesProfileEngine() throws {
        let query = "辞書 + 바다 & می‌روم#"
        let examples: [(SearchSettings, String, String, String, String?)] = [
            (SearchSettings(engine: .google, language: .japanese), "www.google.com", "/search", "q", "lang_ja"),
            (SearchSettings(engine: .google, language: .simplifiedChinese), "www.google.com", "/search", "q", "lang_zh-CN"),
            (SearchSettings(engine: .naver, language: .japanese), "m.search.naver.com", "/search.naver", "query", nil),
            (SearchSettings(engine: .baidu, language: .automatic), "www.baidu.com", "/s", "wd", nil),
        ]
        for (search, host, path, parameter, language) in examples {
            let url = try XCTUnwrap(BrowserAddress.resolve(query, search: search))
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "https")
            XCTAssertEqual(parts.host, host)
            XCTAssertEqual(parts.path, path)
            XCTAssertNil(parts.fragment)
            XCTAssertEqual(parts.queryItems?.first(where: { $0.name == parameter })?.value, query)
            XCTAssertEqual(parts.queryItems?.first(where: { $0.name == "lr" })?.value, language)
            XCTAssertEqual(parts.queryItems?.count, language == nil ? 1 : 2)
            XCTAssertTrue(parts.percentEncodedQuery?.contains("%2B") == true)
        }
    }

    private func seedLegacyLibrary(at url: URL) throws {
        try seedLibrary(at: url, sql: """
            CREATE TABLE saved(
                id INTEGER PRIMARY KEY, term TEXT NOT NULL, reading TEXT NOT NULL, text TEXT NOT NULL,
                dictionary TEXT NOT NULL, UNIQUE(term, reading, text, dictionary)
            );
            INSERT INTO saved VALUES (7, 'cedar', 'see-der', 'An evergreen tree.', 'Legacy Fixture');
            """)
    }

    private func seedVersionOneLibrary(at url: URL) throws {
        try seedLegacyLibrary(at: url)
        try seedLibrary(at: url, sql: """
            CREATE TABLE dictionaries(id INTEGER PRIMARY KEY, title TEXT NOT NULL UNIQUE, revision TEXT NOT NULL, count INTEGER NOT NULL);
            INSERT INTO dictionaries VALUES (7, 'First Fixture', '1', 2), (9, 'Second Fixture', '1', 1);
            CREATE TABLE definitions(
                id INTEGER PRIMARY KEY, dictionary_id INTEGER NOT NULL REFERENCES dictionaries(id) ON DELETE CASCADE,
                term TEXT NOT NULL, reading TEXT NOT NULL, term_key TEXT NOT NULL, reading_key TEXT NOT NULL,
                text TEXT NOT NULL, score REAL NOT NULL
            );
            INSERT INTO definitions VALUES
                (1, 7, 'cedar', '', 'cedar', '', 'A cedar from First.', 1),
                (2, 7, 'alder', 'cedar', 'alder', 'cedar', 'A reading from First.', 10),
                (3, 9, 'cedar', '', 'cedar', '', 'A cedar from Second.', 99);
            CREATE TABLE learning_decks(
                id INTEGER PRIMARY KEY, profile_key TEXT NOT NULL, name TEXT NOT NULL, name_key TEXT NOT NULL,
                UNIQUE(profile_key, name_key)
            );
            CREATE TABLE learning_selection(
                profile_key TEXT PRIMARY KEY, deck_id INTEGER NOT NULL REFERENCES learning_decks(id)
            );
            CREATE TABLE learning_cards(
                deck_id INTEGER NOT NULL REFERENCES learning_decks(id) ON DELETE CASCADE,
                word_id INTEGER NOT NULL REFERENCES saved(id) ON DELETE CASCADE,
                due_at REAL NOT NULL, interval_seconds INTEGER NOT NULL DEFAULT 0,
                revision INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(deck_id, word_id)
            );
            INSERT INTO learning_decks VALUES (1, 'default', 'General', 'general'), (2, 'default', 'Previously selected', 'previously selected');
            INSERT INTO learning_selection VALUES ('default', 2);
            INSERT INTO learning_cards VALUES (2, 7, 1800003600, 86400, 3);
            PRAGMA user_version = 1;
            """)
    }

    private func seedLibrary(at url: URL, sql: String) throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        let handle = try XCTUnwrap(database)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
    }
}

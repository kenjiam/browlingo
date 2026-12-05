import Foundation
import PDFKit
import XCTest
@testable import Browlingo

final class MediaReaderTests: XCTestCase {
    func testSRTBOMInvalidBlocksAndHalfOpenIntervals() throws {
        let source = "\u{FEFF}1\r\n00:00:00,500 --> 00:00:01,500\r\n<i>cedar</i> &amp; fern\r\n\r\n" +
            "2\r\nnot a timing line\r\nignored\r\n\r\n" +
            "3\r\n00:00:01,500 --> 00:00:02,000\r\nharbor"
        let track = try SubtitleTrack(data: Data(source.utf8))
        XCTAssertEqual(track.cues.map(\.text), ["cedar & fern", "harbor"])
        XCTAssertEqual(track.skipped, 1)
        XCTAssertTrue(track.active(at: 0.49).isEmpty)
        XCTAssertEqual(track.active(at: 0.5).map(\.text), ["cedar & fern"])
        XCTAssertEqual(track.active(at: 1.5).map(\.text), ["harbor"])
        XCTAssertTrue(track.active(at: 2.0).isEmpty)
    }

    func testWebVTTMetadataPositionsOutOfOrderCuesAndOverlap() throws {
        let source = """
        WEBVTT - example

        NOTE skip this block
        00:00.000 --> 00:05.000
        not a cue

        STYLE
        ::cue { color: red }

        caption-id
        00:02.000 --> 00:04.000 line:90%
        <v Speaker>harbor</v>

        00:00.000 --> 00:05.000
        cedar
        """
        let track = try SubtitleTrack(data: Data(source.utf8))
        XCTAssertEqual(track.cues.map(\.text), ["cedar", "harbor"])
        XCTAssertEqual(track.skipped, 0)
        XCTAssertEqual(track.active(at: 2).map(\.text), ["cedar", "harbor"])
        XCTAssertEqual(track.active(at: 4).map(\.text), ["cedar"])
        XCTAssertTrue(track.active(at: .infinity).isEmpty)
    }

    func testBundledSubtitleTrackKeepsCueBoundaries() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "TestSubtitleTrack", withExtension: "vtt"))
        let track = try SubtitleTrack(data: Data(contentsOf: url))
        XCTAssertEqual(track.cues.count, 2)
        XCTAssertTrue(track.active(at: -0.01).isEmpty)
        XCTAssertEqual(track.active(at: 0).map(\.text), ["A round sign marks the cedar path."])
        XCTAssertEqual(track.active(at: 1.999).map(\.text), ["A round sign marks the cedar path."])
        XCTAssertEqual(track.active(at: 2).map(\.text), ["A blue square slides toward the harbor."])
        XCTAssertEqual(track.active(at: 17.999).map(\.text), ["A blue square slides toward the harbor."])
        XCTAssertTrue(track.active(at: 18).isEmpty)
    }

    func testTranscriptHasNoPlaybackTimingAndImportLimitsApply() throws {
        let track = try SubtitleTrack(data: Data("cedar\n\nharbor".utf8), plainTranscript: true)
        XCTAssertEqual(track.cues.map(\.timeLabel), ["Line 1", "Line 2"])
        XCTAssertTrue(track.cues.allSatisfy { $0.start == nil && $0.end == nil })
        XCTAssertTrue(track.active(at: 0).isEmpty)
        XCTAssertThrowsError(try SubtitleTrack(data: Data([0xff, 0x00])))
        XCTAssertThrowsError(try SubtitleTrack(data: Data("WEBVTT\n\nNOTE only".utf8)))
        XCTAssertThrowsError(try SubtitleTrack(data: Data(repeating: 65, count: SubtitleTrack.maxBytes + 1), plainTranscript: true))
    }

    func testMediaURLsUseHTTPSWithoutCredentials() throws {
        XCTAssertEqual(try ReaderMediaURL.https("https://example.test/media.m3u8").path, "/media.m3u8")
        XCTAssertThrowsError(try ReaderMediaURL.https("http://example.test/movie.mp4"))
        XCTAssertThrowsError(try ReaderMediaURL.https("https://name@example.test/movie.mp4"))
        XCTAssertThrowsError(try ReaderMediaURL.https("https://www.youtube.com/watch?v=synthetic"))

    }

    func testWordRangesKeepOriginalTextAndNormalizeSavedVocabularyKeys() {
        let text = "A CEDAR, near the harbor."
        let words = MediaLexicon.words(in: text)
        XCTAssertEqual(words.map(\.term), ["A", "CEDAR", "near", "the", "harbor"])
        XCTAssertEqual(String(text[words[1].range]), "CEDAR")
        XCTAssertEqual(MediaLexicon.key(" ＣＥＤＡＲ "), "cedar")
        let request = MediaLexicon.lookupRequest(in: text, words: words, at: 1)
        XCTAssertEqual(request.candidates, ["CEDAR"])
        XCTAssertNil(request.japanese)
    }

    func testMediaLookupCarriesJapaneseContextAtTappedSuffix() throws {
        let text = "🌿 学に行った。cedar"
        let suffix = try XCTUnwrap(text.range(of: "った"))
        let word = MediaWord(range: suffix, term: "った")
        let request = MediaLexicon.lookupRequest(in: text, words: [word], at: 0)
        XCTAssertEqual(request.candidates, ["った"])
        let context = try XCTUnwrap(request.japanese)
        XCTAssertEqual(context.text, "学に行った")
        XCTAssertEqual(context.offset, 3)
        XCTAssertTrue(context.nearbySpans().contains("行った"))

        let pdfOffset = text[..<suffix.lowerBound].utf16.count
        XCTAssertEqual(MediaLexicon.japaneseContext(in: text, utf16Offset: pdfOffset)?.offset, 3)
        XCTAssertNil(MediaLexicon.japaneseContext(in: text, utf16Offset: -1))
        XCTAssertNil(MediaLexicon.japaneseContext(in: text, utf16Offset: text.utf16.count))
    }

    func testHighestActiveProfileStatusWinsForEquivalentTerms() {
        let vocabulary = PageVocabulary(entries: [
            .init(term: "Cedar", status: .unlearned),
            .init(term: " ＣＥＤＡＲ ", status: .known),
            .init(term: "harbor", status: .learning)
        ], partial: false)
        XCTAssertEqual(MediaLexicon.statuses(vocabulary), ["cedar": .known, "harbor": .learning])
    }

    @MainActor
    func testPDFKitSelectsOnlyTheTappedOccurrenceFromSyntheticPDF() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "TestReader", withExtension: "pdf"))
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(pdf.pageCount, 2)
        let imagePage = try XCTUnwrap(pdf.page(at: 1))
        XCTAssertTrue((imagePage.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let page = try XCTUnwrap(pdf.page(at: 0))
        let extracted = try XCTUnwrap(page.string)
        let repeatedWord = try NSRegularExpression(pattern: "cedar")
        let ranges = repeatedWord.matches(in: extracted, range: NSRange(location: 0, length: extracted.utf16.count))
            .map(\.range)
        XCTAssertEqual(ranges.count, 2)
        let first = try XCTUnwrap(ranges.first.flatMap { page.selection(for: $0) }).bounds(for: page)
        let second = try XCTUnwrap(ranges.dropFirst().first.flatMap { page.selection(for: $0) }).bounds(for: page)
        let (request, selection) = try XCTUnwrap(PDFTextHit.at(CGPoint(x: second.midX, y: second.midY), on: page,
                                                              text: extracted, upperHalf: false))
        XCTAssertEqual(request.candidates, ["cedar"])
        XCTAssertFalse(request.upperHalf)
        XCTAssertEqual(selection.bounds(for: page), second)
        XCTAssertFalse(selection.bounds(for: page).intersects(first))
        let input = try XCTUnwrap(request.dictionaryInput)
        switch input.entryPoint {
        case .tap(let offset):
            XCTAssertTrue(NSLocationInRange(input.sourceOffset + offset, ranges[1]))
        case .selection(let span):
            XCTAssertEqual(NSRange(location: input.sourceOffset + span.start, length: span.end - span.start), ranges[1])
        case .field:
            XCTFail("A PDF lookup must retain its original position.")
        }
        let mapped = DictionarySelection(input: input, text: "cedar", segments: [ranges[1]])
        XCTAssertEqual(PDFTextHit.validatedBounds(mapped, on: page, text: extracted), [second])
        let mismatched = DictionarySelection(input: input, text: "harbor", segments: [ranges[1]])
        XCTAssertNil(PDFTextHit.validatedBounds(mismatched, on: page, text: extracted))
        XCTAssertTrue(page.annotations.contains { annotation in
            let destination = (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination
            return annotation.bounds.intersects(first) && destination?.page === pdf.page(at: 1)
        })
        let word = try XCTUnwrap(extracted.range(of: "evergreen"))
        let wordBounds = try XCTUnwrap(page.selection(for: NSRange(word, in: extracted))).bounds(for: page)
        let (phrase, exact) = try XCTUnwrap(PDFTextHit.at(CGPoint(x: wordBounds.midX, y: wordBounds.midY),
                                                        on: page, text: extracted, upperHalf: false))
        XCTAssertEqual(phrase.sourceWord, "evergreen")
        XCTAssertTrue(phrase.candidates.contains("evergreen tree"))
        XCTAssertEqual(exact.bounds(for: page), wordBounds)
    }

    func testPDFLookupAnchorClipsToItsContentFrame() throws {
        let viewport = CGRect(x: 20, y: 40, width: 200, height: 400)
        let word = CGRect(x: 200, y: 140, width: 40, height: 20)
        let anchor = try XCTUnwrap(PDFLookupGeometry.anchor(for: word, in: viewport))
        XCTAssertEqual(anchor.left, 0.9, accuracy: 0.0001)
        XCTAssertEqual(anchor.right, 1, accuracy: 0.0001)
        XCTAssertEqual(anchor.top, 0.25, accuracy: 0.0001)
        XCTAssertEqual(anchor.bottom, 0.3, accuracy: 0.0001)
        XCTAssertNil(PDFLookupGeometry.anchor(for: word.offsetBy(dx: 40, dy: 0), in: viewport))
        XCTAssertNil(PDFLookupGeometry.anchor(for: .null, in: viewport))
    }

    @MainActor
    func testPDFLibraryPositionIsOptionalAndBoundToTheFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resume = folder.appending(path: "Reader.plist")
        let first = folder.appending(path: "First.pdf")
        let second = folder.appending(path: "Second.pdf")
        for url in [first, second] { try Data([0]).write(to: url) }
        let library = ReaderLibrary(resumeFile: resume)
        let bookmarked = try PublicationResume.bookmark(for: first)
        let opened = library.open(.pdf, title: "First", source: bookmarked)
        let older = library.open(.pdf, title: "Second", source: try PublicationResume.bookmark(for: second))
        let digest = Data(repeating: 1, count: 32)
        let position = PDFReadingPosition(digest: digest, x: 25, y: 240, scaleRelativeToFit: 2.2)
        library.update(opened.id) {
            $0.page = 2
            $0.pdfPosition = position
        }
        library.update(older.id) { $0.page = 1 }
        XCTAssertNil(library.issue)

        let reloaded = ReaderLibrary(resumeFile: resume)
        let restored = reloaded.open(.pdf, title: "First", source: try PublicationResume.bookmark(for: first))
        XCTAssertEqual(restored.id, opened.id)
        XCTAssertEqual(restored.page, 2)
        XCTAssertEqual(restored.pdfPosition, position)
        let crop = CGRect(x: 0, y: 0, width: 420, height: 520)
        XCTAssertTrue(position.matches(digest, in: crop))
        XCTAssertFalse(position.matches(Data(repeating: 2, count: 32), in: crop))
        XCTAssertFalse(PDFReadingPosition(digest: digest, x: 25, y: .infinity, scaleRelativeToFit: 2.2)
            .matches(digest, in: crop))
        let independent = try XCTUnwrap(reloaded.entries.first { $0.id == older.id })
        XCTAssertEqual(independent.page, 1)
        XCTAssertNil(independent.pdfPosition)
    }

    @MainActor
    func testMediaLibraryMigratesAndKeepsIdentityDirectionAndCompanionAcrossReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resume = folder.appending(path: "Reader-test.plist")
        let book = folder.appending(path: "Book.epub")
        let video = folder.appending(path: "Video.mp4")
        let captions = folder.appending(path: "Captions.vtt")
        for url in [book, video, captions] { try Data([0]).write(to: url) }
        let bookBookmark = try PublicationResume.bookmark(for: book)
        let videoBookmark = try PublicationResume.bookmark(for: video)
        let captionsBookmark = try PublicationResume.bookmark(for: captions)
        try PublicationResume(kind: .epub, source: bookBookmark, images: nil, title: "Book",
                              index: 1, path: "two.xhtml").save(to: resume)

        let library = ReaderLibrary(resumeFile: resume)
        let migrated = try XCTUnwrap(library.entries.first)
        XCTAssertEqual(migrated.kind, .epub)
        XCTAssertEqual(migrated.position(in: ["one.xhtml", "two.xhtml"]), 1)
        XCTAssertNil(migrated.epubPosition)
        let opened = library.open(.epub, title: "Book", source: try PublicationResume.bookmark(for: book))
        XCTAssertEqual(opened.id, migrated.id)
        let position = EPUBReadingPosition(digest: Data(repeating: 1, count: 32),
                                           text: .init(nodePath: [3, 0], offset: 42, lineTop: -4))
        library.update(opened.id) {
            $0.direction = .rightToLeft
            $0.epubPosition = position
        }
        let savedVideo = library.open(.video, title: "Video", source: videoBookmark)
        library.update(savedVideo.id) { $0.companion = captionsBookmark }
        XCTAssertNil(library.issue)

        let reloaded = ReaderLibrary(resumeFile: resume)
        XCTAssertEqual(reloaded.entries.count, 2)
        let savedBook = try XCTUnwrap(reloaded.entries.first { $0.id == opened.id })
        XCTAssertEqual(savedBook.direction, .rightToLeft)
        XCTAssertEqual(savedBook.epubPosition, position)
        XCTAssertTrue(savedBook.epubPosition?.matches(position.digest) == true)
        XCTAssertFalse(savedBook.epubPosition?.matches(Data(repeating: 2, count: 32)) == true)
        let reopened = reloaded.open(.video, title: "Video", source: videoBookmark)
        XCTAssertEqual(reopened.id, savedVideo.id)
        let companion = try XCTUnwrap(reopened.companion)
        XCTAssertEqual(try PublicationResume.resolve(companion).resolvingSymlinksInPath(), captions.resolvingSymlinksInPath())
        XCTAssertNotNil(PublicationResume.load(from: resume))
    }

    @MainActor
    func testEPUBReopenSelectsLatestCompatibleCatalogPosition() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Fixture.epub")
        let replacement = folder.appending(path: "Replacement.epub")
        try Data([1]).write(to: source)
        try Data([2]).write(to: replacement)
        let bookmark = try PublicationResume.bookmark(for: source)
        let library = ReaderLibrary(resumeFile: folder.appending(path: "Reader-test.plist"))
        let entry = library.open(.epub, title: "Fixture", source: bookmark)
        let digest = Data(repeating: 1, count: 32)
        let beforeTap = EPUBReadingPosition(digest: digest, text: .init(nodePath: [0], offset: 2, lineTop: 0))
        let duringImport = EPUBReadingPosition(digest: digest, text: .init(nodePath: [1], offset: 5, lineTop: -4))
        let pages = ["first.xhtml", "second.xhtml"]

        library.update(entry.id) {
            $0.pagePath = pages[0]
            $0.epubPosition = beforeTap
        }
        let tapped = try XCTUnwrap(library.entries.first)

        func finishImport(capturing capture: EPUBReadingPosition? = nil) async -> Data {
            await Task.yield()
            if let capture {
                library.update(tapped.id) {
                    $0.page = 1
                    $0.pagePath = pages[1]
                    $0.epubPosition = capture
                    $0.direction = .rightToLeft
                }
            }
            return digest
        }

        let firstDigest = await finishImport()
        let unchanged = try library.reopenedEPUBEntry(tapped, digest: firstDigest)
        XCTAssertEqual(unchanged.epubPosition, beforeTap)
        XCTAssertEqual(unchanged.position(in: pages), 0)

        let secondDigest = await finishImport(capturing: duringImport)
        let latest = try library.reopenedEPUBEntry(tapped, digest: secondDigest)
        XCTAssertEqual(tapped.epubPosition, beforeTap)
        XCTAssertEqual(latest.epubPosition, duringImport)
        XCTAssertEqual(latest.position(in: pages), 1)
        XCTAssertEqual(latest.direction, .rightToLeft)

        let changedDigest = Data(repeating: 2, count: 32)
        let fallback = try library.reopenedEPUBEntry(tapped, digest: changedDigest)
        XCTAssertNil(fallback.epubPosition)
        XCTAssertEqual(fallback.position(in: pages), 1)
        XCTAssertEqual(library.entries.first?.epubPosition, duringImport)

        let missing = ReaderLibrary(resumeFile: folder.appending(path: "Empty.plist"))
        XCTAssertThrowsError(try missing.reopenedEPUBEntry(tapped, digest: digest))
        XCTAssertTrue(missing.entries.isEmpty)

        let replacementBookmark = try PublicationResume.bookmark(for: replacement)
        library.update(tapped.id) { $0.source = replacementBookmark }
        XCTAssertThrowsError(try library.reopenedEPUBEntry(tapped, digest: digest))
        XCTAssertEqual(library.entries.first?.source, replacementBookmark)
    }


    @MainActor
    func testSuspendedEPUBReopenCannotWriteAfterCatalogRecreation() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "Fixture.epub")
        try Data([1]).write(to: source)
        let resume = folder.appending(path: "Reader-A.plist")
        let original = ReaderLibrary(resumeFile: resume)
        let entry = original.open(.epub, title: "Fixture", source: try PublicationResume.bookmark(for: source))
        original.update(entry.id) { $0.pagePath = "first.xhtml" }
        let snapshot = try XCTUnwrap(original.entries.first)
        let owner = ReaderCatalogOwner()
        let firstGeneration = owner.generation
        owner.register(original, generation: firstGeneration)
        try owner.checkCurrent(original)

        let digest = Data(repeating: 1, count: 32)
        var finishImport: CheckedContinuation<Void, Never>?
        var reopen: Task<ReaderLibraryEntry?, Error>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            reopen = Task { @MainActor in
                await withCheckedContinuation { continuation in
                    finishImport = continuation
                    started.resume()
                }
                try owner.checkCurrent(original)
                let current = try original.reopenedEPUBEntry(snapshot, digest: digest)
                original.opened(current)
                return current
            }
        }

        owner.invalidate()
        let other = ReaderLibrary(resumeFile: folder.appending(path: "Reader-B.plist"))
        owner.register(other, generation: owner.generation)
        try owner.checkCurrent(other)
        owner.invalidate()
        let recreated = ReaderLibrary(resumeFile: resume)
        owner.register(recreated, generation: owner.generation)
        let position = EPUBReadingPosition(digest: digest, text: .init(nodePath: [1], offset: 4, lineTop: 0))
        recreated.update(entry.id) {
            $0.page = 1
            $0.pagePath = "second.xhtml"
            $0.epubPosition = position
        }
        owner.register(original, generation: firstGeneration)
        try owner.checkCurrent(recreated)
        finishImport?.resume()
        do {
            let resumed = try await reopen?.value
            XCTFail("Invalidated reopen continued to presentation: \(resumed != nil)")
        } catch is CancellationError {}

        let persisted = try XCTUnwrap(ReaderLibrary(resumeFile: resume).entries.first)
        XCTAssertEqual(persisted.id, snapshot.id)
        XCTAssertEqual(persisted.pagePath, "second.xhtml")
        XCTAssertEqual(persisted.epubPosition, position)
        XCTAssertEqual(original.entries.first?.openedAt, snapshot.openedAt)

        // A new catalog can replace the old owner even without a profile transition.
        let sameGeneration = ReaderLibrary(resumeFile: resume)
        owner.register(sameGeneration, generation: owner.generation)
        XCTAssertThrowsError(try owner.checkCurrent(recreated))
        try owner.checkCurrent(sameGeneration)
        let cancelled = Task { @MainActor in try owner.checkCurrent(sameGeneration) }
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("Cancelled reopen passed the current-owner check")
        } catch is CancellationError {}
    }

    @MainActor
    func testDelayedEPUBCaptureCannotReplaceNewerCommittedChapter() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resume = folder.appending(path: "Reader-A.plist")
        let original = ReaderLibrary(resumeFile: resume)
        let entry = original.open(.epub, title: "Fixture", source: Data([1]))
        let owner = ReaderCatalogOwner()
        owner.register(original, generation: owner.generation)
        let digest = Data(repeating: 1, count: 32)
        let old = try XCTUnwrap(owner.epubPositionWriter(for: entry.id, in: original, digest: digest))
        let oldAnchor = EPUBReadingPosition(digest: digest, text: .init(nodePath: [0], offset: 1, lineTop: 0))
        old.save(page: 0, path: "first.xhtml", change: .text(oldAnchor), userInitiated: true)

        owner.invalidate()
        let current = ReaderLibrary(resumeFile: resume)
        owner.register(current, generation: owner.generation)
        let newer = try XCTUnwrap(owner.epubPositionWriter(for: entry.id, in: current, digest: digest))
        newer.save(page: 1, path: "second.xhtml", change: .chapter, userInitiated: true)
        current.update(entry.id) { $0.direction = .rightToLeft }
        let before = try XCTUnwrap(ReaderLibrary(resumeFile: resume).entries.first)
        XCTAssertEqual(before.pagePath, "second.xhtml")
        XCTAssertNil(before.epubPosition)

        old.save(page: 0, path: "first.xhtml", change: .text(oldAnchor), userInitiated: true)
        old.save(page: 0, path: "first.xhtml", change: .chapter, userInitiated: true)
        let after = try XCTUnwrap(ReaderLibrary(resumeFile: resume).entries.first)
        XCTAssertEqual(after, before)
        XCTAssertEqual(after.direction, .rightToLeft)

        let newerAnchor = EPUBReadingPosition(digest: digest, text: .init(nodePath: [1], offset: 4, lineTop: -2))
        newer.save(page: 1, path: "second.xhtml", change: .text(newerAnchor), userInitiated: true)
        old.save(page: 0, path: "first.xhtml", change: .text(oldAnchor), userInitiated: true)
        XCTAssertEqual(ReaderLibrary(resumeFile: resume).entries.first?.epubPosition, newerAnchor)
    }

    @MainActor
    func testRevisedEPUBSharesPositionOrderingWithTheSameCatalogRow() throws {
        for newerCommitIsGenuine in [true, false] {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let resume = folder.appending(path: "Reader-A.plist")
            let original = ReaderLibrary(resumeFile: resume)
            let bookmark = Data([1])
            let entry = original.open(.epub, title: "Fixture", source: bookmark)
            let originalDigest = Data(repeating: 1, count: 32)
            let revisedDigest = Data(repeating: 2, count: 32)
            let originalAnchor = EPUBReadingPosition(digest: originalDigest, text: .init(nodePath: [0], offset: 3, lineTop: 0))
            let revisedAnchor = EPUBReadingPosition(digest: revisedDigest, text: .init(nodePath: [1], offset: 7, lineTop: -2))
            let owner = ReaderCatalogOwner()
            owner.register(original, generation: owner.generation)
            let delayed = try XCTUnwrap(owner.epubPositionWriter(for: entry.id, in: original, digest: originalDigest))

            owner.invalidate()
            let current = ReaderLibrary(resumeFile: resume)
            owner.register(current, generation: owner.generation)
            let revised = try XCTUnwrap(owner.epubPositionWriter(for: entry.id, in: current, digest: revisedDigest))
            revised.save(page: 1, path: "second.xhtml", change: .text(revisedAnchor), userInitiated: newerCommitIsGenuine)
            let beforeClose = try XCTUnwrap(ReaderLibrary(resumeFile: resume).entries.first)
            XCTAssertEqual(beforeClose.id, entry.id)
            XCTAssertEqual(beforeClose.source, bookmark)
            XCTAssertEqual(beforeClose.page, 1)
            XCTAssertEqual(beforeClose.pagePath, "second.xhtml")
            XCTAssertEqual(beforeClose.epubPosition, revisedAnchor)

            delayed.save(page: 0, path: "first.xhtml", change: .text(originalAnchor), userInitiated: true)
            let afterClose = try XCTUnwrap(ReaderLibrary(resumeFile: resume).entries.first)
            if newerCommitIsGenuine {
                XCTAssertEqual(afterClose, beforeClose)
            } else {
                XCTAssertEqual(afterClose.page, 0)
                XCTAssertEqual(afterClose.pagePath, "first.xhtml")
                XCTAssertEqual(afterClose.epubPosition, originalAnchor)
            }
        }
    }

    @MainActor
    func testFinalEPUBCaptureSurvivesUnrelatedPassiveAndFailedWrites() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resume = folder.appending(path: "Reader-A.plist")
        let original = ReaderLibrary(resumeFile: resume)
        let entry = original.open(.epub, title: "Fixture", source: Data([1]))
        let owner = ReaderCatalogOwner()
        let digest = Data(repeating: 1, count: 32)
        let old = try XCTUnwrap(owner.epubPositionWriter(for: entry.id, in: original, digest: digest))
        let anchor = EPUBReadingPosition(digest: digest, text: .init(nodePath: [0], offset: 3, lineTop: 0))

        let current = ReaderLibrary(resumeFile: resume)
        owner.register(current, generation: owner.generation)
        let newer = try XCTUnwrap(owner.epubPositionWriter(for: entry.id, in: current, digest: digest))
        newer.save(page: 0, path: "first.xhtml", change: .text(nil), userInitiated: false)
        XCTAssertEqual(current.entries.first?.pagePath, "first.xhtml")
        newer.save(page: 0, path: "first.xhtml", change: .chapter, userInitiated: true)

        let otherBook = current.open(.epub, title: "Other fixture", source: Data([2]))
        let otherBookWriter = try XCTUnwrap(owner.epubPositionWriter(for: otherBook.id, in: current, digest: digest))
        otherBookWriter.save(page: 2, path: "third.xhtml", change: .chapter, userInitiated: true)
        // Another profile with the same entry UUID still has its own storage directory.
        let profileB = folder.appending(path: "Reader-B.plist")
        let pathB = profileB.deletingPathExtension().appendingPathExtension("media")
        try FileManager.default.copyItem(at: resume.deletingPathExtension().appendingPathExtension("media"), to: pathB)
        let otherProfile = ReaderLibrary(resumeFile: profileB)
        owner.invalidate()
        owner.register(otherProfile, generation: owner.generation)
        let otherProfileWriter = try XCTUnwrap(owner.epubPositionWriter(for: entry.id, in: otherProfile, digest: digest))
        otherProfileWriter.save(page: 3, path: "fourth.xhtml", change: .chapter, userInitiated: true)
        owner.invalidate()
        owner.register(current, generation: owner.generation)

        let media = resume.deletingPathExtension().appendingPathExtension("media")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: media.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: media.path) }
        newer.save(page: 4, path: "failed.xhtml", change: .chapter, userInitiated: true)
        XCTAssertNotNil(current.issue)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: media.path)

        current.update(entry.id) {
            $0.title = "Updated fixture"
            $0.direction = .rightToLeft
        }
        let metadata = try XCTUnwrap(current.entries.first { $0.id == entry.id })
        old.save(page: 0, path: "first.xhtml", change: .text(anchor), userInitiated: true)
        let persisted = ReaderLibrary(resumeFile: resume)
        let saved = try XCTUnwrap(persisted.entries.first { $0.id == entry.id })
        XCTAssertEqual(saved.epubPosition, anchor)
        XCTAssertEqual(saved.pagePath, "first.xhtml")
        XCTAssertEqual(saved.title, metadata.title)
        XCTAssertEqual(saved.direction, metadata.direction)
        XCTAssertEqual(saved.openedAt, metadata.openedAt)
        XCTAssertEqual(current.entries.first { $0.id == entry.id }, saved)
        XCTAssertEqual(persisted.entries.first { $0.id == otherBook.id }?.pagePath, "third.xhtml")
        XCTAssertEqual(ReaderLibrary(resumeFile: profileB).entries.first { $0.id == entry.id }?.pagePath, "fourth.xhtml")

        current.update(entry.id) { $0.source = Data([3]) }
        let replacement = try XCTUnwrap(current.entries.first { $0.id == entry.id })
        XCTAssertNotEqual(replacement.source, entry.source)
        old.save(page: 2, path: "obsolete.xhtml", change: .chapter, userInitiated: true)
        XCTAssertEqual(ReaderLibrary(resumeFile: resume).entries.first { $0.id == entry.id }, replacement)
    }
}

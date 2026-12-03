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
}

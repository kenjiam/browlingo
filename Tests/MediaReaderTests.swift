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

    func testTranscriptHasNoPlaybackTimingAndImportLimitsApply() throws {
        let track = try SubtitleTrack(data: Data("cedar\n\nharbor".utf8), plainTranscript: true)
        XCTAssertEqual(track.cues.map(\.timeLabel), ["Line 1", "Line 2"])
        XCTAssertTrue(track.cues.allSatisfy { $0.start == nil && $0.end == nil })
        XCTAssertTrue(track.active(at: 0).isEmpty)
        XCTAssertThrowsError(try SubtitleTrack(data: Data([0xff, 0x00])))
        XCTAssertThrowsError(try SubtitleTrack(data: Data("WEBVTT\n\nNOTE only".utf8)))
        XCTAssertThrowsError(try SubtitleTrack(data: Data(repeating: 65, count: SubtitleTrack.maxBytes + 1), plainTranscript: true))
    }

    func testMediaURLsUseHTTPSAndYouTubeCanonicalHost() throws {
        XCTAssertEqual(try ReaderMediaURL.https("https://example.test/media.m3u8").path, "/media.m3u8")
        XCTAssertThrowsError(try ReaderMediaURL.https("http://example.test/movie.mp4"))
        XCTAssertThrowsError(try ReaderMediaURL.https("https://name@example.test/movie.mp4"))
        XCTAssertEqual(try ReaderMediaURL.youtube("https://youtu.be/abcDEF123_-?si=ignored").absoluteString,
                       "https://www.youtube.com/watch?v=abcDEF123_-")
        XCTAssertThrowsError(try ReaderMediaURL.youtube("https://youtube.com.example.test/watch?v=abcDEF123_-"))
        XCTAssertThrowsError(try ReaderMediaURL.youtube("https://www.youtube.com/watch?v=invalid"))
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
    func testPDFKitSelectsTextWordFromSyntheticPDF() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "TestReader", withExtension: "pdf"))
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(pdf.pageCount, 2)
        let page = try XCTUnwrap(pdf.page(at: 0))
        let bounds = page.bounds(for: .cropBox)
        XCTAssertEqual(page.selectionForWord(at: CGPoint(x: bounds.midX, y: bounds.midY))?.string, "cedar")
    }
}

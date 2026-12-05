import BrowLingoCore
import Foundation
import Observation
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

enum BrowserMode: String {
    case browsing = "Browsing Mode"
    case reading = "Reading Mode"
}

struct LookupAnchor: Sendable {
    let left: Double
    let top: Double
    let right: Double
    let bottom: Double
    let viewportRevision: Int?

    init?(_ edges: [Double], viewportRevision: Int? = nil) {
        guard edges.count == 4, edges.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
              edges[0] < edges[2], edges[1] < edges[3] else { return nil }
        (left, top, right, bottom) = (edges[0], edges[1], edges[2], edges[3])
        self.viewportRevision = viewportRevision
    }

    func rect(in viewport: CGRect) -> CGRect {
        CGRect(x: viewport.minX + CGFloat(left) * viewport.width,
               y: viewport.minY + CGFloat(top) * viewport.height,
               width: CGFloat(right - left) * viewport.width,
               height: CGFloat(bottom - top) * viewport.height)
    }
}

struct LookupRequest: Sendable {
    let candidates: [String]
    let upperHalf: Bool
    let japanese: JapaneseTapContext?
    let anchor: LookupAnchor?
    let sourceWord: String?
    let dictionaryInput: DictionaryInput?
    let studyContext: StudyContext?

    init(candidates: [String], upperHalf: Bool, japanese: JapaneseTapContext?,
         anchor: LookupAnchor? = nil, sourceWord: String? = nil, dictionaryInput: DictionaryInput? = nil,
         studyContext: StudyContext? = nil) {
        self.candidates = candidates
        self.upperHalf = upperHalf
        self.japanese = japanese
        self.anchor = anchor
        self.sourceWord = sourceWord
        self.dictionaryInput = dictionaryInput
        self.studyContext = studyContext
    }
}

@MainActor
private final class ReadingMessages: NSObject, WKScriptMessageHandler {
    weak var browser: BrowserController?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        browser?.receive(message)
    }
}

@MainActor
private final class ReadingTapRecognizer: UITapGestureRecognizer {
    private(set) var tapLocations: [CGPoint] = []
    private var singleTapStart: (point: CGPoint, time: TimeInterval)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard event.modifierFlags.intersection([.alternate, .command, .control, .shift]).isEmpty else {
            state = .failed
            return
        }
        if numberOfTapsRequired == 1 {
            guard singleTapStart == nil, touches.count == 1, let touch = touches.first, let view else {
                state = .failed
                return
            }
            singleTapStart = (touch.location(in: view), touch.timestamp)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if touches.count == 1, let touch = touches.first, let view {
            let point = touch.location(in: view)
            if let start = singleTapStart {
                let movement = hypot(point.x - start.point.x, point.y - start.point.y)
                guard touch.timestamp - start.time <= 0.35, movement <= 10 else {
                    state = .failed
                    return
                }
            }
            tapLocations.append(point)
        }
        super.touchesEnded(touches, with: event)
    }

    // Observe taps alongside the web view's own gesture recognizers.
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func reset() {
        super.reset()
        tapLocations.removeAll(keepingCapacity: true)
        singleTapStart = nil
    }
}

@MainActor
@Observable
final class BrowserController: NSObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    private(set) var mode = BrowserMode.browsing
    private(set) var currentURL: URL?
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var hasOpenedPage = false
    private(set) var pageRevision = 0
    private(set) var viewportRevision = 0
    private(set) var translationChangedToken: String?
    private(set) var pageTitle = ""
    private(set) var error: String?
    var onLookup: ((LookupRequest?) -> Void)?
    var onPageChange: ((BrowserEntry, Bool) -> Void)?
    var onPageTitleChange: ((BrowserEntry) -> Void)?
    @ObservationIgnored var onEPUBPosition: ((String, EPUBReadingPosition?) -> Void)?

    private struct RequestedNavigation {
        let navigation: WKNavigation
        let recordsHistory: Bool
    }

    private let publication: PublicationSchemeHandler?
    private let allowsStudyContext: Bool
    private let dictionaryDocumentID = UUID().uuidString
    private let world = WKContentWorld.world(name: "BrowlingoReading")
    private let readingSource: String
    private let pageToolsWorld = WKContentWorld.world(name: "BrowlingoPageTools")
    private let pageToolsSource: String?
    private let translationWorld = WKContentWorld.world(name: "BrowlingoTranslation")
    private let translationSource: String?
    private let readingDoubleTap = ReadingTapRecognizer(target: nil, action: nil)
    private let publicationWordTap: ReadingTapRecognizer?
    private var revision = 0
    private var pageIsCommitted = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var requestedNavigation: RequestedNavigation?
    @ObservationIgnored private var activeNavigation: WKNavigation?
    @ObservationIgnored private var activeNavigationRecordsHistory = true
    @ObservationIgnored private var committedPageRecordsHistory = true
    @ObservationIgnored private var userNavigationURL: URL?
    @ObservationIgnored private var committedVisitRevision = 0
    @ObservationIgnored private var reportedVisit: (revision: Int, url: URL)?
    @ObservationIgnored private var epubRestore: (navigation: WKNavigation, text: EPUBReadingPosition.TextLocation)?
    @ObservationIgnored private var epubLookupUnit: String?
    @ObservationIgnored private var epubReadyRevision: Int?
    @ObservationIgnored private var epubUserScrollRevision: Int?
    var epubPositionFollowsUserInput: Bool {
        committedPageRecordsHistory || epubUserScrollRevision == pageRevision
    }
    @ObservationIgnored private var epubCaptureTask: Task<Void, Never>?
    #if DEBUG
    private var testPages: Set<URL> = []
    #endif

    init(publication: PublicationSchemeHandler? = nil, websiteDataStore: WKWebsiteDataStore? = nil,
         privateTab: Bool = false) {
        self.publication = publication
        allowsStudyContext = !privateTab && publication?.containsOCRText != true
        publicationWordTap = publication == nil ? nil : ReadingTapRecognizer(target: nil, action: nil)
        let configuration = WKWebViewConfiguration()
        if let publication {
            configuration.setURLSchemeHandler(publication, forURLScheme: PublicationPath.scheme)
            configuration.websiteDataStore = .nonPersistent()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        } else if let websiteDataStore {
            configuration.websiteDataStore = websiteDataStore
        }
        let sourceURL = Bundle.main.url(forResource: "Reading", withExtension: "js")
        readingSource = sourceURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        pageToolsSource = Bundle.main.url(forResource: "PageAnalysis", withExtension: "js")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        translationSource = publication == nil ? Bundle.main.url(forResource: "TranslatePage", withExtension: "js")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } : nil
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()

        let messages = ReadingMessages()
        messages.browser = self
        webView.configuration.userContentController.add(messages, contentWorld: world, name: "browlingo")
        webView.configuration.userContentController.add(messages, contentWorld: pageToolsWorld, name: "browlingoPageViewport")
        if translationSource != nil {
            webView.configuration.userContentController.add(messages, contentWorld: translationWorld, name: "browlingoTranslationChanged")
        }
        updateUserScript()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        installReadingGesture(readingDoubleTap, taps: 2, action: #selector(followReadingDoubleTap(_:)))
        if let publicationWordTap {
            installReadingGesture(publicationWordTap, taps: 1, action: #selector(lookUpPublicationTap(_:)))
        }
        observations = [
            webView.observe(\.url) { [weak self] _, _ in
                Task { @MainActor in
                    self?.refresh()
                    self?.recordCurrentPage()
                }
            },
            webView.observe(\.canGoBack) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.canGoForward) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.isLoading) { [weak self] _, _ in
                Task { @MainActor in
                    self?.refresh()
                    self?.recordCurrentPage()
                }
            },
            webView.observe(\.title) { [weak self] _, _ in
                Task { @MainActor in
                    self?.refresh()
                    self?.recordCurrentPage(titleOnly: true)
                }
            },
            webView.observe(\.bounds) { [weak self] _, _ in Task { @MainActor in self?.viewportRevision &+= 1 } },
            webView.scrollView.observe(\.contentOffset) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.viewportRevision &+= 1
                    let scroll = self.webView.scrollView
                    if self.epubReadyRevision == self.pageRevision, scroll.isDragging || scroll.isDecelerating {
                        self.epubUserScrollRevision = self.pageRevision
                    }
                    self.saveEPUBPosition()
                }
            },
            webView.scrollView.observe(\.zoomScale) { [weak self] _, _ in
                Task { @MainActor in self?.viewportRevision &+= 1 }
            },
            webView.scrollView.observe(\.contentInset) { [weak self] _, _ in
                Task { @MainActor in self?.viewportRevision &+= 1 }
            }
        ]
    }

    private func refresh() {
        currentURL = webView.url
        syncReadingRecognizer()
        pageTitle = webView.title ?? ""
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
    }

    func preparePublication() async throws {
        guard publication != nil else { return }
        let rules = """
        [
          {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^browlingo-reader://local-publication/"},"action":{"type":"ignore-previous-rules"}}
        ]
        """
        guard let blocker = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "BrowlingoOfflineReader-v1", encodedContentRuleList: rules
        ) else { throw PublicationError.networkProtection }
        webView.configuration.userContentController.add(blocker)
    }

    func openPublicationPage(_ path: String, restoring position: EPUBReadingPosition? = nil,
                             userInitiated: Bool = false) {
        guard let url = PublicationPath.url(path), publication?.permitsPage(url) == true else { return }
        if mode != .reading { toggleMode() }
        hasOpenedPage = true
        let navigation = webView.load(URLRequest(url: url))
        guard let digest = publication?.epubDigest else { return }
        trackRequest(navigation, recordsHistory: userInitiated)
        epubRestore = nil
        if let navigation, let position, position.matches(digest) {
            epubRestore = (navigation, position.text)
        }
    }

    func saveEPUBPosition(immediately: Bool = false) {
        guard let onEPUBPosition, let digest = publication?.epubDigest, let page,
              epubReadyRevision == page.revision, requestedNavigation == nil,
              immediately || webView.window != nil,
              let path = PublicationPath.path(of: page.url) else { return }
        epubCaptureTask?.cancel()
        epubCaptureTask = Task {
            if !immediately { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled, requestedNavigation == nil, isCurrent(page),
                  immediately || webView.window != nil else { return }
            let scroll = webView.scrollView
            guard !scroll.isZooming, !scroll.isZoomBouncing, abs(scroll.zoomScale - scroll.minimumZoomScale) < 0.01,
                  let payload = try? await webView.callAsyncJavaScript(
                    "return JSON.stringify(globalThis.browlingoEPUBLocation?.());",
                    arguments: [:], in: nil, contentWorld: world
                  ) as? String,
                  !Task.isCancelled, requestedNavigation == nil, isCurrent(page) else { return }
            if payload == "null" {
                onEPUBPosition(path, nil)
            } else if payload.utf8.count <= 1_024,
                      let text = try? JSONDecoder().decode(EPUBReadingPosition.TextLocation.self, from: Data(payload.utf8)),
                      text.isValid {
                onEPUBPosition(path, EPUBReadingPosition(digest: digest, text: text))
            }
        }
    }

    private func finishEPUBLoad(_ navigation: WKNavigation) {
        guard publication?.epubDigest != nil, let page else { return }
        guard let restore = epubRestore, restore.navigation === navigation else {
            epubReadyRevision = page.revision
            return
        }
        epubRestore = nil
        Task {
            guard requestedNavigation == nil, isCurrent(page) else { return }
            let text = restore.text
            _ = try? await webView.callAsyncJavaScript(
                "return await globalThis.browlingoRestoreEPUBLocation?.(nodePath, offset, lineTop);",
                arguments: ["nodePath": text.nodePath, "offset": text.offset, "lineTop": text.lineTop],
                in: nil, contentWorld: world
            )
            if requestedNavigation == nil, isCurrent(page) { epubReadyRevision = page.revision }
        }
    }

    func open(_ address: String, searchFor: (String) -> SearchSettings?) {
        do {
            guard let url = try BrowserAddress.resolve(address, searchFor: searchFor) else { return }
            try reopenSavedPage(url)
        } catch {
            self.error = error.localizedDescription
        }
    }

    nonisolated static func isWebURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return (scheme == "http" || scheme == "https") && (url.host?.isEmpty == false)
    }

    var isProtectedVideoPage: Bool { Self.isProtectedVideoURL(currentURL) }

    nonisolated static func isProtectedVideoURL(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) else {
            return false
        }
        return host == "youtu.be" || host.hasSuffix(".youtu.be") || host == "youtube.com" || host.hasSuffix(".youtube.com") ||
            host == "youtube-nocookie.com" || host.hasSuffix(".youtube-nocookie.com")
    }

    var page: BrowserPage? {
        guard pageIsCommitted, !isLoading, let currentURL else { return nil }
        return BrowserPage(revision: pageRevision, url: currentURL, title: pageTitle)
    }

    func isCurrent(_ page: BrowserPage) -> Bool {
        pageIsCommitted && !webView.isLoading && page.revision == pageRevision && page.url == webView.url
    }

    func savedAddress(for page: BrowserPage) -> URL? {
        #if DEBUG
        if let fixture = fixtureAddress(for: page.url) { return fixture }
        #endif
        return try? BrowserAddress.explicitPageURL(page.url.absoluteString)
    }

    func reopenSavedPage(_ url: URL) throws {
        try loadSavedPage(url, recordsHistory: true)
    }

    func restoreTab(_ url: URL) throws {
        try loadSavedPage(url, recordsHistory: false)
    }

    private func loadSavedPage(_ url: URL, recordsHistory: Bool) throws {
        let address = try BrowserAddress.explicitPageURL(url.absoluteString)
        hasOpenedPage = true
        error = nil
        if !recordsHistory { committedPageRecordsHistory = false }
        #if DEBUG
        if let fixture = testPages.first(where: { fixtureAddress(for: $0) == address }) {
            let navigation = webView.loadFileURL(fixture, allowingReadAccessTo: fixture.deletingLastPathComponent())
            trackRequest(navigation, recordsHistory: recordsHistory)
            return
        }
        #endif
        loadBrowserRequest(URLRequest(url: address), recordsHistory: recordsHistory)
    }

    private func loadBrowserRequest(_ request: URLRequest, recordsHistory: Bool) {
        if recordsHistory, let target = request.url, let current = webView.url, target != current,
           target.absoluteString.split(separator: "#", maxSplits: 1).first ==
               current.absoluteString.split(separator: "#", maxSplits: 1).first {
            // WebKit can perform a fragment change without a provisional delegate callback.
            userNavigationURL = target
            webView.load(request)
        } else {
            trackRequest(webView.load(request), recordsHistory: recordsHistory)
        }
    }

    private func trackRequest(_ navigation: WKNavigation?, recordsHistory: Bool = true) {
        guard let navigation else { return }
        userNavigationURL = nil
        requestedNavigation = RequestedNavigation(navigation: navigation, recordsHistory: recordsHistory)
    }

    func estimate(_ page: BrowserPage, vocabulary: PageVocabulary) async throws -> PageEstimate {
        try await pageTool(.analyze, page: page, vocabulary: vocabulary)
    }

    func preparePageHighlights(_ page: BrowserPage, vocabulary: PageVocabulary) async throws -> PageHighlightStatus {
        try await pageTool(.prepareHighlights, page: page, vocabulary: vocabulary)
    }

    func pageHighlightStatus(_ page: BrowserPage) async throws -> PageHighlightStatus {
        try await pageTool(.highlightStatus, page: page)
    }

    func pageHighlightGeometry(_ page: BrowserPage) async throws -> PageHighlightGeometry {
        try await pageTool(.highlightGeometry, page: page)
    }

    func invalidatePageHighlightIndex() {
        webView.evaluateJavaScript("globalThis.browlingoPageAnalysis?.clearHighlights(); void 0",
                                   in: nil, in: pageToolsWorld)
    }

    private enum PageTool: String {
        case analyze, prepareHighlights, highlightStatus, highlightGeometry
    }

    private func pageTool<Result: Decodable>(_ operation: PageTool, page: BrowserPage,
                                              vocabulary: PageVocabulary? = nil) async throws -> Result {
        guard !Task.isCancelled, isCurrent(page) else { throw PageToolsError.pageChanged }
        guard !Self.isProtectedVideoURL(page.url), pageToolsSource != nil else { throw PageToolsError.unavailable }
        let payload = try await webView.callAsyncJavaScript(
            "return JSON.stringify(globalThis.browlingoPageAnalysis[operation](input))",
            arguments: ["operation": operation.rawValue, "input": vocabulary?.bridgeInput ?? [:]],
            in: nil, contentWorld: pageToolsWorld
        )
        guard !Task.isCancelled, isCurrent(page) else { throw PageToolsError.pageChanged }
        guard let json = payload as? String, json.utf8.count <= 80_000 else { throw PageToolsError.unavailable }
        return try JSONDecoder().decode(Result.self, from: Data(json.utf8))
    }

    func sampleTranslationPage(_ page: BrowserPage) async throws -> WebTranslationCapture {
        try await translationOperation("samplePage", arguments: [], page: page)
    }

    func captureTranslation(_ scope: WebTranslationScope, token: String,
                            page: BrowserPage, refreshing: Bool) async throws -> WebTranslationCapture {
        try await translationOperation("capture", arguments: [scope.rawValue, token, refreshing], page: page)
    }

    func applyTranslation(_ segments: [WebTranslationSegment], token: String, style: InlineTranslationDisplay,
                          target: LanguageTag, page: BrowserPage) async throws -> WebTranslationResult {
        let items: [[String: Any]] = segments.map { ["id": $0.id, "text": $0.text] }
        return try await translationOperation("apply", arguments: [token, items, style.rawValue, target.rawValue], page: page)
    }

    func setTranslationStyle(_ style: InlineTranslationDisplay) async {
        guard let page else { return }
        do {
            let _: Bool = try await translationOperation("setStyle", arguments: [NSNull(), style.rawValue], page: page)
        } catch { /* Navigation invalidates style requests. */ }
    }

    func clearTranslation() {
        webView.evaluateJavaScript("globalThis.browlingoTranslation?.clear(); void 0", in: nil, in: translationWorld)
    }

    private func translationOperation<Result: Decodable>(_ name: String, arguments: [Any], page: BrowserPage) async throws -> Result {
        guard mode == .reading, isCurrent(page), !Self.isProtectedVideoURL(page.url), translationSource != nil else {
            throw WebTranslationIssue.unavailable
        }
        try Task.checkCancellation()
        let payload = try await webView.callAsyncJavaScript(
            "return JSON.stringify(globalThis.browlingoTranslation?.[operation](...parameters) ?? true);",
            arguments: ["operation": name, "parameters": arguments], in: nil, contentWorld: translationWorld
        )
        try Task.checkCancellation()
        guard mode == .reading, isCurrent(page) else { throw WebTranslationIssue.changed }
        guard let json = payload as? String, json.utf8.count <= 180_000 else { throw WebTranslationIssue.unavailable }
        return try JSONDecoder().decode(Result.self, from: Data(json.utf8))
    }

    var pageViewportIsMoving: Bool {
        let scroll = webView.scrollView
        return scroll.isTracking || scroll.isDragging || scroll.isDecelerating || scroll.isZooming || scroll.isZoomBouncing
    }

    func highlightMarks(_ geometry: PageHighlightGeometry) -> [PageHighlightMark]? {
        guard geometry.state == "ok", let sample = geometry.viewport,
              sample.width.isFinite, sample.height.isFinite,
              sample.width > 0, sample.height > 0, abs(sample.scale - 1) <= 0.005,
              geometry.rects.count <= 240 else { return nil }
        let frame = webView.bounds.inset(by: webView.scrollView.adjustedContentInset)
        guard frame.width > 0, frame.height > 0 else { return nil }
        let expectedHeight = sample.height * Double(frame.width) / sample.width
        guard abs(expectedHeight - Double(frame.height)) <= max(8, Double(frame.height) * 0.03) else { return nil }
        return geometry.rects.compactMap { box in
            guard box.count == 5, box.allSatisfy(\.isFinite), box[0] >= 0, box[1] >= 0,
                  box[2] > 0, box[3] > 0, box[0] + box[2] <= 1.00001, box[1] + box[3] <= 1.00001,
                  [0.0, 1.0, 2.0].contains(box[4]) else { return nil }
            let rect = CGRect(x: frame.minX + CGFloat(box[0]) * frame.width, y: frame.minY + CGFloat(box[1]) * frame.height,
                              width: CGFloat(box[2]) * frame.width, height: CGFloat(box[3]) * frame.height).intersection(frame)
            guard !rect.isEmpty else { return nil }
            return PageHighlightMark(rect: rect, status: .init(rank: Int32(box[4])))
        }
    }

    private func installReadingGesture(_ recognizer: ReadingTapRecognizer, taps: Int, action: Selector) {
        recognizer.numberOfTapsRequired = taps
        recognizer.numberOfTouchesRequired = 1
        recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.isEnabled = false
        recognizer.addTarget(self, action: action)
        webView.addGestureRecognizer(recognizer)
    }

    private func syncReadingRecognizer() {
        let enabled = mode == .reading && !Self.isProtectedVideoURL(webView.url)
        if readingDoubleTap.isEnabled != enabled { readingDoubleTap.isEnabled = enabled }
        if let publicationWordTap, publicationWordTap.isEnabled != enabled { publicationWordTap.isEnabled = enabled }
    }

    func toggleMode() {
        mode = mode == .browsing ? .reading : .browsing
        syncReadingRecognizer()
        resetReading()
    }

    func resetReading() {
        epubLookupUnit = nil
        onLookup?(nil)
        revision += 1
        updateUserScript()
        synchronizePage()
    }

    @objc private func followReadingDoubleTap(_ recognizer: ReadingTapRecognizer) {
        guard recognizer.tapLocations.count == 2,
              let points = readingPoints(from: recognizer) else { return }
        webView.callAsyncJavaScript(
            "globalThis.browlingoFollowDoubleTap?.(points, revision);",
            arguments: ["points": points, "revision": revision],
            in: nil, in: world, completionHandler: nil
        )
    }

    @objc private func lookUpPublicationTap(_ recognizer: ReadingTapRecognizer) {
        guard publication != nil, recognizer.tapLocations.count == 1,
              let point = readingPoints(from: recognizer)?.first else { return }
        webView.callAsyncJavaScript(
            "globalThis.browlingoLookUpPublicationTap?.(point, revision);",
            arguments: ["point": point, "revision": revision],
            in: nil, in: world, completionHandler: nil
        )
    }

    private func readingPoints(from recognizer: ReadingTapRecognizer) -> [[String: Double]]? {
        guard mode == .reading, pageIsCommitted, !Self.isProtectedVideoURL(webView.url),
              recognizer.state == .recognized else { return nil }
        let viewport = webView.bounds.inset(by: webView.scrollView.adjustedContentInset)
        let taps = recognizer.tapLocations
        guard viewport.width > 0, viewport.height > 0, taps.allSatisfy({ viewport.contains($0) }) else { return nil }
        return taps.map { point in
            ["x": Double((point.x - viewport.minX) / viewport.width),
             "y": Double((point.y - viewport.minY) / viewport.height)]
        }
    }

    private var readingSetup: String {
        "globalThis.browlingoSetReading?.(\(mode == .reading), \(revision), true, \(publicationWordTap != nil), \(allowsStudyContext), \(publication?.containsOCRText == false));"
    }

    private func updateUserScript() {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(
            source: readingSource + "\n" + readingSetup,
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world
        ))
        if let pageToolsSource {
            controller.addUserScript(WKUserScript(
                source: pageToolsSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: pageToolsWorld
            ))
        }
        if let translationSource {
            controller.addUserScript(WKUserScript(
                source: translationSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: translationWorld
            ))
        }
    }

    private func synchronizePage() {
        webView.evaluateJavaScript(readingSetup, in: nil, in: world)
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        if message.name == "browlingoPageViewport" {
            if mode == .reading, pageIsCommitted, message.frameInfo.isMainFrame { viewportRevision &+= 1 }
            return
        }
        if message.name == "browlingoTranslationChanged" {
            if mode == .reading, pageIsCommitted, !Self.isProtectedVideoURL(webView.url), message.frameInfo.isMainFrame,
               let token = message.body as? String, UUID(uuidString: token) != nil {
                translationChangedToken = token
            }
            return
        }
        guard mode == .reading, pageIsCommitted, !Self.isProtectedVideoURL(webView.url), message.frameInfo.isMainFrame,
              let payload = message.body as? [String: Any], payload["revision"] as? Int == revision else { return }
        if payload["kind"] as? String == "epubLookupFontLayout" {
            if publication?.containsOCRText == false, let unit = epubLookupUnit, payload["unit"] as? String == unit {
                viewportRevision &+= 1
            }
        } else if payload["kind"] as? String == "dismiss" {
            epubLookupUnit = nil
            onLookup?(nil)
        } else if payload["kind"] as? String == "lookup", let raw = payload["candidates"] as? [String],
                  let upper = payload["upperHalf"] as? Bool {
            let candidates = raw.prefix(20).filter { !$0.isEmpty && $0.utf8.count <= 512 }
            guard !candidates.isEmpty else { return }
            let japanese: JapaneseTapContext?
            if let context = payload["japanese"] as? [String: Any],
               let text = context["text"] as? String, text.utf16.count <= 64,
               let offset = context["offset"] as? Int, offset >= 0, offset < text.utf16.count {
                japanese = JapaneseTapContext(text: text, offset: offset)
            } else {
                japanese = nil
            }
            let latin = payload["latin"] as? [String: Any]
            let nearby: [String]
            if let text = latin?["text"] as? String, text.utf16.count <= 325, let offset = latin?["offset"] as? Int {
                let contextual = LatinTapContext(text: text, offset: offset).candidates()
                nearby = contextual.last == candidates.first ? contextual : []
            } else {
                nearby = []
            }
            let anchor = (payload["anchor"] as? [Double]).flatMap {
                LookupAnchor($0, viewportRevision: viewportRevision)
            }
            let input: DictionaryInput?
            if let context = payload["dictionaryContext"] as? [String: Any],
               let text = context["text"] as? String, text.utf16.count <= 1_024,
               let unit = context["unit"] as? String, unit.utf8.count <= 24,
               let offset = context["offset"] as? Int, let start = context["start"] as? Int {
                let kind: DocumentKind = publication.map { $0.containsOCRText ? .imageOCR : .epub } ?? .web
                input = DictionaryInput.tap(in: text, at: offset, kind: kind, documentID: dictionaryDocumentID,
                                            revision: UInt64(revision), unitID: unit, sourceOffset: start)
            } else {
                input = nil
            }
            if publication?.containsOCRText == false { epubLookupUnit = input?.source.unitID }
            let studyContext: StudyContext?
            if allowsStudyContext, let context = payload["studyContext"] as? [String: Any],
               let text = context["text"] as? String, text.utf16.count <= 360,
               let offset = context["offset"] as? Int,
               let leadingCut = context["leadingCut"] as? Bool, let trailingCut = context["trailingCut"] as? Bool {
                studyContext = StudyContext.atTap(in: text, offset: offset, sourceLabel: webView.title,
                                                  leadingCut: leadingCut, trailingCut: trailingCut)
            } else {
                studyContext = nil
            }
            onLookup?(LookupRequest(candidates: nearby.isEmpty ? candidates : nearby, upperHalf: upper,
                                    japanese: japanese, anchor: anchor, sourceWord: nearby.last ?? candidates.first,
                                    dictionaryInput: input, studyContext: studyContext))
        }
    }

    func updateDictionarySelection(_ selection: DictionarySelection?, replacing previous: DictionarySelection? = nil) {
        guard let arguments = dictionarySelectionArguments(selection, replacing: previous) else { return }
        webView.callAsyncJavaScript(
            "globalThis.browlingoShowDictionarySelection?.(unit, revision, segments, visible);",
            arguments: arguments, in: nil, in: world, completionHandler: nil
        )
    }

    func epubLookupAnchors(_ selection: DictionarySelection) async -> [LookupAnchor] {
        let unit = selection.input.source.unitID
        let expectedRevision = revision
        guard publication?.containsOCRText == false, epubLookupUnit == unit,
              let arguments = dictionarySelectionArguments(selection) else { return [] }
        let value = try? await webView.callAsyncJavaScript(
            "return globalThis.browlingoShowDictionarySelection?.(unit, revision, segments, visible) ?? [];",
            arguments: arguments, in: nil, contentWorld: world
        )
        guard !Task.isCancelled, revision == expectedRevision, epubLookupUnit == unit else { return [] }
        return (value as? [[Double]] ?? []).compactMap { LookupAnchor($0) }
    }

    private func dictionarySelectionArguments(_ selection: DictionarySelection?,
                                              replacing previous: DictionarySelection? = nil) -> [String: Any]? {
        let isEPUB = publication?.containsOCRText == false
        let source = (selection ?? (isEPUB ? previous : nil))?.input.source
        let current = source?.documentID == dictionaryDocumentID && source?.revision == UInt64(revision)
        // A delayed dismissal in EPUB belongs to its old tap, even if a new one has arrived.
        if isEPUB && !current { return nil }
        let segments = current ? selection?.segments.map { [$0.location, NSMaxRange($0)] } ?? [] : []
        return ["unit": current ? source?.unitID ?? "" : "", "revision": revision,
                "segments": segments, "visible": current ? selection?.text ?? "" : ""]
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reloadOrStop() {
        if isLoading { webView.stopLoading() } else { trackRequest(webView.reload()) }
    }

    func clearError() { error = nil }

    func stopForClosedTab() {
        onLookup = nil
        onPageChange = nil
        onPageTitleChange = nil
        webView.stopLoading()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let publication {
            let allowed = action.targetFrame?.isMainFrame == true && action.request.httpMethod == "GET"
                && publication.permitsPage(action.request.url)
            if allowed, publication.epubDigest != nil, let destination = action.request.url {
                if action.navigationType == .linkActivated, let current = webView.url,
                   destination.fragment != nil, PublicationPath.path(of: destination) == PublicationPath.path(of: current) {
                    epubUserScrollRevision = pageRevision
                } else if Self.isUserNavigation(action.navigationType) {
                    userNavigationURL = destination
                }
            }
            decisionHandler(allowed ? .allow : .cancel)
            return
        }
        // Sandboxed web documents such as about:srcdoc may be used within a page.
        if action.targetFrame?.isMainFrame == false {
            decisionHandler(.allow)
        } else {
            let allowed = allowsTopLevel(action.request.url)
            if allowed, action.targetFrame?.isMainFrame == true, Self.isUserNavigation(action.navigationType) {
                userNavigationURL = action.request.url
            }
            decisionHandler(allowed ? .allow : .cancel)
        }
    }

    private static func isUserNavigation(_ type: WKNavigationType) -> Bool {
        switch type {
        case .linkActivated, .formSubmitted, .backForward, .reload, .formResubmitted: return true
        case .other: return false
        @unknown default: return false
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard publication == nil else { return nil }
        if action.targetFrame == nil, allowsTopLevel(action.request.url) {
            let recordsHistory = committedPageRecordsHistory || Self.isUserNavigation(action.navigationType)
            loadBrowserRequest(action.request, recordsHistory: recordsHistory)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let request = requestedNavigation, request.navigation === navigation {
            activeNavigationRecordsHistory = request.recordsHistory
        } else {
            // An older provisional callback can arrive after a replacement load was requested.
            guard requestedNavigation == nil || userNavigationURL != nil else { return }
            activeNavigationRecordsHistory = committedPageRecordsHistory || userNavigationURL != nil
        }
        requestedNavigation = nil
        userNavigationURL = nil
        activeNavigation = navigation
        if epubRestore?.navigation !== navigation { epubRestore = nil }
        error = nil
        pageIsCommitted = false
        pageRevision &+= 1
        resetReading()
        refresh()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard requestedNavigation == nil, activeNavigation === navigation else { return }
        committedPageRecordsHistory = activeNavigationRecordsHistory
        committedVisitRevision = pageRevision
        pageIsCommitted = true
        synchronizePage()
        refresh()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard requestedNavigation == nil, activeNavigation === navigation else { return }
        refresh()
        recordCurrentPage()
        if let navigation { finishEPUBLoad(navigation) }
    }

    private func recordCurrentPage(titleOnly: Bool = false) {
        guard requestedNavigation == nil, let onPageChange, let page, let address = savedAddress(for: page),
              let entry = BrowserEntry(url: address, title: page.title) else { return }
        // WebKit can publish the title after the URL and loading state have settled.
        // Later observations update metadata without adding another history entry.
        if titleOnly || (reportedVisit?.revision == committedVisitRevision && reportedVisit?.url == page.url) {
            if !entry.title.isEmpty { onPageTitleChange?(entry) }
            return
        }
        // Fragment links can update the URL without a provisional navigation.
        if userNavigationURL == page.url {
            userNavigationURL = nil
            committedPageRecordsHistory = true
        }
        reportedVisit = (committedVisitRevision, page.url)
        onPageChange(entry, committedPageRecordsHistory)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(navigation, error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(navigation, error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        requestedNavigation = nil
        activeNavigation = nil
        epubRestore = nil
        userNavigationURL = nil
        pageIsCommitted = false
        pageRevision &+= 1
        resetReading()
        error = "The page stopped responding. Reload to try again."
    }

    private func navigationFailed(_ navigation: WKNavigation?, _ failure: Error) {
        if let request = requestedNavigation {
            guard request.navigation === navigation else { return }
            requestedNavigation = nil
        } else {
            guard activeNavigation === navigation else { return }
        }
        activeNavigation = nil
        epubRestore = nil
        userNavigationURL = nil
        // A failed provisional navigation may leave the previous document visible.
        pageIsCommitted = webView.url != nil
        synchronizePage()
        let nsError = failure as NSError
        if nsError.domain != NSURLErrorDomain || nsError.code != NSURLErrorCancelled {
            error = nsError.localizedDescription
        }
        refresh()
    }

    private func allowsTopLevel(_ url: URL?) -> Bool {
        guard let url else { return false }
        #if DEBUG
        if url.isFileURL { return testPages.contains(url.standardizedFileURL) }
        #endif
        return Self.isWebURL(url)
    }

    #if DEBUG
    private func fixtureAddress(for url: URL) -> URL? {
        guard url.isFileURL, testPages.contains(url.standardizedFileURL) else { return nil }
        return URL(string: "https://browlingo-fixture.invalid/\(url.lastPathComponent)")
    }

    func registerTestPage(named name: String) {
        testPages = Set([name, "TestDestination", "TestEnglishInflectionPage"].compactMap {
            Bundle.main.url(forResource: $0, withExtension: "html")?.standardizedFileURL
        })
    }

    func openTestPage(named name: String) {
        registerTestPage(named: name)
        guard let start = Bundle.main.url(forResource: name, withExtension: "html"),
              let address = fixtureAddress(for: start) else { return }
        try? reopenSavedPage(address)
    }
    #endif
}

import Foundation
import Observation
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

enum BrowserMode: String {
    case browsing = "Browsing Mode"
    case reading = "Reading Mode"
}

struct LookupRequest: Sendable {
    let candidates: [String]
    let upperHalf: Bool
    let japanese: JapaneseTapContext?
}

@MainActor
private final class ReadingMessages: NSObject, WKScriptMessageHandler {
    weak var browser: BrowserController?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        browser?.receive(message)
    }
}

@MainActor
private final class ReadingDoubleTapRecognizer: UITapGestureRecognizer {
    private(set) var tapLocations: [CGPoint] = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard event.modifierFlags.intersection([.alternate, .command, .control, .shift]).isEmpty else {
            state = .failed
            return
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if touches.count == 1, let touch = touches.first, let view {
            tapLocations.append(touch.location(in: view))
        }
        super.touchesEnded(touches, with: event)
    }

    // Observe taps alongside the web view's own gesture recognizers.
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func reset() {
        super.reset()
        tapLocations.removeAll(keepingCapacity: true)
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
    private(set) var pageTitle = ""
    private(set) var error: String?
    var onLookup: ((LookupRequest?) -> Void)?
    var onVisit: ((BrowserEntry) -> Void)?

    private let publication: PublicationSchemeHandler?
    private let world = WKContentWorld.world(name: "BrowlingoReading")
    private let readingSource: String
    private let pageToolsWorld = WKContentWorld.world(name: "BrowlingoPageTools")
    private let pageToolsSource: String?
    private let readingDoubleTap = ReadingDoubleTapRecognizer(target: nil, action: nil)
    private var revision = 0
    private var pageIsCommitted = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    #if DEBUG
    private var testPages: Set<URL> = []
    #endif

    init(publication: PublicationSchemeHandler? = nil, websiteDataStore: WKWebsiteDataStore? = nil) {
        self.publication = publication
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
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()

        let messages = ReadingMessages()
        messages.browser = self
        webView.configuration.userContentController.add(messages, contentWorld: world, name: "browlingo")
        webView.configuration.userContentController.add(messages, contentWorld: pageToolsWorld, name: "browlingoPageViewport")
        updateUserScript()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        readingDoubleTap.numberOfTapsRequired = 2
        readingDoubleTap.numberOfTouchesRequired = 1
        readingDoubleTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        readingDoubleTap.cancelsTouchesInView = false
        readingDoubleTap.delaysTouchesBegan = false
        readingDoubleTap.delaysTouchesEnded = false
        readingDoubleTap.isEnabled = false
        readingDoubleTap.addTarget(self, action: #selector(followReadingDoubleTap(_:)))
        webView.addGestureRecognizer(readingDoubleTap)
        observations = [
            webView.observe(\.url) { [weak self] _, _ in
                Task { @MainActor in
                    self?.refresh()
                    self?.recordCurrentPage()
                }
            },
            webView.observe(\.canGoBack) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.canGoForward) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.isLoading) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.title) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.bounds) { [weak self] _, _ in Task { @MainActor in self?.viewportRevision &+= 1 } },
            webView.scrollView.observe(\.contentOffset) { [weak self] _, _ in
                Task { @MainActor in self?.viewportRevision &+= 1 }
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

    func openPublicationPage(_ path: String) {
        guard let url = PublicationPath.url(path), publication?.permitsPage(url) == true else { return }
        if mode != .reading { toggleMode() }
        hasOpenedPage = true
        webView.load(URLRequest(url: url))
    }

    func open(_ address: String, search: SearchSettings?) {
        do {
            guard let url = try BrowserAddress.resolve(address, search: search) else { return }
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
        let address = try BrowserAddress.explicitPageURL(url.absoluteString)
        hasOpenedPage = true
        error = nil
        #if DEBUG
        if let fixture = testPages.first(where: { fixtureAddress(for: $0) == address }) {
            webView.loadFileURL(fixture, allowingReadAccessTo: fixture.deletingLastPathComponent())
            return
        }
        #endif
        webView.load(URLRequest(url: address))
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

    private func syncReadingRecognizer() {
        let enabled = mode == .reading && !Self.isProtectedVideoURL(webView.url)
        if readingDoubleTap.isEnabled != enabled { readingDoubleTap.isEnabled = enabled }
    }

    func toggleMode() {
        mode = mode == .browsing ? .reading : .browsing
        syncReadingRecognizer()
        resetReading()
    }

    func resetReading() {
        onLookup?(nil)
        revision += 1
        updateUserScript()
        synchronizePage()
    }

    @objc private func followReadingDoubleTap(_ recognizer: ReadingDoubleTapRecognizer) {
        guard mode == .reading, pageIsCommitted, !Self.isProtectedVideoURL(webView.url), recognizer.state == .recognized,
              recognizer.tapLocations.count == 2 else { return }

        let viewport = webView.bounds.inset(by: webView.scrollView.adjustedContentInset)
        let taps = recognizer.tapLocations
        guard viewport.width > 0, viewport.height > 0, taps.allSatisfy({ viewport.contains($0) }) else { return }
        let points = taps.map { point in
            ["x": Double((point.x - viewport.minX) / viewport.width),
             "y": Double((point.y - viewport.minY) / viewport.height)]
        }
        webView.callAsyncJavaScript(
            "globalThis.browlingoFollowDoubleTap?.(points, revision);",
            arguments: ["points": points, "revision": revision],
            in: nil, in: world, completionHandler: nil
        )
    }

    private var readingSetup: String {
        "globalThis.browlingoSetReading?.(\(mode == .reading), \(revision), true);"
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
    }

    private func synchronizePage() {
        webView.evaluateJavaScript(readingSetup, in: nil, in: world)
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        if message.name == "browlingoPageViewport" {
            if mode == .reading, pageIsCommitted, message.frameInfo.isMainFrame { viewportRevision &+= 1 }
            return
        }
        guard mode == .reading, pageIsCommitted, !Self.isProtectedVideoURL(webView.url), message.frameInfo.isMainFrame,
              let payload = message.body as? [String: Any], payload["revision"] as? Int == revision else { return }
        if payload["kind"] as? String == "dismiss" {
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
            onLookup?(LookupRequest(candidates: candidates, upperHalf: upper, japanese: japanese))
        }
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reloadOrStop() {
        if isLoading { webView.stopLoading() } else { webView.reload() }
    }

    func clearError() { error = nil }

    func stopForClosedTab() {
        onLookup = nil
        onVisit = nil
        webView.stopLoading()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let publication {
            let allowed = action.targetFrame?.isMainFrame == true && action.request.httpMethod == "GET"
                && publication.permitsPage(action.request.url)
            decisionHandler(allowed ? .allow : .cancel)
            return
        }
        // Sandboxed web documents such as about:srcdoc may be used within a page.
        if action.targetFrame?.isMainFrame == false {
            decisionHandler(.allow)
        } else {
            decisionHandler(allowsTopLevel(action.request.url) ? .allow : .cancel)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard publication == nil else { return nil }
        if action.targetFrame == nil, allowsTopLevel(action.request.url) { webView.load(action.request) }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        error = nil
        pageIsCommitted = false
        pageRevision &+= 1
        resetReading()
        refresh()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        pageIsCommitted = true
        synchronizePage()
        refresh()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refresh()
        recordCurrentPage()
    }

    private func recordCurrentPage() {
        guard onVisit != nil, let page, let address = savedAddress(for: page),
              let entry = BrowserEntry(url: address, title: page.title) else { return }
        onVisit?(entry)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        pageIsCommitted = false
        pageRevision &+= 1
        resetReading()
        error = "The page stopped responding. Reload to try again."
    }

    private func navigationFailed(_ failure: Error) {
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

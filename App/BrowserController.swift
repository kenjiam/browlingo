import Foundation
import Observation
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

enum BrowserMode: String {
    case browsing = "Browsing Mode"
    case reading = "Reading Mode"
}

struct LookupRequest {
    let candidates: [String]
    let upperHalf: Bool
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
    private(set) var error: String?
    var onLookup: ((LookupRequest?) -> Void)?

    private let world = WKContentWorld.world(name: "BrowlingoReading")
    private let readingSource: String
    private let readingDoubleTap = ReadingDoubleTapRecognizer(target: nil, action: nil)
    private var revision = 0
    private var pageIsCommitted = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    #if DEBUG
    private var testPages: Set<URL> = []
    #endif

    override init() {
        let configuration = WKWebViewConfiguration()
        let sourceURL = Bundle.main.url(forResource: "Reading", withExtension: "js")
        readingSource = sourceURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()

        let messages = ReadingMessages()
        messages.browser = self
        webView.configuration.userContentController.add(messages, contentWorld: world, name: "browlingo")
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
            webView.observe(\.url) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.canGoBack) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.canGoForward) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            webView.observe(\.isLoading) { [weak self] _, _ in Task { @MainActor in self?.refresh() } }
        ]
    }

    private func refresh() {
        currentURL = webView.url
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
    }

    func open(_ address: String) {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let address = value.contains("://") ? value : "https://" + value
        guard let url = URL(string: address), Self.isWebURL(url) else {
            error = "Enter an HTTP or HTTPS address."
            return
        }
        hasOpenedPage = true
        error = nil
        webView.load(URLRequest(url: url))
    }

    nonisolated static func isWebURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return (scheme == "http" || scheme == "https") && (url.host?.isEmpty == false)
    }

    func toggleMode() {
        mode = mode == .browsing ? .reading : .browsing
        readingDoubleTap.isEnabled = mode == .reading
        resetReading()
    }

    func resetReading() {
        onLookup?(nil)
        revision += 1
        updateUserScript()
        synchronizePage()
    }

    @objc private func followReadingDoubleTap(_ recognizer: ReadingDoubleTapRecognizer) {
        guard mode == .reading, pageIsCommitted, recognizer.state == .recognized,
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
    }

    private func synchronizePage() {
        webView.evaluateJavaScript(readingSetup, in: nil, in: world)
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        guard mode == .reading, pageIsCommitted, message.frameInfo.isMainFrame,
              let payload = message.body as? [String: Any], payload["revision"] as? Int == revision else { return }
        if payload["kind"] as? String == "dismiss" {
            onLookup?(nil)
        } else if payload["kind"] as? String == "lookup", let raw = payload["candidates"] as? [String],
                  let upper = payload["upperHalf"] as? Bool {
            let candidates = raw.prefix(20).filter { !$0.isEmpty && $0.utf8.count <= 512 }
            guard !candidates.isEmpty else { return }
            onLookup?(LookupRequest(candidates: candidates, upperHalf: upper))
        }
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reloadOrStop() {
        if isLoading { webView.stopLoading() } else { webView.reload() }
    }

    func clearError() { error = nil }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Sandboxed web documents such as about:srcdoc may be used within a page.
        if action.targetFrame?.isMainFrame == false {
            decisionHandler(.allow)
        } else {
            decisionHandler(allowsTopLevel(action.request.url) ? .allow : .cancel)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, allowsTopLevel(action.request.url) { webView.load(action.request) }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        error = nil
        pageIsCommitted = false
        resetReading()
        refresh()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        pageIsCommitted = true
        synchronizePage()
        refresh()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { refresh() }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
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
    func openTestPage() {
        guard let start = Bundle.main.url(forResource: "TestPage", withExtension: "html"),
              let next = Bundle.main.url(forResource: "TestDestination", withExtension: "html") else { return }
        testPages = [start.standardizedFileURL, next.standardizedFileURL]
        hasOpenedPage = true
        webView.loadFileURL(start, allowingReadAccessTo: start.deletingLastPathComponent())
    }
    #endif
}

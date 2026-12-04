import SwiftUI
import UIKit
import WebKit

#if DEBUG
enum BrowserChromeFixture {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["BROWLINGO_TEST_BROWSER_CHROME"] == "1"
    }

    static var nativeOnly: Bool {
        enabled && ProcessInfo.processInfo.environment["BROWLINGO_TEST_BROWSER_CHROME_NATIVE"] == "1"
    }
}
#endif

struct BrowserChromeBounds {
    let toolbarBottom: CGFloat
    let tabBarTop: CGFloat
}

@MainActor
struct BrowserWebViewport: UIViewControllerRepresentable {
    let webView: WKWebView
    let topOverlap: CGFloat
    let chrome: BrowserChromeBounds?
    let documentRevision: Int

    func makeUIViewController(context: Context) -> Container {
        let container = Container(webView: webView)
        container.apply(topOverlap: topOverlap, chrome: chrome, documentRevision: documentRevision)
        return container
    }

    func updateUIViewController(_ container: Container, context: Context) {
        container.apply(topOverlap: topOverlap, chrome: chrome, documentRevision: documentRevision)
    }

    static func dismantleUIViewController(_ container: Container, coordinator: ()) {
        guard container.webView.superview === container.view else { return }
        container.apply(topOverlap: 0, chrome: nil, documentRevision: -1)
        container.webView.removeFromSuperview()
    }

    final class Container: UIViewController {
        private enum Edge: Equatable {
            case automatic
            case pinned
            case cover
        }

        private struct EdgeHistory {
            private var observedPin = false

            mutating func resolve(covered: CGFloat, surface: EdgeSurface?, effectHidden: Bool,
                                  finishedSettling: Bool) -> Edge {
                guard covered > 0, let surface else { return .automatic }
                if surface.kind == .solid {
                    observedPin = true
                    return .pinned
                }
                // A hidden effect can persist from startup or after a former pin. Only the
                // latter has page evidence that makes stale paint eligible for a cover.
                if finishedSettling && !effectHidden { observedPin = false }
                return observedPin && effectHidden ? .cover : .automatic
            }
        }

        let webView: WKWebView
        private let viewport = Viewport()
        private var chrome: BrowserChromeBounds?
        private var legacyOverlap: CGFloat = 0
        private var documentRevision = -1
        private var observer: BrowserChromeObserver?
        private var evidence: EdgeEvidence?
        private var topHistory = EdgeHistory()
        private var bottomHistory = EdgeHistory()
        private var settle: Task<Void, Never>?
        private var statusStyle: UIStatusBarStyle = .default
        private var explicitInk: Bool?
        private let originalInset: UIEdgeInsets
        private let originalAdjustment: UIScrollView.ContentInsetAdjustmentBehavior
        private let originalBottomStyle: UIScrollEdgeEffect.Style
        private let originalBottomHidden: Bool
        #if DEBUG
        private let diagnostic = UILabel()
        #endif

        init(webView: WKWebView) {
            self.webView = webView
            let scroll = webView.scrollView
            originalInset = scroll.contentInset
            originalAdjustment = scroll.contentInsetAdjustmentBehavior
            originalBottomStyle = scroll.bottomEdgeEffect.style
            originalBottomHidden = scroll.bottomEdgeEffect.isHidden
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(webView:)") }

        override func loadView() {
            view = viewport
            viewport.addSubview(webView)
            for cover in [viewport.top, viewport.bottom] {
                cover.backgroundColor = .systemBackground
                cover.isUserInteractionEnabled = false
                cover.accessibilityElementsHidden = true
                cover.isHidden = true
                viewport.addSubview(cover)
            }
            webView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                webView.topAnchor.constraint(equalTo: viewport.topAnchor),
                webView.leadingAnchor.constraint(equalTo: viewport.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
                webView.bottomAnchor.constraint(equalTo: viewport.bottomAnchor)
            ])
            #if DEBUG
            if BrowserChromeFixture.enabled {
                diagnostic.accessibilityIdentifier = "browser.chrome-diagnostic"
                diagnostic.isAccessibilityElement = true
                diagnostic.isUserInteractionEnabled = false
                diagnostic.font = .systemFont(ofSize: 6)
                diagnostic.textColor = .clear
                diagnostic.translatesAutoresizingMaskIntoConstraints = false
                viewport.addSubview(diagnostic)
                NSLayoutConstraint.activate([
                    diagnostic.leadingAnchor.constraint(equalTo: viewport.leadingAnchor, constant: 5),
                    diagnostic.centerYAnchor.constraint(equalTo: viewport.centerYAnchor),
                    diagnostic.widthAnchor.constraint(equalToConstant: 28),
                    diagnostic.heightAnchor.constraint(equalToConstant: 10)
                ])
            }
            #endif
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Container, _) in
                self.updateAppearance()
            }
        }

        override var preferredStatusBarStyle: UIStatusBarStyle { statusStyle }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            updateInsets()
        }

        func apply(topOverlap: CGFloat, chrome: BrowserChromeBounds?, documentRevision: Int) {
            legacyOverlap = topOverlap
            self.chrome = chrome
            self.documentRevision = documentRevision
            updateInsets()
        }

        private func updateInsets() {
            let scroll = webView.scrollView
            if let chrome, let window = viewport.window {
                let frame = viewport.convert(viewport.bounds, to: window)
                let covered = UIEdgeInsets(top: max(0, chrome.toolbarBottom - frame.minY), left: 0,
                                           bottom: max(0, frame.maxY - chrome.tabBarTop), right: 0)
                guard chrome.toolbarBottom > 0, chrome.tabBarTop > chrome.toolbarBottom,
                      frame.width > 0, covered.top + covered.bottom < frame.height else { return }
                let coverageChanged = viewport.covered != covered
                viewport.covered = covered
                if additionalSafeAreaInsets != .zero { additionalSafeAreaInsets = .zero }
                if scroll.contentInsetAdjustmentBehavior != .never { scroll.contentInsetAdjustmentBehavior = .never }
                if scroll.contentInset != covered { scroll.contentInset = covered }
                if webView.obscuredContentInsets != covered { webView.obscuredContentInsets = covered }
                if scroll.topEdgeEffect.style != .soft { scroll.topEdgeEffect.style = .soft }
                if scroll.bottomEdgeEffect.style != .soft { scroll.bottomEdgeEffect.style = .soft }

                if observer == nil {
                    setContentScrollView(scroll, for: .bottom)
                    observer = BrowserChromeObserver(webView: webView, documentRevision: documentRevision) { [weak self] evidence in
                        self?.setEvidence(evidence)
                        self?.settleAppearance()
                    }
                } else {
                    observer?.updateDocumentRevision(documentRevision)
                }
                if coverageChanged { settleAppearance() }
                return
            }

            if let observer {
                self.observer = nil
                observer.stop()
                settle?.cancel()
                setEvidence(nil)
                updateAppearance()
                setContentScrollView(nil, for: .bottom)
                webView.obscuredContentInsets = .zero
                scroll.contentInsetAdjustmentBehavior = originalAdjustment
                scroll.contentInset = originalInset
                scroll.bottomEdgeEffect.style = originalBottomStyle
                scroll.bottomEdgeEffect.isHidden = originalBottomHidden
            }
            viewport.covered = UIEdgeInsets(top: legacyOverlap, left: 0, bottom: 0, right: 0)
            if additionalSafeAreaInsets.top != legacyOverlap { additionalSafeAreaInsets.top = legacyOverlap }
            let top = scroll.topEdgeEffect
            if top.style != .soft { top.style = .soft }
            if top.isHidden != (legacyOverlap == 0) { top.isHidden = legacyOverlap == 0 }
        }

        private func setEvidence(_ next: EdgeEvidence?) {
            if evidence?.token != next?.token {
                topHistory = EdgeHistory()
                bottomHistory = EdgeHistory()
                explicitInk = nil
            }
            evidence = next
        }

        private func settleAppearance() {
            updateAppearance()
            settle?.cancel()
            // The DOM can report a boundary change before WebKit commits the edge effect.
            settle = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                self?.updateAppearance()
                try? await Task.sleep(for: .milliseconds(520))
                guard !Task.isCancelled else { return }
                self?.updateAppearance(finishedSettling: true)
            }
        }

        private func updateAppearance(finishedSettling: Bool = false) {
            let scroll = webView.scrollView
            let topEffectHidden = scroll.topEdgeEffect.isHidden
            let bottomEffectHidden = scroll.bottomEdgeEffect.isHidden
            // A solid surface classifies the DOM edge independently. A hidden effect is
            // still required for fallback paint or explicit ink, since it controls the
            // effect and doesn't confirm when the native surface has been composited.
            let top = topHistory.resolve(covered: viewport.covered.top, surface: evidence?.top,
                                         effectHidden: topEffectHidden, finishedSettling: finishedSettling)
            let bottom = bottomHistory.resolve(covered: viewport.covered.bottom, surface: evidence?.bottom,
                                               effectHidden: bottomEffectHidden, finishedSettling: finishedSettling)
            #if DEBUG
            if BrowserChromeFixture.nativeOnly {
                updateDiagnostic(top: top, bottom: bottom, status: .default,
                                 topEffectHidden: topEffectHidden, bottomEffectHidden: bottomEffectHidden,
                                 finishedSettling: finishedSettling)
                return
            }
            #endif
            viewport.top.isHidden = top != .cover
            viewport.bottom.isHidden = bottom != .cover

            let next: UIStatusBarStyle
            if top == .pinned, topEffectHidden, let luminance = evidence?.top.luminance {
                let threshold = explicitInk.map { $0 ? 0.191 : 0.168 } ?? 0.179
                let light = luminance < threshold
                explicitInk = light
                next = light ? .lightContent : .darkContent
            } else {
                explicitInk = nil
                if top == .cover {
                    next = traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
                } else {
                    next = .default
                }
            }
            if statusStyle != next {
                statusStyle = next
                setNeedsStatusBarAppearanceUpdate()
            }
            #if DEBUG
            updateDiagnostic(top: top, bottom: bottom, status: next,
                             topEffectHidden: topEffectHidden, bottomEffectHidden: bottomEffectHidden,
                             finishedSettling: finishedSettling)
            #endif
        }

        #if DEBUG
        private func updateDiagnostic(top: Edge, bottom: Edge, status: UIStatusBarStyle,
                                      topEffectHidden: Bool, bottomEffectHidden: Bool, finishedSettling: Bool) {
            guard BrowserChromeFixture.enabled else { return }
            let frame = viewport.convert(viewport.bounds, to: viewport.window)
            let offset = webView.scrollView.contentOffset
            let covers = "\(viewport.top.isHidden ? 0 : Int(viewport.top.frame.height))/" +
                "\(viewport.bottom.isHidden ? 0 : Int(viewport.bottom.frame.height))"
            let dom = evidence.map { "\($0.top.kind.rawValue)/\($0.bottom.kind.rawValue)" } ?? "none/none"
            let appearance = traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
            let value = "top=\(top) bottom=\(bottom) status=\(status.rawValue) seq=\(evidence?.sequence ?? 0) "
                + "dom=\(dom) effectHidden=\(topEffectHidden)/\(bottomEffectHidden) "
                + "settled=\(finishedSettling) appearance=\(appearance) "
                + "frame=\(frame) inset=\(webView.scrollView.adjustedContentInset) cover=\(covers) offset=\(offset)"
            if diagnostic.text != value {
                diagnostic.text = value
                diagnostic.accessibilityLabel = value
            }
        }
        #endif
    }

    private final class Viewport: UIView {
        var covered = UIEdgeInsets.zero {
            didSet { if covered != oldValue { setNeedsLayout() } }
        }
        let top = UIView()
        let bottom = UIView()

        override func layoutSubviews() {
            super.layoutSubviews()
            top.frame = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: covered.top)
            bottom.frame = CGRect(x: bounds.minX, y: bounds.maxY - covered.bottom,
                                  width: bounds.width, height: covered.bottom)
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            point.y >= bounds.minY + covered.top && point.y <= bounds.maxY - covered.bottom &&
                super.point(inside: point, with: event)
        }
    }
}

private struct EdgeEvidence: Decodable {
    let token: UUID
    let sequence: Int
    let top: EdgeSurface
    let bottom: EdgeSurface
}

private struct EdgeSurface: Decodable {
    enum Kind: String, Decodable { case plain, uncertain, solid }
    let kind: Kind
    let rgb: [UInt8]?

    var isValid: Bool { kind == .solid ? rgb?.count == 3 : rgb == nil }

    var luminance: Double? {
        guard kind == .solid, let rgb, rgb.count == 3 else { return nil }
        let channels = rgb.map {
            let value = Double($0) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }
}

@MainActor
private final class BrowserChromeObserver: NSObject, WKScriptMessageHandler {
    private static let world = WKContentWorld.world(name: "BrowlingoBrowserChrome")
    private static let name = "browserChrome"
    private static let source = Bundle.main.url(forResource: "BrowserChrome", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    private weak var webView: WKWebView?
    private var loading: NSKeyValueObservation?
    private var token: UUID?
    private var sequence = 0
    private var documentRevision: Int
    private var install: Task<Void, Never>?
    private let onEvidence: (EdgeEvidence?) -> Void

    init(webView: WKWebView, documentRevision: Int, onEvidence: @escaping (EdgeEvidence?) -> Void) {
        self.webView = webView
        self.documentRevision = documentRevision
        self.onEvidence = onEvidence
        super.init()
        webView.configuration.userContentController.add(self, contentWorld: Self.world, name: Self.name)
        loading = webView.observe(\.isLoading) { [weak self] _, _ in
            Task { @MainActor in self?.navigationChanged() }
        }
        navigationChanged()
    }

    func updateDocumentRevision(_ revision: Int) {
        guard revision != documentRevision else { return }
        documentRevision = revision
        resetEvidence()
        navigationChanged()
    }

    func stop() {
        loading = nil
        install?.cancel()
        guard let webView else { return }
        self.webView = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.name,
                                                                                 contentWorld: Self.world)
        if let token {
            webView.callAsyncJavaScript(
                "if (globalThis.browlingoBrowserChrome?.token === token) globalThis.browlingoBrowserChrome.stop()",
                arguments: ["token": token.uuidString], in: nil, in: Self.world, completionHandler: nil)
        }
        token = nil
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.webView === webView else { return }
        accept(message.body)
    }

    private func accept(_ value: Any?) {
        guard let token, let text = value as? String, text.utf8.count <= 512,
              let evidence = try? JSONDecoder().decode(EdgeEvidence.self, from: Data(text.utf8)),
              evidence.token == token, evidence.sequence > sequence,
              evidence.top.isValid, evidence.bottom.isValid else { return }
        sequence = evidence.sequence
        onEvidence(evidence)
    }

    private func navigationChanged() {
        guard let webView else { return }
        if webView.isLoading {
            resetEvidence()
        } else if token == nil, let source = Self.source {
            let next = UUID()
            token = next
            sequence = 0
            install = Task { [weak self, weak webView] in
                guard let self, let webView, self.token == next, !Task.isCancelled else { return }
                let initial = try? await webView.callAsyncJavaScript(source, arguments: ["token": next.uuidString],
                                                                     in: nil, contentWorld: Self.world)
                if self.token == next && !Task.isCancelled { self.accept(initial) }
            }
        }
    }

    private func resetEvidence() {
        guard token != nil else { return }
        token = nil
        install?.cancel()
        onEvidence(nil)
    }
}

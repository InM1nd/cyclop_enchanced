import SwiftUI
import WebKit

enum IdleArtwork: String {
    case jelly, knot, dendrite, board, blackhole, radar, system

    var page: String {
        switch self {
        case .jelly, .knot: "art"
        case .dendrite, .board, .blackhole: "network"
        case .radar: "radar"
        case .system: "system"
        }
    }
}

/// Play the bundled ASCII artwork inside the existing idle window. The
/// artwork receives the palette and process counts from Cyclop.
struct IdleArtworkView: NSViewRepresentable {
    let artwork: IdleArtwork
    let counts: [Int]
    let accent: String
    let defaultAccent: String
    let reduceMotion: Bool
    var black = false
    /// Machine vitals for the System page (`SystemStatsStore.Host.json`).
    var hosts: [[String: Any]] = []
    /// Called once the page has drawn its first state, so the overlay can
    /// fade in something real instead of a page still loading.
    var onReady: () -> Void = {}

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = PassiveWebView(frame: .zero, configuration: configuration)
        // Until the page paints, WebKit fills with white; transparent lets
        // the black backdrop show instead.
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = context.coordinator
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.update(self, in: webView)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private static let artworkDirectory = Bundle.main.resourceURL?
        .appending(path: "IdleScreens", directoryHint: .isDirectory).absoluteURL

    private final class PassiveWebView: WKWebView {
        override var acceptsFirstResponder: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private var page: URL?
        private var loaded = false
        private var attemptedRecovery = false
        private var state: Data?
        private var onReady: (() -> Void)?

        func update(_ view: IdleArtworkView, in webView: WKWebView) {
            if !loaded { onReady = view.onReady }
            guard let directory = IdleArtworkView.artworkDirectory else { return }
            let url = directory.appending(path: "\(view.artwork.page).html").absoluteURL
            let total = view.counts.reduce(0, +)
            let next: [String: Any] = [
                "kind": view.artwork.rawValue,
                "counts": view.counts,
                "accent": view.accent,
                "defaultAccent": view.defaultAccent,
                "reduceMotion": view.reduceMotion,
                "black": view.black,
                "hosts": view.hosts,
                "closed": localized("Process closed"),
                "zero": localized("All processes closed"),
                "totalLabel": localized(total == 1 ? "%d process" : "%d processes", total),
                "countLabels": view.counts.map { localized($0 == 1 ? "%d process" : "%d processes", $0) },
            ]
            let encoded = try? JSONSerialization.data(withJSONObject: next, options: .sortedKeys)
            let changed = encoded != state
            state = encoded
            if page != url {
                page = url
                loaded = false
                attemptedRecovery = false
                webView.loadFileURL(url, allowingReadAccessTo: directory)
            } else if loaded && changed {
                applyState(to: webView)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard webView.url == page else { return }
            loaded = true
            applyState(to: webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.targetFrame?.isMainFrame == true && action.request.url == page ? .allow : .cancel
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !attemptedRecovery, let page, let directory = IdleArtworkView.artworkDirectory else { return }
            attemptedRecovery = true
            loaded = false
            webView.loadFileURL(page, allowingReadAccessTo: directory)
        }

        private func applyState(to webView: WKWebView) {
            guard let state, let options = try? JSONSerialization.jsonObject(with: state) else { return }
            webView.callAsyncJavaScript("document.documentElement.toggleAttribute('data-black', Boolean(state.black)); window.setIdleScreen(state)", arguments: ["state": options], in: nil, in: .page) { result in
                if case let .failure(error) = result { NSLog("Cyclop idle artwork: %@", error.localizedDescription) }
                // One more frame for the state to reach the screen.
                let ready = self.onReady
                self.onReady = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { ready?() }
            }
        }
    }
}

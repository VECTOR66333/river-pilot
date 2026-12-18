import RiverPilotKit
import SwiftUI
import WebKit

/// How the brief's page is told what became of an answer it sent.
@MainActor
final class BriefWebChannel {
    fileprivate weak var webView: WKWebView?

    /// Runs one of `BriefSandbox`'s calls in the bridge's own script world.
    func run(_ script: String) {
        webView?.evaluateJavaScript(script, in: nil, in: .defaultClient, completionHandler: nil)
    }
}

/// A rich brief's page, shut in: it keeps nothing, loads nothing, runs no
/// script of its own, and goes nowhere. The one script beside it is
/// `BriefSandbox.bridgeScript`, in the app's own script world, which draws the
/// decisions the brief's thread waits on and posts the user's choice here.
struct BriefWebView: UIViewRepresentable {
    let html: String
    let decisions: [Item]
    let theme: BriefSandbox.Theme
    let channel: BriefWebChannel
    var onMessage: (BriefSandbox.Message) -> Void
    var onLink: (BriefSandbox.Link) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // The page's own scripts never run; the bridge below is the app's, and still does.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.dataDetectorTypes = []
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.addUserScript(
            WKUserScript(source: BriefSandbox.bridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: BriefSandbox.bridgeName)

        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        view.allowsBackForwardNavigationGestures = false
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.accessibilityIdentifier = "brief-rich"
        context.coordinator.view = view
        channel.webView = view
        // Besides the page's policy: nothing that leaves the phone is ever fetched.
        context.coordinator.rules = Task { [weak view] in
            guard let rules = try? await WKContentRuleListStore.default()?.compileContentRuleList(
                forIdentifier: "brief-no-network", encodedContentRuleList: BriefSandbox.networkBlockRules)
            else { return }
            view?.configuration.userContentController.add(rules)
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onMessage = onMessage
        coordinator.onLink = onLink
        channel.webView = view
        coordinator.show(html: html, theme: theme, decisions: decisions)
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.rules?.cancel()
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: BriefSandbox.bridgeName, contentWorld: .defaultClient)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        weak var view: WKWebView?
        var onMessage: (BriefSandbox.Message) -> Void = { _ in }
        var onLink: (BriefSandbox.Link) -> Void = { _ in }
        var rules: Task<Void, Never>?
        private var page: Page?
        private var decisions: [Item] = []
        /// The page has finished loading, so the bridge is there to be told.
        private var ready = false
        private var synced: [Item]?

        private struct Page: Equatable {
            let html: String
            let theme: BriefSandbox.Theme
        }

        /// Loads the page when it or the app's colours changed; otherwise only tells
        /// the bridge which decisions are open, so what the user chose so far stays.
        func show(html: String, theme: BriefSandbox.Theme, decisions: [Item]) {
            self.decisions = decisions
            let next = Page(html: html, theme: theme)
            if page != next {
                page = next
                ready = false
                synced = nil
                view?.loadHTMLString(BriefSandbox.document(html: html, theme: theme), baseURL: nil)
            } else {
                sync()
            }
        }

        private func sync() {
            guard ready, synced != decisions else { return }
            synced = decisions
            view?.evaluateJavaScript(BriefSandbox.syncScript(decisions), in: nil, in: .defaultClient, completionHandler: nil)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            sync()
        }

        /// Only the sandbox's own page loads. A tapped link is handed to the app; nothing else moves the page.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, action.targetFrame?.isMainFrame != false else { return .cancel }
            if BriefSandbox.isOwnPage(url), action.navigationType == .other || action.navigationType == .linkActivated {
                return .allow
            }
            if action.navigationType == .linkActivated, let link = BriefSandbox.link(url) { onLink(link) }
            return .cancel
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == BriefSandbox.bridgeName, message.frameInfo.isMainFrame,
                  let read = BriefSandbox.message(message.body)
            else { return }
            onMessage(read)
        }
    }
}

extension BriefSandbox.Theme {
    /// The app's colours as they show now, for a page that cannot ask for them.
    @MainActor
    static func current(_ scheme: ColorScheme) -> BriefSandbox.Theme {
        let traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
        func hex(_ color: Color) -> String {
            var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            UIColor(color).resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            func part(_ value: CGFloat) -> Int { Int((max(0, min(1, value)) * 255).rounded()) }
            return String(format: "#%02X%02X%02X%02X", part(red), part(green), part(blue), part(alpha))
        }
        return BriefSandbox.Theme(
            dark: scheme == .dark, canvas: hex(Theme.Palette.page), text: hex(.primary), muted: hex(Theme.Palette.muted),
            border: hex(Theme.Palette.controlBorder), ink: hex(Theme.Palette.accent), onInk: hex(Theme.Palette.card))
    }
}

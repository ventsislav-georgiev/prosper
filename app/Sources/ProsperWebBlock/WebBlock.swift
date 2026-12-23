import AppKit
import Network
import WebKit

/// The web view of one block. It holds its delegate itself: a pane that still shows the view after its WebBlocks is gone
/// keeps the navigation check too.
@MainActor package final class WebBlockView: WKWebView {
    package let guardian: WebBlockGuard

    init(guardian: WebBlockGuard, configuration: WKWebViewConfiguration) {
        self.guardian = guardian
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        navigationDelegate = guardian
        uiDelegate = guardian
        allowsLinkPreview = false   // a preview loads the link in a view of its own
        isInspectable = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// #2793: one open block: a view, its store and the state the pane shows. Its kind never changes.
@MainActor package final class WebBlock {
    package let kind: WebBlockKind
    package let view: WebBlockView
    package private(set) var crashed = false
    package private(set) var blockedHost: String?

    private var pending: (@MainActor (WebOpenState) -> Void)?
    private var timeout: Task<Void, Never>?
    /// The load `load` asked for, and the newest one that started since: a page may move on before its first load ends.
    private var asked: WKNavigation?, newest: WKNavigation?

    package init(kind: WebBlockKind, rules: WKContentRuleList, proxy: WebBlockProxy) {
        self.kind = kind
        let guardian = WebBlockGuard(kind: kind)
        view = WebBlockView(guardian: guardian, configuration: Self.configuration(rules: rules, proxy: proxy))
        guardian.block = self
    }

    package static func configuration(rules: WKContentRuleList, proxy: WebBlockProxy) -> WKWebViewConfiguration {
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [proxy.configuration]
        let c = WKWebViewConfiguration()
        c.websiteDataStore = store
        c.userContentController.add(rules)
        c.userContentController.addUserScript(WebPageScript.userScript())
        c.allowsAirPlayForMediaPlayback = false
        c.mediaTypesRequiringUserActionForPlayback = .audio
        c.preferences.isElementFullscreenEnabled = false
        // The first load runs before a pane shows the view; the default would stop a page that is in no window.
        c.preferences.inactiveSchedulingPolicy = .throttle
        return c
    }

    /// Loads `url` and answers after that load, or after `limit`.
    package func load(_ url: URL, within limit: Duration) async -> WebOpenState {
        // Only the fragment differs: the page stays and WebKit reports no load.
        if let now = view.url, url.fragment != nil, Self.page(now) == Self.page(url) {
            view.load(URLRequest(url: url))
            return .loaded
        }
        return await withCheckedContinuation { answer in
            pending = { answer.resume(returning: $0) }
            timeout = Task { [weak self] in
                try? await Task.sleep(for: limit)
                if !Task.isCancelled { self?.settle(.failed("the page did not load in time")) }
            }
            (newest, blockedHost) = (nil, nil)
            asked = view.load(URLRequest(url: url))
            if asked == nil { settle(.failed("the page could not be loaded")) }
        }
    }

    private static func page(_ url: URL) -> Substring { url.absoluteString.prefix { $0 != "#" } }

    /// Answers the running load; a second answer has nobody to go to.
    private func settle(_ state: WebOpenState) {
        timeout?.cancel()
        timeout = nil
        let answer = pending
        pending = nil
        answer?(state)
    }

    /// Ends the page. The rule list stays on the view, in case something still holds it.
    package func close() {
        view.guardian.block = nil
        settle(.failed("the block was closed, or opened again"))
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.removeFromSuperview()
        view.loadHTMLString("", baseURL: nil)   // a view somebody still holds runs no page
    }

    // MARK: from the guard

    func started(_ navigation: WKNavigation?) {
        if newest != nil || navigation === asked { newest = navigation }
    }

    func finished(_ navigation: WKNavigation?) {
        if let newest, navigation === newest { settle(.loaded) }
    }

    func failed(_ navigation: WKNavigation?, _ error: any Error) {
        let e = error as NSError
        if newest == nil, navigation === asked { newest = navigation }
        // Cancelled: the page itself moved on and the next load answers.
        guard let newest, navigation === newest, !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) else { return }
        // Only the domain and number: an error's text can hold the whole address.
        let refused = e.domain == "WebKitErrorDomain" && e.code == 102   // the guard cancelled it
        settle(.failed(refused ? "blocked \(blockedHost ?? "a download")" : "the page could not be loaded (\(e.domain) \(e.code))"))
    }

    func blocked(_ url: URL?) {
        blockedHost = url.flatMap { WebAddress.host(of: $0) ?? $0.scheme } ?? ""
    }

    func processEnded() {
        crashed = true
        settle(.failed("the page crashed"))
    }
}

/// Answers everything a page can ask of the app. All of it is refused without showing anything, except a load of the
/// block's own kind.
@MainActor package final class WebBlockGuard: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let kind: WebBlockKind
    weak var block: WebBlock?

    init(kind: WebBlockKind) { self.kind = kind }

    // MARK: loads

    /// Links, forms, scripts, redirects and frames. A page never moves the block to the other kind, and the target is
    /// never handed to another view. Not checked yet: a clicked link to a host that an installed app claims (#2820).
    package func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        if action.shouldPerformDownload { return decisionHandler(.cancel) }
        if let url, action.targetFrame?.isMainFrame == false, WebAddress.isPageMade(url) { return decisionHandler(.allow) }
        guard WebAddress(url).kind == kind else {
            block?.blocked(url)
            return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    package func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                         decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let attached = disposition.lowercased().hasPrefix("attachment")
        decisionHandler(response.canShowMIMEType && !attached ? .allow : .cancel)
    }

    package func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { block?.started(navigation) }
    package func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { block?.finished(navigation) }
    package func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { block?.failed(navigation, error) }
    package func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { block?.failed(navigation, error) }
    package func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { block?.processEnded() }

    /// A server's certificate gets the system's own check, never an override. A sign-in, the proxy's included, and a
    /// request for a client certificate are turned down, so neither a password nor a Keychain question appears.
    package func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                         completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let isServer = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(isServer ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }

    // MARK: windows, questions, files, devices

    package func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                         windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    package func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                         completionHandler: @escaping @MainActor () -> Void) { completionHandler() }

    package func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                         completionHandler: @escaping @MainActor (Bool) -> Void) { completionHandler(false) }

    package func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                         initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) { completionHandler(nil) }

    package func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                         completionHandler: @escaping @MainActor ([URL]?) -> Void) { completionHandler(nil) }

    package func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                         type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
}

import AppKit
import Network
import WebKit

/// The web view of one block. It holds its delegate itself and keeps it until it is freed, also after the block is closed:
/// a WKWebView without one asks macOS to open what it cannot load in another app (WebKit, NavigationState.mm).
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
    /// The page on screen, as of its commit. view.url will not do: during a load it is the address being asked for, and a
    /// server that never answers leaves the old page up under it.
    private var committed: URL?

    private var pending: (@MainActor (WebOpenState) -> Void)?
    private var timeout: Task<Void, Never>?
    /// The load `load` asked for, and the newest one that started since: a page may move on before its first load ends.
    private var asked: WKNavigation?, newest: WKNavigation?
    /// From `load` until that load starts. view.url is already its address then, also when another page commits.
    private var isAsking = false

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
        if let now = shown, url.fragment != nil, Self.page(now) == Self.page(url) {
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
            isAsking = true
            asked = view.load(URLRequest(url: url))
            if asked == nil { settle(.failed("the page could not be loaded")) }
        }
    }

    /// Scheme, host and port of the page on screen; empty before the first commit and after a crash or a close.
    package var address: String { WebAddress.origin(committed) }

    /// A fragment or pushState move commits nothing and only changes view.url, within the origin. With no load running
    /// view.url is the page on screen, so it is taken from there.
    private var shown: URL? {
        guard committed != nil, !view.isLoading, let now = view.url, WebAddress.origin(now) == address else { return committed }
        return now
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

    /// Ends the page. The rule list and the guard, closed from here on, stay on the view: the page runs until the empty one
    /// replaces it, and something may still hold the view.
    package func close() {
        view.guardian.block = nil
        committed = nil
        settle(.failed("the block was closed, or opened again"))
        view.stopLoading()
        view.removeFromSuperview()
        view.loadHTMLString("", baseURL: nil)   // a view somebody still holds runs no page
    }

    // MARK: from the guard

    func started(_ navigation: WKNavigation?) {
        if navigation === asked { isAsking = false }
        if newest != nil || navigation === asked { newest = navigation }
    }

    func didCommit() { committed = isAsking ? nil : view.url }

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
        committed = nil
        settle(.failed("the page crashed"))
    }
}

/// Answers everything a page can ask of the app. All of it is refused without showing anything, except a load of the
/// block's own kind. Closed once the block is gone: then every load but the empty page is cancelled.
@MainActor package final class WebBlockGuard: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let kind: WebBlockKind
    weak var block: WebBlock?
    /// Told each answer given while closed; for the tests.
    package var onClosedAnswer: (@MainActor (_ url: URL?, _ allowed: Bool) -> Void)?

    init(kind: WebBlockKind) { self.kind = kind }

    // MARK: loads

    private func closedAllows(_ url: URL?, inMainFrame: Bool) -> Bool {
        let blank = inMainFrame && url?.absoluteString == "about:blank"
        onClosedAnswer?(url, blank)
        return blank
    }

    /// Links, forms, scripts, redirects and frames. A page never moves the block to the other kind, and the target is
    /// never handed to another view. Not checked yet: a clicked link to a host that an installed app claims (#2820).
    package func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        guard block != nil else {
            let inMainFrame = action.targetFrame?.isMainFrame == true, allowed = closedAllows(url, inMainFrame: inMainFrame)
            decisionHandler(allowed ? .allow : .cancel)
            // The page's own move ended the empty load that was on its way, so the page would run on: load it again.
            if inMainFrame, !allowed { webView.loadHTMLString("", baseURL: nil) }
            return
        }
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
        guard block != nil else {
            return decisionHandler(closedAllows(response.response.url, inMainFrame: response.isForMainFrame) ? .allow : .cancel)
        }
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let attached = disposition.lowercased().hasPrefix("attachment")
        decisionHandler(response.canShowMIMEType && !attached ? .allow : .cancel)
    }

    package func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { block?.started(navigation) }
    package func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { block?.didCommit() }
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

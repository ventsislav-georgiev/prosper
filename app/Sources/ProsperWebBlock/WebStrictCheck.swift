import Foundation
import WebKit

/// #2825: whether lockdown really takes WebRTC and WebTransport away on this macOS. Apple promises "feature disablement"
/// without naming them, so before the first strict block a hidden view with lockdown on is asked. It has no page script of
/// ours, which would remove the names itself, and loads nothing from anywhere. A yes is kept; anything else is not.
@MainActor package final class WebStrictCheck: NSObject, WKNavigationDelegate {
    /// Answers with the two types as text, or nil for an error. A late answer is ignored.
    typealias Ask = @MainActor (WKWebView, @escaping @MainActor (String?) -> Void) -> Void

    static let html = "<!doctype html><title>check</title>"
    /// https, because WebTransport is only there in a secure page. The name .invalid is reserved and never exists.
    static let base = URL(string: "https://strict-check.invalid/")
    static let question = "typeof RTCPeerConnection + ' ' + typeof WebTransport"

    /// The tests answer in the page's place.
    var ask: Ask = { view, answer in
        view.evaluateJavaScript(WebStrictCheck.question, in: nil, in: .page) { answer((try? $0.get()) as? String) }
    }
    var limit: Duration = .seconds(5)

    /// There only while a check runs.
    private(set) var view: WKWebView?
    private(set) var waiting: [CheckedContinuation<Bool, Never>] = []
    private var clock: Task<Void, Never>?
    private var passed = false

    /// True when both are missing. Calls that come while a check runs share it.
    func passes() async -> Bool {
        if passed { return true }
        return await withCheckedContinuation {
            waiting.append($0)
            if view == nil { begin() }
        }
    }

    /// Ends a running check without a yes and lets go of its view.
    func stop() { end(false) }

    private func begin() {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.defaultWebpagePreferences.isLockdownModeEnabled = true
        c.preferences.inactiveSchedulingPolicy = .throttle   // it is in no window
        let view = WKWebView(frame: .zero, configuration: c)
        view.navigationDelegate = self
        self.view = view
        clock = Task { [weak self, limit] in
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { self?.end(false) }
        }
        view.loadHTMLString(Self.html, baseURL: Self.base)
    }

    private func end(_ yes: Bool) {
        passed = passed || yes
        clock?.cancel()
        if let view { WebEndedViews.hold(view) }   // its address is https, so it has the observers too
        (clock, view) = (nil, nil)
        let all = waiting
        waiting = []
        for one in all { one.resume(returning: yes) }
    }

    /// The end of an older check's view says nothing about the one that runs.
    private func failed(_ webView: WKWebView) { if webView === view { end(false) } }

    package func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === view else { return }
        ask(webView) { [weak self, weak webView] text in
            guard let self, let webView, webView === view else { return }
            end(text == "undefined undefined")
        }
    }
    package func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { failed(webView) }
    package func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { failed(webView) }
    package func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed(webView) }

    /// Without this method WebKit may hand an address to another app (WebBlockView).
    package func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url == Self.base ? .allow : .cancel)
    }
}

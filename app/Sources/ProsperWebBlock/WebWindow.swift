import Foundation
import WebKit

/// #3261: the second window of a page that talks back to it, as many sign-ins need it. It is a WebBlock of its own that belongs to the block of
/// its page, the opener: a view made with the configuration WebKit hands in, so with the same store, rules, scripts, handlers and way out.
/// Nothing of these is added or ended here.
@MainActor enum WebWindow {
    /// Nobody can see a window yet, so none is made: a page's window is loaded in its place. Only the tests turn this on.
    static var isOn = false
}

/// #3708: who wanted a window, as Prosper saw the press and WebKit names the frame. Nothing of it is the page's word.
package struct WebWindowWish {
    package enum Press { case click, key, agent }
    package let press: Press
    /// The host of the frame that asked, when that is of another site than its page.
    package let frame: String?
}

/// Why a window ends.
enum WebWindowEnd {
    /// Prosper wants it, and the opener's page is there: it must read `closed`.
    case asked
    /// The page of the window closed it.
    case closed
    /// The process of both ended or hangs, so no page is asked.
    case lost
    /// The opener's block ends, and its store with it: nothing in that is left to remove.
    case withOpener
}

extension WebBlock {
    /// THE ONE WAY a window ends, whatever the reason; the second call finds none. Never the store or the port: they are the opener's. The process
    /// only when the page hangs in one of its own (`frees`). No empty page either, which would tell the opener that the window is open again.
    func closesWindow(_ why: WebWindowEnd = .asked) {
        guard let old = window else { return }
        let hasLogin = old.visits?.isUsed == true
        window = nil
        old.endsAsWindow()
        old.view.removeFromSuperview()
        view.handover.changes()   // #3262: the opener is under the person's hand again
        let gone = WebClosedWindows.lets(old.view, why, of: self, hasLogin: hasLogin)
        // What the sign-in left goes once nothing of its page can bring it back.
        if why != .withOpener { old.visits?.ends { await gone.value } }
    }

    /// The page of this window did not answer in time. Most share the process of their opener; one opened with `noopener` has its own (#3689), and
    /// no public call tells which. So the window is asked before its opener: one process answers in the order it is asked, and when the opener alone
    /// answers, the window hangs in a process of its own, which ends.
    ///
    /// When neither does: WebKit removes nothing while a process with the store hangs, and every command would wait for good. So with a login to
    /// remove the opener goes its own way out of a hang, if no open does that already. Without one it keeps its page, and its word is waited for
    /// however late: the end of its process is one too.
    fileprivate func frees(_ window: ObjectIdentifier, hasLogin: Bool) async {
        func isHere() -> Bool { view.guardian.block != nil && !crashed && renewal == nil }
        if isHere() {
            let own = WebAnswer(), limit: @MainActor () async -> Void = { [sleeps] in await sleeps(.seconds(5)) }
            WebClosedWindows.asks(WebClosedWindows.old(window)) { own.came = true }
            let lives = await WebWord.comes(within: hasLogin ? limit : nil) { WebClosedWindows.asks(view, $0) }
            if lives, own.came { return }
            if !lives, isHere() { _ = await renews() }
        }
        WebClosedWindows.endsProcess(of: window)   // the opener answered from another one, or its own is over
    }

    /// The opener goes to another host, or is there. While the person's login of the window is in the store the window ends before that page
    /// is asked for, and the guard waits for the removal. Within its host the opener may move: some pages do while they wait.
    func moves(to url: URL?, isThere: Bool) {
        guard let window, url.flatMap(WebAddress.host(of:)) != window.openersHost, isThere || window.visits?.isUsed == true else { return }
        closesWindow()
    }

    /// The window shows another site than its opener's.
    var isElsewhere: Bool {
        guard let home = visits?.home else { return false }
        return [shown, view.url].contains { WebSite.of($0).map { $0 != home } == true }
    }
}

/// The views of windows that are over, until each can go.
@MainActor enum WebClosedWindows {
    /// The longest wait for a page to say that it closed (it took 1 to 30 ms); one that hangs does not.
    static let limit: Duration = .seconds(1)
    /// The tests hold the wait here.
    static var wait: @MainActor () async -> Void = { try? await Task.sleep(for: limit) }
    private(set) static var all: [WebBlockView] = []

    /// The task ends when the view was let go of. By then its page closed or hangs no more, or this macOS lacks the call to end it.
    static func lets(_ view: WebBlockView, _ why: WebWindowEnd, of opener: WebBlock, hasLogin: Bool) -> Task<Void, Never> {
        all.append(view)
        let id = ObjectIdentifier(view)   // the task must not hold the view, see WebEndedViews
        return Task {
            let isOver = why == .lost || why == .withOpener
            if isOver { endsProcess(of: id) }   // the opener's ended in the turn that began this, so one they share is over already
            var hangs = false
            if why == .asked { hangs = !(await closes(id)) }
            if old(id)?.awaitsScreenTime == true { await WebEndedViews.wait() }
            // #3689: last, as its scripts run on after it closed, until the view goes.
            if !isOver, !hangs { hangs = !(await answers(id)) }
            if hangs { await opener.frees(id, hasLogin: hasLogin) }
            all.removeAll { ObjectIdentifier($0) == id }
        }
    }

    fileprivate static func old(_ id: ObjectIdentifier) -> WebBlockView? { all.first { ObjectIdentifier($0) == id } }

    /// A page that closed itself still answers.
    private static func answers(_ id: ObjectIdentifier) async -> Bool { await WebWord.comes(within: wait) { asks(old(id), $0) } }

    /// Any answer counts, also that the page is gone.
    fileprivate static func asks(_ view: WebBlockView?, _ said: @escaping @MainActor () -> Void) {
        guard let view else { return said() }
        view.evaluateJavaScript("0", in: nil, in: WebPageNews.world) { _ in said() }
    }

    /// As for any page that hangs (#2846).
    fileprivate static func endsProcess(of id: ObjectIdentifier) {
        if let view = old(id) { _ = WebEndedViews.endProcess(of: view) }
    }

    /// False: the page did not say so in time. One that is gone already needs not say it.
    private static func closes(_ id: ObjectIdentifier) async -> Bool {
        await WebWord.comes(within: wait) { said in
            guard let view = old(id) else { return said() }
            view.guardian.closed = said
            view.evaluateJavaScript("window.close(), 0", in: nil, in: WebPageNews.world) { if case .failure = $0 { said() } }
        }
    }
}

/// Whether an answer came.
@MainActor private final class WebAnswer { var came = false }

/// Waits for one word, or for the end of a limit, if there is one. The first of them counts.
@MainActor private final class WebWord {
    private var waiting: CheckedContinuation<Bool, Never>?
    private func ends(_ came: Bool) {
        let done = waiting
        waiting = nil
        done?.resume(returning: came)
    }

    static func comes(within limit: (@MainActor () async -> Void)?, _ asks: (_ said: @escaping @MainActor () -> Void) -> Void) async -> Bool {
        let word = WebWord()
        let clock = limit.map { limit in
            Task {
                await limit()
                word.ends(false)
            }
        }
        defer { clock?.cancel() }
        return await withCheckedContinuation {
            word.waiting = $0
            asks { word.ends(true) }
        }
    }
}

extension WebBlockGuard {
    /// A script of the page wants a window. Links and forms never come here: they ask the guard, which loads them in the page.
    func opensWindow(_ action: WKNavigationAction, with configuration: WKWebViewConfiguration, in webView: WKWebView) -> WKWebView? {
        guard let block, let view = webView as? WebBlockView else { return nil }
        let press = view.input.usesPress()
        guard press == .persons || press == .agents && block.taking()?.isOn != true else { return nil }
        func refuses(_ why: String) -> WKWebView? {
            block.refusedWindow = "the page wanted a new window, and nothing was opened: \(why)"
            return nil
        }
        if block.opener != nil { return refuses("a window cannot open another") }
        if let one = block.window { return refuses("one is open already" + (one.name.map { ", block \($0.id)" } ?? "")) }
        // Many sign-ins open an empty one first and give it an address later.
        if let url = action.request.url, !["", "about:blank"].contains(url.absoluteString) {
            guard !WebAddress.isPageMade(url), url.scheme?.lowercased() != "javascript" else { return refuses("it has no address of its own") }
            guard WebAddress(url).kind == block.kind else {
                block.blocked(url)
                return refuses("blocked \(block.blockedHost ?? "")")
            }
        }
        // As for a window that is loaded in the page (#3653).
        if block.isMoving, !(press == .persons && block.isStopping && !block.isLeaving) { return nil }
        let window = WebBlock(windowOf: block, configuration)
        window.name = block.namesWindow().map { WebWindowName(id: $0, wanted: action.request.url) }   // #3263
        window.wanted = WebWindowWish(press: press == .agents ? .agent : view.input.pressIsKey ? .key : .click, frame: foreignFrame(of: action, in: block))
        block.window = window
        return window.view
    }

    /// The host of the frame that asked, by its origin as WebKit has it, when that is of another site than the page on screen. nil also for a frame
    /// without an origin of its own (a sandbox): WebKit gives no host for it.
    private func foreignFrame(of action: WKNavigationAction, in block: WebBlock) -> String? {
        // By its name, as in `lets`: WebKit can have none, though the header says there is always one.
        guard let source = action.value(forKey: #keyPath(WKNavigationAction.sourceFrame)) as? WKFrameInfo, !source.isMainFrame else { return nil }
        let host = source.securityOrigin.host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty, WebSite.of(host) != block.shown.flatMap(WebAddress.host(of:)).map({ WebSite.of($0) }) else { return nil }
        return host
    }

    /// A link or a form of a window that wants a new one is loaded in the window, by its page: a load of the app would cut it from its opener.
    func goesOn(to url: URL, in view: WKWebView) {
        view.callAsyncJavaScript("location.href = to", arguments: ["to": url.absoluteString], in: nil, in: WebPageNews.world)
    }
}

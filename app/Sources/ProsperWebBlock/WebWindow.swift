import Foundation
import WebKit

/// #3261: the second window of a page that talks back to it, as many sign-ins need it. It is a WebBlock of its own that belongs to the block of
/// its page, the opener: a view made with the configuration WebKit hands in, so with the same store, rules, scripts, handlers and way out.
/// Nothing of these is added or ended here.
@MainActor enum WebWindow {
    /// Nobody can see a window yet, so none is made: a page's window is loaded in its place. Only the tests turn this on.
    static var isOn = false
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
    /// THE ONE WAY a window ends, whatever the reason; the second call finds none. Never the process, the store or the port: they are the
    /// opener's. No empty page either, which would tell the opener that the window is open again.
    func closesWindow(_ why: WebWindowEnd = .asked) {
        guard let old = window else { return }
        window = nil
        old.endsAsWindow()
        old.view.removeFromSuperview()
        view.handover.changes()   // #3262: the opener is under the person's hand again
        let gone = WebClosedWindows.lets(old.view, asks: why == .asked)
        // What the sign-in left goes once nothing of its page can bring it back.
        if why != .withOpener { old.visits?.ends { [weak self] in if await !gone.value { await self?.frees() } } }
    }

    /// A window that hung hangs its opener too, and WebKit removes nothing while a process with the store hangs: every command would wait for
    /// good. So the opener goes its own way out of a hang, if it does not answer and no open does that already.
    private func frees() async {
        func isHere() -> Bool { view.guardian.block != nil && !crashed && renewal == nil }
        guard isHere() else { return }
        let lives = await WebWord.comes(within: { [sleeps] in await sleeps(.seconds(5)) }) { said in
            view.evaluateJavaScript("0", in: nil, in: WebPageNews.world) { _ in said() }
        }
        if !lives, isHere() { _ = await renews() }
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

    /// `asks`: the page is asked to close. The task ends when the view was let go of. False: the page hung.
    static func lets(_ view: WebBlockView, asks: Bool) -> Task<Bool, Never> {
        all.append(view)
        let id = ObjectIdentifier(view)   // the task must not hold the view, see WebEndedViews
        return Task {
            let hasClosed = asks ? await closes(id) : true
            if all.contains(where: { ObjectIdentifier($0) == id && $0.awaitsScreenTime }) { await WebEndedViews.wait() }
            all.removeAll { ObjectIdentifier($0) == id }
            return hasClosed
        }
    }

    /// False: the page did not say so in time. One that is gone already needs not say it.
    private static func closes(_ id: ObjectIdentifier) async -> Bool {
        await WebWord.comes(within: wait) { said in
            guard let view = all.first(where: { ObjectIdentifier($0) == id }) else { return said() }
            view.guardian.closed = said
            view.evaluateJavaScript("window.close(), 0", in: nil, in: WebPageNews.world) { if case .failure = $0 { said() } }
        }
    }
}

/// Waits for one word, or for the end of a limit. The first of them counts.
@MainActor private final class WebWord {
    private var waiting: CheckedContinuation<Bool, Never>?
    private func ends(_ came: Bool) {
        let done = waiting
        waiting = nil
        done?.resume(returning: came)
    }

    static func comes(within limit: @escaping @MainActor () async -> Void, _ asks: (_ said: @escaping @MainActor () -> Void) -> Void) async -> Bool {
        let word = WebWord()
        let clock = Task {
            await limit()
            word.ends(false)
        }
        defer { clock.cancel() }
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
        block.window = window
        return window.view
    }

    /// A link or a form of a window that wants a new one is loaded in the window, by its page: a load of the app would cut it from its opener.
    func goesOn(to url: URL, in view: WKWebView) {
        view.callAsyncJavaScript("location.href = to", arguments: ["to": url.absoluteString], in: nil, in: WebPageNews.world)
    }
}

import AppKit
import WebKit

/// #3262: what the person's hand may do in one view after another page came under it: a window opened over it, or closed, or went to another host.
/// A page can ask for a double click and change what is under the second half of it. Nothing here happens to a page that never had a window.
///
/// Known limits: only events of this Mac's keyboard and mouse. A press by VoiceOver is no event, and an agent's and an iPhone's pass.
@MainActor final class WebHandover {
    /// A button or a key that went down in this view and whose way up is its.
    private enum Down: Hashable { case button(Int), key(UInt16) }
    /// Return, Enter and Space: each can press what has the focus.
    private static let pressing: Set<UInt16> = [36, 76, 49]
    static let shortest: TimeInterval = 0.5

    /// In the time of events. The tests put their own here, and in `doubleClick`.
    static var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// How long the person gives the second half of a double click.
    static var doubleClick: () -> TimeInterval = { NSEvent.doubleClickInterval }
    /// The view a move came from; nil: it is gone. The tests take it away here.
    static var view: (WKFrameInfo) -> WKWebView? = { $0.webView }

    private var since: TimeInterval?
    /// The next picture is the first one of the new page, as far as WebKit tells.
    private var awaitsPicture = false
    private var down: Set<Down> = []
    /// The clicks that follow each other now began before the change, or with one that was dropped.
    private var clicksAreOld = false

    /// The person typed in this view, or put a text in.
    private(set) var hasTyped = false
    /// The opener moved the window to another host after that: no key and no text until the person clicks in it.
    private(set) var awaitsClick = false
    private var host: String?
    /// The opener asked for the move the guard was asked about last, until that starts; then the move itself.
    private(set) var isOpeners = false
    private weak var openersMove: WKNavigation?

    /// This view had a window, or is one.
    var isOn: Bool { since != nil }

    /// Another page is under the person's hand, from now on.
    func changes(toNewPage: Bool = false) {
        (since, awaitsPicture, clicksAreOld) = (Self.now(), toNewPage, true)
        down = []
    }

    /// The old picture can stay after the commit, so the pause begins again. Once, and not after a press that the page got.
    func pictured() {
        guard awaitsPicture else { return }
        (since, awaitsPicture) = (Self.now(), false)
    }

    /// The page does not get this event of the person, nor anything that belongs to it. It is not kept for later.
    func drops(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let button = Down.button(event.buttonNumber)
            if isEarly(event) || event.clickCount > 1 && clicksAreOld {
                clicksAreOld = true
                down.remove(button)
                return true
            }
            (clicksAreOld, awaitsPicture, awaitsClick) = (false, false, false)
            down.insert(button)
            return false
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: return down.remove(.button(event.buttonNumber)) == nil && isOn
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return isOn && !down.contains(.button(event.buttonNumber))
        case .pressure: return isOn && !down.contains(.button(0))
        case .keyDown:
            let key = Down.key(event.keyCode)
            if awaitsClick || Self.pressing.contains(event.keyCode) && (isEarly(event) || isOn && event.isARepeat && !down.contains(key)) {
                down.remove(key)
                return true
            }
            down.insert(key)
            if !event.modifierFlags.contains(.command) { hasTyped = true }
            return false
        case .keyUp: return down.remove(.key(event.keyCode)) == nil && isOn
        default: return false
        }
    }

    /// By the time it was pressed: one that waited while the app was busy is as early as it was.
    private func isEarly(_ event: NSEvent) -> Bool {
        let now = Self.now()
        return isPause(at: event.timestamp > 0 && event.timestamp < now ? event.timestamp : now)
    }

    private func isPause(at time: TimeInterval) -> Bool { since.map { time < $0 + max(Self.shortest, Self.doubleClick()) } ?? false }

    /// A drop ends a drag that can have begun over the page before.
    var dropsDrag: Bool { isPause(at: Self.now()) }

    func typed() { hasTyped = true }

    // MARK: who moves the window

    /// The guard lets a move of the window's page go on; also for each redirect.
    func moves(byOpener: Bool) { isOpeners = byOpener }
    func started(_ navigation: WKNavigation?) { (openersMove, isOpeners) = (isOpeners ? navigation : nil, false) }

    /// True: the window loses the keyboard now.
    func commits(_ url: URL?, _ navigation: WKNavigation?) -> Bool {
        let new = url.flatMap(WebAddress.host(of:)), isMove = openersMove != nil && openersMove === navigation
        openersMove = nil
        guard new != host else { return false }
        host = new
        changes(toNewPage: true)
        if isMove, hasTyped { awaitsClick = true }
        return isMove && hasTyped
    }
}

extension WebBlockView {
    /// The agent's own events, and those of an iPhone, are not asked about: what the agent may do in a window is its commands' to say.
    func drops(_ event: NSEvent) -> Bool { !input.guards.isMine(event) && handover.drops(event) }

    /// A text that no key brought (dictation, the emoji panel, Paste).
    var dropsText: Bool { handover.awaitsClick && !input.isAgentsText }
}

extension WebBlock {
    /// The guard asks before every move of the main frame. A window moves its opener only within the opener's host: else the page the person comes
    /// back to would be another one than they left. WebKit names the view whose page, or a frame in it, asked.
    func lets(_ action: WKNavigationAction, to url: URL?) -> Bool {
        guard opener != nil || window != nil || view.handover.isOn else { return true }
        // By its name: WebKit can have none for a load of the app, though the header says there is always one.
        let source = action.value(forKey: #keyPath(WKNavigationAction.sourceFrame)) as? WKFrameInfo, asker = source.flatMap(WebHandover.view)
        if opener != nil {
            // #3694: whoever asked is gone, so it may have been the opener. Only what the app asks for needs nobody.
            view.handover.moves(byOpener: asker !== view && !(asker == nil && isApps(action)))
            return true
        }
        // No frame, no window: WebKit gives one for each way a window can move its page, also when it closes in the same script (#3689, WebWindowProcessTests).
        // Also one that closed just now: its page is there a little longer.
        guard source != nil, asker !== view else { return true }
        // #3686: whoever asked is gone, so it may have been a window. Only what the app asks for needs nobody.
        if asker == nil, isApps(action) { return true }
        let host = url.flatMap(WebAddress.host(of:))
        if host != nil, host == (window?.openersHost ?? shown.flatMap(WebAddress.host(of:))) { return true }
        blocked(url)
        refusedWindow = "the window may not move its page to \(blockedHost ?? "")"
        return false
    }

    /// A load of the app, by its mark, or its reload. A step back or forward has no mark, but the page it leaves asks for it, and that is there.
    private func isApps(_ action: WKNavigationAction) -> Bool {
        action.navigationType == .reload ? reloading != nil
            : action.navigationType == .other && action.request.timeoutInterval == WebBlockGuard.appsTimeout
    }

    /// A page of a window is there. The keyboard goes to nobody, not to the opener either.
    func windowCommits(_ navigation: WKNavigation?) {
        guard opener != nil, view.handover.commits(view.url, navigation), view.hasKeyboard else { return }
        view.realWindow?.makeFirstResponder(nil)
    }
}

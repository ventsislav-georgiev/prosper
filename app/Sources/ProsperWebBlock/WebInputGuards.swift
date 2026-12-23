import AppKit
import WebKit

/// #2820: what keeps an agent's keys from the person while the web view is not first responder. Measured in #2793a:
/// WebKit sends a key the page did not use through the app again, as the same object, and Escape as a command up the
/// responder chain. So a local monitor drops the agent's own events, and the view's chain ends in an object that drops
/// commands. Always both.
///
/// When they go: WebKit queues the down and the up of a key, holds each until the page answered it, sends an unused down
/// back in that same call, and never the up (WebPageProxy::keyEventHandlingCompleted, WebViewImpl::doneWithKeyEvent). So
/// once nobody holds the up any more, its down can no longer come back.
@MainActor final class WebInputGuards {
    typealias Handler = (NSEvent) -> NSEvent?
    struct Sent { weak var down: NSEvent?; weak var up: NSEvent? }

    var add: (@escaping Handler) -> Any? = { NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp], handler: $0) }
    var remove: (Any) -> Void = { NSEvent.removeMonitor($0) }

    var sent: [Sent] = []
    /// The mouse event the view gets right now.
    var sending: NSEvent?
    private static let sink = WebCommandSink()   // the view's pointer to it is not a strong one, so it stays for good
    private weak var view: WebBlockView?
    private weak var chain: NSResponder?
    private var monitor: Any?, active = false, waiting = false

    var answered: Bool {
        sent.removeAll { $0.up == nil }
        return sent.isEmpty
    }

    func isMine(_ event: NSEvent) -> Bool { event === sending || sent.contains { $0.down === event || $0.up === event } }

    func begin(_ view: WebBlockView) {
        active = true
        arm(view)
    }

    /// Before every event. When the person holds the web view as first responder nothing is guarded.
    func arm(_ view: WebBlockView) {
        self.view = view
        if view.hasKeyboard { return restoreChain() }
        if monitor == nil { monitor = add { [weak self] e in self?.isMine(e) == true ? nil : e } }
        if view.nextResponder !== Self.sink {
            chain = view.nextResponder
            view.nextResponder = Self.sink
        }
    }

    func end() {
        active = false
        if view?.guardian.block == nil || answered { return lift() }
        if waiting { return }
        waiting = true
        Task {   // holds the guards, not the view: they go with the view too
            while view?.guardian.block != nil, monitor != nil, active || !answered { try? await Task.sleep(for: .milliseconds(50)) }
            waiting = false
            lift()
        }
    }

    func lift() {
        if let monitor { remove(monitor) }
        monitor = nil
        sent = []
        restoreChain()
    }

    func restoreChain() {
        guard let view, view.nextResponder === Self.sink else { return }
        view.nextResponder = view.superview == nil ? nil : chain ?? view.superview
    }
}

/// The end of the guarded chain: a command or key that arrives here goes nowhere.
private final class WebCommandSink: NSResponder {
    override func doCommand(by selector: Selector) {}
    override func insertText(_ insertString: Any) {}
    override func keyDown(with event: NSEvent) {}
    override func keyUp(with event: NSEvent) {}
}

/// The window a web view names while WebKit is told that it has focus. WebKit asks "is the first responder of my window
/// this view", once in a later turn. Only the view gives this answer: the real window, which routes the person's keys,
/// never does. Never shown.
final class WebStandInWindow: NSWindow {
    private weak var told: NSView?
    private weak var real: NSWindow?
    /// False during the call itself: WebKit would switch on secure input for a password field, and nothing switches it off.
    var saysKey = false

    convenience init(for view: NSView, in real: NSWindow) {
        self.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        (told, self.real) = (view, real)
    }
    override var firstResponder: NSResponder? { told }
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool { false }
    override var isKeyWindow: Bool { saysKey && real?.isKeyWindow == true }
    override var isVisible: Bool { real?.isVisible ?? false }
    override var occlusionState: NSWindow.OcclusionState { real?.occlusionState ?? [] }
}

/// What the view has no public call for: the person composes text (an input method, an accent), and another document is
/// shown. Its script runs in a world of its own, which the page cannot reach.
final class WebPageNews: NSObject, WKScriptMessageHandler {
    @MainActor static let world = WKContentWorld.world(name: "prosper-input")
    @MainActor static var script: WKUserScript {
        WKUserScript(source: """
        const tell = text => webkit.messageHandlers.news.postMessage(text);
        window.addEventListener('compositionstart', e => { if (e.isTrusted) tell('composing'); }, true);
        window.addEventListener('compositionend', e => { if (e.isTrusted) tell('composed'); }, true);
        if (window === top) {
          tell('document');
          window.addEventListener('pageshow', e => { if (e.isTrusted && e.persisted) tell('document'); }, true);
        }
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
    weak var view: WebBlockView?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let input = view?.input else { return }
        switch message.body as? String {
        case "document": input.documentChanged()
        case "composing": input.composition(true)
        default: input.composition(false)
        }
    }
}

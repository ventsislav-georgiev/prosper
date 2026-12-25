import AppKit
import WebKit

/// #2820: what keeps an agent's keys from the person. Measured in #2793a: WebKit sends a key the page did not use
/// through the app again, as the same object, and Escape as a command up the responder chain. So a local monitor drops
/// the agent's own events, and the view's chain goes through an object that drops commands. Always both, also while the
/// web view is first responder: the person's own events and commands pass.
///
/// Whose a command is: WebKit works on one key event at a time and lets go of each when the page answered it. It runs a
/// key down's commands, and asks for the next key view, before it lets go of that down; an unused down it makes the app's
/// current event and sends once, in that same call; an up never (WebPageProxy::keyEventHandlingCompleted,
/// WebViewImpl::doneWithKeyEvent). The agent has one key out at a time and what the person types meanwhile waits behind
/// it. So while somebody but the app itself holds the agent's down, a command is the agent's, and after that the down
/// cannot come back. The up says nothing about the down: with the web view as first responder both go through the input
/// method, and the up can be done first. The one mistake left is a person's key that a hanging page has not answered
/// after 3 s, when an agent may start: its command is dropped, never the other way round.
@MainActor final class WebInputGuards {
    typealias Handler = (NSEvent) -> NSEvent?
    @MainActor struct Sent {
        weak var down: NSEvent?, up: NSEvent?
        var downIsOut: Bool { down.map { $0 !== NSApp?.currentEvent } ?? false }
    }

    var add: (@escaping Handler) -> Any? = { NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp], handler: $0) }
    var remove: (Any) -> Void = { NSEvent.removeMonitor($0) }

    var sent: [Sent] = []
    /// The mouse event the view gets right now.
    var sending: NSEvent?
    /// The view's pointer to it is not a strong one; the view owns the guards, so it is there as long as the view.
    private let sink = WebCommandSink()
    private weak var view: WebBlockView?
    private weak var chain: NSResponder?
    private var monitor: Any?, active = false, waiting = false

    /// WebKit still works on a key down of the agent.
    var keyIsOut: Bool { sent.contains { $0.downIsOut } }

    var answered: Bool {
        sent.removeAll { $0.up == nil && !$0.downIsOut }
        return sent.isEmpty
    }

    func isMine(_ event: NSEvent) -> Bool { event === sending || sent.contains { $0.down === event || $0.up === event } }

    func begin(_ view: WebBlockView) {
        active = true
        arm(view)
    }

    /// Before every event. The monitor is not put on again before each key: local monitors run in no fixed order (macOS
    /// 27.2: one added earlier or later saw the key first in some runs), so another monitor of the app can see a key that
    /// comes back before it is dropped here.
    func arm(_ view: WebBlockView) {
        self.view = view
        (sink.guards, view.guards) = (self, self)
        Self.acting.add(self)
        if monitor == nil { monitor = add { [weak self] e in self?.isMine(e) == true ? nil : e } }
        if view.nextResponder !== sink {
            chain = view.nextResponder
            sink.nextResponder = chain
            view.nextResponder = sink
        }
    }

    /// AppKit gave the view a new next responder.
    func viewMoved() {
        if let view, monitor != nil { arm(view) }
    }

    /// Also for a closed block, and when the view is gone: its page can still hold a key, and an unused one comes back when
    /// the page lets go.
    func end() {
        active = false
        if answered { return lift() }
        if waiting { return }
        waiting = true
        Task {   // holds the guards, not the view
            while monitor != nil, active || !answered { try? await Task.sleep(for: .milliseconds(50)) }
            waiting = false
            lift()
        }
    }

    func lift() {
        if let monitor { remove(monitor) }
        monitor = nil
        sent = []
        guard let view, view.nextResponder === sink else { return }
        view.nextResponder = view.superview == nil ? nil : chain ?? view.superview
        sink.nextResponder = nil
    }

    /// WebKit answers Tab at the page's last field by asking the window for the next key view.
    static func tabIsOut(in window: NSWindow) -> Bool {
        acting.allObjects.contains { g in g.view?.realWindow === window && g.sent.contains { $0.downIsOut && $0.down?.keyCode == 48 } }
    }
    static let acting = NSHashTable<WebInputGuards>.weakObjects()
}

/// One step in the guarded chain: a command or key of the agent goes nowhere from here, everything else goes on.
private final class WebCommandSink: NSResponder {
    weak var guards: WebInputGuards?
    private var next: NSResponder? { guards?.keyIsOut == true ? nil : nextResponder }

    override func doCommand(by selector: Selector) { next?.doCommand(by: selector) }
    override func insertText(_ insertString: Any) { next?.insertText(insertString) }
    override func keyDown(with event: NSEvent) { if guards?.isMine(event) != true { nextResponder?.keyDown(with: event) } }
    override func keyUp(with event: NSEvent) { if guards?.isMine(event) != true { nextResponder?.keyUp(with: event) } }
}

/// The window a web view names while WebKit is told that it has focus. WebKit asks "is the first responder of my window
/// this view", once in a later turn. Only the view gives this answer: the real window, which routes the person's keys,
/// never does. Never shown.
final class WebStandInWindow: WebPickerNet {
    private weak var told: NSView?
    /// False during the call itself: WebKit would switch on secure input for a password field, and nothing switches it off.
    var saysKey = false

    convenience init(for view: NSView, in real: NSWindow, caught: @escaping @MainActor (String) -> Void = { _ in }) {
        self.init(over: real, caught: caught)
        told = view
    }
    override var firstResponder: NSResponder? { told }
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool { false }
    override var isKeyWindow: Bool { saysKey && super.isKeyWindow }
    override var attachedSheet: NSWindow? { nil }
}

/// What the view has no public call for: the person composes text (an input method, an accent), pastes or drops
/// something, and another document is shown. #2950: also whether a press ended as a selection: the mouse moved and what is
/// selected is another thing than at the press; and that a Command key or the Edit menu did something to the page. None of
/// these comes from the agent's keys and texts. Its script runs in a world of its own, which the page cannot reach.
final class WebPageNews: NSObject, WKScriptMessageHandler {
    @MainActor static let world = WKContentWorld.world(name: "prosper-input")
    @MainActor static var script: WKUserScript {
        WKUserScript(source: """
        const tell = text => webkit.messageHandlers.news.postMessage(text);
        window.addEventListener('compositionstart', e => { if (e.isTrusted) tell('composing'); }, true);
        window.addEventListener('compositionend', e => { if (e.isTrusted) tell('composed'); }, true);
        window.addEventListener('keyup', e => { if (e.isTrusted) tell('keyup'); }, true);
        for (const name of ['paste', 'drop', 'cut']) window.addEventListener(name, e => { if (e.isTrusted) tell('edited'); }, true);
        let command = false;   // during a Command key, such as Command-Delete, whose edit comes in the same turn
        window.addEventListener('beforeinput', e => { if (e.isTrusted && (command || /^(history|format)/.test(e.inputType))) tell('edited'); }, true);
        window.addEventListener('keydown', e => {
          if (!e.isTrusted) return;
          command = e.metaKey;
          if (!command) return;
          tell('command');   // before any handler of the page; always one more word follows
          setTimeout(() => { command = false; tell(e.defaultPrevented ? 'used' : 'unused'); });
        }, true);
        const chosen = () => {
          const page = getSelection();
          let field = document.activeElement;
          while (field?.shadowRoot?.activeElement) field = field.shadowRoot.activeElement;
          const start = field?.selectionStart, end = field?.selectionEnd;
          return [...(page?.type === 'Range' ? [page.anchorNode, page.anchorOffset, page.focusNode, page.focusOffset] : []),
                  ...(typeof start === 'number' && start !== end ? [field, start, end] : [])];
        };
        let press = null;
        window.addEventListener('mousedown', e => {
          if (!e.isTrusted || e.button !== 0) return;
          tell('pressed');
          press = { x: e.clientX, y: e.clientY, had: chosen() };
        }, true);
        window.addEventListener('mouseup', e => {
          if (!e.isTrusted) return;
          const from = e.button === 0 ? press : null;
          if (e.button === 0) press = null;
          const moved = from && Math.hypot(e.clientX - from.x, e.clientY - from.y) >= 3, now = moved ? chosen() : [];
          tell(now.length && (now.length !== from.had.length || now.some((part, i) => part !== from.had[i])) ? 'selected' : 'mouseup');
        }, true);
        if (window === top) {
          tell('document');
          window.addEventListener('pageshow', e => { if (e.isTrusted && e.persisted) tell('document'); }, true);
        }
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
    weak var view: WebBlockView?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let input = view?.input else { return }
        let console = view?.guardian.block?.console()
        if message.name == "console" { console?.takes(message.body, from: message.frameInfo); return }
        if message.name == "choice" { return input.changeBegan(message.body as? Int) }   // from the reader's world
        switch message.body as? String {
        case "document":
            input.documentChanged()
            console?.began(message.frameInfo.securityOrigin)
        case "composing": input.composition(true)
        case "command": console?.commandCame()
        case "unused": console?.commandEnded()
        case let name? where name == "used" || name == "edited":
            input.personDid()
            input.takesOver()
            if name == "used" { console?.commandEnded() }   // after the page was taken
        case "pressed": input.pressSeen()
        case "selected":
            input.answered("mouseup")
            input.pressSelected()
        case let name? where name == "mouseup" || name == "keyup": input.answered(name)
        default: input.composition(false)
        }
    }
}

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

/// #2975: what the person puts in or edits without an event of the view: the emoji panel, dictation, an input method, a
/// chosen correction, the Edit and Format menus. All of it reaches WebKit as one of these calls of AppKit to the view, and
/// nothing the page does comes this way. So the page is taken before it gets the edit. WebKit has these methods, but its
/// Swift interface does not show them all, so no `override` can name them: each is put on our class, over the one it inherits.
/// #2976: also paste and cut, which no page can keep from us this way. Undo and Redo: WebBlockView.undo.
/// #2983: also the text a Service answers with. What a Service only reads goes through writeSelection(to:types:).
@MainActor enum WebEdits {
    static let watch: Void = {
        typealias Action = @convention(c) (WebBlockView, Selector, AnyObject?) -> Void
        typealias Insert = @convention(c) (WebBlockView, Selector, AnyObject, NSRange) -> Void
        typealias Mark = @convention(c) (WebBlockView, Selector, AnyObject, NSRange, NSRange) -> Void
        for name in actions {
            put(name) { old in
                let old = unsafeBitCast(old, to: Action.self)
                let new: @convention(block) (WebBlockView, AnyObject?) -> Void = { view, sender in
                    if view.dropsText { return }   // #3262
                    view.input.edited()
                    old(view, name, sender)
                }
                return imp_implementationWithBlock(new)
            }
        }
        for name in clipboard {
            put(name) { old in
                let old = unsafeBitCast(old, to: Action.self)
                let new: @convention(block) (WebBlockView, AnyObject?) -> Void = { view, sender in
                    if view.dropsText { return }   // #3262
                    view.input.surelyEdited()
                    if view.input.usesClipboard(name) { old(view, name, sender) }
                }
                return imp_implementationWithBlock(new)
            }
        }
        for name in inserts {
            put(name) { old in
                let old = unsafeBitCast(old, to: Insert.self)
                let new: @convention(block) (WebBlockView, AnyObject, NSRange) -> Void = { view, text, range in
                    if view.dropsText { return }   // #3262
                    view.input.edited()
                    old(view, name, text, range)
                }
                return imp_implementationWithBlock(new)
            }
        }
        let mark = #selector(NSTextInputClient.setMarkedText(_:selectedRange:replacementRange:))
        put(mark) { old in
            let old = unsafeBitCast(old, to: Mark.self)
            let new: @convention(block) (WebBlockView, AnyObject, NSRange, NSRange) -> Void = { view, text, selected, range in
                if view.dropsText { return }   // #3262
                view.input.edited()
                old(view, mark, text, selected, range)
            }
            return imp_implementationWithBlock(new)
        }
        typealias Answer = @convention(c) (WebBlockView, Selector, NSPasteboard) -> ObjCBool
        let answer = #selector(NSServicesMenuRequestor.readSelection(from:))
        put(answer) { old in
            let old = unsafeBitCast(old, to: Answer.self)
            let new: @convention(block) (WebBlockView, NSPasteboard) -> ObjCBool = { view, board in
                if view.dropsText { return false }   // #3262
                view.input.surelyEdited()
                return old(view, answer, board)
            }
            return imp_implementationWithBlock(new)
        }
    }()

    /// Nothing where this macOS lacks the method.
    private static func put(_ name: Selector, _ make: (IMP) -> IMP) {
        guard let method = class_getInstanceMethod(WKWebView.self, name) else { return }
        class_addMethod(WebBlockView.self, name, make(method_getImplementation(method)), method_getTypeEncoding(method))
    }

    /// The second is a picture of the emoji panel.
    private static let inserts = [#selector(NSTextInputClient.insertText(_:replacementRange:)), #selector(NSTextInputClient.insert(_:replacementRange:))]

    private static let clipboard = [#selector(NSText.cut(_:)), #selector(NSText.paste(_:)), #selector(NSTextView.pasteAsPlainText(_:)),
                                    #selector(NSText.pasteFont(_:))]

    /// Those of WebKit that change the page. Not what only selects or moves.
    private static let actions: [Selector] = [
        #selector(NSText.delete(_:)), #selector(NSChangeSpelling.changeSpelling(_:)), #selector(NSResponder.insertText(_:)),
        #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteBackwardByDecomposingPreviousCharacter(_:)),
        #selector(NSResponder.deleteForward(_:)), #selector(NSResponder.deleteWordBackward(_:)), #selector(NSResponder.deleteWordForward(_:)),
        #selector(NSResponder.deleteToBeginningOfLine(_:)), #selector(NSResponder.deleteToEndOfLine(_:)),
        #selector(NSResponder.deleteToBeginningOfParagraph(_:)), #selector(NSResponder.deleteToEndOfParagraph(_:)),
        #selector(NSResponder.deleteToMark(_:)), #selector(NSResponder.swapWithMark(_:)), #selector(NSResponder.yank(_:)),
        #selector(NSResponder.transpose(_:)), #selector(NSResponder.uppercaseWord(_:)), #selector(NSResponder.lowercaseWord(_:)),
        #selector(NSResponder.capitalizeWord(_:)), #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
        #selector(NSResponder.insertParagraphSeparator(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)),
        #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertTabIgnoringFieldEditor(_:)),
        #selector(NSResponder.indent(_:)),   // `outdent:` is in no public header
        #selector(NSText.alignLeft(_:)), #selector(NSText.alignCenter(_:)), #selector(NSText.alignRight(_:)), #selector(NSTextView.alignJustified(_:)),
        #selector(NSText.underline(_:)), #selector(NSText.superscript(_:)), #selector(NSText.`subscript`(_:)), #selector(NSText.unscript(_:)),
        #selector(NSText.changeFont(_:)), #selector(NSTextView.changeAttributes(_:)), #selector(NSColorChanging.changeColor(_:)),
        #selector(NSResponder.makeTextWritingDirectionNatural(_:)), #selector(NSResponder.makeTextWritingDirectionLeftToRight(_:)),
        #selector(NSResponder.makeTextWritingDirectionRightToLeft(_:)),
    ]
}

/// What the view has no public call for: the person composes text (an input method, an accent), and another document is
/// shown. #2950: also whether a press ended as a selection: the mouse moved and what is
/// selected is another thing than at the press; and that a Command key or an Undo did something to the page. None of
/// these comes from the agent's keys and texts. Its script runs in a world of its own, which the page cannot reach.
final class WebPageNews: NSObject, WKScriptMessageHandler {
    @MainActor static let world = WKContentWorld.world(name: "prosper-input")
    @MainActor static var script: WKUserScript {
        WKUserScript(source: """
        const tell = text => webkit.messageHandlers.news.postMessage(text);
        const heard = [], hear = (name, f) => heard.push([name, f]);
        let field = null;   // of the composition
        hear('compositionstart', e => { if (e.isTrusted) { field = e.target; tell('composing'); } });
        hear('compositionend', e => { if (e.isTrusted) { field = null; tell('composed'); } });
        hear('keyup', e => { if (e.isTrusted) tell('keyup'); });
        let command = false;   // during a Command key, such as Command-Delete, whose edit comes in the same turn
        // An edit that the page's own script makes (execCommand) has that call below this listener on the stack; the person's has nothing.
        hear('beforeinput', e => { if (e.isTrusted && (command || /^(history|format)/.test(e.inputType) && !new Error().stack.includes('\\n'))) tell('edited'); });
        hear('keydown', e => {
          if (!e.isTrusted) return;
          command = e.metaKey;
          if (!command) return;
          tell('command');   // before any handler of the page; always one more word follows
          setTimeout(() => { command = false; tell(e.defaultPrevented ? 'used' : 'unused'); });
        });
        const chosen = () => {
          const page = getSelection();
          let field = document.activeElement;
          while (field?.shadowRoot?.activeElement) field = field.shadowRoot.activeElement;
          const start = field?.selectionStart, end = field?.selectionEnd;
          return [...(page?.type === 'Range' ? [page.anchorNode, page.anchorOffset, page.focusNode, page.focusOffset] : []),
                  ...(typeof start === 'number' && start !== end ? [field, start, end] : [])];
        };
        let press = null;
        hear('mousedown', e => {
          if (!e.isTrusted || e.button !== 0) return;
          tell('pressed');
          press = { x: e.clientX, y: e.clientY, had: chosen() };
        });
        hear('mouseup', e => {
          if (!e.isTrusted) return;
          const from = e.button === 0 ? press : null;
          if (e.button === 0) press = null;
          const moved = from && Math.hypot(e.clientX - from.x, e.clientY - from.y) >= 3, now = moved ? chosen() : [];
          tell(now.length && (now.length !== from.had.length || now.some((part, i) => part !== from.had[i])) ? 'selected' : 'mouseup');
        });
        if (window === top) {
          tell('document');
          setTimeout(() => tell('runs'));
          hear('pageshow', e => { if (e.isTrusted && e.persisted) { tell('document'); tell('runs'); } });
        }
        const listen = () => { for (const [name, f] of heard) window.addEventListener(name, f, true); };
        listen();
        // #2976: document.open() takes every listener away and changes what the document holds. One that is still there is not put on twice.
        new MutationObserver(() => {
          listen();
          if (field?.isConnected === false) { field = null; tell('composed'); }
        }).observe(document, { childList: true });
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
    /// The block whose controller this is in. The controller holds this object, so nothing here holds a block or a view.
    weak var block: WebBlock?

    /// #3260: once for each controller, before anything that uses the script.
    @MainActor static func hears(_ controller: WKUserContentController) -> WebPageNews {
        let news = WebPageNews()
        controller.addUserScript(script)
        for script in WebConsoleScript.scripts { controller.addUserScript(script) }   // #2968
        controller.add(news, contentWorld: world, name: "news")
        controller.add(news, contentWorld: world, name: "console")
        controller.add(news, contentWorld: WebReader.world.world, name: "choice")   // #2955
        return news
    }

    /// #3260: a message goes to the view it came from and to no other; one of a view that is gone, is not ours or is of another block
    /// goes nowhere. Once the block is gone both sides are nil, and its view still hears its own page. The console is that of
    /// the page of the block: another view has no part in it.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let block = block?.window.flatMap { message.webView === $0.view ? $0 : nil } ?? block   // #3261: its window hears its own page too
        guard let view = message.webView as? WebBlockView, view.guardian.block === block else { return }
        let input = view.input, console = view === block?.view ? block?.console() : nil
        if message.name == "console" { console?.takes(message.body, from: message.frameInfo); return }
        if message.name == "choice" { return input.changeBegan(message.body as? Int) }   // from the reader's world
        switch message.body as? String {
        case "document":
            input.documentChanged()
            console?.began(message.frameInfo.securityOrigin)
        case "runs": console?.scriptsRun()
        case "composing": input.composition(true)
        case "command": console?.commandCame()
        case "unused": console?.commandEnded()
        case let name? where name == "used" || name == "edited":
            input.surelyEdited()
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

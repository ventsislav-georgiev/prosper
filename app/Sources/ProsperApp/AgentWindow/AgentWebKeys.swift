import AppKit
import Combine
import ProsperDCH
import ProsperWebBlock

/// #2849: the keyboard between one Agent Sessions window and the pages in its browser panes. A page never takes it by
/// itself (AgentsNSWindow.makeFirstResponder): it comes from the person's click in the page, or from `give` when the
/// person moves the focus to its pane.
@MainActor final class AgentWebKeys {
    private weak var window: AgentsNSWindow?
    private var change: AnyCancellable?
    /// The page the person gives the keyboard to in this very call.
    private var asked: WebBlockView?
    /// The page the person gave the keyboard to, until something else takes it: a closed block is out of the window, and
    /// the keyboard with it, before `pages` tells of its end.
    private var held: ObjectIdentifier?
    /// That page went, and not by the person: nobody has the keyboard, and what the person goes on typing does nothing until
    /// a click, a chord of the window, something that takes the keyboard, or their return from another app. #2852: so with a
    /// terminal that an agent took off the screen.
    private(set) var isQuiet = false
    /// The focused pane is still being drawn (another layout, a closed form), so its page is in no window yet.
    private var wait: Task<Void, Never>?
    /// #2852: the person is in another app, or this is the turn in which they come back.
    private var isAway = false
    private var app: [AnyCancellable] = []
    /// The rows put their own here before they make a window.
    static var center = NotificationCenter.default

    init(_ window: AgentsNSWindow) {
        self.window = window
        app = [
            Self.center.publisher(for: NSApplication.didResignActiveNotification)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.isAway = true } },
            // On the next turn: the window can become key before or after this.
            Self.center.publisher(for: NSApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in DispatchQueue.main.async { MainActor.assumeIsolated { self?.isAway = false } } },
        ]
        // Before the panes are drawn again: AppKit gives the keyboard of a view that gets hidden to the next key view, which
        // can be another pane's terminal.
        change = AgentWebPages.shared.$pages.dropFirst().sink { [weak self] new in MainActor.assumeIsolated { self?.changed(new) } }
    }

    /// The page `responder` is, or is inside of.
    static func page(of responder: NSResponder?) -> WebBlockView? {
        var view = responder as? NSView
        while let v = view {
            if let page = v as? WebBlockView { return page }
            if let over = v as? AgentWebPickView { return over.page as? WebBlockView }   // #2880: its keys are the page's, which gets none
            view = v.superview
        }
        return nil
    }

    /// The window `view` is in. A page names another one around an agent's action (WebStandInWindow), so its superview is asked.
    static func window(of view: NSView) -> NSWindow? { (page(of: view)?.superview ?? view).window }

    /// The keyboard back to `view`, which had it before something else in its window did.
    static func back(to view: NSView) {
        guard let window = Self.window(of: view) else { return }
        if page(of: view) != nil, let own = window as? AgentsNSWindow { own.webKeys?.give() } else { window.makeFirstResponder(view) }
    }

    var pageHasKeys: Bool { window?.pageHasKeys == true }
    /// The window, while a page in it has the keyboard.
    var pagesWindow: NSWindow? { pageHasKeys ? window : nil }

    /// The person gives the keyboard to the page `responder` is in, right now.
    func personAsks(for responder: NSResponder?) -> Bool { asked != nil && Self.page(of: responder) === asked }

    /// `body` delivers the person's event: the page under a left down may take the keyboard then, no other one.
    func clicking(_ event: NSEvent, _ body: () -> Void) {
        if event.type == .scrollWheel {   // #2954: the page tells nobody that it scrolls
            body()
            return AgentWebPages.shared.scrolled(event, in: window)
        }
        guard event.type == .leftMouseDown else { return body() }
        let top = window?.contentView?.superview ?? window?.contentView
        asking(Self.page(of: top?.hitTest(event.locationInWindow)), body)
    }

    private func asking(_ page: WebBlockView?, _ body: () -> Void) {
        let was = asked
        asked = page
        defer { asked = was }
        body()
    }

    /// The person moved the focus to the focused pane: the page in front gets the keyboard, once its pane is drawn. False:
    /// it is no browser pane, or it has no page in front.
    @discardableResult func give() -> Bool {
        wait?.cancel()
        if let m = window?.model, let key = m.webOwner(m.layout.focused), AgentWebPages.shared.askDraft(key) { return true }   // #2853
        guard let page = front else { return false }
        if take(page) { return true }
        held = ObjectIdentifier(page)
        wait = Task { [weak self] in
            for _ in 0..<40 {   // 2 s
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, self.isFree, self.front === page else { return }
                if self.take(page) { return }
            }
        }
        return true
    }

    /// The page gives the keyboard back, and one that waits for it does not get it any more.
    func drop() {
        wait?.cancel()
        if held != nil, window?.model?.keysStay == true { isQuiet = true }   // an agent moved the focus
        held = nil
        if pageHasKeys { window?.makeFirstResponder(nil) }
    }

    /// A page has the keyboard, or it went and nobody has it.
    var isPages: Bool { held != nil || isQuiet }

    /// #2857: a text field or box of the window has the keyboard (a search, a name, the find bar); a text only to read does not count.
    var fieldHasKeys: Bool { typedField != nil }
    var typedField: NSTextView? { (window?.firstResponder as? NSTextView).flatMap { $0.isEditable ? $0 : nil } }

    /// #2853: the person types in the address of a browser pane.
    var typesAddress: Bool { typedField?.delegate is AgentWebAddressTextField }
    /// Whose address it is (AgentWebPages.Tab.field).
    var typedAddress: UUID? { ((typedField?.delegate as? AgentWebAddressTextField)?.delegate as? AgentWebAddressField.Coordinator)?.parent.field }
    /// #2880: the page the person takes a part of, while the view over it has the keyboard.
    var pickedPage: String? { (window?.firstResponder as? AgentWebPickView)?.id }
    /// The address gives the keyboard up; nobody has it then.
    func leaveAddress() { if typesAddress { leave() } }
    func leave() { window?.makeFirstResponder(nil) }

    /// The window's first responder may be another one now.
    func moved() {
        guard let window, let now = window.firstResponder else { return }
        if let page = Self.page(of: now) {
            held = ObjectIdentifier(page)
        } else if now === window || now === window.contentView {
            return   // nobody: `drop` and `changed` know why
        } else {
            held = nil
        }
        isQuiet = false
    }

    /// #2852: an agent took the terminal with the keyboard off the screen (AgentWindowModel.keepingKeys).
    func terminalWent() { if hasNobody { isQuiet = true } }

    /// #2852: the window is key. Only when the person comes back from another app does that end the quiet, and the focused pane
    /// takes the keyboard: a panel of Prosper that closes makes the window key too, while they go on typing.
    func windowCame() {
        guard isAway, isQuiet else { return }
        isQuiet = false
        if hasNobody, let m = window?.model, m.keyFocus == .pane { m.focusSelection() }
    }

    private var hasNobody: Bool { window.map { $0.firstResponder === $0 || $0.firstResponder === $0.contentView } ?? false }

    /// The person used a chord of the window.
    func personActs() { isQuiet = false }

    /// True: a plain key after the page went, which nobody may get. Every event of the window is asked, a click ends it.
    func takes(_ event: NSEvent) -> Bool {
        if AgentsNSWindow.FocusClick.downs.contains(event.type) { isQuiet = false }
        guard isQuiet, event.type == .keyDown, event.modifierFlags.intersection([.command, .control]).isEmpty else { return false }
        window?.model?.dropPendingResume()   // typed, as in sendEvent: a session that lists later takes no keyboard
        return true
    }

    /// Nobody took the keyboard since `give`.
    private var isFree: Bool {
        window?.model?.keyFocus == .pane && window?.model?.newSession == nil && hasNobody
    }

    /// The page in front of the focused pane.
    private var front: WebBlockView? {
        let pages = AgentWebPages.shared
        guard let m = window?.model, let key = m.webOwner(m.layout.focused), let tab = pages.front(key), tab.phase == .page else { return nil }
        return pages.engine?.view(for: tab.id) as? WebBlockView
    }

    private func take(_ page: WebBlockView) -> Bool {
        guard let window, Self.window(of: page) === window, !page.isHiddenOrHasHiddenAncestor else { return false }
        var took = false
        asking(page) { took = window.makeFirstResponder(AgentWebPickView.over(page) ?? page) }
        if took { window.sidebarFocused = false }
        return took
    }

    /// The page with the keyboard ended, crashed or went behind another tab. Only the person puts another tab in front, so
    /// that one gets the keyboard; after an end nobody does. An end that is not the person's own act leaves it quiet.
    private func changed(_ new: [AgentSessionKey: AgentWebPages.Pages]) {
        guard let held else { return }
        let shared = AgentWebPages.shared, engine = shared.engine
        for mine in new.values {
            guard let tab = mine.tabs.first(where: { engine?.view(for: $0.id).map(ObjectIdentifier.init) == held }) else { continue }
            if tab.phase == .page, tab.id == mine.front { return }
            guard tab.phase == .page else { break }
            drop()
            // On the next turn: `pages` still has the old value now.
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { _ = self?.give() } }
            return
        }
        drop()
        if !shared.personCloses { isQuiet = true }
    }
}

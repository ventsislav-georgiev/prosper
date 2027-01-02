import AppKit
import ProsperWebBlock
import SwiftUI

/// #2880: over the page in front while the person takes a part of it with the mouse or, #2891, the keys. The page gets no click, no
/// key and no move, only the wheel; it is asked what lies under the mouse and the outline is drawn here, so there is nothing in the
/// page to watch.
final class AgentWebPickView: NSView {
    let id: String
    /// Which mode it is up for (AgentWebAsk.picks).
    var mode: UUID {
        didSet { if mode != oldValue { forget(); keysLead = false } }
    }
    private weak var pages: AgentWebPages?
    /// The page under it; an open can make a new one, and there is none before it loads.
    private(set) weak var page: NSView?
    /// The areas of WebKit that are off `bared` while this is up.
    private var areas: [NSTrackingArea] = []
    private weak var bared: NSView?

    private(set) var outline: CGRect? {
        didSet {
            if outline != oldValue { needsDisplay = true }
            if outline == nil { setAccessibilityValue(nil) }
        }
    }
    /// The newest place of the mouse; nil: it is not over the page.
    private(set) var place: CGPoint?
    /// A question is on its way; `isNew`: `place` changed since.
    private var isAsking = false, isNew = false
    /// Counts what makes an answer on its way too old: a scroll, another page.
    private var turns = 0
    /// Until then a page that did not answer is left alone: WebKit keeps each question for it.
    private var restsUntil: ContinuousClock.Instant?
    private var isDown = false
    /// #2891: the outline is of the page's present part, not of what is under the mouse: from a step on, until the person moves the mouse or presses its button.
    private var keysLead = false
    /// Where the mouse was last, in the window: an event at the same place is AppKit's own.
    private var lastMouse: NSPoint?
    /// `thenPick`: a Return came after the step and takes the part the step leads to (#3177).
    private enum Key { case step(WebStep, thenPick: Bool = false), pick }
    /// The one key that waits for the answer on its way. A step and its Return are one, so they are dropped together.
    private var waiting: Key?
    /// It is said once that the page does not answer, until it does.
    private var hasFailed = false
    private(set) var timer: Timer?

    // The rows replace these.
    static var setCursor: @MainActor () -> Void = { NSCursor.crosshair.set() }
    static var isKey: @MainActor (NSWindow) -> Bool = { $0.isKeyWindow }
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }

    init(id: String, mode: UUID, pages: AgentWebPages) {
        (self.id, self.mode, self.pages) = (id, mode, pages)
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(AgentWebAsk.pickHelp)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The mode still runs; between its end and the next drawing this view is only still there.
    var isOn: Bool { pages?.asks[id]?.picks == mode }

    /// The one over `page`.
    static func over(_ page: NSView) -> AgentWebPickView? {
        page.superview?.subviews.lazy.compactMap { $0 as? AgentWebPickView }.first { $0.page === page && $0.isOn }
    }

    /// WebKit's own two mouse areas, by their owner. Not both, or more: this WebKit is another one, and nothing is touched.
    static func mouseAreas(of page: NSView) -> [NSTrackingArea] {
        let mine = page.trackingAreas.filter { ($0.owner as? NSObject).map { NSStringFromClass(type(of: $0)) } == "WKMouseTrackingObserver" }
        return mine.count == 2 && mine.contains { $0.options.contains(.mouseMoved) } ? mine : []
    }

    // MARK: coming and going

    /// The page below, with every update of the pane.
    func covers(_ page: NSView?) {
        if self.page !== page {
            self.page = page
            forget()
            if window != nil { claim(onlyFree: true) }   // the page before took the keyboard along
        }
        bare()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { return left() }
        bare()
        claim()
        if timer != nil { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Out of the window: the mode ended, or its page or pane went, which ends it. On the next turn: this can be the middle of an update.
    private func left() {
        timer?.invalidate()
        timer = nil
        dress()
        forget()
        DispatchQueue.main.async { [weak pages = self.pages, id = self.id, mode = self.mode] in MainActor.assumeIsolated { pages?.dropPick(id, mode) } }
    }

    /// WebKit's hit test keeps the moves from a covered page, but that is measured on macOS 27 only. Without the areas none can come.
    private func bare() {
        guard let window, bared !== page || bared == nil else { return }
        dress()
        guard let page else { return }
        let mine = Self.mouseAreas(of: page)
        guard !mine.isEmpty else { return }
        for area in mine { page.removeTrackingArea(area) }
        (areas, bared) = (mine, page)
        // Or :hover stays on what was under the mouse.
        let leave = #selector(NSResponder.mouseExited(with:)), outside = NSPoint(x: -10, y: -10)
        guard let owner = mine.first(where: { $0.options.contains(.mouseMoved) })?.owner as? NSObject, owner.responds(to: leave),
              let event = NSEvent.enterExitEvent(with: .mouseExited, location: outside, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) else { return }
        owner.perform(leave, with: event)
    }

    private func dress() {
        if let bared { for area in areas where !bared.trackingAreas.contains(where: { $0 === area }) { bared.addTrackingArea(area) } }
        (areas, bared) = ([], nil)
    }

    /// The keyboard, when the person is still at this page; on the next turn, as the bar's field. `onlyFree`: not from another view.
    private func claim(onlyFree: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, self.isOn, self.pages?.pickTakesKeys(self.id) == true, window.firstResponder !== self,
                      !onlyFree || window.firstResponder === window || window.firstResponder === window.contentView else { return }
                window.makeFirstResponder(self)
                (window as? AgentsNSWindow)?.sidebarFocused = false
            }
        }
    }

    // MARK: what is under the mouse

    private func forget() {
        turns += 1
        (outline, restsUntil, isDown, waiting, hasFailed) = (nil, nil, false, nil, false)
    }

    private func moved(_ event: NSEvent) {
        Self.setCursor()   // the page can have asked for its own
        let at = event.locationInWindow
        // Unknown until now: AppKit also tells that the mouse is there when it rests.
        let isReal = lastMouse.map { $0 != at } ?? (event.type != .mouseEntered)
        (place, lastMouse) = (convert(at, from: nil), at)
        if keysLead {
            guard isReal else { return }
            mouseLeads()
        }
        (isNew, restsUntil) = (true, nil)
        look()
    }

    /// What the keys asked for is dropped, with the answer on its way.
    private func mouseLeads() {
        guard keysLead else { return }
        (keysLead, waiting, turns) = (false, nil, turns + 1)
        setAccessibilityValue(nil)
    }

    /// Without the keyboard the window hears of no move, so nobody is pointing. The timer goes on when it is key again.
    private var isFollowing: Bool { window.map(Self.isKey) ?? false }

    /// One question at a time: the key that waits, else for the present part while the keys lead, else for the newest place. The
    /// timer asks again for a page that moves by itself.
    func look() {
        guard isFollowing else { return (waiting, outline) = (nil, nil) }
        guard isOn, !isAsking, let pages, let engine = pages.engine, pages.asks[id]?.isReading == false else { return }
        let key = waiting, didLead: Bool? = key == nil ? nil : keysLead
        var step: WebStep?, at: CGPoint?
        waiting = nil
        switch key {
        case .pick?:
            if outline != nil, keysLead || place != nil { pages.takePick(id, at: keysLead ? nil : place) }
            return
        case .step(let to, let thenPick)?:
            if thenPick { waiting = .pick }   // now for the answer of this step
            // Where the mouse points, also when that is not answered yet.
            (step, at) = (to, !keysLead && (outline != nil || isNew) ? place : nil)
            keysLead = true
        case nil:
            guard keysLead || place != nil, restsUntil.map({ now() >= $0 }) ?? true else { return }
            if keysLead { step = .here } else { at = place }
        }
        (isAsking, isNew, restsUntil) = (true, false, nil)
        let asked = turns
        Task { [weak self, id, step, at] in
            let answer: WebPointAnswer
            if let step { answer = await engine.step(step, from: at, of: id) } else if let at { answer = await engine.point(at: at, of: id) } else { return }
            self?.sees(answer, didLead, asked)
        }
    }

    /// `didLead`: whether the keys led before; nil: no key asked.
    private func sees(_ answer: WebPointAnswer, _ didLead: Bool?, _ asked: Int) {
        isAsking = false
        let isNow = asked == turns
        // The step went nowhere: the outline stays, and stays whose it was.
        if isNow, let didLead {
            switch answer {
            case .none, .failed: keysLead = didLead
            default: break
            }
        }
        guard isOn, isFollowing else { return (waiting, outline) = (nil, nil) }
        if isNow {
            switch answer {
            case .element(let rect, _, _), .otherSite(let rect), .turned(let rect): outline = Self.cut(rect, to: bounds)
            case .none: if didLead == nil { outline = nil }
            case .failed:
                // A Return that waited must not take the part before.
                if didLead == nil { outline = nil } else { waiting = nil }
                if !isNew { restsUntil = now() + .seconds(1) }
            }
            if didLead != nil { say(answer) }
            if case .failed = answer { hasFailed = hasFailed || didLead != nil } else { hasFailed = false }
        } else { isNew = true }   // of before a scroll, or of the keys when the mouse leads again
        if isNew || waiting != nil { look() }
    }

    /// For VoiceOver, where a key went. The words of the page are clean already (WebBlockCommands).
    private func say(_ answer: WebPointAnswer) {
        let words: String
        switch answer {
        case .element(_, let role, let label): words = [role, label].filter { !$0.isEmpty }.joined(separator: ", ")
        case .otherSite: words = AgentWebAsk.otherSite
        case .turned: words = AgentWebAsk.turned
        case .none: words = AgentWebAsk.noMore
        case .failed(let why):
            if hasFailed { return }
            words = AgentWebPages.sentence(why)
        }
        setAccessibilityValue(words)
        RecorderView.announce(words)
    }

    /// nil: none of it is in the view.
    static func cut(_ rect: CGRect, to view: CGRect) -> CGRect? {
        guard [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) else { return nil }
        let part = rect.intersection(view)
        return part.isEmpty ? nil : part
    }

    override var isFlipped: Bool { true }   // as the page

    override func draw(_ dirty: NSRect) {
        if let outline { Self.drawLines(outline) }
    }

    /// Two lines on the inside of `outline`; also what an agent points at has them (#2954).
    static func drawLines(_ outline: CGRect, inner: NSColor = .white) {
        let line = NSBezierPath(rect: outline.insetBy(dx: min(1.5, outline.width / 2), dy: min(1.5, outline.height / 2)))
        line.lineWidth = 3
        NSColor(Neon.blue).setStroke()
        line.stroke()
        guard outline.width > 8, outline.height > 8 else { return }
        let light = NSBezierPath(rect: outline.insetBy(dx: 3.5, dy: 3.5))   // for a part that is blue itself
        inner.setStroke()
        light.stroke()
    }

    // MARK: the mouse; an agent's own events go straight to the page, and what WebKit sends back of them is not the person's

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func cursorUpdate(with event: NSEvent) { Self.setCursor() }
    override func mouseEntered(with event: NSEvent) { if !WebInput.isAgents(event) { moved(event) } }
    override func mouseMoved(with event: NSEvent) { if !WebInput.isAgents(event) { moved(event) } }
    override func mouseDragged(with event: NSEvent) { if !WebInput.isAgents(event) { moved(event) } }
    override func mouseExited(with event: NSEvent) {
        if WebInput.isAgents(event) { return }
        (place, lastMouse) = (nil, event.locationInWindow)
        if !keysLead { turns += 1; outline = nil }
    }

    override func mouseDown(with event: NSEvent) {
        guard !WebInput.isAgents(event), isOn else { return }
        isDown = true
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        // The click takes what is under the mouse, so the outline goes there first, also when the mouse did not move.
        (place, lastMouse, waiting) = (convert(event.locationInWindow, from: nil), event.locationInWindow, nil)
        mouseLeads()
        (isNew, restsUntil) = (true, nil)
        look()
    }

    /// On the way up, so that the page does not get that either.
    override func mouseUp(with event: NSEvent) {
        guard !WebInput.isAgents(event), isDown else { return }
        isDown = false
        let at = convert(event.locationInWindow, from: nil)
        if isOn, bounds.contains(at) { pages?.takePick(id, at: at) }
    }

    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseDragged(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}

    override func scrollWheel(with event: NSEvent) {
        if WebInput.isAgents(event) { return }
        page?.scrollWheel(with: event)
        // Fingers that only lie on the trackpad, and a scroll that rolls out, are not the person's: then the keys go on leading.
        if keysLead, !event.momentumPhase.isEmpty || (event.scrollingDeltaX == 0 && event.scrollingDeltaY == 0) { return }
        mouseLeads()
        if place == nil, event.window != nil { (place, lastMouse) = (convert(event.locationInWindow, from: nil), event.locationInWindow) }
        (turns, outline) = (turns + 1, nil)
        Self.setCursor()
        look()
    }

    // MARK: the keys; a chord of the window or of a menu never comes here

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift]), isBack = mods == .shift && event.keyCode == 48
        guard mods.isEmpty || isBack, !WebInput.isAgents(event) else { return }
        switch event.keyCode {
        case 53: pages?.endPick(id)
        case 125, 48: press(.step(isBack ? .previous : .next), event)   // Down, Tab
        case 126: press(.step(.previous), event)
        case 123: press(.step(.out), event)
        case 36, 76: if !event.isARepeat { press(.pick, event) }
        default: break
        }
    }

    /// The newest key wins, but a Return keeps the step before it, and no repeat of a held key takes the place of a Return.
    private func press(_ key: Key, _ event: NSEvent) {
        guard isOn, pages?.asks[id]?.isReading == false else { return }
        switch (waiting, key) {
        case (.pick?, _) where event.isARepeat, (.step(_, thenPick: true)?, _) where event.isARepeat: return
        case (.step(let to, _)?, .pick): waiting = .step(to, thenPick: true)
        default: waiting = key
        }
        look()
    }

    override func keyUp(with event: NSEvent) {}
    override func flagsChanged(with event: NSEvent) {}
}

/// #2880: the mode. A state of the page's ask, so it is of one page; every end gives `turn` a new value and so drops a late answer.
extension AgentWebPages {
    /// The page is in front of its pane. While it loads its place is kept.
    private func isFront(_ id: String) -> Bool {
        guard let key = key(of: id), let tab = front(key), tab.id == id else { return false }
        return (tab.phase == .page || tab.phase == .loading) && tab.window == nil   // #3265: its window lies over it
    }

    /// The bar's button: starts the mode, or ends it as Escape.
    func pick(_ id: String) {
        guard let ask = asks[id], ask.isOpen, ask.phase == .open else { return }
        if ask.isPicking { return endPick(id) }
        if !ask.isReading { startPick(id, toPage: ControlSessions.model()?.webKeys?.pageHasKeys == true) }
    }

    /// `toPage`: the page had the keyboard, and gets it back from Escape; else the bar's field does.
    func startPick(_ id: String, toPage: Bool = false) {
        guard isFront(id) else { return noteAsk(AgentWebAsk.selectOrPick, id) }
        asks[id]?.picksToPage = toPage
        asks[id]?.picks = UUID()
        noteAsk(AgentWebAsk.pickHow, id)
    }

    /// The person is still at this page, as for the field (takesAskKeys).
    func pickTakesKeys(_ id: String) -> Bool {
        guard let m = ControlSessions.model(), m.newSession == nil, !m.typingName, let key = m.webOwner(m.layout.focused) else { return false }
        return front(key)?.id == id
    }

    /// Escape, the key and the button: nothing is taken, the bar stays.
    func endPick(_ id: String) {
        guard let ask = asks[id], let mode = ask.picks else { return }
        dropPick(id, mode)
        leavePick(id, toPage: ask.picksToPage)
    }

    /// The mode is over by itself. `mode` is another one by now: nothing.
    func dropPick(_ id: String, _ mode: UUID) {
        guard var ask = asks[id], ask.picks == mode else { return }
        (ask.picks, ask.isReading, ask.turn) = (nil, false, UUID())
        ask.note = ask.pick == nil ? AgentWebAsk.selectOrPick : nil
        asks[id] = ask
    }

    /// With every change of the tabs and of what is in front.
    func dropPicks() {
        for (id, ask) in asks { if let mode = ask.picks, !isFront(id) { dropPick(id, mode) } }
    }

    /// `point` nil: the part the keys went to.
    func takePick(_ id: String, at point: CGPoint?) {
        guard let engine, var ask = asks[id], ask.isPicking, !ask.isReading else { return }
        let turn = UUID()
        (ask.turn, ask.isReading) = (turn, true)
        asks[id] = ask
        Task { [weak self] in
            let answer = if let point { await engine.pick(at: point, of: id) } else { await engine.pickPresent(of: id) }
            self?.tookPick(answer, id, turn)
        }
    }

    /// An earlier pick stays when nothing was taken.
    private func tookPick(_ answer: WebPickAnswer, _ id: String, _ turn: UUID) {
        guard asks[id]?.turn == turn, let mode = asks[id]?.picks else { return }
        dropPick(id, mode)
        switch answer {
        case .picked(let pick):
            asks[id]?.pick = pick
            asks[id]?.note = nil
        case .otherSite: noteAsk(AgentWebAsk.otherSite, id)
        case .turned: noteAsk(AgentWebAsk.turned, id)
        case .none: noteAsk(AgentWebAsk.selectOrPick, id)
        case .failed(let why): noteAsk(Self.sentence(why), id)
        }
        leavePick(id, toPage: false)
    }

    /// The keyboard, when the view over the page has it: before it goes, or AppKit hands it to the next key view.
    private func leavePick(_ id: String, toPage: Bool) {
        guard let keys = ControlSessions.model()?.webKeys, keys.pickedPage == id else { return }
        keys.leaveAsk()
        if toPage {
            keys.give()
        } else {
            askWants = id
            asks[id]?.asks += 1
        }
    }
}

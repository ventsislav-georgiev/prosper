import AppKit
import Foundation

/// What a state-changing command did: the line the notice and the log show, the reply's result, and how to put it back.
struct ControlChange {
    var summary: String
    var result: ControlJSON = .bool(true)
    /// The notice reads "Agent <verb>: <summary>"; "changed" unless a change says otherwise (actions.run says "ran").
    var verb = "changed"
    /// nil = no known inverse: the notice has no Undo button and the log marks the entry not undoable.
    var undo: (@MainActor () -> Void)? = nil
    /// #2047: a message's session and the whole message (sessions.say, sessions.new's prompt, sessions.resume's message):
    /// the notice titles "<sender> → <target> (<verb>)" and shows the message below. nil: the one-line notice.
    var target: String? = nil
    var body: String? = nil
    /// The session a click on the notice opens, when `target` is not a name ControlSessions.open
    /// resolves ("<name> on <host>" for another Mac's, a resumed record's title). nil: `target`.
    var session: String? = nil
}

extension ControlCommand {
    /// #1808: the one helper every state-changing command goes through. It runs the change, records its inverse,
    /// shows the "Agent changed" notice with Undo and appends one line to the bounded log. The Settings switch is
    /// checked before `run` in ControlRegistry.reply (it covers every `mutates` command).
    static func change(name: String, summary: String, args: [String: ControlArg] = [:],
                       apply: @escaping @MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) throws -> ControlChange) -> ControlCommand {
        ControlCommand(name: name, summary: summary, args: args, mutates: true) { reg, a in
            let c = try apply(reg, a)
            reg.changes.record(command: name, change: c, sender: reg.sender)
            return c.result
        }
    }
}

/// #1808: the agent-change log (last `capacity` changes, in memory) and their pending undos.
/// shortcut: the log does not survive a relaunch, persist it if `ctl log` ever needs history across launches.
@MainActor
final class ControlChanges {
    nonisolated static let shared = ControlChanges()
    nonisolated init() {}

    static let capacity = 100
    static let summaryMax = 200
    /// #2047: a message in the notice: at most `bodyLines` lines (then "…") and `bodyMax` characters, each line cleaned.
    static let bodyMax = 1000
    static let bodyLines = 8
    static let offError = "agent control is off in Settings"

    struct Entry: Equatable {
        let id: Int
        let date: Date
        let command: String
        let summary: String
        /// #2047: the calling session's shown title (ControlSessions.sender); nil when not known.
        var sender: String? = nil
        var undone = false
        var undoable = true
    }

    private(set) var entries: [Entry] = []
    private var undos: [Int: @MainActor () -> Void] = [:]
    private var nextID = 0

    /// Seam: shows the notice (text, undo, the session a click on it opens). The real panel, never under XCTest; rows
    /// swap in a recorder.
    var present: @MainActor (_ text: String, _ undo: (@MainActor () -> Void)?, _ session: String?) -> Void = { text, undo, session in
        guard NSClassFromString("XCTestCase") == nil else { return }
        ControlNotices.shared.show(text, undo: undo, session: session)
    }

    /// "Agent <verb>: <summary>"; #2047: the sender's title in place of "Agent" when known.
    static func noticeText(_ summary: String, verb: String = "changed", sender: String? = nil) -> String {
        "\(sender ?? "Agent") \(verb): \(summary)"
    }

    /// #2047: "<sender> → <target> (<verb>)", then the message: every line cleaned of unseen scalars, at most `bodyLines`
    /// lines (a longer one ends with a "…" line) and `bodyMax` characters. `sender` and `target` come cleaned.
    static func messageText(_ body: String, target: String, verb: String, sender: String?) -> String {
        let lines = body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var shown = lines.prefix(bodyLines).map { OutsideText.shown(String($0), max: bodyMax) }.joined(separator: "\n")
        if lines.count > bodyLines { shown += "\n…" }
        if shown.count > bodyMax { shown = String(shown.prefix(bodyMax - 1)) + "…" }
        return "\(sender ?? "Agent") → \(target) (\(verb))\n\(shown)"
    }

    /// #2047: a change as made, with its message for the notice and the calling session's title.
    @discardableResult
    func record(command: String, change c: ControlChange, sender: String?) -> Entry {
        record(command: command, summary: c.summary, verb: c.verb, undo: c.undo, sender: sender, target: c.target, body: c.body,
               session: c.session)
    }

    @discardableResult
    func record(command: String, summary: String, verb: String = "changed", undo: (@MainActor () -> Void)? = nil,
                sender: String? = nil, target: String? = nil, body: String? = nil, session: String? = nil) -> Entry {
        nextID += 1
        // QA n123: a summary can carry agent text; clean it once here so the notice and `ctl log` never show bidi or control
        // characters or a line that pushes the real action out of view.
        let summary = OutsideText.shown(summary, max: Self.summaryMax)
        let rawSender = sender, sender = sender.map { OutsideText.shown($0, max: 64) }
        let e = Entry(id: nextID, date: Date(), command: command, summary: summary, sender: sender, undoable: undo != nil)
        entries.append(e)
        undos[e.id] = undo
        if entries.count > Self.capacity {
            for old in entries.prefix(entries.count - Self.capacity) { undos[old.id] = nil }
            entries.removeFirst(entries.count - Self.capacity)
        }
        let id = e.id
        var click: (@MainActor () -> Void)?
        if undo != nil { click = { [weak self] in _ = self?.undo(id) } }
        // A click on the notice opens the session it is about: the change's own `session`, else the
        // target, else the calling session.
        let session = session ?? target ?? rawSender
        if let body, let target, !body.isEmpty {
            present(Self.messageText(body, target: OutsideText.shown(target, max: 64), verb: verb, sender: sender), click, session)
        } else {
            present(Self.noticeText(summary, verb: verb, sender: sender), click, session)
        }
        return e
    }

    /// Run the inverse of change `id` once. False when it already ran or fell out of the log.
    @discardableResult
    func undo(_ id: Int) -> Bool {
        guard let u = undos.removeValue(forKey: id) else { return false }
        u()
        if let i = entries.lastIndex(where: { $0.id == id }) { entries[i].undone = true }
        return true
    }

    /// `ctl log`: {"changes": [{id, time, command, summary, sender?, undone, undoable}, ...]}, oldest first.
    var logJSON: ControlJSON {
        let f = ISO8601DateFormatter()
        return .object(["changes": .array(entries.map {
            var o: [String: ControlJSON] = ["id": .number(Double($0.id)), "time": .string(f.string(from: $0.date)),
                                            "command": .string($0.command), "summary": .string($0.summary),
                                            "undone": .bool($0.undone), "undoable": .bool($0.undoable)]
            if let s = $0.sender { o["sender"] = .string(s) }
            return .object(o)
        })])
    }
}

/// #1808: the small "Agent changed: ..." notice with an Undo button. A borderless non-activating panel that can never
/// become key or main, so it never takes focus; it hides itself after `seconds(for:)` (#2047: the pointer over it holds
/// it). One notice of the ControlNotices stack, with its own text, Undo, X, timer and hover hold; a click
/// on its body opens its session.
@MainActor
final class ControlNotice: NSObject {
    static let visibleSeconds: TimeInterval = 6
    /// #2047: a longer notice stays up longer, `charsPerSecond` of reading time, never past `maxSeconds`.
    static let maxSeconds: TimeInterval = 12
    static let charsPerSecond = 20.0
    /// The text's left edge, right of the X (x 7 to 19), so the X never sits on or against the title.
    static let textX: CGFloat = 26

    static func seconds(for text: String) -> TimeInterval {
        min(maxSeconds, max(visibleSeconds, Double(text.count) / charsPerSecond))
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// The notice's background; a click on it (not on Undo or X, which take their own clicks) is the body click.
    private final class Body: NSVisualEffectView {
        var clicked: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        /// The labels would take the click and their forwarding is AppKit's; the Body takes every hit but the buttons'.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let v = super.hitTest(point)
            return v is NSButton ? v : (v == nil ? nil : self)
        }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { clicked?() }
        }
    }

    private var panel: NSPanel?
    private var label: NSTextField?
    private var body: NSTextField?
    private var undoButton: NSButton?
    private var hide: DispatchWorkItem?
    private var closeButton: NSButton?
    private var pendingUndo: (@MainActor () -> Void)?
    private var shownFor = ControlNotice.visibleSeconds
    private var closable = true
    /// In one of the stack's slots (restack's word); false under "+N more".
    private var inView = false
    private(set) var text = ""
    private(set) var size = NSSize.zero
    /// The session a body click opens; nil: the click only dismisses.
    private(set) var session: String?
    /// The stack's hooks: this notice is done (timer, X, Undo or a click), and a body click with its session.
    var done: ((ControlNotice) -> Void)?
    var open: ((String) -> Void)?
    /// The pointer on screen (the stack's seam), asked when the notice's time is up.
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }

    /// Builds the panel and lays the notice out; the stack places and orders it. `closable` false: no X (the "+N more" row).
    func set(_ text: String, undo: (@MainActor () -> Void)?, session: String?, closable: Bool = true) {
        self.text = text
        self.session = session
        pendingUndo = undo
        self.closable = closable
        shownFor = Self.seconds(for: text)
        build()
    }

    /// The panel (made when the notice has none) and its layout. `set` calls it, and the stack again for
    /// a notice that comes back into view: under "+N more" a notice holds no panel (`pause`).
    func build() {
        if panel == nil { panel = makePanel() }
        undoButton?.isHidden = pendingUndo == nil
        closeButton?.isHidden = !closable
        size = layout(text)
        panel?.setContentSize(size)
    }

    var panelFrame: NSRect { panel?.frame ?? .zero }
    func place(_ frame: NSRect) { panel?.setFrame(frame, display: false) }
    var nsPanel: NSPanel? { panel }

    /// The notice's time is running (the rows read it).
    var timing: Bool { hide != nil }

    /// A notice's time runs while it is in view (one past the stack's cap waits under "+N more"). A
    /// notice that lands under a still pointer runs its time too: AppKit sends it no mouseEntered, so no mouseExited
    /// would ever start it again; `timeUp` holds it while the pointer is there.
    func startTimerIfIdle() {
        inView = true
        if hide == nil { scheduleHide() }
    }

    /// The time is up. The pointer over the notice holds it for another time, whether or not AppKit
    /// ever said it entered; else the notice goes, whether or not AppKit ever said it left.
    func timeUp() {
        if panelFrame.contains(pointer()) { scheduleHide() } else { dismiss() }
    }

    /// The rows' clock: the running time is up now.
    func fireTimer() { hide?.perform() }

    /// Under "+N more": no time runs, no hover holds and no panel is kept. Back in view the
    /// notice gets a new panel (`build`) and its whole time.
    func pause() {
        inView = false
        stopTimer()
        (panel, label, body, undoButton, closeButton) = (nil, nil, nil, nil, nil)
    }

    private func stopTimer() {
        hide?.cancel()
        hide = nil
    }

    /// #2057: the title is its own one-line field above the message's field, which clips to its own bounds, so a combining
    /// mark rising above the message's first line never draws over the title. Sets both fields' text and frames;
    /// returns the panel's size. A one-line notice is the title field alone.
    @discardableResult
    func layout(_ text: String) -> NSSize {
        // #2047: a message notice (a title line, then the message) is wider and as tall as its wrapped text.
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let multi = parts.count > 1
        label?.stringValue = multi ? String(parts[0]) : text
        // #2064: "<sender> -> <target> (<verb>)" keeps its end visible; the one-line notice cuts at the tail.
        label?.lineBreakMode = multi ? .byTruncatingMiddle : .byTruncatingTail
        body?.stringValue = multi ? String(parts[1]) : ""
        body?.isHidden = !multi
        let w: CGFloat = multi ? 420 : 360, textW = w - Self.textX - 88
        let lineH = ceil(label?.font.map { NSLayoutManager().defaultLineHeight(for: $0) } ?? 16)
        // Wrapped, at most `bodyLines` and the "…" line high; past that the last shown line ends in "…".
        let lines = ControlChanges.bodyLines + 1
        body?.maximumNumberOfLines = lines
        let fit = body?.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textW, height: 2000)).height ?? 20
        let bodyH = multi ? ceil(min(fit, lineH * CGFloat(lines))) : 0
        let titleH = multi ? lineH : 20
        let h = max(48, titleH + bodyH + 28)
        label?.frame = NSRect(x: Self.textX, y: 14 + bodyH, width: textW, height: titleH)
        body?.frame = NSRect(x: Self.textX, y: 14, width: textW, height: bodyH)
        return NSSize(width: w, height: h)
    }

    /// The title field's frame in the panel's content (the row pins the title rect by it).
    var titleFrame: NSRect { label?.frame ?? .zero }
    /// The message field's frame in the panel's content (the row hits its centre).
    var messageFrame: NSRect { body?.frame ?? .zero }
    /// The notice's background view (the row compares what a hit returns with it); its type stays private.
    var bodyView: NSView? { panel?.contentView?.subviews.first }
    /// Undo's frame in the panel's content (the row clicks its centre).
    var undoFrame: NSRect { undoButton?.frame ?? .zero }
    var titleBreakMode: NSLineBreakMode? { label?.lineBreakMode }
    /// The X's frame in the panel's content (the row checks it is top-left and clear of the title).
    var closeFrame: NSRect { closeButton?.frame ?? .zero }

    private func scheduleHide() {
        hide?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.timeUp() }
        hide = item
        DispatchQueue.main.asyncAfter(deadline: .now() + shownFor, execute: item)
    }

    /// #2047: the pointer over the notice holds it; leaving starts its time again. The panel's tracking area calls these.
    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) {
        stopTimer()
    }

    @objc(mouseExited:) func mouseExited(with event: NSEvent) {
        if inView && done != nil { scheduleHide() }
    }

    @objc func undoClicked() {
        let u = pendingUndo
        dismiss()
        u?()
    }

    /// X dismisses this notice only and never runs its Undo.
    @objc func closeClicked() { dismiss() }

    /// The body click opens the notice's session (when it has one), then dismisses the notice.
    func bodyClicked() {
        guard done != nil else { return }
        if let session { open?(session) }
        dismiss()
    }

    func dismiss() {
        stopTimer()
        pendingUndo = nil
        panel?.orderOut(nil)
        // `done` drops this notice from the stack, and a click got here from inside the panel's own
        // sendEvent: the notice and its panel live until the next runloop turn.
        DispatchQueue.main.async { [self] in withExtendedLifetime(self) {} }
        let d = done
        done = nil
        d?(self)
    }

    /// Built, never shown, by the row that checks the panel cannot take focus.
    func makePanel() -> NSPanel {
        let p = Panel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 48),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isExcludedFromWindowsMenu = true
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        let bg = Body(frame: p.contentView!.bounds)
        bg.clicked = { [weak self] in self?.bodyClicked() }
        bg.autoresizingMask = [.width, .height]
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 10
        bg.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                          owner: self, userInfo: nil))
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        text.maximumNumberOfLines = 1
        text.textColor = .white
        text.frame = NSRect(x: 14, y: 14, width: 260, height: 20)
        let msg = NSTextField(labelWithString: "")
        msg.clipsToBounds = true   // #2057: a combining mark rising above the line box never draws over the title
        msg.lineBreakMode = .byWordWrapping
        msg.cell?.truncatesLastVisibleLine = true   // #2047: a wrapped message past its lines ends in "…"
        msg.textColor = .white
        msg.isHidden = true
        let button = NSButton(title: "Undo", target: self, action: #selector(undoClicked))
        button.bezelStyle = .rounded
        button.frame = NSRect(x: 280, y: 10, width: 68, height: 28)
        button.autoresizingMask = [.minXMargin]
        // A small X in the top-left corner (as a macOS banner's), 7pt in so the 10pt corner radius does not
        // clip it, left of the text (`textX`) and clear of Undo.
        let close = NSButton(title: "", target: self, action: #selector(closeClicked))
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        close.isBordered = false
        close.contentTintColor = .white
        close.frame = NSRect(x: 7, y: 48 - 19, width: 12, height: 12)
        close.autoresizingMask = [.minYMargin]
        bg.addSubview(text)
        bg.addSubview(msg)
        bg.addSubview(button)
        bg.addSubview(close)
        p.contentView?.addSubview(bg)
        label = text
        body = msg
        undoButton = button
        closeButton = close
        return p
    }
}

/// The notices on screen, newest on top under the top-right corner, `gap` apart. At most `cap` slots; past
/// that the lowest slot is a one-line "+N more" row. A dismissed notice leaves no gap.
@MainActor
final class ControlNotices {
    static let shared = ControlNotices()
    static let cap = 3
    static let gap: CGFloat = 8

    /// Oldest first.
    private(set) var notices: [ControlNotice] = []
    private let more = ControlNotice()
    /// Seam: the person's click opens the session as a click on its sidebar row does (ControlSessions.open: the window
    /// shown and key, Prosper active); a name it cannot resolve is a no-op. Rows swap in a recorder.
    var open: @MainActor (String) -> Void = { ControlSessions.open(name: $0) }
    /// Seam: orders a panel in or out. Rows swap in a no-op so no panel is ever shown.
    var order: @MainActor (NSPanel, Bool) -> Void = { p, on in on ? p.orderFrontRegardless() : p.orderOut(nil) }
    /// Seam: the pointer on screen, for the hover hold (`ControlNotice.timeUp`). Rows swap in their own point.
    var pointer: @MainActor () -> NSPoint = { NSEvent.mouseLocation }

    func show(_ text: String, undo: (@MainActor () -> Void)?, session: String?) {
        let n = ControlNotice()
        n.set(text, undo: undo, session: session)
        n.done = { [weak self] in self?.remove($0) }
        n.open = { [weak self] in self?.open($0) }
        n.pointer = { [weak self] in self?.pointer() ?? NSEvent.mouseLocation }
        notices.append(n)
        // Never more notices than the log keeps undos for; the oldest (under "+N more") go first.
        if notices.count > ControlChanges.capacity { notices.removeFirst(notices.count - ControlChanges.capacity) }
        restack()
    }

    /// The slots top to bottom: the newest notices, then the "+N more" row when some do not fit (its text is restack's).
    var visible: [ControlNotice] {
        let newest = Array(notices.reversed())
        return newest.count > Self.cap ? Array(newest.prefix(Self.cap - 1)) + [more] : newest
    }

    private func remove(_ n: ControlNotice) {
        notices.removeAll { $0 === n }
        if let p = n.nsPanel { order(p, false) }
        restack()
    }

    private func restack() {
        if notices.count > Self.cap { more.set("+\(notices.count - Self.cap + 1) more", undo: nil, session: nil, closable: false) }
        let shown = visible
        let f = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var top = f.maxY - 16
        for n in shown {
            if n.nsPanel == nil { n.build() }
            n.place(NSRect(x: f.maxX - n.size.width - 16, y: top - n.size.height, width: n.size.width, height: n.size.height))
            top -= n.size.height + Self.gap
            if let p = n.nsPanel { order(p, true) }
            if n !== more { n.startTimerIfIdle() }
        }
        for n in notices + [more] where !shown.contains(where: { $0 === n }) {
            if let p = n.nsPanel { order(p, false) }
            n.pause()
        }
    }
}

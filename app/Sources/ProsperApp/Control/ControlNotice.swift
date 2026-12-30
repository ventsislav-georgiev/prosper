import AppKit
import ProsperControl
import ProsperEngineKernel
import Foundation

// #2728: ControlChange and ControlCommand.change are ProsperControl's (ControlChange.swift); this file keeps Prosper's
// change log: the notice, its Undo button and `ctl log`.

/// #2523: what a notice shows: a kind symbol, a title naming the object and its outcome, a quiet second line (who, and
/// the rollback or no-Undo note), and for a message (#2047) the message below. Built by `ControlChanges.content`.
struct ControlNoticeContent: Equatable {
    var symbol: String?
    var title: String
    var detail = ""
    var body: String? = nil
    /// #3353: the card of a change, which the switch turns off; false: a failure, a message (notify) or a line that nothing else tells.
    var isChange = false

    /// The notice as one string, its lines in order (the rows and the reading time read it).
    var text: String { ([title, detail] + [body ?? ""]).filter { !$0.isEmpty }.joined(separator: "\n") }
}

/// #3280: the session a click on a notice opens, and the Mac it is on: a name alone can be a local session's and another
/// Mac's ("mini:api") at once.
struct ControlNoticeSession: Equatable {
    enum Mac: Equatable {
        case this
        case other(String)
        /// The change did not say (ControlChange.host nil).
        case unsaid
    }
    var name: String
    var mac: Mac = .unsaid
}

/// #1808: the agent-change log (the last `capacity` pages and `capacity` other changes, in memory) and their pending undos.
/// shortcut: the log does not survive a relaunch, persist it if `ctl log` ever needs history across launches.
@MainActor
final class ControlChanges {
    nonisolated static let shared = ControlChanges()
    nonisolated init() {}

    static let capacity = 100
    static let summaryMax = 200
    /// #2523: a title's object and a note, cleaned to at most these many characters.
    static let objectMax = 120
    static let noteMax = 80
    /// #2047: a message in the notice: at most `bodyLines` lines (then "…") and `bodyMax` characters, each line cleaned.
    static let bodyMax = 1000
    static let bodyLines = 8
    /// #2728 (n1): Prosper's refusal while "Let agents control Prosper" is off: standard() sets it as the registry's
    /// offMessage (the framework's own default is neutral), and the app-only commands that check the switch again after
    /// an await throw it (those commands are registered by standard() only, so it is the registry's value).
    nonisolated static let offError = "agent control is off in Settings"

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
    var present: @MainActor (_ content: ControlNoticeContent, _ undo: (@MainActor () -> Void)?, _ session: ControlNoticeSession?) -> Void = { content, undo, session in
        guard NSClassFromString("XCTestCase") == nil else { return }
        ControlNotices.shared.show(content, undo: undo, session: session)
    }

    /// #2523: a change that failed after its reply (a new session that did not start, a message that did not land):
    /// its kind symbol, `title`, the reason on the quiet line, no Undo; a click opens `session`, one of this Mac or (#3341) of `host`.
    func presentFailure(command: String, title: String, why: String, session: String?, host: String? = nil) {
        present(ControlNoticeContent(symbol: Self.symbol(for: command), title: title, detail: OutsideText.shown(why, max: 200)), nil,
                session.map { ControlNoticeSession(name: $0, mac: host.map { .other($0) } ?? .this) })
    }

    /// #3353: a page a session opened or reloaded. The log keeps `capacity` of them and `capacity` of all other changes, or a
    /// session that browses would push every other change and its undo out (sec-1).
    static func isPage(_ command: String) -> Bool { command.hasPrefix("web.") }

    /// #3353: whether a change of `command` shows a card. None of a page: a session that browses goes to another one every few
    /// seconds, in a pane the person sees or with a mark on the globe. Else the person's switch, except for a message
    /// (`isMessage`). The log has every change either way.
    static func showsCard(for command: String) -> Bool {
        !isPage(command) && (isMessage(command) || EngineSettings.current.agentChangeCards)
    }

    /// #3353: `notify` changes nothing: its card is all it does, and its reply says that the person was told.
    static func isMessage(_ command: String) -> Bool { command == "notify" }

    /// #2523: the kind's leading symbol, by the command's first word.
    static func symbol(for command: String) -> String {
        switch command.split(separator: ".").first.map(String.init) ?? "" {
        case "kits": "shippingbox"
        case "sessions": "terminal"
        case "settings", "themes": "gearshape"
        case "clipboard": "doc.on.clipboard"
        case "layouts", "layout": "rectangle.split.2x1"
        case "snippets": "text.quote"
        case "actions": "bolt"
        default: "slider.horizontal.3"
        }
    }

    /// #2523: the notice's content, pure. Title: "<object> <verb>" ("Prosper Agent Kit 0.4.30 applied"), the object
    /// alone for an empty verb, "<Verb>: <summary>" with no object. Detail: "by session <sender>" ("by an agent" when
    /// not known), then " · <note>". A non-empty body shows below (#2047 a message; a kit's config lines). Every
    /// string comes cleaned (record cleans them).
    static func content(command: String, object: String?, summary: String, verb: String, sender: String?,
                        target: String?, body: String?, note: String?) -> ControlNoticeContent {
        let title: String
        if let object, !object.isEmpty {
            title = verb.isEmpty ? object : "\(object) \(verb)"
        } else {
            title = verb.prefix(1).uppercased() + verb.dropFirst() + ": " + summary
        }
        var detail = sender.map { "by session \($0)" } ?? "by an agent"
        if let note, !note.isEmpty { detail += " · \(note)" }
        var shown: String?
        if let body, !body.isEmpty { shown = messageBody(body) }
        return ControlNoticeContent(symbol: symbol(for: command), title: title, detail: detail, body: shown)
    }

    /// #2047: the message as the notice shows it: every line cleaned of unseen scalars, at most `bodyLines` lines (a
    /// longer one ends with a "…" line) and `bodyMax` characters.
    static func messageBody(_ body: String) -> String {
        let lines = body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var shown = lines.prefix(bodyLines).map { OutsideText.shown(String($0), max: bodyMax) }.joined(separator: "\n")
        if lines.count > bodyLines { shown += "\n…" }
        if shown.count > bodyMax { shown = String(shown.prefix(bodyMax - 1)) + "…" }
        return shown
    }

    /// #2047: a change as made, with its message for the notice and the calling session's title. #2728: the change log
    /// port's `record` (ControlCommand.change calls it), so it returns nothing; the entry is `entries.last`.
    func record(command: String, change c: ControlChange, sender: String?) {
        record(command: command, summary: c.summary, verb: c.verb, undo: c.undo, sender: sender, target: c.target, body: c.body,
               session: c.session, host: c.host, object: c.object, note: c.note)
    }

    @discardableResult
    func record(command: String, summary: String, verb: String = "changed", undo: (@MainActor () -> Void)? = nil,
                sender: String? = nil, target: String? = nil, body: String? = nil, session: String? = nil, host: String? = nil,
                object: String? = nil, note: String? = nil) -> Entry {
        nextID += 1
        // QA n123: a summary can carry agent text; clean it once here so the notice and `ctl log` never show bidi or control
        // characters or a line that pushes the real action out of view.
        let summary = OutsideText.shown(summary, max: Self.summaryMax)
        let rawSender = sender, sender = sender.map { OutsideText.shown($0, max: 64) }
        let e = Entry(id: nextID, date: Date(), command: command, summary: summary, sender: sender, undoable: undo != nil)
        entries.append(e)
        undos[e.id] = undo
        let isPage = Self.isPage(command)
        if entries.count(where: { Self.isPage($0.command) == isPage }) > Self.capacity,
           let old = entries.firstIndex(where: { Self.isPage($0.command) == isPage }) {
            undos[entries.remove(at: old).id] = nil
        }
        guard Self.showsCard(for: command) else { return e }
        let id = e.id
        var click: (@MainActor () -> Void)?
        if undo != nil { click = { [weak self] in _ = self?.undo(id) } }
        // A click on the notice opens the session it is about: the change's own `session`, else the
        // target, else the calling session.
        // #3280: a target and a caller are this Mac's.
        let mac: ControlNoticeSession.Mac = switch host {
        case _ where session == nil: .this
        case nil: .unsaid
        case ""?: .this
        case let h?: .other(h)
        }
        let session = (session ?? target ?? rawSender).map { ControlNoticeSession(name: $0, mac: mac) }
        var content = Self.content(command: command, object: object.map { OutsideText.shown($0, max: Self.objectMax) },
                                   summary: summary, verb: OutsideText.shown(verb, max: 64), sender: sender, target: target,
                                   body: body, note: note.map { OutsideText.shown($0, max: Self.noteMax) })
        content.isChange = !Self.isMessage(command)
        present(content, click, session)
        return e
    }

    /// Run the inverse of change `id` once. False when it already ran, fell out of the log or (#2876) refused.
    @discardableResult
    func undo(_ id: Int) -> Bool {
        guard let u = undos.removeValue(forKey: id) else { return false }
        if let i = entries.lastIndex(where: { $0.id == id }) { entries[i].undone = true }
        ControlChange.runUndo(u) { [weak self] in self?.refused(id, u) }
        return entries.last { $0.id == id }?.undone != false
    }

    /// #2876: the undo changed nothing, which it can say after `undo` returned. It can run again: what stopped it may be gone by then.
    private func refused(_ id: Int, _ undo: @escaping @MainActor () -> Void) {
        guard let i = entries.lastIndex(where: { $0.id == id }) else { return }
        entries[i].undone = false
        undos[id] = undo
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

/// #1808: the small agent-change notice with an Undo button (#2523: a kind symbol, a title, a quiet second line).
/// A borderless non-activating panel that can never become key or main, so it never takes focus; it hides itself after `seconds(for:)` (#2047: the pointer over it holds
/// it). One notice of the ControlNotices stack, with its own text, Undo, X, timer and hover hold; a click
/// on its body opens its session.
@MainActor
final class ControlNotice: NSObject {
    static let visibleSeconds: TimeInterval = 6
    /// #2047: a longer notice stays up longer, `charsPerSecond` of reading time, never past `maxSeconds`.
    static let maxSeconds: TimeInterval = 12
    static let charsPerSecond = 20.0
    /// #2523: the layout. Padding (`pad` top and bottom, `side` left and right), the kind symbol's square, the text's left
    /// edge right of it, the X's square at the top right, Undo's width, and the widths: a notice, a message, and a
    /// title that needs more than two lines at those (`wide`; past that its second line ends in "…").
    static let pad: CGFloat = 12
    static let side: CGFloat = 14
    static let symbolSide: CGFloat = 18
    static let textX: CGFloat = side + symbolSide + 10
    static let closeSide: CGFloat = 14
    static let undoWidth: CGFloat = 64
    static let width: CGFloat = 360
    static let messageWidth: CGFloat = 420
    static let wideWidth: CGFloat = 480
    static let titleLines = 2
    /// The least height: a one-line notice, and the "+N more" row.
    static let minHeight: CGFloat = 48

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

    /// #2523: the X, in the secondary text colour, the primary one while the pointer is over it.
    private final class CloseButton: NSButton {
        var rest = NSColor.secondaryLabelColor, hover = NSColor.labelColor
        var hovered = false { didSet { contentTintColor = hovered ? hover : rest } }
        override func mouseEntered(with event: NSEvent) { hovered = true }
        override func mouseExited(with event: NSEvent) { hovered = false }
    }

    private var panel: NSPanel?
    private var label: NSTextField?
    private var detail: NSTextField?
    private var symbol: NSImageView?
    private var body: NSTextField?
    private var undoButton: NSButton?
    private var hide: DispatchWorkItem?
    private var closeButton: CloseButton?
    private var pendingUndo: (@MainActor () -> Void)?
    private var shownFor = ControlNotice.visibleSeconds
    private var closable = true
    /// In one of the stack's slots (restack's word); false under "+N more".
    private var inView = false
    private(set) var content = ControlNoticeContent(symbol: nil, title: "")
    /// The notice's lines as one string (the stack's rows read it).
    var text: String { content.text }
    private(set) var size = NSSize.zero
    /// The session a body click opens; nil: the click only dismisses.
    private(set) var session: ControlNoticeSession?
    /// The stack's hooks: this notice is done (timer, X, Undo or a click), and a body click with its session.
    var done: ((ControlNotice) -> Void)?
    var open: ((ControlNoticeSession) -> Void)?
    /// The pointer on screen (the stack's seam), asked when the notice's time is up.
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }

    /// Builds the panel and lays the notice out; the stack places and orders it. `closable` false: no X (the "+N more" row).
    func set(_ content: ControlNoticeContent, undo: (@MainActor () -> Void)?, session: ControlNoticeSession?, closable: Bool = true) {
        self.content = content
        self.session = session
        pendingUndo = undo
        self.closable = closable
        shownFor = Self.seconds(for: content.text)
        build()
    }

    /// The panel (made when the notice has none) and its layout. `set` calls it, and the stack again for
    /// a notice that comes back into view: under "+N more" a notice holds no panel (`pause`).
    func build() {
        if panel == nil { panel = makePanel() }
        undoButton?.isHidden = pendingUndo == nil
        closeButton?.isHidden = !closable
        size = layout(content)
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
        (panel, label, detail, symbol, body, undoButton, closeButton) = (nil, nil, nil, nil, nil, nil, nil)
    }

    private func stopTimer() {
        hide?.cancel()
        hide = nil
    }

    /// #2523: the lines `s` wraps to at `width` in `font`, the label's own 2 pt inset on each side taken off.
    static func lineCount(_ s: String, font: NSFont, width: CGFloat) -> Int {
        guard !s.isEmpty, width > 4 else { return 1 }
        let h = NSAttributedString(string: s, attributes: [.font: font])
            .boundingRect(with: NSSize(width: width - 4, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return max(1, Int((h / NSLayoutManager().defaultLineHeight(for: font)).rounded()))
    }

    /// #2523: top down, the title (wrapped, at most `titleLines`), the quiet detail line and, for a message, the
    /// message; the kind symbol and the X centred on the title's first line, Undo right of the text. #2057: the
    /// message's field clips to its own bounds, so a combining mark rising above its first line never draws over the
    /// title. Sets every field's text and frame; returns the panel's size.
    @discardableResult
    func layout(_ c: ControlNoticeContent) -> NSSize {
        // #2047: a message notice is wider and as tall as its wrapped message.
        let multi = c.body != nil
        label?.stringValue = c.title
        detail?.stringValue = c.detail
        detail?.isHidden = c.detail.isEmpty
        symbol?.image = c.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        symbol?.isHidden = c.symbol == nil
        body?.stringValue = c.body ?? ""
        body?.isHidden = !multi
        // Right of the text: the X's column, and Undo's left of it when the notice has one.
        let right = Self.side + Self.closeSide + 8 + (pendingUndo == nil ? 0 : Self.undoWidth + 8)
        let titleFont = label?.font ?? .boldSystemFont(ofSize: 13)
        var w = multi ? Self.messageWidth : Self.width
        // The object name is never cut: a title that needs more than two lines gets the wide notice.
        if Self.lineCount(c.title, font: titleFont, width: w - Self.textX - right) > Self.titleLines { w = Self.wideWidth }
        let textW = w - Self.textX - right
        let lineH = ceil(NSLayoutManager().defaultLineHeight(for: titleFont))
        let titleH = lineH * CGFloat(min(Self.titleLines, Self.lineCount(c.title, font: titleFont, width: textW)))
        let detailH = c.detail.isEmpty ? 0 : ceil(detail?.font.map { NSLayoutManager().defaultLineHeight(for: $0) } ?? 14)
        let bodyLineH = ceil(body?.font.map { NSLayoutManager().defaultLineHeight(for: $0) } ?? 16)
        // Wrapped, at most `bodyLines` and the "…" line high; past that the last shown line ends in "…".
        let lines = ControlChanges.bodyLines + 1
        body?.maximumNumberOfLines = lines
        let fit = body?.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textW, height: 2000)).height ?? 20
        let bodyH = multi ? ceil(min(fit, bodyLineH * CGFloat(lines))) : 0
        let textH = titleH + (detailH > 0 ? 2 + detailH : 0) + (bodyH > 0 ? 6 + bodyH : 0)
        let h = max(Self.minHeight, textH + 2 * Self.pad)
        // The text block centred; `pad` from the top and the bottom when it is the taller.
        let top = h - (h - textH) / 2
        label?.frame = NSRect(x: Self.textX, y: top - titleH, width: textW, height: titleH)
        detail?.frame = NSRect(x: Self.textX, y: top - titleH - 2 - detailH, width: textW, height: detailH)
        body?.frame = NSRect(x: Self.textX, y: top - textH, width: textW, height: bodyH)
        let firstLine = top - lineH / 2
        symbol?.frame = NSRect(x: Self.side, y: firstLine - Self.symbolSide / 2, width: Self.symbolSide, height: Self.symbolSide)
        closeButton?.frame = NSRect(x: w - Self.side - Self.closeSide, y: firstLine - Self.closeSide / 2,
                                    width: Self.closeSide, height: Self.closeSide)
        undoButton?.frame = NSRect(x: w - Self.side - Self.closeSide - 8 - Self.undoWidth, y: top - textH / 2 - 14,
                                   width: Self.undoWidth, height: 28)
        return NSSize(width: w, height: h)
    }

    /// The title field's frame in the panel's content (the row pins the title rect by it).
    var titleFrame: NSRect { label?.frame ?? .zero }
    /// The detail line's frame and the kind symbol's (the rows pin the layout by them).
    var detailFrame: NSRect { detail?.frame ?? .zero }
    var symbolFrame: NSRect { symbol?.frame ?? .zero }
    var detailHidden: Bool { detail?.isHidden ?? true }
    /// The X's tint now (the row hovers it).
    var closeTint: NSColor? { closeButton?.contentTintColor }
    var closeView: NSButton? { closeButton }
    /// The message field's frame in the panel's content (the row hits its centre).
    var messageFrame: NSRect { body?.frame ?? .zero }
    /// The notice's background view (the row compares what a hit returns with it); its type stays private.
    var bodyView: NSView? { panel?.contentView?.subviews.first }
    /// Undo's frame in the panel's content (the row clicks its centre).
    var undoFrame: NSRect { undoButton?.frame ?? .zero }
    var titleBreakMode: NSLineBreakMode? { label?.lineBreakMode }
    var titleMaxLines: Int { label?.maximumNumberOfLines ?? 0 }
    /// The X's frame in the panel's content (the row checks it is top-right, on the title's first line).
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
        bg.layer?.cornerRadius = 12
        bg.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                          owner: self, userInfo: nil))
        // #2523: the app's text colours (Neon's, which follow the theme and Increase Contrast), the accent for the symbol.
        // `layout` sets every frame for the final size; no subview resizes with the panel.
        let primary = NSColor(Neon.textPrimary), secondary = NSColor(Neon.textSecondary)
        let mark = NSImageView()
        mark.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        mark.contentTintColor = NSColor(Neon.blue)
        mark.imageScaling = .scaleProportionallyDown
        let text = NSTextField(labelWithString: "")
        text.font = .systemFont(ofSize: 13, weight: .semibold)
        // Wrapped to `titleLines`, never cut mid-line; only a title past them at the wide width ends in "…".
        text.lineBreakMode = .byWordWrapping
        text.maximumNumberOfLines = Self.titleLines
        text.cell?.truncatesLastVisibleLine = true
        text.textColor = primary
        let sub = NSTextField(labelWithString: "")
        sub.font = .systemFont(ofSize: 11)
        sub.lineBreakMode = .byTruncatingMiddle   // the sender's middle goes before the note at the end
        sub.maximumNumberOfLines = 1
        sub.textColor = secondary
        let msg = NSTextField(labelWithString: "")
        msg.clipsToBounds = true   // #2057: a combining mark rising above the line box never draws over the title
        msg.lineBreakMode = .byWordWrapping
        msg.cell?.truncatesLastVisibleLine = true   // #2047: a wrapped message past its lines ends in "…"
        msg.textColor = primary
        msg.isHidden = true
        let button = NSButton(title: "Undo", target: self, action: #selector(undoClicked))
        button.bezelStyle = .rounded
        button.controlSize = .small
        // A small X at the top right, centred on the title's first line, faint until the pointer is over it.
        let close = CloseButton(title: "", target: self, action: #selector(closeClicked))
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        close.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        close.isBordered = false
        (close.rest, close.hover) = (secondary, primary)
        close.contentTintColor = secondary
        close.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                             owner: close, userInfo: nil))
        for v in [mark, text, sub, msg, button, close] as [NSView] { bg.addSubview(v) }
        p.contentView?.addSubview(bg)
        label = text
        detail = sub
        symbol = mark
        body = msg
        undoButton = button
        closeButton = close
        return p
    }
}

/// The notices on screen, newest on top under the top-right corner, `gap` apart. At most `cap` slots and
/// none past the bottom of the screen (#2902); for the others the lowest slot is a one-line "+N more" row. A dismissed notice leaves no gap.
@MainActor
final class ControlNotices {
    static let shared = ControlNotices()
    static let cap = 3
    static let gap: CGFloat = 8

    /// Oldest first.
    private(set) var notices: [ControlNotice] = []
    private let more = ControlNotice()
    /// Seam: the person's click opens the session as a click on its sidebar row does (ControlSessions.open: the window
    /// shown and key, Prosper active); a local name it cannot resolve is a no-op. Rows swap in a recorder.
    var open: @MainActor (ControlNoticeSession) -> Void = { ControlSessions.open($0) }
    /// Seam: orders a panel in or out. Rows swap in a no-op so no panel is ever shown.
    var order: @MainActor (NSPanel, Bool) -> Void = { p, on in on ? p.orderFrontRegardless() : p.orderOut(nil) }
    /// Seam: the pointer on screen, for the hover hold (`ControlNotice.timeUp`). Rows swap in their own point.
    var pointer: @MainActor () -> NSPoint = { NSEvent.mouseLocation }

    func show(_ content: ControlNoticeContent, undo: (@MainActor () -> Void)?, session: ControlNoticeSession?) {
        let n = ControlNotice()
        n.set(content, undo: undo, session: session)
        n.done = { [weak self] in self?.remove($0) }
        n.open = { [weak self] in self?.open($0) }
        n.pointer = { [weak self] in self?.pointer() ?? NSEvent.mouseLocation }
        notices.append(n)
        // Never more notices than the log keeps undos for; the oldest (under "+N more") go first.
        if notices.count > ControlChanges.capacity { notices.removeFirst(notices.count - ControlChanges.capacity) }
        restack()
    }

    /// #3353: "Show a card for each change" was switched. Off takes the cards of changes away, also those under "+N more",
    /// without their Undo; the card of a failure or a message stays. On shows nothing: only a change from then on has a card.
    func switched(on: Bool) {
        guard !on else { return }
        let gone = notices.filter(\.content.isChange)
        notices.removeAll(where: \.content.isChange)   // first, or the next ones would come up in the place of each
        for n in gone { n.dismiss() }
    }

    /// Seam: the visible frame the stack hangs in. Rows swap in their own.
    var area: @MainActor () -> NSRect = { NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900) }

    /// #2902: the slots' frames in `f`, top to bottom, for the notices' sizes, newest first (pure). `more`: the last slot
    /// is the "+N more" row, for the notices past `cap` or past the bottom of `f`. The newest always has its slot, from
    /// the top down; with no room for the row below it, it stands alone.
    static func slots(_ sizes: [NSSize], in f: NSRect) -> (frames: [NSRect], more: Bool) {
        func stacked(_ sizes: [NSSize]) -> [NSRect] {
            var top = f.maxY - 16
            return sizes.map { s in
                defer { top -= s.height + gap }
                return NSRect(x: f.maxX - s.width - 16, y: top - s.height, width: s.width, height: s.height)
            }
        }
        func fits(_ r: [NSRect]) -> Bool { (r.last?.minY ?? f.minY) >= f.minY }
        let all = stacked(Array(sizes.prefix(cap)))
        if sizes.count <= cap, fits(all) { return (all, false) }
        let row = NSSize(width: ControlNotice.width, height: ControlNotice.minHeight)
        for n in stride(from: min(cap, sizes.count) - 1, to: 0, by: -1) {
            let some = stacked(sizes.prefix(n) + [row])
            if fits(some) { return (some, true) }
        }
        return (Array(all.prefix(1)), false)
    }

    private var placed: [(notice: ControlNotice, frame: NSRect)] {
        let newest = Array(notices.reversed())
        let (frames, isMore) = Self.slots(newest.map(\.size), in: area())
        let shown: [ControlNotice] = isMore ? Array(newest.prefix(frames.count - 1)) + [more] : newest
        return zip(shown, frames).map { (notice: $0, frame: $1) }
    }

    /// The slots top to bottom: the newest notices, then the "+N more" row when some do not fit (its text is restack's).
    var visible: [ControlNotice] { placed.map(\.notice) }

    private func remove(_ n: ControlNotice) {
        notices.removeAll { $0 === n }
        if let p = n.nsPanel { order(p, false) }
        restack()
    }

    private func restack() {
        let placed = self.placed, shown = placed.map(\.notice)
        if shown.last === more {
            more.set(ControlNoticeContent(symbol: nil, title: "+\(notices.count - shown.count + 1) more"), undo: nil, session: nil, closable: false)
        }
        for (n, frame) in placed {
            if n.nsPanel == nil { n.build() }
            n.place(frame)
            if let p = n.nsPanel { order(p, true) }
            if n !== more { n.startTimerIfIdle() }
        }
        for n in notices + [more] where !shown.contains(where: { $0 === n }) {
            if let p = n.nsPanel { order(p, false) }
            n.pause()
        }
    }
}

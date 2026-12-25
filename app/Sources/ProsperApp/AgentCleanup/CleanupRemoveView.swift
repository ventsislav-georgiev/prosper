import AppKit
import ProsperClipboard
import SwiftUI

// #2972 (#2901, piece C4): the drawing of a removal on the page "Unused folders". Nothing here removes: a press goes to
// CleanupModel, which asks and which alone hands a yes on. The words about a removal are CleanupRemoveWords'.

/// What leaves the page. Tests give their own.
@MainActor struct CleanupOutside {
    var reveal: (_ path: String) -> Void
    var copy: (_ text: String) -> Void

    /// In a test process it shows nothing in the Finder, and its pasteboard is that process's own.
    static let standard = CleanupOutside(
        reveal: { path in
            guard NSClassFromString("XCTestCase") == nil else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        },
        copy: { text in
            Pasteboard.general.clearContents()
            Pasteboard.general.setString(text, forType: .string)
        })
}

/// What the page needs of the model for removals, as values.
@MainActor struct CleanupRemoving {
    var removal = CleanupRemoval.nothing
    var said: [String: CleanupSaid] = [:]
    var past: CleanupPast?
    var offers: (_ row: String) -> Bool = { _ in false }
    var ask: (_ row: String) -> Void = { _ in }
    var no: () -> Void = {}
    var yes: (CleanupQuestion) -> Void = { _ in }
    var stop: (_ row: String) -> Void = { _ in }
    var readPast: () -> Void = {}
    var outside = CleanupOutside.standard

    var question: CleanupQuestion? { if case .asking(let q) = removal { q } else { nil } }
    var isRunning: Bool { if case .running = removal { true } else { false } }

    func question(for row: String) -> CleanupQuestion? { question.flatMap { $0.row == row ? $0 : nil } }

    /// How the last try on this row stands, in words.
    func state(of row: CleanupRow) -> String? {
        if case .running(row.id, let since, let stop) = removal { return CleanupPageWords.running(since, stop) }
        guard let text = said[row.id]?.text, !row.facts.contains(text) else { return nil }   // one that is kept can say it already
        return text
    }

    /// This row is being removed, a Stop may still be obeyed, and nobody asked for one yet.
    func canStop(_ row: String) -> Bool { if case .running(row, _, .can) = removal { true } else { false } }

    /// The button that opens the question; nil: this row has none.
    func button(for row: String) -> String? {
        guard offers(row), question(for: row) == nil else { return nil }
        if case .running(row, _, _) = removal { return nil }
        return said[row]?.again == true ? CleanupPageWords.tryAgain : CleanupPageWords.remove
    }
}

/// #2982: when the question on the page was first drawn, in the time base of an event. Whoever draws the list holds it: a row
/// that is drawn again, or built anew because it was scrolled away and back, does not start the time again.
@MainActor final class CleanupDrawn {
    private var question: CleanupQuestion?, at: TimeInterval = 0

    func since(_ q: CleanupQuestion) -> TimeInterval {
        if q != question {
            question = q
            at = ProcessInfo.processInfo.systemUptime
        }
        return at
    }
}

/// The question, under the texts of its row. Its buttons stand at the left; "Remove…" stood at the right.
struct CleanupQuestionView: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    let question: CleanupQuestion
    let drawn: CleanupDrawn
    let no: () -> Void
    let yes: (CleanupQuestion) -> Void
    @State private var pair = CleanupKeyPair()

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            Rectangle().fill(Neon.stroke).frame(height: 1)
            ForEach(Array(question.lines.enumerated()), id: \.offset) { n, line in
                Text(verbatim: line).font(n < 2 ? Neon.font(15, weight: .semibold) : Neon.font(12)).foregroundStyle(Neon.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: sz(10)) {
                CleanupKeyButton(name: CleanupPageWords.cancel, spoken: CleanupPageWords.cancelSpoken(question.path), keys: .take, pair: pair,
                                 place: .no, action: no)
                CleanupKeyButton(name: question.yes, spoken: question.yes + ": " + question.path, takesSecondClick: false,
                                 drawnAt: drawn.since(question), pair: pair, place: .yes) { yes(question) }
            }
            .padding(.top, sz(4))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Removed before", shut until somebody opens it.
struct CleanupPastView: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    let removing: CleanupRemoving
    @Binding var isOpen: Bool
    @Binding var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            CleanupMoreButton(name: CleanupPageWords.past, isOpen: isOpen) {
                isOpen.toggle()
                copied = nil
                if isOpen { removing.readPast() }
            }
            if isOpen { list }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var list: some View {
        if let past = removing.past {
            if let unread = past.unread { text(unread) }
            if past.rows.isEmpty, past.unread == nil { text(CleanupPageWords.nothingRemoved) }
            ForEach(past.rows) { entry($0) }
            if let more = CleanupRemoveWords.more(past.more) { text(more) }
        } else {
            text(CleanupPageWords.reading)
        }
    }

    private func entry(_ e: CleanupPast.Row) -> some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            VStack(alignment: .leading, spacing: sz(3)) {
                text(e.what, weight: .semibold)
                text(e.when, Neon.textSecondary)
                text(e.result)
                if let noBack = e.noBack { text(noBack) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: [e.what + ".", e.when + ".", e.result, e.noBack].compactMap { $0 }.joined(separator: " ")))
            if let trash = e.trash {
                button(CleanupPageWords.showInFinder, spoken: CleanupPageWords.showInFinder + ": " + trash.shown) {
                    removing.outside.reveal(trash.exact)
                }
            }
            if let back = e.back {
                text(CleanupPageWords.wayBack)
                Text(verbatim: back.shown).font(Neon.font(11).monospaced()).foregroundStyle(Neon.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                let name = copied == e.id ? CleanupPageWords.copied : CleanupPageWords.copy
                button(name, spoken: name + ": " + e.what) {
                    removing.outside.copy(back.exact)
                    copied = e.id
                }
            }
        }
        .padding(sz(12))
        .background(RoundedRectangle(cornerRadius: sz(10)).fill(Neon.card))
        .overlay(RoundedRectangle(cornerRadius: sz(10)).strokeBorder(Neon.stroke, lineWidth: 1))
    }

    private func button(_ name: String, spoken: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { CleanupButtonFace(name: name) }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: spoken))
    }

    private func text(_ s: String, _ ink: Color = Neon.textPrimary, weight: Font.Weight = .regular) -> some View {
        Text(verbatim: s).font(Neon.font(12, weight: weight)).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
    }
}

struct CleanupButtonFace: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    let name: String
    var isOn = true

    var body: some View {
        Text(verbatim: name).font(Neon.font(12, weight: .semibold)).foregroundStyle(isOn ? Neon.textPrimary : Neon.textSecondary)
            .padding(.horizontal, sz(10)).padding(.vertical, sz(4))
            .background(RoundedRectangle(cornerRadius: sz(6)).fill(isOn ? Neon.cardHi : Neon.card))
            .overlay(RoundedRectangle(cornerRadius: sz(6)).strokeBorder(Neon.stroke, lineWidth: 1))
            .contentShape(Rectangle())
            .fixedSize()
    }
}

// MARK: - A button that can hold the keyboard

/// The two buttons of one question: Tab goes from one to the other.
@MainActor final class CleanupKeyPair {
    enum Place { case no, yes }
    fileprivate(set) weak var no: CleanupKeyView?
    fileprivate(set) weak var yes: CleanupKeyView?
}

/// SwiftUI's own buttons take the keyboard only while Keyboard Navigation is on in System Settings, and the first press of
/// Space in a question must be Cancel's for everybody. So the keys, the clicks and VoiceOver go to a view of AppKit's over the
/// drawn name.
struct CleanupKeyButton: View {
    let name: String
    /// For VoiceOver: with the folder.
    let spoken: String
    var isOn = true
    /// False: the second click of a double click does nothing.
    var takesSecondClick = true
    /// When what it answers was drawn: a click that began less than `CleanupKeyView.unread` after it does nothing. nil: any does.
    var drawnAt: TimeInterval?
    var keys = CleanupKeyView.Keys.leave
    /// The keys came, or somebody else had them.
    var settled: () -> Void = {}
    var pair: CleanupKeyPair?
    var place = CleanupKeyPair.Place.no
    let action: () -> Void

    var body: some View {
        CleanupButtonFace(name: name, isOn: isOn).accessibilityHidden(true)
            .overlay(CleanupKeySurface(button: self))
    }
}

private struct CleanupKeySurface: NSViewRepresentable {
    let button: CleanupKeyButton

    func makeNSView(context: Context) -> CleanupKeyView {
        let v = CleanupKeyView()
        fill(v)
        return v
    }

    func updateNSView(_ v: CleanupKeyView, context: Context) { fill(v) }

    private func fill(_ v: CleanupKeyView) {
        v.spoken = button.spoken
        v.isOn = button.isOn
        v.takesSecondClick = button.takesSecondClick
        v.drawnAt = button.drawnAt
        v.action = button.action
        v.settled = button.settled
        v.pair = button.pair
        switch button.place {
        case .no: button.pair?.no = v
        case .yes: button.pair?.yes = v
        }
        v.keys = button.keys
    }
}

/// It acts on Space, on a click and on VoiceOver's press, and on no other key.
final class CleanupKeyView: NSView {
    /// `take`: the keyboard comes here as soon as this is in a window. `takeIfFree`: only when nobody has it.
    enum Keys { case leave, take, takeIfFree }

    /// So long after a question was drawn nobody has read it.
    static let unread: TimeInterval = 0.5

    var spoken = "", takesSecondClick = true, drawnAt: TimeInterval?
    var action: () -> Void = {}, settled: () -> Void = {}
    var pair: CleanupKeyPair?
    var isOn = true
    var keys = Keys.leave { didSet { if keys != oldValue { takeKeys() } } }
    private var isDown = false

    override var acceptsFirstResponder: Bool { isOn }
    override var mouseDownCanMoveWindow: Bool { false }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: sz(6), yRadius: sz(6)).fill() }

    override init(frame: NSRect) {
        super.init(frame: frame)
        focusRingType = .exterior
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        takeKeys()
    }

    /// On the next turn: SwiftUI is in the middle of its update, and a button that goes away still has the keys.
    private func takeKeys() {
        guard keys != .leave, window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isOn, self.keys != .leave, let w = self.window else { return }
                let has = w.firstResponder
                if self.keys == .take || has == nil || has === w || has === w.contentView { w.makeFirstResponder(self) }
                self.settled()
            }
        }
    }

    private func press(_ event: NSEvent?, now: TimeInterval) {
        guard isOn, takesSecondClick || !CleanupPage.isSecondClick(event, now: now) else { return }
        action()
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 49 where mods.isEmpty:   // Space. One that is held on from the button before this one does nothing.
            if !event.isARepeat { press(event, now: event.timestamp) }
        case 48 where mods.subtracting(.shift).isEmpty:
            if let pair, let other = pair.no === self ? pair.yes : pair.no {
                window?.makeFirstResponder(other)
            } else if mods.isEmpty {
                window?.selectKeyView(following: self)
            } else {
                window?.selectKeyView(preceding: self)
            }
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        // The event's own time, as below. The button does not look off meanwhile: it would flicker.
        isDown = drawnAt.map { event.timestamp - $0 >= Self.unread } ?? true
    }

    override func mouseUp(with event: NSEvent) {
        defer { isDown = false }
        // The event's own time: one that waited in the queue is a second click all the same.
        if isDown, bounds.contains(convert(event.locationInWindow, from: nil)) { press(event, now: event.timestamp) }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { spoken }
    override func isAccessibilityEnabled() -> Bool { isOn }
    override func accessibilityPerformPress() -> Bool {
        press(CleanupPage.event(), now: ProcessInfo.processInfo.systemUptime)
        return isOn
    }
}

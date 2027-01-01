import AppKit
import Combine
import ProsperControl

/// #3632: asks the person, one question at a time; a second one is refused, it does not wait. Only a press on the button of the
/// act is a yes, and only when the window stood uncovered for half a second. Everything else is none: Deny, Escape, the red
/// button, 60 seconds, a caller that goes. No yes is kept.
@MainActor final class PersonAskDesk: NSObject, NSWindowDelegate {
    static let shared = PersonAskDesk()
    /// How long a question stands; how long it must have been seen before a press counts; and how long two denials count.
    static let time = 60.0, wait = 0.5, rest = 600.0

    /// The window's calls, as those of the question about an app, and what is asked before there is one.
    var mac = AppAskMac(), person = PersonAskMac()

    private(set) var panel: PersonAskPanel?
    private var done: CheckedContinuation<PersonAsk.Answer, Never>?
    private var timer: Timer?, theme: AnyCancellable?
    private var shown = 0.0, seen: Double?
    var isLooking: Bool { timer != nil }

    /// When a caller's last two questions were denied. Those that Prosper cannot name are one caller.
    private var denied: [CallerSession.Master?: [Double]] = [:]

    func ask(_ ask: PersonAsk, from caller: PersonAsk.Caller) async -> PersonAsk.Answer {
        let who: CallerSession.Master?
        switch caller {
        case .elsewhere: return .notAsked(.elsewhere)
        case .program: who = nil
        case .session(_, _, let master): who = master
        }
        if isWorn(who) { return .notAsked(.worn) }
        guard panel == nil else { return .notAsked(.busy) }
        guard !person.isAway(), let room = mac.place() else { return .notAsked(.away) }
        if Task.isCancelled { return .no }

        let panel = PersonAskPanel(ask, caller)
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                self.done = done
                open(panel, in: room)
            }
        } onCancel: {
            // After the question is open: this needs the main thread, which `open` holds.
            Task { @MainActor [weak self, weak panel] in if let panel { self?.end(.no, of: panel) } }
        }
        if answer != .yes { denied[who] = (denied[who] ?? []).suffix(1) + [mac.clock()] }
        return answer
    }

    private func isWorn(_ who: CallerSession.Master?) -> Bool {
        let now = mac.clock()
        denied = denied.filter { now - ($0.value.last ?? 0) < Self.rest }
        guard let times = denied[who], times.count == 2, let first = times.first, let last = times.last else { return false }
        return last - first < Self.rest
    }

    private func open(_ panel: PersonAskPanel, in room: NSRect) {
        let mac = mac
        self.panel = panel
        panel.delegate = self
        panel.onAnswer = { [weak self, weak panel] in if let panel { self?.press($0, of: panel) } }
        panel.takeKeyboard = { [weak self, weak panel] in if let panel, panel === self?.panel { mac.takeKeyboard(panel) } }
        panel.place(in: room)
        (shown, seen) = (mac.clock(), nil)
        mac.show(panel)
        look()
        // Once; the seconds are there to be read, and are not said each time.
        mac.say(panel, panel.spoken)
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.look() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // After the change: `willSet` tells before it.
        theme = ThemeStore.shared.$generation.dropFirst().receive(on: DispatchQueue.main).sink { [weak panel] _ in
            MainActor.assumeIsolated { panel?.build() }
        }
    }

    /// Whether it is seen now and for how long, and how much time is left.
    func look() {
        guard let panel else { return }
        let now = mac.clock(), left = Self.time - (now - shown)
        guard left > 0 else { return end(.unanswered, of: panel) }
        let isCovered = mac.isCovered(panel)
        if isCovered || !mac.isSeen(panel) { seen = nil } else if seen == nil { seen = now }
        // Not in the first moment: macOS may not have put it in front yet.
        let isTold = isCovered && now - shown >= Self.wait
        if isTold, !panel.isCovered { mac.say(panel, PersonAskWords.covered) }
        panel.isCovered = isTold
        panel.hasStood = seen.map { now - $0 >= Self.wait } ?? false
        panel.left = Int(min(left, Self.time).rounded(.up))
    }

    /// So new that a click may have been meant for what lay there before: not even a No.
    private var isNew: Bool { mac.clock() - shown < Self.wait }

    /// `panel`: the one that was pressed. A button held down while its question ends is let go later and answers nothing.
    private func press(_ isYes: Bool, of panel: PersonAskPanel) {
        guard panel === self.panel, !isNew else { return }
        if isYes {
            look()
            guard panel === self.panel, panel.hasStood else { return }
        }
        end(isYes ? .yes : .no, of: panel)
    }

    private func end(_ answer: PersonAsk.Answer, of panel: PersonAskPanel) {
        guard panel === self.panel else { return }
        timer?.invalidate()
        (self.panel, timer, theme, seen) = (nil, nil, nil, nil)
        panel.delegate = nil
        panel.close()
        let done = done
        self.done = nil
        done?.resume(returning: answer)
    }

    /// The red button asks this first.
    func windowShouldClose(_ sender: NSWindow) -> Bool { sender !== panel || !isNew }

    func windowWillClose(_ note: Notification) {
        if let panel, note.object as? NSWindow === panel { end(.no, of: panel) }
    }
}

final class PersonAskPanel: AskPanel {
    let ask: PersonAsk, caller: PersonAsk.Caller
    var onAnswer: (Bool) -> Void = { _ in }

    var isCovered = false { didSet { if isCovered != oldValue { paint() } } }
    var hasStood = false { didSet { if hasStood != oldValue { paint() } } }
    /// Seconds.
    var left = Int(PersonAskDesk.time) { didSet { if left != oldValue { count.stringValue = PersonAskWords.left(left) } } }

    private(set) var no = AppAskButton(), yes = AppAskButton(), count = NSTextField(labelWithString: ""), cover = NSTextField(labelWithString: "")
    private(set) var place: NSTextField?

    override var controls: [NSButton] { [no, yes] }
    override func refuse() { onAnswer(false) }

    init(_ ask: PersonAsk, _ caller: PersonAsk.Caller) {
        (self.ask, self.caller) = (ask, caller)
        super.init(title: "Prosper asks")
        build()
    }

    private var heading: String { PersonAskWords.parts(ask, caller).joined() }
    private var shownPlace: String? { ask.place.map(ProcessText.shown) }
    var spoken: String {
        ([heading + "."] + PersonAskWords.facts(ask, caller) + [shownPlace.map { $0 + "." }].compactMap { $0 }
            + [ask.warning, "Without an answer it is denied in \(Int(PersonAskDesk.time)) seconds."]).joined(separator: " ")
    }

    /// Again for a new theme or size.
    func build() {
        let scale = ThemeRuntime.scale, room = 460 * scale
        texts = []
        // Never cut as a whole: the names are, each to its own lines, so that a session's name leaves the program's to be read.
        let title = label(AppAskWords.title(PersonAskWords.parts(ask, caller), width: room - 6 * scale, .systemFont(ofSize: 15 * scale, weight: .bold)), room, 15, .bold)
        (title.maximumNumberOfLines, title.toolTip) = (0, heading)
        let facts = PersonAskWords.facts(ask, caller).map { label($0, room, 13) }
        place = shownPlace.map { path in
            let line = label(path, room, 12, quiet: true)
            line.cell?.wraps = false
            line.maximumNumberOfLines = 1
            line.lineBreakMode = .byTruncatingMiddle
            return line
        }
        let warning = label(ask.warning, room, 13, .semibold)

        no = AppAskButton(PersonAskWords.no) { [weak self] in self?.onAnswer(false) }
        yes = AppAskButton(ask.yes) { [weak self] in self?.onAnswer(true) }
        count = line(PersonAskWords.left(left), quiet: true)
        cover = line("", quiet: false)
        let bottom = NSStackView()
        bottom.addView(count, in: .leading)
        for button in [no, yes] { bottom.addView(button, in: .trailing) }
        bottom.spacing = 10 * scale

        let all = column([title] + facts + [place, warning, cover, bottom].compactMap { $0 }, 9 * scale)
        all.setCustomSpacing(14 * scale, after: title)
        NSLayoutConstraint.activate([
            // Its line is kept free, so that nothing jumps under the person's hand.
            cover.widthAnchor.constraint(equalToConstant: room), cover.heightAnchor.constraint(equalToConstant: 17 * scale),
            bottom.widthAnchor.constraint(equalToConstant: room),
        ])
        fill(all, room: room)
        paint()
    }

    private func line(_ text: String, quiet: Bool) -> NSTextField {
        let line = NSTextField(labelWithString: text)
        line.font = .monospacedDigitSystemFont(ofSize: 12 * ThemeRuntime.scale, weight: .medium)
        line.textColor = NSColor(quiet ? Neon.textSecondary : Neon.textPrimary)
        line.lineBreakMode = .byTruncatingTail
        return line
    }

    private func paint() {
        yes.isEnabled = hasStood
        cover.stringValue = isCovered ? PersonAskWords.covered : ""
        cover.setAccessibilityElement(isCovered)
        cover.cell?.setAccessibilityElement(isCovered)
        contentView?.setAccessibilityChildrenInNavigationOrder(texts + (isCovered ? [cover] : []) + [count, no, yes])
    }
}

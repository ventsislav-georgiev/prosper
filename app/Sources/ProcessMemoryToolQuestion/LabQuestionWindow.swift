import AppKit
import ProcessMemoryToolCore

/// #3392: asks the person in a window of the memory tool's own, one question at a time. It comes to the front and leaves the
/// keyboard where it is. Only a press on a button that allows something is a yes, and to just that (#3418: reading, or changing too);
/// everything else that ends the question is a no. #3425: a press that did not come from the person's mouse or keyboard counts only
/// once macOS has asked the person.
@MainActor
package final class LabQuestionWindow: NSObject, LabAsking, NSWindowDelegate {
    /// sec-1, N5: so long the question must have stood as it is before a press counts.
    package static let wait = 0.5
    /// #3425: so long after macOS' yes its own window, or any other, may still lie over the question.
    package static let leave = 5.0
    /// #3483: so many noes to macOS are a no to the question.
    package static let mostNoes = 3

    /// Stands still while the Mac sleeps.
    package var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    package var show: (NSPanel) -> Void = { $0.orderFrontRegardless() }
    /// Not wholly covered by other windows. What covers a part of it shows in `above` alone.
    package var isSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }
    /// Every window in front of it; nil: macOS did not say.
    package var above: @MainActor (NSWindow) -> [LabWindowAbove]? = LabWindowAbove.system
    /// What the kernel says of the program with this number; nil: nothing.
    package var whose: (pid_t) -> LabFacts? = LabSystem().look
    /// A path without symbolic links; nil: there is no such file.
    package var real: (String) -> String? = LabWindowOwner.real
    /// #3475: who gets the person's events before this window; nil: macOS did not say.
    var taps: LabTaps.List = LabTaps.system
    /// Listens for changes of that list, from the opening of a question to its end.
    var tapNotice: @MainActor () -> LabTaps.Notice = LabTaps.systemNotice
    /// The program that started this one.
    var prosper: () -> pid_t = getppid
    /// For VoiceOver; it wants such words from the program, which is what stands above a window.
    package var say: (NSPanel, String) -> Void = { panel, text in
        NSAccessibility.post(element: panel.accessibilityParent() ?? panel, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    /// Asks macOS whether it is the person, with the reason; gives back what takes that question away.
    package var confirm: @MainActor (String, @escaping @Sendable (LabPresence) -> Void) -> () -> Void = LabPresence.system
    package var icon: (String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) }

    /// The question that stands.
    package private(set) var panel: LabQuestionPanel?
    private var answer: (@Sendable (LabAnswer) -> Void)?
    /// Since when it stands as in `look`; nil: it is covered, a stranger's window lies over it, or macOS has not said that it is seen.
    private var since: Double?
    /// #3438: when the panel got the keyboard. A key counts half a second later; a click need not wait, it may be what brought it.
    private var keysSince = -Double.infinity
    private var look: LabQuestionPanel.Look?
    /// What lay over it at the last look; nil: macOS did not say.
    private var covers: LabCovers?
    /// Asked once for each window and kept while that window is in the list: a program's number can be used again, but not with the
    /// same window.
    private var owners: [LabWindowAbove.ID: LabWindowOwner] = [:]
    /// #3425: a press that macOS asks the person about.
    private struct Check {
        let number: Int, right: LabYes.Right, look: LabQuestionPanel.Look
        var cancel: () -> Void = {}
        /// When macOS said yes.
        var confirmed: Double?
    }
    private var check: Check?
    /// Goes up with each: an answer to one before it does not count.
    private var checks = 0
    /// To macOS, for the question that stands.
    private var noes = 0
    /// Only while a question stands.
    private var reached: LabTaps?
    /// Looks at them ten times a second, only while a question stands: macOS tells nobody of a window over a part of another.
    private(set) var timer: Timer?

    nonisolated package func ask(_ question: LabQuestion, answer: @escaping @Sendable (LabAnswer) -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.open(question, answer) } }
    }

    nonisolated package func withdraw() {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.end(nil) } }
    }

    private func open(_ question: LabQuestion, _ answer: @escaping @Sendable (LabAnswer) -> Void) {
        guard panel == nil else { return answer(.no) }
        let panel = LabQuestionPanel(question, icon: icon(Self.bundle(of: question.about.target.path)))
        (self.panel, self.answer, noes) = (panel, answer, 0)
        let (whose, real, prosper) = (whose, real, prosper())
        let reached = LabTaps(list: taps, notice: tapNotice) { LabTaps.isOurs($0, prosper: prosper, whose: whose, real: real) }
        self.reached = reached
        panel.mayBeTouched = {
            reached.look()
            return !reached.touched.isDisjoint(with: $0)
        }
        panel.no.target = self
        panel.no.action = #selector(refuse)
        for yes in panel.yeses { (yes.button.target, yes.button.action) = (self, #selector(allow)) }
        panel.box?.target = self
        panel.box?.action = #selector(tick)
        panel.onEscape = { [weak self] in self?.end(.no) }
        panel.delegate = self
        if let screen = NSScreen.main ?? NSScreen.screens.first { panel.place(in: screen.visibleFrame) }
        show(panel)
        startAnew()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.lookAbove() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// The app a program lies in, for its icon.
    nonisolated static func bundle(of path: String) -> String {
        path.range(of: ".app/Contents/MacOS/", options: .backwards).map { String(path[..<$0.lowerBound]) + ".app" } ?? path
    }

    // MARK: the half second

    private func startAnew() {
        guard let panel else { return }
        covers = over(panel)
        if let covers { tell(panel, covers.strangers.map(\.name)) }
        since = isSeen(panel) && covers?.strangers.isEmpty == true ? clock() : nil
        if look?.texts != panel.look.texts { panel.focusByHand = nil }
        look = panel.look
    }

    /// Says why there is no yes. Spoken when it appears, not when another stranger joins.
    private func tell(_ panel: LabQuestionPanel, _ strangers: [String?]) {
        guard check == nil else { return }   // macOS' own question may be what lies there
        let why = LabQuestionWords.cover(strangers), isNew = panel.why == nil
        guard why != panel.why else { return }
        panel.why = why
        if isNew, let why { say(panel, why) }
    }

    /// What lies over the question. Neither macOS' pointer nor what is wholly see-through does.
    private func over(_ panel: NSPanel) -> LabCovers? {
        guard let windows = above(panel) else {
            owners = [:]
            return nil
        }
        let here = Set(windows.map(\.id))
        owners = owners.filter { here.contains($0.key) }
        var covers = LabCovers()
        for window in windows where window.alpha > 0 && window.frame.intersects(panel.frame) {
            let owner = owners[window.id] ?? LabWindowOwner.of(window.owner > 0 ? whose(window.owner) : nil, real: real)
            owners[window.id] = owner
            if owner == .otherUser, window.layer == LabWindowAbove.pointer { continue }
            covers.places[window.number] = window.frame
            if case .stranger(let name) = owner, !covers.strangers.contains(where: { $0.pid == window.owner }) {
                covers.strangers.append(LabCovers.Stranger(pid: window.owner, name: name))
            }
        }
        return covers
    }

    /// One of macOS' that only stands there does not take the button away; one that comes, goes or moves starts the wait anew.
    /// While a stranger's lies there, no wait runs.
    private func lookAbove() {
        reached?.look()
        if let panel, over(panel) != covers { startAnew() }
        settle()
    }

    /// Whether a press counts now. What no notice told of shows here, and then the wait starts with this press.
    private func hasStood(_ panel: LabQuestionPanel) -> Bool {
        guard isSeen(panel), let since, look == panel.look, over(panel) == covers else {
            startAnew()
            return false
        }
        return clock() - since >= Self.wait
    }

    package func windowDidMove(_: Notification) { startAnew() }
    package func windowDidResize(_: Notification) { startAnew() }
    package func windowDidChangeOcclusionState(_: Notification) { startAnew() }
    /// #3438: what the person types went elsewhere until now.
    package func windowDidBecomeKey(_: Notification) { keysSince = clock() }
    package func windowDidResignKey(_: Notification) { panel?.focusByHand = nil }

    // MARK: the answers

    @objc private func tick() {
        guard let panel else { return }
        panel.dim()
        startAnew()
    }

    /// For every button that says yes: what it allows is all that is different.
    @objc private func allow(_ sender: LabYesButton) {
        guard check == nil, let panel, let right = panel.right(of: sender), panel.isBoxTicked, hasStood(panel) else { return }
        guard !sender.isByKey || clock() - keysSince >= Self.wait else { return }
        if sender.isByHand { allowed(panel, right) } else if !panel.isOnlyByHand || sender.isByDevice { askMacOS(panel, right, isByDevice: sender.isByDevice) }
    }

    /// The only place where a yes is made.
    private func allowed(_ panel: LabQuestionPanel, _ right: LabYes.Right) {
        end(.yes(LabYes(panel.about, right)))
    }

    // MARK: a press that no hand made (#3425)

    private func askMacOS(_ panel: LabQuestionPanel, _ right: LabYes.Right, isByDevice: Bool) {
        checks += 1
        let mine = checks
        check = Check(number: mine, right: right, look: panel.look)
        panel.isChecking = true
        note(panel, isByDevice ? LabQuestionWords.checkingTouched : LabQuestionWords.checking)
        check?.cancel = confirm(LabQuestionWords.reason(right, panel.words.program)) { [weak self] said in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.confirmed(said, mine) } }
        }
    }

    private func confirmed(_ said: LabPresence, _ number: Int) {
        guard check?.number == number, check?.confirmed == nil else { return }
        switch said {
        case .yes:
            check?.confirmed = clock()
            settle()
        case .no:
            noes += 1
            guard noes < Self.mostNoes else {
                check = nil
                return end(.no)
            }
            panel?.isOnlyByHand = true
            drop(reached?.touched.isEmpty == false ? LabQuestionWords.notConfirmedTouched : LabQuestionWords.notConfirmed)
        case .cannotAsk: drop(LabQuestionWords.cannotAsk)
        }
    }

    /// After macOS' yes all that a press needs is asked again. Its window may still be going, so this is looked at until then.
    private func settle() {
        guard let panel, let check, let since = check.confirmed else { return }
        guard panel.isBoxTicked, panel.look == check.look else { return drop(LabQuestionWords.changed) }
        guard clock() - since <= Self.leave else { return drop(LabQuestionWords.changed) }
        if hasStood(panel) { allowed(panel, check.right) }
    }

    /// No yes comes of this press. The question stays, and the half second starts anew before another counts.
    private func drop(_ why: String) {
        check = nil
        guard let panel else { return }
        panel.isChecking = false
        note(panel, why)
        startAnew()
    }

    private func note(_ panel: LabQuestionPanel, _ text: String) {
        panel.note = text
        say(panel, text)
    }

    @objc private func refuse() { end(.no) }

    package func windowWillClose(_: Notification) { end(.no) }

    /// Once for each question. nil: nobody waits for an answer.
    private func end(_ said: LabAnswer?) {
        guard let panel else { return }
        let answer = answer
        check?.cancel()
        check = nil
        timer?.invalidate()
        (self.panel, self.answer, since, look, covers, timer, owners, reached) = (nil, nil, nil, nil, nil, nil, [:], nil)
        panel.mayBeTouched = { _ in true }
        panel.delegate = nil
        panel.close()
        if let said { answer?(said) }
    }
}

/// One window in front of the question: its number, place and look, and the number of its program. Never what it or its program is
/// called: a program chooses that itself.
package struct LabWindowAbove: Sendable {
    struct ID: Hashable { let number: Int, owner: pid_t }

    package let number: Int, frame: NSRect, layer: Int, alpha: Double
    /// 0: not told.
    package let owner: pid_t
    package init(number: Int, owner: pid_t, frame: NSRect, layer: Int = 0, alpha: Double = 1) {
        (self.number, self.owner, self.frame, self.layer, self.alpha) = (number, owner, frame, layer, alpha)
    }
    var id: ID { ID(number: number, owner: owner) }

    /// The layer of the pointer's own window.
    package static let pointer = Int(CGWindowLevelForKey(.cursorWindow))

    /// Needs no permission of the person.
    @MainActor static func system(_ window: NSWindow) -> [LabWindowAbove]? {
        guard window.windowNumber > 0, let top = NSScreen.screens.first?.frame.maxY,
              let list = CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, CGWindowID(window.windowNumber)) as? [[String: Any]] else { return nil }
        return list.compactMap { from($0, top: top) }
    }

    /// `top`: the upper edge of the first screen. macOS counts down from there, windows here count up. What is not told is
    /// taken as something that covers.
    static func from(_ told: [String: Any], top: CGFloat) -> LabWindowAbove? {
        guard let number = told[kCGWindowNumber as String] as? Int, let place = told[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: place) else { return nil }
        let owner = (told[kCGWindowOwnerPID as String] as? Int).flatMap { pid_t(exactly: $0) } ?? 0
        return LabWindowAbove(number: number, owner: owner, frame: NSRect(x: bounds.minX, y: top - bounds.maxY, width: bounds.width, height: bounds.height),
                              layer: told[kCGWindowLayer as String] as? Int ?? 0, alpha: told[kCGWindowAlpha as String] as? Double ?? 1)
    }
}

/// A window that takes the keyboard when the person clicks into it, and never makes its program the active one.
package final class LabQuestionPanel: NSPanel {
    /// What stands before the person: where, and with which words.
    struct Look: Equatable { let frame: NSRect, texts: [String] }

    package let about: LabAbout
    package let words: LabQuestionWords
    /// `read` and `change` stand in the window only when they are in `yeses`.
    package let no = LabQuestionButton(), read = LabYesButton(), change = LabYesButton()
    /// The answers of this question that allow something, in their order, each with what it allows.
    let yeses: [(button: LabYesButton, right: LabYes.Right)]
    /// nil: the question needs none.
    package let box: LabQuestionButton?
    var onEscape: () -> Void = {}
    private var labels: [NSTextField] = []
    /// What a line below is; VoiceOver has it as the label of that line.
    private var captions: [NSTextField] = []

    /// Why there is no yes now. Its two lines are kept free for it, so that nothing jumps under the person's hand.
    let cover = NSTextField(wrappingLabelWithString: "")
    /// nil: nothing stands in the way.
    var why: String? { didSet { showLine() } }
    /// #3425: what became of a press, in the same line, while nothing stands in the way.
    var note: String? { didSet { showLine() } }
    /// macOS asks the person about a press: no other counts.
    var isChecking = false { didSet { dim() } }
    /// #3438: macOS asked and the answer was no. Else a program could press until the person says yes to have peace.
    /// #3483: a press of a device that another program may have changed still brings the question of macOS.
    var isOnlyByHand = false
    /// #3438: the button that got the focus by a Tab from the hand. Space counts at once there alone. Each other way of the focus
    /// to a button takes the mark away, also back to this one. #3483: a Tab that may have been changed leaves it too. What may have been
    /// changed once counts until the question is gone, so the Space after it is no yes by itself (LabYesButton.press).
    weak var focusByHand: LabQuestionButton?
    /// #3475: whether another program may have changed what the person did with the mouse or the keys. Looks anew each time.
    var mayBeTouched: @MainActor (LabTaps.Reach) -> Bool = { _ in true }
    /// Only while such a Tab moves the focus.
    private(set) var isTabByHand = false
    private func showLine() {
        cover.stringValue = why ?? note ?? ""
        dim()
        order()
    }

    /// Room for three buttons in a row (#3363).
    package static let width: CGFloat = 500, margin: CGFloat = 20
    /// #3407: just below the menus a person opens (101). Above it lies little that is harmless: Prosper's own island is at 27, its
    /// notices and most helpers' at 25, borders below. Far below the screen saver (1000) and the lock screen (over 2000).
    package static let height = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)

    package var isBoxTicked: Bool { box.map { $0.state == .on } ?? true }
    func dim() { for yes in yeses { yes.button.isEnabled = isBoxTicked && why == nil && !isChecking } }
    /// nil: this button allows nothing here.
    func right(of button: NSButton) -> LabYes.Right? { yeses.first { $0.button === button }?.right }
    /// In the order of reading, for the eyes, for Tab and for VoiceOver.
    private var buttons: [LabQuestionButton] { [no] + yeses.map(\.button) }
    var look: Look { Look(frame: frame, texts: (labels + captions).map(\.stringValue) + ([box].compactMap { $0 } + buttons).map(\.title)) }
    package override var canBecomeKey: Bool { true }
    package override var canBecomeMain: Bool { false }
    package override func cancelOperation(_: Any?) { onEscape() }
    /// Tab and Shift-Tab: the focus moves inside of `super`.
    package override func sendEvent(_ event: NSEvent) {
        isTabByHand = event.type == .keyDown && event.keyCode == 48 && LabYesButton.isByHand(event)
        defer { isTabByHand = false }
        super.sendEvent(event)
    }
    /// Escape as the key itself: a window asks for `cancelOperation` only on some ways. #3438: Tab too, so that the focus surely moves
    /// while `isTabByHand` holds.
    package override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: onEscape()
        case 48: if event.modifierFlags.contains(.shift) { selectPreviousKeyView(nil) } else { selectNextKeyView(nil) }
        default: super.keyDown(with: event)
        }
    }

    init(_ question: LabQuestion, icon: NSImage) {
        (about, words) = (question.about, LabQuestionWords(question))
        box = words.ownBuildBox.map { _ in LabQuestionButton() }
        let (read, change) = (read, change)
        yeses = words.answers.map { ($0.right == .change ? change : read, $0.right) }
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300), styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        title = switch question.reach {
        case .lab: "Prosper Process Lab"
        case .onlyReading: "Prosper"
        }
        isReleasedWhenClosed = false
        isRestorable = false
        hidesOnDeactivate = false
        animationBehavior = .none
        level = Self.height
        // By any free place: the title may be what is covered.
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        build(icon)
    }

    private func build(_ icon: NSImage) {
        let room = Self.width - 2 * Self.margin
        let picture = NSImageView(image: icon)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setAccessibilityElement(false)
        let names = room - 44
        let heads = [
            label(words.title, "Question", names, .boldSystemFont(ofSize: 14)),
            small("Asked for by"), label(words.asker, "Asked for by", names, .systemFont(ofSize: 13, weight: .medium), isName: true),
            small("Program"), label(words.program, "Program", names, .systemFont(ofSize: 13, weight: .medium), isName: true),
            small("Where it is"), label(words.path, "Where it is", names, .systemFont(ofSize: 12), isName: true),
        ]
        let sentences = words.sentences.map { label($0, nil, room, .systemFont(ofSize: 13)) }

        for (button, title) in zip(buttons, [LabQuestionWords.no] + words.answers.map(\.title)) {
            button.title = title
            button.bezelStyle = .push
            button.setAccessibilityLabel(title)
        }
        // The default look, and Return is a no. No other button has a key or a colour.
        no.keyEquivalent = "\r"
        if let box, let text = words.ownBuildBox {
            box.setButtonType(.switch)
            box.title = text
            box.lineBreakMode = .byTruncatingTail
            box.setAccessibilityLabel(text)
            box.state = .off
            box.widthAnchor.constraint(lessThanOrEqualToConstant: room).isActive = true
        }
        cover.font = .systemFont(ofSize: 11, weight: .medium)
        cover.isSelectable = false
        cover.maximumNumberOfLines = 2
        cover.cell?.truncatesLastVisibleLine = true
        cover.baseWritingDirection = .leftToRight
        cover.alignment = .left
        cover.preferredMaxLayoutWidth = room
        cover.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        cover.setContentHuggingPriority(.defaultLow, for: .vertical)

        let left = column(heads, 3)
        for after in [0, 2, 4] { left.setCustomSpacing(10, after: heads[after]) }
        let head = NSStackView(views: [picture, left])
        (head.alignment, head.spacing) = (.top, 12)
        let row = NSStackView(views: buttons)
        row.spacing = 12
        let bottom = NSStackView()
        bottom.addView(row, in: .trailing)
        let all = column([head] + sentences + [box, cover, bottom].compactMap { $0 }, 10)
        all.edgeInsets = NSEdgeInsets(top: Self.margin, left: Self.margin, bottom: Self.margin, right: Self.margin)
        all.setCustomSpacing(16, after: head)
        NSLayoutConstraint.activate([
            cover.widthAnchor.constraint(equalToConstant: room), cover.heightAnchor.constraint(equalToConstant: 30),
            picture.widthAnchor.constraint(equalToConstant: 32), picture.heightAnchor.constraint(equalToConstant: 32),
            bottom.widthAnchor.constraint(equalToConstant: room), all.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        contentView = all
        setContentSize(all.fittingSize)

        let controls = [box].compactMap { $0 } + buttons
        for (control, next) in zip(controls, controls.dropFirst() + controls.prefix(1)) { control.nextKeyView = next }
        initialFirstResponder = no
        dim()
        order()
    }

    /// The line is there for VoiceOver only while it says something.
    private func order() {
        let isSaying = !cover.stringValue.isEmpty
        cover.setAccessibilityElement(isSaying)
        cover.cell?.setAccessibilityElement(isSaying)
        contentView?.setAccessibilityChildrenInNavigationOrder(labels + [box, isSaying ? cover : nil].compactMap { $0 } + buttons)
    }

    private func column(_ views: [NSView], _ spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        (stack.orientation, stack.alignment, stack.spacing) = (.vertical, .leading, spacing)
        return stack
    }

    /// `isName`: words that are not ours. They break anywhere, start at the left, and take so many lines at most.
    private func label(_ text: String, _ spoken: String?, _ width: CGFloat, _ font: NSFont, isName: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.isSelectable = false
        label.preferredMaxLayoutWidth = width
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        if isName {
            label.lineBreakMode = .byCharWrapping
            label.maximumNumberOfLines = 12
            label.cell?.truncatesLastVisibleLine = true
            label.baseWritingDirection = .leftToRight
            label.alignment = .left
        }
        if let spoken { label.setAccessibilityLabel(spoken) }
        labels.append(label)
        return label
    }

    private func small(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityElement(false)
        label.cell?.setAccessibilityElement(false)
        captions.append(label)
        return label
    }

    /// In the middle, somewhat above it, and with its buttons on the screen.
    package func place(in room: NSRect) {
        let y = room.minY + (room.height - frame.height) * 2 / 3
        setFrameOrigin(NSPoint(x: (room.midX - frame.width / 2).rounded(), y: max(room.minY, y).rounded()))
    }
}

/// Takes the keyboard by Tab whatever macOS' setting for that is, and never by a click: Space after a click that came too
/// early must not press it.
package class LabQuestionButton: NSButton {
    package override var acceptsFirstResponder: Bool { isEnabled }
    package override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    package override func becomeFirstResponder() -> Bool {
        guard let window, window.keyViewSelectionDirection != .directSelection || window.initialFirstResponder === self, super.becomeFirstResponder() else { return false }
        if let panel = window as? LabQuestionPanel { panel.focusByHand = panel.isTabByHand ? self : nil }
        return true
    }
}

import AppKit
import Combine

/// #3449: asks the person whether an agent may use an app, one question at a time. It comes to the front and leaves the keyboard
/// where it is. Only a press on an Allow is a yes, and only when the window stood uncovered for half a second.
/// It does not ask whether a program made the press: every program of a session already has Prosper's rights, so this is a rule, not a wall.
@MainActor final class AppAskWindow: NSObject, NSWindowDelegate {
    /// So long it must have been seen before a press counts.
    static let wait = 0.5

    var mac = AppAskMac()
    /// Takes the answer to the rule; the second is whether the box for an own build is ticked.
    private let send: @MainActor (AppAsk.ID, AppAsk.Answer, Bool) async -> AppAsk.Reply

    private(set) var panel: AppAskPanel?
    /// Those that wait for their turn, in the order they came.
    private(set) var waiting: [AppAsk] = []
    private var timer: Timer?, theme: AnyCancellable?
    /// Since when it is there, and since when it is seen uncovered; nil: it is not.
    private var shown = 0.0, seen: Double?
    var isLooking: Bool { timer != nil }

    init(send: @escaping @MainActor (AppAsk.ID, AppAsk.Answer, Bool) async -> AppAsk.Reply) { self.send = send }

    func ask(_ question: AppAsk) {
        guard panel?.question.id != question.id, !waiting.contains(where: { $0.id == question.id }) else { return }
        waiting.append(question)
        next()
    }

    /// It is over without an answer from here: its session ended, the agent took it back, or its time is over. Nothing is sent.
    func gone(_ id: AppAsk.ID) {
        waiting.removeAll { $0.id == id }
        guard let panel, panel.question.id == id else { return }
        timer?.invalidate()
        (self.panel, timer, theme, seen) = (nil, nil, nil, nil)
        panel.delegate = nil
        panel.close()
        next()
    }

    private func next() {
        guard panel == nil, !waiting.isEmpty else { return }
        let question = waiting.removeFirst(), mac = mac
        let panel = AppAskPanel(question)
        self.panel = panel
        panel.delegate = self
        panel.onAnswer = { [weak self, weak panel] in if let panel { self?.answer($0, of: panel) } }
        panel.takeKeyboard = { [weak self, weak panel] in if let panel, panel === self?.panel { mac.takeKeyboard(panel) } }
        Task { [weak panel] in
            if let icon = await mac.icon(question.place) { panel?.icon = NSImage(cgImage: icon, size: .zero) }
        }
        if let room = mac.place() { panel.place(in: room) }
        mac.show(panel)
        shown = mac.clock()
        look()
        mac.say(panel, ([question.title] + question.sentences).joined(separator: " "))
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

    /// Whether it is seen now, and for how long.
    func look() {
        guard let panel else { return }
        let isCovered = mac.isCovered(panel)
        if isCovered || !mac.isSeen(panel) { seen = nil } else if seen == nil { seen = mac.clock() }
        // Not in the first moment: macOS may not have put it in front yet.
        let isTold = isCovered && mac.clock() - shown >= Self.wait
        if isTold, !panel.isCovered { mac.say(panel, AppAskWords.covered) }
        panel.isCovered = isTold
        panel.hasStood = seen.map { mac.clock() - $0 >= Self.wait } ?? false
    }

    /// So new that a click may have been meant for the question before it: not even a No.
    private var isNew: Bool { mac.clock() - shown < Self.wait }

    /// `panel`: the one that was pressed. One that is gone answers nothing: a button held down while its question ends is let go later.
    private func answer(_ answer: AppAsk.Answer, of panel: AppAskPanel) {
        guard panel === self.panel, !panel.isAnswering else { return }
        if answer == .no, isNew { return }
        if answer != .no {
            look()
            guard panel.mayAllow, answer == .thisSession || panel.question.mayKeep else { return }
        }
        end(panel, answer)
    }

    private func end(_ panel: AppAskPanel, _ answer: AppAsk.Answer) {
        let question = panel.question, isOwnBuild = panel.isBoxTicked && question.ownBuildBox != nil
        panel.isAnswering = true
        if answer == .no { gone(question.id) }
        Task {
            switch await send(question.id, answer, isOwnBuild) {
            case .over(let why):
                gone(question.id)
                if let why { mac.tell(AppAskWords.name(question.app), why) }
            case .open:
                gone(question.id)
                ask(question)
            }
        }
    }

    /// The red button asks this first.
    func windowShouldClose(_ sender: NSWindow) -> Bool { sender !== panel || !isNew }

    func windowWillClose(_ note: Notification) {
        guard let panel, note.object as? NSWindow === panel, !panel.isAnswering else { return }
        end(panel, .no)
    }
}

/// What the windows that ask about an agent have in common (#3632): the keyboard, the ground and the place.
/// Takes the keyboard only after the person clicked into it, and never makes Prosper the active program.
class AskPanel: NSPanel {
    var takeKeyboard: () -> Void = {}
    private var isClicked = false
    /// Only while a Tab moves the focus: no click and no window gives it to a button.
    fileprivate var isTabbing = false
    /// All that `label` made, in the order of reading.
    var texts: [NSTextField] = []

    /// In the order of reading, for Tab and VoiceOver.
    var controls: [NSButton] { [] }
    /// Escape.
    func refuse() {}

    init(title: String) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                   styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: true)
        self.title = title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        hidesOnDeactivate = false
        animationBehavior = .none
        // Just below the menus a person opens: over it lies little that is harmless.
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    // MARK: the keyboard

    override var canBecomeKey: Bool { isClicked }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        isClicked = false
        makeFirstResponder(nil)
    }
    override func cancelOperation(_: Any?) { refuse() }

    override func sendEvent(_ event: NSEvent) {
        if !take(event) { super.sendEvent(event) }
    }

    /// Whether the event ends here.
    func take(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            isClicked = true
            if !isKeyWindow { takeKeyboard() }
            return false
        case .keyDown:
            switch event.keyCode {
            case 36, 76: return true   // Return and Enter answer nothing, wherever the focus is
            case 53: refuse()
            case 48: tab(back: event.modifierFlags.contains(.shift))
            case 49: if !event.isARepeat { (firstResponder as? AppAskControl)?.performClick(nil) }   // one held down since before the focus came is none
            default: return false
            }
            return true
        default: return false
        }
    }

    private func tab(back: Bool) {
        let all = controls.filter(\.isEnabled)
        guard !all.isEmpty else { return }
        let at = all.firstIndex { $0 === firstResponder }
        let to = back ? (at ?? 0) - 1 : (at ?? -1) + 1
        isTabbing = true
        makeFirstResponder(all[(to + all.count) % all.count])
        isTabbing = false
    }

    // MARK: the look

    func column(_ views: [NSView], _ spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        (stack.orientation, stack.alignment, stack.spacing) = (.vertical, .leading, spacing)
        return stack
    }

    /// Names in it are not ours: they start at the left, break anywhere and take so many lines at most.
    func label(_ text: String, _ width: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight = .regular, quiet: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size * ThemeRuntime.scale, weight: weight)
        label.textColor = NSColor(quiet ? Neon.textSecondary : Neon.textPrimary)
        label.isSelectable = false
        label.baseWritingDirection = .leftToRight
        label.alignment = .left
        label.maximumNumberOfLines = 6
        label.cell?.truncatesLastVisibleLine = true
        label.toolTip = text
        label.preferredMaxLayoutWidth = width
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        texts.append(label)
        return label
    }

    /// The whole window; its upper left corner stays where it is.
    func fill(_ all: NSStackView, room: CGFloat) {
        let scale = ThemeRuntime.scale, margin = 20 * scale
        all.edgeInsets = NSEdgeInsets(top: 34 * scale, left: margin, bottom: margin, right: margin)
        all.translatesAutoresizingMaskIntoConstraints = false
        let ground = AppAskGround()
        ground.addSubview(all)
        NSLayoutConstraint.activate([
            all.leadingAnchor.constraint(equalTo: ground.leadingAnchor), all.trailingAnchor.constraint(equalTo: ground.trailingAnchor),
            all.topAnchor.constraint(equalTo: ground.topAnchor), all.bottomAnchor.constraint(equalTo: ground.bottomAnchor),
            all.widthAnchor.constraint(equalToConstant: room + 2 * margin),
        ])
        let corner = NSPoint(x: frame.minX, y: frame.maxY)
        contentView = ground
        setContentSize(all.fittingSize)
        setFrameTopLeftPoint(corner)
        backgroundColor = NSColor(Neon.bgTop)
    }

    /// In the middle, somewhat above it, and with its buttons on the screen.
    func place(in room: NSRect) {
        let y = room.minY + (room.height - frame.height) * 2 / 3
        setFrameOrigin(NSPoint(x: (room.midX - frame.width / 2).rounded(), y: max(room.minY, y).rounded()))
    }
}

final class AppAskPanel: AskPanel {
    let question: AppAsk
    var onAnswer: (AppAsk.Answer) -> Void = { _ in }

    var isCovered = false { didSet { if isCovered != oldValue { paint() } } }
    var hasStood = false { didSet { if hasStood != oldValue { paint() } } }
    var isAnswering = false { didSet { paint() } }
    var isBoxTicked: Bool { box.map { $0.state == .on } ?? true }
    var mayAllow: Bool { hasStood && !isAnswering && isBoxTicked }

    private(set) var no = AppAskButton(), session = AppAskButton(), always: AppAskButton?, box: AppAskBox?
    /// Its line is kept free, so that nothing jumps under the person's hand.
    private(set) var cover = NSTextField(labelWithString: "")
    /// The general picture until the app's own has come; it takes the same room.
    var icon = AppAskIcon.general { didSet { picture.image = icon } }
    private(set) var picture = NSImageView()

    override var controls: [NSButton] { [box, no, session, always].compactMap { $0 } }
    override func refuse() { onAnswer(.no) }

    init(_ question: AppAsk) {
        self.question = question
        super.init(title: "Prosper asks: \(AppAskWords.name(question.app))")
        build()
    }

    /// Again for a new theme or size; what was ticked stays.
    func build() {
        let wasTicked = box?.state == .on, scale = ThemeRuntime.scale
        let room = 460 * scale, side = 48 * scale
        texts = []
        picture = NSImageView(image: icon)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.contentTintColor = NSColor(Neon.textSecondary)
        picture.setAccessibilityElement(false)

        let names = room - side - 12 * scale
        // Never cut as a whole: its names are, each to its own lines, so that a session's name leaves the app's to be read.
        let heading = label(AppAskWords.title(question, width: names - 6 * scale, .systemFont(ofSize: 15 * scale, weight: .bold)), names, 15, .bold)
        (heading.maximumNumberOfLines, heading.toolTip) = (0, question.title)
        let head = column([heading, label(AppAskWords.maker(question.maker), names, 12, .medium, quiet: true)], 4 * scale)
        let top = NSStackView(views: [picture, head])
        (top.alignment, top.spacing) = (.top, 12 * scale)
        let lines = question.sentences.map { text -> NSView in
            guard question.warnings.contains(text) else { return label(text, room, 13, quiet: text == question.sentences.last) }
            let sign = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) ?? NSImage())
            sign.contentTintColor = NSColor(Neon.magenta)
            sign.setAccessibilityElement(false)
            sign.widthAnchor.constraint(equalToConstant: 16 * scale).isActive = true
            let row = NSStackView(views: [sign, label(text, room - 24 * scale, 13, .semibold)])
            (row.alignment, row.spacing) = (.firstBaseline, 8 * scale)
            return row
        }

        box = question.ownBuildBox.map { AppAskBox($0, isOn: wasTicked) }
        box?.onPress = { [weak self] in self?.paint() }
        box?.widthAnchor.constraint(lessThanOrEqualToConstant: room).isActive = true
        no = AppAskButton(AppAskWords.no) { [weak self] in self?.onAnswer(.no) }
        session = AppAskButton(AppAskWords.session) { [weak self] in self?.onAnswer(.thisSession) }
        always = question.mayKeep ? AppAskButton(AppAskWords.always) { [weak self] in self?.onAnswer(.always) } : nil

        cover = NSTextField(labelWithString: "")
        cover.font = .systemFont(ofSize: 12 * scale, weight: .medium)
        cover.textColor = NSColor(Neon.textPrimary)
        cover.lineBreakMode = .byTruncatingTail
        let buttons = NSStackView(views: [no, session, always].compactMap { $0 })
        buttons.spacing = 10 * scale
        let bottom = NSStackView()
        bottom.addView(buttons, in: .trailing)

        let all = column([top] + lines + [box, cover, bottom].compactMap { $0 }, 9 * scale)
        all.setCustomSpacing(16 * scale, after: top)
        NSLayoutConstraint.activate([
            picture.widthAnchor.constraint(equalToConstant: side), picture.heightAnchor.constraint(equalToConstant: side),
            cover.widthAnchor.constraint(equalToConstant: room), cover.heightAnchor.constraint(equalToConstant: 17 * scale),
            bottom.widthAnchor.constraint(equalToConstant: room),
        ])
        fill(all, room: room)
        paint()
    }

    private func paint() {
        for yes in [session, always].compactMap({ $0 }) { yes.isEnabled = mayAllow }
        cover.stringValue = isCovered ? AppAskWords.covered : ""
        cover.setAccessibilityElement(isCovered)
        cover.cell?.setAccessibilityElement(isCovered)
        contentView?.setAccessibilityChildrenInNavigationOrder(texts + [box, isCovered ? cover : nil].compactMap { $0 } + [no, session, always].compactMap { $0 })
    }
}

private final class AppAskGround: NSView {
    override func draw(_: NSRect) {
        NSGradient(starting: NSColor(Neon.bgTop), ending: NSColor(Neon.bgBottom))?.draw(in: bounds, angle: -90)
    }
}

/// Takes the focus by a Tab alone, whatever macOS' setting for that is: Space after a click must not press it.
class AppAskControl: NSButton {
    var onPress: () -> Void = {}
    private var mayFocus: Bool { isEnabled && (window as? AskPanel)?.isTabbing == true }
    override var acceptsFirstResponder: Bool { mayFocus }
    override var canBecomeKeyView: Bool { mayFocus }
    override func becomeFirstResponder() -> Bool { mayFocus && super.becomeFirstResponder() }
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    fileprivate func name(_ text: String, _ color: NSColor, _ font: NSFont) {
        title = text
        attributedTitle = NSAttributedString(string: text, attributes: [.foregroundColor: color, .font: font])
        setAccessibilityLabel(text)
        target = self
        action = #selector(press)
    }
    @objc private func press() { onPress() }
}

final class AppAskButton: AppAskControl {
    convenience init(_ text: String, _ onPress: @escaping () -> Void) {
        self.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        name(text, NSColor(Neon.blue), .systemFont(ofSize: 12 * ThemeRuntime.scale, weight: .semibold))
        self.onPress = onPress
    }

    override var intrinsicContentSize: NSSize {
        let text = attributedTitle.size()
        return NSSize(width: (text.width + 28 * ThemeRuntime.scale).rounded(.up), height: (text.height + 14 * ThemeRuntime.scale).rounded(.up))
    }
    private var shape: NSBezierPath {
        let round = 8 * ThemeRuntime.scale
        return NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: round, yRadius: round)
    }
    override func draw(_: NSRect) {
        let accent = NSColor(Neon.blue), strength = isEnabled ? 1 : 0.35
        accent.withAlphaComponent((isHighlighted ? 0.30 : 0.12) * strength).setFill()
        shape.fill()
        accent.withAlphaComponent(0.55 * strength).setStroke()
        shape.stroke()
        let text = NSMutableAttributedString(attributedString: attributedTitle), size = text.size()
        text.addAttribute(.foregroundColor, value: accent.withAlphaComponent(strength), range: NSRange(location: 0, length: text.length))
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { shape.fill() }
}

final class AppAskBox: AppAskControl {
    convenience init(_ text: String, isOn: Bool) {
        self.init(frame: .zero)
        setButtonType(.switch)
        name(text, NSColor(Neon.textPrimary), .systemFont(ofSize: 13 * ThemeRuntime.scale))
        lineBreakMode = .byTruncatingTail
        state = isOn ? .on : .off
    }
}

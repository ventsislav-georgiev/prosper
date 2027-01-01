import AppKit
import ProcessMemoryCore

/// #3434: the box that holds a value, and which way it may still go. It shows what the tool said: a press changes nothing in it.
final class KeptHoldCell: NSView {
    let box = NSButton(checkboxWithTitle: "", target: nil, action: nil), way = NSButton(title: "", target: nil, action: nil)
    var onSwitch: (() -> Void)?, onWays: (() -> Void)?
    private var content: KeptHoldContent?, generation: Int?, ink: NSColor?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        box.allowsMixedState = true
        box.setAccessibilityLabel("Hold")
        (box.target, box.action, way.target, way.action) = (self, #selector(press), self, #selector(openWays))
        way.isBordered = false
        way.setAccessibilityLabel("Which way it may go")
        for view in [box, way] {
            view.isHidden = true
            addSubview(view)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    @objc private func press() {
        fill()      // AppKit has ticked it already
        onSwitch?()
    }
    @objc private func openWays() { onWays?() }

    func show(_ new: KeptHoldContent?, _ look: ProcessTableLook, _ paint: ProcessRowPaint?) {
        let ink = paint?.text ?? look.text
        guard new != content || generation != look.generation || ink != self.ink else { return }
        (content, generation, self.ink) = (new, look.generation, ink)
        way.font = look.font
        fill()
    }

    private func fill() {
        box.isHidden = content == nil
        way.isHidden = content?.isGroup == true || content?.way == nil && content?.isLost != true
        guard let content else { return }
        box.state = content.isOnItsWay || content.isPart ? .mixed : content.way == nil ? .off : .on
        box.isEnabled = content.isOn
        way.isEnabled = content.isOn
        // Never by a colour alone.
        way.attributedTitle = NSAttributedString(string: content.way?.mark ?? "!", attributes: [.font: way.font ?? .systemFont(ofSize: 12), .foregroundColor: ink ?? .textColor])
        for view in [self, box, way] { view.toolTip = content.hint }
        // #3527
        box.setAccessibilityLabel("Hold" + (content.rows.map { ", with \($0)" } ?? ""))
        box.setAccessibilityHelp(content.hint)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let size = box.intrinsicContentSize, gap = sz(6)
        box.frame = NSRect(x: gap, y: ((bounds.height - size.height) / 2).rounded(), width: ceil(size.width) + 1, height: size.height)
        way.frame = NSRect(x: box.frame.maxX + sz(2), y: 0, width: sz(22), height: bounds.height)
    }
}

/// #3434: one value for several rows, or an amount for each. It writes nothing itself.
final class KeptValueWindow: NSWindow {
    enum Act: Int, CaseIterable {
        case set, add, takeAway
        var title: String {
            switch self {
            case .set: "Set to"
            case .add: "Add"
            case .takeAway: "Take away"
            }
        }
        /// As it can be typed in a row too.
        func text(_ typed: String) -> String {
            switch self {
            case .set: typed
            case .add: "+" + typed
            case .takeAway: "+-" + typed
            }
        }
    }

    let choice = NSPopUpButton(frame: .zero, pullsDown: false), field = NSTextField(string: "")
    private let run: (String) -> Void

    static let noAdding = "Only numbers can be added to or taken from."
    static let noAddingToText = noAdding + " At least one of these values is a text or bytes."

    /// `below`: #3527: those of them that are not chosen themselves.
    /// `kinds`: of the rows; #3590: of texts and bytes another hint. #3625: with one of them nothing is added or taken away, also not from the numbers.
    init(count: Int, below: Int = 0, kinds: Set<KeptKind> = [], locale: Locale, run: @escaping (String) -> Void) {
        self.run = run
        let room = kinds.contains(where: \.hasRoom), calculates = kinds.isEmpty || kinds.contains(where: \.calculates), adds = calculates && !room, more: CGFloat = room && calculates ? 34 : 0
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 160 + more), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        title = "Change Value"
        let head = NSTextField(labelWithString: Self.head(count, below, locale)), hint = NSTextField(wrappingLabelWithString: [calculates ? KeptWords.changeHint : nil, room ? KeptWords.textHint : nil].compactMap { $0 }.joined(separator: " "))
        choice.addItems(withTitles: Act.allCases.map(\.title))
        choice.setAccessibilityLabel("What to do with each value")
        choice.isEnabled = adds
        // #3625: of a text or bytes "+5" would be the new text.
        choice.toolTip = adds ? nil : room ? Self.noAddingToText : Self.noAdding
        choice.setAccessibilityHelp(choice.toolTip)
        field.setAccessibilityLabel("Value")
        (field.target, field.action) = (self, #selector(take))
        (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(leave)), ok = NSButton(title: "Change", target: self, action: #selector(take))
        cancel.keyEquivalent = "\u{1B}"
        ok.keyEquivalent = "\r"
        let content = NSView()
        for (view, frame) in [(head, NSRect(x: 20, y: 128 + more, width: 360, height: 18)), (choice, NSRect(x: 17, y: 94 + more, width: 126, height: 26)),
                              (field, NSRect(x: 150, y: 96 + more, width: 230, height: 24)), (hint, NSRect(x: 20, y: 52, width: 360, height: 34 + more)),
                              (cancel, NSRect(x: 200, y: 14, width: 90, height: 30)), (ok, NSRect(x: 292, y: 14, width: 90, height: 30))] as [(NSView, NSRect)] {
            view.frame = frame
            content.addSubview(view)
        }
        contentView = content
        initialFirstResponder = field
    }

    static func head(_ count: Int, _ below: Int, _ locale: Locale) -> String {
        "Change \(count.formatted(.number.locale(locale))) value\(count == 1 ? "" : "s")" + (below == 0 ? "" : below == 1 ? ", 1 of them in a row below" : ", \(below.formatted(.number.locale(locale))) of them in rows below")
    }

    @objc func take() {
        guard !field.stringValue.allSatisfy(\.isWhitespace) else { return }
        let text = (Act(rawValue: choice.indexOfSelectedItem) ?? .set).text(field.stringValue)
        leave()
        run(text)
    }

    @objc func leave() { if let sheetParent { sheetParent.endSheet(self) } else { orderOut(nil) } }
}

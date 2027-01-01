import AppKit
import ProcessMemoryCore

/// #3508: a sheet for one row whose value has turned out to lie elsewhere, and for what moves with it. It says how many rows move and by
/// how much while the person types, stays open when it cannot be done, and is one act.
final class KeptMoveWindow: NSWindow, NSTextFieldDelegate {
    static let item = "This Value Is Really At\u{2026}", notFixed = "Only a row with an address, or a distance in a file of the program, can be moved by this"

    let address = NSTextField(string: ""), outcome = NSTextField(wrappingLabelWithString: "")
    let ok = NSButton(title: "OK", target: nil, action: nil)
    private(set) var ways: [NSButton] = []
    private let id: KeptID, chosen: Set<KeptID>
    private weak var model: KeptTableModel?

    static func title(_ choice: KeptMoveChoice) -> String {
        switch choice {
        case .one: "Only this row"
        case .chosen: "The chosen rows"
        case .near: "All rows in the same file or block"
        }
    }

    init(_ id: KeptID, chosen: Set<KeptID>, in model: KeptTableModel) {
        (self.id, self.chosen, self.model) = (id, chosen, model)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        title = "Move to Another Address"
        let row = model.list[id], place = row?.data.map { PlaceText.whole($0.place) } ?? "", isLed = row?.data?.path != nil
        let head = NSTextField(labelWithString: KeptTableWords.clean("\(row.map(KeptWords.name) ?? "") \u{2014} \(isLed ? "its first pointer" : "the value") is at \(place) in the list"))
        head.lineBreakMode = .byTruncatingMiddle
        let name = NSTextField(labelWithString: "Really at:"), hint = NSTextField(wrappingLabelWithString: PlaceWords.hint)
        address.stringValue = place
        address.setAccessibilityLabel("The address where it really is")
        address.delegate = self
        for (n, choice) in KeptMoveChoice.allCases.enumerated() {
            let button = NSButton(radioButtonWithTitle: Self.title(choice), target: self, action: #selector(choose))
            button.tag = n
            button.state = choice == .one ? .on : .off
            ways.append(button)
        }
        ways.last?.toolTip = "For a plain address those within 16 MB of it"
        if chosen.union([id]).count < 2, ways.indices.contains(1) { ways[1].isEnabled = false }
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(leave))
        (ok.target, ok.action, ok.keyEquivalent, cancel.keyEquivalent) = (self, #selector(take), "\r", "\u{1B}")
        let content = NSView()
        for (view, frame) in [(head, NSRect(x: 20, y: 266, width: 440, height: 18)), (hint, NSRect(x: 20, y: 192, width: 440, height: 68)),
                              (name, NSRect(x: 20, y: 164, width: 76, height: 18)), (address, NSRect(x: 100, y: 161, width: 360, height: 24)),
                              (ways[0], NSRect(x: 20, y: 130, width: 440, height: 20)), (ways[1], NSRect(x: 20, y: 108, width: 440, height: 20)),
                              (ways[2], NSRect(x: 20, y: 86, width: 440, height: 20)), (outcome, NSRect(x: 20, y: 46, width: 440, height: 34)),
                              (cancel, NSRect(x: 280, y: 10, width: 90, height: 30)), (ok, NSRect(x: 372, y: 10, width: 90, height: 30))] as [(NSView, NSRect)] {
            view.frame = frame
            content.addSubview(view)
        }
        contentView = content
        initialFirstResponder = address
        _ = look()
    }

    private var choice: KeptMoveChoice { zip(ways, KeptMoveChoice.allCases).first { $0.0.state == .on }?.1 ?? .one }

    /// What OK would do now. Nil: nothing, and the line above the buttons says why.
    private func look() -> KeptShift? {
        guard let model else { return nil }
        func say(_ text: String, isFault: Bool) {
            outcome.textColor = isFault ? .systemRed : .labelColor
            if outcome.stringValue != text { outcome.stringValue = text }
        }
        let place: KeptPlace
        do throws(PlaceRefusal) { place = try model.list.read(address.stringValue, for: [id]).place } catch {
            say(PlaceWords.refusal(error.reason, locale: model.locale), isFault: true)
            return nil
        }
        do throws(KeptMoveFault) {
            let shift = try model.list.moving(id, to: place, choice, chosen: chosen)
            say(KeptWords.moving(shift, locale: model.locale), isFault: false)
            return shift
        } catch {
            say(KeptWords.moving(error) { KeptTableWords.clean(model.list[$0].map(KeptWords.name) ?? "") }, isFault: error != .samePlace)
            return nil
        }
    }

    func controlTextDidChange(_ notification: Notification) { _ = look() }

    @objc func choose(_ sender: NSButton) {
        for way in ways { way.state = way === sender ? .on : .off }
        _ = look()
    }

    @objc func take() {
        guard let model else { return leave() }
        guard let shift = look() else {
            makeFirstResponder(address)
            return
        }
        guard model.move(shift) else {
            (outcome.stringValue, outcome.textColor) = (model.problem ?? "", .systemRed)
            return
        }
        leave()
    }

    @objc func leave() { if let sheetParent { sheetParent.endSheet(self) } else { orderOut(nil) } }
}

extension KeptTableController {
    func moveRows(_ id: KeptID, chosen: Set<KeptID>) {
        guard model.list.isFixed(id), let window = outline.window else { return }
        present(KeptMoveWindow(id, chosen: chosen, in: model), window)
    }
}

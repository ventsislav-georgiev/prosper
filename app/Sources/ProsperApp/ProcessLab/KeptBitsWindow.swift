import AppKit
import ProcessMemoryCore

/// #3457: a sheet that asks which bits a row has: the first one in the byte at its address, and how many. It stays open and says
/// what is wrong until both can be taken.
final class KeptBitsWindow: NSWindow {
    nonisolated static let item = "Bits\u{2026}"
    let first = NSTextField(string: ""), count = NSTextField(string: ""), fault = NSTextField(wrappingLabelWithString: "")
    private let save: (KeptBits) -> Void

    init(_ now: KeptBits?, save: @escaping (KeptBits) -> Void) {
        self.save = save
        super.init(contentRect: NSRect(x: 0, y: 0, width: 340, height: 196), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        title = "Bits"
        let hint = NSTextField(wrappingLabelWithString: "Bit 0 is the lowest one of the byte at the address. The bits go on in the bytes behind it.")
        let firstName = NSTextField(labelWithString: "First bit, 0 to 7:"), countName = NSTextField(labelWithString: "How many, 1 to 64:")
        first.stringValue = "\(now?.first ?? 0)"
        count.stringValue = "\(now?.count ?? 1)"
        first.setAccessibilityLabel("First bit, 0 to 7")
        count.setAccessibilityLabel("How many bits, 1 to 64")
        fault.textColor = .systemRed
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(leave)), ok = NSButton(title: "Save", target: self, action: #selector(take))
        cancel.keyEquivalent = "\u{1B}"
        ok.keyEquivalent = "\r"
        let content = NSView()
        for (view, frame) in [(hint, NSRect(x: 20, y: 146, width: 300, height: 34)), (firstName, NSRect(x: 20, y: 114, width: 160, height: 18)),
                              (first, NSRect(x: 190, y: 111, width: 60, height: 24)), (countName, NSRect(x: 20, y: 84, width: 160, height: 18)),
                              (count, NSRect(x: 190, y: 81, width: 60, height: 24)), (fault, NSRect(x: 20, y: 48, width: 300, height: 30)),
                              (cancel, NSRect(x: 140, y: 12, width: 90, height: 30)), (ok, NSRect(x: 232, y: 12, width: 90, height: 30))] as [(NSView, NSRect)] {
            view.frame = frame
            content.addSubview(view)
        }
        contentView = content
        initialFirstResponder = first
        first.nextKeyView = count
        count.nextKeyView = first
    }

    @objc func take() {
        func number(_ field: NSTextField) -> Int? { Int(field.stringValue.trimmingCharacters(in: .whitespaces)) }
        guard let first = number(first), KeptBits(first: first, count: 1) != nil else { return fault.stringValue = "The first bit is a number from 0 to 7." }
        guard let count = number(count), let bits = KeptBits(first: first, count: count) else { return fault.stringValue = "There can be 1 to 64 bits." }
        save(bits)
        leave()
    }

    @objc private func leave() { if let sheetParent { sheetParent.endSheet(self) } else { orderOut(nil) } }
}

extension KeptTableController {
    func editBits(_ ids: Set<KeptID>) {
        guard let window = outline.window else { return }
        present(bitsSheet(ids), window)
    }

    /// Begins with the bits that all of these rows have.
    func bitsSheet(_ ids: Set<KeptID>) -> KeptBitsWindow {
        let kinds = Set(ids.compactMap { model.list[$0]?.data?.kind }), only = kinds.count == 1 ? kinds.first : nil
        let now: KeptBits? = if case .bits(let bits)? = only { bits } else { nil }
        return KeptBitsWindow(now) { [weak model] in model?.setKind(ids, .bits($0)) }
    }
}

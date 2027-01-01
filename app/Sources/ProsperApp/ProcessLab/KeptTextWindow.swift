import AppKit
import ProcessMemoryCore

/// #3590: a sheet that makes rows a text or a row of bytes: the form of the letters, how many bytes, whether a zero ends it, and what
/// stands there now read so. It looks once for each change of these, and never by itself.
final class KeptTextWindow: NSWindow, NSTextFieldDelegate {
    enum What {
        case text, bytes
        var title: String { self == .text ? "Text" : "Bytes" }
        var item: String { title + "\u{2026}" }
    }
    /// One look at the memory.
    enum Seen: Equatable, Sendable { case bytes([UInt8]), unreadable, gone }

    /// As many are looked at, however long the row is: the line shows no more.
    nonisolated static let mostSeen = 256
    nonisolated static let usualText = 32, usualBytes = 16

    let form = NSPopUpButton(frame: .zero, pullsDown: false), length = NSTextField(string: "")
    let ends = NSButton(checkboxWithTitle: "Ends at a zero", target: nil, action: nil)
    let now = NSTextField(wrappingLabelWithString: ""), fault = NSTextField(wrappingLabelWithString: "")
    private(set) var looking: Task<Void, Never>?
    private let what: What, count: Int, locale: Locale, look: @MainActor (Int) async -> Seen, save: (KeptKind) -> Void

    /// `from`: the kind that all `count` rows have; nil: they differ. `look` reads at the first of them.
    init(_ what: What, from: KeptKind?, count: Int, locale: Locale, look: @escaping @MainActor (Int) async -> Seen, save: @escaping (KeptKind) -> Void) {
        (self.what, self.count, self.locale, self.look, self.save) = (what, count, locale, look, save)
        let isText = what == .text, high: CGFloat = isText ? 268 : 200
        super.init(contentRect: NSRect(x: 0, y: 0, width: 360, height: high), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        title = what.title
        form.addItems(withTitles: TextForm.allCases.map(Self.name))
        var size = isText ? Self.usualText : Self.usualBytes
        ends.state = .on
        switch from {
        case .text(let own, let length, let isEnded)?:
            form.selectItem(at: TextForm.allCases.firstIndex(of: own) ?? 0)
            (size, ends.state) = (length.bytes, isEnded ? .on : .off)
        case .bytes(let length)?: size = length.bytes
        // Whoever makes bytes of a number wants those of the number.
        case .number?, .ownType?, .bits?: if !isText, let from { size = from.size }
        case nil: break
        }
        length.stringValue = "\(size)"
        length.delegate = self
        (form.target, form.action) = (self, #selector(lookAgain))
        (ends.target, ends.action) = (self, #selector(lookAgain))
        form.setAccessibilityLabel("Form of the letters")
        length.setAccessibilityLabel("Length in bytes")
        now.setAccessibilityLabel("What stands there now")
        now.maximumNumberOfLines = 2
        now.cell?.truncatesLastVisibleLine = true
        fault.textColor = .systemRed
        let hint = NSTextField(wrappingLabelWithString: isText ? "A plain letter takes 1 byte in UTF-8 and 2 bytes in UTF-16." : "The row shows its bytes as they are, two digits for each.")
        let formName = NSTextField(labelWithString: "Letters:"), lengthName = NSTextField(labelWithString: "Length in bytes:")
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(leave)), ok = NSButton(title: "Save", target: self, action: #selector(take))
        cancel.keyEquivalent = "\u{1B}"
        ok.keyEquivalent = "\r"
        let content = NSView()
        var all: [(NSView, NSRect)] = [
            (hint, NSRect(x: 20, y: high - 50, width: 320, height: 34)),
            (lengthName, NSRect(x: 20, y: 124, width: 130, height: 18)), (length, NSRect(x: 156, y: 121, width: 80, height: 24)),
            (now, NSRect(x: 20, y: 80, width: 320, height: 34)), (fault, NSRect(x: 20, y: 46, width: 320, height: 30)),
            (cancel, NSRect(x: 160, y: 12, width: 90, height: 30)), (ok, NSRect(x: 252, y: 12, width: 90, height: 30)),
        ]
        if isText {
            // The length below the form, and the zero below the length.
            all[1].1.origin.y = 156
            all[2].1.origin.y = 153
            all += [(formName, NSRect(x: 20, y: 190, width: 130, height: 18)), (form, NSRect(x: 153, y: 185, width: 190, height: 26)),
                    (ends, NSRect(x: 156, y: 124, width: 184, height: 20))]
        }
        for (view, frame) in all {
            view.frame = frame
            content.addSubview(view)
        }
        contentView = content
        initialFirstResponder = length
        lookAgain()
    }

    static func name(_ form: TextForm) -> String {
        switch form {
        case .utf8: "UTF-8"
        case .utf16: "UTF-16"
        }
    }

    /// As it is chosen now; nil: the length is none.
    var kind: KeptKind? {
        guard let size = KeptLength(typed: length.stringValue) else { return nil }
        guard what == .text else { return .bytes(size) }
        let forms = TextForm.allCases, at = form.indexOfSelectedItem
        return .text(forms.indices.contains(at) ? forms[at] : .utf8, size, isEnded: ends.state == .on)
    }

    func controlTextDidChange(_ notification: Notification) { lookAgain() }

    @objc private func lookAgain() {
        looking?.cancel()
        looking = nil
        guard let kind else {
            now.stringValue = ""
            fault.stringValue = length.stringValue.isEmpty ? "" : KeptWords.length(locale)
            return
        }
        fault.stringValue = ""
        let part = kind.first(Self.mostSeen)
        looking = Task { [weak self, look] in
            let seen = await look(part.size)
            // Another length was typed meanwhile, or the sheet is closed.
            guard !Task.isCancelled else { return }
            self?.show(seen, part, isAll: part == kind)
        }
    }

    private func show(_ seen: Seen, _ part: KeptKind, isAll: Bool) {
        let start = count > 1 ? "In the first row now: " : "There now: "
        switch seen {
        case .gone: now.stringValue = KeptTableWords.gone
        case .unreadable: now.stringValue = start + "it cannot be read."
        case .bytes(let bytes):
            guard let text = KeptValue.text(bytes, kind: part, show: .usual, locale: locale) else { return now.stringValue = start + "it cannot be read." }
            let shown = KeptTableWords.clean(text), end = isAll ? "" : "\u{2026}"
            now.stringValue = text.isEmpty ? start + "no letters." : start + (what == .text ? "\u{201C}\(shown)\(end)\u{201D}" : shown + end)
        }
        now.toolTip = now.stringValue
    }

    @objc func take() {
        guard let kind else { return fault.stringValue = KeptWords.length(locale) }
        save(kind)
        leave()
    }

    @objc func leave() {
        looking?.cancel()
        if let sheetParent { sheetParent.endSheet(self) } else { orderOut(nil) }
    }
}

// Bytes of another program.
extension KeptTextWindow.Seen: SizesOnly {
    var sizes: String { if case .bytes(let bytes) = self { "\(bytes.count) bytes" } else { "nothing" } }
}

extension KeptLength {
    /// Nil: no number, or none that a row can have.
    init?(typed text: String) {
        guard let count = Int(text.trimmingCharacters(in: .whitespaces)) else { return nil }
        self.init(count)
    }
}

extension KeptKind {
    /// Its first bytes, as the same kind.
    func first(_ most: Int) -> KeptKind {
        guard size > most, let length = KeptLength(most) else { return self }
        return switch self {
        case .text(let form, _, let isEnded): .text(form, length, isEnded: isEnded)
        case .bytes: .bytes(length)
        case .number, .bits, .ownType: self
        }
    }
}

extension KeptTableController {
    func editText(_ ids: Set<KeptID>, _ what: KeptTextWindow.What) {
        guard let window = outline.window else { return }
        present(textSheet(ids, what), window)
    }

    /// Begins with what all of these rows have.
    func textSheet(_ ids: Set<KeptID>, _ what: KeptTextWindow.What) -> KeptTextWindow {
        let rows = ids.filter { model.list[$0]?.data != nil }, kinds = Set(rows.compactMap { model.list[$0]?.data?.kind })
        let first = shown.first(where: rows.contains) ?? rows.first
        return KeptTextWindow(what, from: kinds.count == 1 ? kinds.first : nil, count: rows.count, locale: model.locale,
                              look: { [weak model] in await model?.look(at: first, $0) ?? .gone }) { [weak model] in model?.setKind(ids, $0) }
    }
}

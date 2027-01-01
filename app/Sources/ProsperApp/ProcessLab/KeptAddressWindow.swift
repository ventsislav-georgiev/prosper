import AppKit
import ProcessMemoryCore

/// #3488: a sheet for the address of one row, and for the pointers from there to its value. It stays open and says what is wrong until
/// all of it can be taken, and then it is one act. Beside each step stands where it leads now, as the list last followed it.
final class KeptAddressWindow: NSWindow, NSTextFieldDelegate {
    static let item = "Change Address\u{2026}", follow = "Follow Pointers", gone = "This row is not in the list any more."

    @MainActor final class Step {
        let name = NSTextField(labelWithString: ""), field = NSTextField(string: ""), leads = NSTextField(labelWithString: "")
    }
    private final class Page: NSView { override var isFlipped: Bool { true } }

    let address = NSTextField(string: ""), follows = NSButton(checkboxWithTitle: KeptAddressWindow.follow, target: nil, action: nil)
    let addStep = NSButton(title: "Add Step", target: nil, action: nil), removeStep = NSButton(title: "Remove Step", target: nil, action: nil)
    let fault = NSTextField(wrappingLabelWithString: ""), scroll = NSScrollView()
    private(set) var steps: [Step] = []
    private let page = Page(), id: KeptID
    private weak var model: KeptTableModel?
    private static let high: CGFloat = 28, wide: CGFloat = 440

    init(_ id: KeptID, in model: KeptTableModel) {
        (self.id, self.model) = (id, model)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 436), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        title = "Change Address"
        let data = model.list[id]?.data, hint = NSTextField(wrappingLabelWithString: PlaceWords.hint), name = NSTextField(labelWithString: "Address:")
        address.stringValue = data.map { PlaceText.whole($0.place) } ?? ""
        address.setAccessibilityLabel("Address")
        address.delegate = self
        follows.state = data?.path == nil ? .off : .on
        follows.toolTip = "At the address lies a pointer. Each step is added to where a pointer leads; the last one gives the place of the value."
        (follows.target, follows.action) = (self, #selector(switchFollows))
        (addStep.target, addStep.action) = (self, #selector(add))
        (removeStep.target, removeStep.action) = (self, #selector(removeLast))
        fault.textColor = .systemRed
        scroll.documentView = page
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(leave)), ok = NSButton(title: "Save", target: self, action: #selector(take))
        cancel.keyEquivalent = "\u{1B}"
        ok.keyEquivalent = "\r"
        let content = NSView()
        for (view, frame) in [(hint, NSRect(x: 20, y: 352, width: 440, height: 68)), (name, NSRect(x: 20, y: 324, width: 64, height: 18)),
                              (address, NSRect(x: 90, y: 321, width: 370, height: 24)), (follows, NSRect(x: 20, y: 290, width: 440, height: 22)),
                              (scroll, NSRect(x: 20, y: 114, width: Self.wide, height: 6 * Self.high + 2)),
                              (addStep, NSRect(x: 14, y: 78, width: 110, height: 30)), (removeStep, NSRect(x: 126, y: 78, width: 130, height: 30)),
                              (fault, NSRect(x: 20, y: 44, width: 440, height: 32)),
                              (cancel, NSRect(x: 280, y: 10, width: 90, height: 30)), (ok, NSRect(x: 372, y: 10, width: 90, height: 30))] as [(NSView, NSRect)] {
            view.frame = frame
            content.addSubview(view)
        }
        contentView = content
        initialFirstResponder = address
        for text in data.map(PlaceText.steps) ?? [] { append(text) }
        arrange()
        model.onSheet = { [weak self] in self?.showLeads() }
    }

    // MARK: the steps

    private func append(_ text: String) {
        let step = Step(), n = steps.count + 1
        step.name.stringValue = "Step \(n):"
        step.field.stringValue = text
        step.field.delegate = self
        step.field.setAccessibilityLabel("Step \(n), a hexadecimal number to add to where the pointer leads")
        step.leads.lineBreakMode = .byTruncatingTail
        steps.append(step)
        for view in [step.name, step.field, step.leads] { page.addSubview(view) }
    }

    @objc func add() {
        guard steps.count < KeptPath.limit else { return }
        append("+0")
        arrange()
        makeFirstResponder(steps.last?.field)
        if let last = steps.last { page.scrollToVisible(last.field.frame) }
    }

    @objc func removeLast() {
        guard steps.count > 1, let last = steps.popLast() else { return }
        for view in [last.name, last.field, last.leads] { view.removeFromSuperview() }
        arrange()
    }

    @objc func switchFollows() {
        if follows.state == .on, steps.isEmpty { append("+0") }
        arrange()
    }

    private func arrange() {
        let isOn = follows.state == .on
        scroll.isHidden = !isOn
        addStep.isEnabled = isOn && steps.count < KeptPath.limit
        removeStep.isEnabled = isOn && steps.count > 1
        // A permanent scroll bar takes its room.
        let wide = Self.wide - 18
        page.frame = NSRect(x: 0, y: 0, width: wide, height: CGFloat(steps.count) * Self.high)
        for (n, step) in steps.enumerated() {
            let y = CGFloat(n) * Self.high
            step.name.frame = NSRect(x: 0, y: y + 5, width: 64, height: 18)
            step.field.frame = NSRect(x: 70, y: y + 2, width: 150, height: 24)
            step.leads.frame = NSRect(x: 230, y: y + 5, width: wide - 230, height: 18)
        }
        let fields = [address] + (isOn ? steps.map(\.field) : [])
        for (n, field) in fields.enumerated() { field.nextKeyView = fields[(n + 1) % fields.count] }
        showLeads()
    }

    private var texts: [String] { steps.map(\.field.stringValue) }

    /// As the list last followed the row.
    private func showLeads() {
        guard let model, follows.state == .on else { return }
        let place = try? model.list.read(address.stringValue, for: [id]).place, texts = texts
        let leads = model.isGone ? texts.map { _ in nil } : model.list.leads(of: id, place: place, steps: texts), broken = model.isGone ? nil : model.list.brokenStep(of: id, place: place, steps: texts)
        for (n, step) in steps.enumerated() where n < leads.count {
            let text = leads[n].map { "leads to " + PlaceText.hex($0) } ?? (n + 1 == broken ? "leads nowhere" : "not known yet")
            if step.leads.stringValue != text { step.leads.stringValue = text }
        }
    }

    func controlTextDidChange(_ notification: Notification) { showLeads() }

    // MARK: done

    @objc func take() {
        guard let model, model.list[id]?.data != nil else { return say(Self.gone, nil) }
        let place: KeptPlace
        do throws(PlaceRefusal) { place = try model.list.read(address.stringValue, for: [id]).place } catch {
            return say("Address: " + PlaceWords.refusal(error.reason, locale: model.locale), address)
        }
        var path: KeptPath?
        if follows.state == .on {
            do throws(KeptPathFault) { path = try KeptList.path(texts) } catch {
                let field: NSTextField? = if case .step(let n, _) = error, steps.indices.contains(n - 1) { steps[n - 1].field } else { nil }
                return say(PlaceWords.fault(error, locale: model.locale), field)
            }
        }
        guard model.setPlace([id], place, path: path) else { return say(model.problem ?? Self.gone, nil) }
        leave()
    }

    private func say(_ why: String, _ field: NSTextField?) {
        fault.stringValue = why
        guard let field else { return }
        makeFirstResponder(field)
        if field !== address { page.scrollToVisible(field.frame) }
    }

    @objc func leave() {
        model?.onSheet = nil
        if let sheetParent { sheetParent.endSheet(self) } else { orderOut(nil) }
    }
}

extension KeptTableController {
    /// #3488: of one row.
    func editAddress(_ ids: Set<KeptID>) {
        guard ids.count == 1, let id = ids.first, model.list[id]?.data != nil, let window = outline.window else { return }
        present(KeptAddressWindow(id, in: model), window)
    }

    /// The pointers on the way of a row, each at its own address. Nil: it has none, or they were not followed yet.
    func pointerMenu(_ id: KeptID) -> NSMenu? {
        let trail = model.list.trail(of: id)
        guard !trail.isEmpty, model.onShowBytes != nil, !model.isGone else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (n, place) in trail.enumerated() {
            menu.addItem(ProcessMenuItem(title: "Step \(n + 1): \(PlaceText.hex(place))") { [weak model] in model?.onShowBytes?(place) })
        }
        return menu
    }
}

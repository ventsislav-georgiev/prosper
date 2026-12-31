import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3443: what is typed for a new name, or for the one an address has already. Return keeps it, Escape does not.
@MainActor
final class ProcessLabNameForm: ObservableObject {
    @Published var name: String { didSet { if name != oldValue { refusal = nil } } }
    @Published var address: String { didSet { if address != oldValue { refusal = nil } } }
    @Published var note: String { didSet { if note != oldValue { refusal = nil } } }
    @Published private(set) var refusal: String?
    @Published private(set) var isKeeping = false
    /// The address of the row it began at; nil: it is typed.
    let fixed: UInt64?
    /// This address has a name: it is changed.
    let known: OwnNameID?
    var onClose: () -> Void = {}
    private let own: ProcessLabOwnNames

    init(_ own: ProcessLabOwnNames, at fixed: UInt64? = nil, wish: String = "") {
        (self.own, self.fixed) = (own, fixed)
        known = fixed.flatMap { own.names.names(at: $0).first }
        let old = known.flatMap { own.names[$0] }
        name = old?.name ?? fixed.map { own.proposal(for: $0, wish) } ?? ""
        note = old?.note ?? ""
        address = ""
    }

    var title: String { known == nil ? "New Name" : "Change Name" }
    /// While typing: what the rule has against the name, else how it has to be typed later.
    var hint: (text: String, isWrong: Bool)? {
        if let refusal { return (refusal, true) }
        guard !name.isEmpty else { return nil }
        do throws(OwnNameRefusal) {
            let rule = try OwnNameRule(name)
            if let other = own.names.id(of: rule.name), other != known { throw .taken }
            return OwnNamesWords.hint(rule).map { ($0, false) }
        } catch { return (OwnNamesWords.refusal(error, locale: own.locale), true) }
    }

    func keep() async {
        guard !isKeeping else { return }
        isKeeping = true
        let why: OwnNameRefusal? = if let known { await own.change(known, name: name, note: note) }
            else if let fixed { await own.add(name, at: fixed, note: note) }
            else { await own.add(name, at: address, note: note) }
        isKeeping = false
        if let why { refusal = OwnNamesWords.refusal(why, locale: own.locale) } else { onClose() }
    }
}

struct ProcessLabNameFormView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var form: ProcessLabNameForm
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 440 * scale, height: 230 * scale) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Text(form.title).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            ProcessLabLabelled("Name") {
                field("Name", form.name, isFirst: true) { [weak form] in form?.name = $0 }
            }
            ProcessLabLabelled("Address") {
                if let fixed = form.fixed {
                    Text(verbatim: PlaceText.hex(fixed)).monospacedDigit().font(Neon.font(12)).foregroundStyle(Neon.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
                } else { field("Address", form.address) { [weak form] in form?.address = $0 } }
            }
            ProcessLabLabelled("Note") { field("Note", form.note) { [weak form] in form?.note = $0 } }
            Group {
                if let hint = form.hint, hint.isWrong { ProcessLabWrong(text: hint.text) } else {
                    Text(verbatim: form.hint?.text ?? (form.fixed == nil ? AddressWords.hint : "")).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, sz(ProcessLabPanelView.labels) + sz(8))
            Spacer(minLength: 0)
            HStack(spacing: sz(8)) {
                Spacer()
                ProcessButton(title: "Cancel") { [weak form] in form?.onClose() }.help("Keeps nothing (Escape)")
                ProcessButton(title: "Keep Name", isOn: !form.isKeeping) { [weak form] in Task { await form?.keep() } }.help("Gives this address this name (Return)")
            }
        }
        .padding(sz(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    private func field(_ voice: String, _ text: String, isFirst: Bool = false, set: @escaping (String) -> Void) -> some View {
        ProcessLabField(prompt: "", voice: voice, text: text, set: set, enter: { [weak form] in Task { await form?.keep() } }, escape: { [weak form] in form?.onClose() },
                        // A moment later: while it is made it is in no window.
                        made: { made in if isFirst { DispatchQueue.main.async { [weak made] in made?.window?.makeFirstResponder(made) } } })
    }
}

/// The sheet of the form, for each window that has rows with an address.
final class ProcessLabNameWindow: NSWindow {
    let form: ProcessLabNameForm

    init(_ form: ProcessLabNameForm) {
        self.form = form
        super.init(contentRect: NSRect(origin: .zero, size: ProcessLabNameFormView.size(scale: ThemeRuntime.scale)), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false            // it holds a name and an address
        isExcludedFromWindowsMenu = true
        title = form.title
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabNameFormView(form: form) })
        hosting.sizingOptions = []
        contentViewController = hosting
        setContentSize(ProcessLabNameFormView.size(scale: ThemeRuntime.scale))
        form.onClose = { [weak self] in self?.leave() }
    }

    override func cancelOperation(_ sender: Any?) { leave() }
    private func leave() {
        if let sheetParent { sheetParent.endSheet(self) }
        orderOut(nil)
    }
}

extension ProcessLabOwnNames {
    /// "Name This Address…" of a row.
    func sheet(for address: UInt64, _ wish: String) -> NSWindow { ProcessLabNameWindow(ProcessLabNameForm(self, at: address, wish: wish)) }
    func sheetForNew() -> NSWindow { ProcessLabNameWindow(ProcessLabNameForm(self)) }
}

/// The entry in the menus of the tables. `address` nil: not one row, or one without an address.
@MainActor
func processLabNameItem(_ address: UInt64?, isOn: Bool = true, run: @escaping (UInt64) -> Void) -> NSMenuItem {
    let item = ProcessMenuItem(title: "Name This Address\u{2026}") { if let address { run(address) } }
    item.isEnabled = address != nil && isOn
    item.toolTip = item.isEnabled ? "Gives this address a name of your own" : "Select one row with an address"
    return item
}

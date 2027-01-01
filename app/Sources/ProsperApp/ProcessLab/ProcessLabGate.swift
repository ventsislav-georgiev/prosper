import AppKit
import StatsCore
import SwiftUI

/// #3210: the switch of Process Lab, and the only way to its window: the runner, the shortcut and the menu of a process come here.
/// Off, it holds nothing and makes nothing. No command of the control channel comes here (ControlActions.humanOnly).
@MainActor
final class ProcessLabGate {
    static let shared: ProcessLabGate = {
        let gate = ProcessLabGate()
        gate.dropPractice = { [weak gate] in ProcessLabPracticeStart.takeAway(.live()) { gate?.isOn != true } }
        return gate
    }()
    nonisolated static let id = "com.prosper.processlab"

    /// Whether this Prosper has the program that Process Lab works with. Asked once, at the start; without it the extension is not
    /// even in the list, and so nowhere else either.
    static let isOffered = ProcessLabToolCalls.isThere()
    /// For `ExtensionRegistry.withheldBuiltIns`: its folder and its id.
    nonisolated static func withheld(isOffered: Bool) -> [String: String] { isOffered ? [:] : ["processlab": id] }

    /// The extension is on and trusted; AppDelegate sets it at launch and at each change.
    var isOn = false {
        didSet {
            // #3558: after the window, which may be at it.
            defer { if oldValue, !isOn { dropPractice() } }
            guard !isOn, let old = lab else { return }
            lab = nil
            // As the person closes it: the session, the tool, a search, the picker and a sheet end with the window.
            old.close()
        }
    }
    private(set) var lab: ProcessLabWindow?
    var make: () -> ProcessLabWindow = { ProcessLabWindow() }
    /// #3558: takes the copy of the practice program away, unless it runs.
    var dropPractice: () -> Void = {}

    /// Opens the window, or brings the open one to the front. false: the extension is off, nothing is built (a press may still
    /// arrive after it was turned off).
    @discardableResult
    func show() -> Bool {
        guard isOn else { return false }
        let lab = lab ?? make()
        self.lab = lab
        lab.show()
        return true
    }

    /// As every other window's: a focused window closes.
    func toggleFromShortcut() {
        WindowToggle.apply(lab?.window, open: { show() }, focus: { show() }, close: { lab?.close() })
    }

    // MARK: from the menu of a process

    static let menuTitle = "Open in Process Lab"
    static let isBusy = "Process Lab has a sheet open: close it first"

    /// nil: the extension is off. `tell`: why this program was not chosen.
    func item(_ row: ProcessRow, tell: @escaping (String) -> Void) -> NSMenuItem? {
        guard isOn else { return nil }
        let item = ProcessMenuItem(title: Self.menuTitle) { [weak self] in if let why = self?.show(row) { tell(why) } }
        item.isEnabled = row.state != .zombie
        item.toolTip = "Chooses this program in Process Lab. It is opened only when you press Open there"
        return item
    }

    /// Opens the window with this very start of the program chosen in the list. The answer: why not, or nil.
    func show(_ row: ProcessRow, user: UInt32 = geteuid()) -> String? {
        guard show(), let model = lab?.model else { return "Process Lab is off" }
        return model.choose(row.id, isMine: row.userID == user) ? nil : Self.isBusy
    }
}

extension ProcessLabModel {
    /// Chooses this start of a program in the list, and opens nothing: Open is the person's. One that is not in the list any more
    /// is not chosen, whoever has its pid. false: the other sheet is open, and what is typed there stays.
    func choose(_ id: ProcessIdentity, isMine: Bool) -> Bool {
        guard sheet != .add, sheet != .practice else { return false }
        if !isMine { picker.show(onlyMine: false) }
        open(.picker)
        picker.search = ""
        picker.select(id)
        picker.sought = id
        return true
    }
}

/// Settings › Process Lab, under the manifest's header: the shortcut, and nothing more.
struct ProcessLabPane: View {
    static let subtitle = "Opens the window, or closes it when it is in front. Off until you record one."
    var body: some View { ActionShortcutSection(action: .processLab, subtitle: Self.subtitle) }
}

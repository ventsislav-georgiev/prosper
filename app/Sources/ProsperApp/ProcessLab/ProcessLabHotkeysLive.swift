import AppKit
import ProsperShortcuts

/// #3450: which program comes to the front, as macOS says it. Nothing is asked again and again.
final class ProcessLabFrontWatch {
    private let tokens: [any NSObjectProtocol]
    init(_ hear: @escaping @MainActor (pid_t, Bool) -> Void) {
        tokens = [(NSWorkspace.didActivateApplicationNotification, true), (NSWorkspace.didDeactivateApplicationNotification, false)].map { name, isThere in
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
                MainActor.assumeIsolated { hear(pid, isThere) }
            }
        }
    }
    deinit { for token in tokens { NSWorkspace.shared.notificationCenter.removeObserver(token) } }
}

/// Keys that Prosper has already.
@MainActor
enum ProcessLabKeyOwners {
    /// Of this window; they would work no more.
    static let ofLab: [(keys: String, name: String)] = [("cmd+alt+n", "New Search"), ("cmd+alt+z", "Undo in the search"), ("cmd+alt+l", "Loaded Files"), ("cmd+alt+r", "Memory Regions"), ("cmd+alt+p", "Pause and Go On"),
                                                        ("cmd+alt+b", "Bytes"), ("cmd+l", "Go to Address"), ("cmd+f", "the filter of the list"), ("ctrl+h", "Hotkeys"),
                                                        ("cmd+s", "Save"), ("cmd+shift+s", "Save As"), ("cmd+o", "Open"), ("cmd+g", "Find Next"), ("cmd+shift+g", "Find Previous"),
                                                        ("cmd+d", "Add Bookmark"), ("cmd+;", "Write a Note")]

    static func owner(of keys: KeyCombo) -> String? {
        find(keys, taken: ShortcutStore.takenKeys,
             rules: Set(ShortcutRulesStore.shared.rules.filter(\.enabled).compactMap { KeyCombo.parse($0.trigger)?.chord }).union(ExtensionKeyRules.shared.extensionKeyboardChords.map(\.chord)),
             menu: NSApp?.mainMenu)
    }

    static func find(_ keys: KeyCombo, taken: [KeyCombo: String], rules: Set<KeyCombo>, menu: NSMenu?) -> String? {
        let keys = keys.chord
        if let name = taken[keys] { return name }
        if rules.contains(keys) { return "a key rule" }
        if let own = ofLab.first(where: { KeyCombo.parse($0.keys)?.chord == keys }) { return own.name }
        return menu.flatMap { item(keys, in: $0) }
    }

    private static func item(_ keys: KeyCombo, in menu: NSMenu) -> String? {
        for item in menu.items {
            if let below = item.submenu, let name = self.item(keys, in: below) { return name }
            if !item.keyEquivalent.isEmpty, KeyCombo.menuChord(keyEquivalent: item.keyEquivalent, mask: item.keyEquivalentModifierMask)?.chord == keys { return item.title }
        }
        return nil
    }
}

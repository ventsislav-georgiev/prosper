import Foundation

/// One claimed chord: what `ShortcutRegistry` keeps per registration. `GlobalHotKey` is the production one; a test
/// hands the registry a recorder that returns its own, so no row reaches `RegisterEventHotKey`.
package protocol ShortcutHandle: AnyObject {
    /// `false` when the system refused the chord (another app holds it).
    var isRegistered: Bool { get }
    var keyCode: UInt32 { get }
    var modifiers: UInt32 { get }
    func unregister()
}

extension GlobalHotKey: ShortcutHandle {}

/// #2683 (docs/prosper-as-library.md section 3 step 7): the registration manager lifted out of
/// `AppDelegate.registerHotKeys()`. The host binds each action to a closure and registers it here, in its own order
/// (the first claim of a chord wins); the registry claims the chord, keeps every binding, and answers which ones the
/// system refused (`failedLabels`) and which chords it holds (`registeredChords`). It decides nothing about which
/// actions exist or what they open: that is the host's.
@MainActor
package final class ShortcutRegistry {
    /// Claims `keyCode` + Carbon `modifiers` under the process-wide hotkey `id` and calls `action` on each press.
    package typealias Register = @MainActor (_ keyCode: UInt32, _ modifiers: UInt32, _ id: UInt32,
                                             _ action: @escaping () -> Void) -> any ShortcutHandle

    /// One registration, in the order it was made.
    package struct Binding {
        package let id: UInt32
        package let combo: KeyCombo
        /// The name a conflict notice shows ("Open Runner (⌥Space)").
        package let label: String
        /// The runner on its default chord (the Spotlight ⌘Space conflict check reads it).
        package let isDefaultRunner: Bool
        package let handle: any ShortcutHandle
    }

    private let claim: Register
    package private(set) var bindings: [Binding] = []

    /// `register` is the seam: Carbon (`GlobalHotKey`) unless a test passes a recorder.
    package init(register: @escaping Register = { GlobalHotKey(keyCode: $0, modifiers: $1, id: $2, handler: $3) }) {
        self.claim = register
    }

    /// Claims `combo` for `id`, keeps the binding and returns whether the system accepted it. A refused chord is kept
    /// too (it is reported through `failedLabels`), exactly as the bindings were before the lift.
    @discardableResult
    package func register(id: UInt32, combo: KeyCombo, label: String, isDefaultRunner: Bool = false,
                          action: @escaping () -> Void) -> Bool {
        let handle = claim(combo.keyCode, combo.carbonModifiers, id, action)
        bindings.append(Binding(id: id, combo: combo, label: label, isDefaultRunner: isDefaultRunner, handle: handle))
        return handle.isRegistered
    }

    /// Releases every chord and forgets the bindings (before a rebuild, and at quit).
    package func unregisterAll() {
        bindings.forEach { $0.handle.unregister() }
        bindings.removeAll()
    }

    /// #2706: releases the one chord held under `id` and forgets its binding (`Shortcuts.unregister`). An id the
    /// registry does not hold is a no-op.
    package func unregister(id: UInt32) {
        bindings.filter { $0.id == id }.forEach { $0.handle.unregister() }
        bindings.removeAll { $0.id == id }
    }

    /// The labels of the bindings the system refused, in registration order.
    package var failedLabels: [String] {
        bindings.filter { !$0.handle.isRegistered }.map(\.label)
    }

    /// The key code and Carbon modifiers of every chord the system accepted, in registration order.
    package var registeredChords: [(keyCode: UInt32, modifiers: UInt32)] {
        bindings.filter { $0.handle.isRegistered }.map { ($0.handle.keyCode, $0.handle.modifiers) }
    }
}

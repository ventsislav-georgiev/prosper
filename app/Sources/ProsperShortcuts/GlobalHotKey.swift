import Carbon
import Foundation

/// Carbon-based global hotkey wrapper. Registers a single hotkey and invokes a
/// Swift callback when pressed.
///
/// IMPORTANT — single shared event handler. Carbon delivers `kEventHotKeyPressed`
/// to handlers installed on `GetApplicationEventTarget()`. Installing a SEPARATE
/// handler per hotkey using the same C callback does NOT chain: Carbon keeps only
/// the last-installed one, so every press reaches a single handler that then only
/// recognizes its own id — every other shortcut silently dies. We therefore
/// install ONE process-wide handler and dispatch to a shared id → closure map.
package final class GlobalHotKey {

    // Unique signature shared by all Prosper hotkeys.
    private static let signature: OSType = 0x50525350 // 'PRSP'

    /// Hot-key ids are ONE process-wide namespace — `handlers` below is keyed by id
    /// alone — shared by every registrar in `AppDelegate.registerHotKeys`. Each range
    /// is stated once, here, so a registrar can't drift into its neighbour by copying
    /// a bare literal:
    ///
    ///   1…24     fixed `ShortcutAction`s (`ShortcutAction.hotKeyId`)
    ///   100…199  user custom shortcuts (`customIdBase` + `customMaxRegistered`)
    ///   200…299  app shortcuts (`AppShortcut.hotKeyIdBase` + `maxRegistered`)
    ///   300+     extension commands (`extensionIdBase`) — manifest keybindings
    ///            AND user-bound extension shortcuts, numbered by one registrar
    ///            (`ExtensionShortcuts.registrations`) so they cannot collide
    ///   32768+   Process Lab (`labIdBase`, #3450): the keys of its rows and of its search
    ///   65536+   the public `Shortcuts` API (`hostIdBase`, #2706): a host's own
    ///            chords, numbered once per process so two instances never meet
    ///
    /// An overlap is invisible at runtime: the later registrar just overwrites the
    /// earlier closure, so a user's shortcut quietly starts doing something else.
    package static let customIdBase: UInt32 = 100
    package static let customMaxRegistered = 100
    package static let extensionIdBase: UInt32 = 300
    package static let labIdBase: UInt32 = 32768
    package static let hostIdBase: UInt32 = 65536

    // Process-wide dispatch state. Touched only on the main thread (registration
    // happens on the main actor; the Carbon callback is pumped by the main run
    // loop), so unsynchronized access is safe.
    nonisolated(unsafe) private static var handlers: [UInt32: () -> Void] = [:]
    /// #3450: what runs when the keys are let go, for the few hotkeys that ask for it.
    nonisolated(unsafe) private static var releases: [UInt32: () -> Void] = [:]
    nonisolated(unsafe) private static var sharedHandler: EventHandlerRef?

    private var hotKeyRef: EventHotKeyRef?
    private let hotKeyID: UInt32

    /// The keycode + Carbon modifier mask this instance claimed (kept for
    /// diagnostics so callers can describe a failed binding to the user).
    package let keyCode: UInt32
    package let modifiers: UInt32

    /// `false` when `RegisterEventHotKey` rejected the combo — almost always
    /// `eventHotKeyExistsErr` (-9878) because another app (Raycast, Spotlight,
    /// Alfred…) already owns it. A non-registered hotkey never fires, so callers
    /// surface this to the user rather than failing silently.
    package private(set) var isRegistered = false

    /// Creates the hotkey for the given keycode + Carbon modifier mask.
    /// Defaults to Option+L (kVK_ANSI_L = 37, optionKey). `id` must be unique
    /// across concurrently registered hotkeys. `released` (#3450) runs when the keys are let go. `isPrivate`: the log
    /// says only that a hotkey was refused, not which keys.
    package init(keyCode: UInt32 = UInt32(kVK_ANSI_L),
         modifiers: UInt32 = UInt32(optionKey),
         id: UInt32 = 1,
         isPrivate: Bool = false,
         released: (() -> Void)? = nil,
         handler: @escaping () -> Void) {
        self.hotKeyID = id
        self.keyCode = keyCode
        self.modifiers = modifiers
        Self.installSharedHandlerIfNeeded()
        // A live id claimed twice silently rebinds the first owner's chord to the
        // second owner's action (and the first `unregister` then kills both), which
        // is unfindable from the outside — so say it out loud. `registerHotKeys`
        // tears every instance down before rebuilding, so this only ever fires on a
        // genuine range overlap, never on re-registration.
        if Self.handlers[id] != nil {
            NSLog("prosper: global hotkey id %u claimed twice — the earlier binding is now dead", id)
            assertionFailure("duplicate global hotkey id \(id) — see GlobalHotKey's id ranges")
        }
        Self.handlers[id] = handler
        Self.releases[id] = released
        register(keyCode: keyCode, modifiers: modifiers, isPrivate: isPrivate)
    }

    deinit {
        unregister()
    }

    /// #3450: what an event of the shared handler runs: a press its handler, as ever, and the key-up only what asked for
    /// it. nil for a key-up nobody asked for: the event goes on as if it was not looked at.
    package static func action(_ kind: UInt32, _ id: UInt32, handlers: [UInt32: () -> Void], releases: [UInt32: () -> Void]) -> (() -> Void)? {
        kind == UInt32(kEventHotKeyReleased) ? releases[id] : handlers[id] ?? {}
    }

    /// Installs the one process-wide Carbon event handler that dispatches every
    /// hotkey press to the registered closure for that id. Idempotent.
    private static func installSharedHandlerIfNeeded() {
        guard sharedHandler == nil else { return }
        let eventTypes = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, eventRef, _) -> OSStatus in
                guard let eventRef else { return noErr }
                var hkID = EventHotKeyID()
                let s = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard s == noErr, hkID.signature == GlobalHotKey.signature else { return noErr }
                // Pumped by the main run loop → already on the main thread.
                guard let run = GlobalHotKey.action(GetEventKind(eventRef), hkID.id, handlers: GlobalHotKey.handlers,
                                                    releases: GlobalHotKey.releases) else { return OSStatus(eventNotHandledErr) }
                run()
                return noErr
            },
            eventTypes.count,
            eventTypes,
            nil,
            &sharedHandler
        )
        if status != noErr {
            NSLog("prosper: failed to install shared hotkey handler (status \(status))")
        }
    }

    private func register(keyCode: UInt32, modifiers: UInt32, isPrivate: Bool) {
        let hkID = EventHotKeyID(signature: Self.signature, id: hotKeyID)
        let registerStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if registerStatus == noErr {
            isRegistered = true
        } else {
            // eventHotKeyExistsErr (-9878) → another running app already claimed
            // this combo. Leave isRegistered false so the caller can report it.
            guard !isPrivate else { return NSLog("prosper: a hotkey was refused (status \(registerStatus))") }
            NSLog("prosper: failed to register hotkey id=\(hotKeyID) keyCode=\(keyCode) modifiers=\(modifiers) (status \(registerStatus))")
        }
    }

    package func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        GlobalHotKey.handlers[hotKeyID] = nil
        GlobalHotKey.releases[hotKeyID] = nil
    }
}

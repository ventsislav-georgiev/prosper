import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hid

// #2706 (docs/prosper-as-library.md section 2.2, "Shortcuts"): the Shortcuts component's public API, thin wrappers over
// what Prosper.app already runs. `Shortcuts` registers Carbon hotkeys through `ShortcutRegistry`/`GlobalHotKey`,
// `KeyTap` runs an `EventTap`, `WindowActions` calls `WindowManager.perform`. Prosper.app itself keeps driving the
// package types directly; nothing here changes what it does.

// MARK: - Shortcuts

/// The host's name for one of its shortcuts ("open-palette"). `Shortcuts.conflicts(for:)` answers with these.
public struct ShortcutID: Hashable, Sendable {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}

/// One shortcut a host registered: what `Shortcuts.unregister(_:)` takes back.
public struct Registration: Hashable, Sendable {
    public let id: ShortcutID
    public let combo: KeyCombo
    /// `false` when the system refused the chord (another app, or an earlier claim, holds it): it never fires.
    public let isRegistered: Bool
    /// The process-wide Carbon hotkey id (`GlobalHotKey.hostIdBase` and up).
    package let hotKeyID: UInt32
}

/// Global shortcuts for a host: Carbon hotkeys (`RegisterEventHotKey`), so no permission and no prompt. Each press runs
/// the bound action on the main thread. A chord stays held until `unregister(_:)` or until this object goes away.
@MainActor
public final class Shortcuts {
    /// Process-wide, so two `Shortcuts` objects never hand out the same Carbon id (`GlobalHotKey`'s handler map is
    /// keyed by id alone).
    private static var nextHotKeyID = GlobalHotKey.hostIdBase

    /// Each binding's label is its `ShortcutID`'s raw value.
    private let registry: ShortcutRegistry

    public init() {
        self.registry = ShortcutRegistry()
    }

    /// The seam: a test passes a recorder, so no row reaches `RegisterEventHotKey`.
    package init(register: @escaping ShortcutRegistry.Register) {
        self.registry = ShortcutRegistry(register: register)
    }

    /// Claims `combo` for `id` and runs `action` on each press. A refused chord comes back with `isRegistered` false
    /// and is listed by `conflicts(for:)` until it is unregistered.
    @discardableResult
    public func register(_ combo: KeyCombo, id: ShortcutID, action: @escaping () -> Void) -> Registration {
        let hotKeyID = Self.nextHotKeyID
        Self.nextHotKeyID += 1
        let accepted = registry.register(id: hotKeyID, combo: combo, label: id.rawValue, action: action)
        return Registration(id: id, combo: combo, isRegistered: accepted, hotKeyID: hotKeyID)
    }

    /// Releases the chord and forgets the registration. A registration already released is a no-op.
    public func unregister(_ registration: Registration) {
        registry.unregister(id: registration.hotKeyID)
    }

    /// The ids registered on `combo`'s chord (key code and modifiers; the display name is ignored) that the system
    /// refused, in registration order. Non-empty means those shortcuts never fire: ask the user for another chord.
    public func conflicts(for combo: KeyCombo) -> [ShortcutID] {
        registry.bindings
            .filter { $0.combo.chord == combo.chord && !$0.handle.isRegistered }
            .map { ShortcutID($0.label) }
    }
}

// MARK: - Permission

/// Whether the host process holds a privacy permission. Read only: reading it never shows a prompt.
public enum PermissionState: Sendable {
    case granted
    case denied
    /// Never asked (Input Monitoring only: Accessibility is granted or not).
    case unknown

    /// Input Monitoring's answer, from `IOHIDCheckAccess`.
    package init(listenAccess: IOHIDAccessType) {
        switch listenAccess {
        case kIOHIDAccessTypeGranted: self = .granted
        case kIOHIDAccessTypeDenied: self = .denied
        default: self = .unknown
        }
    }
}

// MARK: - KeyTap

/// What `KeyTap` keeps: `EventTap` in production, a recorder in a test.
@MainActor
package protocol KeyTapHandle: AnyObject {
    var isEnabled: Bool { get }
    func enable()
    func disable()
}

extension EventTap: KeyTapHandle {}

/// A session event tap over key down, key up and modifier changes, for HyperKey-style remaps and snippet expansion.
/// `.listenOnly` observes (Input Monitoring); `.filtering` may swallow or change each event (Accessibility). It never
/// asks for the permission: `start()` does nothing until `permission` is `.granted`, and the host asks the user.
@MainActor
public final class KeyTap {
    public enum Mode: Sendable {
        case listenOnly
        case filtering
    }

    /// Called on the main thread for each event. In `.filtering` mode the return is the verdict: `nil` swallows the
    /// event, an event (the same one, possibly changed) goes on. In `.listenOnly` mode the return is ignored.
    public typealias Handler = @MainActor (_ type: CGEventType, _ event: CGEvent) -> CGEvent?

    /// Seams. Production: Accessibility trust (`AXIsProcessTrusted`, the check PermissionsManager uses), Input
    /// Monitoring (`IOHIDCheckAccess`), and a real `EventTap`. A test that sets one saves and restores it.
    package static var accessibilityTrusted: @MainActor () -> Bool = { AXIsProcessTrusted() }
    package static var listenAccess: @MainActor () -> IOHIDAccessType = { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) }
    package typealias Route = @MainActor (_ type: CGEventType, _ event: CGEvent, _ reenable: () -> Void) -> CGEvent?
    package static var makeTap: @MainActor (_ options: CGEventTapOptions, _ route: @escaping Route) -> any KeyTapHandle = {
        options, route in
        EventTap(label: "keytap", options: options, location: .session, types: [.keyDown, .keyUp, .flagsChanged]) {
            proxy, type, event in route(type, event) { proxy.enable() }
        }
    }

    public let mode: Mode
    private let handler: Handler
    private var tap: (any KeyTapHandle)?

    public init(mode: Mode, handler: @escaping Handler) {
        self.mode = mode
        self.handler = handler
    }

    /// The permission this mode needs, read now. Never prompts.
    public var permission: PermissionState {
        switch mode {
        case .filtering: return Self.accessibilityTrusted() ? .granted : .denied
        case .listenOnly: return PermissionState(listenAccess: Self.listenAccess())
        }
    }

    /// Whether the tap is live.
    public var isRunning: Bool { tap?.isEnabled ?? false }

    /// Starts (or restarts) the tap. `false` without the permission (no tap is created, so no system prompt) or when
    /// the system refused the tap; a later call tries again.
    @discardableResult
    public func start() -> Bool {
        if let tap {
            tap.enable()
            return tap.isEnabled
        }
        guard permission == .granted else { return false }
        let mode = mode, handler = handler
        let made = Self.makeTap(Self.options(for: mode)) { type, event, reenable in
            Self.route(type, event, mode: mode, handler: handler, reenable: reenable)
        }
        made.enable()
        guard made.isEnabled else { return false }
        tap = made
        return true
    }

    /// Stops the tap; `start()` resumes it.
    public func stop() {
        tap?.disable()
    }

    package static func options(for mode: Mode) -> CGEventTapOptions {
        mode == .listenOnly ? .listenOnly : .defaultTap
    }

    /// One event's verdict. macOS disables a tap that stalls or meets secure input: re-arm it and pass the event on.
    package static func route(_ type: CGEventType, _ event: CGEvent, mode: Mode, handler: Handler,
                              reenable: () -> Void) -> CGEvent? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reenable()
            return event
        }
        let verdict = handler(type, event)
        return mode == .filtering ? verdict : event
    }
}

// MARK: - WindowActions

/// Moves and resizes the frontmost window (`WindowManager.perform`): halves cycle to quarters on repeat presses,
/// `.maximize` fills the visible frame, `.center` centres it. Needs Accessibility; it never prompts, and without the
/// grant it does nothing.
@MainActor
public enum WindowActions {
    /// The seam: a test records the action instead of moving a real window. A test that sets it restores it.
    package static var performer: @MainActor (WindowAction) -> Void = { WindowManager.perform($0) }

    public static func perform(_ action: WindowAction) {
        performer(action)
    }
}

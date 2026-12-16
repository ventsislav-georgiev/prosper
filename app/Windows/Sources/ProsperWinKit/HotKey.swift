// The global hotkey (#2574, W5; docs/windows-app-design.md section 4 "Global hotkey" and section 6 row W5): the
// Windows twin of the Mac's GlobalHotKey (app/Sources/ProsperShortcuts/GlobalHotKey.swift).
//
//   - RegisterHotKey(hwnd, id, modifiers | MOD_NOREPEAT, vk) on the loop's message-only window; WM_HOTKEY carries the
//     id in wParam and `HotKeyRegistry.handleHotKey` runs that id's action. UnregisterHotKey runs when an id is bound
//     again (a changed combo) and at quit (`unbindAll`).
//   - A combo another app holds fails with ERROR_HOTKEY_ALREADY_REGISTERED. Like the Mac's rejected combo
//     (GlobalHotKey.isRegistered false, reported by the caller), `bind` returns false and tells `report`; never silent.
//   - Windows owns its defaults: launcher Alt+Space, clipboard history Alt+Shift+V. A combo stored the Mac's way
//     (SettingsKeys.HotKey: a kVK key code and a Carbon modifier mask) maps option to Alt, shift to Shift, control to
//     Ctrl, command to Win, and the key code through `WindowsHotKey.virtualKey(forMacKeyCode:)`. The Mac defaults are
//     never mapped: Cmd+Space would give Win+Space, Windows' own input-language switch. An unmappable combo falls
//     back to the Windows default and is reported.
//
// Every Win32 call sits behind `HotKeySystem` (Win32HotKeySystem below), so the mapping and the registry are plain
// Swift: the tests run them on the Mac and on the runner with a fake system, and no test registers a real hotkey.
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// A Win32 hotkey: RegisterHotKey's modifier flags (MOD_ALT, MOD_CONTROL, MOD_SHIFT, MOD_WIN; never MOD_NOREPEAT,
/// which the registry adds) and its virtual-key code.
public struct WindowsHotKey: Equatable, Hashable, Sendable {
    /// RegisterHotKey's fsModifiers bits (WinUser.h). Plain values rather than `Win32` constants so the mapping and
    /// its tests build on the Mac.
    public enum Modifier {
        public static let alt: UInt32 = 0x0001
        public static let control: UInt32 = 0x0002
        public static let shift: UInt32 = 0x0004
        public static let win: UInt32 = 0x0008
        /// MOD_NOREPEAT: a held combo sends one WM_HOTKEY, not one per auto-repeat.
        public static let noRepeat: UInt32 = 0x4000
    }

    public var modifiers: UInt32
    public var virtualKey: UInt32

    public init(modifiers: UInt32, virtualKey: UInt32) {
        self.modifiers = modifiers
        self.virtualKey = virtualKey
    }

    /// Windows' launcher default, Alt+Space (PowerToys Run's; it pre-empts the window system menu).
    public static let launcherDefault = WindowsHotKey(modifiers: Modifier.alt, virtualKey: 0x20)  // VK_SPACE
    /// Windows' clipboard-history default, Alt+Shift+V (Ctrl+Shift+V is paste-as-plain in many apps, Win+V is
    /// Windows' own history). #2571: registered by the shell under `HotKeyRegistry.clipboardHistoryId`.
    public static let clipboardHistoryDefault = WindowsHotKey(modifiers: Modifier.alt | Modifier.shift,
                                                              virtualKey: 0x56)  // 'V'

    /// "Ctrl+Alt+Shift+Win+Space": the label a report shows.
    public var display: String {
        var parts: [String] = []
        if modifiers & Modifier.control != 0 { parts.append("Ctrl") }
        if modifiers & Modifier.alt != 0 { parts.append("Alt") }
        if modifiers & Modifier.shift != 0 { parts.append("Shift") }
        if modifiers & Modifier.win != 0 { parts.append("Win") }
        parts.append(Self.keyNames[virtualKey] ?? "VK 0x" + String(virtualKey, radix: 16, uppercase: true))
        return parts.joined(separator: "+")
    }

    /// A stored Mac combo as a Windows hotkey: option to Alt, shift to Shift, control to Ctrl, command to Win, the
    /// kVK code through `macKeys`. Nil when it cannot be mapped: a modifier bit other than those four, no modifier at
    /// all (a bare key would take a typing key from every app), or a key code with no Windows key in the table.
    public static func mapping(_ combo: SettingsKeys.HotKey) -> WindowsHotKey? {
        let known = SettingsKeys.CarbonModifier.command | SettingsKeys.CarbonModifier.shift
            | SettingsKeys.CarbonModifier.option | SettingsKeys.CarbonModifier.control
        guard combo.carbonModifiers & ~known == 0, combo.carbonModifiers != 0,
              let virtualKey = virtualKey(forMacKeyCode: combo.keyCode) else { return nil }
        var modifiers: UInt32 = 0
        if combo.carbonModifiers & SettingsKeys.CarbonModifier.option != 0 { modifiers |= Modifier.alt }
        if combo.carbonModifiers & SettingsKeys.CarbonModifier.shift != 0 { modifiers |= Modifier.shift }
        if combo.carbonModifiers & SettingsKeys.CarbonModifier.control != 0 { modifiers |= Modifier.control }
        if combo.carbonModifiers & SettingsKeys.CarbonModifier.command != 0 { modifiers |= Modifier.win }
        return WindowsHotKey(modifiers: modifiers, virtualKey: virtualKey)
    }

    /// The hotkey an action uses, and what to report when it is not the stored one. Nothing stored, or the Mac's own
    /// default stored (a settings file carried over from a Mac), gives the Windows default with no report: the Mac
    /// defaults are never mapped. A stored combo that maps is used as it is; one that does not gives the Windows
    /// default and a report naming both.
    public static func resolve(stored: SettingsKeys.HotKey?, macDefault: SettingsKeys.HotKey,
                               windowsDefault: WindowsHotKey, label: String) -> (hotKey: WindowsHotKey, problem: String?) {
        guard let stored else { return (windowsDefault, nil) }
        if stored.keyCode == macDefault.keyCode, stored.carbonModifiers == macDefault.carbonModifiers {
            return (windowsDefault, nil)
        }
        if let mapped = mapping(stored) { return (mapped, nil) }
        let problem = "hotkey \(label): the stored combo \(stored.display) (key code \(stored.keyCode), modifiers "
            + "\(stored.carbonModifiers)) has no Windows equivalent; using \(windowsDefault.display)"
        return (windowsDefault, problem)
    }

    /// The Windows virtual key at a macOS kVK code's position (ANSI layout, Events.h); nil when there is none.
    public static func virtualKey(forMacKeyCode keyCode: UInt32) -> UInt32? {
        macKeys[keyCode]
    }

    /// kVK code to VK code. Letters and digits by their ANSI position ('A' 0x41.., '0' 0x30..), punctuation to the
    /// VK_OEM keys at the same US position, the named keys, F1-F20, arrows and the keypad digits and operators.
    /// Not mapped: the modifiers themselves, Fn, the keypad's Clear, Enter and Equals (no distinct VK), the media keys.
    static let macKeys: [UInt32: UInt32] = {
        var table: [UInt32: UInt32] = [:]
        let letters: [(UInt32, Character)] = [
            (0x00, "A"), (0x01, "S"), (0x02, "D"), (0x03, "F"), (0x04, "H"), (0x05, "G"), (0x06, "Z"), (0x07, "X"),
            (0x08, "C"), (0x09, "V"), (0x0B, "B"), (0x0C, "Q"), (0x0D, "W"), (0x0E, "E"), (0x0F, "R"), (0x10, "Y"),
            (0x11, "T"), (0x1F, "O"), (0x20, "U"), (0x22, "I"), (0x23, "P"), (0x25, "L"), (0x26, "J"), (0x28, "K"),
            (0x2D, "N"), (0x2E, "M"),
            (0x12, "1"), (0x13, "2"), (0x14, "3"), (0x15, "4"), (0x16, "6"), (0x17, "5"), (0x19, "9"), (0x1A, "7"),
            (0x1C, "8"), (0x1D, "0"),
        ]
        for (code, character) in letters { table[code] = UInt32(character.asciiValue ?? 0) }
        let named: [(UInt32, UInt32)] = [
            (0x18, 0xBB), (0x1B, 0xBD), (0x1E, 0xDD), (0x21, 0xDB), (0x27, 0xDE), (0x29, 0xBA), (0x2A, 0xDC),
            (0x2B, 0xBC), (0x2C, 0xBF), (0x2F, 0xBE), (0x32, 0xC0),  // = - ] [ ' ; \ , / . `
            (0x24, 0x0D), (0x30, 0x09), (0x31, 0x20), (0x33, 0x08), (0x35, 0x1B),  // Return Tab Space Delete Escape
            (0x72, 0x2D), (0x73, 0x24), (0x74, 0x21), (0x75, 0x2E), (0x77, 0x23), (0x79, 0x22),  // Help(Insert) Home
            (0x7B, 0x25), (0x7C, 0x27), (0x7D, 0x28), (0x7E, 0x26),  // PgUp ForwardDelete End PgDn, arrows L R D U
            (0x7A, 0x70), (0x78, 0x71), (0x63, 0x72), (0x76, 0x73), (0x60, 0x74), (0x61, 0x75), (0x62, 0x76),
            (0x64, 0x77), (0x65, 0x78), (0x6D, 0x79), (0x67, 0x7A), (0x6F, 0x7B), (0x69, 0x7C), (0x6B, 0x7D),
            (0x71, 0x7E), (0x6A, 0x7F), (0x40, 0x80), (0x4F, 0x81), (0x50, 0x82), (0x5A, 0x83),  // F1-F20
            (0x52, 0x60), (0x53, 0x61), (0x54, 0x62), (0x55, 0x63), (0x56, 0x64), (0x57, 0x65), (0x58, 0x66),
            (0x59, 0x67), (0x5B, 0x68), (0x5C, 0x69),  // keypad 0-9
            (0x43, 0x6A), (0x45, 0x6B), (0x4E, 0x6D), (0x41, 0x6E), (0x4B, 0x6F),  // keypad * + - . /
        ]
        for (code, vk) in named { table[code] = vk }
        return table
    }()

    /// Names for `display`; any other key shows as its VK number.
    static let keyNames: [UInt32: String] = {
        var names: [UInt32: String] = [0x20: "Space", 0x0D: "Enter", 0x09: "Tab", 0x08: "Backspace", 0x1B: "Esc",
                                       0x2D: "Insert", 0x24: "Home", 0x21: "PageUp", 0x2E: "Delete", 0x23: "End",
                                       0x22: "PageDown", 0x25: "Left", 0x27: "Right", 0x28: "Down", 0x26: "Up"]
        for vk in UInt32(0x30)...0x39 { names[vk] = String(UnicodeScalar(UInt8(vk))) }
        for vk in UInt32(0x41)...0x5A { names[vk] = String(UnicodeScalar(UInt8(vk))) }
        for index in UInt32(0)..<20 { names[0x70 + index] = "F\(index + 1)" }
        return names
    }()
}

/// #2574: the seam around RegisterHotKey and UnregisterHotKey. Each returns nil on success, else GetLastError's code.
public protocol HotKeySystem: AnyObject {
    func register(id: Int32, modifiers: UInt32, virtualKey: UInt32) -> UInt32?
    func unregister(id: Int32) -> UInt32?
}

/// #2574: the shell's hotkeys by id. `bind` registers (unregistering the id's old combo first), WM_HOTKEY runs the
/// id's action through `handleHotKey`, `unbindAll` releases every one at quit.
@MainActor
public final class HotKeyRegistry {
    /// ERROR_HOTKEY_ALREADY_REGISTERED (WinError.h): another app (or another id of this one) holds the combo.
    public static let errorAlreadyRegistered: UInt32 = 1409
    /// The highest id an application may register (RegisterHotKey: 0x0000 through 0xBFFF).
    public static let maxId: Int32 = 0xBFFF
    /// The launcher's id.
    public static let launcherId: Int32 = 1
    /// #2571: the clipboard history list's id.
    public static let clipboardHistoryId: Int32 = 2

    private struct Binding {
        let hotKey: WindowsHotKey
        let label: String
        let action: @MainActor () -> Void
    }

    private let system: any HotKeySystem
    private var bindings: [Int32: Binding] = [:]
    /// #2579 (QA q1583 n3): the combo and error of an id's last refused `bind`, until it binds or is unbound; the
    /// tray's item shows it (`menuTitle`).
    private var refusals: [Int32: (hotKey: WindowsHotKey, error: UInt32)] = [:]
    /// Where failures are told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }

    public init(system: any HotKeySystem) {
        self.system = system
    }

    /// The ids bound now, ascending.
    public var boundIds: [Int32] { bindings.keys.sorted() }

    /// The hotkey bound to `id`, if any.
    public func hotKey(for id: Int32) -> WindowsHotKey? { bindings[id]?.hotKey }

    /// Registers `hotKey` with MOD_NOREPEAT under `id`; an id already bound is unregistered first (the combo changed).
    /// False, reported, when RegisterHotKey refused it (the Mac's rejected combo) or `id` is outside 0...0xBFFF.
    @discardableResult
    public func bind(id: Int32, hotKey: WindowsHotKey, label: String, action: @escaping @MainActor () -> Void) -> Bool {
        guard id >= 0, id <= Self.maxId else {
            report("hotkey \(label): id \(id) is outside 0...0xBFFF")
            return false
        }
        // unbind also clears the id's refusal; a refusal below records it again.
        unbind(id: id)
        if let error = system.register(id: id, modifiers: hotKey.modifiers | WindowsHotKey.Modifier.noRepeat,
                                       virtualKey: hotKey.virtualKey) {
            report(Self.rejection(label: label, hotKey: hotKey, error: error))
            refusals[id] = (hotKey, error)
            return false
        }
        bindings[id] = Binding(hotKey: hotKey, label: label, action: action)
        return true
    }

    /// #2579: settings.json changed. Binds `hotKey` unless `id` is already bound to exactly it (no Unregister and
    /// Register for an unchanged combo, so a reload never drops a working hotkey). A combo refused before is tried
    /// again. Returns what `bind` returned, or true when nothing changed.
    @discardableResult
    public func bindIfChanged(id: Int32, hotKey: WindowsHotKey, label: String,
                              action: @escaping @MainActor () -> Void) -> Bool {
        if bindings[id]?.hotKey == hotKey { return true }
        return bind(id: id, hotKey: hotKey, label: label, action: action)
    }

    /// #2579 (QA q1583 n3): the tray item for `id`: "<title>\t<combo>" while bound (Win32 menus right-align the text
    /// after a tab), "<title> (<combo> is taken by another app)" after ERROR_HOTKEY_ALREADY_REGISTERED (PowerToys Run
    /// holds Alt+Space by default), "<title> (<combo> unavailable, error N)" after another refusal, else `title`.
    public func menuTitle(id: Int32, title: String) -> String {
        if let binding = bindings[id] { return "\(title)\t\(binding.hotKey.display)" }
        guard let refusal = refusals[id] else { return title }
        if refusal.error == Self.errorAlreadyRegistered {
            return "\(title) (\(refusal.hotKey.display) is taken by another app)"
        }
        return "\(title) (\(refusal.hotKey.display) unavailable, error \(refusal.error))"
    }

    /// UnregisterHotKey for `id`; nothing when it is not bound. A failure is reported.
    public func unbind(id: Int32) {
        refusals[id] = nil
        guard let binding = bindings.removeValue(forKey: id) else { return }
        if let error = system.unregister(id: id) {
            report("hotkey \(binding.label): UnregisterHotKey(\(binding.hotKey.display)) failed, error \(error)")
        }
    }

    /// Every bound id, at quit.
    public func unbindAll() {
        for id in boundIds { unbind(id: id) }
    }

    /// WM_HOTKEY: runs the action bound to the id in `wParam`. False when no id of this registry matches (the system's
    /// own negative ids, IDHOT_SNAPWINDOW and IDHOT_SNAPDESKTOP, arrive as huge unsigned values and match none).
    @discardableResult
    public func handleHotKey(wParam: UInt64) -> Bool {
        guard wParam <= UInt64(Self.maxId), let binding = bindings[Int32(wParam)] else { return false }
        binding.action()
        return true
    }

    /// What `report` gets for a refused combo: like the Mac's log line, the action, the combo and the error, with the
    /// likely cause spelled out for ERROR_HOTKEY_ALREADY_REGISTERED.
    static func rejection(label: String, hotKey: WindowsHotKey, error: UInt32) -> String {
        if error == errorAlreadyRegistered {
            return "hotkey \(label): \(hotKey.display) is already registered by another app "
                + "(ERROR_HOTKEY_ALREADY_REGISTERED); \(label) has no hotkey until that app releases it"
        }
        return "hotkey \(label): RegisterHotKey(\(hotKey.display)) failed, error \(error)"
    }
}

#if os(Windows)
/// #2574: the real RegisterHotKey and UnregisterHotKey on `window` (the loop's message-only window), whose thread gets
/// WM_HOTKEY.
public final class Win32HotKeySystem: HotKeySystem {
    private let window: HWND?

    public init(window: HWND?) {
        self.window = window
    }

    public func register(id: Int32, modifiers: UInt32, virtualKey: UInt32) -> UInt32? {
        RegisterHotKey(window, id, UINT(modifiers), UINT(virtualKey)) ? nil : UInt32(GetLastError())
    }

    public func unregister(id: Int32) -> UInt32? {
        UnregisterHotKey(window, id) ? nil : UInt32(GetLastError())
    }
}
#endif

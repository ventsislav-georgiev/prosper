// #2750 (plan #2745 phase 5): moved from ProsperApp/Extensions/ExtensionSystemServices.swift.
import Carbon
import Foundation
import os

/// Persisted (default level) so a reverted layout can be diagnosed after the fact:
/// /usr/bin/log show --last 1h --predicate 'process == "ProsperApp" AND subsystem == "eu.illegible.prosper" AND category == "inputswitch"'
private let inputSwitchLog = Logger(subsystem: "eu.illegible.prosper", category: "inputswitch")

/// Keyboard input source via Carbon TIS (§F). Reads are open; set is privileged.
package enum KeyboardSource {
    package static func currentSourceID() -> String {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return "" }
        return id(of: src) ?? ""
    }

    /// #3163: the key that types w with Command held in the layout in use; nil: none of its keys does, or the layout has no
    /// data of its own. For an input method it is the layout under it. Reads only, on the main thread as every TIS call.
    package static func keyOfCommandW() -> UInt16? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let keyboard = UInt32(LMGetKbdType()), held = UInt32(cmdKey >> 8) & 0xff
        return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            key(of: "w") { code in
                var dead: UInt32 = 0, count = 0, text = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), held, keyboard,
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, text.count, &count, &text)
                return status == noErr ? String(utf16CodeUnits: text, count: min(count, text.count)) : nil
            }
        }
    }

    /// The first key whose text is `letter`; `text` is asked for the 128 keys a keyboard can have.
    package static func key(of letter: String, text: (UInt16) -> String?) -> UInt16? {
        (0..<128).first { text($0)?.lowercased() == letter }
    }

    package static func layoutsJSON() -> String {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return "[]" }
        // Only selectable sources: TISCreateInputSourceList(_, false) returns ALL
        // installed sources incl. ones disabled in System Settings. Offering an
        // unselectable source in the picker makes setSource fail forever — the
        // hot path then retries the failing select on every focus change.
        let arr = list.compactMap { src -> [String: String]? in
            guard isSelectable(src), let i = id(of: src) else { return nil }
            return ["id": i, "name": name(of: src) ?? i]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }

    // Bumped on every setSource AND every app activation (main thread only). A
    // scheduled re-assert checks this to drop itself once a newer set or a focus
    // change has happened — so a delayed re-apply for app A never clobbers app B.
    nonisolated(unsafe) private static var setGeneration = 0

    /// Focus moved: pending re-asserts belong to the previous app. Called from
    /// `SystemEventWatchers.emitAppActivated` for every activation (#431).
    package static func supersedeReasserts() { setGeneration += 1 }

    /// Test seams for the TIS read/select inside setSource and its re-asserts —
    /// tests must never touch the real input source.
    package nonisolated(unsafe) static var readCurrent: () -> String = currentSourceID
    package nonisolated(unsafe) static var select: (String) -> Bool = selectSource

    package static func setSource(_ wantedID: String) -> Bool {
        setGeneration += 1
        let gen = setGeneration
        let before = readCurrent()
        let ok = select(wantedID)
        inputSwitchLog.log("set gen=\(gen) want=\(wantedID, privacy: .public) was=\(before, privacy: .public) ok=\(ok)")
        // macOS keeps a per-app remembered input source and restores it
        // ASYNCHRONOUSLY up to ~1s after the app activates — clobbering the set we
        // just did, so the layout flips to the right one then reverts a moment
        // later. Re-assert at a few points until it sticks. Each re-apply is
        // guarded by the generation, which a newer setSource OR any app activation
        // advances (`supersedeReasserts`), and is a no-op once the current source
        // already matches, so steady state is free. The activation bump covers
        // on_app skipping set_source for the next app (no override/default, or
        // already matching), which would otherwise leave a stale re-assert armed.
        // NOT `frontmostApplication`: it lags didActivateApplication (#431 probe:
        // Slack's activation arrived while it still named Ghostty), so a pid captured
        // here could be the PREVIOUS app — both re-asserts then stood down and
        // macOS's clobber stuck, leaving Slack on the default layout.
        for delay in [0.25, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard gen == setGeneration else {
                    inputSwitchLog.log("reassert gen=\(gen) +\(delay)s dropped (now \(setGeneration))")
                    return
                }
                let now = readCurrent()
                if now == wantedID {
                    inputSwitchLog.log("reassert gen=\(gen) +\(delay)s matching \(now, privacy: .public)")
                } else {
                    let ok = select(wantedID)
                    inputSwitchLog.log("reassert gen=\(gen) +\(delay)s selected \(wantedID, privacy: .public) was=\(now, privacy: .public) ok=\(ok)")
                }
            }
        }
        return ok
    }

    private static func selectSource(_ wantedID: String) -> Bool {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return false }
        for src in list where id(of: src) == wantedID {
            return TISSelectInputSource(src) == noErr
        }
        return false
    }

    // TISSelectInputSource succeeds only when the source is BOTH select-capable
    // (type allows it — input-mode parents etc. are not) AND enabled in System
    // Settings. Filtering on only one lets a disabled source into the picker, which
    // then fails to select forever on the hot path. Require both.
    private static func isSelectable(_ src: TISInputSource) -> Bool {
        boolProp(src, kTISPropertyInputSourceIsSelectCapable) && boolProp(src, kTISPropertyInputSourceIsEnabled)
    }
    private static func boolProp(_ src: TISInputSource, _ key: CFString) -> Bool {
        guard let ptr = TISGetInputSourceProperty(src, key) else { return false }
        return Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue() == kCFBooleanTrue
    }
    private static func id(of src: TISInputSource) -> String? {
        property(src, kTISPropertyInputSourceID)
    }
    private static func name(of src: TISInputSource) -> String? {
        property(src, kTISPropertyLocalizedName)
    }
    private static func property(_ src: TISInputSource, _ key: CFString) -> String? {
        guard let ptr = TISGetInputSourceProperty(src, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }
}

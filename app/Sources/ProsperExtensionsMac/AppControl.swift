// #2750 (plan #2745 phase 5): moved from ProsperApp/Extensions/ExtensionSystemServices.swift.
import AppKit
import ApplicationServices
import Foundation

/// Running-app control + frontmost/window reads via NSWorkspace + Accessibility.
@MainActor
package enum AppControl {

    private static func match(_ s: String) -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications
        return apps.first { $0.bundleIdentifier == s }
            ?? apps.first { $0.localizedName?.caseInsensitiveCompare(s) == .orderedSame }
    }

    /// Launch the app if not running, else activate it. Accepts a bundle id or a
    /// localized name (path / .app name fall back to `open`).
    ///
    /// Always routes through `NSWorkspace.openApplication` (LaunchServices), even
    /// for a running app, instead of `NSRunningApplication.activate`. Reason:
    /// `activate` is ignored when WE (Prosper) are a background app and a third
    /// app is frontmost — macOS's focus-stealing guard — so a hotkey-triggered
    /// `launchOrFocus("Ghostty")` did NOTHING unless Prosper itself was frontmost.
    /// LaunchServices performs the activation on our behalf and is not subject to
    /// that restriction, so it focuses a running instance from the background too.
    /// The app bundle `nameOrBundleID` points at, if this Mac has one: the running
    /// instance's bundle, else LaunchServices' answer for a bundle id, else a path.
    /// `nil` means only the by-name last resort in `launchOrFocus` could still find
    /// it — which is also the signal callers use to decide an app shortcut synced
    /// from another Mac has nothing to launch here.
    package static func resolvedBundleURL(_ nameOrBundleID: String) -> URL? {
        let ws = NSWorkspace.shared
        if let running = match(nameOrBundleID)?.bundleURL { return running }
        if nameOrBundleID.contains("."),
           let byID = ws.urlForApplication(withBundleIdentifier: nameOrBundleID) { return byID }
        let p = (nameOrBundleID as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        return nil
    }

    package static func launchOrFocus(_ nameOrBundleID: String) {
        let ws = NSWorkspace.shared
        guard let url = resolvedBundleURL(nameOrBundleID) else {
            // Last resort: LaunchServices by display name. `open -a` is the
            // non-deprecated stand-in for launchApplication(_:) (no URL API takes a name).
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-a", nameOrBundleID])
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true // launch if needed AND bring frontmost (works from background)
        ws.openApplication(at: url, configuration: cfg)
    }

    /// `{ name, bundleID, pid }` of the frontmost app, or `{}` when there is none.
    /// Served from `FrontmostApp.shared` — an eventtap extension calls this on every
    /// keystroke inside the CGEventTap callback, where the LaunchServices XPC behind
    /// `localizedName` is fatal (see `FrontmostApp`).
    package static func frontmostJSON() -> String {
        guard let app = FrontmostApp.shared.current else { return "{}" }
        return json([
            "name": app.name,
            "bundleID": app.bundleID,
            "pid": app.pid,
        ])
    }

    package static func hide(bundleID: String) { match(bundleID)?.hide() }

    /// AX window count for the app. Requires Accessibility; 0 when unavailable.
    /// Bounds the cross-process AX call to 0.25s: the default timeout is ~6s, and a
    /// hung target app would otherwise stall the caller that long — fatal if a config
    /// ever calls this from an eventtap (synchronous, on the CGEvent-tap main thread).
    // ponytail: kAXWindowsAttribute counts standard windows incl. minimized ones, so
    // hideAppIfNoWindows treats a minimize-to-Dock like an open window. Matches the
    // common Hammerspoon idiom; filter on AXMinimized per-window if that distinction
    // ever matters.
    package static func windowCount(bundleID: String) -> Int {
        guard let app = match(bundleID) else { return 0 }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return 0 }
        return windows.count
    }

    private static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}

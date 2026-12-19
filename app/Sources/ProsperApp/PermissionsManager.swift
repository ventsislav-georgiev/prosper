import ProsperExtensionsMac
import AppKit
import ApplicationServices
import EventKit
import ServiceManagement
import UserNotifications

/// Accessibility trust + System Settings deep links.
enum PermissionsManager {

    /// Returns whether the process is currently trusted for Accessibility.
    static func isAccessibilityTrusted() -> Bool {
        return AXIsProcessTrusted()
    }

    /// Whether the app currently holds Full Disk Access. There is no preflight API
    /// for FDA, so we attempt a TCC-protected read: TCC fails it with EPERM until
    /// FDA is granted (`access()`/`isReadableFile` only see POSIX bits and lie).
    /// macOS 27 no longer exposes the user TCC.db, so we list `~/Library/Mail` and
    /// `~/Library/Safari` instead. Read-only and cheap; safe on any thread.
    static func hasFullDiskAccess() -> Bool {
        fullDiskAccessDecision(lazy: realFDAProbes)
    }

    /// The two real probes, unevaluated: each reads a TCC-protected directory only
    /// when called. Tests never use these.
    static var realFDAProbes: [() -> FDAProbeResult] { ["Library/Mail", "Library/Safari"].map { path in
        { () -> FDAProbeResult in
            let dir = (NSHomeDirectory() as NSString).appendingPathComponent(path)
            do {
                _ = try FileManager.default.contentsOfDirectory(atPath: dir)
                return .readable
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return .missing
            } catch {
                return .denied
            }
        }
    } }

    enum FDAProbeResult { case readable, denied, missing }

    /// A missing directory says nothing about the grant, so try the next probe;
    /// the first probe that exists decides. All probes missing reads as no FDA.
    static func fullDiskAccessDecision(_ probes: [FDAProbeResult]) -> Bool {
        fullDiskAccessDecision(lazy: probes.map { r in { r } })
    }

    /// Same rule, but a probe runs only when every earlier one was missing.
    static func fullDiskAccessDecision(lazy probes: [() -> FDAProbeResult]) -> Bool {
        for probe in probes {
            let r = probe()
            if r != .missing { return r == .readable }
        }
        return false
    }

    /// Opens the Full Disk Access privacy pane in System Settings.
    static func openFullDiskAccessSettings() {
        openSettings("com.apple.preference.security?Privacy_AllFiles")
    }

    // MARK: - Extension-declared permissions

    /// Whether a named extension permission (manifest / settings `permission`
    /// control) is currently granted. Unknown names read as not granted.
    static func isGranted(_ permission: String) -> Bool {
        switch permission {
        case "full-disk-access": return hasFullDiskAccess()
        case "accessibility": return isAccessibilityTrusted()
        // openlid's privileged lid-sleep daemon: "granted" == nothing for the user
        // to do in System Settings. The daemon registers lazily and auto-enables, so
        // a not-yet-registered helper still needs no user action — only a pending
        // Login-Items approval is actionable. (NOT isEnabled, which means "actively
        // registered + enabled" and gates re-pin/heal.)
        case "lid-helper": return LidSleepHelper.permissionResolved
        case "calendar":
            return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        // Automation is per-target, and Finder is the only app Prosper scripts, so
        // the Finder grant IS this permission. `askUser: false` matters: this is
        // read while drawing a settings row, and a consent dialog raised by merely
        // LOOKING at the row would be the app nagging.
        case "automation": return Scripting.consentToAutomate(bundleID: "com.apple.finder", askUser: false)
        default: return false
        }
    }

    /// Authoritative re-read of a permission, bypassing any cache. OFF-MAIN ONLY —
    /// for lid-helper this does the blocking `SMAppService.status` IPC (and refreshes
    /// the cache `isGranted` serves). Other permissions are already direct checks, so
    /// this just forwards. The settings row calls this after showing the cached value
    /// so a stale cache self-heals.
    static func refreshGranted(_ permission: String) -> Bool {
        switch permission {
        case "lid-helper": return LidSleepHelper.refreshPermissionResolved()
        default: return isGranted(permission)
        }
    }

    /// Opens System Settings to the pane for a named extension permission.
    static func openSettings(forPermission permission: String) {
        switch permission {
        case "full-disk-access": openFullDiskAccessSettings()
        case "accessibility": openAccessibilitySettings()
        case "screen-recording": openScreenRecordingSettings()
        // Registers the daemon if needed (first time) and opens Login Items so the
        // user can approve it. ensureRegistered() opens the pane itself when the
        // status is .requiresApproval; do it unconditionally here too in case it
        // is already registered but the user toggled it off.
        case "lid-helper":
            // ensureRegistered runs the blocking SMAppService work off-main and
            // opens Login Items itself when approval is needed; always surface the
            // pane so the user can manage it even when already registered.
            Task { @MainActor in
                _ = await LidSleepHelper.ensureRegistered(presentModal: false)
                SMAppService.openSystemSettingsLoginItems()
            }
        case "calendar": openSettings("com.apple.preference.security?Privacy_Calendars")
        case "automation": openAutomationSettings()
        default: break
        }
    }

    /// Human-readable label for a permission key (for the Settings UI).
    static func label(forPermission permission: String) -> String {
        switch permission {
        case "full-disk-access": return "Full Disk Access"
        case "accessibility": return "Accessibility"
        case "screen-recording": return "Screen Recording"
        case "lid-helper": return "Background Helper"
        case "calendar": return "Calendars"
        case "automation": return "Automation"
        default: return permission
        }
    }

    /// Why an extension needs this permission — shown as the row subtitle
    /// regardless of grant state (the badge reports granted/not). Extensions can
    /// override with their own `subtitle`.
    static func reason(forPermission permission: String) -> String {
        switch permission {
        case "full-disk-access": return "Lets Prosper read the Safari bookmarks file; other browsers import without it."
        case "accessibility": return "Lets Prosper read the focused window and post the keystrokes that drive shortcuts."
        case "screen-recording": return "Lets Prosper capture on-screen text for OCR-based features."
        case "lid-helper": return "A privileged login item applies the lid-closed sleep override (needs a one-time approval)."
        case "calendar": return "Lets Prosper read your calendars and events for the menu bar calendar."
        case "automation": return "Lets Prosper ask Finder what is selected and move it — needed for \u{2318}X / \u{2318}V in Finder."
        default: return "Required for this extension to function."
        }
    }

    /// Reports whether the app may currently post user notifications. `.authorized`
    /// and `.provisional` both count as granted; `.denied`/`.notDetermined` do not.
    static func notificationStatus() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional
    }

    /// Returns whether trusted, optionally prompting the user with the system
    /// dialog if not yet trusted.
    @discardableResult
    static func ensureAccessibilityTrust(prompt: Bool) -> Bool {
        // kAXTrustedCheckOptionPrompt is "AXTrustedCheckOptionPrompt"; referenced
        // by literal to avoid the non-Sendable global under Swift 6 checking.
        let options: CFDictionary = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// The app's bundle identifier, used to target `tccutil` resets.
    static var bundleID: String { Bundle.main.bundleIdentifier ?? "eu.illegible.prosper" }

    /// Clears this app's TCC grant for a privacy service via `tccutil reset`,
    /// so the caller can re-request a fresh grant. Fixes the "toggle is ON but
    /// the app still isn't trusted" state: an ad-hoc-signed rebuild has a new
    /// code signature, so macOS's existing grant (keyed to the old signature)
    /// no longer matches the running binary. Resetting purges the stale entry
    /// and a fresh grant binds to the current binary. `service` is the TCC key
    /// (e.g. "Accessibility"). No-op (returns false) in unbundled CLI runs with
    /// no bundle identifier.
    @discardableResult
    static func resetPrivacyGrant(service: String) -> Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", service, bundleID]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Opens the Accessibility privacy pane in System Settings.
    static func openAccessibilitySettings() {
        openSettings("com.apple.preference.security?Privacy_Accessibility")
    }

    /// Opens the Automation privacy pane (Finder scripting for the Finder shortcuts).
    static func openAutomationSettings() {
        openSettings("com.apple.preference.security?Privacy_Automation")
    }

    /// Opens the Screen Recording privacy pane (needed for vision context).
    static func openScreenRecordingSettings() {
        openSettings("com.apple.preference.security?Privacy_ScreenCapture")
    }

    /// Opens the Notifications pane in System Settings.
    static func openNotificationSettings() {
        openSettings("com.apple.preference.notifications")
    }

    private static func openSettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}

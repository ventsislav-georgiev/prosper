import AppKit
import Carbon.HIToolbox

/// macOS Secure Event Input: engaged by password fields and password managers to
/// block event taps and keylogging. While it is on, Prosper cannot observe
/// keystrokes (the tap goes silent) and must not try to complete. This helper
/// answers "is it on?" and "who is holding it?" — the latter matters because a
/// crashed/backgrounded app can hold Secure Input indefinitely and silently kill
/// completions everywhere; naming the culprit lets the user fix it.
package enum SecureInput {

    /// Whether Secure Event Input is currently engaged by any process.
    package static var isActive: Bool {
        IsSecureEventInputEnabled()
    }

    /// Localized name of the app holding Secure Input, when identifiable.
    /// macOS names the first holder only, however many there are, and goes on
    /// naming it after it has quit; a pid that is no running app gives no name.
    package static func culpritName() -> String? {
        guard let pid = culpritPID(session: CGSessionCopyCurrentDictionary() as? [String: Any]) else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.localizedName
    }

    /// The holder's pid in the window server's session dictionary, which has the
    /// key only while Secure Input is on. Nil for anything that cannot be a pid.
    package static func culpritPID(session: [String: Any]?) -> pid_t? {
        guard let raw = session?["kCGSSessionSecureInputPID"] as? Int,
              let pid = pid_t(exactly: raw), pid > 0
        else { return nil }
        return pid
    }
}

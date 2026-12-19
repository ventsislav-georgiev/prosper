// #2750 (plan #2745 phase 5): moved from ProsperApp/Extensions/ExtensionSystemServices.swift.
import Carbon
import Foundation

/// AppleScript / JXA execution (§P). Privileged — same trust domain as host.shell.
package enum Scripting {
    /// Run an AppleScript source string. Returns JSON { ok, output, error }.
    package static func runAppleScript(_ source: String) -> String {
        let result = run(source)
        let obj: [String: Any] = ["ok": result.ok, "output": result.output, "error": result.error]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return #"{"ok":false}"# }
        return s
    }

    /// Run an AppleScript IN THIS PROCESS, keeping the AppleScript error number so
    /// callers can tell a specific failure (a name collision, a declined Automation
    /// consent at -1743/-1744) apart from a generic one. Blocks the calling thread
    /// until the target app replies — call it off-main.
    package static func run(_ source: String) -> (ok: Bool, output: String, error: String, errorNumber: Int?) {
        var errorInfo: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        if let err = errorInfo {
            return (false, "",
                    (err[NSAppleScript.errorMessage] as? String) ?? "script error",
                    err[NSAppleScript.errorNumber] as? Int)
        }
        return (true, result?.stringValue ?? "", "", nil)
    }

    /// True when this app may script `bundleID`. Undetermined → shows the system
    /// prompt (attributed to this app); granted → returns at once; denied → false
    /// without nagging. Sending the events in-process rather than via `osascript`
    /// is what attributes the Automation consent to Prosper itself, so it survives
    /// updates and is re-requested if it was lost.
    ///
    /// From vorssaint-utils `Sources/Vorssaint/Services/ShellSupport.swift`
    /// (`AppleScriptRunner.consentToAutomate`, GPL-3.0, Copyright (C) 2026
    /// Vorssaint); `askUser` is threaded through so a Settings row can READ the
    /// grant without popping a dialog at the user mid-scroll.
    ///
    /// Blocks while the prompt is up — call it off-main.
    package static func consentToAutomate(bundleID: String, askUser: Bool = true) -> Bool {
        var target = AEAddressDesc()
        let created = bundleID.withCString { ptr in
            AECreateDesc(typeApplicationBundleID, ptr, bundleID.utf8.count, &target)
        }
        guard created == noErr else { return false }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, askUser) == noErr
    }
}

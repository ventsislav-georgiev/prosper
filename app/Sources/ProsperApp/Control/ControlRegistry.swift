import Foundation
import ProsperEngineKernel
import ProsperControl

/// #2646 (docs/prosper-as-library.md section 3 step 13, phase 1): the registry's types, the server and the CLI are the
/// ProsperControl target. Prosper's half: the commands it serves (`standard()`) and its change log (ControlChanges, the
/// registry's change log port, which names the calling session through ControlSessions.sender).
extension ControlRegistry {
    /// #1808: where mutating commands log their changes and undos; rows swap in their own. The registry's change log
    /// port when it is a ControlChanges, else the app's shared log (a bare `ControlRegistry()`, as before #2646).
    var changes: ControlChanges {
        get { (changeLog as? ControlChanges) ?? ControlChanges.shared }
        set { changeLog = newValue }
    }

    /// The registry the app serves.
    static func standard() -> ControlRegistry {
        var r = ControlRegistry()
        r.changes = ControlChanges.shared   // #2646: the change log port, which also names the sender
        r.register(ControlCommand(name: "describe", summary: "List every command with its summary, arguments and whether it changes state; pass command to get one.",
                                  args: ["command": ControlArg(type: "string", summary: "one command's name: returns just that entry")],
                                  mutates: false) { reg, a in try reg.describe(command: { if case .string(let n)? = a["command"] { return n } else { return nil } }()) })
        r.register(ControlCommand(name: "ping", summary: "Check that Prosper is running and answering.",
                                  args: [:], mutates: false) { _, _ in .string("pong") })
        r.register(ControlCommand(name: "version", summary: "Prosper's version and build number.",
                                  args: [:], mutates: false) { _, _ in
            .object(["version": .string(AppInfo.shortVersion), "build": AppInfo.buildNumber.map { .string($0) } ?? .null])
        })
        r.register(ControlCommand(name: "log", summary: "The last changes agents made to Prosper, oldest first, with whether each was undone.",
                                  args: [:], mutates: false) { reg, _ in reg.changes.logJSON })
        ControlRegistry.registerActions(&r)
        ControlRegistry.registerSettings(&r)
        ControlRegistry.registerExtensions(&r)
        ControlRegistry.registerSessions(&r)
        ControlRegistry.registerXray(&r)
        ControlRegistry.registerXrayReads(&r)
        ControlRegistry.registerSessionsTalk(&r)
        ControlRegistry.registerSessionsEdit(&r)
        ControlRegistry.registerSessionsRead(&r)
        ControlRegistry.registerLayouts(&r)
        ControlRegistry.registerAgentPool(&r)
        ControlRegistry.registerInfo(&r)
        ControlRegistry.registerSnippets(&r)
        ControlRegistry.registerNav(&r)
        ControlRegistry.registerAgentPoolHold(&r)
        ControlRegistry.registerClipboard(&r)
        ControlRegistry.registerSessionGroups(&r)
        ControlRegistry.registerRemote(&r)
        ControlRegistry.registerKits(&r)
        ControlRegistry.registerPerf(&r)
        r.register(ControlTextViewer.command)
        return r
    }
}

/// #2646: the change log port. The sender is the calling session's shown title (#2047), one pass over the live sessions.
extension ControlChanges: ControlChangeLog {
    func sender(for session: String) -> String? { ControlSessions.sender(session) }
}

/// #2646: Prosper's server serves its standard registry (the server itself is ProsperControl's).
extension ControlServer {
    convenience init(path: String) { self.init(path: path, registry: .standard()) }

    /// Off main, once, from AppDelegate's launch path; never under XCTest (ProsperControl's startShared).
    static func startShared() { startShared { .standard() } }
}

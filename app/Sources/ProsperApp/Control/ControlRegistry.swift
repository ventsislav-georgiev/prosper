import Foundation
import ProsperEngineKernel
import ProsperControl
import ProsperEngine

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
        r.trapsOnDuplicate = true   // #2740: Prosper registers each name once (a debug build traps on a second)
        r.changes = ControlChanges.shared   // #2646: the change log port, which also names the sender
        r.offMessage = ControlChanges.offError   // #2728 (n1): Prosper's switch is in Settings; the framework's is neutral
        r.sessionFolders = { AgentIsland.liveSocketDirs() }   // #3046: where the listed sessions have their sockets
        ControlRegistry.registerDescribe(&r)     // #2728: ProsperControl's (text unchanged, Fixtures/ctl-describe.json)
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
        // #2736: sessions.list/get/transcript, xray.chapters/tasks/memory/recap; #2737: sessions.wait/screen, xray.search/ref;
        // #2738: sessions.new/stop/restart/history/say/interrupt/prompt; #2758: sessions.rename/model/effort, history.pin/unpin
        DCHControl.register(&r, port: AppDCHControlPort())
        ControlRegistry.registerSessions(&r)
        ControlRegistry.registerLayouts(&r)
        ControlRegistry.registerAgentPool(&r)   // #2739: pool.* and ccpool.*, reads and hold/release, defined in ProsperEngine/Control
        ControlRegistry.registerInfo(&r)
        ControlRegistry.registerProcesses(&r)   // #3197: procs.list, while Process Inspector is on
        ControlRegistry.registerMacReads(&r)    // #3437: the log, connections, jobs and the Mac itself, likewise
        ControlRegistry.registerSnippets(&r)
        ControlRegistry.registerNav(&r)
        ControlRegistry.registerClipboard(&r)
        ControlRegistry.registerSessionGroups(&r)
        ControlRegistry.registerRemote(&r)
        ControlRegistry.registerKits(&r)
        ControlRegistry.registerPerf(&r)
        ControlRegistry.registerWeb(&r)   // #2791: web.*, refused until the person turns the browser pane on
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

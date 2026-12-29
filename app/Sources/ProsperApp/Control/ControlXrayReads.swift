import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// #1860: xray.chapters, xray.tasks, xray.memory and xray.recap, read-only, for a live session named by `session` or
/// `cwd`, through ControlXray's reader (the gate, the target, the drawer's runner), deadline (`timeout`) and caps. Each
/// answer is parsed by the drawer's own parser (XrayChapters, XrayTasks, XrayMemory, XrayRecap) off main, and only a
/// bounded page of it goes out: ControlXray.maxRows rows, each string capped (snippetCap). On demand only.
/// #2756: the texts, shapers, parses and exit reading are DCHControl's (ProsperEngine/Control/DCHControl+XrayReads.swift),
/// shared with the engine's port; these names read them. `read` (the app's runner and gate) and the `now` seam stay.
@MainActor
enum ControlXrayReads {
    /// The clock xray.recap's default `since` reads. Rows fix it.
    static var now: @Sendable () -> Date = { Date() }

    static let badSince = DCHControl.badSince
    static let defaultAway = DCHControl.defaultAway
    static let noTasks = DCHControl.noTasks
    static let noMemory = DCHControl.noMemory
    static let noChapters = DCHControl.noChapters
    static let noRecap = DCHControl.noRecap
    static let recapNeeds = DCHControl.recapNeeds
    static let cannotRead = DCHControl.cannotRead
    static let refused = DCHControl.refused
    static let tooLarge = DCHControl.tooLarge

    /// One read: `args` (built from the target) runs through the drawer's runner under the deadline; exit 0's bytes are
    /// parsed off main by `parse` (nil: the answer did not read, `failed`). Other exits are takeChapters' and takeSearch's.
    static func read(_ cmd: String, _ args: [String: ControlJSON], failed: String, argv: (XrayTarget, [Int]?) -> [String],
                     parse: @escaping @Sendable (Data) -> ControlJSON?) async throws -> ControlJSON {
        let (t, dch, run) = try ControlXray.reader(args)
        let wait = try ControlXray.timeout(args)
        let a = argv(t, XrayPanels.hostVersion), env = t.env, remote = t.dir == nil
        let work: @MainActor @Sendable () async -> Result<ControlJSON, ControlError> = {
            let r = await run(dch, a, env)
            let out = r.out
            let json = r.status == 0 ? await Task.detached(priority: .userInitiated) { parse(out) }.value : nil
            return DCHControl.readAnswer(r.status, json, failed: failed, unreached: ControlXray.unreached(r.status, remote: remote))
        }
        // the deadline: one line, so a mutant can drop it (M-noDeadline)
        return try await ControlXray.within(wait, cmd, settles: false, work)
    }

    nonisolated static func at(_ d: Date?) -> ControlJSON { DCHControl.at(d) }
    nonisolated static func str(_ s: String?, _ max: Int = ControlXray.snippetCap) -> ControlJSON { DCHControl.str(s, max) }

    // MARK: xray.chapters

    static func chapters(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        try await read("xray.chapters", args, failed: noChapters, argv: { $0.chaptersArgs(dch: $1) }) { DCHControl.chaptersParse($0) }
    }

    nonisolated static func chaptersJSON(_ list: [TranscriptOutline.Chapter]) -> ControlJSON { DCHControl.chaptersJSON(list) }

    // MARK: xray.tasks

    static func tasks(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        try await read("xray.tasks", args, failed: noTasks, argv: { $0.args("tasks", dch: $1) }) { DCHControl.tasksParse($0) }
    }

    nonisolated static func tasksJSON(_ t: XrayTasks) -> ControlJSON { DCHControl.tasksJSON(t) }

    // MARK: xray.memory

    static func memory(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        try await read("xray.memory", args, failed: noMemory, argv: { $0.args("memory", dch: $1) }) { DCHControl.memoryParse($0) }
    }

    nonisolated static func memoryJSON(_ m: XrayMemory) -> ControlJSON { DCHControl.memoryJSON(m) }

    // MARK: xray.recap

    /// `since` (epoch seconds, default 24 h ago); dch 1.113.0+ only (XrayRecap.supported), as the drawer's strip.
    static func sinceDate(_ args: [String: ControlJSON]) throws -> Date { try DCHControl.sinceDate(args, now: now) }

    static func recap(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        guard XrayRecap.supported(XrayPanels.probed?.version) else { throw ControlError(recapNeeds) }
        let since = try sinceDate(args)
        return try await read("xray.recap", args, failed: noRecap, argv: { $0.sinceArgs(since, dch: $1) }) { DCHControl.recapParse($0) }
    }

    nonisolated static func recapJSON(_ r: XrayRecap) -> ControlJSON { DCHControl.recapJSON(r) }
}

// #3312: a renamed session group keeps the sessions placed in it by hand. dch keeps such a choice by the group's NAME, in
// each session's `.group` file (ended sessions' records too), so a new name in its config alone leaves them behind.
// `dch --group-rename <old> <new> --json` rewrites the config's lines of that group, then those files. Pure but for the
// injected call and the one small config file of a second socket dir; every function runs off main, on the config queue.

import ProsperDCH
import Foundation

enum DchGroupRename {
    /// `--group-rename` came with the by-hand groups (#2059 contract): dch 1.196.0, as `--group-set`.
    static let minimum = AgentIsland.groupSetMinimum

    struct Step: Equatable, Sendable { let old: String, new: String }

    /// What one rename came to, over all socket dirs: the sessions and records moved, "ok" or "failed", and dch's reason
    /// ("bad_name", "no_group", "exists", "io_error"), `noAnswer`, or "" with ok.
    struct Answer: Equatable, Sendable {
        var moved: Int, result: String, reason: String
        var isOK: Bool { result == "ok" }
        static func failed(_ reason: String) -> Answer { Answer(moved: 0, result: "failed", reason: reason) }
    }

    /// No JSON line: a timeout, a usage error (exit 2), a dch that could not be run.
    static let noAnswer = "no_answer"
    /// Reasons that hold for every socket dir (the name, or the config's own groups): the other dirs are not asked.
    private static let reasonsOfTheGroup: Set<String> = ["bad_name", "no_group", "exists"]
    private static let maxMoved = 1_000_000

    typealias Call = (_ path: String, _ args: [String], _ env: [String: String]) -> Data?

    /// nil (nothing runs) for a name dch would read as a flag, as groupSetArgs.
    static func args(_ s: Step) -> [String]? { AgentIsland.named("--group-rename", [s.old, s.new]) }

    // MARK: - What to rename

    /// Two names are one name only byte for byte: dch compares bytes, Swift's == also takes another Unicode form as equal.
    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    /// Each group's name by id as the config gets it: only a group with a line (DchConfigWriter.groupValues).
    static func names(_ groups: [SessionGroup]) -> [String: String] {
        Dictionary(SessionGroup.normalized(groups).filter { !DchConfigWriter.groupValues([$0]).isEmpty }.map { ($0.id, $0.name) },
                   uniquingKeysWith: { a, _ in a })
    }

    /// The renames that take the config's names `had` (id to name) to `groups`, in an order where no step meets a name still
    /// in use: a chain (A to B, B to C) from its free end; a swap by `spare()`, a name no group has. A name a deleted group
    /// still holds in the config is freed the same way: its by-hand sessions stay in no group, never in the one that takes
    /// the name. A group not in `had` (new, adopted, the tabs were off) is no rename.
    static func plan(_ had: [String: String], _ groups: [SessionGroup],
                     spare: () -> String = { "prosper-" + UUID().uuidString.prefix(8).lowercased() }) -> [Step] {
        let now = SessionGroup.normalized(groups)
        var left: [(id: String, old: String, new: String)] = now.compactMap { g in
            had[g.id].flatMap { same($0, g.name) ? nil : (g.id, $0, g.name) }
        }
        guard !left.isEmpty else { return [] }
        var holder = Dictionary(had.map { (SessionGroup.nameKey($1), (id: $0, name: $1)) }, uniquingKeysWith: { a, b in a.id < b.id ? a : b })
        let taken = Set(now.map { SessionGroup.nameKey($0.name) }).union(holder.keys)
        func free() -> String {
            var s = spare()
            while taken.contains(SessionGroup.nameKey(s)) || holder[SessionGroup.nameKey(s)] != nil { s = spare() }
            return s
        }
        var steps: [Step] = []
        func move(_ id: String, _ old: String, _ new: String) {
            steps.append(Step(old: old, new: new))
            holder[SessionGroup.nameKey(old)] = nil
            holder[SessionGroup.nameKey(new)] = (id, new)
        }
        while !left.isEmpty {
            func inTheWay(_ m: (id: String, old: String, new: String)) -> (id: String, name: String)? {
                holder[SessionGroup.nameKey(m.new)].flatMap { $0.id == m.id ? nil : $0 }
            }
            if let i = left.firstIndex(where: { inTheWay($0) == nil }) {
                let m = left.remove(at: i)
                move(m.id, m.old, m.new)
            } else if let gone = left.lazy.compactMap(inTheWay).first(where: { h in !left.contains { $0.id == h.id } }) {
                move(gone.id, gone.name, free())
            } else {   // only cycles are left: the first one's own name is freed
                let s = free()
                move(left[0].id, left[0].old, s)
                left[0].old = s
            }
        }
        return steps
    }

    /// #3311: the sessions one group took along in a sync: `name` is what the config had for it, `answers` are the steps' in
    /// order. A swap moves them twice, so the last step of the group counts; none (new, unchanged, the tabs were off): 0.
    static func moved(_ steps: [Step], _ answers: [Answer], of name: String?) -> Int {
        guard var at = name else { return 0 }
        var n = 0
        for (s, a) in zip(steps, answers) where same(s.old, at) { (at, n) = (s.new, a.moved) }
        return n
    }

    // MARK: - One rename

    /// dch's one line. `moved` is outside data: read as an Int or not at all, then kept in 0...maxMoved.
    static func answer(_ out: Data?) -> Answer {
        struct Line: Decodable { let moved: Int?, result: String, reason: String? }
        guard let out, let line = out.split(separator: 0x0A).last(where: { $0.first == 0x7B }),
              let o = try? JSONDecoder().decode(Line.self, from: Data(line)) else { return .failed(noAnswer) }
        let ok = o.result == "ok"
        return Answer(moved: min(max(o.moved ?? 0, 0), maxMoved), result: ok ? "ok" : "failed", reason: ok ? "" : o.reason ?? "")
    }

    /// One rename in every socket dir of `dirs`, bounded per call by `call`; `config` is the file Prosper writes, named to dch
    /// outright. The first dir's call renames the group in it; a second call would find only the new name there (no_group,
    /// and that dir's files untouched), so each further dir gets a config of its own with that one group under its old name.
    static func run(_ step: Step, dch: String, config: String, dirs: [String], call: Call) -> Answer {
        guard let args = args(step) else { return .failed("bad_name") }
        func one(_ dir: String, _ config: String) -> Answer {
            var env = AgentIsland.listEnv(dir: dir)
            env["DCH_CONFIG"] = config
            return answer(call(dch, args, env))
        }
        let dirs = dirs.isEmpty ? [DchCommand.defaultSocketDir] : dirs
        var total = one(dirs[0], config)
        guard dirs.count > 1, !reasonsOfTheGroup.contains(total.reason) else { return total }
        let fm = FileManager.default, own = fm.temporaryDirectory.appendingPathComponent("prosper-group-rename-\(UUID().uuidString)")
        try? fm.createDirectory(at: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: own) }
        let file = own.appendingPathComponent("config")
        for dir in dirs.dropFirst() {
            let wrote = (try? Data("group = \(step.old) = x\n".utf8).write(to: file)) != nil
            let a = wrote ? one(dir, file.path) : .failed("io_error")
            total.moved = min(total.moved + a.moved, maxMoved)   // both are at most maxMoved
            if total.isOK, !a.isOK { (total.result, total.reason) = (a.result, a.reason) }
        }
        return total
    }

    /// The one log line of a sync whose renames did not all work; nil when they did. No group's name, and of dch's reasons
    /// only the known words.
    static func failureLine(_ answers: [Answer]) -> String? {
        let failed = answers.filter { !$0.isOK }
        guard !failed.isEmpty else { return nil }
        let known = reasonsOfTheGroup.union(["io_error", noAnswer])
        return "\(failed.count) of \(answers.count) group rename(s) failed: "
            + Set(failed.map { known.contains($0.reason) ? $0.reason : "other" }).sorted().joined(separator: ", ")
    }
}

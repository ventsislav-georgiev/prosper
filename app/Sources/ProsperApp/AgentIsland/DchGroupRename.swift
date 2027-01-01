// #3312: a renamed session group keeps the sessions placed in it by hand. dch keeps such a choice by the group's NAME, in
// each session's `.group` file (ended sessions' records too), so a new name in its config alone leaves them behind.
// `dch --group-rename <old> <new> --json` rewrites the config's lines of that group, then those files. Pure but for the
// injected call and the one small config file of a second socket dir; every function runs off main, on the config queue.

import ProsperDCH
import ProsperEngineKernel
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
    /// dch, or Prosper for it, does not take the name.
    static let badName = "bad_name"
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

    /// #3384: where the sessions placed by hand are while a rename is on its way: under `names[id]`, the name the group's last
    /// step that worked gave them, and, when a step has begun whose end is not known (it failed, dch did not answer, Prosper
    /// ended), some or all of them under `tried[id]`. `runAll` runs no step into another group's name, so both are the group's own.
    struct Places: Equatable, Sendable {
        var names: [String: String]
        var tried: [String: String] = [:]

        /// A rename that is not through: the config may have other names than these, so no call may read it (`run`'s `own`).
        var isOpen: Bool { !tried.isEmpty || goesOn(names) }

        private func id(_ s: Step) -> String? { names.filter { same($0.value, s.old) }.keys.min() }

        /// Stored before dch is asked.
        mutating func begin(_ s: Step) {
            if let id = id(s) { tried[id] = s.new }
        }

        /// Once dch has answered; stored with the next step, for until then `tried` says enough. A name dch does not take moved nothing, now or before.
        mutating func end(_ s: Step, _ a: Answer) {
            guard let id = id(s) else { return }
            if a.isOK { names[id] = s.new }
            if a.isOK || a.reason == badName { tried[id] = nil }
        }
    }

    /// The renames that take `at` to `groups`: first each group with a step that was begun comes under one name again, by the same
    /// step once more (what stands under the new name already stays there); then the plan as ever.
    static func plan(_ at: Places, _ groups: [SessionGroup]) -> [Step] {
        var names = at.names, first: [Step] = []
        for (id, new) in at.tried.sorted(by: { $0.key < $1.key }) {
            guard let old = names[id], !same(old, new) else { continue }
            first.append(Step(old: old, new: new))
            names[id] = new
        }
        return first + plan(names, groups)
    }

    /// The renames that take the config's names `had` (id to name) to `groups`, in an order where no step meets a name still
    /// in use: a chain (A to B, B to C) from its free end; a swap by `spare`, a name no group has. A name a deleted group
    /// still holds in the config is freed the same way: its by-hand sessions stay in no group, never in the one that takes
    /// the name. A group not in `had` (new, adopted, the tabs were off) is no rename.
    static func plan(_ had: [String: String], _ groups: [SessionGroup],
                     spare: (String, Int) -> String = spareName) -> [Step] {
        let now = SessionGroup.normalized(groups)
        var left: [(id: String, old: String, new: String)] = now.compactMap { g in
            had[g.id].flatMap { same($0, g.name) ? nil : (g.id, $0, g.name) }
        }
        guard !left.isEmpty else { return [] }
        var holder = Dictionary(had.map { (SessionGroup.nameKey($1), (id: $0, name: $1)) }, uniquingKeysWith: { a, b in a.id < b.id ? a : b })
        let taken = Set(now.map { SessionGroup.nameKey($0.name) }).union(holder.keys)
        func free(_ id: String) -> String {
            var n = 0, s = spare(id, n)
            while taken.contains(SessionGroup.nameKey(s)) || holder[SessionGroup.nameKey(s)] != nil {
                n &+= 1
                s = spare(id, n)
            }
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
                move(gone.id, gone.name, free("gone " + gone.id))
            } else {   // only cycles are left: the least id's own name is freed, whatever order the groups have now
                let i = left.indices.reduce(0) { left[$1].id < left[$0].id ? $1 : $0 }, s = free(left[i].id)
                move(left[i].id, left[i].old, s)
                left[i].old = s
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

    // MARK: - A swap that failed half way (#3360)

    /// A group's spare name, the same each time: when the way into it worked in one socket dir only, the next try takes it again
    /// and finds the sessions that are there already.
    static func spareName(_ id: String, _ n: Int) -> String {
        let h = "\(id) \(n)".utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }   // FNV-1a
        return "prosper-" + String(format: "%08x", h)
    }

    /// A name `spareName` gives.
    static func isSpare(_ name: String) -> Bool {
        let u = Array(name.utf8), head = Array("prosper-".utf8)
        return u.count == head.count + 8 && u.starts(with: head)
            && u.dropFirst(head.count).allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// `had`, what the last sync remembered, holds a spare name: that swap goes on now. The config has the wanted names since,
    /// so no call may read it (`run`'s `own`).
    static func goesOn(_ had: [String: String]) -> Bool { had.values.contains(where: isSpare) }

    /// A step that was not run: the one that frees its name failed, or `runAll`'s `own`.
    static let notRun = "not_run"

    /// The steps in their order. A step into a name whose own sessions did not all leave it is not run, or two groups' sessions
    /// would come under one name: the config alone does not say so (dch renames its line first, and in one socket dir's).
    /// `own`: the first failure ends them all, so a dch that keeps failing gets one step in each sync.
    static func runAll(_ steps: [Step], own: Bool, _ one: (Step) -> Answer) -> [Answer] {
        var over = false, held: Set<String> = []
        return steps.map { s in
            let a = over || held.contains(SessionGroup.nameKey(s.new)) ? .failed(notRun) : one(s)
            if !a.isOK {
                held.insert(SessionGroup.nameKey(s.old))
                over = own
            }
            return a
        }
    }

    /// What to remember of a sync: the groups' own names, but for a swap that is not through (its way into or out of the spare
    /// name failed or was not run) where each group's sessions are (`at`, after the steps), so the next sync's `plan` goes on from
    /// there; so too for a rename that was not run beside it. Any other failure is not tried again.
    /// #3384: `had`, the places before the steps: a begun step that failed again is not through either; and a deleted group stays
    /// remembered while its sessions stand under a name that is still to be freed.
    /// `answers` empty: no step ran, and what was left half way still is.
    static func remember(_ had: Places, _ at: Places, _ groups: [SessionGroup], _ steps: [Step], _ answers: [Answer]) -> Places {
        var out = Places(names: names(groups))
        guard !answers.isEmpty else { return had.isOpen && !steps.isEmpty ? had : out }
        var open: Set<String> = []   // the names of the swaps that are not through: back from each way out
        var isStuck = false
        let begun = Set(had.tried.flatMap { [$0.value, had.names[$0.key] ?? $0.value] }.map(SessionGroup.nameKey))
        for (s, a) in zip(steps, answers).reversed() where !a.isOK {
            let key = SessionGroup.nameKey(s.old), again = begun.contains(key) && begun.contains(SessionGroup.nameKey(s.new))
            isStuck = isStuck || isSpare(s.old) || isSpare(s.new) || again
            if isSpare(s.old) || again || open.contains(key) || a.reason == notRun { open.formUnion([key, SessionGroup.nameKey(s.new)]) }
        }
        guard isStuck else { return out }
        for (id, name) in at.names where open.contains(SessionGroup.nameKey(name)) {
            out.names[id] = name
            out.tried[id] = at.tried[id]
        }
        return out
    }

    // MARK: - One rename

    /// dch's one line. `moved` is outside data: read as an Int or not at all, then kept in 0...maxMoved.
    static func answer(_ out: Data?) -> Answer {
        struct Line: Decodable { let moved: Int?, result: String, reason: String? }
        guard let out, let line = out.split(separator: 0x0A).last(where: { $0.first == 0x7B }),
              let o = try? JSONDepth.decode(Line.self, from: Data(line)) else { return .failed(noAnswer) }
        let ok = o.result == "ok"
        return Answer(moved: min(max(o.moved ?? 0, 0), maxMoved), result: ok ? "ok" : "failed", reason: ok ? "" : o.reason ?? "")
    }

    /// One rename in every socket dir of `dirs`, bounded per call by `call`; `config` is the file Prosper writes, named to dch
    /// outright. The first dir's call renames the group in it; a second call would find only the new name there (no_group,
    /// and that dir's files untouched), so each further dir gets a config of its own with that one group under its old name.
    /// `own` (#3360): `config` no longer has the old name, so the first dir gets one of its own too. A step of a swap is tried
    /// again at each sync, so there a dch that does not answer is asked in no further dir: one call's limit is the longest wait.
    static func run(_ step: Step, dch: String, config: String, dirs: [String], own ownFirst: Bool = false, call: Call) -> Answer {
        guard let args = args(step) else { return .failed(badName) }
        func one(_ dir: String, _ config: String) -> Answer {
            var env = AgentIsland.listEnv(dir: dir)
            env["DCH_CONFIG"] = config
            return answer(call(dch, args, env))
        }
        let dirs = dirs.isEmpty ? [DchCommand.defaultSocketDir] : dirs
        var total = ownFirst ? Answer(moved: 0, result: "ok", reason: "") : one(dirs[0], config)
        let again = ownFirst || isSpare(step.old) || isSpare(step.new)
        guard ownFirst || dirs.count > 1, !reasonsOfTheGroup.contains(total.reason), !(again && total.reason == noAnswer) else { return total }
        let fm = FileManager.default, own = fm.temporaryDirectory.appendingPathComponent("prosper-group-rename-\(UUID().uuidString)")
        try? fm.createDirectory(at: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: own) }
        let file = own.appendingPathComponent("config")
        for dir in dirs.dropFirst(ownFirst ? 0 : 1) {
            let wrote = (try? Data("group = \(step.old) = x\n".utf8).write(to: file)) != nil
            let a = wrote ? one(dir, file.path) : .failed("io_error")
            total.moved = min(total.moved + a.moved, maxMoved)   // both are at most maxMoved
            if total.isOK, !a.isOK { (total.result, total.reason) = (a.result, a.reason) }
            if again, a.reason == noAnswer { break }
        }
        return total
    }

    /// The one log line of a sync whose renames did not all work; nil when they did. No group's name, and of dch's reasons
    /// only the known words.
    static func failureLine(_ answers: [Answer]) -> String? {
        let failed = answers.filter { !$0.isOK }
        guard !failed.isEmpty else { return nil }
        let known = reasonsOfTheGroup.union(["io_error", noAnswer, notRun])
        return "\(failed.count) of \(answers.count) group rename(s) failed: "
            + Set(failed.map { known.contains($0.reason) ? $0.reason : "other" }).sorted().joined(separator: ", ")
    }
}

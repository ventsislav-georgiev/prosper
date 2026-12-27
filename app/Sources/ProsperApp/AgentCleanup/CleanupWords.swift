import Foundation
import ProsperEngineKernel

/// #2909: what the cleanup window says. Every text from outside goes through OutsideText. No switch over reasons has a
/// default, so a new reason does not compile without words. "Looks unused" is never called more than that.
enum CleanupWords {
    /// What the look can never see, always shown. Of conversations outside dch, dch knows those of Claude and Codex, and of
    /// them only where they worked.
    static let unseen = "This look cannot see the programs of other users or of the system (root), what runs inside containers, sessions on other Macs, conversations outside dch with other agents than Claude and Codex, or one that only named or used a folder while it worked somewhere else: each of those may still need a folder, also an ended one to come back."
    static let noHistory = "History could not be read, so folders of ended sessions may be missing here."
    static func needsDch(_ version: String) -> String {
        "dch \(shown(version, 20)) or newer is needed to tell what is unused. Until then everything found is kept."
    }

    private static let quietDays = days(CleanupUse.quietFor)

    // MARK: What a look is doing

    static func phase(_ p: CleanupProgress) -> String {
        switch p {
        case .history: "Reading History"
        case .starts: "Finding work copies"
        case .builds: "Looking for build folders"
        case .copies: "Asking git about each work copy"
        case .programs: "Looking at the running programs"
        case .measuring: "Measuring what may be unused"
        case .sessions: "Asking which sessions use them"
        }
    }

    static func progress(_ p: CleanupProgress) -> String {
        phase(p) + (p.count.map { ": \($0.done) of \($0.all) done" } ?? "")
    }

    // MARK: Pieces

    static func shown(_ text: String, _ max: Int = 160) -> String {
        OutsideText.shown(text, max: max).trimmingCharacters(in: .whitespaces)
    }
    /// macOS takes no longer path.
    static func path(_ path: String) -> String { OutsideText.shown(path, max: 1024) }

    private static func quoted(_ text: String, _ max: Int = 80) -> String { "“\(shown(text, max))”" }

    static func count(_ n: Int, _ one: String, _ many: String? = nil) -> String { "\(n) \(n == 1 ? one : many ?? one + "s")" }

    private static func names(_ n: CleanupNames) -> String {
        let first = n.first.prefix(3)
        return first.map { quoted($0) }.joined(separator: ", ") + (n.count > first.count ? " and \(n.count - first.count) more" : "")
    }

    static let mostLines = 20

    /// Each line once, at most `mostLines` and how many more there are.
    static func capped(_ lines: [String]) -> [String] {
        var seen: Set<String> = []
        let all = lines.filter { seen.insert($0).inserted }
        return all.count > mostLines ? all.prefix(mostLines) + ["And \(all.count - mostLines) more."] : all
    }

    private static func days(_ seconds: TimeInterval) -> Int { seconds.isFinite ? Int(min(max(seconds / 86_400, 0), 1_000_000)) : 0 }

    static func ago(_ date: Date, _ now: Date) -> String {
        let s = now.timeIntervalSince(date), n = days(s)
        return s < 0 ? "at a time that lies ahead" : n == 0 ? "less than a day ago" : count(n, "day") + " ago"
    }

    static func lastChange(_ date: Date?, _ now: Date) -> String { date.map { "last change " + ago($0, now) } ?? "last change not known" }

    static func kind(_ kind: CleanupItem.Kind) -> String {
        switch kind {
        case .workCopy: "Work copy"
        case .build(.swiftPM): "Build folder (Swift)"
        case .build(.cargo): "Build folder (Rust)"
        }
    }

    /// "At least" is rounded down, "about" to the nearest.
    static func size(_ m: CleanupFinder.Measure?) -> String {
        guard let m else { return "size not measured" }
        guard m.bytes >= 1000 else { return m.atLeast ? "size not known" : "less than 1 KB" }
        var text = ""
        for (unit, step, whole) in [("KB", Int64(1000), Int64(1)), ("MB", 1_000_000, 1), ("GB", 100_000_000, 10), ("TB", 100_000_000_000, 10)] {
            let rest = m.bytes % step, n = m.bytes / step + (!m.atLeast && rest >= step - rest ? 1 : 0)
            text = "\(n / whole)" + (n % whole == 0 ? "" : ".\(n % whole)") + " " + unit
            if n < 1000 * whole { break }
        }
        return (m.atLeast ? "at least " : "about ") + text
    }

    // MARK: Why it is kept

    static func reason(_ r: CleanupVerdict.Reason, item: String, now: Date) -> String {
        switch r {
        case .found(let kept): self.kept(kept)
        case .session(let f): finding(f, item: item, now: now)
        case .sessions(let why): unclear(why)
        case .outside(let o): outside(o, item: item, now: now)
        case .open(let o): open(o)
        case .quiet(let q): quiet(q, now)
        case .notFound: "It is no longer found."
        case .stopped: "The look was stopped before there was an answer."
        }
    }

    static func skipped(_ folder: String, _ why: CleanupKept) -> String { "\(path(folder)): \(kept(why))" }

    /// Also for a start folder that was not searched, so no sentence says that something is kept.
    static func kept(_ k: CleanupKept) -> String {
        switch k {
        case .gitMissing: "Git is not installed on this Mac."
        case .notARepository: "It is not in a git repository."
        case .gone: "The folder is no longer there."
        case .unreadableName: "Its name cannot be read."
        case .cannotTell(let why): "It could not be checked: \(shown(why, 300))."
        case .homeOrAbove: "It is the home folder, or a folder around it."
        case .privateFolder(let name): "It is in \(quoted(name)) of the home folder, which is never searched."
        case .cloud: "It is in a cloud folder."
        case .networkDisk: "It is on a network disk."
        case .removableDisk: "It is on a disk that can be unplugged."
        case .link: "It is only a link to another place, or lies behind one."
        case .mountPoint: "It is a disk of its own."
        case .otherDisk: "It is on another disk than its repository."
        case .diskInside(let disk): "Another disk is inside it: \(path(disk))."
        case .mainCopy: "It is the main folder of its repository."
        case .startFolder: "A session, running or ended, has its folder here."
        case .prosper: "Prosper itself is in it, or around it."
        case .locked(let why):
            shown(why).isEmpty ? "Somebody locked it in git." : "Somebody locked it in git: \(quoted(why, 160))."
        case .notMutual: "The folder and its repository do not point at each other."
        case .halfDone(let file): "Git has begun something in it and not ended it: \(halfDone(file)) (\(shown(file, 40)))."
        case .noCommit: "It has no commit yet."
        case .commitsOnNoBranch: "Its commits are on no branch."
        case .commitsInLogOnly(let n):
            "\(count(n, "commit")) made in it, on no branch: only the notes git keeps for this work copy still name \(n == 1 ? "it" : "them")."
        case .ownRefs(let n): "Git keeps names that only this work copy has: \(names(n))."
        case .answersFor(let other): "Its git settings point to another folder: \(path(other))."
        case .holdsRepository(let inside): "Another repository or work copy is inside it: \(path(inside))."
        case .holdsItem(let inside): "A build folder is still inside it: \(path(inside)). When Prosper has moved that to the Trash, look again: as a rule that move does not count as a change."
        case .submodules(let n): "Other repositories are part of it: \(names(n))."
        case .changed(let n): "It has changes that are not committed: \(names(n))."
        case .untracked(let n): "It has files that were never added to git: \(names(n))."
        case .ignored(let n): "It has files that git was told to ignore: \(names(n))."
        case .hidden(let n): "Git was told not to look for changes in: \(names(n))."
        case .marksMissing(let marks):
            "It does not look like a build folder; missing: " + (CleanupNames(marks).map(names) ?? "a file it should have") + "."
        case .notIgnored: "Git is not told to ignore this build folder."
        case .trackedInside: "Files inside it are in git."
        case .insideBuildFolder: "It is inside another build folder."
        case .tooManyManifests(let n): "Its repository has \(count(n, "package")), more than are looked at."
        }
    }

    private static func halfDone(_ file: String) -> String {
        switch file {
        case "index.lock": "it is writing, or was cut off while it did"
        case "MERGE_HEAD": "a merge"
        case "CHERRY_PICK_HEAD": "taking over a commit"
        case "REVERT_HEAD": "undoing a commit"
        case "rebase-merge", "rebase-apply": "moving commits"
        case "BISECT_LOG": "the search for a bad commit"
        case "sequencer": "a row of commits"
        default: "a step of its own"
        }
    }

    // MARK: Each source

    /// `item`: the path asked about. A finding for another folder is about the repository around it.
    static func finding(_ f: CleanupUse.Finding, item: String, now: Date) -> String {
        let name = shown(f.name, 80), session = (f.live ? "session " : "ended session ") + (name.isEmpty ? "without a name" : "“\(name)”")
        let agent = f.agent.map { shown($0, 40) }
        let who = agent.map { ($0.isEmpty ? "a helper" : "the helper “\($0)”") + " of the " + session } ?? "the " + session
        let start = who.prefix(1).uppercased() + who.dropFirst()
        let around = f.folder != item, place = around ? "the folder around it" : "it"
        let when = f.last.map { ago($0, now) } ?? "nobody knows when"
        switch f.how {
        case .cwd where f.live: return "\(start) works in \(place)."
        case .cwd: return "\(start) needs \(around ? place : "this folder") to come back" + (f.blocks ? "." : ", but not what was built in it.")
        case .shell: return "A command that \(who) left running works in \(place)."
        case .process: return "A program that \(who) started works in \(place)."
        case .named: return "\(start) used or named \(place), \(when)."
        case .listed: return "\(start) only listed \(place), \(when)."
        }
    }

    /// `item` as in `finding`. Around a build folder none of them needs it, only told.
    static func outside(_ o: CleanupUse.Outside, item: String, now: Date) -> String {
        let one = o.count == 1, around = o.folder != item
        let agent = switch o.agent {
        case .claude: "Claude"
        case .codex: "Codex"
        }
        return count(o.count, "conversation") + " outside dch worked in " + (around ? "the folder around it" : "it")
            + (one ? ", " : ", the last one ") + ago(o.last, now) + " (\(agent)). "
            + (around ? "\(one ? "It" : "They") can go on without this build folder."
                : "Without this folder \(one ? "it" : "they") cannot go on.")
    }

    static func unclear(_ u: CleanupUse.Unclear) -> String {
        switch u {
        case .needsDch: "The sessions could not be asked: dch is missing or too old."
        case .notAsked, .stopped, .late, .failed, .unreadable, .missing, .twice, .incomplete, .future, .contradiction, .word, .nameForm,
             .dataPlace:
            "Whether a session uses it is not known: \(u.words)."
        }
    }

    static func open(_ o: CleanupOpen) -> String {
        switch o {
        case .free: return "No running program was seen with something open in it."
        case .cannotTell(let why): return "Whether a program uses it is not known: \(shown(why, 300))."
        case .keepsStarting: return "Whether a program uses it is not known: new programs kept starting during the look."
        case .used(let users, let count):
            let each = users.map { u in
                let name = shown(u.program, 40)
                return (name.isEmpty ? "program \(u.pid)" : "“\(name)”") + " " + shown(u.how, 40)
            }
            var first: [String] = []
            for e in each where !first.contains(e) && first.count < 3 { first.append(e) }
            guard !first.isEmpty else { return "A running program uses it." }
            let more = count - each.filter(first.contains).count
            return "A running program uses it: " + first.joined(separator: ", ") + (more > 0 ? " and \(more) more." : ".")
        }
    }

    static func quiet(_ q: CleanupQuiet, _ now: Date) -> String {
        switch q {
        case .since(let date): "The last change in it was \(ago(date, now))."
        case .changed(let date): "Something in it changed \(ago(date, now)). It has to be quiet for more than \(quietDays) days."
        case .cannotTell: "When it last changed is not known."
        }
    }

    // MARK: What looks unused

    /// Each source and its answer; what is told but does not speak against it is among them.
    static func facts(_ v: CleanupVerdict, now: Date) -> [String] {
        let git = v.item.kind == .workCopy ? "Git has everything in it, and nothing it began there is left half done."
            : "Git is told to ignore it, and no file in it is in git."
        return ["No running session was seen at work in it, or naming it in the last \(quietDays) days. No ended session that dch knows needs it to come back, and no conversation outside dch was seen that worked in it."]
            + capped(v.use.findings.map { finding($0, item: v.item.path, now: now) })
            + v.use.outside.map { outside($0, item: v.item.path, now: now) } + [programs(v), quiet(v.quiet, now)]
            + (v.judged.measure?.passedOurs == true ? [passedOurs] : []) + [git]
    }

    /// Behind the last change, and only when that date is another one because of it.
    static let passedOurs = "Prosper moving a build folder out of it is not counted."

    /// The running programs, and how much of them could not be looked at.
    static func programs(_ v: CleanupVerdict) -> String {
        open(v.open) + (v.passedOver > 0 ? " " + count(v.passedOver, "open file") + " of Apple's own programs could not be seen." : "")
    }

    static func lost(_ l: CleanupLost) -> String {
        switch l {
        case .built: return "Only built files. The next build takes longer."
        case .workCopy(let branch, let commit, let unsent):
            let stays = branch.map { "Branch \(shown($0, 120)) stays" }
                ?? "It is on no branch of its own. Its commit \(shown(String((commit ?? "").prefix(8)))) stays on another branch or tag"
            let sent = switch unsent {
            case 0?: ", and all its commits are on a server, as far as this Mac knows."
            case let n? where n > 0: ", with \(count(n, "commit")) not on any server."
            default: ". Git did not say how many of its commits are not on any server."
            }
            return "Nothing that is not in git. " + stays + sent
        }
    }
}

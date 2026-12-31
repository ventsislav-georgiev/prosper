import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #3311: another Mac changes a session group of this one: the ctl op's `--group-rename` and `--group-edit` ("ctl-groups" in
/// ops). The list of groups is Prosper's, dch's config only follows it, so Prosper does both itself: no dch is started for an
/// edit, nothing goes through a shell. Every word comes from the peer and is checked here again, whatever its dch checked.
enum DchGroupEdit: Equatable, Sendable {
    case rename(String, String), add(String), pattern(String, String), color(String, String), delete(String)

    static let verbs: Set<String> = ["--group-rename", "--group-edit"]
    static let op = "ctl-groups"
    static let maxPatternBytes = 512
    /// The longest name a refusal says back; a longer one is told as "".
    static let maxEchoBytes = 255

    /// The five forms of dch's ctl_groups (rframe.c:1092-1137@v1.313.0), --json last; nil for anything else.
    init?(_ argv: [String]) {
        guard argv.last == "--json", argv.count == 4 || argv.count == 5 else { return nil }
        let five = argv.count == 5
        switch (argv[0], argv[2]) {
        case ("--group-rename", let new) where !five: self = .rename(argv[1], new)
        case ("--group-edit", "--add") where !five: self = .add(argv[1])
        case ("--group-edit", "--delete") where !five: self = .delete(argv[1])
        case ("--group-edit", "--pattern") where five: self = .pattern(argv[1], argv[3])
        case ("--group-edit", "--color") where five: self = .color(argv[1], argv[3])
        default: return nil
        }
    }

    /// 0x13's words for a verb of these in another form, as dch's.
    static func shape(_ verb: String) -> String {
        "\(verb) takes " + (verb == "--group-edit" ? "a group name and one of --add, --delete, --pattern <regex> and --color <#rrggbb|none>"
                            : "a group's name and its new one") + ", and --json last"
    }

    /// A peer's group name AS SENT: 1 to 32 bytes, no "=", no control character or text-direction mark, no leading "-" (after
    /// a blank neither: the list keeps it trimmed). Then this Mac's own rule: not blank, not a tab of dch's own.
    static func nameOK(_ s: String) -> Bool {
        (1...SessionGroup.maxNameBytes).contains(s.utf8.count) && s.utf8.first != 0x2d && !s.utf8.contains(0x3d)
            && DchCtl.textOK(s, max: SessionGroup.maxNameBytes) && SessionGroup.validName(s) && AgentIsland.passable(trimmed(s))
    }

    /// "" is a group filled by hand only. Whether it compiles is not asked: the contract stores it, and it then matches nothing.
    static func patternOK(_ s: String) -> Bool { s.utf8.count <= maxPatternBytes && DchCtl.textOK(s, max: maxPatternBytes) }

    static func colorOK(_ s: String) -> Bool { s == "none" || SessionGroup.validColor(s) != nil }

    private static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces) }

    /// The reason a word is refused for, before the list is read; nil when all are good.
    var badWord: String? {
        switch self {
        case .rename(let old, let new): Self.nameOK(old) && Self.nameOK(new) ? nil : "bad_name"
        case .add(let n), .delete(let n): Self.nameOK(n) ? nil : "bad_name"
        case .pattern(let n, let p): !Self.nameOK(n) ? "bad_name" : Self.patternOK(p) ? nil : "bad_pattern"
        case .color(let n, let c): !Self.nameOK(n) ? "bad_name" : Self.colorOK(c) ? nil : "bad_color"
        }
    }

    /// `list` to store, the group's id, and its name in this Mac's spelling (a rename: the old one).
    struct Change: Equatable { var list: [SessionGroup], id: String, name: String }
    struct Refused: Error, Equatable { let reason: String }

    /// The edit over the list as it is now. A blank Sidekicks (isOff: no tab anywhere) is no group here, as in the sidebar.
    func change(_ stored: [SessionGroup]) -> Result<Change, Refused> {
        func at(_ name: String) -> Int? {
            stored.firstIndex { !$0.isOff && SessionGroup.nameKey($0.name) == SessionGroup.nameKey(name) }
        }
        if case .add(let name) = self {
            guard at(name) == nil else { return .failure(Refused(reason: "exists")) }
            // The words are good and the name is free, so all the sidebar's rule can still say is that the list is full.
            guard case .success(let list) = AgentWindowControls.addingGroup(name, to: stored), let g = list.last else {
                return .failure(Refused(reason: "full"))
            }
            return .success(Change(list: list, id: g.id, name: g.name))
        }
        guard let i = at(name) else { return .failure(Refused(reason: "no_group")) }
        var c = Change(list: stored, id: stored[i].id, name: stored[i].name)
        switch self {
        case .add: break   // above
        case .rename(_, let new):
            if let j = at(new), j != i { return .failure(Refused(reason: "exists")) }
            c.list[i].name = Self.trimmed(new)
            // SessionGroup.normalized keeps the first of a name: a blank Sidekicks with this one goes, never the renamed group.
            c.list.removeAll { $0.isOff && $0.id != c.id && SessionGroup.nameKey($0.name) == SessionGroup.nameKey(new) }
        case .pattern(_, let p):
            c.list[i].pattern = p
            // Blank, the Sidekicks group would be gone from every list: refused as the sidebar refuses it.
            if c.list[i].isOff { return .failure(Refused(reason: "bad_pattern")) }
        case .color(_, let hex): c.list[i].color = SessionGroup.validColor(hex)   // "none": Automatic
        case .delete: c.list.remove(at: i)
        }
        return .success(c)
    }

    private var name: String {
        switch self {
        case .rename(let n, _), .add(let n), .pattern(let n, _), .color(let n, _), .delete(let n): n
        }
    }

    /// The kind of edit; the one thing of it a log may say.
    var kind: String {
        switch self {
        case .rename: "rename"
        case .add: "add"
        case .pattern: "pattern"
        case .color: "color"
        case .delete: "delete"
        }
    }

    // MARK: - The answer

    struct Answer: Equatable, Sendable { let line: String, ok: Bool }

    /// The contract's one line. `host`: the group's name in this Mac's spelling, once the edit is made.
    func answer(reason: String = "", host: String? = nil, moved: Int = 0) -> Answer {
        let ok = reason.isEmpty, end = #""result":"\#(ok ? "ok" : "failed")","reason":"\#(reason)"}"# + "\n"
        let name = Self.quoted(host ?? name)
        if case .rename(_, let new) = self {
            return Answer(line: #"{"old":\#(name),"new":\#(Self.quoted(ok ? Self.trimmed(new) : new)),"moved":\#(moved),"# + end, ok: ok)
        }
        return Answer(line: #"{"name":\#(name),"edit":"\#(kind)","# + end, ok: ok)
    }

    private static func quoted(_ s: String) -> String {
        let e = JSONEncoder()
        e.outputFormatting = .withoutEscapingSlashes
        return (try? e.encode(s.utf8.count <= maxEchoBytes ? s : "")).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    /// #3384: a call that puts a session into a group: `--group-set`, or a start with `--group` among its flags.
    static func placesByHand(_ argv: [String]) -> Bool {
        argv.first == "--group-set" || argv.first == "--spawn" && argv.dropFirst(2).prefix { $0 != "--" }.contains("--group")
    }

    // MARK: - On this Mac

    /// Where the list is and how it is saved; tests give their own.
    struct Host: Sendable {
        var stored: @MainActor @Sendable () -> [SessionGroup] = { EngineSettings.current.agentIslandSessionGroups }
        /// The save of every local edit: the stamps (so the phone's 0x2f), the island's regroup, dch's config, Settings' rows.
        var save: @MainActor @Sendable ([SessionGroup]) -> Void = {
            Preferences.editSessionGroups($0)
            AgentIslandController.shared.rowDetailsChanged()
            NotificationCenter.default.post(name: .sidekickPatternChangedExternally, object: nil)
        }
        /// Told once how many sessions dch moved along with the rename of the group with this id.
        var renamed: @MainActor @Sendable (_ id: String, _ moved: @escaping @Sendable (Int) -> Void) -> Void = {
            AgentIslandController.shared.whenGroupRenamed($0, $1)
        }
        /// #3379: told once dch's config was written with the groups stored by now.
        var written: @MainActor @Sendable (_ done: @escaping @Sendable () -> Void) -> Void = {
            AgentIslandController.shared.whenDchConfigWritten($0)
        }
        /// #3384: before another device puts a session into a group here; never on main.
        var byHand: @Sendable () -> Void = {
            guard EngineSettings.current.agentIslandDchGroupPlaces.isOpen else { return }
            DispatchQueue.main.sync { MainActor.assumeIsolated { AgentIslandController.shared.endOpenGroupSwap() } }?()
        }
    }

    /// The whole edit in one step on main, where every local edit runs too: the list is read, changed and saved with nothing in
    /// between. `done` may be called twice for a rename or an add (dch's word, then `wait`'s end): the first counts
    /// (DchCtlJob.endOwn). #3379: the peer's dch puts a session in the new group right after an add's ok, and dch here knows
    /// only the groups in its config. Nothing dch does follows a pattern, a colour or a delete: those answer at once.
    @MainActor func run(_ host: Host, wait: TimeInterval, after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void,
                        done: @escaping @Sendable (Answer) -> Void) {
        if let bad = badWord { return done(answer(reason: bad)) }
        let stored = host.stored()
        switch change(stored) {
        case .failure(let f):
            let no = answer(reason: f.reason)
            // To a start on the peer "exists" is as good as ok (AgentRemoteStart), and who made it may still wait for the config.
            guard case .add = self, f.reason == "exists" else { return done(no) }
            host.written { done(no) }
            after(wait) { done(no) }
        case .success(let c):
            guard c.list != stored else { return done(answer(host: c.name)) }   // as it is already: nothing stored, as here
            switch self {
            case .rename:   // asked before the save, whose config sync takes it along
                host.renamed(c.id) { done(answer(host: c.name, moved: $0)) }
                host.save(c.list)
            case .add:
                host.save(c.list)
                host.written { done(answer(host: c.name)) }
            case .pattern, .color, .delete:
                host.save(c.list)
                return done(answer(host: c.name))
            }
            after(wait) { done(answer(host: c.name)) }   // the list has the new name, whatever dch still does
        }
    }
}

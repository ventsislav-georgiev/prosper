import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3344: the groups of another Mac changed from the window: menu, field, question, the five calls and their answers. Fakes
/// only: a JSON list and a recording call; no dch, no process, no real host, windows never shown.
@MainActor
final class AgentRemoteGroupsTests: XCTestCase {
    private typealias Lister = AgentWindowRemoteRowsTests.Lister
    private typealias Ran = AgentRemoteStart.Ran
    private typealias Groups = AgentRemoteGroups
    private typealias Entry = AgentSidebarMenuEntry

    private static let blue = SessionGroup.palette[0].hex, red = SessionGroup.palette[1].hex
    private static let night = AgentSidebar.farGroupFold("Night"), late = AgentSidebar.farGroupFold("Late"), both = AgentSidebar.farGroupFold("Both")

    private static func group(_ id: String, _ name: String, _ pattern: String? = nil, _ color: String? = nil) -> String {
        let more = [pattern.map { #","pattern":"\#($0)""# }, color.map { #","color":"\#($0)""# }].compactMap { $0 }.joined()
        return #"{"id":"\#(id)","name":"\#(name)"\#(more)}"#
    }
    private static let nightNow = group("n1", "Night", "^night-", blue)

    /// studio: api in `row`, web in Both, cron in Work; mini: api in Both.
    private static func list(_ row: String? = "Night", groups: [String] = [nightNow], stale: Bool = false, studio: Bool = true, bothOnMini: Bool = true) -> String {
        func r(_ host: String, _ name: String, _ g: String?, _ stale: Bool = false) -> String {
            #"{"name":"\#(name)","alias":"","host":"\#(host)","state":"idle","stale":\#(stale),"cwd":"/Users/example/far","group":\#(g.map { "\"\($0)\"" } ?? "null"),"group_manual":null}"#
        }
        func h(_ host: String, _ g: [String], _ stale: Bool = false) -> String { #"{"host":"\#(host)","stale":\#(stale),"groups":[\#(g.joined(separator: ","))]}"# }
        let rows = (studio ? [r("studio.local", "api", row, stale), r("studio.local", "web", "Both", stale), r("studio.local", "cron", "Work", stale)] : [])
            + [r("mini.local", "api", bothOnMini ? "Both" : nil)]
        let hosts = (studio ? [h("studio.local", groups + [group("b1", "Both", ""), group("w1", "Work", "x")], stale)] : [])
            + [h("mini.local", bothOnMini ? [group("b2", "Both")] : [])]
        return #"{"sessions":[\#(rows.joined(separator: ","))],"hosts":[\#(hosts.joined(separator: ","))]}"#
    }

    private final class Calls {
        var args: [[String]] = []
        var dones: [@Sendable (Ran) -> Void] = []
        var moves: [[String]] = []
        /// #3379: the groups dch there has in its config: a move into another is refused. nil: every move is taken, with no end.
        var config: Set<String>?
    }
    private struct Rig { let m: AgentWindowModel, store: AgentIslandStore, calls: Calls, lister: Lister, log: AgentWindowRemoteRowsTests.Log }

    private func rig(_ json: String = AgentRemoteGroupsTests.list(), dch: [Int] = [1, 313, 0]) -> Rig {
        let saved = (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale, Preferences.agentWindowCollapsedSections)
        _ = ThemeStore.shared
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        Preferences.agentWindowCollapsedSections = []
        let base = AgentWindowRemoteRowsTests(), lister = Lister(json), calls = Calls()
        let (m, store, log) = base.model(lister, sessions: [base.session("api")])
        addTeardownBlock { @MainActor in
            m.close()
            (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale, Preferences.agentWindowCollapsedSections) = saved
        }
        store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: dch)
        store.sessionGroups = [SessionGroup(id: "w9", name: "Work", pattern: "zzz")]
        let island = AgentIslandController()
        island.historyDirs = { ["/tmp/dch-test"] }
        m.island = { island }
        m.home = "/Users/example"
        m.folderExists = { _ in true }
        m.farGroupEdits.clock = { log.clock }
        m.farGroupEdits.call = { dch, args, done in
            XCTAssertEqual(dch, "/opt/example/bin/dch")
            calls.args.append(args)
            calls.dones.append(done)
        }
        m.farActions.start = { _, _, args, _, _, done in
            calls.moves.append(args)
            guard let config = calls.config else { return true }
            let known = args.dropFirst(4).first.map(config.contains) == true
            done(AgentIsland.actionResult(status: known ? 0 : 1, output: Data((known ? #"{"name":"api","group":"Day","result":"ok","reason":""}"#
                : #"{"name":"api","group":null,"result":"failed","reason":"no_group"}"#).utf8)))
            return true
        }
        m.refresh()
        return Rig(m: m, store: store, calls: calls, lister: lister, log: log)
    }

    private func take(_ r: Rig, _ json: String, after: TimeInterval = AgentWindowModel.remoteEvery) {
        r.lister.answer(json)
        r.log.clock += after
        r.m.refresh()
    }

    private func answer(_ r: Rig, _ i: Int, _ ran: Ran) throws {
        try XCTUnwrap(r.calls.dones.indices.contains(i) ? r.calls.dones[i] : nil, "call \(i)")(ran)
        let e = expectation(description: "main queue")
        DispatchQueue.main.async { e.fulfill() }
        wait(for: [e], timeout: 5)
    }

    /// What waits on the main queue has run.
    private func settle() {
        let e = expectation(description: "main queue")
        DispatchQueue.main.async { e.fulfill() }
        wait(for: [e], timeout: 5)
    }

    private static func said(_ kind: String, _ reason: String = "", status: Int32? = nil) -> Ran {
        let end = #""result":"\#(reason.isEmpty ? "ok" : "failed")","reason":"\#(reason)"}"#
        let line = kind == "rename" ? #"{"old":"Night","new":"Late","moved":1,"# + end : #"{"name":"Night","edit":"\#(kind)","# + end
        return Ran(status: status ?? (reason.isEmpty ? 0 : 1), out: Data((line + "\n").utf8))
    }

    private func run(_ r: Rig, _ v: AgentSidebarVerb, _ host: String = "studio.local", in section: String = AgentRemoteGroupsTests.night) {
        XCTAssertTrue(r.m.runFarGroup(.far(host, v), section: section))
    }
    private func reply(_ r: Rig, _ text: String?) throws { r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), text) }
    private func section(_ r: Rig, _ id: String = AgentRemoteGroupsTests.night) -> AgentSidebar.Section? { r.m.sections.first { $0.id == id } }
    private func titles(_ e: [Entry]) -> [String] {
        e.map { switch $0 { case let .item(t, on, _, _), let .submenu(t, on, _): on ? t : "(\(t))"; case .divider: "-"; case let .note(t): "note " + t } }
    }

    // MARK: The calls

    func testTheFiveCallsWordForWord() throws {
        let r = rig()
        run(r, .renameGroup); try reply(r, "  Late shift ")
        try answer(r, 0, Self.said("rename", "exists"))
        run(r, .groupPattern); try reply(r, "-qa$ | \"x\" ")
        try answer(r, 1, Self.said("pattern", "bad_pattern"))
        run(r, .groupColor(Self.red))
        try answer(r, 2, Self.said("color", "bad_color"))
        run(r, .groupColor(nil))
        try answer(r, 3, Self.said("color", "bad_color"))
        run(r, .deleteGroup)
        XCTAssertEqual(r.calls.args.count, 4, "it asks first")
        try reply(r, "")
        r.m.newGroup = .init(far: try XCTUnwrap(r.m.row(.remote(host: "studio.local", name: "api"))?.remote), name: " Day ")
        r.m.answerNewGroup(true)
        let head = ["--host", "studio.local"]
        XCTAssertEqual(r.calls.args, [
            head + ["--group-rename", "Night", "Late shift", "--json"],
            head + ["--group-edit", "Night", "--pattern", "-qa$ | \"x\" ", "--json"],
            head + ["--group-edit", "Night", "--color", Self.red, "--json"],
            head + ["--group-edit", "Night", "--color", "none", "--json"],
            head + ["--group-edit", "Night", "--delete", "--json"],
            head + ["--group-edit", "Day", "--add", "--json"],
        ])
        for a in r.calls.args { XCTAssertEqual(DchGroupEdit(Array(a.dropFirst(2)))?.argv, Array(a.dropFirst(2)), "the other Mac's own reader") }
    }

    func testNothingIsSentForWhatStaysAsItIs() throws {
        let r = rig()
        for (v, text) in [(AgentSidebarVerb.renameGroup, "Night"), (.groupPattern, "^night-"), (.renameGroup, nil), (.groupPattern, nil), (.deleteGroup, nil)] {
            run(r, v); try reply(r, text)
            XCTAssertTrue(r.m.groupEdit == nil)
        }
        run(r, .groupColor(Self.blue))
        XCTAssertEqual(r.calls.args, [])
        XCTAssertFalse(r.m.runFarGroup(.renameGroup, section: Self.night), "this Mac's item")
    }

    // MARK: Shown at once

    func testARenameShowsAtOnceKeepsTheFoldAndTheFormsChoiceAndComesBackOnRefusal() throws {
        let r = rig(), m = r.m
        m.setCollapsed(Self.night, true)
        m.openNewSession()
        m.setNewSessionHost("studio.local")
        m.setNewSessionGroup("Night")
        run(r, .renameGroup)
        XCTAssertEqual(m.groupEdit?.text, "Night")
        try reply(r, "Late")
        XCTAssertTrue(m.groupEdit == nil)
        XCTAssertEqual(section(r, Self.late)?.title, "Late")
        XCTAssertEqual(section(r, Self.late)?.farColor, Self.blue, "its colour goes along")
        XCTAssertTrue(section(r) == nil)
        XCTAssertTrue(m.isCollapsed(Self.late))
        XCTAssertEqual(m.newSession?.group, "Late")
        try answer(r, 0, Self.said("rename", "exists"))
        XCTAssertEqual(section(r)?.title, "Night")
        XCTAssertTrue(section(r, Self.late) == nil && m.isCollapsed(Self.night) && !m.isCollapsed(Self.late))
        XCTAssertEqual(m.newSession?.group, "Night")
        XCTAssertEqual(m.dirLine?.text, "Night was not renamed: studio has a group with this name")
        run(r, .renameGroup); try reply(r, "Late")
        try answer(r, 1, Self.said("rename"))
        XCTAssertTrue(m.dirLine == nil, "the old reason goes")
        XCTAssertTrue(section(r, Self.late) != nil && m.isCollapsed(Self.late))
        take(r, Self.list("Late", groups: [Self.group("n1", "Late", "^night-", Self.blue)]))
        XCTAssertTrue(section(r, Self.late) != nil && m.isCollapsed(Self.late))
        XCTAssertEqual(m.newSession?.group, "Late")
    }

    func testColourPatternAndDeleteShowAtOnce() throws {
        let r = rig()
        run(r, .groupColor(Self.red))
        XCTAssertEqual(section(r)?.farColor, Self.red)
        try answer(r, 0, Self.said("color"))
        XCTAssertEqual(section(r)?.farColor, Self.red, "until its list comes")
        run(r, .groupPattern); try reply(r, "^n")
        try answer(r, 1, Self.said("pattern"))
        run(r, .groupPattern)
        XCTAssertEqual(r.m.groupEdit?.text, "^n")
        try reply(r, nil)
        run(r, .deleteGroup); try reply(r, "")
        XCTAssertTrue(section(r) == nil)
        XCTAssertEqual(section(r, "Sessions")?.rows.contains { $0.id == .remote(host: "studio.local", name: "api") }, true, "its session stays")
        try answer(r, 2, Self.said("delete", "no_group"))
        XCTAssertEqual(section(r)?.farColor, Self.red, "back as it was")
        XCTAssertEqual(r.m.dirLine?.text, "Night was not deleted: studio no longer has this group")
    }

    func testADeleteAskedUnderAnotherNameIsNotSent() throws {
        let r = rig()
        run(r, .deleteGroup)
        let ask = try XCTUnwrap(r.m.groupEdit)
        take(r, Self.list("Shift", groups: [Self.group("n1", "Shift", "^night-", Self.blue)]))
        XCTAssertNotNil(section(r, AgentSidebar.farGroupFold("Shift")), "control: renamed there, the same group")
        r.m.answerGroupEdit(ask, "")
        XCTAssertEqual(r.calls.args, [])
        XCTAssertEqual(r.m.dirLine?.text, "Night is no longer on studio")
        XCTAssertNil(r.m.groupEdit)
    }

    func testAListThatSaysMoreWinsAndOneFromBeforeDoesNot() throws {
        let r = rig()
        run(r, .groupColor(Self.red))
        take(r, Self.list())
        XCTAssertEqual(section(r)?.farColor, Self.red, "still from before the edit")
        take(r, Self.list(groups: [Self.group("n1", "Night", "^other", Self.blue)]), after: 2 * AgentWindowModel.remoteEvery)   // the same list twice: asked half as often
        XCTAssertEqual(section(r)?.farColor, Self.blue, "another change was made there: its list wins")
        try answer(r, 0, Self.said("color"))
        XCTAssertEqual(section(r)?.farColor, Self.blue)
        let s = rig()
        run(s, .groupColor(Self.red))
        try answer(s, 0, Self.said("color"))
        take(s, Self.list())
        XCTAssertEqual(section(s)?.farColor, Self.red)
        take(s, Self.list(), after: AgentRemoteActions.moveSettle)
        XCTAssertEqual(section(s)?.farColor, Self.blue, "long after the ok, what it lists is so")
    }

    func testNoAnswerTakesItBackAndSaysItMayBeDone() throws {
        let r = rig()
        for (i, ran) in [Ran(status: 15, signalled: true), Ran(status: 7), Ran(status: 143)].enumerated() {
            run(r, .deleteGroup); try reply(r, "")
            try answer(r, i, ran)
            XCTAssertTrue(section(r) != nil)
            XCTAssertEqual(r.m.dirLine?.text, "studio did not answer: Night may be deleted all the same")
        }
        run(r, .renameGroup); try reply(r, "Late")
        r.m.close()
        try answer(r, 3, Self.said("rename", "exists"))
        XCTAssertEqual(r.m.dirLine?.text, "studio did not answer: Night may be deleted all the same", "after the window closed: nothing")
    }

    func testOneChangeOfAGroupAtATimeAndTwoInARow() throws {
        let r = rig()
        run(r, .renameGroup); try reply(r, "Late")
        run(r, .groupColor(Self.red), in: Self.late)
        XCTAssertEqual(r.calls.args.count, 1)
        XCTAssertEqual(r.m.dirLine?.text, "Another change of Late on studio is still running")
        run(r, .groupPattern, "studio.local", in: Self.both); try reply(r, "b")
        XCTAssertEqual(r.calls.args.count, 2, "another group is free")
        try answer(r, 0, Self.said("rename"))
        run(r, .groupColor(Self.red), in: Self.late)
        XCTAssertEqual(r.calls.args.last, ["--host", "studio.local", "--group-edit", "Late", "--color", Self.red, "--json"])
        XCTAssertEqual(section(r, Self.late)?.farColor, Self.red, "both over the list from before them")
        take(r, Self.list("Late", groups: [Self.group("n1", "Late", "^night-", Self.blue)]))
        XCTAssertEqual(section(r, Self.late)?.farColor, Self.red, "the first is in the list, the second not yet")
        try answer(r, 2, Self.said("color", "io_error"))
        XCTAssertEqual(section(r, Self.late)?.farColor, Self.blue)
    }

    // MARK: Words

    func testEachAnswerInWords() {
        func why(_ r: Ran, _ e: DchGroupEdit = .rename("Night", "Late")) -> String? { Groups.line(AgentRemoteGroupEnd(r, e, mac: "studio"), e, name: "Night", mac: "studio") }
        let not = "Night was not renamed: "
        for (reason, words) in [("exists", "studio has a group with this name"), ("bad_name", "studio does not take this name"),
                                ("no_group", "studio no longer has this group"), ("io_error", "studio could not save it")] {
            XCTAssertEqual(why(Self.said("rename", reason)), not + words)
        }
        XCTAssertEqual(why(Self.said("pattern", "bad_pattern"), .pattern("Night", "(")), "The pattern of Night was not changed: studio does not take this pattern")
        XCTAssertEqual(why(Self.said("color", "bad_color"), .color("Night", "none")), "The colour of Night was not changed: studio does not take this colour")
        XCTAssertEqual(why(Self.said("add", "full"), .add("Night")), "Night was not made: studio has all 8 groups in use")
        XCTAssertEqual(why(Ran(status: 6, err: "dch: studio.local: does not support --group-rename (needs a newer Prosper there, not dch serve)\n")),
                       not + "update Prosper on studio")
        XCTAssertEqual(why(Ran(status: 4, err: "dch: studio.local: \(DchCtl.createOff)\n")), not + "sessions may not be started on studio")
        XCTAssertEqual(why(Ran(status: 4)), not + "studio refused it")
        XCTAssertEqual(why(Ran(status: -1)), not + "dch did not start on this Mac")
        XCTAssertTrue(why(Self.said("rename", status: 7)) == nil, "its ok came before the link was lost")
        XCTAssertTrue(why(Self.said("rename")) == nil)
        XCTAssertEqual(why(Ran(status: 1, out: Data(#"{"name":"Night","edit":"color","result":"ok","reason":""}"#.utf8))), not + "studio could not save it", "another verb's line")
    }

    func testANameOrPatternDchRefusesIsRefusedInTheField() throws {
        let r = rig()
        run(r, .renameGroup)
        for bad in ["-x", "a=b", "Sessions", "history", "  ", String(repeating: "a", count: 33), "a\u{202e}b", "a\u{7}b", "a\u{200f}", "BOTH"] {
            try reply(r, bad)
            XCTAssertTrue(r.m.groupEdit?.refused != nil, bad.debugDescription)
        }
        try reply(r, "a\u{202e}b")
        XCTAssertEqual(r.m.groupEdit?.refused, Groups.nameText)
        try reply(r, nil)
        run(r, .groupPattern)
        for bad in [String(repeating: "a", count: 513), "a\nb", "\u{2066}a"] {
            try reply(r, bad)
            XCTAssertEqual(r.m.groupEdit?.refused, Groups.patternText)
        }
        XCTAssertEqual(r.calls.args, [])
        try reply(r, "(")
        XCTAssertEqual(r.calls.args.count, 1, "whether it compiles the other Mac says")
        run(r, .renameGroup, in: Self.both)
        try reply(r, "BOTH")
        XCTAssertEqual(r.calls.args.last, ["--host", "studio.local", "--group-rename", "Both", "BOTH", "--json"], "its own name in another case")
    }

    func testTheFieldStartsWithThePatternAsSent() throws {
        let over = String(repeating: "a", count: 513)
        for (sent, text, known) in [("^night-", "^night-", true), ("", "", true), (nil, "", false), (over, "", false), ("a\\u202eb", "", false)] as [(String?, String, Bool)] {
            let r = rig(Self.list(groups: [Self.group("n1", "Night", sent)]))
            run(r, .groupPattern)
            XCTAssertEqual(r.m.groupEdit?.text, text)
            XCTAssertEqual(r.m.groupEdit?.far?.listed?.pattern != nil, known, sent ?? "none")
            try reply(r, "")
            XCTAssertEqual(r.calls.args.count, text.isEmpty ? 0 : 1, "an empty Return changes only a pattern that is there")
        }
    }

    // MARK: The menu

    func testAFarGroupHasTheLocalEntriesInTheirOrderAndThisMacsStayAsTheyWere() throws {
        let r = rig()
        let menu = try XCTUnwrap(r.m.farGroupMenus[Self.night])
        XCTAssertEqual(titles(menu.entries), ["New session here…", "Colour", "Rename…", "Pattern…", "-", "Delete…"])
        let local = AgentWindowControls.groupMenu(store: r.store, rows: [], name: "Work")
        XCTAssertEqual(titles(menu.entries), titles(local), "an empty group's here")
        XCTAssertEqual(menu.entries.map(\.symbol), local.map(\.symbol))
        XCTAssertEqual(local, [
            .item("New session here…", enabled: true, checked: nil, verb: .newSessionInGroup("Work")),
            .submenu("Colour", enabled: true, AgentWindowControls.colourItems(shown: r.store.groupColors["w9"], automatic: true)),
            .item("Rename…", enabled: true, checked: nil, verb: .renameGroup),
            .item("Pattern…", enabled: true, checked: nil, verb: .groupPattern),
            .divider,
            .item("Delete…", enabled: true, checked: nil, verb: .deleteGroup),
        ])
        XCTAssertEqual(menu.label("Night"), "Night on studio actions")
        guard case let .submenu(_, _, colours)? = menu.entries.first(where: { if case .submenu = $0 { true } else { false } }) else { return XCTFail("Colour") }
        XCTAssertEqual(colours.first, .item(SessionGroup.palette[0].name, enabled: true, checked: true, verb: .far("studio.local", .groupColor(Self.blue))))
        XCTAssertTrue(r.m.farGroupMenus[AgentSidebar.groupFold("w9")] == nil, "a group both Macs have by name is this Mac's")
        XCTAssertTrue(AgentWindowModel.groupDropTarget(try XCTUnwrap(section(r))) == nil, "no target for this Mac's rows")
        run(r, .newSessionInGroup("Night"))
        XCTAssertEqual(r.m.newSession?.host, "studio.local")
        XCTAssertEqual(r.m.newSession?.group, "Night")
        XCTAssertEqual(rig(dch: [1, 312, 0]).m.farGroupMenus[Self.night].map { titles($0.entries).first }, "note needs dch 1.313.0")
    }

    func testAGroupOfTwoOtherMacsHasASubmenuForEach() throws {
        let r = rig()
        let menu = try XCTUnwrap(r.m.farGroupMenus[Self.both])
        XCTAssertEqual(titles(menu.entries), ["mini", "studio"])
        XCTAssertEqual(menu.entries.map(\.symbol), [AgentMenuSymbol.mac, AgentMenuSymbol.mac])
        XCTAssertEqual(menu.label("Both"), "Both on mini and studio actions")
        guard case let .submenu(_, _, mini)? = menu.entries.first else { return XCTFail("mini") }
        XCTAssertTrue(titles(mini).contains("Colour"), "with its own submenu")
        XCTAssertTrue(mini.contains(.item("Rename…", enabled: true, checked: nil, verb: .far("mini.local", .renameGroup))))
        r.m.setCollapsed(Self.both, true)
        run(r, .renameGroup, "mini.local", in: Self.both)
        XCTAssertEqual(r.m.groupEdit?.place, "Both on mini")
        try reply(r, "Late")
        XCTAssertEqual(r.calls.args, [["--host", "mini.local", "--group-rename", "Both", "Late", "--json"]])
        XCTAssertEqual(section(r, Self.both)?.rows.map(\.id), [.remote(host: "studio.local", name: "web")], "the other Mac's stays")
        XCTAssertTrue(r.m.isCollapsed(Self.both) && r.m.isCollapsed(Self.late))
        try answer(r, 0, Self.said("rename", "exists"))
        XCTAssertTrue(r.m.isCollapsed(Self.both) && !r.m.isCollapsed(Self.late))
        run(r, .renameGroup, "studio.local", in: Self.both)
        let old = try XCTUnwrap(r.m.groupEdit)
        run(r, .renameGroup, "mini.local", in: Self.both)
        r.m.answerGroupEdit(old, "Late")
        XCTAssertEqual(r.calls.args.count, 1, "an answer to the other Mac's field")
        XCTAssertEqual(r.m.groupEdit?.far?.host, "mini.local")
    }

    func testAMacThatDoesNotAnswerHasItsEntriesOffWithTheReason() throws {
        let r = rig(Self.list(stale: true))
        XCTAssertEqual(titles(try XCTUnwrap(r.m.farGroupMenus[Self.night]).entries).filter { $0 != "-" && $0 != "(New session here…)" },
                       ["note studio does not answer now", "(Colour)", "(Rename…)", "(Pattern…)", "(Delete…)"])
        run(r, .deleteGroup)
        XCTAssertTrue(r.m.groupEdit == nil)
        XCTAssertEqual(r.m.dirLine?.text, "studio does not answer now")
    }

    func testTheMacGoesInTheMiddleOfTheField() throws {
        let r = rig()
        run(r, .renameGroup)
        take(r, Self.list(stale: true))
        try reply(r, "Late")
        XCTAssertEqual(r.m.groupEdit?.refused, "studio does not answer now", "the text stays in the field")
        take(r, Self.list(studio: false))
        XCTAssertTrue(r.m.groupEdit == nil, "no header, no field: the keys are free")
        XCTAssertFalse(r.m.typingName)
        XCTAssertEqual(r.calls.args, [])
    }

    // MARK: New group…

    func testNewGroupOfAMoveIsMadeThereAndTakesTheSession() throws {
        let r = rig(), row = try XCTUnwrap(r.m.row(.remote(host: "studio.local", name: "api")))
        guard case let .submenu(_, _, items)? = r.m.farMoveMenu(row).first else { return XCTFail("Move to group") }
        XCTAssertEqual(titles(items), ["Night", "Both", "Work", "-", "New group…"])
        r.m.runMove(.newGroup, far: try XCTUnwrap(row.remote))
        r.m.newGroup?.name = "night"
        r.m.answerNewGroup(true)
        XCTAssertEqual(r.m.newGroup?.refused, "Another group has this name")
        r.m.newGroup?.name = "Day"
        r.m.answerNewGroup(true)
        XCTAssertTrue(r.m.newGroup == nil)
        XCTAssertEqual(r.calls.moves, [], "not before the group is there")
        try answer(r, 0, Self.said("add"))
        XCTAssertEqual(r.calls.moves, [["--host", "studio.local", "--group-set", "api", "Day", "--json"]])
        r.m.runMove(.newGroup, far: try XCTUnwrap(row.remote))
        r.m.newGroup?.name = "Dawn"
        r.m.answerNewGroup(true)
        try answer(r, 1, Self.said("add", "full"))
        XCTAssertEqual(r.calls.moves.count, 1)
        XCTAssertEqual(r.m.dirLine?.text, "Dawn was not made: studio has all 8 groups in use")
        XCTAssertFalse(r.m.groupsThere("studio.local")?.contains { $0.name == "Dawn" } ?? true)
    }

    /// #3379: an older Prosper there says ok before its dch's config has the group: one repeat, and only of that.
    func testAMoveRightAfterTheOkIsAskedOnceMore() throws {
        func rig(_ name: String) throws -> (Rig, () -> [@MainActor () -> Void]) {
            let r = self.rig()
            var waits: [@MainActor () -> Void] = []
            r.m.remoteAfter = { d, f in if d == AgentRemoteStart.groupWait { waits.append(f) } }
            r.calls.config = ["Night"]
            r.m.runMove(.newGroup, far: try XCTUnwrap(r.m.row(.remote(host: "studio.local", name: "api"))?.remote))
            r.m.newGroup?.name = name
            r.m.answerNewGroup(true)
            try answer(r, 0, Self.said("add"))
            settle()
            return (r, { waits })
        }
        let move = ["--host", "studio.local", "--group-set", "api", "Day", "--json"], key = AgentSessionKey(dir: "@studio.local", name: "api")
        let (r, waits) = try rig("Day")
        XCTAssertEqual(r.calls.moves, [move])
        XCTAssertEqual(waits().count, 1)
        r.calls.config?.insert("Day")
        waits().last?()
        settle()
        XCTAssertEqual(r.calls.moves, [move, move])
        XCTAssertTrue(r.m.farActions.words[key] == nil, "the first no goes with the move that worked")
        let (s, again) = try rig("Day")
        again().last?()
        settle()
        XCTAssertEqual(s.calls.moves.count, 2)
        XCTAssertEqual(again().count, 1, "never a third")
        XCTAssertEqual(s.m.farActions.words[key], AgentIsland.noGroupText)
        let (t, late) = try rig("Day")
        XCTAssertTrue(t.m.moveFar("Night", try XCTUnwrap(t.m.row(.remote(host: "studio.local", name: "api"))?.remote)) == nil)
        settle()
        late().last?()
        XCTAssertEqual(t.calls.moves.map { $0[4] }, ["Day", "Night"], "the person moved it elsewhere meanwhile")
        let (u, closed) = try rig("Day")
        u.m.close()
        closed().last?()
        XCTAssertEqual(u.calls.moves.count, 1)
        let (v, none) = try rig("Night shift")
        v.calls.config = []
        XCTAssertTrue(v.m.moveFar("Night", try XCTUnwrap(v.m.row(.remote(host: "studio.local", name: "api"))?.remote)) == nil)
        settle()
        XCTAssertEqual(none().count, 1, "a move with no new group before it is not repeated")
    }

    /// #3379: the agent finishes while the person types: its row goes to Needs you, the group has no row here.
    func testTheFieldStaysWhenTheLastRowGoesToNeedsYou() throws {
        let waiting = Self.list().replacingOccurrences(of: #""name":"api","alias":"","host":"studio.local","state":"idle""#,
                                                       with: #""name":"api","alias":"","host":"studio.local","state":"done""#)
        for verb in [AgentSidebarVerb.renameGroup, .groupPattern] {
            let r = rig(), place = r.m.sections.map(\.id)
            run(r, verb)
            take(r, waiting)
            XCTAssertEqual(r.m.sections.first { $0.id == AgentSidebar.needsYouTitle }?.rows.count, 1, "control: it went there")
            XCTAssertTrue(r.m.groupEdit != nil)
            XCTAssertEqual(r.m.sections.map(\.id).filter(place.contains), place, "its header, where it was")
            XCTAssertEqual(section(r).map { AgentSidebar.drawsHeader($0, items: 0) }, true)
            XCTAssertEqual(section(r)?.farColor, Self.blue)
            try reply(r, "Late")
            XCTAssertEqual(r.calls.args.last?.dropFirst(2).first, verb == .renameGroup ? "--group-rename" : "--group-edit")
            XCTAssertTrue(r.m.groupEdit == nil)
            XCTAssertFalse(r.m.sections.contains { AgentSidebar.isFarGroup($0.id) && $0.rows.isEmpty }, "the empty header goes with the field")
        }
        let r = rig()
        run(r, .renameGroup)
        take(r, waiting)
        run(r, .renameGroup, in: Self.both)
        XCTAssertTrue(section(r) == nil, "the field went to another group")
        XCTAssertEqual(r.m.groupEdit?.id, Self.both)
        try reply(r, nil)
        let renamed = rig()
        run(renamed, .renameGroup)
        take(renamed, waiting)
        take(renamed, waiting.replacingOccurrences(of: "Night", with: "Shift"), after: 2 * AgentWindowModel.remoteEvery)
        XCTAssertTrue(renamed.m.groupEdit != nil, "the same group under another name")
        XCTAssertEqual(section(renamed)?.title, "Shift")
        let gone = rig()
        run(gone, .renameGroup)
        take(gone, waiting)
        take(gone, waiting.replacingOccurrences(of: Self.nightNow + ",", with: ""), after: 2 * AgentWindowModel.remoteEvery)
        XCTAssertTrue(gone.m.groupEdit == nil && section(gone) == nil, "its Mac no longer lists it")
    }

    /// #3379: 31 bytes as typed, 46 as Process hands them on.
    func testANameIsMeasuredInBothForms() throws {
        let typed = String(repeating: "\u{439}", count: 15) + "a"
        XCTAssertEqual(typed.utf8.count, 31)
        XCTAssertTrue(DchGroupEdit.nameOK(typed), "control")
        XCTAssertEqual(Groups.nameRefusal(typed, taken: []), Groups.longText)
        XCTAssertTrue(Groups.nameRefusal(String(repeating: "\u{439}", count: 8), taken: []) == nil, "32 decomposed")
        XCTAssertTrue(Groups.nameRefusal(String(repeating: "a", count: 32), taken: []) == nil)
        let r = rig()
        XCTAssertEqual(r.m.farGroupOff("studio.local", "studio", name: typed), Groups.longText)
        XCTAssertTrue(r.m.farGroupOff("studio.local", "studio", name: "Night") == nil)
        run(r, .renameGroup)
        try reply(r, typed)
        XCTAssertEqual(r.m.groupEdit?.refused, Groups.longText)
        XCTAssertEqual(r.calls.args, [])
    }

    /// #3379
    func testAnEditClearsOnlyTheLineOfItsOwnGroup() throws {
        let r = rig(), line = "The colour of Both was not changed: studio does not take this colour"
        run(r, .groupColor(Self.red), in: Self.both)
        try answer(r, 0, Self.said("color", "bad_color"))
        XCTAssertEqual(r.m.dirLine?.text, line)
        run(r, .groupColor(Self.red))
        try answer(r, 1, Self.said("color"))
        XCTAssertEqual(r.m.dirLine?.text, line, "another group")
        run(r, .groupColor(Self.red), "mini.local", in: Self.both)
        try answer(r, 2, Self.said("color"))
        XCTAssertEqual(r.m.dirLine?.text, line, "the group of that name on another Mac")
        run(r, .groupColor(Self.red), in: Self.both)
        try answer(r, 3, Self.said("color"))
        XCTAssertTrue(r.m.dirLine == nil)
    }

    // MARK: Drawn

    /// The header through the accessibility tree: the menu names the Mac, nothing moves, in light and dark, at 1x and 2x.
    func testTheHeaderNamesTheMacOnTheAccessibilityTree() throws {
        let r = rig(), menu = try XCTUnwrap(r.m.farGroupMenus[Self.night])
        for scale in [1.0, 2.0] {
            ThemeRuntime.scale = scale
            for scheme in [ColorScheme.light, .dark] {
                for still in [false, true] {
                    func view(_ e: AgentWindowModel.GroupEdit?) -> some View {
                        AgentSectionHeader(title: "Night", count: 1, toggle: {}, section: Self.night, edit: e, far: menu)
                            .frame(width: AgentWindowModel.fullSidebarWidth - sz(16)).preferredColorScheme(scheme)
                            .environment(\._accessibilityReduceMotion, still)
                    }
                    let size = CGSize(width: AgentWindowModel.fullSidebarWidth, height: sz(160)), what = "\(scale) \(scheme) \(still)"
                    let plain = AXTreeSupport.tree(view(nil), size) { $0.contains { $0.named("Night on studio actions") } }
                    XCTAssertTrue(plain.contains { $0.named("Night on studio actions") }, what)
                    let far = try XCTUnwrap(r.m.farGroups(try XCTUnwrap(section(r))).first)
                    let ask = AgentWindowModel.GroupEdit(id: Self.night, kind: .delete, name: "Night", text: "Night", far: far)
                    let asked = AXTreeSupport.tree(view(ask), size) { $0.contains { $0.named("Delete group Night on studio") } }
                    XCTAssertTrue(asked.contains { $0.named(Groups.deleteQuestion("Night", mac: "studio")) }, what)
                    let field = AgentWindowModel.GroupEdit(id: Self.night, kind: .rename, name: "Night", text: "Night", far: far)
                    let typed = AXTreeSupport.tree(view(field), size) { $0.contains { $0.named("Name of group Night on studio") } }
                    XCTAssertTrue(typed.contains { $0.named("Name of group Night on studio") }, what)
                }
            }
        }
    }
}

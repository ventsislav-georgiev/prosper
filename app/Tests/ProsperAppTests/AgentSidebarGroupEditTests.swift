import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2166: a group header's "\u{22EF}" Rename…, Pattern… and Delete…, asked in place in the header and applied through
/// Settings' groups editor (SessionGroupsEditor: its rows, reasons and saved list) over the model's stored-list seams.
/// Offscreen only: no menu popped, no window shown, no real defaults for the group list (storedGroups / saveGroups),
/// no real dch (AgentWindowSidebarMenuTests' recorder controller; nothing launches).
final class AgentSidebarGroupEditTests: XCTestCase {
    /// AgentWindowSidebarMenuTests' fakes (store, recorder controller, window model, titles), not its rows.
    private let rig = AgentWindowSidebarMenuTests()
    static let ellipsis = "\u{2026}"

    /// A model on the grouped store (QA -qa$, Docs ^doc, Empty ^zzz) whose stored list is `stored` and whose save
    /// records into it (and into the store's groups, as the island's regroup publishes them).
    @MainActor
    final class Rig {
        let st: AgentIslandStore, m: AgentWindowModel, rec: AgentWindowSidebarMenuTests.Launches
        var stored: [SessionGroup]
        var saves = 0
        init(_ t: AgentWindowSidebarMenuTests) {
            let st = t.groupedStore(), rec = AgentWindowSidebarMenuTests.Launches()
            (self.st, self.rec, stored) = (st, rec, st.sessionGroups)
            m = t.model(st, t.controller(st, rec))
            m.storedGroups = { [unowned self] in stored }
            m.saveGroups = { [unowned self] in stored = $0; saves += 1; self.st.sessionGroups = $0 }
        }
        var qa: SessionGroup? { stored.first { $0.id == "qa" } }
    }

    // MARK: the menu

    /// A stored group's menu ends Colour ▸, Rename…, Pattern…, a divider, Delete… (each with its verb and symbol, the
    /// earlier items as before); Sessions, Needs you, History and Other machines are no stored group: none of them.
    /// Red at base: compile error (no verbs). Mutant 2166-menu-gate fails it.
    @MainActor
    func testGroupMenuEditItemsForAStoredGroupOnly() throws {
        let st = rig.groupedStore()
        st.controlDch = rig.bin([1, 196, 0])
        let menu = AgentWindowControls.groupMenu(store: st, rows: try rig.groupRows(st, "qa"), name: "QA")
        XCTAssertEqual(rig.titles(menu).suffix(7), ["-", AgentWindowControls.newSessionHereLabel, AgentWindowControls.colourLabel,
                                                    "Rename" + Self.ellipsis, "Pattern" + Self.ellipsis, "-", "Delete" + Self.ellipsis])
        XCTAssertEqual(Array(menu.suffix(4)), [.item("Rename" + Self.ellipsis, enabled: true, checked: nil, verb: .renameGroup),
                                               .item("Pattern" + Self.ellipsis, enabled: true, checked: nil, verb: .groupPattern),
                                               .divider,
                                               .item("Delete" + Self.ellipsis, enabled: true, checked: nil, verb: .deleteGroup)])
        XCTAssertEqual(menu.suffix(4).map(\.symbol), [AgentMenuSymbol.rename, AgentMenuSymbol.pattern, nil, AgentMenuSymbol.remove])
        XCTAssertTrue(AgentMenuSymbol.all.contains(AgentMenuSymbol.pattern))
        let edits = ["Rename" + Self.ellipsis, "Pattern" + Self.ellipsis, "Delete" + Self.ellipsis]
        for name in ["Sessions", AgentSidebar.needsYouTitle, "History", AgentSidebar.otherMachinesTitle] {
            let t = rig.titles(AgentWindowControls.groupMenu(store: st, rows: try rig.groupRows(st, "qa"), name: name))
            XCTAssertTrue(t.allSatisfy { !edits.contains($0) }, "\(name): no edit items")
        }
        // The header gets a menu only for a group's section (AgentSidebar.groupSessions): none for the fixed ones.
        let sections = AgentSidebar.sections(sessions: st.sessions, history: st.history, sort: .name, groups: st.sessionGroups,
                                             details: .all, now: AgentWindowSidebarMenuTests.now)
        for s in sections where !s.id.hasPrefix("group:") {
            XCTAssertTrue(AgentSidebar.groupSessions(s) == nil, "\(s.title): no group menu")
        }
        XCTAssertEqual(AgentWindowControls.deleteGroupQuestion("QA"), "Delete QA? Sessions in it go back to automatic placement.")
    }

    // MARK: Rename…

    /// Rename… opens the field on that group with its name; Return stores the new name through Settings' save (the
    /// id, pattern and colour kept) and closes the field; the same name again stores nothing. Red at base: compile error.
    @MainActor
    func testRenameIsStoredThroughTheSettingsEditor() throws {
        let r = Rig(rig)
        defer { r.m.close() }
        r.m.runGroup(.renameGroup, name: "QA", rows: [])
        XCTAssertEqual(r.m.groupEdit, AgentWindowModel.GroupEdit(id: "qa", kind: .rename, name: "QA", text: "QA"))
        XCTAssertTrue(r.m.typingName, "the window's key chords stand down for the field")
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), "Testers")
        XCTAssertEqual(r.stored.map(\.name), ["Testers", "Docs", "Empty"])
        XCTAssertEqual(r.qa, SessionGroup(id: "qa", name: "Testers", pattern: "-qa$"))
        XCTAssertEqual(r.saves, 1)
        XCTAssertTrue(r.m.groupEdit == nil, "closed")
        r.m.runGroup(.renameGroup, name: "Testers", rows: [])
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), "Testers")
        XCTAssertEqual(r.saves, 1, "unchanged: no save")
        XCTAssertEqual(r.rec.args.count, 0, "nothing ran")
    }

    /// Each name Settings refuses is refused with Settings' words, the field stays open and the old name stays stored:
    /// another group's name (case folded), a blank name, a dash-led name, a reserved one. Mutants 2166-rename-no-reason
    /// and 2166-refusal-closes fail it.
    @MainActor
    func testRenameRefusalsShowSettingsWordsAndKeepTheName() throws {
        let r = Rig(rig)
        defer { r.m.close() }
        r.m.runGroup(.renameGroup, name: "QA", rows: [])
        for (name, why) in [("docs", "Another group has this name: not saved"),
                            ("  ", "A name is 1-32 bytes, without \"=\": not saved"),
                            ("-qa", "\(AgentIsland.dashNameText): not saved"),
                            ("History", "dch uses this name for its own tab: not saved")] {
            r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), name)
            XCTAssertEqual(r.m.groupEdit?.refused, why, name)
            XCTAssertEqual(r.m.groupEdit?.kind, .rename, "\(name): the field stays")
            XCTAssertEqual(r.qa?.name, "QA", "\(name): the old name stays")
        }
        XCTAssertEqual(r.saves, 0)
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), nil)
        XCTAssertTrue(r.m.groupEdit == nil, "Escape closes it")
    }

    // MARK: Pattern…

    /// Pattern… shows the current pattern; a valid one is stored (an empty one too: a manual-only group, as Settings
    /// saves it); an invalid or match-everything regex is refused with Settings' words, the old pattern kept. Mutant
    /// 2166-pattern-no-reason fails it.
    @MainActor
    func testPatternIsStoredAndAnInvalidOneRefused() throws {
        let r = Rig(rig)
        defer { r.m.close() }
        r.m.runGroup(.groupPattern, name: "QA", rows: [])
        XCTAssertEqual(r.m.groupEdit?.text, "-qa$", "the field shows the current pattern")
        XCTAssertEqual(r.m.groupEdit?.kind, .pattern)
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), "(unclosed")
        XCTAssertEqual(r.m.groupEdit?.refused, "Not a valid regex: not saved")
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), ".*")
        XCTAssertEqual(r.m.groupEdit?.refused, "Matches every session: not saved")
        XCTAssertEqual(r.qa?.pattern, "-qa$")
        XCTAssertEqual(r.saves, 0)
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), "-(qa|test)$")
        XCTAssertEqual(r.qa?.pattern, "-(qa|test)$")
        XCTAssertEqual(r.qa?.name, "QA")
        XCTAssertTrue(r.m.groupEdit == nil)
        r.m.runGroup(.groupPattern, name: "QA", rows: [])
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), "")
        XCTAssertEqual(r.qa?.pattern, "", "an empty pattern: a manual-only group")
        XCTAssertEqual(r.saves, 2)
    }

    // MARK: Delete…

    /// Delete… asks first (nothing stored); Cancel keeps the group; Delete removes it, the others kept in order. Mutant
    /// 2166-delete-no-ask fails it.
    @MainActor
    func testDeleteAsksCancelKeepsConfirmRemoves() throws {
        let r = Rig(rig)
        defer { r.m.close() }
        r.m.runGroup(.deleteGroup, name: "QA", rows: [])
        XCTAssertEqual(r.m.groupEdit?.kind, .delete)
        XCTAssertEqual(r.m.groupEdit?.name, "QA")
        XCTAssertFalse(r.m.typingName, "a question, no field")
        XCTAssertEqual(r.saves, 0, "asked, not removed")
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), nil)
        XCTAssertTrue(r.m.groupEdit == nil)
        XCTAssertEqual(r.stored.map(\.id), ["qa", "docs", "none"], "Cancel keeps it")
        r.m.runGroup(.deleteGroup, name: "QA", rows: [])
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), "QA")
        XCTAssertEqual(r.stored.map(\.id), ["docs", "none"])
        XCTAssertEqual(r.saves, 1)
        XCTAssertEqual(r.rec.args.count, 0, "no session stopped or moved")
    }

    // MARK: asks and answers

    /// A name no stored group has opens nothing; another ask's late answer (the Rename field going away as Pattern opens
    /// on the same group) leaves the new ask open. Mutant 2166-late-answer fails it.
    @MainActor
    func testOnlyTheOpenAskIsAnswered() throws {
        let r = Rig(rig)
        defer { r.m.close() }
        r.m.runGroup(.renameGroup, name: "Sessions", rows: [])
        XCTAssertTrue(r.m.groupEdit == nil, "no stored group: nothing opens")
        r.m.runGroup(.renameGroup, name: "QA", rows: [])
        let rename = try XCTUnwrap(r.m.groupEdit)
        r.m.runGroup(.groupPattern, name: "QA", rows: [])
        r.m.answerGroupEdit(rename, nil)
        XCTAssertEqual(r.m.groupEdit?.kind, .pattern, "the old field's nil is not this ask's")
        r.m.answerGroupEdit(rename, "Other")
        XCTAssertEqual(r.qa?.name, "QA")
        XCTAssertEqual(r.saves, 0)
    }

    /// The fold of a renamed group stays as it was: its section keeps its id (groupFold of the group id) under the new
    /// title. Mutant 2166-fold-by-name fails it.
    @MainActor
    func testTheFoldOfARenamedGroupStays() throws {
        let saved = Preferences.agentWindowCollapsedSections
        defer { Preferences.agentWindowCollapsedSections = saved }
        let r = Rig(rig)
        defer { r.m.close() }
        r.m.setVisible(true)
        r.m.setCollapsed(AgentSidebar.groupFold("qa"), true)
        XCTAssertTrue(r.m.isCollapsed(AgentSidebar.groupFold("qa")))
        r.m.runGroup(.renameGroup, name: "QA", rows: [])
        r.m.answerGroupEdit(try XCTUnwrap(r.m.groupEdit), "Testers")
        let section = try XCTUnwrap(r.m.sections.first { $0.title == "Testers" })
        XCTAssertEqual(section.id, AgentSidebar.groupFold("qa"))
        XCTAssertTrue(r.m.isCollapsed(section.id), "still folded")
        XCTAssertFalse(r.m.isCollapsed(try XCTUnwrap(r.m.sections.first { $0.title == "Docs" }).id))
    }

    // MARK: the header

    /// The header in edit mode keeps its slot (the field lies over the title), Delete's question adds a line under it,
    /// as does a refusal; both drawn at scale 1 to PNGs (PROSPER_RENDER_DIR too when set). Offscreen, never shown.
    @MainActor
    func testHeaderEditModesDrawInPlace() throws {
        let savedScale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = savedScale }
        ThemeRuntime.scale = 1
        let out = tempDir()
        let extra = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        let st = rig.groupedStore()
        let rows = try rig.groupRows(st, "qa")
        func header(_ e: AgentWindowModel.GroupEdit?) throws -> NSView {
            let h = NSHostingView(rootView: AgentSectionHeader(title: "QA", count: rows.count, toggle: {}, group: (store: st, rows: rows),
                                                               color: Color(hex: SessionGroup.palette[2].hex), edit: e)
                .frame(width: AgentWindowModel.fullSidebarWidth - sz(16)).background(Color(white: 0.1)).preferredColorScheme(.dark))
            h.frame = CGRect(origin: .zero, size: CGSize(width: AgentWindowModel.fullSidebarWidth - sz(16), height: 10))
            h.frame.size = h.fittingSize
            h.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            h.layoutSubtreeIfNeeded()
            return h
        }
        func write(_ h: NSView, _ name: String) throws {
            let rep = try XCTUnwrap(h.bitmapImageRepForCachingDisplay(in: h.bounds))
            h.cacheDisplay(in: h.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: out.appendingPathComponent("\(name).png"))
            if let extra { try png.write(to: extra.appendingPathComponent("\(name).png")) }
        }
        let plain = try header(nil).fittingSize.height
        let rename = try header(AgentWindowModel.GroupEdit(id: "qa", kind: .rename, name: "QA", text: "QA"))
        XCTAssertEqual(rename.fittingSize.height, plain, accuracy: 0.5, "the field lies over the title")
        try write(rename, "group-header-rename")
        let refused = try header(AgentWindowModel.GroupEdit(id: "qa", kind: .rename, name: "QA", text: "QA",
                                                            refused: "Another group has this name: not saved"))
        XCTAssertGreaterThan(refused.fittingSize.height, plain, "the reason is a line under the header")
        try write(refused, "group-header-rename-refused")
        let delete = try header(AgentWindowModel.GroupEdit(id: "qa", kind: .delete, name: "QA", text: "QA"))
        XCTAssertGreaterThan(delete.fittingSize.height, plain + sz(20), "the question and its buttons under the header")
        try write(delete, "group-header-delete")
    }
}

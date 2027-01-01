import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3231: made-up signatures, and who was asked for one. A pid in `hung` gets its answer when it is taken out.
private final class FakeSigners: ProcessFactReader, @unchecked Sendable {
    static let apple = ProcessSigning(flags: 0x2400_0001, team: nil), acme = ProcessSigning(flags: 0x2000_0001, team: "ACME42")
    static let adHoc = ProcessSigning(flags: 0x2000_0003, team: nil), broken = ProcessSigning(flags: 0x2400_0000, team: "ACME42")
    static let none = ProcessSigning(flags: 1, team: nil), noTeam = ProcessSigning(flags: 0x2000_0001, team: nil)

    private let lock = NSLock()
    private var _asked: [Int32] = [], _hung: Set<Int32> = [], _signings: [Int32: ProcessAnswer<ProcessSigning>] = [:]
    var asked: [Int32] { lock.withLock { _asked } }
    /// #3381: stands still until a row moves it.
    private var _now = ContinuousClock.now
    var now: ContinuousClock.Instant { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
    var hung: Set<Int32> { get { lock.withLock { _hung } } set { lock.withLock { _hung = newValue } } }
    var signings: [Int32: ProcessAnswer<ProcessSigning>] { get { lock.withLock { _signings } } set { lock.withLock { _signings = newValue } } }

    func signing(_ pid: Int32) -> ProcessAnswer<ProcessSigning> {
        lock.withLock { _asked.append(pid) }
        let end = Date().addingTimeInterval(60)
        while hung.contains(pid), Date() < end { usleep(1_000) }
        return signings[pid] ?? .refused
    }
    func isSandboxed(_ pid: Int32) -> ProcessAnswer<Bool> { .refused }
    func responsible(_ pid: Int32) -> ProcessAnswer<Int32> { .refused }
    func ids(_ pid: Int32) -> ProcessAnswer<ProcessIDs> { .refused }
    func bundle(around program: String) -> ProcessBundle { ProcessBundle(problem: .noBundle) }
}

private let few = [fakeProcess(11, name: "launcher"), fakeProcess(12, name: "editor"), fakeProcess(13, name: "tool"), fakeProcess(14, name: "patched"),
                   fakeProcess(15, name: "script"), fakeProcess(16, name: "guarded")]
private let signings: [Int32: ProcessAnswer<ProcessSigning>] = [11: .given(FakeSigners.apple), 12: .given(FakeSigners.acme), 13: .given(FakeSigners.adHoc),
                                                                14: .given(FakeSigners.broken), 15: .given(FakeSigners.none)]

/// The window with its table, never ordered in.
@MainActor
private final class SignerStage {
    let feed: ProcessFeed, facts = FakeSigners(), w = ProcessInspectorWindow(), model: ProcessInspectorModel, window: NSWindow
    /// The rows after each change, from now on.
    var past: [[Int32]] = []

    init(_ rows: [ProcessRow] = few, columns: [ProcessColumn] = ProcessColumn.usual, setting: ((inout ProcessFrame.Settings) -> Void)? = nil) async throws {
        let feed = ProcessFeed(rows), facts = facts
        self.feed = feed
        facts.signings = signings
        w.present = { _ in }
        w.rememberFrame = { $0.setContentSize(NSSize(width: 1_100, height: 420)) }
        w.isCovered = { _ in false }
        // `isThere` asks for the start: that of the made-up rows.
        let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { _ in 10_000_000 },
                                     suspendRefusal: { _ in nil }, setSuspended: { _, _, _ in XCTFail("a signal"); return "a test" }, isSuspended: { _ in nil }, list: { nil })
        w.makeModel = {
            let model = feed.model(signals: signals, columns: columns, facts: facts)
            if let setting { model.frame.change(setting) }
            return model
        }
        w.extLive = true
        w.show()
        window = try XCTUnwrap(w.window)
        model = try XCTUnwrap(w.model)
        await eventually("first") { feed.waits.count == 1 }
        await settle()
    }
    func close() { facts.hung = []; window.close() }

    func settle() async {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    func next(_ rows: [ProcessRow]? = nil) async {
        let waits = feed.waits.count
        if let rows { feed.rows = rows }
        feed.go()
        await eventually("next") { feed.waits.count == waits + 1 }
        await settle()
    }
    func follow() {
        let shown = model.onChange
        model.onChange = { [unowned self] in
            shown?()
            past.append(pids)
        }
    }
    var table: ProcessNSTableView? {
        func find(_ view: NSView?) -> ProcessNSTableView? { (view as? ProcessNSTableView) ?? view?.subviews.lazy.compactMap { find($0) }.first }
        return find(window.contentView)
    }
    var pids: [Int32] { model.rows.map(\.id.pid) }
    var chosen: [Int32] { model.actions.selected.map(\.pid).sorted() }
    var lines: [String] { model.actions.notes.map(\.text) }
    var count: String? { ProcessStatusBar.fields(model.frame.numbers, selected: 0, on: [.count]).first?.text }
    func choose(_ pids: Int32...) { table?.selectRowIndexes(IndexSet(model.rows.indices.filter { pids.contains(model.rows[$0].id.pid) }), byExtendingSelection: false) }
    /// As a click with Command does.
    func add(_ pid: Int32) { model.rows.firstIndex { $0.id.pid == pid }.map { table?.selectRowIndexes([$0], byExtendingSelection: true) } }
    func shows(_ wanted: [Int32], _ what: String, line: UInt = #line) async {
        await eventually("\(what): \(wanted), not \(pids)", line: line) { pids == wanted }
        await settle()
    }
}

/// #3491: a table of macOS with nothing of ours, in a window that is never shown.
@MainActor
private final class PlainRows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 300, height: 600)), count: Int
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600), styleMask: .titled, backing: .buffered, defer: true)
    init(_ count: Int) {
        self.count = count
        super.init()
        window.isReleasedWhenClosed = false
        table.addTableColumn(NSTableColumn(identifier: .init("a")))
        (table.allowsMultipleSelection, table.dataSource, table.delegate) = (true, self, self)
        window.contentView?.addSubview(table)
        table.reloadData()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { count }
}

final class ProcessShowItTests: XCTestCase {
    private func signed(_ row: ProcessRow, _ answer: ProcessAnswer<ProcessSigning>) -> ProcessRow {
        var row = row, facts = ProcessFacts()
        facts.signing = answer
        row.facts = facts
        return row
    }
    private var known: [ProcessRow] { few.map { signed($0, signings[$0.id.pid] ?? .refused) } }

    // MARK: hide signed programs

    func testWhatCountsAsSigned() {
        func isHidden(_ answer: ProcessAnswer<ProcessSigning>) -> Bool { ProcessHideRule.signed.hides(signed(few[0], answer)) }
        XCTAssertTrue(isHidden(.given(FakeSigners.apple)) && isHidden(.given(FakeSigners.acme)))
        for stays in [.given(FakeSigners.adHoc), .given(FakeSigners.broken), .given(FakeSigners.none), .given(FakeSigners.noTeam), .refused, .missing, .late, .notAsked] as [ProcessAnswer<ProcessSigning>] {
            XCTAssertFalse(isHidden(stays), "\(stays)")
        }
        XCTAssertEqual(ProcessHideRule.on(stored: ["signed"]), [.signed])
    }

    @MainActor func testTheRuleHidesThemAndAsksOnceForEach() async throws {
        let s = try await SignerStage()
        defer { s.close() }
        XCTAssertEqual(s.facts.asked, [], "nobody needs them yet")
        s.choose(11, 13)
        ProcessCommand.hide(.signed).run(in: s.model)
        await s.shows([13, 14, 15, 16], "hidden without another reading")
        XCTAssertEqual(s.feed.reads, 1)
        XCTAssertEqual(s.chosen, [13])
        XCTAssertEqual(s.count, "Processes: 6 (2 hidden)")
        s.follow()
        s.facts.signings[17] = .given(FakeSigners.acme)
        await s.next(few + [fakeProcess(17, name: "new")])
        XCTAssertEqual(s.facts.asked.sorted(), [11, 12, 13, 14, 15, 16, 17], "each once")
        XCTAssertFalse(s.past.isEmpty || s.past.contains { !Set($0).isDisjoint(with: [11, 12, 17]) }, "\(s.past)")
        ProcessCommand.hide(.signed).run(in: s.model)
        await s.shows([11, 12, 13, 14, 15, 16, 17], "all again")
    }

    @MainActor func testWhileSignaturesAreStillRead() async throws {
        let s = try await SignerStage()
        defer { s.close() }
        s.facts.hung = [12]
        s.follow()
        ProcessCommand.hide(.signed).run(in: s.model)
        await eventually("one is missing") { s.count == "Processes: 6 (1 hidden, still reading 1 signature)" }
        XCTAssertTrue(s.pids.contains(12), "not known yet: it stays")
        s.facts.hung = []
        for _ in 0..<50 where s.pids != [13, 14, 15, 16] { await s.next() }
        XCTAssertEqual(s.pids, [13, 14, 15, 16])
        XCTAssertEqual(s.count, "Processes: 6 (2 hidden)")
        for (before, after) in zip(s.past, s.past.dropFirst()) { XCTAssertTrue(Set(after).isSubset(of: before), "a row came back: \(s.past)") }
        XCTAssertEqual(s.facts.asked.filter { $0 == 12 }.count, 1)
    }

    /// #3381
    @MainActor func testASignatureThatBreaksBringsTheProgramBack() async throws {
        let s = try await SignerStage(setting: { $0.hides = [.signed] })
        defer { s.close() }
        await s.shows([13, 14, 15, 16], "from the start")
        s.facts.signings[12] = .given(FakeSigners.broken)
        s.facts.signings[13] = .given(FakeSigners.broken)
        await s.next()
        XCTAssertEqual(s.facts.asked.count, 6, "not so soon")
        s.facts.now += .seconds(31)
        await s.next()
        await s.shows([12, 13, 14, 15, 16], "the hidden one is back")
        XCTAssertEqual(s.model.rows.first { $0.id.pid == 13 }?.row.facts.signing.value?.isBroken, true, "and the one on screen says it")
        // Nobody is asked while it is covered or paused, or once nothing needs it.
        var asked = s.facts.asked.count
        s.model.isCovered = true
        s.facts.now += .seconds(31)
        await s.next()
        XCTAssertEqual(s.facts.asked.count, asked, "covered")
        let waits = s.feed.waits.count
        s.model.isCovered = false
        await eventually("seen again") { s.facts.asked.count > asked && s.feed.waits.count > waits }
        asked = s.facts.asked.count
        s.model.togglePause()
        s.facts.now += .seconds(31)
        ProcessCommand.hide(.signed).run(in: s.model)
        await s.shows([11, 12, 13, 14, 15, 16], "the rule is off")
        XCTAssertEqual(s.facts.asked.count, asked, "paused")
        s.model.togglePause()
        await eventually("reads again") { s.feed.waits.count > waits + 1 }
        XCTAssertEqual(s.facts.asked.count, asked, "nothing needs it")
    }

    /// #3491: what a search for a signer hides can come into it.
    @MainActor func testASignatureThatBreaksComesIntoTheSearch() async throws {
        let s = try await SignerStage()
        defer { s.close() }
        s.model.type("signer:broken")
        await s.shows([14], "searched")
        s.facts.signings[12] = .given(FakeSigners.broken)
        await s.next()
        XCTAssertEqual(s.facts.asked.count, 6, "not so soon")
        s.facts.now += .seconds(31)
        await s.next()
        await s.shows([12, 14], "it has broken since")
        XCTAssertEqual(s.facts.asked.count, 11, "each once more, but for the one that never had an answer")
        await s.next()
        XCTAssertEqual(s.facts.asked.count, 11, "and not again so soon")
        s.model.isCovered = true
        s.facts.now += .seconds(31)
        await s.next()
        XCTAssertEqual(s.facts.asked.count, 11, "covered")
    }

    @MainActor func testAnOrdinaryWordAsksOnlyForTheRowInSight() async throws {
        let s = try await SignerStage(columns: [.name, .pid, .signer])
        defer { s.close() }
        s.model.type("tool")
        await s.shows([13], "an ordinary word")
        let asked = s.facts.asked.count
        s.facts.now += .seconds(31)
        await s.next()
        XCTAssertEqual(s.facts.asked.dropFirst(asked), [13])
    }

    func testWhoseSignatureCouldBringItBack() {
        func pids(_ text: String, _ fitting: Set<ProcessIdentity>?, _ hides: Set<ProcessHideRule> = []) -> [Int32] {
            var search = RowSearch(text: text)
            search.hides = hides
            return search.hiddenBySigner(in: known, fitting: fitting).map(\.pid).sorted()
        }
        let one: Set = [few[3].id]
        XCTAssertEqual(pids("signer:broken", one), [11, 12, 13, 15, 16])
        XCTAssertEqual(pids("signer:broken", nil), [], "nothing is searched yet")
        XCTAssertEqual(pids("signer:", one), [])
        XCTAssertEqual(pids("tool", one), [])
        XCTAssertEqual(pids("tool", one, [.signed]), [11, 12], "the rule alone")
        XCTAssertEqual(pids("signer:broken", one, [.signed]), [11, 12, 13, 15, 16])
        XCTAssertEqual(pids("signer:broken", one, [.others]), few.filter { !ProcessHideRule.others.hides($0) && $0.id != few[3].id }.map(\.id.pid), "another rule hides it all the same")
    }

    @MainActor func testPausedItNeedsNoReading() async throws {
        let s = try await SignerStage()
        defer { s.close() }
        s.model.togglePause()
        ProcessCommand.hide(.signed).run(in: s.model)
        await s.shows([13, 14, 15, 16], "paused")
        XCTAssertEqual(s.feed.reads, 1)
    }

    @MainActor func testNobodyIsAskedWhileTheWindowIsCovered() async throws {
        let s = try await SignerStage(columns: ProcessColumn.usual + [.signer], setting: { $0.hides = [.signed] })
        defer { s.close() }
        await s.shows([13, 14, 15, 16], "from the start")
        s.model.isCovered = true
        await s.next(few + [fakeProcess(17, name: "new")])
        XCTAssertFalse(s.facts.asked.contains(17))
        s.model.isCovered = false
        await eventually("seen again") { s.facts.asked.contains(17) }
        XCTAssertEqual(s.facts.asked.count, 7)
    }

    // MARK: search by signer

    func testTheSearchFindsWordsOfTheSigner() {
        var finder = RowFinder()
        func found(_ text: String, _ modes: RowSearch.Mode..., in rows: [ProcessRow]? = nil) -> [Int32] {
            var search = RowSearch(text: text)
            for mode in modes { search.toggle(mode) }
            return (finder.find(search, in: rows ?? known).fitting ?? []).map(\.pid).sorted()
        }
        XCTAssertEqual(found("signer:apple"), [11])
        XCTAssertEqual(found(" Signer: APPLE "), [11])
        XCTAssertEqual(found("signer:acme42"), [12], "the team")
        XCTAssertEqual(found("signer:hoc ad"), [13], "all words, in any order")
        XCTAssertEqual(found("signer:broken"), [14])
        XCTAssertEqual(found("signer:not signed"), [15])
        XCTAssertEqual(found("signer:apple", .exclude), [12, 13, 14, 15, 16])
        XCTAssertEqual(found("signer:Apple", .matchCase), [11])
        XCTAssertEqual(found("signer:apple", .matchCase), [])
        XCTAssertEqual(found("signer:app", .regex), [11], "a word, not a pattern")
        XCTAssertEqual(found("acme42"), [], "a normal word does not look at the signer")
        XCTAssertEqual(found("signer:apple", in: few), [])
        XCTAssertEqual(found("signer:apple"), [11], "the answer came: the kept one is no longer used")
        let empty = finder.find(RowSearch(text: "signer: "), in: known)
        XCTAssertTrue(empty.fitting == nil && empty.problem == .noSigner)
        XCTAssertEqual(finder.find(RowSearch(text: "signer:apple"), in: few).waiting, 6)
        XCTAssertEqual(finder.find(RowSearch(text: "apple"), in: few).waiting, 0)
        XCTAssertEqual(RowMatcher(RowSearch(text: "signer:apple"), ofPrograms: false).fits("/opt/signer:apple"), true, "a file's name")
    }

    @MainActor func testOnlyThatSearchReadsSigners() async throws {
        let s = try await SignerStage()
        defer { s.close() }
        s.model.type("tool")
        await s.shows([13], "a normal word")
        s.model.type("signer:")
        await s.shows([11, 12, 13, 14, 15, 16], "no word yet")
        await s.next()
        XCTAssertEqual(s.facts.asked, [])
        XCTAssertFalse(s.model.columns.contains(.signer))
        s.model.type("signer:acme")
        await s.shows([12], "found")
        s.model.type("signer:apple")
        await s.shows([11], "another")
        await s.next()
        XCTAssertEqual(s.facts.asked.sorted(), [11, 12, 13, 14, 15, 16], "each once")
    }

    // MARK: hidden, show it?

    @MainActor func testShowItTakesTheSearchAway() async throws {
        let s = try await SignerStage(setting: { $0.hides = [.signed] })
        defer { s.close() }
        s.model.type("tool")
        await s.shows([13], "searched")
        s.choose(13)
        XCTAssertTrue(s.model.goToProgram(15) == nil)
        XCTAssertEqual(s.lines, ["script (15) is hidden by the search \u{201C}tool\u{201D}"])
        XCTAssertTrue(s.pids == [13] && s.chosen == [13] && s.model.search.text == "tool", "nothing goes before the button")
        XCTAssertEqual(s.model.actions.notes.first?.isHidden, true)
        s.model.actions.showHidden?(few[4].id)
        await eventually("chosen") { s.chosen == [15] }
        XCTAssertEqual(s.pids, [13, 14, 15, 16], "the rule stays")
        XCTAssertEqual(s.model.frame.settings.hides, [.signed])
        XCTAssertEqual(s.lines, [])
    }

    @MainActor func testShowItTakesOnlyTheRulesAwayThatHideIt() async throws {
        let mine = ProcessCellContent.ownUser
        func row(_ pid: Int32, _ name: String, _ user: uid_t) -> ProcessRow {
            ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: 0, userID: user, user: "example", state: .running, nice: 0,
                       name: name, path: "/opt/\(name)", numbers: nil, rates: nil)
        }
        let rows = [row(11, "launcher", mine), row(12, "editor", mine), row(13, "tool", mine), row(15, "other", mine &+ 1)]
        let s = try await SignerStage(rows, setting: { $0.hides = [.signed, .others] })
        defer { s.close() }
        await s.shows([13], "two rules")
        s.model.type("tool")
        await eventually("searched") { s.model.status.isOn && s.model.isSearching }
        XCTAssertTrue(s.model.goToProgram(12) == nil)
        XCTAssertEqual(s.lines, ["editor (12) is hidden by \u{201C}Hide Signed Processes\u{201D} in the View menu and the search \u{201C}tool\u{201D}"])
        s.model.actions.showHidden?(rows[1].id)
        await eventually("chosen") { s.chosen == [12] }
        XCTAssertEqual(s.model.frame.settings.hides, [.others])
        await s.shows([11, 12, 13], "the other rule stays")
        XCTAssertTrue(s.lines.isEmpty && s.model.search.text.isEmpty)
    }

    /// The rule goes, the search does not hide it: the row is chosen when the reader has answered.
    @MainActor func testTheAnswerComesLater() async throws {
        let s = try await SignerStage(setting: { $0.hides = [.signed] })
        defer { s.close() }
        s.model.type("ed")
        await s.shows([14, 16], "searched")
        XCTAssertTrue(s.model.goToProgram(12) == nil)
        s.model.actions.showHidden?(few[1].id)
        XCTAssertEqual(s.chosen, [])
        await eventually("chosen") { s.chosen == [12] }
        XCTAssertTrue(s.model.search.text == "ed" && s.model.frame.settings.hides.isEmpty && s.lines.isEmpty)
    }

    @MainActor func testTheLineGoesWithItsReason() async throws {
        let s = try await SignerStage()
        defer { s.close() }
        s.model.type("tool")
        await s.shows([13], "searched")
        XCTAssertTrue(s.model.goToProgram(15) == nil && s.model.goToProgram(16) == nil)
        await s.next()
        XCTAssertEqual(s.lines.count, 2)
        await s.next(Array(few.prefix(5)))
        XCTAssertEqual(s.lines, ["script (15) is hidden by the search \u{201C}tool\u{201D}"], "the other one has ended")
        s.model.type("")
        await s.shows([11, 12, 13, 14, 15], "all")
        XCTAssertEqual(s.lines, [])
        XCTAssertEqual(s.chosen, [])
    }

    @MainActor func testFromTheCardToAHiddenParent() async throws {
        let rows = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell")]
        let s = try await SignerStage(rows)
        defer { s.close() }
        s.model.sort(by: ProcessSort(column: .name, ascending: true))
        s.model.type("shell")
        await s.shows([12], "searched")
        s.choose(12)
        s.model.actions.toggleCard()
        let parent = try XCTUnwrap(s.model.actions.card?.parent?.row)
        s.model.actions.goTo?(parent)
        XCTAssertEqual(s.lines, ["launcher (11) is hidden by the search \u{201C}shell\u{201D}"])
        s.model.actions.showHidden?(parent)
        await eventually("chosen") { s.chosen == [11] }
    }

    @MainActor func testTheButtonIsInTheLine() throws {
        func width(_ isHidden: Bool) -> CGFloat {
            let actions = ProcessFeed().model().actions
            actions.notes = [EndNote(id: few[0].id, text: "a", isHidden: isHidden)]
            let view = NSHostingView(rootView: ProcessEndResults(actions: actions).fixedSize())
            return view.fittingSize.width
        }
        XCTAssertGreaterThan(width(true), width(false) + sz(30))
    }

    // MARK: rows by keys

    private let fn: NSEvent.ModifierFlags = .function
    @MainActor private func press(_ s: SignerStage, _ code: UInt16, _ text: String, _ held: NSEvent.ModifierFlags = []) throws {
        try XCTUnwrap(s.table).keyDown(with: event(code, text, held))
    }
    private func event(_ code: UInt16, _ text: String, _ held: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    @MainActor private func home(_ s: SignerStage, _ held: NSEvent.ModifierFlags = []) throws { try press(s, 115, "\u{F729}", held.union(fn)) }
    @MainActor private func end(_ s: SignerStage, _ held: NSEvent.ModifierFlags = []) throws { try press(s, 119, "\u{F72B}", held.union(fn)) }
    @MainActor private func pageUp(_ s: SignerStage, _ held: NSEvent.ModifierFlags = []) throws { try press(s, 116, "\u{F72C}", held.union(fn)) }
    @MainActor private func pageDown(_ s: SignerStage, _ held: NSEvent.ModifierFlags = []) throws { try press(s, 121, "\u{F72D}", held.union(fn)) }
    @MainActor private func down(_ s: SignerStage, _ held: NSEvent.ModifierFlags = []) throws { try press(s, 125, "\u{F701}", held.union(fn)) }
    @MainActor private func up(_ s: SignerStage, _ held: NSEvent.ModifierFlags = []) throws { try press(s, 126, "\u{F700}", held.union(fn)) }
    private func many(_ range: ClosedRange<Int32>) -> [ProcessRow] { range.map { fakeProcess($0, name: "p\($0)") } }

    @MainActor func testHomeEndAndThePageKeysChooseRows() async throws {
        let s = try await SignerStage(many(100...199))
        defer { s.close() }
        let table = try XCTUnwrap(s.table)
        func isInSight() -> Bool { table.selectedRowIndexes.allSatisfy { table.rows(in: table.visibleRect).contains($0) } }
        try end(s)
        XCTAssertTrue(s.chosen == [199] && isInSight())
        try home(s)
        XCTAssertTrue(s.chosen == [100] && isInSight())
        try pageDown(s)
        let page = try XCTUnwrap(s.chosen.first) - 100
        XCTAssertTrue(s.chosen.count == 1 && page > 2 && page < 40 && isInSight(), "\(page)")
        try pageDown(s)
        XCTAssertEqual(s.chosen, [100 + 2 * page])
        try pageUp(s)
        XCTAssertEqual(s.chosen, [100 + page])
        try pageUp(s)
        try pageUp(s)
        XCTAssertEqual(s.chosen, [100], "no farther than the first")
        try pageDown(s, .shift)
        XCTAssertEqual(s.chosen, Array(100...(100 + page)))
        try home(s, .shift)
        XCTAssertEqual(s.chosen, [100])
        s.choose(150)
        try end(s, .shift)
        XCTAssertEqual(s.chosen, Array(150...199))
        try home(s, .shift)
        XCTAssertEqual(s.chosen, Array(100...150), "around its start")
        try down(s)
        XCTAssertEqual(s.chosen.count, 1, "the plain arrow is the system's")
    }

    @MainActor func testControlSpaceAndAll() async throws {
        let s = try await SignerStage(many(100...109))
        defer { s.close() }
        try press(s, 49, " ", .control)
        XCTAssertEqual(s.chosen, [100], "nothing was chosen: the first in sight")
        s.choose(103, 105)
        try press(s, 49, " ", .control)
        XCTAssertEqual(s.chosen, [103])
        try press(s, 49, " ", .control)
        XCTAssertEqual(s.chosen, [103, 105])
        try XCTUnwrap(s.table).selectAll(nil)
        XCTAssertEqual(s.chosen, Array(100...109))
        try up(s, .shift)
        XCTAssertEqual(s.chosen, Array(100...108), "from the first on")
    }

    @MainActor func testShiftGoesOnFromItsStartAfterARefresh() async throws {
        let s = try await SignerStage(many(100...139))
        defer { s.close() }
        s.choose(110)
        try down(s, .shift)
        try down(s, .shift)
        XCTAssertEqual(s.chosen, [110, 111, 112])
        await s.next(many(90...95) + many(103...139))
        XCTAssertEqual(s.chosen, [110, 111, 112])
        try down(s, .shift)
        XCTAssertEqual(s.chosen, [110, 111, 112, 113])
        for _ in 0..<5 { try up(s, .shift) }
        XCTAssertEqual(s.chosen, [108, 109, 110], "past the start")
        // The start has ended: the end that is left takes its place.
        await s.next(many(90...95) + many(103...109) + many(111...139))
        XCTAssertEqual(s.chosen, [108, 109])
        try up(s, .shift)
        XCTAssertEqual(s.chosen, [107, 108, 109])
        // Upwards from its start, and a row came above both meanwhile.
        s.choose(125)
        try up(s, .shift)
        try up(s, .shift)
        await s.next(many(80...95) + many(103...109) + many(111...139))
        try down(s, .shift)
        XCTAssertEqual(s.chosen, [124, 125])
        // One row chosen otherwise is a new start.
        s.choose(120)
        try down(s, .shift)
        XCTAssertEqual(s.chosen, [120, 121])
    }

    /// The busiest ones first, and another reading turns the order round: the lines are all other ones.
    @MainActor func testShiftGoesOnFromItsStartWhenTheOrderTurns() async throws {
        func rows(_ cpu: (Int32) -> Double) -> [ProcessRow] { (100...119).map { fakeProcess($0, name: "p\($0)", cpu: cpu($0)) } }
        let s = try await SignerStage(rows { Double(200 - $0) / 100 })
        defer { s.close() }
        s.model.sort(by: ProcessSort(column: .cpu, ascending: false))
        await s.settle()
        XCTAssertEqual(s.pids, Array(100...119))
        s.choose(110)
        for _ in 0..<3 { try down(s, .shift) }
        XCTAssertEqual(s.chosen, [110, 111, 112, 113])
        await s.next(rows { Double($0) / 100 })
        XCTAssertEqual(s.pids, Array((100...119).reversed()))
        try down(s, .shift)
        XCTAssertEqual(s.chosen, [110, 111, 112], "113 was the end and 110 is the start")
    }

    /// #3491: chosen side by side, and a refresh has put others between them.
    @MainActor func testShiftBeginsAnewWhenARefreshHasMovedTheRowsApart() async throws {
        // The busiest ones first.
        func order(_ pids: [Int32]) -> [ProcessRow] { pids.enumerated().map { fakeProcess($1, name: "p\($1)", cpu: Double(100 - $0) / 100) } }
        let usual = order(Array(100...119)), moved: [Int32] = [110] + Array(100...109) + Array(112...115) + [111] + Array(116...119), apart = order(moved)
        let s = try await SignerStage(usual)
        defer { s.close() }
        s.model.sort(by: ProcessSort(column: .cpu, ascending: false))
        for isDown in [true, false] {
            await s.next(usual)
            XCTAssertEqual(s.pids, Array(100...119))
            s.choose(110)
            try down(s, .shift)
            await s.next(apart)
            XCTAssertEqual(s.pids, moved)
            XCTAssertEqual(s.chosen, [110, 111], "the refresh itself changes nothing")
            if isDown { try down(s, .shift) } else { try up(s, .shift) }
            XCTAssertEqual(s.chosen, isDown ? [111, 116] : [111, 115])
            if isDown { try down(s, .shift) } else { try up(s, .shift) }
            XCTAssertEqual(s.chosen, isDown ? [111, 116, 117] : [111, 114, 115].sorted(), "and it goes on from there")
        }
        // With Command, one by one: the one added last.
        for isDown in [true, false] {
            await s.next(usual)
            s.choose(111)
            s.add(110)
            s.add(105)
            await s.next(apart)
            if isDown { try down(s, .shift) } else { try up(s, .shift) }
            XCTAssertEqual(s.chosen, isDown ? [105, 106] : [104, 105])
        }
    }

    /// #3491: with Command, and nothing was moved: as a plain table of macOS does it, which is asked here beside ours.
    @MainActor func testRowsChosenWithCommandStayAsInAPlainTable() async throws {
        let s = try await SignerStage(many(100...119)), plain = PlainRows(20)
        defer { s.close() }
        for (rows, keys) in [([3, 8], "dduuuu"), ([3, 8], "uudd"), ([8, 3], "dduuu"), ([3, 12, 8], "du"), ([3, 5], "uuu"), ([8, 6], "dddu"), ([8, 6], "du"),
                             ([5, 6, 7], "d"), ([5, 6, 7], "uu"), ([7, 6, 5], "dd"), ([7, 6, 5], "u")] as [([Int], String)] {
            plain.table.deselectAll(nil)
            s.table?.deselectAll(nil)
            for row in rows {
                plain.table.selectRowIndexes([row], byExtendingSelection: true)
                s.add(Int32(100 + row))
            }
            for (step, key) in keys.enumerated() {
                let (code, text): (UInt16, String) = key == "u" ? (126, "\u{F700}") : (125, "\u{F701}")
                try press(s, code, text, [.shift, .function])
                plain.table.keyDown(with: try event(code, text, [.shift, .function]))
                XCTAssertEqual(s.chosen, plain.table.selectedRowIndexes.map { Int32(100 + $0) }, "\(rows) \(keys), key \(step + 1)")
            }
        }
        // The one added last has ended: the two others stay two.
        s.model.setColoursOff([.ended])
        s.choose(103)
        s.add(108)
        s.add(105)
        await s.next(many(100...104) + many(106...119))
        try down(s, .shift)
        XCTAssertEqual(s.chosen, [103, 108, 109])
    }

    @MainActor func testNoRowsAndAQuestion() async throws {
        let s = try await SignerStage([])
        defer { s.close() }
        for held in [[], .shift] as [NSEvent.ModifierFlags] {
            try home(s, held)
            try pageDown(s, held)
        }
        try press(s, 49, " ", .control)
        XCTAssertEqual(s.chosen, [])
        await s.next(many(100...105))
        s.choose(102)
        s.model.choice.openChooser()
        XCTAssertTrue(s.model.isAsking)
        try end(s)
        XCTAssertEqual(s.chosen, [102], "a panel has the keys")
    }
}

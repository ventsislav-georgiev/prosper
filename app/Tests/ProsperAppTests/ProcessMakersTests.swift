import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3402: made-up files, and which of them were read. While `held`, a read does not end.
private final class FakeFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var _read: [String] = [], _held = false, _done = 0, _news = 0, _say: [String: LaunchSigner] = [:]
    var read: [String] { lock.withLock { _read } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var news: Int { lock.withLock { _news } }
    /// Files that were read to the end.
    var done: Int { lock.withLock { _done } }
    var say: [String: LaunchSigner] { get { lock.withLock { _say } } set { lock.withLock { _say = newValue } } }
    func hear() { lock.withLock { _news += 1 } }

    /// "/links/x" leads to "/Volumes/x", "/net/x" is on a disk far away; a file that nobody made up has no signature.
    func store(most: Int = ProcessMakerStore.most) -> ProcessMakerStore {
        ProcessMakerStore(most: most, isRemote: { $0.hasPrefix("/net/") }, clean: { ProcessFormat.maker($0, team: $1) },
                          real: { $0.hasPrefix("/links/") ? "/Volumes/" + $0.dropFirst(7) : $0 }) { path in
            self.lock.withLock { self._read.append(path) }
            let end = Date().addingTimeInterval(60)
            while self.held, Date() < end { usleep(1_000) }
            self.lock.withLock { self._done += 1 }
            return self.say[path] ?? .signed(.notSigned)
        }
    }
}

private func maker(_ name: String, _ team: String) -> LaunchSigner { .signed(.developer(name: "Developer ID Application: \(name) (\(team))", team: team)) }
private func signing(_ team: String?) -> ProcessSigning { ProcessSigning(flags: 0x2000_0001, team: team) }

private func program(_ pid: Int32, _ team: String?, _ path: String) -> ProcessRow {
    var row = fakeProcess(pid, path: path), facts = ProcessFacts()
    facts.signing = .given(signing(team))
    row.facts = facts
    return row
}

/// Says the team of a pid.
private struct FakeTeams: ProcessFactReader {
    let teams: [Int32: String]
    func signing(_ pid: Int32) -> ProcessAnswer<ProcessSigning> { .given(teams[pid].map { ProsperAppTests.signing($0) } ?? ProcessSigning(flags: 0x2400_0001, team: nil)) }
    func isSandboxed(_ pid: Int32) -> ProcessAnswer<Bool> { .refused }
    func responsible(_ pid: Int32) -> ProcessAnswer<Int32> { .refused }
    func ids(_ pid: Int32) -> ProcessAnswer<ProcessIDs> { .refused }
    func bundle(around program: String) -> ProcessBundle { ProcessBundle(problem: .noBundle) }
}

final class ProcessMakersTests: XCTestCase {
    private func names(_ store: ProcessMakerStore, _ rows: [ProcessRow]) -> [String?] {
        var rows = rows
        store.fill(&rows)
        return rows.map(ProcessFormat.signedBy)
    }

    // MARK: the store

    @MainActor func testOneFileForEachTeamAlsoForTwoWindows() async {
        let files = FakeFiles(), store = files.store()
        let rows = (0..<800).map { program(Int32($0 + 10), "TEAM\($0 % 15)", "/opt/\($0)") }
        files.say = Dictionary(uniqueKeysWithValues: (0..<800).map { ("/opt/\($0)", maker("Maker \($0 % 15)", "TEAM\($0 % 15)")) })
        files.held = true
        let one = store.begin { files.hear() }, two = store.begin { files.hear() }
        store.ask(rows)
        store.ask(rows.reversed())
        var early = rows
        store.fill(&early)
        XCTAssertTrue(early.allSatisfy { $0.maker == .awaited })
        files.held = false
        await eventually("each window is told") { files.news == 2 }
        XCTAssertEqual(files.read, (0..<15).map { "/opt/\($0)" }, "one of each team")
        XCTAssertEqual(names(store, rows), (0..<800).map { "Maker \($0 % 15) (TEAM\($0 % 15))" })
        store.ask(rows)
        XCTAssertEqual(store.edition, 1, "told once, not once for each team")
        // What a round costs once all names are known.
        let spent = ContinuousClock().measure {
            for _ in 0..<100 {
                var fresh = rows
                store.ask(fresh)
                store.fill(&fresh)
            }
        }
        print("#3402: 800 programs, all names known: \(spent / 100) for a round")
        XCTAssertEqual(files.read.count, 15)
        store.end(one)
        store.end(two)
    }

    @MainActor func testNothingIsReadUnlessSomebodyLooks() async {
        let files = FakeFiles(), store = files.store()
        let rows = [program(1, "AAA", "/opt/a"), program(2, "BBB", "/opt/b")]
        files.say = ["/opt/a": maker("A", "AAA"), "/opt/b": maker("B", "BBB")]
        store.ask(rows)
        XCTAssertEqual(files.read, [])
        files.held = true
        let one = store.begin { files.hear() }
        await eventually("begun") { files.read == ["/opt/a"] }
        store.end(one)
        files.held = false
        await eventually("the first is there") { self.names(store, rows)[0] == "A (AAA)" }
        XCTAssertEqual(names(store, rows)[1], "Developer (BBB)")
        XCTAssertEqual(files.read, ["/opt/a"], "nobody looks: no further file")
        let two = store.begin { files.hear() }
        await eventually("the rest") { files.news == 1 }
        XCTAssertEqual(files.read, ["/opt/a", "/opt/b"])
        XCTAssertEqual(names(store, rows), ["A (AAA)", "B (BBB)"])
        store.end(two)
    }

    @MainActor func testOnlyAGoodSignatureOfThatTeamCounts() async {
        let files = FakeFiles(), store = files.store()
        files.say = ["/opt/other": maker("Stranger", "OTHER"), "/opt/broken": .signed(.notValid("changed")), "/opt/good": maker("Example Ltd", "AAA")]
        let rows = ["other", "broken", "good", "spare"].enumerated().map { program(Int32($0.offset + 1), "AAA", "/opt/\($0.element)") }
        let one = store.begin { files.hear() }
        store.ask(rows)
        await eventually("read") { files.news == 1 }
        XCTAssertEqual(files.read, ["/opt/other", "/opt/broken", "/opt/good"])
        XCTAssertEqual(Set(names(store, rows)), ["Example Ltd (AAA)"])
        store.end(one)
    }

    @MainActor func testAfterThreeItStopsUntilANewProgramComes() async {
        let files = FakeFiles(), store = files.store()
        let rows = (1...6).map { program(Int32($0), "AAA", "/opt/\($0)") }
        let one = store.begin { files.hear() }
        store.ask(rows)
        await eventually("given up") { files.news == 1 }
        XCTAssertEqual(files.read, ["/opt/1", "/opt/2", "/opt/3"])
        var filled = rows
        store.fill(&filled)
        XCTAssertTrue(filled.allSatisfy { $0.maker == .untold })
        store.ask(rows)
        files.say = ["/opt/new": maker("Example Ltd", "AAA")]
        store.ask(rows + [program(7, "AAA", "/opt/new")])
        await eventually("the new one") { files.news == 2 }
        XCTAssertEqual(files.read, ["/opt/1", "/opt/2", "/opt/3", "/opt/new"])
        XCTAssertEqual(names(store, rows)[0], "Example Ltd (AAA)")
        store.end(one)
    }

    @MainActor func testNoGuardedFolderAndNoDiskFarAway() async {
        let files = FakeFiles(), store = files.store()
        let passed = ["/Users/example/Documents/tool", "/links/tool", "/net/tool", "/Volumes/tool"]
        files.say = Dictionary(uniqueKeysWithValues: (passed + ["/opt/good"]).map { ($0, maker("Example Ltd", "AAA")) })
        let rows = (passed + ["/opt/good"]).enumerated().map { program(Int32($0.offset + 1), "AAA", $0.element) } + [program(9, "BBB", passed[0])]
        let one = store.begin { files.hear() }
        store.ask(rows)
        await eventually("read") { files.news == 1 }
        XCTAssertEqual(files.read, ["/opt/good"], "and those passed over are no tries")
        XCTAssertEqual(names(store, rows), Array(repeating: "Example Ltd (AAA)", count: 5) + ["Developer (BBB)"])
        store.end(one)
    }

    @MainActor func testTheLimits() async {
        let files = FakeFiles(), store = files.store(most: 2)
        files.say = ["/opt/a": maker("A", "AAA"), "/opt/c": maker("C", "CCC"), "/opt/late": maker("B", "BBB")]
        let many = (0..<ProcessMakerStore.mostFiles).map { program(Int32($0 + 10), "BBB", "/opt/b\($0)") }
        let rows = [program(1, "AAA", "/opt/a")] + many + [program(2, "CCC", "/opt/c")]
        let one = store.begin { files.hear() }
        store.ask(rows)
        await eventually("read") { files.news == 1 }
        store.ask([program(3, "BBB", "/opt/late"), program(2, "CCC", "/opt/c")])
        XCTAssertEqual(store.count, 2)
        var filled = rows
        store.fill(&filled)
        XCTAssertEqual(filled.last?.maker, .untold, "no place for it, and nobody waits for it")
        XCTAssertEqual(filled.dropFirst().first?.maker, .untold, "no more files are remembered for it")
        XCTAssertEqual(files.read, ["/opt/a", "/opt/b0", "/opt/b1", "/opt/b2"])
        store.end(one)
    }

    // MARK: the words

    @MainActor func testAStrangersNameIsCleanedAndCut() async {
        XCTAssertEqual(ProcessFormat.maker("Developer ID Application: Google LLC (EQHXZ8M8AV)", team: "EQHXZ8M8AV"), "Google LLC")
        XCTAssertEqual(ProcessFormat.maker("Apple Development: Example (OTHER)", team: "AAA"), "Apple Development: Example (OTHER)")
        XCTAssertEqual(ProcessFormat.maker("\u{202E}Ex\u{2066}ample\nLtd\u{200F}", team: "AAA"), "Ex ample Ltd")
        XCTAssertNil(ProcessFormat.maker("Developer ID Application: \u{202E} (AAA)", team: "AAA"))
        let files = FakeFiles(), store = files.store(), rows = [program(1, "AAA", "/opt/long")]
        files.say = ["/opt/long": .signed(.developer(name: "\u{202E}" + String(repeating: "x", count: 10_000), team: "AAA"))]
        let one = store.begin { files.hear() }
        store.ask(rows)
        await eventually("read") { files.news == 1 }
        XCTAssertEqual(names(store, rows), [String(repeating: "x", count: ProcessMakerStore.longestName - 1) + " (AAA)"])
        store.end(one)
    }

    func testTheColumnAndTheSearchBeforeAndAfter() {
        func named(_ pid: Int32, _ team: String, _ now: ProcessRowMaker?) -> ProcessRow {
            var row = program(pid, team, "/opt/\(pid)")
            row.maker = now
            return row
        }
        let google = ProcessMaker(name: "Google LLC", path: "/opt/bin\u{202E}ary")
        var apple = fakeProcess(4), broken = named(5, "EQH", .known(google)), facts = ProcessFacts()
        facts.signing = .given(ProcessSigning(flags: 0x2400_0001, team: nil))
        apple.facts = facts
        facts.signing = .given(ProcessSigning(flags: 0x2400_0000, team: "EQH"))
        broken.facts = facts
        let rows = [named(1, "EQH", .known(google)), named(2, "AAA", .awaited), named(3, "BBB", nil), apple, broken]
        func cells(_ column: ProcessColumn) -> [ProcessCellContent] {
            rows.map { ProcessCellContent(FlatRow(row: $0, depth: 0, hasChildren: false, isOpen: false), column) }
        }
        XCTAssertEqual(cells(.signer).map(\.text), ["Google LLC (EQH)", "Developer (AAA)", "Developer (BBB)", "Apple", "Broken signature"])
        XCTAssertEqual(cells(.team).map(\.text).prefix(3), ["EQH", "AAA", "BBB"])
        let notes = cells(.signer).map(\.note)
        XCTAssertEqual(notes[0], "The name of the developer team, from the certificate in the file of one of its programs: /opt/bin ary")
        XCTAssertEqual(notes[1], "The name of this developer team is still being read.")
        XCTAssertTrue(notes[2] == nil && notes[3] == nil && notes[4] == ProcessColumnSpec.broken)
        XCTAssertEqual(cells(.signer).map(\.hint), [nil, nil, nil, nil, nil])
        XCTAssertEqual(ProcessCellContent(FlatRow(row: fakeProcess(6), depth: 0, hasChildren: false, isOpen: false), .signer).hint, ProcessColumnSpec.tooEarly)
        XCTAssertEqual(ProcessColumn.signer.spec.sorted(rows, true).map(\.id.pid), [4, 5, 2, 3, 1], "by what is shown")
        var finder = RowFinder()
        func found(_ text: String) -> [Int32] { (finder.find(RowSearch(text: text), in: rows).fitting ?? []).map(\.pid).sorted() }
        XCTAssertEqual(found("signer:google"), [1])
        XCTAssertEqual(found("signer:eqh"), [1])
        XCTAssertEqual(found("signer:developer"), [1, 2, 3], "one with a name is still a developer")
        XCTAssertEqual(found("signer:apple"), [4])
        XCTAssertEqual(found("google"), [])
        XCTAssertEqual(finder.find(RowSearch(text: "signer:google"), in: rows).unnamed, 1)
        XCTAssertEqual(finder.find(RowSearch(text: "google"), in: rows).unnamed, 0)
    }

    /// A program of macOS, read as the window of one program does it: it is Apple's, so it names no team.
    @MainActor func testAFileOfApples() async {
        XCTAssertEqual(ProcessSignature.read("/bin/ls"), .apple)
        let files = FakeFiles(), store = ProcessMakerStore(isRemote: { _ in false }, clean: { name, _ in name }), rows = [program(1, "AAA", "/bin/ls")]
        let one = store.begin { files.hear() }
        store.ask(rows)
        await eventually("read") { files.news == 1 }
        var filled = rows
        store.fill(&filled)
        XCTAssertEqual(filled.first?.maker, .untold)
        store.end(one)
    }

    // MARK: the list

    private static let teams: [Int32: String] = [11: "GGG", 12: "EEE", 13: "UUU"]
    private static let rows = [fakeProcess(10, path: "/opt/macos"), fakeProcess(11, path: "/opt/g"), fakeProcess(12, path: "/opt/e"), fakeProcess(13, path: "/opt/u")]

    @MainActor private func start(_ files: FakeFiles, columns: [ProcessColumn] = ProcessColumn.usual, search: String? = nil) async -> (ProcessFeed, ProcessInspectorModel) {
        files.say = ["/opt/g": maker("Google LLC", "GGG"), "/opt/e": maker("Another Ltd", "EEE")]       // "UUU" stays without a name
        let feed = ProcessFeed(Self.rows), model = feed.model(columns: columns, facts: FakeTeams(teams: Self.teams), makers: files.store())
        if let search { model.type(search) }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        return (feed, model)
    }
    @MainActor private func signers(_ model: ProcessInspectorModel) -> [String?] { model.rows.map { $0.text(.signer) } }
    @MainActor private func next(_ feed: ProcessFeed) async {
        let waits = feed.waits.count
        feed.go()
        await eventually("next") { feed.waits.count == waits + 1 }
    }
    private let known: Set<String?> = ["Apple", "Google LLC (GGG)", "Another Ltd (EEE)", "Developer (UUU)"]

    @MainActor func testNothingIsReadWithoutTheColumnAndTheSearch() async {
        let files = FakeFiles(), (feed, model) = await start(files, columns: ProcessColumn.usual + [.team])
        defer { model.stop() }
        ProcessCommand.hide(.signed).run(in: model)
        await eventually("hidden") { model.rows.isEmpty }
        model.type("google")
        await next(feed)
        ProcessCommand.hide(.signed).run(in: model)
        model.type("signer:")
        await next(feed)
        model.type("")
        await eventually("all") { model.rows.count == 4 }
        XCTAssertEqual(files.read, [])
        // Paused, and the teams are known already: the names come without a reading.
        model.togglePause()
        let reads = feed.reads
        model.show(model.columns + [.signer])
        await eventually("named") { Set(self.signers(model)) == self.known }
        XCTAssertEqual(files.read.sorted(), ["/opt/e", "/opt/g", "/opt/u"])
        XCTAssertEqual(feed.reads, reads)
    }

    @MainActor func testCoveredOrWithoutItsColumnItReadsNoFurther() async {
        let files = FakeFiles()
        files.held = true
        let (feed, model) = await start(files, columns: ProcessColumn.usual + [.signer])
        defer { model.stop() }
        await eventually("begun") { files.read.count == 1 }
        model.isCovered = true
        files.held = false
        await eventually("the first one ends") { files.done == 1 }      // held again too early, it would not
        await next(feed)
        await next(feed)
        XCTAssertEqual(files.read.count, 1, "covered")
        files.held = true
        model.isCovered = false
        await eventually("goes on") { files.read.count == 2 }
        model.show(model.columns.filter { $0 != .signer })
        files.held = false
        await next(feed)
        await next(feed)
        XCTAssertEqual(files.read.count, 2, "the column is gone")
        model.show(model.columns + [.signer])
        // The last one has no name: the list looks the same before it is read.
        await eventually("named, and all are read") { Set(self.signers(model)) == self.known && files.done == 3 }
        XCTAssertEqual(files.read.count, 3)
    }

    @MainActor func testTheListIsSortedOnceForAllNames() async {
        let files = FakeFiles()
        files.held = true
        let (feed, model) = await start(files, columns: ProcessColumn.usual + [.signer])
        defer { model.stop() }
        model.sort(by: ProcessSort(column: .signer, ascending: true))
        XCTAssertEqual(signers(model), ["Apple", "Developer (EEE)", "Developer (GGG)", "Developer (UUU)"])
        var past: [[String?]] = []
        model.onChange = { past.append(self.signers(model)) }
        files.held = false
        await eventually("named") { !past.isEmpty }
        await next(feed)
        XCTAssertEqual(past.first, ["Another Ltd (EEE)", "Apple", "Developer (UUU)", "Google LLC (GGG)"], "all of them at once")
        XCTAssertEqual(past.count, 2, "once for the names, once for the next reading: \(past)")
        XCTAssertEqual(files.read.count, 3)
    }

    @MainActor func testTheSearchWaitsAndLooksAgainAndEnds() async {
        let files = FakeFiles(), (feed, model) = await start(files)
        defer { model.stop() }
        func count() -> String? { ProcessStatusBar.fields(model.frame.numbers, selected: 0, on: [.count]).first?.text }
        files.held = true
        model.togglePause()             // so that only the names' coming can change the list
        model.type("signer:google")
        await eventually("it says so: \(count() ?? "")") { count() == "Processes: 4 (still reading 3 signatures)" }
        XCTAssertEqual(model.rows.count, 0)
        XCTAssertEqual(files.read.count, 1)
        files.held = false
        await eventually("found") { model.rows.map(\.id.pid) == [11] }
        XCTAssertEqual(count(), "Processes: 4", "nothing is awaited, although one team has no name")
        model.type("signer:nobody")
        await eventually("looked") { model.rows.isEmpty && model.status.shown == 0 }
        model.type("signer:developer")
        await eventually("developers") { model.rows.map(\.id.pid).sorted() == [11, 12, 13] }
        XCTAssertEqual(files.read.count, 3, "each once")
        XCTAssertEqual(feed.reads, 1)
    }

    /// The rows of a reading had their names put in, and then more came before its end.
    @MainActor func testNamesThatComeAtTheEndOfAReading() async {
        let files = FakeFiles(), totals = FakeFiles()
        (files.held, totals.held) = (true, true)
        files.say = ["/opt/g": maker("Google LLC", "GGG")]
        let book = ProcessTotalsBook(ProcessTotalSources(cpu: { {
            let end = Date().addingTimeInterval(60)
            while totals.held, Date() < end { usleep(1_000) }
            throw CancellationError()
        } }), limit: 60)
        let feed = ProcessFeed([Self.rows[1]])
        let model = feed.model(columns: ProcessColumn.usual + [.signer], facts: FakeTeams(teams: Self.teams), totals: book, makers: files.store())
        defer { model.stop() }
        model.start()
        await eventually("asked") { files.read.count == 1 }
        try? await Task.sleep(for: .milliseconds(50))       // the rows are filled right after; later the row says less, and is still true
        files.held = false
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.rows.count, 0)
        totals.held = false
        await eventually("first") { feed.waits.count == 1 }
        XCTAssertEqual(signers(model), ["Google LLC (GGG)"])
    }

    /// Names that come while the list is being read are in its rows at its end.
    @MainActor func testNamesThatComeDuringAReading() async {
        let files = FakeFiles()
        files.held = true
        let (feed, model) = await start(files, columns: ProcessColumn.usual + [.signer], search: "signer:google")
        defer { model.stop() }
        XCTAssertEqual(model.rows.count, 0)
        feed.held = true
        feed.go()
        await eventually("reads") { feed.reads == 2 }
        files.held = false
        await eventually("found") { model.rows.map(\.id.pid) == [11] }
        let waits = feed.waits.count
        feed.held = false
        await eventually("ended") { feed.waits.count == waits + 1 }
        await eventually("still found") { model.rows.map(\.id.pid) == [11] }
        XCTAssertEqual(signers(model), ["Google LLC (GGG)"])
        XCTAssertEqual(files.read.count, 3)
    }
}

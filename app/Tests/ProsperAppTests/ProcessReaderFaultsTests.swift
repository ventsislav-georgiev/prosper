import AppKit
import os
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// A call that does not come back until it is let go, and how often each was made.
private final class Hung: @unchecked Sendable {
    private let lock = NSLock()
    private var _held = true, _calls: [String] = []
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var calls: [String] { lock.withLock { _calls } }
    func call(_ name: String) -> String {
        lock.withLock { _calls.append(name) }
        while held { usleep(1_000) }
        return name
    }
}
private final class Answered: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [String?] = []
    var all: [String?] { lock.withLock { _all } }
    func add(_ one: String?) { lock.withLock { _all.append(one) } }
}

/// #3160: the one line in which the calls of all program windows wait.
@MainActor
final class ProcessCallLineTests: XCTestCase {
    private func hung() -> Hung {
        let hung = Hung()
        addTeardownBlock { hung.held = false }
        return hung
    }
    private func ask(_ line: ProcessCallLine, _ name: String, _ hung: Hung, _ answered: Answered, isLast: Bool = false, _ visit: ProcessWanted = ProcessWanted()) {
        Task { answered.add(await line.run(isLast: isLast, isWanted: { visit.isOn }) { hung.call(name) }) }
    }

    func testNoMoreThanTheBoundAreOutAndOneThatComesBackFreesItsPlace() async {
        let line = ProcessCallLine(most: 2, mostLast: 1), first = hung(), second = hung(), answered = Answered()
        ask(line, "a", first, answered)
        await eventually("a is out") { first.calls == ["a"] }
        ask(line, "b", second, answered)
        await eventually("b is out") { second.calls == ["b"] }
        ask(line, "c", second, answered)
        await eventually("c waits") { line.counts == (1, 2) }
        XCTAssertEqual(second.calls, ["b"], "it was not made")
        first.held = false
        await eventually("a came back late, and c has its place") { second.calls == ["b", "c"] && answered.all == ["a"] }
        XCTAssertTrue(line.counts == (0, 2))
        second.held = false
        await eventually("all came back") { line.counts == (0, 0) && answered.all.count == 3 }
    }

    func testWhoIsNotWantedLeavesTheLineAndIsNeverMade() async {
        let line = ProcessCallLine(most: 1, mostLast: 1), out = hung(), next = hung(), answered = Answered(), visit = ProcessWanted()
        ask(line, "out", out, answered)
        await eventually("one is out") { out.calls == ["out"] }
        ask(line, "closed", next, answered, visit)
        await eventually("one waits") { line.counts == (1, 1) }
        ask(line, "open", next, answered)
        await eventually("two wait") { line.counts == (2, 1) }
        visit.stop()
        line.sweep()
        await eventually("it gave up its place") { answered.all == [nil] && line.counts == (1, 1) }
        out.held = false
        await eventually("the next one's turn") { next.calls == ["open"] }
        next.held = false
        await eventually("all came back") { line.counts == (0, 0) }
        XCTAssertEqual(next.calls, ["open"])
    }

    func testStoppedWhileItIsOutItFreesItsPlaceWhenItComesBack() async {
        let line = ProcessCallLine(most: 1, mostLast: 1), out = hung(), answered = Answered(), visit = ProcessWanted()
        ask(line, "out", out, answered, visit)
        await eventually("it is out") { out.calls == ["out"] }
        visit.stop()
        line.sweep()
        XCTAssertTrue(line.counts == (0, 1), "a call that is out cannot be taken back")
        out.held = false
        await eventually("it came back") { answered.all == ["out"] && line.counts == (0, 0) }
    }

    func testSignaturesStandBehindAllOthersAndNeverHaveAllPlaces() async {
        let line = ProcessCallLine(most: 2, mostLast: 1), one = hung(), rest = hung(), answered = Answered()
        ask(line, "sign 1", one, answered, isLast: true)
        await eventually("one is out") { one.calls == ["sign 1"] }
        ask(line, "sign 2", rest, answered, isLast: true)
        await eventually("the second waits, though there is a place") { line.counts == (1, 1) }
        ask(line, "files", rest, answered)
        await eventually("another call goes first") { rest.calls == ["files"] }
        XCTAssertTrue(line.counts == (1, 2))
        one.held = false
        await eventually("then the signature") { rest.calls == ["files", "sign 2"] }
        rest.held = false
        await eventually("all came back") { line.counts == (0, 0) }
    }
}

/// #3160: the same in the windows. None is shown; no real process is read.
@MainActor
final class ProcessReaderFaultsTests: XCTestCase {
    private typealias Files = ProcessFilesPageTests
    private func rig(_ page: ProcessPage) -> Files.Rig {
        let r = Files.Rig()
        r.page = page
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func socket() -> ProcessOpenFile {
        var one = ProcessSocket(family: .ipv4, kind: .tcp, local: .init(host: "198.51.100.5", port: 52_114, isAny: false), remote: .init(host: "192.0.2.4", port: 443))
        one.tcp = .established
        return ProcessOpenFile(4, .socket, socket: one, canRead: true, canWrite: true, object: 4)
    }

    func testAWindowWhoseTurnHasNotComeSaysSoAndLeavesTheLineWhenClosed() async throws {
        let hung = Hung(), line = ProcessDetailWork.line
        addTeardownBlock { hung.held = false }
        await eventually("nothing of an earlier row is out") { line.counts == (0, 0) }
        for n in 0..<ProcessDetailWork.mostOut {
            let program = ProcessIdentity(pid: 900_000 + Int32(n), startSeconds: 1, startMicroseconds: 0)
            Task { _ = await ProcessDetailWork.openFiles(of: program, ProcessWanted()) { hung.call("\(n)") } }
        }
        await eventually("every place is taken") { hung.calls.count == ProcessDetailWork.mostOut }
        let r = rig(.files)
        XCTAssertTrue(r.windows.open(r.row) == nil)
        let model = try XCTUnwrap(r.windows.model(r.row.id)), window = try XCTUnwrap(r.windows.window(r.row.id))
        await eventually("it stands in the line") { line.counts == (1, ProcessDetailWork.mostOut) }
        XCTAssertEqual(r.files.reads, 0)
        XCTAssertTrue(model.isAskingFiles)
        XCTAssertEqual(model.live.files, .late, "still being read")
        window.close()
        await eventually("it gave up its place") { line.counts == (0, ProcessDetailWork.mostOut) }
        // Another window waits, and has its turn when a call comes back.
        let other = rig(.files)
        XCTAssertTrue(other.windows.open(other.row) == nil)
        await eventually("the other stands in the line") { line.counts.waiting == 1 }
        hung.held = false
        await eventually("its turn") { other.files.reads == 1 && line.counts == (0, 0) }
        XCTAssertEqual(r.files.reads, 0, "of the closed one nothing was ever asked")
    }

    func testARefusalFreesThePlace() async {
        let program = ProcessIdentity(pid: 910_000, startSeconds: 1, startMicroseconds: 0)
        for _ in 0..<3 {
            let answer = await ProcessDetailWork.openFiles(of: program, ProcessWanted()) { ProcessDetailAnswer<String>.not(.refused) }
            XCTAssertEqual(answer, .not(.refused))
        }
        await eventually("nothing is out") { ProcessDetailWork.line.counts == (0, 0) }
    }

    func testAfterAnActionTheMapStaysUntilItsOwnRefresh() async throws {
        let map = Files.Answers(MemoryMapReading([MemoryRegion(address: 0x1000, size: 0x4000, protection: 3, mostProtection: 7)])), r = rig(.memory)
        r.answers = { $0.memory = { _, _ in map.read() } }
        let (model, _) = try await Files.opened(r)
        await eventually("the map was read") { map.reads == 1 && model.memoryReader.isIdle }
        let looks = r.fake.count("look")
        let waited = try XCTUnwrap(model.actions.onWaited)
        waited()
        await eventually("the program is looked at") { r.fake.count("look") == looks + 1 }
        await Files.next(r, model, [], at: 2)
        XCTAssertEqual(map.reads, 1)
        model.refreshNow()
        await eventually("Command-R reads all") { map.reads == 2 }
    }

    func testNoPortIsNamedWhileNoColumnShowsIt() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0), r = rig(.connections), column = ProcessConnectionColumn.remoteService.rawValue
        r.services = ProcessServices {
            reads.withLock { $0 += 1 }
            return Data("https 443/tcp\n".utf8)
        }
        r.sockets.answer = .given(ProcessFileReading([socket()]))
        let (model, _) = try await Files.opened(r)
        await eventually("its rows") { model.connections.visible.count == 1 }
        func shown() -> String? { ProcessConnectionColumn.allCases.firstIndex(of: .remoteService).flatMap { model.connections.visible.first?.cell($0)?.text } }
        XCTAssertEqual(reads.withLock { $0 }, 0)
        XCTAssertNotEqual(shown(), "https")
        model.connections.toggle(column)
        await eventually("shown, it is named at once") { shown() == "https" }
        XCTAssertEqual(reads.withLock { $0 }, 1)
        model.connections.toggle(column)
        await Files.next(r, model, [], at: 2)
        await eventually("hidden again, it is not asked for") { !model.isAskingConnections && shown() != "https" }
        model.connections.toggle(column)
        await eventually("and shown again") { shown() == "https" }
        XCTAssertEqual(reads.withLock { $0 }, 1, "the file is read once")
    }

    func testTheListOfPortsIsDataAndBrokenLinesArePassedOver() {
        let long = String(repeating: "x", count: 65), text = """
        # a remark 1/tcp
        good\t 80/tcp  www # HTTP
        second 80/tcp
        good-udp 80/udp
        \(long) 81/tcp
        82/tcp
        nothing
        zero 0/tcp
        large 65536/tcp
        larger 99999999999999999999/tcp
        minus -5/tcp
        plus +83/tcp
        other 84/sctp
        noslash 85tcp
        cut 86/ # /tcp
        returned 87/tcp\r
        last 88/tcp
        """
        let services = ProcessServices { Data(text.utf8) + Data([0x0A, 0xFF, 0xFE, 0x20]) + Data("89/tcp".utf8) }
        XCTAssertEqual(services.name(80, isUDP: false), "good", "of two the first")
        XCTAssertEqual(services.name(80, isUDP: true), "good-udp")
        XCTAssertEqual([87, 88].map { services.name($0, isUDP: false) }, ["returned", "last"])
        XCTAssertEqual((81...86).map { services.name($0, isUDP: false) }, [nil, nil, nil, nil, nil, nil])
        XCTAssertEqual(services.name(89, isUDP: false)?.count, 2, "no text is not a crash")
        XCTAssertEqual(services.name(1, isUDP: false), nil)
        let none = ProcessServices { nil }
        XCTAssertEqual(none.name(80, isUDP: false), nil, "no file")
    }

    func testDataInAPersonsFolderIsNotLookedAtWhereItLies() {
        func library(_ path: String, _ object: UInt64, canRun: Bool) -> ProcessLibrary {
            ProcessLibrary(MemoryRegion.File(path: path, disk: 1, object: object, size: 4_096, modified: 1_700_000_000), base: object << 20, size: 16_384, isProgram: false, canRun: canRun)
        }
        let data = library("/Users/example/Notes/a.sqlite-shm", 5, canRun: false), code = library("/Users/example/bin/tool", 6, canRun: true), font = library("/opt/example/a.ttf", 7, canRun: false)
        var source = DetailFake().source
        let asked = Answered(), store = ProcessLibraryStore()
        source.libraryFiles.place = { file, _ in asked.add(file.path); return .there }
        source.libraryFiles.contents = { _ in ProcessLibraryContents() }
        store.look([data, code, font], source.libraryFiles) { true }
        XCTAssertEqual(asked.all, [code.file.path, font.file.path])
        XCTAssertEqual(store.facts(data).place, .personal)
        func texts(_ one: ProcessLibrary) -> [String] { [.modified, .fileSize].map { ProcessLibraryLine(library: one, facts: store.facts(one)).cell($0).text } }
        XCTAssertEqual(texts(data), ["", ""], "neither date nor size")
        XCTAssertFalse(texts(font).contains(""))
        XCTAssertEqual(ProcessLibraryLine(library: data, facts: store.facts(data)).kind, .mapped)
    }

    func testARowOfTheMapMakesItsCellsWhenTheyAreAskedFor() {
        let made = OSAllocatedUnfairLock(initialState: 0)
        func row(_ word: String) -> PlainListRow {
            PlainListRow(id: "1", count: 2, spoken: word, kind: nil) { place in
                made.withLock { $0 += 1 }
                return PlainListCell("\(word) \(place)")
            }
        }
        let one = row("a")
        XCTAssertEqual(made.withLock { $0 }, 2, "once for the filter")
        XCTAssertEqual(one.words, "a 0\na 1")
        XCTAssertEqual(one.cell(1)?.text, "a 1")
        XCTAssertEqual(made.withLock { $0 }, 3, "one cell, not the row")
        XCTAssertTrue(one.cell(2) == nil && one.cell(-1) == nil)
        XCTAssertEqual(one, PlainListRow(id: "1", cells: [PlainListCell("a 0"), PlainListCell("a 1")], spoken: "a"), "the same as one that keeps them")
        XCTAssertNotEqual(one.cells, row("b").cells)
        let region = MemoryRegion(address: 0x1000, size: 0x4000, protection: 3, mostProtection: 7)
        XCTAssertTrue(ProcessMemoryLine(region: region, page: 16_384).row([]).makesCells, "a map can have 50,000")
    }

    func testAppleKeepsRootlessForItsOwnSystem() {
        XCTAssertTrue(ProcessRightsWords.isOnlyForMacOS("com.apple.rootless.install"))
        XCTAssertFalse(ProcessRightsWords.isOnlyForMacOS("com.apple.rootlessly"))
        for key in ["com.apple.security.temporary-exception.shared-preference.read-only", "com.apple.security.temporary-exception.shared-preference.read-write",
                    "com.apple.security.temporary-exception.iokit-user-client-class", "com.apple.security.temporary-exception.sbpl", "com.apple.security.hardened-process",
                    "com.apple.security.hardened-process.checked-allocations", "com.apple.developer.icloud-container-environment", "com.apple.developer.homekit"] {
            XCTAssertNotEqual(ProcessRightsLine(ProcessEntitlement(key, .flag(true))).meaning, "", key)
        }
    }
}

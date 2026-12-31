import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private typealias Program = ProcessFileSearchSource.Program
private func program(_ pid: Int32, _ name: String = "Shop", isOwn: Bool = true) -> Program {
    Program(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), name: name, path: isOwn ? "/opt/\(name)" : nil, isOwn: isOwn)
}
private func open(_ path: String, _ number: Int32 = 3, _ kind: ProcessOpenFile.Kind = .file, read: Bool? = true, write: Bool? = false) -> ProcessOpenFile {
    ProcessOpenFile(number, kind, name: path, isPath: true, canRead: read, canWrite: write, object: UInt64(number))
}
private func mapped(_ path: String, _ object: UInt64 = 1, run: Bool = true) -> ProcessLibrary {
    ProcessLibrary(MemoryRegion.File(path: path, object: object), base: 0x1000 * object, size: 4_096, canRun: run)
}

/// Made-up programs; the calls about those in `held` do not come back until they are let go.
private final class Programs: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [Program]?, _files: [Int32: ProcessDetailAnswer<ProcessFileReading>] = [:], _libraries: [Int32: ProcessDetailAnswer<ProcessLibraryReading>] = [:]
    private var _held: Set<Int32> = [], _asked: [Int32] = [], _mapped: [Int32] = [], _onMain = 0
    init(_ all: [Program]?) { _all = all }
    var all: [Program]? { get { lock.withLock { _all } } set { lock.withLock { _all = newValue } } }
    var held: Set<Int32> { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    /// The programs whose files were asked for.
    var asked: [Int32] { lock.withLock { _asked } }
    /// Those whose libraries were asked for.
    var askedForLibraries: [Int32] { lock.withLock { _mapped } }
    var onMain: Int { lock.withLock { _onMain } }
    func files(_ pid: Int32, _ answer: ProcessDetailAnswer<ProcessFileReading>) { lock.withLock { _files[pid] = answer } }
    func files(_ pid: Int32, _ files: [ProcessOpenFile]) { self.files(pid, .given(ProcessFileReading(files))) }
    func libraries(_ pid: Int32, _ answer: ProcessDetailAnswer<ProcessLibraryReading>) { lock.withLock { _libraries[pid] = answer } }

    var source: ProcessFileSearchSource {
        ProcessFileSearchSource(programs: { [self] in lock.withLock { _onMain += Thread.isMainThread ? 1 : 0; return _all } }, files: { [self] id in
            lock.withLock { _asked.append(id.pid); _onMain += Thread.isMainThread ? 1 : 0 }
            while held.contains(id.pid) { usleep(1_000) }
            return lock.withLock { _files[id.pid] ?? .given(ProcessFileReading()) }
        }, libraries: { [self] id, _ in lock.withLock { _mapped.append(id.pid); return _libraries[id.pid] ?? .given(ProcessLibraryReading()) } })
    }
}

/// A made-up clock: `isOver` is when those that were asked have taken too long.
private final class Patience: @unchecked Sendable {
    private let lock = NSLock()
    private var _isOver = false
    var isOver: Bool { get { lock.withLock { _isOver } } set { lock.withLock { _isOver = newValue } } }
    func wait() async throws { while !isOver { try await Task.sleep(for: .milliseconds(2)) } }
}
/// #3489: a made-up reader of links on a disk that does not answer while it is held.
private final class Links: @unchecked Sendable {
    private let lock = NSLock()
    private var _held = true, _asked = 0
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var asked: Int { lock.withLock { _asked } }
    func real(_ path: String) -> String? {
        lock.withLock { _asked += 1 }
        while held { usleep(1_000) }
        return "/elsewhere" + path
    }
}
/// A made-up clock whose time is over for those that wait at `pass`, not for later ones.
private final class Rounds: @unchecked Sendable {
    private let lock = NSLock()
    private var _round = 0, _waits = 0
    var waits: Int { lock.withLock { _waits } }
    func pass() { lock.withLock { _round += 1 } }
    func wait() async throws {
        let mine = lock.withLock { _waits += 1; return _round }
        while lock.withLock({ _round }) == mine { try await Task.sleep(for: .milliseconds(2)) }
    }
}
/// Goes on by `step` at each look.
private final class Steps {
    private var now: UInt64 = 0
    let step: UInt64
    init(_ step: UInt64) { self.step = step }
    func look() -> UInt64 { now += step; return now }
}

/// #3375: the search, without the window. Only one row reads a real program: this one, with a file it made.
@MainActor
final class ProcessFileFinderTests: XCTestCase {
    private func finder(_ programs: Programs) -> ProcessFileFinder {
        let model = ProcessFileFinder(source: programs.source)
        model.patience = { try await Task.sleep(for: .seconds(600)) }
        model.gap = {}
        addTeardownBlock { @MainActor in
            programs.held = []
            model.stop()
        }
        return model
    }
    private func find(_ model: ProcessFileFinder, _ words: String, count: Int? = nil) async {
        model.type(words)
        model.start()
        await done(model, count)
    }
    private func done(_ model: ProcessFileFinder, _ count: Int? = nil) async {
        await eventually("the end") { !model.isRunning }
        if let count { await eventually("\(count) rows, not \(model.list.visible.count)") { model.list.visible.count == count } }
    }
    private func texts(_ model: ProcessFileFinder, _ column: Int) -> [String] { model.list.visible.compactMap { $0.cell(column)?.text } }

    // MARK: what is found

    func testFilesFoldersSocketsPipesAndLibraries() async {
        let programs = Programs([program(7), program(9, "Writer"), program(1, "launchd", isOwn: false)])
        var socket = ProcessSocket(family: .local, state: .connected)
        socket.path = "/tmp/note.sock"
        programs.files(7, [open("/Users/example/note.txt", write: true), open("/Users/example/notes", 4, .folder), open("/tmp/note.pipe", 5, .pipe, read: false, write: true),
                           ProcessOpenFile(6, .socket, socket: socket, canRead: nil, canWrite: nil), ProcessOpenFile(8, .pipe), open("/etc/hosts", 9)])
        programs.libraries(9, .given(ProcessLibraryReading([mapped("/usr/lib/libnote.dylib"), mapped("/Users/example/note.db", 2, run: false), mapped("/usr/lib/other.dylib", 3)])))
        let model = finder(programs)
        XCTAssertEqual(model.instead, ProcessFileFinder.idle)
        await find(model, "NOTE", count: 6)
        XCTAssertEqual(texts(model, 0), ["Shop", "Shop", "Shop", "Shop", "Writer", "Writer"])
        XCTAssertEqual(Set(texts(model, 2)), ["File", "Folder", "Pipe", "Socket", "Library", "Mapped file"])
        XCTAssertEqual(model.list.visible.first { $0.cell(2)?.text == "File" }?.cells.map(\.text), ["Shop", "7", "File", "/Users/example/note.txt", "Read, write"])
        XCTAssertEqual(model.list.visible.first { $0.cell(2)?.text == "File" }?.spoken, "Shop, process 7, File, /Users/example/note.txt, Read, write")
        XCTAssertEqual(model.status, "6 found. 2 programs searched, 1 not: 1 belongs to another user")
        XCTAssertEqual(programs.onMain, 0, "nothing is asked on the main thread")
        XCTAssertFalse(programs.asked.contains(1), "nor is another user's program asked")
    }

    func testCaseRegexAndAPatternThatIsNotOne() async {
        let programs = Programs([program(7)])
        programs.files(7, [open("/a/Note.txt"), open("/a/note.txt", 4), open("/a/8080", 5)])
        let model = finder(programs)
        await find(model, "note", count: 2)
        model.toggle(.matchCase)
        await find(model, "note", count: 1)
        model.toggle(.matchCase)
        model.toggle(.regex)
        await find(model, "/n.t[e]\\.txt$", count: 2)
        await find(model, "\\d+$", count: 1)
        model.type("(")
        XCTAssertEqual(model.problem, .broken, "told while typing")
        XCTAssertFalse(model.canStart)
        let asked = programs.asked.count
        model.start()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(programs.asked.count, asked)
        model.toggle(.regex)
        XCTAssertTrue(model.problem == nil, "as words it is one")
        await find(model, "7", count: 0)
        XCTAssertEqual(model.instead, ProcessFileFinder.nothing, "a number is no process here")
        model.type("  ")
        XCTAssertFalse(model.canStart)
    }

    func testAPatternThatTakesTooLongEndsTheSearch() async {
        let query = ProcessFileQuery({ var search = RowSearch(); search.toggle(.regex); search.text = "(a+)+$"; return search }()), programs = Programs([program(7)])
        programs.files(7, [open(String(repeating: "a", count: 60) + "!")])
        XCTAssertEqual(ProcessFileSearch.look(program(7), query, programs.source, limit: 2_000_000, isWanted: { true }).end, .tooSlow)
        programs.all = (7..<20).map { program($0) }
        let model = finder(programs)
        model.toggle(.regex)
        await find(model, "(a+)+$", count: 0)
        XCTAssertEqual(model.problem, .slow)
        XCTAssertTrue(model.status.hasPrefix("Stopped. 0 found. "), model.status)
        XCTAssertFalse(model.canStart)
    }

    private func pattern(_ text: String) -> ProcessFileQuery {
        var search = RowSearch()
        search.toggle(.regex)
        search.text = text
        return ProcessFileQuery(search)
    }

    /// #3386: no name takes long, all of them together do; also where every name fits.
    func testManyNamesThatEachTakeALittleEndTheProgram() {
        let programs = Programs([program(7)]), many: [ProcessOpenFile] = (0..<2_000).map { open("/a/note\($0)", Int32($0)) }
        programs.files(7, many)
        func look(_ query: ProcessFileQuery, step: UInt64) -> ProcessFileFound {
            let clock = Steps(step)
            return ProcessFileSearch.look(program(7), query, programs.source, clock: { clock.look() }, isWanted: { true })
        }
        let none = look(pattern("zzz$"), step: 5_000_000)
        XCTAssertEqual(none.end, .tooSlow)
        let all = look(pattern("note"), step: 5_000_000)
        XCTAssertEqual(all.end, .tooSlow)
        XCTAssertTrue(all.rows.count > 10 && all.rows.count < many.count, "\(all.rows.count): what was found before stays")
        XCTAssertTrue(programs.askedForLibraries.isEmpty, "nothing of this read goes on")
        XCTAssertEqual(look(pattern("note"), step: 1_000).rows.count, many.count, "a quick one goes to the end")
        var words = RowSearch()
        words.text = "note"
        let plain = look(ProcessFileQuery(words), step: 5_000_000)
        XCTAssertEqual(plain.end, .searched, "words are no pattern")
        XCTAssertEqual(plain.rows.count, many.count)
        XCTAssertLessThan(ProcessFileSearch.mostTime, 10_000_000_000, "its own word comes before the patience is over")
    }

    /// The main list finds a program by its number and by pid:; the name of a file has neither.
    func testAPidRuleIsAText() async {
        let programs = Programs([program(7)]), model = finder(programs)
        programs.files(7, [open("/a/pid:7.txt"), open("/a/other", 4)])
        await find(model, "pid:7", count: 1)
        XCTAssertEqual(texts(model, 3), ["/a/pid:7.txt"])
    }

    // MARK: how many were not searched

    func testItSaysWhoWasNotSearched() async {
        let programs = Programs([program(2), program(3), program(4), program(5), program(6)] + (100..<103).map { program($0, isOwn: false) })
        programs.files(3, .not(.refused))
        programs.libraries(3, .not(.refused))
        programs.files(4, .not(.ended))
        programs.libraries(4, .not(.ended))
        programs.files(5, [open("/a", 3), ProcessOpenFile(4, .file)])
        programs.libraries(6, .not(.refused))
        let model = finder(programs)
        await find(model, "zzz", count: 0)
        XCTAssertEqual(model.count, ProcessFileSearchCount(searched: 3, partly: 2, others: 3, refused: 1, ended: 1))
        XCTAssertEqual(model.status, "0 found. 3 programs searched (2 only in part), 5 not: 3 belong to other users, 1 is not shown by macOS, 1 ended meanwhile")
        programs.all = nil
        model.start()
        await done(model)
        XCTAssertEqual(model.status, ProcessFileFinder.noList)
        programs.all = []
        model.start()
        await done(model)
        XCTAssertEqual(model.status, "0 found. 0 programs searched, 0 not")
    }

    /// Its disk does not answer: the others are searched all the same, and the next search makes no second call beside the first.
    func testAProgramThatDoesNotAnswer() async {
        let programs = Programs([program(31), program(32)]), model = finder(programs), patience = Patience()
        programs.files(32, [open("/a/note")])
        programs.held = [31]
        model.patience = { try await patience.wait() }
        for _ in 0..<2 {
            patience.isOver = false
            model.type("note")
            model.start()
            await eventually("the other was searched") { model.count.searched == 1 }
            XCTAssertTrue(model.isRunning)
            patience.isOver = true
            await done(model, 1)
            XCTAssertEqual(model.status, "1 found. 1 program searched, 1 not: 1 did not answer")
        }
        XCTAssertEqual(programs.asked.filter { $0 == 31 }.count, 1)
    }

    /// #3386: a read that took too long ends when its call is back, though the search goes on.
    func testAReadThatTookTooLongAsksNothingMore() async {
        let programs = Programs([program(33), program(34)]), model = finder(programs), patience = Patience()
        programs.held = [33, 34]
        model.patience = { try await patience.wait() }
        model.type("note")
        model.start()
        await eventually("both are out") { programs.asked.count == 2 }
        patience.isOver = true
        await done(model)
        programs.held = []
        await eventually("both are back") { ProcessFileSearch.line.counts == (0, 0) }
        XCTAssertTrue(programs.askedForLibraries.isEmpty)
        XCTAssertEqual(model.count.silent, 2)
    }

    /// #3386: the first search still has calls out: those programs wait for them and are then searched for the new words.
    func testASecondSearchFindsTheFilesOfProgramsThatAreStillOut() async {
        let programs = Programs([program(35), program(36)]), model = finder(programs)
        programs.files(35, [open("/a/first"), open("/a/second", 4)])
        programs.files(36, [open("/a/first"), open("/a/second", 4)])
        programs.held = [35, 36]
        model.type("first")
        model.start()
        await eventually("both are out") { programs.asked.count == 2 }
        model.type("second")
        model.start()
        await eventually("the second waits for them") { model.status.contains("of 2 programs") }
        // It is stopped while it waits, and one more begins.
        model.start()
        await eventually("so does the third") { model.status.contains("of 2 programs") }
        XCTAssertEqual(programs.asked.count, 2, "no second call beside the first")
        programs.held = []
        await done(model, 2)
        XCTAssertEqual(texts(model, 3), ["/a/second", "/a/second"])
        XCTAssertEqual(model.status, "2 found. 2 programs searched, 0 not")
        XCTAssertEqual(programs.asked.count, 4, "the one that was stopped never asked")
        await eventually("nothing is left") { ProcessFileSearch.line.counts == (0, 0) }
    }

    /// #3386: calls that a disk keeps take no place of the pages of a program's window, and never more than this line has.
    func testTheSearchHasALineOfItsOwn() async {
        let programs = Programs((100..<130).map { program($0) }), query = pattern("note"), visit = ProcessWanted()
        programs.held = Set(100..<130)
        await eventually("nothing of an earlier row is out") { ProcessFileSearch.line.counts == (0, 0) && ProcessDetailWork.line.counts == (0, 0) }
        for one in programs.all ?? [] { Task { _ = await ProcessFileSearch.look(one, query, programs.source, visit) } }
        await eventually("every place is taken, the rest waits") { programs.asked.count == ProcessFileSearch.mostOut && ProcessFileSearch.line.counts == (18, 12) }
        XCTAssertTrue(ProcessDetailWork.line.counts == (0, 0))
        let page = await ProcessDetailWork.openFiles(of: program(100).id, ProcessWanted()) { 1 }
        XCTAssertEqual(page, 1, "a page has its turn")
        visit.stop()
        ProcessFileSearch.sweep()
        XCTAssertTrue(ProcessFileSearch.line.counts == (0, 12), "who waits gives up the place at once")
        // Likewise who waits for an earlier call of the same program.
        let later = ProcessWanted(), out = programs.asked.first ?? 0
        var isLeft = false
        Task { isLeft = await ProcessFileSearch.look(program(out), query, programs.source, later) == nil }
        for _ in 0..<20 { await Task.yield() }
        later.stop()
        ProcessFileSearch.sweep()
        await eventually("it is told so while the call is out") { isLeft }
        XCTAssertTrue(ProcessFileSearch.line.counts == (0, 12))
        programs.held = []
        await eventually("all came back") { ProcessFileSearch.line.counts == (0, 0) }
        XCTAssertEqual(programs.asked.count, 12)
    }

    // MARK: Stop

    /// #3386
    func testStopBeforeTheListOfTheProgramsIsThere() async {
        let programs = Programs([program(7)]), model = finder(programs)
        var spoken: [String] = []
        model.announce = { spoken.append($0) }
        model.type("note")
        model.start()           // the list is asked for beside the main thread, and its answer comes back to this one
        model.halt()
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.status, "Stopped. Nothing was searched yet.")
        XCTAssertEqual(model.instead, "Nothing was searched yet.")
        XCTAssertEqual(spoken, ["Stopped. Nothing was searched yet."])
        await find(model, "note", count: 0)
        XCTAssertEqual(model.status, "0 found. 1 program searched, 0 not")
    }

    func testResultsComeInAndStopEndsItAtOnce() async {
        let programs = Programs((41..<61).map { program($0) }), model = finder(programs)
        programs.files(60, [open("/a/note")])
        for pid in Int32(41)..<60 { programs.files(pid, [open("/a/note\(pid)")]) }
        programs.held = Set(43..<61)
        model.type("note")
        model.start()
        await eventually("two are there while it runs") { model.list.visible.count == 2 && model.isRunning }
        await eventually("the next ones are out") { programs.asked.count == 6 }
        XCTAssertTrue(model.escape())
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.status, "Stopped. 2 found. 2 programs searched, 18 not: 18 were not reached")
        programs.held = []
        await eventually("the four are back") { ProcessFileSearch.line.counts == (0, 0) }
        XCTAssertEqual(programs.asked.count, 6, "no other program is asked")
        XCTAssertEqual(programs.askedForLibraries.count, 2, "nor is one that was asked asked for more")
        XCTAssertEqual(model.list.visible.count, 2, "what comes late is not shown, what was found stays")
        await find(model, "note", count: 20)
    }

    func testACoveredWindowAsksNoFurtherProgram() async {
        let programs = Programs((71..<81).map { program($0) }), model = finder(programs)
        programs.held = Set(71..<81)
        model.type("note")
        model.start()
        await eventually("four at a time") { programs.asked.count == 4 }
        model.isSeen = false
        programs.held = []
        await eventually("those are done") { model.count.searched == 4 }
        XCTAssertEqual(programs.asked.count, 4)
        XCTAssertTrue(model.isRunning)
        model.isSeen = true
        await done(model)
        XCTAssertEqual(model.count.searched, 10)
    }

    func testAClosedWindowKeepsNothing() async {
        let programs = Programs([program(7)]), model = finder(programs)
        programs.files(7, [open("/a/note")])
        await find(model, "note", count: 1)
        model.stop()
        XCTAssertTrue(model.search.text.isEmpty && model.list.rows.isEmpty && model.status.isEmpty)
        model.type("note")
        model.start()
        XCTAssertFalse(model.isRunning)
    }

    func testTenThousandFiles() async {
        let programs = Programs([program(7), program(8)]), model = finder(programs)
        programs.files(7, (0..<10_000).map { open("/a/note\($0)", Int32($0)) })
        await find(model, "note", count: 10_000)
        XCTAssertEqual(model.count, ProcessFileSearchCount(searched: 2))
        for pid in [Int32(7), 8] { programs.files(pid, (0..<15_000).map { open("/a/note\($0)", Int32($0)) }) }
        await find(model, "note", count: ProcessFileFinder.mostRows)
        XCTAssertTrue(model.status.hasPrefix("Showing \(20_000.formatted()) of \(30_000.formatted()) found. "), model.status)
    }

    // MARK: a file that is dropped

    func testADroppedFolderFindsWhatIsBelowItAndNothingBesideIt() async throws {
        let folder = tempDir("3375"), real = try XCTUnwrap(CleanupFinder.realPath(folder.path))
        let programs = Programs([program(7)]), model = finder(programs)
        programs.files(7, [open(real, 3, .folder), open(real + "/deep/a.txt", 4), open(real + "-other/a.txt", 5), open("/etc/hosts", 6)])
        XCTAssertFalse(model.drop([try XCTUnwrap(URL(string: "https://example.com/a"))]))
        model.toggle(.regex)
        XCTAssertTrue(model.drop([URL(fileURLWithPath: folder.path, isDirectory: true)]), "a path is no pattern")
        XCTAssertEqual(model.search.text, folder.standardizedFileURL.path)
        await done(model, 2)
        XCTAssertEqual(texts(model, 3), [real, real + "/deep/a.txt"])
        model.toggle(.regex)
        XCTAssertEqual(model.places.count, 1, "nor does a mode change it")
        await find(model, real, count: 3)
        XCTAssertTrue(model.places.isEmpty)
    }

    /// #3489: after a drop the field holds words nobody typed: a mode never searches for them.
    func testAModeKeepsTheDroppedFiles() async {
        let programs = Programs([program(7)]), model = finder(programs)
        model.real = { $0 }
        programs.files(7, [open("/made/up/One.txt"), open("/made/up/two.txt", 4), open("/made/up/three.txt", 5)])
        XCTAssertTrue(model.drop(["/made/up/One.txt", "/made/up/two.txt"].map { URL(fileURLWithPath: $0) }))
        await done(model, 2)
        for mode in [RowSearch.Mode.regex, .matchCase] {
            model.toggle(mode)
            XCTAssertEqual(model.places.count, 2)
            XCTAssertTrue(model.canStart && model.problem == nil)
            model.start()
            await done(model, 2)
            XCTAssertEqual(texts(model, 3), ["/made/up/One.txt", "/made/up/two.txt"])
        }
        model.toggle(.regex)
        model.type("one")
        XCTAssertTrue(model.places.isEmpty)
        XCTAssertEqual(model.search.modes, [.matchCase], "it stays for what is typed next")
        await find(model, "one.txt", count: 0)
        await find(model, "One.txt", count: 1)
    }

    // MARK: a drop from a disk that does not answer (#3489)

    private func dead(_ programs: Programs) -> (model: ProcessFileFinder, links: Links, clock: Rounds) {
        let model = finder(programs), links = Links(), clock = Rounds()
        (model.real, model.patience) = ({ links.real($0) }, { try await clock.wait() })
        addTeardownBlock { @MainActor in
            links.held = false
            await eventually("its call is back") { ProcessFileSearch.links.counts == (0, 0) }
        }
        return (model, links, clock)
    }

    func testDropsOnADeadDiskHoldUpNoSearch() async {
        let programs = Programs([program(7)]), (model, links, clock) = dead(programs), path = "/dead/a.txt"
        programs.files(7, [open(path), open("/a/note", 4)])
        await eventually("nothing of an earlier row is out") { ProcessFileSearch.links.counts == (0, 0) && ProcessFileSearch.line.counts == (0, 0) }
        for _ in 0..<ProcessFileSearch.mostOut {
            let before = links.asked
            XCTAssertTrue(model.drop([URL(fileURLWithPath: path)]))
            await eventually("it is out or waits") { links.asked > before || ProcessFileSearch.links.counts.waiting == 1 }
        }
        XCTAssertEqual(links.asked, 1, "one at a time")
        XCTAssertTrue(ProcessFileSearch.links.counts == (1, 1), "the newest took the place of the others")
        XCTAssertTrue(ProcessFileSearch.line.counts == (0, 0), "the places of the search are free")
        await find(model, "note", count: 1)
        XCTAssertEqual(texts(model, 3), ["/a/note"])
        XCTAssertTrue(ProcessFileSearch.links.counts == (0, 1), "who waited has left")

        // One that waits for its turn is not kept longer than one that is out.
        let waits = clock.waits
        XCTAssertTrue(model.drop([URL(fileURLWithPath: path)]))
        await eventually("its time runs") { clock.waits == waits + 1 }
        XCTAssertTrue(model.isRunning)
        clock.pass()
        await done(model, 1)
        XCTAssertEqual(texts(model, 3), [path], "as it was dropped")
        XCTAssertEqual(links.asked, 1)
    }

    func testALateAnswerOfTheLinksCountsForNothing() async {
        let programs = Programs([program(7)]), (model, links, clock) = dead(programs), path = "/dead/a.txt"
        programs.files(7, [open(path), open("/elsewhere" + path, 4)])
        programs.held = [7]
        XCTAssertTrue(model.drop([URL(fileURLWithPath: path)]))
        await eventually("out, and its time runs") { links.asked == 1 && clock.waits == 1 }
        XCTAssertTrue(programs.asked.isEmpty)
        clock.pass()
        await eventually("the search goes on") { programs.asked == [7] }
        links.held = false
        await eventually("the late answer") { ProcessFileSearch.links.counts == (0, 0) }
        for _ in 0..<50 { await Task.yield() }
        programs.held = []
        await done(model, 1)
        XCTAssertEqual(texts(model, 3), [path])
        XCTAssertEqual(programs.asked, [7], "nothing begins once more")
        XCTAssertEqual(model.count, ProcessFileSearchCount(searched: 1))

        // In time it counts, and the clock no more.
        XCTAssertTrue(model.drop([URL(fileURLWithPath: path)]))
        await done(model, 1)
        XCTAssertEqual(texts(model, 3), ["/elsewhere" + path])
    }

    /// #3386: all of them are searched for; what is no file is left out.
    func testSeveralDroppedFilesAreAllSearchedFor() async throws {
        let folder = tempDir("3386"), real = try XCTUnwrap(CleanupFinder.realPath(folder.path)), web = try XCTUnwrap(URL(string: "https://example.com/a"))
        let programs = Programs([program(7)]), model = finder(programs)
        programs.files(7, [open(real + "/a.txt"), open(real + "/b/c.txt", 4), open(real + "/d.txt", 5), open("/etc/hosts", 6)])
        let a = folder.appendingPathComponent("a.txt"), b = folder.appendingPathComponent("b", isDirectory: true)
        try Data().write(to: a)          // the links of a path are followed only where there is a file
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
        XCTAssertTrue(model.drop([web, a, b]))
        XCTAssertEqual(model.places.count, 2)
        XCTAssertEqual(model.search.text, model.places.joined(separator: ", "), "the field says what is searched for")
        await done(model, 2)
        XCTAssertEqual(texts(model, 3), [real + "/a.txt", real + "/b/c.txt"])
        model.start()
        await done(model, 2)
        XCTAssertEqual(texts(model, 3), [real + "/a.txt", real + "/b/c.txt"], "Return searches for the same again")
    }

    // MARK: rows

    func testAProgramThatHasEndedSaysSo() async throws {
        let programs = Programs([program(7), program(9, "Writer")]), model = finder(programs)
        programs.files(7, [open("/a/note")])
        programs.files(9, [open("/a/note")])
        programs.libraries(9, .not(.ended))
        var went: [Int32] = [], opened: [Int32] = []
        model.goToProcess = { pid, _ in went.append(pid); return nil }
        model.openProperties = { opened.append($0.id.pid); return nil }
        await find(model, "note", count: 2)
        XCTAssertEqual(texts(model, 0), ["Shop", "Writer (ended)"], "it ended in the middle")
        XCTAssertEqual(model.list.visible.last?.kind, .ended)
        let row = try XCTUnwrap(model.list.visible.first)
        model.go(row)
        await eventually("gone to") { went == [7] }
        model.properties(row)
        await eventually("opened") { opened == [7] }
        // The number is another program's now.
        programs.all = [Program(id: ProcessIdentity(pid: 7, startSeconds: 99, startMicroseconds: 0), name: "Other")]
        model.go(row)
        await eventually("said") { model.said == "Shop has ended" }
        XCTAssertEqual(went, [7])
        await eventually("marked") { self.texts(model, 0) == ["Shop (ended)", "Writer (ended)"] }
    }

    func testShowInFinder() async throws {
        let folder = tempDir("3375-reveal"), file = folder.appendingPathComponent("note.txt")
        try Data().write(to: file)
        let programs = Programs([program(7)]), model = finder(programs)
        programs.files(7, [open(file.path), open(folder.path + "/note-gone", 4)])
        var shown: [String] = []
        model.reveal = { shown.append($0.path) }
        await find(model, "note", count: 2)
        for row in model.list.visible.reversed() {
            model.showInFinder(row)
            await eventually("done") { row.path == file.path ? shown == [file.path] : model.said == "Show in Finder: it is no longer there" }
        }
        XCTAssertEqual(shown, [file.path])
    }

    // MARK: this Mac

    func testThisProgramIsFoundByAFileItHasOpen() async throws {
        let file = tempDir("3375-own").appendingPathComponent("own-\(getpid()).txt")
        try Data("a".utf8).write(to: file)
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let live = ProcessFileSearchSource.live, all = try XCTUnwrap(live.programs()), own = try XCTUnwrap(all.first { $0.id.pid == getpid() })
        XCTAssertTrue(own.isOwn)
        XCTAssertTrue(all.contains { !$0.isOwn }, "others are listed, to be counted")
        let model = ProcessFileFinder(source: ProcessFileSearchSource(programs: { [own] }, folder: live.folder, files: live.files, libraries: live.libraries))
        addTeardownBlock { @MainActor in model.stop() }
        XCTAssertTrue(model.drop([file]))
        await done(model, 1)
        XCTAssertEqual(model.list.visible.first?.cell(4)?.text, "Read, write")
        XCTAssertEqual(model.count.searched, 1)
        await find(model, try XCTUnwrap(Bundle(for: Self.self).executablePath.map { ($0 as NSString).lastPathComponent }))
        await eventually("its own code") { model.list.visible.contains { $0.cell(2)?.text == "Library" } }
    }

    func testTheListOfThePrograms() {
        func record(_ pid: Int32, _ user: UInt32, _ state: ProcessState = .running) -> ProcessRecord {
            ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: 1, startMicroseconds: 0), parentPID: 1, userID: user, state: state, nice: 0, shortName: "a")
        }
        let all = ProcessFileSearchSource.programs([record(0, 0), record(1, 0), record(7, 501), record(8, 501, .zombie)], user: 501) { "/opt/\($0)" }
        XCTAssertEqual(all.map(\.id.pid), [1, 7])
        XCTAssertEqual(all.map(\.isOwn), [false, true])
        XCTAssertEqual(all.map(\.path), [nil, "/opt/7"])
    }
}

/// #3375: the window itself, built and never shown.
@MainActor
final class ProcessFileFinderWindowTests: XCTestCase {
    @MainActor private final class Rig {
        let main = ProcessInspectorWindow(), feed = ProcessFeed([fakeProcess(7)]), programs: Programs
        var presented = 0, isCovered = false
        var finder: ProcessFileFinderWindow { main.fileFinder }
        init(_ programs: Programs) {
            self.programs = programs
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            main.makeModel = { [unowned self] in feed.model() }
            finder.present = { [unowned self] _ in presented += 1 }
            finder.rememberFrame = { _ in }
            finder.isOnTop = { false }
            finder.isCovered = { [unowned self] _ in isCovered }
            finder.makeModel = { [unowned self] in ProcessFileFinder(source: self.programs.source) }
            main.extLive = true
        }
    }
    private func rig() -> Rig {
        let programs = Programs([program(7), program(1, "launchd", isOwn: false)])
        programs.files(7, [open("/Users/example/Documents/Projects/A folder with a long name/note of this week.txt", write: true), open("/tmp/note", 4, .folder)])
        let r = Rig(programs)
        addTeardownBlock { @MainActor in
            r.programs.held = []
            r.main.extLive = false
        }
        return r
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func settle(_ window: NSWindow?) async {
        for _ in 0..<6 { window?.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func key(_ text: String, _ code: UInt16, _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private func opened(_ r: Rig) async throws -> (ProcessFileFinder, ProcessDetailNSWindow, PlainListTable, NSTextField) {
        XCTAssertTrue(r.finder.open())
        let window = try XCTUnwrap(r.finder.window), model = try XCTUnwrap(r.finder.model)
        await settle(window)
        return (model, window, try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first), try XCTUnwrap(views(NSTextField.self, in: window.contentView).first { $0.isEditable }))
    }

    func testItOpensFromTheMenuAndTheKeyAndGoesWithTheExtension() async throws {
        let r = rig()
        XCTAssertTrue(r.main.show())
        let main = try XCTUnwrap(r.main.window), model = try XCTUnwrap(r.main.model)
        ProcessCommand.findFiles.run(in: model)
        let window = try XCTUnwrap(r.finder.window)
        XCTAssertEqual(window.title, "Find Open Files")
        XCTAssertTrue(r.programs.asked.isEmpty, "nothing is searched before somebody asks")
        XCTAssertTrue(main.performKeyEquivalent(with: try key("F", 3, [.command, .shift])))
        XCTAssertTrue(r.finder.window === window)
        XCTAssertEqual(r.presented, 2)
        XCTAssertEqual(ProcessMenu.menu([.command(.findFiles)], in: model).items.first?.keyEquivalent, "F")
        XCTAssertFalse(ProcessToolList.usual.contains(ProcessTool.findFiles.rawValue), "its button is there to be chosen")
        main.close()
        XCTAssertTrue(r.finder.window === window)
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 780, height: 450))
        r.main.extLive = false
        XCTAssertTrue(r.finder.window == nil && r.finder.model == nil)
        XCTAssertFalse(r.finder.open())
        XCTAssertFalse(window.isVisible)
    }

    /// The two ways out of a row lead into the main window's own, by the identity of the process and not by its number alone.
    func testGoAndPropertiesReachTheMainWindow() async throws {
        let r = rig()
        XCTAssertTrue(r.main.show())
        // The list of this rig asks no real process, so for it none is there.
        XCTAssertEqual(r.finder.goToProcess(7, { _ in })?.hasPrefix("its program is not in the list of Processes"), true)
        var asked: [ProcessIdentity] = []
        r.main.look = { asked.append($0); return .ended }
        XCTAssertTrue(r.finder.openProperties(program(7)) == nil)
        XCTAssertEqual(r.main.ended.model(program(7).id)?.name, "Shop", "it has ended: what is known of it (#3430)")
        XCTAssertEqual(asked, [program(7).id])
    }

    func testTheFieldIsReadyAndLeavesADroppedFileToTheWindow() async throws {
        let r = rig(), (model, window, _, field) = try await opened(r)
        await eventually("the field has the keys") { field.currentEditor() != nil }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(editor.registeredDraggedTypes.isEmpty && field.registeredDraggedTypes.isEmpty, "neither takes the file's name as text")
        window.makeFirstResponder(nil)
        XCTAssertTrue(r.finder.open())
        XCTAssertTrue(field.currentEditor() != nil, "again when it is asked for again")
        editor.insertText("note", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(model.search.text, "note")
        editor.insertNewline(nil)
        await eventually("Return searches") { model.list.visible.count == 2 }
        window.sendEvent(try key("\u{1B}", 53))
        XCTAssertTrue(model.search.text.isEmpty && r.finder.window != nil)
        window.sendEvent(try key("\u{1B}", 53))
        XCTAssertTrue(r.finder.window == nil)
    }

    func testClosingAndCoveringReachTheSearch() async throws {
        let r = rig(), (model, window, _, _) = try await opened(r)
        r.isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(model.isSeen)
        r.isCovered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(model.isSeen)
        r.programs.held = [7]
        model.type("note")
        model.start()
        await eventually("out") { r.programs.asked == [7] }
        window.close()
        XCTAssertTrue(!model.isRunning && model.search.text.isEmpty)
        r.programs.held = []
    }

    func testTheMenuOfARowAndCopy() async throws {
        defer { Pasteboard.general.clearContents() }
        let r = rig(), (model, _, table, _) = try await opened(r), controller = try XCTUnwrap(table.delegate as? PlainListController)
        model.type("/tmp/note")
        model.start()
        await eventually("found") { table.numberOfRows == 1 }
        let menu = controller.menu(row: 0, column: 3)
        XCTAssertEqual(menu.items.map(\.title), ["Go to Process", "Copy Path", "Properties", "Show in Finder", "", "Copy", "Copy \"Name\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
        XCTAssertTrue(menu.items.prefix(4).allSatisfy(\.isEnabled))
        table.onCopy?()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "Shop\t7\tFolder\t/tmp/note\tRead")
    }

    /// At the usual size every column is there, with permanent bars too; the kinds fit.
    func testTheColumnsFit() async throws {
        _ = ThemeStore.shared
        let (_, _, table, _) = try await opened(rig())
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        XCTAssertLessThanOrEqual(ProcessFileSearchColumn.allCases.reduce(0) { $0 + sz($1.column.width) } + bar, sz(860))
        for column in table.tableColumns { XCTAssertLessThanOrEqual(column.headerCell.cellSize.width.rounded(.up) + 1, column.width, column.title) }
        let font = PlainListLook(generation: 0, isMain: true).digits
        for (word, id) in [("9999999", "pid"), ("Working folder", "kind"), ("Shared memory", "kind"), ("Read, write", "access")] {
            let width = (word as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1 + 2 * sz(6)
            XCTAssertLessThanOrEqual(width, try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == id }).width, word)
        }
    }

    /// At the smallest width the field keeps room beside a problem and both modes.
    func testTheFieldHasRoomAtTheSmallestWidth() async throws {
        _ = ThemeStore.shared
        let r = rig(), (model, window, _, field) = try await opened(r)
        window.setContentSize(ProcessFileFinderWindow.contentMinSize(scale: ThemeRuntime.scale))
        for mode in ProcessFileFinder.modes { model.toggle(mode) }
        model.type("(")
        await settle(window)
        XCTAssertGreaterThanOrEqual(field.frame.width, sz(120))
        XCTAssertLessThanOrEqual(try XCTUnwrap(window.contentView).fittingSize.width, sz(520))
    }

    /// For the eye.
    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        for (name, isSmall, words) in [("usual", false, "note"), ("small", true, "note"), ("idle", true, "")] {
            let r = rig(), (model, window, _, _) = try await opened(r)
            if isSmall { window.setContentSize(ProcessFileFinderWindow.contentMinSize(scale: ThemeRuntime.scale)) }
            if !words.isEmpty {
                model.type(words)
                model.start()
                await eventually("found") { model.list.visible.count == 2 }
            }
            await settle(window)
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("find-files-\(name).png"))
            r.main.extLive = false
        }
    }
}

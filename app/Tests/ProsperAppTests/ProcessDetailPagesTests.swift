import AppKit
import Darwin
import ProsperClipboard
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private typealias Files = ProcessFilesPageTests

private func library(_ path: String, _ object: UInt64, offset: UInt64 = 0, isProgram: Bool = false) -> ProcessLibrary {
    ProcessLibrary(MemoryRegion.File(path: path, disk: 1, object: object, size: 4_096, modified: 1_700_000_000), base: 0x1_0000_0000 + object * 0x10_000, size: 16_384, offset: offset, isProgram: isProgram, canRun: true)
}

/// #3237: Pause, End and the terminal in the window of one program. No window is shown, no real program is read, no signal is sent.
@MainActor
final class ProcessDetailPauseTests: XCTestCase {
    private func rig(_ page: ProcessPage = .general, _ answers: ((inout ProcessDetailSource) -> Void)? = nil) -> Files.Rig {
        let r = Files.Rig()
        (r.page, r.answers) = (page, answers)
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func other(_ row: ProcessRow, _ name: String) -> ProcessRow {
        ProcessRow(id: row.id, parentPID: 1, userID: row.userID, user: "example", state: .running, nice: 0, name: name, path: row.path, numbers: nil, rates: nil, age: 100)
    }
    private func key(_ text: String, _ code: UInt16, held: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code))
    }
    private func cover(_ r: Files.Rig, _ window: NSWindow, _ isCovered: Bool) {
        r.covered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }

    func testPauseStopsThisWindowAlone() async throws {
        let r = rig(), (model, _) = try await Files.opened(r)
        var said: [String] = []
        model.actions.announce = { said.append($0) }
        XCTAssertTrue(model.showsSession)
        model.togglePause()
        XCTAssertTrue(model.isPaused && !model.showsSession)
        let looks = r.fake.count("look"), waits = r.fake.waits
        r.fake.look = .there(other(r.row, "second"), parent: nil)
        r.windows.take([other(r.row, "third")])
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual([r.fake.count("look"), r.fake.waits], [looks, waits])
        XCTAssertEqual(model.state.row.name, "browser", "nor does it take what the main window reads")
        model.refreshNow()
        await eventually("asked for by hand") { model.state.row.name == "second" }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual([r.fake.count("look"), r.fake.waits], [looks + 1, waits], "once, and no wait begins")
        XCTAssertTrue(model.isPaused)
        model.togglePause()
        await eventually("it goes on") { r.fake.count("look") == looks + 2 && r.fake.waits == waits + 1 }
        XCTAssertEqual(said, ["Paused", "Reading again"])
        r.windows.take([other(r.row, "third")])
        XCTAssertEqual(model.state.row.name, "third")
    }

    func testAReadingOnItsWayEndsAndIsShown() async throws {
        let r = rig()
        r.fake.look = .there(other(r.row, "second"), parent: nil)
        r.fake.held = true
        XCTAssertTrue(r.windows.open(r.row) == nil)
        let model = try XCTUnwrap(r.windows.model(r.row.id))
        await eventually("it reads") { r.fake.count("look") == 1 }
        model.togglePause()
        r.fake.held = false
        await eventually("shown") { model.state.row.name == "second" }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual([r.fake.count("look"), r.fake.waits], [1, 0], "and it is the last one")
    }

    func testCoveredWhilePaused() async throws {
        let s = ProcessLibrariesPageTests.stage([library("/opt/example/browser", 9, isProgram: true)])
        addTeardownBlock { @MainActor in s.regions.held = false; s.r.done() }
        s.regions.held = true
        XCTAssertTrue(s.r.windows.open(s.r.row) == nil)
        let model = try XCTUnwrap(s.r.windows.model(s.r.row.id)), window = try XCTUnwrap(s.r.windows.window(s.r.row.id))
        await eventually("the list is read") { s.regions.reads == 1 }
        model.togglePause()
        cover(s.r, window, true)
        s.regions.held = false
        await eventually("dropped") { model.libraryReader.isIdle }
        XCTAssertEqual(model.live.libraries, .late)
        cover(s.r, window, false)
        await eventually("what the cover broke off is read") { model.live.libraries.status.hasPrefix("1 file") && model.libraryReader.isIdle }
        XCTAssertTrue(model.isPaused)
        let looks = s.r.fake.count("look"), reads = s.regions.reads
        cover(s.r, window, true)
        cover(s.r, window, false)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual([s.r.fake.count("look"), s.regions.reads], [looks, reads], "all is there: it stays as it is")
    }

    func testCommandPAndTheWord() async throws {
        let r = rig(), (model, window) = try await Files.opened(r)
        let host = NSHostingView(rootView: HStack { ProcessDetailPause(model: model) })
        let plain = host.fittingSize.width
        XCTAssertTrue(window.performKeyEquivalent(with: try key("p", 35)))
        XCTAssertTrue(model.isPaused)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("p", 35, held: true)))
        XCTAssertTrue(model.isPaused, "a key that is held turns it once")
        await eventually("the word stands beside the button") { host.layoutSubtreeIfNeeded(); return host.fittingSize.width > plain + 20 }
        r.fake.look = .ended
        model.refreshNow()
        await eventually("ended") { model.ended != nil }
        XCTAssertFalse(model.isPaused, "nothing is left to go on with")
        model.togglePause()
        XCTAssertFalse(model.isPaused)
        XCTAssertFalse(ProcessDetailNSWindow().performKeyEquivalent(with: try key("p", 35)), "a window of another kind")
    }

    private func alone(_ refusal: String? = nil) -> (ProcessDetailModel, DetailFake) {
        let fake = DetailFake(), row = fakeProcess(7, parent: 1, name: "tool", path: "/opt/example/tool")
        fake.look = .there(row, parent: nil)
        let model = ProcessDetailModel(row: row, source: fake.source, icon: { _, _ in nil },
                                       signals: ProcessSignals(refusal: { _ in refusal }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { _ in nil }, list: { nil }),
                                       pause: { _ in try await fake.wait() }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
        addTeardownBlock { @MainActor in model.stop() }
        model.start()
        return (model, fake)
    }

    func testEndAsksTheSameQuestionAsTheList() async throws {
        let (model, fake) = alone()
        XCTAssertTrue(model.endRefusal == nil)
        model.askToEnd()
        let asked = try XCTUnwrap(model.actions.question)
        XCTAssertTrue(asked.action == .end && asked.targets.map(\.id) == [model.id])
        XCTAssertTrue(model.isAsking)
        model.actions.answer(false)
        model.actions.ask(force: false, [model.id])
        XCTAssertEqual(model.actions.question?.title, asked.title)
        model.actions.answer(false)
        fake.look = .ended
        model.refreshNow()
        await eventually("ended") { model.ended != nil }
        XCTAssertEqual(model.endRefusal, "it has ended")
        model.askToEnd()
        XCTAssertTrue(model.actions.question == nil && model.actions.notes.isEmpty)

        let (never, _) = alone("macOS needs it")
        XCTAssertEqual(never.endRefusal, "macOS needs it")
        never.askToEnd()
        XCTAssertTrue(never.actions.question == nil && never.actions.notes.isEmpty)
    }

    func testTheTerminalOnThePage() async throws {
        let answers = Files.Answers(ProcessTerminal.device(name: "ttys003", opener: 42))
        let r = rig { $0.terminal = { _ in answers.read() } }, (model, window) = try await Files.opened(r)
        await eventually("told") { model.general.terminal == "ttys003" }
        await eventually("on the page") {
            window.contentView?.layoutSubtreeIfNeeded()
            return Files.views(ProcessValueField.self, in: window.contentView).first { $0.accessibilityLabel() == "Terminal" }?.stringValue == "ttys003"
        }
        model.take(ProcessRowSession(name: "api", master: ProcessIdentity(pid: 42, startSeconds: 1, startMicroseconds: 0)))
        XCTAssertEqual(model.general.terminal, "ttys003, of the Agent Session api")
        answers.answer = .given(.none)
        r.fake.go()
        await eventually("it has let go of it") { model.general.terminal == "None" }
        answers.answer = .not(.ended)
        let reads = answers.reads
        r.fake.go()
        await eventually("asked once more") { answers.reads > reads }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(model.general.terminal, "None", "the last one stays")
    }

    func testTheTerminalInWords() {
        var state = ProcessDetailState(row: fakeProcess(7, parent: 3))
        func text() -> String { ProcessGeneralContent(state, now: Date(timeIntervalSince1970: 100)).terminal }
        XCTAssertEqual(text(), ProcessGeneralContent.reading)
        state.terminal = .not(.refused)
        XCTAssertEqual(text(), "Not told: macOS refuses", "that is not None")
        state.terminal = .given(.none)
        XCTAssertEqual(text(), "None")
        state.session = ProcessRowSession(name: "api", master: ProcessIdentity(pid: 42, startSeconds: 1, startMicroseconds: 0))
        XCTAssertEqual(text(), "None")
        state.terminal = .given(.device(name: nil, opener: nil))
        XCTAssertEqual(text(), "One that has no name")
        state.terminal = .given(.device(name: "ttys004", opener: 43))
        XCTAssertEqual(text(), "ttys004", "one that a program in the session has opened")
        state.session = ProcessRowSession(name: "api", master: nil)
        XCTAssertEqual(text(), "ttys004", "it only says so")
    }
}

/// #3237: with made-up answers of the kernel, and the name of a terminal that the row opens itself.
final class ProcessTerminalTests: XCTestCase {
    private func info(_ device: dev_t, parent: Int32) -> kinfo_proc {
        var info = kinfo_proc()
        (info.kp_eproc.e_tdev, info.kp_eproc.e_ppid) = (device, parent)
        return info
    }
    private func read(_ all: [Int32: kinfo_proc], leader: Int32) -> ProcessTerminal? {
        ProcessTerminal.read(7, { pid in all[pid].map { .success($0) } ?? .failure(POSIXError(.ESRCH)) }, leader: { _ in leader }, name: { "tty\($0)" })
    }

    func testWhoOpenedIt() {
        XCTAssertEqual(read([7: info(5, parent: 6), 6: info(5, parent: 42)], leader: 6), .device(name: "tty5", opener: 42))
        XCTAssertEqual(read([7: info(5, parent: 42)], leader: 7), .device(name: "tty5", opener: 42), "it is the leader itself")
        XCTAssertEqual(read([7: info(5, parent: 6)], leader: 6), .device(name: "tty5", opener: nil), "the leader has ended")
        XCTAssertEqual(read([7: info(5, parent: 6)], leader: -1), .device(name: "tty5", opener: nil))
        XCTAssertEqual(read([7: info(5, parent: 6), 6: info(8, parent: 42)], leader: 6), .device(name: "tty5", opener: nil), "its number is another program's now")
        XCTAssertTrue(read([7: info(-1, parent: 6), 6: info(-1, parent: 42)], leader: 6) == ProcessTerminal.none)
        XCTAssertTrue(read([:], leader: 6) == nil, "not readable is not None")
    }

    func testTheNameOfARealOne() throws {
        var master: Int32 = -1, slave: Int32 = -1
        XCTAssertEqual(openpty(&master, &slave, nil, nil, nil), 0)
        defer { close(master); close(slave) }
        var file = stat()
        XCTAssertEqual(fstat(slave, &file), 0)
        let name = try XCTUnwrap(ttyname(slave).map { String(cString: $0) })
        XCTAssertEqual(ProcessTerminal.liveName(file.st_rdev).map { "/dev/" + $0 }, name)
        XCTAssertTrue(ProcessTerminal.liveName(dev_t(bitPattern: 0xFE12_3456)) == nil, "macOS has no name for it")
        // This test program: with a terminal exactly where /dev/tty opens.
        let own = open("/dev/tty", O_RDONLY | O_NOCTTY)
        if own >= 0 { close(own) }
        let told = try XCTUnwrap(ProcessTerminal.read(getpid()))
        XCTAssertEqual(told == ProcessTerminal.none, own < 0)
    }
}

/// #3237: what the Libraries page hides and lights, and the Finder's window. No file but the row's own is touched, no service is called.
@MainActor
final class ProcessLibraryChoicesTests: XCTestCase {
    private typealias Option = ProcessLibraryOption
    private static let intel: UInt32 = 0x0100_0007, arm: UInt32 = 0x0100_000C
    private func line(_ path: String, _ signature: ProcessSignature?, _ code: MachOFile? = MachOFile([.init()]), offset: UInt64 = 0, isProgram: Bool = false) -> ProcessLibraryLine {
        let one = library(path, 3, offset: offset, isProgram: isProgram), store = ProcessLibraryStore()
        var files = ProcessLibraryFiles()
        files.place = { _, _ in .there }
        files.contents = { _ in ProcessLibraryContents(code: code) }
        store.look([one], files) { true }
        if let signature { store.check(one) { _ in signature } }
        return ProcessLibraryLine(library: one, facts: store.facts(one))
    }

    func testWhatIsVerified() {
        func hides(_ signature: ProcessSignature?, isProgram: Bool = false) -> [String] {
            let row = line("/opt/example/liba.dylib", signature, isProgram: isProgram).row([], program: nil)
            return [row.option].compactMap { $0 } + row.otherOptions.sorted()
        }
        XCTAssertEqual(hides(.apple), ["hideApples", "hideVerified"], "either of the two hides it")
        XCTAssertEqual([hides(.appStore(team: nil)), hides(.developer(name: "Example Inc", team: "T1"))], [["hideVerified"], ["hideVerified"]])
        for one in [.other(name: "Mine"), .adHoc, .notSigned, .notValid("changed"), .notRead("gone"), nil] as [ProcessSignature?] { XCTAssertEqual(hides(one), [], "\(String(describing: one))") }
        XCTAssertEqual(hides(.apple, isProgram: true), [], "the program itself is never hidden")
    }

    func testWhatIsLit() {
        let all = Set(Option.allCases), intel = MachOFile([.init(cpu: Self.intel)]), both = MachOFile([.init(offset: 16_384, size: 16_384, cpu: Self.intel), .init(offset: 32_768, size: 16_384)])
        func light(_ line: ProcessLibraryLine, _ on: Set<Option>? = nil) -> ProcessRowKind? { line.row(on ?? all, program: Self.arm).kind }
        let kinds = [light(line("/opt/a", .notSigned, intel)), light(line("/opt/a", .apple, intel)), light(line("/usr/share/a.dat", nil, nil)), light(line("/opt/a", .apple)), light(line("/opt/a", .adHoc))]
        XCTAssertEqual(kinds, [.unsigned, .root, .debugged, .job, nil], "in this order")
        XCTAssertEqual(Set(kinds.compactMap { $0?.rgb }).count, 4, "each has a colour of its own")
        let each: [(ProcessLibraryLine, Option)] = [(line("/opt/a", .notSigned), .highlightUnsigned), (line("/opt/a", .adHoc, intel), .highlightOther), (line("/opt/a.dat", nil, nil), .highlightMapped), (line("/opt/a", .apple), .highlightApples)]
        for (one, on) in each {
            XCTAssertTrue(light(one, [on]) != nil && light(one, all.subtracting([on])) == nil, on.rawValue)
        }
        XCTAssertEqual(line("/opt/a", .adHoc, intel).row(all, program: nil).kind, nil, "the program's own is not known")
        XCTAssertEqual([light(line("/opt/a", .adHoc, both, offset: 40_000)), light(line("/opt/a", .adHoc, both, offset: 20_000)), light(line("/opt/a", .adHoc, both))], [nil, .root, nil],
                       "the part that is loaded counts, and of a file mapped as a whole none does")
        let said = each.dropFirst().map { $0.0.row(all, program: Self.arm).spoken }, plain = each.dropFirst().map(\.0.spoken)
        XCTAssertEqual(said, zip(plain, [", for another processor", "", ", Apple's"]).map { $0 + $1 })
        XCTAssertTrue(plain.dropFirst().first?.contains("mapped file") == true, "it is said already")
    }

    func testTheProgramsOwnProcessorIsTheMeasure() {
        let own = library("/opt/example/browser", 1, isProgram: true), one = library("/opt/example/liba.dylib", 2), store = ProcessLibraryStore()
        var files = ProcessLibraryFiles()
        files.place = { _, _ in .there }
        files.contents = { file in ProcessLibraryContents(code: MachOFile([.init(cpu: file.path.hasSuffix("browser") ? 0x0100_0007 : 0x0100_000C)])) }
        store.look([own, one], files) { true }
        XCTAssertEqual(ProcessLibraryRows(ProcessLibraryReading([own, one]), store, [.highlightOther]).rows.map(\.kind), [nil, .root])
    }

    private func stage(_ all: [ProcessLibrary]) -> ProcessLibrariesPageTests.Stage {
        let s = ProcessLibrariesPageTests.stage(all)
        addTeardownBlock { @MainActor in s.r.done() }
        return s
    }

    func testTheChoicesAreKeptAndCounted() async throws {
        let s = stage([library("/opt/example/browser", 9, isProgram: true), library("/opt/example/libapple.dylib", 1), library("/opt/example/libb.dylib", 2), library("/opt/example/libunsigned.dylib", 3)])
        let (model, _) = try await Files.opened(s.r), list = model.libraries
        func names() -> [String] { list.visible.compactMap { $0.cells.first?.text } }
        XCTAssertEqual(list.hiddenWords, "of Apple's")
        list.turn(Option.hideVerified.rawValue)
        await eventually("hidden") { names() == ["browser", "libunsigned.dylib"] && model.libraryReader.isIdle }
        XCTAssertEqual([String(list.counts.unnamed), list.hiddenWords], ["2", "with a verified signature"])
        list.turn(Option.hideApples.rawValue)
        XCTAssertEqual([String(list.counts.unnamed), list.hiddenWords], ["2", "of Apple's or with a verified signature"])
        list.turn(Option.hideVerified.rawValue)
        XCTAssertEqual(names(), ["browser", "libb.dylib", "libunsigned.dylib"])
        list.turn(Option.highlightApples.rawValue)
        XCTAssertEqual(PlainListLayout(stored: s.r.kept["libraries"]?.kept).turned, ["hideApples", "highlightApples"])
    }

    func testApplesAloneNeedsTheSignatures() async throws {
        let s = stage([library("/opt/example/browser", 9, isProgram: true), library("/opt/example/libapple.dylib", 1)])
        var layout = PlainListLayout()
        layout.turned = [Option.highlightUnsigned.rawValue]
        s.r.layouts = ["libraries": layout]
        let (model, _) = try await Files.opened(s.r)
        XCTAssertEqual(s.disk.count("sign /opt/example/libapple"), 0)
        model.libraries.turn(Option.highlightMapped.rawValue)
        model.libraries.turn(Option.highlightOther.rawValue)
        await Files.next(s.r, model)
        XCTAssertEqual(s.disk.count("sign /opt/example/libapple"), 0, "these two go by the files alone")
        model.libraries.turn(Option.highlightApples.rawValue)
        await eventually("lit") { model.libraries.visible.last?.kind == .job && model.libraryReader.isIdle }
    }

    func testGetInfo() async throws {
        let folder = tempDir("library-info"), there = folder.appendingPathComponent("libthere.dylib").path, gone = folder.appendingPathComponent("libgone.dylib").path
        try Data().write(to: URL(fileURLWithPath: there))
        let s = stage([library("/opt/example/browser", 9, isProgram: true), library(there, 1), library(gone, 2)]), (model, _) = try await Files.opened(s.r), list = model.libraries
        var asked: [String] = [], isTaken = true
        model.actions.showInfo = { asked.append($0.path); return isTaken }
        func entry(_ paths: [String]) throws -> PlainList.Main.Entry {
            let rows = list.visible.filter { row in paths.contains { $0 == row.path } }
            XCTAssertEqual(rows.count, paths.count)
            return try XCTUnwrap(list.entries?(rows).first ?? nil)
        }
        XCTAssertEqual([try entry([there]).title, try entry([there]).hint], ["Get Info", "Opens the window of the Finder about the file"])
        XCTAssertTrue(try entry([there]).isEnabled)
        XCTAssertFalse(try entry([there, gone]).isEnabled, "one file at a time")
        try entry([there]).run()
        await eventually("asked") { asked == [there] }
        XCTAssertTrue(model.actions.notes.isEmpty)
        try entry([gone]).run()
        await eventually("said") { model.actions.notes.last?.text == "libgone.dylib is no longer there" }
        XCTAssertEqual(asked, [there])
        isTaken = false
        try entry([there]).run()
        await eventually("refused") { model.actions.notes.last?.text == "The Finder did not show the info of libthere.dylib" }
    }

    func testWhatTheFinderIsGiven() {
        var given: [String]?, name: NSPasteboard.Name?
        let file = URL(fileURLWithPath: "/opt/example/lib a.dylib")
        XCTAssertTrue(ProcessFinderInfo.show(file) { board in
            given = board.propertyList(forType: .init("NSFilenamesPboardType")) as? [String]
            name = board.name
            return true
        })
        XCTAssertEqual(given, ["/opt/example/lib a.dylib"])
        XCTAssertTrue(name != nil && name != Pasteboard.general.name, "never what the person has copied")
        XCTAssertFalse(ProcessFinderInfo.show(file) { _ in false })
        XCTAssertFalse(ProcessFinderInfo.show(file), "never from a test")
        XCTAssertEqual(ProcessFinderInfo.service, "Finder/Show Info")
    }
}

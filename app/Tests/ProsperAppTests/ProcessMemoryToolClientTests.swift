import Darwin
import Foundation
import ProcessMemoryCore
import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
@testable import ProsperApp
import ProsperAppBlock
@testable import ProsperAppStageCore
import XCTest

/// #3053: Prosper's side, with the real program ProsperMemoryTool on the practice program, and with a made-up tool.
final class ProcessMemoryToolClientTests: XCTestCase {
    private static let locale = "en_US"

    private func files(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

    private func exact(_ number: String) -> LabRule { LabRule(.exact, .int32, first: number, locale: Self.locale) }

    // MARK: the real tool

    func testAFullSearchOverTheRealPipe() throws {
        let practice = try PracticeRig(), folder = tempDir(), tool = LabRealTool(), events = tool.events
        defer { practice.end() }
        let client = try tool.client("yes", on: practice, folder: folder, asker: "the test")
        client.start()
        try tool.opened()
        XCTAssertEqual(tool.asked.value, 1, tool.story)
        let place = try practice.address("i32"), hidden = try practice.made("region 4")
        let page = UInt64(getpagesize()), closed = LabPiece(address: hidden + page, count: 8)
        guard case .success(.pieces(let open))? = client.answer(.readMany([closed])) else { return XCTFail("no pieces: \(tool.story)") }
        XCTAssertEqual(open.map { $0?.count }, [8], "it can be read before it is hidden")
        XCTAssertEqual(try practice.child.ask("hide 1").hasPrefix("ok"), true)

        guard case .success(.regions(let regions))? = client.answer(.regions(RegionFilter(), from: 0)) else { return XCTFail("no regions") }
        XCTAssertTrue(regions.isWhole)
        XCTAssertEqual(regions.regions.reduce(0) { $0 + $1.memory.size }, regions.bytes, "all of them fit into one answer")
        XCTAssertEqual(regions.regions.count, Int(regions.count))
        XCTAssertTrue(regions.regions.contains { $0.memory.start <= place && place - $0.memory.start < $0.memory.size })
        guard regions.count > 1 else { return XCTFail("one region at most") }
        guard case .success(.regions(let rest))? = client.answer(.regions(RegionFilter(), from: regions.count - 1)) else { return XCTFail("no rest") }
        XCTAssertEqual(rest.regions, regions.regions.suffix(1), "goes on in the same list")

        let pieces = client.answer(.readMany([LabPiece(address: place, count: 4), closed, LabPiece(address: 0, count: 1), LabPiece(address: .max, count: 9)]))
        XCTAssertEqual(pieces, .success(.pieces([littleEndian(Int32(111111)), nil, nil, nil])))

        // Refused, and the tool goes on.
        XCTAssertEqual(client.answer(.scanNext(exact("1"))), .success(.refused(.setGone)))
        XCTAssertEqual(client.answer(.scanUndo()), .success(.refused(.setGone)))
        XCTAssertEqual(client.answer(.readMany([LabPiece(address: 0, count: UInt32(LabWire.mostBytes) + 1)])), .failure(.tooMuch))

        func scan(_ call: LabCall) -> LabHits? {
            let seen = events.all.value.count
            XCTAssertEqual(client.answer(call), .success(.started))
            let end = Date(timeIntervalSinceNow: 60)
            while Date() < end {
                for event in events.all.value.dropFirst(seen) {
                    if case .news(.scanDone(let hits, _)) = event { return hits }
                    if case .news(.progress) = event { continue }
                    XCTFail("\(event)")
                    return nil
                }
                usleep(1000)
            }
            return nil
        }
        func rows() -> [LabRow] {
            guard case .success(.results(let rows))? = client.answer(.results(from: 0, count: 1000)) else { return [] }
            return rows
        }
        func row(_ old: Int32, _ now: Int32) -> LabRow { LabRow(address: place, old: littleEndian(old), now: littleEndian(now)) }
        let first = try XCTUnwrap(scan(.scanStart(exact("111111"), step: 0, RegionFilter())))
        // After the first one: a start that is refused has used its number (#3600), and here are all with the same one.
        XCTAssertEqual(client.answer(.scanStart(exact("1.5"), step: 0, RegionFilter())), .success(.refused(.badRule)))
        XCTAssertEqual(client.answer(.scanStart(exact("1"), step: 3, RegionFilter())), .success(.refused(.badStep)))
        XCTAssertEqual(rows().count, Int(min(first.count, 1000)))
        XCTAssertTrue(rows().contains(row(111_111, 111_111)))
        XCTAssertEqual(try practice.child.ask("set i32 222222"), "ok i32 222222")
        let wrong = try XCTUnwrap(scan(.scanNext(exact("222223"))))
        XCTAssertEqual(wrong.count, 0, "a value that is nowhere")
        XCTAssertEqual(rows(), [])
        guard case .success(.undone(let again))? = client.answer(.scanUndo()) else { return XCTFail("no undo") }
        XCTAssertEqual(again.count, first.count)
        let second = try XCTUnwrap(scan(.scanNext(exact("222222"))))
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(try practice.child.ask("set i32 333333"), "ok i32 333333")
        XCTAssertEqual(client.answer(.results(from: 0, count: 1000)), .success(.results([row(222_222, 333_333)])))
        XCTAssertEqual(client.answer(.results(from: 1, count: 1000)), .success(.results([])))
        XCTAssertEqual(client.answer(.results(from: .max, count: 1)), .success(.results([])))
        guard case .success(.undone(let back))? = client.answer(.scanUndo()) else { return XCTFail("no undo") }
        XCTAssertEqual(back.count, first.count)
        XCTAssertTrue(rows().contains(row(111_111, 333_333)))

        XCTAssertNotNil(scan(.scanStart(LabRule(.unknown, .int32, locale: Self.locale), step: 0, RegionFilter())), "this one keeps all values in a file")
        XCTAssertEqual(try files(folder), [], "which has no name")
        XCTAssertEqual(try practice.child.ask("set i32 444444"), "ok i32 444444")
        XCTAssertNotNil(scan(.scanNext(LabRule(.upBy, .int32, first: "111111", locale: Self.locale))))
        XCTAssertEqual(try practice.child.ask("set i32 555555"), "ok i32 555555")
        XCTAssertTrue(rows().contains(row(444_444, 555_555)), "only 333333, out of the file, makes it one that rose by so much")
        XCTAssertEqual(client.answer(.forget()), .success(.forgotten))
        XCTAssertEqual(rows(), [])
        XCTAssertEqual(client.answer(.scanUndo()), .success(.refused(.nothingToUndo)), "the step back went too")
        XCTAssertNotNil(scan(.scanStart(exact("555555"), step: 0, RegionFilter())), "a new search as ever")

        client.stop()
        XCTAssertEqual(events.end, .ended(.stopped))
        XCTAssertEqual(tool.ended(), StageExit.done.rawValue)
        XCTAssertEqual(client.answer(.scanUndo()), .failure(.ended(.stopped)))
    }

    func testTheTargetsEndIsTheEndOfTheTool() throws {
        let practice = try PracticeRig(), tool = LabRealTool()
        defer { practice.end() }
        let client = try tool.client("yes", on: practice, folder: tempDir())
        client.start()
        try tool.opened()
        practice.child.kill()
        XCTAssertEqual(tool.events.end, .ended(.failed(.targetEnded)), tool.story)
        XCTAssertEqual(tool.ended(), StageExit.done.rawValue)
    }

    /// The real program with a no, without an asker, and with a parent it cannot prove: none of them asks for the port.
    func testTheRealToolOpensNothingWithoutAYesOrForAStranger() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        let rows: [(String, Bool, MemoryToolEnd, Int32)] = [
            ("no", true, .failed(.no), StageExit.done.rawValue), ("nobody", true, .failed(.no), StageExit.done.rawValue),
            ("yes", false, .lost, StageExit.foreign.rawValue),
        ]
        for (answer, isAnyParent, want, code) in rows {
            let tool = LabRealTool()
            let client = try tool.client(answer, on: practice, folder: tempDir(), isAnyParent: isAnyParent)
            client.start()
            guard tool.events.end == .ended(want) else { return XCTFail("\(answer), \(isAnyParent): \(tool.story)") }
            XCTAssertEqual(tool.events.all.value.count, 1, answer)
            XCTAssertEqual(tool.ended(), code, answer)
            XCTAssertEqual(tool.asked.value, 0, answer)
        }
    }

    /// A yes without a port opens nothing, and a row that waits for the opening hears why.
    func testARealToolThatGetsNoPortSaysSoAndOpensNothing() throws {
        let practice = try PracticeRig(), tool = LabRealTool()
        defer { practice.end() }
        let client = try tool.client("yes", on: practice, folder: tempDir(), gives: false)
        client.start()
        XCTAssertThrowsError(try tool.opened()) { XCTAssertTrue("\($0)".contains("thrown away"), "\($0)") }
        XCTAssertEqual(tool.events.all.value, [.ended(.failed(.notAllowed))], tool.story)
        XCTAssertEqual(tool.ended(), StageExit.done.rawValue)
        XCTAssertEqual(tool.asked.value, 1, "and it asks once")
    }

    /// Prosper goes in the middle of a scan over the shared libraries, some gigabytes, which are read and never written.
    func testThePipesEndInTheMiddleOfAScanEndsTheToolAndLeavesNoFile() throws {
        let practice = try PracticeRig(), folder = tempDir(), tool = LabRealTool(), events = tool.events
        defer { practice.end() }
        var client: MemoryToolClient? = try tool.client("yes", on: practice, folder: folder)
        client?.start()
        try tool.opened()
        XCTAssertEqual(client?.answer(.scanStart(LabRule(.unknown, .int32, locale: Self.locale), step: 0, RegionFilter())), .success(.started))
        XCTAssertTrue(events.first { if case .news(.scanDone) = $0 { true } else { false } } != nil, "a file of old values is open")
        let all = RegionFilter.all
        let seen = events.all.value.count
        XCTAssertEqual(client?.answer(.scanStart(LabRule(.exact, .int64, first: "81985529216486895", locale: Self.locale), step: 1, all)), .success(.started))
        // Some of it is read and some is not.
        let end = Date(timeIntervalSinceNow: 60)
        var isRunning = false
        while !isRunning, Date() < end {
            for event in events.all.value.dropFirst(seen) {
                guard case .news(.progress(let done, let whole, _)) = event else { return XCTFail("the scan was over too soon: \(event)") }
                if done > 0, done < whole { isRunning = true }
            }
            usleep(1000)
        }
        XCTAssertTrue(isRunning, "no progress: \(tool.story)")
        XCTAssertNil(tool.exit.value)
        client = nil
        XCTAssertEqual(tool.ended(), StageExit.done.rawValue, "by itself, not by its lifeline")
        XCTAssertEqual(try files(folder), [])
    }

    // MARK: a made-up tool in this process

    /// The tool's end of the pipe, held by the test.
    final class MadeUp: @unchecked Sendable {
        let events = LabEvents(), isGone = Shared(false), pipe = Shared<Int32>(-1), ended = Shared(0)
        /// The client asks for the token of a tool that is gone only after its end of the pipe is closed, however slow this Mac is.
        private let closed = DispatchSemaphore(value: 0)
        private(set) var client: MemoryToolClient!
        private var decoder = LabDecoder(longest: LabWire.longestCall)

        init(ask: Double = 60, spawns: Bool = true, also: @escaping @Sendable (MemoryToolEvent) -> Void = { _ in }) {
            let (pipe, isGone, ended, closed, add) = (pipe, isGone, ended, closed, events.add)
            var limits = MemoryToolLimits()
            (limits.ask, limits.leave) = (ask, 0.05)
            client = MemoryToolClient(LabOpen(target: LabToolRig.target, asker: "", session: .none, reach: .lab), spawner: { end, _ in
                guard spawns else { return nil }
                pipe.value = dup(end)
                StagePipe.prepare(pipe.value)
                return StageChild(pid: getpid()) { ended.change { $0 += 1 } }
            }, limits: limits, proof: { _ in
                var peer = StagePeer(identifier: "org.example.right") { getpid() }
                peer.skipsSignature = true
                let real = peer.token
                peer.token = {
                    guard isGone.value else { return real($0) }
                    if closed.wait(timeout: .now() + 60) == .success { closed.signal() }
                    return nil
                }
                return peer
            }, onEvent: {
                add($0)
                also($0)
            })
            client.start()
        }

        func say(raw: [UInt8]) { XCTAssertEqual(Darwin.send(pipe.value, raw, raw.count, 0), raw.count) }
        func say(_ words: [LabMessage]) { say(raw: words.flatMap(LabWire.frame)) }
        func close() {
            if pipe.value >= 0 { Darwin.close(pipe.value) }
            pipe.value = -1
            closed.signal()
        }
        /// The next word of the client; nil: none in a minute.
        func next() throws -> LabMessage? {
            let end = Date(timeIntervalSinceNow: 60)
            while Date() < end {
                if let message = try decoder.next() { return message }
                if case .load(let load) = StagePipe.receiveLoad(pipe.value) { decoder.push(load) } else { usleep(1000) }
            }
            return nil
        }
        func waitForThePipe() -> Bool {
            let end = Date(timeIntervalSinceNow: 60)
            while pipe.value < 0, Date() < end { usleep(1000) }
            return pipe.value >= 0
        }
        /// Until it is open.
        func open() throws {
            XCTAssertTrue(waitForThePipe())
            say([.ask])
            XCTAssertEqual(try next(), .open(LabOpen(target: LabToolRig.target, asker: "", session: .none, reach: .lab)))
            say([.opened(pageSize: 16_384)])
            XCTAssertEqual(events.first { _ in true }, .opened(pageSize: 16_384))
        }
    }

    /// sec-1, G1: of a tool that is gone only failed or stopped count.
    func testOfAToolThatIsGoneOnlyFailedAndStoppedCount() throws {
        let hits = LabHits(count: 1, notReadBytes: 0, dropped: 0)
        for (last, want) in [([LabMessage.failed(.targetEnded)], MemoryToolEnd.failed(.targetEnded)), ([.stopped], .stopped), ([], .lost)] {
            let tool = MadeUp(), reply = Shared<MemoryToolClient.Reply?>(nil)
            try tool.open()
            tool.client.call(.scanUndo()) { reply.value = $0 }
            XCTAssertEqual(try tool.next(), .call(1, .scanUndo()))
            tool.isGone.value = true
            tool.say([.reply(1, .undone(hits)), .news(.scanDone(hits))] + last)
            tool.close()
            XCTAssertEqual(tool.events.end, .ended(want))
            XCTAssertEqual(tool.events.all.value.count, 2, "opened and ended, no news")
            XCTAssertEqual(reply.value, .failure(.ended(want)))
        }
    }

    func testWhatAProvenToolMayNotSay() throws {
        let long = withUnsafeBytes(of: UInt32(LabWire.longestReply + 1).bigEndian) { Array($0) }
        let rows: [(String, [UInt8])] = [
            ("an answer over the limits", long), ("an answer nobody waits for", LabWire.frame(.reply(1, .started))),
            ("opened twice", LabWire.frame(.opened(pageSize: 1))), ("asks again", LabWire.frame(.ask)), ("Prosper's own word", LabWire.frame(.stop)),
        ]
        for (what, bytes) in rows {
            let tool = MadeUp()
            try tool.open()
            tool.say(raw: bytes)
            XCTAssertEqual(tool.events.end, .ended(.broken), what)
            let end = Date(timeIntervalSinceNow: 60)
            while tool.ended.value == 0, Date() < end { usleep(1000) }
            XCTAssertEqual(tool.ended.value, 1, "ended hard: \(what)")
            tool.close()
        }
    }

    /// sec-1, K2: an answer that is none to its call ends the tool, and the one who asked hears of the end.
    func testAnAnswerThatDoesNotFitItsCallEndsTheTool() throws {
        let hits = LabHits(count: 1, notReadBytes: 0, dropped: 0), regions = LabRegions(count: 0, bytes: 0, isWhole: true, regions: [])
        let start = LabCall.scanStart(exact("1"), step: 0, RegionFilter()), next = LabCall.scanNext(exact("1")), list = LabCall.regions(RegionFilter(), from: 0)
        let read = LabCall.readMany([LabPiece(address: 1, count: 2), LabPiece(address: 9, count: 1)]), rows = LabCall.results(from: 0, count: 1)
        let change = LabCall.change([MemoryChange(address: 1, new: [1, 2], expected: [3, 4])]), hold = LabCall.hold([MemoryHold(id: 1, address: 1, bytes: [1])])
        func row(_ now: [UInt8]?) -> LabRow { LabRow(address: 1, old: [1, 2], now: now) }
        let modules = LabCall.modules(from: 0)
        func page(_ all: Int, _ files: Int) -> ProgramModulePage {
            ProgramModulePage(stamp: 1, count: all, cache: nil, files: Array(repeating: ProgramModuleFound(path: "/a", header: 1), count: files))
        }
        let onePath = MemoryPath(library: 0, distance: 1, offsets: [1], now: .at(1, [1]))
        let oneText = MemoryText(address: 1, length: 2, form: .utf8, now: .text([65, 66]))
        let wrong: [(String, LabCall, LabReply)] = [
            ("another kind", .scanUndo(), .started), ("another kind", start, .undone(hits)), ("another kind", next, .results([])), ("another kind", list, .pieces([])),
            ("another kind", read, .regions(regions)), ("another kind", rows, .pieces([])),
            ("another kind", .forget(), .undone(hits)), ("another kind", .forget(), .started), ("another kind", .scanUndo(), .forgotten),
            ("another kind", .askToChange, .takenBack), ("another kind", .takeBack, .asking), ("another kind", change, .holding(1)), ("another kind", hold, .changed([])), ("another kind", .letGo([1]), .takenBack),
            ("too few changes", change, .changed([])), ("too many changes", change, .changed([.written(old: [3, 4]), .written(old: [3, 4])])),
            ("other old bytes than expected", change, .changed([.written(old: [3, 5])])), ("the expected bytes as others", change, .changed([.otherBytes([3, 4])])),
            ("others of another length", change, .changed([.otherBytes([3])])), ("a part that is too short", change, .changed([.notConfirmed(now: [3])])),
            ("a reason of a held row", change, .changed([.notWritable(.notConfirmed)])),
            ("fewer rows than were set", hold, .holding(0)), ("more rows than there can be", hold, .holding(101)), ("more rows than there can be", .letGo([1]), .holding(101)),
            ("too many paths", .paths(from: 0, count: 1, bytes: 1), .paths(MemoryPathsPage(count: 3, libraries: [], rows: [onePath, onePath]))), ("behind the last", .paths(from: 2, count: 2, bytes: 1), .paths(MemoryPathsPage(count: 3, libraries: [], rows: [onePath, onePath]))),
            ("other bytes", .paths(from: 0, count: 1, bytes: 2), .paths(MemoryPathsPage(count: 1, libraries: [], rows: [onePath]))), ("another kind", .pathsAnswer(1, goOn: true), .started),
            ("texts of another start", .texts(number: 2, from: 0, count: 1), .texts(MemoryTextsPage(number: 1, count: 1, rows: [oneText]))), ("too many texts", .texts(number: 1, from: 0, count: 1), .texts(MemoryTextsPage(number: 1, count: 3, rows: [oneText, oneText]))),
            ("behind the last text", .texts(number: 1, from: 2, count: 2), .texts(MemoryTextsPage(number: 1, count: 3, rows: [oneText, oneText]))), ("another kind", .textsStart(MemoryTextsWish(number: 1)), .heard), ("another kind", .textsStop(keeps: true), .started),
            ("not paused", .pause, .paused(false)), ("still paused", .goOn, .paused(true)), ("another kind", .pause, .holding(0)), ("another kind", .letGo([1]), .paused(false)),
            ("another kind", .modulesStamp, .changing), ("another kind", modules, .modulesStamp(1)), ("a page too short", modules, .modules(page(2, 1))), ("a page too long", modules, .modules(page(0, 1))),
            ("a page behind the end", .modules(from: 1), .modules(page(1, 1))),
            ("too few pieces", read, .pieces([[1, 2]])), ("too many pieces", read, .pieces([[1, 2], [1], [1]])), ("a short piece", read, .pieces([[1], [1]])),
            ("a long piece", read, .pieces([[1, 2], [1, 2]])), ("an empty piece", read, .pieces([[], [1]])),
            ("too many rows", rows, .results([row(nil), row(nil)])), ("a short value", rows, .results([row([1])])), ("a long value", rows, .results([row([1, 2, 3])])),
        ]
        for (what, call, reply) in wrong {
            let tool = MadeUp(), got = Shared<MemoryToolClient.Reply?>(nil)
            try tool.open()
            tool.client.call(call) { got.value = $0 }
            XCTAssertEqual(try tool.next(), .call(1, call))
            tool.say([.reply(1, reply)])
            XCTAssertEqual(tool.events.end, .ended(.broken), what)
            XCTAssertEqual(got.value, .failure(.ended(.broken)), what)
            tool.close()
        }
        let right: [(LabCall, LabReply)] = [
            (.scanUndo(), .undone(hits)), (.forget(), .forgotten), (start, .started), (next, .started), (list, .regions(regions)), (read, .pieces([[1, 2], nil])), (rows, .results([])),
            (rows, .results([row(nil)])), (rows, .results([row([3, 4])])),
            (.askToChange, .asking), (.takeBack, .takenBack), (change, .changed([.written(old: [3, 4])])), (change, .changed([.otherBytes([3, 5])])), (change, .changed([.notWritable(.protected)])),
            (change, .changed([.notConfirmed(now: [1, 9])])), (change, .changed([.notConfirmed(now: nil)])), (hold, .holding(1)), (hold, .holding(100)), (.letGo([1]), .holding(0)), (.letGo([1]), .holding(100)),
            (.pause, .paused(true)), (.goOn, .paused(false)), (.pathsAnswer(1, goOn: true), .heard), (.pathsStart(MemoryPathsWish(target: 1)), .started), (.pathsGoOn(), .started),
            (.textsStart(MemoryTextsWish(number: 1)), .started), (.textsStop(keeps: false), .heard), (.texts(number: 1, from: 1, count: 2), .texts(MemoryTextsPage(number: 1, count: 3, rows: [oneText, oneText]))),
            (.texts(number: 1, from: .max, count: 2), .texts(MemoryTextsPage(number: 1, count: 3, rows: []))),
            (.paths(from: 1, count: 2, bytes: 1), .paths(MemoryPathsPage(count: 3, libraries: [MemoryPathsLibrary(name: "a", isProgram: true)], rows: [onePath, onePath]))),
            (.modulesStamp, .modulesStamp(1)), (modules, .modules(page(1, 1))), (modules, .changing), (.modules(from: 1), .modules(page(1, 0))),
        ] + [LabCall.scanUndo(), .forget(), start, next, list, read, rows, .askToChange, .takeBack, change, hold, .letGo([1]), .modulesStamp, modules, .pause, .goOn].map { ($0, .refused(.unreadable)) }
        let tool = MadeUp()
        try tool.open()
        for (index, (call, reply)) in right.enumerated() {
            let got = Shared<MemoryToolClient.Reply?>(nil), done = DispatchSemaphore(value: 0)
            tool.client.call(call) {
                got.value = $0
                done.signal()
            }
            XCTAssertEqual(try tool.next(), .call(UInt32(index + 1), call))
            tool.say([.reply(UInt32(index + 1), reply)])
            XCTAssertEqual(done.wait(timeout: .now() + 60), .success)
            XCTAssertEqual(got.value, .success(reply))
        }
        tool.close()
    }

    /// #3396: the session of Process Lab over the pipe, from the opening to the end.
    @MainActor
    func testTheSessionTalksThroughTheRealClient() async throws {
        let news = Shared<(@Sendable (MemoryNews) -> Void)?>(nil)
        let tool = MadeUp(also: { news.value?(MemoryNews($0)) })
        let session = ProcessLabSession(locale: Locale(identifier: Self.locale)) { _, say in
            news.value = say
            return tool.client
        }
        func until(_ what: String, _ isSo: () -> Bool) async {
            let end = ContinuousClock.now + .seconds(60)
            while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(isSo(), what)
        }
        session.open(ProcessLabChoice(id: labID(7), path: "/Users/example/Practice", bundleID: nil, name: "Practice"))
        try tool.open()
        await until("open") { session.state == .open }
        session.send(.value("7"))
        session.send(.search)
        XCTAssertEqual(try tool.next(), .call(1, .scanStart(LabRule(.exact, .int32, first: "7", locale: MemorySearch.locale), step: 4, RegionFilter())))
        tool.say([.reply(1, .started), .news(.progress(done: 1, all: 2)), .news(.scanDone(LabHits(count: 1, notReadBytes: 0, dropped: 0)))])
        await until("found") { session.count == 1 }
        session.show(0..<1)
        XCTAssertEqual(try tool.next(), .call(2, .results(from: 0, count: 1)))
        tool.say([.reply(2, .results([LabRow(address: 0xAB, old: [7, 0, 0, 0], now: [8, 0, 0, 0])]))])
        await until("the row") { session.hits.count == 1 }
        XCTAssertEqual(session.hits.first.map { [$0.address, $0.old, $0.now] }, ["0xAB", "7", "8"])
        tool.say([.failed(.targetEnded)])
        await until("the end") { session.state == .over }
        XCTAssertEqual(session.status, LabFailure.targetEnded.words)
        XCTAssertTrue(session.isOld)
        XCTAssertEqual(session.hits.count, 1)
        tool.close()
    }
    func testNothingIsSaidToWhoIsNotProven() throws {
        let early = MadeUp()
        XCTAssertTrue(early.waitForThePipe())
        early.say([.ask, .opened(pageSize: 1)])
        XCTAssertEqual(early.events.end, .ended(.foreign), "more than the ask lay in the pipe")
        let end = Date(timeIntervalSinceNow: 60)
        while StagePipe.receive(early.pipe.value) == .nothing, Date() < end { usleep(1000) }
        XCTAssertEqual(StagePipe.receive(early.pipe.value), .end, "not a word to it")
        early.close()
        XCTAssertEqual(MadeUp(spawns: false).events.end, .ended(.notStarted))
        let silent = MadeUp(ask: 0.05)
        XCTAssertEqual(silent.events.end, .ended(.notStarted))
        silent.close()
    }

    func testCallsNeedAnOpenProgramAndHaveALimit() throws {
        let tool = MadeUp()
        XCTAssertEqual(tool.client.answer(.scanUndo()), .failure(.notOpen))
        try tool.open()
        for _ in 0..<LabWire.mostOpen { tool.client.call(.scanUndo()) { _ in } }
        XCTAssertEqual(tool.client.answer(.scanUndo()), .failure(.tooManyCalls))
        tool.close()
        XCTAssertEqual(tool.events.end, .ended(.lost))
    }

    /// The next word the tool hears is the call after them.
    func testARuleThatIsTooLongOrContradictsItselfIsNotSent() throws {
        let tool = MadeUp()
        try tool.open()
        XCTAssertEqual(tool.client.answer(.scanNext(LabRule(.exact, searchText: String(repeating: "a", count: 1025)))), .failure(.tooMuch))
        for rule in [LabRule(.more, searchText: "a"), LabRule(.exact, .int32, subject: .bytes, first: "01", locale: ""),
                     LabRule(.exact, .int32, first: "1", ignoresCase: true, locale: Self.locale)] {
            XCTAssertEqual(tool.client.answer(.scanStart(rule, step: 0, RegionFilter())), .failure(.badRule))
            XCTAssertEqual(tool.client.answer(.scanNext(rule)), .failure(.badRule))
        }
        tool.client.call(.scanUndo()) { _ in }
        XCTAssertEqual(try tool.next(), .call(1, .scanUndo()))
        tool.close()
    }

    // MARK: the wire

    func testEveryMessageComesBackAsItWas() throws {
        var filter = RegionFilter()
        (filter.sharedCache, filter.changedOnly) = (true, true)
        let region = MachRegion(memory: MemoryRegion(start: 1 << 40, size: .max >> 1), protection: 3, tag: 7), hits = LabHits(count: .max, notReadBytes: 2, dropped: 3)
        var everyOther = PointerResultsRig.settings(10)
        (everyOther.offsetsPerStep, everyOther.startsInProgram, everyOther.startsInOwnLibraries) = (9, false, false)
        let calls: [LabCall] = [.regions(filter, from: 5), .readMany([LabPiece(address: .max, count: 1), LabPiece(address: 2, count: 3)]),
                                .scanStart(LabRule(.between, .double, first: "1,5", second: "2,5", locale: "bg_BG"), step: 4, filter), .scanNext(exact("7")), .scanUndo(), .forget(),
                                .results(from: .max, count: 1000), .askToChange, .takeBack, .letGo([0, .max]), .pause, .goOn, .mapStart(MemoryMapWish()), .mapStart(MemoryMapWish(step: 4, readOnlyToo: true, mappedFiles: true, systemLibraries: true)),
                                .pathsStart(MemoryPathsWish(target: .max)), .pathsStart(MemoryPathsWish(target: 1, settings: everyOther)), .pathsStart(MemoryPathsWish(target: 1), starts: Array(1...16)), .pathsGoOn(), .pathsGoOn(starts: Array(1...16)), .pathsStart(MemoryPathsWish(target: 1), starts: [.max, 0]), .pathsAnswer(.max, goOn: false), .paths(from: .max, count: 1000, bytes: 64),
                                .textsStart(MemoryTextsWish(number: .max, filter: filter, least: 64, typed: String(repeating: "\u{1F600}", count: 64))), .textsStart(MemoryTextsWish(number: 1)), .textsStop(keeps: true), .textsStop(keeps: false), .texts(number: .max, from: .max, count: 1000), .handMap(.max), .handPaths, .checkPaths(.max), .checkPaths(0),
                                .change([MemoryChange(address: .max, new: [1, 2], expected: [3, 4]), MemoryChange(address: 0, new: [5], expected: [5])]),
                                .hold([MemoryHold(id: .max, address: .max, bytes: [1, 2, 3])] + ValueType.allCases.enumerated().flatMap { at, type in
                                    [MemoryHold(id: UInt32(at), address: 1, bytes: [UInt8](repeating: 7, count: type.size), way: .onlyGrows(type)),
                                     MemoryHold(id: UInt32(at) + 50, address: 1, bytes: [UInt8](repeating: 7, count: type.size), way: .onlyFalls(type))]
                                })]
        let replies: [LabReply] = [.regions(LabRegions(count: 9, bytes: .max, isWhole: false, regions: [region, region])), .pieces([[1, 2], nil, []]), .started, .undone(hits), .forgotten,
                                   .results([LabRow(address: 1, old: [1], now: nil), LabRow(address: 2, old: [1, 2], now: [3, 4])])] + LabNo.allCases.map(LabReply.refused)
            + [.pathsTaken(count: 1 << 26, depth: 10), .pathsTaken(count: 1, depth: 1, isOtherBuild: true), .pathsTaken(count: 0, depth: 1), .startTaken(isOtherBuild: true), .startTaken(isOtherBuild: false), .heard, .paths(MemoryPathsPage(count: 0, libraries: [], rows: [])), .paths(MemoryPathsPage(count: MemoryPathsWish.mostPaths, libraries: [MemoryPathsLibrary(name: "ä", isProgram: false), MemoryPathsLibrary(name: "", isProgram: true)], rows: [
                MemoryPath(library: 1, distance: .max, offsets: [.min, .max, 0], now: .at(.max, [UInt8](repeating: 7, count: 64))), MemoryPath(library: 0, distance: 0, offsets: [1], now: .at(1, nil)), MemoryPath(library: 0, distance: 0, offsets: [1], now: .broken(step: 0))]))]
            + [.texts(MemoryTextsPage(number: 1, count: 0, rows: [])), .texts(MemoryTextsPage(number: .max, count: 1_000_000, rows: [MemoryText(address: .max - 1024, length: 1024, form: .utf16, now: .text([UInt8](repeating: 65, count: 1024))), MemoryText(address: 0, length: 1, form: .utf8, now: .noText), MemoryText(address: 0, length: 1, form: .utf8, now: .unreadable)]))]
            + [.asking, .takenBack, .paused(true), .paused(false), .holding(.max), .changed([.written(old: [1]), .otherBytes([2, 3]), .notConfirmed(now: [4]), .notConfirmed(now: nil)] + MemoryObstacle.allCases.map(MemoryChanged.notWritable))]
        let news: [LabNews] = [.progress(done: 1, all: .max), .scanDone(hits)] + LabStop.allCases.map { .scanStopped($0, limit: .max) }
            + MemoryMayChange.allCases.map(LabNews.mayChange) + MemoryObstacle.allCases.map { .letGo(id: .max, $0) }
            + [.mapProgress(MemoryMapProgress(done: 1, all: .max, pointers: 2)), .mapMade(MemoryMapMade(pointers: 1, size: .max, hasGaps: true, hasLoaded: false)),
               .mapMade(MemoryMapMade(pointers: 0, size: PointerMap.size(ofPairs: 0), hasGaps: false, hasLoaded: true))] + MemoryMapStop.allCases.map { .mapStopped($0, limit: .max) }
            + [.pathsProgress(MemoryPathsProgress(addresses: .max, paths: 5, share: 1000))] + MemoryPathsAsk.Why.allCases.map { .pathsAsk(MemoryPathsAsk(number: .max, why: $0, limit: 7, paths: 7)) }
            + [.pathsFound(MemoryPathsFound(count: 5, end: .cancelled, restAt: 0)), .pathsFound(MemoryPathsFound(count: 5, end: .paths, restAt: 1000))] + MemoryPathsFound.End.allCases.map { .pathsFound(MemoryPathsFound(count: 5, end: $0, missing: 2, changed: .max)) } + MemoryPathsStop.allCases.map { .pathsStopped($0, limit: .max) }
            + [.checkProgress(MemoryPathsCheckProgress(done: 5, all: 1 << 26, kept: 5)), .pathsChecked(MemoryPathsChecked(before: 1 << 26, kept: 0, missing: .max, changed: 2))] + MemoryPathsCheckStop.allCases.map { .checkStopped($0, limit: .max) }
            + [.textsProgress(MemoryTextsProgress(number: .max, done: .max, all: .max, texts: 1_000_000))] + MemoryTextsFound.End.allCases.map { .textsFound(MemoryTextsFound(number: 1, count: 5, end: $0, notRead: .max)) } + MemoryTextsStop.allCases.map { .textsStopped(number: 1, $0) }
        let open = LabSession.allCases.flatMap { session in
            LabReach.allCases.map { LabMessage.open(LabOpen(target: LabTarget(pid: -1, unique: .max, version: .max, path: "/ä"), asker: "ö", session: session, reach: $0)) }
        }
        let all: [LabMessage] = open + [.ask, .opened(pageSize: 16_384), .cancel(), .stop, .stopped] + calls.map { .call(.max, $0) } + replies.map { .reply(1, $0) }
            + news.map(LabMessage.news) + LabFailure.allCases.map(LabMessage.failed)
        var decoder = LabDecoder(longest: LabWire.longestReply), got: [LabMessage] = []
        for byte in all.flatMap(LabWire.frame) {
            decoder.push([byte])
            while let message = try decoder.next() { got.append(message) }
        }
        XCTAssertEqual(got, all)
        XCTAssertTrue(decoder.isEmpty)
    }

    func testALongNameOfWhoAsksIsCutAfterAWholeCharacter() throws {
        for (asker, want) in [(String(repeating: "x", count: 512), 512), (String(repeating: "x", count: 513), 512), (String(repeating: "x", count: 511) + "é", 511),
                              (String(repeating: "👩‍👩‍👧‍👧", count: 100), 500)] {
            let open = LabOpen(target: LabToolRig.target, asker: asker, session: .none, reach: .lab)
            XCTAssertEqual(open.asker.utf8.count, want)
            XCTAssertTrue(asker.hasPrefix(open.asker))
            var decoder = LabDecoder(longest: LabWire.longestCall)
            decoder.push(LabWire.frame(.open(open)))
            XCTAssertEqual(try decoder.next(), .open(open))
        }
    }

    func testFramesOverTheLimitsAreRefused() throws {
        func problem(_ bytes: [UInt8], _ longest: Int = LabWire.longestCall) -> StageDecoder.Problem? {
            var decoder = LabDecoder(longest: longest)
            decoder.push(bytes)
            do throws(StageDecoder.Problem) { _ = try decoder.next(); return nil } catch { return error }
        }
        let piece = LabPiece(address: 1, count: 1)
        XCTAssertEqual(problem(LabWire.frame(.call(1, .readMany(Array(repeating: piece, count: 1000))))), nil)
        XCTAssertEqual(problem(LabWire.frame(.call(1, .readMany(Array(repeating: piece, count: 1001))))), .payload)
        XCTAssertEqual(problem(LabWire.frame(.call(1, .readMany([])))), .payload)
        XCTAssertEqual(problem(LabWire.frame(.call(1, .readMany([LabPiece(address: 1, count: 1 << 20)])))), nil)
        XCTAssertEqual(problem(LabWire.frame(.call(1, .readMany([LabPiece(address: 1, count: 1 << 20), piece])))), .payload)
        XCTAssertEqual(problem(LabWire.frame(.call(1, .results(from: 0, count: 1001)))), .payload)
        XCTAssertEqual(problem(LabWire.frame(.call(1, .results(from: 0, count: 0)))), .payload)
        XCTAssertEqual(problem(LabWire.frame(.call(1, .scanNext(exact(String(repeating: "1", count: 65)))))), .payload)
        XCTAssertEqual(problem(LabWire.frame(.open(LabOpen(target: LabTarget(pid: 1, unique: 1, version: 1, path: "relative"), asker: "", session: .none, reach: .lab)))), .payload)
        XCTAssertEqual(problem(withUnsafeBytes(of: UInt32(LabWire.longestCall + 1).bigEndian) { Array($0) }), .length)
        XCTAssertEqual(problem([0, 0, 0, 2, LabWire.version + 1, 1]), .version)
        XCTAssertEqual(problem([0, 0, 0, 2, LabWire.version, 99]), .kind)
        XCTAssertEqual(problem([0, 0, 0, 3, LabWire.version, 1, 0]), .payload, "bytes after the end")
        let full = LabWire.frame(.reply(1, .pieces(Array(repeating: [UInt8](repeating: 7, count: 1048), count: 1000))))
        XCTAssertEqual(problem(full, LabWire.longestReply), nil, "the longest answer fits")
        XCTAssertLessThan(full.count, LabWire.longestReply)
    }

    func testALongAnswerGoesOutInPiecesAndWhole() throws {
        let ends = try XCTUnwrap(StagePipe.pair()), out = LabOutbox()
        defer { close(ends.prosper); close(ends.helper) }
        let long = LabMessage.reply(1, .pieces([[UInt8](repeating: 7, count: 1 << 20)]))
        XCTAssertTrue(out.send(long, to: ends.helper))
        XCTAssertFalse(out.isEmpty, "more than the pipe holds")
        XCTAssertTrue(out.send(.stopped, to: ends.helper))
        var decoder = LabDecoder(longest: LabWire.longestReply), got: [LabMessage] = []
        for _ in 0..<10_000 where got.count < 2 {
            if case .bytes(let bytes) = StagePipe.receive(ends.prosper) { decoder.push(bytes) }
            XCTAssertNotNil(out.push(to: ends.helper))
            while let message = try decoder.next() { got.append(message) }
        }
        XCTAssertEqual(got, [long, .stopped])
    }
}

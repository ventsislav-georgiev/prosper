import CCPoolKeeperCore
import Darwin
import Foundation
@testable import ProcessMemoryRestore
@testable import ProcessMemoryRestoreWire
@testable import ProsperAppStageCore
import XCTest

/// SIGPIPE as this program got it, in the rows that ask.
nonisolated(unsafe) private var brokenPipes: Int32 = 0

/// #3416: the frames, the pipes, the byte for Prosper, the proof and the hand-over of the port, each by itself.
final class ProcessMemoryRestoreWireTests: XCTestCase {
    // MARK: frames

    private func decoded<Word: MarkSpoken>(_ bytes: [UInt8], in pieces: [Int] = [], _: Word.Type = Word.self) throws -> [Word] {
        var decoder = MarkDecoder<Word>(), words: [Word] = [], from = 0
        for end in pieces + [bytes.count] {
            decoder.push(Array(bytes[from..<end]))
            from = end
            while let word = try decoder.next() { words.append(word) }
        }
        return words
    }

    private func check<Word: MarkSpoken>(_ words: [Word]) throws {
        for word in words {
            let frame = try XCTUnwrap(word.frame)
            XCTAssertLessThanOrEqual(frame.count - 4, Word.longest)
            XCTAssertEqual(try decoded(frame), [word])
            // Cut at each byte; a page at its first and last ones.
            for cut in 0...frame.count where frame.count < 1000 || cut < 40 || cut > frame.count - 40 { XCTAssertEqual(try decoded(frame, in: [cut]), [word], "cut at \(cut)") }
            // One byte more or less, and the length says so.
            for body in [Array(frame.dropFirst(4)) + [0], Array(frame.dropFirst(4).dropLast())] {
                XCTAssertThrowsError(try decoded(StageFrame.wrap(body), Word.self), "\(body.count) instead of \(frame.count - 4)")
            }
            var other = frame
            other[4] = MarkWire.version + 1
            XCTAssertThrowsError(try decoded(other, Word.self)) { XCTAssertEqual($0 as? StageDecoder.Problem, .version) }
        }
        XCTAssertEqual(try decoded(words.flatMap { $0.frame ?? [] }), words, "all behind one another")
    }

    func testEveryWordGoesThereAndBackAlsoCutAtEachByte() throws {
        try check(WireWords.tool)
        try check(WireWords.cleaner)
        XCTAssertEqual(try decoded(XCTUnwrap(MarkToolWord.note(1, [.threadHandler(thread: 4, ours: MadeUp.tool)]).frame)), [MarkToolWord.note(1, [.threadHandler(thread: 4, ours: nil)])], "a port means nothing there")
        XCTAssertEqual(Set(MarkRefusal.onWire.map(\.wireByte)), Set(1...29), "one byte each")
    }

    func testAnUnknownWordOrTheOthersOwnIsBroken() throws {
        for kind in UInt8.min...UInt8.max {
            for rest in [0, 1, 4, 5, 8] {
                let frame = StageFrame.wrap([MarkWire.version, kind] + Array(repeating: 1, count: rest))
                if !(1...9).contains(kind) { XCTAssertThrowsError(try decoded(frame, MarkToolWord.self), "\(kind)") }
                if !(33...42).contains(kind) { XCTAssertThrowsError(try decoded(frame, MarkCleanerWord.self), "\(kind)") }
            }
        }
        for word in WireWords.tool { XCTAssertThrowsError(try decoded(XCTUnwrap(word.frame), MarkCleanerWord.self)) }
        for word in WireWords.cleaner { XCTAssertThrowsError(try decoded(XCTUnwrap(word.frame), MarkToolWord.self)) }
        XCTAssertThrowsError(try decoded(MarkWire.ask, MarkCleanerWord.self), "asked once only")
        for byte: UInt8 in [0, 30, 255] { XCTAssertThrowsError(try decoded(StageFrame.wrap([1, 34, 0, 0, 0, 1, byte]), MarkCleanerWord.self)) }
        XCTAssertThrowsError(try decoded(StageFrame.wrap([1, 42, 4]), MarkCleanerWord.self))
    }

    /// Judged by what is said, before the rest is there or room is made for it.
    func testAPageOfCodeFitsAndNothingLarger() throws {
        XCTAssertEqual(MarkToolWord.note(1, [WireWords.page]).frame?.count, 4 + MarkWire.longestToCleaner)
        XCTAssertTrue(MarkWire.fits([WireWords.page]))
        XCTAssertFalse(MarkWire.fits([WireWords.page, .step(thread: 1)]))
        XCTAssertFalse(MarkWire.fits([.code(at: 0, ours: Array(repeating: 0, count: MarkLimits.mostCode + 4))]))
        XCTAssertFalse(MarkWire.fits(Array(repeating: .step(thread: 1), count: 70_000)))
        XCTAssertFalse(MarkWire.fits([.newThreads(slot: MarkSlotPlace(.stop, 256), ours: .off)]))
        XCTAssertFalse(MarkWire.fits([.newThreads(slot: MarkSlotPlace(.stop, -1), ours: .off)]))
        func problem<Word: MarkSpoken>(_ bytes: [UInt8], _: Word.Type) -> StageDecoder.Problem? {
            do { _ = try decoded(bytes, Word.self) } catch { return error as? StageDecoder.Problem }
            return nil
        }
        XCTAssertEqual(problem(MarkWire.bytes(UInt32(MarkWire.longestToCleaner + 1)), MarkToolWord.self), .length)
        XCTAssertEqual(problem(MarkWire.bytes(UInt32(MarkWire.longestToCleaner)), MarkToolWord.self), nil)
        XCTAssertEqual(problem(MarkWire.bytes(UInt32(11)), MarkCleanerWord.self), .length)
        XCTAssertEqual(problem(MarkWire.bytes(UInt32.max), MarkCleanerWord.self), .length)
        XCTAssertEqual(problem(MarkWire.bytes(UInt32(1)), MarkToolWord.self), .length)
        XCTAssertEqual(problem(StageFrame.wrap([1, 2, 0, 0, 0, 1, 0xFF, 0xFF, 5]), MarkToolWord.self), .payload, "65,535 marks")
        XCTAssertEqual(problem(StageFrame.wrap([1, 2, 0, 0, 0, 1, 0, 1, 1] + Array(repeating: 0, count: 8) + [0xFF, 0xFF, 0xFF, 0xFF]), MarkToolWord.self), .payload, "4 GB of code")
    }

    /// Nothing of the target goes out: a word, a number of ours, a reason or the id of a thread.
    func testNoAnswerCarriesBytesRegistersOrAddresses() throws {
        func index(_ word: MarkCleanerWord) -> Int {   // a new word does not compile without a line here
            switch word {
            case .ready: 0
            case .refused: 1
            case .noted: 2
            case .reopened: 3
            case .dropped: 4
            case .stillThere: 5
            case .areYouThere: 6
            case .newThread: 7
            case .goAhead: 8
            case .left: 9
            }
        }
        XCTAssertEqual(Set(WireWords.cleaner.map(index)), Set(0...9))
        for word in WireWords.cleaner {
            var held: [Any] = []
            for child in Mirror(reflecting: word).children {
                let inner = Mirror(reflecting: child.value)
                held += inner.displayStyle == .tuple ? inner.children.map(\.value) : [child.value]
            }
            for value in held {
                let isPlain = value is UInt32 || value is MarkRefusal || value is MarkReport.Code || (value is UInt64 && index(word) == 7)
                XCTAssertTrue(isPlain, "\(word): \(type(of: value))")
            }
            XCTAssertLessThanOrEqual(try XCTUnwrap(word.frame).count, 4 + 10)
        }
        XCTAssertEqual(MarkCleanerWord.refused(1, .failed(.refused(0x1234_5678))).frame, MarkCleanerWord.refused(1, .failed(.refused(0))).frame, "nor the kernel's own number")
    }

    // MARK: damaged streams

    private func damage(_ stream: inout [UInt8], _ dice: inout MadeUpDice) {
        for _ in 0..<Int.random(in: 1...3, using: &dice) {
            guard !stream.isEmpty else { return stream.append(UInt8.random(in: 0...255, using: &dice)) }
            // Mostly where it hurts: in the head of the first frame.
            let at = Bool.random(using: &dice) ? Int.random(in: 0..<stream.count, using: &dice) : Int.random(in: 0..<min(12, stream.count), using: &dice)
            switch Int.random(in: 0..<5, using: &dice) {
            case 0: stream[at] ^= 1 << UInt8.random(in: 0..<8, using: &dice)
            case 1: stream[at] = UInt8.random(in: 0...255, using: &dice)
            case 2: stream.remove(at: at)
            case 3: stream.insert(UInt8.random(in: 0...255, using: &dice), at: at)
            default: stream.removeSubrange(at...)
            }
        }
    }

    private func push<Word: MarkSpoken>(_ stream: [UInt8], _ dice: inout MadeUpDice, _: Word.Type) -> (words: Int, isBroken: Bool) {
        var decoder = MarkDecoder<Word>(), rest = stream[...], words = 0
        while !rest.isEmpty {
            let count = Int.random(in: 1...rest.count, using: &dice)
            decoder.push(Array(rest.prefix(count)))
            rest = rest.dropFirst(count)
            do {
                while let word = try decoder.next() {
                    words += 1
                    XCTAssertTrue(word.frame.map { $0.count - 4 <= Word.longest } ?? false)
                }
            } catch {
                XCTAssertThrowsError(try decoder.next(), "it stays broken")
                XCTAssertTrue(decoder.isEmpty)
                return (words, true)
            }
        }
        XCTAssertLessThanOrEqual(words * 6, stream.count)
        return (words, false)
    }

    func testFiveThousandDamagedStreams() throws {
        var dice = MadeUpDice(state: 3416), broken = 0, whole = 0
        for round in 0..<5000 {
            var stream: [UInt8] = []
            for _ in 0..<Int.random(in: 1...4, using: &dice) {
                let isPage = round % 50 == 0
                if round % 2 == 0 {
                    stream += (isPage ? WireWords.tool[3] : WireWords.tool.filter { $0 != WireWords.tool[3] }.randomElement(using: &dice))?.frame ?? []
                } else { stream += WireWords.cleaner.randomElement(using: &dice)?.frame ?? [] }
            }
            damage(&stream, &dice)
            let got = round % 2 == 0 ? push(stream, &dice, MarkToolWord.self) : push(stream, &dice, MarkCleanerWord.self)
            if got.isBroken { broken += 1 } else { whole += 1 }
        }
        XCTAssertGreaterThan(broken, 1000)
        XCTAssertGreaterThan(whole, 100)
    }

    // MARK: the pipe

    private func pipes() throws -> (MarkPipe, MarkPipe) {
        let ends = try XCTUnwrap(StagePipe.pair())
        return (MarkPipe(owning: ends.prosper), MarkPipe(owning: ends.helper))
    }

    /// With a handler of its own in place of whatever this program does with the signal.
    private func countingSignals(_ body: () throws -> Void) rethrows -> Int32 {
        brokenPipes = 0
        let old = signal(SIGPIPE) { _ in brokenPipes += 1 }
        defer { signal(SIGPIPE, old) }
        try body()
        return brokenPipes
    }

    func testAWriteHasAnEndAndIsWhole() throws {
        let (a, b) = try pipes()
        XCTAssertFalse(b.hasNews(within: 0))
        XCTAssertEqual(b.receive(), .nothing)
        // More than fits at once: the rest goes while the other side reads.
        let much = (0..<400_000).map { UInt8(truncatingIfNeeded: $0 / 3) }, isWritten = WireCount(), done = expectation(description: "written")
        nonisolated(unsafe) let writer = a
        DispatchQueue.global().async {
            isWritten.now = writer.write(much, within: 60_000) ? 1 : 2
            done.fulfill()
        }
        var got: [UInt8] = []
        while got.count < much.count, b.hasNews(within: 60_000), case .bytes(let more) = b.receive() { got += more }
        wait(for: [done], timeout: 60)
        XCTAssertEqual(isWritten.now, 1)
        XCTAssertTrue(got == much)
        // Nobody reads.
        XCTAssertFalse(a.write(much, within: 20))
        XCTAssertEqual(a.failure, .stuck)
        while case .bytes = b.receive() {}
        XCTAssertFalse(a.write([1], within: 20), "a part of a frame is out")
        XCTAssertEqual(b.receive(), .nothing)
        a.close()
        XCTAssertTrue(b.hasNews(within: 60_000))
        XCTAssertEqual(b.receive(), .end)
    }

    /// D4, and that neither end goes to a child by itself.
    func testAWriteToADeadEndIsAnErrorAndNeverASignal() throws {
        let (a, b) = try pipes()
        for pipe in [a, b] { XCTAssertEqual(fcntl(pipe.fd, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC) }
        b.close()
        XCTAssertEqual(countingSignals { XCTAssertFalse(a.write([1, 2, 3], within: 60_000)) }, 0)
        XCTAssertEqual(a.failure, .closed)
        let ends = try XCTUnwrap(MarkFate.pipe()), writer = try XCTUnwrap(MarkFateWriter(owning: ends.cleaner))
        XCTAssertTrue(writer.tell(.notAllBack))
        close(ends.prosper)
        XCTAssertEqual(countingSignals { XCTAssertFalse(writer.tell(.allBack)) }, 0, "Prosper is dead")
    }

    // MARK: Prosper's byte

    func testTheLastByteBeforeTheEndChoosesTheText() throws {
        let rows: [([UInt8], MarkFate)] = [
            ([], .unknown), ([0], .told(.nothingToDo)), ([1], .told(.allBack)), ([2], .told(.someForeign)), ([3], .told(.notAllBack)), ([3, 1], .told(.allBack)),
            ([4], .unknown), ([255], .unknown), ([1, 9], .unknown), (Array(repeating: 0, count: 1000) + [2], .told(.someForeign)),
        ]
        for (bytes, fate) in rows {
            let ends = try XCTUnwrap(MarkFate.pipe()), reader = MarkFateReader(owning: ends.prosper)
            if !bytes.isEmpty { XCTAssertEqual(Darwin.write(ends.cleaner, bytes, bytes.count), bytes.count) }
            for _ in 0..<10 { reader.read() }
            XCTAssertEqual(reader.fate, fate, "\(bytes.suffix(3))")
            XCTAssertFalse(reader.isEnded)
            close(ends.cleaner)
            reader.read()
            XCTAssertTrue(reader.isEnded)
            XCTAssertEqual(reader.fate, fate)
        }
        for code in [MarkReport.Code.nothingToDo, .allBack, .someForeign, .notAllBack] {
            let ends = try XCTUnwrap(MarkFate.pipe()), reader = MarkFateReader(owning: ends.prosper)
            XCTAssertTrue(try XCTUnwrap(MarkFateWriter(owning: ends.cleaner)).tell(code))
            reader.read()
            XCTAssertEqual(reader.fate, .told(code))
        }
    }

    func testNothingCanBeSentTheOtherWay() throws {
        let ends = try XCTUnwrap(MarkFate.pipe())
        for end in [ends.prosper, ends.cleaner] { XCTAssertEqual(fcntl(end, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC) }
        var byte: UInt8 = 1
        let (count, why) = (Darwin.write(ends.prosper, &byte, 1), errno)
        XCTAssertEqual(count, -1)
        XCTAssertEqual(why, EBADF)
        XCTAssertTrue(MarkFateWriter(owning: ends.prosper) == nil, "the end that reads")
        XCTAssertTrue(MarkFateWriter(owning: -1) == nil)
        let pair = try XCTUnwrap(StagePipe.pair())
        XCTAssertTrue(MarkFateWriter(owning: pair.prosper) == nil, "one that goes both ways")
        close(pair.helper)
        close(ends.cleaner)
    }

    // MARK: the proof

    /// The clean-up process looks at the tool: nothing is asked for, said or read.
    func testAToolThatIsNotProvenHearsNothing() throws {
        let version = WirePeer.version
        XCTAssertNotEqual(version, 0)
        let rows: [(String, StagePeer, (inout StagePeer) -> Void, MarkUnproven)] = [
            ("identifier", WirePeer.right("org.example.other"), { _ in }, .foreign),
            ("user", WirePeer.right(), { $0.user = { _ in getuid() + 1 } }, .foreign),
            ("team", WirePeer.right(), { $0.team = { "OTHER12345" } }, .foreign),
            ("no team", WirePeer.right(), { $0.team = { nil } }, .foreign),
            ("not our parent", WirePeer.right(), { $0.pid = { getppid() } }, .foreign),
            ("the parent's pid is used again", WirePeer.right(), { $0.starter = { WirePeer.start(version &- 1) } }, .foreign),
            ("an old macOS", WirePeer.right(), { $0.starter = { WirePeer.start(0) } }, .oldMacOS),
            ("the parent ended meanwhile", WirePeer.right(), { let calls = WireCount(); $0.pid = { calls.next() < 3 ? getpid() : 1 } }, .changed),
            ("the parent became another program meanwhile", WirePeer.right(), { let calls = WireCount(); $0.token = {
                let token = PortKeeper.systemPeerToken($0)
                return calls.next() == 1 ? token : WirePeer.changed(token, value: 7)
            } }, .changed),
        ]
        for (what, peer, change, why) in rows {
            let pair = try WiredPair(forCleaner: change, cleanersPeer: peer)
            defer { pair.close() }
            pair.start()
            XCTAssertEqual(pair.cleanerEnd.end, .unproven(why), what)
            XCTAssertFalse(pair.toolPipe.hasNews(within: 0), what)
            XCTAssertEqual(pair.ports.questions, [], what)
            pair.raw([1, 2, 3], from: pair.toolPipe)
            pair.cleanerEnd.read()
            pair.cleanerEnd.tick()
            XCTAssertFalse(pair.cleanerEnd.send(.ready), what)
            XCTAssertEqual(pair.cleanerPipe.receive(), .bytes([1, 2, 3]), "\(what): not read")
            XCTAssertFalse(pair.toolPipe.hasNews(within: 0), what)
            pair.prosper.read()
            XCTAssertEqual(pair.prosper.fate, .unknown, what)
        }
        let pair = try WiredPair()
        defer { pair.close() }
        pair.raw([7], from: pair.toolPipe)
        pair.start()
        XCTAssertEqual(pair.cleanerEnd.end, .unproven(.foreign), "something in the pipe before")
        XCTAssertEqual(pair.cleanerPipe.receive(), .bytes([7]))
    }

    /// The tool looks at the clean-up process: no port and no word.
    func testACleanerThatIsNotProvenGetsNoPort() throws {
        let rows: [(String, StagePeer, (inout StagePeer) -> Void, [UInt8], MarkUnproven)] = [
            ("identifier", WirePeer.right("org.example.other"), { _ in }, MarkWire.ask, .foreign),
            ("user", WirePeer.right(), { $0.user = { _ in getuid() + 1 } }, MarkWire.ask, .foreign),
            ("team", WirePeer.right(), { $0.team = { "OTHER12345" } }, MarkWire.ask, .foreign),
            ("another pid", WirePeer.right(), { $0.pid = { getppid() } }, MarkWire.ask, .foreign),
            ("another start meanwhile", WirePeer.right(), { let calls = WireCount(); $0.token = {
                let token = PortKeeper.systemPeerToken($0)
                return calls.next() == 1 ? token : WirePeer.changed(token, value: 7)
            } }, MarkWire.ask, .changed),
            ("another first word", WirePeer.right(), { _ in }, MarkCleanerWord.goAhead.frame ?? [], .foreign),
            ("more behind it", WirePeer.right(), { _ in }, MarkWire.ask + [0], .foreign),
            ("a later version", WirePeer.right(), { _ in }, StageFrame.wrap([MarkWire.version + 1, 32]), .foreign),
        ]
        for (what, peer, change, first, why) in rows {
            let pair = try WiredPair(forTool: change, toolsPeer: peer)
            defer { pair.close() }
            XCTAssertTrue(pair.giver.lay() && pair.giver.started())
            XCTAssertTrue(pair.ports.ask())
            pair.raw(first, from: pair.cleanerPipe)
            XCTAssertFalse(pair.toolEnd.send(.leave), "\(what): not proven yet")
            pair.toolEnd.read()
            XCTAssertEqual(pair.toolEnd.end, .unproven(why), what)
            XCTAssertEqual(pair.ports.given, [], what)
            XCTAssertEqual(pair.ports.dropped, [MadeUpPorts.service], what)
            XCTAssertEqual(pair.endsOfCleaner, 1, what)
            XCTAssertEqual(pair.tool.phase, .new, what)
            XCTAssertFalse(pair.toolEnd.send(.leave), what)
        }
    }

    // MARK: the hand-over of the port

    private func proven() throws -> (StageProven, Data, MarkPipe, MarkPipe) {
        let (a, b) = try pipes()
        return (try XCTUnwrap(WirePeer.right().prove(a.fd)), try XCTUnwrap(PortKeeper.systemPeerToken(a.fd)), a, b)
    }

    func testThePortIsGivenOnceAndNeverLiesInTheSlot() throws {
        let (who, token, a, b) = try proven(), ports = MadeUpPorts(), giver = MarkPortGiver(control: MadeUpPorts.control, ports: ports)
        defer { a.close(); b.close() }
        XCTAssertTrue(giver.lay())
        XCTAssertEqual(ports.slots, [MadeUpPorts.service])
        XCTAssertTrue(giver.started())
        ports.questions = [token]
        XCTAssertTrue(giver.give(to: who))
        XCTAssertEqual(giver.step, .given)
        XCTAssertEqual(ports.slots, [MadeUpPorts.service, 0], "S2")
        XCTAssertEqual(ports.given, [MadeUpPorts.control])
        XCTAssertEqual(ports.dropped, [MadeUpPorts.service])
        giver.stop()
        XCTAssertEqual(giver.step, .given)
        ports.questions = [token]
        XCTAssertFalse(giver.give(to: who), "a second time")
        XCTAssertEqual(ports.given, [MadeUpPorts.control])
    }

    func testEveryOtherOrderOfTheToolsSideIsBroken() throws {
        let (who, token, a, b) = try proven(), other = try XCTUnwrap(WirePeer.changed(token, value: 7))
        defer { a.close(); b.close() }
        typealias Row = (String, (MadeUpPorts) -> Void, (MarkPortGiver) -> Bool)
        let rows: [Row] = [
            ("started without a slot", { _ in }, { $0.started() }),
            ("a question before the start", { $0.questions = [token] }, { $0.give(to: who) }),
            ("a question while the slot is full", { $0.questions = [token] }, { $0.lay() && $0.give(to: who) }),
            ("laid twice", { _ in }, { $0.lay() && $0.lay() }),
            ("started twice", { _ in }, { $0.lay() && $0.started() && $0.started() }),
            ("no question", { _ in }, { $0.lay() && $0.started() && $0.give(to: who) }),
            ("a stranger's question", { $0.questions = [other] }, { $0.lay() && $0.started() && $0.give(to: who) }),
            ("two questions", { $0.questions = [token, token] }, { $0.lay() && $0.started() && $0.give(to: who) }),
            ("an answer that does not go", { ($0.questions, $0.canAnswer) = ([token], false) }, { $0.lay() && $0.started() && $0.give(to: who) }),
            ("no service port", { $0.made = 0 }, { $0.lay() }),
            ("the control port as the service port", { $0.made = MadeUpPorts.control }, { $0.lay() }),
            ("a slot that cannot be filled", { $0.isSlotSettable = { $0 == 0 } }, { $0.lay() }),
            ("a slot that cannot be cleared", { $0.isSlotSettable = { $0 != 0 } }, { $0.lay() && $0.started() }),
            ("stopped", { $0.questions = [token] }, { let isLaid = $0.lay() && $0.started(); $0.stop(); return isLaid && $0.give(to: who) }),
        ]
        for (what, prepare, steps) in rows {
            let ports = MadeUpPorts(), giver = MarkPortGiver(control: MadeUpPorts.control, ports: ports)
            prepare(ports)
            XCTAssertFalse(steps(giver), what)
            XCTAssertEqual(giver.step, .broken, what)
            XCTAssertEqual(ports.given, [], what)
            XCTAssertFalse(ports.slots.contains(MadeUpPorts.control), what)
            XCTAssertFalse(ports.dropped.contains(MadeUpPorts.control), what)
            XCTAssertLessThanOrEqual(ports.dropped.count, 1, what)
            if ports.isSlotSettable(0) { XCTAssertEqual(ports.slots.last ?? 0, 0, what) }
            if ports.slots.contains(MadeUpPorts.service) { XCTAssertEqual(ports.dropped, [MadeUpPorts.service], what) }
            ports.questions = [token]
            XCTAssertFalse(giver.lay() || giver.started() || giver.give(to: who), "\(what): never anew")
        }
    }

    func testEveryOtherOrderOfTheCleanersSideIsBroken() throws {
        let right = MarkIdentity(pid: 7, version: 3), port = MadeUpPorts.control
        typealias Row = (String, (MadeUpPorts) -> Void, (MarkPortTaker) -> MarkPortTaker.Take, MarkPortTaker.Take, [UInt32])
        let rows: [Row] = [
            ("right", { $0.answers = [port] }, { _ = $0.ask(); return $0.take(right) }, .right(port), []),
            ("a port nobody asked for", { $0.answers = [port] }, { $0.take(right) }, .broken, []),
            ("asked twice", { $0.answers = [port] }, { _ = $0.ask(); XCTAssertFalse($0.ask()); return $0.take(right) }, .broken, []),
            ("nobody to ask", { ($0.answers, $0.asker) = ([port], { nil }) }, { XCTAssertFalse($0.ask()); return $0.take(right) }, .broken, []),
            ("the word before the port", { _ in }, { _ = $0.ask(); return $0.take(right) }, .broken, []),
            ("an answer without a port", { $0.answers = [0] }, { _ = $0.ask(); return $0.take(right) }, .broken, []),
            ("two answers", { $0.answers = [port, 5] }, { _ = $0.ask(); return $0.take(right) }, .broken, [port, 5]),
            ("a second word", { $0.answers = [port] }, { _ = $0.ask(); _ = $0.take(right); return $0.take(right) }, .broken, []),
            ("another pid", { $0.answers = [port] }, { _ = $0.ask(); return $0.take(MarkIdentity(pid: 8, version: 3)) }, .wrongTarget, [port]),
            ("another version", { $0.answers = [port] }, { _ = $0.ask(); return $0.take(MarkIdentity(pid: 7, version: 4)) }, .wrongTarget, [port]),
            ("a dead port", { ($0.answers, $0.owner) = ([port], nil) }, { _ = $0.ask(); return $0.take(right) }, .wrongTarget, [port]),
        ]
        for (what, prepare, steps, want, returned) in rows {
            let ports = MadeUpPorts(), taker = MarkPortTaker(ports: ports)
            ports.asker = { Data([1]) }
            prepare(ports)
            XCTAssertEqual(steps(taker), want, what)
            XCTAssertEqual(ports.returned, returned, what)
            XCTAssertEqual(taker.step, want == .right(port) ? .taken : .broken, what)
            XCTAssertEqual(taker.take(right), .broken, "\(what): never anew")
        }
    }
}

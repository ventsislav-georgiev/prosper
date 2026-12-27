import Darwin
import Foundation
import ProsperAppBlock
import ProsperAppStageCore
import XCTest

/// #3061: Prosper's side of the helper: one at a time, one error, no eager second try, late words ignored. The helper is
/// a stand-in here, but for the last rows, which start the real program with its made-up display.
final class StageClientTests: XCTestCase {
    /// Stands for every helper the client starts; the test speaks for them.
    private final class Helpers: @unchecked Sendable {
        final class One: @unchecked Sendable {
            let pipe: Int32
            private let lock = NSLock(), onExit: @Sendable (Int32) -> Void
            private var decoder = StageDecoder(), isOver = false, hits = 0
            var ignoresEnd = false
            init(pipe: Int32, onExit: @escaping @Sendable (Int32) -> Void) { (self.pipe, self.onExit) = (pipe, onExit) }
            var endings: Int { lock.withLock { hits } }
            func say(_ m: StageMessage) { XCTAssertTrue(StagePipe.send(m, to: pipe)) }
            func exit(_ code: Int32 = 0) {
                let first = lock.withLock { defer { isOver = true }; return !isOver }
                if first { close(pipe); onExit(code) }
            }
            func end() {
                lock.withLock { hits += 1 }
                if !ignoresEnd { exit(137) }
            }
            /// Everything Prosper has said so far.
            func heard() -> [StageMessage] {
                if case .bytes(let b) = StagePipe.receive(pipe) { decoder.push(b) }
                var all: [StageMessage] = []
                while let m = try? decoder.next() { all.append(m) }
                return all
            }
        }
        private let lock = NSLock()
        private var all: [One] = []
        var refuses = false, ignoreEnd = false
        var count: Int { lock.withLock { all.count } }
        var last: One? { lock.withLock { all.last } }
        var spawner: StageSpawner {
            { pipe, onExit in
                let copy = dup(pipe)
                guard !self.refuses, copy >= 0 else { close(copy); return nil }
                StagePipe.prepare(copy)
                let one = One(pipe: copy, onExit: onExit)
                one.ignoresEnd = self.ignoreEnd
                self.lock.withLock { self.all.append(one) }
                return StageChild(end: { one.end() })
            }
        }
    }

    private final class Kept<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ v: T) { value = v }
        var now: T { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
        func change(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private let shown = StageReady(display: 77, width: 1440, height: 900)
    private let clock = Kept(1000.0), gone = Kept<[String]>([])

    private func client(_ helpers: Helpers, team: String? = "TEAM123456", _ change: (inout StageClientLimits) -> Void = { _ in }) -> StageClient {
        var limits = StageClientLimits()
        (limits.leave, limits.hard) = (0.3, 0.3)
        change(&limits)
        return StageClient(serial: 9, spawner: helpers.spawner, limits: limits, team: { team }, now: { [clock] in clock.now },
                           onGone: { [gone] reason in gone.change { $0.append(reason) } })
    }

    private func start(_ c: StageClient, _ asker: StageAsker = .agent) -> Task<Result<StageReady, StageTrouble>, Never> {
        Task {
            do { return .success(try await c.start(by: asker)) } catch { return .failure(error as? StageTrouble ?? .stuck) }
        }
    }

    /// Waits up to 5 s.
    private func until(_ what: String, line: UInt = #line, _ holds: () -> Bool) async {
        for _ in 0..<1000 {
            if holds() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("not in 5 s: \(what)", line: line)
    }

    /// The next helper of `c`, asked for by `asker`; nil after a failed wait.
    private func helper(_ helpers: Helpers, after n: Int, line: UInt = #line) async throws -> Helpers.One {
        await until("helper \(n + 1)", line: line) { helpers.count > n }
        return try XCTUnwrap(helpers.last)
    }

    func testStartSaysHelloAndGivesTheDisplay() async throws {
        let helpers = Helpers(), c = client(helpers), task = start(c)
        let one = try await helper(helpers, after: 0)
        var heard: [StageMessage] = []
        await until("hello") { heard += one.heard(); return !heard.isEmpty }
        XCTAssertEqual(heard, [.hello(serial: 9)])
        one.say(.ready(shown))
        let got = await task.value
        XCTAssertEqual(got, .success(shown))
        let again = await start(c).value
        XCTAssertEqual(again, .success(shown), "the same display")
        XCTAssertEqual(helpers.count, 1)

        async let stopped: Void = c.stop()
        await until("stop") { one.heard() == [.stop] }
        one.say(.stopped)
        one.exit()
        await stopped
        XCTAssertEqual(one.endings, 0, "it left by itself")
        XCTAssertEqual(gone.now, [])
    }

    func testTwoStartsAtOnceGiveOneHelper() async throws {
        let helpers = Helpers(), c = client(helpers), a = start(c), b = start(c, .person)
        let one = try await helper(helpers, after: 0)
        try await Task.sleep(for: .milliseconds(50))
        one.say(.ready(shown))
        let first = await a.value, second = await b.value
        XCTAssertEqual([first, second], [.success(shown), .success(shown)])
        XCTAssertEqual(helpers.count, 1)
    }

    func testALateReadyAfterAStopIsIgnored() async throws {
        let helpers = Helpers(), c = client(helpers) { $0.leave = 5 }, task = start(c)
        let one = try await helper(helpers, after: 0)
        async let stopped: Void = c.stop()
        let got = await task.value
        XCTAssertEqual(got, .failure(.stopped), "at once, before the helper has ended")
        one.say(.ready(shown))
        try await Task.sleep(for: .milliseconds(50))
        let next = start(c)   // waits for the last one's end
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(helpers.count, 1, "never two")
        one.exit()
        await stopped
        let two = try await helper(helpers, after: 1)
        two.say(.ready(StageReady(display: 78, width: 1440, height: 900)))
        let fresh = await next.value
        XCTAssertEqual(fresh, .success(StageReady(display: 78, width: 1440, height: 900)), "not the late one, and a stop is no failure")
        two.exit()
    }

    func testAHelperThatEndsBeforeReadyIsOneErrorAndNoEagerSecondTry() async throws {
        let helpers = Helpers(), c = client(helpers), a = start(c), b = start(c)
        try await helper(helpers, after: 0).exit(3)
        let first = await a.value, second = await b.value
        XCTAssertEqual(first, .failure(.ended))
        XCTAssertTrue(second == .failure(.ended) || second == .failure(.tooSoon))
        await c.stop()
        clock.now += 9.9
        let soon = await start(c).value
        XCTAssertEqual(soon, .failure(.tooSoon))
        XCTAssertEqual(helpers.count, 1)
        clock.now += 0.2
        let later = start(c)
        try await helper(helpers, after: 1).say(.ready(shown))
        let got = await later.value
        XCTAssertEqual(got, .success(shown))
        helpers.last?.exit()
    }

    func testAfterThreeInARowOnlyAPersonGetsAnotherTry() async throws {
        let helpers = Helpers(), c = client(helpers)
        for n in 0..<3 {
            let task = start(c)
            try await helper(helpers, after: n).exit(5)
            let got = await task.value
            XCTAssertEqual(got, .failure(.ended))
            await c.stop()   // waits for its end; a stop after a failure forgives nothing
            clock.now += 11
        }
        let off = await start(c).value
        XCTAssertEqual(off, .failure(.off))
        XCTAssertEqual(helpers.count, 3)

        let person = start(c, .person)
        let one = try await helper(helpers, after: 3)
        one.say(.ready(shown))
        let got = await person.value
        XCTAssertEqual(got, .success(shown))
        async let stopped: Void = c.stop()
        await until("stop") { one.heard().contains(.stop) }
        one.exit()
        await stopped
        let agent = start(c)
        try await helper(helpers, after: 4).say(.ready(shown))
        let again = await agent.value
        XCTAssertEqual(again, .success(shown), "a display that was there and stopped in order makes good")
        helpers.last?.exit()
    }

    func testTheHelpersOwnReasonIsTheErrorAlsoWhenItsEndComesFirst() async throws {
        let helpers = Helpers(), c = client(helpers), task = start(c)
        let one = try await helper(helpers, after: 0)
        one.say(.failed("macOS made none."))
        one.exit(5)
        let got = await task.value
        XCTAssertEqual(got, .failure(.failed("macOS made none.")))
    }

    func testNoDisplayInTimeEndsTheHelper() async throws {
        XCTAssertEqual(StageClientLimits().start, 5)
        let helpers = Helpers(), c = client(helpers) { $0.start = 0.1 }, task = start(c)
        let one = try await helper(helpers, after: 0)
        let got = await task.value
        XCTAssertEqual(got, .failure(.noDisplay))
        await until("its hard end") { one.endings == 1 }
    }

    func testAHelperGoneHardIsSaidOnceAndNotStartedAgain() async throws {
        let helpers = Helpers(), c = client(helpers), task = start(c)
        let one = try await helper(helpers, after: 0)
        one.say(.ready(shown))
        _ = await task.value
        one.exit(139)
        await until("onGone") { !self.gone.now.isEmpty }
        await c.stop()
        XCTAssertEqual(gone.now, ["The helper for app blocks ended."])
        XCTAssertEqual(helpers.count, 1)
        let soon = await start(c).value
        XCTAssertEqual(soon, .failure(.tooSoon))
    }

    func testAStopTheHelperIgnoresEndsItHard() async throws {
        let helpers = Helpers(), c = client(helpers), task = start(c)
        let one = try await helper(helpers, after: 0)
        one.say(.ready(shown))
        _ = await task.value
        await c.stop()
        XCTAssertEqual(one.endings, 1)
    }

    func testAHelperThatCannotBeEndedBlocksTheNextUntilItIsGone() async throws {
        let helpers = Helpers()
        helpers.ignoreEnd = true
        let c = client(helpers) { ($0.leave, $0.hard) = (0.05, 0.2) }, task = start(c)
        let one = try await helper(helpers, after: 0)
        one.say(.ready(shown))
        _ = await task.value
        await c.stop()   // comes back all the same
        let blocked = await start(c, .person).value
        XCTAssertEqual(blocked, .failure(.stuck))
        XCTAssertEqual(helpers.count, 1)
        one.exit(137)
        try await Task.sleep(for: .milliseconds(50))
        let next = start(c)
        try await helper(helpers, after: 1).say(.ready(shown))
        let got = await next.value
        XCTAssertEqual(got, .success(shown))
        helpers.last?.exit()
    }

    func testRubbishFromTheHelperEndsIt() async throws {
        let helpers = Helpers(), c = client(helpers) { $0.leave = 60 }, task = start(c)
        let one = try await helper(helpers, after: 0)
        XCTAssertEqual(Darwin.send(one.pipe, [0, 0, 0, 0], 4, 0), 4)
        let got = await task.value
        XCTAssertEqual(got, .failure(.ended))
        await until("its hard end") { one.endings == 1 }
    }

    func testAnUnsignedProsperStartsNothing() async {
        let helpers = Helpers(), c = client(helpers, team: nil)
        let got = await start(c, .person).value
        XCTAssertEqual(got, .failure(.notSigned))
        XCTAssertEqual(helpers.count, 0)
    }

    func testAProgramThatDoesNotStartIsAFailure() async {
        let helpers = Helpers()
        helpers.refuses = true
        let c = client(helpers)
        let got = await start(c).value, soon = await start(c).value
        XCTAssertEqual([got, soon], [.failure(.notStarted), .failure(.tooSoon)])
    }

    func testDroppingTheClientClosesThePipe() async throws {
        let helpers = Helpers()
        var c: StageClient? = client(helpers)
        let task = start(try XCTUnwrap(c))
        let one = try await helper(helpers, after: 0)
        one.say(.ready(shown))
        _ = await task.value
        c = nil
        XCTAssertNil(c)
        await until("the end of the pipe") {
            while case .bytes = StagePipe.receive(one.pipe) {}
            return StagePipe.receive(one.pipe) == .end
        }
        one.exit()
    }

    // MARK: The real program, with its made-up display

    private func program(_ arguments: [String]) throws -> StageSpawner {
        let url = Bundle(for: StageClientTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ProsperAppStage")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url.path), "no ProsperAppStage in the build folder")
        return StageProcess.spawner(executable: url.path, arguments: arguments)
    }

    func testTheRealProgramStartsStopsAndStartsAgain() async throws {
        let seen = gone
        let c = StageClient(serial: 9, spawner: try program(["--fake-display", "--any-parent"]), team: { "TEAM123456" }, onGone: { r in seen.change { $0.append(r) } })
        for _ in 0..<2 {
            let got = await start(c).value
            XCTAssertEqual(got, .success(shown))
            await c.stop()
        }
        XCTAssertEqual(gone.now, [])
    }

    /// This test program is not signed as Prosper, so the shipped proof turns it away.
    func testTheRealProgramRefusesAForeignParent() throws {
        let ends = try XCTUnwrap(StagePipe.pair())
        defer { close(ends.prosper) }
        let code = Kept<Int32?>(nil), ended = expectation(description: "its end")
        let child = try program(["--fake-display"])(ends.helper) { code.now = $0; ended.fulfill() }
        close(ends.helper)
        XCTAssertTrue(child != nil, "started")
        _ = StagePipe.send(.hello(serial: 9), to: ends.prosper)
        wait(for: [ended], timeout: 10)
        XCTAssertEqual(code.now, StageExit.foreign.rawValue)
        XCTAssertEqual(StagePipe.receive(ends.prosper), .end, "not a word")
    }

    func testTheRealProgramEndsWithItsParentsPipeAndRefusesUnknownWords() throws {
        for (arguments, want) in [(["--fake-display", "--any-parent"], StageExit.done), (["--fake-display", "--other"], .usage)] {
            let ends = try XCTUnwrap(StagePipe.pair())
            let code = Kept<Int32?>(nil), ended = expectation(description: "its end")
            let child = try program(arguments)(ends.helper) { code.now = $0; ended.fulfill() }
            close(ends.helper)
            XCTAssertTrue(child != nil, "started")
            close(ends.prosper)
            wait(for: [ended], timeout: 10)
            XCTAssertEqual(code.now, want.rawValue, "\(arguments)")
        }
    }

    func testNoTestStartsItWithARealDisplay() throws {
        for arguments in [[], ["--try-display", "1", "--make-a-real-display"]] {
            let ends = try XCTUnwrap(StagePipe.pair())
            defer { close(ends.prosper); close(ends.helper) }
            // /usr/bin/true, so that nothing happens even without the guard.
            XCTAssertTrue(StageProcess.spawner(executable: "/usr/bin/true", arguments: arguments)(ends.helper, { _ in }) == nil)
        }
    }
}

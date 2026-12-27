import CCPoolKeeperCore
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
            private var isShut = false
            /// Closes its end of the pipe; the process is still there.
            func shut() {
                let first = lock.withLock { defer { isShut = true }; return !isShut }
                if first { close(pipe) }
            }
            func exit(_ code: Int32 = 0) {
                let first = lock.withLock { defer { isOver = true }; return !isOver }
                if first { shut(); onExit(code) }
            }
            func end() {
                lock.withLock { hits += 1 }
                if !ignoresEnd { exit(137) }
            }
            private var all: [StageMessage] = []
            /// Everything Prosper has said so far. For the test's own task only.
            func heard() -> [StageMessage] {
                if case .bytes(let b) = StagePipe.receive(pipe) { decoder.push(b) }
                while let m = try? decoder.next() { all.append(m) }
                return all
            }
        }
        private let lock = NSLock()
        private var all: [One] = []
        var refuses = false, ignoreEnd = false
        /// What each helper does before the client goes on. As shipped: it asks.
        var first: @Sendable (One) -> Void = { $0.say(.ask) }
        var count: Int { lock.withLock { all.count } }
        var last: One? { lock.withLock { all.last } }
        var spawner: StageSpawner {
            { pipe, onExit in
                let copy = dup(pipe)
                guard !self.refuses, copy >= 0 else { close(copy); return nil }
                StagePipe.prepare(copy)
                let one = One(pipe: copy, onExit: onExit)
                one.ignoresEnd = self.ignoreEnd
                self.first(one)
                self.lock.withLock { self.all.append(one) }
                return StageChild(pid: getpid(), end: { one.end() })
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
    /// The helper's end is this process too; only its signature cannot be shown.
    private static let noSignature: @Sendable (pid_t) -> StagePeer = {
        var peer = StagePeer.child($0)
        peer.skipsSignature = true
        return peer
    }

    /// How the client proves its helper; a row sets it before it makes the client.
    private var proof = StageClientTests.noSignature

    private func client(_ helpers: Helpers, team: String? = "TEAM123456", macOS: (Int, Int) = (27, 0), _ change: (inout StageClientLimits) -> Void = { _ in }) -> StageClient {
        var limits = StageClientLimits()
        (limits.leave, limits.hard, limits.doubt) = (0.3, 0.3, 0.05)
        change(&limits)
        return StageClient(serial: 9, spawner: helpers.spawner, limits: limits, team: { team }, proof: proof,
                           macOS: OperatingSystemVersion(majorVersion: macOS.0, minorVersion: macOS.1, patchVersion: 0), now: { [clock] in clock.now },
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

    /// The next helper, once Prosper has said hello to it (`greeted`).
    private func helper(_ helpers: Helpers, after n: Int, greeted: Bool = true, line: UInt = #line) async throws -> Helpers.One {
        await until("helper \(n + 1)", line: line) { helpers.count > n }
        let one = try XCTUnwrap(helpers.last)
        if greeted { await until("hello", line: line) { one.heard() == [.hello(serial: 9)] } }
        return one
    }

    func testStartSaysHelloAndGivesTheDisplay() async throws {
        let helpers = Helpers(), c = client(helpers), task = start(c)
        let one = try await helper(helpers, after: 0)
        one.say(.ready(shown))
        let got = await task.value
        XCTAssertEqual(got, .success(shown))
        let again = await start(c).value
        XCTAssertEqual(again, .success(shown), "the same display")
        XCTAssertEqual(helpers.count, 1)

        async let stopped: Void = c.stop()
        await until("stop") { one.heard() == [.hello(serial: 9), .stop] }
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
        XCTAssertLessThan(StageServerLimits().display, StageClientLimits().start, "both from hello: the helper's reason comes first")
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

    // MARK: #3068: the helper proves itself

    func testNoHelloBeforeTheAsk() async throws {
        let helpers = Helpers()
        helpers.first = { _ in }
        let c = client(helpers), task = start(c)
        let one = try await helper(helpers, after: 0, greeted: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(one.heard(), [])
        one.say(.ask)
        await until("hello") { one.heard() == [.hello(serial: 9)] }
        one.say(.ready(shown))
        let got = await task.value
        XCTAssertEqual(got, .success(shown))
        one.exit()
    }

    func testAHelperThatIsNotProvenIsEndedHardAndCountsOnce() async throws {
        let ready = StageMessage.ready(shown), no = Self.noSignature
        let rows: [(String, @Sendable (pid_t) -> StagePeer, @Sendable (Helpers.One) -> Void)] = [
            ("another process than the one started", { no($0 + 1) }, { $0.say(.ask) }),
            ("not signed as the helper", { pid in
                var peer = StagePeer.child(pid)
                peer.team = { "TEAM123456" }
                return peer
            }, { $0.say(.ask) }),
            ("something behind the ask", no, { one in
                let bytes = StageWire.frame(.ask) + StageWire.frame(ready)
                XCTAssertEqual(Darwin.send(one.pipe, bytes, bytes.count, 0), bytes.count)
            }),
            ("ready without an ask", no, { $0.say(ready) }),
        ]
        for (what, proof, first) in rows {
            let helpers = Helpers()
            helpers.first = first
            self.proof = proof
            let c = client(helpers) { $0.leave = 60 }
            let got = await start(c).value
            XCTAssertEqual(got, .failure(.foreignHelper), what)
            await until("its hard end: \(what)") { helpers.last?.endings == 1 }
            await c.stop()
            let soon = await start(c).value
            XCTAssertEqual(soon, .failure(.tooSoon), what)
            XCTAssertEqual(helpers.count, 1, what)
        }
        XCTAssertEqual(gone.now, [], "there was no display")
    }

    func testAnUnprovenHelperHearsNothing() async throws {
        let helpers = Helpers()
        helpers.ignoreEnd = true
        proof = { Self.noSignature($0 + 1) }
        let c = client(helpers), task = start(c)
        let one = try await helper(helpers, after: 0, greeted: false)
        let got = await task.value
        XCTAssertEqual(got, .failure(.foreignHelper))
        XCTAssertEqual(one.heard(), [])
        await until("the end of the pipe") { StagePipe.receive(one.pipe) == .end }
        one.exit()
    }

    func testASecondAskEndsIt() async throws {
        let helpers = Helpers(), c = client(helpers) { $0.leave = 60 }, task = start(c)
        let one = try await helper(helpers, after: 0)
        one.say(.ask)
        let got = await task.value
        XCTAssertEqual(got, .failure(.ended))
        await until("its hard end") { one.endings == 1 }
    }

    func testAnAskAfterAStopGetsNoAnswer() async throws {
        let helpers = Helpers()
        helpers.first = { _ in }
        helpers.ignoreEnd = true
        let c = client(helpers) { ($0.leave, $0.hard) = (60, 60) }, task = start(c)
        let one = try await helper(helpers, after: 0, greeted: false)
        async let stopped: Void = c.stop()
        let got = await task.value
        XCTAssertEqual(got, .failure(.stopped))
        one.say(.ask)
        await until("its hard end, without the wait of a stop") { one.endings == 1 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(one.heard(), [], "no hello, and no stop either")
        one.exit()
        await stopped
    }

    func testAHelperThatEndsBeforeOrRightAfterItsAskHasEndedAndIsNotForeign() async throws {
        let firsts: [@Sendable (Helpers.One) -> Void] = [{ $0.shut() }, { $0.say(.ask); $0.shut() }]
        for first in firsts {
            let helpers = Helpers()
            helpers.first = first
            let c = client(helpers), got = await start(c).value
            XCTAssertEqual(got, .failure(.ended))
            helpers.last?.exit(3)
            await c.stop()
            let soon = await start(c).value
            XCTAssertEqual(soon, .failure(.tooSoon))
        }
    }

    func testNoAskInTimeEndsTheHelper() async throws {
        let helpers = Helpers()
        helpers.first = { _ in }
        let c = client(helpers) { $0.ask = 0.1 }, task = start(c)
        let one = try await helper(helpers, after: 0, greeted: false)
        let got = await task.value
        XCTAssertEqual(got, .failure(.notStarted))
        await until("its hard end") { one.endings == 1 }
    }

    /// A start that waits holds the client, so a dropped one lives until its answer; then the pipe ends, and with it the helper.
    func testDroppingTheClientBeforeTheAskClosesThePipeAfterTheAnswer() async throws {
        let helpers = Helpers()
        helpers.first = { _ in }
        helpers.ignoreEnd = true
        var c: StageClient? = client(helpers) { $0.ask = 0.1 }
        let task = start(try XCTUnwrap(c))
        let one = try await helper(helpers, after: 0, greeted: false)
        c = nil
        XCTAssertNil(c)
        let got = await task.value
        XCTAssertEqual(got, .failure(.notStarted))
        await until("the end of the pipe") { StagePipe.receive(one.pipe) == .end }
        one.exit()
    }

    func testAnotherTokenLaterIsNotListenedTo() async throws {
        let helpers = Helpers(), isOther = Kept(false)
        proof = {
            var peer = Self.noSignature($0)
            peer.token = {
                guard var token = PortKeeper.systemPeerToken($0), token.count == 32 else { return nil }
                if isOther.now { token[28] ^= 1 }   // the same process after an exec
                return token
            }
            return peer
        }
        let c = client(helpers) { $0.leave = 60 }, task = start(c), one = try await helper(helpers, after: 0)
        one.say(.ready(shown))
        let got = await task.value
        XCTAssertEqual(got, .success(shown))
        isOther.now = true
        one.say(.failed("Somebody else's words."))
        await until("its hard end") { one.endings == 1 }
        XCTAssertEqual(gone.now, [StageTrouble.foreignHelper.words])
    }

    func testOfAHelperThatIsGoneOnlyItsLastWordsCount() async throws {
        let rows: [(StageMessage, StageTrouble)] = [(.ready(shown), .ended), (.failed("macOS made none."), .failed("macOS made none.")), (.stopped, .ended),
                                                    (.news(.away(true)), .refused(.away))]
        for (word, want) in rows {
            let helpers = Helpers(), isGone = Kept(false), shut = DispatchSemaphore(value: 0)
            proof = {
                var peer = Self.noSignature($0)
                peer.token = {
                    guard isGone.now else { return PortKeeper.systemPeerToken($0) }
                    _ = shut.wait(timeout: .now() + 5)   // the word is read, and then its process is gone
                    return nil
                }
                return peer
            }
            let c = client(helpers), task = start(c), one = try await helper(helpers, after: 0)
            isGone.now = true
            one.say(word)
            one.shut()
            shut.signal()
            let got = await task.value
            XCTAssertEqual(got, .failure(want), "\(word)")
            one.exit()
            await c.stop()
        }
        XCTAssertEqual(gone.now, [], "nobody heard of a display")
    }

    // MARK: #3068: a macOS that does not keep who started a process

    func testAHelperOnAnOldMacOSIsNoFailureAndIsNotStartedAgain() async throws {
        XCTAssertEqual(StageTrouble.oldMacOS.words, "App blocks need macOS 15.4 or later.")
        for endsFirst in [false, true] {   // its pipe ends, and its exit code comes at once or later
            let helpers = Helpers()
            helpers.first = { if endsFirst { $0.shut() } else { $0.exit(StageExit.oldMacOS.rawValue) } }
            let c = client(helpers) { ($0.ask, $0.leave) = (0.05, 60) }, task = start(c)
            let one = try await helper(helpers, after: 0, greeted: false)
            if endsFirst { try await Task.sleep(for: .milliseconds(150)) }   // longer than the limit for its ask
            one.exit(StageExit.oldMacOS.rawValue)
            let got = await task.value
            XCTAssertEqual(got, .failure(.oldMacOS))
            await c.stop()
            for asker in [StageAsker.agent, .person] {
                let again = await start(c, asker).value
                XCTAssertEqual(again, .failure(.oldMacOS), "not tooSoon, and never off")
            }
            XCTAssertEqual(helpers.count, 1)
        }
    }

    func testThatExitCodeOfAProvenHelperIsAnEndLikeAnyOther() async throws {
        let helpers = Helpers(), c = client(helpers), task = start(c)
        try await helper(helpers, after: 0).exit(StageExit.oldMacOS.rawValue)
        let got = await task.value
        XCTAssertEqual(got, .failure(.ended))
        await c.stop()
        let soon = await start(c).value
        XCTAssertEqual(soon, .failure(.tooSoon))
    }

    func testAStopWhileTheExitCodeIsAwaitedEndsItHard() async throws {
        let helpers = Helpers()
        helpers.first = { $0.shut() }
        let c = client(helpers) { $0.leave = 60 }, task = start(c)
        let one = try await helper(helpers, after: 0, greeted: false)
        try await Task.sleep(for: .milliseconds(50))
        await c.stop()
        let got = await task.value
        XCTAssertEqual(got, .failure(.stopped))
        XCTAssertEqual(one.endings, 1)
    }

    // MARK: #3108: a helper that is ending, an old macOS, a locked Mac

    /// Its process is ending, so it cannot be proven, and its pipe closes only later.
    func testAHelperThatEndsJustAfterAnAskItCannotProveSaysWhyByItsExitCode() async throws {
        proof = { Self.noSignature($0 + 1) }
        for (code, want) in [(StageExit.oldMacOS, StageTrouble.oldMacOS), (.failed, .ended)] {
            let helpers = Helpers(), c = client(helpers) { ($0.ask, $0.doubt, $0.leave) = (0.1, 5, 60) }, task = start(c)
            let one = try await helper(helpers, after: 0, greeted: false)
            try await Task.sleep(for: .milliseconds(400))   // longer than the pipe is watched for its end, and than the limit for the ask
            one.say(.ready(shown))
            one.say(.failed("Not to be believed."))
            XCTAssertEqual(one.heard(), [])
            one.exit(code.rawValue)
            let got = await task.value
            XCTAssertEqual(got, .failure(want))
            await c.stop()
            XCTAssertEqual(one.endings, 0, "it left by itself")
        }
    }

    func testAHelperThatCannotBeProvenAndStaysIsForeignAfterAMoment() async throws {
        XCTAssertEqual(StageClientLimits().doubt, 1)
        proof = { Self.noSignature($0 + 1) }
        let helpers = Helpers()
        helpers.ignoreEnd = true
        let c = client(helpers) { ($0.doubt, $0.leave) = (0.4, 60) }, task = start(c)
        let one = try await helper(helpers, after: 0, greeted: false)
        one.say(.ready(shown))
        let got = await task.value
        XCTAssertEqual(got, .failure(.foreignHelper))
        XCTAssertEqual(one.heard(), [])
        await until("its hard end") { one.endings == 1 }
        one.exit()
    }

    func testAStopWhileItsEndIsAwaitedEndsItHard() async throws {
        proof = { Self.noSignature($0 + 1) }
        let helpers = Helpers(), c = client(helpers) { ($0.doubt, $0.leave) = (60, 60) }, task = start(c)
        let one = try await helper(helpers, after: 0, greeted: false)
        try await Task.sleep(for: .milliseconds(300))
        await c.stop()
        let got = await task.value
        XCTAssertEqual(got, .failure(.stopped))
        XCTAssertEqual(one.endings, 1)
    }

    func testAnOldMacOSIsSaidBeforeAHelperIsStarted() async throws {
        for old in [(15, 3), (14, 9)] {
            let helpers = Helpers(), c = client(helpers, macOS: old)
            for asker in [StageAsker.agent, .person] {
                let got = await start(c, asker).value
                XCTAssertEqual(got, .failure(.oldMacOS))
            }
            XCTAssertEqual(helpers.count, 0)
        }
        for new in [(15, 4), (26, 0)] {
            let helpers = Helpers(), c = client(helpers, macOS: new), task = start(c)
            try await helper(helpers, after: 0).say(.ready(shown))
            let got = await task.value
            XCTAssertEqual(got, .success(shown))
            helpers.last?.exit()
        }
    }

    func testAStartWhileTheMacIsLockedIsNoFailure() async throws {
        let helpers = Helpers(), c = client(helpers)
        for n in 0..<3 {   // three failures would switch it off, and one would pause it
            let task = start(c)
            let one = try await helper(helpers, after: n)
            one.say(.news(.away(true)))
            let got = await task.value
            XCTAssertEqual(got, .failure(.refused(.away)))
            one.exit()
            await c.stop()
            XCTAssertEqual(one.endings, 0)
        }
        XCTAssertEqual(StageTrouble.refused(.away).words, "The Mac is locked or its screen is off, so app blocks wait.")
        let task = start(c)
        try await helper(helpers, after: 3).say(.ready(shown))
        let got = await task.value
        XCTAssertEqual(got, .success(shown))
        XCTAssertEqual(gone.now, [])
        helpers.last?.exit()
    }

    func testBackBeforeReadyIsNonsense() async throws {
        let helpers = Helpers(), c = client(helpers) { $0.leave = 60 }, task = start(c)
        try await helper(helpers, after: 0).say(.news(.away(false)))
        let got = await task.value
        XCTAssertEqual(got, .failure(.ended))
        await until("its hard end") { helpers.last?.endings == 1 }
    }

    // MARK: What a child inherits

    /// The child is a small script that says which signals it blocks.
    func testTheChildBlocksNoSignal() throws {
        let script = tempDir().appendingPathComponent("mask")
        try #"""
        #!/usr/bin/perl
        use POSIX; my $old = POSIX::SigSet->new; sigprocmask(SIG_BLOCK, POSIX::SigSet->new, $old);
        open(P, ">&=", 3); syswrite(P, "blocked: " . join(",", grep { $old->ismember($_) } 1..31));
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let ends = try XCTUnwrap(StagePipe.pair()), ended = expectation(description: "its end")
        defer { close(ends.prosper) }
        var mask = sigset_t(), before = sigset_t()
        sigemptyset(&mask)
        sigaddset(&mask, SIGTERM)
        sigaddset(&mask, SIGALRM)
        XCTAssertEqual(pthread_sigmask(SIG_BLOCK, &mask, &before), 0)   // as a thread of a dispatch queue has it
        let child = StageProcess.spawner(executable: script.path, arguments: ["--fake-display"])(ends.helper) { _ in ended.fulfill() }
        XCTAssertEqual(pthread_sigmask(SIG_SETMASK, &before, nil), 0)
        close(ends.helper)
        XCTAssertTrue(child != nil, "started")
        wait(for: [ended], timeout: 10)
        guard case .bytes(let said) = StagePipe.receive(ends.prosper) else { return XCTFail("the child said nothing") }
        XCTAssertEqual(String(decoding: said, as: UTF8.self), "blocked: ")
    }

    func testTermEndsTheRealProgramStartedFromAQueue() throws {
        let ends = try XCTUnwrap(StagePipe.pair()), spawn = try program(["--fake-display", "--any-parent"])
        let code = Kept<Int32?>(nil), child = Kept<StageChild?>(nil)
        let started = expectation(description: "its start"), ended = expectation(description: "its end")
        defer { child.now?.end(); close(ends.prosper) }
        DispatchQueue(label: "stage-test").async {
            child.now = spawn(ends.helper) { code.now = $0; ended.fulfill() }
            close(ends.helper)
            started.fulfill()
        }
        wait(for: [started], timeout: 10)
        let pid = try XCTUnwrap(child.now).pid
        var ask = pollfd(fd: ends.prosper, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&ask, 1, 10_000), 1, "its ask")
        XCTAssertEqual(kill(pid, SIGTERM), 0)   // not taken by waitpid yet, so the number is still its own
        wait(for: [ended], timeout: 5)
        XCTAssertEqual(code.now, 128 + SIGTERM)
    }

    // MARK: The real program, with its made-up display

    private func program(_ arguments: [String]) throws -> StageSpawner {
        let url = Bundle(for: StageClientTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ProsperAppStage")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url.path), "no ProsperAppStage in the build folder")
        return StageProcess.spawner(executable: url.path, arguments: arguments)
    }

    func testTheRealProgramStartsStopsAndStartsAgain() async throws {
        let seen = gone
        let c = StageClient(serial: 9, spawner: try program(["--fake-display", "--any-parent"]), team: { "TEAM123456" }, proof: Self.noSignature, onGone: { r in seen.change { $0.append(r) } })
        for _ in 0..<2 {
            let got = await start(c).value
            XCTAssertEqual(got, .success(shown))
            await c.stop()
        }
        XCTAssertEqual(gone.now, [])
    }

    /// Children that end at once: macOS tells of an end before the child can be taken, about once in 1,300.
    func testEveryEndOfAChildIsTold() throws {
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            var now: Int { lock.withLock { n } }
            func add() { lock.withLock { n += 1 } }
        }
        let ends = try XCTUnwrap(StagePipe.pair()), told = Count(), room = DispatchSemaphore(value: 8)
        defer { close(ends.prosper); close(ends.helper) }
        let spawn = StageProcess.spawner(executable: "/usr/bin/true", arguments: ["--fake-display"])
        var started = 0
        for _ in 0..<3_000 {
            guard room.wait(timeout: .now() + 10) == .success else { return XCTFail("8 ends of \(started) were not told") }
            if spawn(ends.helper, { _ in told.add(); room.signal() }) != nil { started += 1 } else { room.signal() }
        }
        for _ in 0..<1_000 where told.now < started { usleep(10_000) }
        XCTAssertGreaterThan(started, 0)
        XCTAssertEqual(told.now, started)
    }

    /// This test program is not signed as Prosper, so the shipped proof turns it away.
    func testTheRealProgramRefusesAForeignParent() throws {
        let ends = try XCTUnwrap(StagePipe.pair())
        defer { close(ends.prosper) }
        let code = Kept<Int32?>(nil), ended = expectation(description: "its end")
        let child = try program(["--fake-display"])(ends.helper) { code.now = $0; ended.fulfill() }
        close(ends.helper)
        XCTAssertTrue(child != nil, "started")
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
            var ask = pollfd(fd: ends.prosper, events: Int16(POLLIN), revents: 0)
            XCTAssertEqual(poll(&ask, 1, 10_000), 1, "its ask, or its end")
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

import Darwin
import Foundation
import ProsperAppBlock
@testable import ProsperAppStageCore
import XCTest

/// #3062: Prosper's side of the programs. Its helper is a real StageServer with made-up programs in this process, or a
/// stand-in the row speaks for, and in one row the real program with everything made up.
final class StageAppsClientTests: XCTestCase {
    private final class Kept<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ v: T) { value = v }
        var now: T { lock.withLock { value } }
        func change(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    /// Helpers in this process. `serves` false: only its end of the pipe, which asks and says ready when it is told to.
    private final class Helper: @unchecked Sendable {
        let runner: StageFakeRunner, serves: Bool, pace: Double
        private let lock = NSLock()
        private var servers: [StageServer] = [], pipes: [Int32] = [], onExit: (@Sendable (Int32) -> Void)?, hits = 0, decoder = StageDecoder(), all: [StageMessage] = []
        init(serves: Bool = true, pace: Double = 0.2, _ state: StageFakeRunner.State = .init()) { (self.serves, self.pace, runner) = (serves, pace, StageFakeRunner(state)) }
        var count: Int { lock.withLock { pipes.count } }
        var hardEnds: Int { lock.withLock { hits } }

        var spawner: StageSpawner {
            { [self] pipe, onExit in
                let copy = dup(pipe)
                StagePipe.prepare(copy)
                lock.withLock { pipes.append(copy); self.onExit = onExit }
                if serves {
                    let server = StageServer(pipe: copy, queue: DispatchQueue(label: "stage-test"), maker: StageFakeDisplay(), runner: runner,
                                             limits: StageAppsRig.limits { [pace] in $0.apps.pace = pace }, peer: StageAppsRig.me(), onEnd: { onExit($0.rawValue) })
                    lock.withLock { servers.append(server) }
                    server.start()
                } else {
                    XCTAssertTrue(StagePipe.send(.ask, to: copy))
                }
                return StageChild(pid: getpid(), end: { self.lock.withLock { self.hits += 1 }; self.exit(137) })
            }
        }
        // For the stand-in.
        func say(_ m: StageMessage) { XCTAssertTrue(StagePipe.send(m, to: lock.withLock { pipes.last ?? -1 })) }
        func say(bytes: [UInt8]) { XCTAssertEqual(Darwin.send(lock.withLock { pipes.last ?? -1 }, bytes, bytes.count, 0), bytes.count) }
        func heard() -> [StageMessage] {
            lock.withLock {
                if let pipe = pipes.last, case .bytes(let b) = StagePipe.receive(pipe) { decoder.push(b) }
                while let m = try? decoder.next() { all.append(m) }
                return all
            }
        }
        func exit(_ code: Int32 = 0) {
            guard !serves else { return }
            let first = lock.withLock { () -> (@Sendable (Int32) -> Void)? in
                defer { onExit = nil }
                if onExit != nil, let pipe = pipes.last { close(pipe) }
                return onExit
            }
            first?(code)
        }
    }

    private let bundle = "/Applications/Example.app", app = StageAppID(pid: 100, started: 1000)
    private let news = Kept<[StageNews]>([]), gone = Kept<[String]>([]), late = Kept<[String]>([])
    private static let noSignature: @Sendable (pid_t) -> StagePeer = {
        var peer = StagePeer.child($0)
        peer.skipsSignature = true
        return peer
    }

    private func client(_ spawner: @escaping StageSpawner, _ change: (inout StageClientLimits) -> Void = { _ in }) -> StageClient {
        var limits = StageClientLimits()
        (limits.leave, limits.hard) = (3, 1)
        change(&limits)
        return StageClient(serial: 9, spawner: spawner, limits: limits, team: { "TEAM123456" }, proof: Self.noSignature,
                           macOS: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0), onNews: { [news] n in news.change { $0.append(n) } }, onLate: { [late] b in late.change { $0.append(b) } },
                           onGone: { [gone] r in gone.change { $0.append(r) } })
    }

    private func until(_ what: String, line: UInt = #line, _ holds: () -> Bool) async {
        for _ in 0..<1000 {
            if holds() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("not in 5 s: \(what)", line: line)
    }

    /// A client whose stand-in has said ready.
    private func ready(_ helper: Helper, _ change: (inout StageClientLimits) -> Void = { _ in }) async throws -> StageClient {
        let c = client(helper.spawner, change), start = Task { try await c.start(by: .agent) }
        await until("hello") { helper.heard() == [.hello(serial: 9)] }
        helper.say(.ready(StageReady(display: 77, width: 1440, height: 900)))
        _ = try await start.value
        return c
    }
    private func requests(_ helper: Helper) -> [(UInt32, StageRequest)] {
        helper.heard().compactMap { if case .request(let n, let r) = $0 { (n, r) } else { nil } }
    }

    func testOpenListBringHomeAndQuit() async throws {
        let helper = Helper(), c = client(helper.spawner)
        let opened = await c.open(bundle, by: .agent)
        XCTAssertEqual(opened, .success(.opened(app, windows: 1)), "the display was made for it")
        let again = await c.open(bundle, by: .agent)
        XCTAssertEqual(again, .success(.alreadyOpen))
        let windows = await c.windows()
        XCTAssertEqual(windows, .success(.windows([StageWindow(id: 1000, app: app, rect: StageAppsRig.inside, isInside: true, stays: false)], foreign: 0, more: 0)))
        let home = await c.bringHome(app)
        XCTAssertEqual(home, .success(.home(left: 0)))
        let quit = await c.quit(app)
        XCTAssertEqual(quit, .success(.ended))
        let twice = await c.quit(app)
        XCTAssertEqual(twice, .failure(.refused(.notOurs)))
        await until("news") { self.news.now.contains(.windows(self.app, count: 1, staying: 0)) }
        await c.stop()
        XCTAssertEqual(helper.count, 1)
        XCTAssertEqual(gone.now, [])
    }

    // MARK: #3107: clicks and keys

    func testClickDragScrollKeyAndText() async throws {
        let helper = Helper(), c = client(helper.spawner)
        _ = await c.open(bundle, by: .agent)
        let hand = StageHand(app: app, window: 1000, rect: StageAppsRig.inside), p = StagePoint(x: 10, y: 20)
        let got = [await c.click(hand, at: p, clicks: 2), await c.drag(hand, from: p, to: StagePoint(x: 30, y: 40)), await c.scroll(hand, at: p, down: 3), await c.key(hand, code: 53, .shift), await c.type(hand, "abc")]
        XCTAssertEqual(got, ([2, 1, 1, 1, 3] as [UInt32]).map { .success(.done($0)) })
        helper.runner.change { $0.front = 100 }
        let front = await c.type(hand, "abc")
        XCTAssertEqual(front, .failure(.refused(.inFront)))
        await c.stop()
        XCTAssertEqual(gone.now, [])
        XCTAssertLessThan(StageAppLimits().input, StageClientLimits().answer, "else Prosper takes a long text for a hung helper")
    }

    /// #3110
    /// #3243. One key event each second.
    func testTheAgentHearsHowFarItCameAndThePersonGoesOn() async throws {
        let helper = Helper(pace: 250), c = client(helper.spawner)
        _ = await c.open(bundle, by: .agent)
        let hand = StageHand(app: app, window: 1000, rect: StageAppsRig.inside)
        let early = await c.key(hand, code: 0, by: .person)
        XCTAssertEqual(early, .failure(.refused(.notTaken)))
        let typing = Task { await c.type(hand, String(repeating: "a", count: 100)) }
        await until("the first key") { !helper.runner.events.isEmpty }
        let taken = await c.takeOver(app)
        XCTAssertEqual(taken, .success(.done(0)))
        guard case .success(.partly(let count, .takenOver)) = await typing.value else { return XCTFail("not stopped") }
        XCTAssertTrue((1..<100).contains(count), "\(count)")
        let agents = await c.click(hand, at: StagePoint(x: 1, y: 1)), persons = await c.key(hand, code: 0, by: .person), back = await c.giveBack(app)
        XCTAssertEqual([agents, persons, back], [.failure(.refused(.takenOver)), .success(.done(1)), .success(.done(0))])
        let key = StageKey(code: 0, modifiers: []), a = StageKey("a")
        XCTAssertEqual(helper.runner.events, (0..<count).flatMap { _ in [StageEvent.press(a), .lift(a)] } + [.press(key), .lift(key)])
        XCTAssertEqual(StageRefusal.takenOver.words, "Stopped by the person, who has taken over this app.")
        await c.stop()
    }

    /// #3243: each kind of the person goes as the person's, and only a take over goes beside eight that wait.
    func testATakeOverGoesBesideEightThatWait() async throws {
        let helper = Helper(serves: false), c = try await ready(helper), p = StagePoint(x: 10, y: 20)
        let hand = StageHand(app: app, window: 1000, rect: StageAppsRig.inside)
        let eight = [Task { await c.click(hand, at: p, by: .person) }, Task { await c.drag(hand, from: p, to: p, by: .person) }, Task { await c.scroll(hand, at: p, down: 1, by: .person) },
                     Task { await c.key(hand, code: 53, by: .person) }, Task { await c.type(hand, "a", by: .person) }] + (0..<3).map { _ in Task { await c.windows() } }
        await until("eight") { self.requests(helper).count == 8 }
        XCTAssertEqual(requests(helper).count { if case .personInput = $0.1 { true } else { false } }, 5)
        let ninth = await c.giveBack(app), take = Task { [app] in await c.takeOver(app) }
        XCTAssertEqual(ninth, .failure(.tooManyRequests))
        await until("the take over") { self.requests(helper).count == 9 }
        let last = try XCTUnwrap(requests(helper).last)
        XCTAssertEqual(last.1, .takeOver(app))
        helper.say(.answer(last.0, .done(0)))
        let taken = await take.value
        XCTAssertEqual(taken, .success(.done(0)))
        async let stopped: Void = c.stop()
        for task in eight {
            let answer = await task.value
            XCTAssertEqual(answer, .failure(.stopped))
        }
        helper.exit()
        await stopped
    }

    func testAnAppThatTakesTheFrontTwiceWaitsForResume() async throws {
        let helper = Helper(), c = client(helper.spawner), hand = StageHand(app: app, window: 1000, rect: StageAppsRig.inside)
        _ = await c.open(bundle, by: .agent)
        helper.runner.afterEvent { [weak helper] in if $0 == 5 || $0 == 11 { helper?.runner.change { $0.front = 100 } } }   // six events, then six more
        for isPaused in [false, true] {
            let got = await c.type(hand, "abcdef")
            guard case .success(.partly(_, .tookFront)) = got else { return XCTFail("\(got)") }
            await until("the news") { self.news.now.contains(.tookFront(self.app, isPaused: isPaused)) }
        }
        helper.runner.change { $0.front = 90 }
        let waits = await c.type(hand, "abc"), goesOn = await c.resume(app), works = await c.type(hand, "abc")
        XCTAssertEqual([waits, goesOn, works], [.failure(.refused(.paused)), .success(.done(0)), .success(.done(3))])
        await c.stop()
        XCTAssertEqual(gone.now, [])
    }

    func testWhatCannotBeSentIsRefusedWithoutAWord() async throws {
        let helper = Helper(serves: false), c = try await ready(helper), hand = StageHand(app: app, window: 1000, rect: StageAppsRig.inside), p = StagePoint(x: 10, y: 20)
        let got = [await c.click(hand, at: p, clicks: 3), await c.click(hand, at: StagePoint(x: 800, y: 0)), await c.drag(hand, from: p, to: StagePoint(x: 0, y: -1)), await c.scroll(hand, at: p, down: 51),
                   await c.key(hand, code: 128), await c.type(hand, ""), await c.type(hand, String(repeating: "a", count: 501)), await c.type(hand, "a\u{1B}")]
        XCTAssertEqual(got, ([.outOfRange, .outside, .outside, .outOfRange, .outOfRange, .outOfRange, .outOfRange, .badText] as [StageRefusal]).map { .failure(.refused($0)) })
        XCTAssertEqual(requests(helper).count, 0)
        helper.exit()
        await c.stop()
    }

    func testTwoOpensAtOnceShareOneHelper() async throws {
        let helper = Helper(), c = client(helper.spawner)
        async let one = c.open("/Applications/One.app", by: .agent)
        async let two = c.open("/Applications/Two.app", by: .agent)
        for got in await [one, two] {
            guard case .success(.opened(_, 1)) = got else { XCTFail("\(got)"); continue }
        }
        XCTAssertEqual(helper.count, 1)
        await c.stop()
    }

    func testANoIsNoFailureOfTheHelper() async throws {
        var state = StageFakeRunner.State()
        state.mayMove = false
        let helper = Helper(state), c = client(helper.spawner) { $0.tries = 1 }
        for _ in 0..<2 {
            let got = await c.open(bundle, by: .agent)
            XCTAssertEqual(got, .failure(.refused(.noRight)))
        }
        XCTAssertEqual(helper.count, 1)
        await c.stop()
    }

    func testTheRulesOfAStartHoldForOpen() async throws {
        let c = client({ _, _ in nil })
        let first = await c.open(bundle, by: .agent), soon = await c.open(bundle, by: .agent), person = await c.open(bundle, by: .person)
        XCTAssertEqual([first, soon, person], [.failure(.notStarted), .failure(.tooSoon), .failure(.notStarted)])
        let windows = await c.windows()
        XCTAssertEqual(windows, .failure(.notOpen))
    }

    func testAPathThatCannotBeSentStartsNothing() async throws {
        let helper = Helper(), c = client(helper.spawner), long = "/" + String(repeating: "a", count: 1023)
        for (path, file) in [(long, nil), ("Example.app", nil), ("", nil), ("/a\0b", nil), (bundle, long), (bundle, "")] as [(String, String?)] {
            let got = await c.open(path, file: file, by: .person)
            XCTAssertEqual(got, .failure(.refused(.badPath)))
        }
        XCTAssertEqual(helper.count, 0)
    }

    func testTheNinthRequestIsRefusedWithoutAWord() async throws {
        let helper = Helper(serves: false), c = try await ready(helper)
        let eight = (0..<8).map { _ in Task { await c.windows() } }
        await until("eight") { self.requests(helper).count == 8 }
        let ninth = await c.windows()
        XCTAssertEqual(ninth, .failure(.tooManyRequests))
        let picture = await c.picture(StageHand(app: app, window: 1, rect: StageAppsRig.inside), covers: .nothing)
        XCTAssertEqual(picture, .failure(.tooManyRequests))
        let asked = requests(helper)
        XCTAssertEqual(Set(asked.map(\.0)).count, 8, "each has its own number")
        for (number, _) in asked.reversed() { helper.say(.answer(number, .windows([], foreign: number, more: 0))) }
        var got: Set<UInt32> = []
        for task in eight { if case .success(.windows(_, let foreign, _)) = await task.value { got.insert(foreign) } }
        XCTAssertEqual(got, Set(asked.map(\.0)))
        let next = Task { await c.windows() }
        await until("a ninth") { self.requests(helper).count == 9 }
        async let stopped: Void = c.stop()
        let pending = await next.value
        XCTAssertEqual(pending, .failure(.stopped))
        helper.exit()
        await stopped
    }

    func testAnAnswerToNoRequestOrOfAnotherKindEndsTheHelperInOrder() async throws {
        for other in [false, true] {
            let helper = Helper(serves: false), c = try await ready(helper), before = gone.now.count
            let waiting = Task { [app] in await c.quit(app) }
            await until("the request") { self.requests(helper).count == 1 }
            let number = try XCTUnwrap(requests(helper).first).0
            helper.say(.answer(other ? number : number + 1, other ? .alreadyOpen : .ended))
            guard case .failure(.failed(let reason)) = await waiting.value else { XCTFail("no failure"); continue }
            XCTAssertTrue(reason.contains("does not understand"))
            await until("its end") { self.gone.now.count == before + 1 }   // told a moment after the answer
            XCTAssertEqual(helper.hardEnds, 0, "it has time to bring its windows home")
            helper.exit()
            await c.stop()
        }
    }

    func testAHelperThatDoesNotAnswerIsLetGo() async throws {
        let helper = Helper(serves: false), c = try await ready(helper) { $0.answer = 0.1 }
        let got = await c.windows()
        XCTAssertEqual(got, .failure(.failed("The helper for app blocks does not answer.")))
        await until("its end") { self.gone.now == ["The helper for app blocks does not answer."] }   // told a moment after the answer
        helper.exit()
        await c.stop()
    }

    /// #3108: the limit of an answer stands still with the limits of the helper, and begins anew after it.
    func testNoAnswerIsMissedWhileTheMacIsLocked() async throws {
        let helper = Helper(serves: false), c = try await ready(helper) { $0.answer = 0.3 }
        let opening = Task { [bundle] in await c.open(bundle, by: .agent) }
        await until("the request") { self.requests(helper).count == 1 }
        helper.say(.news(.away(true)))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(news.now, [.away(true)])
        helper.say(.news(.away(false)))
        helper.say(.answer(1, .opened(app, windows: 1)))
        let got = await opening.value
        XCTAssertEqual(got, .success(.opened(app, windows: 1)))
        XCTAssertEqual(gone.now, [])

        let waiting = Task { await c.windows() }
        await until("the second request") { self.requests(helper).count == 2 }
        for isAway in [true, false] { helper.say(.news(.away(isAway))) }
        let missed = await waiting.value
        XCTAssertEqual(missed, .failure(.failed("The helper for app blocks does not answer.")), "after it the limit counts again")
        XCTAssertEqual(news.now, [.away(true), .away(false), .away(true), .away(false)])
        helper.exit()
        await c.stop()
    }

    func testAHelperGoneWithARequestOpen() async throws {
        let helper = Helper(serves: false), c = try await ready(helper), waiting = Task { await c.windows() }
        await until("the request") { self.requests(helper).count == 1 }
        helper.exit(137)
        let got = await waiting.value
        XCTAssertEqual(got, .failure(.failed("The helper for app blocks ended.")))
        await c.stop()
    }

    func testNewsOfAWindowThatStayedArrivesDuringTheStop() async throws {
        let helper = Helper(), c = client(helper.spawner)
        _ = await c.open(bundle, by: .agent)
        helper.runner.change { $0.fixed = [1000] }
        await c.stop()
        XCTAssertEqual(news.now.last, .left(windows: 1))
        XCTAssertEqual(gone.now, [], "a stop is no loss")
    }

    // MARK: #3109: a picture

    private var hand: StageHand { StageHand(app: app, window: 1000, rect: StageAppsRig.inside) }
    private func small(_ count: Int = 10_000) -> StagePicture { StagePicture(png: Data(repeating: 7, count: count), width: 800, height: 600, scale: 1)! }

    func testAPictureLongerThanThePipeHolds() async throws {
        var state = StageFakeRunner.State()
        state.isNoisy = true
        let helper = Helper(state), c = client(helper.spawner), cover = StageCover(x: 1, y: 1, width: 5, height: 5)!
        _ = await c.open(bundle, by: .agent)
        async let other = c.windows()
        let got = await c.picture(hand, covers: .places([cover]))
        guard case .success(let picture) = got else { return XCTFail("\(got)") }
        XCTAssertEqual([picture.width, picture.height, picture.scale], [800, 600, 1])
        XCTAssertGreaterThan(picture.png.count, 1_000_000)
        guard case .success(.windows) = await other else { return XCTFail("no list") }
        helper.runner.change { $0.mayCapture = false }
        let no = await c.picture(hand, covers: .nothing)
        XCTAssertEqual(no, .failure(.refused(.cannotSee)))
        for covers in [StageCovers.places([]), .places(Array(repeating: cover, count: 65)), .places([StageCover(x: 800, y: 0, width: 1, height: 1)!])] {
            let bad = await c.picture(hand, covers: covers)
            XCTAssertEqual(bad, .failure(.refused(.badCovers)))
        }
        await c.stop()
        XCTAssertEqual(gone.now, [])
        XCTAssertLessThan(StageAppLimits().picture + StageServerLimits().write, StageClientLimits().answer, "else Prosper takes a long picture for a hung helper")
    }

    func testALongFrameNobodyAskedForEndsTheHelper() async throws {
        let helper = Helper(serves: false), c = try await ready(helper), waiting = Task { await c.windows() }
        await until("the request") { self.requests(helper).count == 1 }
        helper.say(.answer(1, .picture(small())))
        guard case .failure(.failed(let reason)) = await waiting.value else { return XCTFail("no failure") }
        XCTAssertTrue(reason.contains("does not understand"))
        helper.exit()
        await c.stop()
    }

    /// The stop is said while the picture is on its way: nobody gets it, and what the helper says behind it is still heard.
    func testAPictureAfterTheStopIsDropped() async throws {
        let helper = Helper(serves: false), c = try await ready(helper), asked = Task { [hand] in await c.picture(hand, covers: .nothing) }
        await until("the request") { self.requests(helper).count == 1 }
        let frame = StageWire.frame(.answer(1, .picture(small())))
        helper.say(bytes: Array(frame.prefix(5000)))
        async let stopped: Void = c.stop()
        let got = await asked.value
        XCTAssertEqual(got, .failure(.stopped))
        helper.say(bytes: Array(frame.dropFirst(5000)))
        helper.say(.news(.left(windows: 1)))
        await until("what comes behind it") { self.news.now == [.left(windows: 1)] }
        helper.exit()
        await stopped
        XCTAssertEqual(gone.now, [])
    }

    func testAPictureThatNeverArrivesWholeIsAHungHelper() async throws {
        let helper = Helper(serves: false), c = try await ready(helper) { $0.answer = 0.2 }, asked = Task { [hand] in await c.picture(hand, covers: .nothing) }
        await until("the request") { self.requests(helper).count == 1 }
        helper.say(bytes: Array(StageWire.frame(.answer(1, .picture(small()))).dropLast()))
        let got = await asked.value
        XCTAssertEqual(got, .failure(.failed("The helper for app blocks does not answer.")))
        helper.exit()
        await c.stop()
    }

    // MARK: #3112: an app that opens late

    func testAnAppThatOpensAfterTheRefusalIsToldOnceByItsPath() async throws {
        let helper = Helper(serves: false), c = try await ready(helper), open = Task { [bundle] in await c.open(bundle, by: .agent) }
        await until("the request") { self.requests(helper).count == 1 }
        let number = try XCTUnwrap(requests(helper).first).0
        helper.say(.answer(number, .refused(.notStarted)))
        let got = await open.value
        XCTAssertEqual(got, .failure(.refused(.notStarted)))
        helper.say(.news(.openedLate(number + 1)))   // no such open
        for _ in 0..<2 { helper.say(.news(.openedLate(number))) }
        helper.say(.news(.ended(app)))
        await until("what was said last") { self.news.now == [.ended(self.app)] }
        XCTAssertEqual(late.now, [bundle])
        helper.exit()
        await c.stop()
        XCTAssertEqual(late.now, [bundle], "not again at the end")
    }

    /// What the helper still says after the stop, and whether the app counts as one that opened without it.
    func testAStopWithAnOpenThatHasNoAnswerIsToldOnce() async throws {
        for (word, isTold) in [(nil, true), (.opened(app, windows: 1), true), (.refused(.notStarted), true), (.alreadyOpen, false), (.refused(.tooMany), false)] as [(StageAnswer?, Bool)] {
            late.change { $0 = [] }
            news.change { $0 = [] }
            let helper = Helper(serves: false), c = try await ready(helper), open = Task { [bundle] in await c.open(bundle, by: .agent) }
            await until("the request") { self.requests(helper).count == 1 }
            let number = try XCTUnwrap(requests(helper).first).0
            async let stopped: Void = c.stop()
            let got = await open.value
            XCTAssertEqual(got, .failure(.stopped))
            if let word { helper.say(.answer(number, word)) }
            helper.say(.news(.openedLate(number)))
            helper.say(.news(.ended(app)))
            await until("all of it was read") { !self.news.now.isEmpty }   // of a helper that is gone only its last words count
            helper.exit()
            await stopped
            XCTAssertEqual(late.now, isTold ? [bundle] : [], "\(String(describing: word))")
        }
    }

    func testAnOpenThatWasAnsweredIsNotToldAtTheStop() async throws {
        let helper = Helper(), c = client(helper.spawner)
        _ = await c.open(bundle, by: .agent)
        _ = await c.open(bundle, by: .agent)
        await c.stop()
        XCTAssertEqual(late.now, [])
    }

    func testAStopWhileMacOSStartsTheAppWithTheHelperItself() async throws {
        var state = StageFakeRunner.State()
        state.answers = false
        let helper = Helper(state), c = client(helper.spawner), open = Task { [bundle] in await c.open(bundle, by: .agent) }
        await until("asked") { !helper.runner.log.isEmpty }
        await c.stop()
        let got = await open.value
        XCTAssertEqual(got, .failure(.stopped))
        XCTAssertEqual(late.now, [bundle])
        helper.runner.change { $0.processes[100] = 1000 }
        helper.runner.answerStart(100)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(late.now, [bundle])
        XCTAssertEqual(helper.runner.log, ["start \(bundle)"])
    }

    func testAHelperGoneWithAnOpenWithoutAnswer() async throws {
        let helper = Helper(serves: false), c = try await ready(helper), open = Task { [bundle] in await c.open(bundle, by: .agent) }
        await until("the request") { self.requests(helper).count == 1 }
        helper.exit(137)
        let got = await open.value
        XCTAssertEqual(got, .failure(.failed("The helper for app blocks ended.")))
        await c.stop()
        await until("told") { !self.late.now.isEmpty }
        XCTAssertEqual(late.now, [bundle])
    }

    func testNewsBeforeReadyIsNonsense() async throws {
        let helper = Helper(serves: false), c = client(helper.spawner), start = Task { [bundle] in await c.open(bundle, by: .agent) }
        await until("hello") { helper.heard() == [.hello(serial: 9)] }
        helper.say(.news(.ended(app)))
        let got = await start.value
        XCTAssertEqual(got, .failure(.ended))
        XCTAssertEqual(news.now, [])
        await c.stop()
    }

    func testTheRealProgramWithMadeUpAppsOpensAndQuits() async throws {
        let url = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ProsperAppStage")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url.path), "no ProsperAppStage in the build folder")
        let c = client(StageProcess.spawner(executable: url.path, arguments: ["--fake-display", "--any-parent"]))
        let opened = await c.open(bundle, by: .agent)
        XCTAssertEqual(opened, .success(.opened(app, windows: 1)))
        let quit = await c.quit(app)
        XCTAssertEqual(quit, .success(.ended))
        await c.stop()
        XCTAssertEqual(gone.now, [])
    }
}

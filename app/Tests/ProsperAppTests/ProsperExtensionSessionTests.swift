import Foundation
import XCTest
@testable import ProsperExtensionKit

/// #2625: the mode (b) client lifecycle on fakes (no XPC, no broker): backoff 1 s doubling to 30 s on an injected clock,
/// "host is back" cutting a wait short, a new client and a resubscribe per connection, and "refused" after three
/// failed sends in a row.
final class ProsperExtensionSessionTests: XCTestCase {

    /// A link whose replies come from `answer` (nil: the send fails as a refused peer's does).
    final class FakeLink: ProsperExtensionLink, @unchecked Sendable {
        private let lock = NSLock()
        private var ended = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var sentOps: [String] = []
        let pushes: AsyncStream<Data>
        private let pushContinuation: AsyncStream<Data>.Continuation
        private let answer: @Sendable (Request) -> Reply?

        struct Refused: Error {}

        init(answer: @escaping @Sendable (Request) -> Reply? = { .success(id: $0.id, result: .object([:])) }) {
            self.answer = answer
            (pushes, pushContinuation) = AsyncStream.makeStream(of: Data.self)
        }

        var ops: [String] { lock.withLock { sentOps } }

        func send(_ envelope: Data) async throws -> Data {
            guard case .request(let r) = try Envelope.decode(envelope) else { throw Refused() }
            lock.withLock { sentOps.append(r.op.rawValue) }
            guard let reply = answer(r) else { throw Refused() }
            return try Envelope.reply(reply).encoded()
        }

        /// #2668: the files.open requests that came through `open(_:)` (never through `send`).
        var opened: [Request] { lock.withLock { openedRequests } }
        private var openedRequests: [Request] = []

        /// Answers like the host's `open(_:reply:)`: the reply envelope and, on success only, a handle (on /dev/null).
        func open(_ envelope: Data) async throws -> (reply: Data, handle: FileHandle?) {
            guard case .request(let r) = try Envelope.decode(envelope) else { throw Refused() }
            lock.withLock { openedRequests.append(r) }
            guard let reply = answer(r) else { throw Refused() }
            var handle: FileHandle?
            if case .success = reply.outcome { handle = FileHandle(forReadingAtPath: "/dev/null") }
            return (try Envelope.reply(reply).encoded(), handle)
        }

        func closed() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if ended { return true }
                    waiters.append(c)
                    return false
                }
                if now { c.resume() }
            }
        }

        func cancel() { end() }

        /// #2672: one push from the host.
        func push(_ p: Push) { pushContinuation.yield(try! Envelope.push(p).encoded()) }

        func end() {
            let w: [CheckedContinuation<Void, Never>] = lock.withLock {
                guard !ended else { return [] }
                ended = true
                defer { waiters.removeAll() }
                return waiters
            }
            pushContinuation.finish()
            for c in w { c.resume() }
        }
    }

    /// Hands out scripted results in order; past the script, the last one again (a new link each time for `.link`).
    final class FakeConnector: ProsperExtensionConnector, @unchecked Sendable {
        enum Step { case fail, link(@Sendable () -> FakeLink) }
        private let lock = NSLock()
        private var steps: [Step]
        private var made: [FakeLink] = []
        private var count = 0
        let hostIsBack: Bool

        init(_ steps: [Step], hostIsBack: Bool = false) { self.steps = steps; self.hostIsBack = hostIsBack }

        var connects: Int { lock.withLock { count } }
        var links: [FakeLink] { lock.withLock { made } }

        struct NoHost: Error {}

        func connect() async throws -> any ProsperExtensionLink {
            let step: Step = lock.withLock {
                count += 1
                return steps.count > 1 ? steps.removeFirst() : steps[0]
            }
            switch step {
            case .fail: throw NoHost()
            case .link(let make):
                let l = make()
                lock.withLock { made.append(l) }
                return l
            }
        }

        func waitForHost() async {
            if hostIsBack { return }
            // Never answers by itself; returns when the session's pause cancels it.
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
        }
    }

    /// Records each wait; `blocks` makes a wait last until cancelled (so only "host is back" can end it).
    final class FakeClock: ProsperExtensionClock, @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Int] = []
        let blocks: Bool
        init(blocks: Bool = false) { self.blocks = blocks }
        var waits: [Int] { lock.withLock { list } }
        func sleep(seconds: Int) async throws {
            lock.withLock { list.append(seconds) }
            if blocks { while !Task.isCancelled { try await Task.sleep(nanoseconds: 5_000_000) } }
            await Task.yield()
        }
    }

    /// Polls the session's state for `want`, under a deadline (no stream iterator: dropping one ends an AsyncStream).
    private func reach(_ s: ProsperExtensionSession, _ want: (ProsperExtensionSession.State) -> Bool,
                       timeout: Double = 5) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if want(await s.state) { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    func testBackoffDoublesFromOneToThirtyAndResets() {
        var b = ReconnectBackoff()
        XCTAssertEqual((0..<8).map { _ in b.take() }, [1, 2, 4, 8, 16, 30, 30, 30])
        b.reset()
        XCTAssertEqual(b.take(), 1)
    }

    func testReconnectWaitsFollowTheBackoffOnTheInjectedClock() async {
        let clock = FakeClock()
        let c = FakeConnector([.fail, .fail, .fail, .fail, .fail, .fail, .fail, .link { FakeLink() }])
        let s = ProsperExtensionSession(connector: c, clock: clock)
        await s.start()
        let ok = await reach(s) { $0 == .connected }
        XCTAssertTrue(ok)
        XCTAssertEqual(clock.waits, [1, 2, 4, 8, 16, 30, 30])
        await s.stop()
    }

    func testTheBackoffStartsAgainAfterAConnection() async {
        let clock = FakeClock()
        let c = FakeConnector([.fail, .fail, .link { FakeLink() }, .fail, .link { FakeLink() }])
        let s = ProsperExtensionSession(connector: c, clock: clock)
        await s.start()
        let first = await reach(s) { $0 == .connected }
        XCTAssertTrue(first)
        c.links.last?.end()   // the host quit
        let second = await reach(s) { $0 == .connected && c.connects >= 5 }
        XCTAssertTrue(second)
        XCTAssertEqual(clock.waits, [1, 2, 1, 2], "a connection resets the backoff: after it ends the waits start at 1 again")
        await s.stop()
    }

    func testHostIsBackCutsTheWaitShort() async {
        let clock = FakeClock(blocks: true)
        let c = FakeConnector([.fail, .link { FakeLink() }], hostIsBack: true)
        let s = ProsperExtensionSession(connector: c, clock: clock)
        await s.start()
        let ok = await reach(s) { $0 == .connected }
        XCTAssertTrue(ok, "the clock never ends its wait: only the broker's push can")
        XCTAssertEqual(clock.waits, [1])
        await s.stop()
    }

    func testEachConnectionGetsANewClientAndResubscribes() async {
        let c = FakeConnector([.link { FakeLink() }])
        let s = ProsperExtensionSession(connector: c, clock: FakeClock(), events: [.sessionsChanged])
        await s.start()
        var it = s.connections.makeAsyncIterator()
        let a = await it.next()
        c.links.last?.end()
        let b = await it.next()
        guard let a, let b else { return XCTFail("two connections") }
        XCTAssertFalse(a.client === b.client, "close() is final: a reconnect makes a new client")
        XCTAssertEqual(a.streams.count, 1)
        XCTAssertEqual(b.streams.count, 1)
        XCTAssertEqual(c.links.count, 2)
        XCTAssertEqual(c.links.first?.ops, ["subscribe"])
        XCTAssertEqual(c.links.last?.ops, ["subscribe"])
        await s.stop()
    }

    func testThreeFailedSendsInARowReportRefusedAndStop() async throws {
        let c = FakeConnector([.link { FakeLink(answer: { _ in nil }) }])
        let s = ProsperExtensionSession(connector: c, clock: FakeClock(), events: [.sessionsChanged])
        await s.start()
        let ok = await reach(s) { $0 == .refused }
        XCTAssertTrue(ok)
        let failed = await s.failedSends
        XCTAssertEqual(failed, 3)
        XCTAssertEqual(c.connects, 3, "no attempt after refused")
        do {
            _ = try await s.call(.sessionsList)
            XCTFail("refused is final")
        } catch let e as ProsperExtensionSessionError {
            XCTAssertEqual(e, .refused)
        }
    }

    func testAReplyResetsTheCountAndAHostErrorIsNotAFailedSend() async throws {
        let flaky = FakeLink(answer: { r in
            switch r.op {
            case .sessionsList: return nil
            case .prsList: return .failure(id: r.id, code: .notGranted, message: "no")
            default: return .success(id: r.id, result: .int(1))
            }
        })
        let c = FakeConnector([.link { flaky }])
        let s = ProsperExtensionSession(connector: c, clock: FakeClock())
        await s.start()
        let ok = await reach(s) { $0 == .connected }
        XCTAssertTrue(ok)
        for _ in 0..<2 { _ = try? await s.call(.sessionsList) }
        var failed = await s.failedSends
        XCTAssertEqual(failed, 2)
        _ = try? await s.call(.prsList)
        failed = await s.failedSends
        XCTAssertEqual(failed, 0, "ok:false is a reply")
        for _ in 0..<2 { _ = try? await s.call(.sessionsList) }
        let v = try await s.call(.ccpoolStatus)
        XCTAssertEqual(v, .int(1))
        failed = await s.failedSends
        XCTAssertEqual(failed, 0)
        let st = await s.state
        XCTAssertEqual(st, .connected)
        await s.stop()
    }

    // MARK: #2668: files.open through the session

    private func connected(_ link: FakeLink) async -> ProsperExtensionSession {
        let s = ProsperExtensionSession(connector: FakeConnector([.link { link }]), clock: FakeClock())
        await s.start()
        let ok = await reach(s) { $0 == .connected }
        XCTAssertTrue(ok)
        return s
    }

    func testOpenReturnsTheResultAndTheHandleThroughTheLinksOpen() async throws {
        let link = FakeLink(answer: { r in
            r.args["path"] == .string("/Users/example/lost") ? nil : .success(id: r.id, result: r.args)
        })
        let s = await connected(link)
        _ = try? await s.open(path: "/Users/example/lost", session: "api")
        var failed = await s.failedSends
        XCTAssertEqual(failed, 1)
        let got = try await s.open(path: "/Users/example/acme/notes.md", session: "api")
        XCTAssertEqual(got.result, .object(["session": .string("api"), "path": .string("/Users/example/acme/notes.md")]))
        XCTAssertTrue(got.handle != nil, "the handle comes back")
        try got.handle?.close()
        XCTAssertEqual(link.opened.map(\.op.rawValue), ["files.open", "files.open"])
        XCTAssertEqual(link.opened.last?.args["path"], .string("/Users/example/acme/notes.md"))
        XCTAssertEqual(link.opened.last?.args["session"], .string("api"))
        XCTAssertEqual(link.ops, [], "files.open never goes through send")
        failed = await s.failedSends
        XCTAssertEqual(failed, 0)
        await s.stop()
    }

    /// #2675: `close(_:)` closes the handle here and sends `files.close` with the id files.open answered, through
    /// `send`; a reply with no handle id still closes the handle and throws badResult, sending nothing.
    func testCloseClosesTheHandleAndSendsFilesCloseWithItsID() async throws {
        /// The ids the fake host has freed: a second close of one is not_found, as the host answers.
        final class Freed: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: Set<String> = []
            func take(_ id: String) -> Bool { lock.withLock { ids.insert(id).inserted } }
        }
        let freed = Freed()
        let link = FakeLink(answer: { r in
            switch r.op {
            case .filesOpen:
                var o = r.args.objectValue ?? [:]
                if r.args["path"] != .string("/Users/example/old") { o["handle"] = .string("f7") }   // old: a host before #2675
                return .success(id: r.id, result: .object(o))
            case .filesClose:
                return r.args["handle"] == .string("f7") && freed.take("f7")
                    ? .success(id: r.id, result: .object(["closed": .bool(true)]))
                    : .failure(id: r.id, code: .notFound, message: "no such open file handle")
            default: return .success(id: r.id, result: .object([:]))
            }
        })
        let s = await connected(link)
        let got = try await s.open(path: "/Users/example/acme/notes.md", session: "api")
        XCTAssertEqual(got.handleID, "f7")
        let done = try await s.close(got)
        XCTAssertEqual(done, FilesClosed(closed: true))
        XCTAssertEqual(link.ops, ["files.close"], "files.close goes through send")
        if let h = got.handle {
            XCTAssertThrowsError(try h.readToEnd(), "the local descriptor is closed")
        } else {
            XCTFail("a handle")
        }
        do {
            _ = try await s.close(got)
            XCTFail("a second close is the host's not_found")
        } catch let e as ProsperExtensionError {
            XCTAssertEqual(e, .host(ReplyError(code: .notFound, message: "no such open file handle")))
        }

        let old = try await s.open(path: "/Users/example/old", session: "api")
        XCTAssertTrue(old.handleID == nil)
        do {
            _ = try await s.close(old)
            XCTFail("no id: nothing to name")
        } catch let e as ProsperExtensionError {
            guard case .badResult = e else { return XCTFail("badResult, got \(e)") }
        }
        if let h = old.handle {
            XCTAssertThrowsError(try h.readToEnd(), "closed here even with no id")
        } else {
            XCTFail("a handle")
        }
        XCTAssertEqual(link.ops, ["files.close", "files.close"], "no id: nothing sent")
        await s.stop()
    }

    func testOpenHostErrorIsThrownAndResetsTheCount() async throws {
        let link = FakeLink(answer: { r in
            r.op == .filesOpen && r.args["path"] == .string("/Users/example/secret")
                ? .failure(id: r.id, code: .notGranted, message: "no")
                : nil
        })
        let s = await connected(link)
        for _ in 0..<2 { _ = try? await s.open(path: "/Users/example/other", session: "api") }
        var failed = await s.failedSends
        XCTAssertEqual(failed, 2)
        do {
            _ = try await s.open(path: "/Users/example/secret", session: "api")
            XCTFail("ok:false throws")
        } catch let e as ProsperExtensionError {
            XCTAssertEqual(e, .host(ReplyError(code: .notGranted, message: "no")))
        }
        failed = await s.failedSends
        XCTAssertEqual(failed, 0, "ok:false is a reply")
        let st = await s.state
        XCTAssertEqual(st, .connected)
        await s.stop()
    }

    func testOpenTransportErrorsCountTowardRefused() async throws {
        let s = await connected(FakeLink(answer: { _ in nil }))
        for _ in 0..<2 {
            do { _ = try await s.open(path: "/Users/example/a", session: "api"); XCTFail("transport error throws") } catch {}
        }
        var failed = await s.failedSends
        XCTAssertEqual(failed, 2)
        let before = await s.state
        XCTAssertEqual(before, .connected)
        do { _ = try await s.open(path: "/Users/example/a", session: "api"); XCTFail("transport error throws") } catch {}
        failed = await s.failedSends
        XCTAssertEqual(failed, 3)
        let after = await s.state
        XCTAssertEqual(after, .refused)
    }

    func testOpenWithoutAConnectionThrowsNotConnected() async {
        let s = ProsperExtensionSession(connector: FakeConnector([.fail]), clock: FakeClock())
        do {
            _ = try await s.open(path: "/Users/example/a", session: "api")
            XCTFail("not started")
        } catch let e as ProsperExtensionSessionError {
            XCTAssertEqual(e, .notConnected)
        } catch { XCTFail("\(error)") }
        let failed = await s.failedSends
        XCTAssertEqual(failed, 0, "not a failed send")
    }

    func testOpenOnARefusedOrStoppedSessionThrowsThatState() async throws {
        let refused = await connected(FakeLink(answer: { _ in nil }))
        for _ in 0..<3 { _ = try? await refused.open(path: "/Users/example/a", session: "api") }
        do {
            _ = try await refused.open(path: "/Users/example/a", session: "api")
            XCTFail("refused is final")
        } catch let e as ProsperExtensionSessionError {
            XCTAssertEqual(e, .refused)
        } catch { XCTFail("\(error)") }
        let link = FakeLink()
        let stopped = await connected(link)
        await stopped.stop()
        do {
            _ = try await stopped.open(path: "/Users/example/a", session: "api")
            XCTFail("stopped is final")
        } catch let e as ProsperExtensionSessionError {
            XCTAssertEqual(e, .stopped)
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(link.opened.count, 0, "nothing was sent")
    }

    // MARK: #2672: typed calls and terminal streams through the session

    /// #2672: the typed `call` encodes the args and decodes the result through the session's bookkeeping; a reply that
    /// does not decode is badResult (not a failed send).
    func testTypedCallEncodesArgsAndDecodesTheResult() async throws {
        let link = FakeLink(answer: { r in
            switch r.op {
            case .questionsAnswer:
                guard r.args == .object(["session": .string("api"), "qid": .string("q7"), "text": .string("yes")]) else {
                    return .failure(id: r.id, code: .failed, message: "questions.answer needs {session, qid, text}")
                }
                return .success(id: r.id, result: .object(["delivered": .bool(true)]))
            case .sessionsStop: return .success(id: r.id, result: .string("not an object"))
            default: return nil
            }
        })
        let s = await connected(link)
        let delivered = try await s.call(.questionsAnswer, AnswerArgs(session: "api", qid: "q7", text: "yes"),
                                         as: AnswerDelivered.self)
        XCTAssertEqual(delivered, AnswerDelivered(delivered: true))
        do {
            _ = try await s.call(.sessionsStop, SessionName(name: "api"), as: SessionStopped.self)
            XCTFail("decoded")
        } catch let e as ProsperExtensionError {
            guard case .badResult = e else { return XCTFail("\(e)") }
        }
        let failed = await s.failedSends
        XCTAssertEqual(failed, 0)
        XCTAssertEqual(link.ops, ["questions.answer", "sessions.stop"])
        await s.stop()
    }

    /// #2672: `attachTerminal` attaches on the current connection's client (its output reaches the stream), a transport
    /// failure counts toward refused and a host refusal does not, and a session not connected throws notConnected.
    func testAttachTerminalGoesThroughTheCurrentConnection() async throws {
        let link = FakeLink(answer: { r in
            guard r.op == .terminalAttach else { return .success(id: r.id, result: .object(["stream": .string("t1"), "unacked": .int(0)])) }
            switch r.args["session"]?.stringValue {
            case "api": return .success(id: r.id, result: .object(["stream": .string("t1"), "cols": .int(80), "rows": .int(24)]))
            case "api-qa": return .failure(id: r.id, code: .outOfScope, message: "outside the scope")
            default: return nil
            }
        })
        let s = await connected(link)
        _ = try? await s.attachTerminal(session: "lost", cols: 80, rows: 24)
        var failed = await s.failedSends
        XCTAssertEqual(failed, 1)
        _ = try? await s.attachTerminal(session: "api-qa", cols: 80, rows: 24)
        failed = await s.failedSends
        XCTAssertEqual(failed, 0, "ok:false is a reply")
        let stream = try await s.attachTerminal(session: "api", cols: 80, rows: 24, mode: .active)
        XCTAssertEqual(stream.id, "t1")
        XCTAssertEqual(stream.mode, .active)
        link.push(Push(event: .terminalOutput, seq: 1, data: .object([
            "stream": .string("t1"), "seq": .int(1), "data": .string(Data("hi".utf8).base64EncodedString())])))
        let updates = stream.updates
        let got = await withTaskGroup(of: ProsperTerminalStream.Update?.self) { group -> ProsperTerminalStream.Update? in
            group.addTask { var it = updates.makeAsyncIterator(); return await it.next() }
            group.addTask { try? await Task.sleep(nanoseconds: 5_000_000_000); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        XCTAssertEqual(got, .output(Data("hi".utf8)))
        await s.stop()

        let idle = ProsperExtensionSession(connector: FakeConnector([.fail]), clock: FakeClock())
        do {
            _ = try await idle.attachTerminal(session: "api", cols: 80, rows: 24)
            XCTFail("not started")
        } catch let e as ProsperExtensionSessionError {
            XCTAssertEqual(e, .notConnected)
        }
    }

    // MARK: #2654 n1: the client pins Prosper

    func testHostPinRequirementPinsAnchorIdentifierAndTeam() {
        XCTAssertEqual(ProsperHostPin.requirement(team: "ABCDE12345"),
                       #"anchor apple generic and identifier "eu.illegible.prosper" and certificate leaf[subject.OU] = "ABCDE12345""#)
        XCTAssertEqual(ProsperHostPin.requirement(team: "ABCDE12345", identifier: ProsperExtensionXPC.brokerIdentifier),
                       #"anchor apple generic and identifier "eu.illegible.prosper.extensions" and certificate leaf[subject.OU] = "ABCDE12345""#)
        for none in [nil, "", "abcde12345", "ABCDE1234", "ABCDE123456", #"X" or anchor"#] {
            XCTAssertEqual(ProsperHostPin.requirement(team: none), #"identifier "eu.illegible.prosper""#,
                           "no usable team: identifier only (\(none ?? "nil"))")
        }
        // A release-built client pins Prosper's own team, whatever team signed the client; a DEBUG one pins none.
        XCTAssertEqual(ProsperHostPin.pinnedTeam(debug: false), "V5XV3994L8")
        XCTAssertTrue(ProsperHostPin.pinnedTeam(debug: true) == nil)
        XCTAssertEqual(ProsperHostPin.requirement(team: ProsperHostPin.pinnedTeam(debug: false)),
                       #"anchor apple generic and identifier "eu.illegible.prosper" and certificate leaf[subject.OU] = "V5XV3994L8""#)
        XCTAssertEqual(ProsperHostPin.requirement(team: ProsperHostPin.pinnedTeam(debug: false),
                                                  identifier: ProsperExtensionXPC.brokerIdentifier),
                       #"anchor apple generic and identifier "eu.illegible.prosper.extensions" and certificate leaf[subject.OU] = "V5XV3994L8""#)
        XCTAssertEqual(ProsperHostPin.requirement(team: ProsperHostPin.pinnedTeam(debug: true)),
                       #"identifier "eu.illegible.prosper""#)
        XCTAssertTrue(ProsperHostPin.current.contains(#"identifier "eu.illegible.prosper""#))
        XCTAssertFalse(ProsperHostPin.current.contains("extensions"))
        XCTAssertTrue(ProsperHostPin.broker.contains(#"identifier "eu.illegible.prosper.extensions""#),
                      "the broker is pinned by its own identifier")
    }

    private final class FakePinned: HostPinnedConnection {
        var calls: [String] = []
        func setCodeSigningRequirement(_ requirement: String) { calls.append("req:\(requirement)") }
        func resume() { calls.append("resume") }
    }

    func testPinAndResumeSetsTheRequirementBeforeResume() {
        let c = FakePinned()
        ProsperHostPin.pinAndResume(c, requirement: "R")
        XCTAssertEqual(c.calls, ["req:R", "resume"])
    }

    /// Every NSXPCConnection the client makes goes through pinAndResume, and none is resumed bare.
    func testEveryClientConnectionIsPinnedBeforeResume() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = app.appendingPathComponent("ExtensionKit/Sources/ProsperExtensionKit/ProsperExtensionSession.swift")
        let code = try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        let made = code.filter { $0.contains("NSXPCConnection(") }.count
        let pinned = code.filter { $0.contains("ProsperHostPin.pinAndResume(") }.count
        XCTAssertEqual(made, 4, "the link, the connector's broker and front, and waitForHost's broker")
        XCTAssertEqual(pinned, made)
        let bare = code.filter { $0.range(of: #"\b(broker|frontConnection|connection)\.resume\(\)"#, options: .regularExpression) != nil }
        XCTAssertEqual(bare, [])
    }
}

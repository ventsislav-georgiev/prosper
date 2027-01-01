import AppKit
import CryptoKit
import ProsperControl
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperWebBlock

/// #3253: a made-up clock, phone and block for the requests.
@MainActor final class SignInRig {
    let signIns: WebSignIns
    /// How often the timer has begun to wait: its task starts in a later turn than the call that made it.
    var naps = 0
    var later: Duration = .zero, date = Date(timeIntervalSince1970: 1_800_000_000)
    let start = ContinuousClock.now
    var rung: [String] = [], starts: [WebSignInStart] = [], closed: [String] = [], notes: [String] = []
    var held = 0, letGo = 0
    var live: Set<String> = ["api", "api-qa", "db"], ended: Set<String> = [], isOn = true
    /// The blocks that do not close.
    var stuck: Set<String> = []
    /// The next open answers only once this is false.
    var holdsOpen = false, opensNone = false
    var stored: Data?
    private var ids = 0

    init(_ signIns: WebSignIns = WebSignIns(), stored: Data? = nil) {
        (self.signIns, self.stored) = (signIns, stored)
        let s = signIns
        s.clock = { [unowned self] in start + later }
        s.date = { [unowned self] in date }
        s.isOn = { [unowned self] in isOn }
        s.isLive = { [unowned self] in live.contains($0) }
        s.hasEnded = { [unowned self] in ended.contains($0) }
        s.note = { [unowned self] in notes.append($0) }
        s.load = { [unowned self] in self.stored }
        s.save = { [unowned self] in self.stored = $0 }
        s.calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC") ?? .gmt; return c }()
        s.newID = { [unowned self] in ids += 1; return "\($0)\(ids)" }
        s.nap = { [weak self] wait in
            guard let end = self.map({ $0.later + wait }) else { return await Self.never() }
            self?.naps += 1
            while !Task.isCancelled {
                guard let self else { return await Self.never() }
                if self.later >= end { return }
                try? await Task.sleep(for: .milliseconds(3))
            }
        }
        s.seams.ring = { [unowned self] in rung.append($0) }
        s.seams.awake = { [unowned self] in held += 1; return { [unowned self] in letGo += 1 } }
        s.seams.open = { [weak self] start in
            guard let self else { await Self.never(); return nil }
            defer { DispatchQueue.main.async { withExtendedLifetime(self) {} } }   // what follows in the same turn asks the rig too
            starts.append(start)
            let block = "w-\(starts.count)"
            while holdsOpen { try? await Task.sleep(for: .milliseconds(2)) }
            return opensNone ? nil : block
        }
        s.seams.close = { [unowned self] in
            if stuck.contains($0) { return false }
            closed.append($0)
            return true
        }
    }

    /// A row can end while a block opens or a timer runs. The requests live as long as that, and nobody answers them any more.
    private static func never() async { try? await Task.sleep(for: .seconds(3600)) }

    func passes(_ time: Duration) {
        later += time
        date += time / .seconds(1)
    }

    func ask(_ name: String = "work-vault", _ session: String = "api") throws -> WebSignInRequest {
        try signIns.ask(for: name, session: session, folder: nil)
    }
    func code(_ name: String = "work-vault", _ session: String = "api") -> String {
        do { _ = try ask(name, session); return "none" } catch { return (error as? ControlError)?.code ?? "?" }
    }

    static func raw(_ name: String = "work-vault", strict: Bool = false) -> WebSignInTarget.Raw {
        .init(name: name, start: "https://shop.example/ui/", sites: ["shop.example", "login.shop.example"], signin: ["other.test"], parts: ["cdn.example"], strict: strict)
    }

    /// Opened, with its block.
    func page(_ name: String = "work-vault", _ session: String = "api") async throws -> WebSignInRequest {
        let request = try ask(name, session)
        XCTAssertEqual(signIns.open(request.id, Self.raw(name), by: "n-phone"), .state(.page))
        await until { request.block != nil }
        return request
    }
    /// The block's page asks.
    @discardableResult func question(_ request: WebSignInRequest, from host: String = PasskeySample.host) throws -> UUID {
        let id = UUID(), rp = host == PasskeySample.host ? "shop.example" : host
        let ask = try PasskeyAsk(message: PasskeySample.message(["rpId": rp]), from: PasskeySample.origin(host), hosts: [host], secondsLeft: 300)
        try XCTUnwrap(starts.last).signIn.asks(WebPasskeyQuestion(id: id, ask: ask))
        return id
    }
    func ends(_ id: UUID, _ why: WebPasskeyEnd) throws { try XCTUnwrap(starts.last).signIn.ended(id, why) }
    func sent(_ request: WebSignInRequest, from host: String = PasskeySample.host) throws { try ends(try question(request, from: host), .answered) }
    func login(_ name: String = "work-vault", _ session: String = "api") async throws -> WebSignInRequest {
        let request = try await page(name, session)
        try sent(request)
        signIns.landed(try XCTUnwrap(request.block), on: "shop.example")
        XCTAssertEqual(request.state, .signedIn)
        return request
    }

    func until(_ met: () -> Bool, line: UInt = #line) async {
        let end = ContinuousClock.now + .seconds(5)
        while !met(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(met(), "did not come", line: line)
    }
}

/// #3253: the requests and their limits; no page and no phone.
@MainActor final class WebSignInsTests: XCTestCase {
    private typealias State = WebSignInState

    // MARK: states

    func testAWholeSignIn() async throws {
        let r = SignInRig(), request = try r.ask()
        XCTAssertEqual(request.state, .waiting)
        XCTAssertEqual(r.rung, [request.id])
        XCTAssertEqual(r.held, 0, "nothing is held while the phone rings")
        r.holdsOpen = true
        XCTAssertEqual(r.signIns.open(request.id, SignInRig.raw(), by: "n-phone"), .state(.page))
        XCTAssertEqual(r.signIns.open(request.id, SignInRig.raw(), by: "n-phone"), .state(.page), "sent again")
        XCTAssertEqual(r.held, 1)
        XCTAssertNil(request.block)
        r.holdsOpen = false
        await r.until { request.block == "w-1" }
        XCTAssertEqual(r.starts.count, 1, "one block")
        XCTAssertEqual(r.starts.last?.signIn.hosts, ["shop.example", "login.shop.example", "other.test"], "no host of a part asks")
        XCTAssertEqual(r.starts.last?.signIn.ends, r.start + .seconds(480))
        r.signIns.landed("w-1", on: "shop.example")
        XCTAssertEqual(request.state, .page, "the start page is on a site too; that is no landing")
        let q = try r.question(request)
        XCTAssertEqual(request.state, .question)
        let raw = PasskeyAnswer.Raw(keyId: Data(), clientDataJSON: Data(), authenticatorData: Data(), signature: Data(), userHandle: nil)
        XCTAssertEqual(r.signIns.answer(request.id, UUID(), raw), .gone, "of another question")
        try r.ends(q, .answered)
        XCTAssertEqual(request.state, .sent)
        XCTAssertEqual(r.signIns.answer(request.id, q, raw), .taken, "sent again")
        r.signIns.landed("w-1", on: "other.test")
        XCTAssertEqual(request.state, .sent, "a sign-in host is no landing")
        r.signIns.landed("w-1", on: "a.shop.example")
        XCTAssertEqual(request.state, .sent)
        XCTAssertEqual(r.letGo, 0)
        r.signIns.landed("w-1", on: "shop.example")
        XCTAssertEqual(request.state, .signedIn)
        XCTAssertEqual([r.held, r.letGo], [1, 1])
        XCTAssertEqual(r.signIns.logins.map(\.id), [request.id])
        XCTAssertNotNil(request.login)
        try r.question(request)
        XCTAssertEqual(request.state, .signedIn, "a login asks the phone nothing")
        XCTAssertEqual(r.notes, ["waiting", "page", "question", "sent", "signed_in"])
        XCTAssertTrue(r.closed.isEmpty)
    }

    /// Each way out, from each state it is there in: the state, the block closed once, the Mac let go of once.
    func testEveryWayOutOfEveryState() async throws {
        typealias End = @MainActor (SignInRig, WebSignInRequest) throws -> Void
        let gone: [(String, State, State?, End)] = [
            ("session ended", .gone, nil, { r, _ in r.ended = ["api"]; r.signIns.tick() }),
            ("switch off", .gone, nil, { r, _ in r.isOn = false; r.signIns.tick() }),
            ("all ended", .gone, nil, { r, _ in r.signIns.endAll() }),
        ]
        let broken: [(String, State, State?, End)] = [
            ("crash", .failed, .gone, { r, _ in try XCTUnwrap(r.starts.last).signIn.crashed() }),
            ("lost page", .failed, .gone, { r, q in r.signIns.lost(try XCTUnwrap(q.block)) }),
        ]
        let no: [(String, State, State?, End)] = [("refused", .refused, nil, { r, q in r.signIns.refuse(q.id, quiet: .short) })]
        func late(_ state: State) -> [(String, State, State?, End)] { [("late", state, nil, { r, q in
            r.passes(try XCTUnwrap(q.until) - (r.start + r.later) - .seconds(1)); r.signIns.tick()
            XCTAssertFalse(q.state.isOver, "a second before")
            r.passes(.seconds(1)); r.signIns.tick()
        })] }
        let question: [(String, State, State?, End)] = [
            ("no key", .noPasskey, nil, { r, q in r.signIns.hasNoPasskey(q.id, try XCTUnwrap(q.question?.id)) }),
            ("no site", .notASite, nil, { r, q in r.signIns.isNoSite(q.id, try XCTUnwrap(q.question?.id)) }),
            ("time over", .timedOut, nil, { r, q in try r.ends(try XCTUnwrap(q.question?.id), .timeOver) }),
            ("no", .refused, nil, { r, q in try r.ends(try XCTUnwrap(q.question?.id), .refused) }),
        ]
        let states: [(State, [(String, State, State?, End)])] = [
            (.waiting, gone + no + late(.timedOut)), (.page, gone + broken + no + late(.timedOut)),
            (.question, gone + broken + no + question + late(.timedOut)), (.sent, gone + broken + no + late(.failed)), (.signedIn, gone + broken),
        ]
        for (state, ends) in states {
            for (name, want, ofLogin, end) in ends {
                let r = SignInRig(), what = "\(state.rawValue), \(name)"
                let request = switch state {
                case .waiting: try r.ask()
                case .signedIn: try await r.login()
                default: try await r.page()
                }
                if state == .question { try r.question(request) }
                if state == .sent { try r.sent(request) }
                XCTAssertEqual(request.state, state, what)
                try end(r, request)
                XCTAssertEqual(request.state, state == .signedIn ? ofLogin ?? want : want, what)
                let had = state == .waiting ? 0 : 1
                XCTAssertEqual(r.closed.count, had, what)
                XCTAssertEqual([r.held, r.letGo], [had, had], what)
                XCTAssertNil(request.block, what)
                XCTAssertTrue(request.question == nil, what)
                let notes = r.notes
                r.signIns.refuse(request.id, quiet: .day)
                r.signIns.endAll()
                XCTAssertEqual(r.notes, notes, "\(what): over once")
                XCTAssertEqual(r.closed.count, had, what)
                if let start = r.starts.last {
                    let no = WebPasskeyQuestion(id: UUID(), ask: try PasskeySample.ask())
                    start.signIn.asks(no)
                    start.signIn.crashed()
                    XCTAssertEqual(r.notes, notes, "\(what): late news of the block")
                }
            }
        }
    }

    func testAQuestionThePageTookBack() async throws {
        let r = SignInRig(), request = try await r.page()
        for why in [WebPasskeyEnd.stopped, .left] {
            let q = try r.question(request)
            try r.ends(q, why)
            XCTAssertEqual(request.state, .page)
            r.signIns.hasNoPasskey(request.id, q)
            XCTAssertEqual(request.state, .page, "an answer to a question that is over")
        }
        try r.sent(request)
        for why in [WebPasskeyEnd.stopped, .left] {
            let q = try r.question(request)
            XCTAssertEqual(request.state, .question, "the site asks once more after an answer")
            try r.ends(q, why)
            XCTAssertEqual(request.state, .sent, "it has a signature already: never the page again")
        }
        r.passes(WebSignIns.untilLanding - .seconds(1))
        r.signIns.tick()
        r.signIns.landed("w-1", on: "shop.example")
        XCTAssertEqual(request.state, .signedIn, "and it can still land")
    }

    func testABlockThatIsClosedByItsCommand() async throws {
        let r = SignInRig(), early = try await r.page()
        r.signIns.closed("w-1")
        XCTAssertEqual(early.state, .failed)
        let login = try await r.login()
        r.signIns.closed("w-2")
        XCTAssertEqual(login.state, .gone)
        XCTAssertTrue(r.closed.isEmpty, "closed already")
        XCTAssertEqual([r.held, r.letGo], [2, 2])
    }

    // MARK: the open of the block

    func testNoBlockComes() async throws {
        let r = SignInRig(), request = try r.ask()
        r.opensNone = true
        _ = r.signIns.open(request.id, SignInRig.raw(), by: "n-phone")
        await r.until { request.state == .failed }
        XCTAssertEqual([r.held, r.letGo], [1, 1])
        // As it is in every build today.
        let bare = WebSignInSeams()
        let start = try XCTUnwrap(r.starts.last)
        let block = await bare.open(start)
        XCTAssertNil(block, "no block without its lists")
    }

    func testEndedWhileTheBlockOpens() async throws {
        for isStuck in [false, true] {
            let r = SignInRig(), request = try r.ask()
            r.holdsOpen = true
            if isStuck { r.stuck = ["w-1"] }
            _ = r.signIns.open(request.id, SignInRig.raw(), by: "n-phone")
            await r.until { r.starts.count == 1 }
            r.ended = ["api"]
            r.signIns.tick()
            XCTAssertEqual(request.state, .gone)
            XCTAssertEqual(r.letGo, 1)
            r.holdsOpen = false
            await r.until { isStuck ? request.state == .failed : r.closed == ["w-1"] }
            XCTAssertEqual(r.signIns.isStuck("w-1"), isStuck)
            XCTAssertEqual(r.letGo, 1)
        }
    }

    func testABlockThatDoesNotClose() async throws {
        let r = SignInRig(), request = try await r.login(), login = try XCTUnwrap(request.login)
        r.stuck = ["w-1"]
        XCTAssertFalse(r.signIns.end(login: login))
        XCTAssertEqual(request.state, .failed)
        XCTAssertTrue(r.signIns.isStuck("w-1"))
        r.passes(.seconds(2 * 3600))
        r.signIns.tick()
        XCTAssertTrue(r.signIns.isStuck("w-1"), "not forgotten")
        XCTAssertFalse(r.signIns.end(login: login), "still there")
        r.stuck = []
        XCTAssertTrue(r.signIns.end(login: login))
        XCTAssertFalse(r.signIns.isStuck("w-1"))
        XCTAssertEqual(r.closed, ["w-1"])
        XCTAssertTrue(r.signIns.end(login: login), "twice")
        XCTAssertTrue(r.signIns.end(login: "lo-none"))
    }

    // MARK: who has which

    func testOneAtATimeAndTheSameTwice() async throws {
        let r = SignInRig(), first = try r.ask()
        XCTAssertTrue(try r.ask() === first)
        let second = try r.ask("work-vault", "api-qa"), third = try r.ask("shop", "api")
        XCTAssertFalse(second === first)
        XCTAssertEqual(r.rung, [first.id])
        XCTAssertEqual(r.signIns.open(second.id, SignInRig.raw(), by: "n-phone"), .gone, "not its turn")
        r.signIns.refuse(second.id, quiet: .short)
        XCTAssertEqual(second.state, .waiting, "not its turn")
        r.passes(.seconds(29 * 60))
        _ = r.signIns.open(first.id, SignInRig.raw(), by: "n-phone")
        await r.until { first.block != nil }
        XCTAssertTrue(try r.ask() === first)
        try r.sent(first)
        r.signIns.landed("w-1", on: "shop.example")
        XCTAssertTrue(try r.ask() === first, "the login it has")
        XCTAssertEqual(r.rung, [first.id, second.id])
        r.passes(.seconds(30 * 60 - 1))
        r.signIns.tick()
        XCTAssertEqual(second.state, .waiting, "its half hour begins with its turn")
        r.passes(.seconds(1))
        r.signIns.tick()
        XCTAssertEqual([second.state, third.state], [.timedOut, .waiting])
        XCTAssertEqual(r.rung, [first.id, second.id, third.id])
        XCTAssertNil(r.signIns.request(third.id, session: "api-qa", folder: nil), "of another session")
        XCTAssertNil(r.signIns.request(third.id, session: "api", folder: "/Users/example/other"), "of a namesake")
        XCTAssertTrue(r.signIns.request(third.id, session: "api", folder: nil) === third)
        XCTAssertFalse(try r.signIns.ask(for: "shop", session: "api", folder: "/Users/example/other") === third)
    }

    func testARefusalEndsTheLine() async throws {
        let r = SignInRig(), login = try await r.login("shop"), first = try r.ask(), second = try r.ask("work-vault", "api-qa")
        r.signIns.refuse(first.id, quiet: .short)
        XCTAssertEqual([first.state, second.state, login.state], [.refused, .refused, .signedIn])
        XCTAssertEqual(r.rung.count, 2, "the phone stays quiet")
        XCTAssertEqual(r.code(), "refused")
        XCTAssertTrue(try r.ask("shop") === login, "a login it has is no new question")
    }

    func testAMissingSession() async throws {
        let r = SignInRig(), request = try await r.login()
        r.live = []
        r.signIns.tick()
        r.passes(.seconds(59))
        r.signIns.tick()
        XCTAssertEqual(request.state, .signedIn)
        r.live = ["api"]
        r.signIns.tick()
        r.live = []
        r.passes(.seconds(1))
        r.signIns.tick()
        XCTAssertEqual(request.state, .signedIn, "it was there again")
        r.passes(.seconds(60))
        r.signIns.tick()
        XCTAssertEqual(request.state, .gone)
    }

    // MARK: limits

    func testTheSeventhInAnHour() async throws {
        let r = SignInRig()
        for n in 1...6 {
            _ = try r.ask("shop-\(n)")
            r.passes(.seconds(60))
        }
        XCTAssertEqual(r.code("shop-7"), "busy")
        XCTAssertEqual(r.code("shop-1"), "none", "the same one again does not count")
        r.passes(.seconds(3600 - 360 - 1))
        XCTAssertEqual(r.code("shop-7"), "busy", "a second before")
        r.passes(.seconds(1))
        XCTAssertEqual(r.code("shop-7"), "none")
        XCTAssertEqual(r.code("shop-8"), "busy", "only one place is free")
        XCTAssertEqual(r.notes.filter { $0.hasPrefix("limit") }, Array(repeating: "limit: 6 an hour", count: 3))
        let again = SignInRig(stored: r.stored)
        again.date = r.date
        XCTAssertEqual(again.code("shop-9"), "busy", "after a restart")
    }

    func testTheQuiet() async throws {
        let r = SignInRig()
        r.signIns.refuse(try r.ask().id, quiet: .short)
        r.passes(.seconds(899))
        let again = SignInRig(stored: r.stored)
        again.date = r.date
        for one in [r, again] {
            XCTAssertEqual(one.code(), "refused", "a second before")
            one.passes(.seconds(1))
            XCTAssertEqual(one.code(), "none")
        }
        // 1_800_000_000 is 08:00 UTC.
        let day = SignInRig()
        day.signIns.refuse(try day.ask().id, quiet: .day)
        day.passes(.seconds(16 * 3600 - 1))
        XCTAssertEqual(day.code(), "refused")
        day.passes(.seconds(1))
        XCTAssertEqual(day.code(), "none")
        let evening = SignInRig()
        evening.date += 16 * 3600 - 60
        evening.signIns.refuse(try evening.ask().id, quiet: .day)
        evening.passes(.seconds(899))
        XCTAssertEqual(evening.code(), "refused", "a minute before midnight it is 15 minutes all the same")
    }

    func testAClockSetBackLiftsNothing() throws {
        var l = WebSignInLimits()
        for _ in 1...6 { l.counts(at: 1000 * 3600) }
        XCTAssertEqual(l.hit(at: 10 * 3600), .hour)
        XCTAssertEqual(l.hit(at: 10 * 3600 + 3599), .hour)
        XCTAssertNil(l.hit(at: 11 * 3600), "and it does not last for years")
        l.refused(at: 1000 * 3600, for: 900)
        l = .init(stored: try JSONEncoder().encode(l), now: 10 * 3600)
        XCTAssertEqual(l.hit(at: 10 * 3600), .quiet)
        XCTAssertEqual(l.hit(at: 10 * 3600 + 899), .quiet)
        XCTAssertNil(l.hit(at: 10 * 3600 + 900))
        l.refused(at: 0, for: 50_000)
        l.refused(at: 10, for: 900)
        XCTAssertEqual(l.hit(at: 49_999), .quiet, "a short one does not end a long one")
        XCTAssertNil(l.hit(at: 50_000))
    }

    func testWhatIsStored() async throws {
        let r = SignInRig(), request = try await r.login("work-vault")
        r.signIns.refuse(try r.ask("shop").id, quiet: .short)
        let text = String(decoding: try XCTUnwrap(r.stored), as: UTF8.self)
        XCTAssertTrue(text.allSatisfy { !$0.isLetter } || Set(text.matches(of: /[A-Za-z]+/).map { String($0.0) }).isSubset(of: ["asked", "quietFrom", "quietFor", "e", "E"]), text)
        for word in ["work-vault", "shop", "api", request.id] { XCTAssertFalse(text.contains(word), word) }
        for bad in ["", "{", "[]", #"{"asked":[1e999],"quietFor":0}"#] {
            var l = WebSignInLimits(stored: Data(bad.utf8), now: 100)
            XCTAssertEqual(l.hit(at: 100), .quiet, bad)
            XCTAssertNil(l.hit(at: 1000), bad)
        }
        var huge = WebSignInLimits(stored: Data(#"{"asked":[-1e308,1e308,1],"quietFrom":1e308,"quietFor":1e308}"#.utf8), now: 100)
        XCTAssertEqual(huge.hit(at: 100), .quiet)
        XCTAssertNil(huge.hit(at: 100 + WebSignInLimits.longest))
    }

    func testAFourthLogin() async throws {
        let r = SignInRig()
        let one = try await r.login("one"), two = try await r.login("two")
        let third = try await r.page("three"), line = try r.ask("four")
        try r.sent(third)
        r.signIns.landed("w-3", on: "shop.example")
        XCTAssertEqual(r.signIns.logins.count, 3)
        XCTAssertEqual(line.state, .failed, "its turn came with three logins open")
        XCTAssertEqual(r.rung.count, 3)
        XCTAssertEqual(r.code("five"), "busy")
        XCTAssertTrue(r.signIns.end(login: try XCTUnwrap(two.login)))
        XCTAssertEqual([one.state, two.state], [.signedIn, .gone])
        XCTAssertEqual(r.code("five"), "none")
        XCTAssertEqual(r.rung.count, 4)
    }

    /// 5 minutes to the first question, then 3 for it, 8 in all; 2 from the answer to the landing.
    func testTheTimesAfterOpen() async throws {
        let r = SignInRig(), request = try await r.page()
        func left() -> Duration? { request.until.map { $0 - (r.start + r.later) } }
        XCTAssertEqual(left(), .seconds(300))
        r.passes(.seconds(60))
        let early = try r.question(request)
        XCTAssertEqual(left(), .seconds(240), "what is left of the five")
        try r.ends(early, .stopped)
        r.passes(.seconds(239))
        let late = try r.question(request)
        XCTAssertEqual(left(), .seconds(180))
        r.passes(.seconds(100))
        try r.ends(late, .stopped)
        let last = try r.question(request)
        XCTAssertEqual(left(), .seconds(81), "never over eight in all")
        try r.ends(last, .answered)
        XCTAssertEqual(left(), .seconds(120))
    }

    /// #3464: ten minutes from the first signature while a page waits for the person, and two when it goes on, but never later than these ten.
    func testTheTimeForThePersonHasOneEnd() async throws {
        let r = SignInRig(), request = try await r.page()
        func left() -> Duration? { request.until.map { $0 - (r.start + r.later) } }
        func waits() { r.signIns.waits("w-1", on: "https://other.test") }
        try r.sent(request, from: "other.test")
        XCTAssertEqual(left(), .seconds(120))
        r.passes(.seconds(30))
        waits()
        XCTAssertEqual(request.reason, WebSignIns.personsPage)
        XCTAssertEqual(left(), .seconds(570), "from the signature, not from the page")
        r.passes(.seconds(100))
        waits()
        XCTAssertEqual(left(), .seconds(470), "the same page again")
        r.signIns.arrived("w-1")
        XCTAssertEqual(left(), .seconds(120), "it goes on")
        r.passes(.seconds(20))
        waits()
        XCTAssertEqual(left(), .seconds(450), "a second page")
        for why in [WebPasskeyEnd.stopped, .left] {
            r.passes(.seconds(10))
            try r.ends(try r.question(request, from: "other.test"), why)
            XCTAssertEqual(left(), why == .stopped ? .seconds(440) : .seconds(430), "the page still waits")
        }
        r.passes(.seconds(30))
        try r.sent(request, from: "other.test")
        XCTAssertEqual(left(), .seconds(120), "a second signature")
        waits()
        XCTAssertEqual(left(), .seconds(400), "and the end is that of the first")
        r.passes(.seconds(340))
        r.signIns.arrived("w-1")
        XCTAssertEqual(left(), .seconds(60), "the earlier of the two")
        waits()
        r.passes(.seconds(59))
        r.signIns.tick()
        XCTAssertEqual(request.state, .sent)
        r.passes(.seconds(1))
        r.signIns.tick()
        XCTAssertEqual(request.state, .failed)
        XCTAssertEqual(request.reason, WebSignIns.broken)
        XCTAssertEqual(r.closed, ["w-1"])
    }

    /// #3464: a page that takes its question back again and again after the signature.
    func testQuestionsAfterTheSignatureDoNotMoveTheEnd() async throws {
        for why in [WebPasskeyEnd.stopped, .left] {
            let r = SignInRig(), request = try await r.page()
            try r.sent(request, from: "other.test")
            let end = r.start + .seconds(600)
            for _ in 0..<5 {
                r.passes(.seconds(100))
                try r.ends(try r.question(request, from: "other.test"), why)
                XCTAssertLessThanOrEqual(try XCTUnwrap(request.until), end)
            }
            XCTAssertEqual(request.until, end)
        }
    }

    /// #3464: the page that asked is one of a site and stays, with a living frame.
    func testASiteThatStaysIsLoadedAnewOnce() async throws {
        let r = SignInRig(), request = try await r.page(), s = r.signIns
        var asked = 0, holds = true, stays = false
        s.seams.stays = { _ in stays }
        s.seams.anew = { _ in asked += 1; while holds { try? await Task.sleep(for: .milliseconds(2)) } }
        try r.sent(request)
        r.passes(.seconds(20))
        s.tick()
        stays = true
        r.passes(.seconds(19))
        s.tick()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(asked, 0, "another page was there, so it waits anew")
        r.passes(.seconds(1))
        s.tick()
        await r.until { asked == 1 }
        try r.question(request)
        XCTAssertTrue(request.state == .sent && request.question == nil, "no question any more")
        r.passes(.seconds(40))
        s.tick()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(asked, 1, "once")
        XCTAssertEqual(request.state, .sent)
        holds = false
        await r.until { request.state == .failed }
        XCTAssertEqual(request.reason, WebSignIns.notAnew)
        XCTAssertEqual(r.closed, ["w-1"])
    }

    /// #3476: a sign-in host asked. The time counts from the arrival of the site's page, and no page of a sign-in host is loaded anew.
    func testASiteReachedFromASignInHostIsLoadedAnewOnce() async throws {
        let r = SignInRig(), request = try await r.page(), s = r.signIns
        var asked = 0, holds = true, stays = false
        s.seams.stays = { _ in stays }
        s.seams.anew = { _ in asked += 1; while holds { try? await Task.sleep(for: .milliseconds(2)) } }
        func still(_ count: Int, after time: Duration, _ what: String, line: UInt = #line) async {
            r.passes(time)
            s.tick()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(asked, count, what, line: line)
            XCTAssertEqual(request.state, .sent, what, line: line)
        }
        func personsPage() { stays = false; s.arrived("w-1"); s.waits("w-1", on: "https://other.test") }
        func sitesPage() { stays = true; s.arrived("w-1") }
        try r.sent(request, from: "other.test")
        personsPage()
        await still(0, after: .seconds(100), "the person is at it")
        await still(0, after: .seconds(10), "and goes on in the middle of a wait")
        sitesPage()
        await still(0, after: .zero, "not from the signature")
        await still(0, after: .seconds(19), "a second before")
        personsPage()
        await still(0, after: .seconds(300), "it went on to a sign-in host")
        XCTAssertTrue(request.needsPerson)
        sitesPage()
        await still(0, after: .seconds(19), "from the last arrival")
        await still(1, after: .seconds(1), "now")
        s.arrived("w-1")
        await still(1, after: .seconds(40), "once")
        XCTAssertEqual(request.until, r.start + .seconds(100 + 10 + 19 + 300 + 120), "the end does not move")
        holds = false
        await r.until { request.state == .failed }
        XCTAssertEqual(request.reason, WebSignIns.notAnew)
        XCTAssertEqual(r.closed, ["w-1"])
    }

    /// #3464: never on a page of a sign-in host, and never over a question that is open.
    func testWhatIsNotLoadedAnew() async throws {
        let r = SignInRig(), request = try await r.page(), s = r.signIns
        var asked = 0, stays = false
        s.seams.stays = { _ in stays }
        s.seams.anew = { _ in asked += 1 }
        try r.sent(request, from: "other.test")
        r.passes(.seconds(100))
        s.tick()
        stays = true
        try r.sent(request)
        let open = try r.question(request)
        r.passes(.seconds(30))
        s.tick()
        try r.ends(open, .stopped)
        s.tick()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(request.state, .sent)
        r.passes(.seconds(20))
        s.tick()
        await r.until { asked == 1 && request.state == .failed }
    }

    func testALoginNobodyUses() async throws {
        let r = SignInRig(), request = try await r.login()
        r.passes(.seconds(8 * 3600 - 1))
        r.signIns.tick()
        XCTAssertEqual(request.state, .signedIn)
        r.signIns.uses("w-1")
        r.passes(.seconds(8 * 3600 - 1))
        r.signIns.tick()
        XCTAssertEqual(request.state, .signedIn, "a command counts as use")
        r.passes(.seconds(1))
        r.signIns.tick()
        XCTAssertEqual(request.state, .gone)
        XCTAssertEqual(r.closed, ["w-1"])
    }

    /// Without a question from anyone: the timer.
    func testItEndsByItself() async throws {
        let r = SignInRig(), request = try r.ask()
        await r.until { r.naps > 0 }
        r.passes(.seconds(1800))
        await r.until { request.state == .timedOut }
    }

    func testAnEndedRequestAnswersForAnHour() async throws {
        let r = SignInRig(), request = try r.ask()
        r.signIns.endAll()
        r.passes(.seconds(3599))
        XCTAssertEqual(r.signIns.request(request.id, session: "api", folder: nil)?.state, .gone)
        r.passes(.seconds(1))
        XCTAssertNil(r.signIns.request(request.id, session: "api", folder: nil))
    }

    // MARK: targets

    private func refusal(_ change: (inout WebSignInTarget.Raw) -> Void, for name: String = "work-vault") -> WebSignInTarget.Refusal? {
        var raw = SignInRig.raw()
        change(&raw)
        do throws(WebSignInTarget.Refusal) { _ = try WebSignInTarget(raw, for: name); return nil } catch { return error }
    }

    func testTheNameOfATarget() {
        XCTAssertNil(refusal { _ in })
        XCTAssertEqual(refusal({ _ in }, for: "shop"), .name, "not the one that was asked for")
        for (name, isGood) in [("a", true), (String(repeating: "a", count: 64), true), ("A.b_c-9", true), ("", false), (String(repeating: "a", count: 65), false),
                               ("a b", false), ("https://a", false), ("a/b", false), ("\u{e9}", false), ("a\n", false)] {
            XCTAssertEqual(refusal({ $0.name = name }, for: name), isGood ? nil : .name, name)
        }
    }

    func testTheHostsAndTheStartOfATarget() {
        for host in ["a.xn--bcher-kva.example", "xn--bcher-kva.example"] { XCTAssertNil(refusal { $0.sites.append(host) }, host) }
        for host in ["", "example", "*.example.test", "Shop.example", "shop.example.", "192.0.2.1", "[2001:db8::1]", "shop.example:443", "https://shop.example",
                     "b\u{fc}cher.example", "localhost", "shop.example/", String(repeating: "a.", count: 126) + "example"] {
            XCTAssertEqual(refusal { $0.sites.append(host) }, .host, host)
            XCTAssertEqual(refusal { $0.signin.append(host) }, .host, host)
            XCTAssertEqual(refusal { $0.parts.append(host) }, .host, host)
        }
        XCTAssertEqual(refusal { $0.sites = [] }, .noSites)
        XCTAssertNil(refusal { $0.signin = [] }, "a site can ask itself")
        XCTAssertNil(refusal { $0.parts = (1...37).map { "p\($0).example" } })
        XCTAssertEqual(refusal { $0.parts = (1...38).map { "p\($0).example" } }, .tooManyHosts, "41 in all")
        let long = "https://shop.example/"
        XCTAssertNil(refusal { $0.start = long + String(repeating: "a", count: 2048 - long.utf8.count) })
        XCTAssertEqual(refusal { $0.start = long + String(repeating: "a", count: 2049 - long.utf8.count) }, .start)
        XCTAssertNil(refusal { $0.start = "https://shop.example:443/" })
        for start in ["", "shop.example", "http://shop.example/", "https://shop.example:8443/", "https://me@shop.example/", "https://192.0.2.1/", "javascript:alert(1)",
                      "https://shop.example/ a", "https://shop.example/\n", "https://shop.example/\u{e9}"] {
            XCTAssertEqual(refusal { $0.start = start }, .start, start)
        }
        for start in ["https://evilshop.example/", "https://shop.example.evil.test/", "https://a.shop.example/", "https://other.test/", "https://shop.example./"] {
            XCTAssertNotNil(refusal { $0.start = start }, start)
        }
        XCTAssertEqual(refusal { $0.start = "https://other.test/" }, .startHost, "a sign-in host is no site")
    }

    func testWhatIsNeverATarget() throws {
        var seen: Set<WebSignInNever.Reason> = []
        for (host, reason) in WebSignInNever.hosts {
            seen.insert(reason)
            XCTAssertEqual(PasskeyAsk.name(host), host, "written as it is compared")
            for name in [host, "a.b." + host] { XCTAssertEqual(refusal { $0.sites.append(name) }, .never, name) }
            XCTAssertNil(refusal { $0.sites.append("not" + host.replacingOccurrences(of: "accounts.google.", with: "x.")) }, host)
            XCTAssertNil(refusal { $0.signin.append(host) }, "a sign-in host is no site: \(host)")
        }
        XCTAssertEqual(seen, Set(WebSignInNever.Reason.allCases))
        for host in ["accounts.google.de", "accounts.google.co.uk", "acme-admin.okta.com", "acme.1password.com"] { XCTAssertEqual(refusal { $0.sites.append(host) }, .never, host) }
        for host in ["mail.google.com", "vault.example.com", "okta.com.example"] { XCTAssertNil(refusal { $0.sites.append(host) }, host) }
        XCTAssertFalse(try WebSignInTarget(SignInRig.raw(), for: "work-vault").isConsole)
        for host in WebSignInNever.consoles {
            var raw = SignInRig.raw()
            raw.sites.append(host)
            XCTAssertTrue(try WebSignInTarget(raw, for: "work-vault").isConsole, host)
        }
        XCTAssertTrue(WebSignInNever.isConsole("eu-west-1.console.aws.amazon.com"))
        XCTAssertFalse(WebSignInNever.isConsole("aws.amazon.com"))
    }

    func testABadTargetLeavesTheRequest() async throws {
        let r = SignInRig(), request = try r.ask()
        var raw = SignInRig.raw()
        raw.sites.append("okta.com")
        XCTAssertEqual(r.signIns.open(request.id, raw, by: "n-phone"), .bad(.never))
        XCTAssertEqual(r.signIns.open(request.id, SignInRig.raw("shop"), by: "n-phone"), .bad(.name))
        XCTAssertEqual([request.state], [.waiting])
        XCTAssertEqual(r.held, 0)
        XCTAssertTrue(r.starts.isEmpty)
        XCTAssertEqual(r.signIns.open(request.id, SignInRig.raw(), by: "n-phone"), .state(.page), "and a good one still opens")
        XCTAssertEqual(r.signIns.open("si-none", SignInRig.raw(), by: "n-phone"), .gone)
        r.isOn = false
        XCTAssertEqual(r.signIns.open(request.id, SignInRig.raw(), by: "n-phone"), .gone)
        XCTAssertEqual(request.state, .gone)
    }

    // MARK: nothing is written out

    func testNothingIsWrittenOut() async throws {
        let r = SignInRig(), request = try await r.page()
        try r.question(request)
        var out = "\(request) \(String(reflecting: request)) \(try XCTUnwrap(r.starts.last)) \(SignInRig.raw())"
        dump(request, to: &out)
        dump(request.target, to: &out)
        dump(r.starts, to: &out)
        r.signIns.refuse(request.id, quiet: .short)
        out += r.notes.joined() + r.code()
        do { _ = try r.ask() } catch { out += "\(error)" }
        XCTAssertTrue(out.contains("sites: 2"), out)
        for word in ["shop.example", "other.test", "cdn.example", "work-vault", "api", request.id, PasskeySample.text(PasskeySample.bytes(32))] { XCTAssertFalse(out.contains(word), "\(word) in \(out)") }
    }
}

@MainActor private final class SignInHost: WebBlockHost {
    var live: Set<String> = ["api", "api-qa"]
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { live.contains(session) }
}

/// #3253: web.sign_in as the control socket gets it.
@MainActor final class WebSignInCommandTests: WebBlockTestCase {
    @MainActor private final class Room {
        let host = SignInHost(), commands: WebBlockCommands, rig: SignInRig
        var registry = ControlRegistry()
        init(_ blocks: WebBlocks) {
            commands = WebBlockCommands(blocks: blocks, host: host)
            let close = commands.signIns.seams.close
            rig = SignInRig(commands.signIns)
            commands.register(into: &registry)
            let open = commands.signIns.seams.open
            commands.signIns.seams.open = { [unowned self] start in   // a block with no page, as #2921 will make one with
                let id = await open(start)
                if let id { commands.seat(WebOwner(id: id, session: start.session)) }
                return id
            }
            commands.signIns.seams.close = { [unowned self] in
                if rig.stuck.contains($0) { return false }
                rig.closed.append($0)
                return close($0)
            }
        }
        func send(_ args: [String: ControlJSON], from: String = "api") async throws -> ControlReply { try await send("web.sign_in", args, from: from) }
        func send(_ command: String, _ args: [String: ControlJSON], from: String = "api") async throws -> ControlReply {
            await registry.reply(to: try JSONEncoder().encode(ControlRequest(cmd: command, args: args, from: from)))
        }
    }

    private func room() -> Room {
        Room(blocks(WebBlockProxy(endpoint: .hostPort(host: "127.0.0.1", port: 9), user: "nobody", password: "asks")))
    }
    private func fields(_ reply: ControlReply) -> [String: ControlJSON] { if case .object(let o)? = reply.result { o } else { ["error": .string("\(reply)")] } }

    func testItWaitsAMinuteAndGoesOnWithTheId() async throws {
        let r = room(), target: [String: ControlJSON] = ["target": .string("work-vault")]
        let first = Task { try await r.send(target) }
        await r.rig.until { r.rig.rung.count == 1 }
        r.rig.passes(.seconds(59))
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.rig.signIns.current?.told, nil, "it still waits")
        r.rig.passes(.seconds(1))
        let waiting = fields(try await first.value), id = try XCTUnwrap(r.rig.rung.last)
        XCTAssertEqual(waiting, ["id": .string(id), "state": .string("waiting"), "target": .string("work-vault")])

        let second = Task { try await r.send(["id": .string(id)]) }
        try await Task.sleep(for: .milliseconds(20))
        _ = r.rig.signIns.open(id, SignInRig.raw(), by: "n-phone")
        let page = fields(try await second.value)
        XCTAssertEqual(page, ["id": .string(id), "state": .string("page"), "target": .string("work-vault"), "block": .string("w-1")])
        let again = fields(try await r.send(target))
        XCTAssertEqual(again, page, "asked by its target: at once, for a reply that was lost")

        let third = Task { try await r.send(["id": .string(id)]) }
        try await Task.sleep(for: .milliseconds(20))
        let request = try XCTUnwrap(r.rig.signIns.current)
        try r.rig.sent(request)
        let sent = fields(try await third.value)
        XCTAssertTrue([.string("question"), .string("sent")].contains(sent["state"]), "\(sent)")
        r.rig.signIns.landed("w-1", on: "shop.example")
        for args in [target, ["id": .string(id)]] {
            let done = fields(try await r.send(args))
            XCTAssertEqual(done, ["id": .string(id), "state": .string("signed_in"), "target": .string("work-vault"), "block": .string("w-1")])
        }
        let closed = try await r.send("web.close", ["block": .string("w-1")])
        XCTAssertEqual(closed.ok, true, "\(closed)")
        let gone = fields(try await r.send(["id": .string(id)]))
        XCTAssertEqual(gone, ["id": .string(id), "state": .string("gone"), "target": .string("work-vault")])
    }

    func testTheCallerGoesAndComesBack() async throws {
        let r = room(), call = Task { try await r.send(["target": .string("work-vault")]) }
        await r.rig.until { r.rig.rung.count == 1 }
        call.cancel()
        let lost = try await call.value
        XCTAssertEqual(lost.code, "gone")
        let request = try XCTUnwrap(r.rig.signIns.current)
        XCTAssertEqual(request.state, .waiting, "nothing is lost")
        _ = r.rig.signIns.open(request.id, SignInRig.raw(), by: "n-phone")
        let page = fields(try await r.send(["target": .string("work-vault")]))
        XCTAssertEqual([page["id"], page["state"]], [.string(request.id), .string("page")])
        XCTAssertEqual(r.rig.rung.count, 1)
    }

    func testWhatIsRefused() async throws {
        let r = room()
        r.rig.isOn = false
        let off = try await r.send(["target": .string("work-vault")])
        XCTAssertEqual(off, .failure(WebSignIns.off, code: "unavailable"))
        r.rig.isOn = true
        for args: [String: ControlJSON] in [[:], ["target": .string("a"), "id": .string("b")], ["target": .string("https://shop.example/")], ["target": .string("")]] {
            let bad = try await r.send(args)
            XCTAssertEqual(bad.code, "invalid", "\(args)")
        }
        XCTAssertTrue(r.rig.rung.isEmpty)
        let request = try r.rig.ask()
        let theirs = try await r.send(["id": .string(request.id)], from: "api-qa"), none = try await r.send(["id": .string("si-none")], from: "api-qa")
        XCTAssertEqual(theirs, none)
        XCTAssertEqual(none.code, "gone")
        r.rig.isOn = false
        _ = try await r.send(["id": .string(request.id)])
        XCTAssertEqual(request.state, .gone, "the switch ends all of them")

        let key = EngineSettings.Key.agentControlEnabled, defaults = EngineHost.current.defaults
        defaults.set(false, forKey: key)
        defer { defaults.removeObject(forKey: key) }
        let control = try await r.send(["target": .string("work-vault")])
        XCTAssertEqual(control.error, r.registry.offMessage)
        let real = WebSignIns()
        XCTAssertFalse(real.isOn(), "off by default")
        XCTAssertFalse(ControlSettings.all().contains { $0.key == PhoneSignInSwitch.oldSetting }, "no command writes it")
    }

    /// sec-1: before the answer the agent does not choose a page of a sign-in host, and until the landing nothing loads.
    func testWhatLoadsInEachStateOfASignIn() async throws {
        let r = room(), request = try await r.rig.page(), signIns = r.commands.signIns
        func may(_ host: String, again: Bool) -> Bool { signIns.allows("w-1", URL(string: "https://\(host)/a"), strict: false, again: again) }
        func check(_ open: [Bool], _ reload: [Bool], _ what: String) {
            let hosts = ["shop.example", "login.shop.example", "other.test", "cdn.example"]
            XCTAssertEqual(hosts.map { may($0, again: false) }, open, "open, \(what)")
            XCTAssertEqual(hosts.map { may($0, again: true) }, reload, "reload, \(what)")
        }
        let none = [false, false, false, false], sites = [true, true, false, false]
        check(sites, [true, true, true, false], "before the answer")
        let refused = try await r.send("web.open", ["block": .string("w-1"), "url": .string("https://other.test/device")])
        XCTAssertEqual(refused.code, "invalid")
        let q = try r.rig.question(request)
        check(sites, [true, true, true, false], "with the question open")
        try r.rig.ends(q, .answered)
        check(none, none, "between the answer and the landing")
        for command in ["web.open", "web.reload"] {
            var args = ["block": ControlJSON.string("w-1")]
            if command == "web.open" { args["url"] = .string("https://shop.example/") }
            let reply = try await r.send(command, args)
            XCTAssertEqual(reply, .failure(WebBlockCommands.shutWords, code: "busy"), command)
        }
        let again = try r.rig.question(request)
        check(none, none, "asked once more")
        try r.rig.ends(again, .stopped)
        check(none, none, "and stopped")
        r.rig.signIns.landed("w-1", on: "shop.example")
        check(sites, sites, "a login")
    }

    func testTheBlockOfALogin() async throws {
        let r = room(), login = try await r.rig.login(), block = ["block": ControlJSON.string("w-1")]
        func open(_ url: String, strict: Bool? = nil) async throws -> ControlReply {
            var args = block
            args["url"] = .string(url)
            if let strict { args["strict"] = .bool(strict) }
            return try await r.send("web.open", args)
        }
        for command in ["web.snapshot", "web.close", "web.reload", "web.console"] {
            let theirs = try await r.send(command, block, from: "api-qa")
            XCTAssertEqual(theirs.code, "gone", command)
        }
        for url in ["https://other.test/", "http://shop.example/", "https://shop.example:8443/", "https://cdn.example/", "https://a.shop.example/", "http://localhost:3000/", "javascript:alert(1)"] {
            let no = try await open(url)
            XCTAssertEqual(no.code, "invalid", url)
        }
        let strict = try await open("https://shop.example/", strict: true)
        XCTAssertEqual(strict.code, "invalid", "another page kind would have no hook")
        XCTAssertEqual(login.state, .signedIn)
        XCTAssertTrue(r.commands.signIns.allows("w-1", URL(string: "https://shop.example/a"), strict: false, again: false))
        XCTAssertTrue(r.commands.signIns.allows("w-9", URL(string: "http://localhost/"), strict: true, again: false), "an ordinary block")
        r.rig.passes(.seconds(8 * 3600 - 1))
        _ = try await r.send("web.snapshot", block)
        r.rig.passes(.seconds(2))
        r.rig.signIns.tick()
        XCTAssertEqual(login.state, .signedIn, "the command was use")
        r.commands.blocks.closeAll()
        XCTAssertEqual(login.state, .gone, "the browser pane was turned off")
        XCTAssertTrue(r.commands.owners.isEmpty)
        XCTAssertEqual(r.rig.closed, [], "it was closed already")
    }

    func testEndClosesTheRealBlock() async throws {
        let r = room(), login = try await r.rig.login()
        XCTAssertTrue(r.rig.signIns.end(login: try XCTUnwrap(login.login)))
        XCTAssertTrue(r.commands.owners.isEmpty)
        XCTAssertEqual(r.rig.closed, ["w-1"])
    }

    func testABlockThatStaysIsNoLongerTheAgents() async throws {
        let r = room(), login = try await r.rig.login()
        r.rig.stuck = ["w-1"]
        XCTAssertFalse(r.rig.signIns.end(login: try XCTUnwrap(login.login)))
        XCTAssertNotNil(r.commands.owners["w-1"])
        let stuck = try await r.send("web.snapshot", ["block": .string("w-1")]), never = try await r.send("web.snapshot", ["block": .string("w-none")])
        XCTAssertEqual(stuck, never)
        XCTAssertEqual(never.code, "gone")
        r.commands.blocks.close("w-1")
        XCTAssertFalse(r.rig.signIns.isStuck("w-1"), "the person closed it")
    }

    /// A failed load leaves no page, and the next one would be an ordinary block without the hook.
    func testALoginWhosePageDoesNotLoad() async throws {
        let b = blocks(try server().proxy)
        b.loadLimit = .seconds(3)
        addTeardownBlock { @MainActor in b.closeAll() }
        let r = Room(b), login = try await r.rig.login()
        let reply = try await r.send("web.open", ["block": .string("w-1"), "url": .string("https://shop.example/a")])
        XCTAssertEqual(fields(reply)["state"], .string("failed"), "\(reply)")
        XCTAssertEqual(login.state, .gone)
        XCTAssertTrue(r.commands.owners.isEmpty)
    }

    /// sec-1, F1: who can run a script in the page of a sign-in can use its signature elsewhere. What each command could run
    /// there; a new command needs its own line here, and a thought.
    func testNoCommandRunsAScript() throws {
        let runs = [
            "web.open": "loads an http or https address", "web.reload": "loads the address again", "web.close": "nothing", "web.list": "nothing", "web.picked": "nothing",
            "web.sign_in": "nothing", "web.wait": "Prosper's reader", "web.snapshot": "Prosper's reader", "web.screenshot": "Prosper's reader",
            "web.console": "Prosper's own list of lines; it takes no input", "web.point": "Prosper's reader",
            "web.click": "a mouse click: what the page itself does with it", "web.type": "keys and text, as a person's", "web.choose": "Prosper's reader sets the value, which goes in as data",
            "web.steps": "web.click, web.type and web.choose",
        ]
        let r = room()
        XCTAssertEqual(r.registry.commands.keys.sorted(), runs.keys.sorted())
        for (name, command) in r.registry.commands { XCTAssertTrue(Set(command.args.keys).isDisjoint(with: ["script", "js", "code", "expression", "eval"]), name) }
        for url in ["javascript:alert(1)", "JavaScript:alert(1)", " javascript:alert(1)", "data:text/html,a", "blob:https://shop.example/a", "about:blank", "file:///etc/hosts"] {
            XCTAssertTrue(WebAddress(URL(string: url)).kind == nil, url)
        }
        // Every place that hands a script to WebKit, by file: each has a text of ours, and arguments go in as data.
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperWebBlock")
        var places: [String: Int] = [:]
        for f in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) where f.pathExtension == "swift" {
            let n = try String(contentsOf: f, encoding: .utf8).matches(of: /(evaluateJavaScript|callAsyncJavaScript)\(/).count
            if n > 0 { places[f.lastPathComponent] = n }
        }
        XCTAssertEqual(places, ["WebConsole.swift": 3, "WebStrictCheck.swift": 1, "WebFocus.swift": 1, "WebInput.swift": 2, "WebReader.swift": 1, "WebBlock.swift": 1,
                                "WebDevicePicture.swift": 1,   // where the page is scrolled to (#3519)
                                "WebDeviceAct.swift": 1,   // what lies under a finger (#3520)
                                "WebWindow.swift": 3])   // close(), an address that goes in as data, and whether the page answers (#3261)
    }
}

/// #3253: the block of a sign-in for real, on made-up pages with an https address and no server (`loadSimulatedRequest`). As in
/// WebPasskeysTests no row reaches WebKit's own passkey code: the page looks first whether the function is ours.
@MainActor final class WebSignInPageTests: WebBlockTestCase {
    private typealias S = PasskeySample

    private func make(_ signIn: WebSignIn, strict: Bool = false) async throws -> WebBlock {
        let list = await WebRules(storageRoot: tempDir("rules")).list(for: .internet)
        return WebBlock(kind: .internet, rules: try XCTUnwrap(list), proxy: try server().proxy, strict: strict, signIn: signIn)
    }

    /// What the closures of a row leave behind.
    @MainActor private final class Box {
        var made: WebBlock?, asked: [WebPasskeyQuestion] = [], ends: [WebPasskeyEnd] = []
        var replies: [[String: String]?] = [], times: [ContinuousClock.Instant] = []
        func add(_ reply: [String: String]?) { replies.append(reply); times.append(.now) }
    }

    private func load(_ block: WebBlock, _ title: String, host: String = S.host, _ script: String = "") async throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://\(host)/\(title)")))
        request.timeoutInterval = WebBlockGuard.appsTimeout   // the guard takes it for a load of the app
        block.view.loadSimulatedRequest(request, responseHTML: "<!doctype html><title>\(title)</title><body><script>\(script)</script>")
        let there = await until { block.view.title == title && !block.view.isLoading && block.address == "https://\(host)" }
        XCTAssertTrue(there, "\(title) did not load: \(block.address)")
    }

    /// The page asks as a site does; what came of it is in `out`.
    private static let asks = """
    window.out = 'open';
    if (Function.prototype.toString.call(CredentialsContainer.prototype.get).includes('[native code]')) out = 'NOT OURS';
    else navigator.credentials.get({publicKey: {challenge: Uint8Array.from({length: 32}, (_, i) => i + 1), rpId: 'shop.example'}})
      .then(v => { out = v === null ? 'null' : 'key'; }, e => { out = e?.name ?? String(e); });
    0
    """

    private func raw(_ ask: PasskeyAsk) -> PasskeyAnswer.Raw {
        let client = #"{"type":"webauthn.get","challenge":"\#(S.text(ask.challenge))","origin":"https://\#(ask.host)","crossOrigin":false}"#
        return .init(keyId: S.bytes(20), clientDataJSON: Data(client.utf8), authenticatorData: Data(SHA256.hash(data: Data(ask.rpId.utf8))) + [0x1D, 0, 0, 0, 0],
                     signature: Data([0x30, 6, 2, 1, 1, 2, 1, 1]), userHandle: S.bytes(16, 250))
    }

    /// From Open to the landing and to a crash, ordinary and in Strict, with the Prosper side of it as it is in the app.
    func testASignInInARealPage() async throws {
        for strict in [false, true] {
            let r = SignInRig(), request = try r.ask(), what = strict ? "strict" : "ordinary"
            let box = Box()
            r.signIns.seams.open = { [unowned self] start in
                box.made = try? await make(start.signIn, strict: start.target.strict)
                return box.made == nil ? nil : "w-1"
            }
            r.signIns.seams.close = { [unowned r] in r.closed.append($0); box.made?.close(); return true }
            XCTAssertEqual(r.signIns.open(request.id, SignInRig.raw(strict: strict), by: "n-phone"), .state(.page))
            let opened = await until { request.block != nil || request.state.isOver }
            XCTAssertTrue(opened, what)
            let block = try XCTUnwrap(box.made), window = hiddenWindow(block.view)
            XCTAssertEqual(block.isStrict, strict)
            try await load(block, "sign-in")
            _ = try await block.view.evaluateJavaScript(Self.asks)
            let asked = await until { request.question != nil }
            XCTAssertTrue(asked, what)
            let question = try XCTUnwrap(request.question)
            XCTAssertEqual(request.state, .question, what)
            XCTAssertEqual(r.signIns.answer(request.id, question.id, raw(question.ask)), .taken, what)
            XCTAssertEqual(r.signIns.answer(request.id, question.id, raw(question.ask)), .taken, "\(what): sent again")
            XCTAssertEqual(request.state, .sent, what)
            let got = await until { await js(block.view, "out") == "key" }
            XCTAssertTrue(got, what)
            try await load(block, "landed", host: "shop.example")
            r.signIns.landed("w-1", on: "shop.example")
            XCTAssertEqual(request.state, .signedIn, what)
            _ = WebEndedViews.endProcess(of: block.view)
            let gone = await until { request.state == .gone }
            XCTAssertTrue(gone, "\(what): the page crashed")
            XCTAssertEqual(r.closed, ["w-1"], what)
            withExtendedLifetime(window) {}
        }
    }

    /// The person says no: the block goes, and the page hears nothing it could use.
    func testARefusalInARealPage() async throws {
        let r = SignInRig(), request = try r.ask()
        let box = Box()
        r.signIns.seams.open = { [unowned self] in box.made = try? await make($0.signIn); return box.made == nil ? nil : "w-1" }
        r.signIns.seams.close = { [unowned r] in r.closed.append($0); box.made?.close(); return true }
        _ = r.signIns.open(request.id, SignInRig.raw(), by: "n-phone")
        let opened = await until { request.block != nil || request.state.isOver }
        XCTAssertTrue(opened)
        let block = try XCTUnwrap(box.made), window = hiddenWindow(block.view)
        try await load(block, "sign-in")
        _ = try await block.view.evaluateJavaScript(Self.asks)
        let asked = await until { request.question != nil }
        XCTAssertTrue(asked)
        let question = try XCTUnwrap(request.question)
        r.signIns.refuse(request.id, quiet: .short)
        XCTAssertEqual(request.state, .refused)
        XCTAssertEqual(r.closed, ["w-1"])
        XCTAssertEqual(r.signIns.answer(request.id, question.id, raw(question.ask)), .gone)
        XCTAssertEqual(block.address, "")
        withExtendedLifetime(window) {}
    }

    /// WebKit raises when a reply is dropped, so a block that nobody closed still answers at the end time.
    func testABlockLetGoOfWithoutAClose() async throws {
        let box = Box()
        let start = ContinuousClock.now
        let signIn = WebSignIn(hosts: S.hosts, ends: start + .seconds(4), asks: { _ in }, ended: { box.ends.append($1) })
        var held: WebBlock? = try await make(signIn)
        weak var gone = held
        try await load(try XCTUnwrap(held), "sign-in")
        try XCTUnwrap(held?.passkeys).takes(S.message(["op": "get", "n": "a", "timeout": nil]), from: S.origin()) { box.add($0) }
        XCTAssertTrue(box.replies.isEmpty)
        held = nil
        let over = await until { !box.replies.isEmpty }
        XCTAssertTrue(over)
        XCTAssertEqual(box.replies, [["no": "NotAllowedError"]])
        XCTAssertEqual(box.ends, [.timeOver])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(box.times.last) - start, .seconds(4))
        let isLetGo = await until { gone == nil }
        XCTAssertTrue(isLetGo, "nothing holds it after that")
    }

    /// Before a sign-in's block is closed.
    func testTheWayOutIsCut() async throws {
        let site = try server(), proxies = WebTestProxies(to: site), b = blocks(proxies.parts)
        addTeardownBlock { @MainActor in b.closeAll() }
        let state = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(state, .loaded)
        b.cut("a")
        b.cut("none")
        let over = await until { proxies.listener(1)?.state == .cancelled }
        XCTAssertTrue(over, "its port at the proxy")
        XCTAssertNotNil(b.view(for: "a"), "closing is a step of its own")
    }

    func testTheConsoleOfASignInBlock() async throws {
        let box = Box()
        let signIn = WebSignIn(hosts: S.hosts, ends: .now + .seconds(300), asks: { box.asked.append($0) }, ended: { _, _ in })
        let block = try await make(signIn), console = WebConsole(), window = hiddenWindow(block.view)
        addTeardownBlock { @MainActor in block.close() }
        block.console = { console }
        console.isFree = { true }
        console.view = { [weak block] in block?.view }
        block.view.configuration.userContentController.addUserScript(WebConsoleScript.starts(true))
        try await load(block, "sign-in")
        // A line from before the console knows the page does not count. The same line again is one line with a count.
        let first = await until {
            _ = try? await block.view.evaluateJavaScript("console.log('hello'); 0")
            await console.asks(within: .milliseconds(200))
            return console.lines.contains { $0.text.contains("hello") }
        }
        XCTAssertTrue(first, "\(console.lines)")
        for (n, isAnswered) in [true, false].enumerated() {
            _ = try await block.view.evaluateJavaScript(Self.asks)
            let came = await until { box.asked.count == n + 1 }
            XCTAssertTrue(came)
            let question = try XCTUnwrap(box.asked.last)
            if isAnswered { XCTAssertEqual(question.answer(raw(question.ask)), .taken) } else { question.refuse() }
            let want = isAnswered ? "key" : "NotAllowedError"
            let over = await until { await js(block.view, "out") == want }
            XCTAssertTrue(over, want)
        }
        _ = try await block.view.evaluateJavaScript("console.log('bye'); 0")
        let heard = await until {
            await console.asks(within: .milliseconds(200))
            return console.lines.contains { $0.text.contains("bye") }
        }
        XCTAssertTrue(heard, "\(console.lines)")
        let text = console.lines.map(\.text).joined(separator: "\n")
        XCTAssertTrue(text.contains("hello"), text)
        XCTAssertEqual(console.lines.count, 2, "only what the page wrote itself: \(text)")
        for word in ["shop.example", S.text(S.bytes(32)), S.text(S.bytes(20)), box.asked.last?.id.uuidString ?? "-"] { XCTAssertFalse(text.contains(word), word) }
        withExtendedLifetime(window) {}
    }
}

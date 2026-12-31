import Foundation
import LocalAuthentication
import os
@testable import ProsperAppBlock
import ProsperControl
@testable import ProtectedPrograms
import XCTest

/// #3152: made-up programs. Nothing here reads a signature, a real program or the Keychain.
final class AppFakeMac: Sendable {
    struct Parts: Sendable {
        var programs: [AppTarget: ProgramFacts] = [:], files: [String: AppStamp] = [:]
        var part = ProgramFacts.Session.none, ended: Set<Data> = [], over: Set<CallerSession.Master> = []
        var noted: Set<Data> = [], isHolding = false, looks = 0
    }
    let parts = OSAllocatedUnfairLock(initialState: Parts())
    func set(_ change: @Sendable (inout Parts) -> Void) { parts.withLock(change) }
    var now: Parts { parts.withLock { $0 } }

    var reads: AppReads {
        AppReads(facts: { [self] target in
            set { $0.looks += 1 }
            while now.isHolding { try? await Task.sleep(for: .milliseconds(2)) }
            return now.programs[target] ?? ProgramFacts(ourTeam: nil, person: 501, session: .none)
        }, part: { [self] _ in now.part },
        main: { [self] target in now.programs[target]?.path.map { $0 + "/main" } },
        stamp: { [self] in now.files[$0] },
        isRunning: { [self] in !now.ended.contains($0) },
        isAlive: { [self] in !now.over.contains($0) },
        notedCopies: { [self] in now.noted })
    }

    /// A program at `path`; without a team an own build.
    func add(_ target: AppTarget, id: String?, team: String? = "MAKER00001", path: String, hash: UInt8 = 1,
             _ more: @Sendable (inout ProgramFacts) -> Void = { _ in }) {
        var facts = ProgramFacts(ourTeam: "OURTEAM001", person: 501, session: .none)
        (facts.signature, facts.team, facts.bundleID, facts.identifier) = (.valid, team, id, id)
        (facts.user, facts.path, facts.codeHash) = (501, path, Data([hash]))
        if team == nil { (facts.parts, facts.makersCopyInstalled) = ([], false) }
        more(&facts)
        set { [facts] in
            $0.programs[target] = facts
            $0.files[path + "/main"] = AppStamp(path: path + "/main", device: 1, number: UInt64(hash), size: 10, changed: [Int64(hash)])
        }
    }
}

final class AppFakeStore: AppKeptStore {
    struct Parts: Sendable { var data: Data?, reading: AppKeptProblem?, writing: AppKeptProblem?, reads = 0, writes = 0, isStuck = false }
    let parts = OSAllocatedUnfairLock(initialState: Parts())
    func set(_ change: @Sendable (inout Parts) -> Void) { parts.withLock(change) }
    var now: Parts { parts.withLock { $0 } }

    func read() throws(AppKeptProblem) -> Data? {
        set { $0.reads += 1 }
        while now.isStuck { usleep(2000) }
        let now = now
        if let problem = now.reading { throw problem }
        return now.data
    }
    func write(_ data: Data, replacing: Bool) throws(AppKeptProblem) {
        let now = now
        if let problem = now.writing { throw problem }
        guard replacing == (now.data != nil) else { throw .refused(-25299) }
        set { $0.data = data; $0.writes += 1 }
    }
}

@MainActor final class AppAllowedTests: XCTestCase {
    private var mac = AppFakeMac(), store = AppFakeStore()
    private var rule: AppAllowed!, person: AppPerson!
    private var events: [AppAllowed.Event] = []
    private var ends: [CallerSession.Master: () -> Void] = [:]
    private var hasBegun = false
    private let one = AppAsker(session: .init(pid: 11, start: 1), agent: "Claude", sessionName: "api")
    private let two = AppAsker(session: .init(pid: 12, start: 2), agent: "Codex", sessionName: "api-qa")
    private let notes = AppTarget.running(token: Data([1])), other = AppTarget.running(token: Data([2])), own = AppTarget.running(token: Data([3]))

    private func make(isOn: Bool = true, _ limits: AppAllowed.Limits = .init()) {
        (mac, store, events, ends) = (AppFakeMac(), AppFakeStore(), [], [:])
        remake(isOn: isOn, limits)
        mac.add(notes, id: "com.example.notes", path: "/Applications/Example Notes.app")
        mac.add(other, id: "com.example.other", path: "/Applications/Other.app")
        mac.add(own, id: "com.example.own", team: nil, path: "/Users/example/build/Own.app")
    }

    /// Prosper started again: the same Mac and the same store.
    private func remake(isOn: Bool = true, _ limits: AppAllowed.Limits = .init()) {
        (rule, person) = AppAllowed.make(isOn: isOn, reads: mac.reads, store: store, limits: limits) { [weak self] session, ended in
            self?.ends[session] = { ended() }
            return NSObject()
        }
        person.listen { [weak self] in self?.events.append($0) }
    }

    override func setUp() async throws { make() }
    override func tearDown() async throws {
        mac.set { $0.isHolding = false }
        store.set { $0.isStuck = false }
        (rule, person) = (nil, nil)
    }

    private func question(_ target: AppTarget, _ asker: AppAsker, line: UInt = #line) async throws -> AppQuestion {
        let answer = await rule.ask(target, for: asker)
        guard case .question(let question) = answer else { XCTFail("\(answer)", line: line); throw CancellationError() }
        return question
    }
    private func use(_ target: AppTarget, _ asker: AppAsker, line: UInt = #line) async throws -> AppUse {
        let answer = await rule.ask(target, for: asker)
        guard case .allowed(let use) = answer else { XCTFail("\(answer)", line: line); throw CancellationError() }
        return use
    }
    private func allow(_ target: AppTarget, _ asker: AppAsker, _ answer: AppPerson.Answer = .thisSession, line: UInt = #line) async throws -> AppUse {
        let id = try await question(target, asker, line: line).id, answered = await person.answer(id, answer)
        XCTAssertEqual(answered, .done, line: line)
        return try await use(target, asker, line: line)
    }
    /// The answer in one word.
    private func word(_ target: AppTarget, _ asker: AppAsker) async -> String {
        switch await rule.ask(target, for: asker) {
        case .off: "off"
        case .ended: "ended"
        case .busy: "busy"
        case .refused: "refused"
        case .never(let why): "never \(why)"
        case .question: "question"
        case .allowed: "allowed"
        }
    }
    private func expect(_ target: AppTarget, _ asker: AppAsker, _ expected: String, line: UInt = #line) async {
        let word = await word(target, asker)
        XCTAssertEqual(word, expected, line: line)
    }
    private func expect(answer id: Int, _ answer: AppPerson.Answer, box: Bool = false, _ expected: AppPerson.Answered, line: UInt = #line) async {
        let answered = await person.answer(id, answer, isOwnBuild: box)
        XCTAssertEqual(answered, expected, line: line)
    }
    private func until(_ what: String, _ isSo: () -> Bool, line: UInt = #line) async {
        let end = ContinuousClock.now + .seconds(10)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo(), what, line: line)
    }

    // MARK: asked and answered

    func testTheSameAppIsTheSameQuestionAndAnotherAppIsBusy() async throws {
        let first = try await question(notes, one), again = try await question(notes, one)
        XCTAssertEqual(first, again)
        await expect(other, one, "busy")
        XCTAssertEqual(events, [.asked(first)])
        // Another session has a question of its own, and an answer to one is none to the other.
        let second = try await question(notes, two)
        XCTAssertNotEqual(first.id, second.id)
        await expect(answer: first.id, .thisSession, .done)
        await expect(notes, one, "allowed")
        await expect(notes, two, "question")
        await expect(other, one, "question")
    }

    func testNoAnswerButAnAllowAllowsAndASecondAnswerCountsForNothing() async throws {
        let first = try await question(notes, one)
        await expect(answer: first.id, .dontAllow, .done)
        await expect(answer: first.id, .always, .tooLate)
        await expect(answer: first.id + 1, .always, .tooLate)
        await expect(notes, one, "refused")
        await expect(notes, two, "question")
        XCTAssertEqual(store.now.writes, 0)
        XCTAssertEqual(rule.remaining.allowances, 0)
    }

    func testADroppedAndALateQuestionAllowNothing() async throws {
        let dropped = try await question(notes, one)
        rule.drop(dropped.id, of: two.session)
        XCTAssertEqual(rule.remaining.questions, 1, "another session's question")
        rule.drop(dropped.id, of: one.session)
        await expect(answer: dropped.id, .thisSession, .tooLate)
        XCTAssertEqual(events.last, .closed(dropped.id, .dropped))

        var limits = AppAllowed.Limits()
        limits.question = .milliseconds(30)
        make(limits)
        let late = try await question(notes, one)
        await until("closed by its clock") { events.last == .closed(late.id, .late) }
        await expect(answer: late.id, .thisSession, .tooLate)
        await expect(notes, one, "question")
    }

    /// The clock's task has had no turn yet, as after the Mac slept.
    func testAnAnswerAfterTheTimeIsLateAlsoBeforeTheClockSaysSo() async throws {
        var limits = AppAllowed.Limits()
        limits.question = .zero
        make(limits)
        let answer = await rule.ask(notes, for: one)
        guard case .question(let question) = answer else { return XCTFail("\(answer)") }
        await expect(answer: question.id, .thisSession, .tooLate)
        XCTAssertEqual(rule.remaining.allowances, 0)
    }

    // MARK: sessions

    func testTheEndOfASessionEndsItsQuestionAndItsAllowances() async throws {
        let use = try await allow(notes, one)
        let open = try await question(other, one)
        ends[one.session]?()
        XCTAssertEqual(rule.check(use), .ended)
        XCTAssertEqual(Array(events.suffix(2)), [.closed(open.id, .sessionEnded), .stopped(one.session, [use.who])])
        await expect(answer: open.id, .thisSession, .tooLate)
        XCTAssertEqual(rule.remaining.sessions, 0)
    }

    /// Its end is not told yet, but its master is gone.
    func testAnEndedSessionIsNotAnsweredOrChecked() async throws {
        let use = try await allow(notes, one), open = try await question(other, one)
        mac.set { [one] in $0.over = [one.session] }
        await expect(answer: open.id, .always, .tooLate)
        XCTAssertEqual(rule.check(use), .ended)
        await expect(notes, one, "ended")
        XCTAssertEqual(rule.remaining.sessions, 0)
        XCTAssertEqual(store.now.writes, 0)
    }

    func testASessionThatEndsWhileTheSignatureIsReadGetsNothing() async throws {
        _ = try await allow(notes, two, .always)
        events = []
        // An own build is not looked up in the Keychain, after which the session is looked at once more.
        for target in [notes, own] {
            mac.set { $0.isHolding = true }
            let asked = Task { await word(target, one) }
            await until("the look has begun") { rule.remaining.reading == 1 }
            ends[one.session]?()
            mac.set { $0.isHolding = false }
            let answer = await asked.value
            XCTAssertEqual(answer, "ended")
            XCTAssertEqual(rule.remaining.sessions, 1)
        }
        XCTAssertEqual(events, [])
    }

    // MARK: the switch

    func testOffAnswersOffAndReadsNothing() async throws {
        make(isOn: false)
        await expect(notes, one, "off")
        let kept = await person.kept(), back = await person.takeBackAll()
        XCTAssertTrue(kept == nil)
        XCTAssertEqual(back, .off)
        XCTAssertEqual(mac.now.looks + store.now.reads + ends.count, 0)

        person.set(isOn: true)
        let use = try await allow(notes, one), open = try await question(other, one)
        person.set(isOn: false)
        XCTAssertEqual(rule.check(use), .off)
        await expect(answer: open.id, .thisSession, .tooLate)
        person.set(isOn: true)
        XCTAssertEqual(rule.check(use), .ended)
        await expect(notes, one, "question")
    }

    func testSwitchedOffWhileAProgramIsRead() async throws {
        mac.set { $0.isHolding = true }
        let asked = Task { await word(notes, one) }
        await until("the look has begun") { rule.remaining.reading == 1 }
        person.set(isOn: false)
        mac.set { $0.isHolding = false }
        let answer = await asked.value
        XCTAssertEqual(answer, "off")
        XCTAssertEqual(store.now.reads, 0)
    }

    // MARK: who it is

    func testAnAppReplacedBeforeTheAnswerIsNotAllowed() async throws {
        let open = try await question(notes, one)
        mac.add(notes, id: "com.example.notes", path: "/Applications/Example Notes.app", hash: 2)
        await expect(answer: open.id, .always, .never(.changed))
        XCTAssertEqual(rule.remaining.allowances, 0)
        XCTAssertEqual(store.now.writes, 0)
        await expect(notes, one, "question")
    }

    func testTheSameBundleIdWithAnotherTeamIsAnotherApp() async throws {
        _ = try await allow(notes, one, .always)
        mac.add(other, id: "com.example.notes", team: "MAKER00002", path: "/Applications/Example Notes 2.app")
        await expect(other, one, "question")
        mac.add(own, id: "com.example.notes", team: nil, path: "/Users/example/build/Example Notes.app")
        await expect(own, two, "question")
    }

    func testAnOwnBuildIsForThisSessionAndAskedAgainWhenItIsBuiltAgain() async throws {
        let open = try await question(own, one)
        XCTAssertFalse(open.mayKeep)
        await expect(answer: open.id, .always, .notOffered)
        await expect(answer: open.id, .thisSession, .done)
        let use = try await use(own, one)
        XCTAssertEqual(rule.check(use), .allowed)
        mac.add(own, id: "com.example.own", team: nil, path: "/Users/example/build/Own.app", hash: 2)
        XCTAssertEqual(rule.check(use), .never(.changed))
        let second = try await question(own, one)
        // Don't Allow is for the place, so that building it again is no new question.
        await expect(answer: second.id, .dontAllow, .done)
        mac.add(own, id: "com.example.own", team: nil, path: "/Users/example/build/Own.app", hash: 3)
        await expect(own, one, "refused")
        XCTAssertEqual(store.now.reads, 0, "an own build is never looked up in the Keychain")
    }

    func testTheBoxMustBeTickedFirst() async throws {
        mac.add(own, id: "com.example.own", team: nil, path: "/Users/example/build/Own.app") { $0.makersCopyInstalled = true }
        let open = try await question(own, one)
        XCTAssertEqual(open.ownBuildBox, "This is my own build of “Own”")
        await expect(answer: open.id, .thisSession, .tickTheBox)
        await expect(answer: open.id, .thisSession, box: true, .done)
        await expect(own, one, "allowed")
    }

    /// The bytes of a file can change under a hash that stays, when its signature is broken.
    func testAnotherFileUnderTheSameHashIsAnotherApp() async throws {
        _ = try await allow(own, one)
        mac.set {
            let path = "/Users/example/build/Own.app/main"
            $0.files[path] = AppStamp(path: path, device: 1, number: 1, size: 10, changed: [99])
        }
        await expect(own, one, "question")
    }

    // MARK: before every use

    func testACheckSeesTheEndOfTheProgramAndANever() async throws {
        let use = try await allow(notes, one)
        XCTAssertEqual(rule.check(use), .allowed)
        mac.set { $0.part = .agent }
        XCTAssertEqual(rule.check(use), .never(.judged(.liveSession)))
        mac.set { $0.part = .none; $0.noted = [Data([1])] }
        XCTAssertEqual(rule.check(use), .never(.judged(.changedCopy)))
        mac.set { $0.noted = []; $0.ended = [Data([1])] }
        XCTAssertEqual(rule.check(use), .gone)
    }

    func testANeverCountsMoreThanAKeptAllowance() async throws {
        _ = try await allow(notes, one, .always)
        mac.set { $0.noted = [Data([1])] }
        await expect(notes, one, "never judged(ProtectedPrograms.ProgramVerdict.Reason.changedCopy)")
        await expect(notes, two, "never judged(ProtectedPrograms.ProgramVerdict.Reason.changedCopy)")
        // It became a program with a line: Always does not count for it any more.
        mac.set { $0.noted = []; $0.programs[.running(token: Data([1]))]?.entitlements = [.networkFilter] }
        let open = try await question(notes, two)
        XCTAssertFalse(open.mayKeep)
        await expect(notes, one, "question")
    }

    func testADragNeedsBothAppsInOneSession() async throws {
        let from = try await allow(notes, one), to = try await allow(other, one), foreign = try await allow(other, two)
        XCTAssertEqual(rule.checkDrag(from: from, to: to), .allowed)
        XCTAssertEqual(rule.checkDrag(from: from, to: foreign), .notAllowed)
        mac.set { $0.ended = [Data([2])] }
        XCTAssertEqual(rule.checkDrag(from: from, to: to), .gone)
        XCTAssertEqual(rule.checkDrag(from: to, to: from), .gone)
    }

    /// The price of one check with the real reads of the process and the file (this test program's own), printed.
    func testACheckIsCheap() async throws {
        var token = audit_token_t(), count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let got = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        XCTAssertEqual(got, KERN_SUCCESS)
        let me = withUnsafeBytes(of: &token) { Data($0) }, target = AppTarget.running(token: me)
        mac.add(target, id: "com.example.me", path: "/Applications/Me.app")
        var reads = mac.reads
        (reads.main, reads.stamp) = (AppReads.main, AppReads.stamp)
        reads.isRunning = { CallerSession.live.isRunning(.init(pid: 0, token: $0)) }
        (rule, person) = AppAllowed.make(isOn: true, reads: reads, store: store) { _, _ in NSObject() }
        let use = try await allow(target, one)
        let start = ContinuousClock.now
        for _ in 0..<1000 where rule.check(use) != .allowed { return XCTFail("\(rule.check(use))") }
        let took = ContinuousClock.now - start
        print("APP CHECK: 1000 in \(took)")
        XCTAssertLessThan(took, .seconds(5))
    }

    // MARK: Always Allow

    func testAlwaysIsForEverySessionAndTheNextStart() async throws {
        _ = try await allow(notes, one, .always)
        await expect(notes, two, "allowed")
        remake()
        await expect(notes, one, "allowed")
        let kept = await person.kept()
        XCTAssertEqual(try kept?.get().map(\.who), [.made(bundleID: "com.example.notes", team: "MAKER00001")])
        XCTAssertEqual(try kept?.get().map(\.name), ["Example Notes"])
    }

    func testTakingBackEndsWhatCameFromItAtOnce() async throws {
        let mine = try await allow(notes, one)   // for this session: stays until all are taken back
        _ = try await allow(notes, two, .always)
        let second = try await allow(other, two, .always), first = try await use(notes, two)
        let kept = try await person.kept()?.get()
        let app = try XCTUnwrap(kept?.first { $0.bundleID == "com.example.notes" })
        events = []
        let back = await person.takeBack(app)
        XCTAssertEqual(back, .done)
        XCTAssertEqual(events, [.stopped(two.session, [first.who])])
        XCTAssertEqual([rule.check(first), rule.check(second), rule.check(mine)], [.notAllowed, .allowed, .allowed])
        await expect(notes, two, "question")
        let all = await person.takeBackAll()
        XCTAssertEqual(all, .done)
        XCTAssertEqual([rule.check(second), rule.check(mine)], [.notAllowed, .notAllowed])
        remake()
        await expect(other, two, "question")
    }

    func testTakenBackButTheKeychainRefuses() async throws {
        let use = try await allow(notes, one, .always)
        store.set { $0.writing = .refused(-1) }
        let back = await person.takeBackAll()
        XCTAssertEqual(back, .onlyUntilProsperEnds(.refused(-1)))
        XCTAssertEqual(rule.check(use), .notAllowed)
        let open = try await question(notes, one)
        XCTAssertFalse(open.mayKeep)
        XCTAssertTrue(open.sentences.contains(AppKeptProblem.notTakenBack.sentence))
        store.set { $0.writing = nil }
        let again = await person.takeBackAll()
        XCTAssertEqual(again, .done)
        remake()
        await expect(notes, two, "question")
    }

    /// Always once more, which the Keychain refuses too: it is for that session, and what was taken back stays so.
    func testAnAlwaysThatCannotBeKeptBringsNothingBackThatWasTakenBack() async throws {
        _ = try await allow(notes, one, .always)
        let kept = try await person.kept()?.get()
        let app = try XCTUnwrap(kept?.first)
        store.set { $0.writing = .locked }
        let back = await person.takeBack(app)
        XCTAssertEqual(back, .onlyUntilProsperEnds(.locked))
        let open = try await question(notes, one)
        await expect(answer: open.id, .always, .onlyThisSession(.locked))
        await expect(notes, one, "allowed")
        await expect(notes, two, "question")
    }

    /// Taken back while an agent's question is on its way to the list.
    func testTakenBackWhileTheListIsRead() async throws {
        _ = try await allow(notes, one, .always)
        let kept = try await person.kept()?.get()
        let app = try XCTUnwrap(kept?.last)
        remake()
        store.set { $0.isStuck = true }
        let reads = store.now.reads, asked = Task { await word(notes, two) }
        await until("the list is being read") { store.now.reads > reads }
        hasBegun = false
        let back = Task {
            hasBegun = true
            return await person.takeBack(app)
        }
        // Seen from here, the taking back has run up to its first wait.
        await until("the taking back has begun") { hasBegun }
        store.set { $0.isStuck = false }
        let (answer, done) = (await asked.value, await back.value)
        XCTAssertEqual(done, .done)
        XCTAssertEqual(answer, "question")
    }

    func testAStoreThatRefusesToWriteAllowsThisSessionOnly() async throws {
        store.set { $0.writing = .locked }
        let open = try await question(notes, one)
        await expect(answer: open.id, .always, .onlyThisSession(.locked))
        await expect(notes, one, "allowed")
        await expect(notes, two, "question")
    }

    func testAListThatCannotBeReadAllowsNothingAndIsNotWrittenOver() async throws {
        let good = #"{"apps":[{"bundleID":"com.example.notes","team":"MAKER00001","name":"N","since":0}],"version":"#
        let rows: [(String?, AppKeptProblem?, AppKeptProblem)] = [
            (nil, .noGroup, .noGroup), (nil, .locked, .locked), (nil, .refused(-1), .refused(-1)), ("garbage", nil, .garbage),
            (good + "2}", nil, .newer), (good + "0}", nil, .garbage), (#"{"version":1}"#, nil, .garbage),
            (good.replacingOccurrences(of: "MAKER00001", with: "") + "1}", nil, .garbage),
        ]
        for (text, refusal, problem) in rows {
            make()
            store.set { ($0.data, $0.reading) = (text.map { Data($0.utf8) }, refusal) }
            let open = try await question(notes, one)
            XCTAssertFalse(open.mayKeep, "\(problem)")
            XCTAssertTrue(open.sentences.contains(problem.sentence), "\(problem)")
            await expect(answer: open.id, .always, .notOffered)
            let kept = await person.kept()
            let back = await person.takeBack(AppKept(bundleID: "com.example.notes", team: "MAKER00001", name: "N", since: Date()))
            XCTAssertEqual(kept, .failure(problem))
            XCTAssertEqual(back, .onlyUntilProsperEnds(problem))
            XCTAssertEqual(store.now.data, text.map { Data($0.utf8) })
            XCTAssertEqual(store.now.writes, 0)
        }
        make()
        store.set { $0.data = Data((good + "1}").utf8) }
        await expect(notes, one, "allowed")
    }

    /// The list became unreadable between the question and Always.
    func testANewerListIsNotWrittenOverByAnAnswer() async throws {
        let open = try await question(notes, one), newer = Data(#"{"version":2}"#.utf8)
        store.set { $0.data = newer }
        await expect(answer: open.id, .always, .onlyThisSession(.newer))
        XCTAssertEqual(store.now.data, newer)
    }

    /// Only this writes over a list that cannot be read, and not while the Keychain does not let it be read.
    func testTakeBackAllBeginsANewListOverGarbageAndANewerOne() async throws {
        let newer = Data(#"{"version":2}"#.utf8), good = Self.list("com.example.notes", "MAKER00001")
        let unreadable: [(Data, AppKeptProblem?)] = [(Data("garbage".utf8), nil), (newer, nil), (Data("no data".utf8), .garbage)]
        for (data, problem) in unreadable {
            make()
            store.set { ($0.data, $0.reading) = (data, problem) }
            let back = await person.takeBackAll()
            XCTAssertEqual(back, .done)
            XCTAssertEqual(store.now.writes, 1)
            store.set { $0.reading = nil }
            let kept = await person.kept()
            XCTAssertEqual(kept, .success([]))
            _ = try await allow(notes, one, .always)
            await expect(notes, two, "allowed")
        }
        // Nothing there, or an empty list: nothing is written.
        make()
        let none = await person.takeBackAll()
        XCTAssertEqual(none, .done)
        XCTAssertTrue(store.now.data == nil)
        store.set { $0.data = Data(#"{"version":1,"apps":[]}"#.utf8) }
        let empty = await person.takeBackAll()
        XCTAssertEqual(empty, .done)
        XCTAssertEqual(store.now.writes, 0)

        // Refused when it is read, or when it is written: it is said, nothing counts, and the next try does it.
        for (reading, writing) in [(AppKeptProblem.locked, nil), (.refused(-1), nil), (nil, AppKeptProblem.locked)] as [(AppKeptProblem?, AppKeptProblem?)] {
            make()
            store.set { ($0.data, $0.reading, $0.writing) = (newer, reading, writing) }
            let back = await person.takeBackAll()
            XCTAssertEqual(back, .onlyUntilProsperEnds(reading ?? writing ?? .noGroup))
            XCTAssertEqual(store.now.data, newer)
            store.set { ($0.data, $0.reading, $0.writing) = (good, nil, nil) }
            let kept = await person.kept()
            XCTAssertEqual(kept, .failure(.notTakenBack))
            await expect(notes, one, "question")
            let again = await person.takeBackAll()
            XCTAssertEqual(again, .done)
            await expect(notes, two, "question")
        }
        for problem in [AppKeptProblem.garbage, .newer] { XCTAssertTrue(problem.sentence.contains("ake back all in Settings"), problem.sentence) }
    }

    nonisolated private static func list(_ bundleID: String, _ team: String) -> Data {
        Data(#"{"version":1,"apps":[{"bundleID":"\#(bundleID)","team":"\#(team)","name":"N","since":0}]}"#.utf8)
    }

    /// For each line that came later: an app kept as Always Allow before is asked for again, and can be used for the session.
    func testANewLineTakesAnOldAlwaysAway() async throws {
        let accounts = "It is signed in to your accounts and can fill in your passwords.", sends = "It can send in your name and may show sign-in codes."
        let rows: [(id: String, isApples: Bool, links: Set<ProgramFacts.Link>, sentence: String)] = [
            ("com.example.browser", false, [.web], accounts), ("net.tampermonkey.SafariWebExt", false, [], accounts),
            ("com.example.mail", false, [.mail], sends), ("com.apple.MobileSMS", true, [], sends),
            ("com.apple.ScreenSharing", true, [], "It can control another computer."),
            ("com.apple.DiskUtility", true, [], "It can erase or move your data."),
            ("org.gpgtools.gpgkeychain", false, [], "It holds secret keys."),
        ]
        for (id, isApples, links, sentence) in rows {
            make()
            let team = isApples ? AppWho.apple : "MAKER00001"
            store.set { $0.data = Self.list(id, team) }
            if !links.isEmpty {   // The same app by the same list, before it opened links.
                mac.add(notes, id: id, path: "/Applications/Example.app")
                await expect(notes, two, "allowed")
            }
            mac.add(notes, id: id, team: isApples ? nil : team, path: isApples ? "/System/Applications/Example.app" : "/Applications/Example.app") {
                ($0.isPlatform, $0.links) = (isApples, links)
            }
            let open = try await question(notes, one)
            XCTAssertEqual(open.who, .made(bundleID: id, team: team))
            XCTAssertFalse(open.mayKeep, id)
            XCTAssertTrue(open.sentences.contains(sentence), id)
            await expect(answer: open.id, .always, .notOffered)
            await expect(answer: open.id, .thisSession, .done)
            await expect(notes, one, "allowed")
            await expect(notes, two, "question")
            XCTAssertEqual(store.now.writes, 0)
        }
    }

    // MARK: limits

    func testAStuckReaderAndAStuckKeychainEnd() async throws {
        var limits = AppAllowed.Limits()
        limits.keychain = .milliseconds(30)
        make(limits)
        store.set { $0.isStuck = true }
        let open = try await question(notes, one)
        XCTAssertTrue(open.sentences.contains(AppKeptProblem.noAnswer.sentence))
        rule.drop(open.id, of: one.session)
        store.set { $0.isStuck = false }

        limits.reading = .milliseconds(30)
        make(limits)
        mac.set { $0.isHolding = true }
        for _ in 0..<AppAllowed.mostReading { await expect(notes, one, "never judged(ProtectedPrograms.ProgramVerdict.Reason.tookTooLong)") }
        await expect(notes, one, "busy")
        mac.set { $0.isHolding = false }
        await until("the looks came back") { rule.remaining.reading == 0 }
        XCTAssertEqual(rule.remaining.questions, 0, "a late look opens nothing")
    }

    func testAThousandQuestionsLeaveNothingBehind() async throws {
        for _ in 0..<1000 {
            let open = try await question(notes, one)
            rule.drop(open.id, of: one.session)
        }
        let left = rule.remaining
        XCTAssertEqual([left.sessions, left.questions, left.allowances, left.refusals, left.reading], [1, 0, 0, 0, 0])
        ends[one.session]?()
        XCTAssertEqual(rule.remaining.sessions, 0)
        weak var gone = rule
        (rule, person) = (nil, nil)
        await until("nothing holds the rule") { gone == nil }
    }

    // MARK: words and types

    /// Every sentence of a question at once, for a person to read.
    func testTheWords() async throws {
        func text(_ question: AppQuestion) -> String { ([question.title] + question.sentences + [question.ownBuildBox.map { "[ ] " + $0 } ?? "-"]).joined(separator: "\n") }
        let reads = "It can read everything this app shows and act in it as you."
        let wall = "This is a rule for Prosper's own tools and no wall: an agent has a shell with your rights and can get around it."
        let maker = try await question(notes, one)
        XCTAssertEqual(text(maker), """
            Claude in session “api” wants to use “Example Notes”.
            \(reads)
            It is at “/Applications/Example Notes.app”.
            It is signed by the maker with the team MAKER00001, as “com.example.notes”.
            Always Allow is for every session, until you take it back in Settings.
            \(wall)
            -
            """)
        rule.drop(maker.id, of: one.session)

        mac.add(notes, id: "com.apple.Notes", team: nil, path: "/System/Applications/Notes.app") { $0.isPlatform = true }
        let apple = try await question(notes, one)
        XCTAssertEqual(text(apple), """
            Claude in session “api” wants to use “Notes”.
            \(reads)
            It is at “/System/Applications/Notes.app”.
            It is made by Apple.
            Always Allow is for every session, until you take it back in Settings.
            \(wall)
            -
            """)
        rule.drop(apple.id, of: one.session)

        mac.add(own, id: "com.example.own", team: nil, path: "/Users/example/build/Own\u{202E}\n.app") {
            ($0.makersCopyInstalled, $0.entitlements, $0.identifier) = (true, [.networkFilter], "com.googlecode.iterm2")
            $0.links = [.web, .mail]
        }
        let build = try await question(own, one)
        XCTAssertEqual(text(build), """
            Claude in session “api” wants to use “Own”.
            \(reads)
            It is at “/Users/example/build/Own  .app”.
            Nobody vouches for it: it has no maker's signature, and it calls itself “com.example.own”.
            It can switch off protection.
            It can run commands without the agent's own checks.
            It is signed in to your accounts and can fill in your passwords.
            It can send in your name and may show sign-in codes.
            \(wall)
            [ ] This is my own build of “Own”
            """)
        rule.drop(build.id, of: one.session)
        mac.add(other, id: "com.tinyapp.tableplus", path: "/Applications/TablePlus.app")
        let production = try await question(other, one)
        XCTAssertTrue(production.sentences.contains("It may be connected to production."))
        XCTAssertFalse(production.mayKeep, "a program with a line is for this session")
        XCTAssertEqual(ProgramVerdict.Line.allCases.compactMap(AppWords.sentence).joined(separator: "\n"), """
            It can switch off protection.
            It can run commands without the agent's own checks.
            It may be connected to production.
            It is signed in to your accounts and can fill in your passwords.
            It can send in your name and may show sign-in codes.
            It can control another computer.
            It can erase or move your data.
            It holds secret keys.
            """)
        XCTAssertEqual(AppNever.judged(.listed(.phone)).sentence, "Prosper never lets an agent use your phone through this Mac.")
    }

    func testAReplacedProgramSaysHowToGoOn() async {
        mac.set { $0.programs[.running(token: Data([1]))]?.isReplaced = true; $0.programs[.running(token: Data([1]))]?.signature = .unreadable }
        await expect(notes, one, "never replaced")
        XCTAssertTrue(AppNever.replaced.sentence.contains("start it again"))
    }

    /// The Keychain is asked for nothing here: only the shape of the question to it.
    func testTheKeychainIsAskedQuietlyForAnItemOfThisMac() {
        let keychain = AppKeptKeychain(service: "example"), query = keychain.query(), new = keychain.addition(Data([1]))
        XCTAssertEqual((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed, true)
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(new[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(AppKeptKeychain.problem(-34018), .noGroup)
        XCTAssertEqual(AppKeptKeychain.problem(-25308), .locked)
        XCTAssertEqual(AppKeptKeychain.problem(-25293), .refused(-25293))
        XCTAssertTrue(AppKeptKeychain.problem(0) == nil)
    }

    /// Only this file can make the person's side, and no command names it.
    func testNoCommandCanAnswer() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let rule = try String(contentsOf: sources.appendingPathComponent("ProsperAppBlock/AppAllowed.swift"), encoding: .utf8)
        XCTAssertTrue(rule.contains("fileprivate init(_ rule: AppAllowed)"))
        XCTAssertEqual(rule.components(separatedBy: "AppPerson(").count, 2, "made in one place")
        for line in ["fileprivate func answer(", "fileprivate func set(isOn", "fileprivate func keptApps(", "fileprivate func takeBack("] {
            XCTAssertTrue(rule.contains(line), line)
        }
        var count = 0
        for folder in ["ProsperControl", "ProsperBlockCore", "ProsperApp/Control", "ProsperAppBlock"] {
            let files = FileManager.default.enumerator(at: sources.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            for case let file as URL in files ?? .init() where file.pathExtension == "swift" && file.lastPathComponent != "AppAllowed.swift" {
                count += 1
                let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { !$0.contains("///") }.joined(separator: "\n")
                XCTAssertFalse(code.contains("AppPerson"), file.lastPathComponent)
            }
        }
        XCTAssertGreaterThan(count, 20)
    }
}

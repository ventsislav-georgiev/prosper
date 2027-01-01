import Darwin
@testable import ProcessHelperCore
import ProtectedPrograms
import XCTest

/// #3648: the way from a request to the one use of an administrator's yes. Clock, programs and answers are made up; nothing is done
/// to any program.
final class HelperGrantsTests: XCTestCase {
    private let second: UInt64 = 1_000_000_000

    /// The Mac as the helper sees it, and what it was told to do.
    private final class Mac {
        var refs: [Int32: ProcessRef] = [:]
        var facts: [Int32: ProgramFacts] = [:]
        var unreadable: Set<Int32> = []
        var teams: Set<String>? = []
        var done: [String] = []
        /// Called when the facts of a program were read.
        var afterFacts: (Int32) -> Void = { _ in }

        /// #3678: by id.
        var connections: [UInt64: HelperConnection.Look] = [:]
        static func connection(_ id: UInt64, of pid: Int32, for delegate: Int32 = 0, isEstablished: Bool = true) -> HelperConnection {
            HelperConnection(id: id, owner: pid, delegate: delegate, local: .init(address: 0xC000_020A, port: 50_001), remote: .init(address: 0xC000_0207, port: 993), isEstablished: isEstablished, next: 7)
        }

        init() { for pid: Int32 in 100..<120 { put(pid) } }

        func put(_ pid: Int32, version: Int32 = 1, _ change: (inout ProgramFacts) -> Void = { _ in }) {
            refs[pid] = ProcessRef(pid: pid, uniqueID: UInt64(pid), pidVersion: version)
            var made = ProgramFacts(ourTeam: "OURTEAM001", person: 501, session: .none)
            (made.signature, made.team, made.user, made.path) = (.valid, "STRANGER01", 501, "/Applications/Practice \(pid).app")
            change(&made)
            facts[pid] = made
        }

        var eyes: HelperEyes {
            HelperEyes(ours: 9, look: { self.unreadable.contains($0) ? .unreadable : self.refs[$0].map { .found($0) } ?? .none },
                       facts: { ref in
                           defer { self.afterFacts(ref.pid) }
                           return self.facts[ref.pid]
                       }, teams: { self.teams }, connection: { self.connections[$0] ?? .none })
        }
    }

    private var mac = Mac(), gate = HelperGate(ours: 9), grants = HelperGrants(), questions = HelperQuestions(), forms: UInt64 = 0

    override func setUp() {
        (mac, gate, grants, questions, forms) = (Mac(), HelperGate(ours: 9), HelperGrants(), HelperQuestions(), 0)
        gate.userAtScreen = 501
        for id: UInt64 in [1, 2] { XCTAssertEqual(gate.connect(id, user: 501), .done) }
    }

    private func caller(_ id: UInt64 = 1) throws -> HelperCaller { try XCTUnwrap(gate.caller(id).1) }
    private func ref(_ pid: Int32) -> ProcessRef { ProcessRef(pid: pid, uniqueID: UInt64(pid), pidVersion: 1) }

    private func begin(_ kind: HelperAction.Kind = .end, _ value: UInt64 = 0, from id: UInt64 = 1, at now: UInt64 = 0) throws -> UInt64 {
        let (result, number) = grants.begin(kind: kind.rawValue, value: value, from: try caller(id), now: now, eyes: mac.eyes)
        XCTAssertEqual(result, .done)
        return number
    }
    private func add(_ number: UInt64, _ pid: Int32, from id: UInt64 = 1, at now: UInt64 = 0) throws -> HelperResult {
        grants.add(number, ref(pid), from: try caller(id), now: now, eyes: mac.eyes)
    }
    private func approve(_ number: UInt64, from id: UInt64 = 1, at now: UInt64 = 0) throws -> HelperGrants.Asking {
        forms += 1
        return grants.approve(number, HelperForm(forms, 0, 0, 0), from: try caller(id), now: now, questions: &questions)
    }
    private func answered(_ number: UInt64, _ said: HelperSaid?, at now: UInt64 = 0) -> HelperResult? {
        grants.answered(number, said, now: now, questions: &questions)
    }
    private func isAsked(_ asking: HelperGrants.Asking) -> Bool { if case .ask = asking { true } else { false } }

    /// A request with these programs and a yes at `now`.
    private func approved(_ pids: [Int32] = [100], _ kind: HelperAction.Kind = .end, from id: UInt64 = 1, at now: UInt64 = 0) throws -> UInt64 {
        let number = try begin(kind, from: id, at: now)
        for pid in pids { XCTAssertEqual(try add(number, pid, from: id, at: now), .done) }
        XCTAssertTrue(isAsked(try approve(number, from: id, at: now)))
        XCTAssertEqual(answered(number, .yes, at: now), .done)
        return number
    }
    private func perform(_ number: UInt64, from id: UInt64 = 1, at now: UInt64 = 0) throws -> (HelperResult, HelperGrant?) {
        grants.perform(number, from: try caller(id), now: now)
    }
    private func run(_ grant: HelperGrant?, stop: () -> HelperResult? = { nil }) throws -> [HelperResult] {
        try XCTUnwrap(grant).run(mac.eyes, stop: stop) { action, ref in
            mac.done.append("\(action.kind) \(ref.pid)")
            return .done
        }
    }

    // MARK: kinds and values

    func testKindsAndTheirValues() {
        let good: [(UInt32, UInt64, HelperAction)] = [
            (1, 0, .end), (2, 0, .forceEnd), (3, 0, .priority(0)), (3, 1, .priority(1)), (3, 20, .priority(20)),
            (4, 0, .background(false)), (4, 1, .background(true)), (5, 0, .purge), (6, 1, .close(1)), (6, .max, .close(.max)), (7, 1, .job(.start)), (7, 7, .job(.switchOff)),
        ]
        for (kind, value, action) in good {
            XCTAssertEqual(HelperAction(kind: kind, value: value), action)
            XCTAssertEqual([UInt64(action.kind.rawValue), action.value], [UInt64(kind), value])
        }
        XCTAssertEqual(Set(good.map { $0.2.kind }), Set(HelperAction.Kind.allCases), "control: every kind is here")
        let bad: [(UInt32, UInt64)] = [(0, 0), (5, 1), (5, .max), (6, 0), (7, 0), (7, 8), (7, .max), (.max, 0), (1, 1), (2, 1), (2, .max), (3, 21), (3, .max), (4, 2), (4, .max)]
        for (kind, value) in bad {
            XCTAssertTrue(HelperAction(kind: kind, value: value) == nil, "\(kind) \(value)")
            let (result, number) = grants.begin(kind: kind, value: value, from: gate.caller(1).1!, now: 0, eyes: mac.eyes)
            XCTAssertEqual(result, .unknownCall)
            XCTAssertEqual(number, 0)
        }
    }

    /// The app of today knows none of them, and no number may mean another thing one day.
    func testTheNewAnswersHaveTheirNumbers() {
        XCTAssertEqual([HelperResult.tooMany, .needsApproval, .protectedByMacOS, .needsNewerMacOS, .failed].map(\.rawValue), [16, 17, 18, 19, 20])
        XCTAssertEqual([HelperResult.stillThere, .notThisWay, .jobRefused].map(\.rawValue), [21, 22, 23])
        XCTAssertEqual(HelperResult.allCases.map(\.rawValue), Array(0...24))
    }

    // MARK: the whole way

    func testWhatWasAddedIsWhatHappensInThatOrder() throws {
        let number = try approved([103, 100, 101], .forceEnd)
        let (result, grant) = try perform(number)
        XCTAssertEqual(result, .done)
        XCTAssertEqual(mac.done, [], "nothing by itself")
        XCTAssertEqual(try run(grant), [.done, .done, .done])
        XCTAssertEqual(mac.done, ["forceEnd 103", "forceEnd 100", "forceEnd 101"])
    }

    func testTheValueGoesWithTheYes() throws {
        let number = try begin(.priority, 7)
        XCTAssertEqual(try add(number, 100), .done)
        XCTAssertTrue(isAsked(try approve(number)))
        XCTAssertEqual(answered(number, .yes), .done)
        XCTAssertEqual(try perform(number).1?.action, .priority(7))
    }

    /// It is gone from the books before anything was done.
    func testAYesIsUsedOnce() throws {
        let number = try approved()
        let (_, first) = try perform(number)
        XCTAssertEqual(mac.done, [])
        let (again, second) = try perform(number)
        XCTAssertEqual(again, .needsApproval)
        XCTAssertTrue(second == nil)
        XCTAssertEqual(try run(first), [.done])
        XCTAssertEqual(try perform(number).0, .needsApproval)
    }

    /// #3654: the grant itself refuses, whoever kept it. Nobody is looked at for that.
    func testAGrantRunsOnce() throws {
        let (_, grant) = try perform(try approved([100, 101]))
        XCTAssertEqual(try run(grant), [.done, .done])
        mac.afterFacts = { _ in XCTFail("no program is looked at") }
        XCTAssertEqual(try run(grant), [.needsApproval, .needsApproval])
        XCTAssertEqual(mac.done, ["end 100", "end 101"])
    }

    func testAYesLastsThirtySeconds() throws {
        for (now, want) in [(0, .done), (30 * second - 1, .done), (30 * second, .needsApproval), (31 * second, .needsApproval)] as [(UInt64, HelperResult)] {
            setUp()
            let start = 5 * second, number = try approved(at: start)
            let (result, grant) = try perform(number, at: start + now)
            XCTAssertEqual(result, want, "\(now)")
            XCTAssertEqual(grant != nil, want == .done)
            XCTAssertEqual(try perform(number, at: start).0, .needsApproval, "a late one is used up too")
        }
        setUp()
        let number = try approved(at: 5 * second)
        XCTAssertEqual(try perform(number, at: 5 * second - 1).0, .needsApproval, "a time before the yes")
    }

    func testWithoutAYesNothingIsPerformed() throws {
        let number = try begin()
        XCTAssertEqual(try perform(number).0, .needsApproval)
        XCTAssertEqual(try add(number, 100), .done)
        XCTAssertEqual(try perform(number).0, .needsApproval)
        XCTAssertTrue(isAsked(try approve(number)))
        XCTAssertEqual(try perform(number).0, .needsApproval, "the dialog is there")
        XCTAssertEqual(answered(number, .yes), .done, "asking too early spoiled nothing")
        XCTAssertEqual(try perform(number).0, .done)
    }

    // MARK: who

    func testAnotherConnectionHasNoPartInIt() throws {
        let open = try begin()
        XCTAssertEqual(try add(open, 100, from: 2), .needsApproval)
        XCTAssertEqual(try approve(open, from: 2), .refuse(.needsApproval))
        XCTAssertTrue(grants.withdraw(open, from: try caller(2)) == nil)
        XCTAssertEqual(try add(open, 100), .done, "it is as it was")
        XCTAssertTrue(isAsked(try approve(open)))
        XCTAssertEqual(answered(open, .yes), .done)
        XCTAssertEqual(try perform(open, from: 2).0, .needsApproval)
        let other = try begin(from: 2)
        XCTAssertNotEqual(other, open)
        XCTAssertEqual(try perform(open, from: 2).0, .needsApproval, "nor beside one of its own")
        XCTAssertEqual(try perform(open).0, .done)
    }

    /// The same number of a connection, given again, with another person.
    func testAnotherUserHasNoPartInIt() throws {
        let number = try approved()
        gate.disconnect(1)
        XCTAssertEqual(gate.connect(1, user: 502), .done)
        gate.userAtScreen = 502
        XCTAssertEqual(try perform(number).0, .needsApproval)
    }

    func testWhoMayAskAtAll() {
        XCTAssertEqual(gate.reads, .off, "control: the switch of the reads is no condition")
        XCTAssertEqual(gate.caller(1).0, .done)
        XCTAssertEqual(gate.caller(1).1?.user, 501)
        XCTAssertEqual(gate.caller(3).0, .notConnected)
        for user in [nil, 0, 502] as [uid_t?] {
            gate.userAtScreen = user
            XCTAssertEqual(gate.caller(1).0, .wrongUser)
            XCTAssertTrue(gate.caller(1).1 == nil)
        }
        gate.userAtScreen = 501
        gate.reads = .on(user: 501)
        let ref = self.ref(100)
        XCTAssertEqual(gate.begin(.openFiles(ref), from: 1, now: 0) { _ in .found(ref) }, .run)
        gate.disconnect(1)
        XCTAssertEqual(gate.caller(1).0, .notConnected, "it has gone, its call still runs")
        XCTAssertTrue(gate.caller(1).1 == nil)
    }

    // MARK: what ends a request

    func testTheConnectionCloses() throws {
        let number = try approved(), one = try caller()
        XCTAssertTrue(grants.disconnect(1) == nil, "nobody waits for a dialog")
        XCTAssertEqual(grants.perform(number, from: one, now: 0).0, .needsApproval, "between the yes and perform")
        let asked = try begin(from: 2)
        XCTAssertEqual(try add(asked, 100, from: 2), .done)
        XCTAssertTrue(isAsked(try approve(asked, from: 2)))
        XCTAssertEqual(grants.disconnect(2), asked)
        let open = try begin()
        XCTAssertEqual(try add(open, 100), .done)
        XCTAssertEqual(try approve(open), .refuse(.busy), "the dialog of the one who left is still on the screen")
        XCTAssertTrue(answered(asked, .yes) == nil, "a yes nobody waits for")
        XCTAssertEqual(try perform(asked, from: 2).0, .needsApproval)
        XCTAssertTrue(isAsked(try approve(open)))
    }

    func testTheSwitchGoesOff() throws {
        let ready = try approved(), asked = try begin(from: 2)
        XCTAssertEqual(try add(asked, 101, from: 2), .done)
        XCTAssertTrue(isAsked(try approve(asked, from: 2)))
        XCTAssertEqual(grants.endAll(), [asked])
        XCTAssertEqual(grants.endAll(), [])
        XCTAssertEqual(try perform(ready).0, .needsApproval)
        XCTAssertTrue(answered(asked, .yes) == nil)
        XCTAssertEqual(try perform(asked, from: 2).0, .needsApproval)
    }

    func testWithdrawnAndBegunAnew() throws {
        let number = try approved()
        XCTAssertTrue(grants.withdraw(number, from: try caller()) == nil)
        XCTAssertEqual(try perform(number).0, .needsApproval)
        let old = try approved(), new = try begin()
        XCTAssertEqual(try perform(old).0, .needsApproval, "one request for each connection")
        XCTAssertEqual(try add(new, 100), .done)
        XCTAssertTrue(isAsked(try approve(new)))
        XCTAssertEqual(grants.begin(kind: 1, value: 0, from: try caller(), now: 0, eyes: mac.eyes).0, .busy, "its dialog is there")
        XCTAssertEqual(grants.withdraw(new, from: try caller()), new)
        XCTAssertTrue(answered(new, .yes) == nil)
        XCTAssertEqual(try perform(new).0, .needsApproval)
    }

    func testTwoMinutesWithoutAYes() throws {
        let start = 7 * second, limit = 120 * second
        for (after, added, said) in [(limit - 1, .done, .done), (limit, .timeout, .timeout), (limit + second, .timeout, .timeout)] as [(UInt64, HelperResult, HelperResult)] {
            setUp()
            let open = try begin(at: start)
            XCTAssertEqual(try add(open, 100, at: start + after), added, "\(after)")
            setUp()
            let waits = try begin(at: start)
            XCTAssertEqual(try add(waits, 100, at: start), .done)
            let asking = try approve(waits, at: start + after)
            XCTAssertEqual(isAsked(asking), added == .done)
            if added == .timeout { XCTAssertEqual(asking, .refuse(.timeout)) }
            setUp()
            let asked = try begin(at: start)
            XCTAssertEqual(try add(asked, 100, at: start), .done)
            XCTAssertTrue(isAsked(try approve(asked, at: start)))
            XCTAssertEqual(answered(asked, .yes, at: start + after), said)
            XCTAssertEqual(try perform(asked, at: start + after).0, said == .done ? .done : .needsApproval)
        }
    }

    func testTheClockOfTheServiceEndsThem() throws {
        let asked = try begin()
        XCTAssertEqual(try add(asked, 100), .done)
        XCTAssertTrue(isAsked(try approve(asked)))
        let open = try begin(from: 2, at: second)
        XCTAssertEqual(grants.expire(now: 120 * second - 1), [])
        XCTAssertEqual(grants.expire(now: 120 * second), [asked])
        XCTAssertTrue(answered(asked, .yes, at: 120 * second) == nil)
        XCTAssertEqual(try add(open, 101, from: 2, at: 120 * second), .done, "the later one is still there")
        XCTAssertEqual(grants.expire(now: 121 * second), [], "nobody waits for its dialog")
        XCTAssertEqual(try add(open, 102, from: 2, at: 121 * second), .needsApproval)
        let ready = try approved(at: 200 * second)
        XCTAssertEqual(grants.expire(now: 230 * second - 1), [])
        XCTAssertEqual(try perform(ready, at: 229 * second).0, .done)
    }

    // MARK: the dialog

    func testEachAnswer() throws {
        for (said, want) in [(.no, .declined), (.notOurRule, .unreadable), (.failed(-60008), .unreadable), (nil, .unreadable)] as [(HelperSaid?, HelperResult)] {
            setUp()
            let number = try begin()
            XCTAssertEqual(try add(number, 100), .done)
            XCTAssertTrue(isAsked(try approve(number)))
            XCTAssertEqual(answered(number, said), want)
            XCTAssertEqual(try perform(number).0, .needsApproval)
            XCTAssertTrue(answered(number, .yes) == nil, "told twice")
            XCTAssertEqual(try perform(number).0, .needsApproval)
        }
    }

    /// One for the whole helper, the switch's too.
    func testOneDialogAtATime() throws {
        XCTAssertTrue(questions.begin(HelperForm(1, 1, 1, 1), now: 0) == nil, "the switch asks")
        let one = try begin(), two = try begin(from: 2)
        XCTAssertEqual(try approve(one), .refuse(.notAllowed), "nothing to ask about")
        for (number, id) in [(one, 1), (two, 2)] as [(UInt64, UInt64)] { XCTAssertEqual(try add(number, 100, from: id), .done) }
        XCTAssertEqual(try approve(one), .refuse(.busy))
        questions.ended(.yes, now: 0)
        XCTAssertTrue(isAsked(try approve(one)), "busy did not end it")
        XCTAssertEqual(try approve(one), .refuse(.busy))
        XCTAssertEqual(try approve(two, from: 2), .refuse(.busy))
        XCTAssertEqual(try add(one, 101), .busy, "nothing comes to what the person reads")
        XCTAssertEqual(answered(one, .yes), .done)
        XCTAssertEqual(try add(one, 101), .needsApproval, "nor to what was approved")
        XCTAssertEqual(try approve(one), .refuse(.needsApproval))
        XCTAssertEqual(try perform(one).1?.programs, [ref(100)])
    }

    func testThreeRefusalsAndThePause() throws {
        for _ in 1...3 {
            let number = try begin()
            XCTAssertEqual(try add(number, 100), .done)
            XCTAssertTrue(isAsked(try approve(number)))
            XCTAssertEqual(answered(number, .no), .declined)
        }
        let number = try begin(from: 2)
        XCTAssertEqual(try add(number, 100, from: 2), .done)
        XCTAssertEqual(try approve(number, from: 2, at: 60 * second - 1), .refuse(.busy), "another connection does not help")
        XCTAssertTrue(isAsked(try approve(number, from: 2, at: 60 * second)))
    }

    func testAFormIsGoodForOneQuestion() throws {
        let number = try begin(), form = HelperForm(1, 2, 3, 4)
        XCTAssertEqual(try add(number, 100), .done)
        XCTAssertTrue(isAsked(grants.approve(number, form, from: try caller(), now: 0, questions: &questions)))
        XCTAssertEqual(answered(number, .no), .declined)
        let next = try begin()
        XCTAssertEqual(try add(next, 100), .done)
        XCTAssertEqual(grants.approve(next, form, from: try caller(), now: 0, questions: &questions), .refuse(.notAllowed))
    }

    // MARK: programs

    func testAtMostEightAndNoneTwice() throws {
        let number = try begin()
        for pid: Int32 in 100..<108 { XCTAssertEqual(try add(number, pid), .done) }
        guard case .ask(let text, let action, let pids) = try approve(number) else { return XCTFail("eight are allowed") }
        XCTAssertEqual(action, .end)
        XCTAssertEqual(pids, Array(100..<108))
        XCTAssertEqual(text.split(separator: "\n").count, 9)
        XCTAssertEqual(answered(number, .yes), .done)
        let more = try begin()
        for pid: Int32 in 100..<108 { XCTAssertEqual(try add(more, pid), .done) }
        XCTAssertEqual(try add(more, 108), .tooMany)
        XCTAssertEqual(try approve(more), .refuse(.needsApproval), "the whole request")
        let twice = try begin()
        XCTAssertEqual(try add(twice, 100), .done)
        XCTAssertEqual(try add(twice, 100), .notAllowed)
        XCTAssertEqual(try approve(twice), .refuse(.needsApproval))
    }

    func testOneRefusedBeforeTheDialogRefusesAll() throws {
        mac.put(101) { $0.entitlements = [.endpointSecurity] }
        mac.put(102, version: 2)
        mac.unreadable = [103]
        mac.put(104) { $0.signature = .unreadable }
        mac.put(105) { $0.session = .agent }
        mac.facts[106] = nil
        mac.refs[107] = nil
        mac.put(9)
        mac.put(1)
        for (pid, want) in [(101, .notAllowed), (102, .gone), (103, .unreadable), (104, .unreadable), (105, .notAllowed), (106, .unreadable),
                            (107, .gone), (9, .notAllowed), (1, .notAllowed), (0, .notAllowed), (-1, .notAllowed)] as [(Int32, HelperResult)] {
            let number = try begin()
            XCTAssertEqual(try add(number, 100), .done)
            XCTAssertEqual(grants.add(number, ProcessRef(pid: pid, uniqueID: UInt64(max(pid, 0)), pidVersion: 1), from: try caller(), now: 0, eyes: mac.eyes), want, "\(pid)")
            XCTAssertEqual(try add(number, 108), .needsApproval)
            XCTAssertEqual(try approve(number), .refuse(.needsApproval))
        }
        mac.teams = nil
        XCTAssertEqual(try add(try begin(), 100), .unreadable, "who protects this Mac is not known")
        mac.teams = ["STRANGER01"]
        XCTAssertEqual(try add(try begin(), 100), .notAllowed)
    }

    /// The kind counts: a program with passwords may be asked to end, no more.
    func testTheVerdictIsThatOfTheKind() throws {
        mac.put(101) { $0.bundleID = "com.bitwarden.desktop" }
        for kind in HelperAction.Kind.allCases {
            // #3679: a job goes by its label, so no program at all is taken for it.
            mac.connections[1] = .found(Mac.connection(1, of: 101))
            XCTAssertEqual(try add(try begin(kind, kind == .close || kind == .job ? 1 : 0), 101), kind == .end || kind == .close ? .done : .notAllowed, "\(kind)")
        }
    }

    func testEveryReasonHasItsAnswer() {
        XCTAssertTrue(HelperResult(ActionVerdict.may) == nil)
        let unreadable: Set<String> = ["unreadable", "replaced", "changed", "protectorsUnknown"]
        for reason in ActionVerdict.Reason.allCases {
            XCTAssertEqual(HelperResult(.never(reason)), unreadable.contains("\(reason)") ? .unreadable : .notAllowed, "\(reason)")
        }
    }

    /// While the facts are read the program becomes another one.
    func testAProgramThatChangesWhileItIsLookedAt() throws {
        mac.afterFacts = { [mac] pid in mac.put(pid, version: 2) }
        XCTAssertEqual(try add(try begin(), 100), .gone)
        mac = Mac()
        let (_, grant) = try perform(try approved([100, 101]))
        mac.afterFacts = { [mac] pid in if pid == 100 { mac.put(pid, version: 2) } }
        XCTAssertEqual(try run(grant), [.gone, .done])
        XCTAssertEqual(mac.done, ["end 101"])
    }

    func testAfterTheDialogOnlyTheChangedOneIsLeftOut() throws {
        let changes: [(String, (Mac) -> Void, HelperResult)] = [
            ("an exec", { $0.put(101, version: 2) }, .gone),
            ("another start", { $0.refs[101] = ProcessRef(pid: 101, uniqueID: 900, pidVersion: 1) }, .gone),
            ("ended", { $0.refs[101] = nil }, .gone),
            ("its session began", { $0.put(101) { $0.session = .agent } }, .gone),
            ("its file was replaced", { $0.put(101) { ($0.signature, $0.isReplaced) = (.unreadable, true) } }, .gone),
            ("the kernel says nothing", { $0.unreadable = [101] }, .unreadable),
            ("no facts", { $0.facts[101] = nil }, .unreadable),
        ]
        for (what, change, want) in changes {
            setUp()
            let number = try approved([100, 101, 102])
            change(mac)
            XCTAssertEqual(try run(try perform(number).1), [.done, want, .done], what)
            XCTAssertEqual(mac.done, ["end 100", "end 102"], what)
        }
        setUp()
        let number = try approved([100, 101])
        mac.teams = nil
        XCTAssertEqual(try run(try perform(number).1), [.gone, .gone], "the extensions are read anew")
        XCTAssertEqual(mac.done, [])
    }

    /// The looking can take seconds: the caller leaves, or the switch goes off, after the first program.
    func testTheRestIsLeftOutWhenTheCallerGoes() throws {
        for why in [HelperResult.notConnected, .switchedOff, .wrongUser] {
            setUp()
            let (_, grant) = try perform(try approved([100, 101, 102]))
            var asked = 0
            let results = try run(grant) {
                asked += 1
                return asked == 2 ? why : nil
            }
            XCTAssertEqual(results, [.done, why, why], "it does not go on with the third")
            XCTAssertEqual(mac.done, ["end 100"])
        }
    }

    // MARK: closing one connection (#3678)

    private func asked(_ look: HelperConnection.Look?, _ pid: Int32 = 100) throws -> HelperResult {
        mac.connections[5] = look
        return try add(try begin(.close, 5), pid)
    }

    func testOneProgramThatHasTheConnection() throws {
        XCTAssertEqual(try asked(nil), .gone)
        XCTAssertEqual(try asked(.otherKind), .notThisWay)
        XCTAssertEqual(try asked(.unreadable(5)), .unreadable)
        XCTAssertEqual(try asked(.found(Mac.connection(5, of: 100, isEstablished: false))), .gone)
        XCTAssertEqual(try asked(.found(Mac.connection(6, of: 100))), .gone, "another one than was asked for")
        XCTAssertEqual(try asked(.found(Mac.connection(5, of: 101))), .usedByAnother, "another program used it last")
        mac.put(100) { $0.session = .agent }
        XCTAssertEqual(try asked(.found(Mac.connection(5, of: 100))), .notAllowed)
        mac.put(100)

        mac.connections[5] = .found(Mac.connection(5, of: 100))
        let number = try begin(.close, 5)
        XCTAssertEqual(try add(number, 100), .done)
        XCTAssertEqual(try add(number, 101), .tooMany, "a second program")
        XCTAssertEqual(try approve(number), .refuse(.needsApproval), "and the request is over")
    }

    func testTheDialogNamesTheOtherEnd() throws {
        mac.connections[5] = .found(Mac.connection(5, of: 100))
        mac.put(100) { ($0.path, $0.user) = ("/Applications/Ma\u{202E}il\n.app", 0) }
        let number = try begin(.close, 5)
        XCTAssertEqual(try add(number, 100), .done)
        XCTAssertEqual(try approve(number), .ask("Prosper wants to close one connection.\nTo: 192.0.2.7, port 993\nProgram: Mail (root)", .close(5), pids: [100]))
        XCTAssertEqual(answered(number, .yes), .done)
        let grant = try XCTUnwrap(try perform(number).1)
        XCTAssertEqual(grant.connection?.connection, Mac.connection(5, of: 100), "what the person was asked about is what is closed")
        XCTAssertEqual(try run(grant), [.done])
        XCTAssertEqual(try run(grant), [.needsApproval], "once")
        XCTAssertEqual(mac.done, ["close 100"])
    }

    /// The program it is used for is judged as its owner is, when it is added and again before it is closed.
    func testWhomItIsUsedFor() throws {
        let used = HelperConnection.Look.found(Mac.connection(5, of: 100, for: 101))
        XCTAssertEqual(try asked(used), .done)
        XCTAssertEqual(try asked(.found(Mac.connection(5, of: 100, for: 300))), .unreadable, "it has ended")
        mac.put(101) { $0.session = .agent }
        XCTAssertEqual(try asked(used), .notAllowed)
        let changes: [(String, (Mac) -> Void)] = [
            ("a session", { $0.put(101) { $0.session = .agent } }), ("an exec", { $0.put(101, version: 2) }), ("ended", { $0.refs[101] = nil }), ("no facts", { $0.facts[101] = nil })]
        for (what, change) in [("nothing", { _ in })] + changes {
            setUp()
            mac.connections[5] = used
            let number = try begin(.close, 5)
            XCTAssertEqual(try add(number, 100), .done)
            XCTAssertTrue(isAsked(try approve(number)))
            XCTAssertEqual(answered(number, .yes), .done)
            change(mac)
            XCTAssertEqual(try run(try perform(number).1), [what == "nothing" ? .done : .gone], what)
            XCTAssertEqual(mac.done, what == "nothing" ? ["close 100"] : [], what)
        }
    }

    func testWhatTheKernelSaysIsHandedOn() throws {
        let (_, grant) = try perform(try approved([100, 101]))
        XCTAssertEqual(try XCTUnwrap(grant).run(mac.eyes, stop: { nil }) { _, ref in ref.pid == 100 ? .protectedByMacOS : .gone }, [.protectedByMacOS, .gone])
    }
}

/// #3648: what the person reads in macOS' dialog.
final class HelperPromptTests: XCTestCase {
    private func lines(_ programs: [(Int32, String?, uid_t?)]) -> [String] {
        HelperPrompt.lines(programs.map { HelperPrompt.Named(pid: $0.0, path: $0.1, user: $0.2) }, person: 501)
    }
    private func line(_ name: String, user: uid_t? = 501) -> String? { lines([(70, "/opt/" + name, user)]).first }

    func testTheWholeText() {
        let programs = [HelperPrompt.Named(pid: 70, path: "/Applications/Practice.app", user: 501), HelperPrompt.Named(pid: 71, path: "/opt/tool", user: 0)]
        XCTAssertEqual(HelperPrompt.text(.end, programs, person: 501), "Prosper wants to end:\n1. Practice\n2. tool (root)")
        let heads = [HelperAction.end, .forceEnd, .priority(20), .background(true), .background(false)].map {
            HelperPrompt.text($0, [], person: 501)
        }
        XCTAssertEqual(Set(heads).count, 5)
        // #3654: what happens to the programs, not to Prosper.
        XCTAssertEqual(heads.suffix(2), ["Prosper wants to let these run slower, in the background:", "Prosper wants to let these run at normal speed again:"])
        XCTAssertTrue(heads.contains { $0.contains(" 20 ") }, "the value is told")
        // #3677: no program, so no list after it.
        XCTAssertEqual(HelperPrompt.text(.purge, [], person: 501), "Prosper wants to clear this Mac's memory caches. Programs then read their files from the disk again, so this Mac is slower for a moment.")
        for head in heads { XCTAssertTrue(head.hasPrefix("Prosper wants to ") && head.hasSuffix(":"), head) }
    }

    func testNoSignTurnsHidesOrBreaksTheText() {
        XCTAssertEqual(line("to\u{202E}ol\n2. \u{7}an\u{200B}other\u{2028}\u{2066}\u{FEFF}\u{3164}\u{1B}[1m"), "tool2. another[1m")
        XCTAssertEqual(line("  a\u{A0}\u{2003}  b  "), "a b")
        XCTAssertEqual(line("e\u{301}"), "\u{E9}")
        for name in ["\u{202E}\u{200B}", "\u{3164}", " ", "\n"] { XCTAssertEqual(line(name), "process 70", name.debugDescription) }
        XCTAssertEqual(line("..."), "... (process 70)", "nothing to read in it")
        XCTAssertEqual(lines([(70, nil, 501), (71, "/", 0), (72, "", nil)]), ["process 70", "process 71 (root)", "process 72 (user not known)"])
    }

    func testALongNameIsCutAndCarriesItsNumber() {
        let fits = String(repeating: "a", count: 40)
        XCTAssertEqual(line(fits), fits)
        XCTAssertEqual(line(fits + "b"), String(repeating: "a", count: 26) + "… (process 70)")
        XCTAssertEqual(line(fits, user: 0), String(repeating: "a", count: 20) + "… (process 70, root)")
        XCTAssertEqual(line(fits + ".app"), fits)
        // One sign of very many parts is no way around it, and no sign is cut in two.
        let tower = "a" + String(repeating: "\u{316}", count: 500)
        XCTAssertEqual(line(tower), "a\u{316}\u{316}", "#3654: marks are left out before it is counted")
        XCTAssertEqual(line(String(repeating: "\u{1F1E7}\u{1F1EC}", count: 30)), String(repeating: "\u{1F1E7}\u{1F1EC}", count: 13) + "… (process 70)")
        for user in [501, 0, .max, nil] as [uid_t?] {
            for name in [fits, fits + fits, tower, "b"] {
                let all = lines([(.max, "/opt/" + name, user), (.max - 1, "/opt/" + name, user)])
                XCTAssertEqual(all.count, 2)
                for text in all { XCTAssertLessThanOrEqual(text.unicodeScalars.count, HelperPrompt.most, text) }
            }
        }
    }

    /// #3654: a tower of marks would reach the lines above and below.
    func testAtMostTwoMarksInARow() {
        XCTAssertEqual(line("a\u{316}\u{317}b\u{316}\u{317}"), "a\u{316}\u{317}b\u{316}\u{317}")
        XCTAssertEqual(line("a\u{316}\u{317}\u{318}b"), "a\u{316}\u{317}b")
        XCTAssertEqual(line("a\u{316}\u{200B}\u{317}\u{34F}\u{20DD}b"), "a\u{316}\u{317}b", "what is not seen does not part them")
        XCTAssertEqual(lines([(70, "/opt/a\u{316}\u{317}\u{318}", 501), (71, "/opt/a\u{316}\u{317}", 501)]).count { $0.contains("(process 7") }, 2)
    }

    func testTwoThatLookTheSameAreToldApart() {
        XCTAssertEqual(lines([(70, "/opt/tool", 501), (71, "/usr/local/tool", 501), (72, "/opt/other", 501)]),
                       ["tool (process 70)", "tool (process 71)", "other"])
        let long = String(repeating: "a", count: 60), cut = lines([(70, "/opt/" + long + "1", 501), (71, "/opt/" + long + "2", 501)])
        XCTAssertEqual(Set(cut).count, 2)
        XCTAssertEqual(lines([(70, "/opt/to\u{200B}ol", 501), (71, "/opt/tool", 501)]), ["tool (process 70)", "tool (process 71)"])
    }
}

import Darwin
import Foundation
import ProcessHelperCore
@testable import ProcessHelperService
import Security
import XCTest

/// The form whose bytes are 1...32.
func countingHelperForm() throws -> HelperForm { try XCTUnwrap([UInt8](1...32).withUnsafeBytes { HelperForm($0) }) }

/// #3310: the helper's half of the switch, with a made-up macOS: no rule is changed, no dialog appears, and a file is
/// written only by the row that has a folder for it.
final class ProcessHelperSwitchTests: XCTestCase {
    private static let ref = ProcessRef(pid: 70, uniqueID: 7, pidVersion: 3)

    /// Everything only under the lock.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var clock: UInt64 = 5_000_000_000, user: uid_t? = 501, setting = HelperSwitch.off, rule: [String: Any]?
        private var events: [String] = [], lines: [String] = [], ends: [HelperLogLine.End] = [], forms: [HelperForm] = [], prompts: [String] = []
        private var dialog: DispatchSemaphore?, reading: DispatchSemaphore?, looking: DispatchSemaphore?
        private var answer = errAuthorizationSuccess, setAnswer = errAuthorizationSuccess, saveAnswer: Int32 = 0
        private var file: (@Sendable (HelperSwitch) -> Int32)?
        private var readBack: [String: Any]?

        func set(user: uid_t?) { lock.withLock { self.user = user } }
        /// What macOS says to the question; what to setting the rule; the errno of the file.
        func set(answer: OSStatus) { lock.withLock { self.answer = answer } }
        func set(ruleAnswer: OSStatus) { lock.withLock { setAnswer = ruleAnswer } }
        func set(save: Int32) { lock.withLock { saveAnswer = save } }
        /// #3322: a real file instead.
        func set(file: @escaping @Sendable (HelperSwitch) -> Int32) { lock.withLock { self.file = file } }
        /// Before the helper came; and whatever it sets.
        func set(rule: [String: Any]) { lock.withLock { self.rule = rule } }
        func set(readBack: [String: Any]?) { lock.withLock { self.readBack = readBack } }
        func set(_ setting: HelperSwitch) { lock.withLock { self.setting = setting } }
        func pass(ms: UInt64) { lock.withLock { clock += ms * 1_000_000 } }
        /// From now on this does not come back before `signal`.
        func holdDialog() -> DispatchSemaphore { hold(\.dialog) }
        func holdReads() -> DispatchSemaphore { hold(\.reading) }
        func holdRule() -> DispatchSemaphore { hold(\.looking) }
        func letDialogsGo() { lock.withLock { dialog = nil } }
        private func hold(_ which: ReferenceWritableKeyPath<Mac, DispatchSemaphore?>) -> DispatchSemaphore {
            let gate = DispatchSemaphore(value: 0)
            lock.withLock { self[keyPath: which] = gate }
            return gate
        }

        var did: [String] { lock.withLock { events } }
        func times(_ event: String) -> Int { did.filter { $0 == event }.count }
        var log: [String] { lock.withLock { lines } }
        var ended: [HelperLogLine.End] { lock.withLock { ends } }
        var asked: [HelperForm] { lock.withLock { forms } }
        var texts: [String] { lock.withLock { prompts } }
        var stored: HelperSwitch { lock.withLock { setting } }

        private func note(_ event: String, _ gate: KeyPath<Mac, DispatchSemaphore?>) {
            let held = lock.withLock { events.append(event); return self[keyPath: gate] }
            if let held { _ = held.wait(timeout: .now() + 20) }
        }
        private var right: ReadsRightOutside {
            ReadsRightOutside(
                set: { right, rule in
                    XCTAssertEqual(right.rawValue, "eu.illegible.prosper.process.reads")
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    self.events.append("set")
                    if self.setAnswer == errAuthorizationSuccess { self.rule = rule }
                    return self.setAnswer
                },
                get: { _ in
                    self.note("get", \.looking)
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    return self.readBack ?? self.rule
                },
                ask: { right, form, prompt in
                    XCTAssertEqual(right, .reads)
                    self.lock.withLock { self.forms.append(form); self.prompts.append(prompt) }
                    self.note("ask", \.dialog)
                    return self.lock.withLock { self.answer }
                },
                remove: { _ in self.lock.withLock { self.events.append("remove"); return errAuthorizationDenied } })
        }
        var outside: ProcessHelperOutside {
            ProcessHelperOutside(
                now: { self.lock.withLock { self.clock } }, userAtScreen: { self.lock.withLock { self.user } },
                reads: { self.lock.withLock { self.setting } },
                save: { setting in
                    self.lock.withLock {
                        self.events.append("save \(setting)")
                        let failure = self.file?(setting) ?? self.saveAnswer
                        if failure == 0 { self.setting = setting }
                        return failure
                    }
                },
                right: right, acting: .untouched, look: { $0 == 70 ? .found(ProcessHelperSwitchTests.ref) : .none },
                read: { _, _ in
                    self.note("read", \.reading)
                    return HelperReading(result: .done, data: Data([1]))
                },
                log: { line in self.lock.withLock { self.lines.append(line.text) } },
                end: { why in self.lock.withLock { self.ends.append(why) } })
        }
    }

    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [HelperResult?] = [], bytes: [Data?] = []
        func take(_ result: Int32) { lock.withLock { all.append(HelperResult(rawValue: result)) } }
        func take(_ result: Int32, _ data: Data?) { lock.withLock { all.append(HelperResult(rawValue: result)); bytes.append(data) } }
        var results: [HelperResult?] { lock.withLock { all } }
        var data: [Data?] { lock.withLock { bytes } }
    }

    private var lastForm: UInt64 = 0
    /// Never the same twice.
    private func form() -> HelperForm { lastForm += 1; return HelperForm(lastForm, 0, 0, 0) }

    private func server(_ mac: Mac, idle: DispatchTimeInterval = .seconds(60), patience: UInt64 = HelperQuestions.patience) -> ProcessHelperServer {
        ProcessHelperServer(mac.outside, ours: 9, idleTime: idle, endTime: .seconds(60), patience: patience)
    }
    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ until: () -> Bool) {
        let end = Date() + 10
        while !until() {
            guard Date() < end else { return XCTFail("not in time: \(what)", file: file, line: line) }
            usleep(2_000)
        }
    }
    private func turn(_ on: Bool, _ server: ProcessHelperServer, _ id: UInt64, _ form: HelperForm? = nil, line: UInt = #line) -> HelperResult? {
        let answers = Answers()
        server.setReads(on, form ?? self.form(), from: id) { answers.take($0) }
        wait("an answer", line: line) { !answers.results.isEmpty }
        return answers.results.first ?? nil
    }
    private func read(_ server: ProcessHelperServer, _ id: UInt64) -> HelperResult? {
        let answers = Answers()
        server.ask(.threads(Self.ref), from: id) { answers.take($0, $1) }
        wait("an answer") { !answers.results.isEmpty }
        return answers.results.first ?? nil
    }
    /// "On" whose dialog is on the screen.
    private func open(_ mac: Mac, _ server: ProcessHelperServer, _ id: UInt64) -> Answers {
        let answers = Answers(), before = mac.times("ask")
        server.setReads(true, form(), from: id) { answers.take($0) }
        wait("the dialog") { mac.times("ask") == before + 1 }
        return answers
    }
    /// macOS was just let go: the server has heard its answer when this comes back.
    private func heard(_ server: ProcessHelperServer) { usleep(100_000); server.queue.sync {} }

    // MARK: the answer

    func testAYes() throws {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, form = try countingHelperForm()
        XCTAssertEqual(read(server, id), .switchedOff)
        XCTAssertEqual(turn(true, server, id, form), .done)
        XCTAssertEqual(mac.did, ["set", "get", "ask", "save on(user: 501)"], "the rule before the question, the file after it")
        XCTAssertEqual(mac.asked, [form])
        XCTAssertEqual(mac.texts, ["Prosper wants to read facts of all programs on this Mac, also those of other users and of macOS. These facts include the files that are read and written by programs."])
        XCTAssertEqual(read(server, id), .done, "at once: no time has passed")
        XCTAssertEqual(mac.log, ["reads on uid=501 done"])
    }

    func testNoCancelledAndAFailure() {
        for (status, result, line) in [(errAuthorizationDenied, .declined, "declined"), (errAuthorizationCanceled, .declined, "declined"),
                                       (errAuthorizationInternal, .unreadable, "failed(-60008)")] as [(OSStatus, HelperResult, String)] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
            mac.set(answer: status)
            XCTAssertEqual(turn(true, server, id), result, "\(status)")
            XCTAssertEqual(mac.did, ["set", "get", "ask"])
            XCTAssertEqual(mac.log, ["reads on uid=501 " + line])
            XCTAssertEqual(read(server, id), .switchedOff)
        }
    }

    // MARK: the rule

    /// As macOS gives rules back (`security authorizationdb read authenticate-admin-nonshared`), with our values.
    private var ours: [String: Any] {
        ["class": "user", "group": "admin", "shared": false, "timeout": 0, "allow-root": false, "authenticate-user": true, "session-owner": false,
         "tries": 10_000, "version": 0, "created": 790_544_827.6, "modified": 790_544_827.6]
    }

    func testWhichRuleIsOurs() {
        XCTAssertTrue(ReadsRight.isOurs(ours))
        XCTAssertTrue(ReadsRight.isOurs(ReadsRight.rule))
        for (key, value) in ["class": "allow", "group": "staff", "shared": true, "timeout": 300, "allow-root": true, "authenticate-user": false] as [String: Any] {
            XCTAssertFalse(ReadsRight.isOurs(ours.merging([key: value]) { $1 }), "\(key) is another")
            XCTAssertFalse(ReadsRight.isOurs(ours.filter { $0.key != key }), "\(key) is missing")
        }
        for (key, value) in ["session-owner": true, "rule": ["is-root"], "k-of-n": 1, "mechanisms": ["builtin:x"], "entitled": true,
                             "entitled-group": true, "vpn-entitled-group": true, "what-comes-next": "x"] as [String: Any] {
            XCTAssertFalse(ReadsRight.isOurs(ours.merging([key: value]) { $1 }), key)
        }
        XCTAssertFalse(ReadsRight.isOurs([:]))
    }

    func testAForeignRuleIsReplacedBeforeTheQuestion() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(rule: ["class": "allow"])
        XCTAssertEqual(turn(true, server, id), .done)
        mac.set(rule: ours)
        XCTAssertEqual(turn(true, server, id), .done)
        XCTAssertEqual(mac.times("set"), 2, "also over our own")
    }

    /// It cannot be set, or it reads otherwise than it was set: nobody is asked.
    func testARuleThatIsNotOursAsksNobody() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(rule: ours)
        mac.set(ruleAnswer: errAuthorizationDenied)
        XCTAssertEqual(turn(true, server, id), .unreadable)
        mac.set(ruleAnswer: errAuthorizationSuccess)
        mac.set(readBack: ["class": "allow"])
        XCTAssertEqual(turn(true, server, id), .unreadable)
        XCTAssertEqual(mac.did, ["set", "set", "get"])
        XCTAssertEqual(mac.log, ["reads on uid=501 failed(-60005)", "reads on uid=501 declined"])
        mac.set(readBack: nil)
        XCTAssertEqual(turn(true, server, id), .done, "the next one is free to ask")
    }

    // MARK: what changes while the dialog is open

    func testTheCallerLeavesThenTheYes() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, other = server.connect(user: 501) ?? 0, held = mac.holdDialog()
        let answers = open(mac, server, id)
        server.disconnect(id)
        wait("given up") { answers.results == [.notConnected] }
        XCTAssertEqual(turn(true, server, other), .busy, "its dialog is still there")
        held.signal()
        heard(server)
        XCTAssertEqual(mac.did, ["set", "get", "ask"], "nothing is stored")
        XCTAssertEqual(read(server, other), .switchedOff)
        XCTAssertEqual(mac.log, ["reads on uid=501 declined"])
        mac.letDialogsGo()
        XCTAssertEqual(turn(true, server, other), .done)
    }

    /// Given up while the rule is set: no dialog at all.
    func testTheCallerLeavesBeforeTheDialog() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, held = mac.holdRule(), answers = Answers()
        server.setReads(true, form(), from: id) { answers.take($0) }
        wait("the rule is read") { mac.times("get") == 1 }
        server.disconnect(id)
        wait("given up") { answers.results == [.notConnected] }
        held.signal()
        heard(server)
        XCTAssertEqual(mac.did, ["set", "get"])
    }

    func testTheUserChangesThenTheYes() {
        for user: uid_t? in [502, nil] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, held = mac.holdDialog(), answers = open(mac, server, id)
            mac.set(user: user)
            held.signal()
            wait("the answer") { answers.results == [.wrongUser] }
            XCTAssertEqual(mac.did, ["set", "get", "ask"])
            XCTAssertEqual(mac.log, ["reads on uid=501 declined"])
        }
    }

    /// By the clock that nobody can set: a Mac that slept has no timer that ran.
    func testAYesAfterTwoMinutes() {
        XCTAssertEqual(HelperQuestions.patience, 120_000_000_000)
        for (ms, result) in [(119_999, .done), (120_000, .timeout)] as [(UInt64, HelperResult)] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, held = mac.holdDialog(), answers = open(mac, server, id)
            mac.pass(ms: ms)
            held.signal()
            wait("the answer") { answers.results == [result] }
            XCTAssertEqual(mac.stored, result == .done ? .on(user: 501) : .off)
        }
    }

    func testNobodyAnswersInTime() {
        let mac = Mac(), server = server(mac, patience: 200_000_000), id = server.connect(user: 501) ?? 0, held = mac.holdDialog()
        let answers = open(mac, server, id)
        wait("given up by the timer") { answers.results == [.timeout] }
        XCTAssertEqual(turn(true, server, id), .busy, "macOS still shows it")
        held.signal()
        heard(server)
        XCTAssertEqual(mac.stored, .off)
        XCTAssertEqual(answers.results, [.timeout], "answered once")
        XCTAssertEqual(mac.log, ["reads on uid=501 declined"])
    }

    func testSigtermWhileItIsOpen() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, held = mac.holdDialog(), answers = open(mac, server, id)
        server.stop()
        wait("the end, with the dialog still there") { mac.ended == [.term] }
        XCTAssertEqual(answers.results, [.notConnected])
        XCTAssertEqual(turn(true, server, id), .notConnected)
        XCTAssertEqual(turn(false, server, id), .notConnected)
        held.signal()
        heard(server)
        XCTAssertEqual(mac.did, ["set", "get", "ask"], "nothing is stored")
    }

    /// The person thinks: nobody ends the helper. The caller left: the thread that hangs does not keep it.
    func testTheIdleEnd() {
        let mac = Mac(), server = server(mac, idle: .milliseconds(200)), id = server.connect(user: 501) ?? 0, held = mac.holdDialog(), early = mac.ended
        let answers = open(mac, server, id)
        usleep(500_000)
        XCTAssertEqual(mac.ended, early)
        server.disconnect(id)
        wait("idle") { mac.ended == early + [.idle] }
        XCTAssertEqual(answers.results, [.notConnected])
        held.signal()
    }

    // MARK: how often

    func testTwoAskAtOnce() {
        let mac = Mac(), server = server(mac), ids = (0..<2).map { _ in server.connect(user: 501) ?? 0 }, held = mac.holdDialog(), answers = Answers()
        for id in ids { server.setReads(true, form(), from: id) { answers.take($0) } }
        wait("one is refused") { answers.results == [.busy] }
        wait("one is asked") { mac.times("ask") == 1 }
        XCTAssertEqual(ids.last.flatMap { read(server, $0) }, .switchedOff, "the gate goes on")
        held.signal()
        wait("the other") { answers.results == [.busy, .done] }
        XCTAssertEqual(mac.times("ask"), 1)
    }

    func testThreeRefusalsInARow() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(answer: errAuthorizationCanceled)
        for _ in 0..<2 { XCTAssertEqual(turn(true, server, id), .declined) }
        mac.set(answer: errAuthorizationSuccess)
        XCTAssertEqual(turn(true, server, id), .done, "a yes begins the count anew")
        mac.set(answer: errAuthorizationDenied)
        for _ in 0..<3 { XCTAssertEqual(turn(true, server, id), .declined) }
        XCTAssertEqual(turn(true, server, id), .busy)
        mac.pass(ms: 59_999)
        XCTAssertEqual(turn(true, server, id), .busy)
        XCTAssertEqual(mac.times("ask"), 6)
        mac.pass(ms: 1)
        XCTAssertEqual(turn(true, server, id), .declined)
        XCTAssertEqual(turn(true, server, id), .busy, "still in a row")
        XCTAssertEqual(turn(false, server, id), .done, "off is never refused for it")
        XCTAssertEqual(mac.times("ask"), 7)
    }

    func testAFormTwice() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, form = form()
        XCTAssertEqual(turn(true, server, id, form), .done)
        XCTAssertEqual(turn(true, server, id, form), .notAllowed)
        XCTAssertEqual(mac.times("ask"), 1)

        var books = HelperQuestions()
        // #3662: it was 4,096 for the helper's whole life. Now the last 256 are remembered, and there is room for as many as come.
        for number in 0..<1_000 {
            XCTAssertTrue(books.begin(HelperForm(0, 0, 0, UInt64(number)), now: 0) == nil, "\(number)")
            books.ended(.yes, now: 0)
        }
        for number: UInt64 in [744, 900, 999] { XCTAssertEqual(books.begin(HelperForm(0, 0, 0, number), now: 0), .notAllowed, "\(number)") }
        XCTAssertTrue(books.begin(HelperForm(0, 0, 0, 743), now: 0) == nil, "the 257th of the last ones was given back")
    }

    /// #3654: it was the other way round (#3310). A request stays after `busy` and may ask again with the form it has; nobody saw
    /// a dialog for it yet.
    func testABusyFormIsNotUsedUp() {
        var books = HelperQuestions()
        XCTAssertTrue(books.begin(HelperForm(1, 0, 0, 0), now: 0) == nil)
        XCTAssertEqual(books.begin(HelperForm(2, 0, 0, 0), now: 0), .busy)
        books.ended(nil, now: 0)
        XCTAssertTrue(books.begin(HelperForm(2, 0, 0, 0), now: 0) == nil)
        XCTAssertEqual(books.begin(HelperForm(2, 0, 0, 0), now: 0), .notAllowed, "the same one twice")
        for _ in 0..<3 { books.ended(.no, now: 0) }
        XCTAssertEqual(books.begin(HelperForm(3, 0, 0, 0), now: 0), .busy, "the pause")
        XCTAssertTrue(books.begin(HelperForm(3, 0, 0, 0), now: 60_000_000_000) == nil)
    }

    // MARK: off

    func testOffWhileTheDialogIsOpenThenTheYes() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, held = mac.holdDialog(), answers = open(mac, server, id)
        XCTAssertEqual(turn(false, server, id), .done, "it waits for nobody")
        XCTAssertEqual(answers.results, [.switchedOff])
        XCTAssertEqual(mac.did, ["set", "get", "ask", "save off"])
        held.signal()
        wait("the rule goes after the dialog") { mac.did == ["set", "get", "ask", "save off", "remove"] }
        heard(server)
        XCTAssertEqual(mac.stored, .off)
        XCTAssertEqual(read(server, id), .switchedOff)
        XCTAssertEqual(mac.log, ["reads on uid=501 declined", "reads off uid=501 done"])
    }

    func testOffWhileAReadRunsAndOneWaits() {
        let mac = Mac()
        mac.set(.on(user: 501))
        let server = server(mac), id = server.connect(user: 501) ?? 0, held = mac.holdReads(), answers = Answers()
        for _ in 0..<2 { server.ask(.threads(Self.ref), from: id) { answers.take($0, $1) } }
        wait("one runs") { mac.times("read") == 1 }
        XCTAssertEqual(turn(false, server, id), .done)
        held.signal()
        wait("both answers") { answers.results.count == 2 }
        XCTAssertEqual(answers.results, [.switchedOff, .switchedOff])
        XCTAssertEqual(answers.data, [nil, nil])
        XCTAssertEqual(mac.times("read"), 1)
    }

    /// The one who turned it on is not needed for it, and neither is the screen.
    func testAnotherUserTurnsItOff() {
        let mac = Mac()
        mac.set(.on(user: 502))
        let server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(user: 502)
        XCTAssertEqual(turn(true, server, id), .wrongUser)
        XCTAssertEqual(turn(false, server, id), .done)
        wait("the rule goes too") { mac.did == ["save off", "remove"] }
        XCTAssertEqual(mac.log, ["reads off uid=501 done"])
    }

    // MARK: failures and strangers

    /// #3322: the disk is full: the file goes instead, and that is off at once, in the answer, for the reads and in the log.
    func testOffOnAFullDisk() throws {
        let real = try XCTUnwrap(realpath(tempDir("helper-switch-off").path, nil))
        defer { free(real) }
        let folder = String(cString: real) + "/Prosper"
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(file: { HelperSwitchFile.write($0, folder: folder, owner: getuid()) })
        XCTAssertEqual(turn(true, server, id), .done)
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .on(user: 501))
        mac.set(file: { HelperSwitchFile.write($0, folder: folder, owner: getuid(), put: { _, _, _ in errno = ENOSPC; return -1 }) })
        XCTAssertEqual(turn(true, server, id), .notStored, "\"on\" needs the file")
        XCTAssertEqual(read(server, id), .done)
        XCTAssertEqual(turn(false, server, id), .done)
        XCTAssertEqual(read(server, id), .switchedOff, "at once")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
        wait("the rule goes too") { mac.times("remove") == 1 }
        XCTAssertEqual(mac.log, ["reads on uid=501 done", "reads on uid=501 failed(28)", "reads off uid=501 done"])
    }

    /// Of "off" this is what the helper hears when the file could not be removed either (#3322).
    func testTheFileCannotBeMade() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(save: ENOSPC)
        XCTAssertEqual(turn(true, server, id), .notStored)
        XCTAssertEqual(read(server, id), .switchedOff)
        mac.set(save: 0)
        XCTAssertEqual(turn(true, server, id), .done)
        mac.set(save: EROFS)
        XCTAssertEqual(turn(false, server, id), .notStored)
        XCTAssertEqual(read(server, id), .done, "the old state")
        XCTAssertEqual(mac.times("remove"), 0)
        XCTAssertEqual(mac.log, ["reads on uid=501 failed(28)", "reads on uid=501 done", "reads off uid=501 failed(30)"])
    }

    func testWhoIsNotInCannotAsk() {
        let mac = Mac(), server = server(mac)
        for user: uid_t in [0, 502] { XCTAssertTrue(server.connect(user: user) == nil) }
        for on in [true, false] { XCTAssertEqual(turn(on, server, 1), .notConnected) }
        XCTAssertEqual(mac.did, [])
    }

    func testTheFormsBytes() throws {
        XCTAssertEqual(MemoryLayout<AuthorizationExternalForm>.size, HelperForm.size)
        let form = try countingHelperForm()
        XCTAssertEqual(form.first, UInt64(littleEndian: 0x0807_0605_0403_0201))
        var bytes = [UInt8](repeating: 0, count: 32)
        XCTAssertTrue(bytes.withUnsafeMutableBytes { form.copy(into: $0) })
        XCTAssertEqual(bytes, [UInt8](1...32))
        for size in [31, 33] {
            var other = [UInt8](repeating: 0, count: size)
            XCTAssertTrue(other.withUnsafeBytes { HelperForm($0) } == nil)
            XCTAssertFalse(other.withUnsafeMutableBytes { form.copy(into: $0) })
        }
    }

    // MARK: through XPC, in this process

    private func proxy(_ connection: NSXPCConnection, _ failed: @escaping @Sendable () -> Void) throws -> ProcessHelperProtocol {
        connection.remoteObjectInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
        connection.resume()
        return try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { _ in failed() } as? ProcessHelperProtocol)
    }

    func testOnAndOffThroughXPC() throws {
        let mac = Mac(), server = server(mac), listener = NSXPCListener.anonymous(), form = try countingHelperForm()
        mac.set(user: getuid())
        let door = ProcessHelperListener(server, requirement: try ownCodeRequirement())
        door.serve(listener)
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        defer { connection.invalidate(); listener.invalidate() }
        let helper = try proxy(connection) { XCTFail("no answer") }, on = expectation(description: "on"), off = expectation(description: "off")
        helper.setReads(on: true, first: form.first, second: form.second, third: form.third, fourth: form.fourth) {
            XCTAssertEqual(HelperResult(rawValue: $0), .done)
            on.fulfill()
        }
        wait(for: [on], timeout: 10)
        XCTAssertEqual(mac.asked, [form])
        XCTAssertEqual(mac.stored, .on(user: getuid()), "the user the kernel gives")
        helper.setReads(on: false, first: 0, second: 0, third: 0, fourth: 0) {
            XCTAssertEqual(HelperResult(rawValue: $0), .done)
            off.fulfill()
        }
        wait(for: [off], timeout: 10)
        XCTAssertEqual(mac.stored, .off)
        withExtendedLifetime(door) {}
    }

    /// This test program is not Prosper.
    func testAStrangerTurnsNothing() throws {
        let mac = Mac()
        mac.set(user: getuid())
        mac.set(.on(user: getuid()))
        let server = server(mac), listener = NSXPCListener.anonymous(), door = ProcessHelperListener(server)
        door.serve(listener)
        for on in [true, false] {
            let connection = NSXPCConnection(listenerEndpoint: listener.endpoint), refused = expectation(description: "refused")
            let helper = try proxy(connection) { refused.fulfill() }
            helper.setReads(on: on, first: 1, second: 2, third: 3, fourth: 4) { _ in XCTFail("the stranger got an answer") }
            wait(for: [refused], timeout: 10)
            connection.invalidate()
        }
        listener.invalidate()
        XCTAssertEqual(mac.did, [])
        withExtendedLifetime(door) {}
    }
}

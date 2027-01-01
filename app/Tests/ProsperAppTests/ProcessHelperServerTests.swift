import Darwin
import Foundation
import ProcessHelperCore
@testable import ProcessHelperService
import Security
import XCTest

/// #3200: the server around the gate, with a made-up Mac: clock, user, switch, programs and calls. No root, no Mach service.
final class ProcessHelperServerTests: XCTestCase {
    private static let ref = ProcessRef(pid: 70, uniqueID: 7, pidVersion: 3)
    private static let ms: UInt64 = 1_000_000

    /// Everything only under the lock.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var clock: UInt64 = 5_000 * ProcessHelperServerTests.ms, user: uid_t? = 501, setting = HelperSwitch.on(user: 501)
        private var switchReads = 0, lines: [String] = [], ends: [HelperLogLine.End] = [], started: [HelperCall] = []
        private var held: [HelperCall.Name: DispatchSemaphore] = [:]
        private var result = HelperReading(result: .done, data: Data([1]))

        func set(user: uid_t?) { lock.withLock { self.user = user } }
        func set(_ setting: HelperSwitch) { lock.withLock { self.setting = setting } }
        func set(_ result: HelperReading) { lock.withLock { self.result = result } }
        func pass(_ ms: UInt64) { lock.withLock { clock += ms * ProcessHelperServerTests.ms } }
        /// From now on this call does not come back before `signal`.
        func hold(_ name: HelperCall.Name) -> DispatchSemaphore {
            let gate = DispatchSemaphore(value: 0)
            lock.withLock { held[name] = gate }
            return gate
        }
        var log: [String] { lock.withLock { lines } }
        var ended: [HelperLogLine.End] { lock.withLock { ends } }
        var calls: [HelperCall] { lock.withLock { started } }
        var timesRead: Int { lock.withLock { switchReads } }

        var outside: ProcessHelperOutside {
            ProcessHelperOutside(
                now: { self.lock.withLock { self.clock } }, userAtScreen: { self.lock.withLock { self.user } },
                reads: { self.lock.withLock { self.switchReads += 1; return self.setting } },
                save: { _ in EPERM }, right: ReadsRightOutside(set: { _, _ in -1 }, get: { _ in nil }, ask: { _, _, _ in -1 }, remove: { _ in -1 }), acting: .untouched,
                look: { $0 == 70 ? .found(ProcessHelperServerTests.ref) : .none },
                read: { call, _ in
                    let (gate, result) = self.lock.withLock { self.started.append(call); return (self.held[call.name], self.result) }
                    if let gate { _ = gate.wait(timeout: .now() + 20) }
                    return result
                },
                log: { line in self.lock.withLock { self.lines.append(line.text) } },
                end: { why in self.lock.withLock { self.ends.append(why) } })
        }
    }

    /// The answers in their order.
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(HelperResult?, Data?)] = []
        func take(_ result: Int32, _ data: Data?) { lock.withLock { all.append((HelperResult(rawValue: result), data)) } }
        var results: [HelperResult?] { lock.withLock { all.map(\.0) } }
        var data: [Data?] { lock.withLock { all.map(\.1) } }
    }

    private func server(_ mac: Mac, idle: DispatchTimeInterval = .seconds(60), end: DispatchTimeInterval = .seconds(60)) -> ProcessHelperServer {
        ProcessHelperServer(mac.outside, ours: 9, idleTime: idle, endTime: end)
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ until: () -> Bool) {
        let end = Date() + 10
        while !until() {
            guard Date() < end else { return XCTFail("not in time: \(what)", file: file, line: line) }
            usleep(2_000)
        }
    }

    private func ask(_ server: ProcessHelperServer, _ call: HelperCall?, _ id: UInt64?) -> HelperResult? {
        let answers = Answers()
        server.ask(call, from: id ?? 0, answers.take)
        wait("an answer") { !answers.results.isEmpty }
        return answers.results.first ?? nil
    }

    func testACallIsAnswered() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501), answers = Answers()
        XCTAssertNotNil(id)
        server.ask(.threads(Self.ref), from: id ?? 0, answers.take)
        wait("the answer") { answers.results == [.done] }
        XCTAssertEqual(answers.data, [Data([1])])
        XCTAssertEqual(mac.calls, [.threads(Self.ref)])
        XCTAssertEqual(ask(server, nil, id), .unknownCall)
        XCTAssertEqual(ask(server, .threads(Self.ref), 99), .notConnected)
        XCTAssertEqual(mac.log, [], "threads are not logged")
    }

    /// Refused callers take none of the four places.
    func testTheUserIsCheckedBeforeAPlaceIsGiven() {
        let mac = Mac(), server = server(mac)
        for user: uid_t in [0, 502, 502, 502, 502, 502] { XCTAssertTrue(server.connect(user: user) == nil, "\(user)") }
        XCTAssertEqual(mac.log.first, "client refused uid=0")
        XCTAssertEqual(mac.log.filter { $0 == "client refused uid=502" }.count, 5)
        XCTAssertEqual((0..<5).map { _ in server.connect(user: 501) != nil }, [true, true, true, true, false], "five connections")
        XCTAssertEqual(mac.log.last, "client refused uid=501")
        mac.set(user: nil)
        XCTAssertTrue(server.connect(user: 501) == nil, "nobody at the screen")
    }

    func testAPlaceIsFreeAgain() {
        let mac = Mac(), server = server(mac), ids = (0..<4).map { _ in server.connect(user: 501) }
        XCTAssertTrue(server.connect(user: 501) == nil)
        server.disconnect(ids.first.flatMap { $0 } ?? 0)
        XCTAssertNotNil(server.connect(user: 501))
        XCTAssertTrue(server.connect(user: 501) == nil)
    }

    func testTheSwitchIsReadAgainBetweenTwoCalls() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501)
        XCTAssertEqual(mac.timesRead, 1, "at the start")
        XCTAssertEqual(ask(server, .openFiles(Self.ref), id), .done)
        mac.set(.off)
        mac.pass(999)
        XCTAssertEqual(ask(server, .openFiles(Self.ref), id), .done, "not a second old")
        XCTAssertEqual(mac.timesRead, 1)
        mac.pass(1)
        XCTAssertEqual(ask(server, .openFiles(Self.ref), id), .switchedOff)
        XCTAssertEqual(mac.calls.count, 2, "the refused one did not start")
        XCTAssertEqual(mac.log, ["openFiles pid=70 done", "openFiles pid=70 done", "openFiles pid=70 switchedOff"])
        mac.set(.on(user: 502))
        mac.pass(1_000)
        XCTAssertEqual(ask(server, .openFiles(Self.ref), id), .wrongUser, "on for somebody else")
    }

    func testTheUserAtTheScreenChanges() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501)
        XCTAssertEqual(ask(server, .threads(Self.ref), id), .done)
        mac.set(user: 502)
        XCTAssertEqual(ask(server, .threads(Self.ref), id), .wrongUser, "at once")
        mac.set(user: 501)
        XCTAssertEqual(ask(server, .threads(Self.ref), id), .done)
    }

    /// Turned off while a call runs: the one that waits is asked for anew, and #3310: the answer of the other stays here.
    func testTheOneThatWaitsMeetsTheNewSwitch() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, held = mac.hold(.openFiles), answers = Answers()
        server.ask(.openFiles(Self.ref), from: id, answers.take)
        server.ask(.threads(Self.ref), from: id, answers.take)
        XCTAssertEqual(ask(server, .sockets(Self.ref), id), .busy)
        mac.set(.off)
        mac.pass(1_000)
        held.signal()
        wait("both answers") { answers.results.count == 2 }
        XCTAssertEqual(answers.results, [.switchedOff, .switchedOff])
        XCTAssertEqual(answers.data, [nil, nil])
        XCTAssertEqual(mac.calls, [.openFiles(Self.ref)])
    }

    func testTheOneThatWaitedRuns() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, held = mac.hold(.openFiles), answers = Answers()
        server.ask(.openFiles(Self.ref), from: id, answers.take)
        server.ask(.threads(Self.ref), from: id, answers.take)
        held.signal()
        wait("both answers") { answers.results.count == 2 }
        XCTAssertEqual(mac.calls, [.openFiles(Self.ref), .threads(Self.ref)])
    }

    /// Without the end of a failed call the connection would be busy for good.
    func testAFailedCallEndsToo() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501)
        mac.set(HelperReading(result: .unreadable, data: Data([9]), errno: EPERM))
        let answers = Answers()
        server.ask(.sockets(Self.ref), from: id ?? 0, answers.take)
        wait("the failure") { !answers.results.isEmpty }
        XCTAssertEqual(answers.results, [.unreadable])
        XCTAssertEqual(answers.data, [nil], "no bytes beside a failure")
        XCTAssertEqual(mac.log, ["read call=sockets pid=70 errno=1", "sockets pid=70 unreadable"])
        for _ in 0..<3 { XCTAssertEqual(ask(server, .threads(Self.ref), id), .unreadable) }
        XCTAssertEqual(mac.calls.count, 4)
    }

    func testACallThatNeverComesBackHoldsNobodyElse() {
        let mac = Mac(), server = server(mac), held = mac.hold(.openFiles), stuck = server.connect(user: 501) ?? 0, answers = Answers()
        server.ask(.openFiles(Self.ref), from: stuck, answers.take)
        wait("it runs") { mac.calls.count == 1 }
        for _ in 0..<3 {
            let id = server.connect(user: 501)
            XCTAssertEqual(ask(server, .threads(Self.ref), id), .done)
        }
        XCTAssertEqual(answers.results, [])
        held.signal()
        wait("released") { answers.results == [.done] }
    }

    /// The place stays taken until the kernel has answered, and the one that waited is told.
    func testACallerThatLeavesInTheMiddle() {
        let mac = Mac(), server = server(mac), held = mac.hold(.openFiles), answers = Answers()
        let ids = (0..<4).map { _ in server.connect(user: 501) ?? 0 }
        let first = ids.first ?? 0
        server.ask(.openFiles(Self.ref), from: first, answers.take)
        server.ask(.threads(Self.ref), from: first, answers.take)
        wait("it runs") { mac.calls.count == 1 }
        for id in ids { server.disconnect(id) }
        wait("the one that waited") { answers.results == [.notConnected] }
        XCTAssertEqual((0..<4).map { _ in server.connect(user: 501) != nil }, [true, true, true, false], "one place is still taken")
        XCTAssertEqual(mac.calls.count, 1)
        held.signal()
        wait("it came back") { answers.results.count == 2 }
        XCTAssertNotNil(server.connect(user: 501))
        XCTAssertEqual(mac.ended, [], "somebody was there")
    }

    func testTheIdleEnd() {
        XCTAssertEqual(ProcessHelperServer.idleTime, .seconds(30))
        let unused = Mac(), one = self.server(unused, idle: .milliseconds(50))
        withExtendedLifetime(one) { wait("nobody ever came") { unused.ended == [.idle] } }

        let mac = Mac(), server = server(mac, idle: .milliseconds(200)), held = mac.hold(.openFiles)
        let id = server.connect(user: 501) ?? 0, answers = Answers(), early = mac.ended   // a slow machine may be idle before it
        usleep(500_000)
        XCTAssertEqual(mac.ended, early, "somebody is there")
        server.ask(.openFiles(Self.ref), from: id, answers.take)
        wait("it runs") { mac.calls.count == 1 }
        server.disconnect(id)
        usleep(500_000)
        XCTAssertEqual(mac.ended, early, "a call runs")
        held.signal()
        wait("nobody and nothing") { mac.ended == early + [.idle] }
    }

    func testSigtermWaitsForTheRunningCall() {
        XCTAssertEqual(ProcessHelperServer.endTime, .seconds(2))
        let mac = Mac(), server = server(mac), held = mac.hold(.openFiles), id = server.connect(user: 501) ?? 0, answers = Answers()
        server.ask(.openFiles(Self.ref), from: id, answers.take)
        server.ask(.threads(Self.ref), from: id, answers.take)
        wait("it runs") { mac.calls.count == 1 }
        server.stop()
        server.stop()
        wait("the one that waited") { answers.results == [.notConnected] }
        XCTAssertTrue(server.connect(user: 501) == nil, "nobody new")
        XCTAssertEqual(ask(server, .processNumbers, id), .notConnected)
        XCTAssertEqual(mac.ended, [])
        held.signal()
        wait("the end") { mac.ended == [.term] }
        XCTAssertEqual(answers.results, [.notConnected, .done])
        XCTAssertEqual(mac.calls.count, 1)
    }

    func testSigtermWaitsNoLongerThanItsTime() {
        let mac = Mac(), server = server(mac, end: .milliseconds(200)), held = mac.hold(.openFiles), id = server.connect(user: 501) ?? 0
        server.ask(.openFiles(Self.ref), from: id) { _, _ in }
        wait("it runs") { mac.calls.count == 1 }
        server.stop()
        wait("the end") { mac.ended == [.term] }
        held.signal()
    }

    // MARK: the client

    func testTheRequirementCompiles() {
        var compiled: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(ProcessHelperClientRule.requirement as CFString, [], &compiled), errSecSuccess)
        XCTAssertEqual(ProcessHelperClientRule.requirement, #"identifier "eu.illegible.prosper" and anchor apple generic"#
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + #" and certificate leaf[subject.OU] = "V5XV3994L8" and info[CFBundleShortVersionString] >= "2.216.0""#)
    }

    /// #3322: the release that first carries the helper must be let in by it: its number is the newest heading, or an older one.
    func testTheLowestVersionIsNotAboveTheNewestRelease() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let log = try String(contentsOf: repo.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let heading = try XCTUnwrap(log.split(separator: "\n").first { $0.hasPrefix("## v") })
        let newest = String(heading.dropFirst(4).prefix { $0.isNumber || $0 == "." })
        func parts(_ version: String) -> [Int] { version.split(separator: ".").compactMap { Int($0) } }
        XCTAssertEqual([parts(newest).count, parts(ProcessHelperClientRule.lowestVersion).count], [3, 3])
        XCTAssertFalse(parts(newest).lexicographicallyPrecedes(parts(ProcessHelperClientRule.lowestVersion)),
                       "the helper would refuse \(newest): it asks for \(ProcessHelperClientRule.lowestVersion)")
    }

    func testThisProgramDoesNotMeetTheRequirement() throws {
        var code: SecCode?, compiled: SecRequirement?
        XCTAssertEqual(SecCodeCopySelf([], &code), errSecSuccess)
        XCTAssertEqual(SecRequirementCreateWithString(ProcessHelperClientRule.requirement as CFString, [], &compiled), errSecSuccess)
        XCTAssertNotEqual(SecCodeCheckValidity(try XCTUnwrap(code), [], try XCTUnwrap(compiled)), errSecSuccess)
    }

    /// The version part alone, on one of macOS' own apps: as numbers, not as text, and an app without one fails.
    func testAnOlderVersionIsRefused() throws {
        let url = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        let version = try XCTUnwrap(Bundle(url: url)?.infoDictionary?["CFBundleShortVersionString"] as? String)
        let first = try XCTUnwrap(version.split(separator: ".").first.flatMap { Int($0) })
        var code: SecStaticCode?
        XCTAssertEqual(SecStaticCodeCreateWithPath(url as CFURL, [], &code), errSecSuccess)
        func fits(_ lowest: String) throws -> Bool {
            var compiled: SecRequirement?
            XCTAssertEqual(SecRequirementCreateWithString(ProcessHelperClientRule.atLeast(lowest) as CFString, [], &compiled), errSecSuccess)
            return SecStaticCodeCheckValidity(try XCTUnwrap(code), [], try XCTUnwrap(compiled)) == errSecSuccess
        }
        XCTAssertTrue(try fits(version))
        XCTAssertFalse(try fits("\(first + 1)"))
        XCTAssertFalse(try fits("\(first)0.0"), "ten times as high")
        if first >= 10 { XCTAssertTrue(try fits("9.9"), "as text it would be lower") }
    }

    func testTheUserRule() {
        XCTAssertTrue(ProcessHelperClientRule.isAtScreen(501, 501))
        for (caller, there) in [(501, 502), (501, nil), (0, 0), (0, nil), (0, 501)] as [(uid_t, uid_t?)] {
            XCTAssertFalse(ProcessHelperClientRule.isAtScreen(caller, there), "\(caller) \(String(describing: there))")
        }
    }

    // MARK: through XPC, in this process

    private func connection(to listener: NSXPCListener) -> NSXPCConnection {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
        connection.resume()
        return connection
    }

    func testOneRoundTrip() throws {
        let mac = Mac()
        mac.set(user: getuid())
        mac.set(.off)
        let server = server(mac), listener = NSXPCListener.anonymous()
        let door = ProcessHelperListener(server, requirement: try ownCodeRequirement())
        door.serve(listener)
        let connection = connection(to: listener)
        defer { listener.invalidate() }
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { XCTFail("\($0)") } as? ProcessHelperProtocol)

        let info = expectation(description: "info"), off = expectation(description: "off"), many = expectation(description: "too many values")
        proxy.helperInfo { version, groups in
            XCTAssertEqual(version, 5)
            XCTAssertEqual(groups, 3)
            info.fulfill()
        }
        proxy.ask(groups: 1, number: 1, count: 0, first: 0, second: 0, third: 0, fourth: 0) { result, data in
            XCTAssertEqual(HelperResult(rawValue: result), .switchedOff)
            XCTAssertNil(data)
            off.fulfill()
        }
        proxy.ask(groups: 1, number: 1, count: 5, first: 0, second: 0, third: 0, fourth: 0) { result, _ in
            XCTAssertEqual(HelperResult(rawValue: result), .unknownCall)
            many.fulfill()
        }
        wait(for: [info, off, many], timeout: 10)

        mac.set(.on(user: getuid()))
        mac.pass(1_000)
        let done = expectation(description: "done")
        proxy.ask(groups: 1, number: 6, count: 3, first: 70, second: 7, third: 3, fourth: 0) { result, data in
            XCTAssertEqual(HelperResult(rawValue: result), .done)
            XCTAssertEqual(data, Data([1]))
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(mac.calls, [.threads(Self.ref)])

        connection.invalidate()
        wait("the place is free again") {
            let ids = (0..<4).compactMap { _ in server.connect(user: getuid()) }
            ids.forEach { server.disconnect($0) }
            return ids.count == 4
        }
        withExtendedLifetime(door) {}
    }

    /// This program is not Prosper: the real rule turns it away, before the server hears of it.
    func testAStrangerIsTurnedAway() throws {
        let mac = Mac(), server = server(mac), listener = NSXPCListener.anonymous(), door = ProcessHelperListener(server)
        mac.set(user: getuid())
        door.serve(listener)
        let connection = connection(to: listener), refused = expectation(description: "refused")
        defer { connection.invalidate(); listener.invalidate() }
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { _ in refused.fulfill() } as? ProcessHelperProtocol)
        proxy.helperInfo { _, _ in XCTFail("the stranger got an answer") }
        wait(for: [refused], timeout: 10)
        XCTAssertEqual(mac.log, [], "not even refused by its user")
        withExtendedLifetime(door) {}
    }

    /// The right program of another user than the one at the screen.
    func testAnotherUsersProsperIsTurnedAway() throws {
        let mac = Mac(), server = server(mac), listener = NSXPCListener.anonymous()
        mac.set(user: getuid() + 1)
        let door = ProcessHelperListener(server, requirement: try ownCodeRequirement())
        door.serve(listener)
        let connection = connection(to: listener), refused = expectation(description: "refused")
        defer { connection.invalidate(); listener.invalidate() }
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { _ in refused.fulfill() } as? ProcessHelperProtocol)
        proxy.helperInfo { _, _ in XCTFail("it got an answer") }
        wait(for: [refused], timeout: 10)
        XCTAssertEqual(mac.log, ["client refused uid=\(getuid())"])
        withExtendedLifetime(door) {}
    }

    /// Random numbers, half of them near the real ones: always one answer, and only real calls start.
    func testRandomNumbers() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, answers = Answers(), rounds = 20_000
        var dice = SystemRandomNumberGenerator()
        for _ in 0..<rounds {
            let near = Bool.random(using: &dice)
            let values = (0..<Int.random(in: 0...5, using: &dice)).map { at in
                near ? [70, 7, 3, 1, 0][min(at, 4)] : UInt64.random(in: 0 ... .max, using: &dice) >> UInt64.random(in: 0...63, using: &dice)
            }
            let groups = near ? 1 : UInt32.random(in: 0...4, using: &dice), number = near ? UInt32.random(in: 0...10, using: &dice) : .random(in: 0 ... .max, using: &dice)
            server.ask(HelperCall(groups: groups, number: number, values: values), from: id, answers.take)
        }
        wait("all answers") { answers.results.count == rounds }
        XCTAssertFalse(answers.results.contains(nil), "each is one of the closed list")
        XCTAssertTrue(answers.results.contains(.unknownCall) && answers.results.contains(.done))
        XCTAssertFalse(mac.calls.contains { $0.ref.map { $0 != Self.ref } ?? false }, "no call about a program that is not there")
    }
}

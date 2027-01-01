import Darwin
@testable import ProcessHelperCore
import XCTest

/// #3199: who may ask what, and when. The clock and the programs are made up.
final class ProcessHelperGateTests: XCTestCase {
    private let ref = ProcessRef(pid: 70, uniqueID: 7, pidVersion: 3)
    private let ms: UInt64 = 1_000_000

    /// Connection 1 of user 501, who has the switch and the screen.
    private func open(_ ids: [UInt64] = [1]) -> HelperGate {
        var gate = HelperGate(ours: 9)
        gate.reads = .on(user: 501)
        gate.userAtScreen = 501
        for id in ids { XCTAssertEqual(gate.connect(id, user: 501), .done) }
        return gate
    }
    private func there(_ pid: Int32) -> ProcessRef.Look { pid == 70 ? .found(ref) : .none }

    func testAFirstCallRuns() {
        var gate = open()
        for call in [.processNumbers, .openFiles(ref), .whoHasFile(device: 1, inode: 2), .connections] as [HelperCall] {
            XCTAssertEqual(gate.begin(call, from: 1, now: 0, look: there), .run, "\(call)")
            XCTAssertTrue(gate.finish(1, now: 0, look: there) == nil, "nothing waited")
        }
    }

    func testTheSwitch() {
        var gate = open()
        gate.reads = .off
        XCTAssertEqual(gate.decide(.processNumbers, from: 1, now: 0, look: there), .refuse(.switchedOff))
    }

    func testAnotherUser() {
        var gate = open()
        XCTAssertEqual(gate.connect(2, user: 502), .done)
        XCTAssertEqual(gate.decide(.processNumbers, from: 2, now: 0, look: there), .refuse(.wrongUser), "not the switch's")
        gate.userAtScreen = 502
        XCTAssertEqual(gate.decide(.processNumbers, from: 1, now: 0, look: there), .refuse(.wrongUser), "not at the screen any more")
        XCTAssertEqual(gate.decide(.processNumbers, from: 2, now: 0, look: there), .refuse(.wrongUser), "at the screen, without a switch")
        gate.userAtScreen = nil
        XCTAssertEqual(gate.decide(.processNumbers, from: 1, now: 0, look: there), .refuse(.wrongUser), "nobody is known")
    }

    func testTheTimeBetweenTwoCalls() {
        for (call, gap) in [(.processNumbers, 500), (.connections, 1_000)] as [(HelperCall, UInt64)] {
            var gate = open([1, 2])
            let start = 40 * ms
            XCTAssertEqual(gate.begin(call, from: 1, now: start, look: there), .run)
            XCTAssertTrue(gate.finish(1, now: start, look: there) == nil)
            XCTAssertEqual(gate.begin(call, from: 1, now: start + gap * ms - 1, look: there), .refuse(.tooEarly))
            XCTAssertEqual(gate.begin(call, from: 2, now: start + 1, look: there), .refuse(.tooEarly), "a second connection does not help")
            XCTAssertEqual(gate.decide(call, from: 1, now: start - 1, look: there), .refuse(.tooEarly), "a time before the last start")
            XCTAssertEqual(gate.decide(.openFiles(ref), from: 1, now: start + 1, look: there), .run, "each call has its own time")
            XCTAssertEqual(gate.begin(call, from: 1, now: start + gap * ms, look: there), .run, "a refused call does not count")
        }
    }

    func testOneRunsAndOneWaits() {
        var gate = open([1, 2])
        XCTAssertEqual(gate.begin(.openFiles(ref), from: 1, now: 0, look: there), .run)
        XCTAssertEqual(gate.begin(.sockets(ref), from: 1, now: 0, look: there), .wait)
        XCTAssertEqual(gate.begin(.threads(ref), from: 1, now: 0, look: there), .refuse(.busy))
        XCTAssertEqual(gate.begin(.threads(ref), from: 2, now: 0, look: there), .run, "another connection has its own")
        XCTAssertTrue(gate.finish(1, now: 0, look: there).map { $0 == (.sockets(ref), .run) } ?? false)
        XCTAssertEqual(gate.begin(.threads(ref), from: 1, now: 0, look: there), .wait, "the one that waited runs now")
    }

    func testTheOneThatWaitedIsDecidedAnew() {
        func finish(_ change: (inout HelperGate) -> Void, now: UInt64 = 0, look: (Int32) -> ProcessRef.Look, waiting: HelperCall) -> HelperGate.Decision? {
            var gate = open([1, 2])
            XCTAssertEqual(gate.begin(.openFiles(ref), from: 1, now: 0, look: there), .run)
            XCTAssertEqual(gate.begin(waiting, from: 1, now: 0, look: there), .wait)
            change(&gate)
            let next = gate.finish(1, now: now, look: look)
            XCTAssertTrue(next.map { $0.0 == waiting } ?? false)
            XCTAssertEqual(gate.connect(3, user: 501), .done)
            gate.reads = .on(user: 501)
            gate.userAtScreen = 501
            XCTAssertEqual(gate.begin(.openFiles(ref), from: 1, now: now, look: there), .run, "a refused one leaves no place taken")
            return next?.1
        }
        XCTAssertEqual(finish({ _ in }, look: { _ in .none }, waiting: .sockets(ref)), .refuse(.gone))
        XCTAssertEqual(finish({ $0.reads = .off }, look: there, waiting: .sockets(ref)), .refuse(.switchedOff))
        XCTAssertEqual(finish({ $0.userAtScreen = 502 }, look: there, waiting: .sockets(ref)), .refuse(.wrongUser))
        XCTAssertEqual(finish({ XCTAssertEqual($0.begin(.processNumbers, from: 2, now: 0, look: self.there), .run) }, look: there,
                              waiting: .processNumbers), .refuse(.tooEarly), "another connection was first")
        XCTAssertEqual(finish({ XCTAssertEqual($0.begin(.memoryMap(self.ref, filesOnly: true), from: 2, now: 0, look: self.there), .run) }, look: there,
                              waiting: .memoryMap(ref, filesOnly: false)), .refuse(.mapRunning))
    }

    func testOneMemoryMapAtATime() {
        var gate = open([1, 2])
        XCTAssertEqual(gate.begin(.memoryMap(ref, filesOnly: false), from: 1, now: 0, look: there), .run)
        for id: UInt64 in [1, 2] {
            XCTAssertEqual(gate.begin(.memoryMap(ref, filesOnly: true), from: id, now: 0, look: there), .refuse(.mapRunning))
        }
        gate.disconnect(1)
        XCTAssertEqual(gate.begin(.memoryMap(ref, filesOnly: true), from: 2, now: 0, look: there), .refuse(.mapRunning), "its caller went, it still runs")
        XCTAssertTrue(gate.finish(1, now: 0, look: there) == nil)
        XCTAssertEqual(gate.begin(.memoryMap(ref, filesOnly: true), from: 2, now: 0, look: there), .run)
    }

    func testAtMostFourConnections() {
        var gate = open([1, 2, 3, 4])
        XCTAssertEqual(gate.connect(5, user: 501), .tooManyConnections)
        XCTAssertEqual(gate.decide(.processNumbers, from: 5, now: 0, look: there), .refuse(.notConnected))
        gate.disconnect(4)
        XCTAssertEqual(gate.decide(.processNumbers, from: 4, now: 0, look: there), .refuse(.notConnected))
        XCTAssertEqual(gate.connect(5, user: 501), .done)
        gate.disconnect(77)
        XCTAssertEqual(gate.connect(6, user: 501), .tooManyConnections, "an unknown one frees nothing")
    }

    func testANumberThatIsTakenKeepsItsUser() {
        var gate = open()
        XCTAssertEqual(gate.connect(1, user: 502), .tooManyConnections)
        XCTAssertEqual(gate.decide(.processNumbers, from: 1, now: 0, look: there), .run)
    }

    /// Closing and connecting again must not give more running calls than four.
    func testAClosedConnectionCountsUntilItsCallHasEnded() {
        var gate = open([1, 2, 3, 4])
        XCTAssertEqual(gate.begin(.openFiles(ref), from: 1, now: 0, look: there), .run)
        XCTAssertEqual(gate.begin(.sockets(ref), from: 1, now: 0, look: there), .wait)
        gate.disconnect(1)
        gate.disconnect(1)
        XCTAssertEqual(gate.connect(5, user: 501), .tooManyConnections)
        XCTAssertEqual(gate.connect(1, user: 501), .tooManyConnections)
        XCTAssertEqual(gate.decide(.threads(ref), from: 1, now: 0, look: there), .refuse(.notConnected))
        XCTAssertTrue(gate.finish(1, now: 0, look: there) == nil, "the one that waited goes with its caller")
        XCTAssertEqual(gate.connect(5, user: 501), .done)
        XCTAssertTrue(gate.finish(1, now: 0, look: there) == nil, "told twice")
    }

    func testTheProgramOfTheCall() {
        let gate = open()
        let old = ProcessRef(pid: 70, uniqueID: 7, pidVersion: 2), own = ProcessRef(pid: 9, uniqueID: 1, pidVersion: 1)
        let calls: [(ProcessRef) -> HelperCall] = [HelperCall.processDetails, HelperCall.processArguments, HelperCall.openFiles, HelperCall.sockets, HelperCall.threads,
                     { .memoryMap($0, filesOnly: false) }]
        for make in calls {
            XCTAssertEqual(gate.decide(make(old), from: 1, now: 0, look: there), .refuse(.gone), "\(make(old))")
            XCTAssertEqual(gate.decide(make(ref), from: 1, now: 0) { _ in .unreadable }, .refuse(.unreadable))
            XCTAssertEqual(gate.decide(make(own), from: 1, now: 0) { _ in .found(own) }, .refuse(.notAllowed))
            XCTAssertEqual(gate.decide(make(ref), from: 1, now: 0, look: there), .run)
        }
    }

    func testTheLogLines() {
        let lines: [(HelperLogLine?, String?)] = [
            (.start(version: 3), "start v=3"), (.end(.idle), "end idle"), (.end(.term), "end term"),
            (.clientRefused(user: 502), "client refused uid=502"),
            (.reads(.on, user: 501, .done), "reads on uid=501 done"), (.reads(.off, user: 501, .declined), "reads off uid=501 declined"),
            (.reads(.on, user: 501, .failed(28)), "reads on uid=501 failed(28)"),
            (.failed(.openFiles, pid: 70, errno: 1), "read call=openFiles pid=70 errno=1"),
            (.line(for: .processArguments(ref), .protectedProgram), "arguments pid=70 protectedProgram"),
            (.line(for: .openFiles(ref), .done), "openFiles pid=70 done"), (.line(for: .sockets(ref), .gone), "sockets pid=70 gone"),
            (.line(for: .processNumbers, .done), nil), (.line(for: .memoryMap(ref, filesOnly: true), .done), nil),
            (.approval(.priority(5), pids: [70, 71], .declined), "approval kind=priority value=5 pids=70,71 declined"),
            (.approval(.end, pids: [], .busy), "approval kind=end value=0 pids= busy"),
            (.action(.forceEnd, pid: 70, .protectedByMacOS, errno: 1), "action kind=forceEnd value=0 pid=70 protectedByMacOS errno=1"),
            (.action(.background(true), pid: 70, .gone, errno: 0), "action kind=background value=1 pid=70 gone errno=0"),
            (.diskStarted(user: 501), "disk trace start uid=501"), (.line(for: .diskTrace, .done), nil), (.line(for: .endDiskTrace, .done), nil), (.line(for: .threadOwners, .done), nil),
            (.diskEnded(.silent, lines: 4, bytes: 300, lost: 2, isHeld: false), "disk trace end silent lines=4 bytes=300 lost=2 held=0"),
            (.diskEnded(.otherPerson, lines: 0, bytes: 0, lost: 0, isHeld: true), "disk trace end otherPerson lines=0 bytes=0 lost=0 held=1"),
        ]
        for (line, text) in lines { XCTAssertEqual(line?.text, text) }
    }
}

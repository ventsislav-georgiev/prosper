import Darwin
import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3061: the helper's life, over a real socket pair and with the made-up display. No row makes a real one.
final class StageServerTests: XCTestCase {
    /// One server and Prosper's end of its pipe.
    private final class Rig: @unchecked Sendable {
        let maker: StageFakeDisplay
        let pipe: Int32
        private let server: StageServer
        private var decoder = StageDecoder(), isOpen = true

        init(_ ways: StageFakeDisplay.Ways = .init(), others: [StageDisplay]? = nil, proven: Bool = true, _ change: (inout StageServerLimits) -> Void = { _ in }) throws {
            let ends = try XCTUnwrap(StagePipe.pair())
            pipe = ends.prosper
            maker = others.map { StageFakeDisplay(ways, others: $0) } ?? StageFakeDisplay(ways)
            var limits = StageServerLimits()
            (limits.display, limits.settle, limits.leave, limits.leaveAlone, limits.look) = (5, 0.03, 5, 0.3, 0.005)
            change(&limits)
            let box = Exits()
            server = StageServer(pipe: ends.helper, queue: DispatchQueue(label: "stage-test"), maker: maker, limits: limits,
                                 isProven: { _ in proven }, onEnd: { box.add($0) })
            exit = box
            server.start()
        }
        deinit { if isOpen { close(pipe) } }

        final class Exits: @unchecked Sendable {
            private let lock = NSLock(), first = DispatchSemaphore(value: 0)
            private var all: [StageExit] = []
            func add(_ e: StageExit) { lock.withLock { all.append(e) }; first.signal() }
            /// The exits once there is one; [] after `seconds`.
            func wait(_ seconds: Double) -> [StageExit] {
                _ = first.wait(timeout: .now() + seconds)
                return lock.withLock { all }
            }
        }
        let exit: Exits

        func say(_ m: StageMessage) { XCTAssertTrue(StagePipe.send(m, to: pipe)) }
        func shut() { isOpen = false; close(pipe) }

        /// The next message; nil after `seconds` or at the pipe's end.
        func hear(_ seconds: Double = 5) -> StageMessage? {
            let end = Date(timeIntervalSinceNow: seconds)
            while true {
                if let m = try? decoder.next() { return m }
                let left = end.timeIntervalSinceNow
                guard left > 0 else { return nil }
                var wait = pollfd(fd: pipe, events: Int16(POLLIN), revents: 0)
                guard poll(&wait, 1, Int32(left * 1000) + 1) > 0 else { return nil }
                switch StagePipe.receive(pipe) {
                case .bytes(let b): decoder.push(b)
                case .nothing: continue
                case .end: return nil
                }
            }
        }
    }

    private let ready = StageMessage.ready(StageReady(display: StageFakeDisplay.id, width: 1440, height: 900))
    private func twin(_ serial: UInt32) -> StageDisplay {
        StageDisplay(id: 50, vendor: StageOrder.vendor, product: StageOrder.product, serial: serial, width: 1440, height: 900)
    }
    private func reason(_ m: StageMessage?) -> String? { if case .failed(let r) = m { r } else { nil } }

    func testHelloMakesTheDisplayAndStopLetsItGo() throws {
        let rig = try Rig()
        rig.say(.hello(serial: 9))
        XCTAssertEqual(rig.hear(), ready)
        XCTAssertEqual(rig.maker.log, ["make 9"])
        rig.say(.stop)
        XCTAssertEqual(rig.hear(), .stopped)
        XCTAssertEqual(rig.exit.wait(5), [.done])
        XCTAssertEqual(rig.maker.log, ["make 9", "let go"])
    }

    func testNothingIsMadeBeforeHello() throws {
        let rig = try Rig { $0.hello = 0.2 }
        XCTAssertNil(rig.hear(0.1))
        XCTAssertEqual(rig.exit.wait(5), [.broken], "and without a hello it ends")
        XCTAssertEqual(rig.maker.log, [])
    }

    func testAForeignParentGetsNothingAtAll() throws {
        let rig = try Rig(proven: false)
        _ = StagePipe.send(.hello(serial: 9), to: rig.pipe)
        XCTAssertNil(rig.hear())
        XCTAssertEqual(rig.exit.wait(5), [.foreign])
        XCTAssertEqual(rig.maker.log, [])
    }

    /// The last helper's display is still listed, so this one has not made its own yet when stop comes.
    func testStopBeforeTheDisplayIsThere() throws {
        let rig = try Rig(others: [twin(9)])
        rig.say(.hello(serial: 9))
        rig.say(.stop)
        XCTAssertEqual(rig.hear(), .stopped)
        XCTAssertEqual(rig.exit.wait(5), [.done])
        XCTAssertEqual(rig.maker.log, [], "never made")
    }

    func testStopWhileTheDisplayIsComing() throws {
        var ways = StageFakeDisplay.Ways()
        ways.appearsAfter = nil
        let rig = try Rig(ways)
        rig.say(.hello(serial: 9))
        rig.say(.stop)
        XCTAssertEqual(rig.hear(), .stopped, "and no ready before it")
        XCTAssertEqual(rig.exit.wait(5), [.done])
        XCTAssertEqual(rig.maker.log, ["make 9", "let go"])
    }

    func testTheOldDisplayOfTheSameProsperIsWaitedForAndAnotherOnesIsNot() throws {
        let rig = try Rig(others: [twin(9)])
        rig.say(.hello(serial: 9))
        XCTAssertNil(rig.hear(0.1))
        XCTAssertEqual(rig.maker.log, [])
        rig.maker.change { _, others in others = [] }
        XCTAssertEqual(rig.hear(), ready)

        let beside = try Rig(others: [twin(8)])   // a beta's, or another user's
        beside.say(.hello(serial: 9))
        XCTAssertEqual(beside.hear(), ready)
        beside.say(.stop)
        XCTAssertEqual(beside.exit.wait(5), [.done])
        XCTAssertEqual(beside.maker.displays(), [twin(8)], "untouched")
    }

    func testADisplayThatDoesNotAppearIsLetGo() throws {
        var ways = StageFakeDisplay.Ways()
        ways.appearsAfter = nil
        let rig = try Rig(ways) { $0.display = 0.1 }
        rig.say(.hello(serial: 9))
        XCTAssertEqual(reason(rig.hear()), "The invisible display did not appear.")
        XCTAssertEqual(rig.exit.wait(5), [.failed])
        XCTAssertFalse(rig.maker.isHeld)
    }

    func testTheMainDisplayOrAMirrorIsLetGoAtOnce() throws {
        for main in [true, false] {
            var ways = StageFakeDisplay.Ways()
            (ways.isMain, ways.isMirrored) = (main, !main)
            let rig = try Rig(ways)
            rig.say(.hello(serial: 9))
            XCTAssertTrue(try XCTUnwrap(reason(rig.hear())).contains(main ? "the main one" : "mirrored"))
            XCTAssertEqual(rig.exit.wait(5), [.failed])
            XCTAssertEqual(rig.maker.log, ["make 9", "let go"])
        }
    }

    func testAReadyDisplayThatBecomesMainOrGoesAwayIsLetGo() throws {
        for goes in [false, true] {
            let rig = try Rig()
            rig.say(.hello(serial: 9))
            XCTAssertEqual(rig.hear(), ready)
            rig.maker.change { held, _ in if goes { held = nil } else { held?.isMain = true } }
            XCTAssertTrue(try XCTUnwrap(reason(rig.hear())).contains(goes ? "took the invisible display away" : "the main one"))
            XCTAssertEqual(rig.exit.wait(5), [.failed])
            XCTAssertFalse(rig.maker.isHeld)
        }
    }

    func testAMacOSWithoutTheCallsIsAReasonNotACrash() throws {
        var ways = StageFakeDisplay.Ways()
        ways.missing = "CGVirtualDisplay displayID"
        let rig = try Rig(ways)
        rig.say(.hello(serial: 9))
        XCTAssertTrue(try XCTUnwrap(reason(rig.hear())).contains("CGVirtualDisplay displayID"))
        XCTAssertEqual(rig.exit.wait(5), [.failed])
        XCTAssertEqual(rig.maker.log, [])

        ways = .init()
        ways.makesNone = true
        let none = try Rig(ways)
        none.say(.hello(serial: 9))
        XCTAssertEqual(reason(none.hear()), "macOS did not make the invisible display.")
        XCTAssertEqual(none.exit.wait(5), [.failed])
    }

    func testADisplayThatStaysEndsTheHelper() throws {
        var ways = StageFakeDisplay.Ways()
        ways.stays = true
        let rig = try Rig(ways) { $0.leave = 0.1 }
        rig.say(.hello(serial: 9))
        XCTAssertEqual(rig.hear(), ready)
        rig.say(.stop)
        XCTAssertNil(rig.hear(), "no stopped, for it is not gone")
        XCTAssertEqual(rig.exit.wait(5), [.held])
        XCTAssertEqual(rig.maker.log, ["make 9", "let go"])
    }

    /// Prosper gone hard: the pipe ends. The limit here is the shipped one.
    func testProsperGoneEndsTheHelperWithinTwoSeconds() throws {
        for stays in [false, true] {
            var ways = StageFakeDisplay.Ways()
            ways.stays = stays
            let rig = try Rig(ways) { $0.leaveAlone = StageServerLimits().leaveAlone }
            rig.say(.hello(serial: 9))
            XCTAssertEqual(rig.hear(), ready)
            rig.shut()
            XCTAssertEqual(rig.exit.wait(2), [stays ? .held : .done])
            XCTAssertEqual(rig.maker.log, ["make 9", "let go"])
        }
    }

    func testProsperGoneDuringAStopShortensTheWait() throws {
        var ways = StageFakeDisplay.Ways()
        ways.stays = true
        let rig = try Rig(ways) { $0.leave = 60 }
        rig.say(.hello(serial: 9))
        XCTAssertEqual(rig.hear(), ready)
        rig.say(.stop)
        rig.shut()
        XCTAssertEqual(rig.exit.wait(2), [.held])
    }

    func testAnythingElseEndsItAndLetsGo() throws {
        for bytes in [StageWire.frame(.hello(serial: 1)), StageWire.frame(.stopped), [0, 0, 0, 0]] {
            let rig = try Rig()
            rig.say(.hello(serial: 9))
            XCTAssertEqual(rig.hear(), ready)
            XCTAssertEqual(Darwin.send(rig.pipe, bytes, bytes.count, 0), bytes.count)
            XCTAssertEqual(rig.exit.wait(5), [.broken])
            XCTAssertEqual(rig.maker.log, ["make 9", "let go"])
        }
    }

    // MARK: The real maker's check, which makes nothing

    func testEverySelectorIsCheckedByItsTypes() {
        let good = Dictionary(uniqueKeysWithValues: VirtualDisplayMaker.wanted.map { ("\($0.name) \($0.selector)", $0.types.first ?? "") })
        XCTAssertNil(VirtualDisplayMaker.missing { good["\($0) \($1)"] })
        XCTAssertNil(VirtualDisplayMaker.missing { n, s in good["\(n) \(s)"].map { "16" + $0 + "0" } }, "offsets do not count")
        for key in good.keys {
            XCTAssertEqual(VirtualDisplayMaker.missing { "\($0) \($1)" == key ? nil : good["\($0) \($1)"] }, key)
            XCTAssertEqual(VirtualDisplayMaker.missing { "\($0) \($1)" == key ? "v@:q" : good["\($0) \($1)"] }, key)
        }
    }

    func testThisMacOSHasTheCalls() throws {
        let lacks = VirtualDisplayMaker().missing()
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else { throw XCTSkip("measured on macOS 27 only: \(lacks ?? "all there")") }
        XCTAssertNil(lacks)
    }
}

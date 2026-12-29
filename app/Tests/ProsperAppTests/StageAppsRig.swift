import CCPoolKeeperCore
import Darwin
import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3062: a server with made-up programs, windows and display, and Prosper's end of its real pipe.
final class StageAppsRig: @unchecked Sendable {
    let maker = StageFakeDisplay(), runner: StageFakeRunner, pipe: Int32
    let exits = Exits()
    private let server: StageServer
    private var decoder = StageDecoder(), isOpen = true
    private(set) var news: [StageNews] = []

    final class Exits: @unchecked Sendable {
        private let lock = NSLock(), first = DispatchSemaphore(value: 0)
        private var all: [StageExit] = []
        func add(_ e: StageExit) { lock.withLock { all.append(e) }; first.signal() }
        func wait(_ seconds: Double) -> [StageExit] {
            _ = first.wait(timeout: .now() + seconds)
            return lock.withLock { all }
        }
    }

    /// Short limits, so that a row takes a part of a second.
    static func limits(_ change: (inout StageServerLimits) -> Void = { _ in }) -> StageServerLimits {
        var limits = StageServerLimits()
        (limits.settle, limits.look, limits.away) = (0.02, 0.005, 0.02)
        (limits.apps.fast, limits.apps.slow, limits.apps.settle, limits.apps.again) = (0.005, 0.05, 0.05, 0.03)
        (limits.apps.refuses, limits.apps.jumps, limits.apps.quit, limits.apps.home, limits.apps.news) = (0.2, 2, 0.15, 0.3, 0.01)
        limits.apps.pace = 0.2
        limits.apps.still = 0.01
        (limits.apps.guarding, limits.apps.after) = (0.005, 0)   // the guard after a request only where a row asks for it
        (limits.apps.pair, limits.apps.stays, limits.apps.moves) = (0.002, 0.02, 0.005)
        change(&limits)
        return limits
    }
    static func me() -> StagePeer {
        var peer = StagePeer(identifier: "org.example.right") { getpid() }
        peer.team = { "TEAM123456" }
        peer.signed = { _, _, _ in true }
        return peer
    }

    /// `isReady` false: said hello, and the row goes on at once. `isLocked`: the Mac is, from before that.
    init(_ state: StageFakeRunner.State = .init(), isReady: Bool = true, isLocked: Bool = false, _ change: (inout StageServerLimits) -> Void = { _ in }) throws {
        let ends = try XCTUnwrap(StagePipe.pair())
        (pipe, runner) = (ends.prosper, StageFakeRunner(state))
        maker.mark(locked: isLocked)
        let exits = exits
        server = StageServer(pipe: ends.helper, queue: DispatchQueue(label: "stage-test"), maker: maker, runner: runner, limits: Self.limits(change),
                             peer: Self.me(), onEnd: { [exits] in exits.add($0) })
        server.start()
        XCTAssertEqual(hear(), .ask)
        say(.hello(serial: 9))
        guard isReady else { return }
        if case .ready? = hear() {} else { XCTFail("not ready") }
    }
    deinit { if isOpen { close(pipe) } }

    func say(_ m: StageMessage, line: UInt = #line) {
        if case .request(let number, .picture) = m { decoder.awaitPicture(number) }
        XCTAssertTrue(StagePipe.send(m, to: pipe), line: line)
    }
    func shut() { isOpen = false; close(pipe) }

    /// The next message; nil after `seconds` or at the pipe's end. 100 keys take 1 s here and took more than 5 on GitHub's Mac.
    func hear(_ seconds: Double = 20) -> StageMessage? {
        let end = Date(timeIntervalSinceNow: seconds)
        while true {
            if let m = try? decoder.next() {
                if case .news(let n) = m { news.append(n) }
                return m
            }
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

    /// The next message that is no news.
    func hearWord(_ seconds: Double = 20) -> StageMessage? {
        while let m = hear(seconds) { if case .news = m { continue } else { return m } }
        return nil
    }
    func ask(_ number: UInt32, _ request: StageRequest) -> StageAnswer? {
        say(.request(number, request))
        guard case .answer(number, let answer)? = hearWord() else { return nil }
        return answer
    }
    /// Opens the made-up app; its first window has the number `pid` times ten.
    @discardableResult
    func open(_ name: String = "Example", pid: Int32 = 100, windows: UInt32 = 1, line: UInt = #line) -> StageAppID {
        let app = StageAppID(pid: pid, started: UInt64(pid) * 10)
        XCTAssertEqual(ask(UInt32(pid), .open(bundle: "/Applications/\(name).app", file: nil)), .opened(app, windows: windows), line: line)
        return app
    }

    func until(_ what: String, line: UInt = #line, _ holds: () -> Bool) {
        for _ in 0..<1000 {
            if holds() { return }
            usleep(5000)
        }
        XCTFail("not in 5 s: \(what)", line: line)
    }
    func heard(_ what: String, line: UInt = #line, _ holds: (StageNews) -> Bool) {
        let end = Date(timeIntervalSinceNow: 5)
        while !news.contains(where: holds) {
            guard Date() < end, hear(0.5) != nil || Date() < end else { return XCTFail("never heard: \(what)", line: line) }
        }
    }

    func rect(_ window: UInt32) -> StageRect? { runner.now.windows.first { $0.id == window }?.rect }
    /// Where the first window of an app belongs on the made-up display, and in the middle of the main one.
    static let inside = StageRect(x: 1788, y: 50, width: 800, height: 600)!, home = StageRect(x: 464, y: 278, width: 800, height: 600)!
}

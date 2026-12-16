import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2509: AgentIslandController.onSessions (DchSessionServer.islandPublished) records Live status and Remote Terminal's
/// list as their own floored ops, and builds the list for the watch hub on the server's queue, not on main. A server that
/// is never started (no socket), a fake Live status, frames into an in-memory sink. No dch.
final class DchSessionServerIslandTests: XCTestCase {
    static let steps: Set<String> = ["island.sessions.live", "island.sessions.watch"]

    private final class Sink: @unchecked Sendable {
        var frames: [Data] = []
    }

    static func session(_ name: String, dir: String, activity: TimeInterval) -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: dir, name: name), alias: "", activity: activity, state: .working, agents: 0)
    }

    func server() -> DchSessionServer {
        DchSessionServer(bindHost: { nil }, port: 0, retryBase: 60, onReady: {})
    }

    /// Live status first, then the list, each its own op; both names are floored and reportable.
    @MainActor func testIslandPublishedRecordsLiveThenWatch() throws {
        XCTAssertTrue(Self.steps.isSubset(of: PerfRecorder.flooredOps))
        XCTAssertEqual(PerfRecorder.flooredOps.filter { $0.hasPrefix("island.sessions.") }, Self.steps)
        XCTAssertTrue(Self.steps.allSatisfy(PerfDiagnostics.isOpName))
        let store = PerfStore(dir: tempDir())
        PerfRecorder.sink = store
        PerfRecorder.floorForTests = 0
        defer { PerfRecorder.sink = nil; PerfRecorder.floorForTests = nil }
        let s = server()
        var lived: [[AgentSession]?] = []
        let api = Self.session("api", dir: "/tmp/dch-test", activity: 100)
        DchSessionServer.islandPublished([api], server: s, live: { lived.append($0) })
        XCTAssertEqual(lived, [[api]])
        XCTAssertEqual(s.queue.sync { s.islandBuilds }, 1)
        store.flush()
        let files = try FileManager.default.contentsOfDirectory(atPath: store.dir.path).filter { $0.hasSuffix(".jsonl") }.sorted()
        let names = try files.flatMap { f -> [String] in
            try String(contentsOf: store.dir.appending(path: f), encoding: .utf8).split(separator: "\n").compactMap { line in
                let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                guard o?["type"] as? String == "op", let n = o?["op"] as? String, n.hasPrefix("island.sessions.") else { return nil }
                return n
            }
        }
        XCTAssertEqual(names, ["island.sessions.live", "island.sessions.watch"])
    }

    /// The deferred apply's publish builds no list on main: with the server's queue held, islandSessions returns having
    /// built nothing; the queue then builds it once, the same list the parent built on main.
    @MainActor func testIslandSessionsBuildsNoListOnMain() {
        let saved = Preferences.isolateRemoteSessions
        defer { Preferences.isolateRemoteSessions = saved }
        Preferences.isolateRemoteSessions = false
        let s = server()
        let dir = DchCommand.remoteSocketDir()
        let api = Self.session("api", dir: dir, activity: 100)
        s.queue.suspend()
        s.islandSessions([api], dirs: [dir])
        let onMain = s.islandBuilds   // the queue is held: nothing of it runs
        s.queue.resume()
        XCTAssertEqual(onMain, 0, "no list built on main")
        let (builds, list) = s.queue.sync { (s.islandBuilds, s.watch.cachedList()) }
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(list, DchWatchHub.cache(island: [api], dirs: [dir], remote: dir,
                                               defaultModel: Preferences.agentIslandDefaultModel,
                                               defaultEffort: Preferences.agentIslandDefaultEffort).map { DchFrame.listPayload($0.rows) })
        XCTAssertEqual(list, DchFrame.listPayload([DchListRow(name: "api", alias: "", activityEpoch: 100, state: "working", agents: 0)]))
    }

    /// A connected watch stream still gets the open's list and then the changed list, byte for byte the listResp of the
    /// rows DchWatchHub.cache builds, in the order main published them.
    @MainActor func testAWatchStreamGetsTheSameFrames() {
        let saved = Preferences.isolateRemoteSessions
        defer { Preferences.isolateRemoteSessions = saved }
        Preferences.isolateRemoteSessions = false
        let s = server()
        let dir = DchCommand.remoteSocketDir()
        let a = [Self.session("api", dir: dir, activity: 100)]
        let b = [Self.session("api", dir: dir, activity: 200), Self.session("api-qa", dir: dir, activity: 150)]
        func frame(_ sessions: [AgentSession]) -> Data? {
            DchWatchHub.cache(island: sessions, dirs: [dir], remote: dir, defaultModel: Preferences.agentIslandDefaultModel,
                              defaultEffort: Preferences.agentIslandDefaultEffort)
                .map { DchFrame.encode(DchFrame.listResp, [UInt8](DchFrame.listPayload($0.rows))) }
        }
        s.islandSessions(a, dirs: [dir])
        let sink = Sink()
        let opened = s.queue.sync {
            s.watch.open(ObjectIdentifier(sink), device: "d", send: { data, done in sink.frames.append(data); done() }, close: {})
        }
        XCTAssertTrue(opened)
        defer { s.queue.sync { s.watch.remove(ObjectIdentifier(sink)) } }
        s.islandSessions(b, dirs: [dir])
        // The change goes out at most once a second (DchWatchHub.minGap) on the server's own timer.
        let deadline = Date().addingTimeInterval(5)
        while s.queue.sync(execute: { sink.frames.count }) < 3, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let frames = s.queue.sync { sink.frames }
        XCTAssertEqual(frames.count, 3, "the open's list, its sidekick frame, the changed list")
        XCTAssertEqual(frames.first, frame(a))
        XCTAssertEqual(frames.last, frame(b))
        XCTAssertEqual(s.queue.sync { s.islandBuilds }, 2)
    }
}

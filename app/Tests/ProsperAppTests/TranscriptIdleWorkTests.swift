import Combine
import XCTest
@testable import ProsperApp
import ProsperDCH
import ProsperHelperProtocol

/// #1632 (perf audit): an open transcript pane whose file is quiet does no SwiftUI work per tick, and the Agents window's
/// timers carry a tolerance so macOS can coalesce their wakeups. Rows count publishes and sends, never time.
@MainActor
final class TranscriptIdleWorkTests: XCTestCase {
    func testAQuietTickPublishesNothingAndNewLinesPublishOnce() throws {
        let url = tempDir().appendingPathComponent("idle.jsonl")
        try JumpFixture.write(url, JumpFixture.turns(2))
        let m = JumpFixture.model(url)
        defer { m.stop() }
        XCTAssertEqual(m.blocks.count, 6)
        let p0 = m.publishes
        var sends = 0
        let sub = m.objectWillChange.sink { sends += 1 }
        defer { sub.cancel() }
        for _ in 0..<5 { m.tick() }
        XCTAssertEqual(m.publishes, p0, "five quiet ticks: no publish")
        XCTAssertEqual(sends, 0, "five quiet ticks: nothing sent to SwiftUI")
        XCTAssertEqual(m.mode, .conversation)
        try JumpFixture.append(url, JumpFixture.turns(1, from: 2))
        m.tick()
        XCTAssertEqual(m.publishes, p0 + 1, "new lines: one publish")
        XCTAssertEqual(m.blocks.count, 9)
        XCTAssertGreaterThan(sends, 0)
    }

    /// Supervisor add-on (QA's read of #1632): the idle branch of finishPoll still re-checks the mode. A tick that finds
    /// the file gone reads no lines: the mode turns to the missing one, with no publish. Red under mutant idle-else-empty.
    func testAMissingFileTickChangesTheModeWithoutAPublish() throws {
        let url = tempDir().appendingPathComponent("gone.jsonl")
        try JumpFixture.write(url, JumpFixture.turns(1))
        let m = JumpFixture.model(url)
        defer { m.stop() }
        XCTAssertEqual(m.mode, .conversation)
        let p0 = m.publishes
        try FileManager.default.removeItem(at: url)
        m.tick()
        let missing = AgentTranscriptModel.mode(source: m.source, hasView: true, nullSince: nil, missing: true,
                                                live: TierCounts(), lastGrowth: nil, toolPending: false, now: Date())
        XCTAssertNotEqual(missing, .conversation)
        XCTAssertEqual(m.mode, missing)
        XCTAssertEqual(m.publishes, p0, "a missing file: no lines, no publish")
    }

    /// #1633: the outline is kept in the assembler between polls; a reopen (a shorter file) starts a fresh one and the
    /// memory bound's front drop re-folds the cut turn. Both equal a full build. Red under mutants keep-outline-on-reopen
    /// and drop-skips-cut-turn.
    func testAReopenAndAFrontDropGiveTheFullBuild() throws {
        let url = tempDir().appendingPathComponent("reopen.jsonl")
        try JumpFixture.write(url, JumpFixture.turns(5))
        let m = JumpFixture.model(url)
        defer { m.stop() }
        XCTAssertEqual(m.chapters.count, 5)
        XCTAssertEqual(m.chapters, TranscriptOutline.chapters(m.blocks))
        m.maxBlocks = 10
        try JumpFixture.write(url, JumpFixture.turns(1, from: 7))   // shorter: the tail reopens on a fresh assembler
        m.tick()
        XCTAssertEqual(m.chapters.map(\.title), ["Prompt 7"])
        XCTAssertEqual(m.chapters, TranscriptOutline.chapters(m.blocks))
        try JumpFixture.append(url, JumpFixture.turns(2, from: 8))   // 9 blocks, three turns
        m.tick()
        XCTAssertEqual(m.chapters.count, 3)
        try JumpFixture.append(url, JumpFixture.turns(1, from: 10))   // 12 blocks: two drop, the first turn is cut
        m.tick()
        XCTAssertEqual(m.blocks.count, 10)
        XCTAssertEqual(m.chapters.first?.kind, .partial, "the cut turn's rest")
        XCTAssertEqual(m.chapters.first?.ordinal, 1)
        XCTAssertEqual(m.chapters, TranscriptOutline.chapters(m.blocks))
    }

    /// #1633: a failed result landing a poll after its call marks the call's block changed, so the kept outline shows
    /// the error. Red under mutant result-not-touched.
    func testALateFailedResultMarksTheChapter() throws {
        let url = tempDir().appendingPathComponent("late.jsonl")
        let call = JumpFixture.entry("assistant", ["message": ["role": "assistant", "content": [
            ["type": "tool_use", "id": "c9", "name": "Bash", "input": ["command": "make test"]]]]])
        try JumpFixture.write(url, JumpFixture.turns(2) + [JumpFixture.user("Run the tests"), call])
        let m = JumpFixture.model(url)
        defer { m.stop() }
        XCTAssertTrue(m.chapters.last?.hasError == false)
        try JumpFixture.append(url, [JumpFixture.entry("user", ["message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "c9", "content": "1 failed", "is_error": true]]]])])
        m.tick()
        XCTAssertTrue(m.chapters.last?.hasError == true)
        XCTAssertEqual(m.chapters, TranscriptOutline.chapters(m.blocks))
    }

    /// #2364 (stalls R5): a 2k-block pane whose poll brings only noise lines (hidden entries) still publishes, but sends
    /// SwiftUI only the hidden count, and the blocks publisher not at all. Measured on the parent: 7 sends per such poll
    /// (blocks, hiddenCount, cwd, todosOpen, toolPending, olderAvailable, banner: every write sent, equal or not).
    /// Red under mutants blocks-always, cwd-always, older-always.
    func testANoisePollOnA2kBlockPaneSendsOnlyTheHiddenCount() throws {
        let url = tempDir().appendingPathComponent("noise.jsonl")
        try JumpFixture.write(url, JumpFixture.turns(700))   // 2100 blocks: the 2k memory bound drops the oldest 100
        let m = JumpFixture.model(url)
        defer { m.stop() }
        XCTAssertEqual(m.blocks.count, 2_000)
        XCTAssertTrue(m.olderAvailable)
        let p0 = m.publishes, blocks0 = m.blocks, hidden0 = m.hiddenCount
        var sends = 0, blockSends = 0
        let sub = m.objectWillChange.sink { sends += 1 }
        let subBlocks = m.$blocks.dropFirst().sink { _ in blockSends += 1 }
        defer { sub.cancel(); subBlocks.cancel() }
        try JumpFixture.append(url, (0..<5).map { _ in JumpFixture.entry("file-history-snapshot", [:]) })
        m.tick()
        XCTAssertEqual(m.publishes, p0 + 1, "new lines: one publish, as before")
        XCTAssertEqual(m.hiddenCount, hidden0 + 5)
        XCTAssertTrue(m.blocks == blocks0)
        XCTAssertEqual(blockSends, 0, "no block changed: the blocks are not re-sent")
        XCTAssertEqual(sends, 1, "only the hidden count changed: one send (7 on the parent)")
        XCTAssertEqual(m.mode, .conversation)
    }

    /// #2364: a poll that does change something publishes the same values as a pane that read the file whole: a new turn
    /// at the 2k bound (the count stays 2000: the front drops), and a late tool result that changes a block in place.
    /// Red under mutants blocks-count-only and pending-never.
    func testAGrowingPollPublishesWhatAWholeReadShows() throws {
        let url = tempDir().appendingPathComponent("grow.jsonl")
        try JumpFixture.write(url, JumpFixture.turns(700))
        let m = JumpFixture.model(url)
        defer { m.stop() }
        var blockSends = 0
        let subBlocks = m.$blocks.dropFirst().sink { _ in blockSends += 1 }
        defer { subBlocks.cancel() }
        let first0 = m.blocks.first?.id
        try JumpFixture.append(url, JumpFixture.turns(1, from: 700))
        m.tick()
        XCTAssertEqual(blockSends, 1)
        XCTAssertEqual(m.blocks.count, 2_000, "the bound keeps the count: the change is in the content")
        XCTAssertNotEqual(m.blocks.first?.id, first0)
        let call = JumpFixture.entry("assistant", ["message": ["role": "assistant", "content": [
            ["type": "tool_use", "id": "c9", "name": "Bash", "input": ["command": "make test"]]]]])
        try JumpFixture.append(url, [JumpFixture.user("Run the tests"), call])
        m.tick()
        XCTAssertTrue(m.toolPending)
        let count = m.blocks.count
        try JumpFixture.append(url, [JumpFixture.entry("user", ["message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "c9", "content": "1 failed", "is_error": true]]]])])
        m.tick()
        XCTAssertEqual(m.blocks.count, count, "the result fills its call's block in place")
        XCTAssertEqual(blockSends, 3)
        XCTAssertFalse(m.toolPending)
        XCTAssertTrue(m.chapters.last?.hasError == true)
        let whole = JumpFixture.model(url)
        defer { whole.stop() }
        XCTAssertTrue(m.blocks == whole.blocks, "the blocks a whole read shows")
        XCTAssertEqual(m.chapters, TranscriptOutline.chapters(m.blocks))
        XCTAssertEqual(m.hiddenCount, whole.hiddenCount)
        XCTAssertEqual(m.cwd, whole.cwd)
        XCTAssertTrue(m.todos == whole.todos)
        XCTAssertEqual(m.toolPending, whole.toolPending)
        XCTAssertEqual(m.olderAvailable, whole.olderAvailable)
        XCTAssertEqual(m.banner, whole.banner)
        XCTAssertEqual(m.mode, whole.mode)
    }

    /// #2364: the guard keeps the list-closing rule: a publish with no todo list closes an open list (one send for it).
    /// Red under mutant todos-open-kept.
    func testAPublishWithNoTodosStillClosesTheList() throws {
        let url = tempDir().appendingPathComponent("todos.jsonl")
        try JumpFixture.write(url, JumpFixture.turns(1))
        let m = JumpFixture.model(url)
        defer { m.stop() }
        XCTAssertTrue(m.todos == nil)
        m.todosOpen = true
        var sends = 0
        let sub = m.objectWillChange.sink { sends += 1 }
        defer { sub.cancel() }
        try JumpFixture.append(url, [JumpFixture.entry("file-history-snapshot", [:])])
        m.tick()
        XCTAssertFalse(m.todosOpen)
        XCTAssertEqual(sends, 2, "the hidden count and the closed list")
    }

    func testTheTranscriptTickAndTheAgeClockHaveATolerance() throws {
        let url = tempDir().appendingPathComponent("tol.jsonl")
        try JumpFixture.write(url, JumpFixture.turns(1))
        let m = JumpFixture.model(url)   // tickInterval 3600
        defer { m.stop() }
        XCTAssertEqual(m.timer?.tolerance ?? 0, 1800, accuracy: 0.001)
        let clock = AgentWindowModel.makeAgeClock(30) {}
        defer { clock.invalidate() }
        XCTAssertEqual(clock.tolerance, 3, accuracy: 0.001)
    }

    /// #1635: a pane that read its file whole fires the canary for the file's version, and the canary reads 0 bytes of
    /// its own: every tail in the process read the file's size once, no more. Red at the parent, whose canary scanned
    /// the file again from byte 0 (twice the size), and under mutant canary-rereads.
    func testTheCanaryReadsNoBytesPastThePanesOneRead() throws {
        TranscriptCanary.resetForTests()
        defer { TranscriptCanary.resetForTests() }
        let url = tempDir().appendingPathComponent("canary.jsonl")
        try JumpFixture.write(url, JumpFixture.turns(3))
        let size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber).uint64Value
        XCTAssertGreaterThan(size, 0)
        TranscriptCanary.queue.sync {}
        let before = TranscriptTail.bytesRead.withLock { $0 }
        let m = JumpFixture.model(url)   // inline read: the whole file (under the 1 MiB page) in one poll
        defer { m.stop() }
        XCTAssertEqual(m.latestVersion, "2.1.300", "the version the canary fires for")
        XCTAssertEqual(m.blocks.count, 9)
        TranscriptCanary.queue.sync {}   // the canary's counts walk has run
        XCTAssertFalse(TranscriptCanary.runIfNew(version: "2.1.300", decoded: TranscriptAssembler(), queue: .main) { _ in },
                       "the pane fired the canary for its version")
        let after = TranscriptTail.bytesRead.withLock { $0 }
        XCTAssertEqual(after - before, size, "one pass over the file: the canary reads 0 bytes")
    }
}

/// #1637: the remaining one-shot timers have a 10 % tolerance; each is built unarmed so no wall clock is needed.
@MainActor
final class OneShotTimerToleranceTests: XCTestCase {
    func testTheIdleUnloadTimerHasATolerance() {
        let t = ModelIdleUnloader.makeTimer(120) {}
        XCTAssertEqual(t.tolerance, 12, accuracy: 0.001)
    }

    func testTheSpawnDeadlineTimerHasATolerance() {
        let t = AgentWindowModel.makeSpawnDeadline(15.5) { _ in }
        XCTAssertEqual(t.tolerance, 1.55, accuracy: 0.001)
    }

    func testTheRehideTimerHasATolerance() {
        let t = MenuBarManager.makeRehideTimer(10) {}
        XCTAssertEqual(t.tolerance, 1, accuracy: 0.001)
    }
}

/// #1640: the remaining slack-OK one-shots carry 10 % slack. Builders are read unarmed; per-site rows read the site's source.
final class SlackTimerToleranceTests: XCTestCase {
    private func source(_ rel: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: app.appendingPathComponent(rel), encoding: .utf8)
    }

    func testTheBuilderLeewayIsATenthOfTheDelay() {
        XCTAssertEqual(SlackTimer.leeway(1), .nanoseconds(100_000_000))
        XCTAssertEqual(SlackTimer.leeway(120), .seconds(12))
        XCTAssertEqual(SlackTimer.leeway(.infinity), .nanoseconds(0))
        let t = SlackTimer.make(queue: .main, delay: 10) {}
        XCTAssertEqual(t.leeway, .seconds(1))
        // libdispatch traps on releasing a never-resumed source: cancel first (handler never fires), then resume.
        t.source.cancel()
        t.source.resume()
    }

    func testTheHelperHoldAndIdleExitTimersUseTheSlackBuilder() throws {
        let s = try source("Sources/ProsperHelper/main.swift")
        XCTAssertTrue(s.contains("SlackTimer.make(queue: q, delay: TimeInterval(remoteHoldTTLSeconds))"))
        XCTAssertTrue(s.contains("SlackTimer.make(queue: q, delay: TimeInterval(idleExitSeconds))"))
        XCTAssertFalse(s.contains("t.schedule(deadline: .now() + .seconds("))
    }

    func testTheChatIdleSleepHasATolerance() throws {
        XCTAssertEqual(DchChat.idleTolerance(300), .seconds(30))
        XCTAssertTrue(try source("Sources/ProsperApp/Server/DchChat.swift").contains("tolerance: DchChat.idleTolerance(delay)"))
    }

    func testTheOneSecondAsyncAftersUseTheSlackTimer() throws {
        for f in ["Extensions/ExtensionSystemServices.swift", "AgentIsland/AgentIslandController.swift", "AudioMixer/AudioInputDeviceManager.swift"] {
            let s = try source("Sources/ProsperApp/" + f)
            XCTAssertTrue(s.contains("SlackTimer.onMain(after:"), f)
            XCTAssertFalse(s.contains("DispatchQueue.main.asyncAfter(deadline: .now() + 1)"), f)
        }
        XCTAssertFalse(try source("Sources/ProsperApp/AudioMixer/AudioInputDeviceManager.swift").contains("asyncAfter(deadline: .now() + (Self.listenerRefreshInterval"))
    }
}

import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3650: the tab Network with the connections of other users' programs, from a made-up helper.
@MainActor
final class ProcessNetworkOthersTests: XCTestCase {
    private typealias Stage = ProcessNetworkTabTests.Stage

    /// With its first own reading; the helper comes after that.
    private func stage(_ helper: SocketFeed, tab: ProcessTab = .network) async throws -> Stage {
        let s = try Stage(size: NSSize(width: 980, height: 420), tab: tab, paused: false)
        addTeardownBlock { @MainActor in helper.isHeld = false; s.feed.held = false; s.w.window?.close() }
        await eventually("processes") { s.processes.reads == 1 }
        if tab.name == ProcessTab.network.name { await eventually("connections") { s.feed.waits == 1 } }
        s.live.others = helper.book
        return s
    }
    /// Its id is from the book of the helper's answers.
    private func isOther(_ row: PlainListRow) -> Bool { row.id.hasPrefix("all ") }
    private func give(_ helper: SocketFeed, _ received: UInt32 = 0) {
        helper.give([SocketBlock.made { ($0.next, $0.local.1, $0.traffic[0]) = (1_001 + received, 50_101, (UInt64(received) * 2, 70)) },
                     SocketBlock.made { ($0.generation, $0.state, $0.local, $0.remote) = (2, 1, ("0.0.0.0", 22), ("0.0.0.0", 0)) },
                     // The one that the tab's own reading has too.
                     SocketBlock.made { ($0.generation, $0.local, $0.remote) = (3, ("192.0.2.10", 50_002), ("198.51.100.5", 80)) }])
    }

    func testBothSourcesTogether() async throws {
        let helper = SocketFeed(), s = try await stage(helper)
        // The same ends as one of the person's own connections have another port here.
        give(helper)
        await s.next()
        await eventually("they came") { s.table?.numberOfRows == 7 && !s.live.isReading }
        XCTAssertEqual(s.ports.filter { $0 == "50002" }.count, 1, "the same connection once")
        XCTAssertEqual(s.list.visible.filter(isOther).count, 2)
        XCTAssertEqual(s.list.visible.count { $0.mark != nil }, 0, "all of them came at once: no news")
        let row = try XCTUnwrap(s.list.visible.first { isOther($0) && $0.cell(NetworkColumn.allCases.count - 1)?.text == "user65" })
        XCTAssertTrue(row.spoken.hasPrefix("namer, of user user65, TCP"), row.spoken)
        XCTAssertEqual(row.cells.first?.hint, "Runs as user65\n/usr/libexec/namer")
        XCTAssertEqual(s.live.field(length: 0).text, "7 connections, of other users TCP only")
        XCTAssertTrue(s.live.field(length: 0).tip.contains("UDP connections of others are not told"))

        // A rate from two answers, on the clock of the helper.
        helper.time += 2
        give(helper, 4_000)
        await s.next()
        await s.next()
        s.list.filter = "namer 443"
        await eventually("a rate") { s.texts(.receiveRate) == [StatsFormat.rateMenu(2_000)] }
        XCTAssertEqual(s.texts(.received), [StatsFormat.bytes(4_000)])

        let shot = s.list.shot()
        XCTAssertEqual(shot.count, 1, "what the person sees they may save, as they may copy it")
        XCTAssertNil(shot.warning)
        XCTAssertEqual(shot.table(false).rows.count, 1)

        // Its program runs, whoever reads it; then it has ended. The view has the filter a moment after the list.
        await eventually("the view") { s.table?.numberOfRows == 1 }
        let menu = try s.menu("50101")
        XCTAssertEqual(menu.items.first?.toolTip, "Selects the program in the tab Processes (Return)", "it runs")
        helper.end(77)
        try s.run("Go to Process", try s.menu("50101"))
        XCTAssertEqual(s.notes, ["namer (77) does not exist any more: the program has ended"])
    }

    func testHiddenIsNotAsked() async throws {
        let helper = SocketFeed(), s = try await stage(helper, tab: .processes)
        give(helper)
        s.live.ask()
        XCTAssertEqual(helper.asked, [])
        s.model.frame.change { $0.tab = ProcessTab.network.name }
        await eventually("they came") { s.list.visible.count == 7 && !s.live.isReading }
        XCTAssertEqual(helper.asked.count, 1)
        helper.time += 100
        s.model.frame.change { $0.tab = ProcessTab.processes.name }
        s.feed.go()
        s.live.ask()
        await s.settle()
        XCTAssertEqual(helper.asked.count, 1)
        XCTAssertFalse(s.live.isReading)
    }

    func testTurnedOffWhileItIsShown() async throws {
        struct Nobody: ProcessHelperRegistrar {
            func status() -> ProcessHelperStatus { .unknown }
            func register() throws {}
            func unregister(_ done: @escaping @Sendable (Bool) -> Void) { done(true) }
            func openLoginItems() {}
        }
        let helper = SocketFeed(), s = try await stage(helper)
        let facts = ProcessHelperSwitch(.init(registrar: Nobody(), isOurs: { true }, version: "1", strip: {}, load: { nil }, save: { _ in }, pause: {}))
        s.model.frame.helper = facts
        s.live.start()
        give(helper)
        await s.next()
        await eventually("they came") { s.list.visible.count == 7 && !s.live.isReading }
        let reads = s.feed.reads
        helper.isOn = false
        facts.setLive(true)         // the state changes, as it does when it is turned off
        await eventually("they went") { s.list.visible.count == 5 && !s.live.isReading }
        XCTAssertEqual(s.feed.reads, reads, "without a new reading")
        XCTAssertEqual(s.list.visible.count { $0.mark != nil }, 0)
        await eventually("off") { s.live.field(length: 0).tip.hasSuffix("Show Facts of All Programs in the menu Tools adds their TCP connections.") }
        XCTAssertEqual(s.live.field(length: 0).text, "5 connections, not those of the system and other users")
    }

    /// Turned off while the tab is paused and left: its rows are not there any more when it is opened again.
    func testTurnedOffWhileItIsPausedAndLeft() async throws {
        let helper = SocketFeed(), s = try await stage(helper)
        give(helper)
        s.live.ask()
        await eventually("they came") { s.list.visible.count == 7 && !s.live.isReading }
        s.model.togglePause()
        s.model.frame.change { $0.tab = ProcessTab.processes.name }
        await s.settle()
        helper.isOn = false
        s.model.frame.change { $0.tab = ProcessTab.network.name }
        await eventually("they went") { s.list.visible.count == 5 }
        XCTAssertEqual(s.list.visible.count { $0.mark != nil }, 0)
    }

    func testRefusedIsAsBefore() async throws {
        let helper = SocketFeed(), s = try await stage(helper)
        helper.answer = ProcessHelperAnswer(result: 5)
        await s.next()
        await eventually("refused") { s.live.field(length: 0).tip.contains("The helper did not tell those of others.") }
        XCTAssertEqual(s.list.visible.count, 5)
        XCTAssertEqual(s.live.field(length: 0).text, "5 connections, not those of the system and other users")
        helper.time += 2
        give(helper)
        helper.answer = helper.answer.map { ProcessHelperAnswer(result: 0, entries: $0.entries, isCut: true) }
        await s.next()
        await s.next()
        await eventually("too many") { s.live.field(length: 0).tip.contains("too many TCP connections") }
        XCTAssertEqual(s.list.visible.count, 5)
        for state in [ProcessHelperSwitch.State.old, .gone, .on(.silent), .needsApproval(wasOn: true)] {
            XCTAssertTrue(ProcessNetworkLive.way(state)?.hasSuffix("See Show Facts of All Programs in the menu Tools.") == true)
        }
        for state in [ProcessHelperSwitch.State.absent, .checking, .on(nil)] { XCTAssertTrue(ProcessNetworkLive.way(state) == nil) }
    }
}

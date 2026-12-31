import Foundation
@testable import ProsperBlockCore
import ProsperControl
import XCTest

/// #3460: what a web block and an app block answer in the same words.
@MainActor final class BlockAnswersTests: XCTestCase {
    func testAnIdNeverComesAgainAfterARestart() {
        let day = 1_800_000_000.0
        let first = BlockIDs(kind: "a", time: day, chance: 5), same = BlockIDs(kind: "a", time: day, chance: 6), later = BlockIDs(kind: "a", time: day + 1, chance: 5)
        let all = [first, same, later].flatMap { ids in (0..<50).map { _ in ids.next(for: "api") } }
        XCTAssertEqual(Set(all).count, 150)
        XCTAssertTrue(all.allSatisfy { $0.hasPrefix("a-") })
        for odd in [-5, Double.infinity, .nan] {
            XCTAssertTrue(BlockIDs(kind: "a", time: odd, chance: 1).next(for: "api").hasPrefix("a-0x"))
        }
    }

    func testGoneSaysWhyAndOnlyToItsSession() {
        let old = BlockIDs(kind: "a", time: 5).next(for: "api"), ids = BlockIDs(kind: "a", time: 10)
        let one = ids.next(for: "api"), two = ids.next(for: "api")
        XCTAssertTrue(ids.why(one, for: "api") == nil, "it is there")
        ids.end(one, .closed)
        ids.end(one, .appEnded)
        ids.end(two, .appEnded)
        XCTAssertEqual(ids.why(one, for: "api"), .closed, "the first reason stays")
        XCTAssertEqual(ids.why(two, for: "api"), .appEnded)
        XCTAssertTrue(ids.why(one, for: "api-qa") == nil, "another session learns nothing")
        XCTAssertEqual(ids.why(old, for: "api"), .restarted)
        for odd in ["", "a", "w-k3f9zq", "a-1-1", "b" + old.dropFirst(), old + "-1", old.uppercased(), "a-1x1-", "a-1x1-" + String(repeating: "1", count: 60)] {
            XCTAssertTrue(ids.why(odd, for: "api") == nil, odd)
        }
        XCTAssertEqual(BlockGone.allCases.map(\.rawValue), ["restarted", "closed", "app_ended"])
        XCTAssertEqual(ControlError.gone(.closed), ControlError("the block was closed: ask for a new one", code: "gone"))
    }

    func testOnlySoManyReasonsAreKept() {
        let ids = BlockIDs(kind: "a", time: 5), all = (0...BlockIDs.mostOver).map { _ in ids.next(for: "api") }
        all.forEach { ids.end($0, .closed) }
        XCTAssertTrue(all.first.map { ids.why($0, for: "api") == nil } == true)
        XCTAssertEqual(all.last.flatMap { ids.why($0, for: "api") }, .closed)
        XCTAssertFalse(all.contains(ids.next(for: "api")))
    }

    func testStateAndBusySayWhoHoldsIt() {
        XCTAssertEqual(BlockHolder.key, "holder")
        XCTAssertEqual(BlockHolder.agent(session: "api").json, .object(["kind": .string("agent"), "session": .string("api")]))
        XCTAssertEqual(BlockHolder.person(.phone).json, .object(["kind": .string("person"), "where": .string("phone")]))
        XCTAssertEqual(BlockHolder.person(.mac).json, .object(["kind": .string("person"), "where": .string("mac")]))
        let agent = ControlError.busy(.agent(session: "api\n” or \u{202E}not")), person = ControlError.busy(.person(.phone))
        XCTAssertEqual(agent.message, "an agent has the block, in the session “api ' or not”; nothing was sent, try again in a few seconds")
        XCTAssertEqual(person.message, "the person has the block, on their phone, and will give it back; nothing was sent, and trying again does not help before they do")
        XCTAssertEqual([agent.code, person.code], ["busy", "busy"])
    }

    func testUnknownIsNotSentAgain() {
        let error = ControlError.unknown("the click was sent, but the app did not answer")
        XCTAssertEqual(error.code, "unknown")
        XCTAssertTrue(error.message.contains("it is not sent again"))
    }
}

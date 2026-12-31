import Foundation
import os
@testable import ProsperAppBlock
import ProsperAppStageCore
import XCTest

/// #3460: a long text in parts. Nothing is typed anywhere: each row answers for the helper itself.
final class AppBlockTypingTests: XCTestCase {
    private final class Hand: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (got: [String](), ends: [AppTyping.End]()))
        init(_ ends: [AppTyping.End] = []) { state.withLock { $0.ends = ends } }
        var got: [String] { state.withLock { $0.got } }
        /// Once its answers are used up, all arrives.
        @Sendable func send(_ part: String) async -> AppTyping.End { state.withLock { $0.got.append(part); return $0.ends.isEmpty ? .arrived : $0.ends.removeFirst() } }
    }

    private func parts(_ text: String, endsAtBreaks: Bool = false) -> [String]? {
        var parts: [String] = [], rest = text[...]
        while !rest.isEmpty {
            guard let part = AppTyping.first(of: rest, endsAtBreaks: endsAtBreaks), !part.isEmpty else { return nil }
            parts.append(part)
            rest = rest.dropFirst(part.count)
        }
        return parts
    }

    func testNoPartEndsInsideASign() {
        for sign in ["👩‍👩‍👧‍👦", "e\u{301}\u{323}", "\r\n", "🇧🇬", "👍🏽"] {
            for before in 490...500 {
                let text = String(repeating: "a", count: before) + sign + String(repeating: "b", count: 600)
                let parts = self.parts(text) ?? []
                XCTAssertEqual(parts.joined(), text)
                XCTAssertTrue(parts.allSatisfy { $0.utf16.count <= 500 && !$0.isEmpty })
                XCTAssertEqual(parts.map(\.count).reduce(0, +), text.count, "\(before): a sign was cut")
                XCTAssertTrue(parts.contains { $0.contains(sign) })
            }
        }
        XCTAssertEqual(parts(""), [])
        XCTAssertEqual(parts(String(repeating: "a", count: 1000))?.map(\.count), [500, 500])
        XCTAssertTrue(parts("a" + String(repeating: "\u{301}", count: 600)) == nil)
    }

    func testReturnAndTabAreTheCallersChoice() throws {
        XCTAssertEqual(try AppTyping.ready("a\r\nb\rc\u{2028}d\te\n", .keys), "a\nb\nc\nd\te\n")
        XCTAssertEqual(try AppTyping.ready("a\r\nb\tc", .spaces), "a b c")
        for text in ["a\nb", "a\tb", "a\r\nb"] { XCTAssertThrowsError(try AppTyping.ready(text, .refuse)) { XCTAssertEqual($0 as? AppTyping.Problem, .breaks) } }
        XCTAssertEqual(try AppTyping.ready("ab", .refuse), "ab")
        for text in ["a\u{1B}", "\u{F700}", "a" + String(repeating: "\u{301}", count: 30)] {
            XCTAssertThrowsError(try AppTyping.ready(text, .keys)) { XCTAssertEqual($0 as? AppTyping.Problem, .sign) }
        }
        XCTAssertThrowsError(try AppTyping.ready("", .keys)) { XCTAssertEqual($0 as? AppTyping.Problem, .empty) }
    }

    func testEachPartWaitsForTheOneBefore() async throws {
        let text = String(repeating: "a", count: 1200), hand = Hand()
        let all = try await AppTyping.type(text, .refuse, isInTextArea: { false }, send: hand.send)
        XCTAssertEqual(all, .init(known: 1200, total: 1200, why: .done))
        XCTAssertTrue(all.code == nil)
        XCTAssertEqual(hand.got.map(\.count), [500, 500, 200])
    }

    /// #3474: after a Tab the next space could press a button, so the rule is asked again there.
    func testAReturnOrATabEndsAPartOutsideATextArea() async throws {
        let text = "ann\tb c\r\n\td"
        let field = Hand(), typed = try await AppTyping.type(text, .keys, isInTextArea: { false }, send: field.send)
        XCTAssertEqual(field.got, ["ann\t", "b c\n", "\t", "d"])
        XCTAssertEqual(typed, .init(known: 10, total: 10, why: .done))
        let area = Hand()
        _ = try await AppTyping.type(text, .keys, isInTextArea: { true }, send: area.send)
        XCTAssertEqual(area.got, ["ann\tb c\n\td"])
        let left = Hand(), leaves = try await AppTyping.type(String(repeating: "a", count: 500) + "b\tc", .keys, isInTextArea: { left.got.isEmpty }, send: left.send)
        XCTAssertEqual(left.got.dropFirst(), ["b\t", "c"], "it is looked at before each part")
        XCTAssertEqual(leaves.why, .done)
        XCTAssertEqual(AppTyping.act(for: "a\n"), .text(hasReturn: true, hasTab: false))
        XCTAssertEqual(AppTyping.act(for: "a\t"), .text(hasReturn: false, hasTab: true))

        // The Tab goes to a button that prints.
        let hand = Hand(), rule = AppRule(places: AppPlaces { $0 }, opens: AppOpens { _ in .unknown })
        let stopped = try await AppTyping.type("ann\t b", .keys, isInTextArea: { false }) { part in
            var scene = AppScene(app: .made(bundleID: "com.example.notes", team: "T"), appName: "Notes", folder: nil), button = AppFacts(role: "AXButton")
            button.title = "Print"
            (scene.window, scene.menu) = (.known(AppWindowFacts(AppFacts(role: "AXWindow"))), .none)
            scene.element = .known(AppElementFacts(hand.got.isEmpty ? AppFacts(role: "AXTextField") : button))
            guard rule.judge(AppTyping.act(for: part), scene) == .go else { return .notSent(why: "it asks") }
            return await hand.send(part)
        }
        XCTAssertEqual(hand.got, ["ann\t"])
        XCTAssertEqual(stopped.words, "4 of 6 characters are in, then it ended: it asks")
    }

    func testNothingIsSentAfterAnUnknownOne() async throws {
        let text = String(repeating: "a", count: 1200), hand = Hand([.arrived, .unknown])
        let typed = try await AppTyping.type(text, .refuse, isInTextArea: { false }, send: hand.send)
        XCTAssertEqual(hand.got.count, 2, "neither the next part nor this one again")
        XCTAssertEqual(typed, .init(known: 500, total: 1200, why: .unknown))
        XCTAssertEqual(typed.code, "unknown")
        XCTAssertTrue(typed.words.hasPrefix("500 of 1200 characters are known to be in"))
    }

    func testItEndsWhereAPartEnds() async throws {
        let text = String(repeating: "a", count: 1200)
        for (end, known) in [(AppTyping.End.partly(7, why: "w"), 507), (.partly(9_999, why: "w"), 1000), (.partly(-3, why: "w"), 500), (.notSent(why: "w"), 500)] {
            let hand = Hand([.arrived, end]), typed = try await AppTyping.type(text, .refuse, isInTextArea: { false }, send: hand.send)
            XCTAssertEqual(typed, .init(known: known, total: 1200, why: .stopped("w")))
            XCTAssertEqual(hand.got.count, 2)
        }
    }

    func testACallerThatGoesAwayEndsIt() async throws {
        let hand = Hand(), text = String(repeating: "a", count: 1200)
        let work = Task { try await AppTyping.type(text, .refuse, isInTextArea: { false }) { part in
            withUnsafeCurrentTask { $0?.cancel() }
            return await hand.send(part)
        } }
        let typed = try await work.value
        XCTAssertEqual(typed, .init(known: 500, total: 1200, why: .stopped("the caller went away")))
        XCTAssertEqual(hand.got.count, 1)
    }

    func testWhatTheHelpersAnswerSays() {
        func end(_ reply: Result<StageAnswer, StageTrouble>) -> AppTyping.End { .init(reply, part: "abc") }
        XCTAssertEqual(end(.success(.done(3))), .arrived)
        XCTAssertEqual(end(.success(.done(2))), .unknown)
        XCTAssertEqual(end(.success(.ended)), .unknown)
        XCTAssertEqual(end(.success(.partly(2, .takenOver))), .partly(2, why: StageRefusal.takenOver.words))
        XCTAssertEqual(end(.failure(.refused(.moved))), .notSent(why: StageRefusal.moved.words))
        XCTAssertEqual(end(.failure(.notOpen)), .notSent(why: StageTrouble.notOpen.words))
        XCTAssertEqual(end(.failure(.tooManyRequests)), .notSent(why: StageTrouble.tooManyRequests.words))
        for trouble in [StageTrouble.stopped, .ended, .failed("x"), .stuck] { XCTAssertEqual(end(.failure(trouble)), .unknown) }
    }
}

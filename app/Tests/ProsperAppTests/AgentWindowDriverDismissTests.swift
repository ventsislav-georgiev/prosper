import Foundation
import ProsperControl
import ProsperEngine
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel

/// #2782 (#2774 3.3, failure row 8): the emergency channel's one Esc onto a prompt. Every row runs the driver on
/// ControlSessionsTalkTests.FakeDch (screen, status before and after a key, the keys sent): no dch, no terminal.
final class AgentWindowDriverDismissTests: XCTestCase {
    static let key = AgentSessionKey(dir: "/tmp/dch-test", name: "api")

    /// A blocked session on the permission dialog whose question is "Do you want to proceed?".
    func blocked(after: String) -> ControlSessionsTalkTests.FakeDch {
        let dch = ControlSessionsTalkTests.FakeDch()
        dch.screen = ControlSessionsTalkTests.permission
        dch.status = "blocked"
        dch.after = after
        return dch
    }

    func driver(_ dch: ControlSessionsTalkTests.FakeDch) -> AgentWindowDriver {
        AgentWindowDriver(key: Self.key, io: dch.io, pause: { _ in })
    }

    func expect(_ question: String) -> AgentPrompt { AgentPrompt(question: question, context: [], options: []) }

    func keys(_ dch: ControlSessionsTalkTests.FakeDch) -> [[String]] { dch.lock.withLock { dch.keys } }

    func testTheFixtureParsesWithTheExpectedQuestion() {
        XCTAssertEqual(AgentPrompt.screen(ControlSessionsTalkTests.permission)?.prompt.question, "Do you want to proceed?")
    }

    /// A prompt raised since the phone saw one: its question differs, so no key goes out.
    func testADifferentQuestionIsNotDismissed() {
        let dch = blocked(after: "idle")
        XCTAssertEqual(driver(dch).dismissPrompt(expect: expect("Do you want to make this edit?")), .wrongPrompt)
        XCTAssertEqual(keys(dch).count, 0, "no key over a different prompt")
    }

    /// No prompt parses (the composer, an empty read): no key.
    func testNoParsedPromptSendsNoKey() {
        for screen in ["> ", ""] {
            let dch = blocked(after: "idle")
            dch.screen = screen
            XCTAssertEqual(driver(dch).dismissPrompt(expect: expect("Do you want to proceed?")), .wrongPrompt, "screen \(screen.debugDescription)")
            XCTAssertEqual(keys(dch).count, 0)
        }
    }

    /// The same prompt on screen, but dch no longer says blocked right before the key: no key.
    func testNotBlockedRightBeforeTheKeySendsNoKey() {
        for status in ["idle", "working", ""] {
            let dch = blocked(after: "idle")
            dch.status = status
            XCTAssertEqual(driver(dch).dismissPrompt(expect: expect("Do you want to proceed?")), .notBlocked, "status \(status.debugDescription)")
            XCTAssertEqual(keys(dch).count, 0)
        }
    }

    /// One Esc, then the status stays blocked through every confirm read: unconfirmed, and no second Esc.
    func testUnconfirmedEscFails() {
        let dch = blocked(after: "blocked")
        XCTAssertEqual(driver(dch).dismissPrompt(expect: expect("Do you want to proceed?")), .unconfirmed)
        XCTAssertEqual(keys(dch), [["esc"]], "exactly one esc")
    }

    /// An empty status after the Esc (dch timed out) is not a confirm.
    func testAnEmptyStatusAfterTheEscIsNoConfirm() {
        let dch = blocked(after: "")
        XCTAssertEqual(driver(dch).dismissPrompt(expect: expect("Do you want to proceed?")), .unconfirmed)
        XCTAssertEqual(keys(dch), [["esc"]])
    }

    /// One Esc, then the status leaves blocked: dismissed.
    func testConfirmedDismiss() {
        let dch = blocked(after: "idle")
        XCTAssertEqual(driver(dch).dismissPrompt(expect: expect("Do you want to proceed?")), .dismissed)
        XCTAssertEqual(keys(dch), [["esc"]], "exactly one esc")
    }

    /// The outcome round-trips through the human-click path's AgentWindowOutcome; the channel's words are the raw values.
    func testTheOutcomeRoundTripsThroughTheHumanPath() {
        for d in [AgentWindowDriver.Dismiss.dismissed, .wrongPrompt, .notBlocked, .unconfirmed] {
            XCTAssertEqual(AgentWindowDriver.Dismiss(outcome: d.outcome), d)
        }
        XCTAssertEqual(AgentWindowDriver.Dismiss.dismissed.outcome, .done)
        XCTAssertEqual([AgentWindowDriver.Dismiss.wrongPrompt, .notBlocked, .unconfirmed].map(\.rawValue),
                       ["wrong_prompt", "not_blocked", "unconfirmed"])
        XCTAssertEqual(AgentWindowDriver.Dismiss(outcome: .failed("something else")), .unconfirmed)
        XCTAssertEqual(AgentWindowDriver.Dismiss(outcome: .answered("x")), .unconfirmed)
    }

    /// dismissPrompt is not a ctl command: the registry and describe never name it.
    func testDismissIsNoCtlCommand() {
        let names = ControlRegistry.standard().commands.keys
        XCTAssertTrue(names.contains("sessions.say"), "the standard registry is the one describe lists")
        XCTAssertFalse(names.contains { $0.lowercased().contains("dismiss") }, "\(names.sorted())")
    }
}

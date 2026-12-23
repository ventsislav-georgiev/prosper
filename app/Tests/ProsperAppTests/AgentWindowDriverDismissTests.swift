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

    /// The dialog as the phone saw it: the fixture's own parse (question, context, options).
    func shown(_ screen: String = ControlSessionsTalkTests.permission) -> AgentPrompt {
        AgentPrompt.screen(screen)!.prompt
    }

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

    /// QA q1919 f1: every Bash permission dialog asks "Do you want to proceed?". A dialog for another command raised
    /// since the phone saw one has the same question but is another dialog: no key, so no "No" to a command unseen.
    func testTheSameQuestionOverAnotherCommandIsNotDismissed() {
        let dch = blocked(after: "idle")
        let other = ControlSessionsTalkTests.permission.replacingOccurrences(of: "rm -rf .build", with: "git push --force")
        XCTAssertNotEqual(other, ControlSessionsTalkTests.permission)
        XCTAssertEqual(shown(other).question, shown().question, "the generic question is shared")
        dch.screen = other
        XCTAssertEqual(driver(dch).dismissPrompt(expect: shown()), .wrongPrompt)
        XCTAssertEqual(keys(dch).count, 0, "no key over another command's dialog")
    }

    /// No prompt parses (the composer, an empty read): no key.
    func testNoParsedPromptSendsNoKey() {
        for screen in ["> ", ""] {
            let dch = blocked(after: "idle")
            dch.screen = screen
            XCTAssertEqual(driver(dch).dismissPrompt(expect: shown()), .wrongPrompt, "screen \(screen.debugDescription)")
            XCTAssertEqual(keys(dch).count, 0)
        }
    }

    /// The same prompt on screen, but dch no longer says blocked right before the key: no key.
    func testNotBlockedRightBeforeTheKeySendsNoKey() {
        for status in ["idle", "working", ""] {
            let dch = blocked(after: "idle")
            dch.status = status
            XCTAssertEqual(driver(dch).dismissPrompt(expect: shown()), .notBlocked, "status \(status.debugDescription)")
            XCTAssertEqual(keys(dch).count, 0)
        }
    }

    /// One Esc, then the status stays blocked through every confirm read: unconfirmed, and no second Esc.
    func testUnconfirmedEscFails() {
        let dch = blocked(after: "blocked")
        XCTAssertEqual(driver(dch).dismissPrompt(expect: shown()), .unconfirmed)
        XCTAssertEqual(keys(dch), [["esc"]], "exactly one esc")
    }

    /// An empty status after the Esc (dch timed out) is not a confirm.
    func testAnEmptyStatusAfterTheEscIsNoConfirm() {
        let dch = blocked(after: "")
        XCTAssertEqual(driver(dch).dismissPrompt(expect: shown()), .unconfirmed)
        XCTAssertEqual(keys(dch), [["esc"]])
    }

    /// One Esc, then the status leaves blocked: dismissed.
    func testConfirmedDismiss() {
        let dch = blocked(after: "idle")
        XCTAssertEqual(driver(dch).dismissPrompt(expect: shown()), .dismissed)
        XCTAssertEqual(keys(dch), [["esc"]], "exactly one esc")
    }

    // MARK: - Claude Code's own menus (#2810)

    /// dch's sample of the resume menu (tests/startup_prompt_test.py, MENU), under `above` and over `footer`.
    static func menu(_ footer: String = "enter to confirm · esc to cancel", above: [String] = ["  How do you want to resume?", ""]) -> String {
        (above + ["  ❯ 1. Resume from summary (instant, recommended)", "    2. Resume full session as-is", "", "  " + footer])
            .joined(separator: "\n")
    }

    /// The sample's four lines alone have no line above option 1, so they are no prompt; under one they parse, with the
    /// footer the rule reads. The hints wrapped over two rows (a narrow terminal) are no footer, so no prompt.
    func testTheMenuParsesWithItsFooterUnderALine() {
        XCTAssertTrue(AgentPrompt.screen(Self.menu(above: [])) == nil, "no line above option 1")
        let s = AgentPrompt.screen(Self.menu())
        XCTAssertEqual(s?.prompt.question, "How do you want to resume?")
        XCTAssertEqual(s?.prompt.options.map(\.label), ["Resume from summary (instant, recommended)", "Resume full session as-is"])
        XCTAssertEqual(s?.footer, AgentPrompt.confirmFooter)
        XCTAssertTrue(AgentPrompt.screen(Self.menu("enter to confirm · esc to\n  cancel")) == nil)
    }

    /// Both hints, whole, in any case, order and place, whatever is beside them; never one alone, Codex's sentence, or
    /// the permission, form and plan footers.
    func testConfirmFooterNeedsBothWholeHints() {
        for f in ["enter to confirm · esc to cancel", "Enter to confirm · Esc to cancel", "ENTER TO CONFIRM · ESC TO CANCEL",
                  "Tab to amend · Enter to confirm · Esc to cancel", "Enter to confirm · Tab to amend · Esc to cancel",
                  "Enter to confirm · Esc to cancel · Tab to amend", "Esc to cancel · Enter to confirm",
                  "  Enter to confirm  ·  Esc to cancel  "] {
            XCTAssertTrue(AgentPrompt.isConfirmFooter(f), f)
        }
        for f in ["", "Enter to confirm", "Esc to cancel", "Enter to confirm · Esc to exit", "Esc to cancel · Tab to amend",
                  "Press enter to confirm · Esc to cancel", "Enter to confirm · Esc to cancel all", AgentPrompt.codexFooter,
                  "Enter to select · ↑/↓ to navigate · Esc to cancel", AgentWindowInteractionTests.planFooter] {
            XCTAssertFalse(AgentPrompt.isConfirmFooter(f), f)
        }
    }

    /// The menu on screen, the same dialog the phone saw, dch blocked: the person's, no key.
    func testAConfirmMenuIsLeftToThePerson() {
        for footer in ["enter to confirm · esc to cancel", "Enter to confirm · Esc to cancel",
                       "Tab to amend · Enter to confirm · Esc to cancel", "Enter to confirm · Tab to amend · Esc to cancel",
                       "Enter to confirm · Esc to cancel · Tab to amend"] {
            let dch = blocked(after: "idle")
            dch.screen = Self.menu(footer)
            XCTAssertEqual(AgentPrompt.screen(dch.screen)?.footer, footer, "the screen parses with it")
            XCTAssertEqual(driver(dch).dismissPrompt(expect: shown(Self.menu())), .confirmMenu, footer)
            XCTAssertEqual(keys(dch).count, 0, footer)
        }
    }

    /// The footer is the one on screen right before the key: another dialog there is still `wrongPrompt`.
    func testAConfirmMenuThePhoneNeverSawIsAWrongPrompt() {
        let dch = blocked(after: "idle")
        dch.screen = Self.menu()
        XCTAssertEqual(driver(dch).dismissPrompt(expect: shown()), .wrongPrompt)
        XCTAssertEqual(keys(dch).count, 0)
    }

    /// One hint of the two, Codex's sentence, a permission prompt's footer, a form's and a plan's: one Esc, as before.
    func testOtherFootersStillGetTheirOneEsc() {
        let form = ["  Which target?", "", "  ❯ 1. Production", "    2. Staging", "", "Enter to select · ↑/↓ to navigate · Esc to cancel"]
        let screens = [("permission", ControlSessionsTalkTests.permission + "\n\n Esc to cancel · Tab to amend"),
                       ("one hint", Self.menu("Esc to cancel")), ("codex footer", Self.menu(AgentPrompt.codexFooter)),
                       ("form", form.joined(separator: "\n")), ("plan", AgentWindowInteractionTests.planScreen(caret: 1))]
        for (what, screen) in screens {
            let dch = blocked(after: "idle")
            dch.screen = screen
            guard let s = AgentPrompt.screen(screen) else { XCTFail("no parse: \(what)"); continue }
            XCTAssertTrue(s.footer != nil, "a footer is read: \(what)")
            XCTAssertEqual(driver(dch).dismissPrompt(expect: s.prompt), .dismissed, what)
            XCTAssertEqual(keys(dch), [["esc"]], what)
        }
    }

    /// A Codex approval as Codex draws it never parses as Claude's (`AgentPrompt.screen`): no key, as before #2810.
    func testACodexApprovalIsAWrongPromptAsBefore() {
        let screen = ["Would you like to run the following command?", "", "  $ make test", "", "› 1. Yes, proceed (y)",
                      "  2. No, and tell Codex what to do differently (esc)", "", "  " + AgentPrompt.codexFooter].joined(separator: "\n")
        guard let p = AgentPrompt.codex(screen) else { return XCTFail("the Codex fixture does not parse") }
        let dch = blocked(after: "idle")
        dch.screen = screen
        XCTAssertEqual(driver(dch).dismissPrompt(expect: p), .wrongPrompt)
        XCTAssertEqual(keys(dch).count, 0)
    }

    /// The outcome round-trips through the human-click path's AgentWindowOutcome; the channel's words are the raw values.
    func testTheOutcomeRoundTripsThroughTheHumanPath() {
        for d in [AgentWindowDriver.Dismiss.dismissed, .wrongPrompt, .notBlocked, .unconfirmed, .confirmMenu] {
            XCTAssertEqual(AgentWindowDriver.Dismiss(outcome: d.outcome), d)
        }
        XCTAssertEqual(AgentWindowDriver.Dismiss.dismissed.outcome, .done)
        XCTAssertEqual([AgentWindowDriver.Dismiss.wrongPrompt, .notBlocked, .unconfirmed, .confirmMenu].map(\.rawValue),
                       ["wrong_prompt", "not_blocked", "unconfirmed", "confirm_menu"])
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

// Agent Island (#475): answer a blocked dch session from the island. The
// screen (`dch --read <name>`, plain) is parsed for a numbered selection
// prompt — Claude Code's permission dialog or an AskUserQuestion form — and
// each option becomes a button. A click re-reads the screen and types the
// option's digit (`dch --send <name> <digit>`, raw bytes, no Enter) only if the
// whole dialog (question, full context block, options) is unchanged and dch
// still says blocked. Foundation only (the measured enable rule, `isEnabled`,
// lives in AgentIslandView.swift), with
// every dch call injected, so tests (and a probe) drive it without the app.
// #751: the Always allow setting types "Yes" into a plain permission prompt
// through the same `answer` (`allowYes`, `autoAllow`); the controller decides
// before the session's Needs input is published.

import Foundation
import ProsperDCH
import ProsperEngineKernel

/// dch for one session. Live: DCH_SOCKET_DIR = key.dir (AgentIslandController).
struct AgentPromptIO: Sendable {
    var read: @Sendable (AgentSessionKey) -> String
    var status: @Sendable (AgentSessionKey) -> String
    var send: @Sendable (AgentSessionKey, String) -> Void
    /// #798: named keys, `dch --keys <name> <key>…` (encoded by the master for the app's
    /// keyboard mode: esc, enter, up, down). Defaults send nothing (tests opt in).
    var keys: @Sendable (AgentSessionKey, [String]) -> Void = { _, _ in }
    /// #798: one message, `dch --say <name> --json -- <text>`: one bracketed paste, then
    /// Enter once Claude Code's composer shows it. dch's JSON line; "" when it timed out.
    var say: @Sendable (AgentSessionKey, String) -> String = { _, _ in "" }
    /// QA #651 INFO-2: true when dch says the session has no terminal mirror (dch-lite or
    /// DCH_NO_VT: `--read` exits 3), so every read is empty. Asked only after an empty read.
    var noMirror: @Sendable (AgentSessionKey) -> Bool = { _ in false }
    /// #1171: `send` that says whether dch took the text: false when dch 1.64.0+ exits 1 with "input dropped"
    /// (the program is not reading, 4 MB already held). nil (every fake): `send`, taken as delivered.
    var checkedSend: (@Sendable (AgentSessionKey, String) -> Bool)? = nil

    /// `send`; false only when dch said the text was dropped.
    func sent(_ key: AgentSessionKey, _ text: String) -> Bool {
        guard let checkedSend else { send(key, text); return true }
        return checkedSend(key, text)
    }
}


extension AgentPromptScreen {
    /// #818: the caret is on a row where a digit is typed as text instead of answering: a
    /// question form's Other row (its "Type something." placeholder, or typed text: the row right
    /// above "Chat about this"; #825: chip line or not, so a form whose top scrolled off fails
    /// closed), a plan's feedback row (it carries
    /// "shift+tab to approve with this feedback"), or any row while the footer shows Claude Code's
    /// "ctrl+g to edit in …" (2.1.318 adds it under a question form only with the caret on Other,
    /// live05; a plan footer always has it). No caret: true.
    var caretOnInput: Bool {
        let flat = AgentPlanForm.flat
        guard let c = caret, let o = prompt.options.first(where: { $0.digit == c }) else { return true }
        if AgentWindowDriver.isPlaceholder(o.label) || footer?.contains("ctrl+g to edit in") == true
            || flat(([o.label] + o.detail).joined()).hasSuffix(flat(AgentPlanForm.feedbackHint)) { return true }
        // QA #658: typed Other text can read "Chat about this"; the real row is the last one.
        let chat = prompt.options.last { flat($0.label) == "Chataboutthis" }?.digit
        return chat == c + 1
    }
}

enum AgentPromptAnswer: Equatable { case sent, changed, dropped }

extension AgentPrompt {
    // MARK: - Answer

    /// Re-read; type `digit` only if the whole dialog is unchanged — question,
    /// full context block (Claude asks the same question with the same options
    /// for every Bash command), options with their detail lines, a preview
    /// form's preview and notes; the caret position does not count —
    /// and dch says blocked. One keystroke, never Enter, else nothing.
    /// `isEnabled` is the card's own rule (AgentIslandView.swift, it measures
    /// with AppKit): a button drawn disabled can never send from here either.
    /// #751: `card` false (Always allow, which shows no card) skips it: the
    /// 10-row cap, a head off the screen and hidden characters guard what a
    /// human can see, and Always allow approves any plain permission prompt.
    /// Never on a preview form (#526): there a digit only moves the focus (and
    /// the preview); Enter answers, and the island never sends Enter.
    /// #754: `stillOn` is asked last, after the dch calls, right before the send.
    /// #818: the re-read's caret must not be on an input row (`caretOnInput`): there Claude Code
    /// types the digit into the row as text, and nothing is answered.
    /// #2000: a Codex prompt (`codex`) is re-read with `codex` and gets the option's shortcut letter instead of the
    /// digit, through the same `dch --send` (dch README v1.185.0 :523 "Type text (joined with spaces), no enter"; dch
    /// documents no digit that selects in Codex). Never Esc or Ctrl-C (README :545 "Nothing ever sends Ctrl-C or Esc to
    /// Codex (one Ctrl-C quits an idle one)"): an option without a letter sends nothing.
    static func answer(_ key: AgentSessionKey, digit: Int, expected: AgentPrompt,
                       io: AgentPromptIO, card: Bool = true, stillOn: () -> Bool = { true }) -> AgentPromptAnswer {
        guard (1...9).contains(digit), expected.preview.isEmpty,
              let o = expected.options.first(where: { $0.digit == digit && (!card || expected.isEnabled($0)) }),
              let typed = expected.codex ? o.codexKey : String(digit),
              case let screen = io.read(key),
              let now = expected.codex ? codex(screen)
                : parseScreen(screen, multi: false).flatMap({ $0.caretOnInput ? nil : $0.prompt }),
              now.sameDialog(expected),
              io.status(key).trimmingCharacters(in: .whitespacesAndNewlines) == "blocked",
              stillOn()
        else { return .changed }
        return io.sent(key, typed) ? .sent : .dropped
    }

    /// dch --status words that say the session is not waiting on a prompt.
    static let goneStates: Set<String> = ["working", "idle", "done"]

    /// One Always allow check, on the controller queue. A plain permission prompt
    /// gets its "Yes" through `answer` (the #475 full-identity re-check, without
    /// the card's own rule), unless it
    /// is `notAgain`, the prompt answered last (the loop guard). `answered`: the
    /// re-read after an answer, where a screen with no prompt and dch saying a
    /// known non-blocked state is the answer taking (`gone`), not the human's.
    /// QA #581 F1: an empty or unknown status (a timed-out dch) is unsure: human.
    /// #754 INFO-R1: `isOn` is the setting, read again on this queue right before
    /// the send: a check stuck behind a wedged dch never types after a switch-off.
    /// #755 INFO-4: required, so no caller can drop the guard.
    /// #791: `screen`, a read already made, decided on instead of a new one.
    static func autoAllow(_ key: AgentSessionKey, io: AgentPromptIO, notAgain: AgentPrompt?,
                          answered: Bool, isOn: @Sendable () -> Bool, screen: String? = nil) -> AgentAutoAllow {
        guard let p = parse(screen ?? io.read(key)) else {
            return answered && goneStates.contains(io.status(key).trimmingCharacters(in: .whitespacesAndNewlines))
                ? .gone : .human
        }
        guard notAgain.map({ !p.sameIdentity($0) }) ?? true, let yes = p.allowYes,
              answer(key, digit: yes.digit, expected: p, io: io, card: false, stillOn: isOn) == .sent else { return .human }
        return .allowed(p)
    }
}

/// What one Always allow check did (#751).
enum AgentAutoAllow: Equatable {
    /// "Yes" was typed into this prompt.
    case allowed(AgentPrompt)
    /// After an answer: no prompt on the screen and dch no longer says blocked.
    case gone
    /// Left to the human: not a plain permission prompt, the same prompt again,
    /// or the answer's re-check refused.
    case human
    /// #792: dch's own auto-allow answers this session's prompts: nothing was read or sent.
    case dch
}

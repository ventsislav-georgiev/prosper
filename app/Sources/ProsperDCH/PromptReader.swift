import Foundation
import ProsperEngineKernel

// #2707 (docs/prosper-as-library.md section 2.2, DCH `PromptReader`): a blocked session's numbered prompt (Claude Code's
// permission dialog or question form, a Codex approval) and its answer, over the host's dch. The screen is parsed by
// AgentPromptParse (`AgentPrompt.card(screen:)`, the island's parse); an answer re-reads the screen and types the
// option's key only when the whole dialog is unchanged, as the island's answer does (AgentIslandPrompt.swift). Owner
// only for automatic answers (2.5): an answer a host gives by itself, with no person choosing, belongs to the session
// owner (`engine.role == .owner`); that is the host's check, never made here.

/// A session's pending prompt as a host sees it: the question, the option labels in order (option 1 first) and an id.
public struct SessionPrompt: Equatable, Sendable {
    /// The session it was read from.
    public let session: SessionRow
    /// The line above option 1 ("Do you want to proceed?"), or a question form's whole question.
    public let question: String
    /// The options' labels, option 1 first: `answer(_:option:)`'s `option` is a label's place plus one.
    public let options: [String]
    /// Changes when the prompt does: the same text for the same dialog (question, context lines, options with their
    /// detail, a preview form's lines), whatever a ticking auto-block countdown shows. Not a dch id; not stable across
    /// Prosper releases.
    public let id: String
    /// What `answer` compares the re-read with.
    package let prompt: AgentPrompt

    package init(session: SessionRow, prompt: AgentPrompt) {
        (self.session, self.prompt) = (session, prompt)
        question = prompt.question
        options = prompt.options.map(\.label)
        id = Self.id(prompt)
    }

    /// FNV-1a (64-bit) over the countdown-masked dialog, each field length-prefixed: one id per `sameDialog` identity.
    package static func id(_ prompt: AgentPrompt) -> String {
        let m = AgentPrompt.maskingCountdown(prompt)
        var fields = [m.question] + m.context + m.preview + m.notes + [m.codex ? "codex" : "claude"]
        for o in m.options { fields += [String(o.digit), o.label, o.hint ?? ""] + o.detail }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for f in fields {
            for b in Array("\(f.utf8.count):".utf8) + Array(f.utf8) { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        }
        return String(h, radix: 16)
    }
}

/// Reads and answers a session's pending prompt (docs 2.2). Reached from a started engine (`engine.promptReader`).
public struct PromptReader: Sendable {
    /// The host's dch.
    package let backend: DchBackend

    package init(backend: DchBackend) { self.backend = backend }

    /// The numbered prompt on `session`'s screen (`dch --read NAME`, plain), or nil: no prompt, no answer from dch, or
    /// a session without a screen mirror.
    public func pending(session: SessionRow) -> SessionPrompt? {
        guard let screen = read(session), case .prompt(let p) = AgentPrompt.card(screen: screen) else { return nil }
        return SessionPrompt(session: session, prompt: p)
    }

    /// Answers `prompt` with option `option` (1 for its first label) and says whether it did. The island's rule: the
    /// screen is read again and the option's key (its digit; a Codex prompt's letter) is typed, no Enter, only when the
    /// re-read is the same dialog, its caret is not on a row that takes typed text, and dch says the session is blocked.
    /// Refused as well, as the island's card refuses them: a preview form (a digit there only moves the focus), a plan
    /// approval ("Ready to code?": every option, its "No…" ones included, as the card answers none; the human answers it
    /// in Claude Code), any prompt with a plan-only row (AgentPlanPrompt.row == .no: "No, keep planning", "Tell Claude
    /// what to change", "No, refine with Ultraplan…"), so a plan whose head scrolled off and whose approve rows were
    /// renamed is refused too (#2713; an ordinary "No" / "No, and tell Claude what to do differently" is not such a
    /// row), "Chat about this", a Codex option without a letter, and, unless it is a "No…" option, a mode
    /// change or a prompt with hidden characters or a head scrolled off the screen. A refusal before the re-read runs no
    /// dch at all. False: nothing was typed (or dch said the input was dropped).
    public func answer(_ prompt: SessionPrompt, option: Int) -> Bool {
        let expected = prompt.prompt
        guard (1...9).contains(option), expected.preview.isEmpty, !AgentPlanPrompt.isPlan(expected),
              !expected.options.contains(where: { AgentPlanPrompt.row($0) == .no }),
              let o = expected.options.first(where: { $0.digit == option }), Self.allowed(o, in: expected),
              let typed = expected.codex ? o.codexKey : String(option),
              let screen = read(prompt.session),
              let now = expected.codex ? AgentPrompt.codex(screen)
                : AgentPrompt.parseScreen(screen, multi: false).flatMap({ $0.caretOnInput ? nil : $0.prompt }),
              now.sameDialog(expected),
              backend.status(key(prompt.session))?.trimmingCharacters(in: .whitespacesAndNewlines) == "blocked"
        else { return false }
        return backend.send(key(prompt.session), text: typed)
    }

    /// The card's per-option rule that needs no layout (AgentIslandView's isEnabled, its measured caps left out): never
    /// "Chat about this"; a "No…" option always; any other only when it is no mode change and the prompt shows no
    /// hidden character and has its head on screen.
    package static func allowed(_ o: AgentPromptOption, in p: AgentPrompt) -> Bool {
        guard o.label.filter({ !$0.isWhitespace }) != "Chataboutthis" else { return false }
        return o.style(first: false) == .deny || !(o.isModeChange || p.hasHiddenCharacters || !p.topFound)
    }

    private func key(_ session: SessionRow) -> AgentSessionKey { AgentSessionKey(dir: session.dir, name: session.name) }

    /// The plain screen, nil when dch gave none (no answer, or no mirror: exit 3).
    private func read(_ session: SessionRow) -> String? {
        guard let r = backend.read(key(session), ansi: false, cursor: false), !r.noMirror else { return nil }
        return String(decoding: r.screen, as: UTF8.self)
    }
}

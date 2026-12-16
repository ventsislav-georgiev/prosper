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

struct AgentPromptOption: Hashable {
    /// 1-9: the one key a click sends.
    let digit: Int
    let label: String
    /// A key hint the option carries, "esc" from "(esc)". Shown, never sent; #2000: a Codex option's letter,
    /// "y" from "(y)", is what `answer` types (`codexKey`).
    let hint: String?
    /// The option's other lines, trimmed: a wrapped label's continuation or an
    /// AskUserQuestion description (not told apart). Part of the compared
    /// identity, shown dim under the label.
    var detail: [String] = []

    enum Style { case accent, deny, plain }

    /// #2000: a Codex option's shortcut letter, "y" from "(y)" (its `hint`); nil for "(esc)" (never sent).
    var codexKey: String? {
        guard let h = hint, h.count == 1, let c = h.first, c.isASCII, c.isLowercase else { return nil }
        return h
    }

    /// First option = accent, a "No…" option = deny (deny wins).
    func style(first: Bool) -> Style {
        if label == "No" || label.hasPrefix("No,") || label.hasPrefix("No ") { return .deny }
        return first ? .accent : .plain
    }

    /// Switches the session's permission mode (OQ-45): "Yes, and switch to auto
    /// mode …" / "… accept edits …", a plan-approval exit ("Yes, and use auto
    /// mode", "Yes, auto-accept edits", "Yes, manually approve edits", "Yes, clear
    /// context …"), or an option on "(shift+tab)", Claude Code's mode-cycle key
    /// ("Yes, allow all edits during this session"). Never one-click on the
    /// island. A "don't ask again" rule is not a mode change. Matched on label plus
    /// detail with all whitespace removed: a narrow dialog wraps anywhere, even
    /// inside a word ("Yes, and switch to" / "accept edits", "auto-" / "accept").
    /// One exception (QA #331 L1): "Yes, and always allow access to <dir> …" is
    /// never a mode change, even on "(shift+tab)" or the shift+tab hint. Claude
    /// Code appends the cycle key to every file-dialog yes-session row, but draws
    /// this wording only when acceptEdits is not offered, so the row only adds a
    /// directory: a rule, one click (OQ-45 b). Only a single-clause row: no
    /// "; Yes," anywhere (Claude Code joins a combined row's clauses with "; ")
    /// and no mode clause (a mode prefix, "accept edits", "allow all edits",
    /// "auto mode") anywhere either. A dir-first row that loses the exemption
    /// this way is a mode change whatever its second clause says, with or
    /// without the cycle key (QA #377 W3: every combined row stays off). A
    /// folder name holding one of them turns the row off: fails safe.
    var isModeChange: Bool {
        let text = ([label] + detail).joined().filter { !$0.isWhitespace }
        if text.hasPrefix(Self.dirRulePrefix) {
            return text.contains(";Yes,") || Self.modeClauses.contains(where: text.contains)
        }
        if hint == "shift+tab" { return true }
        return text.contains("(shift+tab)") || Self.modePrefixes.contains { text.hasPrefix($0) }
    }

    private static let modePrefixes = [
        "Yes, and switch to", "Yes, and use auto mode", "Yes, auto-accept edits",
        "Yes, manually approve edits", "Yes, clear context",
    ].map { $0.filter { !$0.isWhitespace } }
    private static let dirRulePrefix = "Yes, and always allow access to".filter { !$0.isWhitespace }
    private static let modeClauses = modePrefixes
        + ["accept edits", "allow all edits", "auto mode"].map { $0.filter { !$0.isWhitespace } }
}

struct AgentPrompt: Hashable {
    /// The line right above option 1: "Do you want to proceed?", the question
    /// text. An AskUserQuestion's whole question instead: every line under its
    /// header-chip line, trimmed and joined with single spaces (#526).
    let question: String
    /// Every line between the dialog's top rule and the question, untruncated:
    /// title, description, command or diff (dashed frames left out), a Bash
    /// dialog's reason line. The click guard compares all of it (a long command
    /// can differ in its head). Blank
    /// lines are dropped except inside a command (between two lines at column 2
    /// or more), where they are kept as "" (a heredoc body can depend on one).
    let context: [String]
    let options: [AgentPromptOption]
    /// #526: Claude Code's preview form (an AskUserQuestion whose options carry
    /// previews) draws the focused option's preview in a box right of the
    /// options, on the same screen rows. The box's lines, frame and its "│ "
    /// padding off; empty for every other dialog. Compared and hidden-checked.
    var preview: [String] = []
    /// The preview form's "Notes:" lines under the box: the hint or typed notes.
    var notes: [String] = []
    /// False when the context walk ran off the screen top: every Claude Code
    /// dialog and question form has a top rule, so not seeing it means the head
    /// may be above the screen. Only a "No…" option answers such a dialog.
    var topFound = true
    /// QA #581 INFO-6: a text line sits right on top of the question at its column, so the question
    /// may have wrapped and `question` is only its tail. Always allow (`allowYes`) leaves it to the human.
    var questionWrapped = false
    /// #2000: parsed by `codex`: `answer` types the option's `codexKey`, never the digit.
    var codex = false

    /// Any hidden or reordering character anywhere the card shows (Trojan
    /// Source), or (#1251) a base with more than `maxMarks` combining
    /// marks: only a "No…" option answers such a dialog.
    var hasHiddenCharacters: Bool {
        ([question] + context + preview + notes + options.flatMap { [$0.label] + $0.detail })
            .contains { field in
                var marks = 0
                return field.unicodeScalars.contains(where: Self.isHidden)
                    || field.unicodeScalars.contains { Self.pastMarkCap($0, &marks) }
            }
    }

    /// #1251: the marks one base may carry and still be drawn as it is: OutsideText's one number, three (R1251-s1a),
    /// counted per base (each consonant of a conjunct is its own base); the card shows the further ones escaped, after
    /// the character.
    static let maxMarks = OutsideText.maxMarks

    /// #1251 B1251-2: the one rule of both `hasHiddenCharacters` and `visible`: `marks` counts the marks on the current
    /// base and starts again at every scalar that is not a mark; true for a mark past `maxMarks`.
    static func pastMarkCap(_ u: Unicode.Scalar, _ marks: inout Int) -> Bool {
        marks = isMark(u) ? marks + 1 : 0
        return marks > maxMarks
    }

    /// #1251: a nonspacing or enclosing mark (Mn, Me): what stacks on one character.
    static func isMark(_ u: Unicode.Scalar) -> Bool {
        let c = u.properties.generalCategory
        return c == .nonspacingMark || c == .enclosingMark
    }

    /// What the card renders literally: every printable character, wide glyphs
    /// (CJK, emoji), combining marks, the variation selectors U+FE00-FE0F (an
    /// emoji's U+FE0F stays approvable). Escaped as ⟨U+XXXX⟩, by Unicode property
    /// rather than a hand list: every Default_Ignorable_Code_Point (zero-width
    /// and joiners, ZWJ too so a ZWJ emoji shows split, bidi marks, Hangul
    /// fillers, tag characters, U+034F, unassigned ones like U+2065) and every
    /// control, format, line or paragraph separator (C0/C1 with tab and CR,
    /// U+2028/2029, which break a one-line row and cut what follows; U+FFF9-FFFB,
    /// U+1D173-1D17A). Display only: the compared identity stays the raw text.
    static func isHidden(_ u: Unicode.Scalar) -> Bool {
        let p = u.properties
        if p.isDefaultIgnorableCodePoint, !(0xFE00...0xFE0F).contains(u.value) { return true }
        switch p.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// `s` with every hidden character escaped as ⟨U+202E⟩, and (#1251) each
    /// base's marks past `maxMarks` escaped the same way, after its character, in order.
    static func visible(_ s: String) -> String {
        // plain text (no hidden scalar, no mark) is returned as it is, unscanned by Character
        guard s.unicodeScalars.contains(where: { isHidden($0) || isMark($0) }) else { return s }
        let token = { (u: Unicode.Scalar) in "⟨U+\(String(format: "%04X", u.value))⟩" }
        var out = ""
        for ch in s {
            var marks = 0, after = ""
            for u in ch.unicodeScalars {
                // a token inside the character would split a conjunct and hang its later scalars on the bracket
                if pastMarkCap(u, &marks) { after += token(u); continue }
                if isHidden(u) { out += token(u) } else { out.unicodeScalars.append(u) }
            }
            out += after
        }
        return out
    }

    /// Context rows the card shows (measured rows, after wrapping); also the
    /// screen lines a context-only card takes (`tail`).
    static let maxContext = 10
    /// Non-option lines allowed between two options (descriptions, a rule).
    static let maxGap = 4
}

/// What a blocked row shows under it.
enum AgentCard: Equatable {
    case prompt(AgentPrompt)
    /// Blocked with no numbered options (codex beyond its approvals (#2000), cursor, opencode, multi-select):
    /// the screen's last lines and Jump only — no guessed keys.
    case context([String])
    /// A click found a different prompt (or none) and sent nothing.
    case changed
}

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

/// #798: a prompt as the Agents window drives it: the parse, plus where its caret is
/// and, on a multi-select form, which boxes are ticked. Neither is in the prompt's
/// identity (`sameDialog`), so the island's compare is unchanged.
struct AgentPromptScreen: Equatable {
    var prompt: AgentPrompt
    /// The option the "❯" caret is on; nil when it is on a multi-select's Submit row.
    var caret: Int?
    /// A multi-select form: the ticked state of each box option, options 1… in order.
    var checked: [Bool]?
    /// #802: the dialog's footer line, trimmed ("ctrl+g to edit in … · <plan file>"); nil when none.
    var footer: String? = nil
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
    // MARK: - Parse

    static func card(screen: String) -> AgentCard {
        (parse(screen) ?? codex(screen)).map(AgentCard.prompt) ?? .context(tail(screen))
    }

    /// A numbered prompt, or nil. Rules: the bottom-most option line, walked up
    /// through 1 with consecutive digits (at most `maxGap` other lines between
    /// two options); at least two options; exactly one carries Claude's "❯"
    /// caret (ordinary numbered output never does); no checkboxes (a digit there
    /// toggles, it does not answer); a non-blank question line above option 1.
    /// Every non-blank, non-rule line below an option, up to the next option (or,
    /// after the last one, the first blank or rule line), is that option's detail.
    /// The dialog must be the last thing on the screen (a static copy printed
    /// above a shell prompt is not a live dialog): below the last option and its
    /// detail only blank lines, rules and, last, one footer line ("Esc to
    /// cancel …"), then at most Claude Code's session-title rule (`isTitleRule`);
    /// a last option with detail lines needs that rule or footer
    /// under it (else the detail could be a shell prompt). A preview form
    /// (`splitPreview`) is parsed on its left column; it ends in a rule, an
    /// unnumbered "Chat about this" and its own footer (`isPreviewFooter`).
    static func parse(_ screen: String) -> AgentPrompt? { parseScreen(screen, multi: false)?.prompt }

    /// #798: `parse` with the caret, or else a multi-select form: options 1…n are boxes
    /// ("[ ] Red", "[✔] Red", "☐ Red"), labels without the box; then at most the form's
    /// own unboxed tail ("Chat about this"); a "Submit" row (a "❯ Submit" when focused)
    /// as the last box option's last line. Every other rule of `parse` holds.
    static func screen(_ screen: String) -> AgentPromptScreen? {
        parseScreen(screen, multi: false) ?? parseScreen(screen, multi: true)
    }

    private static func parseScreen(_ screen: String, multi: Bool) -> AgentPromptScreen? {
        let raw = screen.split(separator: "\n", omittingEmptySubsequences: false)
        // QA #370 F1, QA #377 R1: a "N. … ┌──┐" row that is no box top
        // (scrollback, a command, an option label) is parsed as before #526,
        // rows unchanged, when the split fails. A box that splits cleanly but
        // fails the preview parse is retried once, rows unchanged, only when
        // its top sits above the dialog's top rule (a whole box in scrollback,
        // QA #382 G1-a): one inside the dialog is a preview form with a broken
        // tail (Notes and "Chat about this" gone), never a card.
        if !multi, let t = previewTop(raw), let s = splitPreview(raw, t) {
            return parse(s.left, form: (s.preview, s.notes), multi: false)
                ?? parse(raw, form: nil, boxTop: t.row, multi: false)
        }
        return parse(raw, form: nil, multi: multi)
    }

    /// `parse` on screen rows; `form` is a split preview form's box lines and
    /// notes, its rows `raw` already cut to the left column. `boxTop`: nil
    /// unless the dialog's top rule is seen below that row.
    private static func parse(_ raw: [Substring], form: (preview: [String], notes: [String])?,
                              boxTop: Int? = nil, multi: Bool) -> AgentPromptScreen? {
        let lines = unframe(raw)
        guard let last = lines.lastIndex(where: { option($0) != nil }) else { return nil }
        var found: [(digit: Int, label: String, caret: Bool, detail: [String])] = []
        // Lines below the option the walk reaches next: the last option's tail first.
        var below = Array(lines[(last + 1)...].prefix(while: { !isBlankOrRule($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) })
        var after = lines[(last + 1 + below.count)...].filter { !isBlank($0) }
        // Frame widths, below: a rule's raw extent and the widest rule on the screen.
        let extent = { (r: Substring) in r.reversed().drop(while: \.isWhitespace).count }
        let width = max(raw.indices.filter { isRule(lines[$0]) }.map { extent(raw[$0]) }.max() ?? 0, minFrame)
        // #574: the session-title rule Claude Code draws under a dialog is the
        // last line; taken off only right under the footer, so the footer is
        // still the dialog's last line and nothing may follow the title rule.
        if after.count >= 2, isTitleRule(after[after.count - 1], width: width),
           isFooter(after[after.count - 2]) || isPreviewFooter(after[after.count - 2]) {
            after.removeLast()
        }
        if form == nil {
            guard after.dropLast().allSatisfy(isRule),
                  after.last.map({ isRule($0) || isFooter($0) }) ?? below.isEmpty else { return nil }
        } else {
            guard after.count >= 2, after.dropLast(2).allSatisfy(isRule),
                  after[after.count - 2].trimmingCharacters(in: .whitespaces) == "Chat about this",
                  isPreviewFooter(after[after.count - 1]) else { return nil }
        }
        var i = last, gap = 0
        while i >= 0, found.last?.digit != 1 {
            if let o = option(lines[i]) {
                guard o.digit == (found.last?.digit ?? o.digit + 1) - 1 else { return nil }
                found.append((o.digit, o.label, o.caret, below))
                below = []
                gap = 0
            } else {
                gap += 1
                if gap > maxGap { return nil }
                if !isBlankOrRule(lines[i]) { below.insert(lines[i].trimmingCharacters(in: .whitespaces), at: 0) }
            }
            i -= 1
        }
        guard found.last?.digit == 1, found.count >= 2 else { return nil }
        var checked: [Bool]?
        if multi {
            // #798: boxes first (at least two), then only unboxed options; the Submit row.
            found.reverse()
            let n = found.prefix(while: { isCheckbox($0.label) }).count
            guard n >= 2, !found[n...].contains(where: { isCheckbox($0.label) }),
                  let submit = found[n - 1].detail.last, let focused = submitRow(submit) else { return nil }
            found[n - 1].detail.removeLast()
            let boxes = found[..<n].map { checkbox($0.label) }
            guard !boxes.contains(where: { $0 == nil }),
                  found.filter(\.caret).count == (focused ? 0 : 1) else { return nil }
            for k in 0..<n { found[k].label = boxes[k]!.label }
            checked = boxes.map { $0!.ticked }
            found.reverse()
        } else {
            guard found.filter(\.caret).count == 1, !found.contains(where: { isCheckbox($0.label) }) else { return nil }
        }
        let caret = found.first(where: \.caret)?.digit
        // i is now the line above option 1.
        // A frame: Claude Code draws its frames (top rule, dashed command or diff
        // frame, 1.x box) at screen column 0 or 1, everything they frame from
        // column 2, and full screen width. So a rule further in (a heredoc,
        // printed output) or a short one (an autowrap tail, a CR overprint) is
        // the dialog's own text. Columns count on the raw line, box bars
        // included. Width: the rule's raw extent (where it ends) against the
        // widest rule anywhere on the screen, any column (the top frame is the
        // screen width; any other rule can only widen it, which fails safe);
        // `frameSlack` cells short still count. The whole screen, not only above
        // option 1 (QA #310 F1): an Ask form whose top rule scrolled off still
        // has its full-width rule above "Chat about this", so a short rule in
        // its question is never the widest. Not the widest line: screen lines in
        // the fixtures run past their frames. (`extent`, `width`: above.)
        // #802: Claude Code 2.1.318 draws the plan approval's top rule at column 2; a rule there
        // is a frame only with the plan title as the first line under it (its inner rules stay
        // text: the flat plan compare drops them).
        func isFrame(_ k: Int) -> Bool {
            guard isRule(lines[k]), extent(raw[k]) + frameSlack >= width else { return false }
            let lead = raw[k].prefix(while: { $0.isWhitespace || $0 == "│" }).count
            return lead <= 1 || (lead == 2 && lines[(k + 1)...].first(where: { !isBlank($0) })?
                .trimmingCharacters(in: .whitespaces) == "Ready to code?")
        }
        while i >= 0, isBlank(lines[i]) || isFrame(i) { i -= 1 }
        guard i >= 0 else { return nil }
        var question = lines[i].trimmingCharacters(in: .whitespaces)
        let spaces = { (s: String) in s.prefix(while: { $0 == " " }).count }
        let wrapped = i > 0 && !isBlankOrRule(lines[i - 1]) && spaces(lines[i - 1]) == spaces(lines[i])
        var context: [String] = []
        var j = i - 1
        // Up to the dialog's top: the first solid frame (top rule, 1.x box
        // corner) with a non-blank line under it. Dashed frames ("╌": Claude
        // Code's command, diff and file-content frames) are inner frames, passed
        // and not kept. Claude Code 2.1.309 draws "This command requires
        // approval" under a Bash dialog's lower dashed frame, so stopping at the
        // first frame of any kind kept only that line: no command shown, none
        // compared (QA #310 F0). Everything from the top rule down (title, tip,
        // description, command rows with their gutter, a Write's path and
        // content, the reason line) is the dialog, so all of it is compared.
        // QA #297 LOW-1, QA #310 F2 and LOW (a): a solid frame ends the walk only where it opens the
        // dialog: no dashed frame left open under it (a command's own rule), its first line text at most
        // one column in from it (not a rule: a description that is one; not a wrapped command row), and
        // a chip line on a question form (a rule in the question). Any other one is the dialog's text,
        // kept, and the walk goes on; run off the screen top, the first one is the top, as before.
        let askForm = form != nil || found.contains { $0.label == "Chat about this" }
        var dashed = 0, first: (row: Int, kept: Int)?
        while j >= 0 {
            if isFrame(j), isDashed(lines[j]) {
                dashed += 1
            } else if isFrame(j), context.contains(where: { !isBlank($0) }) {
                let head = lines[(j + 1)...].first { !isBlank($0) } ?? ""
                if dashed % 2 == 0, !isRule(head), spaces(head) <= spaces(lines[j]) + 1,
                   !askForm || isChipLine(head) { break }
                if first == nil { first = (j, context.count) }
                context.insert(lines[j], at: 0)
            } else if !isFrame(j) {
                context.insert(lines[j], at: 0)
            }
            j -= 1
        }
        if j < 0, let first { (j, context) = (first.row, Array(context.suffix(first.kept))) }
        // j is the top rule's row, -1 when off the screen (that fails too).
        if let boxTop, j <= boxTop { return nil }
        // #526: an AskUserQuestion's question wraps over several lines under its
        // header-chip line; all of them are the question, joined. The chip line
        // and anything above it stay context. Other dialogs: the last line only.
        // The chip line is the first non-blank line under the top rule (QA #370
        // F4: a Write dialog's " ✔notes.txt" path line further down is not).
        // A multi-line question sits in Claude Code's gutter, "│ " at column 0
        // on every row (#574): off when every row has it.
        if j >= 0, let c = context.firstIndex(where: { !isBlank($0) }), isChipLine(context[c]) {
            var block = (context[(c + 1)...] + [lines[i]]).filter { !isBlank($0) }
            let gutterless = block.map { s -> String? in
                guard s.first == "│", s.dropFirst().first.map(\.isWhitespace) ?? true else { return nil }
                return String(s.dropFirst())
            }
            if !gutterless.contains(nil) { block = gutterless.compactMap { $0 } }
            question = block.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                .joined(separator: " ")
            context = Array(context[...c])
        }
        // Blank lines: kept inside a command (both neighbours at column 2 or
        // more: command, diff and box content), dropped between the dialog's
        // own sections (header, description, question at column 0 or 1).
        let indent = { (s: String) in s.prefix(while: { $0 == " " }).count }
        let kept = context.indices.compactMap { k -> String? in
            guard isBlank(context[k]) else { return context[k] }
            guard let up = context[..<k].last(where: { !isBlank($0) }),
                  let down = context[(k + 1)...].first(where: { !isBlank($0) }),
                  indent(up) >= 2, indent(down) >= 2 else { return nil }
            return ""
        }
        let prompt = AgentPrompt(
            question: question, context: dedent(kept),
            options: found.reversed().map { o in
                let (label, hint) = splitHint(o.label)
                return AgentPromptOption(digit: o.digit, label: label, hint: hint, detail: o.detail)
            },
            preview: form?.preview ?? [], notes: form?.notes ?? [],
            // Off the screen top: the dialog's own top rule is not on screen.
            topFound: j >= 0, questionWrapped: wrapped)
        let footer = form == nil ? after.last.flatMap { isFooter($0) ? $0.trimmingCharacters(in: .whitespaces) : nil } : nil
        return AgentPromptScreen(prompt: prompt, caret: caret, checked: checked, footer: footer)
    }

    /// #798: a multi-select's Submit row, trimmed: "Submit" (false) or "❯ Submit" (focused, true).
    static func submitRow(_ line: String) -> Bool? {
        if line == "Submit" { return false }
        guard line.first == "❯", line.dropFirst().drop(while: \.isWhitespace) == "Submit" else { return nil }
        return true
    }

    /// #798: "[ ] Red" -> ("Red", false), "[✔] Red" / "[x] Red" / "☒ Red" -> ("Red", true). nil for
    /// any other box (an unknown mark fails the parse) or no label after it.
    static func checkbox(_ label: String) -> (label: String, ticked: Bool)? {
        let c = Array(label)
        let (ticked, rest): (Bool?, ArraySlice<Character>)
        if c.count >= 3, c[0] == "[", c[2] == "]" {
            ticked = c[1] == " " ? false : "✔✓xX×".contains(c[1]) ? true : nil
            rest = c[3...]
        } else if let f = c.first, "☐☑☒".contains(f) {
            ticked = f != "☐"
            rest = c[1...]
        } else { return nil }
        guard let ticked, rest.first == " " else { return nil }
        let l = String(rest).trimmingCharacters(in: .whitespaces)
        return l.isEmpty ? nil : (l, ticked)
    }

    /// The last `maxContext` non-blank, non-rule lines.
    static func tail(_ screen: String) -> [String] {
        let lines = unframe(screen.split(separator: "\n", omittingEmptySubsequences: false))
        return dedent(Array(lines.filter { !isBlankOrRule($0) }.suffix(maxContext)))
    }

    // MARK: - Codex (#2000)

    /// #2000: Codex 0.167's approval overlay (strings of openai/codex rust-v0.167.2, as in dch v1.185.0
    /// tests/detect_codex_test.py), or nil. The last non-blank line is exactly `codexFooter`; above it, after blanks,
    /// options 1…n (n ≥ 2) on consecutive lines, exactly one on Codex's "›" caret, each ending in its shortcut
    /// ("(y)", a lowercase letter: `codexKey`) or "(esc)"; above them, up to the nearest `isCodexTitle` line (the
    /// question), the overlay's own lines (reason, command, destination) are the context, edge blanks off. A title
    /// line anywhere above that one (a command row reading like a title would hide the real head) fails, as does
    /// everything else: the MCP form, request_user_input, trust, hooks and resume dialogs (no shortcuts, other
    /// footers) and a cross-thread approval (its footer adds "or o to open thread") stay the context card.
    static func codex(_ screen: String) -> AgentPrompt? {
        guard screen.contains(codexFooter) else { return nil }   // every other screen: one scan, no split
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map { trimmedEnd(String($0)) }
        guard var k = lines.lastIndex(where: { !isBlank($0) }),
              lines[k].trimmingCharacters(in: .whitespaces) == codexFooter else { return nil }
        k -= 1
        while k >= 0, isBlank(lines[k]) { k -= 1 }
        var options: [AgentPromptOption] = [], carets = 0
        while k >= 0, let o = option(lines[k], mark: "›") {
            let c = Array(o.label)
            // " (y)": the shortcut, split off like splitHint's "(esc)" (which splitHint leaves to a letter).
            let letter = c.count > 4 && c[c.count - 4] == " " && c[c.count - 3] == "(" && c[c.count - 1] == ")"
                && c[c.count - 2].isASCII && c[c.count - 2].isLowercase
            let (label, hint) = letter ? (String(c.dropLast(4)), String(c[c.count - 2])) : splitHint(o.label)
            guard hint == "esc" || letter, !label.isEmpty else { return nil }
            options.insert(AgentPromptOption(digit: o.digit, label: label, hint: hint), at: 0)
            if o.caret { carets += 1 }
            k -= 1
        }
        guard options.count >= 2, carets == 1, options.map(\.digit) == Array(1...options.count), k >= 0,
              let title = lines[...k].lastIndex(where: isCodexTitle),
              !lines[..<title].contains(where: isCodexTitle) else { return nil }
        var body = Array(lines[(title + 1)..<(k + 1)])
        while body.first.map(isBlank) == true { body.removeFirst() }
        while body.last.map(isBlank) == true { body.removeLast() }
        return AgentPrompt(question: lines[title].trimmingCharacters(in: .whitespaces), context: dedent(body),
                           options: options, codex: true)
    }

    /// #2000: Codex 0.167's approval footer (dch README v1.185.0 :753: "a line starting 'Press enter to confirm or esc
    /// to cancel'"); exact here: the cross-thread variant fails to the context card.
    static let codexFooter = "Press enter to confirm or esc to cancel"

    /// #2000: the approval titles of the dch samples (exec, apply_patch, network). Any other overlay: context card.
    static func isCodexTitle(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t == "Would you like to run the following command?" || t == "Would you like to make the following edits?"
            || (t.hasPrefix("Do you want to approve network access to \"") && t.hasSuffix("\"?"))
    }

    // MARK: - Preview form (#526)

    // Claude Code 2.1.309 draws an AskUserQuestion whose options carry previews
    // as two columns: the options (30 cells, no descriptions) and, 4 cells
    // right, the focused option's preview in a box ("┌─┐", "│ … │", "└─┘",
    // "├ ✂ N lines hidden ┤" when cut) whose top-left corner sits on option 1's
    // row, then "Notes: …" one row under the box. Every row from the box top
    // down to the next full rule is cut at the corner's cell column.

    /// The preview box's top: the bottom-most option row holding a "┌─…─┐" rule
    /// to its end, after a space. Its row and the corner's cell column.
    static func previewTop(_ raw: [Substring]) -> (row: Int, col: Int)? {
        for k in raw.indices.reversed() {
            let r = raw[k]
            guard let q = r.firstIndex(of: "┌"), q > r.startIndex, r[r.index(before: q)] == " ",
                  option(String(r[..<q])) != nil else { continue }
            let box = trimmedEnd(String(r[q...]))
            guard isRule(box), box.last == "┐" else { continue }
            return (k, r[..<q].reduce(0) { $0 + cells($1) })
        }
        return nil
    }

    /// The screen with every row from the box top down cut to its left column,
    /// the box's lines and the notes. nil when the box is not one: a row with
    /// no frame at the corner's column, a glyph across it, no bottom, nothing in it.
    static func splitPreview(_ raw: [Substring], _ top: (row: Int, col: Int))
        -> (left: [Substring], preview: [String], notes: [String])? {
        var left = raw, preview: [String] = [], notes: [String] = [], k = top.row, closed = false
        while k < raw.count, !closed {
            guard let (l, r) = cut(raw[k], at: top.col) else { return nil }
            let box = trimmedEnd(String(r))
            switch (k == top.row, box.first, box.last) {
            case (true, "┌"?, "┐"?): break  // checked by previewTop
            case (false, "│"?, "│"?) where box.count >= 2:
                var s = String(box.dropFirst().dropLast())
                if s.first == " " { s.removeFirst() }
                preview.append(trimmedEnd(s))
            case (false, "├"?, "┤"?):  // "✂ N lines hidden", its padding and rule off (QA #370 F3)
                preview.append(box.dropFirst().dropLast().trimmingCharacters(in: CharacterSet(charactersIn: " ─")))
            case (false, "└"?, "┘"?) where isRule(box): closed = true
            default: return nil
            }
            left[k] = l
            k += 1
        }
        guard closed, !preview.isEmpty else { return nil }
        // Under the box, up to the rule above "Chat about this": the notes.
        while k < raw.count, !isRule(String(raw[k])) {
            guard let (l, r) = cut(raw[k], at: top.col) else { return nil }
            let n = r.trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { notes.append(n) }
            left[k] = l
            k += 1
        }
        return (left, preview, notes)
    }

    /// `row` cut at cell column `col`; nil when a wide glyph straddles it, text
    /// runs into it (the left part must end in a blank), or the left part holds
    /// a box-drawing character (QA #370 F2: a wide glyph `cells` under-counts by
    /// 2 or more lands the cut inside the box, past its "│ ").
    static func cut(_ row: Substring, at col: Int) -> (Substring, Substring)? {
        var n = 0, i = row.startIndex
        while i < row.endIndex, n < col { n += cells(row[i]); i = row.index(after: i) }
        let (l, r) = (row[..<i], row[i...])
        guard n <= col, r.allSatisfy(\.isWhitespace) || l.isEmpty || l.last == " ",
              !l.unicodeScalars.contains(where: { (0x2500...0x257F).contains($0.value) }) else { return nil }
        return (l, r)
    }

    /// Terminal cells of one glyph: 2 for emoji presentation and East Asian wide
    /// (ideographs, Hangul, kana, Yi, fullwidth forms), else 1.
    /// ponytail: a hand-listed East Asian Width; a miss lands the cut off the
    /// frame, where `cut` rejects the row, so the parse fails to the context
    /// card (fails safe).
    static func cells(_ c: Character) -> Int {
        let s = c.unicodeScalars
        guard let u = s.first else { return 1 }
        if u.properties.isIdeographic || s.contains(where: { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }) {
            return 2
        }
        switch u.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0xA000...0xA4CF, 0xA960...0xA97F,
             0xAC00...0xD7A3, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F200: return 2
        default: return 1
        }
    }

    /// The preview form's footer, 66 characters for one question (over
    /// `isFooter`'s 64): "Enter to select · ↑/↓ to navigate · n to add notes
    /// · Esc to cancel", with "tab to switch questions" or "ctrl+g to edit in …"
    /// before the last part when they apply.
    static func isPreviewFooter(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces).lowercased()
        return t.hasPrefix("enter to select · ") && t.contains(" · n to add notes · ") && t.hasSuffix(" · esc to cancel")
    }

    /// A frame rule may end this many cells before the widest rule on the
    /// screen. Every fixture and QA probe frame ends at the same column
    /// (top rule 90 at column 0, dashed frames 89 at column 1; 48 in the narrow
    /// fixtures); 2 leaves one cell for a frame drawn one short. A
    /// width-disagreement autowrap tail is at most ~40 cells on a 90-cell screen.
    static let frameSlack = 2

    /// QA #310 F1 residual: the frame width never drops under this, so on a screen with no
    /// full-width rule at all a short rule is never the frame. The narrowest live dialog seen is 30
    /// cells (QA #325 run-6); a screen narrower has no frame: deny-only, fails safe.
    /// shortcut: a constant, not the pty width; read the width from dch if a narrower pane is ever real.
    static let minFrame = 30

    /// "  ❯ 2. Yes, and …" -> (2, "Yes, and …", caret). Single digit 1-9 only.
    /// #2000: `mark` "›" (U+203A) for Codex (`codex`); Claude's parse only ever passes "❯".
    static func option(_ line: String, mark: Character = "❯") -> (digit: Int, label: String, caret: Bool)? {
        var s = Substring(line).drop(while: \.isWhitespace)
        var caret = false
        if s.first == mark { caret = true; s = s.dropFirst().drop(while: \.isWhitespace) }
        guard let d = s.first, d.isASCII, let digit = d.wholeNumberValue, digit >= 1,
              s.dropFirst().first == "." else { return nil }
        let rest = s.dropFirst(2)
        guard rest.first?.isWhitespace == true else { return nil }
        let label = rest.trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : (digit, label, caret)
    }

    /// Screen lines without an old-style box frame ("│ … │") or trailing blanks;
    /// leading indent stays for the context block. A line loses its bars only
    /// when it is a box row: its left bar sits at the column (0 or 1) of a box
    /// corner rule ("╭──╮", "╰──╯") on the screen and it ends in a right bar.
    /// Any other "│" (a command that starts or ends with one) is text.
    static func unframe(_ raw: [Substring]) -> [String] {
        let edges = Set(raw.compactMap { r -> Int? in
            let col = r.prefix(while: \.isWhitespace).count
            guard col <= 1, let c = r.dropFirst(col).first, "╭╰┌└".contains(c), isRule(String(r)) else { return nil }
            return col
        })
        return raw.map { r in
            var s = trimmedEnd(String(r))
            let col = s.prefix(while: { $0 == " " }).count
            if edges.contains(col), s.dropFirst(col).first == "│", s.count > col + 1, s.last == "│" {
                s = trimmedEnd(String(s.dropFirst(col + 1).dropLast()))
                if s.first == " " { s.removeFirst() }
            }
            return s
        }
    }

    /// Trailing blanks off; a hidden one (CR, a line separator, tab) stays, so
    /// the card shows it and goes deny-only.
    private static func trimmedEnd(_ s: String) -> String {
        var s = s
        while let c = s.last, c.isWhitespace, !c.unicodeScalars.contains(where: isHidden) { s.removeLast() }
        return s
    }

    static func isRule(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && t.allSatisfy { "─━═╌┄╭╮╰╯┌┐└┘".contains($0) }
    }

    /// #574: Claude Code's session-title rule, drawn under a dialog while the
    /// input box is hidden (2.1.309 components WZ/Bv): "─" × n, " <title> ",
    /// one "─", from column 0 across the screen's full width (`frameSlack`,
    /// `width`: the widest rule; title in cells). A title long enough to leave
    /// no leading "─" does not match: the parse fails to the context card.
    static func isTitleRule(_ line: String, width: Int) -> Bool {
        guard line.first == "─", line.hasSuffix(" ─") else { return false }
        let label = line.drop(while: { $0 == "─" }).dropLast(2)
        return label.first == " " && !isBlank(String(label))
            && line.reduce(0) { $0 + cells($1) } + frameSlack >= width
    }

    /// A dashed rule ("╌╌╌"): an inner frame, never the dialog's top.
    static func isDashed(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && t.allSatisfy { "╌┄".contains($0) }
    }

    /// An AskUserQuestion header-chip line at column 0 or 1: " ☐ Color", or
    /// the multi-question tab strip "←  ☐ Color  ☐ Size  ✔ Submit  →".
    static func isChipLine(_ line: String) -> Bool {
        let col = line.prefix(while: { $0 == " " }).count, chips = "☐☒✔"
        guard col <= 1, let c = line.dropFirst(col).first else { return false }
        return chips.contains(c) || (c == "←" && line.contains(where: { chips.contains($0) }))
    }

    static func isBlank(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).isEmpty }

    static func isBlankOrRule(_ line: String) -> Bool { isBlank(line) || isRule(line) }

    /// Claude Code's dialog footer: "Esc to cancel · Tab to amend", "Enter to
    /// select · ↑/↓ to navigate · Esc to cancel".
    /// #756 (revises QA #310 C5): a line starting with "Esc to cancel" is one at
    /// any length: Claude Code appends hints ("· ctrl+x ctrl+k twice to stop
    /// background ag…" while a background agent runs) and cuts at screen width.
    /// One only containing it keeps the 64-character cap.
    /// #805: so does a form footer, "Enter to select · … · Esc to cancel", at any length: with the
    /// caret on an AskUserQuestion's Other row Claude Code 2.1.318 adds "· ctrl+g to edit in VS Code ·"
    /// (77 characters; live capture), and the whole form read as no prompt.
    /// #802: so does the plan approval's last line (`planFooterPath`); Claude Code 2.1.318 draws
    /// no "Esc to cancel" under a plan. Not any other ctrl+g line: the composer shows a bare
    /// "ctrl+g to edit in <editor>" hint under a wrapped draft.
    /// QA #591 INFO-3: "esc to cancel" as whole words only: "Esc to cancelled ..." is no footer.
    static func isFooter(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces).lowercased()
        let cancel = t.range(of: #"esc to cancel(?![\p{L}\p{N}])"#, options: .regularExpression)
        return cancel?.lowerBound == t.startIndex || (t.count <= 64 && cancel != nil)
            || (t.hasPrefix("enter to select · ") && t.hasSuffix(" · esc to cancel"))
            || planFooterPath(line) != nil
    }

    /// #802: the plan approval's footer, "ctrl+g to edit in <editor> · <plan file>.md", then
    /// optionally " · ✓ Plan saved!" (Claude Code 2.1.318's bundle): the plan file's path as
    /// shown. nil for any other line. With no editor detected the plan dialog has no footer.
    static func planFooterPath(_ line: String) -> String? {
        let parts = line.trimmingCharacters(in: .whitespaces).components(separatedBy: " · ")
        let lead = "ctrl+g to edit in "
        guard parts.count == 2 || (parts.count == 3 && parts[2] == "✓ Plan saved!"),
              parts[0].hasPrefix(lead), parts[0].count > lead.count, parts[1].hasSuffix(".md") else { return nil }
        return parts[1]
    }

    /// "[ ] Staging", "[✔] Prod", "☐ Local": a multi-select row.
    static func isCheckbox(_ label: String) -> Bool {
        if let f = label.first, "☐☑☒".contains(f) { return true }
        let c = Array(label.prefix(3))
        return c.count == 3 && c[0] == "[" && c[2] == "]"
    }

    /// "No, and tell Claude what to do differently (esc)" -> label + "esc".
    /// Only key-like hints: esc, tab, enter, or modifier+key ("shift+tab").
    static func splitHint(_ label: String) -> (String, String?) {
        guard label.hasSuffix(")"), let open = label.lastIndex(of: "(") else { return (label, nil) }
        let inner = String(label[label.index(after: open)..<label.index(before: label.endIndex)])
        let parts = inner.lowercased().split(separator: "+", omittingEmptySubsequences: false)
        let mods: Set<Substring> = ["ctrl", "shift", "alt", "cmd", "option"]
        let keyish = (parts.count == 1 && ["esc", "tab", "enter"].contains(parts[0]))
            || (parts.count == 2 && mods.contains(parts[0]) && (1...5).contains(parts[1].count)
                && parts[1].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
        guard keyish else { return (label, nil) }
        return (label[..<open].trimmingCharacters(in: .whitespaces), inner)
    }

    /// Drop the indent every non-blank line shares, keep the rest (code, diff gutters).
    static func dedent(_ lines: [String]) -> [String] {
        let n = lines.filter { !isBlank($0) }.map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
        return lines.map { String($0.dropFirst(n)) }
    }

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

    /// #784: the identity `answer` compares (the loop guard: `sameIdentity`, #791): the
    /// whole prompt, except the M:SS of Claude Code's auto-block countdown ("⚠
    /// Claude Code will automatically block this request in 1:35, to avoid
    /// holding up an unattended session"), which ticks every second between two
    /// reads. Only that time, and only on context lines that are exactly that
    /// wording (wrapped at any space on a narrow pty); everything else, the
    /// line breaks too, still compares literally.
    func sameDialog(_ other: AgentPrompt) -> Bool {
        Self.maskingCountdown(self) == Self.maskingCountdown(other)
    }

    /// #791 (QA #620 F1): the identity a prompt left to the human and the loop guard compare:
    /// sameDialog's countdown mask, then every character in order with all whitespace removed, so the
    /// same prompt re-wrapped at another pty width (an attach, a resize) is still that prompt; a
    /// head scrolled off the top (topFound false) matches as a suffix of the full one. Looser than
    /// sameDialog, so it only keeps more prompts with the human; answer()'s #475 re-read stays literal.
    func sameIdentity(_ other: AgentPrompt) -> Bool {
        let a = Self.identity(self), b = Self.identity(other)
        return a == b || (!topFound && b.hasSuffix(a)) || (!other.topFound && a.hasSuffix(b))
    }

    private static func identity(_ p: AgentPrompt) -> String {
        let m = maskingCountdown(p)
        let options = m.options.flatMap { o in ["\(o.digit).", o.label, o.hint.map { "(\($0))" } ?? ""] + o.detail }
        return (m.context + [m.question] + options + m.preview + m.notes).joined().filter { !$0.isWhitespace }
    }

    private static let countdown: NSRegularExpression = {
        let w = "[ \\n]+"
        let head = "Claude Code will automatically block this request in".split(separator: " ").joined(separator: w)
        let tail = "to avoid holding up an unattended session".split(separator: " ").joined(separator: w)
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(
            pattern: "(?:\\A|(?<=\\n))( *⚠\\x{FE0F}?\(w)\(head)\(w))[0-9]{1,2}:[0-9]{2}(,\(w)\(tail))(?=\\n|\\z)")
    }()

    private static func maskingCountdown(_ p: AgentPrompt) -> AgentPrompt {
        let s = p.context.joined(separator: "\n")
        let masked = countdown.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1m:ss$2")
        guard masked != s else { return p }
        return AgentPrompt(question: p.question, context: masked.components(separatedBy: "\n"), options: p.options,
                           preview: p.preview, notes: p.notes, topFound: p.topFound, questionWrapped: p.questionWrapped,
                           codex: p.codex)
    }

    // MARK: - Always allow (#751)

    /// The "Yes" the Always allow setting may pick: only on Claude Code's plain
    /// permission prompt, "Do you want to proceed?" over "Yes", at most one "Yes,
    /// and don't ask again …" (never picked: it writes the user's settings) and a
    /// last "No…". nil for everything else: question forms (a chip line), plan
    /// approvals, trust and edit dialogs, pickers, a preview form, a hook's
    /// or an ask rule's confirmation (`isUserAskConfirmation`, #790). A head off the
    /// screen (a long heredoc on a narrow pty) does not matter here: the question, the
    /// option shape and the #475 re-check do. #1315 (#1251): hidden or reordering
    /// characters, or a mark stack, do: the card makes that prompt deny-only, so no rule answers it.
    var allowYes: AgentPromptOption? {
        let o = options
        guard question == "Do you want to proceed?", !questionWrapped, !hasHiddenCharacters, preview.isEmpty, notes.isEmpty,
              !context.contains(where: Self.isChipLine), !Self.isUserAskConfirmation(context), (2...3).contains(o.count),
              o[0].label == "Yes", o[0].hint == nil, o[0].detail.isEmpty,
              o[o.count - 1].style(first: false) == .deny, o[o.count - 1].detail.isEmpty,
              o.count == 2 || Self.isDontAskAgain(o[1]) else { return nil }
        return o[0]
    }

    /// #790 (operator rulings): a prompt the user's own configuration routed to
    /// a human (a hook's "ask", a settings "ask" permission rule) is never
    /// answered by Always allow. Claude Code 2.1.318 draws them (decisionReason):
    /// - hook: "Hook <Event>:<Tool> requires confirmation for this <t>:", the
    ///   reason and a dim "[<source>]" (or "." with no reason), then a dim line
    ///   "settings.json to update hooks" ("plugin hooks.json", "SKILL.md");
    /// - ask rule: "Permission rule <rule> requires confirmation for this <t>.",
    ///   then "/permissions to update rules" (none for a managed policy rule);
    ///   in auto mode "Ask rule <rule> overrides auto mode for this <t>.", then
    ///   "/permissions to let auto mode decide".
    /// "/permissions to update rules" alone is no marker: Claude Code also draws
    /// it under a working-directory reason, which is no ask rule. Any marker
    /// refuses, matched with all whitespace removed (a narrow pty wraps anywhere,
    /// even inside a hook name or rule), anywhere in the context: a command
    /// quoting the wording also goes to the human, which fails safe. Only ever
    /// refuses: wording that drifts away from every marker is the remaining
    /// risk, never an extra answer.
    static func isUserAskConfirmation(_ context: [String]) -> Bool {
        let text = context.joined().filter { !$0.isWhitespace }
        return userAskMarkers.contains(where: text.contains)
            || userAskReasons.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    private static let userAskMarkers = ["toupdatehooks", "/permissionstoletautomodedecide"]
    private static let userAskReasons = [
        "Hook.{1,200}?requiresconfirmationforthis",
        // QA #613 INFO-1: unbounded, so a long rule never fails open; a managed policy
        // rule draws no hint line to catch it. The hook keeps its bound ("toupdatehooks" backs it).
        "Permissionrule.+?requiresconfirmationforthis",
        "Askrule.+?overridesautomodeforthis",
    ]

    /// "Yes, and don't ask again for …", wrapped anywhere; never a mode change.
    /// #783: Claude Code 2.1.309 draws "don’t" (U+2019); both curly quotes fold to '.
    private static func isDontAskAgain(_ o: AgentPromptOption) -> Bool {
        ([o.label] + o.detail).joined().filter { !$0.isWhitespace }.replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'").hasPrefix("Yes,anddon'taskagain") && !o.isModeChange
    }

    /// The dialog's first line ("Bash command"), for the log.
    var title: String {
        context.first { !Self.isBlank($0) }?.trimmingCharacters(in: .whitespaces) ?? question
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

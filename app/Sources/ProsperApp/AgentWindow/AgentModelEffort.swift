import Foundation
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// #1198 (P1a of #1192): the model and effort of a session's last answer, read from the tail of
/// its transcript. The file is outside data: the read is bounded (64 KiB steps, `budget` in all),
/// every offset is derived from the stat'd size, and a line that is too long (stepped over, #1372),
/// does not parse, holds a NUL or is not UTF-8 reads as nothing. No model id is spelled here.
struct AgentModelEffort: Equatable, Sendable {
    /// nil only for a read that found switch answers but no assistant answer (#2466).
    let model: String?
    /// One of `levels`, or nil.
    let effort: String?
    /// #2799: the `timestamp` of the line each value came from, in whole epoch seconds; nil when missing or unreadable.
    var modelAt: Int? = nil
    var effortAt: Int? = nil
    /// #2805: the model in force at the line `effort` came from (AgentTranscriptSaid.effortModel).
    var effortModel: String? = nil

    /// The same values, with `model` as the one the effort was said for; nothing when there is no effort.
    func withEffortModel(_ model: String?) -> AgentModelEffort {
        var s = self
        s.effortModel = effort == nil ? nil : model
        return s
    }

    /// #1372: bytes read per pass at most, back from the end; a line longer than `maxLine` is stepped over (its
    /// bytes are dropped, not kept) and the scan goes on before it.
    static let budget: UInt64 = 16 << 20
    static let maxLine = 1 << 20
    static let step: UInt64 = 1 << 16
    /// #1469 (spec #1192 c): the ONE list the switch menus and the sent text come from. Source: Claude Code's documented
    /// model aliases and effort levels (model configuration docs, doc facts 5 and 1 of the #1192 spec), read 2026-11-14.
    /// Re-read from the docs at every ClaudeCodeCompat.upper bump. No model id: the menu never goes stale.
    /// #2758: the lists are DCHControlSessions' (sessions.model's and sessions.effort's enums, defined once there).
    static let aliases = DCHControlSessions.modelAliases
    static let levelOrder = DCHControlSessions.effortLevels
    static let levels = Set(levelOrder)
    static let maxModelLength = DchModelLimits.maxModelLength   // #2689: the ProsperDCH constant

    /// The two outside reads, as a seam so rows count them. Runs on whatever queue the list runs on.
    struct IO: Sendable {
        /// Size of the file, nil when it cannot be stat'd. One call per row per list tick at most.
        var size: @Sendable (_ path: String) -> UInt64?
        /// `length` bytes at `offset`, nil on any failure.
        var read: @Sendable (_ path: String, _ offset: UInt64, _ length: Int) -> Data?

        static let live = IO(
            size: { path in
                var st = stat()
                // Only a regular file: a folder, FIFO, device or socket is never read (#1209).
                guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0 else { return nil }
                return UInt64(st.st_size)
            },
            read: { path, offset, length in
                // Non-blocking open, then the type is checked on the opened descriptor: whatever sits at
                // the path now, only a regular file is read, and the open never waits on a writer (#1216).
                guard length > 0 else { return nil }
                let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { return nil }
                var st = stat()
                guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0,
                      offset <= UInt64(st.st_size) else { close(fd); return nil }
                let h = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                defer { close(fd) }
                do {
                    try h.seek(toOffset: offset)
                    return try h.read(upToCount: length)
                } catch { return nil }
            })
    }

    // MARK: - Reader

    /// The newest main-thread assistant line with a string model in the last `budget` bytes of a
    /// file of `size` bytes; `read(offset, length)` returns those bytes. Held at once: one step plus at most
    /// `maxLine` bytes of a line not yet whole. #2464: a `/model` or `/effort` answer newer than that line
    /// (`switched`) wins over its model or effort; the newest such answer wins over an older one.
    static func read(size: UInt64, read: (_ offset: UInt64, _ length: Int) -> Data?) -> AgentModelEffort? {
        guard size > 0 else { return nil }
        let floor = size > budget ? size - budget : 0
        var end = size
        var carry = Data()   // the bytes after the first newline of what is read so far, at most maxLine
        var skipping = false   // #1372: inside a line longer than maxLine, whose bytes are dropped up to its newline
        var newerModel: String?, newerEffort: String?   // #2464: from switch answers seen before (newer than) any answer
        var newerModelAt: Int?, newerEffortAt: Int?   // #2799: their lines' times
        var newerEffortModel: String?   // #2805: the model of the first line older than newerEffort's that names one
        func take(_ line: Data) -> AgentModelEffort? {
            guard let o = object(line) else { return nil }
            if let found = answer(o) {
                return AgentModelEffort(model: newerModel ?? found.model, effort: newerEffort ?? found.effort,
                                        modelAt: newerModel == nil ? found.modelAt : newerModelAt,
                                        effortAt: newerEffort == nil ? found.effortAt : newerEffortAt)
                    .withEffortModel(newerEffort == nil ? found.effortModel : newerEffortModel ?? found.model)
            }
            if let set = switched(o) {
                if newerModel == nil, set.model != nil { newerModelAt = lineTime(o) }
                if newerEffort == nil, set.effort != nil { newerEffortAt = lineTime(o) }
                if newerModel == nil { newerModel = set.model }
                if newerEffort == nil { newerEffort = set.effort }
                if newerEffort != nil, newerEffortModel == nil { newerEffortModel = set.model }
            }
            return nil
        }
        // #2466: no assistant answer reached, but a switch was seen: its values alone (the other nil).
        func switchesAlone() -> AgentModelEffort? {
            newerModel == nil && newerEffort == nil ? nil
                : AgentModelEffort(model: newerModel, effort: newerEffort, modelAt: newerModelAt, effortAt: newerEffortAt,
                                   effortModel: newerEffortModel)
        }
        while end > floor {
            // end > floor here, so the difference is positive and at most `budget`.
            let start = end - floor > step ? end - step : floor
            let length = Int(end - start)   // <= step
            guard let chunk = read(start, length), chunk.count == length else { return nil }
            let buffer: Data
            if skipping {
                // Still inside the long line: nothing of it is kept; the bytes before its start are lines again.
                guard let newline = chunk.lastIndex(of: 0x0A) else { end = start; continue }
                buffer = chunk.prefix(upTo: newline)
                skipping = false
            } else {
                buffer = chunk + carry
            }
            var lines = buffer.split(separator: 0x0A, maxSplits: Int.max, omittingEmptySubsequences: false)
            guard let first = lines.first else { return nil }
            lines.removeFirst()
            for line in lines.reversed() {
                if let found = take(Data(line)) { return found }
            }
            // The first piece is a whole line only when the read reached the file start; at the
            // bound it was cut (a line longer than the budget reads as nothing).
            if start == 0 { return take(Data(first)) ?? switchesAlone() }
            carry = Data(first)
            if carry.count > maxLine { carry = Data(); skipping = true }
            end = start
        }
        return switchesAlone()
    }

    static func parse(_ line: Data) -> AgentModelEffort? { object(line).flatMap(answer) }

    /// One transcript line as a JSON object; empty, NUL-holding, non-UTF-8 or non-object lines are nil.
    static func object(_ line: Data) -> [String: Any]? {
        guard !line.isEmpty, !line.contains(0), String(data: line, encoding: .utf8) != nil else { return nil }
        return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    /// A line is main-thread when `isSidechain` is absent or a Bool false.
    static func mainThread(_ o: [String: Any]) -> Bool {
        guard let side = TranscriptKeys.get(o, "isSidechain") else { return true }
        guard let n = side as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
        return !n.boolValue
    }

    static func answer(_ o: [String: Any]) -> AgentModelEffort? {
        guard TranscriptKeys.str(o, "type") == "assistant", mainThread(o) else { return nil }
        // The id reaches row text: DchModelLimits.isModelID's allowlist (#1216; the status line's model passes it too, #2799).
        guard let model = TranscriptKeys.str(TranscriptKeys.obj(o, "message"), "model"),
              DchModelLimits.isModelID(model) else { return nil }
        let effort = TranscriptKeys.str(o, "effort").flatMap { levels.contains($0) ? $0 : nil }
        let at = lineTime(o)
        return AgentModelEffort(model: model, effort: effort, modelAt: at, effortAt: effort == nil ? nil : at)
            .withEffortModel(model)
    }

    /// #2799: a line's `timestamp` (ISO 8601, with or without a fraction) in whole epoch seconds, rounded down; nil when it
    /// is missing, of another type or unreadable.
    static func lineTime(_ o: [String: Any]) -> Int? {
        XrayTasks.date(TranscriptKeys.str(o, "timestamp")).flatMap { Int(exactly: $0.timeIntervalSince1970.rounded(.down)) }
    }

    // MARK: - Local command lines (#2797)

    static let stdoutOpen = "<local-command-stdout>", stdoutClose = "</local-command-stdout>"

    /// #2797: the content of a main-thread line Claude Code wrote for a local command, in either form it has used; the one
    /// place `switched` and `localAnswer` read it from. Up to 2.1.326 (the newest fixture): a `system` / `local_command`
    /// line, `content` at the top level. 2.1.355 (captured 2026-12-22): a `user` line whose `message.content` is a string
    /// that IS one `<local-command-stdout>` block (`isStdoutBlock`). nil for any other line.
    /// shortcut: a person who sends exactly such a block and nothing else reads as Claude Code's answer (nothing captured
    /// tells the two apart); the next assistant answer corrects the badge. Upgrade when a line field names its writer.
    static func localCommand(_ o: [String: Any]) -> String? {
        if TranscriptKeys.str(o, "type") == "system", TranscriptKeys.str(o, "subtype") == "local_command", mainThread(o),
           let content = TranscriptKeys.str(o, "content") { return content }
        if TranscriptKeys.str(o, "type") == "user", mainThread(o),
           let content = TranscriptKeys.str(TranscriptKeys.obj(o, "message"), "content"), isStdoutBlock(content) { return content }
        return nil
    }

    /// `s` starts with the stdout tag, ends with its closing tag, and holds neither again in between.
    static func isStdoutBlock(_ s: String) -> Bool {
        guard s.hasPrefix(stdoutOpen), s.hasSuffix(stdoutClose) else { return false }
        let inner = s.dropFirst(stdoutOpen.count).dropLast(stdoutClose.count)
        return !inner.contains(stdoutOpen) && !inner.contains(stdoutClose)
    }

    /// #2797: the id of a model Claude Code names by family and version: "Opus 5.6" -> "claude-opus-5-6". The inverse of
    /// `shortName`, and checked by it: a name whose id does not shorten back to that very name is nil, so the badge is the
    /// one an answer from that model gives, and other wording is never a guess. No model is listed here.
    static func modelID(named name: String) -> String? {
        let id = "claude-" + name.lowercased().replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: ".", with: "-")
        return shortName(id) == name && id.utf8.count <= maxModelLength ? id : nil
    }

    // MARK: - Switch answers in the tail (#2464)

    static let effortSaid = "Set effort level to ", modelSaid = "Set model to "

    /// #2464: Claude Code's answer to a `/effort` or `/model` typed in the session (by the person or by Prosper's menu):
    /// a local command line (`localCommand`, both forms) whose content starts with `<local-command-stdout>`, cleaned, then
    /// "Set effort level to <level>..." (a known level), "Set model to ... (claude-<id>)" (the first such group, passing
    /// the id allowlist) or, with no such group, "Set model to `<Family version>`..." (#2797, `modelID(named:)`). An answer
    /// with a refusal word, an unknown level, neither id nor such a name, or any other wording is nil.
    /// shortcut: the wording is Claude Code's undocumented stdout (operator screenshot: "Set effort level to high (saved as
    /// your default)"; "Set model to" from #1469's rows; the backticked name captured on 2.1.355); re-check on a live
    /// capture at a ClaudeCodeCompat bump.
    static func switched(_ o: [String: Any]) -> (model: String?, effort: String?)? {
        guard let content = localCommand(o), content.hasPrefix("<local-command-stdout>"),
              let text = clean(content) else { return nil }
        let flat = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").filter { !$0.isWhitespace }
        guard !AgentModelSwitch.refusalMarkers.contains(where: { flat.contains($0) }) else { return nil }
        if text.hasPrefix(effortSaid) {
            let level = String(text.dropFirst(effortSaid.count).prefix { $0.isLetter })
            return levels.contains(level) ? (nil, level) : nil
        }
        guard text.hasPrefix(modelSaid) else { return nil }
        // The first "(claude-...)" group: a later "(saved as your default)" is not the id.
        guard let open = text.range(of: "(claude-") else {
            // #2797: no id: the name between the backticks right after "Set model to ".
            let quoted = text.dropFirst(modelSaid.count).split(separator: "`", maxSplits: 2, omittingEmptySubsequences: false)
            guard quoted.count == 3, quoted[0].isEmpty, let named = modelID(named: String(quoted[1])) else { return nil }
            return (named, nil)
        }
        guard let close = text[open.upperBound...].firstIndex(of: ")") else { return nil }
        // #2466: ONE trailing "[...]" (e.g. "[1m]") is not part of the id.
        let id = DchModelLimits.unsuffixed(String(text[text.index(after: open.lowerBound)..<close]))
        guard DchModelLimits.isModelID(id) else { return nil }
        return (id, nil)
    }

    // MARK: - Local command answers (#1469)

    /// At most this many bytes are read back from the end for a local command's answer.
    static let answerWindow: UInt64 = 1 << 16
    static let maxAnswer = 300

    /// #1469 (spec #1192 d): Claude Code's answer to a typed local command (/model, /effort), from the local
    /// command lines (`localCommand`, both forms) written after byte `after` of a file now `size` long: the newest one holding
    /// `<local-command-stdout>` or `<local-command-stderr>`, cleaned (`clean`). A stderr block is read from the `system` form
    /// only: a `user` line is a local command line only as one whole stdout block. nil when none is there yet. Bounded: at most
    /// `answerWindow` bytes, never before `after`; a line cut by the window's start is not read.
    static func localAnswer(after: UInt64, size: UInt64, read: (_ offset: UInt64, _ length: Int) -> Data?) -> String? {
        guard size > after else { return nil }
        let start = size - after > answerWindow ? size - answerWindow : after
        let length = Int(size - start)   // <= answerWindow
        guard let chunk = read(start, length), chunk.count == length else { return nil }
        var lines = chunk.split(separator: 0x0A, omittingEmptySubsequences: false)
        if start > after, !lines.isEmpty { lines.removeFirst() }   // cut by the window
        for line in lines.reversed() {
            guard let o = object(Data(line)), let content = localCommand(o),
                  content.contains("<local-command-stdout>") || content.contains("<local-command-stderr>"),
                  let text = clean(content) else { continue }
            return text
        }
        return nil
    }

    /// Outside text made safe for a notice: the local-command tags and terminal escape sequences dropped, every other
    /// control or format character dropped, whitespace folded, then OutsideText.shown (cut to `maxAnswer` characters); nil when nothing is left.
    static func clean(_ text: String) -> String? {
        var t = text
        for tag in ["<local-command-stdout>", "</local-command-stdout>", "<local-command-stderr>", "</local-command-stderr>"] {
            t = t.replacingOccurrences(of: tag, with: " ")
        }
        t = t.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        let kept = String(String.UnicodeScalarView(t.unicodeScalars.map {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) ? " " : $0
        }))
        // R1528 s1: the tree's rule for outside text (fillers such as U+3164 dropped, combining marks capped), then folded
        // (a dropped filler may leave two spaces) and cut to maxAnswer with an ellipsis.
        let folded = OutsideText.shown(kept, max: .max).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let shown = OutsideText.shown(folded, max: maxAnswer)
        return shown.isEmpty ? nil : shown
    }

    // MARK: - Short name

    /// `claude-<family>-<major>[-<minor>][-<8-digit date>]` -> "Family major[.minor]"; anything
    /// else is returned as given (the view cuts it later).
    static func shortName(_ id: String) -> String {
        let parts = id.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        func digits(_ s: String, _ n: ClosedRange<Int>) -> Bool {
            n.contains(s.utf8.count) && s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
        }
        guard parts.count >= 3, parts[0] == "claude",
              !parts[1].isEmpty, parts[1].utf8.allSatisfy({ $0 >= 0x61 && $0 <= 0x7A }) else { return id }
        var rest = Array(parts.dropFirst(2))
        if let last = rest.last, digits(last, 8...8) { rest.removeLast() }
        guard (1...2).contains(rest.count), rest.allSatisfy({ digits($0, 1...3) }) else { return id }
        return parts[1].prefix(1).uppercased() + parts[1].dropFirst() + " " + rest.joined(separator: ".")
    }

    // MARK: - List path

    /// `row` with its model and effort: carried from `previous` while the transcript size is the one
    /// read last, read again for a new row, a new path, a file that shrank, or a file that grew under a
    /// row that is not working now (a growing file under a working row is not read: the answer is not
    /// over; an answer seen only as idle before and after is read, #1209). The
    /// read size is kept even when nothing was found, so an empty result is cached too. #1372: a read that finds
    /// nothing keeps the model already known for the same Claude session id; another id is never carried.
    /// #2799: all of that is about `said`, the transcript's own values; the row's model and effort are then worked out from
    /// `said` and its `meta.claude` (`shown`), each time, also for a file that did not change or is not there yet.
    static func resolve(_ row: AgentSession, previous: AgentSession?, io: IO) -> AgentSession {
        var s = said(row, previous: previous, io: io)
        // Only the row's own Claude session's status counts; a row with no mapping has no id, so it has none.
        let claude = s.meta?.claude.flatMap { $0.sessionID == s.claudeSessionID ? $0 : nil }
        (s.model, s.effort) = shown(s.said, status: claude)
        return s
    }

    /// #2799: the model and effort to show. Per field the status line's value wins when its set became current later than
    /// the transcript line's time (whole seconds; a tie, or a line with no readable time, keeps the transcript's), or when
    /// the transcript has no value. A status effort does not fill in for a newer different model whose line gave none.
    /// #2805: a status set with no effort that is later than the transcript's effort drops that effort when it was said for
    /// another model than the set's (`effortModel`), also when a `/model` line has named the set's model since; it never
    /// drops one said for its own model (an older kit or Claude Code may leave the effort out). When the effort's model is
    /// not known, it is dropped only when the status model wins over a different transcript model. Until such a set comes, an
    /// effort from before a `/model` line stays beside the new model. Models compare as the badge names them (`shortName`).
    static func shown(_ said: AgentTranscriptSaid?, status: DchSessionMeta.Claude?) -> (model: String?, effort: String?) {
        guard let status else { return (said?.model, said?.effort) }
        func wins(_ value: String?, _ at: Int?) -> Bool { value == nil || at.map { status.at > $0 } ?? false }
        let modelWins = wins(said?.model, said?.modelAt)
        func other(_ model: String?) -> Bool? { model.map { shortName($0) != shortName(status.model) } }
        let differs = other(said?.model) ?? false
        let model = modelWins ? status.model : said?.model
        guard wins(said?.effort, said?.effortAt) else { return (model, said?.effort) }
        if let effort = status.effort { return (model, said?.effort == nil && differs && !modelWins ? nil : effort) }
        if let otherEffort = other(said?.effortModel) { return (model, otherEffort ? nil : said?.effort) }
        return (model, modelWins && differs ? nil : said?.effort)
    }

    /// `row` with what its transcript says (`resolve`'s rules for when it is read).
    private static func said(_ row: AgentSession, previous: AgentSession?, io: IO) -> AgentSession {
        guard let path = row.transcriptPath, !path.isEmpty, let size = io.size(path) else { return row }
        var s = row
        if let p = previous, p.transcriptPath == path, let seen = p.modelReadSize {
            // #1267: a nil cached under a working row is read again (once per list answer while nil), so a read
            // before the first answer of a stretch does not hide the model until the row stops working.
            if seen == size || (size > seen && row.state == .working && p.said?.model != nil) {
                s.said = p.said; s.modelReadSize = seen
                return s
            }
        }
        let found = read(size: size) { io.read(path, $0, $1) }
        s.said = found.map { AgentTranscriptSaid(model: $0.model, effort: $0.effort, modelAt: $0.modelAt, effortAt: $0.effortAt,
                                                 effortModel: $0.effortModel) }
        s.modelReadSize = size
        // #2468: a switch-only read (model nil, effort set) keeps the known model too, with the switch's effort, which
        // was said for that model (#2805: the read saw no /model line).
        if found?.model == nil, let p = previous?.said, p.model != nil, let sid = row.claudeSessionID, previous?.claudeSessionID == sid {
            var kept = p
            if let effort = found?.effort {
                (kept.effort, kept.effortAt) = (effort, found?.effortAt)
                kept.effortModel = p.model
            }
            s.said = kept
        }
        return s
    }

    /// #1267: list answers in a row with no transcript mapping that keep the label (dch answers null whenever unsure).
    static let carryAnswers = 3

    /// #1267: `row` (already resolved) with no mapping in this answer keeps `previous`'s model, effort and slot (same
    /// key) for at most `carryAnswers` answers in a row, then drops as before. Display only: the path and the Claude
    /// id stay nil (the pane, auto-allow and the phone keep today's rule), and modelReadSize too, so a mapping that
    /// returns is read afresh. #2799: the values kept are the shown ones, and `said` stays nil, so one that came from the
    /// status line is never taken for the transcript's.
    static func carry(_ row: AgentSession, previous: AgentSession?) -> AgentSession {
        guard row.transcriptPath == nil, let p = previous, p.key == row.key,
              p.transcriptPath != nil || p.modelCarried > 0, p.modelCarried < carryAnswers else { return row }
        var s = row
        s.model = p.model; s.effort = p.effort; s.modelCarried = p.modelCarried + 1
        return s
    }
}

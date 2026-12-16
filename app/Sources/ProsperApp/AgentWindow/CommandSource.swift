import Foundation
import ProsperDCH

// #2393 (operator 2026-12-04): Run and Copy on a "! " line in Claude's reply sent the paragraph under it too. The screen
// join (XrayGridMarksView.commandBlock) takes a row as a wrap whenever its first word would not have fit after the row
// above, and naturally wrapped prose always meets that test, so the screen cannot tell a wrapped command from a command
// followed by prose. The session's transcript can: there the command's line ends at its newline. The pill's block is
// matched against the "! " / "$ " lines of the session's recent messages and the user's own "!" inputs; the newest match
// that covers the most rows gives the text and the last row. No transcript or no match: the screen join, as before.

/// The pane's command sources: the recent "! " / "$ " lines of its session's transcript, read off main, cached by the
/// file's inode, size and mtime, refreshed at most once per pill shown (never per pointer move).
@MainActor
final class CommandSources {
    /// The newest command first; [] until a read lands.
    private(set) var commands: [String] = []
    /// The file and stamp `commands` were read for; a read in flight for `reading`.
    private var key: Stamp?
    private var reading: String?
    /// Rows count the work: transcript reads that landed.
    private(set) var reads = 0
    /// Where the read runs (rows run it inline).
    var offMain: (@escaping @Sendable () -> Void) -> Void = { CommandSources.queue.async(execute: $0) }
    nonisolated static let queue = DispatchQueue(label: "eu.illegible.prosper.command-sources", qos: .userInitiated)

    struct Stamp: Equatable, Sendable {
        let path: String
        let inode: UInt64
        let size: Int64
        let mtime: Int64
    }

    /// Reads `path` again off main when it changed since the last read (or another file is asked for), then `landed` on
    /// main if the commands changed. Nil path: the commands go (another session, or none mapped).
    func refresh(_ path: String?, landed: @escaping @MainActor @Sendable () -> Void) {
        guard let path, !path.isEmpty else { (commands, key) = ([], nil); return }
        guard reading != path else { return }
        reading = path
        let known = key
        offMain { [weak self] in
            let stamp = Self.stamp(path)
            let read = stamp == nil || stamp == known ? nil : Self.read(path)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.reading == path else { return }
                    self.reading = nil
                    guard let stamp else {
                        self.key = nil
                        if !self.commands.isEmpty { self.commands = []; landed() }
                        return
                    }
                    guard let read else { return }
                    self.reads += 1
                    self.key = stamp
                    if read != self.commands { self.commands = read; landed() }
                }
            }
        }
    }

    /// The file's identity now; nil when it cannot be stat'ed.
    nonisolated static func stamp(_ path: String) -> Stamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Stamp(path: path, inode: UInt64(st.st_ino), size: Int64(st.st_size),
                     mtime: Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec))
    }

    /// The last page's main-thread messages (`blocks` at most, newest first): each assistant text's "! " / "$ " lines and
    /// each user "!" input, newest first. Bounded: one page of `pageBytes`, lines over `pageBytes` skipped. Off main.
    nonisolated static func read(_ path: String, pageBytes: UInt64 = 256 << 10, blocks: Int = 40) -> [String] {
        var tail = TranscriptTail(path: path, pageBytes: pageBytes)
        // shortcut: a newest line over a page (a long tool output) leaves the page short of the messages before it; read
        // a second page then if Run ever misses a command right above such an output.
        tail.chunkBytes = 2 * Int(pageBytes)
        tail.maxLine = Int(pageBytes)
        guard case .lines(let lines, _) = tail.poll() else { return [] }
        var out: [String] = [], taken = 0
        for l in lines.reversed() {
            guard taken < blocks else { break }
            guard case .line(let data, let r) = l else { continue }
            let d = TranscriptDecoder.decode(line: data, source: r, cap: Int(pageBytes))
            guard d.sidechain == nil else { continue }
            for case .block(let body, _) in d.items.reversed() {
                switch body {
                case .assistant(let c): out += commands(inText: c.text).reversed()
                case .user(let c): out += bashInputs(c.text).reversed()
                default: continue
                }
                taken += 1
            }
        }
        return out
    }

    /// Each line of a message that, after its indent and any markdown quote or list markers (and one opening backtick),
    /// starts with "! " or "$ ": the rest of it, trimmed. A line ending in " \\" goes on with the next line. Pure.
    nonisolated static func commands(inText text: String) -> [String] {
        var out: [String] = [], open: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let o = open {
                open = nil
                line = o + " " + line
            } else {
                var b = Substring(line)
                for _ in 0..<4 {   // "> - ! cmd", "1. ! cmd"
                    let was = b
                    if b.hasPrefix(">") { b = b.dropFirst() } else if let f = b.first, "-*+".contains(f), b.dropFirst().first == " " {
                        b = b.dropFirst()
                    } else if let n = b.firstIndex(where: { !$0.isNumber }), n > b.startIndex, ".)".contains(b[n]),
                              b[b.index(after: n)...].first == " " {
                        b = b[b.index(after: n)...]
                    }
                    b = b.drop(while: \.isWhitespace)
                    if b == was { break }
                }
                if b.hasPrefix("`") { b = b.dropFirst() }
                guard b.hasPrefix("! ") || b.hasPrefix("$ ") else { continue }
                line = b.dropFirst(2).trimmingCharacters(in: .whitespaces)
            }
            if line.hasSuffix(" \\") { open = String(line.dropLast(2)); continue }
            if !line.isEmpty { out.append(line) }
        }
        if let open, !open.isEmpty { out.append(open) }
        return out
    }

    /// The user's own "!" inputs in a user text: each `<bash-input>…</bash-input>`'s command. Pure.
    nonisolated static func bashInputs(_ text: String) -> [String] {
        var out: [String] = [], rest = text[...]
        while let a = rest.range(of: "<bash-input>"), let b = rest.range(of: "</bash-input>", range: a.upperBound..<rest.endIndex) {
            let c = rest[a.upperBound..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !c.isEmpty { out.append(c) }
            rest = rest[b.upperBound...]
        }
        return out
    }

    /// The screen block `cmd` (XrayGridMarksView.commandBlock over `lines`) narrowed to the source it shows: the first of
    /// `sources` (newest first) that covers the most rows. A source matches when, compared word by word with the screen's
    /// rows (a row break may stand for a space or none: a wrap; a backtick the screen lacks is dropped, the renderer's
    /// inline code), it covers the whole head row, all of it is on the screen, and it ends at a row's end or a word's end.
    /// Its text (backticks the screen lacks dropped, so never more than was shown) and the row it ends on replace the
    /// block's. No source matches: `cmd` unchanged. #2401: a source that stops at a row whose token the screen join
    /// (at `cols`) runs on into the next row (`glued`) is not taken. Pure.
    nonisolated static func resolve(_ cmd: XrayGridMarksView.HoverCommand, _ lines: [String], cols: Int,
                                    sources: [String]) -> XrayGridMarksView.HoverCommand {
        guard !sources.isEmpty, cmd.row >= 0, cmd.row <= cmd.last, cmd.last < lines.count else { return cmd }
        let screen = cells(cmd, lines)
        let headCount = screen.firstIndex { $0.row != cmd.row } ?? screen.count
        guard headCount > 0 else { return cmd }
        var best: (text: String, last: Int)?
        for s in sources {
            guard let m = match(s, screen), m.used >= headCount, m.last > best?.last ?? Int.min else { continue }
            // #2401: an older, shorter command that ends where a split token goes on (the newer, whole one not yet in
            // the transcript) would cut the command mid-token: the next source, or the screen join
            if m.last < cmd.last, glued(cmd, lines, cols: cols, at: m.last) { continue }
            best = (m.text, m.last)
        }
        guard let best else { return cmd }
        return XrayGridMarksView.HoverCommand(row: cmd.row, text: best.text, last: best.last, col: cmd.col)
    }

    /// #2401: the screen join (XrayGridMarksView.joined at `cols`, the head's marker and "! " blanked as commandBlock
    /// does) runs row `row` of `cmd` into row `row + 1` without a space: a token split at the row's end. False for the
    /// block's last row or a row outside it. Pure.
    nonisolated static func glued(_ cmd: XrayGridMarksView.HoverCommand, _ lines: [String], cols: Int, at row: Int) -> Bool {
        guard cmd.row <= row, row < cmd.last, cmd.last < lines.count else { return false }
        let head = String(repeating: " ", count: cmd.col + 2) + lines[cmd.row].dropFirst(cmd.col + 2)
        let rows = [head] + lines[(cmd.row + 1)...(row + 1)]
        let before = XrayGridMarksView.joined(Array(rows.dropLast()), cols: cols)
        let after = XrayGridMarksView.joined(rows, cols: cols)
        return after.count > before.count && after.dropFirst(before.count).first?.isWhitespace == false
    }

    /// One shown non-space character: its row, whether a space comes before it in the same row (nil: first in its row,
    /// where a wrap may have eaten the space), and whether a space or the row's end comes after it.
    struct Cell: Equatable {
        let ch: Character
        let row: Int
        let gap: Bool?
        let ends: Bool
    }

    /// The block's rows as cells: the head row past its "! " / "$ ", a trailing " \\" (a continued line) left out.
    nonisolated static func cells(_ cmd: XrayGridMarksView.HoverCommand, _ lines: [String]) -> [Cell] {
        var out: [Cell] = []
        for row in cmd.row...cmd.last {
            var text = row == cmd.row ? String(lines[row].dropFirst(cmd.col + 2)) : lines[row]
            text = text.trimmingCharacters(in: .whitespaces)
            if row < cmd.last, text.hasSuffix(" \\") { text = String(text.dropLast(2)).trimmingCharacters(in: .whitespaces) }
            let chars = Array(text)
            var gap: Bool?
            for (i, c) in chars.enumerated() {
                if c.isWhitespace { if gap != nil { gap = true }; continue }
                out.append(Cell(ch: c, row: row, gap: gap, ends: i + 1 == chars.count || chars[i + 1].isWhitespace))
                gap = false
            }
        }
        return out
    }

    /// `source` against the screen's cells from the first: the cells it used, its text and the row it ends on; nil when a
    /// character differs, a space differs inside a row, it runs past the screen, or it ends inside a word.
    nonisolated static func match(_ source: String, _ screen: [Cell]) -> (used: Int, text: String, last: Int)? {
        var j = 0, gap = false, text = ""
        for c in source {
            if c.isWhitespace { gap = true; text.append(c); continue }
            if j < screen.count, screen[j].ch == c, j == 0 || screen[j].gap == nil || screen[j].gap == gap {
                j += 1
                gap = false
                text.append(c)
            } else if c == "`" {
                continue   // inline code the renderer drew without its backticks
            } else {
                return nil
            }
        }
        guard j > 0, let end = screen.prefix(j).last, end.ends else { return nil }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : (j, t, end.row)
    }
}

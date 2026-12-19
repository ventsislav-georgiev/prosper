import Foundation
import ProsperEngineKernel

// #2709 (docs/prosper-as-library.md section 2.2, DCH `TranscriptReader`; section 3 step 9b3): a session's pull requests
// as a host sees them, labels and URLs only, over the host's dch: the `prs.open` list dch carries on the session's
// `--ls-json` row (`meta.prs`, written by the kit's dch-bridge; DchSessionMeta's decode and its PR rules). No
// transcript is opened and no transcript path or session id reaches a host.
//
// #2726 (section 3 step 9b4b): `entries(session:tail:)`, the last main-thread entries of the session's Claude Code
// transcript. dch has no read of the transcript itself, so the reader takes the transcript path dch puts on the
// row's `--ls-json` row (AgentTranscriptMapping) and reads its tail with the Agents window's decoder
// (TranscriptDecoder), both moved here from ProsperApp; the read is ctl sessions.transcript's tail (ControlSessionsRead
// readTranscript with no `since`): the same page, chunk and caps, the same kinds (`describe`). The path stays inside:
// a host gets only when, kind, text and error. `prs` still has no transcript fallback (sessions.get scans the
// transcript when dch has no PR record): with no record it answers nil, unknown.

/// One entry of a session's transcript as `entries(session:tail:)` gives it: the fields of ctl sessions.transcript's
/// {at, kind, text?, error?}.
public struct TranscriptEntry: Equatable, Sendable {
    /// When in the transcript: the byte offset its line starts at (ctl's `at`). Entries come in this order; the items
    /// of one line (a reply's text and its tool calls) share it.
    public let at: UInt64
    /// What it is, ctl's names: "user", "assistant", "thinking", "image", "tool_use", "tool_result", "bash", "edit",
    /// "read", "search", "compaction", "notice", "subagent", "command", "tool" or "unreadable". A newer Prosper may add
    /// a kind: treat one you do not know as a plain entry.
    public let kind: String
    /// Its text, at most `TranscriptReader.entryChars` characters; nil for a kind without text (thinking, image).
    public let text: String?
    /// A failed tool call, a tool result marked as an error, or a line that could not be read.
    public let error: Bool

    package init(at: UInt64, kind: String, text: String?, error: Bool) {
        (self.at, self.kind, self.text, self.error) = (at, kind, text, error)
    }
}

/// One open pull request of a session: its label and, when it is a GitHub pull URL, the URL.
public struct SessionPR: Equatable, Sendable {
    /// "prosper#12": the repo's name and the number.
    public let label: String
    /// `https://github.com/<owner>/<repo>/pull/<n>` only (PRLinks.pullURL's rule); nil for anything else: a label only.
    public let url: URL?
}

/// A session's pull requests and its transcript's last entries (docs 2.2). Reached from a started engine
/// (`engine.transcriptReader`).
public struct TranscriptReader: Sendable {
    /// The host's dch.
    package let backend: DchBackend

    package init(backend: DchBackend) { self.backend = backend }

    /// The session's open pull requests as dch's record lists them (newest first, at most 50): one `dch --ls-json` in
    /// the row's socket dir, the row of the same name. [] when the record says none; nil when unknown: dch did not
    /// answer, the session is not listed, or its row carries no `prs` record (the kit's dch-bridge off, an older writer).
    /// A record row with neither a GitHub pull URL nor a repo and number has no label and is left out.
    public func prs(session: SessionRow) -> [SessionPR]? {
        guard let row = backend.list(dir: session.dir)?.first(where: { $0.name == session.name }),
              let meta = row.meta, meta.hasPRs else { return nil }
        return meta.openPRs.compactMap { pr in pr.label.map { SessionPR(label: $0, url: pr.pullURL) } }
    }

    // ctl sessions.transcript's bounds (ControlSessionsRead.maxLimit, entryChars, transcriptMaxChars, transcriptPage,
    // transcriptChunk); TranscriptReaderTargetTests holds them equal.
    /// The most entries one call gives; `tail` is clamped to 1...maxTail.
    public static let maxTail = 200
    /// The most characters of one entry's text.
    public static let entryChars = 2_000
    package static let maxChars = 200_000
    package static let pageBytes: UInt64 = 256 << 10
    package static let chunkBytes = 2 << 20

    /// The last `tail` entries (clamped to 1...maxTail) of the session's Claude Code transcript, oldest first: the main
    /// conversation only (a subagent's entries and Claude Code's own bookkeeping are left out), read from the
    /// transcript's last 256 KiB page and at most 200,000 characters of text, as ctl sessions.transcript reads it. One
    /// `dch --ls-json` in the row's socket dir gives the transcript; then a bounded read of the file. Blocking: call it
    /// off the main thread. [] when the transcript has no entries yet; nil when unknown: dch did not answer, the
    /// session is not listed or is not a Claude Code session dch mapped (no transcript path, a Codex session), or the
    /// transcript file cannot be found.
    public func entries(session: SessionRow, tail: Int) -> [TranscriptEntry]? {
        guard let json = DchCommand.runIsland(args: ["--ls-json"], env: DchCommand.listEnv(dir: session.dir), path: backend.path),
              let mapped = AgentTranscriptMapping.parse(json)[session.name] else { return nil }
        return Self.read(path: mapped.path, tail: min(max(tail, 1), Self.maxTail))
    }

    /// ControlSessionsRead.readTranscript's tail (no `since`): the last page, lines newest first until `tail` entries or
    /// `maxChars` characters, then oldest first and cut to `tail`. nil: the file is missing.
    package static func read(path: String, tail limit: Int) -> [TranscriptEntry]? {
        if case .page(let entries, _) = readPage(path: path, tail: limit, isCancelled: { false }) { return entries }
        return nil
    }

    /// What `readPage` found.
    package enum Page: Equatable {
        /// The entries (as `read` gives them) and ctl's `next`: the end of the last line read, plus one (the page's start
        /// when it holds no line).
        case page([TranscriptEntry], next: UInt64)
        /// The file is missing or cannot be read.
        case missing
        /// `isCancelled` said so, before the read or between two lines.
        case cancelled
    }

    /// `read` with ctl's `next` and a cancel check (ctl sessions.transcript's tail): `isCancelled` is asked before the
    /// read and before each line is decoded; `onDecode` is told of each line decoded (ctl's work counter).
    package static func readPage(path: String, tail limit: Int, isCancelled: () -> Bool, onDecode: () -> Void = {}) -> Page {
        guard !isCancelled() else { return .cancelled }
        var t = TranscriptTail(path: path, pageBytes: pageBytes)
        t.chunkBytes = chunkBytes
        t.maxLine = chunkBytes
        guard case .lines(let lines, _) = t.poll() else { return .missing }
        var picked: [[TranscriptEntry]] = []
        var count = 0, chars = 0
        for l in lines.reversed() {
            guard count < limit, chars < maxChars else { break }
            guard !isCancelled() else { return .cancelled }
            onDecode()
            let e = entries(l)
            picked.append(e)
            count += e.count
            for x in e { chars += x.text?.count ?? 0 }
        }
        let flat = Array(picked.reversed().joined())
        let next = lines.last.map { $0.range.upperBound + 1 } ?? t.earliestLoaded
        return .page(flat.count > limit ? Array(flat.suffix(limit)) : flat, next: next)
    }

    /// One line's main-thread entries, for both the tail and ctl's since reads: a sidechain (subagent) line and hidden
    /// noise give none.
    package static func entries(_ l: LineBuffer.Line) -> [TranscriptEntry] {
        let d: DecodedEntry = switch l {
        case .line(let data, let r): TranscriptDecoder.decode(line: data, source: r, cap: entryChars)
        case .oversized: TranscriptDecoder.decode(l)
        }
        guard d.sidechain == nil else { return [] }
        return d.items.compactMap { item in
            describe(item).map { TranscriptEntry(at: l.range.lowerBound, kind: $0.kind, text: $0.text.map { String($0.prefix(entryChars)) },
                                                 error: $0.error) }
        }
    }

    /// An item's ctl kind, text and error; nil for hidden noise. #2726: moved from ControlSessionsRead.describe, which
    /// forwards here, so ctl and the engine name entries the same way.
    package static func describe(_ item: DecodedEntry.Item) -> (kind: String, text: String?, error: Bool)? {
        switch item {
        case .hidden: return nil
        case .toolUse(_, let name, _): return ("tool_use", name, false)
        case .toolResult(_, let r): return ("tool_result", r.text.text, r.isError)
        case .block(let body, _):
            switch body {
            case .user(let c): return ("user", c.text, false)
            case .assistant(let c): return ("assistant", c.text, false)
            case .thinking: return ("thinking", nil, false)
            case .image: return ("image", nil, false)
            case .bash(let command, _, let output, let isError):
                return ("bash", [command, output?.text].compactMap { $0 }.joined(separator: "\n"), isError)
            case .diff(let tool, let path, _, _, let isError): return ("edit", "\(tool) \(path)", isError)
            case .read(let path, _): return ("read", path, false)
            case .search(let tool, let pattern, _, _, _): return ("search", "\(tool) \(pattern)", false)
            case .compaction(_, _, let summary): return ("compaction", summary?.text, false)
            case .notice(let s): return ("notice", s, false)
            case .thread(_, let title): return ("subagent", title, false)
            case .command(let name, let args): return ("command", [name, args].compactMap { $0 }.joined(separator: " "), false)
            case .card(let title, _, let body, _, let isError): return ("tool", [title, body?.text].compactMap { $0 }.joined(separator: "\n"), isError)
            case .failed(let reason, _): return ("unreadable", reason, true)
            }
        }
    }
}

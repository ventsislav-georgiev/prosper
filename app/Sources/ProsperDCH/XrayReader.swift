import Foundation
import ProsperEngineKernel

// #2709 (docs/prosper-as-library.md section 2.2, DCH `XrayReader`; section 3 step 9b3): what a host reads of a session's
// X-ray, over the host's dch: one cold one-shot read per call (`dch --xray NAME ... --json` in the row's socket dir,
// bounded and capped as the window's reads are, XrayPanels.runBounded), parsed by ProsperDCH's own parses (XrayRefs,
// XraySearch). The window's warm `--requests` child stays the app's. A session is named by its SessionRow; a result
// carries the text and ids dch gives, never a file path, a session id or a token. Synchronous: call it off main.
//
// #2712 (step 9b4): `questions(session:)`, over XrayTasks (moved here from ProsperApp with XrayMemory.cleanBody, as
// XrayBody): a session's open questions, each with the qid SessionActions.answer takes.

/// One open question of a session's X-ray (dch's `--questions` row, active or pending), as a host sees it.
public struct XrayQuestion: Equatable, Sendable {
    /// dch's question id: what `SessionActions.answer(session:qid:text:)` takes. Opaque; never a path or a session id.
    public let id: String
    /// The question: its whole description when dch gave one (cleaned, newlines kept, at most 16 KB), else its title.
    public let text: String
    /// The suggested answers (at most 8, each cleaned and capped); [] when none.
    public let options: [String]
    /// The answer the asker recommends, nil when none.
    public let recommended: String?

    package init(_ t: XrayTasks.Task) {
        self.init(id: t.id, text: t.description ?? t.title, options: t.options, recommended: t.recommended)
    }

    package init(id: String, text: String, options: [String], recommended: String?) {
        (self.id, self.text, self.options, self.recommended) = (id, text, options, recommended)
    }
}

/// One ref of a session's X-ray (dch's `refs`), as a host sees it. A `file` ref (a path) is never one.
public struct XrayRef: Equatable, Sendable {
    /// The ref as the session wrote it ("o/r#41", "PROJ-7", a commit's hex, a URL, a term), cleaned and capped.
    public let text: String
    /// dch's shape word: "issue", "pull", "ticket", "commit", "url" or "term"; "" for a shape this Prosper does not know.
    public let kind: String
    /// dch's title for it, "" when none.
    public let title: String
    /// How often the session mentioned it.
    public let count: Int

    package init(_ e: XrayRefs.Entry) {
        (text, kind, title, count) = (e.text, e.shape?.rawValue ?? "", e.title, e.count)
    }
}

/// Where `search` looks.
public enum XraySearchScope: Sendable, Equatable {
    /// The session's own history.
    case session
    /// The session's, then the other sessions of its project (dch 1.110.0 or later), each its own group.
    case project
}

/// One search hit.
public struct XraySearchHit: Equatable, Sendable {
    /// "user", "assistant" or "tool" (another word kept, capped).
    public let who: String
    /// The tool's name for a tool hit.
    public let tool: String?
    /// When it was said; nil when dch did not say.
    public let at: Date?
    /// The text around the match, cleaned (no leading cut mark).
    public let snippet: String

    package init(_ h: XraySearch.Hit) {
        who = OutsideText.shown(h.who, max: XraySearch.wordCap)
        tool = h.tool.map { OutsideText.shown($0, max: 40) }
        at = h.at
        snippet = OutsideText.shown(XraySearch.withoutLeadingEllipsis(h.snippet), max: XraySearch.snippetCap)
    }
}

/// Another session's hits in a `.project` search, named by its session name only.
public struct XraySearchGroup: Equatable, Sendable {
    public let session: String
    public let hits: [XraySearchHit]
    /// dch kept more hits than these.
    public let more: Bool
}

/// A search's answer: the session's own hits (newest first, at most 50) and, for `.project`, the other sessions' groups.
public struct XraySearchResult: Equatable, Sendable {
    public let hits: [XraySearchHit]
    /// dch found more than these.
    public let more: Bool
    /// dch stopped early (too much to read, too long); the hits shown stand.
    public let partial: Bool
    public let others: [XraySearchGroup]

    package init(_ s: XraySearch) {
        hits = s.hits.map(XraySearchHit.init)
        (more, partial) = (s.more, s.partial)
        others = s.others.map { g in
            XraySearchGroup(session: OutsideText.shown(g.session, max: 64), hits: g.hits.map(XraySearchHit.init), more: g.more)
        }
    }
}

/// Reads a session's X-ray refs and searches its history (docs 2.2). Reached from a started engine (`engine.xrayReader`).
public struct XrayReader: Sendable {
    /// The host's dch.
    package let backend: DchBackend
    /// The dch's version (`--version`, probed once per binary and mtime); nil: unknown, and nothing is read.
    package let version: @Sendable () -> [Int]?

    package init(backend: DchBackend, version: (@Sendable () -> [Int]?)? = nil) {
        let path = backend.path
        let probe: @Sendable () -> [Int]? = { DchCommand.probedVersion(path) }
        (self.backend, self.version) = (backend, version ?? probe)
    }

    /// X-ray's reads (`--xray NAME --json`) need dch 1.78.0 (XrayTabs.minimumDch, the app's gate).
    package static let minimumDch = [1, 78, 0]
    /// `--search -` reads the text from stdin from dch 1.84.0 (XrayTarget.stdinMinimum); an older dch searches for "-".
    package static let searchMinimumDch = [1, 84, 0]

    /// The session's refs in dch's order (latest mention first, terms last), file refs left out: `dch --xray NAME --json`
    /// (the chapters object; its `refs`). nil: a dch below 1.78.0 or of unknown version, a name dch would read as a
    /// flag, a failed or over-cap read, or no refs object.
    public func refs(session: SessionRow) -> [XrayRef]? {
        guard let name = Self.target(session), atLeast(Self.minimumDch) else { return nil }
        let r = Self.run(backend.path, ["--xray", name, "--json"], dir: session.dir, here: name)
        guard r.status == 0, let refs = XrayRefs.parse(r.out) else { return nil }
        return refs.ordered.filter { $0.shape != .file }.map(XrayRef.init)
    }

    /// The hits of `text` in the session's history: `dch --xray NAME --search - [--scope project] --json`, the text on
    /// stdin (never in ps). nil: a text dch refuses (2 to 200 bytes, no control character; queryOK), a dch below 1.84.0
    /// (below 1.110.0 for `.project`) or of unknown version, a name dch would read as a flag, a failed or over-cap read,
    /// or an answer that is not dch's search object.
    public func search(session: SessionRow, text: String, scope: XraySearchScope = .session) -> XraySearchResult? {
        guard Self.queryOK(text), let name = Self.target(session),
              atLeast(scope == .project ? XraySearch.scopeMinimum : Self.searchMinimumDch) else { return nil }
        let args = ["--xray", name, "--search", "-"] + (scope == .project ? ["--scope", "project"] : []) + ["--json"]
        let r = Self.run(backend.path, args, dir: session.dir, here: name, stdin: Data((text + "\n").utf8))
        guard r.status == 0, let s = XraySearch.parse(r.out) else { return nil }
        return XraySearchResult(s)
    }

    /// The session's open questions (active, then pending, in dch's order within each): `dch --xray NAME --questions
    /// --json` (NDJSON, XrayTasks.parse); [] when none is open. nil: a dch below 1.171.0 or of unknown version, a name dch
    /// would read as a flag, a failed or over-cap read, no header or another schema, or dch's own failure line (no rows,
    /// source "none" and a warn on a header that is neither stale nor refreshing: XrayPanelModel.parse's rule, #2215).
    /// No partial signal: a read dch cut short (the header's `partial` true, or no done line: XrayTasks.final false)
    /// returns the rows read so far, as a complete answer; a host cannot tell it from a whole one. (#2727)
    public func questions(session: SessionRow) -> [XrayQuestion]? {
        guard let name = Self.target(session), atLeast(Self.questionsMinimumDch) else { return nil }
        let r = Self.run(backend.path, ["--xray", name, "--questions", "--json"], dir: session.dir, here: name)
        guard r.status == 0 else { return nil }
        let t = XrayTasks.parse(r.out)
        guard t.schema == 1 else { return nil }
        if t.tasks.isEmpty, t.source == "none", t.headerWarn?.isEmpty == false, !Self.keptAnswer(r.out) { return nil }
        return t.questionGroups.first?.tasks.map(XrayQuestion.init) ?? []
    }

    /// `--questions` needs dch 1.171.0 (DchCtl.xrayQuestionsMinDch, the app's gate).
    package static let questionsMinimumDch = [1, 171, 0]

    /// The `--questions` header says "stale":true or "refreshing":true (dch 1.231.0, #2380): a kept answer, rows or none,
    /// is an answer (XrayPanelModel.staleHeader's test; a header over XrayTasks.maxLine or not an object: false).
    package static func keptAnswer(_ out: Data) -> Bool {
        struct Head: Decodable {
            let stale: Bool?, refreshing: Bool?
            enum K: String, CodingKey { case stale, refreshing }
            init(from d: Decoder) throws {   // each key on its own: a wrong type (a number, a string) reads as absent
                let c = try d.container(keyedBy: K.self)
                stale = try? c.decodeIfPresent(Bool.self, forKey: .stale)
                refreshing = try? c.decodeIfPresent(Bool.self, forKey: .refreshing)
            }
        }
        let end = out.firstIndex(of: 0x0A) ?? out.endIndex
        guard out.distance(from: out.startIndex, to: end) <= XrayTasks.maxLine,
              let h = try? JSONDecoder().decode(Head.self, from: out[out.startIndex..<end]) else { return false }
        return h.stale == true || h.refreshing == true
    }

    private func atLeast(_ minimum: [Int]) -> Bool { version().map { DchCommand.isAtLeast($0, minimum) } ?? false }

    /// The name an X-ray read names, nil for one dch would read as a flag (XrayTarget.of's rule).
    package static func target(_ session: SessionRow) -> String? {
        session.name.isEmpty || session.name.hasPrefix("-") ? nil : session.name
    }

    /// One X-ray dch run in `dir` (DCH_SOCKET_DIR), as XrayPanels.runBounded runs one: bounded at remoteTimeout, stdout
    /// capped at XrayReads.maxBytes (past it: DchCommand.overCap), `stdin` its whole stdin. (-1, no data): it never ran
    /// or timed out. #2743: `child` gets the run's pid and exit, so a cancel (XrayChild.cancel) SIGTERMs its dch.
    /// #3298: `here`: the session of this Mac the call names (DchHere); nil: the caller does not say.
    package static func run(_ path: String, _ args: [String], dir: String, here: String? = nil, stdin: Data? = nil,
                            child: XrayChild? = nil) -> (status: Int32, out: Data) {
        let env = DchHere.env(DchCommand.listEnv(dir: dir), names: here.map { [$0] } ?? [])
        if let f = DchCommand.callStandIn { return f(path, args, env).map { ($0.status, $0.out) } ?? (-1, Data()) }
        return runBounded(child, path, args, env, outputLimit: XrayReads.maxBytes, stdin: stdin)
    }

    /// One bounded dch run with env `env`: the exit is marked on `child` (#1380) and on `bounded`, so neither a cancel
    /// nor the timeout signals a reaped dch's pid (R1380-s1). #2743: moved from XrayPanels.runBounded (ProsperApp),
    /// which forwards; `run` above is this with the socket dir's env and XrayReads' cap.
    package static func runBounded(_ child: XrayChild?, _ path: String, _ args: [String], _ env: [String: String],
                                   timeout: TimeInterval = DchCommand.remoteTimeout, outputLimit: Int? = nil,
                                   terminate: @escaping @Sendable (pid_t) -> Void = DchCommand.sigkill,
                                   stdin: Data? = nil) -> (status: Int32, out: Data) {
        let r = DchCommand.bounded(timeout, terminate: terminate) { onPid, onExit in
            DchCommand.runCapturingBoth(args: args, env: env, path: path, onPid: { onPid($0); child?.started($0) },
                                        onExit: { onExit(); child?.reaped() },
                                        outputLimit: outputLimit.map { ($0, terminate) }, stdin: stdin)
        }
        return r.map { ($0.status, $0.out) } ?? (-1, Data())
    }

    /// dch's xray_search_ok (rframe.c:591-604): 2 to 200 bytes of UTF-8, no cp_ctl code point (cp_ctl, rframe.c:75-81:
    /// C0, DEL, C1, U+202A-E, U+2066-9, U+200E/F, U+061C, U+2028/9). A Swift String is valid UTF-8 already.
    /// #2709: moved from DchCtl.searchOK (ProsperApp), which forwards.
    package static func queryOK(_ t: String) -> Bool {
        (2...200).contains(t.utf8.count) && !t.unicodeScalars.contains { c in
            let v = c.value
            return v < 0x20 || (0x7f..<0xa0).contains(v) || (0x202a...0x202e).contains(v) || (0x2066...0x2069).contains(v)
                || v == 0x200e || v == 0x200f || v == 0x061c || v == 0x2028 || v == 0x2029
        }
    }

    /// --ref's text (amendment 4): 1-256 bytes of UTF-8, no C0, DEL, C1 or bidi control
    /// (U+200E/F, U+202A-E, U+2066-9), and (#1247, dch's cp_ctl) U+061C, U+2028, U+2029.
    /// #2755: moved from DchCtl.refOK (ProsperApp), which forwards.
    package static func refOK(_ t: String) -> Bool {
        (1...256).contains(t.utf8.count) && !t.unicodeScalars.contains { c in
            let v = c.value
            return v < 0x20 || (0x7f..<0xa0).contains(v) || v == 0x200e || v == 0x200f
                || (0x202a...0x202e).contains(v) || (0x2066...0x2069).contains(v) || v == 0x061c || v == 0x2028 || v == 0x2029
        }
    }

    /// --chapter's anchor, as --xray --json gives it (amendment 4): [A-Za-z0-9:_.-], 1-128 bytes.
    /// #2755: moved from DchCtl.anchorOK (ProsperApp), which forwards; XrayChapters checks `response_from` with it.
    package static func anchorOK(_ a: String) -> Bool {
        (1...128).contains(a.utf8.count) && a.utf8.allSatisfy { b in
            (0x30...0x39).contains(b) || (0x41...0x5a).contains(b) || (0x61...0x7a).contains(b) || [0x3a, 0x5f, 0x2e, 0x2d].contains(b)
        }
    }
}

/// #2709: an X-ray answer's checks (design 4 of #2024), moved from XrayPanelModel (ProsperApp's XrayAnswer.swift), whose
/// names forward: the Questions tab, an extension's answer and a host's SessionActions.answer make the same ones.
package enum XrayAnswerRules {
    /// The answer verb's dch (1.189.0): `--answer <qid> -` reads the ruling from stdin.
    package static let minimumDch = [1, 189, 0]
    package static let answerMax = 4000

    /// Design 4: a qid dch takes: 1 to 32 of [A-Za-z0-9._-], not starting with "-".
    package static func qidOK(_ q: String) -> Bool {
        (1...32).contains(q.utf8.count) && !q.hasPrefix("-")
            && q.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    /// Design 4's field check on the trimmed text: nil sendable; "" empty (Send off, no line); else the line.
    package static func answerCheck(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "" }
        let n = t.utf8.count
        if n > answerMax { return "The answer is \(n) bytes: at most \(answerMax)" }
        // LF and tab stay (a pasted ruling keeps its lines); any other unseen scalar, NUL included, is refused, never cleaned
        if t.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && OutsideText.isUnseen($0) }) { return "The answer has a hidden character" }
        return nil
    }
}

/// One read's dch child, for the SIGTERM a cancel sends (as DchActionRunner.signal). A cancel before the launch
/// signals at the launch; never once the child is reaped (its pid may be reused). #2743: moved from ProsperApp
/// (AgentWindow/XrayPoller.swift), so the engine's runs cancel their dch as the app's do.
package final class XrayChild: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?
    private var done = false
    private var cancelled = false
    private let signal: @Sendable (pid_t) -> Void

    package init(signal: @escaping @Sendable (pid_t) -> Void = { _ = Darwin.kill($0, SIGTERM) }) { self.signal = signal }

    package func started(_ p: pid_t) { lock.withLock { pid = p; if cancelled, !done { signal(p) } } }
    /// Called from runCapturingBoth's onExit (#1380), the termination handler, not after the call returns.
    package func reaped() { lock.withLock { done = true } }
    /// #3173: cancelled before its dch started: the caller starts none.
    package var isCancelled: Bool { lock.withLock { cancelled } }
    package func cancel() { lock.withLock { if !cancelled, !done, let p = pid { signal(p) }; cancelled = true } }
}

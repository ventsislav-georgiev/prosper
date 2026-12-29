import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #2695 (docs/prosper-as-library.md section 3 step 5, phase 5c3): XraySearch, its parse and caps are ProsperDCH's
/// (ProsperDCH/Xray/XraySearchParse.swift). What stays here is drawn: the moment and header words (XrayTaskRow.age), the
/// sidebar row a group opens (AgentSidebar), the drawn row and the panel model's search.
extension XraySearch {
    /// #1611: the "first mentioned" and "latest" lines (dch 1.111.0), each "<label> in <session>, <age>: <snippet>".
    func moments(now: Date) -> [String] {
        [("first mentioned", first), ("latest", latest)].compactMap { label, m in
            guard let m else { return nil }
            let age = XrayTaskRow.age(m.at, now: now)?.short
            let session = m.session.isEmpty ? "" : " in " + OutsideText.shown(m.session, max: 64)
            return label + session + (age.map { ", " + $0 } ?? "") + ": "
                + OutsideText.shown(Self.withoutLeadingEllipsis(m.snippet), max: 240)
        }
    }

    /// #1611: a group's header, the #1589 card's words ("also discussed in api-qa, 2h"; its last_active, else its newest hit).
    static func header(_ g: Group, now: Date) -> String {
        alsoDiscussed(g.session, at: g.lastActive ?? g.hits.compactMap(\.at).max(), now: now)
    }

    /// #1589's header words (XrayRefPopover.sessionHeader), shared with the Search groups: "also discussed in api-qa, 2h"
    /// (no age: the name alone). Here, not on the View, so it is not main-actor isolated.
    static func alsoDiscussed(_ name: String, at: Date?, now: Date) -> String {
        let age = XrayTaskRow.age(at, now: now)?.short
        return "also discussed in " + OutsideText.shown(name, max: 64) + (age.map { ", " + $0 } ?? "")
    }

    /// #1611: "open that session": a local sidebar row whose Claude session id (live) or agent id (History) is the
    /// group's session_id; with no id, the live row of that name (dch #493: an id never falls back to a name).
    static func row(_ g: Group, in rows: [AgentSidebar.Row]) -> AgentSidebar.RowID? {
        if let id = g.sessionID, !id.isEmpty {
            // #1991: dch 1.174.0 answers an ended Codex with its thread id
            return rows.first { $0.session?.claudeSessionID == id || $0.record?.agent?.sessionID == id || $0.record?.codex?.threadID == id }?.id
        }
        return rows.first { $0.session?.key.name == g.session }?.id
    }
}

/// One hit as drawn and spoken: who said it (You, Reply, the tool's name), its age, the text around the match.
struct XraySearchRow: Equatable {
    let who: String
    let age: String?
    let snippet: String
    let spoken: String
    /// #1611: dch 1.111.0 marked this hit the answer (drawn as answerMark).
    let answer: Bool
    static let answerMark = "answer"

    init(_ h: XraySearch.Hit, now: Date) {
        switch h.who {
        case "user": who = "You"
        case "assistant": who = "Reply"
        default: who = OutsideText.shown(h.tool ?? (h.who.isEmpty ? "Output" : h.who), max: 40)
        }
        let a = XrayTaskRow.age(h.at, now: now)
        age = a?.short
        snippet = OutsideText.shown(h.snippet, max: 240)
        let said = OutsideText.shown(XraySearch.withoutLeadingEllipsis(h.snippet), max: 240)
        answer = h.answer
        spoken = [who, a?.spoken, h.answer ? "the answer" : nil, said].compactMap { $0 }.joined(separator: ", ")
    }
}

extension XrayPanelModel {
    /// #1355: Return in the Search field. A query DchCtl.searchOK refuses runs nothing and says why; a good one cancels
    /// the read in flight (its dch is SIGTERMed, as on a session switch) and runs one search read through XrayPanels.run,
    /// the Tasks target (a local name or remote "host:name"). The poller never runs it (XrayPoller.tick).
    /// #1611: on dch 1.110.0+ (XraySearch.scoped) the read asks `--scope project`, so other sessions' hits come grouped.
    /// A remote host answers by its own release (dch README "host answers by its own release"): an older host's dch
    /// refuses `--scope` with exit 1, so a remote scoped read that exits 1 runs once more unscoped; only if that answers
    /// (exit 0) does this panel stay unscoped after (`unscopedHost`). Exit 1 again (no session, no corpus, no --search) is
    /// another cause: the panel stays scoped (R1611-a; Run carries no stderr, so the retry is the evidence).
    /// #1621: the one scope decision: the read and the field's accessibility label both use it.
    var searchScoped: Bool { XraySearch.scoped(XrayPanels.probed?.version) && !unscopedHost }
    var searchFieldLabel: String { searchScoped ? "Search this project" : "Search this session" }

    func runSearch() {
        guard DchCtl.searchOK(query) else { searchNote = XraySearch.badQuery; return }
        guard let dch, let run else { return }
        cancel()
        searchNote = nil
        // #2259: the same query again keeps its hits under "Updating…" until it answers (R2); another query's hits are
        // not its answer: they go, "Reading…" until it answers (as the phone)
        if searchedQuery != query { put(\.search, nil) }
        searchedQuery = query
        mark(.search, false, final: false)
        let env = target.env, (text, input) = target.viaStdin(query, version: XrayPanels.probed?.version)
        let scoped = searchScoped
        let a = target.searchArgs(text, scope: scoped ? "project" : nil, dch: XrayPanels.hostVersion), plain = target.searchArgs(text, dch: XrayPanels.hostVersion), remote = target.dir == nil
        reading = Task { [weak self] in
            var r = await XrayPanels.stdin.withValue(input) { await run(dch, a, env) }
            if scoped, remote, r.status == 1, !Task.isCancelled {
                r = await run(dch, plain, env)   // remote: the text is in argv, no stdin
                // R1611-a: the plain read answering is what shows the host refused --scope; exit 1 again is another cause
                if r.status == 0 { self?.unscopedHost = true }
            }
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            self.takeSearch(r)
            self.landed()
        }
    }

    /// As take: exit 4 or 7 (or a remote -1) keeps the last hits and says "host unreachable"; exit 1 (the host's dch does
    /// not know --search, or no corpus) or 6 (refused) leaves no Search tab; any other answer replaces the hits, and a
    /// failed one (exit 2, 3, a local -1, bad JSON) says so. #1407: an over-cap answer (overCap) says it was too large.
    /// #2259 (R2, R3): an answer swaps the hits in one step; a failed or over-cap one keeps the shown hits (the same
    /// query's: runSearch cleared another's) and says so.
    func takeSearch(_ r: (status: Int32, out: Data)) {
        keepShown(.search)   // #2259: the read is over: no "Updating…"
        if unreached(r.status) { unreachable = true; return }
        unreachable = false
        if r.status == 1 || r.status == 6 {
            (searchable, search) = (false, nil)
            // R1355-i1: said where the strip lands; #1991: a Codex rollout dch could not read says so
            searchGone = r.status == 1 ? (corpus?.rolloutWhy == nil ? XraySearch.cannotSearch : noCorpusNote) : XraySearch.refused
            return
        }
        // #1407: this answer was too large; unlike exit 6 (the host never answers this form) another text may fit, so the tab stays
        if r.status == XrayPanels.overCap { searchNote = XraySearch.tooLarge; return }
        guard r.status == 0, let hits = XraySearch.parse(r.out) else { searchNote = "The search failed"; return }
        search = hits
    }

    /// The Search tab's faint lines: dch's "more" and "partial", then "host unreachable".
    var searchFooter: [String] { (search?.footer ?? []) + memoryFooter }
    /// #2406: the neutral "the 50 newest are shown", drawn as an info item (footerBar's `info:`).
    var searchInfo: [String] { search?.capNote ?? [] }
}

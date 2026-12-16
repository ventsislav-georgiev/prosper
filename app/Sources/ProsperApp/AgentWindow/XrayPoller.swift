import AppKit
import ProsperDCH

// #1368 (#1346 P3b, design 3.4, 3.5, 3.9): the Tasks poller. While the drawer shows the Tasks tab for a live session in
// a visible window, `--tasks` is read again every 5 s (local) or 15 s (remote: each read dials the host). Never while
// hidden; one read in flight (a tick while it runs is skipped, never queued); closing the panel or switching the pane
// to another session cancels the read (the product runner SIGTERMs its dch); an ended session keeps its one open read.
// #1381 (design 2.2 / 3.4): the Memory tab the same way every 30 s, sharing the one read in flight with Tasks.
// #1389: Prompts and Responses from dch's chapters (`--xray <n> --json`) at the Tasks cadence, 5 s local, 15 s remote.
// #1415 (gate A): the Refs tab reads that same `--json` every 30 s (Memory's cadence) while it is shown and live; a
// Transcript pane keeps only its refs (its chapters are its own), a dch-chapters pane takes both.
// #1475 c: a follow that carries Tasks and Memory (dch 1.91.0) stops their polls while it runs.
// #1636: while a form's answer is byte-identical the spacing doubles (5, 10, 20, 40, 60 s; remote 15, 30, 60; Memory 30,
// 60): a changed answer, a tab switch, or the drawer hidden and shown again goes back to the base. Only a status 0
// answer backs off: any other status (a repeated unreachable) keeps the base spacing, so a host that is back shows at once.
// #1974: the Questions tab reads `--questions` every 30 s (Memory's cadence) while it is shown and live; a follow never
// carries questions (dch refuses `--follow --questions`), so this poll runs beside one too.
// #2145: Questions and Schedules show in the bottom pane (`below`), beside a top tab: the Questions poll keeps its own
// 30 s clock (lastQuestions) and goes first when due; the top tab's polls keep theirs (lastRead).
// #2517: the Questions poll has its own read in flight (questionsReading): a due one starts beside the open's reads or the
// top tab's poll, never queued behind them or behind the drawer's first draw (the follow's first snapshot).
// #2210 (operator 2026-11-30, "make this working robust and fast"): the Questions poll never gives up. A failed read
// (a non-zero exit but 2, a timeout, no header, dch's own failure line) keeps the rows and is read again at 2, 5, then
// 15 s, then the 30 s cadence; a refusal (exit 2, another schema) and an empty list keep the 30 s poll. All of it only
// while the bottom pane shows Questions (hidden: no read at all).
// #2268 (operator 2026-12-01, a large remote Tasks list flipping to Claude's own list and to "Tasks unavailable"): Tasks
// the same way. A failed read (any non-zero exit but a refusal's 2 or 6, a local timeout, no header, an answer with dch's
// "tasks_command:" warn) keeps the rows and is read again at 2, 5, then 15 s, then the Tasks cadence; a refusal or an
// over-cap answer stops the poll as before (design 3.9, #1407).

/// #1636: per poll form ("t" Tasks, "m" Memory, "r" Refs, "c" chapters, #1974 "q" Questions): the last answer (status, hash, byte count) and how many identical ones followed.
struct XrayQuiet {
    private var runs: [String: Int] = [:]
    private var last: [String: (status: Int32, hash: Int, count: Int)] = [:]   // a hash, not the bytes (Tasks is up to ~1.3 MB)
    static let cap: TimeInterval = 60

    mutating func note(_ key: String, _ r: (status: Int32, out: Data)) {
        var h = Hasher(); r.out.withUnsafeBytes { h.combine(bytes: $0) }   // every byte: Data.hashValue stops at byte 80
        let now = (status: r.status, hash: h.finalize(), count: r.out.count)
        if r.status == 0, let l = last[key], l.status == 0, l.hash == now.hash, l.count == now.count { runs[key] = min((runs[key] ?? 0) + 1, 4) } else { runs[key] = 0 }
        last[key] = now
    }
    /// #2380: a refreshing answer is not settled: its identical repeats never stretch the poll.
    mutating func settle(_ key: String) { runs[key] = 0; last[key] = nil }
    func spacing(_ key: String, base: TimeInterval) -> TimeInterval { min(base * Double(1 << (runs[key] ?? 0)), max(base, Self.cap)) }
    mutating func reset() { runs = [:]; last = [:] }
}

extension XrayPanelModel {
    /// Design 3.4 / 3.5: Tasks (#1389: and dch's chapters) 5 s for a local session, 15 s for a remote one; Memory 30 s
    /// (#1381, design 2.2).
    var interval: TimeInterval {
        // #2268: after failed Tasks reads, 2, 5, then 15 s; then the base cadence (an identical failure never stretches it)
        if quietKey == "t", tasksFails > 0 {
            return Self.questionsBackoff.indices.contains(tasksFails - 1) ? Self.questionsBackoff[tasksFails - 1] : target.dir == nil ? 15 : 5
        }
        return quiet.spacing(quietKey, base: loaded && (tab == .memory || tab == .refs) ? 30 : target.dir == nil ? 15 : 5)
    }
    var quietKey: String {
        loaded && tab == .memory ? "m" : loaded && tab == .refs ? "r" : tab == .prompts ? "c" : "t"
    }
    /// #1974, #2145: the Questions poll's spacing (30 s, its quiet backoff), on its own clock. #2210: after failed reads
    /// 2, 5, then 15 s (questionsBackoff), then 30 s flat (an identical failure never stretches it).
    var questionsInterval: TimeInterval {
        guard questionsFails > 0 else { return quiet.spacing("q", base: 30) }
        return Self.questionsBackoff.indices.contains(questionsFails - 1) ? Self.questionsBackoff[questionsFails - 1] : 30
    }
    /// #2210: the retries after a failed Questions read; past them with no answer ever, "Questions unavailable".
    static let questionsBackoff: [TimeInterval] = [2, 5, 15]
    /// #2380 (dch #856): a refreshing answer is re-read after 0.5 s, then 1 s, then 3 s (each after the previous answer);
    /// at most this many, and none after the first answer that does not say refreshing.
    static let questionsRefreshDelays: [TimeInterval] = [0.5, 1, 3]

    /// One tick (the product's ticker fires each second; rows call it with an injected clock).
    func tick() {
        guard !stopped else { return }
        // #2373: the bottom pane's tab is not the panel's: a switch there begins (or a hidden drawer ends) a show here
        readyTick()
        // #1475: a follow goes on (hidden keeps it)
        guard isCurrent() else { quiet.reset(); return cancel() }   // hidden by a selection change: SIGTERM; read again on return
        // #1475: a follow with no snapshot past the bound: today's reads instead
        if let f = follow, f.state == nil, let t = followSince, now().timeIntervalSince(t) >= DchCommand.remoteTimeout { return giveUpFollow() }
        // #1475 a2 (QA r1436 s2): a follow that ended after its snapshot (a dropped link, a serve restart or eviction):
        // the rows stay and the polls resume (the next open follows again)
        // #2259 (R3): the rows it drew are the last whole list: no "Updating…" over them
        if let f = follow, let st = f.state, !f.running { detachFollow(); takeFollow(st, ended: true); for t in pending where t != .search { keepShown(t) }; awaitFollow = [] }   // #2259 (QA n2): a search in flight settles in takeSearch / cancel
        let s = paneState()
        if !s.visible { quiet.reset() }   // #1636: shown again: the base spacing
        if let u = answerLineUntil, now() >= u { (answerLine, answerLineUntil) = (nil, nil) }   // #2024: the 6 s line, on this ticker
        let below = self.below()   // #2145: the bottom pane's Questions or Schedules
        // #2380: a hidden panel or tab leaves no re-read pending
        if !(s.visible && below == .questions && XrayPanels.questionsTab()) { armRearm() }   // #2382: before the clear
        if !(s.visible && below == .questions && XrayPanels.questionsTab()) { questionsRefreshAt = nil }
        else if questionsRearm {   // #2382: shown again: a refreshing answer still shown, its chain not over: read at once
            questionsRearm = false
            if questionsShownRefreshing { questionsRefreshAt = now() }
        }
        if s.visible, tab == .tasks || below == .questions || tab == .memory || stopped(tab) || below == .schedules && stopped(.schedules) { agesTick() }   // #1972 (QA f2): ages move on a quiet ledger; #2259: staleLine
        if s.visible { prsTick() }   // #2229: the PRs tab's "Status from <age> ago" moves with the minute (one comparison)
        if s.visible, below == .schedules { schedulesTick() }   // #2014: the countdowns, on this ticker (no timer of their own)
        else if schedules != nil { schedulesExpiryTick() }   // #2182: the always-drawn "Schedules N" title drops at an expiry
        guard s.visible, let dch, let run else { return }
        // #1974: never carried by the follow. #2210: polled whatever the last read said (a failure, an empty list, a refusal)
        // #2392: and while the bottom is folded: its row's dot (questionsOpen) is drawn from this poll, at its cadence
        let asked = (below == .questions || bottomFolded()) && XrayPanels.questionsTab()
        // #2517: the Questions read has its own slot (questionsReading): when due it starts beside the open's reads or the
        // top tab's poll, never behind them (the open's reader snapshot beside a follow, seconds on a big transcript, held
        // a 2 s retry or a 0.5 s refresh), and never waits for the drawer's first draw (loaded: the follow's snapshot).
        // With no read out and the open unanswered, readBoth below reads Questions with the rest, as before.
        if asked, s.live, questionsReading == nil, answered || reading != nil {
            // #2380: a refreshing answer's re-read, when due; it moves lastQuestions
            if let t = questionsRefreshAt, now() >= t { return readQuestions(dch, run, again: true) }
            // #2145: the bottom pane's Questions, on its own clock, before the top tab's read
            if now().timeIntervalSince(lastQuestions) >= questionsInterval { return readQuestions(dch, run) }
        }
        guard reading == nil else { return }
        // ended: the open read was its one read; a Memory tab gone (a failed read) is not polled again
        // #1389: Prompts polls dch only on a dch-chapters pane whose read answered (a Transcript pane never)
        // #1475: a follow keeps both live: no chapters or Refs poll beside it
        // #2259: a failed read keeps the rows (R3), so `refused` (not the rows going) ends these polls, as before
        let prose = tab == .prompts && dchChapters != nil && fromDch() && follow == nil && !refused.contains(.prompts)
        let refsShown = tab == .refs && refs != nil && follow == nil && !refused.contains(.refs)   // #1415: only while Refs is the shown tab (gate A keeps it nil)
        let streamed = follow?.carriesTasks == true   // #1475 c: the follow carries Tasks and Memory: no poll beside it
        // #1976: an open drawn early (kept rows, its tab answered) whose reads a cancel left out still reads them all
        guard !loaded || !answered || s.live && (!streamed && (tab == .tasks || tab == .memory && memory != nil && !refused.contains(.memory)) || asked || prose || refsShown) else { return }
        // #2332: the top folded to its strip: no read for its tab (the open's reads still run: the strip's counts); the
        // first tick it shows again reads once, at once
        if loaded, answered, !above() { topFolded = true; return }
        if topFolded { (topFolded, lastRead) = (false, .distantPast) }
        guard !loaded || !answered || s.live && (!streamed && (tab == .tasks || tab == .memory && memory != nil && !refused.contains(.memory)) || prose || refsShown) else { return }
        // #2373: the open's reads that a cancel left out (hidden before they answered) start again at once on return,
        // not at the poll's next 5 s / 15 s; the steady polls keep their cadence
        guard !answered || now().timeIntervalSince(lastRead) >= interval else { return }
        // design 3.9: no Tasks retry after a refusal until the dch path's mtime moves (#2268: a failure retries, interval)
        if tab == .tasks, tasksStopped { return }   // #2259 (QA n1): one condition with stopped(.tasks)
        if !answered { readBoth() } else if !loaded {} else if tab == .memory { readMemory() } else if prose || refsShown { readChapters(dch, run) }
        else { readTasks(dch, run) }
    }

    private func readTasks(_ dch: String, _ run: @escaping XrayPanels.Run) {
        lastRead = now()
        let env = target.env, a = target.args("tasks"), first = firstFill(.tasks)   // #2519: timed only as a first fill
        reading = Task { [weak self] in
            // #2091: off main. #2391 (QA v1214 n1): plain parsed, not readFresh: this poll never runs beside a follow
            // that carries Tasks, so no #2184 hold applies to its answer.
            let (r, p) = await XrayPanelModel.pollRead(.tasks, run, dch, a, env, first: first)
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            self.quiet.note("t", r)
            self.take(p)
            self.landed()
        }
    }

    /// #1974: one `--questions` read (the 30 s poll while the Questions tab shows). #2145: on its own clock.
    /// #2380: `again`: a refreshing answer's re-read (the chain goes on); any other read starts a new chain.
    func readQuestions(_ dch: String, _ run: @escaping XrayPanels.Run, again: Bool = false) {
        lastQuestions = now()
        questionsRefreshAt = nil
        questionsRearm = false
        if !again { questionsRefreshes = 0 }
        let env = target.env, a = target.args("questions"), first = firstFill(.questions)   // #2519: timed only as a first fill
        // #2517: its own slot, not `reading`: no top read waits behind it, nor it behind one. A pending Memory read
        // (landed) is the top read's to run, so this end runs none
        questionsReading = Task { [weak self] in
            let (r, p) = await XrayPanelModel.pollRead(.questions, run, dch, a, env, first: first)   // #2091: off main
            guard !Task.isCancelled, let self else { return }
            self.questionsReading = nil
            if p.refreshing { self.quiet.settle("q") } else { self.quiet.note("q", r) }   // #2380
            self.take(p)
            self.openStep(tasksIn: false)   // #2517: an open not drawn yet (the follow's snapshot out) draws at this answer, as readBoth's
        }
    }

    /// #1974: as take, for the Questions tab (#2210: takeQuestions(_ p:)).
    func takeQuestions(_ r: (status: Int32, out: Data)) { take(Self.parse(.questions, r)) }

    /// #2210: one Questions read, by its outcome (XrayParsed.Outcome). An answer replaces the rows (an empty list: none,
    /// "No questions"), with dch #789's stale age; a refusal says "Questions unavailable" (rows already shown stay); a
    /// failure keeps whatever is shown (rows, "No questions", Reading…) and counts toward the backoff, and only once the
    /// retries ran out with no answer ever heard says unavailable. Exit 4 or 7 (a remote -1) also says "host unreachable".
    func takeQuestions(_ p: XrayParsed) {
        put(\.unreachable, unreached(p.status))
        switch p.outcome {
        case .answer:
            put(\.questionsFails, 0)
            land(.questions, final: p.final, ended: true, empty: p.tasks == nil) {   // #2259: a partial answer leaves the shown list (or Reading…)
                put(\.questions, p.tasks)
                let since: Date? = p.stale || p.refreshing ? p.age.map { now().addingTimeInterval(-TimeInterval($0)) } ?? Date.distantPast : nil
                put(\.questionsStaleSince, since)
                questionsShownRefreshing = p.refreshing   // #2382
                questionsGoodAt = since ?? now()   // #2215: the shown answer's time, for a failure past the retries
                // #2380: a whole refreshing answer is read again; one that is not (or a partial one) ends the chain
                if p.final, p.refreshing, questionsRefreshes < Self.questionsRefreshDelays.count {
                    questionsRefreshAt = now().addingTimeInterval(Self.questionsRefreshDelays[questionsRefreshes])
                    questionsRefreshes += 1
                } else if p.final, !p.refreshing { questionsRefreshes = 0 }
            }
            // #2199: a whole read of a live local session is a count the sidebar row keeps; a partial one, a failure, a
            // cached (stale, #2210) one, or a remote or History target is none
            if p.final, !p.stale, !p.refreshing, let n = p.open, let dir = target.dir, !target.record {
                Self.noteCounts(AgentSessionKey(dir: dir, name: target.name), n)
            }
        case .refused:
            put(\.questionsFails, 0)
            questionsRefreshAt = nil
            land(.questions, failed: true) {}
        case .failed:
            questionsRefreshAt = nil
            put(\.questionsFails, min(questionsFails + 1, Self.questionsBackoff.count + 1))
            keepShown(.questions)   // #2259 (R3)
            if questionsFails > Self.questionsBackoff.count, !has(.questions), !heard.contains(.questions) { mark(.questions, true) }
            // #2215 (QA n1): past the 2/5/15 s retries, the answer still shown (rows or "No questions") says its age
            if questionsFails > Self.questionsBackoff.count, let t = questionsGoodAt { put(\.questionsStaleSince, t) }
        }
    }

    /// #1389: one chapters read (`--xray <n> --json`), labelled as Tasks' (takeChapters); #1415: a Transcript pane's
    /// keeps the refs alone (takeRefs).
    func readChapters(_ dch: String, _ run: @escaping XrayPanels.Run) {
        lastRead = now()
        let env = target.env, a = target.chaptersArgs, refsOnly = !fromDch(), key = quietKey, refs = XrayPanels.refsTab()
        let first = firstFill(tab)   // #2519: the shown Prompts or Refs tab's; timed only as a first fill
        reading = Task { [weak self] in
            let (r, p) = await XrayPanelModel.pollRead(refsOnly ? .refs : .chapters, run, dch, a, env, refs: refs, first: first)   // #2091
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            self.quiet.note(key, r)
            self.take(p)
            self.landed()
        }
    }

    /// #1407: an over-cap answer (XrayPanels.overCap) is a refusal here, as exit 6: no chapters, and no re-read.
    /// #1389, as take: exit 4 or 7 (or a remote -1) keeps the rows and says "host unreachable"; any other answer
    /// replaces them, so exit 1 (the host's dch does not know the form), 6 (refused) or bad JSON leaves no Prompts or
    /// Responses tab (nil), and with the tab gone the tick reads no more chapters.
    func takeChapters(_ r: (status: Int32, out: Data)) { take(Self.parse(.chapters, r, refs: XrayPanels.refsTab())) }

    /// #1415: a Transcript pane's `--json` read: its refs only, by takeChapters' rules (4/7 keep the rows).
    func takeRefs(_ r: (status: Int32, out: Data)) { take(Self.parse(.refs, r)) }

    /// #1381: one `--memory` read in `reading` (the tab switch's, the pending one, the 30 s poll). A host that did not
    /// answer (4, 7, a remote -1) keeps the rows and says "host unreachable", as Tasks; any other answer clears that line
    /// (#1353, R1381-i1: the host answered) and replaces the Memory tab (nil: none).
    func readMemory() {
        guard let dch, let run else { return }
        lastRead = now()
        let env = target.env, a = target.args("memory"), first = firstFill(.memory)   // #2519: timed only as a first fill
        reading = Task { [weak self] in
            let (r, p) = await XrayPanelModel.pollRead(.memory, run, dch, a, env, fresh: true, first: first)   // #2091: off main; #2391: fresh
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            self.quiet.note("m", r)
            self.put(\.unreachable, self.unreached(r.status))
            if !self.unreachable { self.take(p) } else { self.land(.memory, failed: true) {} }   // #2182; #2259: rows stay
            self.pendingMemory = false   // this read answered the switch
            self.landed()
        }
    }

    /// After a read: R1352-i1's pending Memory read, once. #2182: the shown tab stays (it always is in the strip).
    func landed() {
        guard pendingMemory else { return }
        pendingMemory = false
        if tab == .memory, !stopped { readMemory() }
    }

    /// Design 3.5: exit 4 or 7, or a remote read's -1 (timed out dialling): the host did not answer.
    func unreached(_ status: Int32) -> Bool { status == 4 || status == 7 || status == -1 && target.dir == nil }

    /// Design 3.5 / 3.9: exit 4 or 7, or a remote read's -1 (timed out dialling), keeps the rows and says "host
    /// unreachable" (the poll goes on); any other answer replaces the Tasks tab (nil: none, so exit 6 or "does not know"
    /// removes it), an over-cap answer (#1407) is a refusal that is not read again while the panel is open, and a refusal
    /// (exit 2, 6) stops the reads until the mtime moves; #2268: any other failure (exit 1, 3, a local -1, a
    /// tasks_command warn) is retried (tasksFailed).
    func take(_ r: (status: Int32, out: Data)) { take(Self.parse(.tasks, r)) }

    /// #2091: an answer parsed (XrayPanelModel.parse, off main in the reads) by its kind's rules above; only put() and
    /// the published writes run here, on main.
    func take(_ p: XrayParsed) {
        if p.kind == .questions { return takeQuestions(p) }   // #2210
        if p.kind != .memory, unreached(p.status) {   // Memory's caller decides (readMemory)
            unreachable = true
            // #2182: no rows to keep: the tab says unavailable, not loading for good
            let tabs: [XrayTab] = switch p.kind {
            case .tasks: [.tasks]
            case .refs: [.refs]
            case .memory, .questions, .schedules: []   // their own takes decide (#2389: readBoth's earlySchedules takes exit 0 only)
            case .chapters: p.refsRead ? [.prompts, .refs] : [.prompts]
            }
            for t in tabs { land(t, failed: true) {} }   // #2259 (R3): rows shown stay, without "Updating…"
            return
        }
        switch p.kind {
        case .tasks:
            put(\.unreachable, false)
            if p.outcome == .failed { return tasksFailed(p.tasks, why: p.why) }   // #2268
            tasksAnswered()
            failed = p.status != 0
            // #1972: an unchanged poll publishes nothing. #2182; #2183, #2259: a partial or cut read never replaces the
            // rows (Reading… / Updating…); a failed one keeps them (R3)
            land(.tasks, failed: failed, final: p.final, ended: true, fresh: p.fresh, empty: p.tasks == nil) { put(\.tasks, p.tasks) }   // #2391, #2525
            if p.status == XrayPanels.overCap { tasksRefused = true }   // #1407: no Tasks read again until the panel is reopened
            if failed { failedMtime = dch.flatMap(mtime) }
        case .questions: break   // #2210: takeQuestions(_ p:), above
        case .memory:
            if p.status == 1 || p.status == 6 || p.status == XrayPanels.overCap { refused.insert(.memory) }   // #2259 (QA n2): as chapters: rows stay, no poll
            land(.memory, failed: p.status != 0, final: p.final, ended: true, fresh: p.fresh, empty: p.memory == nil) { takeMemory(p.memory) }   // #2259, #2391, #2525
        case .chapters:
            put(\.unreachable, false)
            // #1972: each through put: a poll's unchanged answer publishes nothing (no redraw, nothing moves)
            // #2182: exit not 0, bad JSON or over the cap (parse leaves it nil); #2259: shown rows stay then (R3)
            if p.chapters == nil { refused.insert(.prompts) }
            land(.prompts, failed: p.chapters == nil) {
                put(\.dchChapters, p.chapters)
                chapterAnchors = p.anchors   // #1472, #1475: every read's, not the open's alone
                put(\.corpus, p.corpus)   // #1566: the header's label, from the same bytes
            }
            if p.refsRead { if p.refs == nil { refused.insert(.refs) }; land(.refs, failed: p.refs == nil) { put(\.refs, p.refs) } }   // #1415: the same bytes
        case .refs:
            put(\.unreachable, false)
            if p.refs == nil { refused.insert(.refs) }
            land(.refs, failed: p.refs == nil) { put(\.refs, p.refs) }
        case .schedules:   // #2389: a whole answer only (readBoth's earlySchedules): ready, the follow's block replaces it
            guard let sc = p.schedules else { return }
            land(.schedules) { put(\.schedules, Self.schedulesTab(sc)) }
        }
    }

    /// #2268 (dch 1.243.0): a Tasks read or follow block that failed (XrayParsed.Outcome.failed, a "tasks_command:"
    /// warn): never put over the rows, which stay (R3) and are read again at 2, 5, then 15 s (interval), never stopped
    /// until the mtime moves. With none shown the tab stays Reading… through those retries (never dch's built-in list,
    /// never a cut list as whole); past them, the command's rows a failed read cut short (cut: "Updating…"), else
    /// "Tasks unavailable" with dch's warn (emptyLines). `pastRetries`: a follow block (the follow polls no Tasks, it
    /// re-runs the command itself: its own retry) lands at once, past them.
    func tasksFailed(_ rows: XrayTasks?, why: String?, pastRetries: Bool = false) {
        tasksFails = min(tasksFails + 1, Self.questionsBackoff.count + 1)
        failed = false
        tasksWhy = why
        if let rows, rows.source == "command" { tasksPartial = rows }
        if has(.tasks) { return keepShown(.tasks) }
        guard pastRetries || tasksFails > Self.questionsBackoff.count else { return }
        if let c = tasksPartial { land(.tasks, final: false, ended: true) { put(\.tasks, c) } } else { land(.tasks, failed: true) {} }
    }

    /// #2268: a Tasks answer (or a refusal) ends the failures: the backoff, the warn, the cut-short rows.
    func tasksAnswered() { (tasksFails, tasksWhy, tasksPartial, followFailedTasks) = (0, nil, nil, nil) }

    /// #2382: a hide dropped the re-read (questionsRefreshAt = nil, by the caller after this): if the shown answer is still refreshing and a re-read was pending or the chain not over, the next
    /// show of Questions re-arms it (questionsRearm). A failed or refused re-read keeps the refreshing answer shown, so a
    /// hide and show after one also reads once at the show, ahead of its 2/5/15 s backoff or the 30 s poll.
    private func armRearm() {
        if questionsShownRefreshing, questionsRefreshAt != nil || questionsRefreshes < Self.questionsRefreshDelays.count { questionsRearm = true }
    }

    /// The read in flight, if any, is cancelled (the product runner SIGTERMs its dch).
    func cancel() {
        reading?.cancel()
        reading = nil
        questionsReading?.cancel()   // #2517: the Questions read too (a hide SIGTERMs it, as the top read)
        questionsReading = nil
        pendingMemory = false
        armRearm()   // #2382: before the clear
        questionsRefreshAt = nil   // #2380: a hide leaves no re-read pending
        keepShown(.search)   // #2259: a search cancelled in flight leaves its hits without "Updating…"
    }

    /// The panel left XrayPanels.open: no tick reads again.
    func stop() {
        if loaded, !stopped, XrayPanels.keepRows() { panels?.keep(target, keptRows) }   // #1976: the next open draws these
        stopped = true
        readyTick()   // #2373: a tab not ready by the close records nothing
        detachFollow()   // #1475
        stopTicker?()
        stopTicker = nil
        cancel()
    }
}

extension XrayPanels {
    /// The window model that draws `pane` (read only); rows put theirs here.
    static var model: @MainActor (UUID) -> AgentWindowModel? = { AgentsNSWindow.window(of: $0)?.model }

    /// The poller's one-second ticker; the cadence is the model's. None under XCTest: rows call tick() themselves.
    static var ticker: @MainActor (_ fire: @escaping @MainActor @Sendable () -> Void) -> (() -> Void)? = { fire in
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        let t = Timer(timeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { fire() } }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        return { t.invalidate() }
    }

    /// Design 3.4: the pane's window visible (AgentWindowModel.visible) and the pane focused (the drawer draws there
    /// only); live: a live or remote row that has not ended (an ended pane keeps its last row: `ended`).
    static func paneState(_ pane: UUID) -> (visible: Bool, live: Bool) {
        guard let m = model(pane), m.layout.focused == pane else { return (false, false) }
        let row = m.selectedRow
        return (m.visible, m.ended == nil && (row?.session != nil || row?.remote != nil))
    }
}

/// One read's dch child, for the SIGTERM a cancel sends (as DchActionRunner.signal). A cancel before the launch
/// signals at the launch; never once the child is reaped (its pid may be reused).
final class XrayChild: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?
    private var done = false
    private var cancelled = false
    private let signal: @Sendable (pid_t) -> Void

    init(signal: @escaping @Sendable (pid_t) -> Void = { _ = Darwin.kill($0, SIGTERM) }) { self.signal = signal }

    func started(_ p: pid_t) { lock.withLock { pid = p; if cancelled, !done { signal(p) } } }
    /// Called from runCapturingBoth's onExit (#1380), the termination handler, not after the call returns.
    func reaped() { lock.withLock { done = true } }
    func cancel() { lock.withLock { if !cancelled, !done, let p = pid { signal(p) }; cancelled = true } }
}

import Foundation
import ProsperDCH
import ProsperEngineKernel
import ProsperTerminal

// #3293: a new session on another Mac with a first prompt, its images, or a new group there. A start with none of them
// is the call it was (AgentWindowModel.spawnRemote on the runner). No host, name or text of it is ever logged.

enum AgentRemoteStart {
    /// The first dch here that takes `--spawn --say-stdin` (#962) and `--host H --group-edit NAME --add` (#975). The other
    /// Mac's dch or Prosper refuses by itself (exit 6), before it is sent anything.
    static let promptMinimum = [1, 308, 0], groupMinimum = [1, 313, 0]
    /// dch's own limit of the text, in bytes of UTF-8.
    static let maxBytes = 262_144
    /// Its answer is two short lines; past this dch is ended.
    static let answerMax = 64 << 10
    /// dch tries for 90 s after the start and gives up on a dead link by itself; past this it is ended, and then no one
    /// knows whether the prompt arrived.
    static let limit: TimeInterval = 240

    // MARK: The text

    enum Checked: Equatable { case none, text(String), refused(String) }

    static let emptyText = "The prompt has no text to send"
    static let bareText = "A prompt of only / or ! is not sent"
    static let tooLongText = "The prompt is too long to send (over 256 KB)"
    static let shellText = "A first prompt that starts with ! runs a command: only you can start it, in the form"
    static let codexImagesText = "Images need Claude: remove them from the prompt"

    /// `raw` as it goes to the other Mac, whose dch may be one that does not clean it (sec-1's condition on #3293): every
    /// look is at the cleaned text. White space alone is no prompt, as for a local start.
    static func checked(_ raw: String) -> Checked {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .none }
        guard let text = AgentWindowDriver.message(raw) else { return .refused(emptyText) }
        guard text != "/", text != "!" else { return .refused(bareText) }
        return text.utf8.count <= maxBytes ? .text(text) : .refused(tooLongText)
    }

    /// The pasted images named in `raw`, in order: those of the form's chips, and those a kept prompt still names after its chips
    /// went with a cancelled form (`dir`/UUID.png, which only a paste writes). Any other path of this Mac stays as typed.
    static func pasted(in raw: String, chips: [String], dir: URL?) -> [String] {
        var found = chips.filter { !$0.isEmpty && raw.contains($0) }
        if let head = dir.map({ $0.path + "/" }) {
            for rest in raw.components(separatedBy: head).dropFirst() {
                let name = String(rest.prefix(40))
                if name.hasSuffix(".png"), UUID(uuidString: String(name.dropLast(4))) != nil, !found.contains(head + name) { found.append(head + name) }
            }
        }
        return found
    }

    // MARK: The work

    struct Job: Sendable {
        let dch: String, version: [Int]
        let host: String, name: String
        /// `--host H --spawn NAME … -- CMD…`, the argv of a start without a prompt.
        let args: [String]
        /// The group to make there first; nil: none.
        var newGroup: String?
        /// As typed, with this Mac's paths of `images` in it; nil: no prompt.
        var prompt: String?
        var images: [String] = []
        var codex = false
    }

    enum End: Equatable, Sendable {
        case delivered
        /// Why it was not sent, in the window's words.
        case failed(String)
        /// It may have arrived. Never sent again by itself.
        case unknown
    }

    enum Event: Equatable, Sendable {
        /// Nothing was started, and why.
        case refused(String)
        /// It runs.
        case started
        /// After `started`: what became of the prompt; `text`, as it was sent.
        case ended(End, text: String)
    }

    /// Cancel: ends an image on its way and lets nothing start. Once dch was asked to start the session it goes on, as a start
    /// without a prompt does.
    final class Stop: @unchecked Sendable {
        let files = RemoteFiles.Stop()
        private let lock = NSLock()
        private var stopped = false, asked = false
        func stop() {
            guard lock.withLock({ () -> Bool in if !asked { stopped = true }; return stopped }) else { return }
            files.stop()
        }
        var isStopped: Bool { lock.withLock { stopped } }
        /// True once: from here Cancel stops nothing.
        func ask() -> Bool { lock.withLock { if !stopped { asked = true }; return !stopped } }
    }

    /// One dch call's end: `status` is no exit code when a signal ended it.
    struct Ran: Sendable { var status: Int32, signalled = false, out = Data(), err = "" }

    /// What runs programs; rows hand in their own.
    struct IO: Sendable {
        var files: @Sendable (_ host: String, _ files: [URL], _ stop: RemoteFiles.Stop, _ version: [Int]) -> RemoteFiles.End
            = { RemoteFiles.send($1, to: $0, stop: $2, version: $3) }
        var call: @Sendable (_ dch: String, _ args: [String], _ stdin: Data?, _ output: (Data) -> Void) -> Ran = AgentRemoteStart.call
        var pause: @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    }

    /// #3379: a Prosper there from before it says ok to a new group about a second before its dch knows the group. "No such
    /// group" right after that ok is asked once more after this; dch did nothing the first time.
    static let groupWait: TimeInterval = 2

    static func offMain(_ job: Job, _ stop: Stop, _ event: @escaping @Sendable (Event) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { run(job, stop, event: event) }
    }

    static func promptArgs(_ args: [String]) -> [String] {
        guard let end = args.firstIndex(of: "--") else { return args }
        return Array(args[..<end]) + ["--say-stdin", "--json"] + Array(args[end...])
    }

    /// Off main. The images, then the group, then the session: the first that fails ends it with nothing started.
    static func run(_ job: Job, _ stop: Stop, io: IO = IO(), event: (Event) -> Void) {
        let mac = AgentSidebar.shortHost(job.host)
        var raw = job.prompt ?? ""
        if !job.images.isEmpty {
            let end = io.files(job.host, job.images.map { URL(fileURLWithPath: $0) }, stop.files, job.version)
            guard case .arrived(let there) = end, there.count == job.images.count else {
                return event(.refused(imageWords(end, job.images, mac: mac)))
            }
            for (here, there) in zip(job.images, there) { raw = raw.replacingOccurrences(of: here, with: there) }
        }
        var text = ""
        switch checked(raw) {
        case .none: break
        case .refused(let why): return event(.refused(why))
        case .text(let t): text = t
        }
        var made = false
        if let group = job.newGroup {
            guard !stop.isStopped else { return event(.refused("")) }
            let r = io.call(job.dch, groupArgs(job.host, .add(group)), nil, { _ in })
            if let why = groupFailure(r, group, host: job.host) { return event(.refused(why)) }
            made = AgentRemoteGroupEnd(r, .add(group), mac: mac) == .done
        }
        guard stop.ask() else { return event(.refused("")) }
        var answer = Answer(name: job.name)
        func start() -> Ran {
            if text.isEmpty { return io.call(job.dch, job.args, nil, { _ in }) }
            answer = Answer(name: job.name)
            return io.call(job.dch, promptArgs(job.args), Data(text.utf8)) { chunk in
                if answer.add(chunk) { event(.started) }
            }
        }
        var r = start()
        if made, !answer.started, refusal(r, job) == noGroup {
            io.pause(groupWait)
            r = start()
        }
        guard !text.isEmpty else {
            if let why = refusal(r, job) { return event(.refused(why)) }
            event(.started)
            return event(.ended(.delivered, text: ""))
        }
        if answer.flush() { event(.started) }
        guard answer.started else { return event(.refused(refusal(r, job) ?? silent(job))) }
        event(.ended(outcome(r, answer.last, shell: AgentWindowDriver.isShell(text), codex: job.codex), text: text))
    }

    // MARK: The answer

    /// dch's lines as they come: `started` once, then the last line of a prompt's result. Anything else is passed over.
    struct Answer {
        let name: String
        private var buf = Data()
        private(set) var started = false
        private(set) var last: String?

        init(name: String) { self.name = name }

        /// True when the first line is in it. What came is bounded by the call (answerMax).
        mutating func add(_ chunk: Data) -> Bool {
            buf.append(chunk)
            var first = false
            while let nl = buf.firstIndex(of: 0x0a) {
                first = take(Data(buf[buf.startIndex..<nl])) || first
                buf = Data(buf[(nl + 1)...])
            }
            return first
        }

        /// The last line without its line end; half a line is no JSON and says nothing.
        mutating func flush() -> Bool {
            defer { buf = Data() }
            return take(buf)
        }

        private mutating func take(_ line: Data) -> Bool {
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  o["name"] as? String == name, let result = o["result"] as? String else { return false }
            if started { last = String(decoding: line, as: UTF8.self); return false }
            guard result == "started" else { return false }
            started = true
            return true
        }
    }

    /// The prompt's end once the session runs, by its last line. A lost link or a signal: not known, whatever was read.
    static func outcome(_ r: Ran, _ last: String?, shell: Bool, codex: Bool) -> End {
        guard !r.signalled, r.status != 7, r.status >= 0, r.status < 128, let last,
              let reply = AgentWindowDriver.sayReply(last), reply.result != "started" else { return .unknown }
        return AgentWindowDriver.sayFailure(reply, shell: shell).map { .failed(AgentWindowText.named($0, codex: codex)) } ?? .delivered
    }

    /// `refusal`'s words for dch's no_group (AgentIsland.spawnText).
    static let noGroup = "New session failed: " + AgentIsland.noGroupText

    /// Why nothing was started; nil: exit 0.
    static func refusal(_ r: Ran, _ job: Job) -> String? {
        if r.signalled || r.status == 7 { return silent(job) }
        if r.status == 6, !r.err.contains("--allow-create") { return "Update Prosper or dch on \(AgentSidebar.shortHost(job.host))" }
        let said = AgentIsland.actionResult(status: r.status, output: r.out + Data("\n".utf8) + Data(r.err.utf8))
        return AgentNewSession.remoteFailure(said, host: job.host, name: job.name)
    }

    /// No word of the start came: it may run there all the same, so no one tries again but the person.
    static func silent(_ job: Job) -> String {
        "No answer from \(AgentSidebar.shortHost(job.host)). See whether \(job.name) is in the list before you start it again"
    }

    // MARK: Group and images

    static func groupArgs(_ host: String, _ edit: DchGroupEdit) -> [String] { ["--host", host] + edit.argv }

    /// nil: that Mac has the group now, made by this call or before it.
    static func groupFailure(_ r: Ran, _ name: String, host: String) -> String? {
        let mac = AgentSidebar.shortHost(host)
        return switch AgentRemoteGroupEnd(r, .add(name), mac: mac) {   // #3344: one reader of these answers
        case .done, .refused("exists", _): nil
        case .refused(_, let why): "The group was not made: \(why)"
        case .unknown: "No answer from \(mac) about the group. Nothing was started"
        }
    }

    /// Which image did not arrive, by its place: its file name says nothing to the person.
    static func imageWords(_ end: RemoteFiles.End, _ images: [String], mac: String) -> String {
        var words = RemoteFiles.words(end, mac: mac) ?? "The images did not arrive on \(mac)."
        for (i, path) in images.enumerated() {
            words = words.replacingOccurrences(of: "\u{201C}\(OutsideText.shown((path as NSString).lastPathComponent, max: 60))\u{201D}",
                                               with: images.count == 1 ? "The image" : "Image \(i + 1)")
        }
        return words.replacingOccurrences(of: " Nothing was typed.", with: "").replacingOccurrences(of: " Nothing was sent.", with: "")
            + " Nothing was started."
    }

    // MARK: dch

    /// Blocks until dch ends, `limit` at most. Prosper gone meanwhile: dch has all of its input, so it ends by itself.
    static func call(_ dch: String, _ args: [String], _ stdin: Data?, _ output: (Data) -> Void) -> Ran {
        guard NSClassFromString("XCTestCase") == nil else { return Ran(status: -1) }
        final class Signalled: @unchecked Sendable { let lock = NSLock(); var yes = false }
        let signalled = Signalled(), child = XrayChild()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit) { child.cancel() }
        let r = DchCommand.runCapturingBoth(args: args, env: AgentIsland.listEnv(dir: DchCommand.defaultSocketDir), path: dch,
                                            onPid: { child.started($0) }, onOutput: output, onExit: { child.reaped() },
                                            outputLimit: (answerMax, { _ = Darwin.kill($0, SIGTERM) }),
                                            stdin: stdin, stdinLimit: maxBytes,
                                            onSignal: { signalled.lock.withLock { signalled.yes = true } })
        return Ran(status: r.status, signalled: signalled.lock.withLock { signalled.yes }, out: r.out, err: r.err)
    }

    // MARK: The drafts

    /// The first prompts that did not arrive, or no one knows, by session: kept past a closed window until the person sends or
    /// dismisses them, never written to disk (a prompt can hold anything).
    @MainActor
    final class Drafts {
        struct Draft: Equatable { let text: String, why: String, unknown: Bool }
        static let shared = Drafts()
        private var kept: [AgentSessionKey: Draft] = [:]
        /// #3360: those a list had since, only such a one can be gone from a list; #3384: with what the list told of them.
        private var seen: [AgentSessionKey: Mark] = [:]
        /// #3384: the first list of those in a row that lacks it.
        private var missing: [AgentSessionKey: Int] = [:]
        subscript(_ key: AgentSessionKey) -> Draft? {
            get { kept[key] }
            set {
                kept[key] = newValue
                if newValue == nil { (seen[key], missing[key]) = (nil, nil) }
            }
        }

        /// #3384: what tells a session of another Mac from a later one of its name, as SessionTalkFar.mark: that list has no start
        /// and no id. Only what both said counts.
        struct Mark: Equatable {
            var agent: AgentSidebar.AgentKind?, folder: String?
            func isAnother(_ m: Mark) -> Bool {
                agent != nil && m.agent != nil && agent != m.agent || folder != nil && m.folder != nil && folder != m.folder
            }
        }

        /// #3360: the draft of a session that was in a list and is gone goes too, or a later session of its name would show it.
        /// #3384: gone is what two lists in a row lack (`list` counts those that came), as one can be short or late; and one that
        /// has another agent or folder now is another session. What went.
        func took(list: Int, row: (AgentSessionKey) -> AgentSidebar.Remote?, gone: (AgentSessionKey) -> Bool) -> [AgentSessionKey] {
            var over: [AgentSessionKey] = []
            for k in Array(kept.keys) {
                if let r = row(k) {
                    let was = seen[k], now = Mark(agent: r.agent ?? was?.agent, folder: r.cwd ?? was?.folder)
                    (seen[k], missing[k]) = (now, nil)
                    if was?.isAnother(now) == true { over.append(k) }
                } else if seen[k] != nil, gone(k) {
                    let first = missing[k] ?? list
                    missing[k] = first
                    if list > first { over.append(k) }
                }
            }
            for k in over { self[k] = nil }
            return over
        }

        static func draft(_ end: End, _ text: String, mac: String) -> Draft? {
            switch end {
            case .delivered: nil
            case .failed(let why): Draft(text: text, why: AgentWindowText.firstNotSent(why), unknown: false)
            case .unknown: Draft(text: text, why: "No answer from \(mac): not known whether your first message arrived", unknown: true)
            }
        }
    }
}

extension AgentWindowModel {
    /// dch here can send a first prompt to another Mac.
    var remoteTakesPrompt: Bool {
        guard let store, store.shim == nil, let v = store.controlDch?.version else { return false }
        return DchCommand.isAtLeast(v, AgentRemoteStart.promptMinimum)
    }

    /// The form's groups can get a new one on the chosen Mac: it said its groups, and dch here can ask it for one.
    var remoteTakesNewGroup: Bool {
        guard let host = newSession?.host, groupsThere(host) != nil, let store, store.shim == nil,
              let v = store.controlDch?.version else { return false }
        return DchCommand.isAtLeast(v, AgentRemoteStart.groupMinimum)
    }

    /// The groups `host` said it has, as the picker and the name rules read them; nil: it said none.
    func sessionGroupsThere(_ host: String) -> [SessionGroup]? {
        groupsThere(host)?.map { SessionGroup(id: $0.key, name: $0.name, pattern: "") }
    }

    /// The typed name of the new group, trimmed; nil: none is asked for.
    var newSessionNewGroup: String? {
        remoteTakesNewGroup ? newSession?.newGroup?.trimmingCharacters(in: .whitespaces) : nil
    }

    /// Why the new group's name cannot be used, by the local rules, with the groups of that Mac.
    var newSessionGroupError: String? {
        guard let name = newSessionNewGroup, let host = newSession?.host else { return nil }
        if name.isEmpty { return "Type a name for the group" }
        return AgentRemoteGroups.nameRefusal(name, taken: sessionGroupsThere(host) ?? [])
    }

    /// The dch here that a start with a prompt or a new group needs, and what is under way for a session of another Mac.
    func startThere(_ job: AgentRemoteStart.Job, _ key: AgentSessionKey, request: Int, raw: String) -> Bool {
        guard remoteStarts[key] == nil else { return false }
        let stop = AgentRemoteStart.Stop(), drafts = farDrafts, mac = AgentSidebar.shortHost(job.host)
        remoteStarts[key] = stop
        remoteStart(job, stop) { [weak self] e in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch e {
                    case .started: Self.dropOldDraft(key, drafts, self)
                    case let .ended(end, text): if let d = AgentRemoteStart.Drafts.draft(end, text, mac: mac) { drafts[key] = d }
                    case .refused: break
                    }
                    self?.startedThere(e, key, stop, request: request, raw: raw)
                }
            }
        }
        return true
    }

    private func startedThere(_ e: AgentRemoteStart.Event, _ key: AgentSessionKey, _ stop: AgentRemoteStart.Stop, request: Int, raw: String) {
        if e != .started, remoteStarts[key] === stop { remoteStarts[key] = nil }
        guard !closed else { return }
        switch e {
        case .refused(let why):
            guard !stop.isStopped else { return }
            remoteStartRefused(key, request: request, why)
            remotes.askAgain()   // no answer: the list says whether it runs
        case .started:
            remoteStartLanded(key, request: request, raw: raw)
        case let .ended(end, _):
            guard end != .delivered else { return }
            // Gone before its answer: no pane has the draft, so the next New session form does.
            if pendingSpawn?.key != key, !remoteLists(Self.liveRow(key)) { keepPrompt(raw, of: key, unknown: end == .unknown) }
            dropEndedFarDrafts()   // #3360: it is in the list now: the one without it ends the draft
            showFarDraft(key)
            objectWillChange.send()
        }
    }
}

import Combine
import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// #1863: other machines over the control channel: remote.list (the hosts and their sessions and History records as
/// the Agent Sessions sidebar lists them: "Other machines" and History's host rows) and remote.resume (a remote History
/// row's Resume, through sessions.resume: the History menu's gate, then the window's resumeRemote). The window is never
/// opened by a read. On demand only: no observer, no poll.
@MainActor
enum ControlRemote {
    static let notOpen = "Agent Sessions is not open: other machines are listed only while it is (sessions.focus opens it)"

    static func model() throws -> AgentWindowModel {
        guard let m = ControlSessions.model() else { throw ControlError(notOpen) }
        guard m.store != nil else { throw ControlError(ControlSessions.islandOff) }
        return m
    }

    // MARK: - remote.list

    /// #3287: needs no window: the list somebody reads now, else read once (ControlFar.known).
    static func list() async throws -> ControlJSON {
        _ = try ControlSessions.store()
        return try await ControlFar.within(DCHControl.readTimeout, "remote.list") { try json(try await ControlFar.known()) }
    }

    /// {"listing", "hosts": [{host, stale, canStart, sessions: [ControlFar.item], history: [sessions.history rows]}]}: every
    /// other Mac dch or the kept History names, sorted; `canStart` when sessions.new can start there (the form's host picker);
    /// `listing` false when nobody keeps the list and it was read for this reply. `sessions` null: that Mac has not
    /// answered; `history` null: no window has read the records. Hosts and names are raw (they passed AgentSidebar.remoteOK:
    /// they are argv), everything else is cleaned.
    static func json(_ k: ControlFar.Known) throws -> ControlJSON {
        let m = ControlSessions.model(), st = try ControlSessions.store()
        var history: [String: [ControlJSON]] = [:]
        if m != nil, case .object(let o) = try ControlSessions.history(), case .array(let all)? = o["history"] {
            for case .object(let h) in all { if case .string(let host)? = h["host"] { history[host, default: []].append(.object(h)) } }
        }
        let named = Set(k.list.rows.map(\.host)).union(history.keys)
        let hosts = named.union((k.list.hosts ?? []).map(\.host)).sorted()
        let starts = st.controlDch.map { DchCommand.isAtLeast($0.version, AgentNewSession.remoteMinimum) } ?? false
        let canStart = starts ? named : []
        return .object(["listing": .bool(k.live), "hosts": .array(hosts.map { h -> ControlJSON in
            let mine = k.rows(h), stale = k.stale(h)
            return .object([
                "host": .string(h), "canStart": .bool(canStart.contains(h)), "stale": stale.map { .bool($0) } ?? .null,
                "sessions": mine.isEmpty && stale != false ? .null : .array(mine.map { .object(ControlFar.item($0)) }),
                "history": m == nil ? .null : .array(history[h] ?? []),
            ])
        })])
    }

    // MARK: - remote.resume

    /// A remote History row's Resume, by host and the record's name (or its file id): sessions.resume with the
    /// record's id, so the History menu's gate, the busy check and resumeRemote are that command's. No undo.
    static func resume(_ args: [String: ControlJSON]) throws -> ControlChange {
        _ = try model()
        let host = try ControlSessions.required(args, "host"), name = try ControlSessions.required(args, "name")
        let st = try ControlSessions.store()
        let onHost = ControlSessions.records(st).filter { AgentWindowModel.isRemote($0) && $0.key.dir.dropFirst() == host }
        guard !onHost.isEmpty else { throw ControlError("no History records from \(host) (remote.list lists them)") }
        var hits = onHost.filter { $0.name == name }
        if hits.isEmpty { hits = onHost.filter { $0.id.name == name } }
        guard hits.count < 2 else { throw ControlError("\(hits.count) History records on \(host) are named \(name): use sessions.resume with its id") }
        guard let r = hits.first else { throw ControlError("no History record \(name) from \(host) (remote.list lists them)") }
        return try ControlSessions.resume(["id": .string(ControlSessions.recordID(r))])
    }

    // MARK: - Prosper Remote messages: remote.wait and remote.reply (#2780, design 3.5)

    static let waitNeedsSession = "remote.wait answers for the session it runs in: run it inside a live agent session"
    static let replyNeedsSession = "remote.reply speaks for the session it runs in: run it inside a live agent session"
    static let channelOff = "Prosper Remote messages are off: turn them on in Settings > Account"
    static let notSignedIn = "not signed in"
    static let replyMax = 8000
    static let tooLong = "text is longer than 8000 bytes"
    static let timeoutRange: ClosedRange<Double> = 1...60
    static let defaultTimeout: Double = 50
    static func noLiveSession(_ n: String) -> String { "no live session named \(n)" }
    static func waitBusy(_ n: String) -> String { "another remote.wait is already waiting for \(n)" }
    static func notDelivered(_ id: String, _ n: String) -> String { "no message \(id) was delivered to \(n)" }

    /// Every read the two commands make; tests swap it whole (nothing here is live under XCTest then).
    @MainActor struct Channel {
        var client: @MainActor () -> ChannelClient
        var delivery: @MainActor () -> ChannelDelivery
        /// The live local sessions; nil: the island is off.
        var sessions: @MainActor () -> [AgentSession]?
        /// Calls `fire` when the session (by key) leaves the live list; returns its cancel.
        var watchEnd: @MainActor (AgentSessionKey, @escaping @MainActor () -> Void) -> @MainActor () -> Void
        var sleep: @MainActor (TimeInterval) async -> Void

        static var live: Channel { Channel(
            client: { ChannelClient.shared },
            delivery: { ChannelDelivery.shared },
            sessions: { (try? ControlSessions.store())?.sessions },
            watchEnd: { key, fire in
                guard let st = try? ControlSessions.store() else { fire(); return {} }
                let sub = st.$sessions.sink { list in
                    MainActor.assumeIsolated { if !list.contains(where: { $0.key == key }) { fire() } }
                }
                return { sub.cancel() }
            },
            sleep: { try? await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) }) }
    }

    static var channel = Channel.live

    /// The caller's dch name: #3046: of the session its process was found in (`provesSession`), not what it says; nil outside one.
    static func caller(_ from: String?) -> String? {
        guard let n = from?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
        return n
    }

    /// The channel is on and signed in.
    static func ready(_ c: ChannelClient) throws {
        guard c.enabled else { throw ControlError(channelOff) }
        guard c.credentials() != nil, c.statusLine != ChannelClient.signedOutLine else { throw ControlError(notSignedIn) }
    }

    /// The caller's live local session, by its exact dch name (a name, not a title), and by its folder when that is known: two
    /// folders can each have a session of one name.
    static func live(_ name: String, in folder: String?, _ env: Channel) throws -> AgentSession {
        guard let s = (env.sessions() ?? []).first(where: { $0.name == name && (folder == nil || $0.key.dir == folder) }) else { throw ControlError(noLiveSession(name)) }
        return s
    }

    static func answer(_ rows: [ChannelDeliveredRow], next: Int) -> ControlJSON {
        .object(["messages": .array(rows.map(\.json)), "next": .number(Double(rows.last?.seq ?? next))])
    }

    /// remote.wait: the caller's messages after `after` from the delivered log at once, else the next message handed
    /// to this wait (ChannelDelivery.beginWait), else {timeout: true, next} after `timeout` seconds. One wait per session.
    static func wait(_ args: [String: ControlJSON], from: String?, in folder: String?) async throws -> ControlJSON {
        let env = channel
        guard let name = caller(from) else { throw ControlError(waitNeedsSession) }
        let client = env.client()
        try ready(client)
        let s = try live(name, in: folder, env)
        var timeout = defaultTimeout
        if case .number(let t)? = args["timeout"] {
            guard timeoutRange.contains(t) else { throw ControlError("timeout must be 1 to 60 seconds") }
            timeout = t
        }
        var after: Int?
        if case .number(let a)? = args["after"] {
            guard a.isFinite, a >= 0, a < 1e15, a == a.rounded() else { throw ControlError("after must be a seq from an earlier reply's next") }
            after = Int(a)
        }
        let log = client.delivered
        if let after {
            let rows = log.rows(session: s.name, after: after)
            if !rows.isEmpty { return answer(rows, next: after) }
        }
        let delivery = env.delivery()
        guard let w = delivery.beginWait(s.key) else { throw ControlError(waitBusy(name)) }
        let stopWatch = env.watchEnd(s.key) { delivery.endWait(w, .sessionEnded) }
        let timer = Task { @MainActor in
            await env.sleep(timeout)
            if !Task.isCancelled { delivery.endWait(w, .timedOut) }
        }
        let end = await withTaskCancellationHandler {
            await withCheckedContinuation { w.once.wait($0) }
        } onCancel: {
            Task { @MainActor in delivery.endWait(w, .cancelled) }
        }
        timer.cancel()
        stopWatch()
        // Whatever ended it, the slot is free (a hand-off cleared it already).
        delivery.endWait(w, .cancelled)
        switch end ?? .timedOut {
        case .message(let row): return answer([row], next: row.seq)
        case .timedOut: return .object(["timeout": .bool(true), "next": .number(Double(max(after ?? 0, log.lastSeq(session: s.name))))])
        case .sessionEnded: throw ControlError(noLiveSession(name))
        case .stopped: throw ControlError(channelOff)
        case .cancelled: throw CancellationError()
        }
    }

    /// remote.reply: the caller's text to the operator's phone (kind reply, design 4.3). With `to`, the id must be in
    /// the caller's delivered log (the forgery check, 2.2); without, the reply is unprompted.
    static func reply(_ args: [String: ControlJSON], from: String?, in folder: String?) async throws -> ControlChange {
        let env = channel
        guard let name = caller(from) else { throw ControlError(replyNeedsSession) }
        let client = env.client()
        try ready(client)
        let s = try live(name, in: folder, env)
        let to = ControlSessions.string(args, "to")
        if let to, !client.delivered.contains(id: to, session: s.name) { throw ControlError(notDelivered(to, name)) }
        if case .string(let raw)? = args["text"], raw.utf8.count > replyMax { throw ControlError(tooLong) }
        let text = try ControlSessionsTalk.text(args)
        var body: [String: Any] = ["session": ChannelDelivery.ref(s), "text": text, "unprompted": to == nil]
        if let to { body["to"] = to }
        guard let sent = await client.send("reply", body: body) else {
            throw ControlError("the reply could not be saved on this Mac: nothing was sent")
        }
        let result: ControlJSON
        switch sent.outcome {
        case .sent: result = .object(["id": .string(sent.id), "sent": .bool(true)])
        case .queued: result = .object(["id": .string(sent.id), "queued": .bool(true)])
        case .refused(let status): throw ControlError("the server refused the reply (HTTP \(status))")
        }
        return ControlChange(summary: "\(s.title): \(text)", result: result, verb: "sent", object: "Prosper Remote reply",
                             target: s.title, body: text)
    }
}

extension ControlRegistry {
    /// #1863: wired in ControlRegistry.standard().
    static func registerRemote(_ r: inout ControlRegistry) {
        // #3046: they act as the session the caller was found in.
        func proven(_ command: ControlCommand) -> ControlCommand {
            var command = command
            command.provesSession = true
            return command
        }
        r.register(ControlCommand(name: "remote.list",
                                  summary: "List other machines as Agent Sessions does: each host, its sessions (state, agent, group, and subagents and shells as counts) and its History records, and whether sessions.new can start there. null is not known; stale: that Mac does not answer now, and this is what it said last. The sessions and xray reads take such a host.",
                                  args: [:], mutates: false,
                                  run: { _, _ in throw ControlError("remote.list may ask other machines: send it through the control channel") },
                                  runAsync: { _, _ in try await ControlRemote.list() }))
        r.register(.change(name: "remote.resume", summary: "Resume another machine's History record on that machine, as its Resume does (no undo).", args: [
            "host": ControlArg(type: "string", required: true, summary: "the host, from remote.list"),
            "name": ControlArg(type: "string", required: true, summary: "the record's name on that host, from remote.list's history"),
        ]) { _, a in try ControlRemote.resume(a) })
        // #2780 (design 3.5): read the operator's Prosper Remote messages and answer them, as the calling session.
        r.register(proven(ControlCommand(name: "remote.wait",
                                  summary: "Wait for the next Prosper Remote messages addressed to the session this command runs in, which Prosper finds itself: {messages: [{id, seq, header, text, sent_at}], next}, or {timeout: true, next} when none came. A message handed to a wait is delivered (the operator gets that receipt) and is not typed into the session.",
                                  args: [
                                      "after": ControlArg(type: "number", summary: "a seq from an earlier reply's next; messages after it. Absent: only messages that arrive during the call"),
                                      "timeout": ControlArg(type: "number", summary: "seconds, 1 to 60, default 50"),
                                  ], mutates: false,
                                  run: { _, _ in throw ControlError("remote.wait waits for a message: send it through the control channel") },
                                  runAsync: { reg, a in try await ControlRemote.wait(a, from: reg.from, in: reg.fromFolder) })))
        // OQ-2773: a change, so it is refused while "Let agents control Prosper" is off.
        r.register(proven(ControlCommand(name: "remote.reply",
                                  summary: "Send text to the operator's Prosper Remote app, as the calling session: {id, sent: true}, or {id, queued: true} when the server is unreachable (sent later, in order). Pass to: the message id you were given.",
                                  args: [
                                      "to": ControlArg(type: "string", summary: "the message id from the header; absent: an unprompted message"),
                                      "text": ControlArg(type: "string", required: true, summary: "the reply, at most 8,000 UTF-8 bytes; line breaks and tabs allowed, no other control characters"),
                                  ], mutates: true,
                                  run: { _, _ in throw ControlError("remote.reply waits for its post: send it through the control channel") },
                                  runAsync: { reg, a in
                                      let c = try await ControlRemote.reply(a, from: reg.from, in: reg.fromFolder)
                                      reg.changeLog?.record(command: "remote.reply", change: c, sender: reg.sender)
                                      return c.result
                                  })))
    }
}

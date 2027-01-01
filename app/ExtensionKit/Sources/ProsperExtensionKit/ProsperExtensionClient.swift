// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The bytes channel under the client. Phase 1a (#2625) adds the XPC one; tests use an in-memory one.
public protocol ProsperExtensionTransport: Sendable {
    /// Sends one request envelope and returns the reply envelope's bytes.
    func send(_ envelope: Data) async throws -> Data
    /// Every push envelope the host sends, in order. Ends when the connection ends.
    var pushes: AsyncStream<Data> { get }
}

/// What a call or subscribe can throw besides the transport's own errors.
public enum ProsperExtensionError: Error, Sendable, Equatable {
    /// The host answered `ok:false`: its typed code, the raw code string it sent (for logs) and its message.
    case host(ReplyError)
    /// The reply bytes are no envelope.
    case envelope(EnvelopeError)
    /// The reply is an envelope, but a request or a push.
    case notAReply
    /// The reply answers another request.
    case replyIDMismatch(expected: String, received: String)
    /// The result does not decode as the asked type.
    case badResult(String)
    /// The args do not encode.
    case badArgs(String)
}

/// A break in the connection's `seq`. The host numbers every push it sends on one subscriber connection with one
/// counter, whatever its event, so a break means some push of an unknown kind was lost: the caller re-pulls every feed
/// it subscribed to (each feed's push carries its whole state). `event` is the kind of the push that showed the break;
/// `expected` is the previous seq + 1; `received` is what came. A push whose seq is not above the previous one (a host
/// that restarted its count) is reported too. The push itself is still delivered.
public struct SequenceGap: Sendable, Equatable {
    public var event: Event
    public var expected: Int
    public var received: Int
    public init(event: Event, expected: Int, received: Int) { self.event = event; self.expected = expected; self.received = received }
}

/// The extension side of the v2 protocol over an injected transport: typed calls, subscriptions with one stream per
/// event kind, and seq gap reports. `seq` is counted per connection: one counter over every push this client receives,
/// whatever its event and whether or not a stream takes it; subscribing again does not reset it.
public actor ProsperExtensionClient {
    private let transport: any ProsperExtensionTransport
    private let makeID: @Sendable () -> String
    private var streams: [Event: AsyncStream<Push>.Continuation] = [:]
    /// The seq of the last push received on this connection; nil before the first.
    private var lastSeq: Int?
    private var pump: Task<Void, Never>?
    private let gapContinuation: AsyncStream<SequenceGap>.Continuation
    /// Every seq break, as it is seen.
    public nonisolated let gaps: AsyncStream<SequenceGap>
    /// Push bytes that were no push envelope, or a push of an event nobody subscribed to.
    public private(set) var droppedPushes = 0

    public init(transport: any ProsperExtensionTransport, makeID: @escaping @Sendable () -> String = { UUID().uuidString }) {
        self.transport = transport
        self.makeID = makeID
        (gaps, gapContinuation) = AsyncStream.makeStream(of: SequenceGap.self, bufferingPolicy: .unbounded)
    }

    /// Sends `op` with raw args and returns the raw result, or throws the host's error as `.host(ReplyError)`.
    public func call(_ op: Op, args: JSONValue = .object([:])) async throws -> JSONValue {
        let request = makeRequest(op, args: args)
        let bytes = try await transport.send(Envelope.request(request).encoded())
        return try Self.result(of: bytes, answering: request)
    }

    /// #2668: the request `call` would send (a fresh id from this client's `makeID`). `ProsperExtensionSession.open`
    /// sends it through the link's `open(_:)`, which `call` has no way to do.
    func makeRequest(_ op: Op, args: JSONValue) -> Request { Request(id: makeID(), op: op, args: args) }

    /// #2668: a reply envelope's bytes as the result of `request`, or the error `call` throws for them.
    static func result(of bytes: Data, answering request: Request) throws -> JSONValue {
        let envelope: Envelope
        do { envelope = try Envelope.decode(bytes) } catch {
            throw ProsperExtensionError.envelope(error)   // typed throws: `error` is the EnvelopeError
        }
        guard case .reply(let reply) = envelope else { throw ProsperExtensionError.notAReply }
        guard reply.id == request.id else {
            throw ProsperExtensionError.replyIDMismatch(expected: request.id, received: reply.id)
        }
        switch reply.outcome {
        case .success(let result): return result
        case .failure(let e): throw ProsperExtensionError.host(e)
        }
    }

    /// Sends `op` with typed args and decodes the result as `R`.
    public func call<A: Encodable & Sendable, R: Decodable & Sendable>(_ op: Op, _ args: A,
                                                                      as type: R.Type = R.self) async throws -> R {
        let raw: JSONValue
        do { raw = try WireCoder.json(args) } catch { throw ProsperExtensionError.badArgs("\(error)") }
        let result = try await call(op, args: raw)
        do { return try WireCoder.typed(type, from: result) } catch { throw ProsperExtensionError.badResult("\(error)") }
    }

    // MARK: phase 1 feeds

    public func sessionsList() async throws -> SessionsList { try await call(.sessionsList, NoArgs()) }
    public func questionsList(session: String? = nil) async throws -> QuestionsList {
        try await call(.questionsList, SessionFilter(session: session))
    }
    public func prsList(session: String? = nil) async throws -> PRsList { try await call(.prsList, SessionFilter(session: session)) }
    public func ccpoolStatus() async throws -> CCPoolStatus { try await call(.ccpoolStatus, NoArgs()) }
    /// #2670: the ended sessions of this host (`feed.sessions`).
    public func sessionsHistory() async throws -> SessionsHistory { try await call(.sessionsHistory, NoArgs()) }
    /// #2670: revives the ended session `name` (`act.sessions.start`); the result is the name it revived as.
    public func sessionsRevive(name: String) async throws -> SessionName {
        try await call(.sessionsRevive, SessionName(name: name))
    }
    /// #2671: the live session `name`'s last `recent` lines (1...500) as plain text, once (`terminal.read`).
    public func sessionsRead(name: String, recent: Int) async throws -> SessionScrollback {
        try await call(.sessionsRead, SessionReadArgs(name: name, recent: recent))
    }
    /// #2674: ends terminal stream `stream` this connection attached (its pane closed), freeing its slot in the stream
    /// cap without ending the connection (`terminal.read`); an unknown or already detached stream throws `not_found`.
    public func terminalDetach(stream: String) async throws -> TerminalDetached {
        try await call(.terminalDetach, TerminalStreamID(stream: stream))
    }
    /// #2675: frees the slot of file handle `handle` (the id `files.open` answered) in the 8-per-extension cap without
    /// ending the connection (`feed.files`); close the descriptor itself too. An unknown, another connection's or an
    /// already closed handle throws `not_found`. `ProsperExtensionSession.close(_:)` does both.
    public func filesClose(handle: String) async throws -> FilesClosed {
        try await call(.filesClose, FileHandleID(handle: handle))
    }
    /// #2671: the X-ray refs of the live session `session` (`feed.files`); `refs.changed` pushes the same shape.
    public func refsList(session: String) async throws -> RefsList {
        try await call(.refsList, SessionFilter(session: session))
    }
    /// #2671: the projects of the ledger set for this extension in Settings (`feed.ledger`).
    public func ledgerProjects() async throws -> LedgerProjects { try await call(.ledgerProjects, NoArgs()) }

    // MARK: #2672 the other v2 ops

    /// #2672: the ledger's questions (`feed.ledger`), optionally of one project and one state (open, answered, ...).
    public func ledgerQuestions(project: String? = nil, state: String? = nil) async throws -> LedgerQuestions {
        try await call(.ledgerQuestions, LedgerQuestionsArgs(project: project, state: state))
    }
    /// #2672: answers open question `qid` of session `session` with `text` (`act.answer`; ≤ 4000 bytes, ≤ 10/min).
    public func questionsAnswer(session: String, qid: String, text: String) async throws -> AnswerDelivered {
        try await call(.questionsAnswer, AnswerArgs(session: session, qid: qid, text: text))
    }
    /// #2672: starts a session on this Mac (`act.sessions.start`, ≤ 6/min with revives); the result is the name it started as.
    public func sessionsStart(name: String, cwd: String, harness: String, group: String? = nil) async throws -> SessionName {
        try await call(.sessionsStart, SessionStartArgs(name: name, cwd: cwd, harness: harness, group: group))
    }
    /// #3607: kept so that code compiles. A host that is not nil is refused as `unsupported`.
    @available(*, deprecated, message: "host is not served: a session starts on this Mac only. Leave host out.")
    public func sessionsStart(name: String, cwd: String, harness: String, group: String? = nil,
                              host: String?) async throws -> SessionName {
        try await call(.sessionsStart, SessionStartArgs(name: name, cwd: cwd, harness: harness, group: group, host: host))
    }
    /// #2672: stops the live session `name` (`act.sessions.stop`, ≤ 6/min). No undo.
    public func sessionsStop(name: String) async throws -> SessionStopped {
        try await call(.sessionsStop, SessionName(name: name))
    }
    /// #2672: one JSON value to this extension's resident helper as one stdin line (`system.helper`, ≤ 1 MiB).
    public func helperSend(_ message: JSONValue) async throws -> HelperSent {
        try await call(.helperSend, HelperSendArgs(message: message))
    }
    /// #2672: attaches to session `session` (`terminal.read`, plus `terminal.write` for active). The stream's output
    /// comes as `terminal.output` pushes outside any subscribe; `ProsperTerminalStream.attach` routes and acks them.
    public func terminalAttach(session: String, cols: Int, rows: Int, mode: TerminalMode = .passive) async throws -> TerminalSize {
        try await call(.terminalAttach, TerminalAttachArgs(session: session, cols: cols, rows: rows, mode: mode))
    }
    /// #2672: credits `bytes` decoded bytes of `stream`'s output (≥ 1, never more than the host counts unacknowledged).
    public func terminalAck(stream: String, bytes: Int) async throws -> TerminalAcked {
        try await call(.terminalAck, TerminalAckArgs(stream: stream, bytes: bytes))
    }
    /// #2672: bytes for an active stream's pty (≤ 64 KiB a message); dropped (`dropped: true`) while it is not active.
    public func terminalInput(stream: String, bytes: Data) async throws -> TerminalWritten {
        try await call(.terminalInput, TerminalInputArgs(stream: stream, bytes: bytes))
    }
    /// #2672: the extension's pane of an active stream became (true) or stopped being (false) focused in a key window.
    public func terminalFocus(stream: String, focused: Bool) async throws -> TerminalFocus {
        try await call(.terminalFocus, TerminalFocus(stream: stream, focused: focused))
    }
    /// #2672: the stream's pty size (1...1000 each), applied at once.
    public func terminalResize(stream: String, cols: Int, rows: Int) async throws -> TerminalSize {
        try await call(.terminalResize, TerminalSize(stream: stream, cols: cols, rows: rows))
    }

    // MARK: #2672 terminal routing

    /// What the client routes to one attached stream: an output chunk, or a resync (the host dropped its buffer and
    /// reattached; dch redraws next).
    public enum TerminalPush: Sendable, Equatable {
        case output(TerminalOutput)
        case resync
    }

    /// The streams `openTerminal` registered: their pushes go here, not to the subscribe streams.
    private var terminals: [String: AsyncStream<TerminalPush>.Continuation] = [:]
    /// Attaches in flight. While one is, pushes of a stream id nobody registered are held (the host may push a
    /// stream's first output before its attach reply reaches here, ExtensionTerminalStreams start/attach).
    private var attaching = 0
    /// The held pushes, per stream id, in order; dropped when no attach is in flight any more.
    private var held: [String: [TerminalPush]] = [:]
    /// The held pushes of all ids together, at most `heldMax` (only what arrives during an attach's round trip is held,
    /// usually dch's first redraw: a few chunks). A push dropped past the cap is output never acked, so its bytes stay
    /// counted on the host until the stream ends.
    private(set) var heldCount = 0
    static let heldMax = 4 * ProsperExtensionLimits.terminalStreamsPerExtension
        * (ProsperExtensionLimits.terminalUnackedMaxBytes / ProsperExtensionLimits.terminalOutputChunkMaxBytes)

    /// #2672: attaches (`terminalAttach`) and registers the answered stream id: its `terminal.output` and
    /// `terminal.resync` pushes, including any that came before the reply, go to the returned stream, in order. The
    /// stream ends at `endTerminal(_:)`, `close()` or the end of the connection's pushes.
    public func openTerminal(session: String, cols: Int, rows: Int,
                             mode: TerminalMode = .passive) async throws -> (TerminalSize, AsyncStream<TerminalPush>) {
        attaching += 1
        startPump()
        defer {
            attaching -= 1
            if attaching == 0 {
                droppedPushes += heldCount   // held for a stream no attach answered
                held.removeAll()
                heldCount = 0
            }
        }
        let size = try await terminalAttach(session: session, cols: cols, rows: rows, mode: mode)
        let (stream, continuation) = AsyncStream.makeStream(of: TerminalPush.self, bufferingPolicy: .unbounded)
        terminals[size.stream]?.finish()
        terminals[size.stream] = continuation
        if let early = held.removeValue(forKey: size.stream) {
            heldCount -= early.count
            for p in early { continuation.yield(p) }
        }
        return (size, stream)
    }

    /// #2672: stops routing stream `id`'s pushes and ends its stream (after a detach, or when the host said it is gone).
    public func endTerminal(_ id: String) {
        terminals.removeValue(forKey: id)?.finish()
    }

    /// A terminal push as its stream id and routed form; nil for any other push or one with no stream id.
    static func terminalPush(_ push: Push) -> (String, TerminalPush)? {
        switch push.event {
        case .terminalOutput:
            guard let out = try? push.decodeData(TerminalOutput.self) else { return nil }
            return (out.stream, .output(out))
        case .terminalResync:
            guard let id = push.data["stream"]?.stringValue else { return nil }
            return (id, .resync)
        default:
            return nil
        }
    }

    // MARK: subscribe

    /// Subscribes to `events` (`{"op":"subscribe","args":{"events":[...]}}`) and returns one stream per event kind.
    /// Subscribing to a kind again ends its earlier stream. Streams end when the transport's pushes end or `close()`.
    public func subscribe(_ events: [Event]) async throws -> [Event: AsyncStream<Push>] {
        _ = try await call(.subscribe, args: WireCoder.json(SubscribeArgs(events: events)))
        var out: [Event: AsyncStream<Push>] = [:]
        for event in Set(events) {
            streams[event]?.finish()
            let (stream, continuation) = AsyncStream.makeStream(of: Push.self, bufferingPolicy: .unbounded)
            streams[event] = continuation
            out[event] = stream
        }
        startPump()
        return out
    }

    /// Ends every stream and stops reading pushes. Final: it also finishes `gaps` and stops reading the transport's
    /// pushes, so a closed client is never reused. Make a new client per XPC connection, including on every
    /// reconnect (`ProsperExtensionSession` does this; #2625, QA q1628 n1).
    public func close() {
        pump?.cancel()
        pump = nil
        finishAll()
    }

    private func startPump() {
        guard pump == nil else { return }
        let pushes = transport.pushes
        pump = Task { [weak self] in
            for await bytes in pushes {
                guard let self else { return }
                await self.route(bytes)
            }
            await self?.finishAll()
        }
    }

    private func finishAll() {
        for c in streams.values { c.finish() }
        streams.removeAll()
        for c in terminals.values { c.finish() }   // #2672
        terminals.removeAll()
        gapContinuation.finish()
    }

    /// One push's bytes through the connection's seq check, then to its event's stream. The check comes first: a push
    /// nobody has a stream for still took a number from the host's one counter.
    func route(_ bytes: Data) {
        guard case .push(let push)? = try? Envelope.decode(bytes) else {
            droppedPushes += 1
            return
        }
        if let last = lastSeq {
            // last < Int.max: a seq at the top of the range starts a new count rather than overflow.
            let expected = last < Int.max ? last + 1 : 0
            if push.seq != expected {
                gapContinuation.yield(SequenceGap(event: push.event, expected: expected, received: push.seq))
            }
        }
        if tookTerminal(push) {
            lastSeq = push.seq
            return
        }
        lastSeq = push.seq
        guard let continuation = streams[push.event] else {
            droppedPushes += 1
            return
        }
        continuation.yield(push)
    }

    /// #2672: an attached stream's output and resync go to its own stream; while an attach is in flight, those of an
    /// id nobody registered yet are held for it (bounded, the rest dropped). false: not a terminal push of either kind,
    /// so it goes to the subscribe streams as any other push.
    private func tookTerminal(_ push: Push) -> Bool {
        guard let found = Self.terminalPush(push) else { return false }
        let (id, routed) = found
        if let terminal = terminals[id] {
            terminal.yield(routed)
            return true
        }
        guard attaching > 0 else { return false }
        guard heldCount < Self.heldMax else {
            droppedPushes += 1
            return true
        }
        held[id, default: []].append(routed)
        heldCount += 1
        return true
    }
}

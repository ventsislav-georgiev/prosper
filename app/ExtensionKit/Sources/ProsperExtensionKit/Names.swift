// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// An error code of a failed reply (§4). A code this kit does not know (a newer host) decodes as `.failed`, so an
/// older extension still gets a typed error rather than an undecodable reply.
public enum ErrorCode: String, Codable, Sendable, Equatable, CaseIterable {
    case notGranted = "not_granted"
    case outOfScope = "out_of_scope"
    case rateLimited = "rate_limited"
    case tooLarge = "too_large"
    case notFound = "not_found"
    case failed = "failed"
    case unsupported = "unsupported"

    public init(wire: String) { self = ErrorCode(rawValue: wire) ?? .failed }

    public init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }
}

/// A grant name (§6).
public enum Grant: String, Codable, Sendable, Equatable, CaseIterable {
    case feedSessions = "feed.sessions"
    case feedQuestions = "feed.questions"
    case feedPRs = "feed.prs"
    case feedFiles = "feed.files"
    case feedLedger = "feed.ledger"
    case feedCCPool = "feed.ccpool"
    case actAnswer = "act.answer"
    case actSessionsStart = "act.sessions.start"
    case actSessionsStop = "act.sessions.stop"
    case terminalRead = "terminal.read"
    case terminalWrite = "terminal.write"
    case systemHelper = "system.helper"
}

/// An op name (§4 feeds and actions, §5 terminal messages the extension sends). Open: a name this kit does not know
/// still decodes, so the host can answer `unsupported` rather than drop the request.
public struct Op: RawRepresentable, Codable, Sendable, Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }

    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }

    public static let subscribe: Op = "subscribe"
    // feeds (§4)
    public static let sessionsList: Op = "sessions.list"
    public static let questionsList: Op = "questions.list"
    public static let prsList: Op = "prs.list"
    public static let refsList: Op = "refs.list"
    public static let filesOpen: Op = "files.open"
    /// #2675: frees the slot of a handle this connection was given (`{handle}` -> `{closed:true}`), behind `feed.files`.
    public static let filesClose: Op = "files.close"
    public static let ledgerQuestions: Op = "ledger.questions"
    public static let ccpoolStatus: Op = "ccpool.status"
    /// #2670: the ended sessions of this host (the island's History), behind `feed.sessions`.
    public static let sessionsHistory: Op = "sessions.history"
    /// #2671: the projects of the ledger the user picked in Settings (`{rows:[{name, paths}]}`), behind `feed.ledger`.
    public static let ledgerProjects: Op = "ledger.projects"
    // actions (§4)
    public static let questionsAnswer: Op = "questions.answer"
    public static let sessionsStart: Op = "sessions.start"
    public static let sessionsStop: Op = "sessions.stop"
    /// #2670: revive one ended session of this host by name (behind `act.sessions.start`, sharing its rate).
    public static let sessionsRevive: Op = "sessions.revive"
    public static let panelOpen: Op = "panel.open"
    public static let panelClose: Op = "panel.close"
    // terminal (§5)
    public static let terminalAttach: Op = "terminal.attach"
    public static let terminalFocus: Op = "terminal.focus"
    public static let terminalInput: Op = "terminal.input"
    public static let terminalResize: Op = "terminal.resize"
    public static let terminalAck: Op = "terminal.ack"
    /// #2674: ends one stream this connection attached (`{stream}` -> `{detached:true}`), freeing its slot; behind
    /// `terminal.read`.
    public static let terminalDetach: Op = "terminal.detach"
    /// #2671: one live session's plain-text scrollback, once (`{name, recent}` -> `{name, text, truncated}`), behind
    /// `terminal.read` and its scope.
    public static let sessionsRead: Op = "sessions.read"
    // the resident helper (§9, #2632): args.message, one JSON value, goes to the extension's helper as one stdin line
    public static let helperSend: Op = "helper.send"

    /// Every op the design names (`forge.*` is "not planned" in §4 and left out).
    public static let known: [Op] = [
        .subscribe, .sessionsList, .questionsList, .prsList, .refsList, .filesOpen, .ledgerQuestions, .ccpoolStatus,
        .questionsAnswer, .sessionsStart, .sessionsStop, .panelOpen, .panelClose,
        .terminalAttach, .terminalFocus, .terminalInput, .terminalResize, .terminalAck, .helperSend,
        .sessionsHistory, .sessionsRevive, .sessionsRead, .ledgerProjects, .terminalDetach,
        .filesClose,
    ]
}

/// A push event name (§4 feeds, §5 terminal messages the host sends). Open, as `Op` is.
public struct Event: RawRepresentable, Codable, Sendable, Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }

    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }

    public static let sessionsChanged: Event = "sessions.changed"
    public static let sessionsState: Event = "sessions.state"
    public static let questionsChanged: Event = "questions.changed"
    public static let prsChanged: Event = "prs.changed"
    public static let ledgerChanged: Event = "ledger.changed"
    public static let ccpoolChanged: Event = "ccpool.changed"
    /// #2670: `sessions.history`'s push, the whole ended list, when it changed (a session ended or was revived).
    public static let sessionsHistoryChanged: Event = "sessions.history.changed"
    /// #2671: `refs.list`'s push, `{session, refs}`, when a read of that session's X-ray refs differs from the last one.
    public static let refsChanged: Event = "refs.changed"
    public static let terminalOutput: Event = "terminal.output"
    public static let terminalResync: Event = "terminal.resync"
    /// The resident helper (§9, #2632): one JSON line the helper wrote to its stdout; `data` is that JSON value. Sent to
    /// every live connection of the extension, outside subscriptions (as terminal output is).
    public static let helperMessage: Event = "helper.message"

    public static let known: [Event] = [
        .sessionsChanged, .sessionsState, .questionsChanged, .prsChanged, .ledgerChanged, .ccpoolChanged,
        .terminalOutput, .terminalResync, .helperMessage, .sessionsHistoryChanged, .refsChanged,
    ]
}

// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Why bytes are not a v2 envelope.
public enum EnvelopeError: Error, Sendable, Equatable {
    /// Not JSON, or JSON that is not an object.
    case notAnObject
    /// A request or push whose `v` is missing or not 2 (the value, nil when missing or not a whole number); also a
    /// reply that carries a `v` other than 2.
    case unsupportedVersion(Int?)
    /// A request or reply with no `id`, or an empty or non-string one.
    case missingID
    /// None of `op`, `event` and `ok`: not a request, a push or a reply.
    case unknownShape
    /// More than one of `op`, `event` and `ok`.
    case ambiguousShape
    /// The named field is missing or has the wrong type.
    case malformed(String)
}

/// `{"v":2, "id", "op", "args"}`.
public struct Request: Codable, Sendable, Equatable {
    public var id: String
    public var op: Op
    public var args: JSONValue

    public init(id: String, op: Op, args: JSONValue = .object([:])) {
        self.id = id; self.op = op; self.args = args
    }

    public init(from decoder: Decoder) throws {
        guard case .request(let r) = try Envelope(from: decoder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a request"))
        }
        self = r
    }

    public func encode(to encoder: Encoder) throws { try Envelope.request(self).encode(to: encoder) }
}

/// The error object of a failed reply, `{"code","message"}`. `code` is the typed code (an unknown one reads as
/// `.failed`); `rawCode` is the code string as the host sent it, for logging, and the one that is encoded.
public struct ReplyError: Codable, Sendable, Equatable, Error {
    public var code: ErrorCode
    public var rawCode: String
    public var message: String

    public init(code: ErrorCode, message: String) { self.code = code; self.rawCode = code.rawValue; self.message = message }

    /// The code as sent on the wire, known or not.
    public init(wireCode: String, message: String) {
        self.code = ErrorCode(wire: wireCode); self.rawCode = wireCode; self.message = message
    }

    private enum CodingKeys: String, CodingKey { case code, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(wireCode: try c.decode(String.self, forKey: .code),
                  message: try c.decodeIfPresent(String.self, forKey: .message) ?? "")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rawCode, forKey: .code)
        try c.encode(message, forKey: .message)
    }
}

/// `{"id", "ok":true, "result"}` or `{"id", "ok":false, "error":{"code","message"}}`.
public struct Reply: Codable, Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case success(JSONValue)
        case failure(ReplyError)
    }

    public var id: String
    public var outcome: Outcome

    public init(id: String, outcome: Outcome) { self.id = id; self.outcome = outcome }
    public static func success(id: String, result: JSONValue) -> Reply { Reply(id: id, outcome: .success(result)) }
    public static func failure(id: String, code: ErrorCode, message: String) -> Reply {
        Reply(id: id, outcome: .failure(ReplyError(code: code, message: message)))
    }

    public init(from decoder: Decoder) throws {
        guard case .reply(let r) = try Envelope(from: decoder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a reply"))
        }
        self = r
    }

    public func encode(to encoder: Encoder) throws { try Envelope.reply(self).encode(to: encoder) }
}

/// `{"v":2, "event", "seq", "data"}`.
public struct Push: Codable, Sendable, Equatable {
    public var event: Event
    public var seq: Int
    public var data: JSONValue

    public init(event: Event, seq: Int, data: JSONValue) { self.event = event; self.seq = seq; self.data = data }

    public init(from decoder: Decoder) throws {
        guard case .push(let p) = try Envelope(from: decoder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a push"))
        }
        self = p
    }

    public func encode(to encoder: Encoder) throws { try Envelope.push(self).encode(to: encoder) }

    /// `data` in its typed shape.
    public func decodeData<T: Decodable>(_ type: T.Type) throws -> T { try WireCoder.typed(type, from: data) }
}

/// One v2 envelope: which of the three it is follows from its keys (`op`: request, `event`: push, `ok`: reply).
public enum Envelope: Codable, Sendable, Equatable {
    case request(Request)
    case reply(Reply)
    case push(Push)

    /// The envelope in `data`, or the EnvelopeError that says why it is none.
    public static func decode(_ data: Data) throws(EnvelopeError) -> Envelope {
        guard let value = try? WireCoder.decode(JSONValue.self, from: data) else { throw .notAnObject }
        return try Envelope(json: value)
    }

    /// The envelope's bytes (sorted keys).
    public func encoded() throws -> Data { try WireCoder.encode(self) }

    public init(from decoder: Decoder) throws {
        let value = try JSONValue(from: decoder)
        do { self = try Envelope(json: value) } catch {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\(error)",
                                                   underlyingError: error))
        }
    }

    public func encode(to encoder: Encoder) throws { try json.encode(to: encoder) }

    /// The envelope as a JSON object.
    public var json: JSONValue {
        switch self {
        case .request(let r):
            return .object(["v": .int(prosperExtensionProtocolVersion), "id": .string(r.id), "op": .string(r.op.rawValue),
                            "args": r.args])
        case .push(let p):
            return .object(["v": .int(prosperExtensionProtocolVersion), "event": .string(p.event.rawValue),
                            "seq": .int(p.seq), "data": p.data])
        case .reply(let r):
            switch r.outcome {
            case .success(let result):
                return .object(["id": .string(r.id), "ok": .bool(true), "result": result])
            case .failure(let e):
                return .object(["id": .string(r.id), "ok": .bool(false),
                                "error": .object(["code": .string(e.rawCode), "message": .string(e.message)])])
            }
        }
    }

    /// The interpreter behind every decode. The shape is told by exactly one of `op`, `event` and `ok`.
    public init(json value: JSONValue) throws(EnvelopeError) {
        guard let o = value.objectValue else { throw .notAnObject }
        let shapes = [o["op"] != nil, o["event"] != nil, o["ok"] != nil].filter { $0 }.count
        guard shapes > 0 else { throw .unknownShape }
        guard shapes == 1 else { throw .ambiguousShape }

        func version(required: Bool) throws(EnvelopeError) {
            guard let v = o["v"] else {
                if required { throw .unsupportedVersion(nil) }
                return
            }
            guard v.intValue == prosperExtensionProtocolVersion else { throw .unsupportedVersion(v.intValue) }
        }
        func readID() throws(EnvelopeError) -> String {
            guard let s = o["id"]?.stringValue, !s.isEmpty else { throw .missingID }
            return s
        }

        if let op = o["op"] {
            try version(required: true)
            let id = try readID()
            guard let name = op.stringValue, !name.isEmpty else { throw .malformed("op") }
            self = .request(Request(id: id, op: Op(rawValue: name), args: o["args"] ?? .object([:])))
        } else if let event = o["event"] {
            try version(required: true)
            guard let name = event.stringValue, !name.isEmpty else { throw .malformed("event") }
            guard let seq = o["seq"]?.intValue, seq >= 0 else { throw .malformed("seq") }
            self = .push(Push(event: Event(rawValue: name), seq: seq, data: o["data"] ?? .null))
        } else {
            // A reply carries no `v` (§4); one that does must still say 2.
            try version(required: false)
            let id = try readID()
            guard let ok = o["ok"]?.boolValue else { throw .malformed("ok") }
            if ok {
                self = .reply(.success(id: id, result: o["result"] ?? .null))
            } else {
                guard let e = o["error"]?.objectValue, let code = e["code"]?.stringValue else { throw .malformed("error") }
                self = .reply(Reply(id: id, outcome: .failure(ReplyError(wireCode: code,
                                                                         message: e["message"]?.stringValue ?? ""))))
            }
        }
    }
}

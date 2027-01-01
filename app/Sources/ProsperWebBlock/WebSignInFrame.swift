import Foundation
import ProsperEngineKernel

/// #3254: why a request of the phone was not done: the `code` of the error reply. No message holds a part of the request.
package enum WebSignInRefused: String, Sendable, CaseIterable {
    /// Not let in, whoever asks and whatever for.
    case off
    /// Over, unknown, or another question.
    case gone
    case otherDevice = "other_device"
    /// Another sign-in has its turn first.
    case busy
    case tooLarge = "too_large"
    case badRequest = "bad_request"
    case version

    package var message: String {
        switch self {
        case .off: "Sign-ins from this device are off on the Mac."
        case .gone: "This sign-in is over."
        case .otherDevice: "Another device opened this sign-in."
        case .busy: "Another sign-in comes first."
        case .tooLarge: "The sign-in request is too large."
        case .badRequest: "The Mac could not read the sign-in request."
        case .version: "Update Prosper on the Mac to sign in from this device."
        }
    }
}

/// #3486: what the phone's "I have confirmed the key of this Mac" comes to. It is an offer: only a person at the Mac turns it on.
package enum WebSignInConfirmed: String, Sendable {
    case offered
    /// This device is the one that was let in.
    case on
    /// It no longer confirms this Mac. The same for the device that was let in and for any other.
    case none
    /// The Mac has another key than the phone confirmed.
    case otherKey = "other_key"
    /// The Mac has no key to compare now.
    case off
}

/// #3254: what goes back to the phone. It can hold the page's question, so it prints as sizes.
package enum WebSignInReply: Sendable, PasskeyPrivate {
    /// A JSON object.
    case done(Data)
    /// `why`: one fixed word, never a part of the request.
    case refused(WebSignInRefused, why: String? = nil)

    package var sizes: KeyValuePairs<String, Int> {
        switch self {
        case .done(let data): ["done": data.count]
        case .refused: ["refused": 1]
        }
    }
}

/// #3254: the requests of frame 0x36 (docs/protocol/remote-frames.md). Whoever makes one has let the device in already: nothing here asks
/// who it is, but whether it is the one that opened the sign-in.
@MainActor package struct WebSignInFrame {
    /// Of a request, before anything of it is read. One of a sign-in is a few KB.
    package nonisolated static let maxSize = 64 << 10
    nonisolated static let version = 1
    /// The longest a `wait` stays without an answer.
    static let longestWait: Duration = .seconds(20)

    /// nil: no block was ever asked for, so there is nothing to sign in to.
    let engine: WebSignIns?
    /// The stable id of the device.
    let device: String
    let turnOff: @MainActor () -> Void
    /// #3486: what the Mac makes of the hash this device has confirmed.
    let confirms: @MainActor (String) -> WebSignInConfirmed
    /// Asked again after a `wait`: the device may have been let go of meanwhile.
    let isStillIn: @MainActor () -> Bool

    package init(engine: WebSignIns?, device: String, turnOff: @escaping @MainActor () -> Void,
                 confirms: @escaping @MainActor (String) -> WebSignInConfirmed = { _ in .off }, isStillIn: @escaping @MainActor () -> Bool) {
        (self.engine, self.device, self.turnOff, self.confirms, self.isStillIn) = (engine, device, turnOff, confirms, isStillIn)
    }

    /// #3486: the one word a device that was not let in may use.
    package static func isConfirmed(_ fields: [String: Any]?) -> Bool { fields?["do"] as? String == "confirmed" }
    /// Of the hash of a Mac's key: SHA-256 as base64url without padding.
    nonisolated static let hashLength = 43

    /// `fields`: the object of the request; nil when it is none. A key it does not know is ignored.
    package func reply(to fields: [String: Any]?) async -> WebSignInReply {
        guard let fields, let version = Self.whole(fields["v"]), version >= 1 else { return .refused(.badRequest) }
        guard version <= Self.version else { return .refused(.version) }
        switch fields["do"] as? String {
        case "list": return list()
        case "open": return open(fields)
        case "wait": return await wait(fields)
        case "answer": return answer(fields)
        case "refuse": return refuse(fields)
        case "end": return end(fields)
        case "switch":
            guard let on = Self.bool(fields["on"]) else { return .refused(.badRequest) }
            // Only a person at the Mac turns it on.
            guard !on else { return .refused(.badRequest, why: "only_off") }
            turnOff()
            return Self.done(["on": false])
        case "confirmed":
            // Only a key that is there and empty takes the word back: nothing broken may do that.
            guard let key = fields["key"] as? String, key.isEmpty || key.utf8.count == Self.hashLength else { return .refused(.badRequest) }
            let what = confirms(key)
            return switch what {
            case .offered, .on, .none: Self.done(["confirmed": what.rawValue])
            case .otherKey: .refused(.off, why: what.rawValue)
            case .off: .refused(.off)
            }
        default: return .refused(.badRequest)
        }
    }

    private func list() -> WebSignInReply {
        guard let engine else { return Self.done(["on": true, "requests": [Any](), "logins": [Any]()]) }
        let (open, logins) = engine.phoneList()
        return Self.done(["on": true, "requests": open.map { request in
            var row: [String: Any] = ["id": request.id, "kind": "passkey", "target": request.name, "session": Self.session(request),
                                      "asked": Self.seconds(request.asked), "state": request.state.rawValue]
            row["until"] = engine.ends(request).map(Self.seconds)
            return row
        }, "logins": logins.map { request in
            var row: [String: Any] = ["id": request.login ?? "", "target": request.name, "session": Self.session(request), "state": request.state.rawValue]
            row["since"] = request.since.map(Self.seconds)
            row["until"] = engine.ends(request).map(Self.seconds)
            return row
        }])
    }

    private func open(_ fields: [String: Any]) -> WebSignInReply {
        guard let id = fields["id"] as? String, let raw = Self.target(fields["target"]) else { return .refused(.badRequest) }
        guard let engine, let request = engine.phoneRequest(id), !request.state.isOver else { return .refused(.gone) }
        guard isMine(request) else { return .refused(.otherDevice) }
        guard request.state != .waiting || request === engine.current else { return .refused(.busy) }
        return switch engine.open(id, raw, by: device) {
        case .state: state(request)
        case .gone: .refused(.gone)
        case .bad(let why): .refused(.badRequest, why: why.rawValue)
        }
    }

    /// Holds no thread. When its connection is cut the caller cancels it, and nothing about the request changes.
    private func wait(_ fields: [String: Any]) async -> WebSignInReply {
        var seen = 0
        if let sent = fields["seen"] {
            guard let number = Self.whole(sent) else { return .refused(.badRequest) }
            seen = number
        }
        guard let id = fields["id"] as? String else { return .refused(.badRequest) }
        guard let engine, let request = engine.phoneRequest(id) else { return .refused(.gone) }
        guard isMine(request) else { return .refused(.otherDevice) }
        await engine.wait(until: engine.clock() + Self.longestWait) { request.state.isOver || request.changes != seen }
        guard isStillIn() else { return .refused(.off) }
        guard isMine(request) else { return .refused(.otherDevice) }
        return state(request, question: request.question)
    }

    private func answer(_ fields: [String: Any]) -> WebSignInReply {
        guard let id = fields["id"] as? String, let question = Self.question(fields["q"]), let key = PasskeyAsk.bytes(fields["key"]),
              let client = PasskeyAsk.bytes(fields["clientDataJSON"]), let authenticator = PasskeyAsk.bytes(fields["authenticatorData"]),
              let signature = PasskeyAsk.bytes(fields["signature"]) else { return .refused(.badRequest) }
        var user: Data?
        if let sent = fields["userHandle"] {
            guard let bytes = PasskeyAsk.bytes(sent) else { return .refused(.badRequest) }
            user = bytes.isEmpty ? nil : bytes   // iOS writes "none" as no bytes, and PasskeyAnswer refuses those
        }
        guard let engine, let request = engine.phoneRequest(id), !request.state.isOver else { return .refused(.gone) }
        guard isMine(request) else { return .refused(.otherDevice) }
        let raw = PasskeyAnswer.Raw(keyId: key, clientDataJSON: client, authenticatorData: authenticator, signature: signature, userHandle: user)
        return switch engine.answer(id, question, raw) {
        case .taken: state(request)
        case .gone: .refused(.gone)
        case .wrong(let why): .refused(.badRequest, why: why.rawValue)
        }
    }

    /// Sent again, or too late, it answers with the state and changes nothing.
    private func refuse(_ fields: [String: Any]) -> WebSignInReply {
        guard let id = fields["id"] as? String, let quiet = Self.quiet(fields["quiet"]) else { return .refused(.badRequest) }
        var no: (WebSignInState, UUID)?
        if let why = fields["why"] {
            guard let state = (why as? String).flatMap(WebSignInState.init), [.noPasskey, .notASite].contains(state),
                  let question = Self.question(fields["q"]) else { return .refused(.badRequest) }
            no = (state, question)
        }
        guard let engine, let request = engine.phoneRequest(id) else { return .refused(.gone) }
        guard isMine(request) else { return .refused(.otherDevice) }
        guard !request.state.isOver, request.state != .signedIn else { return state(request) }
        guard request === engine.current else { return .refused(.busy) }
        if let (what, question) = no {
            guard request.question?.id == question else { return .refused(.gone) }
            if what == .noPasskey { engine.hasNoPasskey(id, question) } else { engine.isNoSite(id, question) }
        } else {
            engine.refuse(id, quiet: quiet)
        }
        return state(request)
    }

    /// `left`: how many could not be closed. They have no way to the network any more, stay in the list, and can be ended again.
    private func end(_ fields: [String: Any]) -> WebSignInReply {
        let one = fields["login"] as? String, all = Self.bool(fields["all"])
        guard one != nil && fields["all"] == nil || fields["login"] == nil && all == true else { return .refused(.badRequest) }
        let ids = (engine?.phoneList().logins ?? []).compactMap(\.login).filter { one == nil || $0 == one }
        let ended = ids.filter { engine?.end(login: $0) == true }.count
        return Self.done(["ended": ended, "left": ids.count - ended])
    }

    /// A sign-in belongs to the device that opened it.
    private func isMine(_ request: WebSignInRequest) -> Bool { request.device == nil || request.device == device }

    private func state(_ request: WebSignInRequest, question: WebPasskeyQuestion? = nil) -> WebSignInReply {
        var out: [String: Any] = ["id": request.id, "n": request.changes, "state": request.state.rawValue]
        out["until"] = engine?.ends(request).map(Self.seconds)
        if request.needsPerson { out["person"] = true }
        if let question {
            var asks: [String: Any] = ["q": Self.name(question.id), "origin": "https://" + question.ask.host, "rpId": question.ask.rpId,
                                       "challenge": Self.text(question.ask.challenge), "allow": question.ask.keyIds.map(Self.text),
                                       "uv": "required"]   // whatever the page asked: PasskeyAnswer takes nothing less
            asks["until"] = out["until"]
            out["question"] = asks
        }
        return Self.done(out)
    }

    // MARK: words

    private static func done(_ fields: [String: Any]) -> WebSignInReply {
        guard let data = try? JSONSerialization.data(withJSONObject: fields.merging(["v": version]) { $1 }, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return .refused(.badRequest)
        }
        return .done(data)
    }

    private static func session(_ request: WebSignInRequest) -> String { OutsideText.shown(request.session, max: 64) }
    /// Only of the Mac's own clock.
    private static func seconds(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }

    static func name(_ question: UUID) -> String { "q-" + question.uuidString.lowercased() }
    private static func question(_ value: Any?) -> UUID? {
        guard let text = value as? String, text.hasPrefix("q-") else { return nil }
        return UUID(uuidString: String(text.dropFirst(2)))
    }

    /// base64url without padding.
    static func text(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func quiet(_ value: Any?) -> WebSignIns.Quiet? {
        guard let value else { return .short }
        return switch value as? String {
        case "15m": .short
        case "day": .day
        default: nil
        }
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, PasskeyAsk.isBool(number) else { return nil }
        return number.boolValue
    }
    private static func whole(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !PasskeyAsk.isBool(number) else { return nil }
        return Int(exactly: number.doubleValue)
    }

    /// Every part must be there and of its type; what is in it WebSignInTarget checks.
    private static func target(_ value: Any?) -> WebSignInTarget.Raw? {
        guard let fields = value as? [String: Any], let name = fields["name"] as? String, let start = fields["start"] as? String,
              let sites = fields["sites"] as? [String], let signin = fields["signin"] as? [String], let parts = fields["parts"] as? [String],
              let strict = bool(fields["strict"]) else { return nil }
        return .init(name: name, start: start, sites: sites, signin: signin, parts: parts, strict: strict)
    }
}

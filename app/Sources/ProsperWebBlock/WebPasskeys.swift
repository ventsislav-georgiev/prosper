import Foundation
import WebKit

/// #3252: what makes a block one for a sign-in. A block without it has no passkey script and no handler. The count of its
/// questions is here, so a block that is opened again for the same sign-in does not start anew.
@MainActor package final class WebSignIn: PasskeyPrivate {
    static let most = 5

    /// The exact hosts, in lower case (PasskeyAsk).
    nonisolated let hosts: Set<String>
    let ends: ContinuousClock.Instant
    /// Gets each question that passed every check.
    let asks: @MainActor (WebPasskeyQuestion) -> Void
    /// Told once for each question it got, whatever ended it: the phone's card goes away.
    let ended: @MainActor (UUID, WebPasskeyEnd) -> Void
    /// #3253: the page of the block crashed, or its way out ended.
    let crashed: @MainActor () -> Void
    fileprivate(set) var asked = 0

    package init(hosts: Set<String>, ends: ContinuousClock.Instant, asks: @escaping @MainActor (WebPasskeyQuestion) -> Void,
                 ended: @escaping @MainActor (UUID, WebPasskeyEnd) -> Void, crashed: @escaping @MainActor () -> Void = {}) {
        (self.hosts, self.ends, self.asks, self.ended, self.crashed) = (hosts, ends, asks, ended, crashed)
    }

    package nonisolated var sizes: KeyValuePairs<String, Int> { ["hosts": hosts.count] }
}

package enum WebPasskeyEnd: Sendable {
    case answered
    /// The person said no, or the phone has no key.
    case refused
    /// The page took it back, or the person stopped the page.
    case stopped
    /// Its document is gone: another one, a crash, or the end of the block.
    case left
    case timeOver
}

/// Where a question is open: WebPasskeys. The rows of the phone's frames have one without a page.
@MainActor protocol WebPasskeyHome: AnyObject {
    func answer(_ id: UUID, _ raw: PasskeyAnswer.Raw) -> WebPasskeyQuestion.Taken
    func refuse(_ id: UUID)
}

/// One question of one document. `id` is Prosper's: two questions with the same content are equal in PasskeyAsk.
@MainActor package struct WebPasskeyQuestion: PasskeyPrivate {
    package enum Taken: Equatable, Sendable {
        case taken
        /// The question ended before. Nothing happened.
        case gone
        /// Not an answer to this question, which stays open.
        case wrong(PasskeyAnswer.Refusal)
    }

    package nonisolated let id: UUID
    package nonisolated let ask: PasskeyAsk
    fileprivate weak var home: (any WebPasskeyHome)?

    init(id: UUID, ask: PasskeyAsk, home: (any WebPasskeyHome)? = nil) { (self.id, self.ask, self.home) = (id, ask, home) }

    package func answer(_ raw: PasskeyAnswer.Raw) -> Taken { home?.answer(id, raw) ?? .gone }
    /// "No", or no key.
    package func refuse() { home?.refuse(id) }

    package nonisolated var sizes: KeyValuePairs<String, Int> { ask.sizes }
}

/// #3252: the native end of WebPasskeyScript, one for each block of a sign-in. The page is hostile and can call it directly.
///
/// WebKit raises when a reply handler is dropped without an answer. An open question is held by its own clock, so it is
/// answered at its end time at the latest, also when the block is let go of without a close.
@MainActor final class WebPasskeys: NSObject, WKScriptMessageHandlerWithReply, WebPasskeyHome {
    typealias Reply = @MainActor @Sendable ([String: String]?) -> Void

    private struct Open: PasskeyPrivate {
        let id: UUID, ask: PasskeyAsk, end: ContinuousClock.Instant
        /// The page's name for it, only for its "stop".
        let name: String
        let reply: Reply, clock: Task<Void, Never>
        var sizes: KeyValuePairs<String, Int> { ask.sizes }
    }

    /// Before every refusal but the one for the rpId, so that a page cannot tell a "no" from a check of ours.
    static let wait: Duration = .milliseconds(300)
    private static let notAllowed = ["no": "NotAllowedError"]

    private let signIn: WebSignIn
    private weak var view: WebBlockView?
    private var open: Open?

    init(_ signIn: WebSignIn, in view: WebBlockView) {
        (self.signIn, self.view) = (signIn, view)
        super.init()
        let controller = view.configuration.userContentController
        controller.addUserScript(WebPasskeyScript.userScript())
        controller.addScriptMessageHandler(self, contentWorld: .page, name: WebPasskeyScript.handler)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        // #3260: another view can share the controller. Only the page of the block asks, and only it stops what it asked.
        guard let from = message.webView, from === view else { return Self.refuse { replyHandler($0, nil) } }
        let frame = message.frameInfo, origin = frame.securityOrigin
        takes(message.body, from: .init(scheme: origin.protocol, host: origin.host, port: origin.port, isMainFrame: frame.isMainFrame)) {
            replyHandler($0, nil)
        }
    }

    /// Nothing looks into `body` before `fits` has passed it: a list can hold itself.
    func takes(_ body: Any, from origin: PasskeyAsk.Origin, _ reply: @escaping Reply) {
        guard origin.isMainFrame, PasskeyAsk.fits(body), let fields = body as? [String: Any], let op = fields["op"] as? String,
              let name = fields["n"] as? String, (1...64).contains(name.utf8.count) else { return Self.refuse(reply) }
        switch op {
        case "stop":
            if open?.name == name { end(.stopped) }   // a late one of an earlier question names another
            reply(nil)
        case "get": asks(fields, name, from: origin, reply)
        default: Self.refuse(reply)   // "create" too
        }
    }

    private func asks(_ message: [String: Any], _ name: String, from origin: PasskeyAsk.Origin, _ reply: @escaping Reply) {
        let ask: PasskeyAsk
        do throws(PasskeyAsk.Refusal) {
            ask = try PasskeyAsk(message: message, from: origin, hosts: signIn.hosts, secondsLeft: (signIn.ends - .now) / .seconds(1))
        } catch {
            return error == .rpId ? reply(["no": "SecurityError"]) : Self.refuse(reply)
        }
        guard isThere(ask), open == nil, signIn.asked < WebSignIn.most else { return Self.refuse(reply) }
        signIn.asked += 1
        let id = UUID(), end = ContinuousClock.now + .seconds(ask.seconds)   // finite and within the sign-in: PasskeyAsk
        let clock = Task { [self] in   // holds this object, see above
            try? await Task.sleep(until: end, clock: .continuous)
            if !Task.isCancelled, open?.id == id { self.end(.timeOver) }
        }
        open = Open(id: id, ask: ask, end: end, name: name, reply: reply, clock: clock)
        signIn.asks(WebPasskeyQuestion(id: id, ask: ask, home: self))
    }

    /// The page on screen is of the host that asked. A document that was left may still have a message on its way.
    private func isThere(_ ask: PasskeyAsk) -> Bool { view?.guardian.block?.address == "https://" + ask.host }

    func answer(_ id: UUID, _ raw: PasskeyAnswer.Raw) -> WebPasskeyQuestion.Taken {
        guard let open, open.id == id else { return .gone }
        guard isThere(open.ask) else { end(.left); return .gone }
        guard .now < open.end else { end(.timeOver); return .gone }   // the clock may come late
        let answer: PasskeyAnswer
        do throws(PasskeyAnswer.Refusal) { answer = try PasskeyAnswer(raw, for: open.ask) } catch { return .wrong(error) }
        end(.answered, answer.raw)
        return .taken
    }

    func refuse(_ id: UUID) {
        if open?.id == id { end(.refused) }
    }

    func pageCrashed() { signIn.crashed() }

    /// The open question, if there is one, ends: the page has its answer, and who took the question is told. Both once.
    func end(_ why: WebPasskeyEnd, _ answer: PasskeyAnswer.Raw? = nil) {
        guard let open else { return }
        self.open = nil
        open.clock.cancel()
        if let answer {
            var out = ["id": Self.text(answer.keyId), "client": Self.text(answer.clientDataJSON), "auth": Self.text(answer.authenticatorData),
                       "sig": Self.text(answer.signature)]
            if let user = answer.userHandle { out["user"] = Self.text(user) }
            open.reply(out)
        } else if why == .left {
            open.reply(Self.notAllowed)   // now: nobody is there to measure it, and the view may go
        } else {
            Self.refuse(open.reply)
        }
        signIn.ended(open.id, why)
    }

    private static func refuse(_ reply: @escaping Reply) {
        Task {
            try? await Task.sleep(for: wait)
            reply(notAllowed)
        }
    }

    /// base64url without padding.
    private static func text(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

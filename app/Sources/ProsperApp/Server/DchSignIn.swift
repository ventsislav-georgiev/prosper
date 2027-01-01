import Foundation
import ProsperEngineKernel
import ProsperWebBlock

/// #3254: frame 0x36, the sign-ins from the phone. On the TLS listener only (`DchFrame.tlsOnly`), and only in a build that has the frames
/// (WebSignIns.hasPhoneFrames). What a request asks for is WebSignInFrame's; who may ask is decided here, in one place.
struct DchSignIn: Sendable {
    /// Whether this node is the iPhone a person let in with the switch in Settings (#3486).
    var mayAnswer: @MainActor @Sendable (TailscaleNode) -> Bool = { PhoneSignInSwitch.shared.mayAnswer($0.nodeID) }
    /// #3486: `confirmed`, the one word of a node that is not let in. It is an offer to the person and lets nobody in.
    var confirms: @MainActor @Sendable (String, TailscaleNode) -> WebSignInConfirmed = { PhoneSignInSwitch.shared.confirmed($0, from: $1) }
    var isOn: @MainActor @Sendable () -> Bool = { AgentWebPages.shared.signIns.isOn(browserPane: EngineSettings.current.agentBrowserPane) }
    var turnOff: @MainActor @Sendable () -> Void = { AgentWebPages.shared.signIns.turnOff() }
    var engine: @MainActor @Sendable () -> WebSignIns? = { AgentWebPages.shared.signIns.requests }

    static let live = DchSignIn()

    /// The one check. `node`: the peer the owner check gave the verdict `owner`; nil for every other verdict it lets in. An empty id is no
    /// device: whois gives one when it does not know it.
    @MainActor func letsIn(_ node: TailscaleNode?) -> Bool {
        guard let node, !node.nodeID.isEmpty else { return false }
        return mayAnswer(node) && isOn()
    }

    /// Exactly one reply. Before the check only the word of the request is looked at, and of an unverified peer nothing at all.
    @MainActor func handle(_ payload: Data, from node: TailscaleNode?, reply: DchControlOps.Reply) async {
        guard let node, !node.nodeID.isEmpty else { return reply(Self.error(.off)) }
        let fields = DchFrame.request(payload)
        guard letsIn(node) || WebSignInFrame.isConfirmed(fields) else { return reply(Self.error(.off)) }
        let frame = WebSignInFrame(engine: engine(), device: node.nodeID, turnOff: turnOff, confirms: { confirms($0, node) }, isStillIn: { letsIn(node) })
        switch await frame.reply(to: fields) {
        case .done(let json): reply(DchFrame.encode(DchFrame.ok, [UInt8](json)))
        case .refused(let code, let why): reply(Self.error(code, why: why))
        }
    }

    static func error(_ code: WebSignInRefused, why: String? = nil) -> Data {
        var out = ["message": code.message, "code": code.rawValue]
        out["why"] = why
        return DchFrame.encode(DchFrame.error, json: out)
    }
}

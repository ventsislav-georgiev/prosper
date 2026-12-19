import XCTest
@testable import ProsperApp
@testable import ProsperDCH
import ProsperTerminal

/// #2755 (Engine X-ray phase 2): a session key's X-ray target is ProsperDCH's XrayTarget.of(key:), so an engine host
/// resolves the same target the app's XrayRefLink.target does: a local key by name in its socket dir, a remote key
/// ("@host" in the dir slot, AgentSessionKey.remoteHost) as "host:name" with no dir, and none for a name or host dch
/// would read as a flag. No row runs dch.
final class XrayTargetEngineTests: XCTestCase {
    @MainActor func testTheEnginesTargetOfAKeyIsTheAppsRefLinkTarget() {
        let local = AgentSessionKey(dir: "/tmp/dch-501", name: "api")
        let remote = AgentTerminalSpawn.remoteKey(host: "mini", name: "api-qa")
        let flag = AgentSessionKey(dir: "/tmp/dch-501", name: "-x")
        let flagHost = AgentTerminalSpawn.remoteKey(host: "-x", name: "api")
        let emptyHost = AgentSessionKey(dir: "@", name: "api")
        XCTAssertEqual(XrayTarget.of(key: local), XrayTarget(name: "api", dir: "/tmp/dch-501"))
        XCTAssertEqual(XrayTarget.of(key: remote), XrayTarget(name: "mini:api-qa", dir: nil))
        XCTAssertTrue(XrayTarget.of(key: flag) == nil && XrayTarget.of(key: flagHost) == nil && XrayTarget.of(key: emptyHost) == nil)
        for key in [local, remote, flag, flagHost, emptyHost] {
            XCTAssertEqual(XrayTarget.of(key: key), XrayRefLink.target(key), key.dir + " " + key.name)
        }
    }

    /// D3: one remote-host rule. ProsperTerminal's AgentTerminalSpawn.remoteHost forwards to AgentSessionKey.remoteHost.
    func testTheTerminalsRemoteHostIsTheKeysOwn() {
        let keys = [AgentSessionKey(dir: "/tmp/dch-501", name: "api"), AgentTerminalSpawn.remoteKey(host: "mini", name: "api"),
                    AgentSessionKey(dir: "@", name: "api")]
        XCTAssertEqual(keys.map(\.remoteHost), [nil, "mini", ""])
        XCTAssertEqual(keys.map { AgentTerminalSpawn.remoteHost($0) }, keys.map(\.remoteHost))
    }
}

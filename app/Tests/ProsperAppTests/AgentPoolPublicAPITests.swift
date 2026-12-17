import Foundation
import XCTest
@testable import ProsperAgentPool
import ProsperEngineKernel

/// #2714 (docs/prosper-as-library.md 2.2, "AgentPool"): the pool's public facade. Pool.status is host.ccpool.status()
/// typed (labels and states only), Pool.routing is today's session env rule, and Pool(config:host:) never reaches the
/// Keychain under XCTest. A temp folder, memory secrets, a scratch defaults store and an ephemeral loopback port; the
/// upstream is 127.0.0.1:9 and is never dialled. No keeper (no peer identity), no real pool folder.
@MainActor
final class AgentPoolPublicAPITests: XCTestCase {
    /// A pool over a runtime on this row's temp folder, with four accounts: alpha ready, beta limited for an hour, gamma
    /// held for two, delta refused.
    private func rig() throws -> (pool: Pool, now: Int) {
        let dir = tempDir()
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        let runtime = AgentPoolRuntime(directory: dir.appendingPathComponent("agentpool"), secrets: AgentPoolMemorySecrets(),
                                       config: cfg, vaultURL: dir.appendingPathComponent("vault-file"),
                                       defaults: scratchDefaults("pool-api"), probeBase: cfg.upstream,
                                       logger: AgentPoolCapturingLogger(), trash: { _ in }, baseURLProbe: nil)
        addTeardownBlock { await MainActor.run { runtime.quit() } }
        for label in ["alpha", "beta", "gamma", "delta"] {
            _ = try runtime.store.addAccount(label: label, token: "tok-\(label)", secrets: runtime.secrets)
        }
        let now = Int(Date().timeIntervalSince1970)
        runtime.store.mutate { st in
            _ = st.bench("beta", claim: AgentPoolCore.fiveHour, until: now + 3600, now: Double(now))
            _ = st.hold("gamma", hours: 2, now: Double(now))
            st.accounts["delta"]?.refused = now - 60
        }
        return (Pool(runtime: runtime), now)
    }

    private func rows(_ status: PoolStatus) -> [String] {
        status.accounts.map { "\($0.label):\($0.state.rawValue):\($0.until.map(String.init) ?? "-")" }
    }

    /// The JSON answer's rows, in the same "label:state:until" form.
    private func rows(json: String) throws -> [String] {
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return (obj["accounts"] as? [[String: Any]] ?? []).map { row in
            "\(row["label"] as? String ?? "?"):\(row["state"] as? String ?? "?"):\((row["until"] as? Int).map(String.init) ?? "-")"
        }
    }

    /// Stopped, then started (the bound port, the current account active), then quit: each state as the status answer
    /// gives it, alphabetical, `until` only on the limited and held accounts.
    func testStatusIsTheStatusAnswerTyped() async throws {
        let (pool, now) = try rig()
        let stopped = pool.status
        XCTAssertFalse(stopped.running)
        XCTAssertEqual(stopped.port, 0, "stopped: the configured port")
        XCTAssertTrue(stopped.current == nil)
        XCTAssertEqual(rows(stopped), ["alpha:ready:-", "beta:limited:\(now + 3600)", "delta:refused:-", "gamma:held:\(now + 7200)"])
        XCTAssertEqual(rows(stopped), try rows(json: pool.runtime.service.statusJSON()))

        await pool.start()
        guard case .running(let port) = pool.runtime.service.status else { return XCTFail("\(pool.runtime.service.status)") }
        pool.runtime.store.mutate { $0.current = "alpha" }
        let running = pool.status
        XCTAssertTrue(running.running)
        XCTAssertEqual(running.port, port, "running: the bound port")
        XCTAssertEqual(running.current, "alpha")
        XCTAssertEqual(rows(running).first, "alpha:active:-")
        XCTAssertEqual(rows(running), try rows(json: pool.runtime.service.statusJSON()))

        pool.quit()
        XCTAssertFalse(pool.status.running)
    }

    /// The routing contributor: while the proxy runs with an account, a Claude session's base URL is this pool's; quit,
    /// it is not. Any other key is kept.
    func testRoutingPointsANewClaudeSessionAtTheRunningPool() async throws {
        let (pool, _) = try rig()
        await pool.start()
        guard case .running(let port) = pool.runtime.service.status else { return XCTFail("\(pool.runtime.service.status)") }
        let url = "http://127.0.0.1:\(port)"
        let routed = pool.routing(["claude"], ["HOME": "/Users/example"])
        XCTAssertEqual(routed["ANTHROPIC_BASE_URL"], url)
        XCTAssertEqual(routed["HOME"], "/Users/example")
        pool.quit()
        let off = pool.routing(["claude"], ["HOME": "/Users/example"])
        XCTAssertNotEqual(off["ANTHROPIC_BASE_URL"], url, "a stopped pool routes nothing to its port")
        XCTAssertEqual(off["HOME"], "/Users/example")
    }

    /// The public status types carry labels and states only: no field named like a token, secret, Keychain id or usage.
    func testThePublicStatusTypesCarryNoSecretField() throws {
        let (pool, _) = try rig()
        let status = pool.status
        XCTAssertEqual(status.accounts.count, 4)
        let account = try XCTUnwrap(status.accounts.first)
        let names = Mirror(reflecting: status).children.compactMap(\.label) + Mirror(reflecting: account).children.compactMap(\.label)
        XCTAssertEqual(names, ["running", "port", "current", "accounts", "label", "state", "until"])
        for name in names {
            for banned in ["token", "secret", "keychain", "usage"] where name.lowercased().contains(banned) {
                XCTFail("\(name) names \(banned)")
            }
        }
    }

    /// Pool(config:host:) builds on the config's folder and port, with memory secrets under XCTest, and starts nothing.
    func testThePublicInitUsesTheConfigAndNoKeychainUnderTest() throws {
        let dir = tempDir()
        let config = PoolConfig(directory: dir.appendingPathComponent("agentpool"), port: 0, keychainService: "example.pool.service",
                                keeperPath: "/Users/example/no-keeper", launcherPath: nil)
        let host = EngineHost(storageRoot: dir, tools: ToolLocator(dch: nil), defaults: scratchDefaults("pool-api-init"))
        let pool = Pool(config: config, host: host)
        addTeardownBlock { await MainActor.run { pool.quit() } }
        // Not mutated: this guard keeps a test off the Keychain (Pool.swift's XCTest check).
        XCTAssertTrue(pool.runtime.secrets is AgentPoolMemorySecrets, "no Keychain under XCTest")
        XCTAssertTrue(pool.runtime.service.config.keeper == nil, "no peer identity: no keeper")
        XCTAssertEqual(pool.runtime.store.directory, config.directory)
        let status = pool.status
        XCTAssertFalse(status.running)
        XCTAssertEqual(status.port, 0)
        XCTAssertEqual(status.accounts, [])
    }
}

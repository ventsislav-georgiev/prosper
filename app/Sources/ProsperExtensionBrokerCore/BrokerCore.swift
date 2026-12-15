// SPDX-License-Identifier: GPL-3.0-or-later
//
// #2625: the logic of Prosper's mode (b) broker (docs/extension-api-v2.md section 3), apart from XPC so rows can run it.
// The broker hands out one endpoint and holds no grants logic. It takes a checkIn only from Prosper's own signature:
// identifier "eu.illegible.prosper" and certificate leaf = H"<sha1>", where bundle.sh writes the sha1 of the signing
// certificate into the launch agent at signing time. A build with no pin (ad-hoc) refuses every checkIn.

import Foundation
import ProsperExtensionKit

public enum BrokerHostPin {
    /// The pin from the launch agent's environment: exactly 40 hex digits, lowercased. Anything else is no pin.
    public static func pin(environment: [String: String]) -> String? {
        guard let raw = environment[ProsperExtensionXPC.hostLeafEnvironmentKey] else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard text.utf8.count == 40, text.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
        else { return nil }
        return text
    }

    /// The code requirement a checkIn peer must meet: Prosper's bundle id and its own leaf certificate. nil with no pin.
    public static func requirement(pin: String?) -> String? {
        guard let pin else { return nil }
        return "identifier \"\(ProsperExtensionXPC.hostBundleID)\" and certificate leaf = H\"\(pin)\""
    }
}

/// The broker's state: the endpoint Prosper checked in, and the clients waiting for one. Generic over the endpoint so
/// rows use plain values. Thread-safe.
public final class BrokerState<Endpoint>: @unchecked Sendable {
    public typealias Waiter = (Endpoint) -> Void

    private let lock = NSLock()
    private var current: Endpoint?          // guarded by `lock`
    private var generation = 0              // guarded by `lock`
    private var waiters: [(token: Int, waiter: Waiter)] = []   // guarded by `lock`
    private var nextToken = 0               // guarded by `lock`

    public init() {}

    /// The checked-in endpoint, nil while Prosper is away.
    public var endpoint: Endpoint? { lock.withLock { current } }

    /// Takes `endpoint` from a peer that met the host requirement and wakes every waiting client with it ("host is
    /// back"). Returns the check-in's generation, which `hostLeft` compares.
    @discardableResult
    public func checkIn(_ endpoint: Endpoint) -> Int {
        let (woken, gen): ([Waiter], Int) = lock.withLock {
            current = endpoint
            generation += 1
            defer { waiters.removeAll() }
            return (waiters.map { $0.waiter }, generation)
        }
        for w in woken { w(endpoint) }
        return gen
    }

    /// The host connection of check-in `generation` ended: drop its endpoint, unless a newer check-in replaced it.
    public func hostLeft(generation gen: Int) {
        lock.withLock {
            if generation == gen { current = nil }
        }
    }

    /// A client waits for the host. Answered at once when an endpoint is there (nil token), else at the next checkIn;
    /// the returned token drops the wait (`drop`) when the client goes first.
    @discardableResult
    public func waitForHost(_ waiter: @escaping Waiter) -> Int? {
        let (now, token): (Endpoint?, Int?) = lock.withLock {
            if let current { return (current, nil) }
            nextToken += 1
            waiters.append((nextToken, waiter))
            return (nil, nextToken)
        }
        if let now { waiter(now) }
        return token
    }

    /// Drops the wait of `token` (its client connection ended). A wait already answered is gone: nothing happens.
    public func drop(_ token: Int) {
        lock.withLock { waiters.removeAll { $0.token == token } }
    }

    /// Clients waiting now.
    public var waiting: Int { lock.withLock { waiters.count } }
}

/// One client connection's waits (#2654): the broker makes one per accepted client connection, and that connection's
/// invalidation handler calls `ended()`, which drops every wait it still holds, so a client that went is not kept
/// until the next checkIn. Thread-safe.
public final class BrokerClientWaits<Endpoint>: @unchecked Sendable {
    private let state: BrokerState<Endpoint>
    private let lock = NSLock()
    private var tokens: [Int] = []   // guarded by `lock`
    private var over = false         // guarded by `lock`

    public init(state: BrokerState<Endpoint>) { self.state = state }

    public func waitForHost(_ waiter: @escaping BrokerState<Endpoint>.Waiter) {
        guard let token = state.waitForHost(waiter) else { return }
        let late: Bool = lock.withLock {
            if over { return true }
            tokens.append(token)
            return false
        }
        // The connection ended while the wait was being added: drop it now.
        if late { state.drop(token) }
    }

    /// The client connection ended: drop its waits.
    public func ended() {
        let mine: [Int] = lock.withLock {
            over = true
            defer { tokens.removeAll() }
            return tokens
        }
        for t in mine { state.drop(t) }
    }
}

/// Whether the broker's host side takes a checkIn: only with a pin (the requirement itself is checked by the system on
/// the connection). A dev or unsigned build has none and takes no checkIn.
public enum BrokerHostGate {
    public static func accepts(requirement: String?) -> Bool { requirement != nil }

    public static let noPinMessage =
        "no host pin (a dev or unsigned build): every checkIn is refused, so mode (b) extensions cannot reach Prosper"
}

/// One host connection's logic (#2657), apart from XPC. With a pin the system has checked the peer against the host
/// requirement before any message arrives, and the session takes checkIn and quit. With no pin the broker still
/// accepts the connection (before #2657 it refused it, and Prosper could not tell that from "broker not found"), but
/// only so that checkIn answers false, the refusal Prosper stops retrying on: such a session takes no endpoint and
/// no quit. `build` answers on both: a version string is all it gives away. Thread-safe.
public final class BrokerHostSession<Endpoint>: @unchecked Sendable {
    private let state: BrokerState<Endpoint>
    private let pinned: Bool
    private let launchBuild: String?
    private let exit: @Sendable () -> Void
    private let lock = NSLock()
    private var generation: Int?   // guarded by `lock`

    /// `launchBuild`: the broker's app bundle CFBundleVersion read at broker launch. `exit`: ends the process.
    public init(state: BrokerState<Endpoint>, pinned: Bool, launchBuild: String?, exit: @escaping @Sendable () -> Void) {
        self.state = state
        self.pinned = pinned
        self.launchBuild = launchBuild
        self.exit = exit
    }

    /// Takes `endpoint` (pinned only) and answers whether it was taken.
    public func checkIn(_ endpoint: Endpoint) -> Bool {
        guard pinned else { return false }
        let gen = state.checkIn(endpoint)
        lock.withLock { generation = gen }
        return true
    }

    public var build: String? { launchBuild }

    /// Exits (pinned only), so launchd starts the binary now on disk on the next lookup. Answers whether it will exit.
    @discardableResult
    public func quit() -> Bool {
        guard pinned else { return false }
        exit()
        return true
    }

    /// The connection ended: drop its own checked-in endpoint.
    public func ended() {
        guard let gen = lock.withLock({ generation }) else { return }
        state.hostLeft(generation: gen)
    }
}

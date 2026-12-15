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
    private var waiters: [Waiter] = []      // guarded by `lock`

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
            return (waiters, generation)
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

    /// A client waits for the host. Answered at once when an endpoint is there, else at the next checkIn.
    public func waitForHost(_ waiter: @escaping Waiter) {
        let now: Endpoint? = lock.withLock {
            if let current { return current }
            waiters.append(waiter)
            return nil
        }
        if let now { waiter(now) }
    }

    /// Clients waiting now.
    public var waiting: Int { lock.withLock { waiters.count } }
}

/// Whether the broker's host listener takes a connection: only with a pin (the requirement itself is checked by the
/// system on the listener). A dev or unsigned build has none and takes no host connection.
public enum BrokerHostGate {
    public static func accepts(requirement: String?) -> Bool { requirement != nil }

    public static let noPinMessage =
        "no host pin (a dev or unsigned build): every checkIn is refused, so mode (b) extensions cannot reach Prosper"
}

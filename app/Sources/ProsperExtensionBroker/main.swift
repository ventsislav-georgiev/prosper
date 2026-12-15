// SPDX-License-Identifier: GPL-3.0-or-later
//
// #2625: Prosper's mode (b) broker (docs/extension-api-v2.md section 3). launchd starts it from the launch agent
// bundle.sh writes (Contents/Library/LaunchAgents/eu.illegible.prosper.extensions.plist), registered by Prosper with
// SMAppService.agent. It owns two Mach names: the client one hands out Prosper's front endpoint and holds "host is
// back" waits; the host one takes Prosper's checkIn, and only from a peer that meets the pinned host requirement.
// The logic is BrokerState / BrokerHostPin (ProsperExtensionBrokerCore); this file is the XPC glue.

import Foundation
import os
import ProsperExtensionBrokerCore
import ProsperExtensionKit

enum Broker {
    static let log = Logger(subsystem: "eu.illegible.prosper.extensions", category: "broker")
    static let state = BrokerState<NSXPCListenerEndpoint>()
    static let hostRequirement =
        BrokerHostPin.requirement(pin: BrokerHostPin.pin(environment: ProcessInfo.processInfo.environment))
}
if Broker.hostRequirement == nil { Broker.log.error("\(BrokerHostGate.noPinMessage, privacy: .public)") }

/// An endpoint crossing into an @Sendable reply.
struct Box: @unchecked Sendable { let endpoint: NSXPCListenerEndpoint }

final class ClientSide: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        // #2654: one session per client connection, so its end drops the waits it still holds.
        let session = ClientSession()
        c.exportedInterface = NSXPCInterface(with: ProsperBrokerClientXPC.self)
        c.exportedObject = session
        c.invalidationHandler = { @Sendable in session.waits.ended() }
        c.interruptionHandler = { @Sendable in session.waits.ended() }
        c.resume()
        return true
    }
}

/// One client connection: its "host is back" waits, dropped when the connection ends.
final class ClientSession: NSObject, ProsperBrokerClientXPC, @unchecked Sendable {
    let waits = BrokerClientWaits(state: Broker.state)

    func endpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void) { reply(Broker.state.endpoint) }

    func waitForHost(reply: @escaping @Sendable (NSXPCListenerEndpoint) -> Void) {
        waits.waitForHost { reply(Box(endpoint: $0).endpoint) }
    }
}

final class HostSide: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        guard BrokerHostGate.accepts(requirement: Broker.hostRequirement), let requirement = Broker.hostRequirement else {
            Broker.log.error("checkIn refused: \(BrokerHostGate.noPinMessage, privacy: .public)")
            return false
        }
        // The system checks the peer against the requirement before any message reaches the exported object.
        c.setCodeSigningRequirement(requirement)
        let session = HostSession()
        c.exportedInterface = NSXPCInterface(with: ProsperBrokerHostXPC.self)
        c.exportedObject = session
        c.invalidationHandler = { @Sendable in session.ended() }
        c.interruptionHandler = { @Sendable in session.ended() }
        c.resume()
        return true
    }
}

/// One host connection: the generation of its checkIn, so its end drops only its own endpoint.
final class HostSession: NSObject, ProsperBrokerHostXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var generation: Int?

    func checkIn(_ endpoint: NSXPCListenerEndpoint, reply: @escaping @Sendable (Bool) -> Void) {
        let gen = Broker.state.checkIn(endpoint)
        lock.withLock { generation = gen }
        Broker.log.notice("host checked in (generation \(gen))")
        reply(true)
    }

    func ended() {
        guard let gen = lock.withLock({ generation }) else { return }
        Broker.state.hostLeft(generation: gen)
    }
}

let clientSide = ClientSide()
let hostSide = HostSide()
let clientListener = NSXPCListener(machServiceName: ProsperExtensionXPC.serviceName)
clientListener.delegate = clientSide
let hostListener = NSXPCListener(machServiceName: ProsperExtensionXPC.hostCheckInName)
hostListener.delegate = hostSide
clientListener.resume()
hostListener.resume()
dispatchMain()

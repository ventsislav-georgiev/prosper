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
    /// #2657: the CFBundleVersion of the app bundle this binary was launched from (Contents/MacOS is inside the app, so
    /// Bundle.main is Prosper.app). Read at launch, below, before an update can replace the bundle, so a broker still
    /// running the old binary reports the old build.
    static let launchBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
}
if Broker.hostRequirement == nil { Broker.log.error("\(BrokerHostGate.noPinMessage, privacy: .public)") }
Broker.log.notice("broker build \(Broker.launchBuild ?? "none", privacy: .public)")   // reads launchBuild now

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
        let pinned = BrokerHostGate.accepts(requirement: Broker.hostRequirement)
        if pinned, let requirement = Broker.hostRequirement {
            // The system checks the peer against the requirement before any message reaches the exported object.
            c.setCodeSigningRequirement(requirement)
        } else {
            // #2657: taken unpinned only so that checkIn can answer the refusal (BrokerHostSession takes no endpoint
            // and no quit without a pin); before, the connection was refused and Prosper retried every 30 s.
            Broker.log.error("checkIn refused: \(BrokerHostGate.noPinMessage, privacy: .public)")
        }
        let session = HostSession(BrokerHostSession(state: Broker.state, pinned: pinned, launchBuild: Broker.launchBuild) {
            // Let the reply-less quit message finish, then end; launchd starts the binary now on disk on the next lookup.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { exit(0) }
        })
        c.exportedInterface = NSXPCInterface(with: ProsperBrokerHostXPC.self)
        c.exportedObject = session
        c.invalidationHandler = { @Sendable in session.core.ended() }
        c.interruptionHandler = { @Sendable in session.core.ended() }
        c.resume()
        return true
    }
}

/// One host connection, the XPC face of BrokerHostSession: the generation of its checkIn, so its end drops only its
/// own endpoint.
final class HostSession: NSObject, ProsperBrokerHostXPC, @unchecked Sendable {
    let core: BrokerHostSession<NSXPCListenerEndpoint>
    init(_ core: BrokerHostSession<NSXPCListenerEndpoint>) { self.core = core }

    func checkIn(_ endpoint: NSXPCListenerEndpoint, reply: @escaping @Sendable (Bool) -> Void) {
        let took = core.checkIn(endpoint)
        Broker.log.notice("host checkIn \(took ? "taken" : "refused: no pin", privacy: .public)")
        reply(took)
    }

    func build(reply: @escaping @Sendable (String?) -> Void) { reply(core.build) }

    func quit() {
        if core.quit() { Broker.log.notice("quit asked by the host: exiting for the new binary") }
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

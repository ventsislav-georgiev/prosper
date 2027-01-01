import Darwin
import Foundation
import os
import ProcessHelperCore
import SystemConfiguration

/// #3200: takes connections in. The order is the rule: the signature, then the user at the screen, only then a place.
final class ProcessHelperListener: NSObject, NSXPCListenerDelegate, Sendable {
    private let server: ProcessHelperServer
    private let requirement: String

    init(_ server: ProcessHelperServer, requirement: String = ProcessHelperClientRule.requirement) {
        (self.server, self.requirement) = (server, requirement)
    }

    /// macOS then refuses a stranger "before consulting the delegate" (NSXPCConnection.h). The listener does not keep `self`.
    func serve(_ listener: NSXPCListener) {
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(requirement)   // and with each message
        guard let id = server.connect(user: connection.effectiveUserIdentifier) else { return false }
        connection.exportedInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
        connection.exportedObject = ProcessHelperDoor(server, id)
        connection.invalidationHandler = { [server] in server.disconnect(id) }
        connection.resume()
        return true
    }
}

/// What one connection can call.
private final class ProcessHelperDoor: NSObject, ProcessHelperProtocol, Sendable {
    private let server: ProcessHelperServer
    private let id: UInt64
    init(_ server: ProcessHelperServer, _ id: UInt64) { (self.server, self.id) = (server, id) }

    func helperInfo(reply: @escaping @Sendable (Int32, UInt32) -> Void) { reply(ProcessHelper.version, HelperCall.reads | HelperAction.group) }

    func ask(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64,
             reply: @escaping @Sendable (Int32, Data?) -> Void) {
        server.ask(Self.call(groups, number, count, [first, second, third, fourth]), from: id, reply)
    }

    func setReads(on: Bool, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, reply: @escaping @Sendable (Int32) -> Void) {
        server.setReads(on, HelperForm(first, second, third, fourth), from: id, reply)
    }

    func act(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, fifth: UInt64,
             reply: @escaping @Sendable (Int32, Data?) -> Void) {
        let values = [first, second, third, fourth, fifth]
        server.act(count > values.count ? nil : HelperActCall(groups: groups, number: number, values: Array(values.prefix(Int(count)))), from: id, reply)
    }

    static func call(_ groups: UInt32, _ number: UInt32, _ count: UInt32, _ values: [UInt64]) -> HelperCall? {
        guard count <= values.count else { return nil }
        return HelperCall(groups: groups, number: number, values: Array(values.prefix(Int(count))))
    }
}

/// The program. No test runs it.
package enum ProcessHelperDaemon {
    package static func run() -> Never {
        log(.start(version: Int(ProcessHelper.version)))
        let server = ProcessHelperServer(ProcessHelperOutside(
            now: { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }, userAtScreen: userAtScreen, reads: { HelperSwitch.read() },
            save: { HelperSwitchFile.write($0) }, right: .live, acting: .live,
            look: ProcessRef.live, read: { ProcessHelperReads.read($0, person: $1) }, disk: .live, purge: .live, log: log,
            end: { log(.end($0)); exit(0) }))
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: server.queue)
        term.setEventHandler { server.stop() }
        term.resume()
        let listener = NSXPCListener(machServiceName: ProcessHelper.label), door = ProcessHelperListener(server)
        door.serve(listener)
        withExtendedLifetime((term, listener, door)) { dispatchMain() }
    }

    private static let logger = Logger(subsystem: "eu.illegible.prosper", category: "processhelper")

    /// The only place that logs. HelperLogLine holds numbers and closed lists only.
    @Sendable private static func log(_ line: HelperLogLine) { logger.notice("\(line.text, privacy: .public)") }

    /// The login window counts as nobody.
    @Sendable private static func userAtScreen() -> uid_t? {
        var user: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &user, nil), name as String != "loginwindow", user != 0 else { return nil }
        return user
    }
}

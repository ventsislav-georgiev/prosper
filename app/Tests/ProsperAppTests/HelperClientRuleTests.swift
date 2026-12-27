import Security
import XCTest
@testable import ProsperHelperProtocol

/// #3047: a foreign caller is refused before the root daemon counts it. The listeners here are anonymous ones of this
/// process, and the stranger is the test process itself, which is not signed as Prosper. No helper, no Mach service.
final class HelperClientRuleTests: XCTestCase {

    /// Counts as main.swift's delegate does, then turns the peer away: nothing is exported here.
    private final class Door: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        private let core = LidHelperCore(apply: { _ in true }, onIdle: {})
        var timesAsked: Int { lock.withLock { asked } }
        var clients: Int { lock.withLock { core.connections } }
        func open(_ id: ObjectIdentifier) { lock.withLock { core.connectionOpened(id) } }
        /// true: main.swift arms the idle exit.
        func close(_ id: ObjectIdentifier) -> Bool { lock.withLock { core.connectionClosed(id) } }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection conn: NSXPCConnection) -> Bool {
            lock.withLock {
                asked += 1
                core.connectionOpened(ObjectIdentifier(conn))
            }
            return false
        }
    }

    private var connections: [NSXPCConnection] = []
    private var listeners: [NSXPCListener] = []

    override func tearDown() {
        connections.forEach { $0.invalidate() }
        listeners.forEach { $0.invalidate() }
        connections = []
        listeners = []
        super.tearDown()
    }

    /// A stranger connects, and sends one message when `talks`: without one it stays connected until the row ends.
    private func stranger(at listener: NSXPCListener, talks: Bool) {
        let conn = NSXPCConnection(listenerEndpoint: listener.endpoint)
        conn.remoteObjectInterface = NSXPCInterface(with: ProsperHelperProtocol.self)
        conn.resume()
        connections.append(conn)
        guard talks else { return }
        let refused = expectation(description: "the stranger's call fails")
        let proxy = conn.remoteObjectProxyWithErrorHandler { _ in refused.fulfill() } as? ProsperHelperProtocol
        XCTAssertNotNil(proxy as AnyObject?)
        proxy?.helperInfo { _, _ in XCTFail("the stranger got an answer") }
        wait(for: [refused], timeout: 10)
    }

    private func listener(_ door: Door, guarded: Bool) -> NSXPCListener {
        let l = NSXPCListener.anonymous()
        l.delegate = door
        if guarded { HelperClientRule.guardListener(l) }
        l.resume()
        listeners.append(l)
        return l
    }

    func testTheRequirementCompilesAndIsTheOneInstalledHelpersAsk() {
        var compiled: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(HelperClientRule.requirement as CFString, [], &compiled), errSecSuccess)
        XCTAssertEqual(HelperClientRule.requirement,
                       #"identifier "eu.illegible.prosper" and anchor apple generic and certificate leaf[subject.OU] = "V5XV3994L8""#)
    }

    /// The control: without the rule the delegate is asked and counts the stranger. If this row fails, the next prove nothing.
    func testWithoutTheRuleAStrangerIsCounted() {
        let door = Door()
        stranger(at: listener(door, guarded: false), talks: true)
        XCTAssertEqual(door.timesAsked, 1)
        XCTAssertEqual(door.clients, 1)
    }

    func testAStrangerIsRefusedBeforeItCounts() {
        let door = Door()
        let l = listener(door, guarded: true)
        stranger(at: l, talks: false)
        stranger(at: l, talks: true)
        XCTAssertEqual(door.timesAsked, 0)
        XCTAssertEqual(door.clients, 0)
    }

    /// The real client is there, a stranger knocks and stays, the real client drops: the idle exit is armed.
    func testAStrangerBesideAClientDoesNotKeepTheHelper() {
        let door = Door(), real = NSObject()
        door.open(ObjectIdentifier(real))
        let l = listener(door, guarded: true)
        stranger(at: l, talks: false)
        stranger(at: l, talks: true)
        XCTAssertEqual(door.clients, 1)
        XCTAssertTrue(door.close(ObjectIdentifier(real)))
    }

    /// main.swift is read as text, never run: the listener is guarded before it resumes, and each connection is
    /// still checked before it counts.
    func testTheHelperGuardsTheListenerAndEachConnection() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperHelper/main.swift")
        let s = try String(contentsOf: url, encoding: .utf8)
        for order in [["\nHelperClientRule.guardListener(listener)\n", "\nlistener.resume()\n"],
                      ["\n        conn.setCodeSigningRequirement(HelperClientRule.requirement)\n",
                       "core.connectionOpened(cid)", "\n        conn.resume()\n"]] {
            for text in order { XCTAssertEqual(s.components(separatedBy: text).count, 2, text) }
            let at = order.compactMap { s.range(of: $0)?.lowerBound }
            XCTAssertEqual(at, at.sorted())
        }
        XCTAssertEqual(s.components(separatedBy: "NSXPCListener(").count, 2, "one listener")
    }
}

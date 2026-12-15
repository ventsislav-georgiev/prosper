import Foundation
import ProsperExtensionBrokerCore
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

/// #2625: mode (b) host side and broker core, without launchd, SMAppService or cross-process XPC: the peer
/// requirement strings, the gate's order, the envelope dispatch behind the grant store, the broker registration seam,
/// the broker's pin and state, the registry's mode (b) records and the enable sheet's model.
@MainActor
final class ExtensionXPCModeBTests: XCTestCase {
    private let ext = "com.example.board"
    private let app = "io.example.Board"
    private let hashA = String(repeating: "ab", count: 20)
    private let hashB = String(repeating: "0c", count: 20)

    // MARK: peer requirement

    func testMarketplaceRequirementPinsAnchorTeamAndIdentifier() {
        let id = ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE12345")
        XCTAssertEqual(ExtensionPeerRequirement.text(for: id),
                       #"anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345" and identifier "io.example.Board""#)
    }

    func testSideLoadRequirementPinsTheRecordedCDHashes() {
        let id = ModeBIdentity(appBundleID: app, route: .sideLoad, cdhashes: [hashA.uppercased(), hashB])
        XCTAssertEqual(ExtensionPeerRequirement.text(for: id),
                       "identifier \"io.example.Board\" and (cdhash H\"\(hashA)\" or cdhash H\"\(hashB)\")")
    }

    func testUnusableIdentitiesGetNoRequirement() {
        let bad: [ModeBIdentity] = [
            ModeBIdentity(appBundleID: "eu.illegible.prosper", route: .marketplace, teamID: "ABCDE12345"),
            ModeBIdentity(appBundleID: "eu.illegible.prosper.fake", route: .marketplace, teamID: "ABCDE12345"),
            ModeBIdentity(appBundleID: #"a" or identifier "b"#, route: .marketplace, teamID: "ABCDE12345"),
            ModeBIdentity(appBundleID: "", route: .marketplace, teamID: "ABCDE12345"),
            ModeBIdentity(appBundleID: app, route: .marketplace, teamID: nil),
            ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE1234"),
            ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "abcde12345"),
            // #2653: a side-load with a team gets the team pin (ExtensionModeBAddFlowTests); a bad team gets none
            ModeBIdentity(appBundleID: app, route: .sideLoad, teamID: "ABCDE1234", cdhashes: [hashA]),
            ModeBIdentity(appBundleID: app, route: .sideLoad, cdhashes: [String(hashA.dropLast())]),
            ModeBIdentity(appBundleID: app, route: .sideLoad, cdhashes: [hashA, "zz" + String(hashB.dropFirst(2))]),
        ]
        for id in bad { XCTAssertTrue(ExtensionPeerRequirement.text(for: id) == nil, "\(id)") }
    }

    func testFrontRequirementIsAnyEnabledRecordAndNilWithNone() {
        let a = record(ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE12345"))
        let b = record(ModeBIdentity(appBundleID: "io.example.Other", route: .sideLoad, cdhashes: [hashA]), id: "o")
        let broken = record(ModeBIdentity(appBundleID: "eu.illegible.prosper", route: .marketplace, teamID: "ABCDE12345"))
        let front = ExtensionPeerRequirement.front([a, broken, b])
        XCTAssertEqual(front, "(\(ExtensionPeerRequirement.text(for: a.identity)!)) or (\(ExtensionPeerRequirement.text(for: b.identity)!))")
        XCTAssertTrue(ExtensionPeerRequirement.front([]) == nil)
        XCTAssertTrue(ExtensionPeerRequirement.front([broken]) == nil)
    }

    // MARK: gate order

    private final class FakePeer: PeerConnection {
        var calls: [String] = []
        func setCodeSigningRequirement(_ requirement: String) { calls.append("req:\(requirement)") }
        func resume() { calls.append("resume") }
        func invalidate() { calls.append("invalidate") }
    }

    func testGateSetsTheRequirementBeforeConfigureAndResume() {
        let p = FakePeer()
        XCTAssertTrue(ExtensionPeerGate.admit(p, requirement: "R") { _ in p.calls.append("configure") })
        XCTAssertEqual(p.calls, ["req:R", "configure", "resume"])
    }

    func testGateRefusesAPeerWithNoRecordBeforeAnything() {
        let p = FakePeer()
        XCTAssertFalse(ExtensionPeerGate.admit(p, requirement: nil) { _ in p.calls.append("configure") })
        XCTAssertEqual(p.calls, ["invalidate"])
    }

    // MARK: dispatch

    private func holder(trusted: Bool = true, system: Bool = false,
                        _ requested: [Grant] = [.feedSessions, .terminalRead, .actSessionsStop, .terminalWrite]) -> GrantHolder {
        GrantHolder(id: ext, trusted: trusted, isSystem: system, requested: requested)
    }

    private func dispatch(_ handlers: [Op: ExtensionXPCDispatch.Handler] = [:]) -> (ExtensionXPCDispatch, ExtensionGrantStore, ExtensionAuditLog) {
        let store = ExtensionGrantStore(defaults: scratchDefaults("modeb"), center: NotificationCenter())
        let audit = ExtensionAuditLog(directory: tempDir())
        return (ExtensionXPCDispatch(grants: store, audit: audit, handlers: handlers), store, audit)
    }

    private func ask(_ d: ExtensionXPCDispatch, _ op: Op, _ args: JSONValue = .object([:]),
                     holder: GrantHolder?) async throws -> Reply {
        let bytes = try Envelope.request(Request(id: "r1", op: op, args: args)).encoded()
        guard case .reply(let r) = try Envelope.decode(await d.handle(bytes, holder: holder)) else {
            XCTFail("not a reply"); return Reply.failure(id: "x", code: .failed, message: "")
        }
        return r
    }

    private func code(_ r: Reply) -> ErrorCode? {
        if case .failure(let e) = r.outcome { return e.code }
        return nil
    }

    func testNoEnabledRecordIsNotGranted() async throws {
        let (d, _, _) = dispatch()
        do { let c = code(try await ask(d, .panelOpen, holder: nil)); XCTAssertEqual(c, .notGranted) }
    }

    func testAFeedNeedsItsGrantThenItsHandler() async throws {
        let (d0, store, _) = dispatch()
        let h = holder()
        do { let c = code(try await ask(d0, .sessionsList, holder: h)); XCTAssertEqual(c, .notGranted) }
        store.grantFeeds(h)
        do { let c = code(try await ask(d0, .sessionsList, holder: h)); XCTAssertEqual(c, .unsupported, "granted, no handler yet") }
        let d = ExtensionXPCDispatch(grants: store, audit: nil, handlers: [.sessionsList: { _, _ in .success(.int(7)) }])
        let r = try await ask(d, .sessionsList, holder: h)
        XCTAssertEqual(r.id, "r1")
        XCTAssertEqual(r.outcome, .success(.int(7)))
    }

    func testAnUntrustedHolderGetsNothingAndASystemOneEverything() async throws {
        let (d0, store, _) = dispatch()
        store.grantFeeds(holder())
        let d = ExtensionXPCDispatch(grants: store, audit: nil, handlers: [.sessionsList: { _, _ in .success(.null) }])
        do { let c = code(try await ask(d, .sessionsList, holder: holder(trusted: false))); XCTAssertEqual(c, .notGranted) }
        do { let o = try await ask(d, .sessionsList, holder: holder(system: true, [])).outcome; XCTAssertEqual(o, .success(.null)) }
        _ = d0
    }

    func testAnActionStaysRefusedUntilAnsweredAndTheRefusalIsAudited() async throws {
        let (d, store, audit) = dispatch([.sessionsStop: { _, _ in .success(.object(["stopped": .bool(true)])) }])
        let h = holder()
        store.grantFeeds(h)
        do { let c = code(try await ask(d, .sessionsStop, holder: h)); XCTAssertEqual(c, .notGranted) }
        XCTAssertEqual(audit.read(limit: 10).last?.outcome, "refused")
        XCTAssertTrue(store.answerFirstUse(h, .actSessionsStop, allow: true))
        do { let o = try await ask(d, .sessionsStop, holder: h).outcome; XCTAssertEqual(o, .success(.object(["stopped": .bool(true)]))) }
        XCTAssertEqual(audit.read(limit: 10).last?.outcome, "ok")
    }

    func testTerminalInputNeedsWriteBesideRead() async throws {
        let (d, store, _) = dispatch([.terminalInput: { _, _ in .success(.null) }])
        let h = holder()
        XCTAssertTrue(store.setGrant(h, .terminalRead, true))
        do { let c = code(try await ask(d, .terminalInput, holder: h)); XCTAssertEqual(c, .notGranted) }
        XCTAssertTrue(store.setGrant(h, .terminalWrite, true))
        do { let o = try await ask(d, .terminalInput, holder: h).outcome; XCTAssertEqual(o, .success(.null)) }
    }

    func testSubscribeNeedsEveryEventsGrant() async throws {
        let (d, store, _) = dispatch([.subscribe: { _, _ in .success(.object([:])) }])
        let h = holder()
        store.grantFeeds(h)
        let both: JSONValue = .object(["events": .array([.string("sessions.changed"), .string("terminal.output")])])
        let r = try await ask(d, .subscribe, both, holder: h)
        guard case .failure(let e) = r.outcome else { return XCTFail("granted without terminal.read") }
        XCTAssertEqual(e.code, .notGranted)
        XCTAssertTrue(e.message.contains("terminal.read"))
        XCTAssertTrue(store.setGrant(h, .terminalRead, true))
        do { let o = try await ask(d, .subscribe, both, holder: h).outcome; XCTAssertEqual(o, .success(.object([:]))) }
    }

    func testBadRequestsAnswerTypedErrors() async throws {
        let (d, store, _) = dispatch()
        let h = holder()
        store.grantFeeds(h)
        do { let c = code(try await ask(d, "forge.prs", holder: h)); XCTAssertEqual(c, .unsupported) }
        do { let c = code(try await ask(d, .subscribe, .object([:]), holder: h)); XCTAssertEqual(c, .failed) }
        do { let c = code(try await ask(d, .subscribe, .object(["events": .array([.int(1)])]), holder: h)); XCTAssertEqual(c, .failed) }
        do { let c = code(try await ask(d, .subscribe, .object(["events": .array([.string("x.y")])]), holder: h)); XCTAssertEqual(c, .unsupported) }
        guard case .reply(let r) = try Envelope.decode(await d.handle(Data("nope".utf8), holder: h)) else {
            return XCTFail("garbage gets a reply")
        }
        XCTAssertEqual(r.id, "invalid")
        XCTAssertEqual(code(r), .failed)
    }

    func testEveryKnownOpHasAGrantRule() {
        for op in Op.known where op != .subscribe {
            guard case .success = ExtensionXPCDispatch.requiredGrants(Request(id: "1", op: op)) else {
                return XCTFail("\(op) has no grant rule")
            }
        }
        for op in [Op.questionsAnswer, .sessionsStart, .sessionsStop] {
            guard case .success(let g) = ExtensionXPCDispatch.requiredGrants(Request(id: "1", op: op)) else { return XCTFail() }
            XCTAssertTrue(g.contains(where: \.isAction), "\(op): every dch action is behind an action grant")
        }
        for e in Event.known { XCTAssertTrue(ExtensionXPCDispatch.grant(for: e) != nil, "\(e)") }
    }

    // MARK: broker registration seam

    /// A launch agent that becomes enabled on register and not on unregister, as SMAppService's does.
    private final class FakeRegistrar: BrokerAgentRegistrar {
        var isEnabled = false
        var fail = false
        var registered = 0
        var unregistered = 0
        var order: [String] = []
        struct Boom: Error {}
        func register() throws {
            registered += 1
            order.append("register")
            if fail { throw Boom() }
            isEnabled = true
        }
        func unregister() throws {
            unregistered += 1
            order.append("unregister")
            if fail { throw Boom() }
            isEnabled = false
        }
    }

    private final class FakeHost: ModeBHostControl {
        var calls: [String] = []
        var records: [ModeBRecord] = []
        func update(_ records: [ModeBRecord]) { self.records = records }
        func start() { calls.append("start") }
        func stop() { calls.append("stop") }
    }

    private var marketRecord: ModeBRecord {
        record(ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE12345"))
    }

    func testBrokerIsNeverRegisteredUnderXCTest() {
        let r = FakeRegistrar()
        XCTAssertEqual(ExtensionXPCLaunch.reconcileBroker(hasRecords: true, r), .skippedUnderXCTest, "the default reads XCTest")
        r.isEnabled = true
        XCTAssertEqual(ExtensionXPCLaunch.reconcileBroker(hasRecords: false, r, underXCTest: true), .skippedUnderXCTest)
        XCTAssertEqual(r.registered + r.unregistered, 0)
        let l = ModeBBrokerLifecycle(registrar: r, host: FakeHost())
        XCTAssertEqual(l.apply([marketRecord]), .skippedUnderXCTest)
        XCTAssertEqual(r.registered, 0)
    }

    /// A lifecycle that registers for real (on the fakes), with its own store and app version.
    private func lifecycle(_ r: FakeRegistrar, _ h: FakeHost, _ d: UserDefaults? = nil,
                           version: String? = "100") -> ModeBBrokerLifecycle {
        ModeBBrokerLifecycle(registrar: r, host: h, underXCTest: false, defaults: d ?? scratchDefaults("modeb-life"),
                             appVersion: { version })
    }

    func testZeroRecordsRegisterNothing() {
        let r = FakeRegistrar(), h = FakeHost()
        let l = lifecycle(r, h)
        XCTAssertEqual(l.apply([]), .idle)
        XCTAssertEqual(r.registered + r.unregistered, 0, "no Background Items notice for a user with no record")
        XCTAssertEqual(h.calls, ["stop"])
        XCTAssertTrue(l.apply([]) == nil, "nothing changed: the decision does not run again")
    }

    func testZeroRecordsUnregisterAnAgentAnEarlierBuildLeft() {
        let r = FakeRegistrar(), h = FakeHost()
        r.isEnabled = true
        XCTAssertEqual(lifecycle(r, h).apply([]), .unregistered)
        XCTAssertEqual(r.unregistered, 1)
        XCTAssertEqual(r.registered, 0)
    }

    func testOneRecordRegistersAndStartsAndItsRemovalUnregistersAndStops() {
        let r = FakeRegistrar(), h = FakeHost()
        let l = lifecycle(r, h)
        XCTAssertEqual(l.apply([marketRecord]), .registered)
        XCTAssertEqual(h.records, [marketRecord])
        XCTAssertTrue(l.apply([marketRecord]) == nil, "a second change with records does not register again")
        XCTAssertEqual(r.registered, 1)
        XCTAssertEqual(l.apply([]), .unregistered)
        XCTAssertEqual(r.unregistered, 1)
        XCTAssertEqual(h.calls, ["start", "stop"])
        XCTAssertEqual(h.records, [])
    }

    func testAnEnabledAgentWithRecordsIsLeftAndAFailureIsReported() {
        let r = FakeRegistrar()
        r.isEnabled = true
        XCTAssertEqual(ExtensionXPCLaunch.reconcileBroker(hasRecords: true, r, underXCTest: false), .alreadyEnabled)
        XCTAssertEqual(r.registered, 0)
        let f = FakeRegistrar()
        f.fail = true
        guard case .failed = ExtensionXPCLaunch.reconcileBroker(hasRecords: true, f, underXCTest: false) else { return XCTFail() }
    }

    func testTheIdentityStorePostsItsChangePoint() {
        let center = NotificationCenter()
        let s = ModeBIdentityStore(store: scratchDefaults("modeb-post"), center: center)
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var ids: [String] = []
        }
        let seen = Seen()
        let token = center.addObserver(forName: ModeBIdentityStore.didChange, object: s, queue: nil) { n in
            let id = n.userInfo?["id"] as? String ?? "?"
            seen.lock.withLock { seen.ids.append(id) }
        }
        defer { center.removeObserver(token) }
        s.set(ModeBIdentity(appBundleID: app, route: .sideLoad, cdhashes: [hashA]), for: ext)
        s.set(nil, for: ext)
        XCTAssertEqual(seen.lock.withLock { seen.ids }, [ext, ext])
    }

    // MARK: broker core

    func testBrokerPinIsFortyHexLowercased() {
        let key = ProsperExtensionXPC.hostLeafEnvironmentKey
        XCTAssertEqual(BrokerHostPin.pin(environment: [key: " \(hashA.uppercased())\n"]), hashA)
        for bad in ["", String(hashA.dropLast()), hashA + "a", String(repeating: "g", count: 40)] {
            XCTAssertTrue(BrokerHostPin.pin(environment: [key: bad]) == nil, bad)
        }
        XCTAssertTrue(BrokerHostPin.pin(environment: [:]) == nil)
    }

    func testBrokerRequirementPinsProspersIdAndLeafAndNoPinRefusesEveryCheckIn() {
        XCTAssertEqual(BrokerHostPin.requirement(pin: hashA),
                       "identifier \"eu.illegible.prosper\" and certificate leaf = H\"\(hashA)\"")
        XCTAssertTrue(BrokerHostPin.requirement(pin: nil) == nil)
        XCTAssertFalse(BrokerHostGate.accepts(requirement: nil))
        XCTAssertTrue(BrokerHostGate.accepts(requirement: "r"))
    }

    func testBrokerWakesWaitersWhenTheHostIsBack() {
        let s = BrokerState<String>()
        XCTAssertTrue(s.endpoint == nil)
        var got: [String] = []
        s.waitForHost { got.append("1:\($0)") }
        s.waitForHost { got.append("2:\($0)") }
        XCTAssertEqual(s.waiting, 2)
        s.checkIn("e1")
        XCTAssertEqual(got, ["1:e1", "2:e1"])
        XCTAssertEqual(s.waiting, 0)
        s.waitForHost { got.append("3:\($0)") }
        XCTAssertEqual(got.last, "3:e1", "an endpoint already there answers at once")
    }

    func testBrokerHostLeftDropsOnlyItsOwnCheckIn() {
        let s = BrokerState<String>()
        let g1 = s.checkIn("a")
        let g2 = s.checkIn("b")
        s.hostLeft(generation: g1)
        XCTAssertEqual(s.endpoint, "b")
        s.hostLeft(generation: g2)
        XCTAssertTrue(s.endpoint == nil)
    }

    // MARK: records, store, host, sheet

    private func record(_ identity: ModeBIdentity, id: String? = nil, requested: [Grant] = [.feedSessions, .actSessionsStop]) -> ModeBRecord {
        ModeBRecord(id: id ?? ext, title: "Board", identity: identity,
                    holder: GrantHolder(id: id ?? ext, trusted: true, isSystem: false, requested: requested))
    }

    func testIdentityStoreRoundTrips() {
        let d = scratchDefaults("modeb-ids")
        let id = ModeBIdentity(appBundleID: app, route: .sideLoad, cdhashes: [hashA])
        ModeBIdentityStore(store: d).set(id, for: ext)
        XCTAssertEqual(ModeBIdentityStore(store: d).identity(ext), id)
        ModeBIdentityStore(store: d).set(nil, for: ext)
        XCTAssertTrue(ModeBIdentityStore(store: d).identity(ext) == nil)
    }

    func testHostForgetsARecordThatLeft() {
        let host = ExtensionXPCHost(dispatch: dispatch().0)
        let r = record(ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE12345"))
        host.update([r])
        XCTAssertEqual(host.holder(ext), r.holder)
        XCTAssertTrue(host.endpoint(forApp: "io.example.Unknown") == nil)
        host.update([])
        XCTAssertTrue(host.holder(ext) == nil)
        XCTAssertTrue(host.endpoint(forApp: app) == nil)
    }

    func testRegistryListsOnlyLiveRecordsWithAnIdentity() throws {
        let root = tempDir()
        let user = root.appendingPathComponent("user")
        let dir = user.appendingPathComponent(ext)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("system"), withIntermediateDirectories: true)
        try """
        [extension]
        id = "\(ext)"
        name = "board"
        title = "Board"
        description = "Test fixture"
        version = "1.0.0"
        author = "example"
        grants = ["feed.sessions"]

        [extension.host]
        min_version = "2.0.0"
        api_level = 1

        [extension.entry]
        main = "init.lua"
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try "return {}".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        let d = scratchDefaults("modeb-reg")
        d.set([String](), forKey: "trustedExtensionIDs")
        let reg = ExtensionRegistry(systemDir: root.appendingPathComponent("system"), userDir: user,
                                    hostVersion: "2.0.0", defaults: d)
        reg.discover()
        let ids = ModeBIdentityStore(store: scratchDefaults("modeb-reg-ids"))
        XCTAssertEqual(reg.modeBRecords(ids).count, 0, "untrusted, no identity")
        ids.set(ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE12345"), for: ext)
        XCTAssertEqual(reg.modeBRecords(ids).count, 0, "untrusted")
        try reg.trust(id: ext)
        XCTAssertEqual(reg.modeBRecords(ids).first?.holder.requested, [.feedSessions])
        XCTAssertEqual(reg.modeBRecords(ids).first?.title, "Board")
        ids.set(nil, for: ext)
        XCTAssertEqual(reg.modeBRecords(ids).count, 0, "no identity")
    }

    func testSheetShowsIdentityAndSplitsWriteGrants() {
        let store = ExtensionGrantStore(defaults: scratchDefaults("modeb-sheet"), center: NotificationCenter())
        let r = record(ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE12345"),
                       requested: [.feedSessions, .terminalRead, .actSessionsStop, .terminalWrite])
        var m = ModeBEnableSheetModel(record: r, grants: store)
        XCTAssertEqual(m.title, "Board")
        XCTAssertEqual(m.bundleID, app)
        XCTAssertEqual(m.source, "From the Marketplace")
        XCTAssertEqual(m.reads.map(\.grant), [.feedSessions, .terminalRead])
        XCTAssertEqual(m.writes.map(\.grant), [.actSessionsStop, .terminalWrite])
        XCTAssertEqual(m.writes.map(\.text), ["can stop sessions (no undo)", "can type into your sessions"])   // #2653: ExtensionGrantText.line
        XCTAssertEqual(m.reads.filter(\.on).count, 0)
        XCTAssertEqual(ModeBEnableSheetModel.enable(r, grants: store), [.feedSessions])
        m = ModeBEnableSheetModel(record: r, grants: store)
        XCTAssertEqual(m.reads.filter(\.on).map(\.grant), [.feedSessions], "Enable grants the feeds only")
        XCTAssertEqual(m.writes.filter(\.on).count, 0)
        let side = ModeBEnableSheetModel(record: record(ModeBIdentity(appBundleID: app, route: .sideLoad, cdhashes: [hashA])),
                                         grants: store)
        XCTAssertEqual(side.source, "Not from the Marketplace")
    }

    // MARK: #2654 n2: re-register on update, retry a failed register

    func testAnAppUpdateUnregistersAndRegistersTheAgentAgainOnce() {
        let r = FakeRegistrar()
        r.isEnabled = true
        let d = scratchDefaults("modeb-version")
        d.set("99", forKey: ModeBBrokerLifecycle.versionKey)
        XCTAssertEqual(lifecycle(r, FakeHost(), d).apply([marketRecord]), .reregistered)
        XCTAssertEqual(r.order, ["unregister", "register"], "the old job and its old host pin are replaced")
        XCTAssertEqual(d.string(forKey: ModeBBrokerLifecycle.versionKey), "100")
        XCTAssertEqual(lifecycle(r, FakeHost(), d).apply([marketRecord]), .alreadyEnabled, "the next launch of the same build")
        XCTAssertEqual(r.order.count, 2)
        d.removeObject(forKey: ModeBBrokerLifecycle.versionKey)
        XCTAssertEqual(lifecycle(r, FakeHost(), d).apply([marketRecord]), .reregistered,
                       "an agent a build before #2654 registered has no stored version")
        XCTAssertEqual(r.order.count, 4)
        XCTAssertEqual(ExtensionXPCLaunch.reconcileBroker(hasRecords: true, r, underXCTest: false,
                                                          appVersion: nil, registeredVersion: "1"),
                       .alreadyEnabled, "no CFBundleVersion: nothing to compare")
        XCTAssertEqual(r.order.count, 4)
    }

    func testAFailedRegisterStaysInactiveAndTheNextApplyRetries() {
        let r = FakeRegistrar(), h = FakeHost()
        r.fail = true
        let d = scratchDefaults("modeb-retry")
        let l = lifecycle(r, h, d)
        guard case .failed? = l.apply([marketRecord]) else { return XCTFail("the register failed") }
        XCTAssertTrue(l.active == nil, "a failed register does not set active")
        XCTAssertTrue(d.string(forKey: ModeBBrokerLifecycle.versionKey) == nil)
        guard case .failed? = l.apply([marketRecord]) else { return XCTFail("the next apply retries") }
        XCTAssertEqual(r.registered, 2)
        r.fail = false
        XCTAssertEqual(l.apply([marketRecord]), .registered)
        XCTAssertEqual(l.active, true)
        XCTAssertEqual(d.string(forKey: ModeBBrokerLifecycle.versionKey), "100")
        XCTAssertTrue(l.apply([marketRecord]) == nil)
        XCTAssertEqual(l.apply([]), .unregistered)
        XCTAssertTrue(d.string(forKey: ModeBBrokerLifecycle.versionKey) == nil, "no agent: no registered version")
    }

    // MARK: #2654 n2: the host checks in again

    /// Records each scheduled wait and runs the blocks by hand.
    private final class FakeSchedule: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Int] = []
        private var blocks: [@Sendable () -> Void] = []
        var waits: [Int] { lock.withLock { list } }
        var schedule: BrokerCheckInLoop.Schedule {
            { seconds, block in self.lock.withLock { self.list.append(seconds); self.blocks.append(block) } }
        }
        func runNext() {
            let next: (@Sendable () -> Void)? = lock.withLock { blocks.isEmpty ? nil : blocks.removeFirst() }
            next?()
        }
    }

    private final class Attempts: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Int] = []
        var all: [Int] { lock.withLock { list } }
        func add(_ n: Int) { lock.withLock { list.append(n) } }
    }

    func testHostChecksInAgainWithBackoffWhenTheBrokerConnectionEnds() {
        let clock = FakeSchedule(), seen = Attempts()
        let loop = BrokerCheckInLoop(schedule: clock.schedule)
        loop.start { seen.add($0) }
        XCTAssertEqual(seen.all, [1])
        loop.start { seen.add($0 * 100) }
        XCTAssertEqual(seen.all, [1], "already running")
        for _ in 0..<7 {
            let live = seen.all.last ?? 0
            loop.ended(attempt: live)   // interrupted
            loop.ended(attempt: live)   // then invalidated: still one retry
            clock.runNext()
        }
        XCTAssertEqual(clock.waits, [1, 2, 4, 8, 16, 30, 30])
        XCTAssertEqual(seen.all, [1, 2, 3, 4, 5, 6, 7, 8])
    }

    func testATakenCheckInResetsTheBackoffAndStaleEventsDoNothing() {
        let clock = FakeSchedule(), seen = Attempts()
        let loop = BrokerCheckInLoop(schedule: clock.schedule)
        loop.start { seen.add($0) }
        loop.ended(attempt: 1); clock.runNext()
        loop.ended(attempt: 2); clock.runNext()
        XCTAssertEqual(seen.all, [1, 2, 3])
        loop.checkedIn(attempt: 2, ok: true)    // an older attempt's answer
        loop.checkedIn(attempt: 3, ok: false)   // refused
        loop.ended(attempt: 1)                  // an older connection's end
        XCTAssertEqual(clock.waits, [1, 2])
        loop.ended(attempt: 3); clock.runNext()
        XCTAssertEqual(clock.waits, [1, 2, 4], "neither a stale nor a refused answer resets the backoff")
        loop.checkedIn(attempt: 4, ok: true)
        loop.ended(attempt: 4)
        XCTAssertEqual(clock.waits, [1, 2, 4, 1], "a taken checkIn starts the waits at 1 again")
    }

    func testAStoppedLoopNeitherRetriesNorSchedulesAndARestartStartsOver() {
        let clock = FakeSchedule(), seen = Attempts()
        let loop = BrokerCheckInLoop(schedule: clock.schedule)
        loop.start { seen.add($0) }
        loop.ended(attempt: 1); clock.runNext()
        loop.ended(attempt: 2)                  // a retry is pending
        loop.stop()
        clock.runNext()
        XCTAssertEqual(seen.all, [1, 2], "the pending retry does nothing once stopped")
        loop.ended(attempt: 3)                  // stop moved the live attempt to 3
        XCTAssertEqual(clock.waits, [1, 2], "an end after stop schedules nothing")
        loop.start { seen.add($0) }
        XCTAssertEqual(seen.all, [1, 2, 4])
        loop.ended(attempt: 4)
        XCTAssertEqual(clock.waits, [1, 2, 1], "a restart starts the backoff over")
        loop.stop()                             // a retry pending across a stop and a restart
        loop.start { seen.add($0) }
        XCTAssertEqual(seen.all, [1, 2, 4, 6])
        clock.runNext()
        XCTAssertEqual(seen.all, [1, 2, 4, 6], "a retry scheduled before the restart does nothing")
    }

    // MARK: #2654 n3: the host ends a dropped record's connections

    func testHostEndsTheConnectionsOfARecordThatLeftOrChanged() {
        let host = ExtensionXPCHost(dispatch: dispatch().0)
        let r = record(ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE12345"))
        let o = record(ModeBIdentity(appBundleID: "io.example.Other", route: .sideLoad, cdhashes: [hashA]), id: "o")
        host.update([r, o])
        let a = FakePeer(), k = FakePeer()
        XCTAssertTrue(host.track(a, record: r))
        XCTAssertTrue(host.track(k, record: o))
        XCTAssertEqual(host.acceptedCount(ext), 1)
        host.update([r, o])
        XCTAssertEqual(a.calls, [], "unchanged: nothing ends")
        let changed = record(ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ZZZZZ99999"))
        host.update([changed, o])
        XCTAssertEqual(a.calls, ["invalidate"], "a record whose identity changed ends its connections")
        XCTAssertEqual(k.calls, [])
        XCTAssertEqual(host.acceptedCount(ext), 0)
        let late = FakePeer()
        XCTAssertFalse(host.track(late, record: r), "matched against the old identity")
        XCTAssertEqual(late.calls, ["invalidate"])
        let c = FakePeer()
        XCTAssertTrue(host.track(c, record: changed))
        host.update([o])
        XCTAssertEqual(c.calls, ["invalidate"], "a record that left ends its connections")
        XCTAssertEqual(k.calls, [])
        host.forget(ObjectIdentifier(k), record: "o")
        XCTAssertEqual(host.acceptedCount("o"), 0)
        host.update([])
        XCTAssertEqual(k.calls, [], "forgotten: it had ended by itself")
    }

    func testHostStopEndsEveryAcceptedConnection() {
        let host = ExtensionXPCHost(dispatch: dispatch().0)
        let r = record(ModeBIdentity(appBundleID: app, route: .marketplace, teamID: "ABCDE12345"))
        host.update([r])
        let a = FakePeer()
        XCTAssertTrue(host.track(a, record: r))
        host.stop()
        XCTAssertEqual(a.calls, ["invalidate"])
        XCTAssertEqual(host.acceptedCount(ext), 0)
    }

    // MARK: #2654 n4: the broker drops a gone client's wait

    func testBrokerDropsTheWaitOfAClientThatWent() {
        let s = BrokerState<String>()
        var got: [String] = []
        let gone = BrokerClientWaits(state: s), stays = BrokerClientWaits(state: s)
        gone.waitForHost { got.append("gone:\($0)") }
        stays.waitForHost { got.append("stays:\($0)") }
        XCTAssertEqual(s.waiting, 2)
        gone.ended()
        XCTAssertEqual(s.waiting, 1, "its connection's invalidation dropped the wait")
        gone.waitForHost { got.append("late:\($0)") }
        XCTAssertEqual(s.waiting, 1, "a wait added after the end is dropped at once")
        s.checkIn("e1")
        XCTAssertEqual(got, ["stays:e1"])
        let none = s.waitForHost { got.append("now:\($0)") }
        XCTAssertTrue(none == nil, "answered at once: no token")
        XCTAssertEqual(got.last, "now:e1")
        s.hostLeft(generation: 1)
        guard let token = s.waitForHost({ got.append("never:\($0)") }) else { return XCTFail("a held wait has a token") }
        s.drop(token)
        XCTAssertEqual(s.waiting, 0)
        s.checkIn("e2")
        XCTAssertEqual(got.last, "now:e1")
    }
}

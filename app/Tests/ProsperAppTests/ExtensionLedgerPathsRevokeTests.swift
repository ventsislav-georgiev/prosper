@testable import ProsperExtensions
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

/// #2664 (QA q1702 n1, r1): ExtensionLedgerPaths observes its grant store's didRevoke, so the path of a record goes
/// whenever feed.ledger is taken from it, by whatever route (revoke, revokeAll, an update's dropUnrequested, Settings'
/// Remove with no path store passed). Scratch defaults and a private notification center; a fake watcher that records
/// stops. No real ledger, no FSEvents.
final class ExtensionLedgerPathsRevokeTests: XCTestCase {
    private let ext = "com.example.board"
    private var ledgers: [ExtensionLedger] = []

    private final class StopWatcher: ExtensionLedgerWatcher, @unchecked Sendable {
        private let lock = NSLock()
        private var _stops: [String] = []
        var stops: [String] { lock.withLock { _stops } }
        func watch(key: String, target: ExtensionLedgerWatchTarget, onChange: @escaping @Sendable () -> Void) {}
        func stop(key: String) { lock.withLock { _stops.append(key) } }
    }

    private struct Rig {
        let center: NotificationCenter
        let grants: ExtensionGrantStore
        let paths: ExtensionLedgerPaths
        let watcher: StopWatcher
    }

    override func tearDown() {
        ledgers = []
        super.tearDown()
    }

    /// A grant store and a path store (observing it) on a private center, `ext` holding `held` with `path` set and watched.
    private func rig(held: [Grant] = [.feedLedger], observe: Bool = true) throws -> Rig {
        let center = NotificationCenter()
        let grants = ExtensionGrantStore(defaults: scratchDefaults("revoke-grants"), center: center)
        let paths = ExtensionLedgerPaths(defaults: scratchDefaults("revoke-paths"), revokes: observe ? grants : nil, center: center)
        for g in held {
            XCTAssertTrue(grants.setGrant(holder(requested: held), g, true))
        }
        return try attach(Rig(center: center, grants: grants, paths: paths, watcher: StopWatcher()))
    }

    private func holder(id: String? = nil, requested: [Grant]) -> GrantHolder {
        GrantHolder(id: id ?? ext, trusted: true, isSystem: false, requested: requested)
    }

    private func attach(_ r: Rig) throws -> Rig {
        let file = tempDir().appendingPathComponent("ledger.sqlite3")
        try Data().write(to: file)
        let ledger = ExtensionLedger(paths: r.paths, watcher: r.watcher, audit: nil)
        XCTAssertTrue(r.paths.set(ext, file.path))
        ledger.watch(record: ext, onChange: {})
        XCTAssertTrue(r.paths.path(ext) != nil)
        ledgers.append(ledger)
        return r
    }

    func testRevokingFeedLedgerClearsThePathAndStopsTheWatch() throws {
        let r = try rig()
        XCTAssertTrue(r.grants.revoke(ext, .feedLedger))
        XCTAssertTrue(r.paths.path(ext) == nil)
        XCTAssertEqual(r.watcher.stops, [ext])
    }

    func testRevokeAllClearsThePath() throws {
        let r = try rig(held: [.feedLedger, .feedPRs])
        XCTAssertEqual(r.grants.revokeAll(ext), ["feed.ledger", "feed.prs"])
        XCTAssertTrue(r.paths.path(ext) == nil)
        XCTAssertEqual(r.watcher.stops, [ext])
    }

    func testAnUpdateThatNoLongerRequestsFeedLedgerClearsThePath() throws {
        let r = try rig(held: [.feedLedger, .feedPRs])
        XCTAssertEqual(r.grants.dropUnrequested(ext, requested: [.feedPRs]), ["feed.ledger"])
        XCTAssertTrue(r.paths.path(ext) == nil)
        XCTAssertEqual(r.watcher.stops, [ext])
    }

    func testAnUpdateThatStillRequestsFeedLedgerKeepsThePath() throws {
        let r = try rig(held: [.feedLedger, .feedPRs])
        XCTAssertEqual(r.grants.dropUnrequested(ext, requested: [.feedLedger]), ["feed.prs"])
        XCTAssertTrue(r.paths.path(ext) != nil)
        XCTAssertEqual(r.watcher.stops, [])
    }

    func testRevokingAnotherGrantKeepsThePath() throws {
        let r = try rig(held: [.feedLedger, .feedPRs])
        XCTAssertTrue(r.grants.revoke(ext, .feedPRs))
        XCTAssertTrue(r.paths.path(ext) != nil)
        XCTAssertEqual(r.watcher.stops, [])
    }

    func testARevokeOnAnotherRecordKeepsThePath() throws {
        let r = try rig()
        XCTAssertTrue(r.grants.setGrant(holder(id: "com.example.other", requested: [.feedLedger]), .feedLedger, true))
        XCTAssertTrue(r.grants.revoke("com.example.other", .feedLedger))
        XCTAssertTrue(r.paths.path(ext) != nil)
    }

    /// Another store (on the same center) revoking the same id is not this path store's grant store.
    func testARevokeOnADifferentStoreWithTheSameIdKeepsThePath() throws {
        let r = try rig()
        let other = ExtensionGrantStore(defaults: scratchDefaults("revoke-other"), center: r.center)
        XCTAssertTrue(other.setGrant(holder(requested: [.feedLedger]), .feedLedger, true))
        XCTAssertTrue(other.revoke(ext, .feedLedger))
        XCTAssertTrue(r.paths.path(ext) != nil)
        XCTAssertEqual(r.watcher.stops, [])
        XCTAssertTrue(r.grants.revoke(ext, .feedLedger), "its own store still clears it")
        XCTAssertTrue(r.paths.path(ext) == nil)
    }

    func testAPathStoreWithNoStoreToObserveIsLeftAlone() throws {
        let r = try rig(observe: false)
        XCTAssertTrue(r.grants.revoke(ext, .feedLedger))
        XCTAssertTrue(r.paths.path(ext) != nil)
    }

    /// n1: Settings' Remove on a Lua record's row passes no path store and the Lua half does not ask for feed.ledger.
    @MainActor func testTheAddFlowsRemoveWithNoPathStoreStillClearsThePath() throws {
        let r = try rig()
        let ids = ModeBIdentityStore(store: scratchDefaults("revoke-ids"), center: r.center)
        ids.set(ModeBIdentity(appBundleID: "com.example.app", route: .sideLoad, cdhashes: ["aa"]), for: ext)
        ModeBAddFlow.remove(ext, identities: ids, grants: r.grants, log: nil, luaRequested: [.feedPRs])
        XCTAssertFalse(r.grants.entry(ext, .feedLedger)?.granted == true)
        XCTAssertTrue(r.paths.path(ext) == nil)
        XCTAssertEqual(r.watcher.stops, [ext])
    }

    /// A revoke that landed before the path store was made (it is lazy) is not missed: init prunes.
    func testANewPathStorePrunesPathsWhoseGrantIsGoneAndPersistsIt() throws {
        let center = NotificationCenter()
        let grants = ExtensionGrantStore(defaults: scratchDefaults("prune-grants"), center: center)
        XCTAssertTrue(grants.setGrant(holder(requested: [.feedLedger]), .feedLedger, true))
        let held = "com.example.held"
        XCTAssertTrue(grants.setGrant(holder(id: held, requested: [.feedLedger]), .feedLedger, true))
        let defaults = scratchDefaults("prune-paths")
        let before = ExtensionLedgerPaths(defaults: defaults)
        let file = tempDir().appendingPathComponent("ledger.sqlite3")
        try Data().write(to: file)
        XCTAssertTrue(before.set(ext, file.path))
        XCTAssertTrue(before.set(held, file.path))
        XCTAssertTrue(before.set("com.example.never", file.path))
        XCTAssertTrue(grants.revoke(ext, .feedLedger))   // no observer yet: missed
        XCTAssertTrue(before.path(ext) != nil)
        let after = ExtensionLedgerPaths(defaults: defaults, revokes: grants, center: center)
        XCTAssertTrue(after.path(ext) == nil, "revoked before the store existed")
        XCTAssertTrue(after.path("com.example.never") == nil, "never granted")
        XCTAssertTrue(after.path(held) != nil, "a held grant keeps its path")
        let reread = ExtensionLedgerPaths(defaults: defaults)
        XCTAssertTrue(reread.path(ext) == nil && reread.path("com.example.never") == nil, "persisted")
        XCTAssertTrue(reread.path(held) != nil)
    }

    /// The Settings row needs the grant on now: hidden and refusing while off, shown once on.
    @MainActor
    func testTheSettingsLedgerRowNeedsTheGrantOn() throws {
        let paths = ExtensionLedgerPaths(defaults: scratchDefaults("row-paths"))
        let store = ExtensionGrantStore(defaults: scratchDefaults("row-grants"), center: NotificationCenter())
        let h = holder(requested: [.feedLedger])
        let model = ExtensionGrantsModel(holder: h, store: store, log: nil, center: NotificationCenter(), ledgerPaths: paths)
        let file = tempDir().appendingPathComponent("ledger.sqlite3")
        try Data().write(to: file)
        XCTAssertFalse(model.showsLedgerFile, "requested but not granted")
        model.setLedgerFile(file)
        XCTAssertTrue(paths.path(ext) == nil, "nothing stored while the grant is off")
        XCTAssertEqual(model.status, "feed.ledger is off: switch it on first")
        XCTAssertTrue(store.setGrant(h, .feedLedger, true))
        XCTAssertTrue(model.showsLedgerFile)
        model.setLedgerFile(file)
        XCTAssertTrue(paths.path(ext) != nil)
        XCTAssertTrue(store.revoke(ext, .feedLedger))
        XCTAssertFalse(model.showsLedgerFile, "hidden again once it is off")
    }

    /// A removed observer: a path store that is gone takes its observation with it (no trap on a later revoke).
    func testAReleasedPathStoreDoesNotBreakALaterRevoke() throws {
        let center = NotificationCenter()
        let grants = ExtensionGrantStore(defaults: scratchDefaults("revoke-released"), center: center)
        XCTAssertTrue(grants.setGrant(holder(requested: [.feedLedger]), .feedLedger, true))
        var paths: ExtensionLedgerPaths? = ExtensionLedgerPaths(defaults: scratchDefaults("revoke-gone"), revokes: grants, center: center)
        XCTAssertTrue(paths != nil)
        paths = nil
        XCTAssertTrue(grants.revoke(ext, .feedLedger))
    }
}

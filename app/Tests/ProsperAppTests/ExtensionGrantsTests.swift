@testable import ProsperExtensions
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

/// #2624: the grants model: the manifest's `[extension] grants`, ExtensionGrantStore's rules, scopes, revocation and
/// scope changes with their notifications, the registry's uninstall/untrust dropping every grant, and the update hold
/// for new grants. Scratch defaults, a private notification center, temp dirs.
@MainActor
final class ExtensionGrantsTests: XCTestCase {
    private let ext = "com.example.grants"

    private func holder(trusted: Bool = true, system: Bool = false, _ requested: [Grant]) -> GrantHolder {
        GrantHolder(id: ext, trusted: trusted, isSystem: system, requested: requested)
    }

    private func store(_ center: NotificationCenter = NotificationCenter()) -> (ExtensionGrantStore, UserDefaults) {
        let d = scratchDefaults("grants")
        return (ExtensionGrantStore(defaults: d, center: center), d)
    }

    /// What a store notification carried, in order.
    private final class PostLog: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [(id: String, grants: [String], scope: String?)] = []
        var all: [(id: String, grants: [String], scope: String?)] { lock.withLock { list } }
        func add(_ n: Notification) {
            let id = n.userInfo?["id"] as? String ?? "?", g = n.userInfo?["grants"] as? [String] ?? []
            let scope = n.userInfo?["scope"] as? String
            lock.withLock { list.append((id, g, scope)) }
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name = ExtensionGrantStore.didRevoke) -> PostLog {
        let log = PostLog()
        // A private center per row: it goes with the row, so the observer needs no removal.
        _ = center.addObserver(forName: name, object: nil, queue: nil) { log.add($0) }
        return log
    }

    // MARK: manifest

    /// An extension folder whose `[extension]` table holds `grants` (a whole `grants = ...` line, or "" for none).
    private func manifestDir(_ grants: String, version: String = "1.0.0", id: String? = nil) throws -> URL {
        let dir = tempDir()
        try """
        [extension]
        id = "\(id ?? ext)"
        name = "grants"
        title = "Grants Fixture"
        description = "Test fixture"
        version = "\(version)"
        author = "example"
        \(grants)

        [extension.host]
        min_version = "2.0.0"
        api_level = 1

        [extension.entry]
        main = "init.lua"
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try "return {}".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        return dir
    }

    private func manifest(_ grants: String) throws -> ExtensionManifest {
        try ExtensionLoader.load(directory: manifestDir(grants), isSystem: false, hostVersion: "2.0.0").manifest
    }

    func testGrantsParseInOrderOnceEachWithNoWarning() throws {
        let m = try manifest(#"grants = ["feed.sessions", "act.answer", "feed.sessions", "system.helper"]"#)
        XCTAssertEqual(m.requestedGrants, [.feedSessions, .actAnswer, .systemHelper])
        XCTAssertEqual(m.grantWarnings, [])
    }

    func testGrantsSitBesideTheMacOSPermissionsInTheExtensionTable() throws {
        let m = try manifest("""
        permissions = ["full-disk-access"]
        grants = ["feed.prs"]
        """)
        XCTAssertEqual(m.extension.declaredPermissions, ["full-disk-access"], "the macOS permissions are their own list")
        XCTAssertEqual(m.requestedGrants, [.feedPRs])
        let stray = try manifest("""
        [permissions]
        grants = ["feed.prs"]
        """)
        XCTAssertEqual(stray.requestedGrants, [], "a [permissions] table is not where grants are read")
    }

    func testNoGrantsKeyRequestsNothing() throws {
        let m = try manifest("")
        XCTAssertEqual(m.requestedGrants, [])
        XCTAssertEqual(m.grantWarnings, [])
        let empty = try manifest("grants = []")
        XCTAssertEqual(empty.requestedGrants, [])
        XCTAssertEqual(empty.grantWarnings, [], "an empty list asks for nothing and warns nothing")
    }

    func testUnknownNamesAndNonStringsAreWarnedAndIgnored() throws {
        let m = try manifest(#"grants = ["feed.sessions", "feed.everything", 3, "terminal.write"]"#)
        XCTAssertEqual(m.requestedGrants, [.feedSessions, .terminalWrite], "the known names still count")
        XCTAssertEqual(m.grantWarnings, [
            "grant \"feed.everything\" is unknown; ignored",
            "[extension] grants: 1 entry is not a name; ignored",
        ])
    }

    /// A mixed TOML array (a number, a bool, an inline table and a nested array among the names) loads the extension:
    /// each non-string is one counted warning, never a decode failure, and the names after them still count.
    func testAMixedArrayIsAWarningNotADecodeFailure() throws {
        let dir = try manifestDir(#"grants = [true, "feed.prs", 3.5, { name = "feed.files" }, ["act.answer"], "act.answer"]"#)
        let loaded = try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "2.0.0")
        XCTAssertEqual(loaded.id, ext, "the extension loads")
        XCTAssertEqual(loaded.manifest.requestedGrants, [.feedPRs, .actAnswer])
        XCTAssertEqual(loaded.manifest.grantWarnings, ["[extension] grants: 4 entries are not a name; ignored"])
    }

    func testGrantsThatAreNotAListLoadTheExtensionWithAWarning() throws {
        let want = ["[extension] grants is not a list of grant names; no grants requested"]
        let text = try manifest(#"grants = "feed.sessions""#)
        XCTAssertEqual(text.requestedGrants, [])
        XCTAssertEqual(text.grantWarnings, want)
        XCTAssertEqual(text.extension.title, "Grants Fixture", "the rest of [extension] still reads")
        let table = try manifest(#"grants = { feed = "feed.sessions" }"#)
        XCTAssertEqual(table.requestedGrants, [])
        XCTAssertEqual(table.grantWarnings, want)
    }

    func testUnknownNameIsCleanedInItsWarning() throws {
        let m = try manifest(#"grants = ["feed.\u0007bell"]"#)
        XCTAssertEqual(m.grantWarnings, ["grant \"feed.bell\" is unknown; ignored"])
    }

    func testRecordCarriesTheRequestedGrants() throws {
        let dir = try manifestDir(#"grants = ["feed.prs", "act.sessions.stop"]"#)
        let rec = ExtensionRecord(loaded: try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "2.0.0"),
                                  enabled: true, trusted: true)
        XCTAssertEqual(rec.grantHolder, GrantHolder(id: ext, trusted: true, isSystem: false,
                                                     requested: [.feedPRs, .actSessionsStop]))
    }

    // MARK: store rules

    func testUntrustedHoldsNothingAndCannotBeGranted() {
        let (s, _) = store()
        let trusted = holder([.feedSessions, .actAnswer])
        XCTAssertEqual(s.grantFeeds(trusted), [.feedSessions])
        XCTAssertTrue(s.setGrant(trusted, .actAnswer, true))
        let untrusted = holder(trusted: false, [.feedSessions, .actAnswer])
        for g in Grant.allCases { XCTAssertFalse(s.isGranted(untrusted, g), "untrusted holds nothing: \(g)") }
        XCTAssertEqual(s.grantFeeds(untrusted), [])
        XCTAssertFalse(s.setGrant(untrusted, .actAnswer, true))
        XCTAssertFalse(s.setScope(untrusted, .feedSessions, .names(["api"])))
        XCTAssertFalse(s.answerFirstUse(untrusted, .actAnswer, allow: true))
    }

    func testBundledSystemExtensionHoldsEveryGrantImplicitly() {
        let (s, d) = store()
        let sys = holder(system: true, [])
        for g in Grant.allCases {
            XCTAssertTrue(s.isGranted(sys, g), "\(g)")
            XCTAssertTrue(s.isGranted(sys, g, session: GrantSession(name: "api", groups: ["web"])), "\(g) in any session")
            XCTAssertFalse(s.needsFirstUse(sys, g), "a built-in is never asked: \(g)")
        }
        XCTAssertEqual(s.grantFeeds(sys), [], "nothing is stored for a built-in")
        XCTAssertFalse(s.setGrant(sys, .actAnswer, false), "a built-in's grants are not switches")
        XCTAssertTrue(d.object(forKey: ExtensionGrantStore.defaultsKey) == nil)
    }

    func testFeedsAreGrantedTogetherInOneCallAndNothingElse() {
        let (s, _) = store()
        let h = holder([.feedSessions, .actAnswer, .feedQuestions, .terminalRead, .systemHelper, .feedCCPool])
        XCTAssertEqual(s.grantFeeds(h), [.feedSessions, .feedQuestions, .feedCCPool])
        for g in [Grant.feedSessions, .feedQuestions, .feedCCPool] { XCTAssertTrue(s.isGranted(h, g), "\(g)") }
        for g in [Grant.actAnswer, .terminalRead, .systemHelper] { XCTAssertFalse(s.isGranted(h, g), "\(g) is not a feed") }
        XCTAssertFalse(s.isGranted(h, .feedPRs), "a feed it does not request is not granted")
        XCTAssertEqual(s.grantFeeds(h), [], "a second call turns nothing on")
    }

    func testGrantKindsAreTheFourOfSectionSix() {
        let kinds = Dictionary(grouping: Grant.allCases, by: \.kind)
        XCTAssertEqual(kinds[.feed]?.count, 6)
        XCTAssertEqual(kinds[.action], [.actAnswer, .actSessionsStart, .actSessionsStop, .terminalWrite])
        XCTAssertEqual(kinds[.passive], [.terminalRead])
        XCTAssertEqual(kinds[.system], [.systemHelper])
        XCTAssertEqual(Grant.allCases.filter(\.isAction), kinds[.action])
    }

    func testNotRequestedGrantIsNeverHeldEvenWhenStored() {
        let (s, _) = store()
        XCTAssertTrue(s.setGrant(holder([.feedPRs]), .feedPRs, true))
        XCTAssertFalse(s.isGranted(holder([]), .feedPRs), "an update that drops the request drops the grant's effect")
        XCTAssertFalse(s.setGrant(holder([]), .feedPRs, true))
    }

    func testActionGrantsStartOffAndAreAnsweredOncePerExtension() {
        let (s, _) = store()
        let h = holder([.actAnswer, .actSessionsStart, .actSessionsStop, .terminalWrite, .feedSessions])
        s.grantFeeds(h)
        for g in [Grant.actAnswer, .actSessionsStart, .actSessionsStop, .terminalWrite] {
            XCTAssertFalse(s.isGranted(h, g), "\(g) starts off, feeds granted or not")
            XCTAssertTrue(s.needsFirstUse(h, g), "\(g)")
        }
        XCTAssertFalse(s.needsFirstUse(h, .feedSessions), "a feed is not asked at first use")
        XCTAssertTrue(s.answerFirstUse(h, .actAnswer, allow: true))
        XCTAssertTrue(s.isGranted(h, .actAnswer))
        XCTAssertTrue(s.isGranted(h, .actAnswer, session: GrantSession(name: "api")), "the answer covers every session")
        XCTAssertTrue(s.isGranted(h, .actAnswer, session: GrantSession(name: "api-qa")))
        XCTAssertFalse(s.needsFirstUse(h, .actAnswer))
        XCTAssertFalse(s.answerFirstUse(h, .actAnswer, allow: false), "answered once: a second answer is refused")
        XCTAssertTrue(s.isGranted(h, .actAnswer))

        XCTAssertTrue(s.answerFirstUse(h, .terminalWrite, allow: false))
        XCTAssertFalse(s.isGranted(h, .terminalWrite))
        XCTAssertFalse(s.needsFirstUse(h, .terminalWrite), "a refusal is remembered too")
        XCTAssertEqual(s.entry(ext, .terminalWrite)?.answer, false)
        XCTAssertFalse(s.answerFirstUse(h, .feedSessions, allow: true), "not an action grant")
    }

    func testSystemHelperIsItsOwnSwitchAndImpliesNothing() {
        let (s, _) = store()
        let h = holder([.systemHelper, .feedSessions, .terminalRead, .actAnswer])
        XCTAssertEqual(s.grantFeeds(h), [.feedSessions])
        XCTAssertFalse(s.isGranted(h, .systemHelper), "feeds on enable do not include the helper")
        XCTAssertFalse(s.needsFirstUse(h, .systemHelper), "not a first-use grant")
        s.revoke(ext, .feedSessions)
        XCTAssertTrue(s.setGrant(h, .systemHelper, true))
        XCTAssertTrue(s.isGranted(h, .systemHelper))
        for g in Grant.allCases where g != .systemHelper { XCTAssertFalse(s.isGranted(h, g), "the helper implies no \(g)") }
    }

    func testStorePersistsAcrossInstancesOnItsDefaults() {
        let d = scratchDefaults("grants-persist")
        let h = holder([.feedSessions, .actAnswer])
        let a = ExtensionGrantStore(defaults: d, center: NotificationCenter())
        a.grantFeeds(h)
        a.setScope(h, .feedSessions, .groups(["web"]))
        a.answerFirstUse(h, .actAnswer, allow: true)
        let b = ExtensionGrantStore(defaults: d, center: NotificationCenter())
        XCTAssertEqual(b.entry(ext, .feedSessions), GrantEntry(granted: true, scope: .groups(["web"])))
        XCTAssertEqual(b.entry(ext, .actAnswer), GrantEntry(granted: true, scope: .all, answer: true))
        XCTAssertTrue(b.isGranted(h, .actAnswer))
    }

    // MARK: scopes

    func testScopeByGroupMatchesASessionInAnyListedGroup() {
        let (s, _) = store()
        let h = holder([.feedSessions])
        s.grantFeeds(h)
        XCTAssertTrue(s.setScope(h, .feedSessions, .groups(["web", "infra"])))
        XCTAssertTrue(s.isGranted(h, .feedSessions, session: GrantSession(name: "api", groups: ["infra"])))
        XCTAssertTrue(s.isGranted(h, .feedSessions, session: GrantSession(name: "api", groups: ["other", "web"])))
        XCTAssertFalse(s.isGranted(h, .feedSessions, session: GrantSession(name: "api", groups: ["other"])))
        XCTAssertFalse(s.isGranted(h, .feedSessions, session: GrantSession(name: "web")), "a name is not a group")
        XCTAssertTrue(s.isGranted(h, .feedSessions), "no session: granted at all (a feed filters its rows itself)")
    }

    func testScopeByNameMatchesOnlyTheListedSessions() {
        let (s, _) = store()
        let h = holder([.actAnswer])
        s.answerFirstUse(h, .actAnswer, allow: true)
        XCTAssertTrue(s.setScope(h, .actAnswer, .names(["api"])))
        XCTAssertTrue(s.isGranted(h, .actAnswer, session: GrantSession(name: "api")))
        XCTAssertFalse(s.isGranted(h, .actAnswer, session: GrantSession(name: "api-qa")))
        XCTAssertFalse(s.isGranted(h, .actAnswer, session: GrantSession(name: "web", groups: ["api"])), "a group is not a name")
        XCTAssertTrue(s.setScope(h, .actAnswer, .all))
        XCTAssertTrue(s.isGranted(h, .actAnswer, session: GrantSession(name: "api-qa")))
    }

    func testScopeKeepsTheGrantStateAndAnEmptyListIsRefused() {
        let (s, _) = store()
        let h = holder([.feedSessions])
        XCTAssertTrue(s.setScope(h, .feedSessions, .names(["api"])))
        XCTAssertFalse(s.isGranted(h, .feedSessions, session: GrantSession(name: "api")), "a scope grants nothing by itself")
        XCTAssertFalse(s.setScope(h, .feedSessions, .groups([])))
        XCTAssertFalse(s.setScope(h, .feedSessions, .names([])))
        XCTAssertEqual(s.scope(ext, .feedSessions), .names(["api"]))
        s.grantFeeds(h)
        XCTAssertEqual(s.scope(ext, .feedSessions), .names(["api"]), "granting keeps the scope")
        XCTAssertFalse(s.setScope(holder([]), .feedSessions, .all), "not requested")
    }

    func testAScopeChangePostsOnceForEachNarrowingOrWidening() {
        let center = NotificationCenter()
        let (s, _) = store(center)
        let scopes = observe(center, ExtensionGrantStore.didChangeScope)
        let revokes = observe(center)
        let h = holder([.feedSessions])
        s.grantFeeds(h)
        XCTAssertTrue(s.setScope(h, .feedSessions, .groups(["web"])))
        XCTAssertEqual(scopes.all.count, 1, "narrowed from all: open feeds must re-filter")
        XCTAssertEqual(scopes.all.last?.id, ext)
        XCTAssertEqual(scopes.all.last?.grants, ["feed.sessions"])
        XCTAssertEqual(scopes.all.last?.scope, "groups")
        XCTAssertTrue(s.setScope(h, .feedSessions, .names(["api"])))
        XCTAssertEqual(scopes.all.count, 2)
        XCTAssertEqual(scopes.all.last?.scope, "names")
        XCTAssertTrue(s.setScope(h, .feedSessions, .names(["api"])))
        XCTAssertEqual(scopes.all.count, 2, "the same scope again changes nothing and posts nothing")
        XCTAssertTrue(s.setScope(h, .feedSessions, .all))
        XCTAssertEqual(scopes.all.count, 3, "widened back to all posts too")
        XCTAssertEqual(scopes.all.last?.scope, "all")
        XCTAssertFalse(s.setScope(h, .feedSessions, .names([])))
        XCTAssertFalse(s.setScope(holder(trusted: false, [.feedSessions]), .feedSessions, .names(["api"])))
        XCTAssertEqual(scopes.all.count, 3, "a refused scope posts nothing")
        XCTAssertTrue(revokes.all.isEmpty, "a scope change is not a revocation")
        XCTAssertTrue(s.isGranted(h, .feedSessions))
    }

    // MARK: revoke

    func testRevokeTurnsOneGrantOffClearsItsAnswerAndPostsOnce() {
        let center = NotificationCenter()
        let (s, _) = store(center)
        let log = observe(center)
        let h = holder([.feedSessions, .actAnswer])
        s.grantFeeds(h)
        s.answerFirstUse(h, .actAnswer, allow: true)
        s.setScope(h, .actAnswer, .names(["api"]))
        XCTAssertTrue(s.revoke(ext, .actAnswer))
        XCTAssertFalse(s.isGranted(h, .actAnswer))
        XCTAssertTrue(s.isGranted(h, .feedSessions), "only that grant")
        XCTAssertTrue(s.needsFirstUse(h, .actAnswer), "asked again after a revoke")
        XCTAssertEqual(s.scope(ext, .actAnswer), .names(["api"]), "its scope stays")
        XCTAssertEqual(log.all.count, 1)
        XCTAssertEqual(log.all.last?.id, ext)
        XCTAssertEqual(log.all.last?.grants, ["act.answer"])
        XCTAssertFalse(s.revoke(ext, .actAnswer), "not held: nothing to revoke")
        XCTAssertFalse(s.revoke(ext, .feedPRs))
        XCTAssertEqual(log.all.count, 1, "a revoke of what is not held posts nothing")
    }

    func testRevokeAllDropsEveryGrantAndPostsTheHeldOnes() {
        let center = NotificationCenter()
        let (s, d) = store(center)
        let log = observe(center)
        let h = holder([.feedSessions, .feedQuestions, .actAnswer, .terminalWrite])
        s.grantFeeds(h)
        s.answerFirstUse(h, .terminalWrite, allow: false)
        XCTAssertEqual(s.revokeAll(ext), ["feed.questions", "feed.sessions"])
        for g in Grant.allCases { XCTAssertFalse(s.isGranted(h, g), "\(g)") }
        XCTAssertEqual(s.storedGrants(ext), [], "every entry dropped, answers too")
        XCTAssertTrue(s.needsFirstUse(h, .terminalWrite))
        XCTAssertEqual(log.all.count, 1)
        XCTAssertEqual(log.all.last?.grants, ["feed.questions", "feed.sessions"])
        XCTAssertTrue(d.object(forKey: ExtensionGrantStore.defaultsKey) == nil, "the last extension's row gone: key removed")
        XCTAssertEqual(s.revokeAll(ext), [])
        XCTAssertEqual(log.all.count, 1, "nothing held: no notification")
    }

    func testSetGrantOffIsARevocationAndOnIsNot() {
        let center = NotificationCenter()
        let (s, _) = store(center)
        let log = observe(center)
        let h = holder([.terminalRead])
        XCTAssertTrue(s.setGrant(h, .terminalRead, true))
        XCTAssertTrue(log.all.isEmpty)
        XCTAssertTrue(s.setGrant(h, .terminalRead, false))
        XCTAssertEqual(log.all.last?.grants, ["terminal.read"])
        XCTAssertTrue(s.setGrant(h, .terminalRead, false))
        XCTAssertEqual(log.all.count, 1, "off when already off posts nothing")
    }

    func testRevokeAllLeavesOtherExtensionsAlone() {
        let (s, _) = store()
        let other = GrantHolder(id: "com.example.other", trusted: true, isSystem: false, requested: [.feedSessions])
        s.grantFeeds(holder([.feedSessions]))
        s.grantFeeds(other)
        s.revokeAll(ext)
        XCTAssertTrue(s.isGranted(other, .feedSessions))
    }

    func testRestorePutsAnEntryBackExactly() {
        let (s, _) = store()
        let h = holder([.actAnswer])
        s.answerFirstUse(h, .actAnswer, allow: true)
        let before = s.entry(ext, .actAnswer)
        s.revoke(ext, .actAnswer)
        let gen = s.generation(ext)
        XCTAssertTrue(s.restore(ext, .actAnswer, before, ifGeneration: gen))
        XCTAssertEqual(s.entry(ext, .actAnswer), before)
        XCTAssertTrue(s.isGranted(h, .actAnswer))
        XCTAssertTrue(s.restore(ext, .actAnswer, nil, ifGeneration: gen))
        XCTAssertTrue(s.entry(ext, .actAnswer) == nil)
    }

    /// #2649 (QA n3): a revokeAll or an update's drop in between moves the generation, and a restore from before puts
    /// nothing back.
    func testRestoreFromBeforeARevokeAllOrADropPutsNothingBack() {
        let (s, d) = store()
        let h = holder([.actAnswer, .feedSessions])
        s.answerFirstUse(h, .actAnswer, allow: true)
        let before = s.entry(ext, .actAnswer)
        s.revoke(ext, .actAnswer)
        let gen = s.generation(ext)
        s.revokeAll(ext)
        XCTAssertNotEqual(s.generation(ext), gen, "a revokeAll moves it")
        XCTAssertFalse(s.restore(ext, .actAnswer, before, ifGeneration: gen))
        XCTAssertTrue(s.entry(ext, .actAnswer) == nil, "nothing put back")
        XCTAssertFalse(s.isGranted(h, .actAnswer))

        s.answerFirstUse(h, .actAnswer, allow: true)
        let gen2 = s.generation(ext)
        s.dropUnrequested(ext, requested: [.feedSessions])
        XCTAssertNotEqual(s.generation(ext), gen2, "a drop that took an entry moves it")
        XCTAssertFalse(s.restore(ext, .actAnswer, before, ifGeneration: gen2))
        XCTAssertTrue(s.entry(ext, .actAnswer) == nil)
        let gen3 = s.generation(ext)
        s.grantFeeds(h)
        s.dropUnrequested(ext, requested: [.feedSessions])
        XCTAssertEqual(s.generation(ext), gen3, "a drop that took nothing leaves it")
        XCTAssertEqual(s.generation("com.example.other"), 0)
        s.dropUnrequested(ext, requested: [])
        XCTAssertTrue(d.object(forKey: ExtensionGrantStore.defaultsKey) == nil, "the last row dropped: key removed")
    }

    /// #2649 (QA n2): the entries of grants no longer requested go, answers and scopes included; the held ones among
    /// them are posted and returned; a name this Prosper does not know stays.
    func testDropUnrequestedDropsOnlyTheGrantsNoLongerRequested() throws {
        let center = NotificationCenter()
        let d = scratchDefaults("grants-drop")
        let seeded: [String: [String: GrantEntry]] = [ext: ["feed.future": GrantEntry(granted: true)]]
        d.set(try JSONEncoder().encode(seeded), forKey: ExtensionGrantStore.defaultsKey)
        let s = ExtensionGrantStore(defaults: d, center: center)
        let log = observe(center)
        let h = holder([.feedSessions, .feedQuestions, .actAnswer, .terminalWrite])
        s.grantFeeds(h)
        s.answerFirstUse(h, .actAnswer, allow: true)
        s.answerFirstUse(h, .terminalWrite, allow: false)
        s.setScope(h, .feedQuestions, .names(["api"]))
        XCTAssertEqual(s.dropUnrequested(ext, requested: [.feedSessions, .terminalWrite]), ["act.answer", "feed.questions"])
        XCTAssertEqual(s.storedGrants(ext), ["feed.future", "feed.sessions", "terminal.write"])
        XCTAssertEqual(s.entry(ext, .terminalWrite)?.answer, false, "a grant still requested keeps its answer")
        XCTAssertEqual(log.all.count, 1)
        XCTAssertEqual(log.all.last?.grants, ["act.answer", "feed.questions"])
        let again = holder([.feedSessions, .feedQuestions, .actAnswer, .terminalWrite])
        XCTAssertFalse(s.isGranted(again, .actAnswer), "asked again: not held")
        XCTAssertTrue(s.needsFirstUse(again, .actAnswer), "and asked again at first use")
        XCTAssertEqual(s.scope(ext, .feedQuestions), .all, "the old scope went with it")
        XCTAssertEqual(ExtensionGrantStore(defaults: d, center: NotificationCenter()).storedGrants(ext),
                       ["feed.future", "feed.sessions", "terminal.write"], "the drop is saved")

        XCTAssertEqual(s.dropUnrequested(ext, requested: [.feedSessions]), [], "terminal.write was refused: not held")
        XCTAssertEqual(s.storedGrants(ext), ["feed.future", "feed.sessions"])
        XCTAssertEqual(log.all.count, 1, "nothing held went: no notification")
        XCTAssertEqual(s.dropUnrequested("com.example.none", requested: []), [])
    }

    // MARK: the registry: its store, uninstall and untrust

    /// A registry over a temp user dir holding this extension (feed.sessions and act.answer requested), trusted.
    private func installedRegistry() throws -> ExtensionRegistry {
        let root = tempDir()
        let user = root.appendingPathComponent("user")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("system"), withIntermediateDirectories: true)
        let installed = try manifestDir(#"grants = ["feed.sessions", "act.answer"]"#)
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: installed, to: user.appendingPathComponent(ext))
        let defaults = scratchDefaults("grants-update")
        defaults.set([String](), forKey: "trustedExtensionIDs")
        let reg = ExtensionRegistry(systemDir: root.appendingPathComponent("system"), userDir: user,
                                    hostVersion: "2.0.0", defaults: defaults)
        reg.discover()
        try reg.trust(id: ext)
        return reg
    }

    /// The registry's store swapped for one on a private center, with this extension's feeds and act.answer held.
    private func heldGrants(_ reg: ExtensionRegistry) -> (ExtensionGrantStore, PostLog) {
        let center = NotificationCenter()
        let s = ExtensionGrantStore(defaults: scratchDefaults("grants-reg"), center: center)
        reg.grantStore = s
        reg.grantAudit = ExtensionAuditLog(directory: tempDir())   // #2649: the revocations' lines, read as reg.grantAudit
        let log = observe(center)
        if let rec = reg.record(id: ext) {
            s.grantFeeds(rec.grantHolder)
            s.answerFirstUse(rec.grantHolder, .actAnswer, allow: true)
        }
        return (s, log)
    }

    func testARegistryOnItsOwnDefaultsKeepsGrantsThereAndTheAppsSharesTheCtlStore() {
        let d = scratchDefaults("grants-regstore")
        let reg = ExtensionRegistry(systemDir: nil, userDir: tempDir(), hostVersion: "2.0.0", defaults: d)
        XCTAssertFalse(reg.grantStore === ExtensionGrantStore.shared, "a test registry never writes the app's store")
        reg.grantStore.grantFeeds(holder([.feedSessions]))
        XCTAssertTrue(d.data(forKey: ExtensionGrantStore.defaultsKey) != nil, "kept on the registry's defaults")
        let app = ExtensionRegistry(systemDir: nil, userDir: tempDir(), hostVersion: "2.0.0", defaults: Preferences.defaults)
        XCTAssertTrue(app.grantStore === ExtensionGrantStore.shared, "the app's registry and ctl use one store")
        // #2649: under XCTest the app's audit log is nil, so no row writes Application Support
        XCTAssertTrue(ExtensionRegistry.appGrantAudit == nil, "no real audit log under XCTest")
        XCTAssertTrue(app.grantAudit == nil)
    }

    /// #2649: the app's registry (the shared store) logs to the app's audit log; one with its own store logs nowhere.
    func testOnlyTheAppsRegistryLogsToTheAppsAuditLog() {
        let saved = ExtensionRegistry.appGrantAudit
        defer { ExtensionRegistry.appGrantAudit = saved }
        let scratch = ExtensionAuditLog(directory: tempDir())
        ExtensionRegistry.appGrantAudit = scratch
        let app = ExtensionRegistry(systemDir: nil, userDir: tempDir(), hostVersion: "2.0.0", defaults: Preferences.defaults)
        XCTAssertTrue(app.grantAudit === scratch)
        let own = ExtensionRegistry(systemDir: nil, userDir: tempDir(), hostVersion: "2.0.0",
                                    defaults: scratchDefaults("grants-ownaudit"))
        XCTAssertTrue(own.grantAudit == nil, "a registry with its own store never writes the app's log")
    }

    func testUninstallDropsEveryGrantAndPostsTheRevocation() async throws {
        let reg = try installedRegistry()
        let (s, log) = heldGrants(reg)
        XCTAssertEqual(s.storedGrants(ext), ["act.answer", "feed.sessions"])
        try await reg.uninstall(id: ext)
        XCTAssertEqual(s.storedGrants(ext), [], "a reinstall under the same id starts with no grant")
        XCTAssertEqual(log.all.count, 1)
        XCTAssertEqual(log.all.last?.id, ext)
        XCTAssertEqual(log.all.last?.grants, ["act.answer", "feed.sessions"])
        assertRevokeLines(reg, ["act.answer", "feed.sessions"], reason: "uninstall")
    }

    /// #2649 (QA n1): the registry's audit log holds exactly one revoke line per grant in `grants`, for `id`, its detail
    /// the cause.
    private func assertRevokeLines(_ reg: ExtensionRegistry, _ grants: [String], reason: String, id: String? = nil,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let lines = reg.grantAudit?.read(limit: 50) ?? []
        XCTAssertEqual(lines.map(\.grant), grants, file: file, line: line)
        XCTAssertEqual(lines.map(\.op), grants.map { _ in "revoke" }, file: file, line: line)
        XCTAssertEqual(lines.map(\.ext), grants.map { _ in id ?? ext }, file: file, line: line)
        XCTAssertEqual(lines.map(\.outcome), grants.map { _ in "ok" }, file: file, line: line)
        XCTAssertEqual(lines.map(\.detail), grants.map { _ -> String? in reason }, file: file, line: line)
    }

    func testUntrustDropsEveryGrantAndAReTrustStartsWithNone() throws {
        let reg = try installedRegistry()
        let (s, log) = heldGrants(reg)
        try reg.untrust(id: ext)
        XCTAssertEqual(s.storedGrants(ext), [])
        XCTAssertEqual(log.all.count, 1)
        XCTAssertEqual(log.all.last?.grants, ["act.answer", "feed.sessions"])
        assertRevokeLines(reg, ["act.answer", "feed.sessions"], reason: "untrust")
        try reg.trust(id: ext)
        guard let rec = reg.record(id: ext) else { return XCTFail("gone") }
        XCTAssertFalse(s.isGranted(rec.grantHolder, .feedSessions), "trust again: nothing comes back by itself")
        XCTAssertTrue(s.needsFirstUse(rec.grantHolder, .actAnswer), "the first-use answer is asked again")
    }

    func testForgetStoredTrustDropsTheGrantsOfAnIdWithNoRecord() throws {
        let reg = try installedRegistry()
        let (s, log) = heldGrants(reg)
        let gone = GrantHolder(id: "com.example.gone", trusted: true, isSystem: false, requested: [.feedPRs])
        s.grantFeeds(gone)
        reg.forgetStoredTrust(id: "com.example.gone")
        XCTAssertEqual(s.storedGrants("com.example.gone"), [])
        XCTAssertEqual(log.all.last?.id, "com.example.gone")
        reg.forgetStoredTrust(id: ext)
        XCTAssertEqual(s.storedGrants(ext), ["act.answer", "feed.sessions"], "an id with a record keeps its grants")
        assertRevokeLines(reg, ["feed.prs"], reason: "forget", id: "com.example.gone")
    }

    /// #2649 (QA n2): an update that no longer requests a grant drops its entry (one revoke line, reason update), so a
    /// later update asking for it again starts with no grant and asks again; a grant still requested keeps its entry.
    func testUpdateDroppingAGrantDropsItsEntryAndAskingAgainStartsOver() throws {
        let reg = try installedRegistry()
        let (s, log) = heldGrants(reg)
        let fewer = try manifestDir(#"grants = ["feed.sessions"]"#, version: "1.1.0")
        XCTAssertNoThrow(try reg.installLocal(from: fewer, review: { _, _ in false }))
        XCTAssertEqual(reg.record(id: ext)?.manifest.extension.version, "1.1.0")
        XCTAssertEqual(s.storedGrants(ext), ["feed.sessions"], "act.answer's entry and its answer are gone")
        XCTAssertEqual(log.all.last?.grants, ["act.answer"], "a held grant taken away is a revocation")
        assertRevokeLines(reg, ["act.answer"], reason: "update")

        let again = try manifestDir(#"grants = ["feed.sessions", "act.answer"]"#, version: "1.2.0")
        var asked: [[String]] = []
        XCTAssertNoThrow(try reg.installLocal(from: again, review: { _, added in asked.append(added); return true }))
        XCTAssertEqual(asked, [["act.answer"]], "asked for again: reviewed as new")
        guard let rec = reg.record(id: ext) else { return XCTFail("gone after the update") }
        XCTAssertFalse(s.isGranted(rec.grantHolder, .actAnswer), "not held at once")
        XCTAssertTrue(s.needsFirstUse(rec.grantHolder, .actAnswer), "the first-use answer is asked again")
        XCTAssertTrue(s.isGranted(rec.grantHolder, .feedSessions), "a grant requested throughout stays")
        XCTAssertEqual(log.all.count, 1, "an update that drops nothing posts nothing")
        assertRevokeLines(reg, ["act.answer"], reason: "update")
    }

    // MARK: update holds

    func testUpdateAskingForNewGrantsIsHeldForReviewAndHeldGrantsStay() throws {
        let reg = try installedRegistry()
        let (s, _) = heldGrants(reg)

        let v2 = try manifestDir(#"grants = ["feed.sessions", "act.answer", "terminal.write", "feed.prs"]"#, version: "1.1.0")
        var asked: [[String]] = []
        XCTAssertThrowsError(try reg.installLocal(from: v2, review: { _, added in asked.append(added); return false })) { e in
            guard case ExtensionError.newPermissionsDeclined(_, let added)? = e as? ExtensionError else { return XCTFail("\(e)") }
            XCTAssertEqual(added, ["terminal.write", "feed.prs"])
        }
        XCTAssertEqual(asked, [["terminal.write", "feed.prs"]], "the new grants only, in manifest order")
        XCTAssertEqual(reg.record(id: ext)?.manifest.extension.version, "1.0.0", "declined: the installed version stays")

        XCTAssertNoThrow(try reg.installLocal(from: v2, review: { _, _ in true }))
        guard let updated = reg.record(id: ext) else { return XCTFail("gone after the update") }
        XCTAssertEqual(updated.manifest.extension.version, "1.1.0")
        let h = updated.grantHolder
        XCTAssertTrue(s.isGranted(h, .feedSessions), "held before: stays granted")
        XCTAssertTrue(s.isGranted(h, .actAnswer), "answered before: stays granted")
        XCTAssertFalse(s.isGranted(h, .terminalWrite), "a new action grant still starts off")
        XCTAssertFalse(s.isGranted(h, .feedPRs), "a new feed is not granted by the update")
        XCTAssertTrue(s.needsFirstUse(h, .terminalWrite))
    }

    func testUpdateWithTheSameOrFewerGrantsIsNotAsked() throws {
        let reg = try installedRegistry()
        var asked = 0
        let same = try manifestDir(#"grants = ["act.answer", "feed.sessions"]"#, version: "1.1.0")
        XCTAssertNoThrow(try reg.installLocal(from: same, review: { _, _ in asked += 1; return false }))
        let fewer = try manifestDir(#"grants = ["feed.sessions", "not.a.grant"]"#, version: "1.2.0")
        XCTAssertNoThrow(try reg.installLocal(from: fewer, review: { _, _ in asked += 1; return false }))
        XCTAssertEqual(asked, 0, "no new known grant: no review")
        XCTAssertEqual(reg.record(id: ext)?.manifest.extension.version, "1.2.0")
    }
}

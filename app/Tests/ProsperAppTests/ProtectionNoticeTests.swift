import Combine
import XCTest
@testable import ProsperApp

/// A Mac that keeps bytes and time by hand (#3337): nothing here reads or writes a real setting.
@MainActor
private final class NoticeMac {
    static let agent = "com.apple.accessibility.AXVisualSupportAgent"

    struct Entry { var id: String; var allowed: Bool; var extra: [String: Any] = [:] }

    // The settings.
    var clients: [String] = ["com.example.one"]
    var clientsRead: ProtectionNoticeRead?
    var hidden: Any?
    var hiddenUnreadable = false
    var tracked: Data?
    var trackedUnreadable = false
    var journal: Data?
    // The switches of the world.
    var supported = true
    var access = ProtectionNoticeAccess.all
    var settingsOpen = false
    var login: String? = "login-1"
    var setterWorks = true
    var setterSaves = true
    var journalSaves = true
    var obeysFlip = true
    var barOverride: ProtectionNoticeBarState?
    var icon = false
    // Hooks.
    var beforeRead: ((Int) -> Void)?
    var afterWrite: ((Int) -> Void)?
    var onSave: (() -> Void)?
    var freshAnswer: ((ProtectionNoticeSystem.Key, Int) -> ProtectionNoticeRead?)?
    // What happened.
    var now: TimeInterval = 0
    var ops: [(at: TimeInterval, what: String)] = []
    var reads = 0, writes = 0, freshReads = 0, touches = 0, quits = 0
    private var allowedAt: TimeInterval?

    private final class Timer { var at: TimeInterval; var run: (@MainActor () -> Void)?; init(_ at: TimeInterval, _ run: @escaping @MainActor () -> Void) { self.at = at; self.run = run } }
    private var timers: [Timer] = []
    var pending: Int { timers.filter { $0.run != nil }.count }

    init(_ entries: [Entry] = NoticeMac.others) { tracked = NoticeMac.list(entries) }

    static var others: [Entry] { [Entry(id: "com.example.a", allowed: true), Entry(id: "com.example.b", allowed: false),
                                     Entry(id: "com.example.c", allowed: true)] }

    static func flat(_ entries: [Entry]) -> [Any] {
        entries.flatMap { e -> [Any] in
            let key: [String: Any] = ["bundle": ["_0": e.id]]
            let value: [String: Any] = ["isAllowed": e.allowed, "location": key, "menuItemLocations": [key]]
            return [key, value.merging(e.extra) { $1 }]
        }
    }
    static func data(_ v: Any) -> Data { try! PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0) }
    /// Two known apps, and one entry with another kind of key at the end.
    static func list(_ entries: [Entry]) -> Data { data(flat(entries) + [["path": ["_0": "/Users/example/tool"]], ["isAllowed": true]] as [Any]) }

    /// id -> isAllowed, of the list as it is.
    var allowed: [String: [Bool]] {
        guard let tracked, let flat = (try? PropertyListSerialization.propertyList(from: tracked, format: nil)) as? [Any] else { return [:] }
        var out: [String: [Bool]] = [:]
        for i in stride(from: 0, to: flat.count - 1, by: 2) {
            guard let id = ((flat[i] as? [String: Any])?["bundle"] as? [String: Any])?["_0"] as? String,
                  let a = (flat[i + 1] as? [String: Any])?["isAllowed"] as? Bool else { continue }
            out[id, default: []].append(a)
        }
        return out
    }
    var ours: [Bool] { allowed[Self.agent] ?? [] }
    var hiddenIDs: [String] { (hidden as? [String] ?? []).sorted() }
    var stored: ProtectionNoticeJournal? {
        if case .journal(let j) = ProtectionNoticeJournal.read(journal) { return j }
        return nil
    }

    private var bar: ProtectionNoticeBarState {
        if let barOverride { return barOverride }
        let shown = Set(clients).subtracting(hiddenIDs)
        return !shown.isEmpty ? .pill : icon && !clients.isEmpty ? .icon : .none
    }
    private var hiddenRead: ProtectionNoticeRead { hiddenUnreadable ? .unreadable : hidden.map { .value($0) } ?? .missing }
    private var trackedRead: ProtectionNoticeRead { trackedUnreadable ? .unreadable : tracked.map { .value($0) } ?? .missing }

    private func after(_ s: TimeInterval, _ run: @escaping @MainActor () -> Void) -> any Cancellable {
        let t = Timer(now + s, run)
        timers.append(t)
        return AnyCancellable { t.run = nil }
    }

    func system() -> ProtectionNoticeSystem {
        var s = ProtectionNoticeSystem()
        s.supported = { self.supported }
        s.access = { self.touches += 1; return self.access }
        s.settingsOpen = { self.settingsOpen }
        s.login = { self.login }
        s.readClients = {
            self.touches += 1
            return self.clientsRead ?? .value(Self.data(["clients": self.clients.map { ["client": ["identityKey": "bundle:" + $0]] }]))
        }
        s.readHidden = { self.touches += 1; return self.hiddenRead }
        s.setHidden = { id, on in
            self.touches += 1
            self.ops.append((self.now, "set \(id) \(on)"))
            guard self.setterWorks else { return false }
            guard self.setterSaves else { return true }
            var list = self.hidden as? [String] ?? []
            list.removeAll { $0 == id }
            if on { list.append(id) }
            self.hidden = list.isEmpty ? nil : list
            if on { self.icon = true }   // the agent adds the icon in the pill's place
            return true
        }
        s.readTracked = {
            self.touches += 1
            self.reads += 1
            self.beforeRead?(self.reads)
            return self.trackedRead
        }
        s.writeTracked = { data in
            self.touches += 1
            self.writes += 1
            let was = self.ours
            self.tracked = data
            self.ops.append((self.now, "write \(self.ours)"))
            if !was.contains(true), self.ours.contains(true) { self.allowedAt = self.now }
            // Seen in the trial: the icon goes only on a change from allowed to not allowed, half a second apart.
            if self.obeysFlip, was.contains(true), self.ours.contains(false), self.now - (self.allowedAt ?? -9) >= 0.5 { self.icon = false }
            self.afterWrite?(self.writes)
            return true
        }
        s.freshRead = { key, answer in
            self.touches += 1
            self.freshReads += 1
            let n = self.freshReads
            return self.after(0.1) {
                answer(self.freshAnswer?(key, n) ?? (key == .hidden ? self.hiddenRead : self.trackedRead))
            }
        }
        s.barItem = { self.touches += 1; return self.bar }
        s.loadJournal = { self.journal }
        s.saveJournal = { data in
            self.touches += 1
            guard self.journalSaves else { return false }
            self.journal = data
            self.ops.append((self.now, "journal"))
            self.onSave?()
            return true
        }
        s.after = { self.after($0, $1) }
        return s
    }

    /// The process is gone: what it waited for never comes.
    func crash() { timers = [] }

    func pass(_ seconds: TimeInterval) {
        let end = now + seconds
        while let next = timers.filter({ $0.run != nil && $0.at <= end }).min(by: { $0.at < $1.at }) {
            now = max(now, next.at)
            let run = next.run
            next.run = nil
            run?()
        }
        timers.removeAll { $0.run == nil }
        now = end
    }

    func times(_ what: String) -> [TimeInterval] { ops.filter { $0.what == what }.map(\.at) }
    var foreignWrites: [String] { ops.map(\.what).filter { $0 != "journal" } }
}

@MainActor
final class ProtectionNoticeTests: XCTestCase {
    private typealias Entry = NoticeMac.Entry
    private let agent = "com.apple.accessibility.AXVisualSupportAgent"

    private func withAgent(_ allowed: Bool...) -> [Entry] { NoticeMac.others + allowed.map { Entry(id: agent, allowed: $0) } }

    private func on(_ mac: NoticeMac, for seconds: TimeInterval = 60) -> ProtectionNoticeController {
        let c = ProtectionNoticeController(system: mac.system())
        c.start(on: true)
        mac.pass(seconds)
        return c
    }

    private func bytes(_ list: ProtectionNoticeTracked, _ edit: (ProtectionNoticeTracked) throws -> Data) throws -> [Any] {
        try XCTUnwrap(PropertyListSerialization.propertyList(from: edit(list), format: nil) as? [Any])
    }

    // MARK: - The normal way

    func testThePillGoesFirstThenTheIcon() {
        let mac = NoticeMac()
        let c = on(mac)
        XCTAssertEqual(mac.foreignWrites, ["set com.example.one true", "write [true]", "write [false]"])
        XCTAssertEqual(mac.hiddenIDs, ["com.example.one"])
        XCTAssertEqual(mac.ours, [false])
        XCTAssertFalse(mac.icon)
        XCTAssertEqual(c.status, .hidden(apps: 1))
    }

    func testSwitchingOffPutsAllBack() {
        let mac = NoticeMac(withAgent(true))
        mac.hidden = ["com.example.byhand"]
        let list = mac.tracked
        let c = on(mac)
        XCTAssertEqual(mac.ours, [false])
        c.setOn(false)
        mac.pass(40)
        XCTAssertEqual(mac.allowed, NoticeMac(withAgent(true)).allowed)
        XCTAssertNotNil(list)
        XCTAssertEqual(mac.hiddenIDs, ["com.example.byhand"], "an app the person had hidden stays hidden")
        XCTAssertTrue(mac.journal == nil)
        XCTAssertEqual(c.status, .off)
        XCTAssertEqual(mac.pending, 0)
    }

    // MARK: - The lists

    func testEachUnknownFormOfTheMenuBarListIsRefused() {
        let key: [String: Any] = ["bundle": ["_0": "com.example.x"]]
        let good: [String: Any] = ["isAllowed": true, "location": key, "menuItemLocations": [key]]
        func with(_ field: String, _ v: Any?) -> [String: Any] { var g = good; g[field] = v; return g }
        let bad: [(String, Any)] = [
            ("not data", ["a"]), ("no plist", Data([1, 2, 3])), ("a dictionary", NoticeMac.data(["a": 1])),
            ("odd count", NoticeMac.data([key, good, key] as [Any])), ("a text as key", NoticeMac.data(["x", good] as [Any])),
            ("a key with two kinds", NoticeMac.data([["bundle": ["_0": "x"], "path": "y"], good] as [Any])),
            ("a key with a further field", NoticeMac.data([["bundle": ["_0": "x", "_1": "y"]], good] as [Any])),
            ("value no dictionary", NoticeMac.data([key, true] as [Any])),
            ("allowed is a number", NoticeMac.data([key, with("isAllowed", 1)] as [Any])),
            ("allowed is missing", NoticeMac.data([key, with("isAllowed", nil)] as [Any])),
            ("a further field", NoticeMac.data([key, with("priority", 3)] as [Any])),
            ("location is a text", NoticeMac.data([key, with("location", "x")] as [Any])),
            ("a text among the locations", NoticeMac.data([key, with("menuItemLocations", [key, "x"] as [Any])] as [Any])),
        ]
        for (name, raw) in bad {
            XCTAssertThrowsError(try ProtectionNoticeTracked(.value(raw)), name) { XCTAssertEqual($0 as? ProtectionNoticeFault, .form, name) }
        }
        XCTAssertThrowsError(try ProtectionNoticeTracked(.missing), "missing is not an empty list")
        XCTAssertThrowsError(try ProtectionNoticeTracked(.unreadable)) { XCTAssertEqual($0 as? ProtectionNoticeFault, .unreadable) }
        XCTAssertNoThrow(try ProtectionNoticeTracked(.value(NoticeMac.data([key, good] as [Any]))))
    }

    func testAFurtherFieldMeansNoWrite() {
        let mac = NoticeMac(NoticeMac.others + [Entry(id: "com.example.new", allowed: true, extra: ["priority": 1])])
        let before = mac.tracked
        let c = on(mac, for: 300)
        XCTAssertEqual(mac.writes, 0)
        XCTAssertEqual(mac.tracked, before)
        XCTAssertEqual(c.status, .worksDifferently)
    }

    func testAnInsertNeedsTwoSimpleEntriesAsThePattern() throws {
        XCTAssertThrowsError(try ProtectionNoticeTracked(bytes: NoticeMac.list([Entry(id: "com.example.a", allowed: true)])).inserting())
        XCTAssertNoThrow(try ProtectionNoticeTracked(bytes: NoticeMac.list(Array(NoticeMac.others.prefix(2)))).inserting())
    }

    func testAnEditTouchesOnlyTheAgentsEntry() throws {
        let twice = [Entry(id: agent, allowed: true)] + NoticeMac.others + [Entry(id: agent, allowed: false)]
        let list = try ProtectionNoticeTracked(bytes: NoticeMac.list(twice))
        XCTAssertEqual(list.ours, [true, false])
        let set = try bytes(list) { try $0.setting([false, true]) }
        let want = [Entry(id: agent, allowed: false)] + NoticeMac.others + [Entry(id: agent, allowed: true)]
        XCTAssertEqual(set as NSArray, NoticeMac.flat(want) + [["path": ["_0": "/Users/example/tool"]], ["isAllowed": true]] as NSArray)
        XCTAssertThrowsError(try list.setting([true]), "one value for two entries")
        XCTAssertThrowsError(try list.removing(), "there twice")

        let without = try ProtectionNoticeTracked(bytes: NoticeMac.list(NoticeMac.others))
        let data = try without.inserting()
        let more = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [Any])
        XCTAssertEqual(Array(more.dropLast(2)) as NSArray, try bytes(without) { $0.bytes } as NSArray, "ours stands at the end")
        XCTAssertEqual(Array(more.suffix(2)) as NSArray, NoticeMac.flat([Entry(id: agent, allowed: true)]) as NSArray)
        let inserted = try ProtectionNoticeTracked(bytes: data)
        XCTAssertThrowsError(try inserted.inserting(), "there already")
        XCTAssertEqual(try bytes(inserted) { try $0.removing() } as NSArray, try bytes(without) { $0.bytes } as NSArray)
        XCTAssertThrowsError(try without.removing())
    }

    func testOnlyNotAllowedTurnedAllowedCountsAsAReset() throws {
        func verdict(_ now: Data) throws -> ProtectionNoticeTracked.Verdict {
            try ProtectionNoticeTracked(bytes: NoticeMac.list(NoticeMac.others)).others(now: ProtectionNoticeTracked(bytes: now))
        }
        var e = NoticeMac.others
        XCTAssertEqual(try verdict(NoticeMac.list(e.reversed() + [Entry(id: agent, allowed: true)])), .same, "another order, and ours")
        e[1].allowed = true
        XCTAssertEqual(try verdict(NoticeMac.list(e)), .reset)
        e[0].allowed = false
        XCTAssertEqual(try verdict(NoticeMac.list(e)), .different, "one turned to not allowed")
        XCTAssertEqual(try verdict(NoticeMac.list(Array(NoticeMac.others.dropLast()))), .different, "one key gone")
        let d = Entry(id: "com.example.d", allowed: true)
        XCTAssertEqual(try verdict(NoticeMac.list([d] + NoticeMac.others + [Entry(id: "com.example.e", allowed: false)])), .same, "only further ones")
        XCTAssertEqual(try verdict(NoticeMac.list(NoticeMac.others + [d, Entry(id: "com.example.d", allowed: false)])), .different, "one new key twice")
        XCTAssertEqual(try verdict(NoticeMac.list(NoticeMac.others + [Entry(id: "com.example.b", allowed: true)])), .different, "a key of the copy again")
        XCTAssertEqual(try verdict(NoticeMac.list(resetEntries() + [d])), .different, "a reset and a new one")
        XCTAssertEqual(try verdict(NoticeMac.list(Array(NoticeMac.others.dropLast()) + [d])), .different, "one gone, one new")
        var field = NoticeMac.others
        field[1].allowed = true
        field[1].extra = ["location": ["bundle": ["_0": "com.example.z"]]]
        XCTAssertEqual(try verdict(NoticeMac.list(field)), .different, "a field changed with it")
        let other = NoticeMac.flat(NoticeMac.others) + [["path": ["_0": "/Users/example/tool"]], ["isAllowed": 1]] as [Any]
        XCTAssertEqual(try verdict(NoticeMac.data(other)), .different, "the number 1 is not true")
    }

    func testTheClientsAndTheHiddenListAreReadStrictly() throws {
        func clients(_ v: Any) throws -> [String] { try ProtectionNoticeLists.clients(.value(NoticeMac.data(v))) }
        XCTAssertEqual(try clients(["clients": [["client": ["identityKey": "bundle:com.example.one"]], ["client": ["identityKey": "path:/Users/example/tool"]],
                                                ["client": ["identityKey": "bundle:com.example.one"]]]]), ["com.example.one", "/Users/example/tool"])
        XCTAssertEqual(try ProtectionNoticeLists.clients(.missing), [])
        for bad in [["clients": ["x"]], ["clients": [["client": ["identityKey": "team:x"]]]], ["clients": [["client": ["identityKey": "bundle:"]]]], ["other": []]] as [[String: Any]] {
            XCTAssertThrowsError(try clients(bad))
        }
        XCTAssertThrowsError(try ProtectionNoticeLists.clients(.unreadable))
        XCTAssertEqual(try ProtectionNoticeLists.hidden(.missing), [])
        XCTAssertEqual(try ProtectionNoticeLists.hidden(.value(["a", "b"])), ["a", "b"])
        for bad in ["a", ["a", 1] as [Any], ["a", ""], ["a": true]] as [Any] { XCTAssertThrowsError(try ProtectionNoticeLists.hidden(.value(bad))) }
        XCTAssertThrowsError(try ProtectionNoticeLists.hidden(.unreadable))
    }

    func testAChangedHiddenListIsNotHandedToTheSetter() {
        let mac = NoticeMac()
        mac.hidden = ["com.example.byhand": true]
        let c = on(mac, for: 300)
        XCTAssertEqual(mac.foreignWrites, [])
        XCTAssertEqual(c.status, .worksDifferently)
    }

    // MARK: - Each write

    func testTheFlipWaitsBetweenAllowedAndNotAllowed() throws {
        let mac = NoticeMac(withAgent(false, false))
        let c = on(mac)
        XCTAssertEqual(mac.foreignWrites.dropFirst(), ["write [true, true]", "write [false, false]"], "both entries")
        let up = try XCTUnwrap(mac.times("write [true, true]").first), down = try XCTUnwrap(mac.times("write [false, false]").first)
        XCTAssertGreaterThanOrEqual(down - up, 2.4)
        XCTAssertEqual(c.status, .hidden(apps: 1))
    }

    func testAnInsertIsComparedAtOnceAndAfterTenSecondsBeforeTheFlip() throws {
        let mac = NoticeMac()
        _ = on(mac)
        let up = try XCTUnwrap(mac.times("write [true]").first), down = try XCTUnwrap(mac.times("write [false]").first)
        XCTAssertGreaterThanOrEqual(down - up, 10)
    }

    func testAnotherWriterBetweenReadAndWriteIsNotWrittenOver() throws {
        let mac = NoticeMac(withAgent(true))
        var changed = withAgent(true)
        changed[1].allowed = true   // looks like a reset, but nobody lost anything: the person allowed it
        mac.beforeRead = { [unowned mac] n in if n == 4 { mac.tracked = NoticeMac.list(changed) } }
        let c = on(mac, for: 5)
        XCTAssertEqual(mac.writes, 0)
        XCTAssertTrue(try XCTUnwrap(mac.stored).copy == nil, "the old copy must never go back")
        mac.pass(60)
        XCTAssertEqual(mac.allowed["com.example.b"], [true])
        XCTAssertEqual(mac.ours, [false])
        XCTAssertEqual(c.status, .hidden(apps: 1))
    }

    func testAListThatKeepsChangingIsNotWritten() {
        let mac = NoticeMac(withAgent(true))
        var n = 0
        mac.beforeRead = { [unowned mac] _ in
            n += 1
            mac.tracked = NoticeMac.list(self.withAgent(true) + [Entry(id: "com.example.n\(n)", allowed: true)])
        }
        _ = on(mac, for: 100)
        XCTAssertEqual(mac.writes, 0)
    }

    // MARK: - A lost list

    private func resetEntries() -> [Entry] { NoticeMac.others.map { Entry(id: $0.id, allowed: true) } }

    func testAResetListIsWrittenBackOnce() {
        for late in [false, true] {
            let mac = NoticeMac()
            let reset = NoticeMac.list(resetEntries() + [Entry(id: agent, allowed: true)])
            if !late { mac.afterWrite = { [unowned mac] n in if n == 1 { mac.tracked = reset } } }
            let c = on(mac, for: 5)
            if late { mac.tracked = reset }
            mac.pass(300)
            XCTAssertEqual(mac.allowed, NoticeMac().allowed, "late \(late)")
            XCTAssertEqual(mac.writes, 2)
            XCTAssertEqual(c.status, .listChanged(putBack: true))
            XCTAssertTrue(mac.stored?.copy == nil)
            c.setOn(false)
            mac.pass(60)
            XCTAssertEqual(mac.writes, 2)
            XCTAssertEqual(c.status, .off)
        }
    }

    func testAListThatIsResetAgainIsLeftAndTheCopyKept() {
        let mac = NoticeMac()
        mac.afterWrite = { [unowned mac] _ in mac.tracked = NoticeMac.list(self.resetEntries()) }
        let c = on(mac, for: 300)
        XCTAssertEqual(mac.writes, 2)
        XCTAssertEqual(c.status, .listChanged(putBack: false))
        XCTAssertTrue(mac.stored?.copy != nil)
        c.setOn(false)
        mac.pass(300)
        XCTAssertEqual(mac.writes, 2)
        XCTAssertEqual(c.status, .restoreFailed)
        XCTAssertTrue(mac.stored?.copy != nil)
        XCTAssertEqual(mac.hiddenIDs, [], "the other half is put back all the same")
    }

    func testAnyOtherDifferenceStopsAndIsNeverWrittenBack() {
        var field = NoticeMac.others
        field[0].extra = ["location": ["bundle": ["_0": "com.example.z"]]]
        for now in [Array(NoticeMac.others.dropLast()), field] {
            let mac = NoticeMac()
            let list = NoticeMac.list(now + [Entry(id: agent, allowed: true)])
            mac.afterWrite = { [unowned mac] n in if n == 1 { mac.tracked = list } }
            let c = on(mac, for: 300)
            XCTAssertEqual(mac.writes, 1)
            XCTAssertEqual(mac.tracked, list)
            XCTAssertEqual(c.status, .listChanged(putBack: false))
            c.setOn(false)
            mac.pass(60)
            XCTAssertEqual(mac.ours, [], "our entry goes, from its own read")
            XCTAssertEqual(c.status, .off)
        }
    }

    func testAMissingListIsLostOnlyWhenTwoProcessesSaySo() {
        let once = NoticeMac()
        var first = true
        once.freshAnswer = { key, _ in
            guard key == .tracked, first else { return nil }
            first = false
            return .missing
        }
        XCTAssertEqual(on(once).status, .hidden(apps: 1))
        XCTAssertEqual(once.foreignWrites.dropFirst(), ["write [true]", "write [false]"])

        let gone = NoticeMac()
        gone.afterWrite = { [unowned gone] n in if n == 1 { gone.tracked = nil } }
        XCTAssertEqual(on(gone).status, .listChanged(putBack: true))
        XCTAssertEqual(gone.allowed, NoticeMac().allowed)
    }

    func testAnUnreadableListIsNeverALostOne() {
        let elsewhere = NoticeMac()   // only the new process cannot read it
        elsewhere.freshAnswer = { key, _ in key == .tracked ? .unreadable : nil }
        XCTAssertEqual(on(elsewhere, for: 300).status, .containerRefused)
        XCTAssertEqual(elsewhere.writes, 1)

        let mac = NoticeMac()
        mac.afterWrite = { [unowned mac] n in if n == 1 { mac.trackedUnreadable = true } }
        let c = on(mac, for: 300)
        XCTAssertEqual(mac.writes, 1)
        XCTAssertEqual(c.status, .containerRefused)
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(c.status, .restoreFailed)
        mac.trackedUnreadable = false
        c.retryRestore()
        mac.pass(60)
        XCTAssertEqual(c.status, .off)
        XCTAssertEqual(mac.allowed, NoticeMac().allowed)
    }

    // MARK: - The icon stays

    func testThreeTriesWithLongerWaitsThenTheNextUnlock() throws {
        let mac = NoticeMac(withAgent(true))
        mac.obeysFlip = false
        let c = on(mac, for: 900)
        let tries = mac.times("write [false]")
        XCTAssertEqual(tries.count, 3)
        XCTAssertEqual(c.status, .iconStays)
        XCTAssertGreaterThanOrEqual((tries.dropFirst().first ?? 0) - (tries.first ?? 0), 20)
        XCTAssertGreaterThanOrEqual((tries.last ?? 0) - (tries.dropFirst().first ?? 0), 30)
        c.event(.appLaunched)
        mac.pass(60)
        XCTAssertEqual(mac.times("write [false]").count, 3, "an app start is no new chance")
        mac.obeysFlip = true
        c.event(.unlock)
        mac.pass(60)
        XCTAssertEqual(mac.times("write [false]").count, 4)
        XCTAssertEqual(c.status, .hidden(apps: 1))
    }

    func testAnInsertedEntryGoesWhenTheIconStaysAndNoSecondOneComesInThisLogin() {
        let mac = NoticeMac()
        mac.obeysFlip = false
        let c = on(mac, for: 120)
        XCTAssertEqual(mac.allowed, NoticeMac().allowed, "taken out in the same sitting")
        XCTAssertEqual(c.status, .iconStays)
        let writes = mac.writes
        c.event(.unlock)
        mac.pass(60)
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(c.status, .off)
        c.setOn(true)
        mac.pass(60)
        XCTAssertEqual(mac.writes, writes, "it did not work: also not after off and on")
        XCTAssertEqual(c.status, .iconStays)

        mac.crash()
        mac.login = "login-2"
        mac.obeysFlip = true
        mac.icon = true
        XCTAssertEqual(on(mac).status, .hidden(apps: 1))
        XCTAssertEqual(mac.ours, [false])
    }

    // MARK: - An entry somebody else made after ours went

    /// The same Prosper goes on, or a new one starts with the switch off or on.
    private enum Next: CaseIterable { case goesOn, startsOff, startsOn }

    private func next(_ next: Next, _ c: ProtectionNoticeController, _ mac: NoticeMac) -> ProtectionNoticeController {
        guard next != .goesOn else { return c }
        mac.crash()
        let new = ProtectionNoticeController(system: mac.system())
        new.start(on: next == .startsOn)
        mac.pass(60)
        return new
    }

    private func assertLeftAlone(_ c: ProtectionNoticeController, _ mac: NoticeMac, _ why: String) {
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(mac.allowed, NoticeMac(withAgent(false)).allowed, why)
        XCTAssertEqual(c.status, .off, why)
    }

    func testAnEntryMadeAfterOursWasTakenOutIsLeftAlone() {
        for step in Next.allCases {
            for seen in [false, true] {
                let mac = NoticeMac()
                mac.obeysFlip = false
                var c = on(mac, for: 120)
                XCTAssertEqual(mac.ours, [])
                XCTAssertTrue(mac.stored?.icon == nil, "nothing of ours is there")
                XCTAssertEqual(mac.stored?.insertLogin, "login-1", "the tries are still counted")
                XCTAssertEqual(mac.stored?.insertCount, 1)
                XCTAssertEqual(mac.stored?.insertWorked, false)
                mac.tracked = NoticeMac.list(withAgent(false))
                c = next(step, c, mac)
                if seen {
                    c.event(.unlock)
                    mac.pass(60)
                    if step != .startsOff { XCTAssertTrue(mac.stored?.icon == .present([false]), "its first value is recorded") }
                }
                assertLeftAlone(c, mac, "\(step), seen \(seen)")
            }
        }
    }

    func testAnEntryMadeBeforeTheRemovalWasConfirmedIsLeftAlone() {
        for step in Next.allCases {
            for wait in [0.0, 40] {   // the late check is cut, or it finds the new entry
                let mac = NoticeMac()
                mac.obeysFlip = false
                let c = on(mac, for: 0)
                pass(mac) { mac.times("write []").count == 1 }
                mac.pass(3)
                XCTAssertTrue(mac.stored?.icon == .inserted, "not confirmed yet")
                mac.tracked = NoticeMac.list(withAgent(false))
                mac.pass(wait)
                assertLeftAlone(next(step, c, mac), mac, "\(step), after \(wait)")
            }
        }
    }

    func testTheRecordIsForgottenLaterWhenItCouldNotBeSaved() {
        for step in Next.allCases {
            let mac = NoticeMac()
            mac.obeysFlip = false
            mac.onSave = { [unowned mac] in
                if let j = mac.stored, j.removed, j.copy == nil { mac.journalSaves = false }
            }
            let c = on(mac, for: 0)
            pass(mac) { !mac.journalSaves }
            XCTAssertTrue(mac.stored?.icon == .inserted)
            XCTAssertEqual(c.status, .working, "not saved, so it is tried again")
            mac.onSave = nil
            mac.journalSaves = true
            if step == .goesOn {
                mac.pass(60)
                XCTAssertTrue(mac.stored?.icon == nil)
                XCTAssertEqual(c.status, .iconStays)
            }
            mac.tracked = NoticeMac.list(withAgent(false))
            assertLeftAlone(next(step, c, mac), mac, "\(step)")
        }
    }

    func testARemovalThatFailedKeepsTheRecordAndIsTriedAgain() {
        let mac = NoticeMac()
        mac.obeysFlip = false
        mac.afterWrite = { [unowned mac] _ in
            if mac.ours.isEmpty { mac.tracked = NoticeMac.list(self.withAgent(true)) }
        }
        let c = on(mac, for: 0)
        pass(mac) { mac.times("write [true]").count == 2 }
        pass(mac) { mac.writes == 4 }
        mac.pass(5)
        XCTAssertEqual(mac.ours, [true])
        XCTAssertTrue(mac.stored?.icon == .inserted)
        mac.afterWrite = nil
        mac.pass(60)
        XCTAssertEqual(mac.ours, [], "the second try")
        XCTAssertTrue(mac.stored?.icon == nil)
        XCTAssertEqual(mac.stored?.insertCount, 1)
        XCTAssertEqual(c.status, .iconStays)
    }

    func testAnInsertThatShowsLateIsStillOurs() {
        let mac = NoticeMac()
        mac.freshAnswer = { key, n in key == .tracked && n == 2 ? .value(NoticeMac.list(NoticeMac.others)) : nil }
        let c = on(mac)
        XCTAssertEqual(mac.ours, [false])
        XCTAssertTrue(mac.stored?.icon == .inserted)
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(mac.ours, [])
        XCTAssertEqual(c.status, .off)
    }

    func testAnEntryMadeAfterMacOSDroppedOursIsLeftAlone() {
        let mac = NoticeMac()
        let c = on(mac)
        mac.tracked = NoticeMac.list(NoticeMac.others)
        mac.icon = true
        c.event(.unlock)
        mac.pass(60)
        XCTAssertTrue(mac.stored?.icon == nil)
        mac.tracked = NoticeMac.list(withAgent(false))
        assertLeftAlone(c, mac, "dropped before a flip")

        let half = NoticeMac()
        let h = on(half)
        half.icon = true
        h.event(.unlock)
        pass(half) { half.times("write [true]").count == 2 }
        half.pass(1)
        half.tracked = NoticeMac.list(NoticeMac.others)
        half.pass(5)
        XCTAssertEqual(h.status, .iconStays, "said at once, not after another try")
        XCTAssertTrue(half.stored?.icon == nil)
        half.tracked = NoticeMac.list(withAgent(false))
        assertLeftAlone(h, half, "dropped between the two halves")
    }

    func testAnEntryMadeAfterTheListWentBackWithoutOursIsLeftAlone() {
        let mac = NoticeMac()
        let c = on(mac)
        mac.afterWrite = { [unowned mac] n in if n == 3 { mac.tracked = NoticeMac.list(self.resetEntries() + self.withAgent(true).suffix(1)) } }
        mac.icon = true
        c.event(.unlock)
        mac.pass(60)
        XCTAssertEqual(c.status, .listChanged(putBack: true))
        XCTAssertEqual(mac.ours, [])
        mac.tracked = NoticeMac.list(withAgent(false))
        assertLeftAlone(c, mac, "written back")
    }

    func testAnEntryMadeBetweenAFailedRestoreAndTryAgainIsLeftAlone() {
        let mac = NoticeMac()
        let c = on(mac)
        mac.setterWorks = false
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(c.status, .restoreFailed)
        XCTAssertEqual(mac.ours, [])
        mac.tracked = NoticeMac.list(withAgent(false))
        mac.setterWorks = true
        c.retryRestore()
        mac.pass(60)
        XCTAssertEqual(mac.ours, [false])
        XCTAssertEqual(c.status, .off)
    }

    func testWithoutAKnownLoginNothingIsInserted() {
        let mac = NoticeMac()
        mac.login = nil
        XCTAssertEqual(on(mac).status, .iconStays)
        XCTAssertEqual(mac.writes, 0)
    }

    // MARK: - A further insert in the same login

    private func offAndOn(_ c: ProtectionNoticeController, _ mac: NoticeMac) {
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(c.status, .off)
        XCTAssertEqual(mac.ours, [])
        c.setOn(true)
        mac.pass(60)
    }

    /// Runs until `done`, a minute at most.
    private func pass(_ mac: NoticeMac, until done: () -> Bool) {
        for _ in 0..<600 where !done() { mac.pass(0.1) }
        XCTAssertTrue(done())
    }

    private func assertUsedUp(_ c: ProtectionNoticeController, _ mac: NoticeMac, _ why: String) {
        XCTAssertEqual(mac.stored?.insertWorked, false, why)
        offAndOn(c, mac)
        XCTAssertEqual(mac.ours, [], why)
        XCTAssertEqual(c.status, .iconStays, why)
    }

    func testAfterAnInsertThatWorkedTheIconGoesAgainThreeTimesInOneLogin() {
        let mac = NoticeMac()
        var saved: [String] = []
        mac.afterWrite = { [unowned mac] _ in
            if mac.ours == [true], let j = mac.stored { saved.append("\(j.insertCount) \(j.insertWorked)") }
        }
        var c = on(mac)
        XCTAssertEqual(saved, ["1 false"], "used up before the write")
        XCTAssertEqual(mac.stored?.insertWorked, true)
        for n in 2...3 {
            offAndOn(c, mac)
            XCTAssertEqual(mac.ours, [false], "insert \(n)")
            XCTAssertEqual(c.status, .hidden(apps: 1), "insert \(n)")
            XCTAssertEqual(mac.stored?.insertCount, n)
        }
        XCTAssertTrue(saved.contains("3 false"))
        offAndOn(c, mac)
        XCTAssertEqual(mac.ours, [], "not a fourth one")
        XCTAssertEqual(c.status, .iconStays)
        XCTAssertEqual(mac.stored?.insertCount, 3)

        mac.crash()
        mac.login = "login-2"
        c = on(mac)
        XCTAssertEqual(c.status, .hidden(apps: 1), "the next login begins anew")
        XCTAssertEqual(mac.stored?.insertCount, 1)
        offAndOn(c, mac)
        XCTAssertEqual(mac.ours, [false])
        XCTAssertEqual(mac.stored?.insertCount, 2)
    }

    func testACrashACutOrAnUnknownBarAfterTheInsertUsesUpTheLogin() {
        for inserted in [true, false] {   // right after the insert, and after the flip
            let mac = NoticeMac()
            _ = on(mac, for: 0)
            pass(mac) { mac.times("write [\(inserted)]").count == 1 }
            mac.crash()
            let c = ProtectionNoticeController(system: mac.system())
            c.start(on: false)
            mac.pass(60)
            assertUsedUp(c, mac, "crash")
        }

        let cut = NoticeMac()
        let c = on(cut, for: 0)
        pass(cut) { cut.times("write [false]").count == 1 }
        pass(cut) { cut.stored?.flipping == false }   // now the bar is read, and once more after a second
        cut.pass(0.5)
        assertUsedUp(c, cut, "cut before the second read")

        let unknown = NoticeMac()
        let u = on(unknown, for: 0)
        pass(unknown) { unknown.times("write [false]").count == 1 }
        unknown.barOverride = .unknown
        unknown.pass(60)
        unknown.barOverride = nil
        assertUsedUp(u, unknown, "unknown bar")
    }

    func testTheMarkIsWithdrawnWhenTheIconStaysAfterALaterFlip() {
        let mac = NoticeMac()
        let c = on(mac)
        XCTAssertEqual(mac.stored?.insertWorked, true)
        mac.obeysFlip = false
        mac.icon = true
        c.event(.unlock)
        mac.pass(60)
        XCTAssertEqual(mac.ours, [])
        mac.obeysFlip = true
        assertUsedUp(c, mac, "the icon stayed")
    }

    func testTheMarkIsWithdrawnWhenTheListWasResetOrDifferent() {
        let ours = Entry(id: agent, allowed: true), field = Entry(id: "com.example.c", allowed: true, extra: ["priority": 1])
        let lists: [(String, Data?)] = [("reset", NoticeMac.list(resetEntries() + [ours])), ("lost", nil),
                                        ("one gone", NoticeMac.list(Array(NoticeMac.others.dropLast()) + [ours])),
                                        ("a new form", NoticeMac.list(Array(NoticeMac.others.dropLast()) + [field, ours]))]
        for (name, list) in lists {
            let mac = NoticeMac()
            let c = on(mac)
            XCTAssertEqual(mac.stored?.insertWorked, true)
            mac.afterWrite = { [unowned mac] n in if n == 3 { mac.tracked = list } }
            mac.icon = true
            c.event(.unlock)
            mac.pass(60)
            XCTAssertEqual(mac.stored?.stopped, true, name)
            XCTAssertEqual(mac.stored?.insertWorked, false, name)
            if name != "a new form" { assertUsedUp(c, mac, name) }   // that one cannot be put back either
        }
    }

    func testTheMarkIsWithdrawnWhenOurEntryIsFoundMissingWhileOn() {
        for write in [0, 3, 4] {   // before a flip, and after each of its halves
            let mac = NoticeMac()
            let c = on(mac)
            XCTAssertEqual(mac.stored?.insertWorked, true)
            let without = NoticeMac.list(NoticeMac.others)
            if write == 0 { mac.tracked = without }
            mac.afterWrite = { [unowned mac] n in if n == write { mac.tracked = without } }
            mac.icon = true
            c.event(.unlock)
            if write > 0 {
                pass(mac) { mac.ours.isEmpty }
                mac.pass(0.5)
                XCTAssertEqual(mac.stored?.insertWorked, false, "seen by the check at once, \(write)")
            }
            mac.pass(120)
            XCTAssertEqual(mac.ours, [], "no insert while on, \(write)")
            assertUsedUp(c, mac, "missing, \(write)")
        }
    }

    func testTheCountOutlivesRestoreAndRestartAndOnlyTheSwitchBringsAFurtherInsert() {
        let mac = NoticeMac()
        var c = on(mac)
        mac.login = nil   // not known for a moment: nothing begins anew
        c.setOn(false)
        mac.pass(60)
        mac.login = "login-1"
        XCTAssertEqual(mac.stored?.insertCount, 1)
        XCTAssertEqual(mac.stored?.insertWorked, true)

        mac.crash()
        c = on(mac)
        XCTAssertEqual(mac.ours, [], "a start is not the switch")
        XCTAssertEqual(c.status, .iconStays)
        for e in [.appLaunched, .eventTapAdded, .wake, .unlock, .agentLaunched, .hiddenListChanged, .settingsClosed] as [ProtectionNoticeController.Event] {
            c.event(e)
            c.retryRestore()
            mac.pass(70)
        }
        XCTAssertEqual(mac.ours, [], "nor is an event, a check or a retry")
        XCTAssertEqual(mac.stored?.insertCount, 1)

        offAndOn(c, mac)
        XCTAssertEqual(mac.ours, [false])
        XCTAssertEqual(mac.stored?.insertCount, 2)
        mac.crash()
        c = on(mac)
        XCTAssertEqual(mac.stored?.insertCount, 2)
        offAndOn(c, mac)
        XCTAssertEqual(mac.stored?.insertCount, 3)
        offAndOn(c, mac)
        XCTAssertEqual(mac.ours, [])
        XCTAssertEqual(c.status, .iconStays)
    }

    func testOnAgainRightAfterWeTookOurEntryOutIsNoLoss() {
        let mac = NoticeMac()
        let c = on(mac)
        c.setOn(false)
        pass(mac) { mac.ours.isEmpty }
        mac.icon = true   // without our entry it shows
        c.setOn(true)     // the restore still waits for its late check
        mac.pass(60)
        XCTAssertEqual(mac.ours, [false])
        XCTAssertEqual(mac.stored?.insertCount, 2)
        XCTAssertEqual(c.status, .hidden(apps: 1))

        mac.tracked = NoticeMac.list(NoticeMac.others)
        mac.icon = true
        c.event(.unlock)
        mac.pass(60)
        XCTAssertEqual(mac.stored?.insertWorked, false, "this time it was not us")
    }

    func testAnEntryThatVanishesBeforeTheSecondHalfIsNoInsertThatWorked() {
        for later in [false, true] {
            let mac = NoticeMac()
            let c = on(mac, for: later ? 60 : 0)
            if later { mac.icon = true }   // the first time the pill leaves it there
            c.event(.unlock)
            // The first insert: its late check was asked (after the pill and the check at once). Later: the first half stands.
            pass(mac) { later ? mac.times("write [true]").count == 2 : mac.freshReads == 3 }
            mac.pass(0.4)
            mac.tracked = NoticeMac.list(NoticeMac.others)
            mac.icon = false
            mac.pass(60)
            XCTAssertEqual(mac.stored?.insertCount, 1)
            assertUsedUp(c, mac, "gone, but not by our flip, later \(later)")
        }
    }

    func testAFlipOfThePersonsEntryAndALossWhileOffDoNotMoveTheMark() {
        let used = NoticeMac()
        used.obeysFlip = false
        var c = on(used)
        c.setOn(false)
        used.pass(60)
        used.obeysFlip = true
        used.tracked = NoticeMac.list(withAgent(true))   // the person has an entry now
        c.setOn(true)
        used.pass(60)
        XCTAssertEqual(c.status, .hidden(apps: 1))
        XCTAssertEqual(used.stored?.insertWorked, false, "only a flip of ours counts")

        let mac = NoticeMac()
        c = on(mac)
        mac.afterWrite = { [unowned mac] n in if n == 3 { mac.tracked = NoticeMac.list(NoticeMac.others) } }
        c.setOn(false)
        mac.pass(60)
        c.retryRestore()
        mac.pass(60)
        XCTAssertEqual(c.status, .off)
        XCTAssertEqual(mac.stored?.insertWorked, true, "the switch was off")
    }

    // MARK: - A new app comes meanwhile

    private let newApp = NoticeMac.Entry(id: "com.example.d", allowed: true)

    func testANewAppInTheLateCheckDoesNotStopTheHiding() {
        let mac = NoticeMac()
        let c = on(mac, for: 5)
        XCTAssertEqual(mac.writes, 1)
        mac.tracked = NoticeMac.list(withAgent(true) + [newApp])
        mac.pass(60)
        XCTAssertEqual(c.status, .hidden(apps: 1))
        XCTAssertEqual(mac.ours, [false])
        XCTAssertEqual(mac.allowed["com.example.d"], [true])
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(mac.allowed, NoticeMac(NoticeMac.others + [newApp]).allowed)
    }

    func testANewAppBetweenTheTwoHalvesIsInTheBytesOfTheSecond() {
        let mac = NoticeMac(withAgent(false))
        var second: [Bool]?
        mac.afterWrite = { [unowned mac] n in
            if n == 1 { mac.tracked = NoticeMac.list(self.withAgent(true) + [self.newApp]) }
            if n == 2 { second = mac.allowed["com.example.d"] }
        }
        let c = on(mac)
        XCTAssertEqual(second, [true])
        XCTAssertEqual(mac.allowed, NoticeMac(withAgent(false) + [newApp]).allowed)
        XCTAssertEqual(c.status, .hidden(apps: 1))
    }

    func testANewKeyTwiceAKnownKeyAgainOrAResetWithANewOneStops() {
        let known = Entry(id: "com.example.b", allowed: true)
        for now in [NoticeMac.others + [newApp, newApp], NoticeMac.others + [known], resetEntries() + [newApp]] {
            let mac = NoticeMac()
            let list = NoticeMac.list(now + [Entry(id: agent, allowed: true)])
            mac.afterWrite = { [unowned mac] n in if n == 1 { mac.tracked = list } }
            let c = on(mac, for: 300)
            XCTAssertEqual(mac.writes, 1)
            XCTAssertEqual(mac.tracked, list)
            XCTAssertEqual(c.status, .listChanged(putBack: false))
        }
    }

    func testANewAppAfterTheWriteBackIsNoSecondLoss() {
        let mac = NoticeMac()
        let reset = NoticeMac.list(resetEntries() + [Entry(id: agent, allowed: true)])
        mac.afterWrite = { [unowned mac] n in
            mac.tracked = n == 1 ? reset : NoticeMac.list(NoticeMac.others + [self.newApp])
        }
        let c = on(mac, for: 300)
        XCTAssertEqual(mac.writes, 2)
        XCTAssertEqual(c.status, .listChanged(putBack: true))
        XCTAssertEqual(mac.allowed["com.example.d"], [true])
    }

    // MARK: - Off, quit, crash at every moment

    private var worlds: [[Entry]] { [NoticeMac.others, withAgent(true), withAgent(false), withAgent(true, false)] }

    func testSwitchingOffInEveryWaitPutsAllBackAndNothingComesLate() {
        for world in worlds {
            for t in stride(from: 0.0, through: 27, by: 0.45) {
                let mac = NoticeMac(world)
                let c = on(mac, for: t)
                c.setOn(false)
                mac.pass(60)
                XCTAssertEqual(mac.allowed, NoticeMac(world).allowed, "off at \(t)")
                XCTAssertEqual(mac.hiddenIDs, [], "off at \(t)")
                XCTAssertEqual(c.status, .off, "off at \(t)")
                XCTAssertEqual(mac.pending, 0, "off at \(t)")
                XCTAssertNotEqual(mac.stored?.needsRestore, true, "off at \(t)")
            }
        }
    }

    func testAfterACrashTheNextStartRestoresOrGoesOnWithTheFirstRecord() {
        for world in worlds {
            for t in stride(from: 0.0, through: 27, by: 0.45) {
                for goesOn in [false, true] {
                    let mac = NoticeMac(world)
                    _ = on(mac, for: t)
                    mac.crash()
                    let c = ProtectionNoticeController(system: mac.system())
                    c.start(on: goesOn)
                    mac.pass(60)
                    if goesOn {
                        XCTAssertEqual(c.status, .hidden(apps: 1), "crash at \(t)")
                        c.setOn(false)
                        mac.pass(60)
                    }
                    XCTAssertEqual(mac.allowed, NoticeMac(world).allowed, "crash at \(t)")
                    XCTAssertEqual(mac.hiddenIDs, [], "crash at \(t)")
                    XCTAssertEqual(c.status, .off, "crash at \(t)")
                }
            }
        }
    }

    func testAQuitShowsThePillAgainWithinTheLimitAndTheNextStartHidesIt() {
        let mac = NoticeMac()
        let c = on(mac)
        // The caller waits 1.5 s at most.
        c.quit { mac.quits += 1 }
        mac.pass(1.4)
        XCTAssertEqual(mac.hiddenIDs, [])
        mac.crash()   // the limit: the icon's entry stays, and so does the journal
        XCTAssertEqual(mac.quits, 0)
        XCTAssertEqual(mac.stored?.needsRestore, true)
        let next = on(mac)
        XCTAssertEqual(mac.hiddenIDs, ["com.example.one"], "shown by our own quit, not by the person")
        next.quit { mac.quits += 1 }
        mac.pass(60)
        XCTAssertEqual(mac.quits, 1)
        XCTAssertEqual(mac.allowed, NoticeMac().allowed)
        next.event(.unlock)
        XCTAssertEqual(mac.pending, 0)
    }

    func testAFailedRestoreKeepsTheJournalAndTryAgainWorks() {
        let mac = NoticeMac(withAgent(true))
        let c = on(mac)
        mac.setterWorks = false
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(c.status, .restoreFailed)
        XCTAssertEqual(mac.ours, [true], "the icon's half does not wait for the pill's")
        XCTAssertEqual(mac.stored?.added, ["com.example.one"])
        mac.setterWorks = true
        c.retryRestore()
        mac.pass(60)
        XCTAssertEqual(c.status, .off)
        XCTAssertTrue(mac.journal == nil)
    }

    func testARestoreDoesNotAskTheVersionGate() {
        let mac = NoticeMac(withAgent(true))
        let c = on(mac)
        mac.supported = false
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(mac.ours, [true])
        XCTAssertEqual(c.status, .off)
    }

    func testARestoreLeavesWhatThePersonOrMacOSChanged() throws {
        var j = ProtectionNoticeJournal()
        func plan(_ entries: [Entry]) throws -> ProtectionNoticeJournal.IconPlan { j.iconPlan(try ProtectionNoticeTracked(bytes: NoticeMac.list(entries))) }
        XCTAssertEqual(try plan(withAgent(false)), .nothing, "no record, no write")
        j.icon = .present([false])
        XCTAssertEqual(try plan(withAgent(true)), .nothing, "the person allowed it")
        j.flipping = true
        XCTAssertEqual(try plan(withAgent(true)), .set([false]), "a cut flip")
        XCTAssertEqual(try plan(withAgent(true, true)), .mismatch)
        XCTAssertEqual(try plan(NoticeMac.others), .mismatch)
        j.icon = .inserted
        XCTAssertEqual(try plan(withAgent(false)), .allowThenRemove)
        XCTAssertEqual(try plan(NoticeMac.others), .nothing)
        XCTAssertEqual(try plan(withAgent(false, false)), .mismatch)
        let changed: [String: Any] = ["menuItemLocations": [["bundle": ["_0": "com.example.z"]]]]
        XCTAssertEqual(try plan(NoticeMac.others + [Entry(id: agent, allowed: false, extra: changed)]), .allowAndLeave)
        XCTAssertEqual(try plan(NoticeMac.others + [Entry(id: agent, allowed: true, extra: changed)]), .nothing)
    }

    func testAJournalOfANewerVersionIsKeptAndNothingTouched() {
        for data in [Data(#"{"version":2,"added":["com.example.one"]}"#.utf8), Data("?".utf8)] {
            for start in [false, true] {
                let mac = NoticeMac()
                mac.journal = data
                let c = ProtectionNoticeController(system: mac.system())
                c.start(on: start)
                c.setOn(true)
                c.event(.unlock)
                mac.pass(60)
                XCTAssertEqual(c.status, .worksDifferently)
                c.setOn(false)

                c.quit { mac.quits += 1 }
                mac.pass(60)
                XCTAssertEqual(mac.quits, 1)
                XCTAssertEqual(mac.touches, 0)
                XCTAssertEqual(mac.journal, data)
            }
        }
    }

    func testOffWithoutAJournalDoesNothingAtAll() {
        let mac = NoticeMac()
        let c = ProtectionNoticeController(system: mac.system())
        c.start(on: false)
        for e in [.appLaunched, .eventTapAdded, .wake, .screensWake, .unlock, .agentLaunched, .hiddenListChanged, .settingsClosed] as [ProtectionNoticeController.Event] { c.event(e) }
        c.retryRestore()
        XCTAssertEqual(mac.pending, 0)
        mac.pass(600)
        XCTAssertEqual(mac.touches, 0)
        XCTAssertEqual(c.status, .off)
    }

    // MARK: - The journal

    func testTheJournalKnowsEachAppBeforeItsSetterCall() {
        let mac = NoticeMac(withAgent(false))
        mac.clients = ["com.example.one", "com.example.two"]
        mac.hidden = ["com.example.byhand"]
        var sizes: [Int] = []
        mac.onSave = { [unowned mac] in sizes.append(mac.stored?.added.count ?? -1) }
        let c = on(mac)
        XCTAssertEqual(mac.ops.prefix(4).map(\.what), ["journal", "set com.example.one true", "journal", "set com.example.two true"])
        XCTAssertEqual(Array(sizes.prefix(2)), [1, 2])
        XCTAssertEqual(sizes, sizes.sorted(), "it only grows")
        XCTAssertEqual(mac.stored?.icon, .present([false]))
        XCTAssertEqual(mac.stored?.added, ["com.example.one", "com.example.two"])
        mac.icon = true
        c.event(.unlock)
        mac.pass(60)
        XCTAssertEqual(mac.stored?.icon, .present([false]), "the first record stands")
    }

    func testWithoutASavedJournalNothingIsWritten() {
        let mac = NoticeMac()
        mac.journalSaves = false
        _ = on(mac, for: 300)
        XCTAssertEqual(mac.foreignWrites, [])
        mac.clients = ["com.example.byhand"]
        mac.hidden = ["com.example.byhand"]
        mac.icon = true
        _ = on(mac, for: 300)
        XCTAssertEqual(mac.foreignWrites, [], "nor the icon's half")
    }

    func testAnAppAnotherProsperHidIsNotOurs() {
        let mac = NoticeMac(withAgent(true))
        mac.hidden = ["com.example.one"]
        mac.icon = true
        let c = on(mac)
        XCTAssertEqual(mac.stored?.added, [])
        c.setOn(false)
        mac.pass(60)
        XCTAssertEqual(mac.hiddenIDs, ["com.example.one"])
    }

    // MARK: - The pill's half

    func testTheSettersTrueIsNotTrusted() {
        let mac = NoticeMac()
        mac.setterSaves = false
        let c = on(mac, for: 900)
        XCTAssertEqual(mac.times("set com.example.one true").count, 3)
        XCTAssertEqual(c.status, .accessMissing)
        XCTAssertEqual(mac.stored?.confirmed, [])
    }

    func testAnEarlierAppLostFromTheHiddenListStopsThePill() {
        let mac = NoticeMac()
        mac.hidden = ["com.example.byhand"]
        mac.freshAnswer = { key, _ in key == .hidden ? .value(["com.example.one"]) : nil }
        let c = on(mac)
        mac.clients.append("com.example.two")
        c.event(.appLaunched)
        mac.pass(60)
        XCTAssertEqual(mac.foreignWrites.filter { $0.hasPrefix("set") }, ["set com.example.one true"])
        XCTAssertEqual(c.status, .listChanged(putBack: false))
    }

    func testAnAppThePersonShowsAgainStaysShownUntilOffAndOn() {
        let mac = NoticeMac(withAgent(true))
        var c = on(mac)
        mac.hidden = nil
        c.event(.hiddenListChanged)
        mac.pass(60)
        XCTAssertEqual(mac.hiddenIDs, [])
        XCTAssertEqual(c.status, .shownAgain(apps: 1))
        c.quit {}
        mac.pass(60)
        c = on(mac)
        XCTAssertEqual(mac.hiddenIDs, [], "a quit is not off and on")
        c.setOn(false)
        mac.pass(60)
        c.setOn(true)
        mac.pass(60)
        XCTAssertEqual(mac.hiddenIDs, ["com.example.one"])
        XCTAssertEqual(c.status, .hidden(apps: 1))
    }

    // MARK: - System Settings, access, gate

    func testNoWriteWhileSystemSettingsIsOpen() {
        for t in stride(from: 0.0, through: 24, by: 0.45) {
            let mac = NoticeMac()
            let c = ProtectionNoticeController(system: mac.system())
            c.start(on: true)
            mac.pass(t)
            mac.settingsOpen = true
            let before = mac.foreignWrites.count
            mac.pass(90)
            XCTAssertEqual(mac.foreignWrites.count, before, "open at \(t)")
            mac.settingsOpen = false
            c.event(.settingsClosed)
            mac.pass(60)
            XCTAssertEqual(c.status, .hidden(apps: 1), "open at \(t)")
            mac.settingsOpen = true
            c.setOn(false)
            mac.pass(60)
            XCTAssertEqual(c.status, .paused, "open at \(t)")
            XCTAssertEqual(mac.ours, [false])
            mac.settingsOpen = false
            c.event(.settingsClosed)
            mac.pass(60)
            XCTAssertEqual(c.status, .off, "open at \(t)")
            XCTAssertEqual(mac.allowed, NoticeMac().allowed)
        }
    }

    func testTheContainerIsNotTouchedBeforeThePersonAllowsIt() {
        let mac = NoticeMac()
        mac.access = .none
        XCTAssertEqual(on(mac, for: 120).status, .accessMissing)
        XCTAssertEqual(mac.foreignWrites, [])
        XCTAssertEqual(mac.reads, 0)
        mac.access = .pillOnly
        XCTAssertEqual(on(mac, for: 120).status, .containerRefused)
        XCTAssertEqual(mac.hiddenIDs, ["com.example.one"])
        XCTAssertEqual(mac.reads, 0)
    }

    func testAnUnsupportedSystemIsLeftAlone() {
        let mac = NoticeMac()
        mac.supported = false
        XCTAssertEqual(on(mac, for: 120).status, .worksDifferently)
        XCTAssertEqual(mac.foreignWrites, [])
        let c = ProtectionNoticeController()   // the default system: reads nothing, writes nothing
        c.start(on: true)
        XCTAssertEqual(c.status, .worksDifferently)
        let inert = ProtectionNoticeSystem()
        XCTAssertFalse(inert.setHidden("com.example.one", true))
        XCTAssertFalse(inert.writeTracked(Data()))
        XCTAssertFalse(inert.saveJournal(nil))
        XCTAssertEqual([inert.readClients(), inert.readHidden(), inert.readTracked()].map(\.quietText), Array(repeating: "unreadable", count: 3))
    }

    // MARK: - The bar and the events

    func testAnUnknownBarIsNeverGone() {
        typealias Bar = ProtectionNoticeBarState
        XCTAssertEqual(Bar.judge(menuBarFound: false, agentFound: true, otherItems: 5, pill: false, icon: false), .unknown)
        XCTAssertEqual(Bar.judge(menuBarFound: true, agentFound: false, otherItems: 5, pill: false, icon: false), .unknown)
        XCTAssertEqual(Bar.judge(menuBarFound: true, agentFound: true, otherItems: 0, pill: false, icon: false), .unknown)
        XCTAssertEqual(Bar.judge(menuBarFound: true, agentFound: true, otherItems: 1, pill: false, icon: false), .none)
        XCTAssertEqual(Bar.judge(menuBarFound: true, agentFound: true, otherItems: 1, pill: true, icon: true), .pill)
        XCTAssertEqual(Bar.judge(menuBarFound: true, agentFound: true, otherItems: 1, pill: false, icon: true), .icon)
        let mac = NoticeMac()
        mac.barOverride = .unknown
        XCTAssertEqual(on(mac).status, .working)
    }

    func testGoneNeedsTwoReadsInARow() {
        let mac = NoticeMac()
        mac.hidden = ["com.example.one"]   // nothing to do for the pill
        let c = on(mac, for: 0.5)          // the first read says "none"
        mac.barOverride = .unknown
        mac.pass(0.4)
        XCTAssertEqual(c.status, .working)
        mac.pass(60)
        XCTAssertEqual(c.status, .working)
        mac.barOverride = nil
        c.event(.unlock)
        mac.pass(60)
        XCTAssertEqual(c.status, .hidden(apps: 1))
    }

    func testEventsAreJoinedAndAFlipRunsOnce() {
        let mac = NoticeMac()
        let c = on(mac, for: 0.5)
        for _ in 0..<60 {
            for e in [.wake, .screensWake, .unlock, .eventTapAdded, .appLaunched, .agentLaunched] as [ProtectionNoticeController.Event] { c.event(e) }
            mac.pass(0.25)
        }
        mac.pass(60)
        XCTAssertEqual(mac.foreignWrites, ["set com.example.one true", "write [true]", "write [false]"])
        let quiet = mac.pending
        XCTAssertEqual(quiet, 1, "only the slow check is left")
        for _ in 0..<5 { c.event(.unlock) }
        XCTAssertEqual(mac.pending, 2, "five events, one wait")
        mac.pass(1)
        XCTAssertEqual(mac.pending, 4, "then three checks")
    }

    func testAnAppThatShowsUpLateIsFound() {
        let mac = NoticeMac(withAgent(true))
        let c = on(mac)
        c.event(.eventTapAdded)
        mac.pass(10)
        mac.clients.append("com.example.two")   // the list can lag about 10 s
        mac.pass(4)
        XCTAssertEqual(mac.hiddenIDs, ["com.example.one", "com.example.two"])
        mac.pass(60)
        XCTAssertEqual(c.status, .hidden(apps: 2))
    }

    func testTheSlowCheckFindsAnIconThatCameBackAndRestsWhileLocked() {
        let mac = NoticeMac(withAgent(true))
        let c = on(mac)
        mac.icon = true
        mac.pass(120)
        XCTAssertFalse(mac.icon)
        c.event(.locked)
        c.event(.screensSleep)
        XCTAssertEqual(mac.pending, 0)
        c.event(.screensWake)
        mac.pass(30)
        XCTAssertEqual(mac.pending, 0, "still locked")
        c.event(.unlock)
        mac.pass(30)
        XCTAssertEqual(mac.pending, 1)
    }

    func testNothingInUseIsNothingToHide() {
        let mac = NoticeMac()
        mac.clients = []
        XCTAssertEqual(on(mac).status, .nothingToHide)
        XCTAssertEqual(mac.foreignWrites, [])
    }

    // MARK: - Private

    func testNoAppIdComesOutInAnyText() throws {
        let id = "com.example.secretname"
        let mac = NoticeMac(NoticeMac.others + [Entry(id: id, allowed: false)])
        mac.clients = [id]
        let c = ProtectionNoticeController(system: mac.system())
        var texts: [String] = []
        func take(_ v: Any) {
            texts += [String(describing: v), String(reflecting: v)]
            var dumped = ""
            dump(v, to: &dumped)
            texts.append(dumped)
        }
        c.onStatus = { take($0) }
        c.start(on: true)
        mac.pass(60)
        take(try XCTUnwrap(mac.stored))
        take(ProtectionNoticeJournal.read(mac.journal))
        take(try ProtectionNoticeTracked(.value(try XCTUnwrap(mac.tracked))))
        take(ProtectionNoticeRead.value([id]))
        for bad in [id, [id: id]] as [Any] {
            XCTAssertThrowsError(try ProtectionNoticeTracked(.value(bad))) { take($0); texts.append($0.localizedDescription) }
            XCTAssertThrowsError(try ProtectionNoticeLists.hidden(.value(bad))) { take($0) }
            XCTAssertThrowsError(try ProtectionNoticeLists.clients(.value(NoticeMac.data(["clients": [bad]])))) { take($0) }
        }
        XCTAssertGreaterThan(texts.count, 20)
        XCTAssertEqual(texts.filter { $0.contains("secretname") }.count, 0)
        XCTAssertTrue(try XCTUnwrap(mac.stored).added.contains(id), "it was really in there")
    }

    func testTheSourceLogsNothingStartsNothingAndKeepsNoTask() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for name in ["Model", "Controller"] {
            let text = try String(contentsOf: root.appendingPathComponent("Sources/ProsperApp/ProtectionNotice/ProtectionNotice\(name).swift"), encoding: .utf8)
            for word in ["Logger", "os_log", "NSLog", "print(", "TraceLog", "Task {", "Task(", "Task.", "sleep(", "Timer(", "asyncAfter", "dlopen", "CFPreferences", "Process("] {
                XCTAssertFalse(text.contains(word), "\(name) has \(word)")
            }
        }
    }

    func testTheTwoKeysStayOnThisMacAndOutOfSettingsSet() {
        let d = Preferences.defaults, keys = ["protectionNoticeHidden", "protectionNoticeJournal"]
        let saved = keys.map { d.object(forKey: $0) }
        defer { for (k, v) in zip(keys, saved) { d.set(v, forKey: k) } }
        for k in keys { d.removeObject(forKey: k) }
        XCTAssertFalse(Preferences.protectionNoticeHidden, "off by default")
        XCTAssertTrue(Preferences.protectionNoticeJournal == nil)
        Preferences.protectionNoticeHidden = true
        Preferences.protectionNoticeJournal = Data([1])
        XCTAssertTrue(d.bool(forKey: "protectionNoticeHidden"))
        XCTAssertEqual(d.data(forKey: "protectionNoticeJournal"), Data([1]))
        Preferences.protectionNoticeJournal = nil
        XCTAssertTrue(d.object(forKey: "protectionNoticeJournal") == nil)
        for k in keys {
            XCTAssertFalse(SyncedKeys.isSynced(k))
            XCTAssertFalse(k.hasPrefix("shortcut.") || k.hasPrefix("ext."))
            XCTAssertFalse(ControlSettings.all().contains { $0.key == k })
        }
    }
}

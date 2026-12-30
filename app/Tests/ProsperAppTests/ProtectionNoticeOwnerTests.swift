import AppKit
import Combine
import ProsperClipboard
import XCTest
@testable import ProsperApp

/// A Mac with time by hand and notification centres of its own (#3338).
@MainActor
private final class OwnerMac {
    static let agent = "com.apple.accessibility.AXVisualSupportAgent"
    static func plist(_ v: Any) -> Data { try! PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0) }
    static func entry(_ id: String, _ allowed: Bool) -> [Any] {
        let key: [String: Any] = ["bundle": ["_0": id]]
        return [key, ["isAllowed": allowed, "location": key, "menuItemLocations": [key]] as [String: Any]]
    }

    var on = false
    var allowed = true
    var supported = true
    var settingsOpen = false
    var prepareAnswers = true
    var access = ProtectionNoticeAccess.all
    var hidden: [String] = []
    var icon = false
    var tracked = OwnerMac.plist(entry("com.example.a", true) + entry("com.example.b", false))
    var journal: Data?
    var screen = ScreenGate()

    var now: TimeInterval = 0
    /// Every look at or change of the two settings; the container's apart.
    var touches = 0, container = 0, prepares = 0, barReads = 0, timers = 0
    private var waits: [(at: TimeInterval, id: Int, run: @MainActor () -> Void)] = []
    var pending: Int { waits.count }

    let workspace = NotificationCenter(), distributed = NotificationCenter()
    var darwin: [String: @MainActor () -> Void] = [:]

    var ours: Bool? {
        let flat = (try? PropertyListSerialization.propertyList(from: tracked, format: nil)) as? [Any] ?? []
        for (k, v) in zip(flat, flat.dropFirst()) {
            if ((k as? [String: Any])?["bundle"] as? [String: Any])?["_0"] as? String == Self.agent { return (v as? [String: Any])?["isAllowed"] as? Bool }
        }
        return nil
    }
    var stored: ProtectionNoticeJournal? {
        if case .journal(let j) = ProtectionNoticeJournal.read(journal) { return j }
        return nil
    }

    private func after(_ s: TimeInterval, _ run: @escaping @MainActor () -> Void) -> any Cancellable {
        timers += 1
        let id = timers
        waits.append((now + s, id, run))
        return AnyCancellable { self.drop { $0 == id } }
    }
    /// The old list is let go only after the new one stands: a dropped wait can end a controller, which drops its own.
    private func drop(_ gone: (Int) -> Bool) {
        let old = waits
        withExtendedLifetime(old) { waits = old.filter { !gone($0.id) } }
    }
    func pass(_ seconds: TimeInterval) {
        let end = now + seconds
        while let next = waits.filter({ $0.at <= end }).min(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            drop { $0 == next.id }
            now = max(now, next.at)
            next.run()
        }
        now = end
    }

    func system() -> ProtectionNoticeSystem {
        var s = ProtectionNoticeSystem()
        s.supported = { self.supported }
        s.allowed = { self.allowed }
        s.allow = { self.allowed = true }
        s.access = { self.access }
        s.prepare = { done in
            self.prepares += 1
            self.touches += 1; self.container += 1
            return self.prepareAnswers ? self.after(0.1, done) : AnyCancellable {}
        }
        s.settingsOpen = { self.settingsOpen }
        s.login = { "login-1" }
        s.readClients = { self.touches += 1; return .value(Self.plist(["clients": [["client": ["identityKey": "bundle:com.example.one"]]]])) }
        s.readHidden = { self.touches += 1; return .value(self.hidden) }
        s.setHidden = { id, on in
            self.touches += 1
            self.hidden.removeAll { $0 == id }
            if on { self.hidden.append(id); self.icon = true }
            return true
        }
        s.readTracked = { self.touches += 1; self.container += 1; return .value(self.tracked) }
        s.writeTracked = { data in
            self.touches += 1; self.container += 1
            let was = self.ours
            self.tracked = data
            if was == true, self.ours == false { self.icon = false }
            return true
        }
        s.freshRead = { key, then in
            self.touches += 1
            if key == .tracked { self.container += 1 }
            return self.after(0.1) { then(key == .hidden ? .value(self.hidden) : .value(self.tracked)) }
        }
        s.barItem = { self.barReads += 1; return self.hidden.isEmpty ? .pill : self.icon ? .icon : .none }
        s.loadJournal = { self.journal }
        s.saveJournal = { self.journal = $0; return true }
        s.after = { self.after($0, $1) }
        return s
    }

    func notices() -> ProtectionNoticeNotices {
        ProtectionNoticeNotices(workspace: workspace, distributed: distributed,
                                darwin: { name, hear in
                                    self.darwin[name] = hear
                                    return AnyCancellable { self.darwin[name] = nil }
                                },
                                program: { $0.userInfo?["id"] as? String }, screenNow: { self.screen })
    }

    /// The owner as Prosper makes it, with its own word on whether it is wanted.
    func asShipped() -> ProtectionNotice {
        ProtectionNotice(system: system(), notices: notices(), clock: { self.now }, runLoop: { self.pass($0) })
    }
    /// A new Prosper on this Mac.
    func owner() -> ProtectionNotice {
        drop { _ in true }
        return ProtectionNotice(system: system(), notices: notices(), wanted: { self.on }, clock: { self.now }, runLoop: { self.pass($0) })
    }
    func launched(extensionLive: Bool = true) -> ProtectionNotice {
        let o = owner()
        o.reconcile(extensionLive: extensionLive)
        return o
    }
    /// Launched with the switch on, and both are hidden.
    func hiding() -> ProtectionNotice {
        on = true
        let o = launched()
        pass(60)
        XCTAssertEqual(o.status, .hidden(apps: 1))
        XCTAssertEqual(ours, false)
        XCTAssertEqual(hidden, ["com.example.one"])
        return o
    }
    func post(_ name: Notification.Name, id: String? = nil) {
        for c in [workspace, distributed] { c.post(name: name, object: nil, userInfo: id.map { ["id": $0] }) }
    }
}

@MainActor
final class ProtectionNoticeOwnerTests: XCTestCase {
    private func assertNothingInstalled(_ mac: OwnerMac, line: UInt = #line) {
        XCTAssertEqual(mac.darwin.count, 0, line: line)
        XCTAssertEqual(mac.pending, 0, line: line)
        let before = (mac.touches, mac.barReads, mac.timers)
        mac.post(NSWorkspace.didWakeNotification)
        mac.post(NSWorkspace.didLaunchApplicationNotification, id: "com.example.two")
        mac.pass(300)
        XCTAssertTrue(before == (mac.touches, mac.barReads, mac.timers), line: line)
    }

    func testWithTheSwitchOffAndNoJournalNothingIsInstalled() {
        let mac = OwnerMac()
        let o = mac.launched()
        XCTAssertEqual(o.status, .off)
        XCTAssertFalse(o.leftBehind)
        XCTAssertEqual(mac.touches, 0)
        XCTAssertEqual(mac.timers, 0)
        assertNothingInstalled(mac)
    }

    /// Until #3339 no screen names the hidden apps, and any program of this user can write both keys.
    func testTheStoredKeysAloneTurnNothingOn() {
        let d = Preferences.defaults, keys = ["protectionNoticeHidden", "protectionNoticeAllowed"], saved = keys.map { d.object(forKey: $0) }
        defer { for (key, was) in zip(keys, saved) { d.set(was, forKey: key) } }
        keys.forEach { d.set(true, forKey: $0) }
        let mac = OwnerMac(), o = mac.asShipped()
        o.reconcile(extensionLive: true)
        o.switchChanged()
        mac.pass(60)
        XCTAssertEqual(o.status, .off)
        XCTAssertEqual(mac.touches, 0)
        XCTAssertEqual(mac.prepares, 0)
        XCTAssertNil(mac.journal)
        assertNothingInstalled(mac)
    }

    func testAnUnsupportedMacIsLeftAlone() {
        let mac = OwnerMac()
        mac.on = true
        mac.supported = false
        XCTAssertEqual(mac.launched().status, .worksDifferently)
        XCTAssertEqual(mac.touches, 0)
        assertNothingInstalled(mac)
    }

    func testNothingIsTouchedBeforeThePersonAllowsItWhateverHappens() {
        let mac = OwnerMac()
        mac.on = true
        mac.allowed = false
        let o = mac.launched()
        XCTAssertEqual(o.status, .accessMissing)
        o.reconcile(extensionLive: false)
        o.reconcile(extensionLive: true)
        assertNothingInstalled(mac)
        o.quit(personQuit: true)
        // A journal cannot be there then, but if it is: still nothing.
        mac.journal = try? JSONEncoder().encode(ProtectionNoticeJournal(added: ["com.example.one"], icon: .inserted))
        for on in [true, false] {
            mac.on = on
            let p = mac.launched()
            XCTAssertEqual(p.status, on ? .accessMissing : .restoreFailed)
            assertNothingInstalled(mac)
            p.quit(personQuit: true)
        }
        XCTAssertEqual(mac.touches, 0)
        XCTAssertEqual(mac.container, 0)
    }

    func testThePressOnAllowStartsIt() {
        let mac = OwnerMac()
        mac.on = true
        mac.allowed = false
        let o = mac.launched()
        o.allow()
        XCTAssertEqual(mac.prepares, 1)
        XCTAssertEqual(mac.barReads, 0, "the first look comes before all else")
        mac.pass(60)
        XCTAssertEqual(o.status, .hidden(apps: 1))
        XCTAssertTrue(o.leftBehind)
    }

    func testAfterARefusalOnlyThePressLooksAgain() {
        let mac = OwnerMac()
        mac.on = true
        mac.access = .none
        let o = mac.launched()
        mac.pass(200)
        XCTAssertEqual(o.status, .accessMissing)
        XCTAssertEqual(mac.prepares, 1)
        mac.access = .all
        o.allow()
        mac.pass(60)
        XCTAssertEqual(mac.prepares, 2)
        XCTAssertEqual(o.status, .hidden(apps: 1))
    }

    func testTheSwitchOffPutsAllBackAndTakesEverythingDown() {
        let mac = OwnerMac()
        let o = mac.hiding()
        XCTAssertEqual(mac.darwin.count, 2)
        mac.on = false
        o.switchChanged()
        mac.pass(60)
        XCTAssertEqual(o.status, .off)
        XCTAssertEqual(mac.hidden, [])
        XCTAssertNil(mac.ours)
        XCTAssertFalse(o.leftBehind)
        assertNothingInstalled(mac)
    }

    func testTheExtensionOffIsTheSwitchOff() {
        let mac = OwnerMac()
        let o = mac.hiding()
        o.reconcile(extensionLive: false)
        mac.pass(60)
        XCTAssertEqual(mac.hidden, [])
        XCTAssertNil(mac.ours)
        assertNothingInstalled(mac)
        o.reconcile(extensionLive: true)
        mac.pass(60)
        XCTAssertEqual(o.status, .hidden(apps: 1), "on again")
        XCTAssertEqual(mac.stored?.insertCount, 2)
    }

    func testTheSwitchOffDuringTheFirstLookStartsNothing() {
        let mac = OwnerMac()
        mac.on = true
        let o = mac.launched()
        mac.on = false
        o.switchChanged()
        mac.pass(1)
        XCTAssertEqual(o.status, .off)
        XCTAssertEqual(mac.hidden, [])
        assertNothingInstalled(mac)
    }

    func testALeftoverJournalWithTheSwitchOffIsPutBackAtStart() {
        let mac = OwnerMac()
        _ = mac.hiding()
        mac.on = false
        let o = mac.launched()   // the one before was killed
        XCTAssertTrue(o.leftBehind)
        mac.pass(60)
        XCTAssertEqual(o.status, .off)
        XCTAssertEqual(mac.hidden, [])
        XCTAssertNil(mac.ours)
        XCTAssertFalse(o.leftBehind)
        assertNothingInstalled(mac)
    }

    func testARestoreDoesNotAskTheGate() {
        let mac = OwnerMac()
        _ = mac.hiding()
        mac.on = false
        mac.supported = false
        let o = mac.launched()
        mac.pass(60)
        XCTAssertEqual(o.status, .off)
        XCTAssertEqual(mac.hidden, [])
        XCTAssertNil(mac.ours)
    }

    func testAJournalOfANewerProsperShowsTheSectionAndIsLeftAlone() {
        let mac = OwnerMac()
        mac.journal = Data(#"{"version":99}"#.utf8)
        let o = mac.launched()
        XCTAssertTrue(o.leftBehind)
        XCTAssertEqual(mac.touches, 0)
        assertNothingInstalled(mac)
    }

    // MARK: - Notices

    func testEachNoticeBecomesItsEvent() {
        let mac = OwnerMac()
        var heard: [ProtectionNoticeController.Event] = []
        let all = mac.notices().listen { heard.append($0) }
        func take(_ run: () -> Void) -> [ProtectionNoticeController.Event] { heard = []; run(); return heard }
        XCTAssertEqual(mac.darwin.keys.sorted(), ["com.apple.accessibility.api-usage.live-activity-hidden-clients.changed", "com.apple.coregraphics.eventTapAdded"])
        XCTAssertEqual(take { mac.darwin["com.apple.coregraphics.eventTapAdded"]?() }, [.eventTapAdded])
        XCTAssertEqual(take { mac.darwin["com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"]?() }, [.hiddenListChanged])
        let launch = NSWorkspace.didLaunchApplicationNotification, end = NSWorkspace.didTerminateApplicationNotification
        XCTAssertEqual(take { mac.post(launch, id: "com.example.two") }, [.appLaunched])
        XCTAssertEqual(take { mac.post(launch) }, [.appLaunched])
        XCTAssertEqual(take { mac.post(launch, id: OwnerMac.agent) }, [.agentLaunched])
        XCTAssertEqual(take { mac.post(launch, id: "com.apple.MenuBarAgent") }, [.agentLaunched])
        XCTAssertEqual(take { mac.post(end, id: "com.example.two") }, [])
        XCTAssertEqual(take { mac.post(end, id: "com.apple.systempreferences") }, [.settingsClosed])
        XCTAssertEqual(take { mac.post(NSWorkspace.didWakeNotification) }, [.wake])
        XCTAssertEqual(take { mac.post(NSWorkspace.screensDidSleepNotification) }, [.screensSleep])
        XCTAssertEqual(take { mac.post(NSWorkspace.screensDidWakeNotification) }, [.screensWake])
        XCTAssertEqual(take { mac.distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil) }, [.locked])
        XCTAssertEqual(take { mac.distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil) }, [.unlock])
        for c in all { c.cancel() }
        XCTAssertEqual(take { mac.post(NSWorkspace.didWakeNotification); mac.post(launch) }, [])
        XCTAssertEqual(mac.darwin.count, 0)
    }

    func testANoticeBringsTheHidingBack() {
        let mac = OwnerMac()
        let o = mac.hiding()
        mac.icon = true   // a wake shows it again
        mac.post(NSWorkspace.didWakeNotification)
        mac.pass(30)
        XCTAssertFalse(mac.icon)
        XCTAssertEqual(o.status, .hidden(apps: 1))
    }

    func testAMacThatIsLockedAtTheStartRests() {
        let mac = OwnerMac()
        mac.on = true
        mac.screen = ScreenGate(screenLocked: true)
        let o = mac.launched()
        mac.pass(60)
        let reads = mac.barReads
        mac.pass(600)
        XCTAssertEqual(mac.barReads, reads)
        mac.post(Notification.Name("com.apple.screenIsUnlocked"))
        mac.pass(5)
        XCTAssertGreaterThan(mac.barReads, reads)
        withExtendedLifetime(o) {}
    }

    func testNothingIsWrittenWhileSystemSettingsIsOpenAndItGoesOnWhenItCloses() {
        let mac = OwnerMac()
        mac.on = true
        mac.settingsOpen = true
        let o = mac.launched()
        mac.pass(30)
        XCTAssertEqual(o.status, .paused)
        XCTAssertEqual(mac.hidden, [])
        mac.settingsOpen = false
        mac.post(NSWorkspace.didTerminateApplicationNotification, id: "com.apple.systempreferences")
        mac.pass(60)
        XCTAssertEqual(o.status, .hidden(apps: 1))
        // The same for a restore.
        mac.settingsOpen = true
        mac.on = false
        o.switchChanged()
        mac.pass(30)
        XCTAssertEqual(o.status, .paused)
        XCTAssertEqual(mac.hidden, ["com.example.one"])
        mac.settingsOpen = false
        mac.post(NSWorkspace.didTerminateApplicationNotification, id: "com.apple.systempreferences")
        mac.pass(60)
        XCTAssertEqual(o.status, .off)
        XCTAssertEqual(mac.hidden, [])
        assertNothingInstalled(mac)
    }

    // MARK: - Quit

    func testThePersonsQuitPutsThePillBackWithinTheLimit() {
        let mac = OwnerMac()
        let o = mac.hiding()
        let start = mac.now
        o.quit(personQuit: true)
        XCTAssertEqual(mac.hidden, [])
        XCTAssertLessThanOrEqual(mac.now - start, 1.5 + 0.001)
        XCTAssertNotNil(mac.stored?.icon, "the icon needs longer: the journal stays for it")
        XCTAssertEqual(mac.darwin.count, 0)
        o.switchChanged(); o.allow(); o.quit(personQuit: true)   // nothing after the end
        XCTAssertEqual(mac.darwin.count, 0)
    }

    func testAnUpdateLeavesAllAndTheNextProsperGoesOnWithoutAnInsert() throws {
        let mac = OwnerMac()
        let o = mac.hiding()
        let count = try XCTUnwrap(mac.stored).insertCount, start = mac.now, touches = mac.touches
        XCTAssertEqual(count, 1)
        o.quit(personQuit: false)
        XCTAssertEqual(mac.now, start, "no wait")
        XCTAssertEqual(mac.touches, touches)
        XCTAssertEqual(mac.hidden, ["com.example.one"])
        XCTAssertEqual(mac.ours, false)
        XCTAssertEqual(mac.darwin.count, 0)

        let next = mac.launched()
        mac.pass(120)
        XCTAssertEqual(next.status, .hidden(apps: 1))
        XCTAssertFalse(mac.icon)
        XCTAssertEqual(mac.stored?.insertCount, count)
        mac.icon = true   // and when macOS shows it again after the update, our entry is enough
        mac.post(NSWorkspace.didWakeNotification)
        mac.pass(30)
        XCTAssertFalse(mac.icon)
        XCTAssertEqual(mac.stored?.insertCount, count)
    }

    func testAQuitWithNothingToPutBackOrDuringTheFirstLookDoesNotWait() {
        let mac = OwnerMac()
        mac.launched().quit(personQuit: true)
        XCTAssertEqual(mac.now, 0)
        mac.on = true
        mac.prepareAnswers = false
        let o = mac.launched()
        o.quit(personQuit: true)
        XCTAssertEqual(mac.now, 0)
        XCTAssertEqual(mac.hidden, [])
    }

    /// A cancelled quit never reaches the owner: only the certain end calls it, before the extensions let go.
    func testOnlyTheCertainEndOfTheAppQuitsTheOwner() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/ProsperApp/AppDelegate.swift"), encoding: .utf8)
        let parts = text.components(separatedBy: "ProtectionNotice.shared.quit(personQuit: Self.personQuit)")
        XCTAssertEqual(parts.count, 2)
        let before = try XCTUnwrap(parts.first), after = try XCTUnwrap(parts.last)
        let inside = try XCTUnwrap(before.range(of: "    func ", options: .backwards))
        XCTAssertTrue(before[inside.lowerBound...].hasPrefix("    func applicationWillTerminate("))
        let loop = try XCTUnwrap(after.range(of: "resetResources(extensionID: record.id")), next = try XCTUnwrap(after.range(of: "\n    }\n"))
        XCTAssertLessThan(loop.lowerBound, next.lowerBound)
    }

    func testTheSharedOwnerIsInertInTests() {
        let was = MenuBarManager.shared.menubarExtLive
        defer { ProtectionNotice.shared.reconcile(extensionLive: was) }
        ProtectionNotice.shared.reconcile(extensionLive: false)
        XCTAssertEqual(ProtectionNotice.shared.status, .off)
        XCTAssertFalse(ProtectionNotice.shared.leftBehind)
    }

    /// The hook of the extension, read in the source: the manager builds real menu bar items.
    func testTheMenuBarManagerTellsTheOwner() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/ProsperApp/MenuBarManager.swift"), encoding: .utf8)
        XCTAssertTrue(text.contains("    func reconcile() {\n        ProtectionNotice.shared.reconcile(extensionLive: menubarExtLive)"))
    }
}

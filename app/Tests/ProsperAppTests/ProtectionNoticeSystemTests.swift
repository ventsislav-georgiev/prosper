import Combine
import XCTest
@testable import ProsperApp

/// Settings in a dictionary, a child that is a closure (#3338): nothing here reaches macOS.
@MainActor
private final class FakeCalls {
    static let access = "com.apple.universalaccess"
    static let container = ProtectionNoticePrefs.Item.tracked.domain

    var version = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 1)
    var home = "/Users/example"
    var symbols: Set<String> = ["_AXAPIUsageSetLiveActivityHiddenForClient", "_AXAPIUsageLiveActivityHiddenForClient"]
    var domains: [String: [String: Any]] = [access: ["other": 1], container: ["other": 1]]
    var refused: Set<String> = []
    var allowed = true
    var journal: Data?
    /// What a new process sees; nil = the same as here.
    var fresh: ((ProtectionNoticeSystem.Key) -> Data?)?
    var childAnswers = true
    var touched: [String] = []
    var children: [String] = []
    var ended = 0

    var prefs: ProtectionNoticePrefs {
        ProtectionNoticePrefs(
            synchronize: { self.touched.append($0); return !self.refused.contains($0) },
            value: { self.touched.append($1); return self.domains[$1]?[$0] },
            hasKeys: { self.touched.append($0); return self.domains[$0]?.isEmpty == false },
            set: { self.touched.append($2); self.domains[$2, default: [:]][$0] = $1 })
    }

    func calls() -> ProtectionNoticeCalls {
        ProtectionNoticeCalls(
            version: { self.version }, home: { self.home }, account: { "example" },
            symbol: { name in
                guard self.symbols.contains(name) else { return nil }
                let setter: @convention(c) (CFString, Bool) -> Bool = { _, _ in true }   // says yes and saves nothing
                return unsafeBitCast(setter, to: UnsafeMutableRawPointer.self)
            },
            prefs: prefs,
            child: { arguments, done in
                self.children.append(arguments.last ?? "")
                guard self.childAnswers else { return AnyCancellable { self.ended += 1 } }
                let ask = ProtectionNoticeChild.ask(arguments)
                if case .read(let key) = ask, let fresh = self.fresh { done(fresh(key)) } else {
                    done(ProtectionNoticeChild.answer(ask, me: "/a", parent: "/a", allowed: { self.allowed }, read: { self.prefs.read($0.item) }).data)
                }
                return AnyCancellable { self.ended += 1 }
            },
            allowed: { self.allowed }, allow: { self.allowed = true }, settingsOpen: { false },
            boot: { "BOOT" }, session: { 100_003 }, bar: { .unknown },
            loadJournal: { self.journal }, saveJournal: { self.journal = $0; return true })
    }
}

@MainActor
final class ProtectionNoticeSystemTests: XCTestCase {
    private typealias System = ProtectionNoticeSystem
    private typealias Child = ProtectionNoticeChild

    private func text(_ r: ProtectionNoticeRead) -> String { r.quietText }
    private func spin(_ seconds: TimeInterval = 5, until: () -> Bool) {
        let end = Date(timeIntervalSinceNow: seconds)
        while !until(), Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
    }
    private func prepared(_ fake: FakeCalls) -> System {
        let s = System(calls: fake.calls())
        var done = false
        let c = s.prepare { done = true }
        spin { done }
        XCTAssertTrue(done)
        c.cancel()
        return s
    }

    func testUnderXCTestTheLiveSystemDoesNothing() {
        let s = System.live()
        XCTAssertFalse(s.supported())
        XCTAssertFalse(s.allowed())
        XCTAssertEqual(s.access(), .none)
        XCTAssertTrue(s.settingsOpen())
        XCTAssertNil(s.login())
        XCTAssertEqual([s.readClients(), s.readHidden(), s.readTracked()].map(text), Array(repeating: "unreadable", count: 3))
        XCTAssertFalse(s.setHidden("com.example.one", true))
        XCTAssertFalse(s.writeTracked(Data()))
        XCTAssertFalse(s.saveJournal(Data()))
        XCTAssertEqual(s.barItem(), .unknown)
    }

    // MARK: - The gate

    func testTheGateIsFrom27_3ToTheHighestTestedMajor() {
        let fake = FakeCalls()
        let s = System(calls: fake.calls())
        for (major, minor, good) in [(26, 9, false), (27, 0, false), (27, 2, false), (27, 3, true), (27, 9, true), (28, 0, false), (28, 3, false)] {
            fake.version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
            XCTAssertEqual(s.supported(), good, "\(major).\(minor)")
        }
    }

    func testAMissingSymbolOrAnotherHomeFolderIsNotSupported() {
        let fake = FakeCalls()
        let s = System(calls: fake.calls())
        XCTAssertTrue(s.supported())
        let all = fake.symbols
        for name in all {
            fake.symbols = all.subtracting([name])
            XCTAssertFalse(s.supported(), name)
        }
        fake.symbols = all
        fake.home = "/Users/another"
        XCTAssertFalse(s.supported())
    }

    func testWhatARestoreNeedsWorksWithoutTheGate() {
        let fake = FakeCalls()
        fake.version = OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)
        fake.domains[FakeCalls.container]?["trackedApplications"] = Data([1])
        let s = prepared(fake)
        XCTAssertFalse(s.supported())
        XCTAssertEqual(s.access(), .all)
        XCTAssertEqual(text(s.readTracked()), "value")
        XCTAssertTrue(s.setHidden("com.example.one", false))
        XCTAssertTrue(s.writeTracked(Data([2])))
        XCTAssertEqual(fake.domains[FakeCalls.container]?["trackedApplications"] as? Data, Data([2]))
    }

    // MARK: - Reads

    func testNoKeysAtAllIsUnreadableAndAMissingKeyIsMissing() {
        let fake = FakeCalls(), prefs = fake.prefs
        for item in ProtectionNoticePrefs.Item.allCases {
            fake.domains[item.domain] = ["other": 1]
            XCTAssertEqual(text(prefs.read(item)), "missing")
            fake.domains[item.domain] = [item.key: Data([1])]
            XCTAssertEqual(text(prefs.read(item)), "value")
            fake.domains[item.domain] = [:]
            XCTAssertEqual(text(prefs.read(item)), "unreadable")
            fake.domains[item.domain] = [item.key: Data([1])]
            fake.refused = [item.domain]
            XCTAssertEqual(text(prefs.read(item)), "unreadable")
            fake.refused = []
        }
        XCTAssertEqual(ProtectionNoticePrefs.Item.allCases.map(\.key), ["DisplayInUseState", "APIUsageLiveActivityHiddenClients", "trackedApplications"])
    }

    func testAccessIsWhatTheFirstLookSaw() {
        for (refused, access) in [([], .all), ([FakeCalls.container], .pillOnly), ([FakeCalls.access], .none)] as [([String], ProtectionNoticeAccess)] {
            let fake = FakeCalls()
            fake.refused = Set(refused)
            XCTAssertEqual(System(calls: fake.calls()).access(), .none, "before the look")
            XCTAssertEqual(prepared(fake).access(), access)
        }
    }

    /// An unanswered question must not come again on the main thread.
    func testWithoutAccessTheContainerIsLeftAloneAfterTheFirstLook() {
        let fake = FakeCalls()
        fake.fresh = { $0 == .tracked ? nil : FakeCalls.missing }
        let s = prepared(fake)
        fake.touched = []; fake.children = []
        XCTAssertEqual(s.access(), .pillOnly)
        XCTAssertEqual(text(s.readTracked()), "unreadable")
        XCTAssertFalse(s.writeTracked(Data([1])))
        var got = ""
        let c = s.freshRead(.tracked) { got = $0.quietText }
        XCTAssertEqual(got, "")
        spin { !got.isEmpty }
        c.cancel()
        XCTAssertEqual(got, "unreadable")
        XCTAssertFalse(fake.touched.contains(FakeCalls.container))
        XCTAssertEqual(fake.children, [])
    }

    func testBeforeThePersonAllowsItNothingIsTouched() {
        let fake = FakeCalls()
        fake.allowed = false
        let s = prepared(fake)
        _ = [s.readTracked(), s.readHidden(), s.readClients()]
        XCTAssertFalse(s.writeTracked(Data()))
        XCTAssertFalse(s.setHidden("com.example.one", true))
        XCTAssertEqual(s.access(), .none)
        var answers = 0
        let cs = [s.freshRead(.tracked) { _ in answers += 1 }, s.freshRead(.hidden) { _ in answers += 1 }]
        spin { answers == 2 }
        cs.forEach { $0.cancel() }
        XCTAssertEqual(answers, 2)
        XCTAssertEqual(fake.touched, [])
        XCTAssertEqual(fake.children, [])
    }

    func testAPermissionTakenBackStopsEveryReadAtOnce() {
        let fake = FakeCalls()
        let s = prepared(fake)
        XCTAssertEqual(s.access(), .all)
        fake.allowed = false
        fake.touched = []
        _ = [s.readTracked(), s.readHidden(), s.readClients()]
        XCTAssertFalse(s.writeTracked(Data()))
        XCTAssertEqual(s.access(), .none)
        XCTAssertEqual(fake.touched, [])
    }

    /// Read in the source: the child is another process and reads the permission right after the press.
    func testAllowIsSavedBeforeTheChildCanAsk() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/ProsperApp/ProtectionNotice/ProtectionNoticeSystem.swift"), encoding: .utf8)
        let after = try XCTUnwrap(text.components(separatedBy: "Preferences.protectionNoticeAllowed = true\n").last)
        XCTAssertTrue(after.trimmingCharacters(in: .whitespaces).hasPrefix("_ = Preferences.defaults.synchronize()"))
    }

    func testTheFirstLookDroppedMidwayGivesNoAnswer() {
        let fake = FakeCalls()
        fake.childAnswers = false
        let s = System(calls: fake.calls())
        var done = false
        s.prepare { done = true }.cancel()
        XCTAssertEqual(fake.ended, 1, "its child is ended")
        spin(0.05) { done }
        XCTAssertFalse(done)
        XCTAssertEqual(s.access(), .none)
    }

    // MARK: - The new process

    func testTheChildAnswersOnlyTheSameProgramAndTheTwoKeys() {
        XCTAssertEqual(Child.ask([]), .no)
        XCTAssertEqual(Child.ask(["ctl", Child.flag, "hidden"]), .no)
        XCTAssertEqual(Child.ask([Child.flag, "hidden"]), .read(.hidden))
        XCTAssertEqual(Child.ask([Child.flag, "tracked"]), .read(.tracked))
        for bad in [[], ["clients"], ["DisplayInUseState"], ["hidden", "tracked"], [""]] { XCTAssertEqual(Child.ask([Child.flag] + bad), .refused) }

        var reads = 0
        func code(_ ask: Child.Ask, _ me: String?, _ parent: String?, allowed: Bool = true) -> Int32 {
            let a = Child.answer(ask, me: me, parent: parent, allowed: { allowed }, read: { _ in reads += 1; return .missing })
            XCTAssertEqual(a.data == nil, a.code != 0)
            return a.code
        }
        XCTAssertEqual(code(.read(.hidden), "/a/Prosper", "/bin/zsh"), 2)
        XCTAssertEqual(code(.read(.hidden), "/a/Prosper", nil), 2)
        XCTAssertEqual(code(.read(.hidden), nil, nil), 2)
        XCTAssertEqual(code(.read(.hidden), "", ""), 2)
        XCTAssertEqual(code(.refused, "/a/Prosper", "/a/Prosper"), 2)
        XCTAssertEqual(code(.read(.tracked), "/a/Prosper", "/a/Prosper", allowed: false), 2)
        XCTAssertEqual(reads, 0, "refused before anything is read")
        XCTAssertEqual(code(.read(.hidden), "/a/Prosper", "/a/Prosper"), 0)
        XCTAssertEqual(reads, 1)
    }

    func testTheAnswerOfTheChild() {
        func through(_ r: ProtectionNoticeRead) -> ProtectionNoticeRead {
            Child.read(Child.answer(.read(.hidden), me: "/a", parent: "/a", allowed: { true }, read: { _ in r }).data)
        }
        guard case .value(let v) = through(.value(["com.example.one"])) else { return XCTFail("no value") }
        XCTAssertEqual(v as? [String], ["com.example.one"])
        XCTAssertEqual(text(through(.missing)), "missing")
        XCTAssertEqual(text(through(.unreadable)), "unreadable")
        XCTAssertEqual(Child.answer(.read(.hidden), me: "/a", parent: "/a", allowed: { true }, read: { _ in .value(NSObject()) }).code, 3)
        for bad in [nil, Data(), Data("garbage".utf8), plist(["missing": false]), plist(["value": 1, "missing": true]), plist([1])] {
            XCTAssertEqual(text(Child.read(bad)), "unreadable")
        }
    }

    func testAFreshAnswerNeverComesInsideTheCallNorAfterACancel() {
        let fake = FakeCalls()
        let s = prepared(fake)
        var answers = 0
        let c = s.freshRead(.hidden) { _ in answers += 1 }
        XCTAssertEqual(answers, 0)
        spin { answers > 0 }
        XCTAssertEqual(answers, 1)
        c.cancel()
        s.freshRead(.hidden) { _ in answers += 1 }.cancel()
        spin(0.05) { answers > 1 }
        XCTAssertEqual(answers, 1)
    }

    /// Harmless programs of macOS in Prosper's place.
    func testTheReaderEndsItsProcessAtACancelAndAtTheLimit() {
        final class Box: @unchecked Sendable { let lock = NSLock(); var got: [Data?] = []
            var all: [Data?] { lock.withLock { got } } }
        func reader(_ program: String, _ arguments: [String], limit: TimeInterval = 30) -> (ProtectionNoticeReader, Box) {
            let box = Box()
            return (ProtectionNoticeReader(program: URL(fileURLWithPath: program), arguments: arguments, limit: limit) { d in
                box.lock.withLock { box.got.append(d) }
            }, box)
        }
        let echo = reader("/bin/echo", ["hello"])
        spin { !echo.1.all.isEmpty }
        XCTAssertEqual(echo.1.all, [Data("hello\n".utf8)])
        let bad = reader("/usr/bin/false", [])
        spin { !bad.1.all.isEmpty }
        XCTAssertEqual(bad.1.all, [nil], "another exit code is no answer")
        let none = reader("/nowhere/program", [])
        spin { !none.1.all.isEmpty }
        XCTAssertEqual(none.1.all, [nil])

        let cut = reader("/bin/sleep", ["20"])
        spin { cut.0.isRunning }
        XCTAssertTrue(cut.0.isRunning)
        cut.0.cancel()
        spin { !cut.0.isRunning }
        XCTAssertFalse(cut.0.isRunning)
        XCTAssertEqual(cut.1.all, [], "no answer after a cancel")

        let late = reader("/bin/sleep", ["20"], limit: 0.3)
        spin { !late.1.all.isEmpty && !late.0.isRunning }
        XCTAssertFalse(late.0.isRunning)
        XCTAssertEqual(late.1.all, [nil], "once")
    }

    // MARK: - The bar, the login, the time

    func testTheSizesOfPillAndIcon() {
        func state(_ widths: [CGFloat], others: Int = 3, complete: Bool = true, agents: Set<pid_t> = [7]) -> ProtectionNoticeBarState {
            ProtectionNoticeBar.state(laid: widths.map { ($0, 7) } + Array(repeating: (30, 1), count: others), complete: complete, agents: agents)
        }
        XCTAssertEqual(state([]), .none)
        for w in [16, 21, 26] as [CGFloat] { XCTAssertEqual(state([w]), .icon) }
        for w in [27, 60, 200] as [CGFloat] { XCTAssertEqual(state([w]), .pill) }
        XCTAssertEqual(state([21, 60]), .pill)
        XCTAssertEqual(state([4]), .unknown, "a size nobody has seen")
        XCTAssertEqual(state([], others: 0), .unknown)
        XCTAssertEqual(state([], agents: []), .unknown)
        XCTAssertEqual(ProtectionNoticeBar.state(laid: nil, complete: true, agents: [7]), .unknown)
    }

    func testAnIncompleteReadOfTheBarIsUnknown() {
        for widths in [[], [21], [60]] as [[CGFloat]] {
            XCTAssertEqual(ProtectionNoticeBar.state(laid: widths.map { ($0, 7) } + [(30, 1)], complete: false, agents: [7]), .unknown)
        }
    }

    func testTheLoginTextIsTheSameInOneLoginAndAnotherInTheNext() {
        let text = ProtectionNoticeLogin.text
        XCTAssertNotNil(text("A", 5))
        XCTAssertEqual(text("A", 5), text("A", 5))
        XCTAssertNotEqual(text("A", 5), text("A", 6), "logged out and in")
        XCTAssertNotEqual(text("A", 5), text("B", 5), "started again")
        for (boot, session) in [(nil, 5), ("", 5), ("A", nil), ("A", 0), ("A", .max)] as [(String?, UInt32?)] { XCTAssertNil(text(boot, session)) }
        XCTAssertEqual(System(calls: FakeCalls().calls()).login(), "BOOT.100003")
        let boot = ProtectionNoticeLogin.boot() ?? ""
        XCTAssertEqual(boot, ProtectionNoticeLogin.boot())
        XCTAssertFalse(boot.contains(NSUserName()))
        XCTAssertEqual(ProtectionNoticeLogin.session(), ProtectionNoticeLogin.session())
    }

    func testATimerFiresOnceAndNotAfterACancel() {
        var fired = 0
        let a = System.timer(0.01) { fired += 1 }
        let b = System.timer(0.01) { fired += 10 }
        b.cancel()
        spin(0.2) { fired > 1 }
        a.cancel()
        XCTAssertEqual(fired, 1)
        XCTAssertEqual(System.tolerance(60), 20)
        XCTAssertEqual(System.tolerance(1.5), 0.15, accuracy: 0.001)
    }

    // MARK: - With the controller, and what leaves

    /// Apple's setter says yes, the new process does not see the app.
    func testASetterThatSaysYesIsNotBelieved() {
        let fake = FakeCalls()
        fake.domains[FakeCalls.access]?["DisplayInUseState"] = plist(["clients": [["client": ["identityKey": "bundle:com.example.one"]]]])
        let c = ProtectionNoticeController(system: prepared(fake))
        c.start(on: true)
        spin { c.status != .working }
        XCTAssertEqual(c.status, .accessMissing)
        c.setOn(false)
    }

    func testNoTextOfTheFolderCanCarryAnId() throws {
        let id = "com.example.secretname"
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent("Sources/ProsperApp/ProtectionNotice")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 4)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for word in ["Logger", "os_log", "NSLog", "print(", "TraceLog", "PerfRecorder", "signpost", "standardError.write", "fatalError", "precondition"] {
                XCTAssertFalse(source.contains(word), "\(file.lastPathComponent) has \(word)")
            }
        }
        let fake = FakeCalls()
        fake.domains[FakeCalls.access]?["APIUsageLiveActivityHiddenClients"] = [id]
        let s = prepared(fake)
        var texts = [String(describing: s.readHidden()), String(reflecting: s.readHidden())]
        var dumped = ""
        dump(s.readHidden(), to: &dumped)
        texts.append(dumped)
        XCTAssertEqual(texts.filter { $0.contains("secretname") || $0.contains("Group Containers") }, [])
        guard case .value(let v) = s.readHidden() else { return XCTFail("nothing read") }
        XCTAssertEqual(v as? [String], [id], "it was really in there")
    }

    func testTheChildIsHandledBeforeTheAppStartsAnything() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let lines = try String(contentsOf: root.appendingPathComponent("Sources/ProsperApp/main.swift"), encoding: .utf8)
            .components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("//") && !$0.hasPrefix("import ") }
        XCTAssertEqual(lines.first, "ProtectionNoticeChild.runIfRequested()")
    }

    func testThePermissionStaysOnThisMacAndOutOfSettingsSet() {
        let d = Preferences.defaults, key = "protectionNoticeAllowed", saved = d.object(forKey: key)
        defer { d.set(saved, forKey: key) }
        d.removeObject(forKey: key)
        XCTAssertFalse(Preferences.protectionNoticeAllowed)
        Preferences.protectionNoticeAllowed = true
        XCTAssertTrue(d.bool(forKey: key))
        XCTAssertFalse(SyncedKeys.isSynced(key))
        XCTAssertFalse(ControlSettings.all().contains { $0.key == key })
    }
}

private func plist(_ v: Any) -> Data { try! PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0) }
private extension FakeCalls { static var missing: Data { plist(["missing": true]) } }

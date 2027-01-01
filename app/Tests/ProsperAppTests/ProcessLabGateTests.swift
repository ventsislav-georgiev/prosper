import AppKit
import Carbon
import ProsperControl
import ProsperCore
import ProsperShortcuts
import XCTest
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProsperApp
@testable import ProsperEngineKernel
@testable import ProsperExtensions
@testable import StatsCore

/// #3210: the extension Process Lab: where it is offered, its switch and each way to its window. No window is shown, no key is
/// registered, no program is read and no tool is started; the stores are scratch ones.
@MainActor
final class ProcessLabGateTests: XCTestCase {
    private typealias Rig = LabSessionRig
    private static let id = "com.prosper.processlab"
    private static let words = ["process lab", "cheat engine", "memory", "game trainer", "hex"]

    private var app: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private var shipped: URL { app.appendingPathComponent("Sources/ProsperApp/Resources/extensions/processlab", isDirectory: true) }

    private func registry(on: Bool, isOffered: Bool = true, before: (URL) throws -> Void = { _ in }) throws -> ExtensionRegistry {
        let root = tempDir("processlab-ext"), system = root.appendingPathComponent("system", isDirectory: true), user = root.appendingPathComponent("user", isDirectory: true)
        for folder in [system, user] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try FileManager.default.copyItem(at: shipped, to: system.appendingPathComponent("processlab", isDirectory: true))
        try before(user)
        let defaults = scratchDefaults("processlab")
        if on { defaults.set([Self.id], forKey: "enabledExtensionIDs") }
        let registry = ExtensionRegistry(systemDir: system, userDir: user, hostVersion: "2.0.0", defaults: defaults)
        registry.withheldBuiltIns = ProcessLabGate.withheld(isOffered: isOffered)
        registry.discover()
        return registry
    }

    // MARK: where it is offered

    func testItIsOffOnAFreshInstall() throws {
        let manifest = try ExtensionLoader.load(directory: shipped, isSystem: true, hostVersion: "2.0.0").manifest
        XCTAssertEqual(manifest.extension.id, Self.id)
        XCTAssertEqual(manifest.extension.title, "Process Lab")
        XCTAssertEqual(manifest.extension.defaultDisabled, true)
        XCTAssertEqual(manifest.contributes?.allCommands.count ?? 0, 0, "no command that an agent could run")
        XCTAssertTrue(NSImage(systemSymbolName: "memorychip", accessibilityDescription: nil) != nil)
        XCTAssertEqual(try registry(on: false).record(id: Self.id)?.isLive, false)
        XCTAssertEqual(try registry(on: true).record(id: Self.id)?.isLive, true)
    }

    /// Without its program it is in no list, whatever was turned on or copied there before.
    func testItIsOfferedNowhereWithoutItsProgram() throws {
        func shows(_ registry: ExtensionRegistry) -> [Bool] {
            let groups = settingsSidebarGroups(registry: registry), old = ControlExtensions.registry
            defer { ControlExtensions.registry = old }
            return [registry.records.contains { $0.id == Self.id }, ShortcutAction.processLab.isAvailable(registry: registry),
                    settingsSearchIndex(registry: registry, groups: groups).contains { $0.paneID.contains("processlab") }]
        }
        XCTAssertEqual(shows(try registry(on: true)), [true, true, true])
        XCTAssertEqual(shows(try registry(on: false)), [true, false, false])
        var folder: URL?
        XCTAssertEqual(shows(try registry(on: true, isOffered: false) { folder = $0 }), [false, false, false])
        XCTAssertEqual(try folder.map { try FileManager.default.contentsOfDirectory(atPath: $0.path) }, [], "not copied either")
        let shipped = shipped
        for name in ["processlab", "another"] {
            let registry = try registry(on: true, isOffered: false) { try FileManager.default.copyItem(at: shipped, to: $0.appendingPathComponent(name, isDirectory: true)) }
            XCTAssertEqual(shows(registry), [false, false, false], name)
            XCTAssertEqual(registry.refused.count, 0, "nothing says that something is missing")
        }
    }

    func testWhetherItsProgramIsThere() throws {
        let file = tempDir("processlab-tool").appendingPathComponent("Tool")
        XCTAssertFalse(ProcessLabToolCalls.isThere(file.path))
        try Data("x".utf8).write(to: file)
        XCTAssertFalse(ProcessLabToolCalls.isThere(file.path), "no program")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        XCTAssertTrue(ProcessLabToolCalls.isThere(file.path))
        XCTAssertTrue(ProcessLabToolCalls.program.hasSuffix("/Contents/MacOS/ProsperMemoryTool"))
        XCTAssertEqual(ProcessLabGate.withheld(isOffered: true), [:])
        XCTAssertEqual(ProcessLabGate.withheld(isOffered: false), ["processlab": Self.id])
    }

    func testTheAppAsksOnceAndPushesTheSwitch() throws {
        let text = try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/AppDelegate.swift"), encoding: .utf8)
        let ask = "extensions.withheldBuiltIns = ProcessLabGate.withheld(isOffered: ProcessLabGate.isOffered)"
        XCTAssertEqual(text.components(separatedBy: ask).count, 2)
        let asked = try XCTUnwrap(text.range(of: ask)), first = try XCTUnwrap(text.range(of: "extensions.discover()"))
        XCTAssertLessThan(asked.lowerBound, first.lowerBound, "before the first look")
        XCTAssertTrue(text.contains(#"record(id: "com.prosper.processlab")?.isLive ?? false"#))
        let parts = text.components(separatedBy: "extensions.onEnabledChanged = {")
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.first?.contains("ProcessLabGate.shared.isOn = processLabExtLive"), true, "at launch")
        XCTAssertEqual(parts.last?.contains("ProcessLabGate.shared.isOn = self.processLabExtLive"), true, "at a change")
        XCTAssertEqual(text.components(separatedBy: "addWindow(.processLab)").count, 2)
        let settings = try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/SettingsWindow.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains(#"case "com.prosper.processlab": footer = AnyView(ProcessLabPane())"#))
    }

    // MARK: the shortcut and the runner

    func testTheShortcutHasNoUsualKeyAndIsTakenOnlyWhileItIsOn() throws {
        let action = ShortcutAction.processLab
        XCTAssertEqual(action.title, "Open Process Lab")
        XCTAssertEqual(action.defaultCombo, unsetKeyCombo)
        XCTAssertEqual(ShortcutAction.allCases.filter { $0.hotKeyId == action.hotKeyId }, [action])
        guard Preferences.defaults is XCTestDefaults else { return XCTFail("never the app's defaults") }
        let hooks = SettingsHooks.shared, kept = hooks.onShortcutsChanged
        hooks.onShortcutsChanged = {}
        defer { hooks.onShortcutsChanged = kept; ShortcutStore.reset(action) }
        let mine = KeyCombo(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(controlKey | optionKey), display: "⌃⌥P")
        ActionShortcutSection.save(mine, for: action)
        func taken(_ registry: ExtensionRegistry) -> [KeyCombo] {
            ShortcutStore.builtInRegistrations([(action: action, payload: 1)], isAvailable: { $0.isAvailable(registry: registry) }, held: []).map(\.combo)
        }
        XCTAssertEqual(taken(try registry(on: true)), [mine])
        XCTAssertEqual(taken(try registry(on: false)), [])
        XCTAssertEqual(taken(try registry(on: true, isOffered: false)), [])
    }

    func testTheRunnerFindsItByItsWordsOnlyWhileItIsOn() async throws {
        let previous = CommandRouter.registry
        addTeardownBlock { @MainActor in CommandRouter.registry = previous }
        func hits(_ words: String) async -> [SearchHit] {
            guard case .search(let hits) = await CommandRouter.run(words) else { return [] }
            return hits.filter { $0.metaCommand == .openProcessLab }
        }
        for (registry, isThere) in [(try registry(on: true), true), (try registry(on: false), false), (try registry(on: true, isOffered: false), false)] {
            CommandRouter.registry = registry
            for words in Self.words {
                let found = await hits(words)
                XCTAssertEqual(found.map(\.title), isThere ? ["Process Lab"] : [], words)
                XCTAssertEqual(found.map(\.subtitle), isThere ? ["Prosper"] : [], words)
            }
        }
        XCTAssertEqual(MetaCommand.openProcessLab.label, "Open Process Lab")
        func score(_ words: String) -> Int { CommandRouter.processLabScore(q: words, tokens: words.split(separator: " ").map(String.init)) ?? 0 }
        for words in ["memory", "game", "hex", "open", "cheat engine"] { XCTAssertTrue((1..<101).contains(score(words)), "\(words): \(score(words)), an app has at least 101") }
        XCTAssertGreaterThan(score("process lab"), 600)
    }

    /// The name of another product is a search word of the runner and stands nowhere else.
    func testTheSearchWordIsInNoText() throws {
        let sources = [app.appendingPathComponent("Sources"), app.appendingPathComponent("Core/Sources"), app.deletingLastPathComponent().appendingPathComponent("docs")]
        var found: [String] = [], count = 0
        for root in sources {
            for case let file as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() where ["swift", "toml", "lua", "md"].contains(file.pathExtension) {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                count += 1
                found += Array(repeating: file.lastPathComponent, count: text.lowercased().components(separatedBy: "cheat engine").count - 1)
            }
        }
        XCTAssertGreaterThan(count, 500)
        XCTAssertEqual(found, ["CommandRouter.swift"])
    }

    // MARK: agents

    func testNoCommandForAgentsNamesItOrTurnsItOn() async throws {
        let registry = try registry(on: true), old = ControlExtensions.registry, source = ControlActions.source
        addTeardownBlock { @MainActor in (ControlExtensions.registry, ControlActions.source) = (old, source) }
        ControlExtensions.registry = { registry }
        var fired = 0
        ControlActions.source = .init(registry: { registry }, fireBuiltIn: { _ in fired += 1; return true }, fireExtension: { _, _, done in fired += 1; done() })
        var control = ControlRegistry()
        ControlRegistry.registerExtensions(&control)
        ControlRegistry.registerActions(&control)
        func call(_ command: String, _ args: [String: ControlJSON] = [:]) async throws -> (isOK: Bool, text: String) {
            let reply = await control.reply(to: try JSONEncoder().encode(ControlRequest(cmd: command, args: args)))
            return (reply.ok, String(decoding: try JSONEncoder().encode(reply), as: UTF8.self).lowercased())
        }
        for command in ["extensions.list", "actions.list"] {
            let answer = try await call(command)
            XCTAssertTrue(answer.isOK, command)
            XCTAssertFalse(answer.text.contains("processlab") || answer.text.contains("process lab"), command)
        }
        for command in ["extensions.enable", "extensions.disable"] {
            let answer = try await call(command, ["id": .string(Self.id)])
            XCTAssertFalse(answer.isOK, command)
            XCTAssertTrue(answer.text.contains("only a person"), answer.text)
        }
        XCTAssertEqual(registry.record(id: Self.id)?.isLive, true, "as the person left it")
        let run = try await call("actions.run", ["id": .string(BindableAction(kind: .prosper, key: "processLab", title: "", category: "", icon: "", combo: unsetKeyCombo).id)])
        XCTAssertFalse(run.isOK)
        XCTAssertEqual(fired, 0)
        let described = try String(contentsOf: app.appendingPathComponent("Tests/Fixtures/ctl-describe.json"), encoding: .utf8).lowercased()
        XCTAssertFalse(described.contains("processlab") || described.contains("process lab"))
    }

    // MARK: the switch

    private final class Hands { var made = 0, presented = 0, sheets: [NSWindow] = [], ended = 0 }
    private struct Stage { let gate: ProcessLabGate, hands: Hands, rig: Rig, picker: LabRig, model: ProcessLabModel }

    private func stage(on: Bool = true, _ programs: [ProcessLabSeen] = []) -> Stage {
        _ = ThemeStore.shared
        let gate = ProcessLabGate(), hands = Hands(), rig = Rig(), picker = LabRig(programs)
        let model = ProcessLabModel(session: rig.session, picker: picker.picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        gate.make = {
            hands.made += 1
            let lab = ProcessLabWindow { model }
            lab.present = { _ in hands.presented += 1 }
            lab.rememberFrame = { _ in }
            lab.isCovered = { _ in false }
            lab.begin = { sheet, _ in hands.sheets.append(sheet) }
            lab.end = { _, _ in hands.ended += 1 }
            lab.quitting = NotificationCenter()
            return lab
        }
        gate.isOn = on
        addTeardownBlock { @MainActor in gate.isOn = false }
        return Stage(gate: gate, hands: hands, rig: rig, picker: picker, model: model)
    }

    func testOffMakesNothing() {
        XCTAssertFalse(ProcessLabGate().isOn, "off until told")
        let s = stage(on: false), row = fakeProcess(7)
        s.gate.isOn = false
        XCTAssertFalse(s.gate.show())
        s.gate.toggleFromShortcut()     // a press that was already on its way
        XCTAssertTrue(s.gate.show(row) != nil)
        XCTAssertTrue(s.gate.item(row) { _ in } == nil)
        XCTAssertEqual(s.hands.made, 0)
        XCTAssertTrue(s.gate.lab == nil)
        XCTAssertEqual(s.picker.mac.watches, 0)
        XCTAssertFalse(ProcessLabGate.shared.isOn, "nothing turned it on here")
        XCTAssertTrue(ProcessLabGate.shared.lab == nil)
    }

    func testTheShortcutOpensBringsToTheFrontAndCloses() throws {
        let state = WindowToggle.state
        defer { WindowToggle.state = state }
        let s = stage()
        s.gate.toggleFromShortcut()
        XCTAssertEqual([s.hands.made, s.hands.presented], [1, 1])
        XCTAssertTrue(s.gate.lab?.window != nil)
        WindowToggle.state = { _ in (shown: true, focused: false) }
        s.gate.toggleFromShortcut()
        XCTAssertEqual([s.hands.made, s.hands.presented], [1, 2])
        WindowToggle.state = { _ in (shown: true, focused: true) }
        s.gate.toggleFromShortcut()
        XCTAssertTrue(s.gate.lab?.window == nil)
    }

    /// While the person is asked, while a search runs, with the picker open and with nothing: the window, the tool and the sheet go,
    /// and turning it on again opens nothing.
    func testOffEndsEverything() async throws {
        for way in ["empty", "opening", "searching", "picker"] {
            let s = stage()
            XCTAssertTrue(s.gate.show())
            switch way {
            case "opening": s.rig.session.open(Rig.program(7))
            case "searching":
                await s.rig.open()
                s.rig.session.send(.value("5"))
                s.rig.session.send(.search)
                await s.rig.answer(.success(.started))
            case "picker": s.model.open(.picker)
            default: break
            }
            XCTAssertEqual(s.hands.sheets.count, way == "picker" ? 1 : 0, way)
            weak var lab = s.gate.lab
            s.gate.isOn = false
            XCTAssertTrue(s.gate.lab == nil, way)
            XCTAssertTrue(lab?.window == nil, way)
            XCTAssertEqual(s.rig.tools.map { $0.said.last }, way == "opening" || way == "searching" ? ["stop"] : [], way)
            XCTAssertEqual(s.hands.ended, way == "picker" ? 1 : 0, way)
            XCTAssertEqual(s.rig.session.state, .none, way)
            XCTAssertEqual(s.rig.beats.count, 0, "\(way): a clock still runs")
            await s.picker.mac.quiet()
            XCTAssertEqual(s.picker.mac.watches, 0, way)
            s.gate.isOn = true
            await s.rig.settle()
            XCTAssertTrue(s.gate.lab == nil, "\(way): it opened by itself")
            XCTAssertEqual(s.hands.made, 1, way)
        }
    }

    // MARK: from the menu of a process

    func testTheMenuOfAProcessHasItOnlyWhileItIsOn() async throws {
        let s = stage(on: false), feed = ProcessFeed([fakeProcess(7), fakeProcess(8)]), inspector = ProcessInspectorWindow()
        inspector.present = { _ in }
        inspector.rememberFrame = { _ in }
        inspector.makeModel = { feed.model() }
        inspector.isCovered = { _ in false }
        inspector.lab = s.gate
        inspector.extLive = true
        addTeardownBlock { @MainActor in inspector.window?.close() }
        inspector.show()
        let actions = try XCTUnwrap(inspector.model).actions, ids = [fakeProcess(7).id, fakeProcess(8).id]
        await eventually("the list is there") { actions.known(ids).count == 2 }
        func item(_ ids: [ProcessIdentity]) -> NSMenuItem? { ProcessTableController.rowMenu(ids, actions).items.first { $0.title == "Open in Process Lab" } }
        XCTAssertTrue(item([ids[0]]) == nil)
        s.gate.isOn = true
        XCTAssertTrue(item(ids) == nil, "one program at a time")
        let one = try XCTUnwrap(item([ids[0]]) as? ProcessMenuItem)
        XCTAssertTrue(one.isEnabled)
        one.press()
        XCTAssertEqual(s.hands.made, 1)
        XCTAssertEqual(s.model.picker.selected, ids[0])
        XCTAssertEqual(s.model.sheet, .picker)
        XCTAssertEqual(s.rig.tools.count, 0, "it opens no program: Open is the person's")
    }

    /// The pid and the start, not the name nor the pid alone.
    func testThatVeryProgramIsChosen() async throws {
        for (start, isThere) in [(10, true), (11, false)] {
            let s = stage([labSeen(7, "tool"), labSeen(8, "tool")])
            let row = ProcessRow(id: labID(7, start: start), parentPID: 1, userID: 501, user: nil, state: .running, nice: 0, name: "tool", path: "/opt/example/tool", numbers: nil, rates: nil)
            XCTAssertTrue(s.gate.show(row, user: 501) == nil)
            await eventually("the list is there") { s.model.picker.state == .there }
            await s.picker.settle()
            XCTAssertEqual(s.model.picker.chosen?.id, isThere ? labID(7) : nil)
            s.model.picker.open()
            XCTAssertEqual(s.rig.session.program?.id, isThere ? labID(7) : nil)
        }
    }

    func testAnOpenSheetForAddingStays() {
        let s = stage(), row = fakeProcess(7)
        s.gate.show()
        s.model.open(.add)
        XCTAssertEqual(s.gate.show(row), ProcessLabGate.isBusy)
        XCTAssertEqual(s.model.sheet, .add)
        XCTAssertTrue(s.model.picker.selected == nil)
    }

    // MARK: the list of programs

    /// macOS would ask the person when a file there is read.
    func testAProgramInAGuardedFolderIsListedByWhatTheKernelSays() async throws {
        let guarded = "/Users/example/Downloads/Shop.app/Contents/MacOS/Shop", plain = "/Users/example/Applications/Shop.app/Contents/MacOS/Shop"
        let r = LabRig([labSeen(20, "Shop", path: guarded), labSeen(21, "Shop", path: plain), labSeen(22, "Shop", path: guarded)])
        r.mac.set(22, flags: LabMac.hardened)
        await r.open()
        XCTAssertEqual(r.mac.judged, 1, "the signature of the one file that may be read")
        XCTAssertEqual(r.row(21)?.found.bundleID, "com.example.shop")
        let row = try XCTUnwrap(r.row(20))
        XCTAssertEqual(row.name, "Shop")
        XCTAssertTrue(row.found.bundleID == nil)
        XCTAssertTrue(row.refusal == nil, "the opener decides at the press")
        XCTAssertEqual(row.choice?.path, guarded)
        XCTAssertEqual(r.row(22)?.refusal, .hardened, "the kernel says so")
        r.picker.stop()
    }
}

/// #3210: what is said to the tool about the sessions of Prosper. All programs, masters and answers are made up.
@MainActor
final class ProcessLabSessionAnswerTests: XCTestCase {
    private typealias Session = MemoryToolStart.Session

    /// api (10) > shell (11) > game (12); silent (20) > 21; app (30) > 31; an orphan (40) > 41; 50, whose parent is not there; a dch alone (60).
    nonisolated private static func programs() -> [ProcessRow] {
        func dch(_ pid: Int32) -> ProcessRow { fakeProcess(pid, parent: 1, name: "dch", path: "/opt/example/dch") }
        return [fakeProcess(1), dch(10), fakeProcess(11, parent: 10), fakeProcess(12, parent: 11), dch(20), fakeProcess(21, parent: 20),
                fakeProcess(30, parent: 1), fakeProcess(31, parent: 30), fakeProcess(40, parent: 1), fakeProcess(41, parent: 40), fakeProcess(50, parent: 49), dch(60),
                fakeProcess(70, parent: 1, start: 99), fakeProcess(71, parent: 70),
                fakeProcess(80, parent: 1, path: "/usr/libexec/example"), fakeProcess(81, parent: 1, path: "/System/Library/example")]
    }

    /// #3426: what the kernel would say. 40 and 80 are left over: another program started them.
    nonisolated private static func startInfo(_ pid: Int32) -> [UInt8]? {
        info(own: pid == 1 ? launchd : 1000 + UInt32(pid), starter: [40, 80].contains(pid) ? 900 : launchd)
    }
    nonisolated private static let launchd: UInt32 = 77
    /// At 24, where the unique id of the parent is, always launchd's number: an orphan can have it.
    nonisolated private static func info(own: UInt32, starter: UInt32, size: Int = 56) -> [UInt8] {
        var info = [UInt8](repeating: 0, count: 64)
        for (place, number) in [(24, launchd), (32, own), (36, starter)] { withUnsafeBytes(of: number) { info.replaceSubrange(place..<place + 4, with: $0) } }
        return Array(info.prefix(size))
    }

    /// Every program has a login session of its own: that says nothing.
    private func tools(_ rows: @escaping @Sendable () -> [ProcessRow]? = { ProcessLabSessionAnswerTests.programs() },
                       entry: @escaping @Sendable (Int32) -> CallerSession.Entry? = { ProcessLabSessionAnswerTests.entry($0) },
                       startInfo: @escaping @Sendable (Int32) -> [UInt8]? = { ProcessLabSessionAnswerTests.startInfo($0) }) -> ProcessSessionBook.Tools {
        let sessions = ProcessSessions(calls: CallerSession(
            caller: { _ in nil }, isRunning: { _ in false }, entry: entry,
            arguments: { ["dch", "--master-of", "/Users/example/.dch/s\($0).sock", "--", "claude"] },
            owner: { $0.hasSuffix("/s10.sock") ? 10 : nil }, plain: { $0 }),
            label: { _ in nil }, leader: { $0 }, startInfo: startInfo, user: 501, patience: 5)
        return ProcessSessionBook.Tools(sessions: sessions, folders: { ["/Users/example/.dch"] }, rows: rows, known: { [] })
    }
    nonisolated private static func entry(_ pid: Int32) -> CallerSession.Entry? {
        programs().first { $0.id.pid == pid }.map { .init(seconds: $0.id.startSeconds, microseconds: $0.id.startMicroseconds, parent: $0.parentPID, isOurs: true) }
    }
    private func id(_ pid: Int32, start: Int = 10) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0) }

    func testWhereAProgramStands() async {
        let all: [(Int32, Session, String)] = [
            (30, .none, "launchd started it"), (31, .none, "below an app"), (11, .agent, "in a session"), (12, .agent, "below a session's program"),
            (10, .master, "the master"), (20, .master, "one without an answer"), (21, .agent, "below it"), (40, .unknown, "its parent has ended"),
            (41, .unknown, "below such a one"), (50, .unknown, "its parent is not in the list"), (60, .unknown, "a dch that says nothing"), (99, .unknown, "not in the list"),
            (71, .unknown, "its parent started later: another one with that pid"),
            (80, .unknown, "one of macOS is asked too, and another program started it"), (81, .none, "one of macOS that launchd started"),
        ]
        for (pid, session, why) in all {
            let answer = await ProcessLabToolCalls.session(of: id(pid), tools())
            XCTAssertEqual(answer, session, "\(pid): \(why)")
        }
        let another = await ProcessLabToolCalls.session(of: id(30, start: 9), tools())
        XCTAssertEqual(another, .unknown, "another start under the same pid")
        let fault = await ProcessLabToolCalls.session(of: id(30), tools { nil })
        XCTAssertEqual(fault, .unknown, "the list could not be read")
    }

    // MARK: #3426: what launchd started itself

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var pids: [Int32] = []
        var all: [Int32] { lock.withLock { pids } }
        func add(_ pid: Int32) { lock.withLock { pids.append(pid) } }
    }

    func testOnlyTheKernelsOwnNumberOfLaunchdCounts() async {
        typealias Info = [UInt8]?
        let good = Self.info(own: 1030, starter: Self.launchd), launchd = Self.info(own: Self.launchd, starter: 0)
        let all: [(program: Info, launchd: Info, Session, String)] = [
            (good, launchd, .none, "control"),
            (Self.info(own: 1030, starter: 0), Self.info(own: 0, starter: 0), .unknown, "0 is no number, also when both are"),
            (Self.info(own: 1030, starter: 0), launchd, .unknown, "macOS before 15.4"),
            (Self.info(own: 1030, starter: Self.launchd + 1), launchd, .unknown, "not equal"),
            (Self.info(own: Self.launchd, starter: 900), launchd, .unknown, "its own version is not its starter's"),
            (nil, launchd, .unknown, "an error"), (good, nil, .unknown, "launchd cannot be read"), (nil, nil, .unknown, "neither can be"),
            ([], launchd, .unknown, "nothing"), (Array(good.prefix(55)), launchd, .unknown, "shorter"), (good + [0], launchd, .unknown, "longer"),
            (good, Array(launchd.prefix(55)), .unknown, "launchd's is shorter"), (good, launchd + [0], .unknown, "launchd's is longer"),
        ]
        for (program, launchd, session, why) in all {
            for pid: Int32 in [30, 31] {
                let answer = await ProcessLabToolCalls.session(of: id(pid), tools(startInfo: { $0 == 1 ? launchd : program }))
                XCTAssertEqual(answer, session, "\(pid): \(why)")
            }
        }
    }

    /// The numbers are read by the pid alone.
    func testAnotherStartUnderThePidAfterTheReadIsUnknown() async {
        typealias Entry = CallerSession.Entry
        let all: [(Entry?, Session, String)] = [
            (Entry(seconds: 10, microseconds: 0, parent: 1, isOurs: true), .none, "control"),
            (Entry(seconds: 10, microseconds: 0, parent: 1, isOurs: false), .none, "one of root can be at the top"),
            (Entry(seconds: 11, microseconds: 0, parent: 1, isOurs: true), .unknown, "another second"),
            (Entry(seconds: 10, microseconds: 1, parent: 1, isOurs: true), .unknown, "the same second"),
            (nil, .unknown, "it has ended"),
        ]
        for (now, session, why) in all {
            let asked = Asked()
            let answer = await ProcessLabToolCalls.session(of: id(31), tools(entry: { $0 == 30 && asked.all.contains(30) ? now : Self.entry($0) },
                                                                             startInfo: { asked.add($0); return Self.startInfo($0) }))
            XCTAssertEqual(answer, session, why)
        }
    }

    func testOnlyTheTopAndLaunchdAreRead() async {
        for (pid, want): (Int32, [Int32]) in [(31, [1, 30]), (30, [1, 30]), (10, []), (12, []), (21, []), (50, []), (60, []), (99, [])] {
            let asked = Asked()
            _ = await ProcessLabToolCalls.session(of: id(pid), tools(startInfo: { asked.add($0); return Self.startInfo($0) }))
            XCTAssertEqual(asked.all.sorted(), want, "\(pid)")
        }
    }

    // MARK: with the real kernel: programs that the row starts itself, the ones above the tests, and launchd

    private func number(_ pid: Int32, at place: Int) throws -> UInt32 {
        let info = try XCTUnwrap(LiveProcessFacts.startInfo(pid), "\(pid)")
        XCTAssertEqual(info.count, 56)
        return info.count == 56 ? info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: place, as: UInt32.self) } : 0
    }
    private func row(_ pid: Int32, _ entry: CallerSession.Entry) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: entry.seconds, startMicroseconds: entry.microseconds), parentPID: entry.parent, userID: 501, user: nil,
                   state: .running, nice: 0, name: "p\(pid)", path: nil, numbers: nil, rates: nil)
    }

    /// A shell starts another one and ends. The other one becomes /bin/sleep before that, or after it.
    func testARealOrphanIsUnknown() async throws {
        for isAfter in [false, true] {
            let shell = Process(), hold = Pipe(), said = Pipe()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            let wait = isAfter ? "while kill -0 $PPID 2>/dev/null; do /bin/sleep 0.05; done; " : ""
            shell.arguments = ["-c", "/bin/sh -c \"$1\" >/dev/null 2>&1 & echo $!; read x", "sh", wait + "exec /bin/sleep 120"]
            (shell.standardInput, shell.standardOutput) = (hold, said)
            try shell.run()
            var line = Data()
            while !line.contains(10) {
                let more = said.fileHandleForReading.availableData
                if more.isEmpty { break }
                line += more
            }
            let orphan = try XCTUnwrap(Int32(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
            let start = try XCTUnwrap(CallerSession.live.entry(orphan)), id = row(orphan, start).id
            XCTAssertEqual(start.parent, shell.processIdentifier)
            defer { if CallerSession.live.entry(orphan).map({ row(orphan, $0).id }) == id { kill(orphan, SIGTERM) } }
            func isSleep() -> Bool { ProcessStanding.path(orphan) == "/bin/sleep" }
            if !isAfter { await eventually("it is /bin/sleep") { isSleep() } }
            let parent = try number(shell.processIdentifier, at: 32)
            XCTAssertEqual(isSleep(), !isAfter)
            try hold.fileHandleForWriting.close()
            while shell.isRunning { try await Task.sleep(for: .milliseconds(5)) }
            await eventually("it is /bin/sleep, and launchd's") { isSleep() && CallerSession.live.entry(orphan)?.parent == 1 }
            let now = try XCTUnwrap(CallerSession.live.entry(orphan)), top = row(orphan, now)
            XCTAssertEqual(top.id, id)
            let starter = try number(orphan, at: 36), launchd = try number(1, at: 32)
            XCTAssertNotEqual(starter, launchd)
            XCTAssertTrue([0, parent].contains(starter), "the shell's, or 0 before macOS 15.4")
            XCTAssertEqual(ProcessSessions().place(of: top.id, in: [fakeProcess(1), top], .init()), .unknown, isAfter ? "exec after the end" : "exec before the end")
        }
    }

    func testTheRealNumbersOfLaunchdAndOfTheTests() throws {
        let launchd = try number(1, at: 32), own = try number(getpid(), at: 32)
        XCTAssertNotEqual(launchd, 0)
        XCTAssertNotEqual(own, 0)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        defer { child.terminate() }
        XCTAssertTrue([0, own].contains(try number(child.processIdentifier, at: 36)), "ours, or 0 before macOS 15.4")

        var rows = [fakeProcess(1)], pid = getpid()
        while pid > 1, rows.count < 100 {
            let entry = try XCTUnwrap(CallerSession.live.entry(pid), "\(pid)")
            rows.append(row(pid, entry))
            pid = entry.parent
        }
        XCTAssertEqual(pid, 1)
        let top = try XCTUnwrap(rows.last), starter = try number(top.id.pid, at: 36)
        for one in [top, try XCTUnwrap(rows.dropFirst().first)] {
            XCTAssertEqual(ProcessSessions().place(of: one.id, in: rows, .init()), starter == launchd ? .none : .unknown)
        }
    }

    // MARK: the wait

    /// The answer, the time and the tool, each by hand.
    private final class Hands {
        var waiting: [CheckedContinuation<Session, Never>] = [], alarm: (@MainActor () -> Void)?, seconds: [Double] = [], made: [Session] = [], tools: [LabMadeUpTool] = [], isThere = true
        weak var beat: NSObject?
        func say(_ session: Session) { waiting.forEach { $0.resume(returning: session) }; waiting = [] }
    }
    private final class News: @unchecked Sendable { var all: [MemoryNews] = [] }      // on the main thread only

    private func opening() -> (tool: ProcessLabOpening, hands: Hands, news: News) {
        let hands = Hands(), news = News()
        let clock = ProcessLabClock(every: { _, _ in NSObject() }, once: { seconds, body in
            let beat = NSObject()
            hands.seconds.append(seconds)
            (hands.alarm, hands.beat) = (body, beat)
            return beat
        })
        let tool = ProcessLabOpening(ask: { await withCheckedContinuation { hands.waiting.append($0) } }, clock: clock, turns: ProcessLabTurns(), news: { news.all.append($0) }) { session, _ in
            hands.made.append(session)
            guard hands.isThere else { return nil }
            let tool = LabMadeUpTool { _ in }
            hands.tools.append(tool)
            return tool
        }
        addTeardownBlock { @MainActor in hands.say(.none) }
        return (tool, hands, news)
    }
    private func started() async -> (tool: ProcessLabOpening, hands: Hands, news: News) {
        let all = opening()
        all.tool.start()
        await eventually("it asks") { !all.hands.waiting.isEmpty }
        return all
    }
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func testTheToolIsMadeWithTheAnswer() async {
        for session in Session.allCases {
            let (tool, hands, news) = await started()
            XCTAssertEqual(hands.made, [], "not before the word is there")
            tool.start()
            hands.say(session)
            await eventually("made") { !hands.tools.isEmpty }
            XCTAssertEqual(hands.made, [session])
            XCTAssertEqual(hands.tools.last?.said, ["start"])
            XCTAssertTrue(hands.beat == nil, "the clock is over")
            tool.cancel()
            tool.stop()
            tool.ask(.undo()) { _ in }
            XCTAssertEqual(hands.tools.last?.said, ["start", "cancel", "stop"])
            XCTAssertEqual(hands.tools.last?.asked, [.undo()])
            XCTAssertEqual(news.all, [])
        }
    }

    func testALateAnswerIsUnknown() async {
        let (_tool, hands, _) = await started()
        XCTAssertEqual(hands.seconds, [ProcessLabOpening.patience])
        hands.alarm?()
        XCTAssertEqual(hands.made, [.unknown])
        hands.say(.none)
        await settle()
        XCTAssertEqual(hands.made, [.unknown], "what comes later does not count")
        XCTAssertEqual(hands.tools.count, 1)
        withExtendedLifetime(_tool) {}
    }

    func testACancelAndAStopEndTheWait() async {
        for isCancel in [true, false] {
            let (tool, hands, news) = await started()
            if isCancel { tool.cancel() } else { tool.stop() }
            guard case .over(let over)? = news.all.last else { return XCTFail("nothing was said") }
            XCTAssertEqual(over.kind, isCancel ? .cancelled : .stopped)
            XCTAssertTrue(hands.beat == nil)
            hands.say(.none)
            hands.alarm?()
            tool.start()
            tool.stop()
            await settle()
            XCTAssertEqual(hands.made, [], "no tool is made any more")
            XCTAssertEqual(news.all.count, 1, "said once")
        }
    }

    /// The program ended, or another one took its place, while the sessions were asked.
    func testTheProgramIsLookedAtAgainAfterTheWait() async {
        let (tool, hands, news) = await started()
        hands.isThere = false
        hands.say(.none)
        await eventually("over") { !news.all.isEmpty }
        XCTAssertEqual(news.all, [.over(MemoryOver(.ended, ProcessLabSession.notTheChosen))])
        withExtendedLifetime(tool) {}

        final class Looks: @unchecked Sendable { var count = 0 }        // on the main thread only
        let looks = Looks(), chosen = LabSessionRig.program(7), over = News()
        let calls = ProcessLabToolCalls(numbers: { _ in .init(unique: 9, version: 3) }, start: { _ in looks.count += 1; return looks.count == 1 ? 10_000_005 : 11_000_005 },
                                        path: { _ in chosen.path }, session: { _ in .none })
        let made = ProcessLabToolCalls.maker(calls, program: "/opt/example/none")(chosen) { over.all.append($0) }
        XCTAssertTrue(made is ProcessLabOpening)
        made?.start()
        await eventually("over") { !over.all.isEmpty }
        XCTAssertEqual(over.all, [.over(MemoryOver(.ended, ProcessLabSession.notTheChosen))])
        XCTAssertEqual(looks.count, 2)
    }

    /// The window is closed, or the extension turned off, while the sessions are asked.
    func testTheSessionEndsTheWait() async {
        let hands = Hands(), clock = ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() })
        let session = ProcessLabSession(clock: clock) { _, news in
            ProcessLabOpening(ask: { await withCheckedContinuation { hands.waiting.append($0) } }, clock: clock, turns: ProcessLabTurns(), news: news) { session, _ in hands.made.append(session); return nil }
        }
        for isCancel in [true, false] {
            session.open(LabSessionRig.program(7))
            await eventually("it asks") { !hands.waiting.isEmpty }
            XCTAssertEqual(session.state, .opening)
            if isCancel { session.cancelOpening() } else { session.close() }
            await eventually("closed") { session.state == .none }
            hands.say(.none)
            await settle()
            XCTAssertEqual(hands.made, [])
        }
    }
}

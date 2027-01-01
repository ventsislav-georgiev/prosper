import Foundation
import ProsperControl
import ProsperEngineKernel
import XCTest
@testable import ProsperApp

/// #2646 (docs/prosper-as-library.md section 3 step 13, phase 1): the ctl framework is the ProsperControl target and
/// product. The registry's types, the server, the CLI client and the depth check live in Sources/ProsperControl; Prosper's
/// commands (`standard()` and every handler) and its change log stay in ProsperApp. These rows pin where each part lives,
/// the boundary (Foundation and the kernel only, no UI word, only the host API public), both manifests, the three ports
/// (the change log, the sender it names, the off switch) and that a host serves its own command with no app type.
/// Every socket lives under tempDir(); no row runs dch.
final class ProsperControlTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let controlDir = appDir.appendingPathComponent("Sources/ProsperControl", isDirectory: true)

    static let controlFiles = ["CallerSession.swift", "ControlCLI.swift", "ControlChange.swift", "ControlDepth.swift", "ControlRegistry.swift", "ControlServer.swift"]
    static let movedTypes = ["CallerSession", "ControlJSON", "ControlRequest", "ControlReply", "ControlError", "ControlArg", "ControlCommand",
                             "ControlRegistry", "ControlServer", "ControlCLI", "ControlDepth", "ControlChangeLog", "ControlChange"]
    /// The public declarations, per file in source order: what a host needs to serve its own commands.
    static let publicAPI = [
        "ControlRegistry.swift": ["enum ControlJSON", "init", "func encode", "struct ControlError", "let message", "let code", "init",
                                  "struct ControlArg", "init", "struct ControlCommand", "var endsWithCaller", "init", "protocol ControlChangeLog",
                                  "struct ControlRegistry", "var changeLog", "var sender", "var from", "var sessionFolders", "var offMessage", "init",
                                  "func register", "func registerDescribe"],   // #2740: describe, for a host's registry
        // #2728: the change helper, so a host builds its state-changing commands as Prosper does
        "ControlChange.swift": ["struct ControlChange", "var summary", "var result", "var verb", "var object", "var note",
                                "var undo", "var target", "var body", "var session", "var host", "init",   // #3280: host
                                "var undoRefused", "func runUndo", "func change"],
        "ControlServer.swift": ["class ControlServer", "init", "func start", "func stop"],
    ]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.controlDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: appDir.appendingPathComponent(path), encoding: .utf8)
    }

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    // MARK: Where each part lives

    /// The framework's files are in ProsperControl, and ProsperApp declares none of its types (a copy left in the app
    /// would compile beside the moved one). The app keeps `standard()` and the change log's conformance.
    func testTheFrameworkLivesInProsperControlAndTheAppDeclaresNone() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.controlFiles)
        let app = Self.appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
        let all = (FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        var decls: [String] = []
        let moved = try Regex("\\b(?:struct|enum|class|actor|protocol|typealias)\\s+(\(Self.movedTypes.joined(separator: "|")))\\b").wordBoundaryKind(.simple)
        for f in all {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: moved) { decls.append("\(f.lastPathComponent): \(text[m.range])") }
        }
        XCTAssertEqual(decls, [], "declared once, in ProsperControl")
        let half = Self.code(try Self.source("Sources/ProsperApp/Control/ControlRegistry.swift"))
        for kept in ["extension ControlRegistry {", "static func standard() -> ControlRegistry {", "var changes: ControlChanges {",
                     "extension ControlChanges: ControlChangeLog {", "extension ControlServer {", "static func startShared() {"] {
            XCTAssertTrue(half.contains(kept), kept)
        }
    }

    // MARK: The boundary

    /// ProsperControl imports Foundation, Darwin, os and the kernel only, names no AppKit, SwiftUI or app type, and
    /// declares public exactly the host API (nothing `open`).
    func testTheFrameworkImportsNoUIAndDeclaresOnlyTheHostAPIPublic() throws {
        let allowed: Set<String> = ["Foundation", "Darwin", "os", "os.log", "ProsperEngineKernel"]
        let ui = /\b(AppKit|SwiftUI|NSApp|NSApplication|NSWorkspace|NSScreen|NSWindow|NSPanel|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel|Color|View|ProsperApp|ControlChanges|ControlSessions|ControlNotices|AppInfo|Preferences)\b/.wordBoundaryKind(.simple)
        let files = try files()
        XCTAssertEqual(files.count, Self.controlFiles.count, "the guard read ProsperControl")
        var imports: [String] = [], hits: [String] = [], publics: [String: [String]] = [:], seen = 0, packaged = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: ui) { hits.append("\(f.lastPathComponent): \(m.1)") }
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|mutating\s+|nonisolated(?:\(unsafe\))?\s+|private\(set\)\s+)*(?:let|var|func|init|struct|enum|protocol)\b/.wordBoundaryKind(.simple)).count
            for m in text.matches(of: /\b(?:public|open)\s+(?:(?:static|final|indirect|mutating|nonisolated|convenience|package\(set\))\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b\s*(\w*)/.wordBoundaryKind(.simple)) {
                publics[f.lastPathComponent, default: []].append(m.2.isEmpty ? String(m.1) : "\(m.1) \(m.2)")
            }
            XCTAssertFalse(text.contains("open "), "\(f.lastPathComponent): nothing open")
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperControl builds without AppKit, SwiftUI or ProsperApp")
        XCTAssertEqual(hits, [], "no UI or app type in ProsperControl")
        XCTAssertTrue(packaged > 40, "the guard read the declarations")
        XCTAssertEqual(publics, Self.publicAPI, "public: only what a host needs to serve its own commands")
    }

    /// Both manifests declare the target over the kernel only; the root has its product; ProsperApp and the rows depend
    /// on it; since #2736 the umbrella does too (it registers its components' commands).
    func testBothManifestsDeclareTheTargetAndTheRootItsProduct() throws {
        let app = try Self.source("Package.swift")
        let target = try XCTUnwrap(app.firstMatch(of: /\.target\(\s*name: "ProsperControl",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel""#)
        let appTarget = try XCTUnwrap(app.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(appTarget.1.contains(#""ProsperControl","#), "ProsperApp depends on ProsperControl")
        let tests = try XCTUnwrap(app.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperControl","#), "the rows import ProsperControl")
        let umbrella = try XCTUnwrap(app.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        // #2736: the umbrella registers its components' ctl commands (Engine.registerControlCommands), so it links it.
        XCTAssertTrue(umbrella.1.contains(#""ProsperControl""#), "in the umbrella since #2736")

        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains(#".library(name: "ProsperControl", targets: ["ProsperControl"])"#), "the root product")
        let rootTarget = try XCTUnwrap(root.firstMatch(of: /\.target\(\s*name: "ProsperControl",\s*dependencies: \[([^\]]*)\],\s*path: "app\/Sources\/ProsperControl"\s*\)/))
        XCTAssertEqual(String(rootTarget.1), #""ProsperEngineKernel""#)
    }

    // MARK: The host API

    /// A host registers its own command with the public API only and runs a request through the registry's reply
    /// path: checked arguments reach `run`, a bad one is refused before it. No app type is named.
    @MainActor
    func testAHostRegistersACommandAndTheReplyPathRunsIt() async {
        var r = ControlRegistry()
        r.register(ControlCommand(name: "echo", summary: "Echo the text back.",
                                  args: ["text": ControlArg(type: "string", required: true, summary: "what to echo")],
                                  mutates: false) { _, a in
            guard case .string(let s)? = a["text"] else { throw ControlError("no text") }
            return .string("echo: " + s)
        })
        let registry = r
        let ok = await registry.reply(to: Data(#"{"cmd":"echo","args":{"text":"hi"}}"#.utf8))
        XCTAssertEqual(ok.ok, true)
        XCTAssertEqual(ok.result, .string("echo: hi"))
        let bad = await registry.reply(to: Data(#"{"cmd":"echo","args":{"text":1}}"#.utf8))
        XCTAssertEqual(bad.error, "argument 'text' must be string, got number")
        let unknown = await registry.reply(to: Data(#"{"cmd":"nope"}"#.utf8))
        XCTAssertEqual(unknown.ok, false)
    }

    /// #2785: a thrown ControlError's code reaches the reply and its line as `code`; an error without one has no `code`
    /// key (the line is as before), and a reply line without `code` (an older Prosper's) still decodes, code nil.
    @MainActor
    func testARefusalsCodeReachesTheWireAndAnUncodedOneHasNoKey() async throws {
        XCTAssertEqual(ControlError("x").code, nil as String?, "the one-argument init compiles unchanged and has no code")
        var r = ControlRegistry()
        r.register(ControlCommand(name: "host.busy", summary: "Busy.", args: [:], mutates: false) { _, _ in
            throw ControlError("Another answer is in flight. Try again in a moment", code: "busy")
        })
        r.register(ControlCommand(name: "host.plain", summary: "Plain.", args: [:], mutates: false) { _, _ in
            throw ControlError("no")
        })
        let registry = r
        let busy = await registry.reply(to: Data(#"{"cmd":"host.busy"}"#.utf8))
        XCTAssertEqual(busy, ControlReply(ok: false, result: nil, error: "Another answer is in flight. Try again in a moment", code: "busy"))
        XCTAssertEqual(String(decoding: busy.line, as: UTF8.self),
                       #"{"code":"busy","error":"Another answer is in flight. Try again in a moment","ok":false}"# + "\n")
        let plain = await registry.reply(to: Data(#"{"cmd":"host.plain"}"#.utf8))
        XCTAssertEqual(String(decoding: plain.line, as: UTF8.self), #"{"error":"no","ok":false}"# + "\n", "no code key")
        let old = try JSONDecoder().decode(ControlReply.self, from: Data(#"{"error":"no","ok":false}"#.utf8))
        XCTAssertEqual(old, ControlReply(ok: false, result: nil, error: "no"))
        XCTAssertTrue(old.code == nil)
        let coded = try JSONDecoder().decode(ControlReply.self, from: busy.line)
        XCTAssertEqual(coded.code, "busy", "the line decodes back with its code")
    }

    /// #2740: a host's registry refuses a second command of a name it has: register returns false, the first stays and
    /// is what the reply path runs; describe (registerDescribe, public) lists the name once. standard() is the one that
    /// traps instead (its debug assert); a bare registry does not.
    @MainActor
    func testAHostsRegisterRefusesADuplicateAndKeepsTheFirst() async throws {
        var r = ControlRegistry()
        XCTAssertFalse(r.trapsOnDuplicate, "a host's registry reports a duplicate, it never traps")
        XCTAssertTrue(ControlRegistry.standard().trapsOnDuplicate, "Prosper's traps in debug")
        ControlRegistry.registerDescribe(&r)
        XCTAssertTrue(r.register(ControlCommand(name: "host.hello", summary: "First.", args: [:], mutates: false) { _, _ in .string("first") }))
        XCTAssertFalse(r.register(ControlCommand(name: "host.hello", summary: "Second.", args: [:], mutates: false) { _, _ in .string("second") }))
        let registry = r
        let hello = await registry.reply(to: Data(#"{"cmd":"host.hello"}"#.utf8))
        XCTAssertEqual(hello.result, .string("first"), "the first stays")
        let all = await registry.reply(to: Data(#"{"cmd":"describe"}"#.utf8))
        guard case .object(let o)? = all.result, case .array(let rows)? = o["commands"] else { return XCTFail("\(all)") }
        let names = rows.compactMap { if case .object(let e) = $0, case .string(let n)? = e["name"] { return n } else { return nil } }
        XCTAssertEqual(names, ["describe", "host.hello"])
        XCTAssertEqual(try registry.describe(command: "host.hello"),
                       .object(["name": .string("host.hello"), "summary": .string("First."), "mutates": .bool(false),
                                "args": .object(["type": .string("object"), "properties": .object([:]), "required": .array([])])]))
    }

    /// The same host command over the public server on a temp socket: start, one request through the CLI client, stop.
    @MainActor
    func testAHostServesItsCommandOnItsOwnSocket() async {
        var r = ControlRegistry()
        r.register(ControlCommand(name: "hello", summary: "Say hello.", args: [:], mutates: false) { _, _ in .string("hello") })
        let path = tempDir("ctlh").appendingPathComponent("c.sock").path
        let server = ControlServer(path: path, registry: r)
        XCTAssertTrue(server.start(), "server did not start at \(path)")
        let out = await Task.detached { ControlCLI.run(["hello"], socketPath: path) }.value
        server.stop()
        XCTAssertEqual(out.code, 0, "\(out)")
        XCTAssertEqual(out.stdout, #"{"ok":true,"result":"hello"}"#)
    }

    // MARK: The ports

    /// The sender port: a state-changing request that names its session asks the registry's change log once for that
    /// session's shown title and hands it to the command; a read never asks.
    @MainActor
    func testAChangeAsksTheChangeLogForItsSenderAndAReadDoesNot() async {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: key) }
        let log = FakeChangeLog()
        var r = ControlRegistry()
        r.changeLog = log
        r.register(ControlCommand(name: "set", summary: "Change.", args: [:], mutates: true) { reg, _ in .string(reg.sender ?? "none") })
        r.register(ControlCommand(name: "get", summary: "Read.", args: [:], mutates: false) { reg, _ in .string(reg.sender ?? "none") })
        let registry = r
        let change = await registry.reply(to: Data(#"{"cmd":"set","from":"api"}"#.utf8))
        XCTAssertEqual(change.result, .string("API"), "\(change)")
        XCTAssertEqual(log.asked, ["api"])
        let read = await registry.reply(to: Data(#"{"cmd":"get","from":"api"}"#.utf8))
        XCTAssertEqual(read.result, .string("none"))
        XCTAssertEqual(log.asked, ["api"], "a read never looks the sender up")
    }

    /// The off switch: the host store's agentControlEnabled off refuses a state-changing command (it never runs) and
    /// still serves a read; unset is on.
    @MainActor
    func testTheOffSwitchRefusesAChangeAndServesARead() async {
        let key = EngineSettings.Key.agentControlEnabled
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: key) }
        let ran = ControlRunCount()
        var r = ControlRegistry()
        r.register(ControlCommand(name: "set", summary: "Change.", args: [:], mutates: true) { _, _ in ran.n += 1; return .bool(true) })
        r.register(ControlCommand(name: "get", summary: "Read.", args: [:], mutates: false) { _, _ in .bool(true) })
        let registry = r
        EngineHost.current.defaults.set(false, forKey: key)
        let refused = await registry.reply(to: Data(#"{"cmd":"set"}"#.utf8))
        XCTAssertEqual(refused.error, "agent control is off", "a bare registry: the neutral text")
        XCTAssertEqual(ran.n, 0, "a refused change never runs")
        let read = await registry.reply(to: Data(#"{"cmd":"get"}"#.utf8))
        XCTAssertEqual(read.ok, true)
        EngineHost.current.defaults.removeObject(forKey: key)
        let allowed = await registry.reply(to: Data(#"{"cmd":"set"}"#.utf8))
        XCTAssertEqual(allowed.ok, true, "unset is on")
        XCTAssertEqual(ran.n, 1)
    }

    /// The change log port in the app: `changes` reads and sets the registry's port, so a change made through
    /// ControlCommand.change is recorded in the log the registry was given, not the shared one; a bare registry reads
    /// the shared log as before; standard() serves the shared log.
    @MainActor
    func testTheAppsChangesReadAndSetTheChangeLogPort() async {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: key) }
        XCTAssertTrue(ControlRegistry().changes === ControlChanges.shared, "a bare registry: the shared log")
        XCTAssertTrue(ControlRegistry.standard().changeLog === ControlChanges.shared, "standard() names the shared log")
        let changes = ControlChanges()
        changes.present = { _, _, _ in }
        var r = ControlRegistry()
        r.changes = changes
        XCTAssertTrue(r.changeLog === changes)
        r.register(.change(name: "color", summary: "Set a color.", args: [:]) { _, _ in ControlChange(summary: "color to blue") })
        let registry = r
        let reply = await registry.reply(to: Data(#"{"cmd":"color"}"#.utf8))
        XCTAssertEqual(reply.ok, true, "\(reply)")
        XCTAssertEqual(changes.entries.map(\.command), ["color"], "recorded in the registry's log")
    }

    // MARK: #2728 (step 13 phase 2, part 1): the host's refusal text, sender and change log

    /// n1: with the switch off a bare registry refuses with the neutral text, a host's own offMessage is what it sends,
    /// and standard() refuses with Prosper's Settings text (its wire text unchanged).
    @MainActor
    func testTheRefusalIsNeutralForAHostAndTheSettingsTextForStandard() async {
        let key = EngineSettings.Key.agentControlEnabled
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: key) }
        let set = ControlCommand(name: "host.set", summary: "Change.", args: [:], mutates: true) { _, _ in .bool(true) }
        var bare = ControlRegistry()
        bare.register(set)
        var own = bare
        own.offMessage = "remote control is off in Atrium"
        var standard = ControlRegistry.standard()
        standard.register(set)
        let (b, o, s) = (bare, own, standard)
        XCTAssertEqual(b.offMessage, "agent control is off")
        XCTAssertEqual(s.offMessage, ControlChanges.offError)
        EngineHost.current.defaults.set(false, forKey: key)
        let line = Data(#"{"cmd":"host.set"}"#.utf8)
        let neutral = await b.reply(to: line), hosts = await o.reply(to: line), prosper = await s.reply(to: line)
        XCTAssertEqual(neutral.error, "agent control is off", "a bare registry: no Settings in the text")
        XCTAssertEqual(hosts.error, "remote control is off in Atrium", "the registry's own offMessage")
        XCTAssertEqual(prosper.error, "agent control is off in Settings", "Prosper's wire text")
    }

    /// n2: a host command built with ControlCommand.change reads `registry.sender`: the change log's title for the
    /// request's `from`, nil with no `from`.
    @MainActor
    func testAHostChangeReadsTheSenderNamedByFrom() async {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: key) }
        var r = ControlRegistry()
        r.changeLog = FakeChangeLog()
        r.register(.change(name: "rename", summary: "Rename.") { reg, _ in
            ControlChange(summary: "renamed", result: .string(reg.sender ?? "none"))
        })
        let registry = r
        let named = await registry.reply(to: Data(#"{"cmd":"rename","from":"api"}"#.utf8))
        XCTAssertEqual(named.result, .string("API"), "\(named)")
        let anonymous = await registry.reply(to: Data(#"{"cmd":"rename"}"#.utf8))
        XCTAssertEqual(anonymous.result, .string("none"), "\(anonymous)")
    }

    /// n2: a host's change log receives `record` once per change, after it ran, with the command, the change (its undo
    /// kept) and the sender.
    @MainActor
    func testAHostChangeLogRecordsTheChangeWithItsSender() async {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: key) }
        let log = FakeChangeLog(), undone = ControlRunCount()
        var r = ControlRegistry()
        r.changeLog = log
        r.register(.change(name: "rename", summary: "Rename.") { _, _ in
            ControlChange(summary: "renamed to web", undo: { undone.n += 1 })
        })
        let registry = r
        let reply = await registry.reply(to: Data(#"{"cmd":"rename","from":"api"}"#.utf8))
        XCTAssertEqual(reply.ok, true, "\(reply)")
        XCTAssertEqual(log.recorded.map(\.line), ["rename: renamed to web by API"])
        log.recorded.last?.undo?()
        XCTAssertEqual(undone.n, 1, "the log holds the change's undo")
    }

    /// With no change log (a host's default) a change still runs and replies ok; nothing is recorded anywhere.
    @MainActor
    func testWithNoChangeLogAChangeStillRepliesOk() async {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: key) }
        let ran = ControlRunCount()
        var r = ControlRegistry()
        r.register(.change(name: "rename", summary: "Rename.") { _, _ in
            ran.n += 1
            return ControlChange(summary: "renamed", result: .string("done"))
        })
        let registry = r
        XCTAssertTrue(registry.changeLog == nil)
        let reply = await registry.reply(to: Data(#"{"cmd":"rename","from":"api"}"#.utf8))
        XCTAssertEqual(reply.ok, true, "\(reply)")
        XCTAssertEqual(reply.result, .string("done"))
        XCTAssertEqual(ran.n, 1)
    }
}

/// A host's change log: answers "API" for the session "api", records every lookup and every change.
@MainActor
private final class FakeChangeLog: ControlChangeLog {
    var asked: [String] = []
    var recorded: [(line: String, undo: (@MainActor () -> Void)?)] = []
    func sender(for session: String) -> String? {
        asked.append(session)
        return session == "api" ? "API" : nil
    }
    func record(command: String, change: ControlChange, sender: String?) {
        recorded.append(("\(command): \(change.summary) by \(sender ?? "nobody")", change.undo))
    }
}

@MainActor
private final class ControlRunCount { var n = 0 }

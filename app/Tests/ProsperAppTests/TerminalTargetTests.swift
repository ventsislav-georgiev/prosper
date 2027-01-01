import ProsperClipboard
import AppKit
import GhosttyTerminal
import XCTest
@testable import ProsperApp
import ProsperDCH
import ProsperTerminal

/// #2682 (docs/prosper-as-library.md section 3 step 6, phase 6a): ProsperTerminal is the Terminal component's internal
/// target. It depends on the kernel, ProsperDCH and ProsperCore only, builds without GhosttyTerminal, AppKit, SwiftUI or
/// ProsperApp, and declares nothing `public` (no product yet). These rows pin that boundary, the moved file (PtyChild),
/// the types split out of AgentWindow/AgentTerminal.swift, and the attach argv through the target's own API. The moved
/// code needed nothing of the app's, so the phase adds no seam: the last row pins that no wiring entry point exists.
/// #2698 (phase 6b): AgentTerminalCore (the controller's attach, phases, back-pressured drain and kept sessions) and the
/// screen seam (AgentTerminalScreen, AgentTerminalScreenEvents) moved too. The app reaches the core through instance hooks
/// its controller sets (no static seam, so no row saves one); the last rows drive the core with fakes.
/// #2697 (phase 6c): the libghostty screen, the host view and its slot moved too, with TerminalLook (the look a host
/// fills) and TerminalLanguage. ProsperTerminal now links GhosttyTerminal and AppKit; never SwiftUI or ProsperApp. What
/// the view needs of the app reaches it through the owner, overlay and row-drop protocols and instance hooks, inert by
/// default and filled by the app's AgentTerminalHostView.make; TerminalLook.backing is the one static (its row restores it).
/// #2705 (step 9c): the public API (TerminalView, TerminalKeep, TerminalLookProvider and TerminalLook's host fields) is
/// the one `public` part; testProsperTerminalDeclaresOnlyTheHostAPIPublic pins it, TerminalViewTests drives it.
final class TerminalTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let terminalDir = appDir.appendingPathComponent("Sources/ProsperTerminal", isDirectory: true)
    private static let prosperAppDir = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)

    /// Moved whole from ProsperApp (Server/PtyChild.swift).
    static let movedFiles = ["PtyChild.swift"]
    /// Everything ProsperTerminal holds: PtyChild and the Foundation-only top of AgentTerminal.swift.
    /// #2697: and the host view (with the screen and the slot) and the look.
    static let terminalFiles = ["AgentTerminalAttach.swift", "AgentTerminalCore.swift", "AgentTerminalHostView.swift",
                                "PtyChild.swift", "RemoteFiles.swift", "RemoteImage.swift",   // #3173
                                "TerminalKeep.swift", "TerminalLook.swift", "TerminalView.swift"]
    /// The types split out of AgentWindow/AgentTerminal.swift (and PtyChild), declared in ProsperTerminal only. #2697: the
    /// view's protocols and its link token are new; AgentTerminalFileLink.Token names the token.
    static let movedTypes = ["AgentClipboardRequest", "AgentGhosttyScreen", "AgentTerminalChild", "AgentTerminalCore",
                             "AgentTerminalHostOverlay", "AgentTerminalHostOwner", "AgentTerminalHostSlot",
                             "AgentTerminalHostView", "AgentTerminalIO", "AgentTerminalInbox", "AgentTerminalLinkToken",
                             "AgentTerminalRowDrop", "AgentTerminalScreen", "AgentTerminalScreenEvents", "AgentTerminalSpawn",
                             "AgentTerminalWriter", "PtyChild", "RemoteFiles", "RemoteImage", "RemoteImageSender",   // #3173
                             "TerminalKeep", "TerminalLanguage", "TerminalLook",
                             "TerminalLookProvider", "TerminalView"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.terminalDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    private func appFiles() -> [URL] {
        (FileManager.default.enumerator(at: Self.prosperAppDir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    // MARK: The target

    /// The moved file is in ProsperTerminal and gone from ProsperApp, and so are the split-out types (a copy left behind
    /// would shadow the target's and take the UI-free rule off it).
    func testTheMovedFilesAndTypesLiveInProsperTerminalAndAreGoneFromTheApp() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.terminalFiles)
        let app = appFiles()
        XCTAssertTrue(app.count > 100, "the guard walked ProsperApp")
        XCTAssertEqual(app.map(\.lastPathComponent).filter { Self.terminalFiles.contains($0) }, [], "no copy in ProsperApp")
        var decls: [String] = []
        for f in app {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /\b(?:protocol|struct|enum|class)\s+(\w+)/.wordBoundaryKind(.simple)) where Self.movedTypes.contains(String(m.1)) {
                decls.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertEqual(decls, [], "declared once, in ProsperTerminal")
        var declared: Set<String> = []
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /(?m)^(?:@\w+\s+)*(?:package|public)\s+(?:final\s+)?(?:protocol|struct|enum|class)\s+(\w+)/) { declared.insert(String(m.1)) }   // top level: nested types are their owner's
        }
        XCTAssertEqual(declared.sorted(), Self.movedTypes, "every moved type is ProsperTerminal's")
        // #2698 (6b): the controller stays in the app and owns a core. #2697 (6c): the libghostty screen, the host view, the
        // slot and the look's rules left; the app keeps its fill (AgentTerminalLook, AgentTerminalHostView.make).
        let terminal = Self.code(try String(contentsOf: Self.prosperAppDir.appendingPathComponent("AgentWindow/AgentTerminal.swift"),
                                            encoding: .utf8))
        for t in ["final class AgentTerminalController: ObservableObject",
                  "let core = AgentTerminalCore(makeScreen: { AgentGhosttyScreen($0) })", "enum AgentTerminalLook",
                  "static func make(frame: NSRect) -> AgentTerminalHostView", "struct AgentTerminalRepresentable: NSViewRepresentable",
                  "struct AgentTerminalPane: View", "struct AgentTerminalFindBar: View"] {
            XCTAssertTrue(terminal.contains(t), t)
        }
        // The view's bodies and the config rules left with it: no copy in the app.
        for t in ["ghostty_surface_read_text", "override func mouseDown(", "func confirmClipboard(", "TerminalConfiguration(startingFrom:",
                  "enum TerminalLanguage", "func hold(_ v: AgentTerminalHostView)"] {
            XCTAssertFalse(terminal.contains(t), t)
        }
        // The attach, the drain and the kept sessions left with the core: no copy of their bodies in the controller.
        for t in ["private func begin()", "private func start()", "private func keepShown()", "private func restore(",
                  "private func childExited(", "private func reconnectLater()", "private struct Kept", "box.unschedule()"] {
            XCTAssertFalse(terminal.contains(t), t)
        }
    }

    /// ProsperTerminal imports Foundation, Darwin, os, ProsperCore, the kernel and ProsperDCH, and (#2697, phase 6c) AppKit,
    /// UniformTypeIdentifiers, GhosttyTerminal and GhosttyKit for the host view; never SwiftUI or ProsperApp. It names no
    /// SwiftUI type and no app-wide AppKit object (the application, the workspace, screens, menus, alerts, panels, the
    /// general pasteboard): the view reaches those only through the host's hooks.
    func testProsperTerminalImportsNoUIAndNamesNoAppKitType() throws {
        let allowed: Set<String> = ["Foundation", "Darwin", "Darwin.crt_externs", "os", "os.log", "ProsperCore", "ProsperEngineKernel", "ProsperDCH",
                                    "AppKit", "UniformTypeIdentifiers", "GhosttyTerminal", "GhosttyKit",
                                    "ImageIO"]   // #3173: a pasted image read and made a PNG
        let ui = /\b(NSApp|NSApplication|NSRunningApplication|NSWorkspace|NSScreen|NSMenu|NSAlert|NSOpenPanel|NSViewRepresentable|ObservableObject|Color|View|general|ProsperApp|SwiftUI)\b/.wordBoundaryKind(.simple)
        let files = try files()
        XCTAssertEqual(files.count, Self.terminalFiles.count, "the guard read ProsperTerminal")
        var imports: [String] = [], hits: [String] = [], seen = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: ui) { hits.append("\(f.lastPathComponent): \(m.1)") }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperTerminal builds without SwiftUI or ProsperApp")
        XCTAssertEqual(hits, [], "no SwiftUI type and no app-wide AppKit object in ProsperTerminal")
    }

    /// Package.swift: the target depends on exactly the kernel, ProsperDCH and ProsperCore, ProsperApp and the tests
    /// depend on it, and the package still has no product. #2697: and GhosttyTerminal; besides ProsperApp (its look's
    /// fill) no other target names libghostty-spm, so a target that does not link ProsperTerminal links no libghostty.
    func testThePackageWiresProsperTerminalAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperTerminal",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(String(target.1).replacing(/\s+/, with: " "), #""ProsperEngineKernel", "ProsperDCH", .product(name: "ProsperCore", package: "Core"), .product(name: "GhosttyTerminal", package: "libghostty-spm")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperTerminal","#), "ProsperApp depends on ProsperTerminal")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperTerminal""#), "the rows import ProsperTerminal")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
        XCTAssertEqual(pkg.matches(of: /\.product\(name: "GhosttyTerminal", package: "libghostty-spm"\)/).count, 2,
                       "ProsperTerminal and ProsperApp only")
        XCTAssertTrue(app.1.contains(#".product(name: "GhosttyTerminal", package: "libghostty-spm")"#), "the app's look fill")
    }

    /// #2705 (step 9c): docs 2.2's Terminal API, exactly: TerminalView, TerminalLook's host fields and init, the
    /// TerminalLookProvider protocol and TerminalKeep. Everything else stays `package`; nothing is `open`.
    static let publicAPI = [
        "TerminalKeep.swift: class TerminalKeep", "TerminalKeep.swift: let limit", "TerminalKeep.swift: init",
        "TerminalKeep.swift: var keys", "TerminalKeep.swift: func keep", "TerminalKeep.swift: func take",
        "TerminalKeep.swift: func removeAll",
        "TerminalLook.swift: struct TerminalLook", "TerminalLook.swift: var background", "TerminalLook.swift: var foreground",
        "TerminalLook.swift: var palette", "TerminalLook.swift: var colourSpace", "TerminalLook.swift: var lines",
        "TerminalLook.swift: var fontFamily", "TerminalLook.swift: var cursorStyle", "TerminalLook.swift: init",
        "TerminalView.swift: protocol TerminalLookProvider", "TerminalView.swift: class TerminalView",
        "TerminalView.swift: var onExit", "TerminalView.swift: var onTitle", "TerminalView.swift: var look",
        "TerminalView.swift: var fontSize", "TerminalView.swift: init", "TerminalView.swift: init", "TerminalView.swift: init",
        "TerminalView.swift: func follow", "TerminalView.swift: func attach", "TerminalView.swift: func detach",
        "TerminalView.swift: func screenText",
    ]

    /// `public` only on the host API above (EngineTargetTests.publicDeclarations' rule, plus `convenience` and `required`
    /// inits), nothing `open`.
    func testProsperTerminalDeclaresOnlyTheHostAPIPublic() throws {
        var hits: [String] = [], packaged = 0
        for f in try files().sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+)?(?:let|var|func|init|struct|enum)\b/.wordBoundaryKind(.simple)).count
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|class|convenience|required|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b[ \t]*(\w*)/.wordBoundaryKind(.simple)) {
                let decl = "\(m.2) \(m.3)".trimmingCharacters(in: .whitespaces)
                hits.append("\(f.lastPathComponent): \(m.1 == "open" ? "open " : "")\(decl)")
            }
        }
        XCTAssertTrue(packaged > 20, "the guard read the declarations")
        XCTAssertEqual(hits, Self.publicAPI, "public: the host API only")
    }

    // MARK: The attach argv through the target's API (no dch runs: values only)

    /// A local key attaches `-E -a <name>` with the key's dir in DCH_SOCKET_DIR; a remote key (`@host`) attaches
    /// `-E --host <host> -a <name>` with no socket dir; the shim-less backend attach is dch's own argv.
    func testTheAttachArgvIsTheTargetsOwn() {
        let env = ["PATH": "/usr/bin"]
        let local = AgentSessionKey(dir: "/Users/example/.dch", name: "api")
        let a = AgentTerminalSpawn.attach(local, cols: 80, rows: 24, dch: "/Users/example/bin/dch", env: env)
        XCTAssertEqual(a, AgentTerminalSpawn(exe: "/Users/example/bin/dch", args: ["-E", "-a", "api"],
                                             env: ["PATH": "/usr/bin", "DCH_SOCKET_DIR": "/Users/example/.dch"], cols: 80, rows: 24))
        let remote = AgentTerminalSpawn.remoteKey(host: "mini", name: "api-qa")
        XCTAssertEqual(AgentTerminalSpawn.remoteHost(remote), "mini")
        XCTAssertTrue(AgentTerminalSpawn.remoteHost(local) == nil)
        let r = AgentTerminalSpawn.attach(remote, cols: 100, rows: 30, dch: "/Users/example/bin/dch", env: env)
        XCTAssertEqual(r.args, ["-E", "--host", "mini", "-a", "api-qa"])
        XCTAssertEqual(r.env, env, "no socket dir for a remote attach")
        XCTAssertEqual([r.cols, r.rows], [100, 30])
        let b = AgentTerminalSpawn.backendAttach(remote, cols: 100, rows: 30, shim: nil)
        XCTAssertEqual(b.args, ["-E", "--host", "mini", "-a", "api-qa"])
    }

    /// `--scrollback n` goes after dch's argv, and never onto a shim's `attach NAME` (interface 1.0 has none).
    func testScrollbackSkipsTheShimsAttach() {
        let dch = AgentTerminalSpawn(exe: "/Users/example/bin/dch", args: ["-E", "-a", "api"], env: [:], cols: 80, rows: 24)
        XCTAssertEqual(dch.scrollback(500).args, ["-E", "-a", "api", "--scrollback", "500"])
        XCTAssertEqual(dch.scrollback(nil), dch)
        let shim = AgentTerminalSpawn(exe: "/Users/example/bin/shim", args: ["attach", "api"], env: [:], cols: 80, rows: 24)
        XCTAssertEqual(shim.scrollback(500), shim)
    }

    /// The writer reaches a child through the target's seam, holding keys until release, in order.
    func testTheWriterHoldsAndReleasesThroughTheChildSeam() {
        final class Recorder: AgentTerminalChild, @unchecked Sendable {
            private let lock = NSLock()
            private var _bytes: [UInt8] = []
            var bytes: [UInt8] { lock.withLock { _bytes } }
            func run() {}
            func write(_ bytes: [UInt8]) { lock.withLock { _bytes += bytes } }
            func resize(cols: Int, rows: Int) {}
            func redraw() {}
            func terminate() {}
        }
        let child = Recorder()
        XCTAssertTrue(child.clientPid == nil, "the seam's default: a fake has no client pid")
        let writer = AgentTerminalWriter()
        writer.child = child
        writer.hold()
        writer.send([1, 2])
        writer.flush()
        XCTAssertEqual(child.bytes, [], "held until release")
        writer.release()
        writer.send([3])
        writer.flush()
        XCTAssertEqual(child.bytes, [1, 2, 3])
    }

    /// No seam: the moved code needed nothing of the app's, so there is no ProsperTerminalWiring, and the launch wiring
    /// (ProsperDCHWiring.install()) names nothing of ProsperTerminal's.
    func testThePhaseAddsNoSeam() throws {
        var wiring: [String] = []
        for f in try files() + appFiles() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            if text.contains("ProsperTerminalWiring") { wiring.append(f.lastPathComponent) }
        }
        XCTAssertEqual(wiring, [], "no wiring entry point")
        var statics: [String] = [], owned: [String] = []
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /(?:\b(\w+)\s+)?\bstatic\s+var\s+(\w+)/.wordBoundaryKind(.simple)) {
                let entry = "\(f.lastPathComponent): \(m.2)"
                if m.1 == "private" || m.1 == "fileprivate" { owned.append(entry) } else { statics.append(entry) }
            }
        }
        // #2697 (6c): TerminalLook.backing, the scale of the screen the terminals were last shown on (moved from the app;
        // testTheBackingIsTheOneStaticAndRowsRestoreIt saves and restores it).
        XCTAssertEqual(statics, ["TerminalLook.swift: backing"], "one static seam in ProsperTerminal")
        // #2698: the core's one private static var is the keep order across a window's panes (no row installs it).
        XCTAssertEqual(owned, ["AgentTerminalCore.swift: keptTick"])
    }

    // MARK: #2698 (6b): the core through the target's API (fakes only: no pty, no dch, no libghostty)

    private static let api = AgentSessionKey(dir: "/Users/example/.dch", name: "api")
    private static let apiQA = AgentSessionKey(dir: "/Users/example/.dch", name: "api-qa")

    @MainActor private final class FakeScreen: AgentTerminalScreen {
        var fed: [[UInt8]] = []
        func feed(_ bytes: [UInt8]) { fed.append(bytes) }
    }

    private final class FakeChild: AgentTerminalChild, @unchecked Sendable {
        private let lock = NSLock()
        private var _terminated = 0
        var terminated: Int { lock.withLock { _terminated } }
        func run() {}
        func write(_ bytes: [UInt8]) {}
        func resize(cols: Int, rows: Int) {}
        func redraw() {}
        func terminate() { lock.withLock { _terminated += 1 } }
    }

    /// One core with fakes: every attach gets a fresh screen, child and io (newest last); no timer fires.
    @MainActor private final class Rig {
        var screens: [FakeScreen] = []
        var events: [AgentTerminalScreenEvents] = []
        var children: [FakeChild] = []
        var ios: [AgentTerminalIO] = []
        var published: [AgentTerminalCore.Published] = []
        var kept: [AnyObject?] = [], restored: [AnyObject?] = []
        let core: AgentTerminalCore

        init() {
            core = AgentTerminalCore(makeScreen: { _ in FakeScreen() })
            core.makeScreen = { [unowned self] e in
                let s = FakeScreen()
                self.screens.append(s)
                self.events.append(e)
                return s
            }
            core.spawn = { [unowned self] _, io in
                let c = FakeChild()
                self.children.append(c)
                self.ios.append(io)
                return c
            }
            core.request = { _, cols, rows in AgentTerminalSpawn(exe: "/bin/cat", args: [], env: [:], cols: cols, rows: rows) }
            core.passiveShim = { nil }
            core.after = { _, _ in }
            core.probeOffMain = false
            core.clientVersion = { _ in nil }
            core.knownVersion = { _ in nil }
            core.published = { [unowned self] in self.published.append($0) }
            core.keeping = { [unowned self] in self.kept.append($0) }
            core.restoring = { [unowned self] in self.restored.append($0) }
        }

        /// Attach `key` and bring it live: the view's grid, then the screen's report of it at this attach's generation.
        func live(_ key: AgentSessionKey) {
            core.attach(key, leave: .end)
            core.gridChanged(cols: 80, rows: 24)
            core.gridChanged(cols: 80, rows: 24, generation: core.generation)
        }
    }

    /// Runs the main queue until `done` holds or two seconds pass.
    @MainActor private func spin(_ done: () -> Bool) {
        let end = Date().addingTimeInterval(2)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// The core's drain feeds what the pump handed over, holds it while the renderer reports a backlog and feeds it once
    /// the backlog ends; the drain that reveals is the only one that sets `revealed` (#2482: one publish, not one a frame).
    @MainActor func testTheCoreDrainsAndHoldsBytesWhileTheRendererIsBacklogged() throws {
        let rig = Rig()
        rig.live(Self.api)
        XCTAssertEqual(rig.core.phase, .live)
        let io = try XCTUnwrap(rig.ios.last), screen = try XCTUnwrap(rig.screens.last), events = try XCTUnwrap(rig.events.last)
        io.output([65])
        spin { screen.fed.count == 1 }
        XCTAssertEqual(screen.fed, [[65]])
        XCTAssertTrue(rig.core.revealed)
        let reveals = rig.published.filter { $0 == .revealed }.count
        events.backlog(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))   // the backlog's main hop
        io.output([66])
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(screen.fed, [[65]], "held while backlogged")
        events.backlog(false)
        spin { screen.fed.count == 2 }
        XCTAssertEqual(screen.fed, [[65], [66]], "fed once the backlog ended")
        XCTAssertEqual(rig.published.filter { $0 == .revealed }.count, reveals, "a revealed pane's drain sets no reveal")
    }

    /// A switch keeps the shown live session (its host view handed back through `keeping`), its output waits unparsed,
    /// and a switch back restores it whole (the same screen and host, `restoring`) and feeds what arrived meanwhile. A
    /// teardown (attach nil, .end) ends every client.
    @MainActor func testTheCoreKeepsASwitchedAwaySessionAndRestoresItWhole() throws {
        let rig = Rig()
        let token = NSObject()
        rig.live(Self.api)
        rig.core.host = token
        let ioA = try XCTUnwrap(rig.ios.last), screenA = try XCTUnwrap(rig.screens.last), childA = try XCTUnwrap(rig.children.last)
        rig.live(Self.apiQA)
        XCTAssertEqual(rig.core.keptKeys, [Self.api])
        XCTAssertTrue(rig.kept.count == 1 && rig.kept.last.flatMap { $0 } === token, "the shown host went with the kept one")
        XCTAssertTrue(rig.core.host == nil)
        XCTAssertEqual(rig.core.phase, .live)
        XCTAssertEqual(childA.terminated, 0, "kept, not ended")
        ioA.output([7])
        spin { rig.core.keptDrains == 1 }
        XCTAssertEqual(rig.core.keptDrains, 1)
        XCTAssertEqual(screenA.fed, [], "a kept session's bytes wait unparsed")
        XCTAssertEqual(rig.core.keptInboxBytes, 1)
        rig.core.attach(Self.api, leave: .end)
        XCTAssertEqual(rig.core.phase, .live, "restored at once, no new attach")
        XCTAssertTrue(rig.core.screen === screenA)
        XCTAssertTrue(rig.core.host === token && rig.restored.last.flatMap { $0 } === token)
        XCTAssertEqual(screenA.fed, [[7]], "what arrived meanwhile is fed")
        XCTAssertEqual(rig.core.keptKeys, [Self.apiQA])
        XCTAssertEqual(rig.children.count, 2, "no third client")
        rig.core.attach(nil, leave: .end)
        XCTAssertEqual(rig.core.keptKeys, [])
        XCTAssertEqual(rig.children.map(\.terminated), [1, 1], "the shown and the kept client end")
        XCTAssertEqual(rig.core.phase, .idle)
    }

    /// Past `keptCap` attached, the oldest kept client ends (one per switch); a cap of 1 keeps nothing (every switch
    /// detaches, as before #1782).
    @MainActor func testTheCoreEndsTheOldestKeptClientPastTheCap() throws {
        let rig = Rig()
        rig.core.keptCap = 2
        rig.live(Self.api)
        rig.live(Self.apiQA)
        rig.live(AgentSessionKey(dir: "/Users/example/.dch", name: "web"))
        XCTAssertEqual(rig.core.keptKeys, [Self.apiQA], "shown + 1 kept")
        XCTAssertEqual(rig.children.map(\.terminated), [1, 0, 0], "the oldest kept client ended")
        let one = Rig()
        one.core.keptCap = 1
        one.live(Self.api)
        one.live(Self.apiQA)
        XCTAssertEqual(one.core.keptKeys, [])
        XCTAssertEqual(one.children.map(\.terminated), [1, 0])
        XCTAssertTrue(one.kept.isEmpty, "a detach hands no host back")
    }

    // MARK: #2697 (6c): the host view's hooks and the look (no window, no surface, no general pasteboard)

    /// TerminalLook.backing is the one static; AgentTerminalLook.backing forwards to it. Saved and restored.
    @MainActor func testTheBackingIsTheOneStaticAndRowsRestoreIt() {
        let saved = TerminalLook.backing
        defer { TerminalLook.backing = saved }
        AgentTerminalLook.backing = 1
        XCTAssertEqual(TerminalLook.backing, 1, "the app's name writes the target's value")
        XCTAssertTrue(TerminalLook.thicken(TerminalLook.backing) && AgentTerminalLook.thicken(1), "1x thickens")
        TerminalLook.backing = 2
        XCTAssertEqual(AgentTerminalLook.backing, 2)
        XCTAssertFalse(TerminalLook.thicken(2), "Retina keeps Ghostty's strokes")
    }

    /// A view made with no host fill reaches nothing of the app's: no overlay, owner or row drop, no cover, no refs, no
    /// link token, its own private pasteboard, libghostty's look and a 12 pt font, the plain chord letter.
    @MainActor func testTheViewsHooksAreInertByDefault() throws {
        let v = AgentTerminalHostView(frame: NSRect(x: 0, y: 0, width: 200, height: 100), overlay: nil)
        XCTAssertTrue(v.overlay == nil && v.hostOwner == nil && v.dropTarget == nil && v.rowType == nil)
        XCTAssertTrue(v.subviews.isEmpty, "no overlay over the grid")
        XCTAssertFalse(v.statsHidden)
        XCTAssertFalse(v.refsShown())
        XCTAssertFalse(v.openRef(nil, Self.api, "app/Sources/main.swift:1", 0))
        XCTAssertTrue(v.linkToken(0, "https://example.com/a") == nil)
        XCTAssertTrue(v.pasteboard() === AgentTerminalHostView.privatePasteboard)
        XCTAssertFalse(v.pasteboard() === Pasteboard.general, "never the app's pasteboard seam")
        XCTAssertEqual(v.fontPoints(), 12)
        let look = v.currentLook()
        XCTAssertTrue(look.background == nil && look.foreground == nil && look.palette.isEmpty && look.colourSpace == nil)
        XCTAssertTrue(look.lines.isEmpty && look.fontFamily == nil && look.cursorStyle == nil)
        let k = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                                               windowNumber: 0, context: nil, characters: "k", charactersIgnoringModifiers: "x",
                                               isARepeat: false, keyCode: 40))
        XCTAssertEqual(v.chordLetter(k), "x", "the key's characters without modifiers")
        v.refsShown = { true }
        XCTAssertFalse(v.refClick(at: CGPoint(x: 10, y: 10)), "no owner: no session to open a ref of")
    }

    /// The app's make fills every hook with Prosper's: the X-ray marks over the grid, sidebar rows as drops, the Pasteboard
    /// seam, Prosper's look and font size, the Agents window's chord rule, X-ray refs and the file-link token; the owner and
    /// the drop model read back as the app's types.
    @MainActor func testTheAppFillsTheViewsHooks() throws {
        let v = AgentTerminalHostView.make(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let marks = try XCTUnwrap(v.overlay as? XrayGridMarksView)
        XCTAssertTrue(marks.host === v && v.marks === marks && marks.superview === v)
        XCTAssertEqual(v.rowType, .agentRow)
        XCTAssertTrue(v.registeredDraggedTypes.contains(.agentRow), "a row drag reaches the view")
        XCTAssertTrue(v.pasteboard() === Pasteboard.general, "the app's pasteboard seam (a scratch one under XCTest)")
        XCTAssertEqual(v.fontPoints(), AgentTerminalController.fontSize)
        XCTAssertEqual(v.refsShown(), XrayRefLink.decorate())
        let line = "see https://example.com/a now"
        let token = try XCTUnwrap(v.linkToken(4, line))
        XCTAssertEqual(token, AgentTerminalFileLink.token(atColumn: 4, in: line))
        let k = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                                               windowNumber: 0, context: nil, characters: "k", charactersIgnoringModifiers: "x",
                                               isARepeat: false, keyCode: 40))
        XCTAssertEqual(v.chordLetter(k), AgentsNSWindow.chordLetter(k))
        XCTAssertEqual(v.chordLetter(k), "k", "the typed letter under Command (AgentsNSWindow's rule)")
        let look = v.currentLook()
        XCTAssertEqual(look.colourSpace, "display-p3")
        XCTAssertEqual(look.palette.count, 16)
        let c = AgentTerminalController()
        v.owner = c
        XCTAssertTrue(v.hostOwner === c && v.owner === c)
        v.owner = nil
        XCTAssertTrue(v.hostOwner == nil)
    }

    /// #2272 (#2720): the app's keysElsewhere is the Agents window's sidebar: a window whose sidebar holds the keys (one
    /// with no model counts as the sidebar, AgentsNSWindow.sidebarFocused) keeps them from a returning view; any other
    /// window does not. Old line that makes it red: make without `v.keysElsewhere = { ... sidebarFocused == true }`.
    @MainActor func testTheAppsKeysElsewhereIsTheAgentsSidebar() {
        let v = AgentTerminalHostView.make(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let agents = AgentsNSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled],
                                    backing: .buffered, defer: true)
        agents.isReleasedWhenClosed = false
        let plain = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled],
                             backing: .buffered, defer: true)
        plain.isReleasedWhenClosed = false
        defer { agents.close(); plain.close() }
        XCTAssertTrue(agents.sidebarFocused, "premise: no model, the sidebar holds the keys")
        XCTAssertTrue(v.keysElsewhere(agents), "the Agents window's sidebar has the keys: a returning view takes none")
        XCTAssertFalse(v.keysElsewhere(plain), "another window: nothing holds them on purpose")
        XCTAssertFalse(agents.isVisible || plain.isVisible, "never shown")
    }

    /// TerminalLook: a look's font, cursor and replacing lines reach the config; the rules are the same for every look;
    /// replacing lines take the theme away; Prosper's fill is its vivid palette in Display P3.
    @MainActor func testTheLookFillsTheConfigAndTheTheme() {
        let plain = TerminalLook()
        XCTAssertEqual(TerminalLook.configuration(plain), AgentTerminalLook.configuration)
        XCTAssertNotEqual(TerminalLook.configuration(TerminalLook(fontFamily: "Menlo")), TerminalLook.configuration(plain))
        XCTAssertNotEqual(TerminalLook.configuration(TerminalLook(cursorStyle: "bar")), TerminalLook.configuration(plain))
        XCTAssertNotEqual(TerminalLook.configuration(TerminalLook(lines: [("background", "#101010")])),
                          TerminalLook.configuration(plain))
        XCTAssertEqual(TerminalLook.theme(TerminalLook(background: "#000000", lines: [("background", "#101010")])),
                       TerminalTheme(), "replacing lines: no theme")
        let dark = AgentTerminalLook.look(colours: [], appearance: .dark)
        XCTAssertEqual(dark.background, "#000000")
        XCTAssertEqual(dark.palette, AgentTerminalLook.vivid(.dark).palette)
        XCTAssertEqual(TerminalLook.theme(dark), AgentTerminalLook.theme(colours: [], appearance: .dark))
        var noSpace = dark
        noSpace.colourSpace = nil
        XCTAssertNotEqual(TerminalLook.theme(dark), TerminalLook.theme(noSpace),
                          "the colour space is in the theme")
    }
}

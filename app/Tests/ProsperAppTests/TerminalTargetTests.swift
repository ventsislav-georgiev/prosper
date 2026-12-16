import XCTest
@testable import ProsperApp
import ProsperDCH
import ProsperTerminal

/// #2682 (docs/prosper-as-library.md section 3 step 6, phase 6a): ProsperTerminal is the Terminal component's internal
/// target. It depends on the kernel, ProsperDCH and ProsperCore only, builds without GhosttyTerminal, AppKit, SwiftUI or
/// ProsperApp, and declares nothing `public` (no product yet). These rows pin that boundary, the moved file (PtyChild),
/// the types split out of AgentWindow/AgentTerminal.swift, and the attach argv through the target's own API. The moved
/// code needed nothing of the app's, so the phase adds no seam: the last row pins that no wiring entry point exists.
final class TerminalTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let terminalDir = appDir.appendingPathComponent("Sources/ProsperTerminal", isDirectory: true)
    private static let prosperAppDir = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)

    /// Moved whole from ProsperApp (Server/PtyChild.swift).
    static let movedFiles = ["PtyChild.swift"]
    /// Everything ProsperTerminal holds: PtyChild and the Foundation-only top of AgentTerminal.swift.
    static let terminalFiles = ["AgentTerminalAttach.swift", "PtyChild.swift"]
    /// The types split out of AgentWindow/AgentTerminal.swift (and PtyChild), declared in ProsperTerminal only.
    static let movedTypes = ["AgentTerminalChild", "AgentTerminalIO", "AgentTerminalInbox", "AgentTerminalSpawn",
                             "AgentTerminalWriter", "PtyChild"]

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
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#////[^\n]*/#, with: "")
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
            for m in text.matches(of: /\b(?:protocol|struct|enum|class)\s+(\w+)/) where Self.movedTypes.contains(String(m.1)) {
                decls.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertEqual(decls, [], "declared once, in ProsperTerminal")
        var declared: Set<String> = []
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /\bpackage\s+(?:final\s+)?(?:protocol|struct|class)\s+(\w+)/) { declared.insert(String(m.1)) }
        }
        XCTAssertEqual(declared.sorted(), Self.movedTypes, "every moved type is ProsperTerminal's")
        // The renderer stays in the app until phase 6c.
        let terminal = Self.code(try String(contentsOf: Self.prosperAppDir.appendingPathComponent("AgentWindow/AgentTerminal.swift"),
                                            encoding: .utf8))
        for t in ["struct AgentTerminalScreenEvents", "protocol AgentTerminalScreen", "final class AgentGhosttyScreen",
                  "final class AgentTerminalController"] {
            XCTAssertTrue(terminal.contains(t), t)
        }
    }

    /// ProsperTerminal imports Foundation, Darwin, os, ProsperCore, the kernel and ProsperDCH only (no GhosttyTerminal,
    /// AppKit, SwiftUI or ProsperApp), and names no AppKit type.
    func testProsperTerminalImportsNoUIAndNamesNoAppKitType() throws {
        let allowed: Set<String> = ["Foundation", "Darwin", "os", "os.log", "ProsperCore", "ProsperEngineKernel", "ProsperDCH"]
        let ui = /\b(NSApp|NSApplication|NSRunningApplication|NSWorkspace|NSScreen|NSWindow|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel|Color|View|Ghostty\w*|InMemoryTerminalSession)\b/
        let files = try files()
        XCTAssertEqual(files.count, Self.terminalFiles.count, "the guard read ProsperTerminal")
        var imports: [String] = [], hits: [String] = [], seen = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /(?m)^\s*(?:@\w+\s+)*import\s+(?:(?:class|struct|enum|func|var|protocol)\s+)?([\w.]+)/) {
                seen += 1
                let name = String(m.1)
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: ui) { hits.append("\(f.lastPathComponent): \(m.1)") }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperTerminal builds without GhosttyTerminal, AppKit, SwiftUI or ProsperApp")
        XCTAssertEqual(hits, [], "no UI or libghostty type in ProsperTerminal")
    }

    /// Package.swift: the target depends on exactly the kernel, ProsperDCH and ProsperCore, ProsperApp and the tests
    /// depend on it, and the package still has no product.
    func testThePackageWiresProsperTerminalAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperTerminal",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", "ProsperDCH", .product(name: "ProsperCore", package: "Core")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperTerminal","#), "ProsperApp depends on ProsperTerminal")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperTerminal""#), "the rows import ProsperTerminal")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
    }

    /// `package` access at most, never `public` or `open` (public API is a later step).
    func testProsperTerminalDeclaresNothingPublic() throws {
        var hits: [String] = [], packaged = 0
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+)?(?:let|var|func|init|struct|enum)\b/).count
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|class|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(?:let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b/) {
                hits.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertTrue(packaged > 20, "the guard read the declarations")
        XCTAssertEqual(hits, [], "package access, not public")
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
        var statics: [String] = []
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /\bstatic\s+var\s+(\w+)/) { statics.append("\(f.lastPathComponent): \(m.1)") }
        }
        XCTAssertEqual(statics, [], "no installable static seam in ProsperTerminal")
    }
}

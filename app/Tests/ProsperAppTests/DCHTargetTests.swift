import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2689 (docs/prosper-as-library.md section 3 step 5, phase 5b): ProsperDCH is the DCH component's internal target. It
/// depends on the kernel and ProsperCore only, builds without AppKit, SwiftUI or ProsperApp, and declares nothing
/// `public` (no product yet). These rows pin that boundary, the moved files and the constants split out of
/// AgentModelEffort and SessionGroup, which stay in ProsperApp and forward.
final class DCHTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let dchDir = appDir.appendingPathComponent("Sources/ProsperDCH", isDirectory: true)

    /// The files ProsperDCH holds: the two moved whole from ProsperApp and the constants split out of it.
    static let movedFiles = ["AgentSession.swift", "DchListRow.swift"]
    static let dchFiles = ["AgentSession.swift", "DchListRow.swift", "DchNames.swift"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.dchDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#////[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    /// The moved files are in ProsperDCH and gone from ProsperApp (a copy left behind would not compile, but a rename
    /// back would, and would take the UI-free rule off it).
    func testTheMovedFilesLiveInProsperDCHAndAreGoneFromTheApp() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.dchFiles)
        let app = Self.appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
        let all = (FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        let left = all.map(\.lastPathComponent).filter { Self.dchFiles.contains($0) }
        XCTAssertEqual(left, [], "no copy in ProsperApp")
    }

    /// ProsperDCH imports Foundation, Darwin, os, ProsperCore and ProsperEngineKernel only, and names no AppKit type.
    func testProsperDCHImportsNoUIAndNamesNoAppKitType() throws {
        let allowed: Set<String> = ["Foundation", "Darwin", "os", "os.log", "ProsperCore", "ProsperEngineKernel"]
        let ui = /\b(NSApp|NSApplication|NSRunningApplication|NSWorkspace|NSScreen|NSWindow|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel|Color|View)\b/
        let files = try files()
        XCTAssertEqual(files.count, Self.dchFiles.count, "the guard read ProsperDCH")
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
        XCTAssertEqual(imports, [], "ProsperDCH builds without AppKit, SwiftUI or ProsperApp")
        XCTAssertEqual(hits, [], "no UI type in ProsperDCH")
    }

    /// Package.swift: the target depends on exactly the kernel and ProsperCore, ProsperApp and the tests depend on it,
    /// and the package still has no product.
    func testThePackageWiresProsperDCHAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperDCH",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperDCH","#), "ProsperApp depends on ProsperDCH")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperDCH""#), "the rows import ProsperDCH")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
    }

    /// `package` access at most, never `public` or `open` (public API is a later step).
    func testProsperDCHDeclaresNothingPublic() throws {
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

    // MARK: The constants split out of ProsperApp

    /// AgentModelEffort.maxModelLength and DchListRow.maxModelBytes are DchModelLimits' one value (128).
    func testTheModelCapIsTheDCHConstant() {
        XCTAssertEqual(DchModelLimits.maxModelLength, 128)
        XCTAssertEqual(AgentModelEffort.maxModelLength, DchModelLimits.maxModelLength)
        XCTAssertEqual(DchListRow.maxModelBytes, DchModelLimits.maxModelLength)
    }

    /// SessionGroup's name rules are DchGroupName's: the same caps and answers, and DchListRow.groupName judges by them.
    func testSessionGroupNameRulesAreTheDCHOnes() {
        XCTAssertEqual(SessionGroup.maxNameBytes, 32)
        XCTAssertEqual(SessionGroup.maxNameBytes, DchGroupName.maxNameBytes)
        XCTAssertEqual(SessionGroup.reservedKeys, ["sessions", "history"])
        XCTAssertEqual(SessionGroup.reservedKeys, DchGroupName.reservedKeys)
        for name in ["api", " API-qa ", "", "   ", "a=b", "tab\u{7}", "del\u{7F}", " Sessions ", "HISTORY",
                     String(repeating: "x", count: 32), String(repeating: "x", count: 33), "é" + String(repeating: "x", count: 30)] {
            XCTAssertEqual(SessionGroup.validName(name), DchGroupName.validName(name), name)
            XCTAssertEqual(SessionGroup.isReserved(name), DchGroupName.isReserved(name), name)
            XCTAssertEqual(SessionGroup.nameKey(name), DchGroupName.nameKey(name), name)
            XCTAssertEqual(DchListRow.groupName(name), DchGroupName.validName(name) ? name : "", name)
        }
        XCTAssertTrue(DchGroupName.validName(" api "))
        XCTAssertFalse(DchGroupName.validName(" Sessions "))
        XCTAssertFalse(DchGroupName.validName(String(repeating: "x", count: 33)))
        XCTAssertEqual(DchGroupName.nameKey(" API "), "api")
    }

    // MARK: The spelled-out inits

    /// The package inits take every stored property, in declaration order, with the defaults the memberwise ones had.
    func testTheSpelledOutInitsKeepTheMemberwiseDefaults() {
        let row = DchListRow(name: "api", alias: "", activityEpoch: 1, state: "idle", agents: 0)
        XCTAssertTrue(row.meta == nil && row.metaEpoch == 0 && row.version == "" && row.autoAllowed == nil && row.cwd == "")
        XCTAssertTrue(row.harness == "" && row.model == "" && row.effort == "" && row.subagents == nil && row.viewing == nil)
        XCTAssertTrue(row.shells == nil && row.agent == nil && row.group == nil && row.groupManual == nil)
        XCTAssertTrue(row.questions == nil && row.schedules == nil)
        let full = DchListRow(name: "api-qa", alias: "a", activityEpoch: 2, state: "working", agents: 3, metaEpoch: 4,
                              version: "1.2.3", cwd: "/Users/example", harness: "h", model: "m", effort: "high", viewing: "main",
                              agent: "claude", group: "g", groupManual: "gm", questions: 5, schedules: 6)
        XCTAssertEqual([full.name, full.alias, full.state, full.version, full.cwd, full.harness, full.model, full.effort],
                       ["api-qa", "a", "working", "1.2.3", "/Users/example", "h", "m", "high"])
        XCTAssertEqual([full.activityEpoch, full.agents, full.metaEpoch, full.questions ?? -1, full.schedules ?? -1], [2, 3, 4, 5, 6])
        XCTAssertEqual([full.viewing, full.agent, full.group, full.groupManual], ["main", "claude", "g", "gm"])

        let key = AgentSessionKey(dir: "/tmp/dch-501", name: "api")
        let s = AgentSession(key: key, alias: "", activity: 7, state: .working, agents: 1)
        XCTAssertTrue(s.meta == nil && s.version == "" && s.metaEpoch == 0 && s.autoAllowed == nil && s.claudeSessionID == nil)
        XCTAssertTrue(s.transcriptPath == nil && s.claudeForeground == nil && s.cwd == "" && s.fresh && s.model == nil)
        XCTAssertTrue(s.effort == nil && s.modelReadSize == nil && s.modelCarried == 0 && s.harness == "" && s.wireState == nil)
        XCTAssertTrue(s.pty == nil && s.subagents == nil && s.viewing == nil && s.shells.isEmpty && s.agent == nil)
        XCTAssertTrue(s.group == nil && s.groupManual == nil && s.questions == nil && s.schedules == nil)
        XCTAssertEqual(s.id, key)
        XCTAssertEqual(s.title, "api")
        let t = AgentSession(key: key, alias: "x", activity: 1, state: .idle, agents: 0, version: "1.0.0", metaEpoch: 2,
                             claudeSessionID: "c", transcriptPath: "/Users/example/t.jsonl", claudeForeground: false, cwd: "/w",
                             fresh: false, model: "opus", effort: "max", modelReadSize: 9, modelCarried: 1, harness: "h",
                             wireState: "idle", pty: AgentSessionPty(cols: 80, rows: 24, clients: 1), viewing: "main",
                             agent: "codex", group: "g", groupManual: "", questions: 3, schedules: 4)
        XCTAssertEqual([t.version, t.claudeSessionID, t.transcriptPath, t.cwd, t.model, t.effort, t.harness, t.wireState],
                       ["1.0.0", "c", "/Users/example/t.jsonl", "/w", "opus", "max", "h", "idle"])
        XCTAssertEqual([t.viewing, t.agent, t.group, t.groupManual], ["main", "codex", "g", ""])
        XCTAssertTrue(t.claudeForeground == false && !t.fresh && t.modelReadSize == 9 && t.modelCarried == 1 && t.metaEpoch == 2)
        XCTAssertTrue(t.pty == AgentSessionPty(cols: 80, rows: 24, clients: 1) && t.questions == 3 && t.schedules == 4)
        XCTAssertEqual(t.title, "x")

        let pr = DchSessionMeta.PR(url: "https://github.com/example/api/pull/1", repo: "example/api", num: 1, title: "t")
        XCTAssertTrue(pr.ci == nil && pr.review == nil && pr.threads == nil && pr.approvals == nil && pr.approvers.isEmpty)
        XCTAssertTrue(pr.comments == nil && pr.threadsTotal == nil && !pr.draft && !pr.conflict && !pr.autoMerge)
        let set = DchSessionMeta.PR(url: "u", repo: "r", num: nil, title: "", ci: .pass, review: .approved, threads: 1,
                                    approvals: 2, approvers: ["octocat"], comments: 3, threadsTotal: 4, draft: true,
                                    conflict: true, autoMerge: true)
        XCTAssertTrue(set.ci == .pass && set.review == .approved && set.threads == 1 && set.approvals == 2)
        XCTAssertTrue(set.approvers == ["octocat"] && set.comments == 3 && set.threadsTotal == 4 && set.draft && set.conflict && set.autoMerge)
    }
}

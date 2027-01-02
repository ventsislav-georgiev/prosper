import ProsperExtensionsMac
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
import ProsperEngineKernel

/// #2689 (docs/prosper-as-library.md section 3 step 5, phase 5b): ProsperDCH is the DCH component's internal target. It
/// depends on the kernel and ProsperCore only, builds without AppKit, SwiftUI or ProsperApp, and declares nothing
/// `public` (no product yet). These rows pin that boundary, the moved files and the constants split out of
/// AgentModelEffort and SessionGroup, which stay in ProsperApp and forward.
final class DCHTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let dchDir = appDir.appendingPathComponent("Sources/ProsperDCH", isDirectory: true)

    /// The files ProsperDCH holds: the two moved whole from ProsperApp and the constants split out of it.
    /// #2690 (phase 5c1): DchCommand.swift moved whole; DchBackends.swift (out of SessionBackend.swift) and LoginPath.swift
    /// (out of AgentIslandActions.swift) are new files of moved code.
    /// #2694 (phase 5c2): AgentIslandPoller.swift, SessionFeed.swift and AgentRemoteFollow.swift (the follow child both
    /// the poller and the Agents window start) moved whole; SessionFeed.swift also holds SessionOverlays (out of
    /// AgentIslandActions.swift).
    static let movedFiles = ["AgentIslandPoller.swift", "AgentRemoteFollow.swift", "AgentSession.swift", "DchCommand.swift",
                             "DchListRow.swift", "SessionFeed.swift"]
    static let dchFiles = ["AgentIslandPoller.swift", "AgentRemoteFollow.swift", "AgentSession.swift", "DchBackends.swift",
                           "DchCommand.swift", "DchHere.swift", "DchListMapping.swift",   // #3298: DchHere; #2708: the library row mapping
                           "DchListRow.swift", "DchNames.swift", "DchPutFile.swift", "DchPutImage.swift", "DchSay.swift", "LoginPath.swift",   // #3173, #3309, #3669
                           "PromptReader.swift", "SessionActions.swift",   // #2707: a host's prompt reader and session actions
                           "SessionEnvContributor.swift",   // #2644: DCH's env port, out of AgentIslandController.swift
                           "SessionFeed.swift",
                           "SessionRow.swift",   // #2704: the host's session row
                           "TranscriptReader.swift", "XrayReader.swift"]   // #2709: a host's PR and X-ray readers

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.dchDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    /// #2691: the strip drops `//` line comments too, not only `///` doc lines.
    func testTheCommentStripDropsLineComments() {
        XCTAssertEqual(Self.code("let a = 1 // public var b\n/// public var c\nlet d = \"x\""), "let a = 1 \n\nlet d = \"\"")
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
        let ui = /\b(NSApp|NSApplication|NSRunningApplication|NSWorkspace|NSScreen|NSWindow|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel|Color|View)\b/.wordBoundaryKind(.simple)
        let files = try files()
        XCTAssertEqual(files.count, Self.dchFiles.count, "the guard read ProsperDCH")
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

    /// #2704: ProsperDCH's public declarations, by file (docs 2.2's SessionRow, SessionFeed's face, SessionEnvContributor,
    /// and AgentState, which SessionRow.state names).
    static let publicAPI: [String] = ["AgentSession.swift: enum AgentState", "AgentSession.swift: func",
                            // #2707: SessionActions (start, stop, attach) and PromptReader with its SessionPrompt.
                            "PromptReader.swift: struct SessionPrompt", "PromptReader.swift: let session",
                            "PromptReader.swift: let question", "PromptReader.swift: let options", "PromptReader.swift: let id",
                            "PromptReader.swift: struct PromptReader", "PromptReader.swift: func pending",
                            "PromptReader.swift: func answer", "SessionActions.swift: struct SessionActions",
                            "SessionActions.swift: func start", "SessionActions.swift: func stop",
                            "SessionActions.swift: func answer",   // #2709
                            "SessionActions.swift: enum AttachMode", "SessionActions.swift: func attach",
                            "SessionEnvContributor.swift: typealias SessionEnvContributor",
                            "SessionFeed.swift: class SessionFeed", "SessionFeed.swift: var current", "SessionFeed.swift: var rows",
                            "SessionRow.swift: struct SessionRow"]
        + ["name", "dir", "alias", "title", "state", "activity", "agents", "cwd", "harness", "agent", "group", "questions",
           "model", "effort", "clients", "version"].map { "SessionRow.swift: let \($0)" }
        // #2709: TranscriptReader (prs) with SessionPR; XrayReader (refs, search) with its result types.
        // #2726: TranscriptEntry (declared above SessionPR), entries and its two bounds.
        + ["struct TranscriptEntry", "let at", "let kind", "let text", "let error"].map { "TranscriptReader.swift: \($0)" }
        + ["struct SessionPR", "let label", "let url", "struct TranscriptReader", "func prs", "let maxTail", "let entryChars",
           "func entries"].map { "TranscriptReader.swift: \($0)" }
        // #2712: XrayQuestion, what XrayReader.questions gives (declared above XrayRef)
        + ["struct XrayQuestion", "let id", "let text", "let options", "let recommended"].map { "XrayReader.swift: \($0)" }
        + ["struct XrayRef", "let text", "let kind", "let title", "let count", "enum XraySearchScope", "struct XraySearchHit",
           "let who", "let tool", "let at", "let snippet", "struct XraySearchGroup", "let session", "let hits", "let more",
           "struct XraySearchResult", "let hits", "let more", "let partial", "let others", "struct XrayReader", "func refs",
           "func search", "func questions"].map { "XrayReader.swift: \($0)" }

    /// `package` access at most, never `open`. #2704 (step 9b): `public` only on the host API.
    func testProsperDCHDeclaresOnlyTheHostAPIPublic() throws {
        var hits: [String] = [], packaged = 0
        for f in try files().sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+)?(?:let|var|func|init|struct|enum)\b/.wordBoundaryKind(.simple)).count
            hits += EngineTargetTests.publicDeclarations(text).map { "\(f.lastPathComponent): \($0)" }
        }
        XCTAssertTrue(packaged > 20, "the guard read the declarations")
        XCTAssertEqual(hits, Self.publicAPI, "public: the host API only")
    }

    /// #2709: a host's X-ray reads and answer keep the app's gates and checks: the readers' dch floors are X-ray's
    /// (XrayTabs 1.78.0, the stdin form 1.84.0), the answer's 1.189.0 and 4000 bytes are what XrayPanelModel forwards,
    /// and DchCtl.searchOK is the moved query rule.
    @MainActor
    func testTheHostReadersGatesAreTheApps() {
        XCTAssertEqual(XrayReader.minimumDch, XrayTabs.minimumDch)
        XCTAssertEqual(XrayReader.searchMinimumDch, XrayTarget.stdinMinimum)
        XCTAssertEqual(XrayReader.questionsMinimumDch, DchCtl.xrayQuestionsMinDch)   // #2712
        XCTAssertEqual(XrayAnswerRules.minimumDch, [1, 189, 0])
        XCTAssertEqual(XrayPanelModel.answerDch, XrayAnswerRules.minimumDch)
        XCTAssertEqual(XrayPanelModel.answerMax, 4000)
        XCTAssertEqual(["login", "x", "log\u{202E}in"].map(DchCtl.searchOK), [true, false, false])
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
        // #2757: XrayRich.Run's spelled-out init keeps `style` [] (ProsperApp builds plain runs with text only)
        XCTAssertEqual(XrayRich.Run(text: "a").style, [])
        XCTAssertEqual(XrayRich.Run(text: "a", style: .code).style, .code)
        XCTAssertEqual(XrayRich.Run.Style(rawValue: 4), .code)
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

        // #2755: XrayTarget, TranscriptOutline.Chapter and XrayMemory.Group (ProsperDCH/Xray)
        let target = XrayTarget(name: "api", dir: "/tmp/dch-501")
        XCTAssertTrue(target.name == "api" && target.dir == "/tmp/dch-501" && !target.record)
        XCTAssertTrue(XrayTarget(name: "f.json", dir: nil, record: true).record)
        let ch = TranscriptOutline.Chapter(id: 3, ordinal: 2, title: "t", kind: .slash, hasError: true)
        XCTAssertTrue(ch.id == 3 && ch.ordinal == 2 && ch.title == "t" && ch.kind == .slash && ch.hasError)
        XCTAssertTrue(!ch.auto && ch.peer == nil && ch.response == nil && ch.tools == nil && ch.responseCutChars == nil)
        XCTAssertTrue(ch.responseFrom == nil && ch.answeredWith == nil && ch.from == .own)
        let all = TranscriptOutline.Chapter(id: 1, ordinal: 1, title: "", kind: .prompt, hasError: false, auto: true, peer: "api-qa",
                                            response: "r", tools: "Bash 1", responseCutChars: 4, responseFrom: "a:1", answeredWith: 5)
        XCTAssertTrue(all.auto && all.peer == "api-qa" && all.response == "r" && all.tools == "Bash 1" && all.responseCutChars == 4)
        XCTAssertTrue(all.responseFrom == "a:1" && all.answeredWith == 5 && all.from == .auto)
        let group = XrayMemory.Group(title: "Memories", items: [])
        XCTAssertTrue(group.title == "Memories" && group.items.isEmpty)
    }

    // MARK: #2690 (phase 5c1): the port, the backends, DchCommand and their seams

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: appDir.appendingPathComponent(path), encoding: .utf8)
    }

    /// The SessionBackend port is the kernel's and the backends are ProsperDCH's: ProsperApp declares neither, and what
    /// stays in ProsperApp (DchCommands.swift, the shim's history/action/X-ray verbs) is pinned by ProsperApp types.
    func testThePortIsTheKernelsAndTheBackendsAreProsperDCHs() throws {
        let kernel = Self.code(try Self.source("Sources/ProsperEngineKernel/SessionBackend.swift"))
        XCTAssertTrue(kernel.contains("package protocol SessionBackend<Key, Row>: Sendable {"))
        for t in ["BackendInfo", "BackendScreen"] { XCTAssertTrue(kernel.contains("package struct \(t): Equatable, Sendable {"), t) }
        XCTAssertTrue(kernel.contains("public struct BackendSpawn: Equatable, Sendable {"), "#2707: public, SessionActions.attach's answer")
        let dch = Self.code(try Self.source("Sources/ProsperDCH/DchBackends.swift"))
        for t in ["struct DchBackend: SessionBackend", "struct DchShimBackend: SessionBackend", "enum SessionBackends"] {
            XCTAssertTrue(dch.contains("package \(t) {"), t)
        }
        let app = Self.appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
        let files = (FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        XCTAssertTrue(files.count > 100, "the guard walked ProsperApp")
        var decls: [String] = []
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /\b(?:protocol|struct|enum|class)\s+(SessionBackend|SessionBackends|DchBackend|DchShimBackend|DchCommand|LoginPath|BackendInfo|BackendSpawn|BackendScreen|AgentIslandPoller|AgentPollGate|AgentDirScanner|AgentSidecarStamp|SessionFeed|AgentIslandListHop|SessionOverlays|SentAlias|MovedGroup|AgentRemoteFollowHandle|AgentRemoteFollowLines|AgentRemoteFollowChild)\b/.wordBoundaryKind(.simple)) {
                decls.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertEqual(decls, [], "declared once, outside ProsperApp")
        let commands = Self.code(try Self.source("Sources/ProsperApp/Server/DchCommands.swift"))
        XCTAssertTrue(commands.contains("ExtensionRegistry") && commands.contains("StatsPopupView"), "DchCommands stays: app-bound")
        let rest = Self.code(try Self.source("Sources/ProsperApp/SessionBackend/SessionBackendApp.swift"))
        XCTAssertTrue(rest.contains("extension DchShimBackend {") && rest.contains("DchHistoryRecord") && rest.contains("DchActionResult"))
    }

    /// The app forwards to ProsperDCH's one copy: listEnv, mtime, the follow argv and the say bound answer the same.
    func testTheAppForwardsToProsperDCH() throws {
        let base = ["DCH_SESSION": "api", "HOME": "/Users/example", "PATH": "/usr/bin"]
        XCTAssertEqual(AgentIsland.listEnv(dir: "/tmp/dch-x", base: base), DchCommand.listEnv(dir: "/tmp/dch-x", base: base))
        XCTAssertEqual(DchCommand.listEnv(dir: "/tmp/dch-x", base: base), ["HOME": "/Users/example", "PATH": "/usr/bin", "DCH_SOCKET_DIR": "/tmp/dch-x"])
        let dir = tempDir("dch-mtime")
        let m = try XCTUnwrap(DchCommand.mtime(dir.path))
        XCTAssertEqual(AgentDirScanner.mtime(dir.path), m)
        XCTAssertTrue(DchCommand.mtime(dir.appendingPathComponent("missing").path) == nil)
        XCTAssertEqual(AgentIslandPoller.followArgs, ["--ls-json", "--follow"])
        XCTAssertEqual(DchCommand.followArgs, AgentIslandPoller.followArgs)
        XCTAssertEqual(AgentPromptIO.sayTimeout, 70)
        XCTAssertEqual(DchCommand.sayTimeout, AgentPromptIO.sayTimeout)
        let store = scratchDefaults("dch-settings")
        let settings = EngineSettings(store: store)
        XCTAssertTrue(!settings.isolateRemoteSessions && settings.sessionBackendPath == "", "unset: off and the bundled dch")
        store.set(true, forKey: EngineSettings.Key.isolateRemoteSessions)
        store.set("/Users/example/shim", forKey: EngineSettings.Key.sessionBackendPath)
        XCTAssertTrue(settings.isolateRemoteSessions)
        XCTAssertEqual(settings.sessionBackendPath, "/Users/example/shim")
    }

    /// DchCommand.transportUp is the seam's answer, both ways.
    func testTransportUpIsTheSeamsAnswer() {
        let was = DchCommand.transportCheck
        defer { DchCommand.transportCheck = was }
        DchCommand.transportCheck = { true }
        XCTAssertTrue(DchCommand.transportUp)
        DchCommand.transportCheck = { false }
        XCTAssertFalse(DchCommand.transportUp)
        XCTAssertFalse(DchCommand.anySessionActive(within: 60), "no transport: no remote session")
    }

    /// DchBackend.spawn names a Claude program through the seam, as AgentIsland.newSessionArgs does once the app wired it.
    func testTheWiringNamesASpawnAsTheIslandDoes() {
        installFeedUntilTeardown()   // install() also sets the four feed seams: restore them (QA q1755 r1)
        // install() sets both seams: restore both (QA q1751: transportCheck would otherwise stay on the real check).
        let was = DchBackend.naming, wasTransport = DchCommand.transportCheck
        defer { DchBackend.naming = was; DchCommand.transportCheck = wasTransport }
        let key = AgentSessionKey(dir: "/tmp/dch-x", name: "api")
        DchBackend.naming = { argv, _ in argv }
        XCTAssertEqual(DchBackend(path: "/bin/true").spawn(key, argv: ["claude"], group: "g").args, ["--spawn", "api", "--group", "g", "--", "claude"])
        ProsperDCHWiring.install()
        let wired = DchBackend(path: "/bin/true").spawn(key, argv: ["claude"], group: "g")
        XCTAssertEqual(wired.args, AgentIsland.newSessionArgs(folder: "", command: ["claude"], taken: [], name: "api", group: "g"))
        XCTAssertTrue(wired.args.contains("--name"), "a Claude program is named")
        XCTAssertEqual(DchBackend(path: "/bin/true").spawn(key, argv: ["claude"], group: nil).args,
                       AgentIsland.newSessionArgs(folder: "", command: ["claude"], taken: [], name: "api", group: nil))
        XCTAssertEqual(wired.env["DCH_SOCKET_DIR"], "/tmp/dch-x")
    }

    /// The wiring sets the transport seam to the app's route and Tailscale reads, and the app installs it first at launch.
    func testTheAppInstallsTheWiringAtLaunch() throws {
        installFeedUntilTeardown()   // install() also sets the four feed seams: restore them (QA q1755 r1)
        let wasNaming = DchBackend.naming, wasTransport = DchCommand.transportCheck
        defer { DchBackend.naming = wasNaming; DchCommand.transportCheck = wasTransport }
        DchCommand.transportCheck = { false }
        ProsperDCHWiring.install()
        // The network can go or come between two reads (29 Dec: both links down): compared only when it stood still.
        func live() -> Bool { SystemInfo.networkReachable() && DchSessionServer.tailscaleIPv4() != nil }
        let before = live(), wired = DchCommand.transportCheck()
        if live() == before { XCTAssertEqual(wired, before) }
        let wiring = Self.code(try Self.source("Sources/ProsperApp/SessionBackend/SessionBackendApp.swift"))
        XCTAssertTrue(wiring.contains("DchCommand.transportCheck = { SystemInfo.networkReachable() && DchSessionServer.tailscaleIPv4() != nil }"))
        XCTAssertTrue(wiring.contains("DchBackend.naming = { argv, name in AgentIsland.naming(argv, name: name) }"))
        let delegate = try Self.source("Sources/ProsperApp/AppDelegate.swift")
        let launch = try XCTUnwrap(delegate.firstMatch(of: /func applicationDidFinishLaunching\(_ notification: Notification\) \{[\s\S]*?BenchRunner\.runIfRequested\(\)/)).0
        XCTAssertTrue(launch.contains("\n        ProsperDCHWiring.install()\n"), "installed before anything else runs")
        // The defaults until then: no transport, the argv as it is.
        let dchCommand = Self.code(try Self.source("Sources/ProsperDCH/DchCommand.swift"))
        XCTAssertTrue(dchCommand.contains("package static var transportCheck: @Sendable () -> Bool = { false }"))
        let backends = Self.code(try Self.source("Sources/ProsperDCH/DchBackends.swift"))
        XCTAssertTrue(backends.contains("package static var naming: @Sendable (_ argv: [String], _ name: String) -> [String] = { argv, _ in argv }"))
    }

    // MARK: #2694 (phase 5c2): the poller, the feed and their seams

    /// A poller built with the defaults lists the seams' dirs through the seams' list and prunes the feeds through the
    /// seam, every tick. No dch: list-only over a fake list, no follow child.
    func testThePollerDefaultsReadTheSeams() {
        let was = (AgentIslandPoller.liveDirs, AgentIslandPoller.listSessions, AgentIslandPoller.pruneFeeds)
        defer { (AgentIslandPoller.liveDirs, AgentIslandPoller.listSessions, AgentIslandPoller.pruneFeeds) = was }
        final class Seen: @unchecked Sendable { var lists: [[String]] = [], prunes: [[String]] = [] }
        let seen = Seen(), dir = "/Users/example/dch-seam"
        let row = AgentSession(key: AgentSessionKey(dir: dir, name: "api"), alias: "", activity: 1, state: .idle, agents: 0)
        AgentIslandPoller.liveDirs = { [dir] }
        AgentIslandPoller.listSessions = { dirs, _ in seen.lists.append(dirs); return [row] }
        AgentIslandPoller.pruneFeeds = { seen.prunes.append($0) }
        let p = AgentIslandPoller(now: { 1_000 }, followStart: { _, _, _, _ in nil }, followBinary: { "dch 0" }, listOnly: { true })
        XCTAssertEqual(p.tick()?.map(\.name), ["api"], "the seam's rows are the list")
        XCTAssertEqual(p.listedDirs, [dir])
        XCTAssertEqual(seen.lists, [[dir]])
        XCTAssertEqual(seen.prunes, [[dir]], "each tick prunes the feeds to the dirs it read")
    }

    /// A follow line goes through the parse seam with its dir and that dir's rows; its answer is published.
    func testTheFollowLineGoesThroughTheParseSeam() {
        let was = AgentIslandPoller.parseFollowLine
        defer { AgentIslandPoller.parseFollowLine = was }
        final class Box: @unchecked Sendable {
            var onData: (@Sendable (Data) -> Void)?
            var parsed: [String] = [], published: [[String]] = []
        }
        final class Child: AgentRemoteFollowHandle { func stop() {} }
        let box = Box(), dir = tempDir("dch-parse-seam")
        FileManager.default.createFile(atPath: dir.appendingPathComponent("api.sock").path, contents: nil)
        let path = dir.path
        let row = AgentSession(key: AgentSessionKey(dir: path, name: "api"), alias: "", activity: 1, state: .idle, agents: 0)
        AgentIslandPoller.parseFollowLine = { line, d, _ in box.parsed.append("\(d) \(line.count)"); return [row] }
        let p = AgentIslandPoller(now: { 1_000 }, dirs: { [path] }, list: { _, _ in [] }, followStart: { _, _, onData, _ in
            box.onData = onData
            return Child()
        }, followBinary: { "dch 0" }, listOnly: { false })
        p.stream = (DispatchQueue(label: "dch-parse-seam"), { s, _ in box.published.append(s.map(\.name)) })
        _ = p.tick()
        XCTAssertTrue(box.onData != nil, "the follow child started")
        box.onData?(Data("[]\n".utf8))
        XCTAssertEqual(box.parsed, ["\(path) 2"], "the whole line, without its newline, with its dir")
        XCTAssertEqual(box.published.last, ["api"], "the seam's answer is published")
    }

    /// The safe defaults until the wiring runs: no dir, no rows, a bad line, no prune; installFeed sets each to the app's
    /// read, and install() runs it.
    func testThePollerSeamsDefaultSafeAndTheWiringSetsThem() throws {
        let poller = Self.code(try Self.source("Sources/ProsperDCH/AgentIslandPoller.swift"))
        XCTAssertTrue(poller.contains("package static var liveDirs: @Sendable () -> [String] = { [] }"))
        XCTAssertTrue(poller.contains("package static var listSessions: @Sendable (_ dirs: [String], _ previous: [AgentSession]) -> [AgentSession] = { _, _ in [] }"))
        XCTAssertTrue(poller.contains("package static var parseFollowLine: @Sendable (_ line: Data, _ dir: String, _ previous: [AgentSession]) -> [AgentSession]? = { _, _, _ in nil }"))
        XCTAssertTrue(poller.contains("package static var pruneFeeds: @Sendable (_ dirs: [String]) -> Void = { _ in }"))
        let wiring = Self.code(try Self.source("Sources/ProsperApp/SessionBackend/SessionBackendApp.swift"))
        XCTAssertTrue(wiring.contains("tailscaleIPv4() != nil }\n        installFeed()\n    }"), "install() wires the poller too")
        XCTAssertTrue(wiring.contains("AgentIslandPoller.listSessions = { dirs, previous in AgentIsland.listed(dirs: dirs, keeping: previous) }"))
        XCTAssertTrue(wiring.contains("extension SessionFeed {"), "rowData stays in ProsperApp (the extension feeds')")

        let was = (AgentIslandPoller.liveDirs, AgentIslandPoller.listSessions, AgentIslandPoller.parseFollowLine,
                   AgentIslandPoller.pruneFeeds)
        defer {
            (AgentIslandPoller.liveDirs, AgentIslandPoller.listSessions, AgentIslandPoller.parseFollowLine,
             AgentIslandPoller.pruneFeeds) = was
        }
        AgentIslandPoller.liveDirs = { ["/Users/example/unwired"] }
        AgentIslandPoller.parseFollowLine = { _, _, _ in [] }
        AgentIslandPoller.pruneFeeds = { _ in }
        ProsperDCHWiring.installFeed()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), AgentIsland.liveSocketDirs())
        let line = Data(#"[{"name":"api","state":"idle"}]"#.utf8), dir = "/Users/example/dch-wired"
        let wired = try XCTUnwrap(AgentIslandPoller.parseFollowLine(line, dir, []), "an array line parses")
        XCTAssertEqual(wired.map(\.name), AgentIsland.followed(line, dir: dir, keeping: [])?.map(\.name))
        XCTAssertTrue(AgentIslandPoller.parseFollowLine(Data("not json".utf8), dir, []) == nil, "a bad line is nil, as the app's")
        let gone = "/Users/example/dch-prune-\(UUID().uuidString)", bytes = Data(#"[{"name":"api-qa"}]"#.utf8)
        addTeardownBlock { ExtensionFeedIslandRows.shared.prune(keeping: []) }
        ExtensionFeedIslandRows.shared.prune(keeping: [gone])
        ExtensionFeedIslandRows.shared.record(bytes, dir: gone)
        AgentIslandPoller.pruneFeeds(["/Users/example/kept"])
        XCTAssertFalse(ExtensionFeedIslandRows.shared.snapshot().contains(bytes), "the wired prune is the feeds'")
    }

    /// The island's activity order is the poller's one sort, and the overlays the feed applies are SessionOverlays'.
    func testTheAppForwardsTheSortAndTheOverlays() {
        let d = "/Users/example/dch-sort"
        func s(_ n: String, _ st: AgentState, _ a: TimeInterval) -> AgentSession {
            AgentSession(key: AgentSessionKey(dir: d, name: n), alias: "", activity: a, state: st, agents: 0)
        }
        let rows = [s("api", .idle, 5), s("web", .working, 1), s("api-qa", .working, 3), s("db", .done, 9), s("b", .idle, 5)]
        XCTAssertEqual(AgentIslandPoller.sorted(rows).map(\.name), ["api-qa", "web", "db", "api", "b"])
        XCTAssertEqual(AgentIsland.sorted(rows).map(\.name), AgentIslandPoller.sorted(rows).map(\.name))
        let key = AgentSessionKey(dir: d, name: "api")
        let sent = SessionOverlays.overlaySent([s("api", .idle, 1)], [key: AgentIsland.SentAlias(alias: "web", was: "")])
        XCTAssertEqual(sent.sessions.map(\.alias), ["web"])
        XCTAssertEqual(sent.sent[key], SessionOverlays.SentAlias(alias: "web", was: ""))
        let moved = AgentIsland.overlayMoved([s("api", .idle, 1)], [key: SessionOverlays.MovedGroup(to: ("g", nil), was: (nil, nil))])
        XCTAssertEqual(moved.sessions.map(\.group), ["g"])
        XCTAssertEqual(moved.moved.count, 1)
    }
}

extension XCTestCase {
    /// #2694: the poller's seams wired to the app's reads (ProsperDCHWiring.installFeed) for this test only. Every seam it
    /// sets is put back at teardown, so no later row runs on a seam an earlier one left set.
    func installFeedUntilTeardown() {
        let was = (AgentIslandPoller.liveDirs, AgentIslandPoller.listSessions, AgentIslandPoller.parseFollowLine,
                   AgentIslandPoller.pruneFeeds)
        addTeardownBlock {
            (AgentIslandPoller.liveDirs, AgentIslandPoller.listSessions, AgentIslandPoller.parseFollowLine,
             AgentIslandPoller.pruneFeeds) = was
        }
        ProsperDCHWiring.installFeed()
    }
}

import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2695 (docs/prosper-as-library.md section 3 step 5, phase 5c3): the X-ray readers are ProsperDCH's. XraySearch's and
/// XrayRefs' parses, the `--requests` child port, the warm line, the local reader, the product's pipe child and the
/// request forms live in Sources/ProsperDCH/Xray; what draws them or reaches the Agents window stays in ProsperApp under
/// the same file names. These rows pin where each part lives, the boundary (no UI import, nothing public), the one
/// TaskLocal the panel and the readers share, the one read cap and the forwards XrayRequests keeps. No row runs dch.
final class XrayReadersTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let xrayDir = appDir.appendingPathComponent("Sources/ProsperDCH/Xray", isDirectory: true)

    /// The files under ProsperDCH/Xray (a subfolder: DCHTargetTests pins the top level's own list).
    static let readerFiles = ["XrayRefsParse.swift", "XrayRequestReaders.swift", "XraySearchParse.swift",
                              "XrayTasks.swift",   // #2712: the task and question parse, out of ProsperApp
                              // #2755: the target, the chapters, memory and recap parses, out of ProsperApp
                              "XrayChapters.swift", "XrayMemory.swift", "XrayRecapParse.swift", "XrayTarget.swift",
                              // #2757: the ref stream parse and the snippet runs, out of ProsperApp
                              "XrayRefStream.swift", "XrayRich.swift"].sorted()
    /// The app halves, which kept their names.
    static let appHalves = ["Sources/ProsperApp/AgentWindow/XraySearch.swift", "Sources/ProsperApp/AgentWindow/XrayRefs.swift",
                            "Sources/ProsperApp/AgentWindow/XrayRequests.swift"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.xrayDir, includingPropertiesForKeys: nil)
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

    /// #2691: the strip drops `//` line comments too, not only `///` doc lines.
    func testTheCommentStripDropsLineComments() {
        XCTAssertEqual(Self.code("let a = 1 // public var b\n/// public var c\nlet d = \"x\""), "let a = 1 \n\nlet d = \"\"")
    }

    // MARK: Where each part lives

    /// The readers are in ProsperDCH/Xray, each declared there, and ProsperApp declares none of them (a copy left in the
    /// app would compile beside a renamed one and take the UI-free rule off it).
    func testTheReadersLiveInProsperDCHAndTheAppDeclaresNone() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.readerFiles)
        let search = Self.code(try Self.source("Sources/ProsperDCH/Xray/XraySearchParse.swift"))
        XCTAssertTrue(search.contains("package struct XraySearch: Equatable {"))
        XCTAssertTrue(search.contains("package static func parse(_ data: Data) -> XraySearch? {"))
        let refs = Self.code(try Self.source("Sources/ProsperDCH/Xray/XrayRefsParse.swift"))
        XCTAssertTrue(refs.contains("package struct XrayRefs: Equatable {"))
        let readers = Self.code(try Self.source("Sources/ProsperDCH/Xray/XrayRequestReaders.swift"))
        for decl in ["package protocol XrayRequestChild: AnyObject, Sendable {", "package actor XrayRequestLine {",
                     "package actor XrayLocalReader {", "package final class XrayRequestProcess: XrayRequestChild, @unchecked Sendable {",
                     "package enum XrayRequestForms {", "package enum XrayReads {", "package typealias XrayRequestSpawn ="] {
            XCTAssertTrue(readers.contains(decl), decl)
        }
        // #2755: the target and the three parses, each declared once, in ProsperDCH/Xray
        for (file, decls) in [("XrayTarget.swift", ["package struct XrayTarget: Hashable, Sendable {",
                                                    "package static func of(key: AgentSessionKey) -> XrayTarget? {"]),
                              ("XrayChapters.swift", ["package enum XrayChapters {", "package enum TranscriptOutline {",
                                                      "package struct Chapter: Identifiable, Equatable, Sendable {"]),
                              ("XrayMemory.swift", ["package struct XrayMemory: Equatable {"]),
                              ("XrayRecapParse.swift", ["package struct XrayRecap: Equatable {",
                                                        "package func sinceArgs(_ since: Date, dch version: [Int]?) -> [String] {"])] {
            let text = Self.code(try Self.source("Sources/ProsperDCH/Xray/\(file)"))
            for d in decls { XCTAssertTrue(text.contains(d), "\(file): \(d)") }
        }
        let app = Self.appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
        let all = (FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        var decls: [String] = []
        for f in all {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            let moved = /\b(?:struct|enum|class|actor|protocol|typealias)\s+(XraySearch|XrayRefs|XrayRequestChild|XrayRequestLine|XrayLocalReader|XrayRequestProcess|XrayReads|XrayRequestForms|XrayRequestSpawn|XrayTabs|XrayTasks|XrayTaskLine|XrayBody|XrayChapters|XrayMemory|XrayRecap|XrayTarget|TranscriptOutline)\b/.wordBoundaryKind(.simple)
            for m in text.matches(of: moved) { decls.append("\(f.lastPathComponent): \(m.1)") }
        }
        XCTAssertEqual(decls, [], "declared once, in ProsperDCH")
    }

    /// What stays in the app halves is what an app type pins: the drawn words (XrayTaskRow.age), the sidebar row a
    /// group opens (AgentSidebar), the drawn ref row (XrayMemoryRow.shortPath), the panel model's search and the
    /// window's router (NSWindow notifications, AgentsNSWindow, XrayTarget).
    func testTheAppHalvesHoldOnlyWhatAnAppTypePins() throws {
        let search = Self.code(try Self.source(Self.appHalves[0]))
        XCTAssertTrue(search.contains("extension XraySearch {") && search.contains("XrayTaskRow.age(") && search.contains("[AgentSidebar.Row]"))
        XCTAssertTrue(search.contains("struct XraySearchRow: Equatable {") && search.contains("extension XrayPanelModel {"))
        XCTAssertFalse(search.contains("static func parse("), "the parse is ProsperDCH's")
        let refs = Self.code(try Self.source(Self.appHalves[1]))
        XCTAssertTrue(refs.contains("struct XrayRefRow: Equatable {") && refs.contains("XrayMemoryRow.shortPath("))
        XCTAssertFalse(refs.contains("static func parse("), "the parse is ProsperDCH's")
        let requests = Self.code(try Self.source(Self.appHalves[2]))
        XCTAssertTrue(requests.contains("final class XrayRequests: NSObject {") && requests.contains("AgentsNSWindow"))
        XCTAssertTrue(requests.contains("typealias Spawn = XrayRequestSpawn"))
        for gone in ["actor XrayRequestLine", "actor XrayLocalReader", "class XrayRequestProcess", "protocol XrayRequestChild",
                     "switch flag {", "localForms.contains(flag)"] {
            XCTAssertFalse(requests.contains(gone), gone)
        }
    }

    // MARK: The boundary

    /// The readers import Foundation, Darwin, os, ProsperCore and ProsperEngineKernel only, name no AppKit or SwiftUI
    /// type and declare nothing `public` or `open`.
    func testTheReadersImportNoUIAndDeclareNothingPublic() throws {
        let allowed: Set<String> = ["Foundation", "Darwin", "os", "os.log", "ProsperCore", "ProsperEngineKernel"]
        let ui = /\b(NSApp|NSApplication|NSRunningApplication|NSWorkspace|NSScreen|NSWindow|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel|Color|View|AgentsNSWindow|XrayPanels|XrayPanelModel|AgentSidebar)\b/.wordBoundaryKind(.simple)
        let files = try files()
        XCTAssertEqual(files.count, Self.readerFiles.count, "the guard read ProsperDCH/Xray")
        var imports: [String] = [], hits: [String] = [], publics: [String] = [], seen = 0, packaged = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: ui) { hits.append("\(f.lastPathComponent): \(m.1)") }
            packaged += text.matches(of: /\bpackage\s+(?:static\s+)?(?:let|var|func|init|struct|enum|actor|protocol|typealias)\b/.wordBoundaryKind(.simple)).count
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|class|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(?:let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b/.wordBoundaryKind(.simple)) {
                publics.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperDCH builds without AppKit, SwiftUI or ProsperApp")
        XCTAssertEqual(hits, [], "no UI or app type in the readers")
        XCTAssertTrue(packaged > 40, "the guard read the declarations")
        XCTAssertEqual(publics, [], "package access, not public")
    }

    // MARK: What the panel and the readers share

    /// XrayPanels.firstFill is ProsperDCH's one TaskLocal: a binding through either name is seen through the other, so a
    /// first fill the panel binds is timed by the readers (#2519). Unbound: false.
    func testFirstFillIsOneTaskLocal() {
        XCTAssertTrue(XrayPanels.firstFill === XrayReads.firstFill)
        XCTAssertFalse(XrayReads.firstFill.get())
        let seen = XrayPanels.firstFill.withValue(true) { XrayReads.firstFill.get() }
        XCTAssertTrue(seen, "bound by the panel, read by the readers")
        let back = XrayReads.firstFill.withValue(true) { XrayPanels.firstFill.get() }
        XCTAssertTrue(back)
        XCTAssertFalse(XrayPanels.firstFill.get())
    }

    /// One read cap: XrayReads.maxBytes is XrayChapters.maxBytes and XrayPanels.maxReadBytes (16 MiB), the parses take an
    /// answer at it and refuse one byte over, and a reader past it answers DchCommand.overCap (XrayPanels.overCap).
    func testTheReadCapIsOneValue() {
        XCTAssertEqual(XrayReads.maxBytes, 16 << 20)
        XCTAssertEqual(XrayReads.maxBytes, XrayChapters.maxBytes)
        XCTAssertEqual(XrayReads.maxBytes, XrayPanels.maxReadBytes)
        func padded(_ head: String, _ n: Int) -> Data {
            let h = Data(head.utf8), tail = Data(#""}"#.utf8)
            return h + Data(repeating: 0x61, count: n - h.count - tail.count) + tail
        }
        let search = #"{"schema":1,"hits":[],"pad":""#, refs = #"{"schema":1,"refs":[],"pad":""#
        XCTAssertTrue(XraySearch.parse(padded(search, XrayReads.maxBytes)) != nil, "search at the cap")
        XCTAssertTrue(XraySearch.parse(padded(search, XrayReads.maxBytes + 1)) == nil, "search one over")
        XCTAssertTrue(XrayRefs.parse(padded(refs, XrayReads.maxBytes)) != nil, "refs at the cap")
        XCTAssertTrue(XrayRefs.parse(padded(refs, XrayReads.maxBytes + 1)) == nil, "refs one over")
        XCTAssertEqual(XrayRequestLine.status(exit: 0, why: "cap", over: false, out: Data())?.status, XrayPanels.overCap)
        XCTAssertEqual(XrayRequestLine.status(exit: 0, why: nil, over: true, out: Data("x".utf8))?.status, DchCommand.overCap)
        XCTAssertEqual(XrayLocalReader.status(exit: 0, why: "cap", over: false, out: Data())?.status, XrayPanels.overCap)
        XCTAssertEqual(XrayLocalReader.status(exit: 0, why: nil, over: true, out: Data("x".utf8))?.status, DchCommand.overCap)
    }

    // MARK: XrayRequests forwards

    /// XrayRequests' forms, gates and ops are XrayRequestForms' answers, argument for argument.
    func testXrayRequestsForwardsTheFormsToProsperDCH() {
        XCTAssertEqual(XrayRequests.localDch, XrayRequestForms.localDch)
        XCTAssertEqual(XrayRequests.localDch, [1, 274, 0])
        XCTAssertEqual(XrayRequests.keptDch, XrayRequestForms.keptDch)
        XCTAssertEqual(XrayRequests.keptDch, [1, 280, 0])
        XCTAssertEqual(XrayRequests.localForms, XrayRequestForms.localForms)
        let remote: [[String]] = [["--xray", "h:api", "--json"], ["--xray", "h:api", "--search", "x", "--json"],
                                  ["--xray", "h:api", "--search", "x", "--scope", "project", "--json"],
                                  ["--xray", "h:api", "--since", "1700000000", "--json"], ["--xray", "h:api", "--tasks", "--json"],
                                  ["--xray", "h:api", "--ref", "#12"]]
        for args in remote {
            for (search, since) in [(false, false), (true, false), (false, true), (true, true)] {
                XCTAssertEqual(XrayRequests.form(args, name: "h:api", search: search, since: since),
                               XrayRequestForms.form(args, name: "h:api", search: search, since: since), "\(args) \(search) \(since)")
            }
            XCTAssertEqual(XrayRequests.form(args, name: "h:api"), XrayRequestForms.form(args, name: "h:api"), "\(args)")
        }
        XCTAssertEqual(XrayRequests.form(remote[1], name: "h:api", search: true), ["--search", "x", "--json"])
        XCTAssertEqual(XrayRequests.form(remote[3], name: "h:api", since: true), ["--since", "1700000000", "--json"])
        let local: [[String]] = [["--xray", "api", "--json"], ["--xray", "api", "--tasks", "--json"],
                                 ["--xray", "api", "--search", "-", "--json"], ["--xray", "api", "--follow", "--json"]]
        for args in local {
            for stdin in [nil, Data("auth flow\n".utf8)] {
                XCTAssertEqual(XrayRequests.localForm(args, name: "api", stdin: stdin),
                               XrayRequestForms.localForm(args, name: "api", stdin: stdin), "\(args) \(stdin?.count ?? -1)")
            }
        }
        XCTAssertEqual(XrayRequests.localForm(local[2], name: "api", stdin: Data("auth flow\n".utf8)), ["api", "--search", "auth flow", "--json"])
        for flag in [nil, "--json", "--tasks", "--memory", "--questions", "--schedules", "--ref", "--search", "--since",
                     "--chapter", "--prompts", "--refs", "--clear", "--other"] {
            XCTAssertEqual("\(XrayRequests.askOp(flag))", "\(XrayRequestForms.askOp(flag))", flag ?? "nil")
        }
        XCTAssertEqual("\(XrayRequests.askOp("--search"))", "xray.ask.search")
    }
}

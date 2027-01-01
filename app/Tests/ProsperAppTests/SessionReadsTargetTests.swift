import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2685 (docs/prosper-as-library.md section 3 step 11, phase a): the session reads' recognizers are ProsperDCH's. The
/// screen's prompt parse (AgentPrompt, AgentPromptOption, AgentPromptScreen, AgentCard) and the transcript tail
/// (TranscriptTail, LineBuffer) live in Sources/ProsperDCH/SessionReads; answering a prompt (AgentPromptIO, `answer`,
/// Always allow's `autoAllow`), the caret's input-row rule and the main-queue file watch stay in ProsperApp. These rows
/// pin where each part lives, the boundary (no UI import, nothing public) and that the app's callers reach the one set.
/// No row runs dch.
final class SessionReadsTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let readsDir = appDir.appendingPathComponent("Sources/ProsperDCH/SessionReads", isDirectory: true)

    static let readFiles = ["AgentPromptParse.swift", "AgentTranscriptMapping.swift", "PRLinks.swift", "TranscriptDecoder.swift",
                            "TranscriptTail.swift"]   // #2699: PRLinks; #2726: the transcript mapping, decoder
    static let movedTypes = ["AgentPrompt", "AgentPromptOption", "AgentPromptScreen", "AgentCard", "TranscriptTail", "LineBuffer"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.readsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: appDir.appendingPathComponent(path), encoding: .utf8)
    }

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#////[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    // MARK: Where each part lives

    /// The recognizers are declared in ProsperDCH/SessionReads, and ProsperApp declares none of them (a copy left in
    /// the app would compile beside the moved one and take the UI-free rule off it).
    func testTheRecognizersLiveInProsperDCHAndTheAppDeclaresNone() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.readFiles)
        let prompt = Self.code(try Self.source("Sources/ProsperDCH/SessionReads/AgentPromptParse.swift"))
        // #2707: both Sendable (a host's SessionPrompt carries one); the caret's input-row rule moved here.
        for decl in ["package struct AgentPromptOption: Hashable, Sendable {", "package struct AgentPrompt: Hashable, Sendable {",
                     "package var caretOnInput: Bool {",
                     "package enum AgentCard: Equatable {", "package struct AgentPromptScreen: Equatable {",
                     "package static func card(screen: String) -> AgentCard {",
                     "package static func parse(_ screen: String) -> AgentPrompt? {",
                     "package static func screen(_ screen: String) -> AgentPromptScreen? {",
                     "package static func codex(_ screen: String) -> AgentPrompt? {",
                     "package var allowYes: AgentPromptOption? {", "package func sameDialog(_ other: AgentPrompt) -> Bool {"] {
            XCTAssertTrue(prompt.contains(decl), decl)
        }
        let tail = Self.code(try Self.source("Sources/ProsperDCH/SessionReads/TranscriptTail.swift"))
        XCTAssertTrue(tail.contains("package struct LineBuffer {") && tail.contains("package struct TranscriptTail {"))
        XCTAssertFalse(tail.contains("TranscriptWatch"), "the main-queue watch stays in the app")

        let app = Self.appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
        let all = (FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        XCTAssertFalse(all.contains { $0.lastPathComponent == "TranscriptTail.swift" }, "no copy in ProsperApp")
        var decls: [String] = []
        for f in all {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            let moved = /\b(?:struct|enum|class|actor|protocol|typealias)\s+(AgentPrompt|AgentPromptOption|AgentPromptScreen|AgentCard|TranscriptTail|LineBuffer)\b/.wordBoundaryKind(.simple)
            for m in text.matches(of: moved) { decls.append("\(f.lastPathComponent): \(m.1)") }
        }
        XCTAssertEqual(decls, [], "declared once, in ProsperDCH")
    }

    /// The app half of AgentIslandPrompt.swift holds only answering: the dch port, the answer with its re-read, Always
    /// allow. No parse; #2707: the caret's input-row rule (caretOnInput) moved to ProsperDCH, its two words with it.
    func testTheAppHalfHoldsOnlyAnswering() throws {
        let half = Self.code(try Self.source("Sources/ProsperApp/AgentIsland/AgentIslandPrompt.swift"))
        for kept in ["struct AgentPromptIO: Sendable {", "static func answer(", "static func autoAllow(",
                     "enum AgentAutoAllow: Equatable {", "enum AgentPromptAnswer: Equatable",
                     "parseScreen(screen, multi: false)"] {
            XCTAssertTrue(half.contains(kept), kept)
        }
        for gone in ["static func parse(", "static func codex(", "static func unframe(", "static func option(",
                     "var allowYes:", "func sameDialog(", "var caretOnInput: Bool {"] {   // #2707: caretOnInput is ProsperDCH's
            XCTAssertFalse(half.contains(gone), gone)
        }
        let watch = Self.code(try Self.source("Sources/ProsperApp/AgentWindow/TranscriptWatch.swift"))
        XCTAssertTrue(watch.contains("final class TranscriptWatch {"))
    }

    // MARK: The boundary

    /// The session reads import Foundation, Darwin, os, ProsperCore and ProsperEngineKernel only, name no AppKit,
    /// SwiftUI or app type, and declare nothing `public` or `open`.
    func testTheSessionReadsImportNoUIAndDeclareNothingPublic() throws {
        let allowed: Set<String> = ["Foundation", "Darwin", "os", "os.log", "ProsperCore", "ProsperEngineKernel"]
        let ui = /\b(NSApp|NSApplication|NSRunningApplication|NSWorkspace|NSScreen|NSWindow|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel|Color|View|AgentPromptIO|AgentPlanForm|AgentWindowDriver|AgentIslandController|MainActor)\b/.wordBoundaryKind(.simple)
        let files = try files()
        XCTAssertEqual(files.count, Self.readFiles.count, "the guard read ProsperDCH/SessionReads")
        var imports: [String] = [], hits: [String] = [], publics: [String] = [], seen = 0, packaged = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: ui) { hits.append("\(f.lastPathComponent): \(m.1)") }
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|mutating\s+|private\(set\)\s+)?(?:let|var|func|init|struct|enum)\b/.wordBoundaryKind(.simple)).count
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|class|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(?:let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b/.wordBoundaryKind(.simple)) {
                publics.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperDCH builds without AppKit, SwiftUI or ProsperApp")
        XCTAssertEqual(hits, [], "no UI or app type in the session reads")
        XCTAssertTrue(packaged > 60, "the guard read the declarations")
        XCTAssertEqual(publics, [], "package access, not public")
    }

    // MARK: One set, reached from the app

    /// The type the app names is ProsperDCH's (no second copy behind it): the island's card and the Agents window's
    /// screen parse go through the one recognizer.
    func testTheAppReachesTheOneRecognizer() {
        let screen = """
        ──────────────────────────────────────────────────────────────────────────────────────────
         Bash command

           swift build
           Build the package

         Do you want to proceed?
         ❯ 1. Yes
           2. No, and tell Claude what to do differently (esc)
        """
        let viaDCH = ProsperDCH.AgentPrompt.parse(screen)
        XCTAssertTrue(viaDCH != nil, "the shared parse reads the dialog")
        XCTAssertEqual(viaDCH?.question, "Do you want to proceed?")
        XCTAssertEqual(viaDCH?.options.count, 2)
        XCTAssertEqual(viaDCH?.allowYes?.digit, 1)
        guard case .prompt(let p) = AgentPrompt.card(screen: screen) else { return XCTFail("a card") }
        XCTAssertEqual(p, viaDCH)
        XCTAssertEqual(AgentPrompt.screen(screen)?.caret, 1)
        guard case .context(let lines) = AgentPrompt.card(screen: "$ ls\nfile.txt") else { return XCTFail("context") }
        XCTAssertEqual(lines.last, "file.txt")
    }

    /// The transcript tail splits lines the same way from ProsperDCH: a partial line waits for its newline.
    func testTheTailSplitsLinesFromProsperDCH() {
        var b = ProsperDCH.LineBuffer()
        XCTAssertEqual(b.feed(Data("{\"a\":1}\n{\"b\"".utf8), at: 0).count, 1)
        let rest = b.feed(Data(":2}\n".utf8), at: 12)
        XCTAssertEqual(rest.count, 1)
        XCTAssertEqual(rest.last?.range, 8..<15)
    }
}

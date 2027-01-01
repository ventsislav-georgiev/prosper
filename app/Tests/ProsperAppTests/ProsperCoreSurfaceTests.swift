import Foundation
import XCTest

/// #2744 (docs/prosper-as-library.md 2.2): ProsperCore is a host-facing product (#2741), so its app-only and unsafe
/// declarations sit behind `@_spi(ProsperApp)`: a host that imports ProsperCore plainly does not see them; ProsperApp's
/// own targets and tests import them with `@_spi(ProsperApp) import ProsperCore`. This row reads the ProsperCore sources
/// as text and fails when one of them is declared `public` without the SPI attribute on the same line.
final class ProsperCoreSurfaceTests: XCTestCase {
    private static let coreDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Core/Sources/ProsperCore", isDirectory: true)

    /// Each hidden declaration, as the keyword and name that declare it, with how many declarations the sources hold.
    /// `receiving` is declared twice (with and without Combine); it carries ClipboardReceiving, so it is SPI too.
    private static let hidden: [(decl: String, count: Int)] = [
        ("var indexWrites", 1),                // ClipboardStore: the #2363 counter seam
        ("func waitForPrune", 1),              // FrecencyStore: a test seam
        ("func e2elog", 1),                    // SnippetExpander: the app's PROSPER_E2E trace
        ("func handleTraceLine", 1),
        ("func bufferTraceLine", 1),
        ("func noMatchTraceLine", 1),
        ("enum RemotePayload", 1),             // ClipboardStore: the phone transfer
        ("func addRemote", 1),
        ("func sealRemote", 1),
        ("func insertRemote", 1),
        ("func beginReceiving", 1),
        ("func receivingProgress", 1),
        ("func endReceiving", 1),
        ("func cancel", 1),
        ("struct ClipboardReceiving", 1),
        ("var receiving", 2),
        ("func removeBlob", 1),                // ClipboardStore: raw blob access
        ("func readBlob", 1),
        ("func decryptOrPlaintext", 1),        // ClipboardCrypto: returns the input bytes when authentication fails
        ("let keyNotice", 1),                  // ClipboardStore: the notice text that names Prosper
    ]

    private static func sources() throws -> [(name: String, lines: [Substring])] {
        let urls = (FileManager.default.enumerator(at: coreDir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        return try urls.map { url in
            let text = try String(contentsOf: url, encoding: .utf8)
            return (url.lastPathComponent, text.split(separator: "\n", omittingEmptySubsequences: false))
        }
    }

    func testAppOnlyAndUnsafeDeclarationsArePublicOnlyBehindTheSPI() throws {
        let files = try Self.sources()
        XCTAssertTrue(files.count > 20, "the guard read ProsperCore (\(files.count) files)")
        // Each declaration's regex, built once: the keyword and name, after optional static/nonisolated/final.
        let regexes = try Self.hidden.map { h -> Regex<AnyRegexOutput> in
            let words = h.decl.split(separator: " ")
            return try Regex("(^|\\s)(?:static\\s+|nonisolated\\s+|final\\s+)*\(words.first ?? "")\\s+\(words.last ?? "")\\b").wordBoundaryKind(.simple)
        }
        var open: [String] = [], counts: [String: Int] = [:]
        for f in files {
            for (i, line) in f.lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                for (h, decl) in zip(Self.hidden, regexes) {
                    guard code.contains(decl) else { continue }
                    counts[h.decl, default: 0] += 1
                    if code.contains(/\bpublic\b/.wordBoundaryKind(.simple)) && !code.contains("@_spi(ProsperApp)") {
                        open.append("\(f.name):\(i + 1): \(h.decl)")
                    }
                }
            }
        }
        XCTAssertEqual(open, [], "public without @_spi(ProsperApp): a host would see it")
        for h in Self.hidden {
            XCTAssertEqual(counts[h.decl] ?? 0, h.count, "\(h.decl): the guard found its declaration")
        }
    }

    /// #2744: the target guards' shared import reader (ImportScan) counts a module whatever attributes lead its import,
    /// so a forbidden module imported as SPI is still seen; kind words and plain imports read as before.
    func testTheImportReaderSeesAModuleBehindAnyLeadingAttribute() {
        let sample = """
        import Foundation
        @_spi(ProsperApp) import AppKit
        @_spi(ProsperApp) @testable import ProsperApp
        @preconcurrency @_exported import SwiftUI
        @_spi(A) @_spi(B) import struct CoreGraphics.CGRect
        // import NotRead (a comment line is not an import statement at line start)
        let note = "x"
        """
        XCTAssertEqual(ImportScan.modules(in: sample),
                       ["Foundation", "AppKit", "ProsperApp", "SwiftUI", "CoreGraphics.CGRect"])
        XCTAssertTrue(ImportScan.modules(in: sample).contains("AppKit"), "an @_spi(...) import of AppKit is read")
    }
}

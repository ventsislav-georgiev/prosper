import Foundation
import XCTest

/// #2744: the one import reader the target guards share. It counts the module of every `import` line whatever
/// attributes lead it (`@testable`, `@_exported`, `@preconcurrency`, `@_spi(Group)`, in any combination) and with or
/// without a kind word (`import struct SwiftUI.Color` reads `SwiftUI.Color`). Before #2744 the guards skipped an
/// `@_spi(...) import` line, so a forbidden module imported that way went unseen.
enum ImportScan {
    static func modules(in text: String) -> [String] {
        text.matches(of: /(?m)^\s*(?:@\w+(?:\([^)\n]*\))?\s+)*import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?([\w.]+)/)
            .map { String($0.1) }
    }
}

/// #3680: Swift's Regex takes a word boundary by Unicode's rules, which put none between a "." and a letter, so a row
/// that reads the sources misses `x.name`. Every Swift Regex of the tests says `.wordBoundaryKind(.simple)`.
/// NSRegularExpression and `.regularExpression` are ICU and need nothing.
final class ImportScanTests: XCTestCase {
    /// Line numbers of the regex literals and `Regex(...)` calls with a word boundary whose statement (the line and
    /// the lines after it that start with a dot) does not name the kind. Strings and comments are passed over.
    private static func bare(in text: String) throws -> [Int] {
        let token = try NSRegularExpression(pattern: ##"#".*?"#|"(?:\\.|[^"\\])*"|//.*|#/.*?/#|(?:(?<=^\s{0,80})|(?<=[(=:,&|?\[{] {0,3})|(?<=return ))/(?![ /*])(?:\\.|[^/\\])*/|(?<!\w)Regex\(.*"##)
        let lines = text.components(separatedBy: "\n")
        return lines.indices.filter { i in
            let line = lines[i]
            guard line.contains(#"\b"#) else { return false }
            let regex = token.matches(in: line, range: NSRange(line.startIndex..., in: line)).contains { m in
                guard let found = Range(m.range, in: line).map({ line[$0] }) else { return false }
                return !found.hasPrefix("\"") && !found.hasPrefix("#\"") && !found.hasPrefix("//") && found.contains(#"\b"#)
            }
            let rest = lines[(i + 1)...].prefix { $0.drop { $0 == " " }.hasPrefix(".") }
            return regex && !([line] + rest).contains { $0.contains("wordBoundaryKind") }
        }.map { $0 + 1 }
    }

    func testEveryRegexWithAWordBoundaryInTheTestsSaysWhichKind() throws {
        let planted = [#"let a = text.contains(/\bname\b/)"#,
                       #"    /\.page\b/"#,
                       #"let b = #/Timer\b|x/#"#,
                       ##"let c = try Regex("\\b\(word)\\b")"##,
                       #"return /\bname/"#]
        for line in planted { XCTAssertEqual(try Self.bare(in: line), [1], line) }
        let fine = [#"let a = /\bname\b/.wordBoundaryKind(.simple)"#,
                    #"let a = /\bname\b/"# + "\n    .wordBoundaryKind(.simple)",
                    ##"let b = try NSRegularExpression(pattern: #"\bname\b"#)"##,
                    ##"let c = text.range(of: #"\bname\b"#, options: .regularExpression)"##,
                    #"// a /\bname\b/ in a comment"#,
                    #"let d = "a\\b""#]
        for line in fine { XCTAssertEqual(try Self.bare(in: line), [], line) }

        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = (FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 100, "the walk found the tests")
        var found: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            found += try Self.bare(in: text).map { "\(file.lastPathComponent):\($0)" }
        }
        XCTAssertEqual(found.sorted(), [], "add .wordBoundaryKind(.simple)")
    }
}

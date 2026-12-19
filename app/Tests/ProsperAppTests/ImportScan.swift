import Foundation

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

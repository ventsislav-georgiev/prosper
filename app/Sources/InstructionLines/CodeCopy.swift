import Foundation
import InstructionCore
import ProcessMemoryCore

public enum CodeCopyRefusal: Error, Equatable, Sendable {
    case tooManyLines(Int)
    case stillLoading
}

/// Selected lines as text, one row for each.
public enum CodeCopy {
    public enum Form: CaseIterable, Sendable { case bytes, instructions, bytesAndInstructions, addresses }

    /// Bytes or instructions alone have no address; both together have one in front.
    /// #3504: `note`: what a person wrote about the line at an address, in one line. It stands behind the instruction.
    public static func text(_ lines: [CodeLine], as form: Form, note: (UInt64) -> String? = { _ in nil }) -> String {
        lines.map { line in
            switch form {
            case .bytes: line.bytesText
            case .instructions: line.text + behind(line, note)
            case .bytesAndInstructions: [line.addressText, line.bytesText, line.text].joined(separator: "\t") + behind(line, note)
            case .addresses: line.addressText
            }
        }.joined(separator: "\n")
    }
    private static func behind(_ line: CodeLine, _ note: (UInt64) -> String?) -> String { note(line.address).map { "; " + $0 } ?? "" }

    /// The lines from the one that holds the first address to the one that holds the last, also those outside of a page.
    /// `pages` stays as it is, and nothing is cut short in silence.
    public static func text(_ range: ClosedRange<UInt64>, as form: Form, of pages: CodePages, memory: any CodeMemory,
                            names: (any CodeNames)? = nil, note: (UInt64) -> String? = { _ in nil }) throws(CodeCopyRefusal) -> String {
        var pages = pages, lines: [CodeLine] = [], at: UInt64? = range.lowerBound
        while let here = at, here <= range.upperBound {
            let (new, isWaiting) = pages.plain(from: here, memory: memory, names: names)
            let own = new.prefix { $0.address <= range.upperBound }
            guard lines.count + own.count <= CodeLimits.linesCopied else { throw .tooManyLines(CodeLimits.linesCopied) }
            lines += own
            if isWaiting, own.count == new.count, new.last.map({ $0.last < range.upperBound }) ?? true { throw .stillLoading }
            at = new.last.flatMap { $0.last == .max ? nil : $0.last + 1 }
        }
        return text(lines, as: form, note: note)
    }
}

public enum CodeWords {
    public static func refusal(_ refusal: CodeCopyRefusal, locale: Locale) -> String {
        switch refusal {
        case .tooManyLines(let limit): "At most \(limit.formatted(.number.locale(locale))) lines can be copied at once."
        case .stillLoading: "Some of these lines have not been read yet."
        }
    }
}

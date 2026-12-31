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
    public static func text(_ lines: [CodeLine], as form: Form) -> String {
        lines.map { line in
            switch form {
            case .bytes: line.bytesText
            case .instructions: line.text
            case .bytesAndInstructions: [line.addressText, line.bytesText, line.text].joined(separator: "\t")
            case .addresses: line.addressText
            }
        }.joined(separator: "\n")
    }

    /// The lines from the one that holds the first address to the one that holds the last, also those outside of a page.
    /// `pages` stays as it is, and nothing is cut short in silence.
    public static func text(_ range: ClosedRange<UInt64>, as form: Form, of pages: CodePages, memory: any CodeMemory,
                            names: (any CodeNames)? = nil) throws(CodeCopyRefusal) -> String {
        var pages = pages, lines: [CodeLine] = [], at: UInt64? = range.lowerBound
        while let here = at, here <= range.upperBound {
            let (new, isWaiting) = pages.plain(from: here, memory: memory, names: names)
            let own = new.prefix { $0.address <= range.upperBound }
            guard lines.count + own.count <= CodeLimits.linesCopied else { throw .tooManyLines(CodeLimits.linesCopied) }
            lines += own
            if isWaiting, own.count == new.count, new.last.map({ $0.last < range.upperBound }) ?? true { throw .stillLoading }
            at = new.last.flatMap { $0.last == .max ? nil : $0.last + 1 }
        }
        return text(lines, as: form)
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

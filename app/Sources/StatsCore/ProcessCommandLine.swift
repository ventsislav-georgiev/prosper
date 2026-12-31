// #3233: what a row of the list has of a program's arguments and of its working folder. Both are asked for by who shows them,
// never by the reading of the list.

import Foundation

/// A program's arguments on one line. They can hold passwords: nothing that prints this value has them.
public enum ProcessRowCommandLine: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// `line`: empty: it was started without any.
    case late, line(String), not(ProcessDetailFault)
    public var text: String? { if case .line(let text) = self { text } else { nil } }
    public var description: String { text == nil ? "no arguments known" : "arguments" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension ProcessArguments {
    /// The same with the program's own name. For an answer that `parse` did not read.
    public func withoutVariables(path: String?) -> ProcessArguments {
        let (rest, isCut) = behindName(path: path)
        return ProcessArguments(list.prefix(1) + rest, isCut: isCut)
    }

    /// The arguments behind the program's own name, and whether some are missing.
    ///
    /// macOS says how many texts there were at the start, and `split` stops there. A program that has written one title over all
    /// of them has fewer now, and its variables would be counted in their place. That shows: a title has a blank and is not the
    /// name of the program's file. Then everything from the first text that looks like a variable is left out.
    public func behindName(path: String?) -> (list: [String], isCut: Bool) {
        var rest = Array(list.dropFirst())
        guard let own = list.first, own.contains(where: \.isWhitespace), Self.file(own) != path.map(Self.file) else { return (rest, isCut) }
        let first = rest.firstIndex(where: Self.isVariable)
        if let first { rest.removeSubrange(first...) }
        while rest.last?.isEmpty == true { rest.removeLast() }      // what the title left of them
        return (rest, isCut || first != nil)
    }

    /// The last part of a path; a login shell has a "-" before its name.
    private static func file(_ path: String) -> Substring {
        let last = path.split(separator: "/").last ?? ""
        return last.hasPrefix("-") ? last.dropFirst() : last
    }

    /// NAME=value. An option such as --name=value is none, nor is a path.
    static func isVariable(_ text: String) -> Bool {
        guard let mark = text.firstIndex(of: "="), mark != text.startIndex, !text.hasPrefix("-") else { return false }
        return !text[..<mark].contains { $0 == "/" || $0.isWhitespace }
    }
}

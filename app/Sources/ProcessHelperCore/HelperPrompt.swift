import Darwin
import Foundation

/// #3648: the text in macOS' dialog: what is to be done, and every program on a line of its own. The names are the helper's own
/// finding; whoever made a program chose its name, so nothing in it may turn, hide or move the rest of the text.
package enum HelperPrompt {
    /// Signs on one line, without the number before it.
    static let most = 40, mostMarks = 2

    struct Named: Sendable, Equatable {
        var pid: Int32
        /// The real path of the bundle, or of the program.
        var path: String?
        var user: uid_t?
    }

    /// - Parameter connection: #3678: the one that is to be closed, as the helper found it.
    static func text(_ action: HelperAction, _ programs: [Named], person: uid_t, connection: HelperConnection? = nil) -> String {
        // The name comes last: whoever made the program chose it.
        if let connection {
            return "Prosper wants to close one connection.\nTo: \(connection.remote.text)\nProgram: \(lines(programs, person: person).joined(separator: ", "))"
        }
        let head = switch action {
        case .end: "Prosper wants to end:"
        case .forceEnd: "Prosper wants to end at once, without saving:"
        case .priority(let value): "Prosper wants to set the priority to \(value) (0 is normal, 20 is lowest) for:"
        case .background(true): "Prosper wants to let these run slower, in the background:"
        case .background(false): "Prosper wants to let these run at normal speed again:"
        case .purge: "Prosper wants to clear this Mac's memory caches. Programs then read their files from the disk again, so this Mac is slower for a moment."
        case .close: "Prosper wants to close a connection of:"
        case .job: "Prosper wants to change a job of the whole Mac."     // never shown: HelperJobAsk.text has the words
        }
        return ([head] + lines(programs, person: person).enumerated().map { "\($0 + 1). \($1)" }).joined(separator: "\n")
    }

    /// A name that is cut, empty or there twice carries the process number. Another user is always told.
    static func lines(_ programs: [Named], person: uid_t) -> [String] {
        let names = programs.map { name($0.path) }
        return zip(programs, names).map { program, name in
            let user = program.user == person ? nil : program.user.map { $0 == 0 ? "root" : "user \($0)" } ?? "user not known"
            let short = line(name, [user])
            let isClear = name.contains { $0.isLetter || $0.isNumber } && names.filter { $0 == name }.count == 1
            if isClear, let short { return short }
            guard !name.isEmpty else { return "process \(program.pid)" + tail([user]) }
            let facts = ["process \(program.pid)", user]
            return line(name, facts) ?? line(cut(name, most - tail(facts).unicodeScalars.count), facts) ?? "process \(program.pid)"
        }
    }

    /// nil: longer than a line.
    private static func line(_ name: String, _ facts: [String?]) -> String? {
        let all = name + tail(facts)
        return all.unicodeScalars.count <= most ? all : nil
    }

    private static func tail(_ facts: [String?]) -> String {
        let known = facts.compactMap(\.self)
        return known.isEmpty ? "" : " (" + known.joined(separator: ", ") + ")"
    }

    /// Whole signs only, and counted by their parts: one sign can be made of very many.
    private static func cut(_ name: String, _ room: Int) -> String {
        var kept = "", used = 1   // the dots
        for sign in name {
            used += sign.unicodeScalars.count
            guard used <= room else { break }
            kept.append(sign)
        }
        return kept + "…"
    }

    /// The last part of the path, without the signs that are not seen: control and turning signs, line ends, those without a
    /// width. Every kind of blank is one plain space. #3654: a sign keeps two marks above or below it, or they reach other lines.
    static func name(_ path: String?) -> String {
        guard var last = path?.split(separator: "/").last.map(String.init) else { return "" }
        if last.hasSuffix(".app") { last.removeLast(4) }
        return seen(last)
    }

    /// #3667: a name the app has, for a line of the app's own, by the same rules. Empty: nothing of it can be seen.
    package static func shown(_ name: String) -> String {
        let seen = seen(name)
        return seen.unicodeScalars.count <= most ? seen : cut(seen, most)
    }

    private static func seen(_ last: String) -> String {
        var clean = String.UnicodeScalarView(), marks = 0
        for scalar in last.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: continue
            case .spaceSeparator: (clean, marks) = (clean + [" "], 0)
            case let kind where !scalar.properties.isDefaultIgnorableCodePoint:
                marks = [.nonspacingMark, .spacingMark, .enclosingMark].contains(kind) ? marks + 1 : 0
                if marks <= mostMarks { clean.append(scalar) }
            default: continue
            }
        }
        return String(clean).split(separator: " ").joined(separator: " ")
    }
}

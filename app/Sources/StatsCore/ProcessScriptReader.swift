// #3643: which script an interpreter runs, for the commands about programs, and where a folder really is. Arguments can hold
// passwords. So of them only the name of a file leaves this place, and only when it is sure to be the script: whenever
// something in front of it is not known, there is no answer.

import Darwin
import Foundation

package enum ProcessScript {
    struct Options {
        /// Options of one letter that take nothing; several can stand behind one "-".
        var letters = ""
        /// Whole ones that take nothing, also as "name=value" where a "=" stands at their end.
        var alone: Set<String> = []
        /// Those that take the argument behind them.
        var withNext: Set<String> = []
        /// A word in front of the script. Without it there are other words that are no files.
        var run: String?
    }

    /// -c, -e and -m are in none of them, nor what reads the program from elsewhere.
    static let known: [String: Options] = {
        let shell = Options(letters: "xuvlifnpabhkBCEHPT", alone: ["--login", "--norc", "--noprofile", "--posix"])
        return [
            "python": Options(letters: "bBdEiIOPqRsSuvx"),
            "node": Options(alone: ["--inspect", "--inspect=", "--inspect-brk", "--inspect-brk=", "--no-warnings", "--no-deprecation", "--trace-warnings", "--trace-deprecation", "--enable-source-maps",
                                    "--expose-gc", "--preserve-symlinks", "--watch", "--max-old-space-size=", "--stack-size=", "--unhandled-rejections=", "--require=", "--import=", "--loader="],
                            withNext: ["-r", "--require", "--import", "--loader"]),
            "ruby": Options(letters: "dvw"),
            "perl": Options(letters: "tTwW"),
            "bash": shell, "sh": shell,
            "zsh": Options(letters: "xuvlifnd"),
            "osascript": Options(letters: "i", withNext: ["-l", "-s"]),
            "bun": Options(alone: ["--watch", "--hot", "--smol", "--silent", "--bun", "-b"], run: "run"),
            "deno": Options(letters: "Aq", alone: ["--allow-all", "--allow-read", "--allow-read=", "--allow-write", "--allow-write=", "--allow-net", "--allow-net=", "--allow-env", "--allow-env=",
                                                   "--allow-run", "--allow-run=", "--allow-sys", "--allow-ffi", "--no-check", "--no-prompt", "--watch", "--quiet"], run: "run"),
        ]
    }()

    /// By the file that runs, "python3.12" too. nil: no interpreter.
    static func options(of program: String) -> Options? {
        guard let file = program.split(separator: "/").last?.lowercased() else { return nil }
        return known[file] ?? known[String(file.reversed().drop { $0.isASCII && $0.isNumber || $0 == "." }.reversed())]
    }

    package static func isInterpreter(_ program: String?) -> Bool { program.flatMap(options) != nil }

    /// An app can carry an interpreter of its own, and a password program is an app too. Python's own one and Xcode are none.
    static func isInAnApp(_ program: String) -> Bool {
        let parts = program.split(separator: "/").map { $0.lowercased() }
        return parts.enumerated().contains { place, part in
            guard part.hasSuffix(".app") else { return false }
            if part == "python.app", parts[..<place].contains(where: { $0.hasPrefix("python") && $0.hasSuffix(".framework") }) { return false }
            return !(part.hasPrefix("xcode") && parts[(place + 1)...].starts(with: ["contents", "developer"]))
        }
    }

    /// The argument that is the script; whether there is such a file is not known yet. `arguments`: behind the program's own name.
    static func argument(_ program: String, _ arguments: [String]) -> String? {
        guard let options = options(of: program) else { return nil }
        var rest = arguments[...], isBehindRun = options.run == nil
        while let one = rest.popFirst() {
            if one == "--" { return rest.first.flatMap { $0.isEmpty ? nil : $0 } }
            if !isBehindRun, one == options.run {
                isBehindRun = true
                continue
            }
            guard one.hasPrefix("-") else {
                // "bun install" has no file, even when one is called so, and "bun run build" is most often none.
                let isSure = !one.isEmpty && (options.run == nil || one.contains("/") || one.contains("."))
                return isSure ? one : nil
            }
            if options.withNext.contains(one) {
                guard rest.popFirst() != nil else { return nil }
                continue
            }
            let name = one.firstIndex(of: "=").map { String(one[...$0]) } ?? one
            let letters = one.dropFirst()
            guard options.alone.contains(name) || (!letters.isEmpty && letters.allSatisfy(options.letters.contains)) else { return nil }
        }
        return nil
    }
}

/// As it stands it asks nobody and finds nothing. Never on the main thread.
package struct ProcessScriptReader: Sendable {
    var arguments: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments> = { _ in .not(.refused) }
    var folder: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<String> = { _ in .not(.refused) }
    var signing: @Sendable (ProcessIdentity) -> ProcessSigning? = { _ in nil }
    /// A regular file that macOS lets Prosper look at without asking the person. It can wait for a disk.
    var isFile: @Sendable (_ path: String) -> Bool = { _ in false }
    /// Of the makers of password, wallet and security programs: their programs are not asked.
    var protectedTeams: Set<String> = []
    /// Seconds for the disk, for all files together.
    var patience = 1.0
    private let files = OneAtATime()
    package init() {}

    package static func live(protectedTeams: Set<String>) -> ProcessScriptReader {
        let calls = ProcessDetailSource.live { _, _ in nil }
        var reader = ProcessScriptReader()
        (reader.arguments, reader.folder, reader.protectedTeams) = (calls.arguments, calls.folder, protectedTeams)
        reader.signing = { calls.facts($0)?.signing.value }
        reader.isFile = { path in
            guard case .success(let found) = FileSignatureReader.live.follow(path), case .file = found.place else { return false }
            return true
        }
        return reader
    }

    /// The names of their scripts, of `rows` that are the person's own. `isWhole` false: the disk did not answer in time.
    package func names(_ rows: [ProcessRow]) -> (names: [ProcessIdentity: String], isWhole: Bool) {
        let paths = Dictionary(rows.compactMap { row in path(row).map { (row.id, $0) } }, uniquingKeysWith: { first, _ in first })
        guard !paths.isEmpty else { return ([:], true) }
        let wanted = Set(paths.values), isFile = isFile
        guard let there = files.run(patience, { wanted.filter(isFile) }) else { return ([:], false) }
        return (paths.filter { there.contains($0.value) }.mapValues { ($0 as NSString).lastPathComponent }, true)
    }

    private func path(_ row: ProcessRow) -> String? {
        guard let program = row.path, ProcessScript.isInterpreter(program), !ProcessScript.isInAnApp(program),
              let signing = signing(row.id), signing.isTeamKnown, signing.team.map(protectedTeams.contains) != true,
              let arguments = arguments(row.id).value else { return nil }
        let behind = arguments.behindName(path: program)
        guard !behind.isCut, let script = ProcessScript.argument(program, behind.list) else { return nil }
        if script.hasPrefix("/") { return script }
        return folder(row.id).value.map { $0 + "/" + script }
    }

    /// A disk that never answers keeps one thread and no more.
    private final class OneAtATime: @unchecked Sendable {       // `isTaken` only under `lock`
        private let lock = NSLock()
        private var isTaken = false

        func run(_ seconds: Double, _ work: @escaping @Sendable () -> Set<String>) -> Set<String>? {
            guard lock.withLock({ defer { isTaken = true }; return !isTaken }) else { return nil }
            let found = Box(), isDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                found.value = work()
                lock.withLock { isTaken = false }
                isDone.signal()
            }
            return isDone.wait(timeout: .now() + seconds) == .success ? found.value : nil
        }
        private final class Box: @unchecked Sendable { var value: Set<String> = [] }     // read only behind the signal
    }
}

// MARK: - A folder that somebody names

package enum WorkFolder: Sendable, Equatable {
    /// Written as the kernel writes the working folder of a program.
    case at(String), not(FileSignatureFault)

    /// It waits for the disk. Nothing is looked at where macOS would ask the person. `notAFile`: it is no folder.
    @Sendable package static func live(_ path: String) -> WorkFolder {
        switch FileSignatureReader.live.follow(path) {
        case .failure(let fault): return .not(fault.why)
        case .success(let found):
            guard case .folder = found.place else { return .not(.notAFile) }
            guard let real = ProcessBundle.real(found.path) else { return .not(.refused) }
            // The disk of the person's own files is also there by a second path, which the kernel does not use.
            let second = "/System/Volumes/Data"
            guard real.hasPrefix(second + "/") else { return .at(real) }
            let usual = String(real.dropFirst(second.count))
            return .at(isSame(real, usual) ? usual : real)
        }
    }

    private static func isSame(_ one: String, _ other: String) -> Bool {
        var first = stat(), second = stat()
        return lstat(one, &first) == 0 && lstat(other, &second) == 0 && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// Byte for byte: "/work/api-old" is not in "/work/api".
    package static func contains(_ folder: String, _ path: String) -> Bool {
        let folder = Array(folder.utf8.reversed().drop { $0 == 47 }.reversed()), path = Array(path.utf8)
        return path.starts(with: folder) && (path.count == folder.count || path[folder.count] == 47)
    }
}

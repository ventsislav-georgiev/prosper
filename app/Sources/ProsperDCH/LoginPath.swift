// #578 r2: the user's login PATH. #2690 (phase 5c1): out of AgentIslandActions.swift into ProsperDCH with DchCommand,
// which reads its cache; `package` access, no other change.

import Foundation

/// The user's login PATH, read once from `$SHELL -l -i -c` (#578 r2). #1876: interactive, as dch --revive's own
/// login env (dch.c `-l -i -c`), so the ~/.zshrc dirs are in it and a Resume's PATH override keeps them.
package enum LoginPath {
    package static let marker = "__PROSPER_LOGIN_PATH__"
    /// Markers around the value, so profile output before or after is ignored.
    package static let script = "printf '\(marker)%s\(marker)' \"$PATH\""
    package static let timeout: TimeInterval = 4
    /// #1876: the login shell's flags, interactive so it reads ~/.zshrc too (dch --revive's own flags).
    package static let shellArgs = ["-l", "-i", "-c"]

    /// stdout of `shell -l -i -c script`; nil when it timed out.
    package typealias Probe = @Sendable (_ shell: String, _ script: String) -> Data?

    package static let shellProbe: Probe = { shell, script in
        DchCommand.bounded(timeout) { onPid, onExit in
            // stdin: an empty pipe (dch uses /dev/null), so an rc that reads input gets EOF, never a terminal
            DchCommand.runCapturingBoth(args: shellArgs + [script], env: ProcessInfo.processInfo.environment,
                                        path: shell, onPid: onPid, onExit: onExit, stdin: Data()).out
        }
    }

    /// The text between the first two markers; nil without both or when empty.
    package static func parse(_ out: String) -> String? {
        let parts = out.components(separatedBy: marker)
        guard parts.count >= 3, !parts[1].isEmpty else { return nil }
        return parts[1]
    }

    /// Always present, in case the probe failed or an rc file left one out (~/.local/bin: headroom).
    package static func wellKnown(home: String) -> [String] {
        ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", home + "/.local/bin"]
    }

    /// The login PATH with any missing well-known dir after it (its order wins);
    /// without one, the well-known dirs in front of the process PATH. Deduplicated.
    package static func path(login: String?, process: String, home: String) -> String {
        let split = { (p: String) in p.split(separator: ":").map(String.init) }
        let dirs = login.map { split($0) + wellKnown(home: home) } ?? wellKnown(home: home) + split(process)
        var seen = Set<String>()
        return dirs.filter { seen.insert($0).inserted }.joined(separator: ":")
    }

    package final class Cache: @unchecked Sendable {
        package let lock = NSLock()
        package var path: String?

        package init() {}
    }
    package static let shared = Cache()

    /// Probed at most once per process once it works; a timeout or a parse
    /// failure is not cached, so the next control use retries. Off main.
    package static func read(shell: String? = ProcessInfo.processInfo.environment["SHELL"],
                     cache: Cache = shared, probe: Probe = shellProbe) -> String? {
        if let hit = cache.lock.withLock({ cache.path }) { return hit }
        let shell = shell.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        guard let out = probe(shell, script), let p = parse(String(decoding: out, as: UTF8.self)) else { return nil }
        cache.lock.withLock { cache.path = p }
        return p
    }

    /// #870 (errata A11): one variable of the login env, e.g. CLAUDE_CONFIG_DIR. "" when it is unset
    /// there, nil when the probe failed (the caller retries later). `name` is a constant identifier.
    /// r2: no `${…}` expansion, so the script is valid in zsh, bash and fish alike; printenv ends the
    /// value with one newline (prints nothing when unset), and exactly that one is dropped.
    package static func value(of name: String, shell: String? = ProcessInfo.processInfo.environment["SHELL"],
                      probe: Probe = shellProbe) -> String? {
        guard name.range(of: "^[A-Z_][A-Z0-9_]*$", options: .regularExpression) != nil else { return nil }
        let shell = shell.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        guard let out = probe(shell, "printf '\(marker)'; /usr/bin/printenv \(name); printf '\(marker)'") else { return nil }
        let parts = String(decoding: out, as: UTF8.self).components(separatedBy: marker)
        guard parts.count >= 3 else { return nil }
        let v = parts[1]
        return v.utf8.last == UInt8(ascii: "\n") ? String(decoding: v.utf8.dropLast(), as: UTF8.self) : v
    }
}

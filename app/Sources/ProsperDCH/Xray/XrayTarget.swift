import Foundation
import ProsperEngineKernel

// #2755 (X-ray phase 2): the session a read names, its argv, stdin form and env, moved from ProsperApp's XrayPanel.swift
// (the struct), XrayRefCard.swift (the ref argv and refCall) and XrayRefLink.swift (the target of a session key). The
// sidebar row rules (of(row), shell, recordTarget) stay in ProsperApp as an extension, at the same text.

/// The session a read names: a local one by name in its socket dir, a remote one as "host:name" (design 3.5).
package struct XrayTarget: Hashable, Sendable {
    package let name: String
    /// The local session's socket dir; nil for a remote row (the default dir's dch dials the host).
    package let dir: String?

    /// #2073: an ended History record (`<file>.json`), read only: no answer or other write ever runs for it.
    package var record = false

    /// #2755: spelled out (a package type's memberwise init is internal), with the memberwise default.
    package init(name: String, dir: String?, record: Bool = false) { (self.name, self.dir, self.record) = (name, dir, record) }

    /// #1568 (X-R a): a terminal session's X-ray target: a remote row's "host:name" with no dir (dch dials the host), a
    /// local one's name and socket dir. Nil: no name, or a host or name dch would read as a flag (XrayTarget.of's rule).
    /// #2755: moved from XrayRefLink.target (ProsperApp), which forwards.
    package static func of(key: AgentSessionKey) -> XrayTarget? {
        guard !key.name.isEmpty, !key.name.hasPrefix("-") else { return nil }
        guard let host = key.remoteHost else { return XrayTarget(name: key.name, dir: key.dir) }
        return host.isEmpty || host.hasPrefix("-") ? nil : XrayTarget(name: "\(host):\(key.name)", dir: nil)
    }

    package func args(_ form: String) -> [String] { ["--xray", name, "--\(form)", "--json"] }
    /// #1389: dch README "dch --xray <n> --json  # a session's chapters (prompts / commands) as one JSON object".
    package var chaptersArgs: [String] { ["--xray", name, "--json"] }
    /// #1355: dch README "dch --xray <n> --search <text> --json"; the text is checked by DchCtl.searchOK first.
    /// #1611: `scope` "project" (dch 1.110.0, #498) adds the other sessions' hits, grouped; nil: one session, as before.
    package func searchArgs(_ text: String, scope: String? = nil) -> [String] {
        ["--xray", name, "--search", text] + (scope.map { ["--scope", $0] } ?? []) + ["--json"]
    }
    /// #1472 b: dch.1 "dch --xray <n> --chapter <anchor> --json" (host:name for remote); the anchor is checked first.
    package func chapterArgs(_ anchor: String) -> [String] { ["--xray", name, "--chapter", anchor, "--json"] }
    /// #1410: a local name takes the text on stdin ("-" in argv), so it never shows in ps; a remote one keeps
    /// it in argv (dch reads "-" there as the text itself; the serve path hides it). #1442: dch 1.84.0 reads stdin for
    /// every local name, one with ":" included. #1443: older dch (1.78 to 1.83) reads "-" as the text itself, so stdin
    /// only for a probed `version` at stdinMinimum or later; unknown (nil: no probe yet) goes in argv.
    package func viaStdin(_ text: String, version: [Int]?) -> (arg: String, stdin: Data?) {
        dir == nil || !(version.map { DchCommand.isAtLeast($0, Self.stdinMinimum) } ?? false)
            ? (text, nil) : ("-", Data((text + "\n").utf8))
    }
    package static let stdinMinimum = [1, 84, 0]
    /// #2755: DchCommand.listEnv, which ProsperApp's AgentIsland.listEnv forwards to.
    package var env: [String: String] { DchCommand.listEnv(dir: dir ?? DchCommand.defaultSocketDir) }
}

extension XrayTarget {
    /// #1416: dch README "dch --xray <n> --ref <ref> --scope project --full --json"; the text is checked first (runRef).
    /// #1560: `scope` "all" for the card's Other projects row.
    package func refArgs(_ text: String, scope: String = "project") -> [String] { ["--xray", name, "--ref", text, "--scope", scope, "--full", "--json"] }

    /// #1565 (6.2, dch README v1.99.0 :394, :1704-1742): the hover card's light read: no --full, a budget in 50...300.
    package func lightArgs(_ text: String, budget: Int) -> [String] {
        ["--xray", name, "--ref", text, "--scope", "project", "--budget-ms", "\(min(max(budget, 50), 300))", "--json"]
    }
}

extension XrayTarget {
    /// #1623: dch 1.113.0 (#518) takes `--no-github` with --ref; DCH_NO_GITHUB=1 turns the lookup off for one local call (1.111.0+).
    package static let noGithubMinimum = [1, 113, 0]

    /// #1623: a ref read's argv and env with the GitHub lookup setting applied; `lookups` on changes nothing. Off: a local
    /// read (dir set) gets the env var; a remote or --requests read gets `--no-github` before the closing --json, only when
    /// the local dch (it forwards the flag) is 1.113.0+, and `flagged` says a refusing host may need the plain argv again.
    package func refCall(_ args: [String], version: [Int]?, lookups: Bool) -> (args: [String], env: [String: String], flagged: Bool) {
        var env = self.env
        guard !lookups else { return (args, env, false) }
        guard dir == nil else { env["DCH_NO_GITHUB"] = "1"; return (args, env, false) }
        guard let version, DchCommand.isAtLeast(version, Self.noGithubMinimum), args.last == "--json" else { return (args, env, false) }
        return (args.dropLast() + ["--no-github", "--json"], env, true)
    }
}

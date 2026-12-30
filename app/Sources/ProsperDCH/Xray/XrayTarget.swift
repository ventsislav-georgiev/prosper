import Foundation
import ProsperEngineKernel

// #2755 (X-ray phase 2): the session a read names, its argv, stdin form and env, moved from ProsperApp's XrayPanel.swift
// (the struct), XrayRefCard.swift (the ref argv and refCall) and XrayRefLink.swift (the target of a session key). The
// sidebar row rules (of(row), shell, recordTarget) stay in ProsperApp as an extension, at the same text.

/// The session a read names: a local one by name in its socket dir, another Mac's by its host and its name there
/// (design 3.5). #3281: the host is a value of its own and part of the identity, so a session of this Mac named "mini:api"
/// and "api" on "mini" are two targets for every store, cache, follow and panel. A target with no socket dir is only made
/// with a host (init?(host:name:)).
package struct XrayTarget: Hashable, Sendable {
    /// #3281: the other Mac, as dch named it; nil: this Mac.
    package let host: String?
    /// #3281: the session's name on its own Mac.
    package let session: String
    /// The name to show: "host:name" for another Mac's. Never a key alone: this Mac may have a session of that name.
    package var name: String { host.map { "\($0):\(session)" } ?? session }
    /// The local session's socket dir; nil for a remote row (the default dir's dch dials the host).
    package let dir: String?

    /// #2073: an ended History record (`<file>.json`), read only: no answer or other write ever runs for it.
    package var record = false

    /// #2755: spelled out (a package type's memberwise init is internal), with the memberwise default.
    package init(name: String, dir: String, record: Bool = false) {
        (self.host, self.session, self.dir, self.record) = (nil, name, dir, record)
    }

    /// #3281: session `name` of another Mac. Nil: a host or name that is empty, or that dch would read as a flag.
    package init?(host: String, name: String) {
        guard !host.isEmpty, !host.hasPrefix("-"), !name.isEmpty, !name.hasPrefix("-") else { return nil }
        (self.host, self.session, self.dir) = (host, name, nil)
    }

    /// #1568 (X-R a): a terminal session's X-ray target: a remote row's host and name with no dir (dch dials the host), a
    /// local one's name and socket dir. Nil: no name, or a host or name dch would read as a flag (XrayTarget.of's rule).
    /// #2755: moved from XrayRefLink.target (ProsperApp), which forwards.
    package static func of(key: AgentSessionKey) -> XrayTarget? {
        guard !key.name.isEmpty, !key.name.hasPrefix("-") else { return nil }
        guard let host = key.remoteHost else { return XrayTarget(name: key.name, dir: key.dir) }
        return XrayTarget(host: host, name: key.name)
    }

    /// #3281: the dch from which `--host H --xray NAME` never looks at this Mac's names, in every form. Before it, H:NAME
    /// takes a session or a History record of this Mac named exactly that first.
    package static let hostMinimum = [1, 306, 0]
    /// #3281: whether `version` (this Mac's dch; nil: not known) takes a host of its own.
    package static func takesHost(_ version: [Int]?) -> Bool { version.map { DchCommand.isAtLeast($0, hostMinimum) } ?? false }

    /// #3281: the beginning of every X-ray argv that names this session, written here alone. The host is one argv word.
    package func head(dch version: [Int]?) -> [String] {
        guard let host, Self.takesHost(version) else { return ["--xray", name] }
        return ["--host", host, "--xray", session]
    }

    /// #3281: an argv `head` began, read back: its head, the session it names (XrayTarget.name) and the flags after it.
    /// Nil: neither form.
    package static func split(_ args: [String]) -> (head: [String], name: String, rest: [String])? {
        if args.count >= 2, args[0] == "--xray" { return (Array(args.prefix(2)), args[1], Array(args.dropFirst(2))) }
        guard args.count >= 4, args[0] == "--host", args[2] == "--xray" else { return nil }
        return (Array(args.prefix(4)), "\(args[1]):\(args[3])", Array(args.dropFirst(4)))
    }

    package func args(_ form: String, dch version: [Int]?) -> [String] { head(dch: version) + ["--\(form)", "--json"] }
    /// #1389: dch README "dch --xray <n> --json  # a session's chapters (prompts / commands) as one JSON object".
    package func chaptersArgs(dch version: [Int]?) -> [String] { head(dch: version) + ["--json"] }
    /// #1355: dch README "dch --xray <n> --search <text> --json"; the text is checked by DchCtl.searchOK first.
    /// #1611: `scope` "project" (dch 1.110.0, #498) adds the other sessions' hits, grouped; nil: one session, as before.
    package func searchArgs(_ text: String, scope: String? = nil, dch version: [Int]?) -> [String] {
        head(dch: version) + ["--search", text] + (scope.map { ["--scope", $0] } ?? []) + ["--json"]
    }
    /// #1472 b: dch.1 "dch --xray <n> --chapter <anchor> --json" (host:name for remote); the anchor is checked first.
    package func chapterArgs(_ anchor: String, dch version: [Int]?) -> [String] { head(dch: version) + ["--chapter", anchor, "--json"] }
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
    /// #3298: this Mac's "mini:api" stays here (DchHere).
    package var env: [String: String] {
        DchHere.env(DchCommand.listEnv(dir: dir ?? DchCommand.defaultSocketDir), names: host == nil ? [session] : [])
    }
}

extension XrayTarget {
    /// #1416: dch README "dch --xray <n> --ref <ref> --scope project --full --json"; the text is checked first (runRef).
    /// #1560: `scope` "all" for the card's Other projects row.
    package func refArgs(_ text: String, scope: String = "project", dch version: [Int]?) -> [String] { head(dch: version) + ["--ref", text, "--scope", scope, "--full", "--json"] }

    /// #1565 (6.2, dch README v1.99.0 :394, :1704-1742): the hover card's light read: no --full, a budget in 50...300.
    package func lightArgs(_ text: String, budget: Int, dch version: [Int]?) -> [String] {
        head(dch: version) + ["--ref", text, "--scope", "project", "--budget-ms", "\(min(max(budget, 50), 300))", "--json"]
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

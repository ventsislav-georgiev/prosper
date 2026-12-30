import Foundation

/// #3298, #3304: a dch call about a session or History record of this Mac whose name has ":" says so. dch reads "mini:api"
/// as session api on the Mac mini when nothing here has that exact name (it ended, its record went); with DCH_NO_REMOTE=1
/// the call stays on this Mac.
///
/// The variable must never reach a session's own environment: every dch typed in that session later would lose its other
/// Macs. So by verb:
/// - a verb that starts nothing, and --restart (the master restarts with its own env, not the caller's): marked.
/// - an attach with both -E and -a (it joins, never creates, and never offers a picker): marked. Any other attach may
///   create: never.
/// - --revive hands its env on: marked only together with `--unset DCH_NO_REMOTE`, which dch takes out again before the
///   session starts (`call`). names() reads that pair, so a --revive without it is never marked.
/// - --spawn: never. A new session's name has no ":" (SessionActions.nameRefusal).
/// Never for a target with a host of its own, and never with a dch shim, which knows no other Macs.
package enum DchHere {
    package static let variable = "DCH_NO_REMOTE"

    /// #1499: the first dch whose --revive takes --env and --unset (this Mac only: dch refuses them for another).
    package static let reviveEnvMinimum = [1, 94, 0]

    /// The byte, as dch looks for it: ":" and a combining mark are one Character.
    package static func needs(_ names: [String]) -> Bool { names.contains { $0.utf8.contains(0x3a) } }

    /// `env` for a call that names `names`, all of this Mac: with the variable when any of them has ":".
    package static func env(_ env: [String: String], names: [String]) -> [String: String] {
        guard needs(names), SessionBackends.shim == nil else { return env }
        var env = env
        env[variable] = "1"
        return env
    }

    /// The same for a call in socket dir `dir`, whose names stand in its argv. The dir slot of another Mac's key ("@host",
    /// AgentSessionKey.remoteHost) changes nothing.
    package static func env(_ env: [String: String], dir: String, args: [String]) -> [String: String] {
        AgentSessionKey(dir: dir, name: "").remoteHost == nil ? self.env(env, names: names(args)) : env
    }

    /// The argv and env of any call, a --revive's too: one that names a ":" gets `--unset DCH_NO_REMOTE` with the variable.
    /// Neither when `env` has the variable already (the person set it: their sessions keep it) or when `version`, the dch
    /// that runs, is unknown or older than reviveEnvMinimum. `version` is asked only for such a --revive.
    package static func call(_ args: [String], _ env: [String: String], dir: String, version: () -> [Int]?)
        -> (args: [String], env: [String: String]) {
        var args = args
        if args.first == "--revive", needs(Array(args.dropFirst().prefix(1))), env[variable] == nil,
           AgentSessionKey(dir: dir, name: "").remoteHost == nil, SessionBackends.shim == nil,
           let v = version(), DchCommand.isAtLeast(v, reviveEnvMinimum) { args += unset }
        return (args, self.env(env, dir: dir, args: args))
    }

    private static let unset = ["--unset", variable]

    /// The verbs that name sessions or records and whose env no session inherits: with one name, or with a list. --xray is
    /// not here: its argv may name another Mac's session as "host:name" (XrayTarget.head), so XrayTarget and XrayReader say
    /// whose it is.
    private static let one: Set<String> = ["-k", "-m", "--group-set", "--read", "--status", "--send", "--keys",
                                           "--passive", "--active", "--stop-shell", "--view-agent"]
    private static let many: Set<String> = ["--say", "--stop", "--restart", "--pin", "--unpin", "--forget"]

    /// The names in a dch argv; none for any other verb (--spawn, an attach that may create, "--host" first, a shim's form).
    package static func names(_ args: [String]) -> [String] {
        guard let verb = args.first else { return [] }
        if args.starts(with: ["-E", "-a"]) { return Array(args.dropFirst(2).prefix(1)) }
        let unsets = verb == "--revive" && zip(args, args.dropFirst()).contains { [$0, $1] == unset }
        if one.contains(verb) || unsets { return Array(args.dropFirst().prefix(1)) }
        return many.contains(verb) ? Array(args.dropFirst().prefix { $0.utf8.first != 0x2d }) : []
    }
}

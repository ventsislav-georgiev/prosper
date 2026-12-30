import Foundation

/// #3298: a dch call about a session or History record of this Mac whose name has ":" says so. dch reads "mini:api" as
/// session api on the Mac mini when nothing here has that exact name (it ended, its record went); with DCH_NO_REMOTE=1
/// the call stays on this Mac.
///
/// Never for a call whose environment a new long-lived process may inherit (--spawn, --revive, --restart, an attach, which
/// may create): every dch typed in that session later would lose its other Macs. Never for a target with a host of its
/// own, and never with a dch shim, which knows no other Macs. A value the app's own environment holds is left as it is.
package enum DchHere {
    package static let variable = "DCH_NO_REMOTE"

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

    /// The verbs that name sessions or records and start no session: with one name, or with a list. --xray is not here: its
    /// argv may name another Mac's session as "host:name" (XrayTarget.head), so XrayTarget and XrayReader say whose it is.
    private static let one: Set<String> = ["-k", "-m", "--group-set", "--read", "--status", "--send", "--keys",
                                           "--passive", "--active", "--stop-shell", "--view-agent"]
    private static let many: Set<String> = ["--say", "--stop", "--pin", "--unpin", "--forget"]

    /// The names in a dch argv; none for any other verb (--revive, --restart and --spawn, "--host" first, a shim's form).
    package static func names(_ args: [String]) -> [String] {
        guard let verb = args.first else { return [] }
        if one.contains(verb) { return Array(args.dropFirst().prefix(1)) }
        return many.contains(verb) ? Array(args.dropFirst().prefix { $0.utf8.first != 0x2d }) : []
    }
}

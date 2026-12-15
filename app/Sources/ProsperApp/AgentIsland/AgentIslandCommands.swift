// AgentIsland's dch helpers the session backend uses (#2642 2c: moved out of AgentIslandModel.swift, no UI).
// The enum is declared in AgentIslandModel.swift; this extension holds only Foundation code.

import Foundation

extension AgentIsland {
    /// dch's env for one dir: DCH_SOCKET_DIR always set explicitly, because the
    /// Remote Terminal env pins the isolated dir whenever isolation is on.
    static func listEnv(dir: String, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env.removeValue(forKey: "DCH_SESSION")   // inside a dch session dch refuses to nest
        env["DCH_SOCKET_DIR"] = dir
        return env
    }
}

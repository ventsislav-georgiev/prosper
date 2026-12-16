// AgentIsland's dch helpers the session backend uses (#2642 2c: moved out of AgentIslandModel.swift, no UI).
// The enum is declared in AgentIslandModel.swift; this extension holds only Foundation code.

import Foundation
import ProsperDCH

extension AgentIsland {
    /// dch's env for one dir: DCH_SOCKET_DIR always set explicitly, because the
    /// Remote Terminal env pins the isolated dir whenever isolation is on.
    /// #2690: DchCommand.listEnv's (ProsperDCH), which the backends call.
    static func listEnv(dir: String, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        DchCommand.listEnv(dir: dir, base: base)
    }
}

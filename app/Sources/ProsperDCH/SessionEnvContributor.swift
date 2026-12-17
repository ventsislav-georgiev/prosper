/// #2644 (docs/prosper-as-library.md section 3 step 8): DCH's env port, moved from ProsperApp's AgentIslandController so a
/// component (the account pool) can hand DCH its routing without importing the app. The host composes the list of
/// contributors a new session gets (Prosper: AgentIslandController.sessionEnvContributors).

/// spec 6.1 (#871, #872): one piece of a new session's env, a pure function of the session's command (argv as the
/// person gave it, before dch's naming) and the env so far. Applied in order after spawnEnv's strip, on the --spawn
/// runner's queue (DispatchQueue.global), never main.
/// #2704: public (docs 2.2 sketched a protocol `env(forNew:)`; the shipped shape is this function type).
public typealias SessionEnvContributor = @Sendable (_ argv: [String], _ env: [String: String]) -> [String: String]
/// #1499: the --revive flags (`--unset K`, `--env K=V`) that carry a command's routing past dch's login-shell env.
package typealias ReviveEnvFlags = @Sendable (_ argv: [String]) -> [String]
/// #2031: the Codex --revive/--restart words for records' argvs (one, or a Restart all dir's Codex rows).
package typealias CodexReviveFlags = @Sendable (_ argvs: [[String]]) -> [String]
/// #2009: a new session's command with words added after argv[0] (the pool's Codex provider); the argv unchanged when none.
package typealias SessionArgvContributor = @Sendable (_ argv: [String]) -> [String]

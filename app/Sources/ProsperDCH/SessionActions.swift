import Foundation
import ProsperEngineKernel

// #2707 (docs/prosper-as-library.md section 2.2, DCH; section 3 step 9b2): what a host does with a session, over the
// host's dch (DchBackend, the SessionBackend port's dch verbs, unchanged underneath). A host reaches both from its
// started engine (`engine.sessionActions`, `engine.promptReader`), nil when DCH was not started. A session is named by
// its SessionRow (name and socket dir), never by a key, a transcript path or a session id. Every call is synchronous and
// runs dch, bounded as the island's calls are: call it off main.
//
// Who may act (2.5): starting and stopping is anyone's, but only for sessions this host started unless the user acts;
// answering a prompt by itself (an automatic answer) is the session owner's only (`engine.role == .owner`). Both are
// the host's policy: nothing here checks a role.

/// Start, stop, attach and answer (docs 2.2 `SessionActions`). #2709: `answer(session:qid:text:)`, an X-ray question's
/// answer (dch's `--xray NAME --answer QID -`).
public struct SessionActions: Sendable {
    /// The host's dch.
    package let backend: DchBackend
    /// The socket dir a new session is started in: the dir the engine's feed lists (DchCommand.defaultSocketDir).
    package let dir: String
    /// The env contributors a new session gets, in order, after the Claude Code identity strip (spec 6.1). A host
    /// engine passes the account pool's routing when it started `.agentPool` (#2714), else none.
    package let contributors: [SessionEnvContributor]

    /// #2709: the dch's version for answer's gate (`--version`, probed once per binary and mtime); nil: unknown.
    package let version: @Sendable () -> [Int]?

    package init(backend: DchBackend, dir: String, contributors: [SessionEnvContributor] = [],
                 version: (@Sendable () -> [Int]?)? = nil) {
        let path = backend.path
        let probe: @Sendable () -> [Int]? = { DchCommand.probedVersion(path) }
        (self.backend, self.dir, self.contributors, self.version) = (backend, dir, contributors, version ?? probe)
    }

    /// #3304: why a new session cannot be named `name`, in the New session form's words (AgentNewSession.nameError, whose
    /// other rules are the form's); nil: no ":" in it. dch would take "mini:api" for session api on the Mac mini.
    package static func nameRefusal(_ name: String) -> String? { DchHere.needs([name]) ? nameWords : nil }
    package static let nameWords = "Use ASCII letters, digits, . _ and - only"

    /// How long a `--spawn` may take before its dch is ended (it returns once the session runs).
    package static let spawnTimeout: TimeInterval = 15

    /// A new session `name` running `harness` (the program and its words, `["claude"]`), its working dir `cwd`, in
    /// `group` when given: `dch --spawn NAME [--group G] -- HARNESS` (DchBackend.spawn, the host's dch), with the new
    /// session's env built as Prosper's is (`spawnEnv`). True when dch said it started; false for an empty name, a
    /// name dch would read as a flag, an empty harness, a dch error or no answer in `spawnTimeout`. #2710 (QA q1785 n2):
    /// false, running nothing, for a group dch would not keep (DchGroupName.validName: empty once trimmed, over 32
    /// bytes, an "=", a control character, one of its own tab names). #3304: false, running nothing, for a name with ":".
    public func start(name: String, cwd: String, harness: [String], group: String? = nil) -> Bool {
        if Self.nameRefusal(name) != nil { return false }
        guard !name.isEmpty, !name.hasPrefix("-"), !harness.isEmpty, group.map(DchGroupName.validName) ?? true else {
            return false
        }
        let spawn = backend.spawn(AgentSessionKey(dir: dir, name: name), argv: harness, group: group)
        let env = Self.spawnEnv(spawn.env, argv: harness, contributors)
        let out = DchCommand.bounded(Self.spawnTimeout) { onPid, onExit in
            DchCommand.runCapturingBoth(args: spawn.args, env: env, path: spawn.path, cwd: cwd, onPid: onPid, onExit: onExit)
        }
        return out?.status == 0
    }

    /// Ends `session`: `dch -k NAME` in its socket dir. True: ended; false: no such session; nil: dch did not answer.
    public func stop(session: SessionRow) -> Bool? {
        backend.kill(AgentSessionKey(dir: session.dir, name: session.name))
    }

    /// #2709: answers the X-ray question `qid` of `session` with `text`: `dch --xray NAME --answer QID - --json` in the
    /// row's socket dir, the trimmed text on stdin (never in ps), as the Questions tab's Send runs it (XrayAnswer.swift)
    /// but with no `--notify`: whom dch tells is the app's choice (a live asker next to the drawer), so dch tells no
    /// session here and the asker reads the ledger on its next heartbeat. True when dch says it answered (exit 0).
    /// False, nothing run: a qid dch does not take or a text it would refuse (XrayAnswerRules: empty, over 4000 bytes, a
    /// hidden character), a name dch would read as a flag, or a dch below 1.189.0 or of unknown version. False after the
    /// run: no such question or already answered (5), no answer_command (1), the command failed (3), a refusal (2), no
    /// answer in time. #2711: a text of up to 4000 bytes reaches dch whole (runCapturingBoth writes stdin after the spawn).
    public func answer(session: SessionRow, qid: String, text: String) -> Bool {
        guard XrayAnswerRules.qidOK(qid), XrayAnswerRules.answerCheck(text) == nil, let name = XrayReader.target(session),
              version().map({ DchCommand.isAtLeast($0, XrayAnswerRules.minimumDch) }) == true else { return false }
        let input = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        return XrayReader.run(backend.path, ["--xray", name, "--answer", qid, "-", "--json"], dir: session.dir, here: name, stdin: input).status == 0
    }

    /// What `attach` gives a host's own terminal.
    public enum AttachMode: Sendable, Equatable {
        /// `dch -E -a NAME`: the running session's screen, as the Agents window attaches.
        case attach
        /// `dch -E -a NAME --scrollback N`: the same, with up to N rows of history first (dch 1.40.0 or later; an
        /// older master ignores it). N of 0 or less is a plain attach.
        case scrollback(lines: Int)
    }

    /// The program, argv and env a host's own terminal runs to attach to `session` (DchBackend.attach: the host's dch,
    /// DCH_SOCKET_DIR = the row's dir). Nothing runs here.
    public func attach(session: SessionRow, mode: AttachMode = .attach) -> BackendSpawn {
        var lines: Int?
        if case .scrollback(let n) = mode, n > 0 { lines = n }
        return backend.attach(AgentSessionKey(dir: session.dir, name: session.name), create: nil, force: false, scrollback: lines)
    }

    /// `--spawn` passes its env to the session: a Claude Code identity in it would make the child Claude think it runs
    /// inside the caller's. Moved from AgentIsland.spawnEnv (ProsperApp), which forwards.
    package static func stripIdentity(_ env: [String: String]) -> [String: String] {
        env.filter { k, _ in !(k == "CLAUDECODE" || k.hasPrefix("CLAUDE_CODE_") || k == "CLAUDE_PID" || k == "CLAUDE_EFFORT") }
    }

    /// spec 6.1: a new session's env: the identity strip, then each contributor in order (AgentIslandController's rule).
    package static func spawnEnv(_ env: [String: String], argv: [String], _ contributors: [SessionEnvContributor]) -> [String: String] {
        contributors.reduce(stripIdentity(env)) { $1(argv, $0) }
    }
}

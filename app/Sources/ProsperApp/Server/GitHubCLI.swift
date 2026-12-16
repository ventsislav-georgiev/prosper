import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #2223: the one place Prosper itself runs GitHub's `gh` (the X-ray PRs tab's auto-merge toggle), only as
/// `gh api graphql` with GitHub's own auto-merge mutations (never `gh pr merge`, which may merge or enqueue at once).
/// gh is found at a fixed Homebrew path (the app has no shell profile), run off main through DchCommand's bounded runner
/// with a minimal environment (HOME and three quiet switches; never a token: gh reads its own login), and never under XCTest.
/// Every argument comes from an allowlisted pullURL (DchSessionMeta.PR.pullURL), never from a title or repo text.
enum GitHubCLI {
    /// Where gh is looked for, in order: Apple silicon Homebrew, then Intel Homebrew.
    static let candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
    /// One gh call's bound: a GitHub API round trip, slow networks included.
    static let timeout: TimeInterval = 20
    /// What a row says when gh gave no answer inside `timeout` (gh is then killed by its pid).
    static let noAnswer = "gh did not answer in \(Int(timeout)) s"
    /// gh's stdout is a few hundred bytes here; more than this ends the call.
    static let maxOutput = 65536
    /// The one read before a turn: the repo's merge settings, the PR's node id and (#2234) whether its base branch has a
    /// merge queue and its merge state now (GitHub's GraphQL API, through gh).
    static let lookupQuery = "query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){autoMergeAllowed squashMergeAllowed mergeCommitAllowed rebaseMergeAllowed pullRequest(number:$number){id isMergeQueueEnabled mergeStateStatus}}}"
    /// GitHub's own "Enable auto-merge": it never merges now (a PR that can merge now is refused instead). #2234: on a
    /// merge-queue branch it means "merge when ready" and enqueues a ready (CLEAN) PR at once, so that case never runs it.
    static let enableMutation = "mutation($id:ID!,$method:PullRequestMergeMethod!){enablePullRequestAutoMerge(input:{pullRequestId:$id,mergeMethod:$method}){clientMutationId}}"
    static let disableMutation = "mutation($id:ID!){disablePullRequestAutoMerge(input:{pullRequestId:$id}){clientMutationId}}"
    /// The row's line for GitHub's "clean status" refusal: the PR can merge now, so auto-merge is not set.
    static let readyNow = "Ready to merge now: merge it on GitHub"
    /// #2234: the row's line for a PR that is ready now on a merge-queue branch: the mutation would enqueue it at once.
    static let readyNowQueue = "Ready now: add it to the merge queue on GitHub"
    /// #2237: the row's line for a merge-queue PR whose merge state GitHub has not computed yet: no mutation.
    static let stillChecking = "GitHub is still checking this pull request: try again in a moment"
    static let unexpected = "unexpected answer from gh"

    /// One finished gh run.
    struct Output: Equatable, Sendable {
        var out = Data()
        var err = ""
        var status: Int32 = 0
    }
    /// gh at `path` with `args` and exactly `env`, bounded by the timeout; nil: no answer in time (or not run).
    typealias Run = @Sendable (_ path: String, _ args: [String], _ env: [String: String], _ timeout: TimeInterval) -> Output?

    /// The app's runner: the real one, none under XCTest (a test never runs gh; an unstubbed one reads as no answer).
    static let run: Run = { path, args, env, timeout in
        NSClassFromString("XCTestCase") == nil ? realRun(path, args, env, timeout) : nil
    }

    /// DchCommand's bounded runner (killed by its pid at the bound) with stdout capped at `maxOutput`.
    static let realRun: Run = { path, args, env, timeout in
        DchCommand.bounded(timeout) { onPid, onExit in
            let r = DchCommand.runCapturingBoth(args: args, env: env, path: path, onPid: onPid, onExit: onExit,
                                                outputLimit: (max: maxOutput, terminate: DchCommand.sigkill))
            return Output(out: r.out, err: r.err, status: r.status)
        }
    }

    /// The first candidate that is an executable regular file (a Homebrew symlink is followed to its file); nil: no gh.
    static func path(isExecutableFile: (String) -> Bool = GitHubCLI.isExecutableFile) -> String? {
        candidates.first(where: isExecutableFile)
    }

    /// A regular file (after symlinks) this process may execute. Never a directory, FIFO or device.
    static func isExecutableFile(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
    }

    /// gh's environment: HOME only from the app's, plus no prompts, no color, no update check. No token, no PATH.
    static func env(home: String) -> [String: String] {
        ["HOME": home, "GH_PROMPT_DISABLED": "1", "NO_COLOR": "1", "GH_NO_UPDATE_NOTIFIER": "1"]
    }
    static var appEnv: [String: String] { env(home: ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) }

    /// How a repo merges: GitHub's PullRequestMergeMethod value.
    enum Method: String, Equatable, Sendable { case squash = "SQUASH", merge = "MERGE", rebase = "REBASE" }

    /// What the repo's settings say about merging.
    struct RepoMerge: Equatable, Sendable {
        let autoMergeAllowed: Bool
        /// The method auto-merge uses: squash if allowed, else merge, else rebase; nil: none allowed.
        let method: Method?
    }

    /// The lookup's answer: the repo's settings and the PR's node id.
    struct Lookup: Equatable, Sendable {
        let repo: RepoMerge
        let id: String
        /// #2234: the PR's base branch requires a merge queue (`isMergeQueueEnabled`).
        var mergeQueue = false
        /// #2234: GitHub's `mergeStateStatus`, as it said it.
        var state = ""
        /// #2234/#2237: turning auto-merge on would enqueue the PR now (a merge queue and a PR that can merge now:
        /// CLEAN, HAS_HOOKS, or UNSTABLE with only non-required checks failing).
        var enqueuesNow: Bool { mergeQueue && ["CLEAN", "HAS_HOOKS", "UNSTABLE"].contains(state) }
        /// #2237: a merge queue and GitHub has not worked the state out yet (common right after a push).
        var stillChecking: Bool { mergeQueue && state == "UNKNOWN" }
    }

    /// A run's failure as the row's line.
    struct Failed: Error, Equatable, Sendable { let line: String }

    /// The pull request an allowlisted pull URL names. `number` is ASCII digits only and fits GraphQL's Int (32 bits).
    struct Target: Equatable, Sendable {
        let owner: String
        let name: String
        let number: String
        var repo: String { "\(owner)/\(name)" }
    }

    /// owner, repo and number of an https://github.com/<owner>/<repo>/pull/<n> URL; nil for any other URL or number.
    static func target(_ pullURL: URL) -> Target? {
        let p = pullURL.path.split(separator: "/")
        guard pullURL.scheme == "https", pullURL.host == "github.com", p.count == 4, p[2] == "pull" else { return nil }
        let n = String(p[3])
        guard !n.isEmpty, n.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }), Int32(n) != nil
        else { return nil }
        return Target(owner: String(p[0]), name: String(p[1]), number: n)
    }

    /// `gh api graphql` with the lookup: owner and name as strings (-f, so a numeric owner stays a string), number as an
    /// Int (-F; digits only, checked by `target`).
    static func lookupArgs(_ t: Target) -> [String] {
        ["api", "graphql", "-f", "query=\(lookupQuery)", "-f", "owner=\(t.owner)", "-f", "name=\(t.name)", "-F", "number=\(t.number)"]
    }
    /// Turn on: enablePullRequestAutoMerge with the node id and the method (both -f strings).
    static func enableArgs(id: String, method: Method) -> [String] {
        ["api", "graphql", "-f", "query=\(enableMutation)", "-f", "id=\(id)", "-f", "method=\(method.rawValue)"]
    }
    /// Turn off: disablePullRequestAutoMerge with the node id.
    static func disableArgs(id: String) -> [String] {
        ["api", "graphql", "-f", "query=\(disableMutation)", "-f", "id=\(id)"]
    }

    /// The method by what the repo allows: squash, else merge, else rebase.
    static func method(squash: Bool, merge: Bool, rebase: Bool) -> Method? {
        squash ? .squash : merge ? .merge : rebase ? .rebase : nil
    }

    /// The lookup's `{"data":{"repository":{...}}}`; nil unless every flag is a JSON bool (a missing one is not
    /// "allowed"), the PR's id a non-empty string and (#2234) its `mergeStateStatus` a string.
    static func lookup(_ out: Data) -> Lookup? {
        guard out.count <= maxOutput, let top = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any],
              let o = (top["data"] as? [String: Any])?["repository"] as? [String: Any] else { return nil }
        func flag(_ k: String, of d: [String: Any]) -> Bool? {
            guard let n = d[k] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
            return n.boolValue
        }
        guard let auto = flag("autoMergeAllowed", of: o), let s = flag("squashMergeAllowed", of: o),
              let m = flag("mergeCommitAllowed", of: o), let r = flag("rebaseMergeAllowed", of: o),
              let pr = o["pullRequest"] as? [String: Any], let queue = flag("isMergeQueueEnabled", of: pr),
              let state = pr["mergeStateStatus"] as? String, let id = pr["id"] as? String, !id.isEmpty else { return nil }
        return Lookup(repo: RepoMerge(autoMergeAllowed: auto, method: method(squash: s, merge: m, rebase: r)), id: id,
                      mergeQueue: queue, state: state)
    }

    /// The lookup run's result: its failure line, the parsed answer, or `unexpected`.
    static func lookupAnswer(_ o: Output?) -> Result<Lookup, Failed> {
        if let f = failure(o) { return .failure(Failed(line: f)) }
        guard let l = o.flatMap({ lookup($0.out) }) else { return .failure(Failed(line: unexpected)) }
        return .success(l)
    }

    /// The first GraphQL error's message in gh's stdout (`{"errors":[{"message":...}]}`), if any.
    static func errorMessage(_ out: Data) -> String? {
        guard !out.isEmpty, out.count <= maxOutput, let top = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any],
              let first = (top["errors"] as? [Any])?.first as? [String: Any], let m = first["message"] as? String,
              !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return m
    }

    /// GitHub's words as the row's line: its "clean status" refusal (any case) as `readyNow`, else OutsideText, 80 at most.
    static func line(_ said: String) -> String {
        said.range(of: "clean status", options: .caseInsensitive) != nil ? readyNow : OutsideText.shown(said, max: 80)
    }

    /// A run's failure in one line: nil when gh exited 0 with no GraphQL error; `noAnswer` with no answer; else the first
    /// GraphQL error's message on stdout (gh exits non-zero then), else the first non-empty stderr line, else the exit
    /// status. An errors array fails the run even at exit 0.
    static func failure(_ o: Output?) -> String? {
        guard let o else { return noAnswer }
        if let m = errorMessage(o.out) { return line(m) }
        guard o.status != 0 else { return nil }
        let said = o.err.split(whereSeparator: \.isNewline).lazy.map(String.init)
            .first { !OutsideText.shown($0, max: 80).trimmingCharacters(in: .whitespaces).isEmpty }
        return said.map(line) ?? "gh failed (exit \(o.status))"
    }
}

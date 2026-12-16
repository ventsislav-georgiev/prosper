import AppKit
@testable import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2223: the PRs tab's auto-merge toggle. gh never runs here: every model gets a recorder for its runner and a fake for
/// its file check; GitHubCLI.run itself answers nil under XCTest. The one hosted view sits in a never-shown window.
@MainActor
final class XrayAutoMergeTests: XCTestCase {
    static let url = URL(string: "https://github.com/acme/repo/pull/12")!
    nonisolated static let id = "PR_kwDOexample12"
    /// The lookup's answer: the four flags as given, the PR's node id and (#2234) its merge queue and merge state.
    nonisolated static func lookup(auto: Bool = true, squash: Bool = true, merge: Bool = true, rebase: Bool = true, id: String = XrayAutoMergeTests.id,
                                   queue: Bool = false, state: String = "BLOCKED") -> String {
        #"{"data":{"repository":{"autoMergeAllowed":\#(auto),"squashMergeAllowed":\#(squash),"mergeCommitAllowed":\#(merge),"rebaseMergeAllowed":\#(rebase),"pullRequest":{"id":"\#(id)","isMergeQueueEnabled":\#(queue),"mergeStateStatus":"\#(state)"}}}}"#
    }
    nonisolated static let repoView = lookup()
    static let lookupArgs = ["api", "graphql", "-f", "query=" + GitHubCLI.lookupQuery, "-f", "owner=acme", "-f", "name=repo", "-F", "number=12"]
    static func enable(_ method: String, id: String = XrayAutoMergeTests.id) -> [String] {
        ["api", "graphql", "-f", "query=" + GitHubCLI.enableMutation, "-f", "id=\(id)", "-f", "method=\(method)"]
    }
    static func disable(id: String = XrayAutoMergeTests.id) -> [String] { ["api", "graphql", "-f", "query=" + GitHubCLI.disableMutation, "-f", "id=\(id)"] }

    /// The fake gh: records each argv and env, answers from `answers` in order (nil: no answer); past them, the lookup
    /// gets `repoView` and anything else exit 0 with nothing said.
    final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var calls: [(path: String, args: [String], env: [String: String])] = []
        var answers: [GitHubCLI.Output?] = []
        var run: GitHubCLI.Run {
            { path, args, env, _ in
                self.lock.withLock {
                    self.calls.append((path, args, env))
                    guard self.answers.isEmpty else { return self.answers.removeFirst() }
                    return args.contains { $0.hasPrefix("query=query(") } ? XrayAutoMergeTests.ok(XrayAutoMergeTests.repoView) : GitHubCLI.Output()
                }
            }
        }
        var args: [[String]] { lock.withLock { calls.map(\.args) } }
    }

    nonisolated static func ok(_ json: String) -> GitHubCLI.Output { GitHubCLI.Output(out: Data(json.utf8)) }

    func model(_ rec: Recorder, gh: Set<String> = ["/opt/homebrew/bin/gh"]) -> XrayAutoMerge {
        let m = XrayAutoMerge()
        m.run = rec.run
        m.isExecutableFile = { gh.contains($0) }
        m.env = GitHubCLI.env(home: "/Users/example")
        return m
    }

    /// Red at TIP (no GitHubCLI). Every argv is `gh api graphql` with the fixed query or mutation; owner, name and number
    /// come from the pull URL only (number typed as an Int by -F, owner and name strings by -f). Mutants
    /// 2223-number-as-string, 2223-enable-via-pr-merge and 2223-method-lowercase fail here.
    func testGraphQLArgsForLookupOnAndOff() {
        XCTAssertEqual(GitHubCLI.lookupQuery,
                       "query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){autoMergeAllowed squashMergeAllowed mergeCommitAllowed rebaseMergeAllowed pullRequest(number:$number){id isMergeQueueEnabled mergeStateStatus}}}")
        XCTAssertEqual(GitHubCLI.enableMutation,
                       "mutation($id:ID!,$method:PullRequestMergeMethod!){enablePullRequestAutoMerge(input:{pullRequestId:$id,mergeMethod:$method}){clientMutationId}}")
        XCTAssertEqual(GitHubCLI.disableMutation,
                       "mutation($id:ID!){disablePullRequestAutoMerge(input:{pullRequestId:$id}){clientMutationId}}")
        let t = GitHubCLI.target(Self.url)
        XCTAssertEqual(t, GitHubCLI.Target(owner: "acme", name: "repo", number: "12"))
        XCTAssertEqual(t?.repo, "acme/repo")
        XCTAssertEqual(t.map(GitHubCLI.lookupArgs), Self.lookupArgs)
        XCTAssertEqual(GitHubCLI.enableArgs(id: Self.id, method: .squash), Self.enable("SQUASH"))
        XCTAssertEqual(GitHubCLI.enableArgs(id: Self.id, method: .merge), Self.enable("MERGE"))
        XCTAssertEqual(GitHubCLI.enableArgs(id: Self.id, method: .rebase), Self.enable("REBASE"))
        XCTAssertEqual(GitHubCLI.disableArgs(id: Self.id), Self.disable())
        let numeric = GitHubCLI.target(URL(string: "https://github.com/1234/5678/pull/9")!).map(GitHubCLI.lookupArgs) ?? []
        let pairs = zip(numeric, numeric.dropFirst())
        XCTAssertTrue(pairs.contains { $0 == ("-f", "owner=1234") } && pairs.contains { $0 == ("-f", "name=5678") },
                      "a numeric owner stays a string: \(numeric)")
        XCTAssertTrue(pairs.contains { $0 == ("-F", "number=9") }, "\(numeric)")
        XCTAssertTrue(GitHubCLI.target(URL(string: "https://example.com/acme/repo/pull/12")!) == nil, "GitHub only")
        XCTAssertTrue(GitHubCLI.target(URL(string: "https://github.com/acme/repo/issues/12")!) == nil, "a pull URL only")
    }

    /// Red at TIP. The number is ASCII digits only and fits GraphQL's 32-bit Int, else no target and no gh run at all.
    /// Mutants 2223-number-any-text and 2223-number-no-bound fail here.
    func testBadNumberRunsNothing() async {
        for n in ["12a", "+12", "-1", "2147483648", "99999999999999999999", "\u{0661}\u{0662}"] {
            let u = URL(string: "https://github.com/acme/repo/pull/" + (n.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? n))!
            XCTAssertTrue(GitHubCLI.target(u) == nil, n)
        }
        XCTAssertEqual(GitHubCLI.target(URL(string: "https://github.com/acme/repo/pull/2147483647")!)?.number, "2147483647")
        let rec = Recorder()
        let m = model(rec)
        let bad = URL(string: "https://github.com/acme/repo/pull/2147483648")!
        await m.toggle(bad, on: true)
        await m.toggle(bad, on: false)
        XCTAssertEqual(rec.args.count, 0, "no run")
        XCTAssertEqual(m.runs, 0)
        XCTAssertEqual(m.rows[bad.absoluteString]?.status, "not a GitHub pull request")
    }

    /// Red at TIP. Squash if allowed, else merge, else rebase; every flag must be a JSON bool and the id a non-empty
    /// string, else "unexpected answer from gh". Mutants 2223-method-merge-first, 2223-repo-any-number and
    /// 2223-id-may-be-empty fail here.
    func testMethodChoiceAndStrictLookup() {
        XCTAssertEqual(GitHubCLI.method(squash: true, merge: true, rebase: true), .squash)
        XCTAssertEqual(GitHubCLI.method(squash: false, merge: true, rebase: true), .merge)
        XCTAssertEqual(GitHubCLI.method(squash: false, merge: false, rebase: true), .rebase)
        XCTAssertTrue(GitHubCLI.method(squash: false, merge: false, rebase: false) == nil)
        XCTAssertEqual(GitHubCLI.lookup(Data(Self.repoView.utf8)),
                       GitHubCLI.Lookup(repo: GitHubCLI.RepoMerge(autoMergeAllowed: true, method: .squash), id: Self.id, state: "BLOCKED"))
        XCTAssertEqual(GitHubCLI.lookup(Data(Self.lookup(auto: false, squash: false).utf8)),
                       GitHubCLI.Lookup(repo: GitHubCLI.RepoMerge(autoMergeAllowed: false, method: .merge), id: Self.id, state: "BLOCKED"))
        let bad = [
            #"{"data":{"repository":{"autoMergeAllowed":1,"squashMergeAllowed":true,"mergeCommitAllowed":true,"rebaseMergeAllowed":true,"pullRequest":{"id":"PR_1"}}}}"#,
            #"{"data":{"repository":{"autoMergeAllowed":true,"squashMergeAllowed":true,"mergeCommitAllowed":true,"pullRequest":{"id":"PR_1"}}}}"#,
            #"{"data":{"repository":{"autoMergeAllowed":true,"squashMergeAllowed":true,"mergeCommitAllowed":"true","rebaseMergeAllowed":true,"pullRequest":{"id":"PR_1"}}}}"#,
            #"{"data":{"repository":{"autoMergeAllowed":true,"squashMergeAllowed":true,"mergeCommitAllowed":true,"rebaseMergeAllowed":true,"pullRequest":null}}}"#,
            #"{"data":{"repository":{"autoMergeAllowed":true,"squashMergeAllowed":true,"mergeCommitAllowed":true,"rebaseMergeAllowed":true,"pullRequest":{"id":12}}}}"#,
            Self.lookup(id: ""),
            #"{"autoMergeAllowed":true,"squashMergeAllowed":true,"mergeCommitAllowed":true,"rebaseMergeAllowed":true}"#,
            #"{"data":{"repository":null}}"#,
            "not json",
        ]
        for b in bad { XCTAssertTrue(GitHubCLI.lookup(Data(b.utf8)) == nil, b) }
        XCTAssertEqual(GitHubCLI.lookupAnswer(Self.ok(bad[0])), .failure(GitHubCLI.Failed(line: "unexpected answer from gh")))
        XCTAssertEqual(GitHubCLI.lookupAnswer(Self.ok(Self.repoView)),
                       .success(GitHubCLI.Lookup(repo: GitHubCLI.RepoMerge(autoMergeAllowed: true, method: .squash), id: Self.id, state: "BLOCKED")))
    }

    /// Red at TIP. A missing or non-bool flag in the lookup ends the turn with "unexpected answer from gh": no mutation
    /// runs, the badge does not flip and nothing is kept.
    func testMissingFieldEndsTheTurn() async {
        let rec = Recorder()
        let m = model(rec)
        rec.answers = [Self.ok(#"{"data":{"repository":{"autoMergeAllowed":true,"squashMergeAllowed":"yes","mergeCommitAllowed":true,"rebaseMergeAllowed":true,"pullRequest":{"id":"PR_1"}}}}"#)]
        await m.toggle(Self.url, on: true)
        let u = Self.url.absoluteString
        XCTAssertEqual(rec.args, [Self.lookupArgs], "the lookup only")
        XCTAssertEqual(m.rows[u]?.status, "unexpected answer from gh")
        XCTAssertEqual(m.rows[u]?.shown(meta: false), false)
        XCTAssertTrue(m.ids[u] == nil && m.repos["acme/repo"] == nil, "a failed read is not kept")
    }

    /// Red at TIP. The first candidate that is an executable regular file; none: nil. The real check refuses a directory and
    /// a file without the execute bit. Mutants 2223-path-intel-first and 2223-exec-no-regular fail here.
    func testGhPathPick() throws {
        XCTAssertEqual(GitHubCLI.path { _ in true }, "/opt/homebrew/bin/gh")
        XCTAssertEqual(GitHubCLI.path { $0 == "/usr/local/bin/gh" }, "/usr/local/bin/gh")
        XCTAssertTrue(GitHubCLI.path { _ in false } == nil)
        let dir = tempDir("automerge-gh")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let exe = dir.appendingPathComponent("gh"), plain = dir.appendingPathComponent("plain"), sub = dir.appendingPathComponent("sub")
        XCTAssertTrue(fm.createFile(atPath: exe.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]))
        XCTAssertTrue(fm.createFile(atPath: plain.path, contents: Data(), attributes: [.posixPermissions: 0o644]))
        try fm.createDirectory(at: sub, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        XCTAssertTrue(GitHubCLI.isExecutableFile(exe.path))
        XCTAssertFalse(GitHubCLI.isExecutableFile(plain.path), "no execute bit")
        XCTAssertFalse(GitHubCLI.isExecutableFile(sub.path), "a directory")
        XCTAssertFalse(GitHubCLI.isExecutableFile(dir.appendingPathComponent("none").path))
    }

    /// Red at TIP. HOME and the three quiet switches only: never a token or the app's other variables.
    func testEnvironmentCarriesNoToken() {
        XCTAssertEqual(GitHubCLI.env(home: "/Users/example"),
                       ["HOME": "/Users/example", "GH_PROMPT_DISABLED": "1", "NO_COLOR": "1", "GH_NO_UPDATE_NOTIFIER": "1"])
        XCTAssertEqual(Set(GitHubCLI.appEnv.keys), ["HOME", "GH_PROMPT_DISABLED", "NO_COLOR", "GH_NO_UPDATE_NOTIFIER"])
    }

    /// Red at TIP. Exit 0: done; else gh's first non-empty stderr line (OutsideText, 80 at most); nothing said: the status;
    /// no answer: the timeout's words. Mutant 2223-failure-ignores-status fails here.
    func testResultMapping() {
        XCTAssertTrue(GitHubCLI.failure(GitHubCLI.Output(err: "warning", status: 0)) == nil, "exit 0 is done")
        XCTAssertEqual(GitHubCLI.failure(GitHubCLI.Output(err: "\n  \nGraphQL: Resource not accessible\nmore", status: 1)),
                       "GraphQL: Resource not accessible")
        XCTAssertEqual(GitHubCLI.failure(GitHubCLI.Output(err: "", status: 4)), "gh failed (exit 4)")
        XCTAssertEqual(GitHubCLI.failure(nil), "gh did not answer in 20 s")
        let long = GitHubCLI.failure(GitHubCLI.Output(err: String(repeating: "x", count: 200) + "\u{1B}", status: 1)) ?? ""
        XCTAssertEqual(long.count, 80)
        XCTAssertFalse(long.contains("\u{1B}"))
        XCTAssertEqual(GitHubCLI.timeout, 20)
    }

    /// Red at TIP. gh exits non-zero on a GraphQL error with the errors JSON on stdout: its first message (OutsideText,
    /// 80 at most) wins over stderr; an errors array fails even at exit 0; a stdout with no errors falls to stderr.
    /// Mutants 2223-errors-ignored and 2223-errors-only-on-failure fail here.
    func testGraphQLErrorsArrayMessage() {
        let errs = #"{"data":null,"errors":[{"type":"FORBIDDEN","message":"Resource not accessible by integration"},{"message":"second"}]}"#
        XCTAssertEqual(GitHubCLI.failure(GitHubCLI.Output(out: Data(errs.utf8), err: "gh: Resource not accessible (HTTP 403)\n", status: 1)),
                       "Resource not accessible by integration")
        XCTAssertEqual(GitHubCLI.failure(GitHubCLI.Output(out: Data(errs.utf8), status: 0)), "Resource not accessible by integration",
                       "an errors array is a failure even at exit 0")
        XCTAssertEqual(GitHubCLI.failure(GitHubCLI.Output(out: Data(#"{"errors":[]}"#.utf8), err: "gh: bad\n", status: 1)), "gh: bad")
        XCTAssertEqual(GitHubCLI.failure(GitHubCLI.Output(out: Data(#"{"errors":[{"message":" "}]}"#.utf8), status: 2)), "gh failed (exit 2)")
        XCTAssertTrue(GitHubCLI.failure(Self.ok(#"{"data":{"enablePullRequestAutoMerge":{"clientMutationId":null}}}"#)) == nil)
        let long = #"{"errors":[{"message":"\#(String(repeating: "y", count: 300))\u001b"}]}"#
        let shown = GitHubCLI.failure(GitHubCLI.Output(out: Data(long.utf8), status: 1)) ?? ""
        XCTAssertEqual(shown.count, 80)
        XCTAssertFalse(shown.contains("\u{1B}"))
    }

    /// Red at TIP. GitHub refuses auto-merge on a PR that can merge now ("clean status", any case): the row says so in
    /// plain words, from stdout or stderr; the badge does not flip and no other run follows (nothing merges).
    /// Mutants 2223-no-clean-mapping and 2223-clean-case-sensitive fail here.
    func testCleanStatusReadsReadyToMergeNow() async {
        let clean = #"{"data":{"enablePullRequestAutoMerge":null},"errors":[{"type":"UNPROCESSABLE","message":"Pull request Pull request is in clean status"}]}"#
        XCTAssertEqual(GitHubCLI.failure(GitHubCLI.Output(out: Data(clean.utf8), status: 1)), "Ready to merge now: merge it on GitHub")
        XCTAssertEqual(GitHubCLI.failure(GitHubCLI.Output(err: "gh: Pull request is in CLEAN STATUS\n", status: 1)),
                       "Ready to merge now: merge it on GitHub")
        XCTAssertEqual(GitHubCLI.line("Pull Request is in Clean Status"), GitHubCLI.readyNow)
        let rec = Recorder()
        let m = model(rec)
        rec.answers = [Self.ok(Self.repoView), GitHubCLI.Output(out: Data(clean.utf8), err: "gh: Pull request is in clean status\n", status: 1)]
        await m.toggle(Self.url, on: true)
        let u = Self.url.absoluteString
        XCTAssertEqual(rec.args, [Self.lookupArgs, Self.enable("SQUASH")], "the lookup and the one refused mutation only")
        XCTAssertEqual(m.rows[u]?.status, "Ready to merge now: merge it on GitHub")
        XCTAssertEqual(m.rows[u]?.shown(meta: false), false, "the badge does not flip")
        XCTAssertEqual(m.item(Self.url, meta: false), .turn(true))
    }

    /// Red at TIP. Under XCTest the app's runner never starts a program (here a harmless one that would exit 0), and a new
    /// model uses that runner. Mutant 2223-no-xctest-gate fails here.
    func testNoGhRunsUnderXCTest() {
        XCTAssertTrue(GitHubCLI.run("/usr/bin/true", [], [:], 5) == nil)
        let m = XrayAutoMerge()
        XCTAssertTrue(m.run("/usr/bin/true", [], [:], 5) == nil)
    }

    /// Red at TIP. The menu item: none without a pull URL; on/off by the meta; disabled with its reason with no gh, while a
    /// run is in flight, and for a repo that does not allow auto-merge (turning off stays offered). Mutants
    /// 2223-item-no-gh-check and 2223-item-repo-off-ignored fail here.
    func testMenuItemAndItsDisabledReasons() async {
        let rec = Recorder()
        let m = model(rec, gh: [])
        XCTAssertTrue(m.item(nil, meta: false) == nil, "no pullURL: no item")
        XCTAssertEqual(m.item(Self.url, meta: false), .turn(true))
        XCTAssertEqual(m.item(Self.url, meta: true), .turn(false))
        await m.probe()
        XCTAssertEqual(m.item(Self.url, meta: false), .installGh)
        XCTAssertEqual(XrayAutoMergeItem.installGh.title, "Install GitHub CLI (gh) to set auto-merge")
        XCTAssertFalse(XrayAutoMergeItem.installGh.enabled)
        XCTAssertFalse(XrayAutoMergeItem.repoOff.enabled)
        XCTAssertFalse(XrayAutoMergeItem.working.enabled)
        XCTAssertTrue(XrayAutoMergeItem.turn(true).enabled)
        XCTAssertEqual(XrayAutoMergeItem.turn(true).title, "Turn on auto-merge")
        XCTAssertEqual(XrayAutoMergeItem.turn(false).title, "Turn off auto-merge")

        let off = model(rec)
        rec.answers = [Self.ok(Self.lookup(auto: false))]
        await off.toggle(Self.url, on: true)
        XCTAssertEqual(rec.args, [Self.lookupArgs], "the lookup only: no mutation")
        XCTAssertEqual(off.item(Self.url, meta: false), .repoOff)
        XCTAssertEqual(XrayAutoMergeItem.repoOff.title, "Auto-merge is off for this repo")
        XCTAssertEqual(off.rows[Self.url.absoluteString]?.status, "Auto-merge is off for this repo")
        XCTAssertEqual(off.item(Self.url, meta: true), .turn(false), "on already: turning off stays offered")
        let sibling = URL(string: "https://github.com/acme/repo/pull/13")!
        await off.toggle(sibling, on: true)
        XCTAssertEqual(rec.args.count, 1, "a repo known not to allow it: no run at all")
        XCTAssertEqual(off.rows[sibling.absoluteString]?.status, "Auto-merge is off for this repo")
    }

    /// Red at TIP. Turn on: the lookup runs (#2234: at every turn on), the enable mutation runs with the node id and
    /// the repo's method, the badge flips at once; turn off reuses the id. Each run off main with gh's env. Mutants
    /// 2223-no-id-cache and 2223-enable-no-method-pick fail here.
    func testToggleRunsGhAndFlipsTheBadge() async {
        let rec = Recorder()
        let m = model(rec)
        rec.answers = [Self.ok(Self.lookup(squash: false, merge: false))]
        await m.toggle(Self.url, on: true)
        let u = Self.url.absoluteString
        XCTAssertEqual(rec.args, [Self.lookupArgs, Self.enable("REBASE")])
        XCTAssertEqual(rec.lock.withLock { rec.calls.last?.path }, "/opt/homebrew/bin/gh")
        XCTAssertEqual(rec.lock.withLock { rec.calls.last?.env }, GitHubCLI.env(home: "/Users/example"))
        XCTAssertEqual(m.rows[u]?.shown(meta: false), true, "the badge flips before the meta says so")
        XCTAssertTrue(m.rows[u]?.status == nil)
        XCTAssertEqual(m.item(Self.url, meta: false), .turn(false))
        XCTAssertEqual(m.ids[u], Self.id)

        await m.toggle(Self.url, on: false)
        XCTAssertEqual(rec.args.last, Self.disable(), "the cached id: no second lookup")
        XCTAssertEqual(m.rows[u]?.shown(meta: true), false)
        let other = URL(string: "https://github.com/acme/repo/pull/13")!
        rec.answers = [Self.ok(Self.lookup(merge: false, id: "PR_13"))]
        await m.toggle(other, on: true)
        XCTAssertEqual(rec.args.count, 5, "a new pull URL reads its own node id")
        XCTAssertEqual(Array(rec.args.suffix(2)), [GitHubCLI.lookupArgs(GitHubCLI.Target(owner: "acme", name: "repo", number: "13")),
                                            Self.enable("SQUASH", id: "PR_13")])
        await m.toggle(other, on: false)
        XCTAssertEqual(rec.args.last, Self.disable(id: "PR_13"))
        XCTAssertEqual(m.runs, 6)
    }

    /// #2234 (red before it: the queue never read). On a merge-queue branch a PR whose merge state is CLEAN would be
    /// enqueued at once by the enable mutation: it never runs, the row says to add it to the queue on GitHub, the badge
    /// does not flip. A queue with a PR not ready, or a CLEAN PR with no queue (GitHub refuses that one itself), runs it as
    /// before. Mutants 2234-queue-ignored, 2234-clean-only, 2234-queue-only and 2234-state-not-read fail here.
    func testMergeQueueReadyPRIsNeverEnqueued() async {
        let rec = Recorder()
        let m = model(rec)
        let u = Self.url.absoluteString
        rec.answers = [Self.ok(Self.lookup(queue: true, state: "CLEAN"))]
        await m.toggle(Self.url, on: true)
        XCTAssertEqual(rec.args, [Self.lookupArgs], "the lookup only: no mutation")
        XCTAssertEqual(m.rows[u]?.status, "Ready now: add it to the merge queue on GitHub")
        XCTAssertEqual(GitHubCLI.readyNowQueue, "Ready now: add it to the merge queue on GitHub")
        XCTAssertEqual(m.rows[u]?.shown(meta: false), false, "the badge does not flip")
        XCTAssertEqual(m.item(Self.url, meta: false), .turn(true), "offered again (a later click reads the state again)")

        // #2237: HAS_HOOKS and UNSTABLE can merge now too; UNKNOWN is not known yet: no mutation for any of them
        for (state, line) in [("CLEAN", GitHubCLI.readyNowQueue), ("HAS_HOOKS", GitHubCLI.readyNowQueue),
                              ("UNSTABLE", GitHubCLI.readyNowQueue), ("UNKNOWN", GitHubCLI.stillChecking)] {
            let r = Recorder()
            let n = model(r)
            r.answers = [Self.ok(Self.lookup(queue: true, state: state))]
            await n.toggle(Self.url, on: true)
            XCTAssertEqual(r.args, [Self.lookupArgs], "queue \(state): the lookup only")
            XCTAssertEqual(n.rows[u]?.status, line, "queue \(state)")
            XCTAssertEqual(n.rows[u]?.shown(meta: false), false, "queue \(state)")
        }
        XCTAssertEqual(GitHubCLI.stillChecking, "GitHub is still checking this pull request: try again in a moment")

        for (queue, state) in [(true, "BLOCKED"), (true, "BEHIND"), (true, "DIRTY"), (true, "DRAFT")]
            + ["CLEAN", "HAS_HOOKS", "UNSTABLE", "UNKNOWN", "BLOCKED", "BEHIND"].map({ (false, $0) }) {
            let r = Recorder()
            let n = model(r)
            r.answers = [Self.ok(Self.lookup(queue: queue, state: state))]
            await n.toggle(Self.url, on: true)
            XCTAssertEqual(r.args, [Self.lookupArgs, Self.enable("SQUASH")], "\(queue) \(state)")
            XCTAssertEqual(n.rows[u]?.shown(meta: false), true, "\(queue) \(state)")
        }
    }

    /// #2234 (red before it: the lookup was read once per pull URL). The merge state moves, so every turn on reads it
    /// again: a PR that was BLOCKED at its first turn on and is CLEAN at the next never gets the mutation then. Turn off
    /// still reuses the id. Mutant 2234-cached-lookup fails here.
    func testEveryTurnOnReadsTheMergeStateAgain() async {
        let rec = Recorder()
        let m = model(rec)
        let u = Self.url.absoluteString
        rec.answers = [Self.ok(Self.lookup(queue: true, state: "BLOCKED"))]
        await m.toggle(Self.url, on: true)
        await m.toggle(Self.url, on: false)
        XCTAssertEqual(rec.args, [Self.lookupArgs, Self.enable("SQUASH"), Self.disable()])
        rec.answers = [Self.ok(Self.lookup(queue: true, state: "CLEAN"))]
        await m.toggle(Self.url, on: true)
        XCTAssertEqual(rec.args.count, 4, "the second turn on: the lookup only")
        XCTAssertEqual(rec.args.last, Self.lookupArgs)
        XCTAssertEqual(m.rows[u]?.status, GitHubCLI.readyNowQueue)
        XCTAssertEqual(m.runs, 4)
    }

    /// #2234: the queue flag must be a JSON bool and the merge state a string, as the other flags; else "unexpected answer
    /// from gh" and no mutation. Mutants 2234-queue-any-type and 2234-state-any-type fail here.
    func testMergeQueueFieldsAreStrict() async {
        let head = #"{"data":{"repository":{"autoMergeAllowed":true,"squashMergeAllowed":true,"mergeCommitAllowed":true,"rebaseMergeAllowed":true,"pullRequest":{"id":"PR_1""#
        for pr in [#","isMergeQueueEnabled":1,"mergeStateStatus":"CLEAN"}}}}"#, #","isMergeQueueEnabled":"true","mergeStateStatus":"CLEAN"}}}}"#,
                   #","mergeStateStatus":"CLEAN"}}}}"#, #","isMergeQueueEnabled":true,"mergeStateStatus":1}}}}"#,
                   #","isMergeQueueEnabled":true}}}}"#, #","isMergeQueueEnabled":false,"mergeStateStatus":null}}}}"#] {
            XCTAssertTrue(GitHubCLI.lookup(Data((head + pr).utf8)) == nil, pr)
        }
        let l = GitHubCLI.lookup(Data(Self.lookup(queue: true, state: "CLEAN").utf8))
        XCTAssertEqual(l, GitHubCLI.Lookup(repo: GitHubCLI.RepoMerge(autoMergeAllowed: true, method: .squash), id: Self.id, mergeQueue: true, state: "CLEAN"))
        XCTAssertEqual(l?.enqueuesNow, true)
        let lower = GitHubCLI.lookup(Data(Self.lookup(queue: true, state: "clean").utf8))
        XCTAssertEqual(lower?.state, "clean")
        XCTAssertEqual(lower?.enqueuesNow, false, "GitHub's enum is upper case")
        XCTAssertEqual(GitHubCLI.lookup(Data(Self.lookup(queue: true, state: "UNKNOWN").utf8))?.stillChecking, true)
        XCTAssertEqual(GitHubCLI.lookup(Data(Self.lookup(queue: false, state: "UNKNOWN").utf8))?.stillChecking, false)
        let rec = Recorder()
        let m = model(rec)
        rec.answers = [Self.ok(head + #","isMergeQueueEnabled":1,"mergeStateStatus":"CLEAN"}}}}"#)]
        await m.toggle(Self.url, on: true)
        XCTAssertEqual(rec.args, [Self.lookupArgs], "the lookup only")
        XCTAssertEqual(m.rows[Self.url.absoluteString]?.status, GitHubCLI.unexpected)
    }

    /// Red at TIP. Turn off on a pull URL not seen before: the id lookup, then the disable mutation with that id, and no
    /// enable. Mutant 2223-off-runs-enable fails here.
    func testTurnOffLooksUpTheIdThenDisables() async {
        let rec = Recorder()
        let m = model(rec)
        rec.answers = [Self.ok(Self.lookup(auto: false, id: "PR_off")), GitHubCLI.Output()]
        await m.toggle(Self.url, on: false)
        XCTAssertEqual(rec.args, [Self.lookupArgs, Self.disable(id: "PR_off")],
                       "a repo that no longer allows auto-merge can still turn it off")
        let u = Self.url.absoluteString
        XCTAssertEqual(m.rows[u]?.shown(meta: true), false)
        XCTAssertTrue(m.rows[u]?.status == nil)
    }

    /// Red at TIP. A failure leaves the badge as the meta has it and shows gh's reason (stderr when stdout has no errors
    /// array); no answer shows the timeout line.
    /// Mutant 2223-failure-sets-override fails here.
    func testFailureAndNoAnswerShowUnderTheRow() async {
        let rec = Recorder()
        let m = model(rec)
        rec.answers = [Self.ok(Self.repoView), GitHubCLI.Output(err: "X Pull request acme/repo#12 is not mergeable: protected branch\n", status: 1)]
        await m.toggle(Self.url, on: true)
        let u = Self.url.absoluteString
        XCTAssertEqual(m.rows[u]?.status, "X Pull request acme/repo#12 is not mergeable: protected branch")
        XCTAssertEqual(m.rows[u]?.shown(meta: false), false, "a failure never flips the badge")
        rec.answers = [nil]
        await m.toggle(Self.url, on: true)
        XCTAssertEqual(m.rows[u]?.status, "gh did not answer in 20 s")
        XCTAssertEqual(m.rows[u]?.shown(meta: false), false)
        rec.answers = [nil]
        let fresh = model(rec)
        await fresh.toggle(Self.url, on: true)
        XCTAssertEqual(fresh.rows[u]?.status, "gh did not answer in 20 s", "the repo read's own timeout")
        XCTAssertTrue(fresh.repos["acme/repo"] == nil && fresh.ids[u] == nil, "a failed read is not kept")
        let none = model(rec, gh: [])
        let before = rec.args.count
        await none.toggle(Self.url, on: false)
        XCTAssertEqual(rec.args.count, before, "no gh: nothing runs")
        XCTAssertEqual(none.rows[u]?.status, XrayAutoMergeItem.installText)
    }

    /// Red at TIP. The override holds until the meta agrees, then drops, so a later change from elsewhere shows; one run at
    /// a time per row. Mutants 2223-override-never-drops and 2223-two-runs fail here.
    func testOverrideDropsWhenMetaAgreesAndOneRunAtATime() async {
        var r = XrayAutoMergeRow()
        XCTAssertTrue(r.begin(true))
        XCTAssertFalse(r.begin(false), "a click while one runs does nothing")
        XCTAssertEqual(r.status, "Turning on auto-merge…")
        r.finish(nil)
        XCTAssertEqual(r.shown(meta: false), true)
        XCTAssertFalse(r.seen(meta: false), "the meta not there yet: the override stays")
        XCTAssertTrue(r.seen(meta: true))
        XCTAssertTrue(r.override == nil)
        XCTAssertEqual(r.shown(meta: false), false, "after the drop the meta rules again")

        let rec = Recorder()
        let m = model(rec)
        await m.toggle(Self.url, on: false)
        let u = Self.url.absoluteString
        XCTAssertEqual(m.rows[u]?.override, false)
        m.seen(Self.url, meta: true)
        XCTAssertEqual(m.rows[u]?.override, false, "disagreeing meta keeps it")
        m.seen(Self.url, meta: false)
        XCTAssertTrue(m.rows[u]?.override == nil)
    }

    /// Red at TIP. A whole session of clicks (on, off, on for a second PR, a refused one, a failed lookup) runs only
    /// `gh api graphql`: no argv is ever `gh pr merge` (which may merge or enqueue at once). Mutant 2223-enable-via-pr-merge
    /// fails here.
    func testNoArgvIsPrMerge() async {
        let rec = Recorder()
        let m = model(rec)
        let other = URL(string: "https://github.com/acme/repo/pull/13")!
        await m.toggle(Self.url, on: true)
        await m.toggle(Self.url, on: false)
        rec.answers = [Self.ok(Self.lookup(id: "PR_13")), GitHubCLI.Output(err: "gh: Pull request is in clean status\n", status: 1)]
        await m.toggle(other, on: true)
        rec.answers = [GitHubCLI.Output(err: "gh: HTTP 502\n", status: 1)]
        await m.toggle(URL(string: "https://github.com/acme/other/pull/1")!, on: true)
        let all = rec.args
        XCTAssertEqual(all.count, 6, "\(all)")
        XCTAssertFalse(all.contains { $0.count > 1 && $0[0] == "pr" && $0[1] == "merge" }, "\(all)")
        XCTAssertFalse(all.contains { $0.dropFirst().first == "merge" }, "\(all)")
        XCTAssertTrue(all.allSatisfy { Array($0.prefix(2)) == ["api", "graphql"] }, "\(all)")
    }

    /// #2309 (red before it: no mark). The row's auto-merge column for each state, from the same item as the menu:
    /// on, off, a run in flight, gh missing (on or off) and a repo that does not allow it; each with its help and words.
    func testMarkForEveryState() async {
        typealias K = XrayAutoMergeMark
        let rec = Recorder()
        let m = model(rec, gh: [])
        XCTAssertEqual(m.item(Self.url, meta: false).map { K.of($0, shown: false) }, .off)
        XCTAssertEqual(m.item(Self.url, meta: true).map { K.of($0, shown: true) }, .on)
        XCTAssertEqual(K.of(.working, shown: true), .working)
        await m.probe()
        XCTAssertEqual(m.item(Self.url, meta: false).map { K.of($0, shown: false) }, .unavailable(on: false, why: XrayAutoMergeItem.installText))
        XCTAssertEqual(m.item(Self.url, meta: true).map { K.of($0, shown: true) }, .unavailable(on: true, why: XrayAutoMergeItem.installText))
        let off = model(rec)
        rec.answers = [Self.ok(Self.lookup(auto: false))]
        await off.toggle(Self.url, on: true)
        XCTAssertEqual(off.item(Self.url, meta: false).map { K.of($0, shown: false) }, .unavailable(on: false, why: XrayAutoMergeItem.repoOffText))
        XCTAssertEqual(off.item(Self.url, meta: true).map { K.of($0, shown: true) }, .on, "on already: turning off stays offered")

        XCTAssertEqual(K.on.help, "Auto-merge is on: click to turn it off")
        XCTAssertEqual(K.off.help, "Auto-merge is off: click to turn it on")
        XCTAssertEqual(K.working.help, "Setting auto-merge…")
        XCTAssertEqual(K.unavailable(on: false, why: XrayAutoMergeItem.installText).help, "Install GitHub CLI (gh) to set auto-merge")
        XCTAssertEqual(K.unavailable(on: true, why: XrayAutoMergeItem.installText).help, "Auto-merge is on. Install GitHub CLI (gh) to set auto-merge")
        XCTAssertEqual(K.unavailable(on: false, why: XrayAutoMergeItem.repoOffText).help, "Auto-merge is off for this repo")
        XCTAssertEqual([K.on, .off, .working, .unavailable(on: true, why: ""), .unavailable(on: false, why: "")].map(\.words),
                       ["Auto-merge on", "Auto-merge off", "Setting auto-merge", "Auto-merge on, cannot be changed here", "Auto-merge unavailable"])
    }

    /// #2309. A click on the mark runs the menu item's turn (off: on, on: off) through the #2223 flow, with its argv;
    /// a click while it runs or while it is unavailable does nothing.
    func testMarkClickRunsTheTurn() async {
        var turns: [Bool] = []
        for k in [XrayAutoMergeMark.on, .off, .working, .unavailable(on: true, why: "x"), .unavailable(on: false, why: "x")] {
            XrayAutoMergeMarkView(mark: k, turn: { turns.append($0) }).click()
        }
        XrayAutoMergeMarkView(mark: nil, turn: { turns.append($0) }).click()
        XCTAssertEqual(turns, [false, true], "on turns off, off turns on, the rest nothing")

        let rec = Recorder()
        let m = model(rec)
        let u = Self.url.absoluteString
        let toggle: (Bool) -> Void = { on in Task { await m.toggle(Self.url, on: on) } }
        func mark() -> XrayAutoMergeMark? { m.item(Self.url, meta: false).map { .of($0, shown: m.rows[u]?.shown(meta: false) ?? false) } }
        XCTAssertEqual(mark(), .off)
        XrayAutoMergeMarkView(mark: mark(), turn: toggle).click()
        for _ in 0..<500 where rec.args.count < 2 || m.rows[u]?.status != nil { await Task.yield(); try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(rec.args, [Self.lookupArgs, Self.enable("SQUASH")])
        XCTAssertEqual(mark(), .on, "the mark flips with the badge")
        XrayAutoMergeMarkView(mark: mark(), turn: toggle).click()
        for _ in 0..<500 where rec.args.count < 3 || m.rows[u]?.shown(meta: false) != false { await Task.yield(); try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(rec.args.last, Self.disable())
        XCTAssertEqual(mark(), .off)
    }

    /// Red on the old `shown.openLabel` (no `openLabel(_:autoMerge:marked:)`): VoiceOver read auto-merge twice, in the label and in the mark.
    func testRowLabelLeavesAutoMergeToTheMark() {
        let l = XrayBottomLine(id: "0 repo#12", title: "repo#12", url: Self.url, badges: [.ci(.pass)], copy: "acme/repo#12")
        XCTAssertFalse(XrayPRRow.openLabel(l, autoMerge: true, marked: true).contains("auto-merge on"))
        XCTAssertTrue(XrayPRRow.openLabel(l, autoMerge: true, marked: false).contains("auto-merge on"))
        let off = XrayPRRow.openLabel(l, autoMerge: false, marked: true)
        XCTAssertFalse(off.contains("auto-merge"))
        XCTAssertFalse(XrayPRRow.openLabel(l, autoMerge: false, marked: false).contains("auto-merge"))
    }

    /// Red at TIP. The drawn row reads the overridden badge in words, and its line under it; the badge's help no longer
    /// says read only. Drawn offscreen in a never-shown window, no opener (the plain line).
    func testRowAXReadsTheOverride() async throws {
        let l = XrayBottomLine(id: "0 repo#12", title: "repo#12", url: Self.url, badges: [.ci(.pass)], copy: "acme/repo#12")
        XCTAssertEqual(XrayPRRow.line(l, autoMerge: true).openLabel, "Open repo#12 in the browser, CI passing, auto-merge on")
        XCTAssertEqual(XrayPRRow.line(l, autoMerge: false), l, "no override: the row as built")
        XCTAssertEqual(XrayPRBadge.autoMerge.help, "Auto-merge is on")

        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let rec = Recorder()
        let m = model(rec)
        rec.answers = [Self.ok(Self.repoView), GitHubCLI.Output(err: "not authorized", status: 1)]
        await m.toggle(Self.url, on: true)
        let list = XrayBottomList(symbol: "arrow.triangle.pull", lines: [l], empty: "", unknown: "")
        let (win, host) = AXTreeSupport.hosted(XrayPRRow(l: l, url: Self.url, list: list, merge: m), CGSize(width: 480, height: 120))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        let t = AXTreeSupport.poll(host) { $0.contains { $0.names.contains { $0.contains("not authorized") } } }
        XCTAssertTrue(t.contains { $0.names.contains { $0.contains("not authorized") } }, "\(t.map(\.names))")
        XCTAssertTrue(t.contains { $0.names.contains { $0.contains("CI passing") } }, "\(t.map(\.names))")
    }
}

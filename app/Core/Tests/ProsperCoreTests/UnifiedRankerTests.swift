import XCTest
@testable import ProsperCore

/// `UnifiedRanker.rank` (#2573): the app-and-quicklink half of the launcher's
/// unified search, moved from `CommandRouter.unifiedSearch`. Plain values only.
final class UnifiedRankerTests: XCTestCase {
    private func apps(_ names: [String]) -> (apps: [AppEntry], lower: [String]) {
        let entries = names.map { AppEntry(name: $0, url: URL(fileURLWithPath: "/apps/\($0).app"), bundleId: nil) }
        return (entries, entries.map { $0.name.lowercased() })
    }

    private func link(_ name: String, _ target: String = "https://example.com/{query}",
                      _ description: String = "") -> QuicklinkHit {
        QuicklinkHit(name: name, target: target, description: description)
    }

    func testBlankQueryGivesNothing() {
        XCTAssertTrue(UnifiedRanker.rank(query: "", apps: apps(["Safari"]), links: [link("saf")]).isEmpty)
        XCTAssertTrue(UnifiedRanker.rank(query: "   ", apps: apps(["Safari"]), links: [link("saf")]).isEmpty)
    }

    /// Same score and same title: the app row wins the tie over the quicklink.
    func testAppWinsAnExactTieWithAQuicklink() {
        let r = UnifiedRanker.rank(query: "linear", apps: apps(["Linear"]), links: [link("Linear")])
        XCTAssertEqual(r.map(\.kind), [.app, .quicklink])
        XCTAssertEqual(r.first?.score, 900 - 6)
        XCTAssertEqual(r.last?.score, 900 - 6)
    }

    /// Same tier inside one kind: shorter title first, then alphabetical.
    func testTiesBreakOnShorterTitleThenAlphabetical() {
        let r = UnifiedRanker.rank(query: "doc", apps: apps([]),
                                   links: [link("docsz"), link("docs-long"), link("docsy")])
        XCTAssertEqual(r.map(\.title), ["docsy", "docsz", "docs-long"])
    }

    /// A better tier in another kind outranks the kind tie-break.
    func testHigherScoreBeatsKindOrder() {
        let r = UnifiedRanker.rank(query: "jira", apps: apps(["Jira Cloud Desktop"]), links: [link("jira")])
        XCTAssertEqual(r.map(\.kind), [.quicklink, .app])
    }

    /// "settings" is an alias of System Settings: the app takes the alias tier
    /// (1000) above an exact-named quicklink and above an exact-named app.
    func testAliasPutsTheTargetAppOnTop() {
        let r = UnifiedRanker.rank(query: "Settings", apps: apps(["Settings", "System Settings"]),
                                   links: [link("settings")])
        XCTAssertEqual(r.first?.title, "System Settings")
        XCTAssertEqual(r.first?.score, 1000)
        XCTAssertEqual(r.count, 3)
    }

    /// The query is case-folded before it meets the lowercased names.
    func testQueryIsCaseFolded() {
        let r = UnifiedRanker.rank(query: "SAF", apps: apps(["Safari"]), links: [link("SafeLink")])
        XCTAssertEqual(r.map(\.title), ["Safari", "SafeLink"])
        XCTAssertEqual(r.first?.appURL?.lastPathComponent, "Safari.app")
    }

    /// "gh some/repo": the full query misses the name, so an exact first token
    /// scores the link as if "gh" alone was typed.
    func testTemplatedLinkMatchesOnAnExactFirstToken() {
        let r = UnifiedRanker.rank(query: "gh some/repo", apps: apps([]),
                                   links: [link("gh", "https://github.com/{query}"), link("ghx")])
        XCTAssertEqual(r.map(\.title), ["gh"])
        XCTAssertEqual(r.first?.score, 900 - 2)
        XCTAssertEqual(r.first?.openTarget, "https://github.com/{query}")
        XCTAssertEqual(r.first?.quicklink, link("gh", "https://github.com/{query}"))
    }

    /// The fallback needs the first token to equal the name: a first token that is
    /// only a prefix of it does not count, and a lone non-matching token gives nothing.
    func testFirstTokenFallbackNeedsAnExactNameAndTwoTokens() {
        XCTAssertTrue(UnifiedRanker.rank(query: "git some", apps: apps([]), links: [link("github")]).isEmpty)
        XCTAssertTrue(UnifiedRanker.rank(query: "gh", apps: apps([]), links: [link("zz")]).isEmpty)
    }

    func testQuicklinkSubtitleIsTheDescriptionElseTheTarget() {
        let r = UnifiedRanker.rank(query: "wiki", apps: apps([]),
                                   links: [link("wiki", "https://example.com/w", "Team wiki"),
                                           link("wikis", "https://example.com/ws")])
        XCTAssertEqual(r.map(\.subtitle), ["Team wiki", "https://example.com/ws"])
        XCTAssertEqual(r.map(\.kind), [.quicklink, .quicklink])
    }

    /// The app rows carry no subtitle and every non-match is dropped.
    func testAppRowsHaveNoSubtitleAndNonMatchesAreDropped() {
        let r = UnifiedRanker.rank(query: "mail", apps: apps(["Mail", "Notes"]), links: [])
        XCTAssertEqual(r.map(\.title), ["Mail"])
        XCTAssertEqual(r.first?.subtitle, "")
    }
}

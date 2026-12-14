import XCTest
@testable import ProsperCore

/// `AppCatalog` (#2573): the platform-neutral app index moved from the Mac
/// `AppIndex`. Pure values and a fake source only: no real folders, no home.
@MainActor
final class AppCatalogTests: XCTestCase {
    /// A source that hands back a fixed list and counts its scans.
    private final class FakeSource: AppCatalogSource {
        var list: [AppEntry]
        private(set) var scans = 0
        init(_ list: [AppEntry]) { self.list = list }
        func scan() -> [AppEntry] {
            scans += 1
            return list
        }
    }

    private func entry(_ name: String) -> AppEntry {
        AppEntry(name: name, url: URL(fileURLWithPath: "/apps/\(name).app"), bundleId: nil)
    }

    // MARK: - rank

    func testExactNameOutranksPrefix() {
        let r = AppCatalog.rank(query: "pages", in: [entry("Pages Helper"), entry("Pages")], limit: 6)
        XCTAssertEqual(r.map(\.name), ["Pages", "Pages Helper"])
    }

    /// Same tier: the shorter name wins, then plain alphabetical order.
    func testTiesBreakOnShorterNameThenAlphabetical() {
        let apps = [entry("Calendarz"), entry("Calendary"), entry("Calendar")]
        let r = AppCatalog.rank(query: "cal", in: apps, limit: 6)
        XCTAssertEqual(r.map(\.name), ["Calendar", "Calendary", "Calendarz"])
    }

    /// Equal scores from two tiers (prefix 800 - 105 == word prefix 700 - 5): the
    /// shorter name wins before the alphabetical order is consulted.
    func testEqualScoresAcrossTiersBreakOnLengthBeforeName() {
        let long = "a" + String(repeating: "q", count: 104)
        let r = AppCatalog.rank(query: "a", in: [entry(long), entry("zz ab")], limit: 6)
        XCTAssertEqual(r.map(\.name), ["zz ab", long])
    }

    func testTierLadderPrefixWordSubstringFuzzy() {
        let apps = [entry("xxmidi"), entry("Audio MIDI Setup"), entry("Midi"), entry("mxixdxi")]
        let r = AppCatalog.rank(query: "midi", in: apps, limit: 6)
        // exact (900) > word prefix (700 - len) > substring (500 - len) > fuzzy (200 - len)
        XCTAssertEqual(r.map(\.name), ["Midi", "Audio MIDI Setup", "xxmidi", "mxixdxi"])
    }

    func testAliasBeatsExactName() {
        let apps = [entry("Settings"), entry("System Settings")]
        let r = AppCatalog.rank(query: "settings", in: apps, limit: 6)
        XCTAssertEqual(r.first?.name, "System Settings")
        XCTAssertEqual(r.count, 2)
    }

    /// Case folding: an upper-case query and mixed-case names meet in lower case,
    /// and the alias table is looked up case-folded and trimmed.
    func testQueryAndNamesAreCaseFolded() {
        let apps = [entry("TextEdit"), entry("System Settings")]
        XCTAssertEqual(AppCatalog.rank(query: "TEXTEDIT", in: apps, limit: 6).map(\.name), ["TextEdit"])
        XCTAssertEqual(AppCatalog.rank(query: "  System PREFERENCES ", in: apps, limit: 6).first?.name,
                       "System Settings")
    }

    func testLimitCapsTheResult() {
        let apps = [entry("Alpha"), entry("Alpine"), entry("Alps")]
        XCTAssertEqual(AppCatalog.rank(query: "al", in: apps, limit: 2).count, 2)
    }

    func testBlankQueryAndNoMatchGiveNothing() {
        let apps = [entry("Safari")]
        XCTAssertTrue(AppCatalog.rank(query: "   ", in: apps, limit: 6).isEmpty)
        XCTAssertTrue(AppCatalog.rank(query: "zzz", in: apps, limit: 6).isEmpty)
    }

    // MARK: - aliasTarget

    func testAliasTargetIsLowercasedTrimmedAndNilForUnknown() {
        XCTAssertEqual(AppCatalog.aliasTarget(for: " Calc "), "calculator")
        XCTAssertEqual(AppCatalog.aliasTarget(for: "SETTINGS"), "system settings")
        XCTAssertTrue(AppCatalog.aliasTarget(for: "calculatorx") == nil)
    }

    // MARK: - the built list and its lowercased cache

    func testEnsureBuiltScansOnceWithinMaxAgeAndKeepsTheLowerCache() {
        let source = FakeSource([entry("Safari"), entry("TextEdit")])
        let catalog = AppCatalog(source: source)
        XCTAssertEqual(catalog.ensureBuilt().map(\.name), ["Safari", "TextEdit"])
        XCTAssertEqual(catalog.appsLower, ["safari", "textedit"])
        source.list = [entry("Mail")]
        XCTAssertEqual(catalog.ensureBuilt().map(\.name), ["Safari", "TextEdit"], "rebuilt inside maxAge")
        XCTAssertEqual(source.scans, 1)
        let snap = catalog.entriesWithLower()
        XCTAssertEqual(snap.apps.map(\.name), ["Safari", "TextEdit"])
        XCTAssertEqual(snap.lower, ["safari", "textedit"])
    }

    func testEnsureBuiltRescansWhenOlderThanMaxAge() {
        let source = FakeSource([entry("Safari")])
        let catalog = AppCatalog(source: source)
        catalog.ensureBuilt()
        source.list = [entry("Mail")]
        XCTAssertEqual(catalog.ensureBuilt(maxAge: 0).map(\.name), ["Mail"])
        XCTAssertEqual(catalog.appsLower, ["mail"])
        XCTAssertEqual(source.scans, 2)
    }

    func testInstallReplacesTheListAndNilForgetsIt() {
        let source = FakeSource([entry("Safari")])
        let catalog = AppCatalog(source: source)
        catalog.install(apps: [entry("Fake App")])
        XCTAssertEqual(catalog.search("fake").map(\.name), ["Fake App"])
        XCTAssertEqual(catalog.appsLower, ["fake app"])
        XCTAssertEqual(source.scans, 0, "an installed list must not scan")
        catalog.install(apps: nil)
        XCTAssertTrue(catalog.apps.isEmpty)
        XCTAssertTrue(catalog.appsLower.isEmpty)
        XCTAssertEqual(catalog.best("saf")?.name, "Safari")
        XCTAssertEqual(source.scans, 1, "nil forgets the list, so the next read scans")
    }

    func testSearchAndBestRankTheBuiltList() {
        let catalog = AppCatalog(source: FakeSource([entry("Calculator"), entry("Calendar")]))
        XCTAssertEqual(catalog.search("calc").map(\.name), ["Calculator"])
        XCTAssertEqual(catalog.best("cal")?.name, "Calendar")
        XCTAssertTrue(catalog.best("zzz") == nil)
    }

    func testEntriesCompareByURL() {
        let a = AppEntry(name: "A", url: URL(fileURLWithPath: "/apps/A.app"), bundleId: "x")
        let b = AppEntry(name: "B", url: URL(fileURLWithPath: "/apps/A.app"), bundleId: nil)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.id, b.id)
        XCTAssertNotEqual(a, entry("Other"))
    }
}

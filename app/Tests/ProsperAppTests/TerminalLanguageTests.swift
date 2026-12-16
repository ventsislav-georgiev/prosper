@testable import ProsperApp
import ProsperTerminal
import XCTest

/// #2518: the LANGUAGE Prosper leaves for its child shells after libghostty's runtime init. Every list is handed in
/// as libghostty-spm's TerminalLocaleEnvironment writes it for the preferred languages named; no test reads the
/// process environment or the system's preferred languages.
final class TerminalLanguageTests: XCTestCase {
    // ("en-US", "bg-BG"): English first, so only the English entry is exported and gettext never reaches bg.
    func testEnglishFirstKeepsOnlyTheEnglishEntry() {
        let fixed = TerminalLanguage.fixed(before: nil, after: "en_US.UTF-8:bg_BG.UTF-8")
        XCTAssertEqual(fixed, "en_US.UTF-8")
        XCTAssertFalse((fixed ?? "").contains("bg"))
    }

    // ("en", "de-DE", "bg-BG"): a bare "en" tag is English too.
    func testABareEnglishNameCountsAsEnglish() {
        XCTAssertEqual(TerminalLanguage.fixed(before: nil, after: "en.UTF-8:de_DE.UTF-8:bg_BG.UTF-8"), "en.UTF-8")
    }

    // ("bg-BG", "en-US"): another first language keeps today's list.
    func testAnotherFirstLanguageKeepsTheList() {
        XCTAssertTrue(TerminalLanguage.fixed(before: nil, after: "bg_BG.UTF-8:en_US.UTF-8") == nil)
    }

    // A language whose code only starts with "en" (Ewondo, "ewo"; a made-up "eng") is not English.
    func testACodeThatOnlyStartsWithEnIsNotEnglish() {
        XCTAssertFalse(TerminalLanguage.isEnglish("eng_XX.UTF-8"))
        XCTAssertTrue(TerminalLanguage.fixed(before: nil, after: "eng_XX.UTF-8:bg_BG.UTF-8") == nil)
        XCTAssertTrue(TerminalLanguage.isEnglish("en@latin"))
    }

    // ("en-GB") alone: one entry is already fine and is left as it is.
    func testASingleEnglishEntryIsLeftAlone() {
        XCTAssertTrue(TerminalLanguage.fixed(before: nil, after: "en_GB.UTF-8") == nil)
    }

    // A LANGUAGE that was there before the runtime init is the user's own (or an earlier fix): never rewritten.
    func testALanguageSetBeforeTheInitIsKept() {
        XCTAssertTrue(TerminalLanguage.fixed(before: "en_US:bg_BG", after: "en_US:bg_BG") == nil)
    }

    // No LANGUAGE after the init (Prosper started with LANG, or no preferred languages): nothing is set.
    func testNoLanguageAfterTheInitSetsNothing() {
        XCTAssertTrue(TerminalLanguage.fixed(before: nil, after: nil) == nil)
    }
}

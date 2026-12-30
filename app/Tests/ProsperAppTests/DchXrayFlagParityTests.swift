import XCTest
@testable import ProsperApp

/// #1247: the Mac's remote --xray scanner takes and refuses every flag as dch serve's ctl_xray does, in its order
/// and with its words (rframe.c:631-697 and serve.c ctl_request's --ref check, both at v1.99.0). Pure calls of DchCtl.refusal with literal argv values; the table
/// is written out, never read from the product's own lists. Fakes only.
final class DchXrayFlagParityTests: XCTestCase {
    private func why(_ a: [String]) -> String? { DchCtl.refusal(["--xray", "api"] + a, create: true) }

    private let needsJSON = "--xray needs --json (the view is client-side only)"                       // rframe.c:675
    private let exclusion = "--ref, --search, --tasks, --memory, --questions, --follow, --chapter and --clear exclude each other"  // :830-833@v1.224.0
    private let withRef = "--scope, --full and --budget-ms come with --ref"                             // :681
    private let badSearch = "bad search: 2 to 200 bytes, no control character"                          // :689

    func testAcceptedForms() {
        let ok: [[String]] = [
            ["--json", "--search", "example"], ["--search", "example", "--json"], ["--json", "--search", "--json"],
            ["--json", "--search", "-k"], ["--json", "--search", "ab"], ["--json", "--search", "na\u{EF}ve \u{E9} \u{2713}"],
            ["--json", "--clear"], ["--clear", "--json"],
            ["--json", "--tasks"], ["--tasks", "--json"],
            ["--json", "--memory"], ["--memory", "--json"],
        ]
        for a in ok { XCTAssertTrue(why(a) == nil, a.joined(separator: " ")) }
    }

    func testSearchLimits() {
        let max200 = String(repeating: "a", count: 200), over = String(repeating: "a", count: 201)
        let multi = String(repeating: "\u{E9}", count: 100), multiOver = String(repeating: "\u{E9}", count: 100) + "a"
        XCTAssertTrue(why(["--json", "--search", max200]) == nil)
        XCTAssertEqual(why(["--json", "--search", over]), badSearch)
        XCTAssertTrue(why(["--json", "--search", multi]) == nil, "200 bytes in 100 scalars")
        XCTAssertEqual(why(["--json", "--search", multiOver]), badSearch, "201 bytes")
        XCTAssertEqual(why(["--json", "--search", ""]), badSearch)
        XCTAssertEqual(why(["--json", "--search", "a"]), badSearch)
        for bad in ["a\u{1}b", "ab\n", "a\tb", "a\u{7f}b", "a\u{85}b", "a\u{202e}b", "a\u{2066}b", "a\u{200e}b", "a\u{200f}b",
                    "a\u{061c}b", "a\u{2028}b", "a\u{2029}b"] {
            XCTAssertEqual(why(["--json", "--search", bad]), badSearch, bad.debugDescription)
        }
        XCTAssertEqual(why(["--search"]), "--search needs a value")
        XCTAssertEqual(why(["--json", "--search"]), "--search needs a value")
    }

    func testExcludedPairs() {
        let pairs: [[String]] = [
            ["--search", "ab", "--clear"], ["--search", "ab", "--tasks"], ["--search", "ab", "--memory"],
            ["--search", "ab", "--follow"], ["--search", "ab", "--chapter", "c1"], ["--search", "ab", "--ref", "x"],
            ["--clear", "--tasks"], ["--clear", "--memory"], ["--clear", "--follow"], ["--clear", "--chapter", "c1"],
            ["--clear", "--ref", "x"], ["--tasks", "--memory"], ["--tasks", "--chapter", "c1"],
            ["--tasks", "--ref", "x"], ["--memory", "--chapter", "c1"], ["--memory", "--ref", "x"],
        ]
        for p in pairs {
            XCTAssertEqual(why(["--json"] + p), exclusion, p.joined(separator: " "))
            XCTAssertEqual(why(p + ["--json"]), exclusion, p.joined(separator: " "))
        }
        XCTAssertEqual(why(["--json", "--search", "ab", "--clear", "--tasks"]), exclusion)
        XCTAssertEqual(why(["--json", "--search", "a", "--clear"]), exclusion, "the pair wins over the text, as dch's order")
    }

    func testNeedsJSONAndWithRef() {
        for a in [["--search", "ab"], ["--clear"], ["--tasks"], ["--memory"], ["--tasks", "--memory"]] {
            XCTAssertEqual(why(a), needsJSON, a.joined(separator: " "))
        }
        XCTAssertEqual(why(["--search", "a"]), needsJSON, "json first, as dch's order")
        for flag in ["--full"] { // each with-ref flag beside a new flag
            for m in [["--search", "ab"], ["--clear"], ["--tasks"], ["--memory"]] {
                XCTAssertEqual(why(["--json", flag] + m), withRef, ([flag] + m).joined(separator: " "))
            }
        }
        XCTAssertEqual(why(["--json", "--tasks", "--scope", "session"]), withRef)
        XCTAssertEqual(why(["--json", "--memory", "--budget-ms", "100"]), withRef)
        XCTAssertEqual(why(["--json", "--clear", "--full"]), withRef)
        XCTAssertEqual(why(["--json", "--search", "a", "--full"]), withRef, "with-ref before the text, as dch's order")
    }

    func testTwice() {
        XCTAssertEqual(why(["--json", "--search", "ab", "--search", "cd"]), "--search twice")
        XCTAssertEqual(why(["--json", "--clear", "--clear"]), "--clear twice")
        XCTAssertEqual(why(["--json", "--tasks", "--tasks"]), "--tasks twice")
        XCTAssertEqual(why(["--json", "--memory", "--memory"]), "--memory twice")
    }

    func testUnknownStillUnlisted() {
        XCTAssertEqual(why(["--json", "--bogus"]), "--bogus is not allowed with --xray")
        XCTAssertEqual(why(["--json", "--tasks", "--task"]), "--task is not allowed with --xray")
        XCTAssertEqual(why(["--json", "--searches", "ab"]), "--searches is not allowed with --xray")
        XCTAssertEqual(why(["--json", "-k"]), "-k is not allowed with --xray")
    }

    /// Red on the old line `ctl does not allow \(shown(w)) with \(verb)` (every word, a dash or not).
    func testUnknownWordsAsRframeWordsThem() {
        for w in ["--config", "serve", "-h", "--help", "-f", "--all"] {
            XCTAssertEqual(why(["--json", w]), "\(w) is not allowed", w)
        }
        XCTAssertEqual(why(["--json", "x"]), "unexpected x after --xray")
        XCTAssertEqual(why(["--json", "--"]), "-- is not allowed with --xray")
        XCTAssertEqual(why(["--json", "-"]), "- is not allowed with --xray")
        XCTAssertEqual(why(["--json", "api"]), "unexpected api after --xray")
        let w60 = String(repeating: "a", count: 60), w61 = w60 + "b"
        XCTAssertEqual(why(["--json", w60]), "unexpected \(w60) after --xray", "60 bytes whole")
        XCTAssertEqual(why(["--json", w61]), "unexpected \(w60) after --xray", "61 bytes cut to 60 (%.60s)")
        XCTAssertEqual(why(["--json", "-" + w60]), "-" + String(w60.dropLast()) + " is not allowed with --xray")
        XCTAssertEqual(why(["--json", "--search", "ab", "--bogus"]), "--bogus is not allowed with --xray")
    }

    /// Red on the old order: the old scan checked every value inline, so a bad --scope beat a missing --json, and a
    /// bad --budget-ms beat the exclusion.
    func testOrderOfChecksIsRframes() {
        XCTAssertEqual(why(["--bogus"]), "--bogus is not allowed with --xray", "the scan before --json")
        XCTAssertEqual(why(["--clear", "--clear"]), "--clear twice")
        XCTAssertEqual(why(["--json", "--json"]), "--json twice")
        XCTAssertEqual(why(["--ref", "x", "--ref", "y", "--json"]), "--ref twice")
        XCTAssertEqual(why(["--scope"]), "--scope needs a value", "the scan before --json")
        XCTAssertEqual(why(["--ref", "x", "--scope", "global"]), needsJSON, "json before the scope value")
        XCTAssertEqual(why(["--ref", "\u{202E}"]), needsJSON, "json before the ref bytes")
        XCTAssertEqual(why(["--chapter", "a b"]), needsJSON, "json before the anchor")
        XCTAssertEqual(why(["--json", "--ref", "x", "--follow", "--scope", "global"]), exclusion, "exclusion before the scope value")
        XCTAssertEqual(why(["--json", "--ref", "x", "--chapter", "a b"]), exclusion, "exclusion before the anchor")
        XCTAssertEqual(why(["--json", "--follow", "--scope", "global"]), withRef, "with-ref before the scope value")
        XCTAssertEqual(why(["--json", "--chapter", "a b", "--budget-ms", "1"]), withRef, "with-ref before the anchor")
        XCTAssertEqual(why(["--json", "--ref", "x", "--scope", "global", "--budget-ms", "1"]), "bad scope", "scope before budget")
        XCTAssertEqual(why(["--json", "--ref", "x", "--budget-ms", "1"]), "bad budget")
        XCTAssertEqual(why(["--json", "--ref", "\u{202E}", "--scope", "global"]), "bad scope", "the values before the ref bytes")
        XCTAssertEqual(why(["--json", "--chapter", "a b"]), "bad anchor")
        XCTAssertEqual(why(["--json", "--ref", "x", "--scope", "Session"]), "bad scope")
    }

    /// Red on the old exclusion: --follow beside --tasks or --memory was refused (rframe.c:674-675, #446).
    func testFollowTakesTasksAndMemory() {
        for a in [["--follow", "--tasks"], ["--follow", "--memory"], ["--follow", "--tasks", "--memory"], ["--tasks", "--follow", "--memory"],
                  ["--tasks", "--follow"], ["--memory", "--follow"]] {
            XCTAssertTrue(why(["--json"] + a) == nil, a.joined(separator: " "))
        }
        for a in [["--follow", "--clear"], ["--follow", "--search", "ab"], ["--follow", "--ref", "x"], ["--follow", "--chapter", "c1"],
                  ["--follow", "--tasks", "--clear"], ["--follow", "--memory", "--ref", "x"], ["--tasks", "--memory", "--clear"]] {
            XCTAssertEqual(why(["--json"] + a), exclusion, a.joined(separator: " "))
        }
        XCTAssertTrue(DchCtl.follows(["--xray", "api", "--follow", "--tasks", "--json"]))
    }

    /// Red on the old rule `value.utf8.count <= 3`: dch takes a run of any length, clamps at 1000, then wants 50 to 300.
    func testBudgetIsADigitRunClampedAt1000() {
        func b(_ v: String) -> String? { why(["--json", "--ref", "x", "--budget-ms", v]) }
        for ok in ["50", "300", "0050", "00100", "000300", String(repeating: "0", count: 40) + "50", "100"] { XCTAssertTrue(b(ok) == nil, ok) }
        for bad in ["49", "301", "0", "", "1000", "1001", "99999999999999999999", String(repeating: "9", count: 400), "1e2", "-50", "+50",
                    "5 0", "50 ", "\u{FF15}\u{FF10}", "0x32", "100.0", "\u{0665}\u{0660}"] {
            XCTAssertEqual(b(bad), "bad budget", bad.debugDescription)
        }
    }

    /// Red on the old refOK: U+061C, U+2028 and U+2029 (dch's cp_ctl) passed; "bad ref" was another text.
    func testRefBytesAndTheCodePointsRefOKGained() {
        func r(_ v: String) -> String? { why(["--json", "--ref", v]) }
        for bad in ["", "a\u{061C}b", "a\u{2028}b", "a\u{2029}b", "\u{061C}", "a\u{200E}", "a\u{200F}", "a\u{202A}", "a\u{202E}", "a\u{2066}",
                    "a\u{2069}", "a\u{1F}", "a\u{7F}", "a\u{80}", "a\u{9F}", String(repeating: "r", count: 257)] {
            XCTAssertEqual(r(bad), "bad ref", bad.debugDescription)
        }
        // each neighbour of a refused code point is no control: accepted
        for ok in ["a\u{061B}b", "a\u{061D}b", "a\u{2027}b", "a\u{202F}b", "a\u{2065}b", "a\u{206A}b", "a\u{200D}b", "a\u{A0}b", "a b",
                   "#831", "API-12", "a-b", String(repeating: "r", count: 256)] {
            XCTAssertTrue(r(ok) == nil, ok.debugDescription)
        }
    }

    /// "not a ref" (serve.c ctl_request, after the bytes): a blank text has no span; the Mac also refuses a leading "-".
    func testBlankOrDashTextIsNotARef() {
        for t in [" ", "   ", "\u{2003}", "\u{A0}", "\u{3000}", "\u{A0}\u{2003}", "-", "-x", "--ref", "--json"] {
            XCTAssertEqual(why(["--json", "--ref", t]), "not a ref", t.debugDescription)
        }
        XCTAssertEqual(why(["--json", "--ref", "\t"]), "bad ref", "a control is the byte rule first")
        XCTAssertTrue(why(["--json", "--ref", " x "]) == nil)
    }

    /// Red on the old texts "--xray takes one of --ref, --follow, --chapter", "--full goes with --ref", "--xray needs --json".
    func testOlderFlagsUseServesWords() {
        XCTAssertEqual(why(["--json", "--ref", "x", "--follow"]), exclusion)
        XCTAssertEqual(why(["--json", "--follow", "--chapter", "c1"]), exclusion)
        XCTAssertEqual(why(["--json", "--ref", "x", "--chapter", "c1"]), exclusion)
        for f in [["--full"], ["--scope", "all"], ["--budget-ms", "100"]] {
            XCTAssertEqual(why(["--json"] + f), withRef, f.joined(separator: " "))
            XCTAssertEqual(why(["--json", "--follow"] + f), withRef, f.joined(separator: " "))
            XCTAssertEqual(why(["--json", "--chapter", "c1"] + f), withRef, f.joined(separator: " "))
        }
        XCTAssertEqual(why(["--ref", "x"]), needsJSON)
        XCTAssertEqual(why(["--follow"]), needsJSON)
        XCTAssertEqual(why(["--chapter", "c1"]), needsJSON)
        XCTAssertEqual(why([]), needsJSON)
    }

    func testFlagSetEqualsRframeTable() {
        // rframe.c:632-633: --json --follow --clear --full --ref --chapter --scope --budget-ms --search --tasks --memory
        let table: Set<String> = ["--json", "--follow", "--clear", "--full", "--ref", "--chapter", "--scope", "--budget-ms",
                                  "--search", "--tasks", "--memory"]
        XCTAssertEqual(DchCtl.xrayFlags, table)
        XCTAssertEqual(DchCtl.xrayValued, ["--ref", "--chapter", "--scope", "--budget-ms", "--search"])
        // Behaviour, not only the list: each flag alone with --json is never "unlisted".
        for f in ["--follow", "--clear", "--tasks", "--memory"] {
            XCTAssertTrue(why(["--json", f]) == nil, f)
        }
        XCTAssertTrue(why(["--json", "--ref", "x", "--full", "--scope", "all", "--budget-ms", "50"]) == nil)
        XCTAssertTrue(why(["--json", "--chapter", "c1"]) == nil)
        XCTAssertEqual(why(["--json", "--search", "ab", "--bogus"]), "--bogus is not allowed with --xray")
    }

    /// #1562 (4.4): --clear's allowlist matrix, the session given by name or by its session_id (dch.c refuse_id_name
    /// keeps a name from shadowing an id, so `--xray <id> --clear` is the id's; serve's ctl_name, rframe.c:561-570@v1.99.0,
    /// takes both). Who may send it is the connection's owner gate (RemoteFramesGoldenTests), not this list.
    func testClearMatrixWithIdentityForms() {
        func w(_ name: String, _ a: [String]) -> String? { DchCtl.refusal(["--xray", name] + a, create: false) }
        for id in ["api", "api-qa", "m0123456789abcdef", "M0123456789ABCDEF", "caf\u{E9}", String(repeating: "n", count: 255)] { // gitleaks:allow (fake session ids)
            XCTAssertTrue(w(id, ["--clear", "--json"]) == nil, id)
            XCTAssertTrue(w(id, ["--json", "--clear"]) == nil, id)
        }
        let dash = "a session name starting with - can't be passed to dch"
        let names: [(String, String)] = [("-m0123456789abcdef", dash), ("-api", dash), ("host:api", "a session name with ':' is local only"),
                                         ("mac:m0123456789abcdef", "a session name with ':' is local only"), ("serve", "invalid session name"),
                                         ("", "invalid session name"), ("a/b", "invalid session name"), ("a\u{2028}b", "invalid session name"),
                                         (String(repeating: "n", count: 256), "invalid session name")]
        for (name, want) in names { XCTAssertEqual(w(name, ["--clear", "--json"]), want, name.debugDescription) }
        let refused: [([String], String)] = [
            (["--clear"], needsJSON), (["--clear", "--clear", "--json"], "--clear twice"), (["--clear", "x", "--json"], "unexpected x after --xray"),
            (["--clear=1", "--json"], "--clear=1 is not allowed with --xray"), (["--Clear", "--json"], "--Clear is not allowed with --xray"),
            (["--json", "--clear", "--follow"], exclusion), (["--json", "--clear", "--ref", "x"], exclusion),
            (["--json", "--clear", "--chapter", "c1"], exclusion), (["--json", "--clear", "--search", "ab"], exclusion),
            (["--json", "--clear", "--tasks"], exclusion), (["--json", "--clear", "--memory"], exclusion),
            (["--json", "--clear", "--full"], withRef), (["--json", "--clear", "--scope", "all"], withRef),
            (["--json", "--clear", "--budget-ms", "100"], withRef), (["--json", "--clear", "--all"], "--all is not allowed"),
        ]
        for (a, want) in refused { XCTAssertEqual(w("m0123456789abcdef", a), want, a.joined(separator: " ")) }
        XCTAssertFalse(DchCtl.follows(["--xray", "api", "--clear", "--json"]), "--clear has the timeout and the cap")
    }

    func testAcceptedArgvIsCarriedAsOwnElements() {
        // follow is read from the same scan; a search text equal to a flag name is a value, not a flag.
        XCTAssertFalse(DchCtl.follows(["--xray", "api", "--search", "--follow", "--json"]))
        XCTAssertFalse(DchCtl.follows(["--xray", "api", "--tasks", "--json"]))
    }

    // MARK: - #2169: --prompts, --refs, --limit (rframe.c ctl_xray@v1.223.0, dch #767)

    private func why223(_ a: [String]) -> String? { DchCtl.refusal(["--xray", "api"] + a, create: true, xrayDch: [1, 223, 0]) }
    private let limitNeedsList = "--limit comes with --prompts or --refs"

    func testPromptsAndRefsAreAcceptedWithJSONAndLimit() {
        let ok: [[String]] = [
            ["--json", "--prompts"], ["--prompts", "--json"], ["--json", "--refs"], ["--refs", "--json"],
            ["--json", "--prompts", "--limit", "20"], ["--limit", "20", "--refs", "--json"],
            ["--json", "--refs", "--limit", "x"],   // the host dch checks the number
            ["--json", "--prompts", "--limit", "--refs"],   // a value is the next element, even a flag's word
        ]
        for a in ok { XCTAssertTrue(why223(a) == nil, a.joined(separator: " ")) }
    }

    func testLimitNeedsPromptsOrRefs() {
        XCTAssertEqual(why223(["--json", "--limit", "5"]), limitNeedsList)
        XCTAssertEqual(why223(["--json", "--tasks", "--limit", "5"]), limitNeedsList, "after the exclusion, before with-ref")
        XCTAssertEqual(why223(["--json", "--limit", "5", "--full"]), limitNeedsList, "before the with-ref check, as dch's order")
        XCTAssertEqual(why223(["--limit", "5"]), needsJSON, "json first")
    }

    func testLimitNeedsAValue() {
        XCTAssertEqual(why223(["--json", "--prompts", "--limit"]), "--limit needs a value")
        XCTAssertEqual(why223(["--limit"]), "--limit needs a value")
        XCTAssertEqual(why223(["--json", "--prompts", "--limit", "1", "--limit", "2"]), "--limit twice")
        XCTAssertEqual(why223(["--json", "--prompts", "--prompts"]), "--prompts twice")
        XCTAssertEqual(why223(["--json", "--refs", "--refs"]), "--refs twice")
    }

    func testPromptsAndRefsJoinTheExclusion() {
        let pairs: [[String]] = [
            ["--prompts", "--refs"], ["--prompts", "--tasks"], ["--refs", "--memory"], ["--prompts", "--clear"],
            ["--prompts", "--follow"], ["--refs", "--follow"], ["--prompts", "--search", "ab"], ["--refs", "--chapter", "c1"],
            ["--prompts", "--ref", "x"],
        ]
        for p in pairs {
            XCTAssertEqual(why223(["--json"] + p), exclusion, p.joined(separator: " "))
            XCTAssertEqual(why223(p + ["--json", "--limit", "3"]), exclusion, p.joined(separator: " "))
        }
        XCTAssertEqual(why223(["--prompts", "--refs"]), needsJSON, "json first")
    }

    func testNewFlagsAreUnlistedBelow1_223() {
        XCTAssertEqual(DchCtl.xrayPromptsMinDch, [1, 223, 0])
        XCTAssertFalse(DchCtl.hasXrayPrompts(nil))
        XCTAssertFalse(DchCtl.hasXrayPrompts([1, 222, 99]))
        XCTAssertFalse(DchCtl.hasXrayPrompts([1, 99, 0]))
        XCTAssertTrue(DchCtl.hasXrayPrompts([1, 223, 0]))
        XCTAssertTrue(DchCtl.hasXrayPrompts([2, 0, 0]))
        for f in ["--prompts", "--refs", "--limit"] {
            XCTAssertEqual(DchCtl.refusal(["--xray", "api", "--json", f], create: true), "\(f) is not allowed with --xray", f)
            XCTAssertEqual(DchCtl.refusal(["--xray", "api", "--json", f], create: true, xrayDch: [1, 222, 0]), "\(f) is not allowed with --xray", f)
        }
        // an existing read still passes with the old gate
        for a in [["--json"], ["--json", "--tasks"], ["--json", "--follow", "--memory"], ["--json", "--ref", "x", "--scope", "all"]] {
            XCTAssertTrue(DchCtl.refusal(["--xray", "api"] + a, create: true, xrayDch: [1, 222, 0]) == nil, a.joined(separator: " "))
        }
    }

    // MARK: - #2172: --since, --no-github, --questions, --schedules, --answer, --notify (rframe.c ctl_xray@v1.224.0)

    private func why224(_ a: [String]) -> String? { DchCtl.refusal(["--xray", "api"] + a, create: true, xrayDch: [1, 224, 0]) }
    private let sinceAlone = "--since takes --json only"
    private let answerNeedsTwo = "--answer needs a qid and a text"

    /// The phone's argv (prosper-ios XrayLists.swift:129-150, XrayListsTests.swift:139-140, :541-544, :645). Red on the old
    /// list: "--questions is not allowed with --xray", and the phone shows an empty Questions sheet.
    func testPhoneArgvFormsAreAccepted() {
        let ok: [[String]] = [
            ["--questions", "--json"], ["--schedules", "--json"], ["--answer", "OQ-7", "Yes, ship it.", "--json"],
            ["--json", "--follow", "--tasks", "--memory", "--schedules"], ["--prompts", "--json", "--limit", "500"],
            ["--json"], ["--tasks", "--json"], ["--memory", "--json"],
            ["--json", "--since", "2h"], ["--since", "2026-11-19T10:00:00Z", "--json"], ["--json", "--ref", "x", "--no-github"],
            ["--answer", "OQ-7", "yes", "--notify", "api", "--json"], ["--json", "--notify", "api-qa", "--answer", "q1", "no"],
            ["--json", "--answer", "OQ-7", "--json"],   // the text is the next element, even a flag's word
            ["--json", "--search", "ab", "--scope", "project"],   // --scope with --search (#501)
        ]
        for a in ok { XCTAssertTrue(why224(a) == nil, a.joined(separator: " ")) }
        XCTAssertTrue(DchCtl.follows(["--xray", "api", "--json", "--follow", "--tasks", "--memory", "--schedules"]))
        XCTAssertFalse(DchCtl.follows(["--xray", "api", "--json", "--answer", "q1", "--follow"]), "an answer text, not the flag")
    }

    func testNewFlagsNeedTheirValuesAndComeOnce() {
        XCTAssertEqual(why224(["--json", "--since"]), "--since needs a value")
        XCTAssertEqual(why224(["--json", "--answer", "q1", "t", "--notify"]), "--notify needs a value")
        XCTAssertEqual(why224(["--json", "--answer"]), answerNeedsTwo)
        XCTAssertEqual(why224(["--json", "--answer", "q1"]), answerNeedsTwo, "one element after it")
        XCTAssertEqual(why224(["--answer", "q1"]), answerNeedsTwo, "the scan before --json")
        XCTAssertEqual(why224(["--answer", "q1", "--json"]), needsJSON, "--json taken as the text")
        let twice: [([String], String)] = [
            (["--questions", "--questions"], "--questions"), (["--schedules", "--schedules"], "--schedules"),
            (["--since", "1h", "--since", "2h"], "--since"), (["--ref", "x", "--no-github", "--no-github"], "--no-github"),
            (["--answer", "q1", "a", "--answer", "q2", "b"], "--answer"), (["--answer", "q1", "a", "--notify", "x", "--notify", "y"], "--notify"),
        ]
        for (a, f) in twice { XCTAssertEqual(why224(["--json"] + a), "\(f) twice", a.joined(separator: " ")) }
    }

    /// Red on the old one-of set: --questions, --schedules and --answer joined nothing, and the old words lacked --questions.
    func testNewFlagsJoinTheExclusionWithDchsWords() {
        let pairs: [[String]] = [
            ["--questions", "--tasks"], ["--questions", "--schedules"], ["--schedules", "--memory"], ["--schedules", "--clear"],
            ["--answer", "q1", "t", "--questions"], ["--questions", "--follow"], ["--answer", "q1", "t", "--follow"],
            ["--questions", "--prompts"], ["--schedules", "--ref", "x"], ["--answer", "q1", "t", "--search", "ab"],
            ["--follow", "--schedules", "--clear"],
        ]
        for p in pairs {
            XCTAssertEqual(why224(["--json"] + p), exclusion, p.joined(separator: " "))
            XCTAssertEqual(why224(p + ["--json"]), exclusion, p.joined(separator: " "))
        }
        XCTAssertEqual(why224(["--questions", "--tasks"]), needsJSON, "json first")
        XCTAssertEqual(why224(["--json", "--answer", "-x", "t", "--questions"]), exclusion, "the exclusion before the qid")
    }

    func testSinceTakesJSONOnlyAndTheWithRefRules() {
        for a in [["--tasks"], ["--ref", "x"], ["--follow"], ["--questions"], ["--full"], ["--scope", "all"], ["--budget-ms", "100"],
                  ["--tasks", "--memory"], ["--answer", "q1", "t"]] {
            XCTAssertEqual(why224(["--json", "--since", "2h"] + a), sinceAlone, a.joined(separator: " "))
        }
        XCTAssertEqual(why224(["--json", "--since", "bad", "--tasks"]), sinceAlone, "before the since value")
        XCTAssertEqual(why224(["--since", "2h", "--tasks"]), needsJSON, "json first")
        XCTAssertEqual(why224(["--json", "--since", "2h", "--no-github"]), "--no-github comes with --ref", "--no-github is no one-of flag")
        XCTAssertEqual(why224(["--json", "--no-github"]), "--no-github comes with --ref")
        XCTAssertEqual(why224(["--json", "--search", "ab", "--no-github"]), "--no-github comes with --ref")
        XCTAssertEqual(why224(["--json", "--no-github", "--full"]), withRef, "--full before --no-github, as dch's order")
        XCTAssertEqual(why224(["--json", "--no-github", "--scope", "all"]), "--no-github comes with --ref", "before --scope's")
        XCTAssertEqual(why224(["--json", "--search", "ab", "--full"]), withRef, "--full still wants --ref")
        XCTAssertEqual(why224(["--json", "--tasks", "--scope", "all"]), withRef)
        XCTAssertEqual(why224(["--json", "--questions", "--notify", "api"]), "--notify comes with --answer")
        XCTAssertEqual(why224(["--json", "--notify", "-x"]), "--notify comes with --answer", "before the notify value")
    }

    /// --follow takes --schedules as it takes --tasks and --memory (#686): the phone's live tab stream.
    func testFollowTakesSchedules() {
        for a in [["--follow", "--schedules"], ["--schedules", "--follow"], ["--follow", "--tasks", "--memory", "--schedules"]] {
            XCTAssertTrue(why224(["--json"] + a) == nil, a.joined(separator: " "))
        }
        XCTAssertEqual(why224(["--json", "--follow", "--questions"]), exclusion, "--questions is not carried by the stream")
    }

    func testNewValuesAsDchChecksThem() {
        func since(_ v: String) -> String? { why224(["--json", "--since", v]) }
        for ok in ["0", "123456789012", "1m", "999999h", "7d", "2026-11-19T10:00:00Z", "2024-02-29T00:00:00Z", "2000-02-29T23:59:59Z",
                   "1970-01-01T00:00:00Z", "2026-12-31T23:59:59Z"] {
            XCTAssertTrue(since(ok) == nil, ok)
        }
        for bad in ["", "1234567890123", "1234567m", "2h ", "h", "2w", "2hh", "-1", "+1", "2026-11-19T10:00:00", "2026-11-19 10:00:00Z",
                    "2026-11-19t10:00:00Z", "2025-02-29T00:00:00Z", "2100-02-29T00:00:00Z", "1969-12-31T23:59:59Z", "2026-13-01T00:00:00Z",
                    "2026-00-10T00:00:00Z", "2026-01-00T00:00:00Z", "2026-04-31T00:00:00Z", "2026-11-19T24:00:00Z", "2026-11-19T10:60:00Z",
                    "2026-11-19T10:00:60Z", "\u{FF12}h"] {
            XCTAssertEqual(since(bad), DchCtl.sinceShape, bad.debugDescription)
        }
        func qid(_ v: String) -> String? { why224(["--json", "--answer", v, "yes"]) }
        for ok in ["OQ-7", "a", "a.b_c-d", String(repeating: "q", count: 32)] { XCTAssertTrue(qid(ok) == nil, ok) }
        for bad in ["", "-x", "a b", "a/b", "q\u{E9}", "a:b", String(repeating: "q", count: 33)] {
            XCTAssertEqual(qid(bad), DchCtl.qidShape, bad.debugDescription)
        }
        func text(_ v: String) -> String? { why224(["--json", "--answer", "q1", v]) }
        for ok in ["Yes, ship it.", "line 1\nline 2", "a\tb", "na\u{EF}ve", " x ", "-", "--json", String(repeating: "a", count: 4000)] {
            XCTAssertTrue(text(ok) == nil, ok.debugDescription)
        }
        for bad in ["", " ", "\n\t ", "a\rb", "a\u{1}b", "a\u{7F}", "a\u{85}", "a\u{9F}", String(repeating: "a", count: 4001)] {
            XCTAssertEqual(text(bad), DchCtl.answerShape, bad.debugDescription)
        }
        func notify(_ v: String) -> String? { why224(["--json", "--answer", "q1", "yes", "--notify", v]) }
        for ok in ["api", "api-qa", String(repeating: "n", count: 64)] { XCTAssertTrue(notify(ok) == nil, ok) }
        for bad in ["", "-api", "a:b", "a b", String(repeating: "n", count: 65)] {
            XCTAssertEqual(notify(bad), DchCtl.notifyShape, bad.debugDescription)
        }
        XCTAssertEqual(why224(["--json", "--answer", "-x", ""]), DchCtl.qidShape, "the qid before the text")
        XCTAssertEqual(why224(["--json", "--answer", "q1", "", "--notify", "-a"]), DchCtl.answerShape, "the text before the notify")
        XCTAssertEqual(why224(["--json", "--since", "x", "--answer", "-x", "t"]), sinceAlone, "since alone before any value")
        XCTAssertEqual(why224(["--json", "--search", "a", "--scope", "all"]), badSearch, "the search value under --scope")
    }

    /// Below each flag's first dch it is unlisted, as that dch's serve words it, and an existing read still passes.
    func testNewFlagsFollowTheirFirstDch() {
        XCTAssertEqual(DchCtl.xraySinceMinDch, [1, 113, 0])
        XCTAssertEqual(DchCtl.xrayQuestionsMinDch, [1, 171, 0])
        XCTAssertEqual(DchCtl.xraySchedulesMinDch, [1, 187, 0])
        XCTAssertEqual(DchCtl.xrayAnswerMinDch, [1, 189, 0])
        let gates: [([String], String, [Int], [Int])] = [
            (["--json", "--since", "2h"], "--since", [1, 112, 99], [1, 113, 0]),
            (["--json", "--ref", "x", "--no-github"], "--no-github", [1, 112, 0], [1, 113, 0]),
            (["--questions", "--json"], "--questions", [1, 170, 9], [1, 171, 0]),
            (["--schedules", "--json"], "--schedules", [1, 186, 0], [1, 187, 0]),
            (["--json", "--follow", "--tasks", "--memory", "--schedules"], "--schedules", [1, 186, 0], [1, 188, 0]),
            (["--answer", "OQ-7", "yes", "--json"], "--answer", [1, 188, 0], [1, 189, 0]),
            (["--json", "--notify", "api", "--answer", "q1", "t"], "--notify", [1, 188, 0], [1, 189, 0]),
            (["--prompts", "--json", "--limit", "500"], "--prompts", [1, 222, 0], [1, 223, 0]),
            (["--recent", "--json"], "--recent", [1, 315, 0], [1, 316, 0]),   // #3334
        ]
        for (a, f, below, at) in gates {
            let tag = a.joined(separator: " ")
            XCTAssertEqual(DchCtl.refusal(["--xray", "api"] + a, create: true, xrayDch: below), "\(f) is not allowed with --xray", tag)
            XCTAssertEqual(DchCtl.refusal(["--xray", "api"] + a, create: true), "\(f) is not allowed with --xray", "no version: \(tag)")
            XCTAssertTrue(DchCtl.refusal(["--xray", "api"] + a, create: true, xrayDch: at) == nil, tag)
            for old in [["--json"], ["--tasks", "--json"], ["--json", "--follow", "--memory"]] {
                XCTAssertTrue(DchCtl.refusal(["--xray", "api"] + old, create: true, xrayDch: below) == nil, "\(old) at \(below)")
            }
        }
    }

    /// #2172 r2, dch serve's ctl_secret for --answer (serve.c:1611-1629, :1673-1680@v1.224.0): dch runs only `--answer <qid> -`
    /// with the text on stdin (dch.c:20943-20954). Red on r1, which ran the phone's argv as it came (stdin /dev/null): exit 2.
    func testAnswerTextGoesOnStdinAsServesCtlSecret() {
        let long = String(repeating: "a", count: 4000)
        let moved: [([String], [String], String)] = [
            (["--xray", "api", "--answer", "OQ-7", "Yes, ship it.", "--json"],   // the phone's, XrayLists.swift:405
             ["--xray", "api", "--answer", "OQ-7", "-", "--json"], "Yes, ship it.\n"),
            (["--xray", "api", "--json", "--notify", "api-qa", "--answer", "q1", "no"],
             ["--xray", "api", "--json", "--notify", "api-qa", "--answer", "q1", "-"], "no\n"),
            (["--xray", "api", "--answer", "OQ-7", "two\nlines", "--notify", "api", "--json"],
             ["--xray", "api", "--answer", "OQ-7", "-", "--notify", "api", "--json"], "two\nlines\n"),
            (["--xray", "api", "--json", "--answer", "OQ-7", "--json"], ["--xray", "api", "--json", "--answer", "OQ-7", "-"], "--json\n"),
            (["--xray", "api", "--answer", "q1", long, "--json"], ["--xray", "api", "--answer", "q1", "-", "--json"], long + "\n"),
        ]
        for (argv, run, text) in moved {
            let tag = argv.prefix(5).joined(separator: " ")
            XCTAssertTrue(DchCtl.refusal(argv, create: true, xrayDch: [1, 224, 0]) == nil, tag)
            let s = DchCtl.secret(argv)
            XCTAssertEqual(s.argv, run, tag)
            XCTAssertEqual(s.stdin, Data(text.utf8), tag)
        }
        XCTAssertEqual(DchCtl.secret(["--xray", "api", "--answer", "q1", long, "--json"]).stdin?.count, 4001, "4000 bytes whole, then the LF")
        // #2173: --search and --ref stay in argv only below dch 1.65.0 (and for an unknown dch); at it they move (the row below).
        let kept: [([String], [[Int]?])] = [
            (["--xray", "api", "--questions", "--json"], [nil, [1, 64, 0], [1, 224, 0]]),
            (["--xray", "api", "--search", "--answer", "--scope", "project", "--json"], [nil, [1, 64, 0]]),
            (["--xray", "api", "--json", "--ref", "x"], [nil, [1, 64, 0]]), (["--xray", "api", "--search", "ab", "--json"], [nil, [1, 64, 0]]),
            // the walk alone: a value spelled "--answer" is skipped
            (["--xray", "api", "--json", "--since", "--answer", "x", "y"], [nil, [1, 64, 0], [1, 224, 0]]),
            (["--send", "alpha", "--", "--answer", "q1", "t"], [nil, [1, 224, 0]]), (["--status", "alpha"], [nil, [1, 224, 0]]),
        ]
        for (argv, versions) in kept {
            for v in versions {
                let s = DchCtl.secret(argv, xrayDch: v)
                XCTAssertEqual(s.argv, argv, "\(argv.joined(separator: " ")) at \(String(describing: v))")
                XCTAssertTrue(s.stdin == nil, "\(argv.joined(separator: " ")) at \(String(describing: v))")
            }
        }
        let early = DchCtl.secret(["--xray", "api", "--search", "--answer", "--scope", "project", "--json"], xrayDch: [1, 224, 0])
        XCTAssertEqual(early.argv, ["--xray", "api", "--search", "-", "--scope", "project", "--json"], "the --search value spelled --answer")
        XCTAssertEqual(early.stdin, Data("--answer".utf8))
    }

    /// #2173, dch serve's ctl_secret for --search and --ref (serve.c:1611-1629, :1673-1700@v1.225.0): "-" in argv and the
    /// text's own bytes on stdin, no LF, once the host dch reads them there (dch.c:14663-14674@v1.65.0). Below 1.65.0 and for
    /// an unknown dch, argv as it came. Red on #2172's secret(), which kept both texts in argv with stdin nil.
    func testSearchAndRefTextGoOnStdinFromDch165() {
        XCTAssertEqual(DchCtl.xrayStdinMinDch, [1, 65, 0])
        let ref256 = String(repeating: "r", count: 256)
        let moved: [([String], [String], String)] = [
            (["--xray", "api", "--search", "ab cd", "--json"], ["--xray", "api", "--search", "-", "--json"], "ab cd"),
            (["--xray", "api", "--json", "--search", "h\u{E9}llo w\u{F6}rld"], ["--xray", "api", "--json", "--search", "-"], "h\u{E9}llo w\u{F6}rld"),
            (["--xray", "api", "--json", "--ref", "x"], ["--xray", "api", "--json", "--ref", "-"], "x"),
            (["--xray", "api", "--ref", "src/a.swift:12", "--scope", "project", "--full", "--json"],
             ["--xray", "api", "--ref", "-", "--scope", "project", "--full", "--json"], "src/a.swift:12"),
            (["--xray", "api", "--scope", "project", "--json", "--ref", ref256], ["--xray", "api", "--scope", "project", "--json", "--ref", "-"], ref256),
            (["--xray", "api", "--json", "--search", "--search"], ["--xray", "api", "--json", "--search", "-"], "--search"),
            (["--xray", "api", "--search", "--ref", "--json"], ["--xray", "api", "--search", "-", "--json"], "--ref"),
        ]
        for (argv, run, text) in moved {
            let tag = argv.joined(separator: " ")
            XCTAssertTrue(DchCtl.refusal(argv, create: true, xrayDch: [1, 224, 0]) == nil, tag)
            for v in [[1, 65, 0], [1, 224, 0], [2, 0, 0]] {
                let s = DchCtl.secret(argv, xrayDch: v)
                XCTAssertEqual(s.argv, run, "\(tag) at \(v)")
                XCTAssertEqual(s.stdin, Data(text.utf8), "\(tag) at \(v): the bytes, no LF")
            }
            for v in [nil, [1, 64, 0], [1, 64, 9], [0, 99, 0]] as [[Int]?] {
                let s = DchCtl.secret(argv, xrayDch: v)
                XCTAssertEqual(s.argv, argv, "\(tag) at \(String(describing: v))")
                XCTAssertTrue(s.stdin == nil, "\(tag) at \(String(describing: v))")
            }
        }
        XCTAssertEqual(DchCtl.secret(["--xray", "api", "--json", "--ref", ref256], xrayDch: [1, 65, 0]).stdin?.count, 256)
        // A value spelled --search or --ref (of --since, --limit, --notify) is stepped over; the walk alone, no refusal.
        for argv in [["--xray", "api", "--json", "--since", "--search", "x"], ["--xray", "api", "--json", "--limit", "--ref", "y"],
                     ["--xray", "api", "--notify", "--search", "--json"]] {
            let s = DchCtl.secret(argv, xrayDch: [1, 224, 0])
            XCTAssertEqual(s.argv, argv, argv.joined(separator: " "))
            XCTAssertTrue(s.stdin == nil, argv.joined(separator: " "))
        }
        // --answer is as #2172 left it at every version: "-" and its text plus the LF.
        let answer = ["--xray", "api", "--answer", "OQ-7", "yes", "--json"]
        for v in [nil, [1, 64, 0], [1, 224, 0]] as [[Int]?] {
            XCTAssertEqual(DchCtl.secret(answer, xrayDch: v).argv, ["--xray", "api", "--answer", "OQ-7", "-", "--json"])
            XCTAssertEqual(DchCtl.secret(answer, xrayDch: v).stdin, Data("yes\n".utf8))
        }
    }

    /// #2171: dch 1.225.0 words the exclusion with all twelve flags; below it and unknown keep the old words. Red on a gate
    /// that always returns the old text (the [1,225,0] rows) or the new one (the [1,224,0] and nil rows).
    func testExclusionWordsFollowTheHostDch() {
        let full = "--ref, --search, --tasks, --memory, --questions, --follow, --chapter, --clear, --prompts, --refs, --schedules and --since exclude each other"
        XCTAssertEqual(DchCtl.xrayExclusionMinDch, [1, 225, 0])
        let pairs: [[String]] = [["--search", "ab", "--ref", "x"], ["--prompts", "--questions"]]
        for p in pairs {
            let argv = ["--xray", "api", "--json"] + p
            for v in [[1, 225, 0], [1, 225, 1], [2, 0, 0]] {
                XCTAssertEqual(DchCtl.refusal(argv, create: true, xrayDch: v), full, "\(v) \(p)")
            }
            let old: [[Int]?] = p.first == "--prompts" ? [[1, 224, 0], [1, 224, 99]] : [[1, 224, 0], [1, 224, 99], nil]   // nil lists no --prompts
            for v in old {
                XCTAssertEqual(DchCtl.refusal(argv, create: true, xrayDch: v), exclusion, "\(String(describing: v)) \(p)")
            }
        }
    }

    func testExclusionPairWithPromptsIsUnlistedForAnUnknownDch() {
        XCTAssertEqual(DchCtl.refusal(["--xray", "api", "--json", "--prompts", "--questions"], create: true, xrayDch: nil), "--prompts is not allowed with --xray")
    }
}

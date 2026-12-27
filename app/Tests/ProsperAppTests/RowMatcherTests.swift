import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3023: which processes a typed text finds.
final class RowMatcherTests: XCTestCase {
    private func search(_ text: String, _ modes: RowSearch.Mode...) -> RowSearch {
        var search = RowSearch(text: text)
        modes.forEach { search.toggle($0) }
        return search
    }
    /// The pids found; nil: nothing is hidden.
    private func found(_ search: RowSearch, _ rows: [ProcessRow]) -> [Int32]? {
        var finder = RowFinder()
        return finder.find(search, in: rows).fitting?.map(\.pid).sorted()
    }

    private let rows = [
        fakeProcess(1, name: "launchd", path: "/sbin/launchd", user: "root"),
        fakeProcess(12, name: "Café Helper", path: "/Applications/Cafe\u{301}.app/Contents/MacOS/Helper"),
        fakeProcess(123, name: "node12", path: "/opt/tools/bin/node", user: "guest"),
        fakeProcess(77, name: "nameless", user: nil),
    ]

    func testAnEmptyTextIsNoSearch() {
        for text in ["", " ", "\t \n"] {
            for modes in [[], [RowSearch.Mode.exclude], [.regex, .exclude], [.fuzzy]] {
                var s = RowSearch(text: text)
                modes.forEach { s.toggle($0) }
                XCTAssertFalse(s.isOn)
                XCTAssertTrue(found(s, rows) == nil, "\(modes)")
                XCTAssertTrue(RowMatcher(s).problem == nil)
            }
        }
    }

    func testNamePathAndUserAreLookedAt() {
        XCTAssertEqual(found(search("launch"), rows), [1])
        XCTAssertEqual(found(search("/opt/tools"), rows), [123], "path")
        XCTAssertEqual(found(search("GUEST"), rows), [123], "user")
        XCTAssertEqual(found(search("501"), rows), [77], "a user without a name, as the table shows it")
        XCTAssertEqual(found(search("  helper "), rows), [12], "blanks around the text")
        XCTAssertEqual(found(search("nothing like it"), rows), [])
    }

    func testEveryScriptWithoutAccentsAndCaseUnlessMatchCase() {
        for (name, typed) in [("Café", "cafe"), ("Cafe\u{301}", "CAFÉ"), ("Наблюдател", "НАБЛЮД"), ("Ελλάδα", "ελλαδα"), ("Ｆｕｌｌ", "full"),
                              ("Straße", "straße"), ("日本語", "本"), ("한국어", "한국"), ("עברית", "ברי"), ("عربي", "عرب"), ("हिन्दी", "हिन्दी"), ("🚀 up", "🚀")] {
            XCTAssertEqual(found(search(typed), [fakeProcess(9, name: name)]), [9], "\(typed) in \(name)")
        }
        XCTAssertEqual(found(search("café", .matchCase), rows), [])
        XCTAssertEqual(found(search("Cafe", .matchCase), rows), [], "accents count too")
        XCTAssertEqual(found(search("Café", .matchCase), rows), [12])
        XCTAssertEqual(found(search("Café.app", .matchCase), rows), [12], "a path with the accent as its own character")
    }

    func testPIDLooksAtTheNumberOnlyAndAPlainNumberAlsoFitsOne() {
        XCTAssertEqual(found(search("pid:12"), rows), [12], "not node12, not 123")
        XCTAssertEqual(found(search("PID: 123 "), rows), [123])
        XCTAssertEqual(found(search("pid:12", .regex), rows), [12])
        XCTAssertEqual(found(search("pid:12", .exclude), rows), [1, 77, 123])
        XCTAssertEqual(found(search("pid:99999999999999999999"), rows), [], "a number no process can have")
        XCTAssertEqual(found(search("12"), rows), [12, 123], "pid 12 and the name node12")
        XCTAssertEqual(found(search("99999999999999999999"), rows), [])
        for text in ["pid:", "pid:node", "pid:-1"] {
            var finder = RowFinder()
            XCTAssertEqual(finder.find(search(text), in: rows), RowsFound(problem: .noNumber), text)
        }
    }

    func testABrokenPatternHidesNothingAndSaysSo() {
        for s in [search("(", .regex), search("[a", .regex, .exclude), search("*", .regex, .matchCase)] {
            var finder = RowFinder()
            XCTAssertEqual(finder.find(s, in: rows), RowsFound(fitting: nil, problem: .broken), s.text)
        }
        XCTAssertEqual(found(search("("), rows), [], "without the mode it is a text like another")
    }

    func testRegularExpressions() {
        XCTAssertEqual(found(search("^node\\d+$", .regex), rows), [123])
        XCTAssertEqual(found(search("^NODE\\D+$", .regex), rows), [], "\\D stays \\D when case is ignored")
        XCTAssertEqual(found(search("^CAFE ", .regex), rows), [12])
        XCTAssertEqual(found(search("^café ", .regex), rows), [12])
        XCTAssertEqual(found(search("^cafe", .regex, .matchCase), rows), [])
        XCTAssertEqual(found(search("^(root|guest)$", .regex), rows), [1, 123], "each text by itself")
    }

    func testFuzzyAndExclude() {
        XCTAssertEqual(found(search("cfhp", .fuzzy), rows), [12])
        XCTAssertEqual(found(search("lnd", .fuzzy), rows), [1])
        XCTAssertEqual(found(search("sbinlaunchd", .fuzzy), rows), [], "each folder of a path by itself")
        XCTAssertEqual(found(search("Lnd", .fuzzy, .matchCase), rows), [])
        XCTAssertEqual(found(search("launch", .exclude), rows), [12, 77, 123])
        var s = search("x", .regex)
        s.toggle(.fuzzy)
        XCTAssertEqual(s.modes, [.fuzzy], "two ways to read a text: one at a time")
        s.toggle(.regex)
        XCTAssertEqual(s.modes, [.regex])
        s.toggle(.regex)
        XCTAssertEqual(s.modes, [])
    }

    // MARK: reading after reading

    func testAProcessIsFoldedAndAskedOnce() {
        var finder = RowFinder()
        XCTAssertEqual(finder.find(search("node"), in: rows).fitting?.count, 1)
        XCTAssertEqual(finder.folded, 4)
        for _ in 1...3 { XCTAssertEqual(finder.find(search("node"), in: rows).fitting?.count, 1) }
        XCTAssertEqual(finder.folded, 4)
        XCTAssertEqual(finder.asked, 4)
        XCTAssertEqual(finder.find(search("launch"), in: rows).fitting?.map(\.pid), [1])
        XCTAssertEqual(finder.folded, 4, "another text, the same folded names")
        XCTAssertEqual(finder.asked, 8)
        let renamed = Array(rows.dropFirst()) + [fakeProcess(1, name: "other")]
        XCTAssertEqual(finder.find(search("launch"), in: renamed).fitting, [], "it started another program in its place")
        XCTAssertEqual(finder.folded, 5)
        XCTAssertEqual(finder.find(search("launch"), in: []).fitting, [])
        XCTAssertEqual(finder.find(search("launch"), in: rows).fitting?.count, 1)
        XCTAssertEqual(finder.folded, 9, "ended processes are forgotten")
    }

    func testAPatternThatTakesForEverIsEndedAndNotTriedAgain() {
        let trap = [fakeProcess(5, name: String(repeating: "a", count: 60) + "!")]
        var finder = RowFinder()
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        XCTAssertEqual(finder.find(search("(a+)+$", .regex), in: trap + rows, limit: 20_000_000), RowsFound(problem: .slow))
        let spent = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
        print("SEARCH slow pattern ended after \(spent) ms, limit 20 ms")
        XCTAssertLessThan(spent, 2_000)
        let asked = finder.asked
        XCTAssertEqual(finder.find(search("(a+)+$", .regex), in: trap + rows), RowsFound(problem: .slow))
        XCTAssertEqual(finder.asked, asked, "the next refresh does not pay again")
        XCTAssertEqual(finder.find(search("a+!$", .regex), in: trap + rows).fitting?.map(\.pid), [5], "another pattern works")
    }

    func testThirteenHundredRowsPrintTheirSearchTime() {
        let rows = (1...1_300).map {
            fakeProcess(Int32($0), name: "process é \($0 % 97)", path: "/Applications/Example \($0 % 40).app/Contents/MacOS/process \($0)")
        }
        for s in [search("process 9"), search("^process.*9$", .regex), search("prc9", .fuzzy)] {
            var finder = RowFinder()
            func time(_ what: String) {
                let start = DispatchTime.now().uptimeNanoseconds
                XCTAssertGreaterThan(finder.find(s, in: rows).fitting?.count ?? 0, 0)
                print("SEARCH 1300 rows, \(s.modes.first?.rawValue ?? "text"), \(what): \(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) ms")
            }
            time("first")
            time("refresh")
        }
    }
}

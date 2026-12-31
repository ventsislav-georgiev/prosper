import XCTest
@testable import StatsCore

/// #3442: the rules of the notices, and the files of the launchd folders. The folders here are the row's own.
final class NoticeRulesTests: XCTestCase {
    private func rules(_ all: String...) -> NoticeRules { NoticeRules(stored: all) }
    private func fits(_ pattern: String, _ text: String) -> Bool { NoticePattern(pattern).fits(text) }

    func testThePatternCoversTheWholeText() {
        XCTAssertTrue(fits("note", "note"))
        XCTAssertFalse(fits("note", "notes"))
        XCTAssertFalse(fits("note", "a note"))
        XCTAssertFalse(fits("notes", "note"))
        XCTAssertTrue(fits("note*", "notes"))
        XCTAssertTrue(fits("*note*", "a note of"))
        XCTAssertTrue(fits("", ""))
        XCTAssertFalse(fits("", "a"))
    }

    func testStarsAndQuestionMarks() {
        XCTAssertTrue(fits("*", ""))
        XCTAssertTrue(fits("g?t", "git"))
        XCTAssertFalse(fits("g?t", "gt"), "exactly one")
        XCTAssertFalse(fits("g?t", "giit"))
        XCTAssertTrue(fits("a*b*c", "a__b__b__c"))
        XCTAssertFalse(fits("a*b*c", "a__c__b"))
        XCTAssertTrue(fits("**a", "bca"))
        XCTAssertTrue(fits("?*?", "ab"))
        XCTAssertFalse(fits("?*?", "a"))
        XCTAssertTrue(fits("[a]*", "[A]b"), "no other character means anything")
    }

    func testCaseAndCharactersOfOtherLanguages() {
        XCTAssertTrue(fits("SAFARI", "Safari"))
        XCTAssertTrue(fits("*É", "caf\u{65}\u{301}"), "both ways to write an accent")
        XCTAssertTrue(fits("a?b", "a\u{1F469}\u{200D}\u{1F4BB}b"), "one character as a person sees it")
        XCTAssertFalse(fits("é", "e"))
    }

    /// More than one word of bits: the places go over from one to the next.
    func testLongPatterns() {
        for length in [63, 64, 65, 127, 128, 129, 1_024] {
            let text = String((0..<length).map { "abcdefg"[$0 % 7] })
            XCTAssertTrue(fits(text, text), "\(length)")
            XCTAssertFalse(fits(text, text + "a"), "\(length)")
            XCTAssertFalse(fits(text, String(text.dropLast())), "\(length)")
            XCTAssertTrue(fits("*" + text, "abc" + text), "\(length)")
            XCTAssertTrue(fits(text + "*", text + "abc"), "\(length)")
        }
    }

    func testTheFirstThatFitsDecides() {
        let all = rules("-git*", "+*", "-*")
        XCTAssertEqual(all.deciding(name: "git-lfs", path: nil), 0)
        XCTAssertFalse(all.allows(name: "git-lfs", path: nil))
        XCTAssertEqual(all.deciding(name: "tool", path: nil), 1)
        XCTAssertTrue(all.allows(name: "tool", path: nil))
    }

    func testNoRuleThatFitsIsNoNotice() {
        XCTAssertFalse(rules("+git").allows(name: "tool", path: "/opt/tool"))
        XCTAssertFalse(rules().allows(name: "tool", path: nil), "an empty list")
        XCTAssertTrue(NoticeRules.usual.allows(name: "tool", path: nil), "at first everything")
    }

    func testAPatternWithASlashIsComparedWithThePath() {
        let all = rules("-/usr/bin/*", "+*")
        XCTAssertFalse(all.allows(name: "git", path: "/usr/bin/git"))
        XCTAssertTrue(all.allows(name: "git", path: "/opt/bin/git"))
        XCTAssertTrue(all.allows(name: "git", path: nil), "a path that is not known fits no path")
        XCTAssertFalse(rules("+git").allows(name: "other", path: "git"), "without a slash it is the name")
    }

    func testAddChangeMoveRemove() {
        var all = NoticeRules.usual
        XCTAssertTrue(all.add(NoticeRule(false, "  git* ")) == nil)
        XCTAssertEqual(all.stored, ["-git*", "+*"], "at the top, else it would never decide")
        XCTAssertTrue(all.add(NoticeRule(true, "GIT*")) == nil)
        XCTAssertEqual(all.stored, ["+GIT*", "+*"], "the same pattern: changed where it is")
        XCTAssertTrue(all.change(1, to: NoticeRule(false, "b")) == nil)
        all.add(NoticeRule(true, "c"))
        XCTAssertEqual(all.stored, ["+c", "+GIT*", "-b"])
        all.move(0, to: 2)
        XCTAssertEqual(all.stored, ["+GIT*", "-b", "+c"])
        XCTAssertFalse(all.allows(name: "b", path: nil), "the patterns move with their rules")
        XCTAssertTrue(all.allows(name: "c", path: nil))
        all.move(2, to: 0)
        all.move(0, to: 3)
        all.move(-1, to: 0)
        XCTAssertEqual(all.stored, ["+c", "+GIT*", "-b"], "a place that is not there moves nothing")
        all.remove(1)
        all.remove(7)
        XCTAssertEqual(all.stored, ["+c", "-b"])
        XCTAssertFalse(all.allows(name: "git", path: nil))
    }

    func testTheLimits() {
        var all = NoticeRules([])
        XCTAssertEqual(all.add(NoticeRule(true, " ")), .empty)
        XCTAssertEqual(all.add(NoticeRule(true, String(repeating: "a", count: 1_025))), .tooLong)
        XCTAssertEqual(all.add(NoticeRule(true, String(repeating: "é", count: 513))), .tooLong, "bytes")
        for number in 0..<200 { XCTAssertTrue(all.add(NoticeRule(true, "p\(number)")) == nil) }
        XCTAssertEqual(all.add(NoticeRule(true, "one more")), .tooMany)
        XCTAssertTrue(all.add(NoticeRule(false, "p7")) == nil, "a change needs no room")
        XCTAssertEqual(all.rules.count, 200)
        XCTAssertEqual(NoticeRules(stored: (0..<300).map { "+p\($0)" }).rules.count, 200)
    }

    func testWhatWasKept() {
        XCTAssertEqual(NoticeRules(stored: nil), .usual)
        XCTAssertEqual(NoticeRules(stored: 7), .usual)
        XCTAssertEqual(NoticeRules(stored: [String]()).rules, [], "the person removed them all")
        XCTAssertEqual(NoticeRules(stored: ["+a", 7, "b", "", "+", "--b"] as [Any]).stored, ["+a", "--b"])
    }

    /// Printed for the report. The bound is loose: it only tells a search that goes back and forth from one that does not.
    func testWhatTwoHundredRulesTake() {
        let all = NoticeRules((0..<200).map { NoticeRule(false, $0 % 2 == 0 ? "*tool-\($0)*" : "/opt/example/\($0)/*") })
        let clock = ContinuousClock()
        let usual = clock.measure { for number in 0..<1_000 { XCTAssertFalse(all.allows(name: "a program \(number)", path: "/usr/local/bin/a program \(number)")) } }
        print("NOTICE RULES: 200 rules, 1,000 names: \(usual)")
        let bad = NoticePattern(String(repeating: "*a", count: 500) + "b"), long = String(repeating: "a", count: 4_096)
        let worst = clock.measure { XCTAssertFalse(bad.fits(long)) }
        print("NOTICE RULES: 500 stars, 4,096 characters: \(worst)")
        XCTAssertLessThan(worst, .seconds(20))
    }

    // MARK: the files

    private func write(_ list: [String: Any], _ path: String) throws {
        try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
    }

    func testOnlyLabelsAndNamesAndOnlyNewFilesAreRead() throws {
        let home = tempDir().path, agents = home + "/agents", daemons = home + "/daemons"
        let folders = [LaunchFolder(agents, .own), LaunchFolder(daemons, .daemons)]
        XCTAssertEqual(LaunchFolderFiles.read(folders, known: [agents + "/a.plist": "a"]), LaunchFolderFiles(), "a folder that is not there has none")
        XCTAssertEqual(LaunchFolderFiles.places(folders), [home, home], "then the one above it is watched")
        try FileManager.default.createDirectory(atPath: agents, withIntermediateDirectories: true)
        try write(["Label": "com.example.a", "ProgramArguments": ["/opt/example/a", "secret"]], agents + "/a.plist")
        try Data("no list".utf8).write(to: URL(fileURLWithPath: agents + "/broken.plist"))
        try Data().write(to: URL(fileURLWithPath: agents + "/readme.txt"))
        try Data().write(to: URL(fileURLWithPath: agents + "/.hidden.plist"))
        var found = LaunchFolderFiles.read(folders, known: [:])
        XCTAssertEqual(found.files, [agents + "/a.plist": "com.example.a", agents + "/broken.plist": "broken"])
        XCTAssertEqual(found.programs, [agents + "/a.plist": "/opt/example/a"])
        XCTAssertEqual(LaunchFolderFiles.places(folders), [agents, home])
        found = LaunchFolderFiles.read(folders, known: [agents + "/a.plist": "as before"])
        XCTAssertEqual(found.files[agents + "/a.plist"], "as before", "not opened again")
        XCTAssertEqual(found.programs, [:])
    }

    func testAFolderThatCannotBeReadKeepsWhatIsKnown() throws {
        let folder = tempDir().path + "/agents"
        try Data().write(to: URL(fileURLWithPath: folder))         // there, and not a folder
        XCTAssertEqual(LaunchFolderFiles.read([LaunchFolder(folder, .own)], known: [folder + "/a.plist": "a", "/other/b.plist": "b"]).files, [folder + "/a.plist": "a"])
    }

    func testOnlyTheFoldersThatOthersCanWrite() {
        XCTAssertEqual(LaunchFolderFiles.folders(home: "/Users/example").map(\.path),
                       ["/Users/example/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"])
    }
}

private extension String {
    subscript(place: Int) -> Character { self[index(startIndex, offsetBy: place)] }
}

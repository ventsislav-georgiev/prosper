import XCTest
@testable import ProsperApp
@testable import ProtectedPrograms
@testable import StatsCore

/// #3372: the values of the picker.
final class ProcessLabProgramTests: XCTestCase {
    private func refusal(_ seen: ProcessLabSeen, _ flags: UInt32?) -> ProcessLabRefusal? {
        .of(seen, me: 9_999, user: 501, home: "/Applications/Example.app/") { flags.map { .known(ProcessSigning(flags: $0, team: nil)) } ?? .unknown }
    }

    func testTheReasonComesFromTheRunningProgram() {
        XCTAssertEqual(refusal(labSeen(7), LabMac.hardened), .hardened)
        XCTAssertTrue(refusal(labSeen(7), LabMac.debuggable) == nil, "a build that lets itself be debugged")
        XCTAssertTrue(refusal(labSeen(7), LabMac.plain) == nil)
        XCTAssertEqual(refusal(labSeen(7), LabMac.apple), .apple)
        XCTAssertEqual(refusal(labSeen(7), nil), .unreadable)
        XCTAssertEqual(refusal(labSeen(7, path: nil), LabMac.plain), .unreadable)
        XCTAssertEqual(refusal(labSeen(1), LabMac.plain), .system)
        XCTAssertEqual(refusal(labSeen(9_999), LabMac.plain), .prosper)
        XCTAssertEqual(refusal(labSeen(7, path: "/Applications/Example.app/Contents/MacOS/helper"), LabMac.plain), .prosper)
        var asked = 0
        XCTAssertEqual(ProcessLabRefusal.of(labSeen(7, user: 0), me: 1, user: 501, home: nil) { asked += 1; return .unknown }, .otherUser)
        XCTAssertEqual(asked, 0)
    }

    func testTheVerdictIsTheOneThereIs() {
        XCTAssertEqual(ProcessLabRefusal.of(.never(.listed(.passwords))), .protected)
        XCTAssertEqual(ProcessLabRefusal.of(.never(.listed(.agentMaker))), .protected)
        XCTAssertEqual(ProcessLabRefusal.of(.never(.listed(.prosper))), .prosper)
        XCTAssertEqual(ProcessLabRefusal.of(.never(.listed(.system))), .apple)
        XCTAssertEqual(ProcessLabRefusal.of(.never(.otherUser)), .otherUser)
        XCTAssertEqual(ProcessLabRefusal.of(nil as ProgramVerdict?), .unreadable)
        // Its parts were not looked at, so these say nothing yet.
        for verdict in [ProgramVerdict.never(.unreadable), .never(.changedCopy), .ask(lines: [.noMaker], ownBuildBox: true)] {
            XCTAssertTrue(ProcessLabRefusal.of(verdict) == nil, "\(verdict)")
        }
    }

    /// Plain words, and never a way around macOS.
    func testNoReasonAdvisesAnything() {
        for one in ProcessLabRefusal.allCases {
            XCTAssertFalse(one.words.isEmpty)
            for word in ["SIP", "System Integrity", "disable", "turn off", "sign", "codesign", "Terminal"] {
                XCTAssertFalse(one.words.localizedCaseInsensitiveContains(word), "\(one.words): \(word)")
            }
        }
        XCTAssertTrue(ProcessLabRow(labFound(7, "tool", .hardened), appName: nil, isNew: false).line.hasPrefix("Hardened: macOS does not allow it for this program"))
    }

    private func order(_ rows: [ProcessLabRow], _ search: String = "", _ recents: [ProcessLabRecent] = []) -> [Int32] {
        ProcessLabRow.arranged(rows, search: ProcessLabSearch(search), recents: recents).map(\.id.pid)
    }
    private func row(_ found: ProcessLabFound, app: String? = nil) -> ProcessLabRow { ProcessLabRow(found, appName: app, isNew: false) }

    func testTheOrder() {
        let rows = [row(labFound(1_001, "zeta", path: "/opt/zeta")), row(labFound(1_002, "alpha", path: "/opt/alpha")), row(labFound(1_003, "Beta", path: "/opt/beta"), app: "Beta"),
                    row(labFound(1_004, "aaa", path: "/opt/aaa", .hardened), app: "Aaa"), row(labFound(1_005, "omega", path: "/opt/omega")), row(labFound(1_006, "alpha", path: "/opt/alpha"))]
        XCTAssertEqual(order(rows), [1_003, 1_002, 1_006, 1_005, 1_001, 1_004])
        let recents = [ProcessLabRecent(path: "/opt/zeta", bundleID: nil), ProcessLabRecent(path: "/opt/omega", bundleID: nil), ProcessLabRecent(path: "/opt/aaa", bundleID: nil)]
        XCTAssertEqual(order(rows, "", recents), [1_001, 1_005, 1_003, 1_002, 1_006, 1_004], "opened here last, and a refused one is still at the end")
        var ended = rows
        ended[0].hasEnded = true
        XCTAssertEqual(order(ended), [1_003, 1_002, 1_006, 1_005, 1_001, 1_004], "it keeps its place")
    }

    func testTheSearch() {
        let rows = [row(labFound(412, "Shop", path: "/Applications/Caf\u{E9}.app/Contents/MacOS/Shop", bundleID: "com.example.shop"), app: "My Shop"),
                    row(labFound(7, "tool", path: "/opt/v412/tool")), row(labFound(9, "other", path: nil))]
        for typed in ["shop", "MY SHOP", "example.SHOP", "cafe.app", "  shop "] { XCTAssertEqual(order(rows, typed), [412], typed) }
        XCTAssertEqual(Set(order(rows, "412")), [412, 7])
        XCTAssertEqual(order(rows, "9"), [9])
        XCTAssertEqual(order(rows, "12"), [7], "the beginning of a pid, not its middle")
        XCTAssertEqual(order(rows, "pid 9"), [])
        XCTAssertEqual(order(rows, " ").count, 3)
        XCTAssertEqual(order(rows, String(repeating: "9", count: 400)), [])
    }

    func testTheTextsOfAProgramAreCleaned() throws {
        let one = row(labFound(7, "a\u{202E}b\nc", path: "/opt/x\u{7}y\u{2028}z", bundleID: "com.\u{200F}example"))
        for text in [one.name, one.line, one.spoken] + one.copied { XCTAssertEqual(text, ProcessText.shown(text)) }
        for line in one.hint.components(separatedBy: "\n") { XCTAssertEqual(line, ProcessText.shown(line)) }
        XCTAssertEqual(try XCTUnwrap(one.choice).path, "/opt/x\u{7}y\u{2028}z", "handed over as it is")
        XCTAssertEqual(row(labFound(7, "\n")).name, "Without a name")
    }

    func testARowSaysItsMarksInWords() {
        let one = ProcessLabRow(labFound(7, "Shop", start: 200, intel: true), appName: nil, isNew: true)
        XCTAssertEqual(one.marks, ["New", "Intel"])
        XCTAssertEqual(one.spoken, "Shop, New, Intel, pid 7 \u{B7} /opt/example/tool")
    }

    func testTenAreKeptTheLastOneFirst() {
        var all: [ProcessLabRecent] = []
        for n in 0..<14 { all = ProcessLabRecent.adding(ProcessLabChoice(id: labID(7), path: "/opt/\(n)/tool", bundleID: nil, name: "tool"), to: all) }
        XCTAssertEqual(all.map(\.path), (4..<14).reversed().map { "/opt/\($0)/tool" })
        all = ProcessLabRecent.adding(ProcessLabChoice(id: labID(7), path: "/opt/9/tool", bundleID: "com.example.tool", name: "tool"), to: all)
        XCTAssertEqual(all.count, 10)
        XCTAssertEqual(all.first, ProcessLabRecent(path: "/opt/9/tool", bundleID: "com.example.tool"))
        // Moved, it is the same one; another program of the same app is not.
        XCTAssertTrue(all.first?.isOf(labFound(8, path: "/Users/example/tool", bundleID: "com.example.tool")) == true)
        XCTAssertTrue(all.first?.isOf(labFound(8, path: "/opt/9/helper", bundleID: "com.example.tool")) == false)
    }

    func testTheStoreTakesDamagedValues() {
        let defaults = scratchDefaults("3372"), store = ProcessLabRecents(in: defaults, key: "lab")
        XCTAssertEqual(store.load(), [])
        let two = [ProcessLabRecent(path: "/opt/a", bundleID: "com.example.a"), ProcessLabRecent(path: "/opt/b", bundleID: nil)]
        store.save(two)
        XCTAssertEqual(store.load(), two)
        defaults.set([5, ["path": 5], ["path": ""], ["path": "/opt/c", "bundleID": 7]] as [Any], forKey: "lab")
        XCTAssertEqual(store.load(), [ProcessLabRecent(path: "/opt/c", bundleID: nil)])
        defaults.set((0..<40).map { ["path": "/opt/\($0)"] }, forKey: "lab")
        XCTAssertEqual(store.load().count, 10)
        defaults.set("x", forKey: "lab")
        XCTAssertEqual(store.load(), [])
    }
}

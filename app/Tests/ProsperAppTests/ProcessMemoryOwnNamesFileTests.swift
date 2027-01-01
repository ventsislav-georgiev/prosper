import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3427: own names in a saved list. Made-up names only.
final class ProcessMemoryOwnNamesFileTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private typealias Rig = OwnNamesRig

    private let rows = [KeptContent(name: "Money", data: KeptData(place: .address(0x1000), kind: .uint64))]

    private func list() throws -> KeptList {
        var list = KeptList()
        try list.add(rows)
        return list
    }

    private func text(_ file: KeptFile) throws -> String { String(decoding: try file.written(), as: UTF8.self) }

    private func file(_ names: String) throws -> KeptFile {
        try KeptFile(reading: Array(#"{"format": "Process Lab list", "version": 1, "rows": [], "names": \#(names)}"#.utf8))
    }

    private func sample(_ rig: Rig) throws -> OwnNames {
        var names = rig.names()
        try names.add("playerHealth", at: "program+8010", note: "first\nsecond", color: .red, with: rig)
        try names.add("my ammo", at: "[playerHealth]+10", with: rig)
        try names.add("heap", at: "5000", with: rig)
        try names.add("foo", at: "[libfoo.dylib+8000]", with: rig)
        return names
    }

    private var rig: Rig {
        var rig = Rig()
        rig.memory = [Rig.program + 0x8010: .value(0x5000), Rig.foo + 0x8000: .value(0x6000)]
        return rig
    }

    func testThereAndBack() throws {
        let rig = rig, names = try sample(rig), kept = KeptFile(try list(), names: names)
        let written = try text(kept)
        XCTAssertTrue(written.contains("""
              "names": [
                {
                  "build": "\(Rig.build.uuidString)",
                  "color": "red",
                  "name": "playerHealth",
                  "note": "first\\nsecond",
                  "place": "program+8010"
                },
                {
                  "name": "my ammo",
                  "text": "[playerHealth]+10"
                },
                {
                  "builds": ["\(Rig.fooBuild.uuidString)"],
                  "name": "foo",
                  "text": "[libfoo.dylib+8000]"
                }
              ],
            """), written)
        XCTAssertFalse(written.contains("heap"))
        XCTAssertTrue(written.contains("\"version\": 1"))
        let back = try KeptFile(reading: Array(written.utf8))
        XCTAssertEqual(back.frame.names.left, [])
        XCTAssertEqual(try back.written(), Array(written.utf8))
        var own = rig.names()
        try own.open(back.frame.names)
        own.workOut(with: rig)
        XCTAssertEqual(["playerHealth", "my ammo", "foo"].map { own.id(of: $0).flatMap { own.mayBeWritten($0) } }, [Rig.program + 0x8010, 0x5010, 0x6000])
        XCTAssertEqual(own.undoAct?.kind, .open)
        // A list whose names nobody opened keeps them.
        var opened = KeptList()
        try opened.open(back)
        XCTAssertEqual(try KeptFile(opened).written(), Array(written.utf8))
    }

    /// #3504
    func testANoteWithoutANameThereAndBack() throws {
        let rig = rig
        var names = rig.names()
        let note = try names.add("", at: Rig.program + 0x8020, note: "pays\nthe coins")
        try names.add("hp", at: Rig.program + 0x8010, note: "")
        try names.add(" ", at: "[hp]+10", note: "worked out", with: rig)
        try names.add("", at: 0x5000, note: "only now")
        XCTAssertEqual(names[note]?.name, "")
        let written = try text(KeptFile(try list(), names: names))
        XCTAssertTrue(written.contains("""
                {
                  "build": "\(Rig.build.uuidString)",
                  "note": "pays\\nthe coins",
                  "place": "program+8020"
                }
            """), written)
        XCTAssertEqual(written.components(separatedBy: "\"note\"").count, 3, "that of this run is not in it")
        XCTAssertFalse(written.contains("\"name\": \"\""), "the reader of before finds an entry without a name, which it keeps")
        XCTAssertTrue(written.contains("\"version\": 1"))
        let back = try KeptFile(reading: Array(written.utf8))
        XCTAssertEqual(back.frame.names.left, [])
        XCTAssertEqual(back.frame.names.names.map(\.name), ["", "hp", ""])
        XCTAssertEqual(back.frame.names.names.map(\.note), ["pays\nthe coins", "", "worked out"])
        XCTAssertEqual(try back.written(), Array(written.utf8))
        // Neither a name nor a note: nothing.
        let none = try file(#"[{"place": "program+10", "build": "\#(Rig.build.uuidString)"}, {"note": " ", "place": "program+10", "build": "\#(Rig.build.uuidString)"}, {"name": "", "note": "x", "place": "program+10", "build": "\#(Rig.build.uuidString)"}]"#)
        XCTAssertEqual(none.frame.names.left.map(\.reason), [.missing(.name), .missing(.name), .refused(.empty)])
    }

    /// #3504: a list written before there were such notes.
    func testAListOfBeforeIsReadAndWrittenAsItWas() throws {
        let old = #"[{"build": "\#(Rig.build.uuidString)", "color": "red", "name": "hp", "note": "first\nsecond", "place": "program+8010"}, {"name": "ammo", "text": "[hp]+10"}]"#
        let read = try file(old), written = try text(read)
        XCTAssertEqual(read.frame.names.left, [])
        XCTAssertEqual(read.frame.names.names.map(\.name), ["hp", "ammo"])
        XCTAssertEqual(read.frame.names.names.first?.note, "first\nsecond")
        XCTAssertEqual(try KeptFile(reading: Array(written.utf8)).frame.names, read.frame.names)
    }

    /// #3504
    func testNotesWithoutANameMerge() throws {
        let rig = rig
        func part(_ notes: [(String, UInt64)]) throws -> OwnNamesPart {
            var names = rig.names()
            for (note, at) in notes { try names.add("", at: at, note: note) }
            return OwnNamesPart(names)
        }
        var mine = rig.names()
        try mine.open(try part([("a", Rig.program + 0x10), ("b", Rig.program + 0x20)]))
        let plan = try mine.merged(with: try part([("a", Rig.program + 0x10), ("other words", Rig.program + 0x20), ("a", Rig.program + 0x30)]))
        XCTAssertEqual([plan.sameCount, plan.addedCount, plan.otherCount], [1, 2, 0])
        try mine.merge(plan, .both)
        XCTAssertEqual(mine.ids.compactMap { mine[$0]?.note }, ["a", "b", "other words", "a"], "no words are lost")
        XCTAssertEqual(mine.ids.compactMap { mine[$0]?.name }, ["", "", "", ""])
    }

    func testAFileWithoutNamesIsTheSameAsBefore() throws {
        let old = """
            {
              "format": "Process Lab list",
              "notes": "",
              "rows": [
                {
                  "name": "Money",
                  "place": "1000",
                  "type": "uint64"
                }
              ],
              "version": 1
            }

            """
        XCTAssertEqual(try text(KeptFile(try list())), old)
        XCTAssertEqual(try text(KeptFile(try list(), names: Rig().names())), old)
        var onlyHeap = Rig().names()
        try onlyHeap.add("heap", at: 0x5000)
        XCTAssertEqual(try text(KeptFile(try list(), names: onlyHeap)), old)
        let read = try KeptFile(reading: Array(old.utf8))
        XCTAssertTrue(read.frame.names.isEmpty)
        XCTAssertEqual(try text(read), old)
    }

    func testUnknownFieldsStay() throws {
        let entry = #"{"build": "\#(Rig.build.uuidString)", "name": "hp", "place": "program+8010", "later": {"a": [1.50, null]}}"#
        var own = Rig().names()
        try own.open(try file("[\(entry)]").frame.names)
        try own.setColor(Set(own.ids), .blue)
        let written = try text(KeptFile(KeptList(), names: own))
        XCTAssertTrue(written.contains("1.50, null") && written.contains("\"blue\""), written)
        // Something else than a list is a field nobody knows.
        let odd = try file(#"{"later": 2}"#)
        XCTAssertTrue(odd.frame.names.isEmpty)
        XCTAssertTrue(try text(odd).contains("\"later\": 2"))
    }

    func testDamagedEntriesAreCountedAndNamedAndTheRestStays() throws {
        let build = Rig.build.uuidString, long = String(repeating: "m", count: 1_000_000)
        let entries = [
            #"{"name": "good", "build": "\#(build)", "place": "program+10"}"#,
            #"7"#,
            #"{"name": "nowhere"}"#,
            #"{"name": "GOOD", "text": "[program]"}"#,
            #"{"name": "evil\u202Eeman", "build": "\#(build)", "place": "program+10"}"#,
            #"{"name": "\#(long)", "build": "\#(build)", "place": "program+10"}"#,
            #"{"name": "nobuild", "place": "program+10"}"#,
            #"{"name": "badbuild", "build": "12", "place": "program+10"}"#,
            #"{"name": "number", "build": "\#(build)", "place": "1000"}"#,
            #"{"name": "badtext", "text": "[program"}"#,
            #"{"name": "color", "color": "pink", "text": "[program]"}"#,
            #"{"name": "two", "text": "[program]", "place": "program"}"#,
            #"{"name": 5, "text": "[program]"}"#,
            #"{"name": "x5", "text": "[program]"}"#,
            #"{"name": "last", "text": "[program+8]"}"#,
        ]
        let read = try file("[" + entries.joined(separator: ",") + "]"), part = read.frame.names
        XCTAssertEqual(part.names.map(\.name), ["good", "last"])
        XCTAssertEqual(part.left.map(\.number), Array(2...14))
        let reasons: [OwnNameLeft.Reason?] = [
            .missing(.name), .missing(.place), .refused(.taken), .refused(.hiddenSign), .refused(.tooLong(limit: 200)), .missing(.build), .wrong(.build),
            .wrong(.place), nil, .wrong(.color), .wrong(.place), .wrong(.name), .refused(.register),
        ]
        for (left, reason) in zip(part.left, reasons) { XCTAssertTrue(reason == nil || left.reason == reason, "\(left.number)") }
        let words = part.left.map { OwnNamesWords.left($0, locale: english) }
        XCTAssertEqual(words.first, "Name 2: The name is missing.")
        XCTAssertEqual(words.dropFirst().first, "Name 3, “nowhere”: The place is missing.")
        for text in words {
            XCTAssertLessThan(text.count, 200)
            XCTAssertFalse(text.unicodeScalars.contains("\u{202E}"))
        }
        XCTAssertEqual(OwnNamesWords.left(part.left.count, locale: english), "13 names of the file could not be read.")
        // They go back into the file until the person's own list takes its place.
        XCTAssertEqual(try KeptFile(reading: try read.written()).frame.names.left.count, 13)
        var own = Rig().names()
        try own.open(part)
        XCTAssertEqual(try KeptFile(reading: try KeptFile(KeptList(), names: own).written()).frame.names.left, [])
    }

    func testNoMoreNamesThanThereCanBe() {
        let entries = (0..<4).map { KeptJSON.object(["name": .text("n\($0)_"), "text": .text("[program]")]) }
        let part = OwnNamesPart(reading: entries, limit: 3)
        XCTAssertEqual(part.names.count, 3)
        XCTAssertEqual(part.left.map(\.reason), [.refused(.tooMany(limit: 3))])
    }

    func testTheWayToAPersonsFolderIsNotWritten() throws {
        var rig = Rig()
        rig.libraries.append(Rig.library("/Users/example/a/libtwin.dylib", 0x5_0000_0000, Rig.newBuild))
        rig.libraries.append(Rig.library("/Users/example/b/libtwin.dylib", 0x6_0000_0000, UUID(uuid: (9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9))))
        rig.memory = [0x5_0000_0000: .value(0x5000)]
        var names = rig.names()
        try names.add("text", at: "[/Users/example/a/libtwin.dylib]+4", with: rig)
        var part = OwnNamesPart(names)
        part.names.append(OwnName("fixed", .fixed(.named("Users/example/a/libtwin.dylib"), build: Rig.newBuild, offset: PlaceDistance(4))))
        try names.open(part)
        let written = try text(KeptFile(KeptList(), names: names))
        XCTAssertFalse(written.contains("example"), written)
        XCTAssertTrue(written.contains("[a/libtwin.dylib]+4") && written.contains("\"a/libtwin.dylib+4\""), written)
        XCTAssertEqual(try names.merged(with: try KeptFile(reading: Array(written.utf8)).frame.names).sameCount, 2)
    }

    func testAnotherListIsAskedAbout() throws {
        let rig = rig
        var mine = rig.names()
        let health = try mine.add("health", at: "program+8000", with: rig), same = try mine.add("same", at: "program+10", with: rig)
        try mine.add("health 2", at: "program+20", with: rig)
        var other = rig.names()
        try other.add("Health", at: "program+8010", note: "theirs", with: rig)
        try other.add("SAME", at: "program+10", note: "a note", color: .green, with: rig)
        try other.add("ammo", at: "[health]+10", with: rig)
        let part = OwnNamesPart(other), plan = try mine.merged(with: part)
        XCTAssertEqual([plan.addedCount, plan.sameCount, plan.otherCount], [1, 1, 1])
        XCTAssertEqual(OwnNamesWords.question(plan, locale: english), "1 name is already there with another place.")
        let before = mine
        func after(_ choice: OwnNamesMerge.Choice) throws -> OwnNames {
            var own = before
            try own.merge(plan, choice)
            own.workOut(with: rig)
            XCTAssertEqual(own[same]?.note, "a note")
            XCTAssertEqual(own[same]?.name, "same")
            var back = own
            XCTAssertTrue(back.undo())
            XCTAssertEqual(OwnNamesPart(back), OwnNamesPart(before))
            return own
        }
        let kept = try after(.mine)
        XCTAssertEqual(kept.mayBeWritten(health), Rig.program + 0x8000)
        XCTAssertEqual(kept.count, 4)
        let taken = try after(.theirs)
        XCTAssertEqual(taken.mayBeWritten(health), Rig.program + 0x8010)
        XCTAssertEqual(taken.state(of: "ammo"), .here(0x5010))
        let both = try after(.both)
        XCTAssertEqual(both.mayBeWritten(health), Rig.program + 0x8000)
        XCTAssertEqual(both.state(of: "Health 3"), .here(Rig.program + 0x8010))
        // Their text means their name.
        XCTAssertEqual(both.state(of: "ammo"), .here(0x5010))
        try mine.delete([same])
        XCTAssertThrowsError(try mine.merge(plan)) { XCTAssertEqual($0 as? OwnNameRefusal, .outdated) }
    }

    func testManyNamesAtOnePlaceAndWithOneLongBeginning() throws {
        let rig = rig, long = String(repeating: "n", count: 195)
        func names(_ place: Int64) -> OwnNamesPart {
            var part = OwnNamesPart()
            part.names = (10_000..<20_000).map { OwnName(long + "\($0)", .fixed(.program, build: Rig.build, offset: PlaceDistance(place))) }
            return part
        }
        var own = rig.names()
        try own.open(names(0x10))
        try own.merge(try own.merged(with: names(0x20)), .both)
        XCTAssertEqual(own.count, 20_000)
        XCTAssertEqual(own.names(at: Rig.program + 0x20).count, 10_000)
        XCTAssertEqual(own.near(Rig.program + 0x18, atMost: 8)?.id, own.ids.first)
        XCTAssertTrue(own.ids.allSatisfy { (own[$0]?.name.unicodeScalars.count ?? 0) <= 200 })
    }

    /// The two lists of rows are merged while nobody has opened their names.
    func testMergingListsKeepsTheNamesOfBoth() throws {
        let rig = rig
        var other = rig.names()
        try other.add("playerHealth", at: "program+20", with: rig)
        try other.add("speed", at: "program+30", with: rig)
        let file = KeptFile(KeptList(), names: other)
        for choice in KeptMerge.Choice.allCases {
            var list = KeptList()
            try list.open(KeptFile(try self.list(), names: try sample(rig)))
            try list.merge(try list.merged(with: file), choice)
            let names = list.frame.names.names
            XCTAssertEqual(names.map(\.name), ["playerHealth", "my ammo", "foo", "speed"])
            XCTAssertEqual(names.first?.place, .fixed(.program, build: Rig.build, offset: PlaceDistance(choice == .mine ? 0x8010 : 0x20)))
            XCTAssertEqual(list.undo(), .done)
            XCTAssertEqual(list.frame.names.names.count, 3)
        }
    }
}

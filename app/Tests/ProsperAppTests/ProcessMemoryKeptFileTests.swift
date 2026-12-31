import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3393: a saved list as a file: there and back, damaged ones, ones of strangers, and the way onto the disk. Made-up rows only.
final class ProcessMemoryKeptFileTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    private func value(_ name: String, _ kind: ValueType = .int32, _ show: KeptShow = .usual, _ choices: [KeptChoice] = [],
                       place: KeptPlace = .address(0x1000), color: KeptColor? = nil) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: place, kind: kind, show: show, choices: choices), color: color)
    }

    private func distance(_ value: Int64) -> PlaceDistance { PlaceDistance(value) }

    private func list(_ lines: [KeptLine]) throws -> KeptList {
        var list = KeptList()
        try list.add(lines)
        return list
    }

    /// "Player"(Health, Speed), Money; with notes and a program.
    private func sample() throws -> KeptFile {
        var list = try list([
            KeptLine(depth: 0, content: KeptContent(name: "Player", data: nil, color: .red)),
            KeptLine(depth: 1, content: value("Health", .int32, .hex, [KeptChoice(value: "0", name: "Dead"), KeptChoice(value: "100", name: "Full")],
                                              place: .library(.program, distance(0x1A20)), color: .blue)),
            KeptLine(depth: 1, content: value("Speed", .float, place: .afterParent(distance(8)))),
            KeptLine(depth: 0, content: value("Money", .uint64)),
        ])
        try list.setNotes("First line\nsecond")
        return KeptFile(list, program: KeptFileProgram(name: "Example Game", bundleID: "com.example.game"))
    }

    private let sampleText = """
        {
          "format": "Process Lab list",
          "notes": "First line\\nsecond",
          "program": {
            "bundle": "com.example.game",
            "name": "Example Game"
          },
          "rows": [
            {
              "color": "red",
              "name": "Player",
              "rows": [
                {
                  "choices": [
                    ["0", "Dead"],
                    ["100", "Full"]
                  ],
                  "color": "blue",
                  "name": "Health",
                  "place": "program+1A20",
                  "show": "hex",
                  "type": "int32"
                },
                {
                  "name": "Speed",
                  "place": "+8",
                  "type": "float"
                }
              ],
              "type": "group"
            },
            {
              "name": "Money",
              "place": "1000",
              "type": "uint64"
            }
          ],
          "version": 1
        }

        """

    private func text(_ file: KeptFile) throws -> String { String(decoding: try file.written(), as: UTF8.self) }

    private func fault(_ text: String, _ limits: KeptFileLimits = KeptFileLimits()) -> KeptFileFault? {
        do throws(KeptFileFault) { _ = try KeptFile(reading: Array(text.utf8), limits: limits) } catch { return error }
        return nil
    }

    /// The sample with one text in place of another.
    private func changed(_ old: String, _ new: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        XCTAssertTrue(sampleText.contains(old), old, file: file, line: line)
        return sampleText.replacingOccurrences(of: old, with: new)
    }

    // MARK: There and back

    func testAPersonCanReadItAndItComesBack() throws {
        let file = try sample()
        XCTAssertEqual(try text(file), sampleText)
        XCTAssertEqual(try KeptFile(reading: Array(sampleText.utf8)), file)
        XCTAssertEqual(try text(KeptFile(KeptList())), "{\n  \"format\": \"Process Lab list\",\n  \"notes\": \"\",\n  \"rows\": [],\n  \"version\": 1\n}\n")
        XCTAssertEqual(try KeptFile(reading: try KeptFile(KeptList()).written()).lines, [])
    }

    func testEveryTypeLookColorPlaceDepthAndSignComesBack() throws {
        var rows: [KeptContent] = []
        for kind in ValueType.allCases {
            for show in KeptShow.allCases { rows.append(value("\(kind) \(show)", kind, show)) }
        }
        rows += KeptColor.allCases.map { KeptContent(name: "", data: nil, color: $0) }
        let names = ["", " ", "\"", "\\", "\\\"", "a\nb", "a\r\nb\tc", "\u{0}\u{1F}\u{7F}", "\u{202E}abc\u{2066}", "\u{FEFF}a", "\u{2028}\u{2029}",
                     "\u{E0041}", "}],", "\u{1F469}\u{200D}\u{1F680}", "группа", "e\u{301}", "\\u0041", "/a/b", "\u{FFFF}"]
        rows += names.map { value($0, choices(for: $0)) }
        rows += [
            .address(.max), .library(.program, distance(-8), added: distance(16)), .library(.named("My Game \"x\" \n;"), distance(1)),
            .library(.named("program"), .zero), .library(.named("10"), .zero), .library(.named("Tools/a-b.dylib"), distance(-1)),
            .afterParent(.zero), .afterParent(distance(-4), added: distance(4)),
        ].map { value("place", place: $0) }
        let deep = (0..<KeptLimits().depth).map { KeptLine(depth: $0, content: value("d\($0)", place: .afterParent(distance(4)))) }
        var file = KeptFile(try list(rows.map { KeptLine(depth: 0, content: $0) } + deep))
        file.frame.notes = names.joined(separator: "\n")
        let bytes = try file.written(), back = try KeptFile(reading: bytes)
        XCTAssertEqual(back.lines.count, file.lines.count)
        for (old, new) in zip(file.lines, back.lines) {
            XCTAssertEqual(old, new)
            // `==` takes two spellings of an accent as one.
            XCTAssertEqual(Array(old.content.name.unicodeScalars), Array(new.content.name.unicodeScalars))
        }
        XCTAssertEqual(Array(back.frame.notes.unicodeScalars), Array(file.frame.notes.unicodeScalars))
        XCTAssertEqual(try back.written(), bytes)
        // Nothing in it that would turn the reading direction or hide.
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).unicodeScalars.contains { $0 != "\n" && KeptText.isHidden($0) })
    }

    private func value(_ name: String, _ choices: [KeptChoice]) -> KeptContent { value(name, .int32, .usual, choices) }
    private func choices(for name: String) -> [KeptChoice] { name.isEmpty ? [] : [KeptChoice(value: name, name: name)] }

    func testNeitherAPathNorAPersonIsInIt() throws {
        let program = KeptFileProgram(name: "/Users/example/Games/Game", bundleID: "/Users/example")
        XCTAssertEqual(program.name, "Game")
        XCTAssertNil(program.bundleID)
        let cases = [
            ("/Users/example/Tools/a.dylib", "Tools/a.dylib"), ("/Users/example/a.dylib", "a.dylib"), ("Users/example/a.dylib", "a.dylib"),
            ("/System/Volumes/Data/Users/example/T/a.dylib", "T/a.dylib"), ("/usr/lib/a.dylib", "/usr/lib/a.dylib"), ("Users/a.dylib", "Users/a.dylib"),
        ]
        for (name, wanted) in cases {
            let file = KeptFile(try list([KeptLine(depth: 0, content: value("a", place: .library(.named(name), distance(1))))]), program: program)
            XCTAssertFalse(try text(file).contains("example"), name)
            let back = try KeptFile(reading: try file.written())
            XCTAssertEqual(back.lines.first?.content.data?.place, .library(.named(wanted), distance(1)))
        }
    }

    // MARK: Values

    /// One row for each kind, each read as bytes 0, 1, 2... or as not-a-number with bits of its own.
    private func readList() throws -> KeptList {
        var list = KeptList()
        try list.add(ValueType.allCases.enumerated().map { value($1.rawValue, $1, .hex, place: .address(UInt64($0) * 0x10)) })
        try list.add([value("odd", .float, place: .address(0x900)), value("not read", place: .address(0x910))])
        let reads = list.reads(for: 0..<list.shown.count)
        list.take(reads.pieces.map { piece in
            if piece.address == 0x910 { return nil }
            return piece.address == 0x900 ? [1, 0, 0x80, 0x7F] : (0..<UInt8(piece.size)).map { $0 + 1 }
        }, for: reads)
        return list
    }

    func testNoValueIsInItUnlessAskedFor() throws {
        let list = try readList()
        let plain = try text(KeptFile(list))
        XCTAssertFalse(plain.contains("\"value\""))
        XCTAssertEqual(plain, try text(KeptFile(list, values: .none)))
        for asked in [KeptFileValues.numbers, .all] {
            let file = KeptFile(list, values: asked)
            XCTAssertEqual(file.values.count, ValueType.allCases.count + 1, "all that were read")
            let back = try KeptFile(reading: try file.written())
            XCTAssertEqual(back.values, file.values)
            XCTAssertEqual(back.values[ValueType.allCases.count], [1, 0, 0x80, 0x7F])
        }
    }

    /// Also when the file says so in fields of its own.
    func testNothingIsHeldAndNothingIsWrittenAfterOpening() throws {
        let held = changed("\"name\": \"Money\",", "\"name\": \"Money\", \"value\": \"5\", \"held\": true, \"frozen\": true, \"script\": \"write\",")
        let file = try KeptFile(reading: Array(held.utf8))
        XCTAssertEqual(file.values, [3: [5, 0, 0, 0, 0, 0, 0, 0]])
        var list = KeptList()
        let ids = try list.open(file)
        XCTAssertEqual(ids.count, 4)
        list.setLibraries(PlaceLibraries([PlaceEntry(name: "Game", path: "/Game", start: 0x5000, size: 0x9000, isProgram: true)], number: 1))
        for id in ids {
            XCTAssertNil(list.note(of: id))
            if let state = list.state(of: id), case .bytes = state { XCTFail("a value of the file counts as read") }
        }
        XCTAssertEqual(list.state(of: try XCTUnwrap(ids.last)), .notRead)
        // An undo or redo that had to write would say `.write`.
        for step in [list.undo(), list.redo(), list.undo()] { XCTAssertEqual(step, .done) }
        XCTAssertEqual(list.undo(), .nothing)
    }

    // MARK: Damaged and foreign files

    func testAFileCutOffAnywhereIsRefused() throws {
        let bytes = Array(sampleText.utf8)
        let end = bytes.count - 2
        for tenth in 0..<10 {
            let cut = Array(bytes.prefix(end * tenth / 10))
            let fault = fault(String(decoding: cut, as: UTF8.self))
            XCTAssertEqual(fault?.reason, tenth == 0 ? .notOurs : .damaged, "\(tenth)")
            if tenth > 0 { XCTAssertEqual(fault?.spot, .line(cut.count { $0 == 0x0A } + 1), "\(tenth)") }
        }
        // And at every byte: a fault each time, a crash never.
        for count in 0...end { XCTAssertTrue(fault(String(decoding: bytes.prefix(count), as: UTF8.self)) != nil, "\(count)") }
        XCTAssertNil(fault(String(decoding: bytes.prefix(end + 1), as: UTF8.self)))
        XCTAssertEqual(fault(sampleText + "x"), KeptFileFault(spot: .line(40), reason: .damaged))
    }

    func testEachPartMissingOrOfAnotherType() {
        typealias Part = KeptFileFault.Part
        func check(_ old: String, _ new: String, _ spot: KeptFileFault.Spot, _ reason: KeptFileFault.Reason, line: UInt = #line) {
            XCTAssertEqual(fault(changed(old, new, line: line)), KeptFileFault(spot: spot, reason: reason), line: line)
        }
        check("  \"format\": \"Process Lab list\",\n", "", .file, .notOurs)
        check("Process Lab list", "Other list", .file, .notOurs)
        check("\"version\": 1", "\"other\": 1", .file, .missing(.version))
        check("  \"rows\": [\n    {\n      \"color\"", "  \"other\": [\n    {\n      \"color\"", .file, .missing(.rows))
        check("          \"name\": \"Speed\",\n", "", .row(3), .missing(.name))
        check(",\n          \"type\": \"float\"", "", .row(3), .missing(.type))
        check("          \"place\": \"+8\",\n", "", .row(3), .missing(.place))
        for other in ["5", "true", "null", "[]", "{}", "[5]", "-1.5e3"] {
            check("\"Process Lab list\"", other, .file, .notOurs)
            if other != "5" { check("\"version\": 1", "\"version\": \(other)", .file, .wrong(.version)) }
            check("\"First line\\nsecond\"", other, .file, .wrong(.notes))
            check("\"com.example.game\"", other, .file, .wrong(.bundle))
            check("\"Example Game\"", other, .file, .wrong(.name))
            check("\"red\"", other, .row(1), .wrong(.color))
            check("\"Health\"", other, .row(2), .wrong(.name))
            check("\"program+1A20\"", other, .row(2), .wrong(.place))
            check("\"hex\"", other, .row(2), .wrong(.show))
            check("\"int32\"", other, .row(2), .wrong(.type))
            check("[\"0\", \"Dead\"]", other, .row(2), .wrong(.choices))
            check("\"Dead\"", other, .row(2), .wrong(.choices))
            check("\"name\": \"Money\"", "\"name\": \"Money\", \"value\": \(other)", .row(4), .wrong(.value))
        }
        for other in ["5", "true", "null", "\"\"", "{}"] {
            check("\"name\": \"Money\"", "\"name\": \"Money\", \"rows\": \(other)", .row(4), .wrong(.rows))
        }
        check("\"name\": \"Money\"", "\"name\": \"Money\", \"rows\": [5]", .row(5), .wrong(.rows))
        check("{\n    \"bundle\": \"com.example.game\",\n    \"name\": \"Example Game\"\n  }", "5", .file, .wrong(.program))
        check("com.example.game", "../../x y", .file, .wrong(.bundle))
        // Words and texts that mean nothing there.
        check("\"red\"", "\"pink\"", .row(1), .wrong(.color))
        check("\"int32\"", "\"int33\"", .row(2), .wrong(.type))
        check("\"program+1A20\"", "\"program*2\"", .row(2), .address(.notHere))
        check("\"program+1A20\"", "\"FFFFFFFFFFFFFFFF+1\"", .row(2), .address(.pastEnd))
        check("\"type\": \"group\"", "\"type\": \"group\", \"place\": \"10\"", .row(1), .wrong(.place))
        check("\"name\": \"Money\"", "\"name\": \"Money\", \"value\": \"-1\"", .row(4), .wrong(.value))
        check("\"name\": \"Money\",", "\"name\": \"Money\", \"name\": \"x\",", .line(33), .twice)
        for bad in ["\"\\x\"", "\"\\u12\"", "\"\\uD800\"", "\"\\uD800\\u0041\"", "\"\\uDC00\"", "\"a\nb\"", "01", "1.", "+1", "tru", "NaN", "'a'"] {
            XCTAssertEqual(fault(changed("\"Money\"", bad))?.reason, .damaged, bad)
        }
        var bytes = Array(sampleText.utf8)
        bytes[bytes.firstIndex(of: UInt8(ascii: "P")) ?? 0] = 0xFF
        XCTAssertThrowsError(try KeptFile(reading: bytes)) { XCTAssertEqual($0 as? KeptFileFault, KeptFileFault(spot: .line(2), reason: .damaged)) }
        for foreign in ["", "  \n", "[]", "\"x\"", "<?xml version=\"1.0\"?>", "Process Lab rows, version 1\n", "{}"] {
            XCTAssertEqual(fault(foreign), KeptFileFault(spot: .file, reason: .notOurs), foreign)
        }
    }

    func testANewerFileIsRefusedWithItsNumber() {
        // Also when what we need is not in it any more.
        for text in [changed("\"version\": 1", "\"version\": 7"), "{\"format\": \"Process Lab list\", \"version\": 7}"] {
            XCTAssertEqual(fault(text), KeptFileFault(spot: .file, reason: .newer(version: 7)))
            XCTAssertTrue(fault(text).map { KeptWords.file($0, locale: english) }?.contains("version 7") == true)
        }
        for odd in ["0", "-1", "1.0", "1e0", "99999999999999999999999"] {
            XCTAssertEqual(fault(changed("\"version\": 1", "\"version\": \(odd)"))?.reason, .wrong(.version), odd)
        }
    }

    func testLimits() throws {
        func rows(_ count: Int) -> String {
            "{\"format\":\"Process Lab list\",\"version\":1,\"rows\":[" + Array(repeating: "{\"name\":\"\",\"type\":\"group\"}", count: count).joined(separator: ",") + "]}"
        }
        func deep(_ count: Int) -> String {
            "{\"format\":\"Process Lab list\",\"version\":1,\"rows\":" + String(repeating: "[{\"name\":\"\",\"type\":\"group\",\"rows\":", count: count)
                + "[]" + String(repeating: "}]", count: count) + "}"
        }
        var few = KeptFileLimits()
        (few.list.rows, few.list.depth) = (3, 2)
        XCTAssertNil(fault(rows(3), few))
        XCTAssertEqual(fault(rows(4), few), KeptFileFault(spot: .row(4), reason: .tooManyRows(limit: 3)))
        XCTAssertNil(fault(deep(2), few))
        XCTAssertEqual(fault(deep(3), few), KeptFileFault(spot: .row(3), reason: .tooDeep(limit: 2)))
        XCTAssertNil(fault(deep(16)))
        XCTAssertEqual(fault(deep(17)), KeptFileFault(spot: .row(17), reason: .tooDeep(limit: 16)))
        // Far deeper than any stack would take.
        for text in [deep(200_000), String(repeating: "{\"a\":", count: 200_000)] { XCTAssertEqual(fault(text)?.reason, .nested) }

        var small = KeptFileLimits()
        small.bytes = sampleText.utf8.count
        XCTAssertNil(fault(sampleText, small))
        small.bytes -= 1
        XCTAssertEqual(fault(sampleText, small)?.reason, .tooLarge(limit: small.bytes))
        XCTAssertThrowsError(try sample().written(limits: small)) { XCTAssertEqual(($0 as? KeptFileFault)?.reason, .tooLarge(limit: small.bytes)) }
        // Counted before anything is kept.
        var values = KeptFileLimits()
        values.values = 20
        XCTAssertEqual(fault(changed("\"version\": 1", "\"version\": 1, \"x\": [" + Array(repeating: "0", count: 50).joined(separator: ",") + "]"), values)?.reason, .tooLong)
        var short = KeptFileLimits()
        short.text = 20
        XCTAssertNil(fault(sampleText, short))
        XCTAssertEqual(fault(changed("Money", String(repeating: "x", count: 30)), short)?.reason, .tooLong)
        // What a reader would refuse is not written.
        for text in ["{\"format\":\"Process Lab list\",\"version\":1,\"rows\":[],\"x\":" + String(repeating: "[", count: 40) + String(repeating: "]", count: 40) + "}"] {
            let file = try KeptFile(reading: Array(text.utf8))
            XCTAssertThrowsError(try file.written(limits: few)) { XCTAssertEqual(($0 as? KeptFileFault)?.reason, .nested) }
        }
        let many = "[" + Array(repeating: "[\"1\",\"a\"]", count: KeptChoice.limit + 1).joined(separator: ",") + "]"
        XCTAssertEqual(fault(changed("\"name\": \"Money\"", "\"name\": \"Money\", \"choices\": \(many)")), KeptFileFault(spot: .row(4), reason: .wrong(.choices)))
    }

    func testUnknownFieldsStayThroughTheListAndItsActs() throws {
        let odd = "{\"b\": [1, 2.50, -0, 1e400, 123456789012345678901234567890], \"a\": {\"deep\": [[], {}, null, false, \"x\\u202E\"]}}"
        var text = changed("\"version\": 1", "\"version\": 1, \"later\": \(odd)")
        text = text.replacingOccurrences(of: "\"name\": \"Health\"", with: "\"name\": \"Health\", \"keys\": [\"F1\"]")
        text = text.replacingOccurrences(of: "\"name\": \"Player\"", with: "\"name\": \"Player\", \"panel\": true")
        text = text.replacingOccurrences(of: "\"name\": \"Example Game\"", with: "\"name\": \"Example Game\", \"build\": \"1.2\"")
        let file = try KeptFile(reading: Array(text.utf8))
        var list = KeptList()
        let ids = try list.open(file)
        XCTAssertEqual(try KeptFile(list).written(), try file.written())
        let out = try self.text(KeptFile(list, program: KeptFileProgram(name: "New Name")))
        for word in ["2.50", "-0", "1e400", "123456789012345678901234567890", "\"x\\u202E\"", "\"keys\": [\"F1\"]", "\"panel\": true", "\"build\": \"1.2\"", "New Name"] {
            XCTAssertTrue(out.contains(word), word)
        }
        // They go with their row.
        try list.rename([ids[1]], to: "Life")
        try list.move([ids[1]], to: .end)
        try list.delete([ids[0]])
        let left = try KeptFile(reading: try KeptFile(list).written())
        XCTAssertEqual(left.lines.map(\.content.name), ["Money", "Life"])
        XCTAssertEqual(left.lines.last?.content.extra.fields, ["keys": .array([.text("F1")])])
        XCTAssertEqual(left.frame.extra, file.frame.extra)
    }

    // MARK: The disk

    private func names(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }

    private func diskFault(_ body: () throws -> Void) -> SavedListFault? {
        do { try body(); return nil } catch { return error as? SavedListFault }
    }

    func testOnTheDiskAndBackForThePersonAlone() throws {
        let folder = tempDir(), url = folder.appendingPathComponent("list." + SavedListFile.ending), file = try sample()
        try SavedListFile.write(file, to: url)
        XCTAssertEqual(try SavedListFile.read(url), file)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), sampleText)
        var fresh = stat()
        XCTAssertEqual(lstat(url.path, &fresh), 0)
        XCTAssertEqual(fresh.st_mode & 0o777, 0o600)
        // Over an old one that others can read: that stays so.
        XCTAssertEqual(chmod(url.path, 0o644), 0)
        try SavedListFile.write(KeptFile(KeptList()), to: url)
        XCTAssertEqual(try SavedListFile.read(url).lines, [])
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o644)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false, "a person's file belongs into backups")
        XCTAssertEqual(try names(folder), ["list.prosperlab"])
    }

    func testTheOldFileStaysWholeWhenWritingFails() throws {
        let folder = tempDir(), url = folder.appendingPathComponent("list"), file = try sample()
        try SavedListFile.write(file, to: url)
        let half = sampleText.utf8.count / 2
        let system = PointerMapCalls()
        var full = PointerMapCalls(), short = PointerMapCalls(), sync = PointerMapCalls(), rename = PointerMapCalls(), odd = PointerMapCalls()
        full.file.write = { descriptor, bytes, count, at in
            guard at < half else { errno = ENOSPC; return -1 }
            return system.file.write(descriptor, bytes, min(count, half - Int(at)), at)
        }
        short.file.write = { _, _, _, _ in 0 }
        sync.sync = { _ in errno = EIO; return false }
        rename.rename = { _, _ in errno = EACCES; return -1 }
        for (calls, wanted) in [(full, SavedListFault.diskFull), (short, .diskFull), (sync, .cannotWrite), (rename, .cannotWrite)] {
            for name in ["list", "new"] {
                let place = folder.appendingPathComponent(name)
                XCTAssertEqual(diskFault { try SavedListFile.write(file, to: place, limits: KeptFileLimits(), calls: calls) }, wanted)
            }
            XCTAssertEqual(try SavedListFile.read(url), file)
            XCTAssertEqual(try names(folder), ["list"], "nothing is left behind")
        }
        // A list that no reader would take never touches the old one.
        var small = KeptFileLimits()
        small.bytes = 10
        XCTAssertEqual(diskFault { try SavedListFile.write(file, to: url, limits: small) }, .content(KeptFileFault(spot: .file, reason: .tooLarge(limit: 10))))
        // A disk that knows no fsync is no reason to refuse.
        odd.sync = { _ in errno = ENOTSUP; return false }
        try SavedListFile.write(KeptFile(KeptList()), to: url, limits: KeptFileLimits(), calls: odd)
        XCTAssertEqual(try SavedListFile.read(url).lines, [])
    }

    func testALinkOrAFolderInItsPlaceIsLeftAlone() throws {
        let folder = tempDir(), other = folder.appendingPathComponent("other"), link = folder.appendingPathComponent("link")
        try Data("mine".utf8).write(to: other)
        XCTAssertEqual(symlink(other.path, link.path), 0)
        let gone = folder.appendingPathComponent("gone")
        XCTAssertEqual(symlink(folder.appendingPathComponent("nowhere").path, gone.path), 0)
        for url in [link, gone] { XCTAssertEqual(diskFault { try SavedListFile.write(try sample(), to: url) }, .link) }
        // One that comes between the look and the last step is replaced, not followed.
        var late = PointerMapCalls()
        let place = folder.appendingPathComponent("late"), rename = late.rename
        late.rename = { from, to in
            XCTAssertEqual(symlink(other.path, to), 0)
            return rename(from, to)
        }
        try SavedListFile.write(try sample(), to: place, limits: KeptFileLimits(), calls: late)
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "mine")
        XCTAssertEqual(try SavedListFile.read(place), try sample())
        let inside = folder.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        XCTAssertEqual(diskFault { try SavedListFile.write(try sample(), to: inside) }, .notAFile)
        XCTAssertEqual(diskFault { try SavedListFile.write(try sample(), to: folder.appendingPathComponent("no/list")) }, .folder)
        XCTAssertEqual(try names(folder), ["folder", "gone", "late", "link", "other"], "no folder was made")
    }

    func testReadingLooksAtTheSizeFirstAndWaitsForNothing() throws {
        let folder = tempDir(), huge = folder.appendingPathComponent("huge"), pipe = folder.appendingPathComponent("pipe")
        let descriptor = open(huge.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        // Takes no room on the disk: nothing is in it.
        XCTAssertEqual(ftruncate(descriptor, 1 << 40), 0)
        close(descriptor)
        XCTAssertEqual(diskFault { _ = try SavedListFile.read(huge) }, .content(KeptFileFault(spot: .file, reason: .tooLarge(limit: 50_000_000))))
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertEqual(diskFault { _ = try SavedListFile.read(pipe) }, .notAFile)
        XCTAssertEqual(diskFault { _ = try SavedListFile.read(folder) }, .notAFile)
        XCTAssertEqual(diskFault { _ = try SavedListFile.read(folder.appendingPathComponent("none")) }, .missing)
    }

    // MARK: Words

    func testEveryFaultHasItsOwnPlainSentence() {
        let reasons: [KeptFileFault.Reason] = [.notOurs, .damaged, .twice, .nested, .tooLong, .tooLarge(limit: 50_000_000), .newer(version: 2),
                                               .tooManyRows(limit: 10_000), .tooDeep(limit: 16), .address(.empty)]
            + KeptFileFault.Part.allCases.flatMap { [.missing($0), .wrong($0)] }
        let texts = reasons.map { KeptWords.file(KeptFileFault(spot: .file, reason: $0), locale: english) }
            + [SavedListFault.missing, .cannotRead, .notAFile, .link, .folder, .cannotWrite, .diskFull].map { KeptWords.file($0, locale: english) }
        XCTAssertEqual(Set(texts).count, texts.count)
        for text in texts { XCTAssertTrue(text.hasSuffix(".") && text.count < 90, text) }
        XCTAssertEqual(KeptWords.file(KeptFileFault(spot: .row(1_234), reason: .missing(.place)), locale: english), "Row 1,234: The address is missing.")
        XCTAssertEqual(KeptWords.file(KeptFileFault(spot: .line(3), reason: .damaged), locale: english), "Line 3: The file is damaged or not complete.")
        XCTAssertTrue(texts.contains("The file is larger than 50 MB."))
    }
}

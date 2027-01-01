import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3399: a list of another program becomes rows and a summary. All samples are written by hand after a description of the format.
final class ProcessMemoryForeignListTests: XCTestCase {
    private func list(_ inside: String, file: StaticString = #filePath, line: UInt = #line) throws -> ForeignList {
        do throws(ForeignListFault) {
            return try ForeignList(reading: Array("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<CheatTable CheatEngineTableVersion=\"45\">\(inside)</CheatTable>".utf8))
        } catch {
            XCTFail("\(error)", file: file, line: line)
            throw error
        }
    }

    private func rows(_ entries: String, file: StaticString = #filePath, line: UInt = #line) throws -> [ForeignRow] {
        try list("<CheatEntries>\(entries)</CheatEntries>", file: file, line: line).rows
    }

    private func entry(_ name: String, _ more: String = "", type: String = "4 Bytes", address: String = "1A20") -> String {
        "<CheatEntry><ID>1</ID><Description>\"\(name)\"</Description><VariableType>\(type)</VariableType><Address>\(address)</Address>\(more)</CheatEntry>"
    }

    private func group(_ name: String, _ inside: String) -> String {
        "<CheatEntry><Description>\"\(name)\"</Description><GroupHeader>1</GroupHeader><CheatEntries>\(inside)</CheatEntries></CheatEntry>"
    }

    private func distance(_ value: Int64) -> PlaceDistance { PlaceDistance(value) }

    // MARK: Rows

    func testGroupsNamesAndOrderStayAsInTheFile() throws {
        let list = try list("<CheatEntries>" + group("Player", entry("Health") + group("Deep", entry("A \"b\" &lt;c&gt;")) + entry("Speed", type: "Float"))
            + entry("Money") + "</CheatEntries>")
        XCTAssertEqual(list.rows.map(\.name), ["Player", "Health", "Deep", "A \"b\" <c>", "Speed", "Money"])
        XCTAssertEqual(list.rows.map(\.depth), [0, 1, 1, 2, 1, 0])
        XCTAssertEqual(list.rows.map { $0.kind == .group }, [true, false, true, false, false, false])
        let file = list.file()
        XCTAssertEqual(file.lines.map(\.content.name), list.rows.map(\.name))
        XCTAssertEqual(file.lines.map(\.depth), list.rows.map(\.depth))
        XCTAssertEqual(file.lines.last?.content, KeptContent(name: "Money", data: KeptData(place: .address(0x1A20), kind: .uint32)))
    }

    func testARowCanHoldOthersBeforeItsOwnPartsAreAllSaid() throws {
        let rows = try rows("<CheatEntry><CheatEntries>\(entry("Inner"))</CheatEntries><Description>Outer</Description><VariableType>Byte</VariableType><Address>10</Address></CheatEntry>")
        XCTAssertEqual(rows.map(\.name), ["Outer", "Inner"])
        XCTAssertEqual(rows.first?.kind, .number(.uint8))
        XCTAssertEqual(rows.first?.place, .at(.address(0x10)))
    }

    func testOnlyOnePairOfQuotesIsTakenOff() throws {
        let names = try ["\"a\"", "\"\"a\"\"", "a", "\"", "\"a", "", "\"\""].map { text in
            try rows("<CheatEntry><Description>\(text)</Description></CheatEntry>").first?.name
        }
        XCTAssertEqual(names, ["a", "\"a\"", "a", "\"", "\"a", "", ""])
    }

    func testEveryTypeWithItsLength() throws {
        let types: [(String, String, ForeignKind, [ForeignMark])] = [
            ("Byte", "", .number(.uint8), []), ("2 Bytes", "", .number(.uint16), []), ("4 BYTES", "", .number(.uint32), []),
            ("8 bytes", "", .number(.uint64), []), ("Float", "", .number(.float), []), ("Double", "", .number(.double), []),
            ("4 Bytes", "<ShowAsSigned>1</ShowAsSigned>", .number(.int32), []), ("4 Bytes", "<ShowAsSigned>0</ShowAsSigned>", .number(.uint32), []),
            ("Byte", "<ShowAsSigned>1</ShowAsSigned>", .number(.int8), []), ("2 Bytes", "<ShowAsSigned>1</ShowAsSigned>", .number(.int16), []),
            ("8 Bytes", "<ShowAsSigned>1</ShowAsSigned>", .number(.int64), []),
            ("String", "<Length>12</Length><Unicode>1</Unicode><CodePage>0</CodePage><ZeroTerminate>1</ZeroTerminate>",
             .text(length: 12, isWide: true, isEnded: true, hasCodePage: false), []),
            ("String", "<Length>12</Length><CodePage>1</CodePage>", .text(length: 12, isWide: false, isEnded: false, hasCodePage: true), [.text]),
            ("String", "<Length>0</Length>", .text(length: 0, isWide: false, isEnded: false, hasCodePage: false), [.text]),
            ("Unicode String", "<Length>32769</Length>", .text(length: 32_769, isWide: true, isEnded: false, hasCodePage: false), [.text]),
            ("Unicode String", "<Length>9223372036854775807</Length>", .text(length: .max, isWide: true, isEnded: false, hasCodePage: false), [.text]),
            ("Array of byte", "<ByteLength>65537</ByteLength>", .bytes(length: 65_537), [.bytes]), ("Array of byte", "", .bytes(length: nil), [.bytes]),
            ("String", "<Length>-1</Length><CodePage>1</CodePage>", .text(length: nil, isWide: false, isEnded: false, hasCodePage: true), [.text]),
            ("Unicode String", "<Length>99999999999999999999</Length>", .text(length: nil, isWide: true, isEnded: false, hasCodePage: false), [.text]),
            ("Array of byte", "<ByteLength>8</ByteLength>", .bytes(length: 8), []),
            ("Binary", "<BitStart>3</BitStart><BitLength>2</BitLength><ShowAsBinary>1</ShowAsBinary>", .bits(start: 3, length: 2), [.whichBits]),
            ("Binary", "<BitStart>3</BitStart>", .bits(start: 3, length: nil), [.bits]),
            ("Custom", "<CustomType>My own</CustomType>", .custom("My own"), [.custom]), ("Pointer", "", .address, [.address]),
            ("All", "", .every, [.every]), ("Grouped", "", .grouped, [.grouped]), ("Something", "", .unknown, [.unknown]),
            ("Auto Assembler Script", "<AssemblerScript>x</AssemblerScript>", .script, [.script]),
        ]
        for (type, more, kind, marks) in types {
            let row = try XCTUnwrap(try rows(entry("a", more, type: type)).first)
            XCTAssertEqual(row.kind, kind, type)
            XCTAssertEqual(row.marks, marks, type)
            XCTAssertEqual(row.content.data != nil, marks.allSatisfy { $0 == .whichBits }, type)
        }
    }

    func testHexAndBits() throws {
        func show(_ more: String) throws -> KeptShow? { try rows(entry("a", more)).first?.content.data?.show }
        XCTAssertEqual(try show(""), .usual)
        XCTAssertEqual(try show("<ShowAsHex>0</ShowAsHex>"), .usual)
        XCTAssertEqual(try show("<ShowAsHex>1</ShowAsHex>"), .hex)
        XCTAssertEqual(try show("<ShowAsHexadecimal>1</ShowAsHexadecimal>"), .hex)
        XCTAssertEqual(try show("<ShowAsBinary>1</ShowAsBinary>"), .binary)
    }

    func testTheColourHasBlueFirst() throws {
        func row(_ text: String) throws -> ForeignRow? { try rows(entry("a", "<Color>\(text)</Color>")).first }
        XCTAssertEqual(try row("0000FF")?.rgb, 0xFF0000)
        XCTAssertEqual(try row("FF8001")?.rgb, 0x0180FF)
        XCTAssertEqual(try row("FF")?.rgb, 0xFF0000)
        for (text, color) in [("0000FF", KeptColor.red), ("0080FF", .orange), ("00FFFF", .yellow), ("008000", .green), ("FF0000", .blue),
                              ("FF0080", .purple), ("808080", .gray), ("FFFFFF", .gray)] {
            XCTAssertEqual(try row(text)?.content.color, color, text)
        }
        for text in ["000000", "80000008", "", "red", "-1", "+FF", "FFFFFFFFFF", "101010"] { XCTAssertEqual(try row(text)?.content.color, nil, text) }
    }

    func testChoicesAlsoFromAnotherRow() throws {
        let own = "<DropDownList DescriptionOnly=\"1\" ReadOnly=\"1\">\r\n0:Dead\r\n 100 : Full: yes \nx:Bad\n0:Twice\nnone\n\n</DropDownList>"
        let link = "<DropDownListLink>Health</DropDownListLink>"
        let list = try list("<CheatEntries>" + entry("Same", link, type: "Byte") + entry("Health", own) + entry("Text", link, type: "String")
            + entry("Lost", "<DropDownListLink>Nobody</DropDownListLink>") + "</CheatEntries>")
        let choices = [KeptChoice(value: "0", name: "Dead"), KeptChoice(value: "100", name: "Full: yes")]
        XCTAssertEqual(list.rows.map(\.choices), [choices, choices, [], []])
        // Three lines for each of the two types, and two links that lead nowhere.
        XCTAssertEqual(list.summary.parts, [.choice: 8, .option: 2])
        let many = (0...KeptChoice.limit).map { "\($0):n" }.joined(separator: "\n")
        XCTAssertEqual(try rows(entry("a", "<DropDownList>\(many)</DropDownList>")).first?.choices.count, KeptChoice.limit)
    }

    // MARK: Addresses

    func testNumbersAndLibrariesAreAddresses() throws {
        for (text, place) in [
            ("1A20", KeptPlace.address(0x1A20)), ("0x1a20", .address(0x1A20)), (" 00400000\n", .address(0x400000)),
            ("FFFFFFFFFFFFFFFF", .address(.max)), ("game.exe+1A20", .library(.named("game.exe"), distance(0x1A20))),
            ("&quot;my game-1.exe&quot;+0x10", .library(.named("my game-1.exe"), distance(0x10))),
            ("\"a+b.dll\" + 8", .library(.named("a+b.dll"), distance(8))), ("\"ABC\"+10", .library(.named("ABC"), distance(0x10))),
            ("\"program\"+10", .library(.named("program"), distance(0x10))),
        ] {
            let row = try XCTUnwrap(try rows(entry("a", address: text)).first)
            XCTAssertEqual(row.place, .at(place), text)
            XCTAssertEqual(row.content.data?.place, place, text)
            // Our own file and its reader take the same place.
            var list = KeptList()
            try list.open(try KeptFile(reading: try self.list("<CheatEntries>\(entry("a", address: text))</CheatEntries>").file().written()))
            XCTAssertEqual(list.children(of: nil).first.flatMap { list[$0]?.data?.place }, place, text)
        }
    }

    /// Each could run or be looked up over there. Here the row comes with a mark, and the text of it nowhere.
    func testWhatIsNoAddressIsMarkedAndNotHandedOn() throws {
        let texts = ["$secretCall()", "secretName", "secretName()+10", "[secret+10]+8", "secret-10", "1000+20", "10*2", "+8+8", "--8", "+secret", "return secret+10",
                     "secret+10+20", "secret:x+10", "$secret+10", "os.execute(\"secret\")", "11111111111111111", "-11111111111111111", "secret/../a+10", "'secret'+1",
                     "secret+-1", "+", "\"\"+1", "...+1", "\"$secret\"+1", "secret\u{0}".replacingOccurrences(of: "\u{0}", with: "\u{202E}") + "+1"]
        for text in texts {
            let list = try list("<CheatEntries>\(entry("Row", address: text))</CheatEntries>")
            let row = try XCTUnwrap(list.rows.first)
            XCTAssertEqual(row.place, .holdsScript, text)
            XCTAssertEqual(row.marks, [.holdsScript], text)
            XCTAssertTrue(row.content.data == nil, text)
            XCTAssertEqual(list.summary.marks, [.holdsScript: 1], text)
            XCTAssertFalse("\(list) \(String(decoding: try list.file().written(), as: UTF8.self))".contains("ecret"), text)
        }
        XCTAssertEqual(try rows(entry("a", address: " ")).first?.marks, [.noAddress])
        XCTAssertEqual(ForeignListWords.mark(.holdsScript), "Holds script, was not run.")
    }

    func testStepsAreTurnedRoundAndOneThatIsNoneEndsThePointer() throws {
        func place(_ steps: [String], _ address: String = "game.exe+10") throws -> ForeignPlace? {
            try rows(entry("a", "<Offsets>" + steps.map { "<Offset>\($0)</Offset>" }.joined() + "</Offsets>", address: address)).first?.place
        }
        XCTAssertEqual(try place(["8", "0x1C", "-F0"]),
                       .pointer(.library(.named("game.exe"), distance(0x10)), steps: [distance(-0xF0), distance(0x1C), distance(8)]))
        XCTAssertEqual(try place([]), .at(.library(.named("game.exe"), distance(0x10))))
        for bad in ["os.exit()", "", "secretStep", "8+8", "--8", "+8", "11111111111111111"] { XCTAssertEqual(try place(["8", bad, "4"]), .holdsScript, bad) }
        XCTAssertEqual(try place(["8"], "secretBase"), .holdsScript)
        XCTAssertEqual(try place(["8"], ""), .missing)
        let row = try XCTUnwrap(try rows(entry("a", "<Offsets><Offset Interval=\"5\">8</Offset></Offsets>")).first)
        XCTAssertEqual(row.marks, [])
        XCTAssertEqual(row.content.data, KeptData(place: .address(0x1A20), kind: .uint32, show: .usual, path: KeptPath([distance(8)])))
        XCTAssertEqual(try list("<CheatEntries>\(entry("a", "<Offsets><Offset Interval=\"5\">8</Offset></Offsets>"))</CheatEntries>").summary.parts, [.option: 1])
    }

    /// Texts, rows of bytes, pointers and distances from the row above are rows like any other, and go through our file.
    func testTextsBytesPointersAndDistancesAreOwnRows() throws {
        let steps = "<Offsets><Offset>8</Offset><Offset>F0</Offset></Offsets>"
        let foreign = try list("<CheatEntries>" + entry("Text", "<Length>16</Length><ZeroTerminate>1</ZeroTerminate><ShowAsHex>1</ShowAsHex>", type: "String")
            + entry("Wide", "<Length>16</Length><Unicode>1</Unicode>" + steps, type: "String")
            + "<CheatEntry><Description>Bytes</Description><VariableType>Array of byte</VariableType><ByteLength>4</ByteLength><Address>20</Address><CheatEntries>"
            + entry("After", address: "+8") + entry("Before", steps, address: " -1C ") + "</CheatEntries></CheatEntry></CheatEntries>")
        let path = KeptPath([distance(0xF0), distance(8)])
        let wanted = [
            KeptData(place: .address(0x1A20), kind: .text(.utf8, try XCTUnwrap(KeptLength(16)), isEnded: true)),
            KeptData(place: .address(0x1A20), kind: .text(.utf16, try XCTUnwrap(KeptLength(32)), isEnded: false), path: path),
            KeptData(place: .address(0x20), kind: .bytes(try XCTUnwrap(KeptLength(4)))),
            KeptData(place: .afterParent(distance(8)), kind: .uint32),
            KeptData(place: .afterParent(distance(-0x1C)), kind: .uint32, show: .usual, path: path),
        ]
        XCTAssertEqual(foreign.file().lines.map(\.content.data), wanted)
        XCTAssertEqual(foreign.file().lines.map(\.content.extra), wanted.map { _ in KeptExtra() })
        XCTAssertEqual([foreign.summary.whole, foreign.summary.marks.count], [5, 0])
        XCTAssertEqual(try KeptFile(reading: foreign.file().written()), foreign.file())
    }

    func testMorePointersThanWeHoldKeepTheMark() throws {
        var limits = ForeignListLimits()
        limits.steps = 65
        let steps = "<Offsets>" + String(repeating: "<Offset>8</Offset>", count: 65) + "</Offsets>"
        let list = try ForeignList(reading: Array("<CheatTable><CheatEntries>\(entry("a", steps))</CheatEntries></CheatTable>".utf8), limits: limits)
        XCTAssertEqual(list.rows.first?.marks, [.pointer])
        XCTAssertTrue(list.rows.first?.content.data == nil)
    }

    // MARK: What could run something

    func testNothingComesSwitchedOnHeldOrWithALiveKey() throws {
        let state = "<LastState Value=\"77\" RealAddress=\"1234\" Activated=\"1\"/>"
        let keys = """
            <Hotkeys><Hotkey Active="1" OnlyWhileDown="1"><Action>Toggle Activation</Action><Keys><Key>17</Key><Key>112</Key><Key>65</Key><Key>250</Key><Key>secret</Key></Keys>
            <Value>4711</Value><Description>"Give"</Description><ID>0</ID><ActivateSound TTS="1">secretSound') os.exit()</ActivateSound></Hotkey></Hotkeys>
            """
        let options = "<Options moHideChildren=\"1\" moActivateChildrenAsWell=\"1\" moBindActivation=\"1\"/>"
        let list = try list("<CheatEntries>\(entry("Health", state + keys + options))</CheatEntries>")
        let plain = try self.list("<CheatEntries>\(entry("Health"))</CheatEntries>")
        // #3508: what it does to rows below it comes too; that holds and writes nothing by itself.
        XCTAssertEqual(list.rows.map(\.below), [[.holds, .letsGo, .hides]])
        XCTAssertEqual(list.file().lines.map { var row = $0.content; row.below = []; return row }, plain.file().lines.map(\.content))
        XCTAssertEqual(list.file().values, [:])
        XCTAssertEqual(list.file().lines.last?.content.extra, KeptExtra())
        XCTAssertEqual(list.keys, [ForeignKeys(row: 0, keys: ["Control", "F1", "A", "Key 250", "Unknown key"], title: "Give")])
        XCTAssertEqual(list.summary.parts, [.savedValue: 1, .keys: 1, .sound: 1])
        for word in ["ecret", "4711", "1234", "77"] { XCTAssertFalse("\(list)".contains(word), word) }
    }

    /// #3529: each part was joined to a copy of all before it, and looked for in them.
    func testVeryManyNotes() throws {
        let many = (0..<100_000).map { "<Comments>\($0 % 90_000)</Comments>" }.joined()
        XCTAssertTrue(try list(many).notes == (0..<90_000).map(String.init).joined(separator: "\n\n"), "each once, in its order")
    }

    func testNotesComeOnceAndUpToTheLimit() throws {
        func notes(_ parts: [String], most: Int = 1_000) throws -> String {
            var limits = ForeignListLimits()
            limits.text = most
            return try ForeignList(reading: Array("<CheatTable>\(parts.map { "<Comments>\($0)</Comments>" }.joined())</CheatTable>".utf8), limits: limits).notes
        }
        let parts = ["a\n\nb", "b", " \n", "a\n\nb", "c", "a"]
        XCTAssertEqual(try notes(parts), "a\n\nb\n\nc")
        XCTAssertEqual(try notes(parts), parts.reduce("") { KeptFrame.joined($0, $1) }, "as two lists are put together")
        XCTAssertEqual(try notes(["a", "b", "a", "b"], most: 4), "a\n\nb", "what comes twice takes no room")
        XCTAssertThrowsError(try notes(["a", "b", "c"], most: 4)) { XCTAssertEqual(($0 as? ForeignListFault)?.reason, .tooLong(limit: 4)) }
        XCTAssertThrowsError(try notes(["a", "bc"], most: 4), "with the empty line between") { XCTAssertEqual(($0 as? ForeignListFault)?.reason, .tooLong(limit: 4)) }
    }

    func testScriptsAndNotesAreTextToLookAt() throws {
        let list = try list("""
            <CheatEntries>\(entry("Cheat", "<AssemblerScript Async=\"1\">[ENABLE]\r\nalloc(x,&lt;1&gt;)\n<![CDATA[<b>&amp;]]></AssemblerScript>", type: "Auto Assembler Script"))</CheatEntries>
            <LuaScript>print(1)</LuaScript><LuaScript><LuaScriptEntry Name="Tab">print(2)</LuaScriptEntry><LuaScriptEntry Name="Empty"> </LuaScriptEntry></LuaScript>
            <Comments>First\r\nsecond</Comments>
            """)
        XCTAssertEqual(list.scripts, [ForeignText(row: 0, title: "Cheat", text: "[ENABLE]\nalloc(x,<1>)\n<b>&amp;"),
                                      ForeignText(row: nil, title: "", text: "print(1)"), ForeignText(row: nil, title: "Tab", text: "print(2)")])
        XCTAssertEqual(list.notes, "First\nsecond")
        XCTAssertEqual(list.summary.parts, [.script: 1, .tableScript: 2, .option: 1])
        let own = String(decoding: try list.file().written(), as: UTF8.self)
        XCTAssertTrue(own.contains("First\\nsecond"))
        XCTAssertFalse(own.contains("print") || own.contains("alloc"))
        XCTAssertEqual(list.file().lines.first?.content.extra.fields, ["marks": .array([.text("script")])])
    }

    // MARK: Summary

    func testEveryPartOfTheListIsCounted() throws {
        let list = try list("""
            <Files><File0 Name="a.bin" Encoding="Ascii85">secretPacked</File0><File1 Name="b">x</File1></Files>
            <Forms><MyForm Class="TForm" Encoding="Ascii85">secretPacked</MyForm></Forms>
            <CheatEntries>\(group("G", entry("Whole") + entry("P", "<Offsets><Offset>8</Offset></Offsets>", type: "String") + entry("S", address: "secret()") + entry("N", address: "")))</CheatEntries>
            <CheatCodes><CodeEntry GroupHeader="1" Color="FF"><Description>d</Description><AddressString>secret</AddressString><Before><Byte>90</Byte></Before>
            <Actual><Byte>90</Byte></Actual><After><Byte>90</Byte></After></CodeEntry></CheatCodes>
            <UserdefinedSymbols><SymbolEntry><Name>secret</Name><Address>10</Address></SymbolEntry><SymbolEntry/></UserdefinedSymbols>
            <Structures StructVersion="2"><Structure Name="secret" AutoFill="0"><Elements><Element Offset="0" Vartype="4 Bytes"/></Elements></Structure></Structures>
            <DisassemblerComments><DisassemblerComment><Address>10</Address><Comment>secret</Comment><Header>h</Header></DisassemblerComment></DisassemblerComments>
            <Signature><SignedHash HashSize="1">secret</SignedHash><PublicKey Size="1">secret</PublicKey></Signature>
            <Strange><Inner/></Strange><Strange/><Structures><Odd/></Structures>
            """)
        let summary = list.summary
        XCTAssertEqual([summary.rows, summary.groups, summary.whole, summary.pointers], [5, 1, 1, 0])
        XCTAssertEqual(summary.marks, [.text: 1, .holdsScript: 1, .noAddress: 1])
        XCTAssertEqual(summary.parts, [.file: 2, .form: 1, .code: 1, .ownName: 2, .structure: 1, .comment: 1, .signature: 1])
        XCTAssertEqual(summary.unknown, [.init(name: "Strange", count: 2), .init(name: "Odd", count: 1)])
        XCTAssertFalse("\(list)".contains("ecret"))
        let lines = ForeignListWords.lines(summary, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(lines, [
            "Rows: 5", "Groups: 1", "Rows with address and type: 1", "1 × Holds script, was not run.", "1 × Has no address.",
            "1 × Is a text of a length or an encoding that the list cannot hold.",
            "Windows, not opened: 1", "Files inside, not unpacked: 2", "Signatures, not checked: 1", "Places in code, left out: 1",
            "Own names for addresses, left out: 2", "Structures, left out: 1", "Comments in code, left out: 1",
            "Unknown part \"Strange\": 2", "Unknown part \"Odd\": 1",
        ])
    }

    func testTwentyUnknownNamesAndTheRestAsANumber() throws {
        let list = try list((0..<25).map { "<X\($0)/>" }.joined() + "<X0/>")
        XCTAssertEqual(list.summary.unknown.map(\.name), (0..<20).map { "X\($0)" })
        XCTAssertEqual(list.summary.unknown.first?.count, 2)
        XCTAssertEqual(list.summary.moreUnknown, 5)
        XCTAssertEqual(ForeignListWords.lines(list.summary, locale: Locale(identifier: "en_US")).last, "Other unknown parts: 5")
    }

    func testUnknownPartsInsideOfRowsAndTextsAreNamed() throws {
        let list = try list("<CheatEntries>\(entry("a", "<New>1</New><Length>1<Deep>2</Deep>2</Length>", type: "String"))<Odd/></CheatEntries>")
        XCTAssertEqual(list.summary.unknown.map(\.name), ["New", "Deep", "Odd"])
        XCTAssertEqual(list.rows.first?.kind, .text(length: 12, isWide: false, isEnded: false, hasCodePage: false))
    }

    func testANewerVersionIsReadAndSaid() throws {
        func isNewer(_ version: String) throws -> Bool {
            try ForeignList(reading: Array("<CheatTable\(version)/>".utf8)).summary.isNewer
        }
        XCTAssertFalse(try isNewer(""))
        XCTAssertFalse(try isNewer(" CheatEngineTableVersion=\"45\""))
        XCTAssertTrue(try isNewer(" CheatEngineTableVersion=\"46\""))
        XCTAssertFalse(try isNewer(" CheatEngineTableVersion=\"99999999999999999999\""))
    }

    // MARK: Taking over

    func testAChosenPartComesWithTheRowsAboveIt() throws {
        let list = try list("<CheatEntries>" + group("A", entry("a") + group("B", entry("b1") + entry("b2")) + entry("c")) + entry("d") + group("E", entry("e"))
            + "</CheatEntries><Comments>Note</Comments>")
        func names(_ chosen: Set<Int>) -> [String] { list.file(taking: chosen).lines.map { "\($0.depth)\($0.content.name)" } }
        XCTAssertEqual(list.rows.map(\.name), ["A", "a", "B", "b1", "b2", "c", "d", "E", "e"])
        XCTAssertEqual(names([4]), ["0A", "1B", "2b2"])
        XCTAssertEqual(names([3, 5]), ["0A", "1B", "2b1", "1c"])
        XCTAssertEqual(names([0]), ["0A"])
        XCTAssertEqual(names([6, 8]), ["0d", "0E", "1e"])
        XCTAssertEqual(names([-1, 99]), [])
        XCTAssertEqual(names(Set(list.rows.indices)), list.file().lines.map { "\($0.depth)\($0.content.name)" })
        XCTAssertEqual(list.file(taking: [4]).frame.notes, "")
        XCTAssertEqual(list.file().frame.notes, "Note")
    }

    func testOurOwnListOpensAndMergesIt() throws {
        let foreign = try list("<CheatEntries>" + group("Player", entry("Health") + entry("Name", type: "String")) + "</CheatEntries><Comments>Theirs</Comments>").file()
        var list = KeptList()
        try list.open(foreign)
        XCTAssertEqual(KeptFile(list), foreign)
        XCTAssertEqual(try KeptFile(reading: foreign.written()), foreign)
        var other = KeptList()
        try other.add([KeptContent(name: "Mine", data: KeptData(place: .address(1), kind: .int8))])
        try other.setNotes("Mine")
        let plan = try other.merged(with: foreign)
        XCTAssertEqual([plan.added, plan.same, plan.other], [3, 0, 0])
        try other.merge(plan)
        XCTAssertEqual(other.count, 4)
        XCTAssertEqual(other.frame.notes, "Mine\n\nTheirs")
        XCTAssertEqual(try list.merged(with: foreign).added, 0)
    }
}

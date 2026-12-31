import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3399: which files are read at all, and that a broken or hostile one ends in a plain sentence.
final class ProcessMemoryForeignListXMLTests: XCTestCase {
    /// Also for the window that opens it (#3444).
    static let sample = """
        <?xml version="1.0" encoding="utf-8"?>
        <!-- made by hand -->
        <CheatTable CheatEngineTableVersion="45">
          <CheatEntries>
            <CheatEntry>
              <ID>0</ID>
              <Description>"Größe &amp; 🚀"</Description>
              <Color>0000FF</Color>
              <VariableType>4 Bytes</VariableType>
              <Address>game.exe+1A20</Address>
              <Offsets><Offset>8</Offset></Offsets>
            </CheatEntry>
          </CheatEntries>
          <LuaScript><![CDATA[if a < b then end]]></LuaScript>
          <Comments>Note</Comments>
        </CheatTable>
        """

    private var sample: String { Self.sample }

    private func fault(_ bytes: [UInt8], _ limits: ForeignListLimits = ForeignListLimits()) -> ForeignListFault? {
        do throws(ForeignListFault) { _ = try ForeignList(reading: bytes, limits: limits) } catch { return error }
        return nil
    }

    private func fault(_ text: String, _ limits: ForeignListLimits = ForeignListLimits()) -> ForeignListFault? { fault(Array(text.utf8), limits) }

    private func reason(_ text: String, _ limits: ForeignListLimits = ForeignListLimits()) -> ForeignListFault.Reason? { fault(text, limits)?.reason }

    private func wide(_ text: String, isBig: Bool, hasMark: Bool = true) -> [UInt8] {
        ((hasMark ? [0xFEFF] : []) + Array(text.utf16)).flatMap { unit -> [UInt8] in
            let high = UInt8(unit >> 8), low = UInt8(unit & 0xFF)
            return isBig ? [high, low] : [low, high]
        }
    }

    private func entries(_ inside: String) -> String { "<CheatTable><CheatEntries>\(inside)</CheatEntries></CheatTable>" }

    func testOnlyWhatStandsInItCounts() {
        XCTAssertNil(fault(sample))
        XCTAssertNil(fault("<CheatTable/>"))
        XCTAssertNil(fault("\n <CheatTable></CheatTable>\n<!-- end --><?word?>\n"))
        for text in ["", " \n", "{\"format\": \"Process Lab list\"}", "CheatTable", "\u{1}\u{2}packed", "PK\u{3}\u{4}"] {
            XCTAssertEqual(fault(text), ForeignListFault(line: nil, reason: .notReadable), text)
        }
        XCTAssertEqual(fault([0x78, 0xDA, 0xFF, 0xFE, 0x80]), ForeignListFault(line: nil, reason: .notReadable))
        for text in ["<html/>", "<cheattable/>", "<x><CheatTable/></x>", "<plist version=\"1.0\"></plist>"] {
            XCTAssertEqual(fault(text), ForeignListFault(line: nil, reason: .notAList), text)
        }
    }

    // MARK: Encoding

    func testBothEncodingsGiveTheSameList() throws {
        let list = try ForeignList(reading: Array(sample.utf8))
        XCTAssertEqual(list.rows.first?.name, "Größe & 🚀")
        XCTAssertEqual(list.scripts.first?.text, "if a < b then end")
        XCTAssertEqual(try ForeignList(reading: [0xEF, 0xBB, 0xBF] + Array(sample.utf8)), list)
        let other = sample.replacingOccurrences(of: "utf-8", with: "UTF-16")
        for isBig in [true, false] {
            XCTAssertEqual(try ForeignList(reading: wide(other, isBig: isBig)), list)
            XCTAssertEqual(try ForeignList(reading: wide(other, isBig: isBig, hasMark: false)), list)
        }
    }

    func testOtherEncodingsAreRefused() {
        for name in ["windows-1252", "ISO-8859-1", "utf-16", "utf-7", ""] {
            XCTAssertEqual(reason(sample.replacingOccurrences(of: "utf-8", with: name)), .encoding, name)
        }
        XCTAssertEqual(fault(wide(sample, isBig: false))?.reason, .encoding, "says UTF-8 and is not")
        XCTAssertEqual(fault(Array("<CheatTable>".utf8) + [0xE4] + Array("</CheatTable>".utf8))?.reason, .encoding)
        XCTAssertEqual(fault(wide("<CheatTable>", isBig: false) + [0x00, 0xD8] + wide("</CheatTable>", isBig: false, hasMark: false))?.reason, .encoding)
        XCTAssertEqual(fault([0xFF, 0xFE, 0, 0, 0x3C, 0, 0, 0])?.reason, .encoding)
        XCTAssertEqual(fault([0, 0, 0xFE, 0xFF, 0, 0, 0, 0x3C])?.reason, .encoding)
    }

    // MARK: Hostile

    func testADocumentTypeOrAnEntityIsRefused() {
        let bomb = "<!DOCTYPE CheatTable [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;\">]>\n<CheatTable><Comments>&b;</Comments></CheatTable>"
        XCTAssertEqual(fault(bomb), ForeignListFault(line: 1, reason: .declares))
        for text in ["<!DOCTYPE CheatTable><CheatTable/>", "<!DOCTYPE CheatTable SYSTEM \"file:///Users/example/a.dtd\"><CheatTable/>",
                     "<?xml version=\"1.0\"?><!DOCTYPE CheatTable PUBLIC \"a\" \"http://example.invalid/a\"><CheatTable/>",
                     "<CheatTable><!ENTITY a \"b\"></CheatTable>", "<CheatTable><Comments>&other;</Comments></CheatTable>", "<CheatTable a=\"&other;\"/>",
                     "<CheatTable/><!DOCTYPE a>"] {
            XCTAssertEqual(reason(text), .declares, text)
        }
    }

    func testAFileCutAnywhereIsDamagedAndNeverRead() {
        for bytes in [Array(sample.utf8), wide(sample.replacingOccurrences(of: "utf-8", with: "utf-16"), isBig: false)] {
            for end in stride(from: 0, to: bytes.count, by: 10) {
                let found = fault(Array(bytes[..<end]))?.reason
                let known: [ForeignListFault.Reason] = end < 10 ? [.notReadable] : [.damaged, .encoding]
                XCTAssertTrue(found.map(known.contains) ?? false, "\(end): \(String(describing: found))")
            }
        }
    }

    func testBrokenOnesAreRefusedWithTheirLine() {
        XCTAssertEqual(fault("<CheatTable>\n\n<Files></File></CheatTable>")?.line, 3)
        for text in ["<CheatTable>", "<CheatTable", "<CheatTable></CheatTables>", "<CheatTable a></CheatTable>", "<CheatTable a=b/>", "<CheatTable a=\"<\"/>",
                     "<CheatTable a=\"b/>", "<CheatTable><1/></CheatTable>", "<CheatTable>&amp</CheatTable>", "<CheatTable>&#0;</CheatTable>",
                     "<CheatTable>&#xD800;</CheatTable>", "<CheatTable>&#x110000;</CheatTable>", "<CheatTable>&#99999999999;</CheatTable>", "<CheatTable>&#+65;</CheatTable>",
                     "<CheatTable>&;</CheatTable>", "<CheatTable>\u{1}</CheatTable>", "<CheatTable><!-- </CheatTable>", "<CheatTable><![CDATA[ </CheatTable>",
                     "<CheatTable><![CDATA[\u{0}]]></CheatTable>", "<CheatTable / >", "<", "< CheatTable/>", "<!", "</CheatTable>"] {
            XCTAssertEqual(reason(text), .damaged, text)
        }
        XCTAssertEqual(reason("<CheatTable a=\"1\" a=\"2\"/>"), .twice)
        for part in ["<Address>1</Address>", "<Description/>", "<Offsets/>", "<AssemblerScript>a</AssemblerScript>"] {
            XCTAssertEqual(reason(entries("<CheatEntry>\(part)\(part)</CheatEntry>")), .twice, part)
        }
    }

    func testNothingStandsBehindTheList() {
        for text in ["<CheatTable/><CheatTable/>", "<CheatTable></CheatTable>text", "<CheatTable/><a/>", "<CheatTable/></CheatTable>"] {
            XCTAssertEqual(reason(text), .afterEnd, text)
        }
    }

    // MARK: Limits

    func testTenThousandPartsDeep() {
        for part in ["a", "CheatEntries"] {
            let text = "<CheatTable>" + String(repeating: "<\(part)>", count: 10_000) + String(repeating: "</\(part)>", count: 10_000) + "</CheatTable>"
            XCTAssertEqual(reason(text), .nested(limit: 144), part)
        }
        let rows = "<CheatTable>" + String(repeating: "<CheatEntries><CheatEntry>", count: 5_000)
        XCTAssertEqual(reason(rows), .tooDeep(limit: 64))
        let allowed = "<CheatTable>" + String(repeating: "<CheatEntries><CheatEntry>", count: 64) + String(repeating: "</CheatEntry></CheatEntries>", count: 64) + "</CheatTable>"
        XCTAssertEqual(try? ForeignList(reading: Array(allowed.utf8)).rows.count, 64)
    }

    func testANameOfTenMegabytes() {
        let long = String(repeating: "a", count: 10_000_000)
        XCTAssertEqual(fault("<CheatTable><CheatEntries>\n<CheatEntry><Description>\(long)</Description></CheatEntry></CheatEntries></CheatTable>"),
                       ForeignListFault(line: 2, reason: .tooLong(limit: 1_000_000)))
        XCTAssertEqual(reason("<CheatTable a=\"\(long)\"/>"), .tooLong(limit: 1_000_000))
        XCTAssertEqual(reason("<\(long)/>"), .tooLong(limit: 200))
        // Not kept, so only the size of the file counts.
        XCTAssertNil(fault("<CheatTable><Files><File0>\(long)</File0></Files></CheatTable>"))
    }

    func testEveryLimitIsTheLastThatPasses() {
        var limits = ForeignListLimits()
        limits.bytes = 13
        XCTAssertNil(fault("<CheatTable/>", limits))
        XCTAssertEqual(reason("<CheatTable/> ", limits), .tooLarge(limit: 13))
        limits = ForeignListLimits()
        limits.rows = 2
        XCTAssertNil(fault(entries("<CheatEntry/><CheatEntry/>"), limits))
        XCTAssertEqual(reason(entries("<CheatEntry/><CheatEntry/><CheatEntry/>"), limits), .tooManyRows(limit: 2))
        limits = ForeignListLimits()
        limits.parts = 3
        XCTAssertNil(fault("<CheatTable><a/><a/></CheatTable>", limits))
        XCTAssertEqual(reason("<CheatTable><a/><a/><a/></CheatTable>", limits), .tooManyParts(limit: 3))
        limits = ForeignListLimits()
        limits.attributes = 2
        XCTAssertNil(fault("<CheatTable a=\"\" b=\"\"/>", limits))
        XCTAssertEqual(reason("<CheatTable a=\"\" b=\"\" c=\"\"/>", limits), .tooManyAttributes(limit: 2))
        limits = ForeignListLimits()
        limits.text = 4
        for text in ["abcd", "ab&lt;d", "<![CDATA[abcd]]>"] {
            XCTAssertNil(fault("<CheatTable><Comments>\(text)</Comments></CheatTable>", limits), text)
            XCTAssertEqual(reason("<CheatTable><Comments>\(text)e</Comments></CheatTable>", limits), .tooLong(limit: 4), text)
        }
        XCTAssertEqual(reason("<CheatTable><Comments>ab</Comments><Comments>cd</Comments></CheatTable>", limits), .tooLong(limit: 4))
        limits = ForeignListLimits()
        limits.steps = 1
        XCTAssertNil(fault(entries("<CheatEntry><Offsets><Offset/></Offsets></CheatEntry>"), limits))
        XCTAssertEqual(reason(entries("<CheatEntry><Offsets><Offset/><Offset/></Offsets></CheatEntry>"), limits), .tooManyParts(limit: 1))
    }

    /// The time is only written down.
    func testFiftyThousandRows() throws {
        let row = "<CheatEntry><ID>1</ID><Description>\"Row\"</Description><VariableType>4 Bytes</VariableType><Address>game.exe+1A20</Address></CheatEntry>\n"
        let bytes = Array(entries(String(repeating: row, count: 50_000)).utf8)
        let start = ContinuousClock.now
        let list = try ForeignList(reading: bytes)
        print("TIME 50000 rows, \(bytes.count) bytes: \(ContinuousClock.now - start)")
        XCTAssertEqual(list.summary.whole, 50_000)
        // Our own list takes fewer and says so.
        var own = KeptList()
        XCTAssertThrowsError(try own.open(list.file())) { XCTAssertEqual($0 as? KeptRefusal, .tooManyRows(limit: 10_000)) }
        XCTAssertEqual(own.count, 0)
    }

    // MARK: Words

    func testEveryFaultAndMarkHasItsOwnPlainSentence() {
        let english = Locale(identifier: "en_US")
        let reasons: [ForeignListFault.Reason] = [.notReadable, .notAList, .encoding, .declares, .damaged, .twice, .afterEnd, .tooLarge(limit: 50_000_000),
                                                  .nested(limit: 1), .tooManyParts(limit: 1), .tooManyAttributes(limit: 1), .tooLong(limit: 1),
                                                  .tooManyRows(limit: 1), .tooDeep(limit: 1)]
        let texts = reasons.map { ForeignListWords.fault(ForeignListFault(line: nil, reason: $0), locale: english) } + ForeignMark.allCases.map(ForeignListWords.mark)
        XCTAssertEqual(Set(texts).count, texts.count)
        for text in texts { XCTAssertTrue(text.hasSuffix(".") && text.count < 90 && !text.lowercased().contains("cheat"), text) }
        XCTAssertEqual(ForeignListWords.fault(ForeignListFault(line: 1_234, reason: .damaged), locale: english), "Line 1,234: The file is damaged or not complete.")
        var summary = ForeignSummary()
        for part in ForeignPart.allCases { summary.add(part) }
        XCTAssertEqual(Set(ForeignListWords.lines(summary, locale: english)).count, 3 + ForeignPart.allCases.count)
    }
}

import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3230: numbers as a language writes them. The language is always given, never the Mac's own.
@MainActor
final class ProcessDigitsTests: XCTestCase {
    private let english = ProcessDigits(Locale(identifier: "en_US")), bulgarian = ProcessDigits(Locale(identifier: "bg_BG"))
    private static let space = "\u{A0}"

    func testGroupsAndTheDecimalSign() {
        for (text, en, bg) in [("12.50%", "12.50%", "12,50%"), ("999", "999", "999"), ("1023 KB", "1,023 KB", "1023 KB"),
                               ("12345.6 MB/s", "12,345.6 MB/s", "12\(Self.space)345,6 MB/s"), ("1234567", "1,234,567", "1\(Self.space)234\(Self.space)567"),
                               ("0:12.34", "0:12.34", "0:12,34"), ("\u{2212}4.5 GB", "\u{2212}4.5 GB", "\u{2212}4,5 GB"), ("", "", ""),
                               ("Shared by 3 programs. 5.", "Shared by 3 programs. 5.", "Shared by 3 programs. 5.")] {
            XCTAssertEqual(english.dress(text), en)
            XCTAssertEqual(bulgarian.dress(text), bg)
            XCTAssertEqual(ProcessDigits.plain.dress(text), text)
        }
    }

    /// Against the system's own formatter, in languages with other groups and other digits too.
    func testAsTheSystemWritesThem() {
        for name in ["en_US", "bg_BG", "de_DE", "en_IN", "es_ES", "ar_EG", "de_CH"] {
            let locale = Locale(identifier: name), format = NumberFormatter(), digits = ProcessDigits(locale)
            format.locale = locale
            format.numberStyle = .decimal
            (format.minimumFractionDigits, format.maximumFractionDigits) = (2, 2)
            for value in [0, 7.25, 123.5, 1_234.5, 12_345.75, 123_456, 1_234_567.25, 123_456_789] {
                XCTAssertEqual(digits.dress(String(format: "%.2f", value)), format.string(from: value as NSNumber), "\(name) \(value)")
            }
        }
    }

    private func item(_ row: ProcessRow) -> FlatRow { FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false) }

    func testCellsAreDressedAndCopiesAreNot() {
        let row = item(fakeProcess(12_345, parent: 23_456, name: "tool 1.5 of 12345", cpu: 0.125 * ProcessFormat.cores, memory: 3 << 29))
        func cell(_ column: ProcessColumn, _ digits: ProcessDigits) -> String { ProcessCellContent(row, column, digits).text }
        XCTAssertEqual([cell(.memory, english), cell(.memory, bulgarian)], ["1.5 GB", "1,5 GB"])
        XCTAssertEqual([cell(.cpuOfMac, english), cell(.cpuOfMac, bulgarian)], ["12.50%", "12,50%"])
        XCTAssertEqual([cell(.pid, bulgarian), cell(.parentPID, english)], ["12345", "23456"], "a number that is a name")
        XCTAssertEqual(cell(.name, bulgarian), "tool 1.5 of 12345", "what others wrote stays")
        XCTAssertEqual(cell(.started, bulgarian), row.text(.started), "a date is written by the system")
        XCTAssertEqual([row.text(.memory), row.text(.cpuOfMac)], ["1.5 GB", "12.50%"], "what is copied and saved")
        XCTAssertTrue(ProcessCellContent.spoken(row, nil, bulgarian).contains("CPU 12,50%"))
    }

    func testTheFooter() {
        let numbers = ProcessStatusNumbers()
        numbers.style = bulgarian
        numbers.take(ProcessTotals(cpu: 0.125, memory: 3 * 1_073_741_824 / 2, memorySize: 3 * 1_073_741_824, diskRead: 2_500_000), disk: true)
        let leader = ProcessLeader(id: ProcessIdentity(pid: 12_345, startSeconds: 1, startMicroseconds: 0), name: "tool 1.5", value: 0.255)
        numbers.take(ProcessListNumbers(topCPU: leader))
        XCTAssertEqual(ProcessStatusBar.fields(numbers, selected: 0, on: [.cpu, .used, .diskRead, .topCPU]).map(\.text),
                       ["CPU usage: 12,50%", "Physical memory: 1,5 GB (50,00%)", "Disk read: 2,5 MB/s", "Highest CPU: tool 1.5 (12345): 25,50%"])
    }

    /// The window hands its language to the header, the cells and what VoiceOver says.
    func testTheTable() async {
        let mac = FakeTotals(), feed = ProcessFeed([fakeProcess(1, memory: 3 << 29)])
        mac.used = 17 << 29
        let model = feed.model(columns: [.name, .memory], totals: mac.book())
        model.numbers = bulgarian
        let controller = ProcessTableController(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 404), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scroll
        defer { model.stop(); window.contentView = nil }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        window.contentView?.layoutSubtreeIfNeeded()
        let header = controller.table.tableColumns.last?.headerCell
        XCTAssertEqual(header?.representedObject as? String, "8,5 GB")
        XCTAssertEqual(header?.accessibilityLabel()?.contains("8,5 GB"), true)
        XCTAssertEqual((controller.table.view(atColumn: 1, row: 0, makeIfNecessary: false) as? ProcessCell)?.label.stringValue, "1,5 GB")
    }

    func testTheTipsOfTheNumbers() {
        var session = ProcessRowSession(name: "api 1.5", master: ProcessIdentity(pid: 1, startSeconds: 1, startMicroseconds: 0))
        (session.programs, session.memory) = (2, 3 * 536_870_912)
        XCTAssertEqual(session.tip(in: bulgarian), "api 1.5: 2 programs, 1,5 GB together")
        XCTAssertEqual(session.tip, "api 1.5: 2 programs, 1.5 GB together")
    }

    func testATinyCPUIsNotNone() {
        func cell(_ cpu: Double, _ column: ProcessColumn, _ digits: ProcessDigits) -> String { ProcessCellContent(item(fakeProcess(1, cpu: cpu)), column, digits).text }
        let share = ProcessFormat.cores
        for (cpu, en, bg) in [(0.0, "0.00%", "0,00%"), (0.000_001 * share, "<0.01%", "<0,01%"), (0.000_09 * share, "<0.01%", "<0,01%"), (0.000_2 * share, "0.02%", "0,02%")] {
            XCTAssertEqual(cell(cpu, .cpuOfMac, english), en)
            XCTAssertEqual(cell(cpu, .cpuOfMac, bulgarian), bg)
        }
        XCTAssertEqual(cell(0.004, .cpu, english), "<1%")
        XCTAssertEqual(item(fakeProcess(1, cpu: 0.000_001 * share)).text(.cpuOfMac), "0.00%", "copied as before")
        let sorted = ProcessColumn.cpuOfMac.spec.ordered([fakeProcess(1), fakeProcess(2, cpu: 0.000_001 * share), fakeProcess(3)], false, [:])
        XCTAssertEqual(sorted.first?.id.pid, 2, "what looks larger stands higher")
    }
}

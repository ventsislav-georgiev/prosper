// #3652: the text of fs_usage becomes lines. Every text here is made up, but for the one real line; the tool is never started.

import Foundation
@testable import StatsCore
import XCTest

final class DiskLinesTests: XCTestCase {
    static let real = "16:18:16.462642    WrData[AN]      D=0x0199a085  B=0x40000  /dev/disk3s1  /private/var/tmp/prosper-trial.m9zslt/disk.bin"
        + String(repeating: " ", count: 150) + "0.000079 W child-plain.39165917"

    static func line(_ call: String = "RdData[A]", bytes: String = "B=0x1000", device: String = "disk3s5", path: String = "", seconds: String = "0.000146 W", who: String = "cat.77") -> String {
        "10:00:00.123456    \(call)       D=0x0a6c8ee0  \(bytes)  /dev/\(device)  \(path)          \(seconds) \(who)"
    }
    private func read(_ text: String) -> DiskLine? { read(Array(text.utf8)) }
    private func read(_ bytes: [UInt8]) -> DiskLine? { bytes.withUnsafeBufferPointer { DiskLine.read($0) } }

    func testTheRealLine() {
        XCTAssertEqual(read(Self.real), DiskLine(isWrite: true, bytes: 0x40000, seconds: 0.000079, device: "disk3s1",
                                                 path: "/private/var/tmp/prosper-trial.m9zslt/disk.bin", thread: 39_165_917, name: "child-plain"))
    }

    func testEachKindOfCall() {
        // call: writes, meta, paging
        let calls: [(String, Bool, Bool, Bool)] = [("RdData", false, false, false), ("WrData", true, false, false), ("RdMeta", false, true, false),
                                                   ("WrMeta", true, true, false), ("PgIn", false, false, true), ("PgOut", true, false, true)]
        for (call, isWrite, isMeta, isPaging) in calls {
            for letters in ["[A]", "[SN]", "[ANT1P]"] {
                XCTAssertEqual(read(Self.line(call + letters)), DiskLine(isWrite: isWrite, isMeta: isMeta, isPaging: isPaging, bytes: 4_096, seconds: 0.000146,
                                                                         device: "disk3s5", thread: 77, name: "cat"), call + letters)
            }
        }
        for call in ["RdChunkCS[A]", "open", "WrData", "[A]", "WrData[A"] { XCTAssertTrue(read(Self.line(call)) == nil, call) }
    }

    func testAPathThatLooksLikeTheRest() {
        for path in ["/a b/c   d.txt", "/B=0x10", "/x B=0x10 y", "/x 0.000079 y", "/x  0.000079 W other.12", "/dev/disk9 /x", "/a\tb\r", ">cut/in front", "/é/日本"] {
            let found = read(Self.line(path: path))
            XCTAssertEqual(found?.path, path)
            XCTAssertEqual(found?.bytes, 4_096, path)
            XCTAssertEqual(found?.seconds, 0.000146, path)
            XCTAssertEqual(found?.thread, 77, path)
            XCTAssertEqual(found?.name, "cat", path)
        }
    }

    func testNames() {
        for name in ["Some Browser He", "com.example.a", "a.5", "W", "W x", "", "é\r"] {
            let found = read(Self.line(path: "/a", who: name + ".123"))
            XCTAssertEqual(found?.name, name)
            XCTAssertEqual(found?.thread, 123, name)
            XCTAssertEqual(found?.path, "/a", name)
        }
        XCTAssertEqual(read(Self.line(seconds: "12.500000  ", who: "a b.9")), DiskLine(bytes: 4_096, seconds: 12.5, device: "disk3s5", thread: 9, name: "a b"))
    }

    func testWhatIsNotUnderstood() {
        // Cut anywhere before the thread's number there is no line; behind it only the number is shorter.
        let whole = Array(Self.real.utf8), dot = whole.lastIndex(of: 46) ?? 0
        for count in 0...dot { XCTAssertTrue(read(Array(whole[..<count])) == nil, "\(count)") }
        let bad = ["", " ", "\n", Self.line(who: "cat"), Self.line(who: "cat."), Self.line(who: "cat.7x"), Self.line(seconds: "0.14 W"), Self.line(seconds: ""),
                   Self.line(bytes: "[  5]"), Self.line(bytes: "B=0x"), Self.line(bytes: "B=0xg"), Self.line(bytes: "B=4096"),
                   Self.line(bytes: "B=0x10000000000000000"), Self.line(bytes: "B=0x" + String(repeating: "f", count: 500)), Self.line(device: ""),
                   Self.line(who: "cat.18446744073709551616"), Self.line(seconds: String(repeating: "9", count: 40) + ".000000 W"), "x" + Self.line()]
        for (place, text) in bad.enumerated() { XCTAssertTrue(read(text) == nil, "\(place)") }
        XCTAssertEqual(read(Self.line(bytes: "B=0xffffffffffffffff", who: "cat.18446744073709551615"))?.bytes, .max)
        // Bytes that are no UTF-8 are in the path, and the rest holds.
        var bytes = Array(Self.line(path: "/a?b").utf8)
        if let place = bytes.firstIndex(of: 63) { bytes[place] = 0xFF }
        XCTAssertEqual(read(bytes)?.path, "/a\u{FFFD}b")
        XCTAssertEqual(read(bytes)?.thread, 77)
    }

    // MARK: pieces

    private static let text = Data([real, line(path: "/a b"), "nonsense", line("PgIn[A]", path: "/é\r", who: "a.b\r.5"), ""].joined(separator: "\n").utf8)

    func testPiecesCutAtEveryByte() {
        var once = DiskLineReader()
        let whole = once.take(Self.text)
        XCTAssertEqual(whole.map(\.thread), [39_165_917, 77, 5])
        XCTAssertEqual([once.understood, once.notUnderstood], [3, 1])
        for cut in 0...Self.text.count {
            var reader = DiskLineReader()
            // The second piece is a part of a larger one: its first place is not 0.
            XCTAssertEqual(reader.take(Self.text.prefix(cut)) + reader.take(Self.text.dropFirst(cut)), whole, "\(cut)")
            XCTAssertEqual([reader.understood, reader.notUnderstood], [3, 1], "\(cut)")
        }
        var single = DiskLineReader()
        XCTAssertEqual(Self.text.flatMap { single.take(Data([$0])) }, whole)
    }

    func testALineWithoutAnEnd() {
        let good = Data((Self.line() + "\n").utf8), part = Data(repeating: 120, count: 1 << 16)
        var reader = DiskLineReader()
        for _ in 0..<16 { XCTAssertEqual(reader.take(part).count, 0) }
        XCTAssertLessThanOrEqual(reader.held, DiskLineReader.longest)
        XCTAssertEqual(reader.notUnderstood, 0, "it has not ended yet")
        XCTAssertEqual(reader.take(Data([10]) + good).count, 1)
        XCTAssertEqual(reader.notUnderstood, 1)
        // In one piece, and a true line that is one byte too long.
        XCTAssertEqual(reader.take(Data(repeating: 120, count: 1 << 20) + Data([10]) + good).count, 1)
        let room = DiskLineReader.longest - Self.line(path: "/").utf8.count
        XCTAssertEqual(reader.take(Data((Self.line(path: "/" + String(repeating: "a", count: room)) + "\n").utf8)).count, 1)
        XCTAssertEqual(reader.take(Data((Self.line(path: "/" + String(repeating: "a", count: room + 1)) + "\n").utf8)).count, 0)
        XCTAssertEqual([reader.understood, reader.notUnderstood], [3, 3])
    }

    func testWhatTheSenderLeftOut() {
        let line = Data(Self.real.utf8), other = Data((Self.line(path: "/b") + "\n").utf8)
        var reader = DiskLineReader()
        XCTAssertEqual(reader.take(line.prefix(120)).count, 0)
        reader.lose(7)
        // Joined they would be a line with one's path and the other's thread.
        XCTAssertEqual(reader.take(other.suffix(40) + other).map(\.path), ["/b"])
        XCTAssertEqual([reader.understood, reader.notUnderstood], [1, 2])
        XCTAssertEqual(reader.lost, 7)
        reader.lose(.max)
        XCTAssertEqual(reader.lost, .max)
        XCTAssertEqual(reader.notUnderstood, 2, "no line had begun")
    }

    /// The size of the measured run. The time is told, not judged: only what grows with the square would be red.
    func testTheTimeOfALargeText() {
        let count = 53_712
        var text = Data()
        for i in 0..<count {
            let path = i % 1_250 == 0 ? "/private/var/tmp/a folder/file \(i % 7).bin" : ""
            let front = "16:18:16.462642    \(i % 3 == 0 ? "WrData[AN]" : "RdMeta[S]")      D=0x0199a085  B=0x40000  /dev/disk3s1  \(path)"
            text.append(contentsOf: (front + String(repeating: " ", count: 222 - front.utf8.count) + "0.000079 W program \(i % 40).\(1_000 + i % 400)\n").utf8)
        }
        let owners = Dictionary(uniqueKeysWithValues: (0..<400).map { (UInt64(1_000 + $0), ProcessIdentity(pid: Int32($0 % 40 + 1), startSeconds: 1, startMicroseconds: 0)) })
        var reader = DiskLineReader(), table = DiskTable(), from = text.startIndex, now = 0.0
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        table.beat(at: now, alive: nil)
        while from < text.endIndex {
            let to = min(from + 1 << 16, text.endIndex)
            now += 8 * Double(to - from) / Double(text.count)
            table.take(reader.take(text[from..<to]), owners: owners, at: now)
            from = to
        }
        table.beat(at: now, alive: nil)
        let rows = table.rows
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        print("DISK TEXT: \(count) lines, \(text.count) bytes, \(rows.count) rows, \(seconds) s")
        XCTAssertEqual(reader.understood, count)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.operations }, count)
        XCTAssertLessThan(seconds, 10)
    }
}

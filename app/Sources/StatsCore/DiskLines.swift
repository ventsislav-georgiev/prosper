// #3652: the text of Apple's /usr/bin/fs_usage (`-e -w -f diskio`), line by line. It needs root, so the root helper starts it and
// hands its text on; here it is only read, and nothing of it is stored or logged.
//
// WHOEVER NAMES A FILE WRITES A PART OF THIS TEXT. A name can look like any field, and one with a line break in it can be a whole
// line with another program's thread. Nothing here can tell such a line from a true one: path, name and device are to be shown,
// never to be acted on. See `DiskTable.Program`.

import Darwin
import Foundation

/// One reading or writing of the disk itself.
package struct DiskLine: Sendable, Equatable {
    package var isWrite = false
    /// The file system's own notes (folders, names, where a file lies), not what is in a file.
    package var isMeta = false
    /// Memory that came from the disk or went there.
    package var isPaging = false
    package var bytes: UInt64 = 0, seconds = 0.0
    /// "disk3s1", or "NOTFOUND" when the tool does not know it.
    package var device = ""
    /// nil: the tool did not know it, as for most lines. It may be cut in front, and then begins without "/".
    package var path: String?
    package var thread: UInt64 = 0
    /// As the line says it. Not to be trusted.
    package var name = ""

    /// nil: not understood. By bytes, never by Character: "\r" at the end of a name and the "\n" behind it are one Character.
    /// 16:18:16.462642    WrData[AN]      D=0x0199a085  B=0x40000  /dev/disk3s1  /a path/b       0.000079 W a name.39165917
    static func read(_ line: UnsafeBufferPointer<UInt8>) -> DiskLine? {
        guard let p = line.baseAddress, line.count > clock, beginsWithTime(p), let end = End(p, line.count) else { return nil }
        var at = clock, found = DiskLine()
        func word() -> Range<Int>? {
            while at < end.start, p[at] == 32 { at += 1 }
            let from = at
            while at < end.start, p[at] != 32 { at += 1 }
            return from < at ? from..<at : nil
        }
        func hex(behind letter: UInt8) -> UInt64? {
            guard let w = word(), w.count > 4, p[w.lowerBound] == letter, p[w.lowerBound + 1] == 61, p[w.lowerBound + 2] == 48, p[w.lowerBound + 3] == 120 else { return nil }
            return number(p, w.lowerBound + 4, w.upperBound, base: 16)
        }
        guard let call = word(), let bracket = call.first(where: { p[$0] == 91 }), p[call.upperBound - 1] == 93 else { return nil }
        switch text(p, call.lowerBound, bracket) {
        case "RdData": break
        case "WrData": found.isWrite = true
        case "RdMeta": found.isMeta = true
        case "WrMeta": (found.isWrite, found.isMeta) = (true, true)
        case "PgIn": found.isPaging = true
        case "PgOut": (found.isWrite, found.isPaging) = (true, true)
        default: return nil
        }
        // One that failed has its error in the place of the bytes: nothing was read or written.
        guard hex(behind: 68) != nil, let bytes = hex(behind: 66), let device = word(), device.count > 5,
              text(p, device.lowerBound, device.lowerBound + 5) == "/dev/" else { return nil }
        var from = at, to = end.start
        while from < to, p[from] == 32 { from += 1 }
        while to > from, p[to - 1] == 32 { to -= 1 }
        found.bytes = bytes
        found.device = text(p, device.lowerBound + 5, device.upperBound)
        found.path = from < to ? text(p, from, to) : nil
        (found.seconds, found.thread, found.name) = (end.seconds, end.thread, text(p, end.name.lowerBound, end.name.upperBound))
        return found
    }

    // MARK: its parts

    /// "16:18:16.462642"
    private static let clock = 15

    private static func beginsWithTime(_ p: UnsafePointer<UInt8>) -> Bool {
        for i in 0..<clock {
            switch i {
            case 2, 5: guard p[i] == 58 else { return false }
            case 8: guard p[i] == 46 else { return false }
            default: guard isDigit(p[i]) else { return false }
            }
        }
        return true
    }

    /// The last seconds of the line and what is behind them. Searched from the right: a path may have all of this in it too.
    private struct End {
        /// Where the seconds begin.
        let start: Int, seconds: Double, name: Range<Int>, thread: UInt64

        init?(_ p: UnsafePointer<UInt8>, _ count: Int) {
            var end = count
            while end > clock, p[end - 1] == 32 { end -= 1 }
            var dot = end - 1
            while dot > clock, isDigit(p[dot]) { dot -= 1 }
            guard p[dot] == 46, let thread = number(p, dot + 1, end, base: 10) else { return nil }
            var point = dot - 8         // six digits and a blank stand between the two
            while point > clock {
                defer { point -= 1 }
                guard p[point] == 46, p[point + 7] == 32, let small = number(p, point + 1, point + 7, base: 10) else { continue }
                var start = point
                while start > clock, isDigit(p[start - 1]) { start -= 1 }
                guard p[start - 1] == 32, let whole = number(p, start, point, base: 10) else { continue }
                var name = point + 8
                if name + 1 < dot, p[name] == 87, p[name + 1] == 32 { name += 2 } else { while name < dot, p[name] == 32 { name += 1 } }
                (self.start, seconds, self.name, self.thread) = (start, Double(whole) + Double(small) / 1_000_000, name..<dot, thread)
                return
            }
            return nil
        }
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }

    /// nil: nothing there, another character, or too large.
    private static func number(_ p: UnsafePointer<UInt8>, _ from: Int, _ to: Int, base: UInt64) -> UInt64? {
        guard from < to else { return nil }
        var sum: UInt64 = 0
        for i in from..<to {
            let digit: UInt64
            switch p[i] {
            case 48...57: digit = UInt64(p[i] - 48)
            case 97...102 where base == 16: digit = UInt64(p[i] - 87)
            default: return nil
            }
            let (more, isOver) = sum.multipliedReportingOverflow(by: base), (all, isOverToo) = more.addingReportingOverflow(digit)
            guard !isOver, !isOverToo else { return nil }
            sum = all
        }
        return sum
    }

    /// What is no UTF-8 becomes U+FFFD.
    private static func text(_ p: UnsafePointer<UInt8>, _ from: Int, _ to: Int) -> String {
        String(decoding: UnsafeBufferPointer(start: p + from, count: to - from), as: UTF8.self)
    }
}

/// Takes the text in pieces, cut anywhere. It keeps no more than one line that has not ended.
package struct DiskLineReader: Sendable {
    /// A path has at most 1,024 bytes.
    static let longest = 8_192

    private var rest: [UInt8] = [], isTooLong = false
    package private(set) var understood = 0, notUnderstood = 0
    /// What the sender says it left out, in its own measure.
    package private(set) var lost: UInt64 = 0
    /// Bytes of a line that has not ended.
    var held: Int { rest.count }
    package init() {}

    package mutating func take(_ piece: Data) -> [DiskLine] {
        var lines: [DiskLine] = []
        piece.withUnsafeBytes { raw in
            guard var from = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var left = raw.count
            while left > 0 {
                guard let end = memchr(from, 10, left) else { return keep(from, left) }
                let count = UnsafeRawPointer(from).distance(to: UnsafeRawPointer(end))
                if rest.isEmpty, !isTooLong, count <= Self.longest {
                    read(UnsafeBufferPointer(start: from, count: count), into: &lines)
                } else {
                    keep(from, count)
                    if isTooLong {
                        notUnderstood += 1
                    } else {
                        let whole = rest
                        whole.withUnsafeBufferPointer { read($0, into: &lines) }
                    }
                    rest.removeAll(keepingCapacity: true)
                    isTooLong = false
                }
                from += count + 1
                left -= count + 1
            }
        }
        return lines
    }

    /// The sender left something out here. The line that had begun does not go on with what comes now.
    package mutating func lose(_ count: UInt64) {
        let (sum, isOver) = lost.addingReportingOverflow(count)
        lost = isOver ? .max : sum
        if !rest.isEmpty || isTooLong { notUnderstood += 1 }
        rest.removeAll(keepingCapacity: true)
        isTooLong = false
    }

    private mutating func keep(_ from: UnsafePointer<UInt8>, _ count: Int) {
        guard !isTooLong else { return }
        guard count <= Self.longest - rest.count else {
            rest.removeAll(keepingCapacity: true)
            isTooLong = true
            return
        }
        rest.append(contentsOf: UnsafeBufferPointer(start: from, count: count))
    }

    private mutating func read(_ bytes: UnsafeBufferPointer<UInt8>, into lines: inout [DiskLine]) {
        guard let line = DiskLine.read(bytes) else {
            notUnderstood += 1
            return
        }
        understood += 1
        lines.append(line)
    }
}

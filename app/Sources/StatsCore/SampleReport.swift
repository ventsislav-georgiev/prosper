// #3162: reads the text that Apple's `sample` writes. It runs nothing. The text comes from another program and holds names that
// anyone can choose (functions, threads, queues): there are limits, every line is passed over a fixed number of times, nothing
// calls itself, and nothing here prints, logs or throws a name.

import Foundation

public struct SampleReport: Sendable, Equatable {
    /// One function on a branch. The calls of a thread stand in the order of the report: a caller before those it called.
    public struct Call: Sendable, Equatable {
        /// "???" when macOS has no name for it.
        public var function: String
        /// The file's name, not its folder. nil: code that belongs to no file.
        public var library: String?
        public var samples: Int
        /// 0 is where the thread began.
        public var depth: Int
        /// The place in `calls` of the function that called it.
        public var caller: Int?
        /// From the start of the function; several when it was seen at several places.
        public var offsets: [UInt64] = []
        /// From the start of the library, where the function has no name.
        public var libraryOffset: UInt64?
        public var addresses: [UInt64] = []
        /// The report ends its list of places with "...".
        public var hasMorePlaces = false
        public var file: String? = nil, line: Int? = nil
    }

    public struct Queue: Sendable, Equatable {
        public enum Kind: Sendable, Equatable { case serial, concurrent }
        /// nil: the thread was seen on several.
        public var number: UInt64?
        public var name: String, kind: Kind? = nil
    }

    public struct Thread: Sendable, Equatable {
        /// The one that ProcessThread.id has.
        public var number: UInt64
        public var name = "", queue: Queue? = nil
        public var samples: Int
        public var isMain = false
        public var calls: [Call] = []
    }

    public struct Image: Sendable, Equatable {
        public var name: String, version: String, path: String
        public var start: UInt64, end: UInt64?
        /// By its folder.
        public var isOfMacOS: Bool { ["/System/", "/usr/lib/", "/Library/Apple/"].contains { path.hasPrefix($0) } }
    }

    struct Limits {
        var bytes = 8 << 20, lines = 200_000, threads = 4_096, images = 20_000
        /// `sample` itself shows a few hundred.
        var depth = 1_024
        /// Bytes of one name; what is longer ends with "…".
        var name = 1_000
        /// Places in one list.
        var places = 64
    }

    public var name: String?, pid: Int32?, path: String?
    /// As the report writes them.
    public var date: String?, system: String?, version: String?, codeType: String?, footprint: String?, peakFootprint: String?
    public var threads: [Thread] = []
    /// In the order of their addresses.
    public var images: [Image] = []
    /// Not all of it is here: the text ends early or is over a limit. A cut exactly between two images cannot be seen.
    public var isCut = false
    /// How many times it looked.
    public var samples: Int { threads.lazy.map(\.samples).max() ?? 0 }
    public var main: Thread? { threads.first(where: \.isMain) }

    /// nil: the text is no report.
    public static func read(_ data: Data) -> SampleReport? {
        var work = 0
        // One more than the limit, so that a longer one is seen as cut.
        return read([UInt8](data.prefix(Limits().bytes + 1)), work: &work)
    }
    public static func read(_ text: String) -> SampleReport? { read(Data(text.utf8.prefix(Limits().bytes + 1))) }

    /// `work` counts the bytes looked at: a test holds it against the length.
    static func read(_ bytes: [UInt8], _ limits: Limits = Limits(), work: inout Int) -> SampleReport? {
        bytes.withUnsafeBufferPointer { all in
            var reader = SampleReader(bytes: all, limits: limits)
            defer { work = reader.work }
            return reader.read()
        }
    }

    // MARK: Whose code

    /// The program's own file or one it brought along; not macOS's.
    public func isOwn(_ call: Call) -> Bool { owner.isOwn(call) }
    /// #3103: for many calls: the name of the program is worked out once.
    public var owner: Owner { Owner(report: self, executable: path.flatMap { $0.split(separator: "/").last.map(String.init) } ?? name) }
    public struct Owner: Sendable {
        let report: SampleReport, executable: String?
        public func isOwn(_ call: Call) -> Bool {
            guard let library = call.library else { return false }
            if library == executable { return true }
            return call.addresses.first.flatMap(report.image(at:)).map { !$0.isOfMacOS } ?? false
        }
    }

    /// #3235: the file that holds the function.
    public func image(of call: Call) -> Image? { call.addresses.first.flatMap(image(at:)) }

    func image(at address: UInt64) -> Image? {
        var low = 0, high = images.count
        while low < high {
            let middle = low + (high - low) / 2
            if images[middle].start <= address { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let image = images[low - 1]
        return image.end.map { address <= $0 } ?? true ? image : nil
    }
}

extension SampleReport.Thread {
    /// Of each call, the samples in which it was itself the last one.
    public var ownSamples: [Int] {
        var own = calls.map(\.samples)
        for call in calls { if let caller = call.caller { own[caller] -= call.samples } }
        return own.map { max($0, 0) }
    }

    /// Where most samples are, as places in `calls`: the last function first, as a stack is shown; the thread's beginning last.
    /// It ends at a function that was the last one more often than any it called.
    public var heaviestPath: [Int] {
        let own = ownSamples
        var next = [Int?](repeating: nil, count: calls.count), root: Int?
        for (place, call) in calls.enumerated() {
            let best = call.caller.map { next[$0] } ?? root
            if let best, calls[best].samples >= call.samples { continue }
            if let caller = call.caller { next[caller] = place } else { root = place }
        }
        var path: [Int] = [], place = root
        while let here = place {
            path.append(here)
            place = next[here].flatMap { calls[$0].samples >= own[here] ? $0 : nil }
        }
        return path.reversed()
    }
}

/// One pass over the lines.
private struct SampleReader {
    private enum Part { case header, graph, images, other }
    let bytes: UnsafeBufferPointer<UInt8>, limits: SampleReport.Limits
    var work = 0
    private var report = SampleReport()
    private var part = Part.header, hasTitle = false, hasImages = false
    private var threadColumn: Int?, isInThread = false
    /// The calls that lead to the line before, with the column each stands in.
    private var open: [(column: Int, place: Int)] = []

    init(bytes: UnsafeBufferPointer<UInt8>, limits: SampleReport.Limits) { (self.bytes, self.limits) = (bytes, limits) }

    mutating func read() -> SampleReport? {
        let end = min(bytes.count, limits.bytes)
        var start = 0, lines = 0
        report.isCut = bytes.count > end
        while start < end {
            var stop = start
            while stop < end, bytes[stop] != 10 { stop += 1 }
            work += stop - start + 1
            // A line without its end can hold half a number: it is not read.
            guard stop < end, lines < limits.lines else { report.isCut = true; break }
            lines += 1
            take(start..<(stop > start && bytes[stop - 1] == 13 ? stop - 1 : stop))
            start = stop + 1
        }
        guard hasTitle || !report.threads.isEmpty else { return nil }
        if !hasImages { report.isCut = true }
        report.images.sort { $0.start < $1.start }
        findMain()
        return report
    }

    private mutating func take(_ line: Range<Int>) {
        guard let first = line.first.map({ bytes[$0] }) else { return }
        if first == 32 || Self.isDrawing(first) || (part == .images && first == 48) {
            switch part {
            case .graph: branch(line)
            case .images: image(line)
            case .header, .other: break
            }
        } else if starts(line, "Call graph:") {
            part = .graph
        } else if starts(line, "Binary Images:") {
            (part, hasImages) = (.images, true)
        } else if starts(line, "Total number in stack") || starts(line, "Sort by top of stack") {
            part = .other
        } else {
            part = .header
            if starts(line, "Analysis of sampling ") { title(line) } else { header(line) }
        }
    }

    // MARK: Header

    /// Analysis of sampling waits (pid 90994) every 1 millisecond
    private mutating func title(_ line: Range<Int>) {
        hasTitle = true
        guard let mark = find(" (pid ", in: line.dropFirst(21), last: true) else { return }
        let digits = mark.upperBound..<(find(")", in: mark.upperBound..<line.upperBound)?.lowerBound ?? mark.upperBound)
        if report.pid == nil { report.pid = decimal(digits).flatMap(Int32.init(exactly:)) }
        if report.name == nil { report.name = text((line.lowerBound + 21)..<mark.lowerBound) }
    }

    private mutating func header(_ line: Range<Int>) {
        guard let colon = find(":", in: line.prefix(40)) else { return }
        let value = trimmed(colon.upperBound..<line.upperBound)
        guard !value.isEmpty else { return }
        switch text(line.lowerBound..<colon.lowerBound) {
        case "Process":                                                     // waits [90994]
            guard let mark = find(" [", in: value, last: true), bytes[value.upperBound - 1] == 93,
                  let pid = decimal(mark.upperBound..<(value.upperBound - 1)).flatMap(Int32.init(exactly:)) else { return }
            (report.name, report.pid) = (text(value.lowerBound..<mark.lowerBound), pid)
        case "Path": set(\.path, value)
        case "Date/Time": set(\.date, value)
        case "OS Version": set(\.system, value)
        case "Report Version": set(\.version, value)
        case "Code Type": set(\.codeType, value)
        case "Physical footprint": set(\.footprint, value)
        case "Physical footprint (peak)": set(\.peakFootprint, value)
        default: break
        }
    }
    private mutating func set(_ key: WritableKeyPath<SampleReport, String?>, _ value: Range<Int>) {
        if report[keyPath: key] == nil { report[keyPath: key] = text(value) }
    }

    // MARK: Threads and calls

    /// `    +     ! 778 usleep  (in libsystem_c.dylib) + 68  [0x19866af6c]`: only the column of the number tells the depth.
    private mutating func branch(_ line: Range<Int>) {
        var at = line.lowerBound
        while at < line.upperBound, Self.isDrawing(bytes[at]) { at += 1 }
        work += at - line.lowerBound
        guard at < line.upperBound else { return }
        let column = at - line.lowerBound, number = at
        while at < line.upperBound, Self.isDigit(bytes[at]) { at += 1 }
        work += at - number
        let samples = at < line.upperBound && bytes[at] == 32 && at - number <= 9 ? decimal(number..<at).flatMap(Int.init(exactly:)) : nil
        let body = trimmed(at..<line.upperBound)
        if column <= threadColumn ?? .max {
            // What stands where threads stand ends the one before, also when it cannot be read.
            (isInThread, open) = (false, [])
            if let samples, starts(body, "Thread_") { thread(body, samples, column) }
            return
        }
        guard isInThread else { return }
        while let last = open.last, last.column >= column { open.removeLast() }
        // Left out: those below it go to its caller.
        guard let samples, !body.isEmpty else { return }
        guard open.count < limits.depth else { report.isCut = true; return }
        let new = call(body, samples, depth: open.count, caller: open.last?.place)
        let last = report.threads.count - 1
        open.append((column, report.threads[last].calls.count))
        report.threads[last].calls.append(new)
    }

    /// `Thread_894277023: example.loader`, `Thread_894277022   DispatchQueue_31: example.queue  (serial)`, or both.
    private mutating func thread(_ body: Range<Int>, _ samples: Int, _ column: Int) {
        var at = body.lowerBound + 7
        while at < body.upperBound, Self.isDigit(bytes[at]) { at += 1 }
        guard let number = decimal((body.lowerBound + 7)..<at) else { return }
        guard report.threads.count < limits.threads else { report.isCut = true; return }
        (threadColumn, isInThread) = (column, true)
        var thread = SampleReport.Thread(number: number, samples: samples)
        let mark = find("  DispatchQueue_", in: at..<body.upperBound)
        if at < body.upperBound, bytes[at] == 58 { thread.name = text((at + 1)..<(mark?.lowerBound ?? body.upperBound)) }
        if let mark {
            var label = mark.upperBound..<body.upperBound, queue = SampleReport.Queue(name: "")
            for (word, kind) in [("  (serial)", SampleReport.Queue.Kind.serial), ("  (concurrent)", .concurrent)] where ends(label, word) {
                (label, queue.kind) = (label.dropLast(word.utf8.count), kind)
            }
            let colon = find(":", in: label)
            queue.number = decimal(label.lowerBound..<(colon?.lowerBound ?? label.upperBound))
            if let colon { queue.name = text(colon.upperBound..<label.upperBound) }
            thread.queue = queue
        }
        report.threads.append(thread)
    }

    /// Read from its end: a function's name can hold brackets, blanks and "(in".
    private mutating func call(_ body: Range<Int>, _ samples: Int, depth: Int, caller: Int?) -> SampleReport.Call {
        var call = SampleReport.Call(function: "", samples: samples, depth: depth, caller: caller)
        var name = body
        if let mark = find("  [0x", in: body, last: true), let close = find("]", in: mark.upperBound..<body.upperBound) {
            let list = places((mark.lowerBound + 3)..<close.lowerBound, isHexadecimal: true)
            (call.addresses, call.hasMorePlaces) = (list.numbers, list.hasMore)
            source(trimmed(close.upperBound..<body.upperBound), &call)
            name = body.lowerBound..<mark.lowerBound
        }
        if let mark = find("  (in ", in: name, last: true), let close = closing(mark.upperBound..<name.upperBound) {
            let library = text(mark.upperBound..<close)
            if library != "<unknown binary>" { call.library = library }
            let place = trimmed((close + 1)..<name.upperBound)
            if starts(place, "+ ") {
                let list = places(place.dropFirst(2), isHexadecimal: false)
                call.offsets = list.numbers
                if list.hasMore { call.hasMorePlaces = true }
            } else if starts(place, "load address "), let plus = find(" + ", in: place, last: true) {
                call.libraryOffset = hexadecimal(plus.upperBound..<place.upperBound)
            }
            name = name.lowerBound..<mark.lowerBound
        }
        call.function = text(name)
        return call
    }

    /// waits.c:39
    private mutating func source(_ part: Range<Int>, _ call: inout SampleReport.Call) {
        guard !part.isEmpty else { return }
        if let colon = find(":", in: part, last: true), let line = decimal(colon.upperBound..<part.upperBound), line <= 1 << 31 {
            (call.file, call.line) = (text(part.lowerBound..<colon.lowerBound), Int(line))
        } else {
            call.file = text(part)
        }
    }

    /// 8,4 or 20,36,... : all of them or, when one cannot be read, none.
    private mutating func places(_ list: Range<Int>, isHexadecimal: Bool) -> (numbers: [UInt64], hasMore: Bool) {
        var numbers: [UInt64] = [], start = list.lowerBound
        work += list.count
        for at in list.lowerBound...list.upperBound where at == list.upperBound || bytes[at] == 44 {
            let item = start..<at
            start = at + 1
            if starts(item, "..."), item.count == 3 { return (numbers, true) }
            guard numbers.count < limits.places else { return (numbers, true) }
            guard let value = isHexadecimal ? hexadecimal(item) : decimal(item) else { return ([], false) }
            numbers.append(value)
        }
        return (numbers, false)
    }

    /// By how the thread began: another thread can work on the main queue. A cut stack has only the queue to tell.
    private mutating func findMain() {
        func root(_ thread: SampleReport.Thread) -> SampleReport.Call? { thread.calls.first }
        let threads = report.threads
        let main = threads.firstIndex { thread in root(thread).map { $0.function == "start" && ["dyld", "libdyld.dylib"].contains($0.library) } ?? false }
            ?? threads.firstIndex { thread in
                thread.queue?.name == "com.apple.main-thread" && !["start_wqthread", "thread_start"].contains(root(thread)?.function)
            }
        if let main { report.threads[main].isMain = true }
    }

    // MARK: Images

    /// `0x1984bc000 - 0x19850b657  libobjc.A.dylib (973.1) <1FF743DE-...> /usr/lib/libobjc.A.dylib`; a + stands before one that is not macOS's.
    private mutating func image(_ line: Range<Int>) {
        let line = trimmed(line)
        guard let dash = find(" - ", in: line), let start = hexadecimal(trimmed(line.lowerBound..<dash.lowerBound)) else { return }
        guard report.images.count < limits.images else { report.isCut = true; return }
        var rest = trimmed(dash.upperBound..<line.upperBound), at = rest.lowerBound
        while at < rest.upperBound, bytes[at] != 32 { at += 1 }
        work += at - rest.lowerBound
        let end = hexadecimal(rest.lowerBound..<at)
        rest = trimmed(at..<rest.upperBound)
        if starts(rest, "+") { rest = rest.dropFirst(1) }
        guard let mark = find(") <", in: rest), let close = find("> ", in: mark.upperBound..<rest.upperBound),
              let bracket = opening(rest.lowerBound..<mark.lowerBound) else { return }
        report.images.append(SampleReport.Image(name: text(rest.lowerBound..<bracket), version: text((bracket + 1)..<mark.lowerBound),
                                                path: text(close.upperBound..<rest.upperBound), start: start, end: end))
    }

    // MARK: Bytes

    private static func isDrawing(_ byte: UInt8) -> Bool { byte == 32 || byte == 43 || byte == 33 || byte == 58 || byte == 124 }     // space + ! : |
    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }

    private func starts(_ range: Range<Int>, _ word: String) -> Bool {
        range.count >= word.utf8.count && zip(range, word.utf8).allSatisfy { bytes[$0] == $1 }
    }
    private func ends(_ range: Range<Int>, _ word: String) -> Bool {
        range.count >= word.utf8.count && starts(range.suffix(word.utf8.count), word)
    }

    /// The first or the last place of a short word.
    private mutating func find(_ word: String, in range: Range<Int>, last: Bool = false) -> Range<Int>? {
        let word = Array(word.utf8), places = range.count - word.count + 1
        guard places > 0 else { return nil }
        for step in 0..<places {
            let at = last ? range.lowerBound + places - 1 - step : range.lowerBound + step
            guard bytes[at] == word[0] else { continue }
            if (1..<word.count).allSatisfy({ bytes[at + $0] == word[$0] }) {
                work += step + 1
                return at..<(at + word.count)
            }
        }
        work += places
        return nil
    }

    /// The bracket that ends what stands in `range`; brackets inside come in pairs.
    private mutating func closing(_ range: Range<Int>) -> Int? {
        var inside = 0
        for at in range {
            work += 1
            if bytes[at] == 40 { inside += 1 }
            if bytes[at] == 41 {
                if inside == 0 { return at }
                inside -= 1
            }
        }
        return nil
    }
    /// The same from the end.
    private mutating func opening(_ range: Range<Int>) -> Int? {
        var inside = 0
        for at in range.reversed() {
            work += 1
            if bytes[at] == 41 { inside += 1 }
            if bytes[at] == 40 {
                if inside == 0 { return at }
                inside -= 1
            }
        }
        return nil
    }

    private mutating func trimmed(_ range: Range<Int>) -> Range<Int> {
        var (low, high) = (range.lowerBound, range.upperBound)
        while low < high, bytes[low] == 32 { low += 1 }
        while high > low, bytes[high - 1] == 32 { high -= 1 }
        work += range.count - (high - low)
        return low..<high
    }

    /// At most 18 digits: more could be too large.
    private func decimal(_ range: Range<Int>) -> UInt64? {
        guard (1...18).contains(range.count), range.allSatisfy({ Self.isDigit(bytes[$0]) }) else { return nil }
        return range.reduce(0) { $0 * 10 + UInt64(bytes[$1] - 48) }
    }
    /// 0x and at most 16 digits.
    private func hexadecimal(_ range: Range<Int>) -> UInt64? {
        guard starts(range, "0x"), (3...18).contains(range.count) else { return nil }
        var value: UInt64 = 0
        for at in range.dropFirst(2) {
            let digit: UInt8
            switch bytes[at] {
            case 48...57: digit = bytes[at] - 48
            case 97...102: digit = bytes[at] - 87
            case 65...70: digit = bytes[at] - 55
            default: return nil
            }
            value = value << 4 | UInt64(digit)
        }
        return value
    }

    /// Without blanks around it, without control characters, never longer than the limit.
    private mutating func text(_ range: Range<Int>) -> String {
        let range = trimmed(range)
        var part = range.prefix(limits.name)
        // Not in the middle of a character.
        if part.count < range.count { while let end = part.last, bytes[end + 1] & 0xC0 == 0x80 { part = part.dropLast() } }
        work += part.count
        let text = String(decoding: part.map { bytes[$0] < 32 || bytes[$0] == 127 ? 32 : bytes[$0] }, as: UTF8.self)
        return part.count < range.count ? text + "…" : text
    }
}

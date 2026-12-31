import Foundation
import InstructionCore
import ProcessMemoryCore

/// Lines that follow each other without a gap.
public struct CodePage: Sendable, PointerMapPrivate {
    public let lines: [CodeLine]
    /// Something of it is still loading, a line or what a hint speaks of. Ask again when it has come.
    public let isWaiting: Bool

    public var first: UInt64? { lines.first?.address }
    /// Where the next page begins. Nil at the end of all addresses, and for a page without a line.
    public var next: UInt64? { lines.last.flatMap { $0.last == .max ? nil : $0.last + 1 } }
}

/// The lines of one program, page by page. A value: it reads only what it is handed, and only when it is asked.
///
/// On ARM each instruction has 4 bytes. On Intel it depends on where reading begins, so a line once shown keeps its place until
/// its bytes change; `forget` begins anew.
public struct CodePages: Sendable, PointerMapPrivate {
    /// In order, none over another. Instructions only, never what a hint says of memory.
    private(set) var kept: [Instruction] = []
    /// Bytes handed to the reader so far.
    private(set) var bytesDecoded = 0

    public init() {}

    /// For another program, or when the person goes to an address by hand.
    public mutating func forget() { kept = [] }

    // MARK: Pages

    /// The line that holds the address, and those behind it. On Intel a line begins exactly there.
    public mutating func page(from address: UInt64, count: Int, memory: any CodeMemory, names: (any CodeNames)? = nil,
                              stopped: CodeStop? = nil) -> CodePage {
        let eye = CodeEye(memory: memory, names: names)
        let (lines, isWaiting) = forward(begin(address, eye), Self.inside(count), eye)
        return finish(lines, isWaiting, eye, stopped)
    }

    /// The lines that end right before the line at the address.
    public mutating func page(before address: UInt64, count: Int, memory: any CodeMemory, names: (any CodeNames)? = nil,
                              stopped: CodeStop? = nil) -> CodePage {
        let eye = CodeEye(memory: memory, names: names)
        let (lines, isWaiting) = back(begin(address, eye), Self.inside(count), eye)
        return finish(lines, isWaiting, eye, stopped)
    }

    /// Lines without hints, a full page of them, for a copy.
    mutating func plain(from address: UInt64, memory: any CodeMemory, names: (any CodeNames)?) -> (lines: [CodeLine], isWaiting: Bool) {
        let eye = CodeEye(memory: memory, names: names)
        return forward(begin(address, eye), CodeLimits.linesPerPage, eye)
    }

    private static func inside(_ count: Int) -> Int { min(max(count, 1), CodeLimits.linesPerPage) }

    private mutating func finish(_ lines: [CodeLine], _ isWaiting: Bool, _ eye: CodeEye, _ stopped: CodeStop?) -> CodePage {
        var before: [CodeLine] = []
        // An address made in two steps can begin above the page.
        if let first = lines.first, first.address % 4 == 0, case .readable(_, let processor) = eye.area(first.address), processor != .x86_64 {
            before = back(first.address, CodePairs.between + 1, eye).lines
        }
        var work = CodeHints(eye: eye, stopped: stopped)
        let out = work.hinted(lines, before: before)
        return CodePage(lines: out, isWaiting: isWaiting || work.isWaiting)
    }

    // MARK: Where a line begins

    private func begin(_ address: UInt64, _ eye: CodeEye) -> UInt64 {
        switch eye.area(address) {
        case .loading: return address
        case .hole(let range): return range.lowerBound
        case .readable(let area, let processor):
            let run = eye.run(upTo: address, most: 4, in: area)
            if run.bytes.isEmpty { return run.end == .border ? eye.hole(at: address, in: area).lowerBound : address }
            return processor == .x86_64 ? address : max(address - address % 4, run.start)
        }
    }

    // MARK: Forward

    private mutating func forward(_ start: UInt64, _ count: Int, _ eye: CodeEye) -> (lines: [CodeLine], isWaiting: Bool) {
        var lines: [CodeLine] = [], at: UInt64? = start, isWaiting = false
        while lines.count < count, let here = at {
            switch eye.area(here) {
            case .loading:
                isWaiting = true
                at = nil
            case .hole(let range):
                lines.append(CodeLine(hole: here...range.upperBound))
                at = Self.after(range.upperBound)
            case .readable(let area, let processor):
                let isIntel = processor == .x86_64, step = isIntel ? CodeLimits.longest : 4
                let run = eye.run(from: here, most: (count - lines.count + 1) * step, in: area)
                if run.bytes.isEmpty, run.end == .border {
                    let hole = here...eye.hole(at: here, in: area).upperBound
                    lines.append(CodeLine(hole: hole))
                    at = Self.after(hole.upperBound)
                    continue
                }
                let new = read(run, count - lines.count, isIntel, processor, eye)
                keep(new)
                lines += new.map { CodeLine($0) }
                if let last = new.last { at = Self.after(last.last) } else {
                    isWaiting = true
                    at = nil
                }
            }
        }
        return (lines, isWaiting)
    }

    private static func after(_ address: UInt64) -> UInt64? { address == .max ? nil : address + 1 }

    /// Lines from the start of the run on. None when more bytes are needed even for the first.
    private mutating func read(_ run: CodeEye.Run, _ count: Int, _ isIntel: Bool, _ processor: InstructionProcessor,
                               _ eye: CodeEye) -> [Instruction] {
        var out: [Instruction] = [], offset = 0
        /// Behind changed bytes the new instructions count, until they meet an old line again.
        var isChanged = false
        while offset < run.bytes.count, out.count < count {
            let address = run.start + UInt64(offset), number = place(address)
            if kept.indices.contains(number), kept[number].address == address {
                if fits(kept[number], run) {
                    out.append(kept[number])
                    offset += kept[number].length
                    isChanged = false
                    continue
                }
                isChanged = isIntel
            }
            var end = run.bytes.count, isBorder = run.end == .border
            func cut(_ length: UInt64, isBorder border: Bool) {
                guard length > 0, length < UInt64(end - offset) else { return }
                end = offset + Int(length)
                isBorder = border
            }
            if isIntel {
                if let start = CodeFunctions.next(after: address, names: eye.names) { cut(start - address, isBorder: true) }
            } else {
                cut(UInt64(count - out.count) * 4, isBorder: false)
                if address % 4 != 0 { cut(4 - address % 4, isBorder: true) }
            }
            if let old = nextKept(after: address, run) {
                // An old line stays. Only a changed instruction may run into it.
                if isChanged { cut(old - address + UInt64(CodeLimits.longest), isBorder: false) } else { cut(old - address, isBorder: true) }
            }
            let new = decode(run.bytes[offset..<end], address, processor), before = out.count
            for one in new {
                // Not an instruction, or one that is cut off?
                let room = end - Int(one.address - run.start)
                if one.kind == .unreadable, !isBorder, room < (isIntel ? CodeLimits.longest : 4) { break }
                if out.count == count { break }
                if isChanged, one.address != address, hasKept(one.address, run) { break }
                out.append(one)
                offset += one.length
            }
            if out.count == before { break }
        }
        return out
    }

    // MARK: Back

    private mutating func back(_ start: UInt64, _ count: Int, _ eye: CodeEye) -> (lines: [CodeLine], isWaiting: Bool) {
        /// The last line first.
        var lines: [CodeLine] = [], at = start, isWaiting = false
        while lines.count < count, at > 0, !isWaiting {
            let end = at - 1
            switch eye.area(end) {
            case .loading: isWaiting = true
            case .hole(let range):
                lines.append(CodeLine(hole: range.lowerBound...end))
                at = range.lowerBound
            case .readable(let area, let processor):
                let need = count - lines.count, isIntel = processor == .x86_64
                let run = eye.run(upTo: end, most: isIntel ? CodeLimits.wayBack : need * 4, in: area)
                if run.bytes.isEmpty {
                    if run.end != .border { isWaiting = true; continue }
                    let low = eye.hole(at: end, in: area).lowerBound
                    lines.append(CodeLine(hole: low...end))
                    at = low
                    continue
                }
                var new = keptBefore(at, need, run)
                if new.isEmpty {
                    new = isIntel ? intel(before: at, need, run, area, eye) : arm(before: at, need, run, processor)
                    keep(new)
                }
                guard let first = new.first else { isWaiting = true; continue }
                lines += new.reversed().map { CodeLine($0) }
                at = first.address
            }
        }
        return (lines.reversed(), isWaiting)
    }

    /// The old lines that end right before the address, without a gap.
    private func keptBefore(_ address: UInt64, _ count: Int, _ run: CodeEye.Run) -> [Instruction] {
        var out: [Instruction] = [], number = place(address) - 1, at = address
        while out.count < count, kept.indices.contains(number), kept[number].last == at - 1, fits(kept[number], run) {
            out.append(kept[number])
            at = kept[number].address
            number -= 1
            if at == 0 { break }
        }
        return out.reversed()
    }

    private mutating func arm(before address: UInt64, _ count: Int, _ run: CodeEye.Run, _ processor: InstructionProcessor) -> [Instruction] {
        let end = address - 1
        var low = max(end - end % 4, run.start)
        if low % 4 != 0 {                      // the rest of a word behind a hole; one that is still loading waits
            guard run.end == .border else { return [] }
        } else {
            let more = min(UInt64(count - 1) * 4, low - run.start)
            low -= more - more % 4
            if let old = lastKept(before: address, run), old.last < end { low = max(low, old.last + 1) }
        }
        return decode(run.bytes[Int(low - run.start)...], low, processor)
    }

    private mutating func intel(before address: UInt64, _ count: Int, _ near: CodeEye.Run, _ area: ClosedRange<UInt64>, _ eye: CodeEye) -> [Instruction] {
        var run = near, begin = near.start, isSure = near.end == .border
        // Whichever known start is nearest: the end of an old line, or the start of the function.
        let old = lastKept(before: address, near).map { $0.last + 1 }
        let function = CodeFunctions.function(at: address - 1, names: eye.names)?.lowerBound
        if let start = function, start >= old ?? 0, address - start <= UInt64(CodeLimits.bytesAtOnce) {
            let far = start >= near.start ? near : eye.run(upTo: address - 1, most: Int(address - start), in: area)
            if far.start <= start { (run, begin, isSure) = (far, start, true) }
        }
        if let old, !isSure || old > begin { (run, begin, isSure) = (near, old, true) }
        if !isSure, near.end == .loading { return [] }
        // What follows tells an instruction that ends here from one that is cut.
        let behind = eye.run(from: address, most: CodeLimits.longest - 1, in: area).bytes
        func lines(from start: UInt64, _ more: [UInt8]) -> [Instruction] {
            decode(run.bytes[Int(start - run.start)...] + more, start, .x86_64).filter { $0.address < address }
        }
        var found = lines(from: begin, behind)
        if found.last?.last != address - 1, !isSure {
            for step in 1...UInt64(CodeLimits.longest) where begin + step < address {
                let other = lines(from: begin + step, behind)
                if other.last?.last == address - 1 { found = other; break }
            }
        }
        // None ends here: the last bytes stand alone.
        if found.last?.last != address - 1 { found = lines(from: begin, []) }
        if !isSure {
            // The first ones may be out of step.
            let steady = found.filter { $0.address >= begin + 64 }
            if !steady.isEmpty { found = steady }
        }
        return found.suffix(count)
    }

    // MARK: What is kept

    /// The number of the first old line at or behind the address.
    private func place(_ address: UInt64) -> Int {
        var low = 0, high = kept.count
        while low < high {
            let middle = (low + high) / 2
            if kept[middle].address < address { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// Its bytes are still the same.
    private func fits(_ old: Instruction, _ run: CodeEye.Run) -> Bool {
        guard !run.bytes.isEmpty, old.address >= run.start, old.last <= run.last else { return false }
        let from = Int(old.address - run.start)
        return run.bytes[from..<from + old.length].elementsEqual(old.bytes)
    }

    private func hasKept(_ address: UInt64, _ run: CodeEye.Run) -> Bool {
        let number = place(address)
        return kept.indices.contains(number) && kept[number].address == address && fits(kept[number], run)
    }

    private func nextKept(after address: UInt64, _ run: CodeEye.Run) -> UInt64? {
        guard address < .max else { return nil }
        return kept[place(address + 1)...].prefix { $0.address <= run.last }.first { fits($0, run) }?.address
    }

    private func lastKept(before address: UInt64, _ run: CodeEye.Run) -> Instruction? {
        kept[..<place(address)].reversed().prefix { $0.address >= run.start }.first { $0.last < address && fits($0, run) }
    }

    /// Lines side by side; they take the place of every old one they touch.
    private mutating func keep(_ new: [Instruction]) {
        guard let first = new.first, let last = new.last else { return }
        var from = place(first.address), to = from
        while from > 0, kept[from - 1].last >= first.address { from -= 1 }
        while to < kept.count, kept[to].address <= last.last { to += 1 }
        kept.replaceSubrange(from..<to, with: new)
        let over = kept.count - CodeLimits.linesKept
        guard over > 0 else { return }
        // Those furthest from here go.
        let above = min(over, max(0, from - (kept.count - from - new.count)))
        kept.removeFirst(above)
        kept.removeLast(over - above)
    }

    private mutating func decode(_ bytes: ArraySlice<UInt8>, _ address: UInt64, _ processor: InstructionProcessor) -> [Instruction] {
        bytesDecoded += bytes.count
        // It fails only without memory for the reader; then the page waits.
        return (try? InstructionReader.read(Array(bytes), at: address, as: processor)) ?? []
    }
}

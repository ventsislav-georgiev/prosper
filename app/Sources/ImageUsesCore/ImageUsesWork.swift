import Foundation
import InstructionCore
import ProcessMemoryCore

/// A piece of the work, small enough to be in memory for each thread. In order of their places.
enum ImageUsesJob {
    /// Functions one after another: indexes into the reader's list of them.
    case code(Range<Int>)
    /// Pages of a segment, by the chains of a file.
    case chains(segment: Int, pages: Range<Int>)
    /// Words that are pointers already.
    case words(Range<UInt64>)
    case texts(Range<UInt64>, isWide: Bool)
    case relative(Range<UInt64>, ImageUsesRelative.Form)
    /// Places that something points to: indexes into the reader's list of them.
    case pointed(Range<Int>)
}

struct ImageUsesFinds {
    var rows: [ImageUseRow] = []
    var texts: [ImageTextRow] = []
    var slots: [ImageSlotRow] = []
    var gaps: ImageUsesGaps = []
}

/// Looks through one library. A reader is used once.
struct ImageUsesReader: Sendable {
    let bytes: ImageUsesBytes
    let layout: ImageUsesLayout
    let table: ImageTable
    let settings: ImageUsesSettings
    let isIntel: Bool
    let isWanted: @Sendable () -> Bool
    let progress: @Sendable (ImageUsesProgress) -> Void

    private var functions: [Range<UInt64>] = []
    /// Of `functions`, those that are a piece of one only.
    private var parts: Set<Int> = []
    /// Where the functions start in which a call may go on elsewhere; nil when nobody knows.
    private var landings: [UInt64]? = []
    private var places: [UInt32] = []
    private var chains: ImageUsesChains?

    init(_ bytes: ImageUsesBytes, _ table: ImageTable, _ settings: ImageUsesSettings, isWanted: @escaping @Sendable () -> Bool,
         progress: @escaping @Sendable (ImageUsesProgress) -> Void) throws(ImageUsesFault) {
        switch bytes.head.processor {
        case .arm64, .arm64e: isIntel = false
        case .x86_64: isIntel = true
        case .other: throw .otherProcessor
        }
        (self.bytes, self.table, self.settings, self.isWanted, self.progress) = (bytes, table, settings, isWanted, progress)
        layout = try ImageUsesLayout(bytes.head)
    }

    mutating func read() -> ImageUses {
        var gaps: ImageUsesGaps = table.starts.isEmpty ? .starts : []
        let commands: ImageUsesBytes.Commands
        do throws(ReadFault) {
            commands = try bytes.commands()
            if !isIntel { landings = try bytes.landings() }
        } catch {
            return ImageUses(bytes.head, layout, ImageUsesFinds(gaps: gaps.union(.targetGone)), names: [], starts: [], settings)
        }
        if commands.isDamaged { gaps.formUnion(.unreadable) }
        var jobs = codeJobs(without: commands.data, &gaps) + textJobs(&gaps) + relativeJobs(&gaps) + pointerJobs(commands, &gaps)
        jobs.sort { $0.place < $1.place }
        var finds = run(jobs, .code)
        finds.gaps.formUnion(gaps)
        if !ImageUsesOrder.isByUser(finds.rows) {
            // Only where sections of a damaged library lie over each other.
            finds.rows = ImageUsesOrder.sorted(finds.rows.map(\.user)).map { finds.rows[Int($0)] }
        }
        let starts = table.starts.prefix(ImageUsesLimit.starts).compactMap { layout.room(of: $0)?.isCode == true ? layout.number(of: $0) : nil }
        let order = ImageUsesOrder.byTarget(finds.rows)
        if finds.gaps.isDisjoint(with: [.stopped, .targetGone]) {
            places = pointedPlaces(finds.rows, order)
            let more = run(pointedJobs(), .texts)
            finds.texts += more.texts
            finds.gaps.formUnion(more.gaps)
        }
        finds.texts.sort { ($0.place, $0.length) < ($1.place, $1.length) }
        finds.texts = finds.texts.enumerated().filter { $0.offset == 0 || finds.texts[$0.offset - 1].place != $0.element.place }.map(\.element)
        if finds.texts.count > settings.texts {
            finds.texts.removeLast(finds.texts.count - settings.texts)
            finds.gaps.formUnion(.texts)
        }
        var names = chains?.names ?? []
        if finds.slots.isEmpty { nameSlots(&finds, &names) }
        finds.slots.sort { ($0.place, $0.name) < ($1.place, $1.name) }
        return ImageUses(bytes.head, layout, finds, names: names, starts: starts, order: order, settings)
    }

    // MARK: What there is to do

    private mutating func codeJobs(without data: [Range<UInt64>], _ gaps: inout ImageUsesGaps) -> [(ImageUsesJob, place: UInt64, size: UInt64)] {
        var jobs: [(ImageUsesJob, place: UInt64, size: UInt64)] = [], next = 0, hole = 0
        let starts = table.starts
        for room in layout.rooms where room.isCode {
            guard !room.isEncrypted else {
                gaps.formUnion(.encrypted)
                continue
            }
            let step: UInt64 = isIntel ? 1 : 4, first = functions.count
            var at = room.start, isCut = false
            while next < starts.count, starts[next] <= at { next += 1 }
            while hole > 0, data[hole - 1].upperBound > at { hole -= 1 }
            while at < room.end {
                while hole < data.count, data[hole].upperBound <= at { hole += 1 }
                if hole < data.count, data[hole].contains(at) {
                    at = min(data[hole].upperBound, room.end)
                    continue
                }
                while next < starts.count, starts[next] <= at { next += 1 }
                var end = next < starts.count ? min(starts[next], room.end) : room.end
                if hole < data.count { end = min(end, data[hole].lowerBound) }
                if end - at > ImageUsesLimit.function {
                    gaps.formUnion(.longFunction)
                    // ARM can go on anywhere; on Intel nobody knows where an instruction starts.
                    let cut = at + ImageUsesLimit.function
                    parts.insert(functions.count)
                    isCut = true
                    functions.append(at..<cut)
                    at = isIntel ? end : cut
                    continue
                }
                let even = at + (step - at % step) % step
                // Data on either side is in the middle of a function, as a rule.
                let isFunction = !isCut && (hole == 0 || data[hole - 1].upperBound != at) && (hole == data.count || data[hole].lowerBound != end)
                if !isFunction { parts.insert(functions.count) }
                isCut = false
                if even < end { functions.append(even..<end) }
                at = end
            }
            var from = first
            while from < functions.count {
                var to = from + 1
                while to < functions.count, functions[to].upperBound - functions[from].lowerBound <= ImageUsesLimit.piece { to += 1 }
                jobs.append((.code(from..<to), functions[from].lowerBound, functions[to - 1].upperBound - functions[from].lowerBound))
                from = to
            }
        }
        return jobs
    }

    private func relativeJobs(_ gaps: inout ImageUsesGaps) -> [(ImageUsesJob, place: UInt64, size: UInt64)] {
        var jobs: [(ImageUsesJob, place: UInt64, size: UInt64)] = []
        for room in layout.rooms {
            if room.use == .unknownRelative { gaps.formUnion(.relativePointers) }
            guard case .relative(let form) = room.use else { continue }
            guard !room.isEncrypted else {
                gaps.formUnion(.encrypted)
                continue
            }
            jobs.append((.relative(room.start..<room.end, form), room.start, room.end - room.start))
        }
        return jobs
    }

    private static func pieces(_ range: Range<UInt64>) -> [Range<UInt64>] {
        stride(from: range.lowerBound, to: range.upperBound, by: Int(ImageUsesLimit.piece)).map {
            $0..<min($0 + ImageUsesLimit.piece, range.upperBound)
        }
    }

    private func textJobs(_ gaps: inout ImageUsesGaps) -> [(ImageUsesJob, place: UInt64, size: UInt64)] {
        var jobs: [(ImageUsesJob, place: UInt64, size: UInt64)] = []
        for room in layout.rooms where room.use == .texts || room.use == .wideTexts {
            guard !room.isEncrypted else {
                gaps.formUnion(.encrypted)
                continue
            }
            jobs.append((.texts(room.start..<room.end, isWide: room.use == .wideTexts), room.start, room.end - room.start))
        }
        return jobs
    }

    private mutating func pointerJobs(_ commands: ImageUsesBytes.Commands, _ gaps: inout ImageUsesGaps) -> [(ImageUsesJob, place: UInt64, size: UInt64)] {
        var jobs: [(ImageUsesJob, place: UInt64, size: UInt64)] = []
        if commands.hasChains, bytes.part != nil {
            guard let list = commands.chains else {
                gaps.formUnion(.pointers)
                return []
            }
            let chains = ImageUsesChains(list, base: bytes.base)
            if chains.isDamaged { gaps.formUnion(.pointers) }
            if chains.isUnknown { gaps.formUnion(.pointerForm) }
            for (number, one) in chains.segments.enumerated() {
                let step = Int(ImageUsesLimit.piece / one.pageSize)
                guard let span = layout.span(of: one.start), UInt64(one.pages.count) <= (span.end - one.start + one.pageSize - 1) / one.pageSize else {
                    gaps.formUnion(.pointers)
                    continue
                }
                for from in stride(from: 0, to: one.pages.count, by: step) {
                    let pages = from..<min(from + step, one.pages.count)
                    let start = one.start + UInt64(from) * one.pageSize         // inside the segment
                    jobs.append((.chains(segment: number, pages: pages), start, UInt64(pages.count) * one.pageSize))
                }
            }
            self.chains = chains
            return jobs
        }
        // The addresses of an older library start near nought, as its numbers do: which is which stands in a list not read here.
        if bytes.part != nil, commands.hasOldList, bytes.base < 1 << 32 {
            gaps.formUnion(.pointerForm)
            return []
        }
        for room in layout.rooms where room.isData && [.other, .unknownRelative, .selectors, .constantTexts].contains(room.use) {
            guard !room.isEncrypted else {
                gaps.formUnion(.encrypted)
                continue
            }
            let start = room.start + (8 - room.start % 8) % 8
            guard start < room.end else { continue }
            for piece in Self.pieces(start..<room.end) { jobs.append((.words(piece), piece.lowerBound, piece.upperBound - piece.lowerBound)) }
        }
        return jobs
    }

    /// Where a text may be that is in no section for texts; each once, in order.
    private func pointedPlaces(_ rows: [ImageUseRow], _ order: [UInt32]) -> [UInt32] {
        var result: [UInt32] = [], last: UInt32?
        rows.withUnsafeBufferPointer { rows in
            order.withUnsafeBufferPointer { order in
                for index in 0..<order.count {
                    let row = rows[Int(order[index])]
                    // 3 and 4: `data` and `pointer`.
                    guard row.kind >= 3, last != row.target else { continue }
                    last = row.target
                    if let room = layout.room(of: layout.address(of: row.target)), room.use == .other || room.use == .unknownRelative, !room.isEncrypted { result.append(row.target) }
                }
            }
        }
        return result
    }

    private func pointedJobs() -> [(ImageUsesJob, place: UInt64, size: UInt64)] {
        var jobs: [(ImageUsesJob, place: UInt64, size: UInt64)] = [], from = 0
        while from < places.count {
            let start = layout.address(of: places[from]), end = layout.room(of: start)?.end ?? start
            var to = from + 1
            while to < places.count, layout.address(of: places[to]) < min(end, start + ImageUsesLimit.piece) { to += 1 }
            jobs.append((.pointed(from..<to), start, layout.address(of: places[to - 1]) - start + 1))
            from = to
        }
        return jobs
    }

    /// Without a list of imports: the slot that a stub reads belongs to the function that the stub is for.
    private func nameSlots(_ finds: inout ImageUsesFinds, _ names: inout [String]) {
        for row in finds.rows where row.kind == ImageUseKind.data.rawValue {
            let user = layout.address(of: row.user)
            guard layout.room(of: user)?.use == .stubs, let near = table.near(user, within: 16), near.name.kind == .imported else { continue }
            guard names.count < ImageUsesLimit.imports else { return }
            finds.slots.append(ImageSlotRow(place: row.target, name: UInt32(names.count)))
            names.append(String(decoding: near.name.name.utf8.prefix(ImageUsesLimit.name), as: UTF8.self))
        }
    }

    // MARK: Threads

    /// What the threads share.
    private final class Share: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 0, done: UInt64 = 0, rows = 0, texts = 0, isOver = false, gaps: ImageUsesGaps = []
        private var finds: [ImageUsesFinds?]

        init(_ count: Int) { finds = Array(repeating: nil, count: count) }

        func take() -> Int? {
            lock.withLock {
                guard !isOver, next < finds.count else { return nil }
                next += 1
                return next - 1
            }
        }

        func end(_ gap: ImageUsesGaps) { lock.withLock { (isOver, gaps) = (true, gaps.union(gap)) } }

        /// Jobs are taken in order and a taken one is finished: with a limit passed, those there are the first ones, for any
        /// number of threads.
        func keep(_ one: ImageUsesFinds, of number: Int, size: UInt64, _ settings: ImageUsesSettings) -> UInt64 {
            lock.withLock {
                finds[number] = one
                done += size
                rows += one.rows.count
                texts += one.texts.count
                if rows > settings.references || texts > settings.texts { isOver = true }
                return done
            }
        }

        func all(_ settings: ImageUsesSettings) -> ImageUsesFinds {
            lock.withLock {
                var result = ImageUsesFinds(gaps: gaps)
                result.rows.reserveCapacity(min(rows, settings.references))
                for number in finds.indices {
                    guard let one = finds[number] else { continue }
                    finds[number] = nil
                    result.gaps.formUnion(one.gaps)
                    let room = settings.references - result.rows.count, textRoom = settings.texts - result.texts.count
                    if one.rows.count > room { result.gaps.formUnion(.references) }
                    if one.texts.count > textRoom { result.gaps.formUnion(.texts) }
                    result.rows += one.rows.prefix(room)
                    result.texts += one.texts.prefix(textRoom)
                    result.slots += one.slots
                    if one.rows.count > room || one.texts.count > textRoom { break }
                }
                return result
            }
        }
    }

    private func run(_ all: [(job: ImageUsesJob, place: UInt64, size: UInt64)], _ stage: ImageUsesProgress.Stage) -> ImageUsesFinds {
        var total: UInt64 = 0, count = 0
        while count < all.count, all[count].size <= settings.bytes - total {
            total += all[count].size
            count += 1
        }
        let share = Share(count), jobs = Array(all.prefix(count)), whole = total
        @Sendable func work() {
            while let number = share.take() {
                guard isWanted() else { return share.end(.stopped) }
                do throws(ReadFault) {
                    // Nil: no longer wanted. Only whole jobs are kept.
                    guard let one = try finds(of: jobs[number].job) else { return share.end(.stopped) }
                    progress(ImageUsesProgress(stage: stage, done: share.keep(one, of: number, size: jobs[number].size, settings), total: whole))
                } catch { return share.end(.targetGone) }
            }
        }
        if settings.threads > 1, count > 1 {
            DispatchQueue.concurrentPerform(iterations: min(settings.threads, count)) { _ in work() }
        } else {
            work()
        }
        var result = share.all(settings)
        if count < all.count { result.gaps.formUnion(.bytes) }
        return result
    }

    // MARK: One job

    private func finds(of job: ImageUsesJob) throws(ReadFault) -> ImageUsesFinds? {
        switch job {
        case .code(let range): return try code(range)
        case .chains(let segment, let pages): return try chained(segment, pages)
        case .words(let range): return try pointers(range)
        case .texts(let range, let isWide): return try texts(range, isWide: isWide)
        case .relative(let range, let form): return try relative(range, form)
        case .pointed(let range): return try pointed(range)
        }
    }

    private func code(_ range: Range<Int>) throws(ReadFault) -> ImageUsesFinds? {
        guard let first = functions[range].first?.lowerBound, let last = functions[range].last?.upperBound, let room = layout.room(of: first),
              let own = layout.number(of: first) else { return ImageUsesFinds() }
        let (all, isWhole) = try bytes.at(first, Int(last - first))         // at most a piece, or one function
        var finds = ImageUsesFinds(gaps: isWhole ? [] : .unreadable), isStopped = false
        func add(_ user: UInt64, _ target: UInt64, _ kind: ImageUseKind) {
            let number: UInt32
            if target >= first, target < last {
                number = own + UInt32(target - first)
            } else {
                guard let other = layout.number(of: target), kind == .data || target >= room.start && target < room.end
                        || layout.room(of: target)?.isCode == true else { return }
                number = other
            }
            finds.rows.append(ImageUseRow(user: own + UInt32(user - first), target: number, kind: kind.rawValue))
        }
        if isIntel {
            for function in functions[range] {
                guard isWanted() else { return nil }
                do throws(InstructionRefusal) {
                    try ImageUsesIntel.read(all[Int(function.lowerBound - first)..<Int(function.upperBound - first)], at: function.lowerBound,
                                            stop: { !isWanted() }, add)
                } catch {
                    if error == .stopped { return nil }
                    finds.gaps.formUnion(.unreadable)
                }
            }
            return finds
        }
        let count = all.count / 4
        withUnsafeTemporaryAllocation(of: UInt64.self, capacity: ImageUsesArm.room) { pages in
            let marks = UnsafeMutablePointer<UInt8>.allocate(capacity: count + 1)
            defer { marks.deallocate() }
            all.withUnsafeBytes { raw in
                guard let words = raw.bindMemory(to: UInt32.self).baseAddress, let pages = pages.baseAddress else { return }
                pages.initialize(repeating: 0, count: ImageUsesArm.room)
                marks.initialize(repeating: 0, count: count + 1)
                func place(_ address: UInt64) -> Int { Int(address - first) / 4 }
                for function in functions[range] {
                    ImageUsesArm.mark(words, count: count, function: place(function.lowerBound)..<place(function.upperBound), marks: marks)
                }
                for (number, function) in functions[range].enumerated() {
                    if number % 64 == 0, !isWanted() {
                        isStopped = true
                        return
                    }
                    let start = place(function.lowerBound)
                    ImageUsesArm.read(words + start, count: place(function.upperBound) - start, at: function.lowerBound,
                                      isPart: parts.contains(range.lowerBound + number), hasLandings: hasLandings(function), marks: marks + start, pages: pages, add)
                }
            }
        }
        return isStopped ? nil : finds
    }

    private func hasLandings(_ function: Range<UInt64>) -> Bool {
        guard let landings else { return true }
        var low = 0, high = landings.count
        while low < high {
            let middle = low + (high - low) / 2
            if landings[middle] < function.lowerBound { low = middle + 1 } else { high = middle }
        }
        return low < landings.count && landings[low] < function.upperBound
    }

    private func relative(_ range: Range<UInt64>, _ form: ImageUsesRelative.Form) throws(ReadFault) -> ImageUsesFinds? {
        guard let own = layout.number(of: range.lowerBound) else { return ImageUsesFinds() }
        // A section lies in one segment, and all segments together have under 2^32 bytes.
        let size = Int(range.upperBound - range.lowerBound)
        var finds = ImageUsesFinds(), window: [UInt8] = [], start = 0, at = 0
        /// Has the next `count` bytes in the window, which are inside of the section. False: no longer wanted.
        func fill(_ count: Int) throws(ReadFault) -> Bool {
            guard start + window.count - at < count else { return true }
            guard isWanted() else { return false }
            let (bytes, isWhole) = try bytes.at(range.lowerBound + UInt64(at), min(size - at, Int(ImageUsesLimit.piece)))
            if !isWhole { finds.gaps.formUnion(.unreadable) }
            (window, start) = (bytes, at)
            return true
        }
        while at < size {
            guard try fill(min(16, size - at)) else { return nil }
            func word(_ index: Int) -> UInt32 { window.number32(at - start + index * 4) ?? 0 }
            guard let block = ImageUsesRelative.block(form, (word(0), word(1), word(2), word(3)), left: size - at) else {
                finds.gaps.formUnion(.relativePointers)
                break
            }
            if block.hasUnread { finds.gaps.formUnion(.relativePointers) }
            for run in [block.head, block.first, block.second] {
                let step = run.words * 4
                var rest = run.count
                while rest > 0 {
                    guard try fill(step) else { return nil }
                    let count = min(rest, (start + window.count - at) / step)
                    for row in 0..<(run.pointers == 0 ? 0 : count) {
                        for index in 0..<run.words where run.pointers >> UInt32(index) & 1 == 1 {
                            let place = at + row * step + index * 4
                            guard let word = window.number32(place - start),
                                  let target = ImageUsesRelative.target(word, at: range.lowerBound + UInt64(place), form),
                                  let number = layout.number(of: target) else { continue }
                            finds.rows.append(ImageUseRow(user: own + UInt32(place), target: number, kind: ImageUseKind.pointer.rawValue))
                        }
                    }
                    at += count * step
                    rest -= count
                }
            }
        }
        return finds
    }

    private func chained(_ segment: Int, _ pages: Range<Int>) throws(ReadFault) -> ImageUsesFinds? {
        guard let chains, let one = chains.segments.dropFirst(segment).first, let span = layout.span(of: one.start) else { return ImageUsesFinds() }
        var finds = ImageUsesFinds()
        for page in pages {
            guard one.pages[page] != ImageUsesChains.nothing else { continue }
            guard isWanted() else { return nil }
            let start = one.start + UInt64(page) * one.pageSize
            guard start < span.end else { break }
            let (all, isWhole) = try bytes.at(start, Int(min(one.pageSize, span.end - start)))
            guard isWhole else {
                finds.gaps.formUnion(.unreadable)
                continue
            }
            let own = span.first + UInt32(start - span.start)
            let isRight = all.withUnsafeBytes {
                ImageUsesChains.walk($0, first: one.pages[page], form: one.form, base: bytes.base) { at, meaning in
                    switch meaning {
                    case .pointer(let target):
                        guard let number = layout.number(of: target) else { return }
                        finds.rows.append(ImageUseRow(user: own + UInt32(at), target: number, kind: ImageUseKind.pointer.rawValue))
                    case .imported(let name):
                        if name < chains.names.count { finds.slots.append(ImageSlotRow(place: own + UInt32(at), name: UInt32(name))) }
                    }
                }
            }
            if !isRight { finds.gaps.formUnion(.pointers) }
        }
        return finds
    }

    private func pointers(_ range: Range<UInt64>) throws(ReadFault) -> ImageUsesFinds? {
        guard let own = layout.number(of: range.lowerBound) else { return ImageUsesFinds() }
        let (all, isWhole) = try bytes.at(range.lowerBound, Int(range.upperBound - range.lowerBound))
        var finds = ImageUsesFinds(gaps: isWhole ? [] : .unreadable)
        // A program's addresses have 47 bits; ARM may have a signature above them.
        let mask: UInt64 = isIntel ? .max : 0x7FFF_FFFF_FFFF
        all.withUnsafeBytes { raw in
            for (index, word) in raw.bindMemory(to: UInt64.self).enumerated() where word != 0 {
                guard let number = layout.number(of: UInt64(littleEndian: word) & mask) else { continue }
                finds.rows.append(ImageUseRow(user: own + UInt32(index * 8), target: number, kind: ImageUseKind.pointer.rawValue))
            }
        }
        return finds
    }

    /// Texts one behind the other, each with a nought at its end; the last one may end with the section.
    private func texts(_ range: Range<UInt64>, isWide: Bool) throws(ReadFault) -> ImageUsesFinds? {
        var finds = ImageUsesFinds(), isInside = false
        let unit = isWide ? 2 : 1
        var at = range.lowerBound + (isWide ? range.lowerBound % 2 : 0)
        while at < range.upperBound {
            guard isWanted() else { return nil }
            let size = Int(min(ImageUsesLimit.piece, range.upperBound - at)), isLast = UInt64(size) == range.upperBound - at
            guard size >= unit, let own = layout.number(of: at) else { break }
            let (all, isWhole) = try bytes.at(at, size)
            if !isWhole { finds.gaps.formUnion(.unreadable) }
            let used = all.withUnsafeBytes { raw -> Int in
                var from = 0, end = 0
                func add() {
                    defer { isInside = false }
                    guard end > from, !isInside else { return }     // inside: the end of one that was too long
                    let text = UnsafeRawBufferPointer(rebasing: raw[from..<end])
                    let found = isWide ? ImageUsesTexts.measureWide(text, isSure: true).map { ($0, ImageTextCoding.utf16) } : ImageUsesTexts.measure(text)
                    guard let (letters, coding) = found, letters >= settings.shortestText else { return }
                    finds.texts.append(ImageTextRow(place: own + UInt32(from), length: UInt32(end - from), coding: coding.rawValue))
                }
                while end + unit <= size {
                    if raw[end] == 0, !isWide || raw[end + 1] == 0 {
                        add()
                        from = end + unit
                    }
                    end += unit
                }
                if isLast { add() }
                return from
            }
            if isLast { break }
            if used == 0 {                                      // nowhere an end
                finds.gaps.formUnion(.longText)
                isInside = true
                at += UInt64(size)
            } else {
                at += UInt64(used)
            }
        }
        return finds
    }

    private func pointed(_ range: Range<Int>) throws(ReadFault) -> ImageUsesFinds? {
        guard let first = places[range].first, let last = places[range].last else { return ImageUsesFinds() }
        let start = layout.address(of: first)
        guard let room = layout.room(of: start) else { return ImageUsesFinds() }
        let end = min(room.end, layout.address(of: last) + UInt64(ImageUsesLimit.pointedText) + 2)
        let (all, isWhole) = try bytes.at(start, Int(end - start))
        var finds = ImageUsesFinds(gaps: isWhole ? [] : .unreadable)
        all.withUnsafeBytes { raw in
            for place in places[range] {
                guard let found = ImageUsesTexts.pointed(raw, from: Int(place - first), shortest: settings.shortestText, isEven: place % 2 == 0) else { continue }
                if found.isLong {
                    finds.gaps.formUnion(.longText)
                } else {
                    finds.texts.append(ImageTextRow(place: place, length: UInt32(found.length), coding: found.coding.rawValue))
                }
            }
        }
        return finds
    }
}

enum ImageUsesOrder {
    static func isByUser(_ rows: [ImageUseRow]) -> Bool {
        rows.withUnsafeBufferPointer { rows in
            var index = 1
            while index < rows.count {
                if rows[index - 1].user > rows[index].user { return false }
                index += 1
            }
            return true
        }
    }

    static func byTarget(_ rows: [ImageUseRow]) -> [UInt32] {
        sorted([UInt32](unsafeUninitializedCapacity: rows.count) { targets, count in
            rows.withUnsafeBufferPointer { rows in
                var index = 0
                while index < rows.count {
                    (targets.baseAddress! + index).initialize(to: rows[index].target)
                    index += 1
                }
            }
            count = rows.count
        })
    }

    /// The indexes of the numbers, sorted by them; equal ones stay in their order.
    static func sorted(_ numbers: [UInt32]) -> [UInt32] {
        var from = (0..<UInt32(numbers.count)).map { $0 }, to = [UInt32](repeating: 0, count: numbers.count)
        for shift in [UInt32(0), 11, 22] {
            var counts = [Int](repeating: 0, count: 2_049)
            numbers.withUnsafeBufferPointer { numbers in
                counts.withUnsafeMutableBufferPointer { counts in
                    for index in 0..<numbers.count { counts[Int(numbers[index] >> shift & 2_047) + 1] += 1 }
                    for index in 1..<2_049 { counts[index] += counts[index - 1] }
                    from.withUnsafeBufferPointer { from in
                        to.withUnsafeMutableBufferPointer { to in
                            for index in 0..<from.count {
                                let own = from[index], digit = Int(numbers[Int(own)] >> shift & 2_047)
                                to[counts[digit]] = own
                                counts[digit] += 1
                            }
                        }
                    }
                }
            }
            swap(&from, &to)
        }
        return from
    }
}

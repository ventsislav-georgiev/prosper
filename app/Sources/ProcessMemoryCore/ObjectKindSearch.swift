import Foundation

/// #3541: which kind of object lies at each of some addresses. It reads nothing itself: `question` says what to read, `take` gets
/// the answers, until a question is empty.
///
/// Each step is worked out from the blocks that are here. Where one is missing it is asked for, and the step begins anew when
/// it came. What does not fit in every step has no answer.
public struct ObjectKindSearch: Sendable, PointerMapPrivate {
    /// Memory can be read or not in larger pieces than this, so a block is there whole or not at all.
    static let block = ObjectKindMemory.block

    public let addresses: [UInt64]
    /// One for each address, as far as they are known: nil is also "nothing is known of it".
    public private(set) var answers: [ObjectAnswer?]
    public private(set) var isDone = false
    /// The limit for readings was reached: there may be more.
    public private(set) var isCut = false
    /// Blocks asked for so far.
    public private(set) var readings = 0
    /// For the next search; after one that was left in the middle too.
    public var store: ObjectKindStore { reader.store }

    private let limit: Int
    private var reader: ObjectKindReader
    private var open: [Int], blocks: [UInt64: [UInt8]] = [:], asked: [UInt64] = []

    /// Nil: too many addresses. `names`: what is loaded of the names just now; nothing is loaded for this.
    public init?(addresses: [UInt64], modules: ProgramModules, names: ProgramNamesView? = nil, store: ObjectKindStore = ObjectKindStore()) {
        self.init(addresses: addresses, modules: modules, names: names, store: store, limit: ObjectKindLimit.readings)
    }

    init?(addresses: [UInt64], modules: ProgramModules, names: ProgramNamesView? = nil, store: ObjectKindStore = ObjectKindStore(), limit: Int) {
        guard addresses.count <= ObjectKindLimit.addresses else { return nil }
        (self.addresses, self.limit) = (addresses, limit)
        answers = Array(repeating: nil, count: addresses.count)
        open = Array(addresses.indices)
        reader = ObjectKindReader(modules: modules, names: names, store: store)
    }

    /// The next page, never more than the tool answers at once. Empty: the search is done.
    package mutating func question() -> [MemorySpot] {
        if !isDone, asked.isEmpty { work() }
        return asked.map { MemorySpot(address: $0, count: Int(Self.block)) }
    }

    /// The answers to the last question. Of another number than was asked for: nothing could be read.
    package mutating func take(_ answers: [[UInt8]?]) {
        for (number, start) in asked.enumerated() {
            let bytes = answers.count == asked.count ? answers[number] : nil
            blocks[start] = (bytes?.count ?? 0) <= Int(Self.block) ? bytes ?? [] : []
        }
        asked = []
    }

    private mutating func work() {
        let memory = ObjectKindMemory(blocks)
        var left: [Int] = []
        for number in open {
            // The only fault is that of a block that is still to come.
            do throws(ImageFault) { answers[number] = try reader.answer(addresses[number], memory) } catch { left.append(number) }
        }
        open = left
        let room = min(MemorySearch.most, limit - readings)
        asked = Array(memory.wanted.sorted().prefix(room))
        readings += asked.count
        guard asked.isEmpty else { return }
        (isCut, isDone) = (!open.isEmpty, true)
        (open, blocks) = ([], [:])
        reader.forget()
    }
}

/// The blocks that are here, and those that somebody looked for. Lives for one round.
final class ObjectKindMemory: ImageClassNumbers, PointerMapPrivate {
    static let block: UInt64 = 256
    private let blocks: [UInt64: [UInt8]]
    private(set) var wanted: Set<UInt64> = []

    init(_ blocks: [UInt64: [UInt8]]) { self.blocks = blocks }

    /// The bytes from there to the end of their block; empty when there are none.
    private func rest(_ at: UInt64) throws(ImageFault) -> ArraySlice<UInt8> {
        guard at >= 0x1_0000, at <= ImageClassReader.places else { return [] }
        let start = at / Self.block * Self.block
        guard let bytes = blocks[start] else {
            wanted.insert(start)
            throw .stopped
        }
        return bytes.dropFirst(Int(at - start))
    }

    private func bytes(_ base: UInt64, _ offset: UInt64, _ count: Int) throws(ImageFault) -> [UInt8] {
        let (at, isOver) = base.addingReportingOverflow(offset)
        guard !isOver else { return [] }
        let first = try rest(at).prefix(count)
        // Only a number across the end of a block goes on in the next one. `rest` has a limit far below the highest address.
        guard !first.isEmpty, first.count < count, (at + UInt64(first.count)) % Self.block == 0 else { return Array(first) }
        return Array(first) + (try rest(at + UInt64(first.count)).prefix(count - first.count))
    }

    func number64(_ base: UInt64, _ offset: UInt64) throws(ImageFault) -> UInt64? { try bytes(base, offset, 8).image64(0) }
    func number32(_ base: UInt64, _ offset: UInt64) throws(ImageFault) -> UInt32? { try bytes(base, offset, 4).image32(0) }

    /// A name up to the nought that ends it: whole, no longer than the limit, and without a sign that no name has.
    func name(_ at: UInt64) throws(ImageFault) -> String? {
        var at = at, letters: [UInt8] = []
        while letters.count <= ObjectKindLimit.name {
            let bytes = try rest(at)
            guard !bytes.isEmpty else { return nil }
            let new = bytes.prefix { $0 != 0 }
            letters += new
            if new.count < bytes.count {
                guard !letters.isEmpty, letters.count <= ObjectKindLimit.name, letters.allSatisfy({ $0 >= 32 && $0 != 127 }) else { return nil }
                return String(validating: letters, as: UTF8.self)
            }
            at += UInt64(new.count)                     // `rest` gave bytes, so it is no higher than its limit
            guard at % Self.block == 0 else { return nil }
        }
        return nil
    }
}

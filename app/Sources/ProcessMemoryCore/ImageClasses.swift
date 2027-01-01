import Foundation

/// #3424: the methods of an image, out of what its Objective-C classes say of themselves. A program whose table of names was
/// taken away still has them, since the running system needs them. Each by its code address, as "-[Name selector]",
/// "+[Name selector]" or "-[Name(Category) selector]", in order; the same name at the same address once.
///
/// Only out of memory: in a file the pointers between the classes are not set yet.
struct ImageClasses: Sendable, PointerMapPrivate {
    /// By address, then by name. Their letters are in `block`.
    let entries: [ImageEntry]
    let block: [UInt8]
    let damage: [ImageDamage]
    /// Those whose name could be read.
    let classes: Int, categories: Int
    /// Of the classes: the running system has set up its own record for so many.
    let inUse: Int
    /// Methods whose code is in no part of this image: another library took their place.
    let elsewhere: Int

    static let classLists: Set<String> = ["__objc_classlist", "__objc_nlclslist"]
    static let categoryList = "__objc_catlist"

    static func areIn(_ head: ImageHead) -> Bool {
        head.segments.contains { $0.sections.contains { $0.size > 0 && (classLists.contains($0.name) || $0.name == categoryList) } }
    }

    /// `selectors`: from where the shared cache counts the names of its methods; nil when it is not known for certain. Then
    /// those that need it are a gap.
    init(_ head: ImageHead, from source: any ImageSource, selectors: UInt64? = nil,
         isWanted: @escaping () -> Bool = { true }) throws(ImageFault) {
        try self.init(head, ImageReader(source: source, work: ImageWork(isWanted)), selectors: selectors)
    }

    init(_ head: ImageHead, _ reader: ImageReader, selectors: UInt64?) throws(ImageFault) {
        var found = ImageClassReader(head, reader, selectors: selectors)
        if head.isFile {
            if Self.areIn(head) { found.note(.onlyInMemory) }
        } else {
            try found.readAll()
        }
        var all = found.entries
        let block = found.block
        try block.withUnsafeBufferPointer { block throws(ImageFault) in
            try ImageSort.sort(&all, reader.work) { a, b in
                a.address != b.address ? a.address < b.address : ImageTable.compare(block, a, b) < 0
            }
            var once: [ImageEntry] = []
            once.reserveCapacity(all.count)
            for entry in all {
                try reader.work.step()
                if let last = once.last, last.address == entry.address, ImageTable.compare(block, last, entry) == 0 { continue }
                once.append(entry)
            }
            all = once
        }
        (entries, self.block, damage) = (all, block, found.damage)
        (classes, categories, inUse, elsewhere) = (found.classes, found.categories, found.inUse, found.elsewhere)
    }

    /// A stranger's text: `ImageReadable.shown` makes what may be drawn of it.
    func name(_ number: Int) -> String? {
        guard entries.indices.contains(number) else { return nil }
        let entry = entries[number]
        return String(decoding: block[Int(entry.start)..<Int(entry.start) + Int(entry.length)], as: UTF8.self)
    }
}

enum ImageClassLimit {
    /// Entries of one list of classes or categories; methods, or lists, of one list.
    static let classes: UInt64 = 1 << 18
    static let methods: UInt32 = 1 << 16
    /// Methods and lists that are looked at in one image, and letters read for them, also those that come to nothing.
    static let all = 4 << 20
    static let letters = 512 << 20
}

/// What the classes lead to lies in many places, and much of it close together: the last blocks are kept. A block is no
/// larger than the smallest page, so one that is not there costs only itself.
final class ImageClassMemory: ImageClassNumbers {
    static let block: UInt64 = 4_096
    private static let count: UInt64 = 1_024
    private let reader: ImageReader
    private var starts = [UInt64](repeating: .max, count: Int(count))
    private var blocks = [[UInt8]](repeating: [], count: Int(count))
    /// All that was read for names.
    private(set) var letters = 0

    init(_ reader: ImageReader) { self.reader = reader }

    /// The number of the kept block with this address.
    private func load(_ at: UInt64) throws(ImageFault) -> Int? {
        let start = at / Self.block * Self.block, slot = Int(at / Self.block % Self.count)
        guard start < UInt64.max - Self.block else { return nil }
        if starts[slot] != start {
            blocks[slot] = try reader.bytes(start..<start + Self.block, block: Self.block)
            starts[slot] = start
        }
        return slot
    }

    /// The bytes from there on, fewer when some are not there.
    func bytes(_ at: UInt64, _ count: Int) throws(ImageFault) -> [UInt8] {
        var result: [UInt8] = [], at = at
        while result.count < count, let slot = try load(at) {
            let from = Int(at % Self.block), end = min(from + count - result.count, blocks[slot].count)
            guard from < end else { break }
            result.append(contentsOf: blocks[slot][from..<end])
            guard end == Int(Self.block) else { break }
            at += UInt64(end - from)                    // the block ends before the highest address
        }
        return result
    }

    /// The number `offset` bytes behind the address; nil when it is not there.
    func number64(_ base: UInt64, _ offset: UInt64 = 0) throws(ImageFault) -> UInt64? {
        try reader.work.step()
        let (at, isOver) = base.addingReportingOverflow(offset)
        guard !isOver, let slot = try load(at) else { return nil }
        if let number = blocks[slot].image64(Int(at % Self.block)) { return number }
        return try bytes(at, 8).image64(0)
    }

    func number32(_ base: UInt64, _ offset: UInt64 = 0) throws(ImageFault) -> UInt32? {
        try reader.work.step()
        let (at, isOver) = base.addingReportingOverflow(offset)
        guard !isOver, let slot = try load(at) else { return nil }
        if let number = blocks[slot].image32(Int(at % Self.block)) { return number }
        return try bytes(at, 4).image32(0)
    }

    func spend(_ count: Int) throws(ImageFault) {
        letters += count
        try reader.work.step(count / 16 + 1)
    }

    /// Adds the letters up to the nought that ends them. Else says why not; what was added until then is the caller's to remove.
    func text(_ at: UInt64, into all: inout [UInt8], limit: Int) throws(ImageFault) -> ImageDamage.Reason? {
        var at = at, left = limit
        while true {
            guard let slot = try load(at) else { return .outside }
            let from = Int(at % Self.block), count = blocks[slot].count
            guard from < count else { return .outside }
            let length = blocks[slot].withUnsafeBytes { bytes in
                memchr(bytes.baseAddress! + from, 0, count - from).map { $0 - UnsafeMutableRawPointer(mutating: bytes.baseAddress! + from) }
            }
            let taken = length ?? count - from
            try spend(taken)
            guard taken <= left else { return .overLimit }
            all.append(contentsOf: blocks[slot][from..<from + taken])
            if length != nil { return nil }
            guard count == Int(Self.block) else { return .cutOff }
            left -= taken
            at += UInt64(taken)
        }
    }
}

import Foundation

/// The pointers in the data of a file, which are only set when the program starts. In a new file each page has a chain: a
/// word tells what is meant and how far the next one is. Read are the forms of programs and libraries for the Mac (1, 2, 6, 9
/// and 12); not those of the kernel, of firmware and of the shared cache's own files, and no packed list of names.
struct ImageUsesChains: Sendable {
    struct Segment: Equatable, Sendable {
        let start: UInt64
        let pageSize: UInt64
        let form: UInt16
        /// Where its first pointer is in each page.
        let pages: [UInt16]
    }

    enum Meaning: Equatable {
        case pointer(UInt64)
        case imported(Int)
    }

    static let forms: Set<UInt16> = [1, 2, 6, 9, 12]
    static let nothing: UInt16 = 0xFFFF

    private(set) var segments: [Segment] = []
    /// Of the imports, by number; an empty one could not be read.
    private(set) var names: [String] = []
    private(set) var isDamaged = false
    private(set) var isUnknown = false

    init(_ bytes: [UInt8], base: UInt64) {
        guard let version = bytes.number32(0), let starts = bytes.number32(4), let imports = bytes.number32(8), let symbols = bytes.number32(12),
              let count = bytes.number32(16), let importForm = bytes.number32(20), let packed = bytes.number32(24),
              let segmentCount = bytes.number32(Int(starts)) else {
            isDamaged = true
            return
        }
        guard version == 0 else {
            isUnknown = true
            return
        }
        readNames(bytes, Int(imports), Int(symbols), count, importForm, packed)
        guard segmentCount <= 1_024 else {
            isDamaged = true
            return
        }
        for number in 0..<Int(segmentCount) {
            guard let offset = bytes.number32(Int(starts) + 4 + number * 4) else {
                isDamaged = true
                return
            }
            guard offset > 0 else { continue }
            let at = Int(starts) + Int(offset)                  // both under 2^32
            guard let size = bytes.number16(at + 4), let form = bytes.number16(at + 6), let place = bytes.number64(at + 8),
                  let pageCount = bytes.number16(at + 20), at + 22 + Int(pageCount) * 2 <= bytes.count, size == 0x1000 || size == 0x4000 else {
                isDamaged = true
                continue
            }
            guard Self.forms.contains(form) else {
                isUnknown = true
                continue
            }
            segments.append(Segment(start: base &+ place, pageSize: UInt64(size), form: form,
                                    pages: (0..<Int(pageCount)).map { bytes.number16(at + 22 + $0 * 2) ?? Self.nothing }))
        }
        segments.sort { $0.start < $1.start }
    }

    private mutating func readNames(_ bytes: [UInt8], _ table: Int, _ letters: Int, _ count: UInt32, _ form: UInt32, _ packed: UInt32) {
        guard count > 0 else { return }
        guard packed == 0, (1...3).contains(form) else {
            isUnknown = true
            return
        }
        guard count <= ImageUsesLimit.imports else {
            isDamaged = true
            return
        }
        let step = form == 1 ? 4 : form == 2 ? 8 : 16
        var total = 0
        for number in 0..<Int(count) {
            let at = table + number * step
            let offset = form == 3 ? bytes.number64(at).map { Int($0 >> 32) } : bytes.number32(at).map { Int($0 >> 9) }
            guard let offset, letters + offset < bytes.count, total < ImageUsesLimit.nameBytes else {
                isDamaged = true
                return
            }
            let name = bytes[(letters + offset)...].prefix(ImageUsesLimit.name).prefix { $0 != 0 }
            total += name.count
            names.append(String(decoding: name, as: UTF8.self))
        }
    }

    /// What a word of a chain means, and how many bytes further the next is; nought for the last.
    static func meaning(_ word: UInt64, form: UInt16, base: UInt64) -> (meaning: Meaning, next: UInt64) {
        if form == 2 || form == 6 {
            let next = (word >> 51 & 0xFFF) * 4
            if word >> 63 == 1 { return (.imported(Int(word & 0xFF_FFFF)), next) }
            let target = word & 0xF_FFFF_FFFF
            return (.pointer(form == 6 ? base &+ target : target), next)
        }
        let next = (word >> 51 & 0x7FF) * 8, isSigned = word >> 63 == 1
        if word >> 62 & 1 == 1 { return (.imported(Int(word & (form == 12 ? 0xFF_FFFF : 0xFFFF))), next) }
        // A signed one always counts from the start of the library.
        if isSigned { return (.pointer(base &+ (word & 0xFFFF_FFFF)), next) }
        let target = word & 0x7FF_FFFF_FFFF
        return (.pointer(form == 1 ? target : base &+ target), next)
    }

    /// The pointers of one page. False when the chain leads out of it.
    static func walk(_ page: UnsafeRawBufferPointer, first: UInt16, form: UInt16, base: UInt64, _ found: (Int, Meaning) -> Void) -> Bool {
        guard first != nothing else { return true }
        var at = Int(first)
        while true {
            guard page.count >= 8, at <= page.count - 8 else { return false }
            let (meaning, next) = meaning(UInt64(littleEndian: page.loadUnaligned(fromByteOffset: at, as: UInt64.self)), form: form, base: base)
            found(at, meaning)
            guard next > 0 else { return true }
            at += Int(next)                                     // under 16 KB, and always forward
        }
    }
}

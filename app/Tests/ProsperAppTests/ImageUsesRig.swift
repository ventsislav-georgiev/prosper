import Foundation
@testable import ImageUsesCore
@testable import ProcessMemoryCore
import XCTest

/// #3414: small libraries with sections of any kind; `ImageMaker` (#3398) has three fixed ones. An offset is the same in the file
/// and from the start of the library.
struct ImageUsesMaker {
    struct Section {
        var name: String, at: UInt64, bytes: [UInt8], flags: UInt32 = 0, step: UInt32 = 0
        var size: UInt64?
    }

    static let base: UInt64 = 0x1_0000_0000, dataAt: UInt64 = 0x4000, tablesAt: UInt64 = 0x8000
    static let code: UInt32 = 0x8000_0400, stubs: UInt32 = 0x8000_0408, texts: UInt32 = 2

    var cpu = ImageMaker.arm, subtype: UInt32 = 0, base = Self.base
    /// In __TEXT when they lie before `dataAt`, else in __DATA.
    var sections: [Section] = []
    var starts: [UInt64] = []
    /// Of the stubs, one after another.
    var stubNames: [String] = []
    var chains: [UInt8]?
    var hasOldList = false
    var dataInCode: [(offset: UInt32, length: UInt16)] = []
    var uuid: [UInt8]? = ImageMaker.uuid
    var cryptID: UInt32 = 0
    var dataSize: UInt64 = 0x1_0000

    static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
    static func words(_ words: [UInt32]) -> [UInt8] { words.flatMap { bytes($0) } }

    func build() -> [UInt8] {
        typealias M = ImageUsesMaker
        func name(_ text: String) -> [UInt8] { Array(text.utf8) + [UInt8](repeating: 0, count: 16 - text.utf8.count) }
        var tables: [UInt8] = []
        func table(_ bytes: [UInt8]) -> (UInt32, UInt32) {
            defer { tables += bytes + [UInt8](repeating: 0, count: (8 - bytes.count % 8) % 8) }
            return (UInt32(M.tablesAt) + UInt32(tables.count), UInt32(bytes.count))
        }
        var last: UInt64 = 0
        let begins = table(starts.sorted().flatMap { start -> [UInt8] in
            defer { last = start }
            return ImageMaker.number(start - last)
        } + [0, 0])
        var letters: [UInt8] = [0], rows: [UInt8] = []
        for one in stubNames {
            rows += M.bytes(UInt32(letters.count)) + [1, 0, 0, 0] + M.bytes(UInt64(0))
            letters += Array(one.utf8) + [0]
        }
        let symbols = table(rows), strings = table(letters), wanted = table(M.words((0..<UInt32(stubNames.count)).map { $0 }))
        var commands: [[UInt8]] = [M.words([0x26, 16, begins.0, begins.1]),
                                   M.words([2, 24, symbols.0, UInt32(stubNames.count), strings.0, strings.1]),
                                   M.words([0xB, 80] + [UInt32](repeating: 0, count: 12) + [wanted.0, UInt32(stubNames.count), 0, 0, 0, 0]),
                                   M.words([0x2C, 24, 0x1000, 0x1000, cryptID, 0])]
        if let uuid { commands.append(M.words([0x1B, 24]) + uuid) }
        if let chains {
            let place = table(chains)
            commands.append(M.words([0x8000_0034, 16, place.0, place.1]))
        }
        if hasOldList { commands.append(M.words([0x8000_0022, 48] + [UInt32](repeating: 0, count: 10))) }
        if !dataInCode.isEmpty {
            let place = table(dataInCode.flatMap { M.bytes($0.offset) + M.bytes($0.length) + M.bytes(UInt16(1)) })
            commands.append(M.words([0x29, 16, place.0, place.1]))
        }
        func segment(_ own: String, _ at: UInt64, _ long: UInt64, _ size: UInt64, _ access: UInt32, _ inside: [Section]) -> [UInt8] {
            var out = M.words([0x19, UInt32(72 + 80 * inside.count)]) + name(own)
            for number in [base + at, size, at, long] { out += M.bytes(number) }
            out += M.words([access, access, UInt32(inside.count), 0])
            for one in inside {
                out += name(one.name) + name(own) + M.bytes(base + one.at) + M.bytes(one.size ?? UInt64(one.bytes.count))
                out += M.words([UInt32(one.at), 3, 0, 0, one.flags, 0, one.step, 0])
            }
            return out
        }
        commands.append(segment("__TEXT", 0, M.dataAt, M.dataAt, 5, sections.filter { $0.at < M.dataAt }))
        commands.append(segment("__DATA", M.dataAt, M.tablesAt - M.dataAt, dataSize, 3, sections.filter { $0.at >= M.dataAt }))
        commands.append(segment("__LINKEDIT", 0x10_0000, 0, 0x1_0000, 1, []))
        // Its bytes lie elsewhere in the file than in memory.
        let at = commands.count - 1
        commands[at].replaceSubrange(40..<56, with: M.bytes(M.tablesAt) + M.bytes(UInt64(tables.count)))
        let all = commands.flatMap { $0 }
        var file = M.words([ImageHead.wide, cpu, subtype, 6, UInt32(commands.count), UInt32(all.count), 0x85, 0]) + all
        precondition(file.count <= 0x1000, "no room for the commands")
        file += [UInt8](repeating: 0, count: Int(M.tablesAt) - file.count)
        for one in sections where !one.bytes.isEmpty { file.replaceSubrange(Int(one.at)..<Int(one.at) + one.bytes.count, with: one.bytes) }
        return file + tables
    }

    /// A list of chains for the one page at the start of __DATA.
    static func chains(form: UInt16, first: UInt16, imports: [String] = [], page: UInt16 = 0x4000) -> [UInt8] {
        // Head 28 and 4, starts at 32: count 3, three offsets, then the segment at 16 more.
        let segment = bytes(UInt32(24)) + bytes(page) + bytes(form) + bytes(dataAt) + bytes(UInt32(0)) + bytes(UInt16(1)) + bytes(first)
        var names: [UInt8] = [0], rows: [UInt8] = []
        for one in imports {
            rows += bytes(UInt32(names.count) << 9 | 1)
            names += Array(one.utf8) + [0]
        }
        let importsAt = 32 + 16 + segment.count
        return words([0, 32, UInt32(importsAt), UInt32(importsAt + rows.count), UInt32(imports.count), 1, 0, 0]) + words([3, 0, 16, 0]) + segment + rows + names
    }
}

/// Words of ARM code.
enum ArmWord {
    static let nop: UInt32 = 0xD503_201F, ret: UInt32 = 0xD65F_03C0
    private static func far(_ from: UInt64, _ to: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: Int64(bitPattern: to &- from) >> 2) }
    static func bl(_ from: UInt64, _ to: UInt64) -> UInt32 { 0x9400_0000 | far(from, to) & 0x3FF_FFFF }
    static func b(_ from: UInt64, _ to: UInt64) -> UInt32 { 0x1400_0000 | far(from, to) & 0x3FF_FFFF }
    static func bEqual(_ from: UInt64, _ to: UInt64) -> UInt32 { 0x5400_0000 | (far(from, to) & 0x7_FFFF) << 5 }
    static func cbz(_ register: UInt32, _ from: UInt64, _ to: UInt64) -> UInt32 { 0xB400_0000 | (far(from, to) & 0x7_FFFF) << 5 | register }
    static func tbnz(_ register: UInt32, _ from: UInt64, _ to: UInt64) -> UInt32 { 0x3700_0000 | (far(from, to) & 0x3FFF) << 5 | register }
    static func adr(_ register: UInt32, _ from: UInt64, _ to: UInt64) -> UInt32 {
        let distance = UInt32(truncatingIfNeeded: to &- from)
        return 0x1000_0000 | (distance & 3) << 29 | (distance >> 2 & 0x7_FFFF) << 5 | register
    }
    static func adrp(_ register: UInt32, _ from: UInt64, _ to: UInt64) -> UInt32 {
        let pages = UInt32(truncatingIfNeeded: Int64(bitPattern: (to >> 12) &- (from >> 12)))
        return 0x9000_0000 | (pages & 3) << 29 | (pages >> 2 & 0x7_FFFF) << 5 | register
    }
    static func add(_ to: UInt32, _ base: UInt32, _ number: UInt64) -> UInt32 { 0x9100_0000 | UInt32(number & 0xFFF) << 10 | base << 5 | to }
    static func ldr(_ to: UInt32, _ base: UInt32, _ number: UInt64) -> UInt32 { 0xF940_0000 | (UInt32(number & 0xFFF) / 8) << 10 | base << 5 | to }
    static func str(_ from: UInt32, _ base: UInt32, _ number: UInt64) -> UInt32 { 0xF900_0000 | (UInt32(number & 0xFFF) / 8) << 10 | base << 5 | from }
    static func ldrBeside(_ to: UInt32, _ from: UInt64, _ place: UInt64) -> UInt32 { 0x5800_0000 | (far(from, place) & 0x7_FFFF) << 5 | to }
}

enum ImageUsesRig {
    static let part = ImagePart(offset: 0, size: .max, processor: .arm64)

    static func table(_ bytes: [UInt8]) throws -> (ImageFile, ImageTable) {
        let file = ImageFile(Data(bytes))
        return (file, try ImageTable(ImageHead(file: file, part: part), from: file))
    }

    static func read(_ maker: ImageUsesMaker, _ settings: ImageUsesSettings = .init()) throws -> ImageUses {
        let (file, table) = try table(maker.build())
        return try ImageUses(file: file, part: part, table: table, settings: settings)
    }

    /// The same bytes in memory. The pointers in them are as the caller made them.
    static func memory(_ maker: ImageUsesMaker, slide: UInt64) throws -> (ImageMemory, ImageTable) {
        let file = maker.build(), start = maker.base &+ slide
        let memory = ImageMemory(FakeTarget([
            (start, Array(file.prefix(Int(ImageUsesMaker.tablesAt))) + [UInt8](repeating: 0, count: 0x8000)),
            (start + 0x10_0000, Array(file.dropFirst(Int(ImageUsesMaker.tablesAt)))),
        ]))
        return (memory, try ImageTable(ImageHead(memory: memory, at: start), from: memory))
    }

    static func hex(_ address: UInt64, _ base: UInt64 = ImageUsesMaker.base) -> String { String(address &- base, radix: 16) }

    static func lines(_ uses: ImageUses, base: UInt64 = ImageUsesMaker.base) -> [String] {
        uses.rows.map { "\(hex(uses.layout.address(of: $0.user), base)) \(hex(uses.layout.address(of: $0.target), base)) \(ImageUseKind(rawValue: $0.kind)!)" }
    }

    static func lines(_ page: ImageUsesPage<ImageUse>) -> [String] { page.rows.map { "\(hex($0.user)) \(hex($0.target)) \($0.kind)" } }

    /// Everything an answer can be made of, to compare two results.
    static func all(_ uses: ImageUses) -> [String] {
        lines(uses) + ["\(uses.order)", "\(uses.starts)", "\(uses.names)", "\(uses.slots.map { "\($0.place) \($0.name)" })",
                       "\(uses.texts.map { "\($0.place) \($0.length) \($0.coding)" })", "\(uses.gaps.rawValue)"]
    }

    static func fault(_ body: () throws -> Void) -> ImageUsesFault? {
        do { try body() } catch { return error as? ImageUsesFault }
        return nil
    }
}

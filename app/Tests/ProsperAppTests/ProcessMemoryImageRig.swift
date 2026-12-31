import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3398: small program files, made byte by byte.
struct ImageMaker {
    struct Symbol {
        var name: String, type: UInt8, section: UInt8 = 0, marks: UInt16 = 0, value: UInt64 = 0
    }
    struct Export {
        var name: String, flags: UInt64 = 0, offset: UInt64 = 0
    }

    static let arm: UInt32 = 0x0100_000C, intel: UInt32 = 0x0100_0007
    static let base: UInt64 = 0x1_0000_0000
    static let data = base + 0x10_0000, tables = base + 0x4000_0000
    static let uuid: [UInt8] = Array(1...16)
    /// Of the bytes for __TEXT and __DATA; the tables come after them.
    static let textSize = 0x680, dataSize = 0x40

    var cpu = arm, subtype: UInt32 = 0, kind: UInt32 = 6, flags: UInt32 = 0x85
    var stubStep: UInt32 = 12, cryptID: UInt32 = 0
    var symbols: [Symbol] = [
        .init(name: "", type: 0x64, section: 1, value: base + 0x400),                  // for a debugger
        .init(name: "/Users/example/main.o", type: 0x66),
        .init(name: "_helper", type: 0x0E, section: 1, value: base + 0x480),
        .init(name: "_main", type: 0x0F, section: 1, value: base + 0x400),
        .init(name: "_twin", type: 0x0E, section: 1, value: base + 0x400),
        .init(name: "_helper", type: 0x0E, section: 1, value: base + 0x5C0),
        .init(name: "_hidden", type: 0x1F, section: 1, value: base + 0x440),
        .init(name: "_value", type: 0x0F, section: 4, value: data + 8),
        .init(name: "_number", type: 0x03, value: 42),
        .init(name: "_moved", type: 0x0B, value: 1),
        .init(name: "_malloc", type: 0x01),
        .init(name: "_free", type: 0x01),
        .init(name: "_never_called", type: 0x01),
    ]
    /// For the stubs, one after another: the first one stands before those of the section.
    var indirect: [UInt32] = [12, 11, 10, 0x8000_0000]
    var exports: [Export] = [
        .init(name: "_main", offset: 0x400),
        .init(name: "_value", offset: 0x10_0008),
        .init(name: "_only_exported", offset: 0x440),
        .init(name: "_passed_on", flags: 8, offset: 1),
        .init(name: "_chosen", flags: 0x10, offset: 0x5C0),
        .init(name: "_each_thread", flags: 1, offset: 0x10_0010),
        .init(name: "_absolute", flags: 2, offset: 7),
    ]
    var starts: [UInt64] = [0x400, 0x40, 0x40, 0x80, 0xC0]       // 0x400, 0x440, 0x480, 0x500, 0x5C0
    /// Instead of the bytes made of `exports`.
    var trie: [UInt8]?

    static func number(_ value: UInt64) -> [UInt8] {
        var rest = value, result: [UInt8] = []
        repeat {
            let byte = UInt8(rest & 0x7F)
            rest >>= 7
            result.append(rest == 0 ? byte : byte | 0x80)
        } while rest > 0
        return result
    }

    /// The root leads on "_" to a place that leads on the rest of each name to its own.
    static func tree(_ exports: [Export]) -> [UInt8] {
        func wide(_ value: Int) -> [UInt8] { [UInt8(value & 0x7F) | 0x80, UInt8(value >> 7 & 0x7F) | 0x80, UInt8(value >> 14)] }
        let first: [UInt8] = [0, 1, 95, 0, 5]
        let ends = exports.map { one -> [UInt8] in
            var said = number(one.flags) + number(one.offset)
            if one.flags == 0x10 { said += number(0x480) }
            if one.flags == 8 { said += Array("_other\0".utf8) }
            return number(UInt64(said.count)) + said + [0]
        }
        var at = first.count + 2 + exports.reduce(0) { $0 + $1.name.utf8.count - 1 + 1 + 3 }, second: [UInt8] = [0, UInt8(exports.count)]
        for (one, end) in zip(exports, ends) {
            second += Array(one.name.utf8.dropFirst()) + [0] + wide(at)
            at += end.count
        }
        return first + second + ends.flatMap { $0 }
    }

    func build() -> [UInt8] {
        func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
        func name(_ text: String) -> [UInt8] { Array(text.utf8) + [UInt8](repeating: 0, count: 16 - text.utf8.count) }
        func command(_ number: UInt32, _ words: [UInt32]) -> [UInt8] { (([number, UInt32(8 + words.count * 4)]) + words).flatMap { bytes($0) } }
        func segment(_ own: String, _ at: UInt64, _ size: UInt64, _ from: Int, _ long: Int, _ most: UInt32, _ now: UInt32,
                     _ sections: [(String, UInt64, UInt64, UInt32, UInt32, UInt32)]) -> [UInt8] {
            var head = bytes(UInt32(0x19)) + bytes(UInt32(72 + 80 * sections.count)) + name(own)
            for number in [at, size, UInt64(from), UInt64(long)] { head += bytes(number) }
            for number in [most, now, UInt32(sections.count), 0] { head += bytes(number) }
            var all = head
            for one in sections {
                let words: [UInt32] = [UInt32(from) + UInt32(one.1 - at), 2, 0, 0, one.3, one.4, one.5, 0]
                all += name(one.0) + name(own)
                all += bytes(one.1) + bytes(one.2)
                for word in words { all += bytes(word) }
            }
            return all
        }
        var texts: [UInt8] = [0], rows: [UInt8] = []
        for one in symbols {
            rows += bytes(one.name.isEmpty ? UInt32(0) : UInt32(texts.count)) + [one.type, one.section] + bytes(one.marks) + bytes(one.value)
            if !one.name.isEmpty { texts += Array(one.name.utf8) + [0] }
        }
        let tree: [UInt8] = trie ?? Self.tree(exports), begins: [UInt8] = starts.flatMap { Self.number($0) } + [0, 0]
        let wanted: [UInt8] = indirect.flatMap { bytes($0) }
        let from = Self.textSize + Self.dataSize, treeAt = from + rows.count, beginsAt = treeAt + tree.count
        let wantedAt = beginsAt + begins.count, textsAt = wantedAt + wanted.count, end = textsAt + texts.count
        let uuid = Self.uuid.chunked(4).map { $0.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        let commands: [[UInt8]] = [
            segment("__PAGEZERO", 0, Self.base, 0, 0, 0, 0, []),
            segment("__TEXT", Self.base, UInt64(Self.textSize), 0, Self.textSize, 5, 5, [
                ("__text", Self.base + 0x400, 0x200, 0x8000_0400, 0, 0),
                ("__stubs", Self.base + 0x600, 36, 0x8000_0408, 1, stubStep),
                ("__const", Self.base + 0x640, 0x40, 0, 0, 0)]),
            segment("__DATA", Self.data, 0x1000, Self.textSize, Self.dataSize, 7, 3, [("__data", Self.data, 0x40, 0, 0, 0)]),
            segment("__LINKEDIT", Self.tables, 0x10_0000, from, end - from, 1, 1, []),
            command(0x1B, uuid),
            command(0x32, [1, 0x000E_0201, 0, 0]),
            command(0x2, [UInt32(from), UInt32(symbols.count), UInt32(textsAt), UInt32(texts.count)]),
            command(0xB, [UInt32](repeating: 0, count: 12) + [UInt32(wantedAt), UInt32(indirect.count)] + [0, 0, 0, 0]),
            command(0x8000_0033, [UInt32(treeAt), UInt32(tree.count)]),
            command(0x26, [UInt32(beginsAt), UInt32(begins.count)]),
            command(0x2C, [0x400, 0x200, cryptID, 0]),
        ]
        let all = commands.flatMap { $0 }
        var file = ([ImageHead.wide, cpu, subtype, kind, UInt32(commands.count), UInt32(all.count), flags, 0] as [UInt32]).flatMap { bytes($0) } + all
        precondition(file.count <= 0x400, "no room for the commands")
        file += [UInt8](repeating: 0xEE, count: from - file.count)
        for part in [rows, tree, begins, wanted, texts] as [[UInt8]] { file += part }
        return file
    }

    /// The same bytes where a program would have them, each segment for itself and another library between them.
    static func memory(_ file: [UInt8], slide: UInt64) -> FakeTarget {
        let from = textSize + dataSize
        return FakeTarget([
            (base &+ slide, Array(file.prefix(textSize))),
            (data &+ slide, Array(file.dropFirst(textSize).prefix(dataSize))),
            (base &+ slide &+ 0x20_0000, [UInt8](repeating: 0xAA, count: 0x1000)),
            (tables &+ slide, Array(file.dropFirst(from))),
        ])
    }
}

private extension Array {
    func chunked(_ size: Int) -> [[Element]] { stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) } }
}

/// Both sources, one way to ask.
enum ImageRig {
    static let slide: UInt64 = 0x1234_4000
    static let whole = ImagePart(offset: 0, size: .max, processor: .arm64)

    static func file(_ bytes: [UInt8]) throws -> ImageTable {
        let file = ImageFile(Data(bytes))
        return try ImageTable(ImageHead(file: file, part: whole), from: file)
    }

    static func memory(_ bytes: [UInt8], slide: UInt64 = slide) throws -> ImageTable {
        let memory = ImageMemory(ImageMaker.memory(bytes, slide: slide))
        return try ImageTable(ImageHead(memory: memory, at: ImageMaker.base &+ slide), from: memory)
    }

    /// Name, place without the slide, and marks, in the order of the rows.
    static func rows(_ table: ImageTable) -> [String] {
        table.names(0..<table.count).map { one in
            let place = one.address.map { String($0 &- table.head.slide &- ImageMaker.base, radix: 16) } ?? "-"
            let marks = (one.isExported ? "e" : "") + (one.isElsewhere ? "p" : "") + (one.hasResolver ? "r" : "") + (one.isNameless ? "n" : "")
            return "\(place) \(one.name) \(one.kind) \(marks)"
        }
    }

    static func fault(_ body: () throws -> Void) -> ImageFault? {
        do { try body() } catch { return error as? ImageFault }
        return nil
    }
}

/// The memory of the test program itself.
struct ImageOwnMemory: TargetMemory {
    var pageSize: Int { Int(getpagesize()) }
    func regions() throws(ReadFault) -> [MemoryRegion] { [] }
    func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        var count: mach_vm_size_t = 0
        let rc = mach_vm_read_overwrite(mach_task_self_, address, UInt64(buffer.count), UInt64(UInt(bitPattern: buffer.baseAddress)), &count)
        guard rc == KERN_SUCCESS else { throw .unreadable }
        return Int(count)
    }
}

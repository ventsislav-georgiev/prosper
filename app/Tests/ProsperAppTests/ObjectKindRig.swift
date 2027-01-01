import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3541: objects and their classes byte by byte: a part of a file, where the compiler lays classes and tables, and a heap.
struct ObjectRig {
    static let data = ImageMaker.data, heap: UInt64 = 0x6000_0000_1000, room = 0x8000
    static let code = ImageMaker.base + 0x480

    /// As a processor signs pointers; nought on Intel.
    let sign: UInt64, isIntel: Bool
    private(set) var file: [UInt8], heapBytes: [UInt8]
    private(set) var fileEnd = 0x100, heapEnd = 0
    /// What can be read of the file's part and of the heap.
    var fileCut = room, heapCut = room
    var symbols: [ImageMaker.Symbol] = []

    init(isIntel: Bool = false, sign: UInt64 = 0) {
        (self.isIntel, self.sign) = (isIntel, sign)
        (file, heapBytes) = ([UInt8](repeating: 0, count: Self.room), [UInt8](repeating: 0, count: Self.room))
    }

    // MARK: Bytes

    mutating func put(_ value: some FixedWidthInteger, _ at: UInt64) {
        withUnsafeBytes(of: value.littleEndian) { bytes in
            for (offset, byte) in bytes.enumerated() { change(at + UInt64(offset)) { $0 = byte } }
        }
    }

    mutating func change(_ at: UInt64, _ body: (inout UInt8) -> Void) {
        if at >= Self.heap { body(&heapBytes[Int(at - Self.heap)]) } else { body(&file[Int(at - Self.data)]) }
    }

    func signed(_ at: UInt64) -> UInt64 { at == 0 ? 0 : at | sign }

    mutating func place(_ count: Int, inHeap: Bool = false) -> UInt64 {
        let count = (count + 7) / 8 * 8
        if inHeap {
            defer { heapEnd += count }
            return Self.heap + UInt64(heapEnd)
        }
        defer { fileEnd += count }
        return Self.data + UInt64(fileEnd)
    }

    mutating func words(_ words: [UInt64], inHeap: Bool = false) -> UInt64 {
        let at = place(words.count * 8, inHeap: inHeap)
        for (number, word) in words.enumerated() { put(word, at + UInt64(number) * 8) }
        return at
    }

    mutating func text(_ text: String, inHeap: Bool = false) -> UInt64 {
        let letters = Array(text.utf8) + [0], at = place(letters.count, inHeap: inHeap)
        for (number, letter) in letters.enumerated() { put(letter, at + UInt64(number)) }
        return at
    }

    func read(_ spot: MemorySpot) -> [UInt8]? {
        let (start, bytes) = spot.address >= Self.heap ? (Self.heap, heapBytes.prefix(heapCut)) : (Self.data, file.prefix(fileCut))
        guard spot.address >= start, spot.address - start < UInt64(bytes.count) else { return nil }
        return Array(bytes.dropFirst(Int(spot.address - start)).prefix(spot.count))
    }

    // MARK: Classes

    struct Half { var type: UInt64 = 0, part: UInt64 = 0 }
    struct Class { var own = Half(), meta = Half() }

    /// `above` nil: a class with none above it. `name` nil: it has none yet.
    mutating func type(_ name: String?, above: UInt64? = nil, size: UInt32 = 24, isSwift: Bool = false, use: ClassMaker.Use = .once, inHeap: Bool = false) -> Class {
        let letters = name.map { text($0, inHeap: inHeap) } ?? 0
        var made = Class()
        made.meta = half(letters, isMeta: true, isa: 0, above: above, size: 40, isSwift, use, inHeap)
        made.own = half(letters, isMeta: false, isa: made.meta.type, above: above, size: size, isSwift, use, inHeap)
        return made
    }

    private mutating func half(_ name: UInt64, isMeta: Bool, isa: UInt64, above: UInt64?, size: UInt32, _ isSwift: Bool, _ use: ClassMaker.Use, _ inHeap: Bool) -> Half {
        let part = words([0, 0, 0, signed(name), 0, 0, 0, 0, 0], inHeap: inHeap)
        put(UInt32((isMeta ? 1 : 0) | (above == nil ? 2 : 0)), part)
        put(UInt32(8), part + 4)
        put(size, part + 8)
        var data = part
        if use != .no {
            let next = use == .once ? part : words([signed(part), 0, 0, 0], inHeap: true) | 1
            data = words([0x8008_0000, signed(next), 0, 0], inHeap: true)
        }
        return Half(type: words([signed(isa), signed(above ?? 0), 0, 0, signed(data) | (isSwift ? 2 : 0), 0, 0, 0, 0, 0], inHeap: inHeap), part: part)
    }

    /// An object as the system makes one.
    mutating func object(_ type: UInt64) -> UInt64 { words([type | 1 | 0x0100_0000_0000_0000, 7], inHeap: true) }
    /// One of a class of Swift alone.
    mutating func counted(_ type: UInt64, _ count: UInt64 = 3) -> UInt64 { words([type, count], inHeap: true) }

    // MARK: C++

    enum Bases { case none, one(UInt64), several }

    /// A table with the two words before it; its address is that of the first function.
    mutating func table(_ record: UInt64, top: Int64 = 0) -> UInt64 {
        words([UInt64(bitPattern: top), signed(record), signed(Self.code), signed(Self.code)]) + 16
    }

    private mutating func kind(_ name: String) -> UInt64 {
        // Its own type is not looked at further.
        let record = words([0, text(name)])
        put(table(record), record)
        return table(record)
    }

    mutating func record(_ name: String, _ bases: Bases = .none) -> UInt64 {
        let mark: UInt64 = isIntel ? 0 : 1 << 63, letters = text(name) | mark
        switch bases {
        case .none: return words([signed(kind("N10__cxxabiv117__class_type_infoE")), letters])
        case .one(let above): return words([signed(kind("N10__cxxabiv120__si_class_type_infoE")), letters, signed(above)])
        case .several: return words([signed(kind("N10__cxxabiv121__vmi_class_type_infoE")), letters, 2 << 32])
        }
    }

    // MARK: Asking

    /// One file, whose data part is as large as ours; and its names, all loaded.
    func program() throws -> (modules: ProgramModules, names: ProgramNamesView) {
        var maker = ImageMaker()
        maker.cpu = isIntel ? ImageMaker.intel : ImageMaker.arm
        maker.symbols += symbols
        let rig = NamesRig([NamesRig.Module(path: "/Applications/Game.app/Contents/MacOS/Game", slide: 0, isMain: true, maker: maker, damage: { file in
            var file = file
            func field(_ text: String) -> [UInt8] { Array(text.utf8) + [UInt8](repeating: 0, count: 16 - text.utf8.count) }
            func put(_ value: UInt64, _ at: Int) { file.replaceSubrange(at..<at + 8, with: withUnsafeBytes(of: value.littleEndian) { Array($0) }) }
            if let at = file.firstRange(of: field("__DATA"))?.lowerBound { put(UInt64(Self.room), at + 24) }
            if let at = file.firstRange(of: field("__data") + field("__DATA"))?.lowerBound { put(UInt64(Self.room), at + 40) }
            return file
        })])
        let names = rig.names()
        XCTAssertEqual(names.look(), .known)
        let modules = try XCTUnwrap(names.modules)
        names.follow(inView: modules.all.map(\.id))
        rig.all()
        return (modules, names.view)
    }

    /// To the end. `read`: in place of ours.
    static func run(_ search: inout ObjectKindSearch, limit: Int = ObjectKindLimit.readings, file: StaticString = #filePath, line: UInt = #line, _ read: (MemorySpot) -> [UInt8]?) {
        var all = 0
        for _ in 0..<5_000 {
            let spots = search.question()
            if spots.isEmpty {
                XCTAssertTrue(search.isDone, file: file, line: line)
                return XCTAssertEqual(all, search.readings, file: file, line: line)
            }
            all += spots.count
            XCTAssertLessThanOrEqual(all, limit, file: file, line: line)
            XCTAssertLessThanOrEqual(spots.count, MemorySearch.most, file: file, line: line)
            search.take(spots.map(read))
        }
        XCTFail("it never stops asking", file: file, line: line)
    }

    func answers(_ addresses: UInt64..., names hasNames: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws -> [ObjectAnswer?] {
        let (modules, names) = try program()
        var search = try XCTUnwrap(ObjectKindSearch(addresses: addresses, modules: modules, names: hasNames ? names : nil))
        Self.run(&search, file: file, line: line, read)
        return search.answers
    }

    /// Short, for a row: "Player 24 < NSObject".
    static func line(_ answer: ObjectAnswer?) -> String {
        guard let answer else { return "-" }
        guard case .object(let kind) = answer else { return ObjectKindWords.text(answer) }
        return ObjectKindWords.text(answer) + (kind.language == .swift ? " (Swift)" : "") + (kind.size.map { " \($0)" } ?? "")
            + (kind.above.map { " < \($0)" } ?? "") + (kind.inside.map { " +\($0)" } ?? "") + (kind.source == .name ? " by name" : "")
    }

    func lines(_ addresses: UInt64..., names: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        try addresses.flatMap { try answers($0, names: names, file: file, line: line) }.map(Self.line)
    }
}

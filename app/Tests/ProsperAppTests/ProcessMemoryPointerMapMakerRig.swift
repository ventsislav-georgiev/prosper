import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3463: a made-up program with one region of each kind, and a second way to its pairs that is slow and simple.
final class MapMakerRig {
    struct Part {
        let name: String, start: UInt64, pages: Int
        var rights: vm_prot_t = 3, tag: UInt32 = 0, isOutside = false
        var end: UInt64 { start + UInt64(pages) * MapMakerRig.page }
    }

    static let page = UInt64(FakeTarget.page)
    static let program: UInt64 = 0x1_0000_0000, apple: UInt64 = 0x1_8000_0000, heap: UInt64 = 0x6000_0000_0000
    /// `heap`, `more` and `stack` touch: the first two have the same rights and purpose. All others lie apart.
    static let parts = [
        Part(name: "code", start: program, pages: 1, rights: 5, isOutside: true),
        Part(name: "data", start: program + page, pages: 2, isOutside: true),
        Part(name: "locked", start: program + 3 * page, pages: 1, rights: 1, isOutside: true),
        Part(name: "system", start: apple, pages: 2),
        Part(name: "heap", start: heap, pages: 5, tag: 2),
        Part(name: "more", start: heap + 5 * page, pages: 2, tag: 7),
        Part(name: "stack", start: heap + 7 * page, pages: 2, tag: 30),
        Part(name: "constant", start: heap + 20 * page, pages: 1, rights: 1),
        Part(name: "file", start: heap + 30 * page, pages: 1, isOutside: true),
        Part(name: "hidden", start: heap + 40 * page, pages: 1, rights: 0),
    ]

    static let libraries: [PointerMapLibrary] = [
        .init(entry: .init(name: "Secret", path: "/Users/example/Secret", start: program, size: page, isProgram: true),
              uuid: PointerMapRig.program, isApple: false, segments: [
                  .init(name: "__TEXT", start: program, length: page, access: [.read, .run]),
                  .init(name: "__DATA", start: program + page, length: 2 * page, access: [.read, .write]),
                  .init(name: "__DATA_CONST", start: program + 3 * page, length: page, access: [.read, .write])]),
        .init(entry: .init(name: "libSystem.dylib", path: "/usr/lib/libSystem.dylib", start: apple - page, size: page),
              uuid: nil, isApple: true, segments: [.init(name: "__DATA", start: apple, length: 2 * page, access: [.read, .write])]),
    ]

    static let usual: Set<String> = ["data", "locked", "heap", "more", "stack"]

    let target: FakeTarget
    let regions: [MachRegion]
    private let contents: [(start: UInt64, bytes: [UInt8])]

    /// Without a seed all is nought but `words`.
    init(seed: UInt64? = nil, words: [(UInt64, UInt64)] = []) {
        var random = PointerMapSeed(state: seed ?? 0)
        var contents = Self.parts.map { part in
            var bytes = [UInt8](repeating: 0, count: part.pages * Int(Self.page))
            if seed != nil {
                bytes.withUnsafeMutableBytes { room in
                    for at in stride(from: 0, to: room.count - 8, by: 8) where random.next() % 3 == 0 {
                        let off = random.next() % 4 == 0 ? 4 : 0
                        room.storeBytes(of: Self.word(&random), toByteOffset: at + off, as: UInt64.self)
                    }
                }
            }
            return (start: part.start, bytes: bytes)
        }
        for (place, value) in words {
            // A word may lie over the border of two parts.
            for (index, byte) in littleEndian(value).enumerated() {
                let at = place + UInt64(index)
                guard let part = Self.parts.firstIndex(where: { at >= $0.start && at < $0.end }) else { continue }
                contents[part].bytes[Int(at - Self.parts[part].start)] = byte
            }
        }
        self.contents = contents
        target = FakeTarget(contents)
        regions = Self.parts.map {
            MachRegion(memory: MemoryRegion(start: $0.start, size: $0.end - $0.start), protection: $0.rights, tag: $0.tag, isOutside: $0.isOutside)
        }.reversed()
    }

    /// Mostly addresses in or near a part, often at its borders, some with bits above, some anything.
    private static func word(_ random: inout PointerMapSeed) -> UInt64 {
        let part = parts[Int(random.next() % UInt64(parts.count))]
        var value: UInt64
        switch random.next() % 8 {
        case 0: value = part.end - 1
        case 1: value = part.end
        case 2: value = part.start &- random.next() % 2
        case 3: return random.next()
        default: value = part.start + random.next() % (part.end - part.start)
        }
        switch random.next() % 5 {
        case 0: value |= 0x0A << 56
        case 1: value |= (random.next() & 0xFFFF) << 47
        case 2: value |= 1 << 63
        default: break
        }
        return value
    }

    func settings(_ change: (inout PointerMapSettings) -> Void = { _ in }) -> PointerMapSettings {
        var settings = PointerMapSettings()
        settings.workers = 3
        settings.pieceSize = 2 * Int(Self.page)
        settings.lot = 100
        settings.limits.memory = 1 << 16
        settings.freeSpace = { 1 << 50 }
        change(&settings)
        return settings
    }

    func maker(_ file: URL, _ settings: PointerMapSettings) -> PointerMapMaker {
        PointerMapMaker(memory: target, regions: regions, libraries: Self.libraries, names: PointerMapRig.names, file: file, settings: settings)
    }

    /// Every place looked at alone, each byte of it and its value by all parts there are.
    func slow(_ kept: Set<String>, step: UInt64 = 8, dropsTop: Bool = false, lost: Set<UInt64> = []) -> Set<PointerPair> {
        let own = zip(Self.parts, contents).filter { kept.contains($0.0.name) }
        func byte(_ address: UInt64) -> UInt8? {
            guard !lost.contains(address / Self.page * Self.page),
                  let one = own.first(where: { address >= $0.0.start && address < $0.0.end }) else { return nil }
            return one.1.bytes[Int(address - one.0.start)]
        }
        var pairs: Set<PointerPair> = []
        for (part, _) in own {
            for place in stride(from: part.start, to: part.end, by: Int(step)) {
                var value: UInt64 = 0, isWhole = true
                for index in (0..<UInt64(8)).reversed() {
                    guard let byte = byte(place + index) else { isWhole = false; break }
                    value = value << 8 | UInt64(byte)
                }
                guard isWhole, !(dropsTop && value >> 63 == 1) else { continue }
                value &= 0x7FFF_FFFF_FFFF
                if own.contains(where: { value >= $0.0.start && value < $0.0.end }) { pairs.insert(PointerPair(place: place, value: value)) }
            }
        }
        return pairs
    }

    static func pairs(_ map: PointerMap) -> Set<PointerPair> { Set(map.pairs(pointingInto: 0...UInt64.max)) }

    /// The numbers of a map that was made; a failure and nil when there is none.
    static func made(_ end: PointerMapEnd, line: UInt = #line) -> PointerMapProgress? {
        if case .done(let numbers) = end { return numbers }
        XCTFail("no map: \(end)", line: line)
        return nil
    }
}

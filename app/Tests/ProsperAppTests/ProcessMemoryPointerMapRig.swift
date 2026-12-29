import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3186: made-up pointer maps. The same seed gives the same map.
struct PointerMapSeed: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum PointerMapRig {
    static let made = Date(timeIntervalSince1970: 1_700_000_000.125)
    static let program = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!

    /// The second begins at the first address there is, the last ends with the last one; some touch.
    static let regions: [PointerMapRegion] = [
        .init(start: 0x1_0000, length: 0x1_0000, tag: .heap, access: [.read, .write]),
        .init(start: 0, length: 0x1000, tag: .other, access: .read),
        .init(start: 0x2_0000, length: 0x100_0000, tag: .stack, access: [.read, .write]),
        .init(start: 0x7000_0000_0000, length: 0x4000_0000, tag: .heap, access: [.read, .write]),
        .init(start: .max - 0xFFFF, length: 0x1_0000, tag: .other, access: [.read, .run, .init(rawValue: 64)]),
    ]

    static let libraries: [PointerMapLibrary] = [
        .init(entry: .init(name: "Game", path: "/Users/example/Game.app/Game", start: 0x1_0000, size: 0x3000, isProgram: true),
              uuid: program, isApple: false, segments: [
                  .init(name: "__TEXT", start: 0x1_0000, length: 0x1000, access: [.read, .run]),
                  .init(name: "__DATA", start: 0x1_1000, length: 0x1000, access: [.read, .write]),
                  .init(name: "__EMPTY", start: 0x1_1800, length: 0, access: []),
                  .init(name: "__LINKEDIT", start: 0x5_0000, length: 0x8000, access: .read)]),
        .init(entry: .init(name: "\u{FEFF}lib\u{416}\u{1F3AE}.dylib", path: "/usr/lib/\u{FEFF}lib\u{416}\u{1F3AE}.dylib",
                           start: 0x2_0000, size: 0x1000), uuid: nil, isApple: true, segments: [
                  .init(name: "__TEXT", start: 0x2_0000, length: 0x1000, access: [.read, .run]),
                  .init(name: "__LINKEDIT", start: 0x5_2000, length: 0x1000, access: .read),
                  .init(name: "", start: .max - 0xFF, length: 0x100, access: .read)]),
        .init(entry: .init(name: "", path: "", start: .max, size: .max), uuid: UUID(uuid: program.uuid), isApple: false, segments: []),
    ]

    static let names: [PointerMapName] = [
        .init(row: KeptID(number: 7), name: "Secret gold", address: 0x1_1010),
        .init(row: KeptID(number: .max), name: "", address: .max),
        .init(row: KeptID(number: 0), name: "a\u{0}b\n\u{1F3AE}", address: 0),
    ]

    /// Places in the regions; values anywhere, often near a place. The outermost addresses are among them.
    static func pairs(_ count: Int, seed: UInt64) -> [PointerPair] {
        var random = PointerMapSeed(state: seed)
        func place() -> UInt64 {
            let region = regions[Int(random.next() % UInt64(regions.count))]
            return region.start + random.next() % region.length
        }
        var pairs = [PointerPair(place: 0, value: .max), PointerPair(place: .max, value: 0), PointerPair(place: 0x1_0000, value: 0),
                     PointerPair(place: 0x1_0001, value: .max)]
        while pairs.count < count {
            pairs.append(PointerPair(place: place(), value: random.next() % 8 == 0 ? random.next() : place()))
        }
        return pairs
    }

    static func writer(_ file: URL, mask: UInt64 = .max, memory: Int = 1 << 16, limit: UInt64 = 1 << 30,
                       calls: PointerMapCalls = PointerMapCalls()) throws -> PointerMapWriter {
        try PointerMapWriter(file: file, mask: mask, made: made, limits: .init(memory: memory, file: limit), calls: calls)
    }

    @discardableResult
    static func write(_ pairs: [PointerPair], to file: URL, limit: UInt64 = 1 << 30,
                      calls: PointerMapCalls = PointerMapCalls()) throws -> Int {
        let writer = try writer(file, limit: limit, calls: calls)
        try writer.add(pairs)
        return try writer.finish(libraries: libraries, regions: regions, names: names)
    }

    static func fault(_ work: () throws -> Void) -> PointerMapFault? {
        do {
            try work()
            return nil
        } catch {
            XCTAssertTrue(error is PointerMapFault, "another kind of error")
            return error as? PointerMapFault
        }
    }

    static func inFolder(_ file: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted()
    }
}

/// Counts the system calls of one run in order, and does something at one of them.
final class PointerMapSteps: @unchecked Sendable {
    enum Kind { case write, read, sync, rename, clone }
    private let lock = NSLock()
    private var kinds: [Kind] = []
    private var action: (at: Int, code: Int32?, run: () -> Void)?

    var all: [Kind] { lock.withLock { kinds } }

    /// `code`: the call fails with it; nil: it goes on after `run`.
    func at(_ step: Int, code: Int32? = nil, run: @escaping () -> Void = {}) { lock.withLock { action = (step, code, run) } }

    private func fails(_ kind: Kind) -> Bool {
        let now = lock.withLock {
            kinds.append(kind)
            return action?.at == kinds.count - 1 ? action : nil
        }
        now?.run()
        guard let code = now?.code else { return false }
        errno = code
        return true
    }

    var calls: PointerMapCalls {
        let system = PointerMapCalls()
        return PointerMapCalls(
            file: FileCalls(write: { self.fails(.write) ? -1 : system.file.write($0, $1, $2, $3) },
                            read: { self.fails(.read) ? -1 : system.file.read($0, $1, $2, $3) }),
            // The disk's own sync is slow and not what these rows are about.
            sync: { _ in !self.fails(.sync) },
            rename: { self.fails(.rename) ? -1 : system.rename($0, $1) },
            clone: { self.fails(.clone) ? -1 : system.clone($0, $1) })
    }
}

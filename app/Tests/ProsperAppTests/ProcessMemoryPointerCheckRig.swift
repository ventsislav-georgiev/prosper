import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3480: a made-up program that can be "started again": the same libraries and chains, elsewhere.
final class PointerCheckWorld {
    static let page = UInt64(FakeTarget.page)
    /// Another file of the same path has another UUID.
    static let newer = UUID(uuidString: "99999999-2222-3333-4444-555555555555")!

    let target: FakeTarget
    let libraries: [PointerMapLibrary]
    let regions: [PointerMapRegion]
    /// Of the program and of its own library.
    let data: [UInt64]
    let heap: UInt64
    /// The first address behind the heap: nothing is there.
    let nowhere: UInt64
    private(set) var pairs: [PointerPair] = []
    private let slots: UInt64, stride: UInt64
    private var used: UInt64 = 0

    /// `heapPages`: a page of them is kept for values. `stride`: 1 puts one step beside the other.
    init(slide: UInt64 = 0, dataPages: UInt64 = 4, heapPages: UInt64 = 9, stride: UInt64 = 1, uuid: UUID = PointerMapRig.program) {
        let page = Self.page, game = 0x1_0000_0000 + slide * page, own = 0x2_0000_0000 + 3 * slide * page
        heap = 0x6000_0000_0000 + 5 * slide * page
        nowhere = heap + heapPages * page
        data = [game + page, own + 2 * page]
        (slots, self.stride) = ((heapPages - 1) * page / 16, stride)
        libraries = [
            .init(entry: .init(name: "Game", path: "/Users/example/Game.app/Game", start: game, size: 2 * page, isProgram: true),
                  uuid: uuid, isApple: false, segments: [
                      .init(name: "__TEXT", start: game, length: page, access: [.read, .run]),
                      .init(name: "__DATA", start: game + page, length: dataPages * page, access: [.read, .write])]),
            .init(entry: .init(name: "libOwn.dylib", path: "/Users/example/libOwn.dylib", start: own, size: 2 * page),
                  uuid: nil, isApple: false, segments: [
                      .init(name: "__DATA", start: own + 2 * page, length: dataPages * page, access: [.read, .write])]),
        ]
        let parts = [(data[0], dataPages), (data[1], dataPages), (heap, heapPages)]
        target = FakeTarget(parts.map { (start: $0.0, bytes: [UInt8](repeating: 0, count: Int($0.1 * page))) })
        regions = parts.map { PointerMapRegion(start: $0.0, length: $0.1 * page, tag: .other, access: [.read, .write]) }
    }

    /// Places for values, in the heap's last page.
    func place(_ number: UInt64) -> UInt64 { nowhere - Self.page + number * 16 }

    func put(_ value: UInt64, at place: UInt64) {
        target.put(value, at: place)
        pairs.append(PointerPair(place: place, value: value & PointerMapSettings.addressBits))
    }

    /// Lays the steps of a path so that it ends at `end`, and gives where each of its pointers lies.
    @discardableResult
    func lay(_ path: PointerPath, movedBy distance: Int64 = 0, to end: UInt64, bits: UInt64 = 0) -> [UInt64] {
        var places = [data[path.start.library] + path.start.offset &+ UInt64(bitPattern: distance)]
        for _ in path.offsets.dropFirst() {
            places.append(heap + used * stride % slots * 16)
            used += 1
        }
        for (step, offset) in path.offsets.enumerated() {
            let next = step + 1 < places.count ? places[step + 1] : end
            put((offset < 0 ? next + offset.magnitude : next - offset.magnitude) | bits, at: places[step])
        }
        return places
    }

    func ground(hasSignatures: Bool = true) -> PointerCheckGround { .program(target, libraries: libraries, hasSignatures: hasSignatures) }

    func map(_ folder: URL) throws -> PointerMap {
        let file = folder.appendingPathComponent("maps/\(UUID().uuidString).map")
        let writer = try PointerMapRig.writer(file, mask: PointerMapSettings.addressBits)
        try writer.add(pairs)
        try writer.finish(libraries: libraries, regions: regions, names: [])
        return try PointerMap(opening: file)
    }
}

enum PointerCheckRig {
    /// Number `n` starts in the program when it is even, `n * 8` into the data, has 1 to 5 steps and a first offset of its own.
    static func path(_ number: Int, in library: Int? = nil) -> PointerPath {
        let library = library ?? number % 2
        return PointerPath(start: PointerMapSpot(library: library, segment: library == 0 ? 1 : 0, offset: UInt64(number) * 8),
                           offsets: Array([Int64(number) * 8 + 16, 24, -8, 40, 0].prefix(number / 2 % 5 + 1)))
    }

    /// The file of paths a search in the first start gave.
    static func results(_ paths: [PointerPath], _ folder: URL, dataPages: UInt64 = 4) throws -> (file: URL, bytes: Data, results: PointerResults) {
        let file = folder.appendingPathComponent("paths/old.paths"), map = try PointerCheckWorld(dataPages: dataPages).map(folder)
        var settings = PointerSearchSettings()
        settings.negativeOffsets = true
        let writer = try PointerResultsWriter(file: file, map: map, target: 0x7777, settings: settings, starts: 3, limits: .init(free: 0))
        for low in stride(from: 0, to: paths.count, by: 10_000) { try writer.add(Array(paths[low..<min(low + 10_000, paths.count)])) }
        try writer.finish(.limit)
        return (file, try Data(contentsOf: file), try PointerResults(opening: file))
    }

    static func check(_ results: PointerResults, _ ground: PointerCheckGround, _ wish: PointerCheckWish, to file: URL, piece: Int = 7,
                      limits: PointerResultsWriter.Limits = .init(free: 0), calls: PointerMapCalls = PointerMapSteps().calls) -> PointerCheck {
        PointerCheck(results, against: ground, wish: wish, to: file, limits: limits, piece: piece, block: 400, calls: calls)
    }

    static func done(_ end: PointerCheckEnd) -> PointerCheckDone? {
        if case .done(let done) = end { return done }
        return nil
    }

    static func stop(_ end: PointerCheckEnd) -> PointerCheckStop? {
        if case .stopped(let stop) = end { return stop }
        return nil
    }

    /// The numbers (`path`) of the rows a file has, by their first offset.
    static func numbers(_ results: PointerResults) -> [Int] {
        results.rows(0..<results.count).map { ($0?.offsets.first).map { (Int($0) - 16) / 8 } ?? -1 }
    }
}

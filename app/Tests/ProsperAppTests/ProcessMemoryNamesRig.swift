import Foundation
import MachO
@testable import ProcessMemoryCore
import XCTest

/// #3415: a made-up program: its list of modules, its memory, and a queue the rows work off by hand.
final class NamesRig: ProgramModuleSource, ImageSource, @unchecked Sendable {
    struct Module: Sendable {
        var path: String, slide: UInt64, isMain = false, id: UInt8 = 1, isCached = false
        var maker = ImageMaker()
        var damage: @Sendable ([UInt8]) -> [UInt8] = { $0 }
        /// #3424: more memory of its own, with the slide.
        var extra: [(start: UInt64, bytes: [UInt8])] = []

        var header: UInt64 { ImageMaker.base + slide }

        func build() -> [UInt8] {
            var maker = maker
            maker.kind = isMain ? 2 : 6
            if isCached { maker.flags |= 0x8000_0000 }
            var bytes = maker.build()
            // The build id tells one file from another.
            if let at = bytes.firstRange(of: ImageMaker.uuid) { bytes.replaceSubrange(at, with: [UInt8](repeating: id, count: 16)) }
            return damage(bytes)
        }
    }

    private let lock = NSLock()
    private var found: [ProgramModuleFound] = [], parts: [(start: UInt64, bytes: [UInt8])] = []
    private var number: UInt64 = 0, isBusy = false, fault: ReadFault?, places: [UInt64] = [], blocks: [@Sendable () -> Void] = [], changes = 0
    private var cache: ProgramSharedCache?
    /// Before each read, and between the first look at the stamp and the list.
    var onRead: @Sendable (UInt64) -> Void = { _ in }
    var onList: @Sendable () -> Void = {}

    init(_ modules: [Module], cache: ProgramSharedCache? = nil) {
        self.cache = cache
        load(modules)
    }

    /// Another list, as when the program loads or unloads something.
    func load(_ modules: [Module]) {
        let from = ImageMaker.textSize + ImageMaker.dataSize
        let parts = modules.flatMap { one -> [(start: UInt64, bytes: [UInt8])] in
            let file = one.build()
            return [(one.header, Array(file.prefix(ImageMaker.textSize))),
                    (ImageMaker.data + one.slide, Array(file.dropFirst(ImageMaker.textSize).prefix(ImageMaker.dataSize))),
                    (ImageMaker.tables + one.slide, Array(file.dropFirst(from)))] + one.extra
        }
        lock.withLock {
            found = modules.map { ProgramModuleFound(path: $0.path, header: $0.header, isMain: $0.isMain) }
            self.parts = parts
            number += 1
        }
    }

    var busy: Bool { lock.withLock { isBusy } }
    func touch() { lock.withLock { number += 1 } }
    func set(isBusy: Bool) { lock.withLock { self.isBusy = isBusy } }
    func set(fault: ReadFault?) { lock.withLock { self.fault = fault } }
    var reads: [UInt64] { lock.withLock { places } }
    func forgetReads() { lock.withLock { places = [] } }

    // MARK: What the names ask

    func stamp() throws(ReadFault) -> UInt64 {
        let (fault, number) = lock.withLock { (self.fault, self.number) }
        if let fault { throw fault }
        return number
    }

    func modules() throws(ReadFault) -> [ProgramModuleFound]? {
        let list = lock.withLock { isBusy ? nil : found }
        onList()
        return list
    }

    func sharedCache() -> ProgramSharedCache? { lock.withLock { cache } }

    func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        onRead(offset)
        let (fault, parts) = lock.withLock { places.append(offset); return (self.fault, self.parts) }
        if let fault { throw fault }
        guard let part = parts.last(where: { offset >= $0.start && offset - $0.start < UInt64($0.bytes.count) }) else { throw .unreadable }
        let bytes = part.bytes.dropFirst(Int(offset - part.start)).prefix(buffer.count)
        buffer.copyBytes(from: bytes)
        return bytes.count
    }

    // MARK: Work by hand

    func names(own: ProgramOwnCache? = nil, limit: Int = 256 << 20) -> ProgramNames {
        ProgramNames(modules: self, memory: self, own: own, limit: limit,
                     run: { [weak self] block in self?.lock.withLock { self?.blocks.append(block) } },
                     onChange: { [weak self] in self?.lock.withLock { self?.changes += 1 } })
    }

    func add(_ block: @escaping @Sendable () -> Void) { lock.withLock { blocks.append(block) } }

    var waiting: Int { lock.withLock { blocks.count } }
    var changeCount: Int { lock.withLock { changes } }

    /// One piece of work; false when there was none.
    @discardableResult func step() -> Bool {
        guard let block = lock.withLock({ blocks.isEmpty ? nil : blocks.removeFirst() }) else { return false }
        block()
        return true
    }

    /// All of it, and how many pieces it was. No made-up program needs a hundred.
    @discardableResult func all() -> Int {
        var count = 0
        while count < 100, step() { count += 1 }
        return count
    }
}

/// The list of the test program itself, from the system's own calls.
struct NamesOwnList: ProgramModuleSource {
    let cache: ProgramSharedCache?

    func stamp() throws(ReadFault) -> UInt64 { 1 }
    func modules() throws(ReadFault) -> [ProgramModuleFound]? {
        (0..<_dyld_image_count()).compactMap { number in
            guard let name = _dyld_get_image_name(number), let head = _dyld_get_image_header(number) else { return nil }
            return ProgramModuleFound(path: String(cString: name), header: UInt64(UInt(bitPattern: head)), isMain: head.pointee.filetype == 2)
        }
    }
    func sharedCache() -> ProgramSharedCache? { cache }
}

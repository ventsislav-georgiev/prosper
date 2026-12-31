import Foundation

/// The shared cache as it lies in our own process. A system library's names are the same there as in the program that is
/// looked at, when both have the same cache at the same place.
public struct ProgramOwnCache: Sendable, PointerMapPrivate {
    public let cache: ProgramSharedCache
    let memory: any ImageSource

    /// From where the names of its methods count; nil when that is not certain.
    let selectors: UInt64?

    init(cache: ProgramSharedCache, memory: any ImageSource, selectors: UInt64? = nil) {
        (self.cache, self.memory, self.selectors) = (cache, memory, selectors)
    }

    /// Nil when the system does not say which cache we have.
    public static func ours() -> ProgramOwnCache? {
        guard let call = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_dyld_get_shared_cache_uuid") else { return nil }
        typealias Call = @convention(c) (UnsafeMutablePointer<UInt8>) -> Bool
        var bytes = [UInt8](repeating: 0, count: 16)
        guard unsafeBitCast(call, to: Call.self)(&bytes) else { return nil }
        let id = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        // All libraries of the cache lie as far from their place as the cache does.
        for number in 0..<_dyld_image_count() {
            guard let head = _dyld_get_image_header(number), head.pointee.flags & 0x8000_0000 != 0 else { continue }
            let slide = UInt64(bitPattern: Int64(_dyld_get_image_vmaddr_slide(number)))
            return ProgramOwnCache(cache: ProgramSharedCache(id: id, slide: slide), memory: OwnMemory(), selectors: ImageSelectorBase.ours)
        }
        return nil
    }

    /// Whether this module can be read here: the cache is the same one, and so is what lies at the module's place.
    func holds(_ module: ProgramModule, of theirs: ProgramSharedCache?) -> Bool {
        guard module.isInSharedCache, theirs == cache, let head = module.head else { return false }
        return (try? ImageHead(memory: memory, at: module.header)) == head
    }

    /// Through the kernel, so that an address without memory is an answer and not a crash.
    struct OwnMemory: ImageSource {
        func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
            let (rc, count) = MachCalls().read(mach_task_self_, offset, buffer)
            guard rc == KERN_SUCCESS else { throw .unreadable }
            return min(Int(clamping: count), buffer.count)
        }
    }
}

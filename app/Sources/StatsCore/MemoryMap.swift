// #3131: the memory of one program, region by region, as the kernel lists it: where it is, how large, what may be done with
// it and which file it comes from. No task port is taken and nothing in the memory is read. For the Libraries page only the
// regions with a file are walked; a page of all the memory asks for every one.

import Darwin
import Foundation

public struct MemoryRegion: Sendable, Equatable {
    /// The file behind it, as it was mapped. Its size and date are of now.
    public struct File: Sendable, Equatable {
        public var path: String
        /// Every byte of the path is in `path`.
        public var isPath: Bool
        public var disk: UInt32, object: UInt64, size: Int64
        /// Seconds since 1970.
        public var modified: Double
        public init(path: String, isPath: Bool = true, disk: UInt32 = 1, object: UInt64 = 0, size: Int64 = 0, modified: Double = 0) {
            (self.path, self.isPath, self.disk, self.object, self.size, self.modified) = (path, isPath && !path.isEmpty, disk, object, size, modified)
        }
    }
    /// SM_ of mach/vm_region.h. A walk of files alone is not told: `none`.
    public enum Share: Sendable, Equatable {
        case none, copyOnWrite, own, empty, shared, trulyShared, ownAliased, sharedAliased, largePage, other(UInt32)
        init(_ mode: UInt32) {
            self = switch Int32(truncatingIfNeeded: mode) {
            case 0: .none
            case SM_COW: .copyOnWrite
            case SM_PRIVATE: .own
            case SM_EMPTY: .empty
            case SM_SHARED: .shared
            case SM_TRUESHARED: .trulyShared
            case SM_PRIVATE_ALIASED: .ownAliased
            case SM_SHARED_ALIASED: .sharedAliased
            case SM_LARGE_PAGE: .largePage
            default: .other(mode)
            }
        }
    }

    public var address: UInt64, size: UInt64
    /// VM_PROT_ now, and the most it can become.
    public var protection: UInt32, mostProtection: UInt32
    public var share = Share.none
    /// VM_MEMORY_: who asked for it.
    public var tag: UInt32 = 0
    /// Pages. A walk of files alone is not told: 0.
    public var resident: UInt32 = 0, dirtied: UInt32 = 0, swapped: UInt32 = 0
    /// #3140: pages in memory that were copied for this program when it wrote to them.
    public var copied: UInt32 = 0
    /// #3140: nobody else has what is behind it.
    public var isAlone = false
    /// Where in the file (or in the object) it begins.
    public var offset: UInt64
    public var file: File?
    public var canRun: Bool { protection & UInt32(VM_PROT_EXECUTE) != 0 }

    public init(address: UInt64, size: UInt64, protection: UInt32 = 1, mostProtection: UInt32 = 1, offset: UInt64 = 0, file: File? = nil) {
        (self.address, self.size, self.protection, self.mostProtection, self.offset, self.file) = (address, size, protection, mostProtection, offset, file)
    }

    init(_ info: proc_regionwithpathinfo) {
        let own = info.prp_prinfo, found = info.prp_vip.vip_vi.vi_stat
        self.init(address: own.pri_address, size: own.pri_size, protection: own.pri_protection, mostProtection: own.pri_max_protection, offset: own.pri_offset)
        (share, tag) = (Share(own.pri_share_mode), own.pri_user_tag)
        (resident, dirtied, swapped) = (own.pri_pages_resident, own.pri_pages_dirtied, own.pri_pages_swapped_out)
        (copied, isAlone) = (own.pri_pages_shared_now_private, own.pri_ref_count == 1)
        let (path, isWhole) = withUnsafeBytes(of: info.prp_vip.vip_path) { ProcessOpenFile.text($0) }
        guard !path.isEmpty || found.vst_ino != 0 else { return }
        file = File(path: path, isPath: isWhole, disk: found.vst_dev, object: found.vst_ino, size: found.vst_size,
                    modified: Double(found.vst_mtime) + Double(found.vst_mtimensec) / 1e9)
    }
}

public struct MemoryMapReading: Sendable, Equatable {
    /// A limit against a walk without an end; most programs have a few thousand, one in about a thousand has more than this (#3140).
    public static let most = 50_000
    public var regions: [MemoryRegion]
    /// false: the limit was reached, or the walk broke off.
    public var isWhole: Bool
    /// Seconds of a clock that nobody sets, and how many of them the walk took.
    public var time: Double, cost: Double
    public init(_ regions: [MemoryRegion] = [], isWhole: Bool = true, time: Double = 0, cost: Double = 0) {
        (self.regions, self.isWhole, self.time, self.cost) = (regions, isWhole, time, cost)
    }

    /// nil: macOS refuses, the program is gone (`ask` finds out which), or nobody wants it any more.
    static func read(_ pid: Int32, onlyFiles: Bool, _ calls: MemoryMapCalls = .live, most: Int = MemoryMapReading.most, isWanted: () -> Bool = { true }) -> MemoryMapReading? {
        let start = calls.now()
        guard var found = walk(pid, onlyFiles ? calls.nextFile : calls.next, most, isWanted) else { return nil }
        // Each program has its own file mapped. None: this macOS does not know the short way.
        if onlyFiles, found.regions.isEmpty {
            guard let all = walk(pid, calls.next, most, isWanted) else { return nil }
            found = all
            found.regions.removeAll { $0.file == nil }
        }
        found.time = calls.now()
        found.cost = max(found.time - start, 0)
        return found
    }

    private static func walk(_ pid: Int32, _ next: MemoryMapCalls.Next, _ most: Int, _ isWanted: () -> Bool) -> MemoryMapReading? {
        var all = MemoryMapReading(), at: UInt64 = 0
        while true {
            guard isWanted() else { return nil }
            switch next(pid, at) {
            case .end: return all
            case .failed:
                guard !all.regions.isEmpty else { return nil }
                all.isWhole = false
                return all
            case .region(let region):
                let (end, isOver) = region.address.addingReportingOverflow(region.size)
                guard !isOver, end > at, all.regions.count < most else {
                    all.isWhole = false
                    return all
                }
                // #3140: seen in one program of twenty: a guard of no size, at the address of the region after it.
                if region.size > 0 { all.regions.append(region) }
                at = end
            }
        }
    }
}

/// What reaches the kernel. A test gives its own.
struct MemoryMapCalls: Sendable {
    enum Answer: Sendable { case region(MemoryRegion), end, failed }
    typealias Next = @Sendable (_ pid: Int32, _ from: UInt64) -> Answer
    var now: @Sendable () -> Double = NetworkReader.monotonicSeconds
    /// The region at this address, or the first one after it.
    var next: Next
    /// The same, passing over all without a file.
    var nextFile: Next

    /// PROC_PIDREGIONPATHINFO2 of xnu's own header; the SDK has only its elder. It answers with the same structure, but tells
    /// neither pages nor share mode nor tag. Measured on a program with 122 regions, 49 of them with a file: 0.27 ms, not 1.12.
    private static let onlyFiles: Int32 = 22

    private static func ask(_ pid: Int32, _ from: UInt64, _ flavor: Int32) -> Answer {
        var info = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        errno = 0
        if proc_pidinfo(pid, flavor, from, &info, size) == size { return .region(MemoryRegion(info)) }
        // Measured: EINVAL after the last one, ESRCH without the program, EPERM for another user's.
        return errno == EINVAL ? .end : .failed
    }

    static let live = MemoryMapCalls(next: { ask($0, $1, PROC_PIDREGIONPATHINFO) }, nextFile: { ask($0, $1, onlyFiles) })
}

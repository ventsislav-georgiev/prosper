// #3140: what a region of memory is, from what the kernel tells of it: its tag, its file, its share mode and its rights.

import Foundation

extension MemoryRegion {
    public enum Use: Sendable { case file, guardPage, reserved, sharedCache, heap, stack, other }

    /// Where dyld maps the libraries of macOS: SHARED_REGION_BASE_ and _SIZE_ of mach/shared_region.h, for arm64 and x86_64.
    private static let sharedRegions: [Range<UInt64>] = [0x1_8000_0000..<0xF_C000_0000, 0x7FF8_0000_0000..<0x7FFF_FE00_0000]

    /// None of read, write and execute.
    public var hasNoRights: Bool { protection & 7 == 0 }
    private var isOfMalloc: Bool { (1...9).contains(tag) || (11...13).contains(tag) }

    /// The first that is true. A guard page is also an address without rights and without pages: it counts as a guard page.
    public var use: Use {
        if file != nil { return .file }
        if hasNoRights, resident == 0 {
            // #3160: as vmmap: also the ones of malloc that can never be given rights.
            return tag == 31 || tag == 30 || isOfMalloc ? .guardPage : .reserved
        }
        // Without a tag, or with the ones of its page tables (32, 35) or of dyld's libraries (33).
        if [0, 32, 33, 35].contains(tag), Self.sharedRegions.contains(where: { $0.contains(address) }) { return .sharedCache }
        // #3160: "(reserved)" in vmmap: it has rights, but nothing is behind it until the program first uses it.
        if share == .empty, resident == 0, swapped == 0 { return .reserved }
        return isOfMalloc ? .heap : tag == 30 ? .stack : .other
    }

    /// Pages in memory that no other program uses. nil: the share mode does not tell.
    public var privatePages: UInt32? {
        switch share {
        case .own, .ownAliased, .largePage, .empty: resident
        case .shared, .trulyShared, .sharedAliased: 0
        // Copied at the first write: until then others can have the same page.
        case .copyOnWrite: isAlone ? resident : min(copied, resident)
        case .none, .other: nil
        }
    }
    /// The other ones in memory: others use them, or can.
    public var sharedPages: UInt32? { privatePages.map { resident - $0 } }

    /// The program wrote to its copy of something that others have too, or to the pages of a file.
    public var isChanged: Bool { share == .copyOnWrite && copied > 0 || file != nil && dirtied > 0 }

    public var kind: String {
        switch use {
        case .file: return "Mapped file"
        case .sharedCache: return "Shared cache"
        default: break
        }
        if tag != 0 { return Self.name(ofTag: tag) }
        switch share {
        case .shared, .trulyShared, .sharedAliased: return "Shared memory"
        default: return "VM_ALLOCATE"
        }
    }

    public static func name(ofTag tag: UInt32) -> String {
        (240...255).contains(tag) ? "Application-specific \(tag - 239)" : names[tag] ?? "Tag \(tag)"
    }

    /// By the numbers of VM_MEMORY_ in mach/vm_statistics.h, not by their names: an older SDK does not have all of them.
    private static let names: [UInt32: String] = [
        1: "MALLOC", 2: "MALLOC_SMALL", 3: "MALLOC_LARGE", 4: "MALLOC_HUGE", 5: "SBRK", 6: "REALLOC", 7: "MALLOC_TINY",
        8: "MALLOC_LARGE (reusable)", 9: "MALLOC_LARGE (reused)", 10: "Analysis tool", 11: "MALLOC_NANO", 12: "MALLOC_MEDIUM", 13: "MALLOC_PROB_GUARD",
        20: "Mach message", 21: "IOKit", 22: "VM reclaim",
        30: "Stack", 31: "Guard", 32: "Shared pmap", 33: "dylib", 34: "ObjC dispatchers", 35: "Unshared pmap", 36: "libchannel",
        40: "AppKit", 41: "Foundation", 42: "CoreGraphics", 43: "CoreServices", 44: "Java", 45: "CoreData", 46: "CoreData object IDs",
        50: "ATS (font support)", 51: "CoreAnimation", 52: "CG image", 53: "TCMalloc", 54: "CG raster data", 55: "CG shared images",
        56: "CG framebuffers", 57: "CG backing stores", 58: "CG xalloc",
        60: "dyld private memory", 61: "dyld malloc memory", 62: "SQLite page cache", 63: "JavaScriptCore", 64: "JS JIT generated code", 65: "JS VM register file",
        66: "GLSL", 67: "OpenCL", 68: "CoreImage", 69: "WebCore purgeable data", 70: "ImageIO", 71: "CoreProfile", 72: "assetsd", 73: "OS alloc once",
        74: "libdispatch", 75: "Accelerate", 76: "CoreUI", 77: "CoreUI image file", 78: "Activity tracing", 79: "RawCamera", 80: "Corpse info", 81: "ASL",
        82: "Swift runtime", 83: "Swift metadata", 84: "DHMM", 85: "DFR", 86: "SceneKit", 87: "Skywalk", 88: "IOSurface", 89: "libnetwork", 90: "Audio",
        91: "Video bitstream", 92: "CoreMedia XPC", 93: "CoreMedia RPC", 94: "CoreMedia memory pool", 95: "CoreMedia read cache", 96: "CoreMedia crabs",
        97: "QuickLook thumbnails", 98: "Accounts", 99: "Sanitizer", 100: "IOAccelerator", 101: "CoreMedia regwarp", 102: "EAR decoder",
        103: "CoreUI cached image data", 104: "ColorSync", 105: "Backtrace info", 106: "CoreMedia HLS", 107: "Compositor services", 108: "Debug", 109: "Neural",
        230: "Rosetta", 231: "Rosetta thread context", 232: "Rosetta branch map", 233: "Rosetta return stack", 234: "Rosetta heap", 235: "Rosetta user LDT",
        236: "Rosetta arena", 239: "Rosetta 10",
    ]
}

extension MemoryMapReading {
    /// What the kernel counts pages in; a program of another processor can have smaller ones of its own.
    public static let kernelPage: UInt64 = {
        var size = vm_size_t(0)
        return host_page_size(mach_host_self(), &size) == KERN_SUCCESS && size > 0 ? UInt64(size) : UInt64(max(getpagesize(), 1))
    }()

    /// The first address after each region, and the hole up to the next one.
    public static func gap(after one: MemoryRegion, before next: MemoryRegion) -> Range<UInt64>? {
        let (end, isOver) = one.address.addingReportingOverflow(one.size)
        return isOver || end >= next.address ? nil : end..<next.address
    }
}

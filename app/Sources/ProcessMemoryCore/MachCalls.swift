import Foundation

/// One entry of a program's memory map, as the kernel gives it.
package struct MapEntry: Equatable, Sendable {
    package var start: UInt64
    package var size: UInt64
    package var protection: vm_prot_t = VM_PROT_READ | VM_PROT_WRITE
    package var tag: UInt32 = 0
    package var share: Int32 = SM_PRIVATE
    /// A map inside the map: the libraries all programs share.
    var isSubmap = false
    /// #3463: its pages come from a file, or from another program that hands them out. How it is shared does not say that:
    /// a file only this program has mapped counts as private.
    var isBacked = false
    package var depth: UInt32 = 0
    /// #3564: where in its file it begins; 0 too once the program has changed a page of it.
    var offset: UInt64 = 0

    var isShared: Bool { [SM_SHARED, SM_TRUESHARED, SM_SHARED_ALIASED].contains(share) }
    /// A part of the shared libraries that lies in the program's own map.
    var isOfSharedCache: Bool { [VM_MEMORY_SHARED_PMAP, VM_MEMORY_UNSHARED_PMAP].contains(Int32(bitPattern: tag)) }
}

/// #3052: the kernel calls of the reader and the writer, and the only place that makes them. Each works on a port it is
/// handed; none opens a program or changes a protection. A seam: a test replaces single calls.
package struct MachCalls: Sendable {
    package init() {}

    /// Who the port belongs to, asked of the port itself. Nil when the program has ended.
    package var identity: @Sendable (mach_port_t) -> TargetIdentity? = { port in
        var token = audit_token_t()
        let rc = MachCalls.info(port, TASK_AUDIT_TOKEN, &token)
        return rc == KERN_SUCCESS ? TargetIdentity(token) : nil
    }

    /// Page size of the program: not always the one of this Mac.
    var pageSize: @Sendable (mach_port_t) -> Int? = { port in
        var vm = task_vm_info_data_t()
        guard MachCalls.info(port, TASK_VM_INFO, &vm) == KERN_SUCCESS, vm.page_size > 0 else { return nil }
        return Int(vm.page_size)
    }

    /// The entry that holds the address, or the first one above it, `depth` maps deep at most.
    var region: @Sendable (mach_port_t, UInt64, UInt32) -> (kern_return_t, MapEntry) = { port, address, depth in
        var start = address, size: mach_vm_size_t = 0, depth = depth
        var info = vm_region_submap_short_info_data_64_t()
        let words = MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size
        var count = mach_msg_type_number_t(words)
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: Int32.self, capacity: words) {
                mach_vm_region_recurse(port, &start, &size, &depth, $0, &count)
            }
        }
        return (rc, MapEntry(start: start, size: size, protection: info.protection, tag: info.user_tag,
                             share: Int32(info.share_mode), isSubmap: info.is_submap != 0, isBacked: info.external_pager != 0,
                             depth: depth, offset: info.offset))
    }

    /// #3570: what the kernel says of each of so many pages from the address on (VM_PAGE_QUERY_ in mach/vm_statistics.h), as many as
    /// it gave; nil: it does not say. It brings no page in. A page that is not there any more is 0, as one never used.
    var pages: @Sendable (mach_port_t, UInt64, Int, Int) -> [Int32]? = { port, address, count, pageSize in
        var says = [Int32](repeating: 0, count: count), given = mach_vm_size_t(count)
        let rc = says.withUnsafeMutableBufferPointer {
            mach_vm_page_range_query(port, address, mach_vm_size_t(count) * mach_vm_size_t(pageSize), mach_vm_address_t(UInt(bitPattern: $0.baseAddress)), &given)
        }
        return rc == KERN_SUCCESS && given <= UInt64(count) ? Array(says.prefix(Int(given))) : nil
    }

    /// Where the loader keeps its list of loaded files; nil when there is none in the form of 64-bit programs, or it is
    /// shorter than what `ProgramModuleReader` reads.
    var loader: @Sendable (mach_port_t) -> (kern_return_t, UInt64?) = { port in
        var info = task_dyld_info_data_t()
        let rc = MachCalls.info(port, TASK_DYLD_INFO, &info)
        let isKnown = rc == KERN_SUCCESS && info.all_image_info_format == TASK_DYLD_ALL_IMAGE_INFO_64 && info.all_image_info_addr != 0 && info.all_image_info_size >= 200
        return (rc, isKnown ? info.all_image_info_addr : nil)
    }

    /// Copies into the buffer, and says how many bytes came.
    package var read: @Sendable (mach_port_t, UInt64, UnsafeMutableRawBufferPointer) -> (kern_return_t, UInt64) = {
        port, address, buffer in
        var count: mach_vm_size_t = 0
        let rc = mach_vm_read_overwrite(port, address, mach_vm_size_t(buffer.count),
                                        mach_vm_address_t(UInt(bitPattern: buffer.baseAddress)), &count)
        return (rc, count)
    }

    package var write: @Sendable (mach_port_t, UInt64, [UInt8]) -> kern_return_t = { port, address, bytes in
        bytes.withUnsafeBytes {
            mach_vm_write(port, address, vm_offset_t(bitPattern: $0.baseAddress), mach_msg_type_number_t($0.count))
        }
    }

    /// Stops all threads of the program. The hold is a right of this process: when that right goes, the kernel lets the
    /// program run again, also when this process crashes.
    package var hold: @Sendable (mach_port_t) -> (kern_return_t, mach_port_t) = { port in
        var hold = mach_port_t(MACH_PORT_NULL)
        let rc = task_suspend2(port, &hold)
        return (rc, hold)
    }

    var letGo: @Sendable (mach_port_t) -> Void = { MachCalls.resume($0) }

    /// Uses the right up or gives it back, whatever the answer is.
    @discardableResult package static func resume(_ hold: mach_port_t) -> kern_return_t {
        let rc = task_resume2(hold)
        // A send error: the call never left, so the right is still here (a dead one when the program has ended). Giving
        // it back lets go as well. After any other answer the call has used it up, and its name may be another's.
        if (0x1000_0001..<0x1000_4000).contains(rc) { giveBack(hold) }
        return rc
    }

    /// Gives one right to the port back, also when the program has ended.
    package static func giveBack(_ port: mach_port_t) { mach_port_deallocate(mach_task_self_, port) }

    private static func info<T>(_ port: mach_port_t, _ flavor: Int32, _ value: inout T) -> kern_return_t {
        let words = MemoryLayout<T>.size / MemoryLayout<natural_t>.size
        var count = mach_msg_type_number_t(words)
        return withUnsafeMutablePointer(to: &value) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                task_info(port, task_flavor_t(flavor), $0, &count)
            }
        }
    }
}

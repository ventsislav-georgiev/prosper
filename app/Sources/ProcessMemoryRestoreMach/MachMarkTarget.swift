import Foundation
import ProcessMemoryCore
import ProcessMemoryRestore

// #3421: what stands behind MarkTarget: macOS's own calls on one program, by a control port that was handed in. Nothing here
// opens a program. It decides nothing either: the journal compares, orders and reads back.

/// One program that is changed. Owns one right to its control port and every right it takes on the way: all go back with it, and
/// macOS lifts its hold when this process dies. For one queue.
package final class MachMarkTarget: MarkTarget {
    private let task: MachTask
    /// The right to our hold, 0 for none.
    private var token = mach_port_t(MACH_PORT_NULL)
    /// One right to each thread of the last list. A thread's number is never given to another one.
    private(set) var threadPorts: [UInt64: mach_port_t] = [:]
    /// One right to each handler that was seen, so that it can be put back and no other port gets its number meanwhile.
    private(set) var handlerPorts: Set<mach_port_t> = []
    /// What macOS lists of this program, to tell its copies by.
    private let about: MachProgram
    /// Breakpoints without an answer yet, each with the right to answer it and, until `dropPort`, the control port that came.
    private struct Held { var reply: mach_port_t, task: mach_port_t, isTarget: Bool }
    private var held: [UInt64: Held] = [:]
    private var lastTrap: UInt64 = 0

    /// Takes over one right to `port`, and gives it back when it refuses.
    package init(port: mach_port_t) throws(MarkFault) {
        // Our own port: a hold on it would never end.
        guard MachPorts.isControl(port), port != mach_task_self_ else {
            let isDead = MachPorts.isDead(port)
            MachPorts.giveBack(port)
            throw isDead ? .gone : .refused(KERN_INVALID_ARGUMENT)
        }
        let calls = MachCalls()
        // `take` asks the port a second time: both are of the same program then.
        guard let identity = calls.identity(port), let about = MachProgram.about(identity.pid) else {
            MachPorts.giveBack(port)
            throw .gone
        }
        self.about = about
        do throws(TargetRefusal) { task = try MachTask.take(port, expecting: identity, calls: calls) } catch { throw .gone }
    }

    deinit {
        if token != MACH_PORT_NULL { MachCalls.resume(token) }
        for port in threadPorts.values { MachPorts.giveBack(port) }
        for port in handlerPorts { MachPorts.giveBack(port) }
        // Without an answer: macOS asks the next one, as if we were not there.
        for trap in held.values { [trap.reply, trap.task].forEach(MachPorts.giveBack) }
    }

    package func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 }

    package func isGone() -> Bool { task.isGone }

    package func identity() throws(MarkFault) -> MarkIdentity {
        guard let found = task.calls.identity(task.port) else { throw .gone }
        return MarkIdentity(pid: found.pid, version: found.version)
    }

    // MARK: holds and threads

    package func hold() throws(MarkFault) {
        guard token == MACH_PORT_NULL else { return }
        let (rc, hold) = task.calls.hold(task.port)
        guard rc == KERN_SUCCESS else { throw fault(rc) }
        token = hold
    }

    /// Whatever the answer is, the right is used up or given back, and no hold of ours is left.
    package func letGo() throws(MarkFault) {
        guard token != MACH_PORT_NULL else { return }
        let rc = MachCalls.resume(token)
        token = mach_port_t(MACH_PORT_NULL)
        guard rc == KERN_SUCCESS else { throw fault(rc) }
    }

    package func threads() throws(MarkFault) -> [UInt64] {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        let rc = task_threads(task.port, &list, &count)
        guard rc == KERN_SUCCESS else { throw fault(rc) }
        for port in threadPorts.values { MachPorts.giveBack(port) }
        threadPorts = [:]
        guard let list else { return [] }
        for port in UnsafeBufferPointer(start: list, count: Int(count)) {
            // One that ended since has no number any more.
            if let id = Self.id(of: port), threadPorts[id] == nil { threadPorts[id] = port } else { MachPorts.giveBack(port) }
        }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        return threadPorts.keys.sorted()
    }

    private func port(of thread: UInt64) throws(MarkFault) -> mach_port_t {
        if threadPorts[thread] == nil { _ = try threads() }
        guard let port = threadPorts[thread] else { throw .noThread }
        return port
    }

    private static func id(of thread: mach_port_t) -> UInt64? {
        var info = thread_identifier_info_data_t()
        let words = MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size
        var count = mach_msg_type_number_t(words)
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) { thread_info(thread, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &count) }
        }
        return rc == KERN_SUCCESS ? info.thread_id : nil
    }

    /// The kernel answers a call on an ended program or thread in several ways, so both are asked.
    private func fault(_ rc: kern_return_t, thread: mach_port_t? = nil) -> MarkFault {
        if task.isGone { return .gone }
        if let thread, Self.id(of: thread) == nil { return .noThread }
        return .refused(rc)
    }

    // MARK: memory

    /// The kernel gives one number for no memory and for a page that may not be read or written, so the map is asked.
    private func memoryFault(_ rc: kern_return_t, at address: UInt64) -> MarkFault {
        let fault = fault(rc)
        guard fault == .refused(KERN_INVALID_ADDRESS) else { return fault }
        let (found, entry) = task.entry(at: address)
        return found == KERN_SUCCESS && entry.start <= address ? fault : .nothingThere
    }

    /// What the journal asks for lies in one page.
    private func check(_ address: UInt64, _ count: Int) throws(MarkFault) {
        guard (1...MarkLimits.mostCode).contains(count) else { throw .refused(KERN_INVALID_ARGUMENT) }
        guard !address.addingReportingOverflow(UInt64(count)).overflow else { throw .nothingThere }
    }

    private func entry(at address: UInt64) throws(MarkFault) -> MapEntry {
        let (rc, entry) = task.entry(at: address)
        guard rc == KERN_SUCCESS else { throw memoryFault(rc, at: address) }
        // The kernel gives the next one when nothing lies here.
        guard entry.start <= address else { throw .nothingThere }
        return entry
    }

    package func region(at address: UInt64) throws(MarkFault) -> MarkRegion {
        let entry = try entry(at: address)
        let isShared = entry.depth > 0 || [VM_MEMORY_SHARED_PMAP, VM_MEMORY_UNSHARED_PMAP].contains(Int32(bitPattern: entry.tag))
        let hasSecondAddress = [SM_SHARED, SM_TRUESHARED, SM_SHARED_ALIASED].contains(entry.share)
        return MarkRegion(protection: entry.protection, isShared: isShared, hasSecondAddress: hasSecondAddress)
    }

    package func read(at address: UInt64, count: Int) throws(MarkFault) -> [UInt8] {
        try check(address, count)
        var bytes = [UInt8](repeating: 0, count: count)
        let (rc, got) = bytes.withUnsafeMutableBytes { task.calls.read(task.port, address, $0) }
        guard rc == KERN_SUCCESS else { throw memoryFault(rc, at: address) }
        guard got == UInt64(count) else { throw .nothingThere }
        return bytes
    }

    package func write(_ bytes: [UInt8], at address: UInt64) throws(MarkFault) {
        try check(address, bytes.count)
        let rc = task.calls.write(task.port, address, bytes)
        guard rc == KERN_SUCCESS else { throw memoryFault(rc, at: address) }
    }

    package func setProtection(_ protection: Int32, page: UInt64, atEachAddress: Bool) throws(MarkFault) {
        let all = MarkProtection.read | MarkProtection.write | MarkProtection.run
        guard page % MarkLimits.page == 0, protection & ~all == 0 else { throw .refused(KERN_INVALID_ARGUMENT) }
        let entry = try entry(at: page)
        // Code that is opened becomes the target's own copy, so that no other program and no file gets our bytes. No other page
        // does: a copy would cut the program off from its file, and macOS calls a shared page with one user private.
        let isOpened = entry.protection & MarkProtection.run != 0 && protection & ~entry.protection & MarkProtection.write != 0
        let rc = mach_vm_protect(task.port, page, MarkLimits.page, 0, protection | (isOpened && !atEachAddress ? Self.copy : 0))
        guard rc == KERN_SUCCESS else { throw memoryFault(rc, at: page) }
    }

    /// VM_PROT_COPY, a macro Swift does not see.
    private static let copy: vm_prot_t = 0x10

    package func flush(at address: UInt64, count: Int) throws(MarkFault) {
        try check(address, count)
        var value = vm_machine_attribute_val_t(MATTR_VAL_CACHE_SYNC)
        let rc = mach_vm_machine_attribute(task.port, address, mach_vm_size_t(count), vm_machine_attribute_t(MATTR_CACHE), &value)
        guard rc == KERN_SUCCESS else { throw memoryFault(rc, at: address) }
    }

    // MARK: debug registers

    /// `arm_debug_state64_t`: 16 addresses and 16 controls of stops, the same of watches, then `mdscr_el1`.
    private enum Debug { static let stop = 0, watch = 32, control = 16, step = 64, count = 65 }

    /// How many of the 16 this Mac has.
    static let slots: (stops: Int, watches: Int) = {
        func number(_ name: String) -> Int {
            var value: Int32 = 0, size = MemoryLayout<Int32>.size
            guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return 0 }
            return min(max(Int(value), 0), 16)
        }
        return (number("hw.optional.breakpoint"), number("hw.optional.watchpoint"))
    }()

    private func state(of thread: mach_port_t?) throws(MarkFault) -> [UInt64] {
        var state = [UInt64](repeating: 0, count: Debug.count)
        var count = mach_msg_type_number_t(2 * Debug.count)
        let rc = state.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: natural_t.self).baseAddress!
            return if let thread { thread_get_state(thread, ARM_DEBUG_STATE64, words, &count) } else { task_get_state(task.port, ARM_DEBUG_STATE64, words, &count) }
        }
        guard rc == KERN_SUCCESS else { throw fault(rc, thread: thread) }
        guard count == 2 * Debug.count else { throw .notConfirmed }
        return state
    }

    private func port(of threads: MarkThreads) throws(MarkFault) -> mach_port_t? {
        guard case .thread(let id) = threads else { return nil }
        return try port(of: id)
    }

    package func registers(of threads: MarkThreads) throws(MarkFault) -> MarkRegisters {
        let state = try state(of: try port(of: threads))
        func slots(_ from: Int, _ count: Int) -> [MarkSlot] {
            (from..<from + count).map {
                let slot = MarkSlot(address: state[$0], control: state[$0 + Debug.control])
                // As long as any slot of a thread is on, macOS writes a bit of its own into the control of each that is off.
                return slot.isOn ? slot : .off
            }
        }
        return MarkRegisters(stops: slots(Debug.stop, Self.slots.stops), watches: slots(Debug.watch, Self.slots.watches), isStepping: state[Debug.step] & 1 != 0)
    }

    package func setRegisters(_ registers: MarkRegisters, of threads: MarkThreads) throws(MarkFault) {
        guard registers.stops.count == Self.slots.stops, registers.watches.count == Self.slots.watches else { throw .refused(KERN_INVALID_ARGUMENT) }
        let thread = try port(of: threads)
        // What the journal does not know of stays as it is.
        var state = try state(of: thread)
        for (from, slots) in [(Debug.stop, registers.stops), (Debug.watch, registers.watches)] {
            for (index, slot) in slots.enumerated() { (state[from + index], state[from + index + Debug.control]) = (slot.address, slot.control) }
        }
        state[Debug.step] = state[Debug.step] & ~1 | (registers.isStepping ? 1 : 0)
        let count = mach_msg_type_number_t(2 * Debug.count)
        let rc = state.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: natural_t.self).baseAddress!
            return if let thread { thread_set_state(thread, ARM_DEBUG_STATE64, words, count) } else { task_set_state(task.port, ARM_DEBUG_STATE64, words, count) }
        }
        guard rc == KERN_SUCCESS else { throw fault(rc, thread: thread) }
    }

    // MARK: who is asked at a breakpoint

    /// EXC_MASK_BREAKPOINT. No other kind is ever asked for or set.
    static let kinds: exception_mask_t = 1 << 6

    /// What the kernel writes for a list of handlers. It has at most 32 kinds.
    private struct Handlers {
        var count: mach_msg_type_number_t = 32
        var kinds = [exception_mask_t](repeating: 0, count: 32), ports = [mach_port_t](repeating: 0, count: 32)
        var behaviours = [exception_behavior_t](repeating: 0, count: 32), flavours = [thread_state_flavor_t](repeating: 0, count: 32)
    }

    private func thread(of whose: MarkHandlers) throws(MarkFault) -> mach_port_t? {
        guard case .thread(let id) = whose else { return nil }
        return try port(of: id)
    }

    package func handler(of whose: MarkHandlers) throws(MarkFault) -> MarkHandler {
        let thread = try thread(of: whose)
        var found = Handlers()
        let rc = if let thread {
            thread_get_exception_ports(thread, Self.kinds, &found.kinds, &found.count, &found.ports, &found.behaviours, &found.flavours)
        } else {
            task_get_exception_ports(task.port, Self.kinds, &found.kinds, &found.count, &found.ports, &found.behaviours, &found.flavours)
        }
        guard rc == KERN_SUCCESS else { throw fault(rc, thread: thread) }
        return keep(found)
    }

    package func swapHandler(_ handler: MarkHandler, of whose: MarkHandlers) throws(MarkFault) -> MarkHandler {
        guard handler.port == MACH_PORT_NULL || handler.kinds == Self.kinds else { throw .refused(KERN_INVALID_ARGUMENT) }
        let thread = try thread(of: whose)
        var old = Handlers()
        let rc = if let thread {
            thread_swap_exception_ports(thread, Self.kinds, handler.port, handler.behaviour, handler.flavour,
                                        &old.kinds, &old.count, &old.ports, &old.behaviours, &old.flavours)
        } else {
            task_swap_exception_ports(task.port, Self.kinds, handler.port, handler.behaviour, handler.flavour,
                                      &old.kinds, &old.count, &old.ports, &old.behaviours, &old.flavours)
        }
        guard rc == KERN_SUCCESS else { throw fault(rc, thread: thread) }
        return keep(old)
    }

    /// One kind was asked for, so there is one handler at most. Its right stays until the end, once per port.
    private func keep(_ found: Handlers) -> MarkHandler {
        var handler = MarkHandler.none
        for index in 0..<min(Int(found.count), found.ports.count) {
            let port = found.ports[index]
            guard port != MACH_PORT_NULL else { continue }
            if port != .max, !handlerPorts.insert(port).inserted { MachPorts.giveBack(port) }
            handler = MarkHandler(port: port, kinds: found.kinds[index], behaviour: found.behaviours[index], flavour: found.flavours[index])
        }
        return handler
    }

    // MARK: traps

    /// Takes over the rights of a message. Whose it is says the name of its port: a right to one port has one name here, so a
    /// trap of the target carries the name we hold. Of any other program nothing is asked yet; its thread goes back unused.
    package func take(_ message: MachTrapMessage) -> MarkTrap {
        let isTarget = message.task == task.port
        var thread: UInt64 = 0, at = message.isAtPlace ? message.at : 0
        if isTarget {
            thread = Self.id(of: message.thread) ?? 0
            if at == 0 { at = Self.place(of: message.thread) ?? 0 }
        }
        MachPorts.giveBack(message.thread)
        lastTrap += 1
        held[lastTrap] = Held(reply: message.reply, task: message.task, isTarget: isTarget)
        return MarkTrap(number: lastTrap, thread: thread, at: at)
    }

    /// Where a thread stands, without the bits that sign the address in some programs.
    private static func place(of thread: mach_port_t) -> UInt64? {
        var state = arm_thread_state64_t()
        let words = MemoryLayout.size(ofValue: state) / MemoryLayout<natural_t>.size
        var count = mach_msg_type_number_t(words)
        let rc = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: words) { thread_get_state(thread, ARM_THREAD_STATE64, $0, &count) }
        }
        return rc == KERN_SUCCESS ? state.__pc & (1 << 47 - 1) : nil
    }

    /// D1. Of another program than the target only its number is asked of the port, and with it what macOS lists of everyone.
    /// Whatever cannot be told is a stranger: it gets its answer at once and nothing is done to it.
    package func sender(of trap: MarkTrap) throws(MarkFault) -> MarkSender {
        guard let one = held[trap.number] else { throw .noThread }
        if one.isTarget { return MarkSender(program: about.program, isTarget: true, hasExeced: about.hasExeced, hasTargetsFile: true) }
        guard MachPorts.isControl(one.task), let who = task.calls.identity(one.task), let other = MachProgram.about(who.pid),
              task.calls.identity(one.task) == who else {
            return MarkSender(program: 0, isTarget: false, hasExeced: true, hasTargetsFile: false)
        }
        return MarkSender(program: other.program, isTarget: false, hasExeced: other.hasExeced, hasTargetsFile: other.hasFile(of: about))
    }

    /// Whatever the answer is, the right to it is used up. When it cannot go, nobody waits for it: macOS then goes on as after
    /// "not handled".
    package func answer(_ trap: MarkTrap, _ answer: MarkAnswer) throws(MarkFault) {
        guard let one = held.removeValue(forKey: trap.number) else { throw .noThread }
        MachPorts.giveBack(one.task)
        guard MachMarkMessage.answerTrap(one.reply, answer) else { throw .noThread }
    }

    package func copy(of trap: MarkTrap) throws(MarkFault) -> any MarkTarget {
        guard let one = held[trap.number], !one.isTarget, MachPorts.isValid(one.task) else { throw .noThread }
        // Its own right: the trap's goes back with `dropPort`.
        guard mach_port_mod_refs(mach_task_self_, one.task, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS else { throw .gone }
        return try MachMarkTarget(port: one.task)
    }

    package func dropPort(of trap: MarkTrap) {
        guard let one = held[trap.number] else { return }
        MachPorts.giveBack(one.task)
        held[trap.number]?.task = mach_port_t(MACH_PORT_NULL)
    }

    package func hasLivingCopies(besides repaired: Set<UInt64>) throws(MarkFault) -> Bool {
        guard let all = MachProgram.all() else { throw .refused(KERN_FAILURE) }
        return MachProgram.hasCopies(of: about, among: all, besides: repaired)
    }
}

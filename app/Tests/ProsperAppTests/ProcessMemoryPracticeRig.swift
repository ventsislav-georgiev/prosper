import Darwin
import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3052: one practice program that handed over its own port, and the only process the Mach reader and writer are tried
/// on. Counts the holds, so that a row that fails leaves no stopped program behind.
final class PracticeRig: @unchecked Sendable {
    let child: MemoryPracticeTests.Practice
    /// The rig's own right to the child's control port.
    let task: mach_port_t
    /// From the kernel's note on the child's message, not from its port.
    let identity: TargetIdentity
    private let holds = Shared<(open: [mach_port_t], all: [mach_port_t])>(([], []))

    init() throws {
        (child, task, identity) = try Self.withGiftPort { gift in
            let child = try MemoryPracticeTests.Practice(["--hand-port"])
            guard child.ready.hasSuffix(" port handed"), let (task, identity) = Self.taken(from: gift) else {
                child.kill()
                throw MemoryPracticeTests.Trouble(description: "no port: \(child.ready)")
            }
            var owner: pid_t = 0
            guard pid_for_task(task, &owner) == KERN_SUCCESS, owner == child.pid, identity.pid == child.pid else {
                child.kill()
                mach_port_deallocate(mach_task_self_, task)
                throw MemoryPracticeTests.Trouble(description: "not the port of this child")
            }
            return (child, task, identity)
        }
    }

    /// Lets go of what a failed row still holds, then ends the child by the pid of its start.
    func end() {
        for hold in openHolds { task_resume2(hold) }
        child.kill()
        _ = child.ends()
        mach_port_deallocate(mach_task_self_, task)
    }

    // MARK: ports

    /// One more right to the control port, for a reader or writer to take over.
    func controlPort() -> mach_port_t {
        mach_port_mod_refs(mach_task_self_, task, MACH_PORT_RIGHT_SEND, 1)
        return task
    }

    /// A port of the child that can only read.
    func readPort() throws -> mach_port_t {
        var port = mach_port_t(MACH_PORT_NULL)
        let rc = task_get_special_port(task, TASK_READ_PORT, &port)
        guard rc == KERN_SUCCESS, port != MACH_PORT_NULL else { throw MemoryPracticeTests.Trouble(description: "no read port (\(rc))") }
        return port
    }

    /// The real calls, with the holds counted.
    func calls() -> MachCalls {
        var calls = MachCalls()
        let hold = calls.hold, letGo = calls.letGo, holds = holds
        calls.hold = { port in
            let answer = hold(port)
            if answer.0 == KERN_SUCCESS {
                holds.change {
                    $0.open.append(answer.1)
                    $0.all.append(answer.1)
                }
            }
            return answer
        }
        calls.letGo = { port in
            letGo(port)
            holds.change { if let at = $0.open.firstIndex(of: port) { $0.open.remove(at: at) } }
        }
        return calls
    }

    var openHolds: [mach_port_t] { holds.value.open }
    var allHolds: [mach_port_t] { holds.value.all }

    func reader(_ filter: RegionFilter = RegionFilter(), _ calls: MachCalls? = nil) throws -> MachReader {
        try MachReader(port: readPort(), expecting: identity, filter: filter, calls: calls ?? self.calls())
    }

    func writer(_ calls: MachCalls? = nil) throws -> MachWriter {
        try MachWriter(port: controlPort(), expecting: identity, calls: calls ?? self.calls())
    }

    /// How often the kernel holds the child now; nil when it has ended.
    var suspendCount: Int? {
        var info = mach_task_basic_info()
        let words = MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        var count = mach_msg_type_number_t(words)
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                task_info(task, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return rc == KERN_SUCCESS ? Int(info.suspend_count) : nil
    }

    /// Rights of this test process to a port, also to one whose program has ended.
    static func rights(_ port: mach_port_t) -> Int {
        [MACH_PORT_RIGHT_SEND, MACH_PORT_RIGHT_DEAD_NAME].reduce(0) { sum, kind in
            var count: mach_port_urefs_t = 0
            return mach_port_get_refs(mach_task_self_, port, kind, &count) == KERN_SUCCESS ? sum + Int(count) : sum
        }
    }

    static func isDeadName(_ port: mach_port_t) -> Bool {
        var kind: mach_port_type_t = 0
        return mach_port_type(mach_task_self_, port, &kind) == KERN_SUCCESS && kind & (1 << (16 + MACH_PORT_RIGHT_DEAD_NAME)) != 0
    }

    // MARK: what the child says

    static func hex(_ text: Substring) -> UInt64? { text.hasPrefix("0x") ? UInt64(text.dropFirst(2), radix: 16) : nil }

    /// Name and address of every value.
    func addresses() throws -> [String: UInt64] {
        var found: [String: UInt64] = [:]
        for part in try child.ask("list").dropFirst(3).components(separatedBy: " | ") {
            let words = part.split(separator: " ")
            if let name = words.first, words.count >= 4, let address = Self.hex(words[3]) { found[String(name)] = address }
        }
        return found
    }

    func address(_ name: String) throws -> UInt64 { try XCTUnwrap(try addresses()[name], name) }

    /// The address at the end of an answer line.
    func made(_ command: String) throws -> UInt64 {
        try XCTUnwrap(try child.ask(command).split(separator: " ").last.flatMap(Self.hex), command)
    }

    /// Whether the second thread counts on. Asked until it does, for at most 10 s.
    func secondThreadGoesOn() throws -> Bool {
        let from = try child.ask("say beat"), end = Date(timeIntervalSinceNow: 10)
        while Date() < end {
            if try child.ask("say beat") != from { return true }
            usleep(5000)
        }
        return false
    }

    // MARK: the handed port (the way of MemoryPracticeTests)

    /// A receive port of this test in the third registered slot while `body` starts a child; the slots are put back.
    private static func withGiftPort<T>(_ body: (mach_port_t) throws -> T) throws -> T {
        func trouble(_ text: String) -> MemoryPracticeTests.Trouble { .init(description: text) }
        var gift = mach_port_t(MACH_PORT_NULL)
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &gift) == KERN_SUCCESS else { throw trouble("no port") }
        defer { mach_port_mod_refs(mach_task_self_, gift, MACH_PORT_RIGHT_RECEIVE, -1) }
        guard mach_port_insert_right(mach_task_self_, gift, gift, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            throw trouble("no send right")
        }
        defer { mach_port_deallocate(mach_task_self_, gift) }
        var list: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        guard mach_ports_lookup(mach_task_self_, &list, &count) == KERN_SUCCESS, let found = list, count == 3 else { throw trouble("no slots") }
        let before = [found[0], found[1], found[2]]
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: found), vm_size_t(3 * MemoryLayout<mach_port_t>.stride))
        // Emptied first: another test may have left a port in the third slot.
        for third in [mach_port_t(MACH_PORT_NULL), gift] {
            var slots = [before[0], before[1], third]
            guard mach_ports_register(mach_task_self_, &slots, 3) == KERN_SUCCESS else { throw trouble("not registered") }
        }
        defer {
            var old = before
            mach_ports_register(mach_task_self_, &old, 3)
        }
        return try body(gift)
    }

    /// The task port the child sent, and who the kernel says has sent it.
    private static func taken(from gift: mach_port_t) -> (mach_port_t, TargetIdentity)? {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 8)
        defer { buffer.deallocate() }
        memset(buffer, 0, 256)
        let head = buffer.assumingMemoryBound(to: mach_msg_header_t.self)
        // MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT), a macro Swift does not see.
        let options = MACH_RCV_MSG | MACH_RCV_TIMEOUT | (3 << 24)
        guard mach_msg(head, options, 0, 256, gift, 5000, mach_port_t(MACH_PORT_NULL)) == MACH_MSG_SUCCESS,
              head.pointee.msgh_id == 3049, head.pointee.msgh_size == 40,
              buffer.load(fromByteOffset: 24, as: UInt32.self) == 1 else { return nil }
        // Header (24), count (4), port descriptor (12, the name first); then the trailer: kind, size, number (4 each),
        // the older sender mark (8), the token.
        return (buffer.load(fromByteOffset: 28, as: mach_port_t.self),
                TargetIdentity(buffer.load(fromByteOffset: 40 + 20, as: audit_token_t.self)))
    }
}

/// Something that runs on another thread, and its answer.
final class Later<T: Sendable>: Sendable {
    private let answer = Shared<T?>(nil)
    private let done = DispatchSemaphore(value: 0)

    init(_ body: @escaping @Sendable () -> T) {
        let answer = answer, done = done
        Thread.detachNewThread {
            answer.value = body()
            done.signal()
        }
    }

    /// Nil when there is none in that time.
    func value(within seconds: Double = 60) -> T? {
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        done.signal()
        return answer.value
    }
}

func littleEndian<T: BitwiseCopyable>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value, Array.init) }

extension TargetMemory {
    func bytes(_ address: UInt64, _ count: Int) throws(ReadFault) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let answer = bytes.withUnsafeMutableBytes { buffer in
            Result { () throws(ReadFault) -> Int in try read(address, into: buffer) }
        }
        return Array(bytes.prefix(try answer.get()))
    }
}

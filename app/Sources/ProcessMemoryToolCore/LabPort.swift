import Darwin
import Foundation

/// #3053: the only place that asks macOS for a port of another program. ProcessMemoryToolTargetTests holds who names these calls.
package enum LabPort {
    /// Gives the read port, or what macOS answered. May wait as long as macOS asks the person.
    @Sendable package static func system(_ yes: LabYes) -> (kern_return_t, mach_port_t) {
        // Exported by libsystem_kernel, not in the public SDK's headers.
        typealias Call = @convention(c) (mach_port_t, pid_t, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
        guard let call = find("task_read_for_pid", Call.self) else { return (KERN_NOT_SUPPORTED, 0) }
        var port = mach_port_t(MACH_PORT_NULL)
        let answer = call(mach_task_self_, yes.about.target.pid, &port)
        return (answer, port)
    }

    /// #3411: the same for the port that can change the program. Only with a yes that says so, and only when a change is to be made.
    @Sendable package static func control(_ yes: LabYes) -> (kern_return_t, mach_port_t) {
        guard yes.right == .change else { return (KERN_NO_ACCESS, 0) }
        var port = mach_port_name_t(MACH_PORT_NULL)
        let answer = task_for_pid(mach_task_self_, yes.about.target.pid, &port)
        return (answer, port)
    }

    /// The audit token of this very start of the program. A name port says who a program is and gives no hold on it; macOS
    /// asks nobody for it.
    static func token(_ facts: LabFacts) -> Data? {
        var port = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, facts.pid, &port) == KERN_SUCCESS else { return nil }
        defer { giveBack(port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let answer = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        guard answer == KERN_SUCCESS, pid_t(bitPattern: token.val.5) == facts.pid, token.val.7 == facts.version else { return nil }
        return withUnsafeBytes(of: token) { Data($0) }
    }

    static func giveBack(_ port: mach_port_t) { if port != MACH_PORT_NULL { mach_port_deallocate(mach_task_self_, port) } }

    static func find<Call>(_ name: String, _: Call.Type) -> Call? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, name).map { unsafeBitCast($0, to: Call.self) }
    }

    #if DEBUG
    /// For the tests' tool, so that nobody asks macOS for a port: it asks its parent, by the service port the parent laid into
    /// the third registered slot before the start, and gets the control port of the parent's own practice program. A read port
    /// may not travel in a message (macOS ends the sender), so it is made here from the other, which is given back at once.
    /// Whose it is decides MachTask.take, as with a real one. Waits for 10 s at most.
    @Sendable package static func gift(_: LabYes) -> (kern_return_t, mach_port_t) {
        let (got, whole) = whole()
        guard got == KERN_SUCCESS else { return (got, 0) }
        defer { giveBack(whole) }
        var port = mach_port_t(MACH_PORT_NULL)
        let answer = task_get_special_port(whole, TASK_READ_PORT, &port)
        return (answer, port)
    }

    /// The same for the control port, which is asked for once more.
    @Sendable package static func controlGift(_ yes: LabYes) -> (kern_return_t, mach_port_t) { yes.right == .change ? whole() : (KERN_NO_ACCESS, 0) }

    private static func whole() -> (kern_return_t, mach_port_t) {
        var list: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        guard mach_ports_lookup(mach_task_self_, &list, &count) == KERN_SUCCESS, let list, count == 3, list[2] != MACH_PORT_NULL else { return (KERN_FAILURE, 0) }
        var inbox = mach_port_t(MACH_PORT_NULL)
        let made = mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &inbox)
        guard made == KERN_SUCCESS else { return (made, 0) }
        defer { mach_port_mod_refs(mach_task_self_, inbox, MACH_PORT_RIGHT_RECEIVE, -1) }
        let room = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 8)
        defer { room.deallocate() }
        memset(room, 0, 256)
        let head = room.assumingMemoryBound(to: mach_msg_header_t.self)
        head.pointee.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND) | mach_msg_bits_t(MACH_MSG_TYPE_MAKE_SEND_ONCE) << 8
        head.pointee.msgh_size = 24
        head.pointee.msgh_remote_port = list[2]
        head.pointee.msgh_local_port = inbox
        head.pointee.msgh_id = giftWord
        let sent = mach_msg(head, MACH_SEND_MSG | MACH_RCV_MSG | MACH_SEND_TIMEOUT | MACH_RCV_TIMEOUT, 24, 256, inbox, 10_000, mach_port_name_t(MACH_PORT_NULL))
        guard sent == MACH_MSG_SUCCESS else { return (sent, 0) }
        // Header (24 bytes), descriptor count (4), one port descriptor (12, the name first). Without a port it is macOS's word
        // that the parent threw the question away.
        guard head.pointee.msgh_id == giftWord, head.pointee.msgh_bits & MACH_MSGH_BITS_COMPLEX != 0, room.load(fromByteOffset: 24, as: UInt32.self) == 1 else {
            return (KERN_FAILURE, 0)
        }
        return (KERN_SUCCESS, room.load(fromByteOffset: 28, as: mach_port_t.self))
    }
    package static let giftWord: mach_msg_id_t = 3053
    #endif
}

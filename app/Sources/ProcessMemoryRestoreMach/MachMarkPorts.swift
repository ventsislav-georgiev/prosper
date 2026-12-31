import Foundation
import ProcessMemoryCore
import ProcessMemoryRestore
import ProcessMemoryRestoreWire

// #3421: the hand-over of MarkHandOver.swift with real messages. The question is a bare header with a right to answer once; the
// answer carries one copy of the control port. Neither side ever waits.

enum MachPorts {
    static func isValid(_ port: mach_port_t) -> Bool { port != MACH_PORT_NULL && port != .max }

    /// Gives one right back, also a dead one.
    static func giveBack(_ port: mach_port_t) { if isValid(port) { MachCalls.giveBack(port) } }

    static func isDead(_ port: mach_port_t) -> Bool {
        var kind: mach_port_type_t = 0
        // MACH_PORT_TYPE_DEAD_NAME, a macro Swift does not see.
        return port == .max || mach_port_type(mach_task_self_, port, &kind) == KERN_SUCCESS && kind & (1 << 20) != 0
    }

    /// Whether the kernel itself answers at this port, as the control port of a program. Asked of our own list of ports: a call
    /// on a port of another program would wait for that program's answer.
    static func isControl(_ port: mach_port_t) -> Bool {
        var kind: natural_t = 0, address: mach_vm_address_t = 0
        // The header with the type is not seen by Swift; it is this number, and 2 is IPC_OTYPE_TASK_CONTROL.
        func typed<T>(_ pointer: UnsafeMutablePointer<natural_t>) -> UnsafeMutablePointer<T> { UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: T.self) }
        return isValid(port) && withUnsafeMutablePointer(to: &kind) { mach_port_kobject(mach_task_self_, port, typed($0), &address) } == KERN_SUCCESS && kind == 2
    }

    static func receiver() -> mach_port_t? {
        var port = mach_port_t(MACH_PORT_NULL)
        return mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS ? port : nil
    }

    // MARK: the registered slots

    /// launchd's port lies in the first one.
    static let slots = 3

    /// The caller gives each right back.
    static func registered() -> [mach_port_t]? {
        var list: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        guard mach_ports_lookup(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        let found = Array(UnsafeBufferPointer(start: list, count: Int(count)))
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(found.count * MemoryLayout<mach_port_t>.stride))
        guard found.count == slots else {
            found.forEach(giveBack)
            return nil
        }
        return found
    }

    /// The other two stay as they are.
    static func setThird(_ port: mach_port_t) -> Bool {
        guard let found = registered() else { return false }
        defer { found.forEach(giveBack) }
        // Emptied first, whatever lay there.
        for third in port == MACH_PORT_NULL ? [port] : [mach_port_t(MACH_PORT_NULL), port] {
            var list = [found[0], found[1], third]
            guard mach_ports_register(mach_task_self_, &list, mach_msg_type_number_t(slots)) == KERN_SUCCESS else { return false }
        }
        return true
    }
}

/// The two messages, byte by byte: the macros of mach/message.h are not seen by Swift.
enum MachMarkMessage {
    /// Far above every number of macOS's own calls (200 to about 3 million). Nobody else writes them down: the practice program is
    /// told them at its start.
    static let question: mach_msg_id_t = 0x5052_4D31, answer: mach_msg_id_t = question + 1
    static let head = 24, answerSize = 40
    /// More than both with their trailers. A larger message is destroyed by the kernel.
    static let room = 256
    /// `mach_msg_audit_trailer_t`: kind, size, number, the older mark of the sender (8), the token (32).
    static let trailer = 52, tokenAt = 20

    /// MACH_MSGH_BITS, and what the kernel makes of the rights on arrival.
    static func bits(_ remote: Int32, _ local: Int32 = 0) -> UInt32 { UInt32(remote) | UInt32(local) << 8 }
    static let asked = bits(MACH_MSG_TYPE_MOVE_SEND_ONCE, MACH_MSG_TYPE_MOVE_SEND)
    static let answered = MACH_MSGH_BITS_COMPLEX | bits(0, MACH_MSG_TYPE_MOVE_SEND_ONCE)

    enum Taken { case nothing, broken, whole }

    /// Never waits. After `whole` the rights in it are the caller's: used, or destroyed with the message.
    static func take(from port: mach_port_t, into buffer: UnsafeMutableRawBufferPointer) -> Taken {
        // MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT).
        let options = MACH_RCV_MSG | MACH_RCV_TIMEOUT | (3 << 24)
        memset(buffer.baseAddress!, 0, buffer.count)
        return switch mach_msg(header(buffer), options, 0, mach_msg_size_t(buffer.count), port, 0, mach_port_t(MACH_PORT_NULL)) {
        case MACH_MSG_SUCCESS: .whole
        case MACH_RCV_TIMED_OUT: .nothing
        default: .broken
        }
    }

    static func header(_ buffer: UnsafeMutableRawBufferPointer) -> UnsafeMutablePointer<mach_msg_header_t> {
        buffer.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self)
    }

    static func withRoom<T>(_ body: (UnsafeMutableRawBufferPointer) -> T) -> T {
        withUnsafeTemporaryAllocation(byteCount: room, alignment: 8, body)
    }

    private static func isHead(_ message: UnsafeRawBufferPointer, bits: UInt32, size: Int, id: mach_msg_id_t) -> Bool {
        guard message.count >= size else { return false }
        let head = message.load(as: mach_msg_header_t.self)
        return head.msgh_bits == bits && head.msgh_size == size && head.msgh_id == id
    }

    /// nil: anything but a bare question with one right to answer once, or without the kernel's word on who sent it.
    static func readQuestion(_ message: UnsafeRawBufferPointer) -> (token: Data, reply: mach_port_t)? {
        guard isHead(message, bits: asked, size: head, id: question), let token = token(message, after: head) else { return nil }
        let reply = message.load(as: mach_msg_header_t.self).msgh_remote_port
        return MachPorts.isValid(reply) ? (token, reply) : nil
    }

    /// The trailer says itself how long it is; the kernel gives a shorter one when it was not asked for the token.
    static func token(_ message: UnsafeRawBufferPointer, after size: Int) -> Data? {
        guard message.count >= size + trailer, message.load(fromByteOffset: size, as: UInt32.self) == 0,
              message.load(fromByteOffset: size + 4, as: UInt32.self) == trailer else { return nil }
        return Data(message[size + tokenAt..<size + trailer])
    }

    /// nil: anything but one right to send to a port, which is the caller's then.
    static func readAnswer(_ message: UnsafeRawBufferPointer) -> mach_port_t? {
        guard isHead(message, bits: answered, size: answerSize, id: answer), message.load(fromByteOffset: head, as: UInt32.self) == 1 else { return nil }
        let port = message.loadUnaligned(fromByteOffset: head + 4, as: mach_msg_port_descriptor_t.self)
        guard port.type == MACH_MSG_PORT_DESCRIPTOR, port.disposition == MACH_MSG_TYPE_MOVE_SEND, MachPorts.isValid(port.name) else { return nil }
        return port.name
    }

    /// Never waits. False: it did not go, and the rights it was to use up are given back.
    static func send(_ buffer: UnsafeMutableRawBufferPointer) -> Bool {
        let head = header(buffer)
        let rc = mach_msg(head, MACH_SEND_MSG | MACH_SEND_TIMEOUT, head.pointee.msgh_size, 0, mach_port_t(MACH_PORT_NULL), 0, mach_port_t(MACH_PORT_NULL))
        guard rc != MACH_MSG_SUCCESS else { return true }
        // A message that came back holds a right to answer once in this field, which mach_msg_destroy leaves alone.
        if head.pointee.msgh_bits >> 8 & 0x1f == UInt32(MACH_MSG_TYPE_MOVE_SEND_ONCE) { MachPorts.giveBack(head.pointee.msgh_local_port) }
        mach_msg_destroy(head)
        return false
    }
}

/// The tool's side: one service port, at which the clean-up process asks.
package final class MachServicePorts: MarkServicePorts {
    private var service = mach_port_t(MACH_PORT_NULL)
    /// The right to answer the question taken last, once.
    private(set) var reply = mach_port_t(MACH_PORT_NULL)

    package init() {}
    deinit { drop(service) }

    package func make() -> UInt32 {
        guard service == MACH_PORT_NULL, let port = MachPorts.receiver() else { return 0 }
        guard mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            mach_port_destruct(mach_task_self_, port, 0, 0)
            return 0
        }
        service = port
        return port
    }

    /// The service port or none: no other port ever lies there.
    package func setSlot(_ port: UInt32) -> Bool {
        guard port == MACH_PORT_NULL || port == service else { return false }
        return MachPorts.setThird(port)
    }

    /// Empty for a message that is no question: it was destroyed, and equals nobody's token.
    package func question() -> Data? {
        guard service != MACH_PORT_NULL else { return nil }
        return MachMarkMessage.withRoom { buffer in
            switch MachMarkMessage.take(from: service, into: buffer) {
            case .nothing: return nil
            case .broken: return Data()
            case .whole: break
            }
            guard let question = MachMarkMessage.readQuestion(UnsafeRawBufferPointer(buffer)) else {
                mach_msg_destroy(MachMarkMessage.header(buffer))
                return Data()
            }
            MachPorts.giveBack(reply)
            reply = question.reply
            return question.token
        }
    }

    package func answer(_ port: UInt32) -> Bool {
        guard MachPorts.isValid(reply), MachPorts.isValid(port), port != service else { return false }
        let to = reply
        reply = mach_port_t(MACH_PORT_NULL)
        guard !MachPorts.isDead(to) else {
            MachPorts.giveBack(to)
            return false
        }
        return MachMarkMessage.withRoom { buffer in
            memset(buffer.baseAddress!, 0, buffer.count)
            var head = mach_msg_header_t()
            head.msgh_bits = MACH_MSGH_BITS_COMPLEX | MachMarkMessage.bits(MACH_MSG_TYPE_MOVE_SEND_ONCE)
            (head.msgh_size, head.msgh_remote_port, head.msgh_id) = (mach_msg_size_t(MachMarkMessage.answerSize), to, MachMarkMessage.answer)
            buffer.storeBytes(of: head, as: mach_msg_header_t.self)
            buffer.storeBytes(of: 1, toByteOffset: MachMarkMessage.head, as: UInt32.self)
            var control = mach_msg_port_descriptor_t()
            // A copy: ours stays, for the calls of this process.
            (control.name, control.disposition) = (port, mach_msg_type_name_t(MACH_MSG_TYPE_COPY_SEND))
            control.type = mach_msg_descriptor_type_t(MACH_MSG_PORT_DESCRIPTOR)
            buffer.storeBytes(of: control, toByteOffset: MachMarkMessage.head + 4, as: mach_msg_port_descriptor_t.self)
            return MachMarkMessage.send(buffer)
        }
    }

    /// With all questions that still lie in it: their askers are told by the kernel that no answer comes.
    package func drop(_ port: UInt32) {
        guard MachPorts.isValid(port), port == service else { return }
        MachPorts.giveBack(reply)
        mach_port_destruct(mach_task_self_, service, -1, 0)
        (service, reply) = (mach_port_t(MACH_PORT_NULL), mach_port_t(MACH_PORT_NULL))
    }
}

/// The clean-up process's side.
package final class MachAskedPorts: MarkAskedPorts {
    /// The port the answer comes to. Only the one asked can send there, and only once.
    private var reply = mach_port_t(MACH_PORT_NULL)

    package init() {}
    deinit { if reply != MACH_PORT_NULL { mach_port_destruct(mach_task_self_, reply, 0, 0) } }

    package func ask() -> Bool {
        guard reply == MACH_PORT_NULL, let slots = MachPorts.registered() else { return false }
        defer { slots.forEach(MachPorts.giveBack) }
        let service = slots[2]
        // Emptied, so that nobody this process may start finds it. launchd is never asked.
        guard MachPorts.isValid(service), service != slots[0], MachPorts.setThird(mach_port_t(MACH_PORT_NULL)), let port = MachPorts.receiver() else { return false }
        reply = port
        return MachMarkMessage.withRoom { buffer in
            memset(buffer.baseAddress!, 0, buffer.count)
            var head = mach_msg_header_t()
            head.msgh_bits = MachMarkMessage.bits(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE)
            (head.msgh_size, head.msgh_remote_port, head.msgh_local_port) = (mach_msg_size_t(MachMarkMessage.head), service, port)
            head.msgh_id = MachMarkMessage.question
            buffer.storeBytes(of: head, as: mach_msg_header_t.self)
            return MachMarkMessage.send(buffer)
        }
    }

    /// 0 also for a message that is no answer, such as the kernel's word that none will come. It was destroyed.
    package func answer() -> UInt32? {
        guard reply != MACH_PORT_NULL else { return nil }
        return MachMarkMessage.withRoom { buffer in
            switch MachMarkMessage.take(from: reply, into: buffer) {
            case .nothing: return nil
            case .broken: return 0
            case .whole: break
            }
            if let port = MachMarkMessage.readAnswer(UnsafeRawBufferPointer(buffer)) { return port }
            mach_msg_destroy(MachMarkMessage.header(buffer))
            return 0
        }
    }

    package func identity(of port: UInt32) -> MarkIdentity? {
        guard MachPorts.isControl(port), let found = MachCalls().identity(port) else { return nil }
        return MarkIdentity(pid: found.pid, version: found.version)
    }

    package func giveBack(_ port: UInt32) { MachPorts.giveBack(port) }
}

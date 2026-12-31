import Foundation
import ProcessMemoryRestore

// #3433: the port at which the kernel tells the clean-up process of a breakpoint, and the two messages of that talk.
//
// Everybody who can ask the target for its handlers has a right to send here, the target first of all. So a message counts only
// when the kernel itself has sent it; every other one is destroyed with all it carries.

/// One breakpoint. Whoever has it owns the three rights in it.
package struct MachTrapMessage {
    let thread: mach_port_t, task: mach_port_t
    /// To answer once. Given back without an answer, macOS goes on as if nobody had handled it.
    let reply: mach_port_t
    let code: Int64, at: UInt64
    /// EXC_ARM_BREAKPOINT: `at` is where the thread stands. With any other code it is something else, such as a watched address.
    var isAtPlace: Bool { code == 1 && at != 0 }

    func giveBack() { for port in [thread, task, reply] { MachPorts.giveBack(port) } }
}

package final class MachTrapPort {
    package enum Next { case nothing, broken, trap(MachTrapMessage) }

    let port: mach_port_t
    /// What a kqueue can wait for: a set, with this one port in it.
    let set: mach_port_t

    package init?() {
        guard let port = MachPorts.receiver() else { return nil }
        var set = mach_port_t(MACH_PORT_NULL)
        var limits = mach_port_limits(mpl_qlimit: mach_port_msgcount_t(MACH_PORT_QLIMIT_LARGE))
        let isLarge = withUnsafeMutablePointer(to: &limits) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) { mach_port_set_attributes(mach_task_self_, port, MACH_PORT_LIMITS_INFO, $0, 1) }
        } == KERN_SUCCESS
        guard isLarge, mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS,
              mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_PORT_SET, &set) == KERN_SUCCESS else {
            mach_port_destruct(mach_task_self_, port, 0, 0)
            return nil
        }
        (self.port, self.set) = (port, set)
        guard mach_port_move_member(mach_task_self_, port, set) == KERN_SUCCESS else { return nil }
    }

    /// Messages that still lie in it go back unanswered.
    deinit {
        mach_port_mod_refs(mach_task_self_, set, MACH_PORT_RIGHT_PORT_SET, -1)
        mach_port_destruct(mach_task_self_, port, -1, 0)
    }

    /// EXCEPTION_DEFAULT with MACH_EXCEPTION_CODES: who and where, and no registers of the thread.
    package var handler: MarkHandler {
        MarkHandler(port: port, kinds: MachMarkTarget.kinds, behaviour: Int32(bitPattern: 0x8000_0001), flavour: ARM_THREAD_STATE64)
    }

    /// Never waits.
    package func next() -> Next {
        MachMarkMessage.withRoom { buffer in
            switch MachMarkMessage.take(from: port, into: buffer) {
            case .nothing: return .nothing
            case .broken: return .broken
            case .whole: break
            }
            if let trap = MachMarkMessage.readTrap(UnsafeRawBufferPointer(buffer)) { return .trap(trap) }
            mach_msg_destroy(MachMarkMessage.header(buffer))
            return .broken
        }
    }
}

/// mach_exc.defs, `mach_exception_raise` and its reply, as captured on macOS 27.3.1.
extension MachMarkMessage {
    static let raise: mach_msg_id_t = 2405, raiseSize = 84, raiseAnswerSize = 36
    static let raised = MACH_MSGH_BITS_COMPLEX | bits(MACH_MSG_TYPE_MOVE_SEND_ONCE, MACH_MSG_TYPE_MOVE_SEND)
    /// NDR_record: little endian, ASCII, IEEE.
    private static let numbers: UInt64 = 1 << 32

    /// nil: anything but a breakpoint, told by the kernel, whose token is all zeros. No program's is: the pid is in it.
    static func readTrap(_ message: UnsafeRawBufferPointer) -> MachTrapMessage? {
        guard isHead(message, bits: raised, size: raiseSize, id: raise), token(message, after: raiseSize) == Data(count: 32),
              message.load(fromByteOffset: head, as: UInt32.self) == 2, message.load(fromByteOffset: 60, as: Int32.self) == EXC_BREAKPOINT,
              message.load(fromByteOffset: 64, as: UInt32.self) == 2 else { return nil }
        let ports = [28, 40].map { message.loadUnaligned(fromByteOffset: $0, as: mach_msg_port_descriptor_t.self) }
        let reply = message.load(as: mach_msg_header_t.self).msgh_remote_port
        guard let thread = ports.first, let task = ports.last, MachPorts.isValid(reply),
              ports.allSatisfy({ $0.type == MACH_MSG_PORT_DESCRIPTOR && $0.disposition == MACH_MSG_TYPE_MOVE_SEND && MachPorts.isValid($0.name) }) else { return nil }
        return MachTrapMessage(thread: thread.name, task: task.name, reply: reply, code: message.loadUnaligned(fromByteOffset: 68, as: Int64.self),
                               at: message.loadUnaligned(fromByteOffset: 76, as: UInt64.self))
    }

    /// Uses the right up, whatever comes of it. False: nobody waits for this answer any more.
    static func answerTrap(_ reply: mach_port_t, _ answer: MarkAnswer) -> Bool {
        guard !MachPorts.isDead(reply) else {
            MachPorts.giveBack(reply)
            return false
        }
        return withRoom { buffer in
            memset(buffer.baseAddress!, 0, buffer.count)
            var head = mach_msg_header_t()
            head.msgh_bits = bits(MACH_MSG_TYPE_MOVE_SEND_ONCE)
            (head.msgh_size, head.msgh_remote_port, head.msgh_id) = (mach_msg_size_t(raiseAnswerSize), reply, raise + 100)
            buffer.storeBytes(of: head, as: mach_msg_header_t.self)
            buffer.storeBytes(of: numbers, toByteOffset: 24, as: UInt64.self)
            buffer.storeBytes(of: answer == .goOn ? KERN_SUCCESS : KERN_FAILURE, toByteOffset: 32, as: kern_return_t.self)
            return send(buffer)
        }
    }
}

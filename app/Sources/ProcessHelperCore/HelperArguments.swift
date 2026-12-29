import Darwin
import Foundation
import ProtectedPrograms

/// #3199: the arguments of one program, never more than `ps` shows of it (see `frame`). They can hold passwords: nothing here
/// keeps or logs them.
package enum HelperArguments {
    /// `facts`: of this very start of the program, so read by the audit token with the ref's pid version. `block` hands over
    /// what the kernel gave for a pid; it is not asked for a protected program.
    package static func answer(_ ref: ProcessRef, _ facts: ProgramFacts, ours: Int32, look: (_ pid: Int32) -> ProcessRef.Look,
                               block: (_ pid: Int32, _ use: (UnsafeRawBufferPointer) -> Data?) -> Data?) -> (HelperResult, Data?) {
        guard mayShow(facts) else { return (.protectedProgram, nil) }
        return ref.read(ours: ours, look) { block(ref.pid) { frame(of: $0) } }
    }

    /// Not for the lists of password, authenticator, wallet, security and management programs. A signature that cannot be read
    /// is no reason alone (sec-1): it is that of every program updated while it runs, and `ps` shows its arguments anyway.
    static func mayShow(_ facts: ProgramFacts) -> Bool {
        var facts = facts
        facts.session = .none   // a session is judged before the lists and would hide them
        guard case .never(.listed(let group)) = ProgramVerdict.of(facts) else { return true }
        switch group {
        case .passwords, .authenticator, .wallet, .security: return false
        case .prosper, .system, .agentMaker, .phone: return true
        }
    }

    /// KERN_PROCARGS2: the count of arguments (4 bytes), the program's path and its 0, zeros up to a multiple of 8 counted
    /// from the path's start, the arguments with a 0 after each, then the environment. Exactly `count` are copied and nothing
    /// behind them is looked at. A first argument may be empty, so the zeros are not simply skipped, or one variable would be
    /// taken for the last argument.
    /// shortcut: a program that wrote one long title over its arguments leaves fewer than `count`, and variables follow in
    /// their place, as in `ps`, which counts the same way (sec-1, tried); the kernel does not say where the arguments end.
    /// nil: this is not such a block.
    static func frame(of block: UnsafeRawBufferPointer, _ limits: HelperLimits = HelperCall.Name.processArguments.limits) -> Data? {
        let head = 4
        guard block.count > head else { return nil }
        let count = block.loadUnaligned(as: Int32.self)
        guard count >= 0, let pathEnd = block[head...].firstIndex(of: 0) else { return nil }
        var frame = HelperFrame.Writer(limits)
        var at = head + (pathEnd - head + 1 + 7) / 8 * 8
        var seen: Int32 = 0
        while seen < count {
            guard at < block.count else { frame.cut(); break }
            let end = block[at...].firstIndex(of: 0)
            guard frame.add(UnsafeRawBufferPointer(rebasing: block[at..<(end ?? block.count)])) else { break }
            guard let end else { frame.cut(); break }
            seen += 1
            at = end + 1
        }
        return frame.data
    }

    /// The kernel's block holds the environment too. Its memory is wiped before it is given back.
    package static func live(_ pid: Int32, _ use: (UnsafeRawBufferPointer) -> Data?) -> Data? {
        var most: Int32 = 0, size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.argmax", &most, &size, nil, 0) == 0, most > 0, most <= 1 << 24 else { return nil }
        let room = Int(most), buffer = UnsafeMutableRawPointer.allocate(byteCount: room, alignment: 8)
        defer {
            memset_s(buffer, room, 0, room)
            buffer.deallocate()
        }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        size = room
        guard sysctl(&mib, UInt32(mib.count), buffer, &size, nil, 0) == 0, size > 0, size <= room else { return nil }
        return use(UnsafeRawBufferPointer(start: buffer, count: size))
    }
}

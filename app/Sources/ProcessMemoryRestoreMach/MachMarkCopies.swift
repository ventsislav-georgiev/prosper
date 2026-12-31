import Foundation

/// #3433: what macOS lists of a program without a right to it (as `ps` shows it): which one it is, from whom it comes, and
/// whether it is still what it was started as. Nothing of its memory.
struct MachProgram: Equatable {
    var pid: pid_t
    /// Numbers no other program gets while this Mac runs; a later one is higher. `parent` stays when that one has ended.
    var program: UInt64, parent: UInt64
    /// Since it was made: a copy (fork) starts without this mark, also one of a program that has it.
    var hasExeced: Bool
    /// The mark that the linker gave its program file, and where that lies.
    var build: [UInt8], path: String

    func hasFile(of other: MachProgram) -> Bool { build == other.build && path == other.path }

    /// nil: there is none, or macOS does not say.
    static func about(_ pid: pid_t) -> MachProgram? {
        guard pid > 0, let first = numbers(pid) else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        // The same one at the end as at the start.
        guard let last = numbers(pid), last == first else { return nil }
        return MachProgram(pid: pid, program: first.program, parent: first.parent, hasExeced: info.pbi_flags & UInt32(PROC_FLAG_EXEC) != 0,
                           build: first.build, path: String(decoding: path.prefix(max(0, Int(length))), as: UTF8.self))
    }

    private struct Numbers: Equatable { var build: [UInt8], program: UInt64, parent: UInt64, start: UInt32 }

    /// PROC_PIDUNIQIDENTIFIERINFO, 17, 56 bytes, in no header of the SDK (StagePeer.systemStarter names the source): 16 of the
    /// program file, its own number, its parent's, and at 32 the version that each exec raises.
    private static func numbers(_ pid: pid_t) -> Numbers? {
        var info = [UInt8](repeating: 0, count: 128)
        guard proc_pidinfo(pid, 17, 0, &info, Int32(info.count)) == 56 else { return nil }
        return info.withUnsafeBytes {
            Numbers(build: Array($0.prefix(16)), program: $0.load(fromByteOffset: 16, as: UInt64.self), parent: $0.load(fromByteOffset: 24, as: UInt64.self),
                    start: $0.load(fromByteOffset: 32, as: UInt32.self))
        }
    }

    /// Those of this person. nil: macOS gave no whole list.
    static func all() -> [MachProgram]? {
        var pids = [pid_t](repeating: 0, count: 16_384)
        let room = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, room)
        guard size > 0, size < room else { return nil }
        return pids.prefix(Int(size) / MemoryLayout<pid_t>.stride).compactMap(about)
    }

    /// Does a copy of `target`, or a copy of a copy, live that has not become another program?
    static func hasCopies(of target: MachProgram, among all: [MachProgram], besides repaired: Set<UInt64>) -> Bool {
        let known = Dictionary(all.map { ($0.program, $0) }, uniquingKeysWith: { first, _ in first })
        return all.contains { one in
            guard one.program > target.program, !one.hasExeced, one.hasFile(of: target), !repaired.contains(one.program) else { return false }
            var child = one
            while child.parent != target.program {
                // The one between has ended, so it cannot be told: then it counts.
                guard let parent = known[child.parent], parent.program < child.program else { return true }
                // Of another start of the same program file.
                if parent.hasExeced || parent.program < target.program { return false }
                child = parent
            }
            return true
        }
    }
}

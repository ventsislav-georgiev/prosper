import Darwin
import Foundation
import ProcessHelperCore
import ProtectedPrograms

/// #3200: the calls themselves. Each asks the kernel and changes nothing; none reads what a program has in its memory.
///
/// An entry is one of the kernel's own records, as the app's readers take them, without the zeros at its end (a path fills a
/// field of 1,024 bytes): the app copies it into an empty record. What stands before the record has a fixed length.
///
///     processNumbers    ref (pid 4, pid version 4, unique id 8), usage (36, see below), proc_taskinfo
///     processDetails    kinfo_proc (648), proc_vnodepathinfo
///     processArguments  one argument
///     openFiles         proc_fdinfo (8), the record of its kind, or nothing when macOS tells no more, and for a socket
///     sockets           proc_fdinfo (8), socket_fdinfo
///     threads           thread number (8), proc_threadinfo
///     memoryMap         proc_regionwithpathinfo
///     whoHasFile        ref (16)
///     threadOwners      ref (16), start (seconds 8, microseconds 8), then the number of each thread (8)
///     connections       the records of one TCP connection, whole, as net.inet.tcp.pcblist_n has them
///
/// #3299: usage, from byte 16 on. 4 bytes: 0 not read (then all behind it are 0), 1 read, 2 read and with energy. Then 8 each:
/// memory footprint, bytes read from disk, bytes written to it, energy in nJ (0 with 1: this Mac does not count it). So
/// proc_taskinfo stands at 52.
enum ProcessHelperReads {
    typealias Writer = HelperFrame.Writer
    /// 0, or the errno of what failed.
    typealias Work = (_ pid: Int32, _ frame: inout Writer) -> Int32

    static func read(_ call: HelperCall, ours: Int32 = getpid(), person: uid_t) -> HelperReading {
        switch call {
        case .processNumbers: all(call.name) { numbers(ours, &$0) }
        case .processDetails(let ref): of(ref, ours, call.name, details)
        case .processArguments(let ref): arguments(ref, ours, person)
        case .openFiles(let ref): of(ref, ours, call.name, openFiles)
        case .sockets(let ref): of(ref, ours, call.name, sockets)
        case .threads(let ref): of(ref, ours, call.name, threads)
        case .memoryMap(let ref, let filesOnly): of(ref, ours, call.name) { memoryMap($0, filesOnly, &$1) }
        case .whoHasFile(let device, let inode): all(call.name) { whoHasFile(device, inode, ours, &$0) }
        case .connections: all(call.name, connections)
        case .threadOwners: all(call.name) { threadOwners(ours, &$0) }
        case .diskTrace, .endDiskTrace: HelperReading(result: .unknownCall)        // the server's: they are no reading of one moment
        }
    }

    /// About one program: dropped when the pid is another's afterwards.
    private static func of(_ ref: ProcessRef, _ ours: Int32, _ name: HelperCall.Name, _ work: Work) -> HelperReading {
        var why: Int32 = 0
        let (result, data) = ref.read(ours: ours, ProcessRef.live) { () -> Data? in
            var frame = Writer(name.limits)
            why = work(ref.pid, &frame)
            return why == 0 ? frame.data : nil
        }
        return HelperReading(result: result, data: data, errno: result == .unreadable ? why : 0)
    }

    private static func all(_ name: HelperCall.Name, _ work: (inout Writer) -> Int32) -> HelperReading {
        var frame = Writer(name.limits)
        let why = work(&frame)
        return why == 0 ? HelperReading(result: .done, data: frame.data) : HelperReading(result: .unreadable, errno: why)
    }

    // MARK: all programs

    /// Every program but pid 0, pid 1 and this one, which no ref may name. One that ends meanwhile, or tells nothing, is left out.
    private static func each(_ ours: Int32, _ use: (ProcessRef) -> Bool) -> Int32 {
        guard let pids = list(pid_t(0), { proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0, $1) }) else { return failure() }
        for pid in pids {
            guard case .found(let ref) = ProcessRef.live(pid) else { continue }
            guard use(ref) else { break }
        }
        return 0
    }

    static func numbers(_ ours: Int32, _ frame: inout Writer, _ askUsage: AskUsage = liveUsage) -> Int32 {
        each(ours) { ref in
            let numbers = ref.read(ours: ours, ProcessRef.live) {
                let usage = usage(ref.pid, askUsage)
                return ask(ref.pid, PROC_PIDTASKINFO, 0, proc_taskinfo()).map { (usage, $0) }
            }.1
            guard let (usage, task) = numbers else { return true }
            return add(bytes(ref) + usage, task, &frame)
        }
    }

    /// proc_pid_rusage: 0, or its errno.
    typealias AskUsage = (_ pid: Int32, _ version: Int32, _ info: inout rusage_info_v6) -> Int32

    /// Version 6, or version 4 from a kernel that does not know 6, as the app's ProcessTable asks. Version 4 has no energy.
    static func usage(_ pid: Int32, countsEnergy: Bool = countsEnergy, _ ask: AskUsage = liveUsage) -> [UInt8] {
        var info = rusage_info_v6(), version = RUSAGE_INFO_V6
        var why = ask(pid, version, &info)
        if why == EINVAL {
            version = RUSAGE_INFO_V4
            why = ask(pid, version, &info)
        }
        guard why == 0 else { return [UInt8](repeating: 0, count: 36) }
        let hasEnergy = version == RUSAGE_INFO_V6 && countsEnergy
        let numbers = [info.ri_phys_footprint, info.ri_diskio_bytesread, info.ri_diskio_byteswritten, hasEnergy ? info.ri_energy_nj : 0]
        return bytes(UInt32(hasEnergy ? 2 : 1)) + numbers.flatMap { bytes($0) }
    }

    /// The kernel fills the whole record where the pointer points. Version 6 begins as version 4 does and is the larger one.
    static func liveUsage(_ pid: Int32, _ version: Int32, _ info: inout rusage_info_v6) -> Int32 {
        errno = 0
        let answer = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, version, $0) }
        }
        return answer == 0 ? 0 : failure()
    }

    /// Apple silicon, and no virtual Mac: there the kernel gives 0. As the app's ProcessTable decides it.
    static let countsEnergy: Bool = {
        func number(_ name: String) -> Int32? {
            var value: Int32 = 0, size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
        }
        return number("hw.optional.arm64") == 1 && number("kern.hv_vmm_present") == 0
    }()

    /// By what is open; a file that is only mapped is not found.
    private static func whoHasFile(_ device: Int32, _ inode: UInt64, _ ours: Int32, _ frame: inout Writer) -> Int32 {
        each(ours) { ref in
            let has = ref.read(ours: ours, ProcessRef.live) {
                files(ref.pid)?.contains { file in
                    guard file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE),
                          let node = askFile(ref.pid, file, PROC_PIDFDVNODEINFO, vnode_fdinfo()) else { return false }
                    return node.pvi.vi_stat.vst_dev == UInt32(bitPattern: device) && node.pvi.vi_stat.vst_ino == inode
                }
            }.1
            return has == true ? bytes(ref).withUnsafeBytes { frame.add($0) } : true
        }
    }

    /// #3676: of a thread only its number. The start is how the app names a program.
    static func threadOwners(_ ours: Int32, _ frame: inout Writer, _ threads: (_ pid: Int32) -> [UInt64]? = threadNumbers) -> Int32 {
        each(ours) { ref in
            let entry = ref.read(ours: ours, ProcessRef.live) { () -> [UInt8]? in
                guard let info = ask(ref.pid, PROC_PIDTBSDINFO, 0, proc_bsdinfo()), let numbers = threads(ref.pid) else { return nil }
                return bytes(ref) + bytes(info.pbi_start_tvsec) + bytes(info.pbi_start_tvusec) + numbers.flatMap { bytes($0) }
            }.1
            return entry.map { $0.withUnsafeBytes { frame.add($0) } } ?? true
        }
    }

    static func connections(_ frame: inout Writer) -> Int32 {
        // The list grows between asking for the size and reading; then the kernel says ENOMEM.
        for _ in 0..<4 {
            var size = 0
            guard sysctlbyname("net.inet.tcp.pcblist_n", nil, &size, nil, 0) == 0 else { return failure() }
            guard size >= 0, size < 1 << 28 else { return EOVERFLOW }
            var block = [UInt8](repeating: 0, count: size + 1 << 16)
            size = block.count
            guard sysctlbyname("net.inet.tcp.pcblist_n", &block, &size, nil, 0) == 0 else {
                if errno == ENOMEM { continue }
                return failure()
            }
            return block.withUnsafeBytes { split(UnsafeRawBufferPointer(rebasing: $0.prefix(size)), &frame) }
        }
        return ENOMEM
    }

    /// A head, then for each connection several records, the one of kind 16 (XSO_INPCB) first, then an end as long as the head.
    /// Each begins with its length and its kind, 4 bytes each, and the next one stands at a multiple of 8. As Apple's netstat
    /// reads it; not in the SDK. What does not fit this is EIO, so a changed list is not passed on.
    static func split(_ block: UnsafeRawBufferPointer, _ frame: inout Writer) -> Int32 {
        func number(_ at: Int) -> Int { Int(block.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
        guard block.count >= 8 else { return EIO }
        let head = number(0)
        var at = (head + 7) / 8 * 8, start = at
        guard head >= 8 else { return EIO }
        while at <= block.count - 8 {
            let length = number(at), isEnd = length == head
            guard length >= 8, length <= block.count - at, at > start || isEnd || number(at + 4) == 16 else { return EIO }
            if at > start, isEnd || number(at + 4) == 16 {
                guard frame.add(UnsafeRawBufferPointer(rebasing: block[start..<at])) else { return 0 }
                start = at
            }
            if isEnd { return 0 }
            at += (length + 7) / 8 * 8
        }
        return EIO
    }

    // MARK: one program

    private static func details(_ pid: Int32, _ frame: inout Writer) -> Int32 {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else { return failure() }
        // For a pid without a program the kernel answers with nothing and no error.
        guard size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid else { return ESRCH }
        guard let folders = ask(pid, PROC_PIDVNODEPATHINFO, 0, proc_vnodepathinfo()) else { return failure() }
        _ = add(bytes(info), folders, &frame)
        return 0
    }

    /// Never more than `ps` shows: HelperArguments takes the environment off and holds back those of protected programs.
    private static func arguments(_ ref: ProcessRef, _ ours: Int32, _ person: uid_t) -> HelperReading {
        let before = ref.check(ours: ours, ProcessRef.live)
        guard before == .done else { return HelperReading(result: before) }
        let token: Data
        switch Self.token(ref) {
        case .success(let read): token = read
        case .failure(let error): return HelperReading(result: .unreadable, errno: error.code.rawValue)
        }
        var why: Int32 = 0
        let (result, data) = HelperArguments.answer(ref, facts(token, person, session: .none), ours: ours, look: ProcessRef.live) { pid, use in
            errno = 0
            let data = HelperArguments.live(pid, use)
            if data == nil { why = failure() }
            return data
        }
        return HelperReading(result: result, data: data, errno: result == .unreadable ? why : 0)
    }

    /// The audit token of this very start of the program; ESRCH when it ended or the pid is another's by now. A name port tells
    /// who a program is and gives no hold on it. macOS says KERN_FAILURE for a refusal and for an ended program alike, so a
    /// program that is still there was refused: EPERM.
    static func token(_ ref: ProcessRef) -> Result<Data, POSIXError> {
        var port = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, ref.pid, &port) == KERN_SUCCESS else {
            return .failure(POSIXError(ProcessRef.live(ref.pid) == .found(ref) ? .EPERM : .ESRCH))
        }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let answer = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        // The sixth and the eighth number: audit_token_to_pid and audit_token_to_pidversion.
        guard answer == KERN_SUCCESS, token.val.5 == UInt32(bitPattern: ref.pid),
              token.val.7 == UInt32(bitPattern: ref.pidVersion) else { return .failure(POSIXError(.ESRCH)) }
        return .success(withUnsafeBytes(of: token) { Data($0) })
    }

    /// The signature only: parts and installed copies never change what HelperArguments.mayShow says, and root should not walk
    /// through a folder of the program's choice.
    static func reader(_ person: uid_t) -> ProgramReader {
        ProgramReader(ourTeam: "V5XV3994L8", person: person, limit: 3, looksFurther: false, installed: { _ in [] })
    }

    /// Waits for ProgramReader, which ends by its limit: shorter than the 5 s after which the app drops an answer. A signature
    /// that takes longer is an unreadable one, and that holds no argument back.
    /// - Parameter session: HelperArguments asks for none. Who acts looks it up.
    static func facts(_ token: Data, _ person: uid_t, session: ProgramFacts.Session) -> ProgramFacts {
        let reader = reader(person)
        return waited { await reader.facts(running: token, session: session) }
    }

    private final class Answer<Value>: @unchecked Sendable { var value: Value? }   // written before `signal`, read after `wait`

    /// For a thread of the helper's own, never one of Swift's.
    static func waited<Value: Sendable>(_ work: @escaping @Sendable () async -> Value) -> Value {
        let answer = Answer<Value>(), ready = DispatchSemaphore(value: 0)
        Task.detached {
            answer.value = await work()
            ready.signal()
        }
        ready.wait()
        return answer.value!
    }

    private static func openFiles(_ pid: Int32, _ frame: inout Writer) -> Int32 {
        guard let files = files(pid) else { return failure() }
        for file in files {
            let more: [UInt8]?
            switch Int32(truncatingIfNeeded: file.proc_fdtype) {
            case PROX_FDTYPE_VNODE: more = record(pid, file, PROC_PIDFDVNODEPATHINFO, vnode_fdinfowithpath())
            case PROX_FDTYPE_PIPE: more = record(pid, file, PROC_PIDFDPIPEINFO, pipe_fdinfo())
            case PROX_FDTYPE_PSHM: more = record(pid, file, PROC_PIDFDPSHMINFO, pshm_fdinfo())
            case PROX_FDTYPE_PSEM: more = record(pid, file, PROC_PIDFDPSEMINFO, psem_fdinfo())
            case PROX_FDTYPE_KQUEUE: more = record(pid, file, PROC_PIDFDKQUEUEINFO, kqueue_fdinfo())
            default: more = []
            }
            guard let more else { continue }
            guard (bytes(file) + more).withUnsafeBytes({ frame.add($0) }) else { break }
        }
        return 0
    }

    /// nil: it was closed meanwhile. Nothing: it is open, and macOS tells no more of it.
    private static func record<Info>(_ pid: Int32, _ file: proc_fdinfo, _ flavor: Int32, _ empty: Info) -> [UInt8]? {
        if let info = askFile(pid, file, flavor, empty) { return short(info) }
        return errno == EBADF || errno == ESRCH ? nil : []
    }

    private static func sockets(_ pid: Int32, _ frame: inout Writer) -> Int32 {
        guard let files = files(pid) else { return failure() }
        for file in files where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            guard let info = askFile(pid, file, PROC_PIDFDSOCKETINFO, socket_fdinfo()) else { continue }
            guard add(bytes(file), info, &frame) else { break }
        }
        return 0
    }

    /// PROC_PIDLISTTHREADIDS, 28, of xnu's bsd/sys/proc_info_private.h, as the app's ProcessThreads asks it.
    static func threadNumbers(_ pid: Int32) -> [UInt64]? { list(UInt64(0)) { proc_pidinfo(pid, 28, 0, $0, $1) } }

    private static func threads(_ pid: Int32, _ frame: inout Writer) -> Int32 {
        guard let numbers = threadNumbers(pid) else { return failure() }
        for number in numbers {
            guard let info = ask(pid, PROC_PIDTHREADID64INFO, number, proc_threadinfo()) else { continue }   // it ended
            guard add(bytes(number), info, &frame) else { break }
        }
        return 0
    }

    /// PROC_PIDREGIONPATHINFO2, 22, of the same header passes over all without a file, as in the app's MemoryMap.
    private static func memoryMap(_ pid: Int32, _ filesOnly: Bool, _ frame: inout Writer) -> Int32 {
        var at: UInt64 = 0, isFirst = true
        while true {
            guard let region = ask(pid, filesOnly ? 22 : PROC_PIDREGIONPATHINFO, at, proc_regionwithpathinfo()) else {
                let why = failure()
                if why == EINVAL { return 0 }   // after the last one
                if isFirst { return why }
                frame.cut()
                return 0
            }
            isFirst = false
            let (end, isOver) = region.prp_prinfo.pri_address.addingReportingOverflow(region.prp_prinfo.pri_size)
            guard !isOver, end > at else { frame.cut(); return 0 }
            guard add([], region, &frame) else { return 0 }
            at = end
        }
    }

    // MARK: the kernel

    private static func files(_ pid: Int32) -> [proc_fdinfo]? { list(proc_fdinfo()) { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0, $1) } }

    /// nil: `errno` says why.
    private static func ask<Info>(_ pid: Int32, _ flavor: Int32, _ which: UInt64, _ empty: Info) -> Info? {
        var info = empty
        let size = Int32(MemoryLayout<Info>.size)
        errno = 0
        let filled = withUnsafeMutableBytes(of: &info) { proc_pidinfo(pid, flavor, which, $0.baseAddress, size) }
        return filled == size ? info : nil
    }

    private static func askFile<Info>(_ pid: Int32, _ file: proc_fdinfo, _ flavor: Int32, _ empty: Info) -> Info? {
        var info = empty
        let size = Int32(MemoryLayout<Info>.size)
        errno = 0
        let filled = withUnsafeMutableBytes(of: &info) { proc_pidfdinfo(pid, file.proc_fd, flavor, $0.baseAddress, size) }
        return filled == size ? info : nil
    }

    /// The kernel fills as much as there is room for, so a full buffer is asked again with a larger one. nil: `errno` says why.
    private static func list<Item>(_ empty: Item, _ ask: (UnsafeMutableRawPointer?, Int32) -> Int32) -> [Item]? {
        var room = 1_024
        while room <= 1 << 20 {
            var items = [Item](repeating: empty, count: room)
            errno = 0
            let filled = items.withUnsafeMutableBytes { Int(ask($0.baseAddress, Int32($0.count))) }
            guard filled > 0 || filled == 0 && errno == 0 else { return nil }   // no item and no answer are both 0
            if filled < room * MemoryLayout<Item>.stride { return Array(items.prefix(filled / MemoryLayout<Item>.stride)) }
            room *= 4
        }
        errno = EOVERFLOW
        return nil
    }

    /// Never 0: a short answer sets no errno.
    private static func failure() -> Int32 { errno == 0 ? EIO : errno }

    // MARK: entries

    private static func add<Info>(_ head: [UInt8], _ info: Info, _ frame: inout Writer) -> Bool {
        (head + short(info)).withUnsafeBytes { frame.add($0) }
    }

    private static func bytes(_ ref: ProcessRef) -> [UInt8] { bytes(ref.pid) + bytes(ref.pidVersion) + bytes(ref.uniqueID) }
    private static func bytes<Value>(_ value: Value) -> [UInt8] { withUnsafeBytes(of: value) { Array($0) } }

    /// Without the zeros at its end.
    private static func short<Info>(_ info: Info) -> [UInt8] {
        withUnsafeBytes(of: info) { raw in Array(raw.prefix((raw.lastIndex { $0 != 0 } ?? -1) + 1)) }
    }
}

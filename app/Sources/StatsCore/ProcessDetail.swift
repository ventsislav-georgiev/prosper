// #3122: one program by itself, for its own window: is it still there, its arguments, its working folder, and what macOS
// says of the signature on its file. Everything is asked by pid AND start time: a pid that belongs to another program by
// now answers `ended`. All of it may wait for a disk, so none is called on the main thread.

import Darwin
import Foundation
import Security

/// Why there is no value. Never shown as an empty field.
public enum ProcessDetailFault: Sendable, Equatable {
    case ended
    /// Another user's; macOS tells this only to the owner.
    case belongsTo(String)
    case refused
    /// #3302: a password, wallet or security program: its arguments are never shown.
    case protected
}

public enum ProcessDetailAnswer<Value: Sendable & Equatable>: Sendable, Equatable {
    /// `late`: asked, and not answered yet.
    case late, given(Value), not(ProcessDetailFault)
    public var value: Value? { if case .given(let value) = self { value } else { nil } }
}

public enum ProcessLook: Sendable, Equatable {
    /// `parent`: nil when it is gone, or its pid is somebody else's now.
    case there(ProcessRow, parent: ProcessRow?)
    case ended
    /// The kernel did not answer, which does not say that the program ended.
    case failed
}

/// What the kernel says of the running program.
public struct ProcessDetailFacts: Sendable, Equatable {
    public var signing: ProcessAnswer<ProcessSigning>
    public var isSandboxed: ProcessAnswer<Bool>
    public var responsible: ProcessAnswer<ProcessResponsible>
    public init(signing: ProcessAnswer<ProcessSigning> = .refused, isSandboxed: ProcessAnswer<Bool> = .refused,
                responsible: ProcessAnswer<ProcessResponsible> = .refused) {
        (self.signing, self.isSandboxed, self.responsible) = (signing, isSandboxed, responsible)
    }
}

/// #3237: the terminal that a program hangs on, its controlling one.
public enum ProcessTerminal: Sendable, Equatable {
    /// It has none: a fact, not a refusal.
    case none
    /// `name`: as `ps` shows it; nil: macOS has no name for it. `opener`: the parent of the program that the terminal was opened
    /// for, the leader of its login session; nil: that one has ended.
    case device(name: String?, opener: Int32?)

    /// nil: macOS does not tell. `leader`: getsid, 0 or less when there is none.
    static func read(_ pid: Int32, _ info: (Int32) -> Result<kinfo_proc, POSIXError> = ProcessDetailSource.kernelInfo,
                     leader: (Int32) -> Int32 = { getsid($0) }, name: (dev_t) -> String? = liveName) -> ProcessTerminal? {
        guard let own = try? info(pid).get() else { return nil }
        let device = own.kp_eproc.e_tdev
        guard device != -1 else { return ProcessTerminal.none }         // NODEV
        // The number of a leader that has ended can be another program now, on another terminal.
        let first = leader(pid), opened = first > 0 ? (try? info(first).get()) : nil
        return .device(name: name(device), opener: opened.flatMap { $0.kp_eproc.e_tdev == device ? $0.kp_eproc.e_ppid : nil })
    }

    static func liveName(_ device: dev_t) -> String? {
        var text = [CChar](repeating: 0, count: 256)
        guard devname_r(device, mode_t(S_IFCHR), &text, Int32(text.count - 1)) != nil else { return nil }
        let name = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.isEmpty || name.hasPrefix("?") || name.hasPrefix("#") ? nil : name
    }
}

// MARK: - Arguments

/// They can hold passwords: whoever has this value neither keeps nor logs it.
public struct ProcessArguments: Sendable, Equatable {
    public let list: [String]
    /// The kernel's answer ended before the last one did.
    public let isCut: Bool
    public init(_ list: [String], isCut: Bool = false) { (self.list, self.isCut) = (list, isCut) }

    /// KERN_PROCARGS2: their count (4 bytes), the program's path and its 0, zeros up to a multiple of 8 counted from the
    /// path's start, the arguments with a 0 after each, then the environment. The environment is not wanted: a first
    /// argument may be empty, so the zeros are not simply skipped, or one variable would be taken for the last argument.
    /// A program that wrote one long title over all its arguments leaves fewer than `count`, and variables follow: `split` has
    /// them, as `ps` does, and `withoutVariables` takes them out as far as that can be seen.
    /// nil: this is not such an answer.
    static func parse(_ bytes: UnsafeRawBufferPointer) -> ProcessArguments? {
        guard let found = split(bytes)?.arguments else { return nil }
        let path = bytes.dropFirst(MemoryLayout<Int32>.size).prefix { $0 != 0 }
        return found.withoutVariables(path: String(decoding: path, as: UTF8.self))
    }

    /// #3132: `end`: behind the last argument, where the environment begins. It can be past the last byte.
    static func split(_ bytes: UnsafeRawBufferPointer) -> (arguments: ProcessArguments, end: Int)? {
        let head = MemoryLayout<Int32>.size
        guard bytes.count > head else { return nil }
        let count = bytes.loadUnaligned(as: Int32.self)
        guard count >= 0, let pathEnd = bytes[head...].firstIndex(of: 0) else { return nil }
        let length = pathEnd - head + 1
        var at = head + (length + 7) / 8 * 8
        var list: [String] = []
        while list.count < count, at < bytes.count {
            guard let end = bytes[at...].firstIndex(of: 0) else {
                list.append(String(decoding: bytes[at...], as: UTF8.self))
                return (ProcessArguments(list, isCut: true), bytes.count)
            }
            list.append(String(decoding: bytes[at..<end], as: UTF8.self))
            at = end + 1
        }
        return (ProcessArguments(list, isCut: list.count < count), at)
    }
}

// MARK: - The signature on the file

public enum ProcessSignature: Sendable, Equatable {
    case apple
    case appStore(team: String?)
    /// The certificate's own name, with Apple as the root of its trust.
    case developer(name: String?, team: String?)
    /// A certificate that does not come from Apple.
    case other(name: String?)
    case adHoc, notSigned
    case notValid(String), notRead(String)

    /// `check` and what the signature says of itself. `fits`: the file meets this requirement.
    static func judge(_ check: OSStatus, isAdHoc: Bool, name: String?, team: String?, fits: (_ rule: String) -> Bool) -> ProcessSignature {
        let why = (SecCopyErrorMessageString(check, nil) as String?) ?? "error \(check)"
        switch check {
        case errSecSuccess: break
        case errSecCSUnsigned: return .notSigned
        case errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSBadResource, errSecCSResourcesNotSealed,
             errSecCSInfoPlistFailed, errSecCSBadNestedCode, errSecCSBadMainExecutable, errSecCSRevokedNotarization,
             -2_147_409_652, -2_147_409_654, -2_147_409_622:    // cssmerr.h, CSSMERR_TP_: CERT_REVOKED, CERT_EXPIRED, NOT_TRUSTED
            return .notValid(why)
        default: return .notRead(why)
        }
        if isAdHoc { return .adHoc }
        if fits("anchor apple") { return .apple }
        // Apple signs what it sells again: the certificate is its own, and the team is its word for whose it is.
        if fits("anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists") { return .appStore(team: team) }
        return fits("anchor apple generic") ? .developer(name: name, team: team) : .other(name: name)
    }

    /// The program's own file, without the other files of its bundle, as macOS checks a program it starts. Nothing is asked
    /// over the network, so nothing here says that Apple has notarised it.
    @Sendable static func read(_ path: String) -> ProcessSignature { details(path, asksNotarised: false).signature }

    /// #3436: with what the signature says of itself. `asksNotarised`: also whether this Mac knows Apple's ticket for it; the
    /// network is not asked for that either, so a No says nothing.
    static func details(_ path: String, asksNotarised: Bool) -> ProcessSignatureDetails {
        var found: SecStaticCode?
        let opened = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &found)
        guard opened == errSecSuccess, let code = found else {
            return ProcessSignatureDetails(judge(opened == errSecSuccess ? errSecCSInternalError : opened, isAdHoc: false, name: nil, team: nil) { _ in false })
        }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources).union(.noNetworkAccess)
        let check = SecStaticCodeCheckValidity(code, flags, nil)
        var answer: CFDictionary?
        SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &answer)
        let info = answer as? [String: Any] ?? [:]
        let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
        let own = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let team = info[kSecCodeInfoTeamIdentifier as String] as? String
        func fits(_ rule: String) -> Bool {
            var requirement: SecRequirement?
            return SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess
                && SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        }
        let signature = judge(check, isAdHoc: own & 0x2 != 0, name: leaf.flatMap { SecCertificateCopySubjectSummary($0) as String? }, team: team, fits: fits)
        guard signature != .notSigned else { return ProcessSignatureDetails(signature) }
        return ProcessSignatureDetails(signature, identifier: info[kSecCodeInfoIdentifier as String] as? String, team: team,
                                       isHardened: info[kSecCodeInfoFlags as String] == nil ? nil : own & 0x1_0000 != 0,
                                       isNotarised: asksNotarised && check == errSecSuccess && fits("notarized"))
    }
}

/// #3436: a signature with what it says of itself. The texts are a foreign program's.
public struct ProcessSignatureDetails: Sendable, Equatable {
    public let signature: ProcessSignature
    public let identifier: String?, team: String?
    /// nil: the signature does not say.
    public let isHardened: Bool?
    /// false: this Mac has no ticket, or it was not asked for. Not the same as a No.
    public let isNotarised: Bool
    public init(_ signature: ProcessSignature, identifier: String? = nil, team: String? = nil, isHardened: Bool? = nil, isNotarised: Bool = false) {
        (self.signature, self.identifier, self.team, self.isHardened, self.isNotarised) = (signature, identifier, team, isHardened, isNotarised)
    }
}

/// #3128: three calls for one program; for all of them they would take more than 16 ms.
public struct ProcessCounts: Sendable, Equatable {
    public var task: ProcessAnswer<ProcessTaskNumbers>, files: ProcessAnswer<Int>, ports: ProcessAnswer<Int>
    public init(task: ProcessAnswer<ProcessTaskNumbers> = .notAsked, files: ProcessAnswer<Int> = .notAsked, ports: ProcessAnswer<Int> = .notAsked) {
        (self.task, self.files, self.ports) = (task, files, ports)
    }
}

/// #3128: the reading of one program before this one, so that there are rates. One for each window.
final class ProcessLookKeeper: @unchecked Sendable {
    /// Seconds. Rates over a longer time would say little of now.
    static let longest = 30.0
    private final class Records: @unchecked Sendable { var all: [ProcessRecord] = [] }  // touched only under `lock`
    private let lock = NSLock(), kept = Records()
    private var table: ProcessTable?, last = 0.0

    func read(_ records: [ProcessRecord], _ source: ProcessSource) -> [ProcessRow]? {
        lock.withLock {
            let now = source.now()
            if table == nil || !(0...Self.longest).contains(now - last) {
                var own = source
                own.list = { [kept] in kept.all }
                table = ProcessTable(source: own)
            }
            last = now
            kept.all = records
            return table?.read([.task, .files, .ports])
        }
    }
}

// MARK: - The calls

/// One program's answers. A test gives its own; `live` is this Mac.
public struct ProcessDetailSource: Sendable {
    public var look: @Sendable (ProcessIdentity) -> ProcessLook
    /// #3128: what the main window does not read for all programs. nil: it has ended.
    public var counts: @Sendable (ProcessIdentity) -> ProcessCounts? = { _ in ProcessCounts() }
    /// #3116: the look with the GPU in its row. `isShown` false: nothing is read, and the last reading is forgotten.
    public var gpu: @Sendable (_ look: ProcessLook, _ isShown: Bool) -> ProcessLook = { look, _ in look }
    /// #3129
    public var threads: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessThreadReading> = { _ in .given(ProcessThreadReading()) }
    /// #3130
    public var files: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessFileReading> = { _ in .given(ProcessFileReading()) }
    /// #3135: its sockets alone. They wait for no disk.
    public var sockets: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessFileReading> = { _ in .given(ProcessFileReading()) }
    public var services = ProcessServices { nil }
    /// #3131: `isWanted`: asked between two calls. The files themselves are looked into apart from it.
    public var libraries: @Sendable (ProcessIdentity, _ isWanted: () -> Bool) -> ProcessDetailAnswer<ProcessLibraryReading> = { _, _ in .given(ProcessLibraryReading()) }
    public var libraryFiles = ProcessLibraryFiles()
    /// #3140: every region, read when it is asked for and not again and again.
    public var memory: @Sendable (ProcessIdentity, _ isWanted: () -> Bool) -> ProcessDetailAnswer<MemoryMapReading> = { _, _ in .given(MemoryMapReading()) }
    /// #3132: read when it is asked for. Passwords are among them.
    public var environment: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessEnvironmentReading> = { _ in .given(ProcessEnvironmentReading()) }
    /// nil: not known what every program of this login gets.
    public var login: @Sendable () -> [String: String]? = { nil }
    /// #3145: read when it is asked for.
    public var rights: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessRightsReading> = { _ in .given(ProcessRightsReading()) }
    /// nil: it has ended.
    public var facts: @Sendable (ProcessIdentity) -> ProcessDetailFacts?
    public var folder: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<String>
    /// #3237: it can let go of its terminal while it runs, so it is asked for again.
    public var terminal: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessTerminal> = { _ in .given(.none) }
    public var arguments: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments>
    public var signature: @Sendable (_ path: String) -> ProcessSignature
    public var bundle: @Sendable (_ path: String) -> ProcessBundle

    public init(look: @escaping @Sendable (ProcessIdentity) -> ProcessLook,
                facts: @escaping @Sendable (ProcessIdentity) -> ProcessDetailFacts?,
                folder: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<String>,
                arguments: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments>,
                signature: @escaping @Sendable (String) -> ProcessSignature,
                bundle: @escaping @Sendable (String) -> ProcessBundle) {
        (self.look, self.facts, self.folder, self.arguments) = (look, facts, folder, arguments)
        (self.signature, self.bundle) = (signature, bundle)
    }

    /// `file` reads a regular file of at most so many bytes, or nil.
    public static func live(file: @escaping @Sendable (_ path: String, _ limit: Int) -> Data?) -> ProcessDetailSource {
        let calls = LiveProcessFacts(file: file), keeper = ProcessLookKeeper()
        var source = ProcessDetailSource(
            look: { look($0, record: record, keeper: keeper) },
            facts: { id in
                let facts = ProcessDetailFacts(
                    signing: calls.signing(id.pid), isSandboxed: calls.isSandboxed(id.pid),
                    responsible: calls.responsible(id.pid).map { pid in
                        ProcessResponsible(pid: pid, name: (try? record(pid).get()).map { name($0) })
                    })
                return isThere(id, record) ? facts : nil
            },
            folder: { id in ask(id, record) { liveFolder(id.pid) } },
            arguments: { id in ask(id, record) { liveArguments(id.pid) } },
            signature: ProcessSignature.read, bundle: { calls.bundle(around: $0) })
        source.counts = { id in
            let counts = ProcessCounts(task: ProcessSource.liveTask(id.pid).map { .given($0) } ?? .refused,
                                       files: ProcessSource.countFiles(id.pid).map { .given($0) } ?? .refused,
                                       ports: ProcessSource.countPorts(id.pid).map { .given($0) } ?? .refused)
            return isThere(id, record) ? counts : nil
        }
        source.terminal = { id in ask(id, record) { ProcessTerminal.read(id.pid) } }
        let gpu = ProcessGPUBook()
        source.gpu = { look, isShown in
            guard case .there(let row, let parent) = look else { return look }
            return .there(gpu.fill([row], isShown ? .gpu : []).first ?? row, parent: parent)
        }
        source.threads = { id in ask(id, record) { ProcessThreadReading.read(id.pid) } }
        source.files = { id in ask(id, record) { ProcessFileReading.read(id.pid) } }
        source.sockets = { id in ask(id, record) { ProcessFileReading.read(id.pid, only: [PROX_FDTYPE_SOCKET]) } }
        source.services = .live
        source.libraries = { id, isWanted in
            ask(id, record) { MemoryMapReading.read(id.pid, onlyFiles: true, isWanted: isWanted).map { ProcessLibraryReading($0, program: ProcessSource.livePath(id.pid)) } }
        }
        source.memory = { id, isWanted in ask(id, record) { MemoryMapReading.read(id.pid, onlyFiles: false, isWanted: isWanted) } }
        source.environment = { id in ask(id, record) { liveEnvironment(id.pid) } }
        source.login = ProcessEnvironmentReading.liveLogin
        source.rights = { id in ask(id, record) { ProcessRightsReading.read(id.pid, calls) } }
        source.libraryFiles = .live { calls.bundle(around: $0) }
        return source
    }

    // MARK: whose answer it is

    typealias Record = @Sendable (Int32) -> Result<ProcessRecord, POSIXError>

    /// ESRCH alone says that there is no such process.
    static func look(_ id: ProcessIdentity, record: Record, source: ProcessSource = .live, keeper: ProcessLookKeeper = ProcessLookKeeper()) -> ProcessLook {
        let own: ProcessRecord
        switch record(id.pid) {
        case .success(let found): own = found
        case .failure(let error): return error.code == .ESRCH ? .ended : .failed
        }
        guard own.id == id, own.state != .zombie else { return .ended }
        var records = [own]
        if own.parentPID != id.pid, let parent = try? record(own.parentPID).get() { records.append(parent) }
        guard let rows = keeper.read(records, source), let row = rows.first else { return .failed }
        return .there(row, parent: parent(of: row, in: rows))
    }

    /// A younger process with the parent's number is another one.
    public static func parent(of row: ProcessRow, in rows: [ProcessRow]) -> ProcessRow? {
        guard row.parentPID != row.id.pid else { return nil }
        // #3151: the youngest of them, while the row of an ended one with the same pid is still there.
        return rows.filter { $0.id.pid == row.parentPID && !$0.id.isYounger(than: row.id) }.max { $1.id.isYounger(than: $0.id) }
    }

    /// An answer counts only when the same program still has the pid after it.
    static func ask<Value>(_ id: ProcessIdentity, _ record: Record, _ call: () -> Value?) -> ProcessDetailAnswer<Value> {
        let value = call()
        guard let now = try? record(id.pid).get(), now.id == id, now.state != .zombie else { return .not(.ended) }
        if let value { return .given(value) }
        if now.userID == geteuid() { return .not(.refused) }
        return .not(.belongsTo(now.userID == 0 ? "root" : ProcessSource.liveUserName(now.userID) ?? "user \(now.userID)"))
    }

    private static func isThere(_ id: ProcessIdentity, _ record: Record) -> Bool { (try? record(id.pid).get())?.id == id }

    private static func name(_ record: ProcessRecord) -> String {
        ProcessTable.name(short: record.shortName, path: ProcessSource.livePath(record.id.pid))
    }

    // MARK: live

    @Sendable static func record(_ pid: Int32) -> Result<ProcessRecord, POSIXError> { kernelInfo(pid).map(ProcessSource.record) }

    /// For a pid without a process the kernel answers with nothing and no error.
    static func kernelInfo(_ pid: Int32) -> Result<kinfo_proc, POSIXError> {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else {
            return .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
        }
        guard size > 0 else { return .failure(POSIXError(.ESRCH)) }
        guard size >= MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid else { return .failure(POSIXError(.EIO)) }
        return .success(info)
    }

    static func liveFolder(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : path
    }

    /// The answer holds the environment too. Its memory is wiped before it is given back.
    static func liveArguments(_ pid: Int32) -> ProcessArguments? { liveStart(pid, ProcessArguments.parse) }
    static func liveEnvironment(_ pid: Int32) -> ProcessEnvironmentReading? { liveStart(pid, ProcessEnvironmentReading.parse(whole:)) }

    static func liveStart<Value>(_ pid: Int32, _ parse: (UnsafeRawBufferPointer) -> Value?) -> Value? {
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
        return parse(UnsafeRawBufferPointer(start: buffer, count: size))
    }
}

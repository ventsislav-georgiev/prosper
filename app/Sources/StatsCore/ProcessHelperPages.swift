// #3302: what the read-only root helper tells about ONE program of another user, for the pages of its window. The page's own
// reading comes first and is all there is for a program of the person; only "it belongs to somebody else" is asked further.
// Nothing here logs, keeps or repeats what was told. Only the windows of single programs may use this: no ctl command, note,
// extension or agent.

import Darwin
import Foundation
import os

/// One start of one program in the helper's words (ProcessRef, which this module does not know).
package struct ProcessHelperProgram: Sendable, Equatable {
    package let pid: Int32, uniqueID: UInt64, pidVersion: Int32

    /// As HelperCall takes them.
    var values: [UInt64] { [UInt64(max(pid, 0)), uniqueID, UInt64(UInt32(bitPattern: pidVersion))] }

    /// PROC_PIDUNIQIDENTIFIERINFO, 17, as ProcessRef.live reads it: both numbers from one call. macOS tells it of all programs.
    @Sendable package static func live(_ pid: Int32) -> ProcessHelperProgram? {
        var info = [UInt8](repeating: 0, count: 128)
        guard proc_pidinfo(pid, 17, 0, &info, Int32(info.count)) == 56 else { return nil }
        let (unique, version) = info.withUnsafeBytes {
            ($0.loadUnaligned(fromByteOffset: 16, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 32, as: Int32.self))
        }
        return unique != 0 && version != 0 ? ProcessHelperProgram(pid: pid, uniqueID: unique, pidVersion: version) : nil
    }

    /// #3670: when it started, in microseconds, also of a program of root. nil: there is none, or it has ended and waits for its parent.
    @Sendable package static func started(_ pid: Int32) -> UInt64? {
        guard case .success(let record) = ProcessDetailSource.record(pid), record.state != .zombie else { return nil }
        return record.id.startedMicroseconds
    }
}

/// Asks for all windows together. A question waits without a thread. One page of one program has one question out at a time,
/// also when its window was closed and opened again: the second one gets the answer to the first.
package final class ProcessHelperPages: @unchecked Sendable {      // everything mutable only under the lock
    enum Page: Hashable, Sendable {
        /// #3303: `count`: how many files are open, for the Statistics page. `memory` and `libraries` are two shapes of one call.
        case folder, arguments, files, sockets, threads, memory, libraries, count
        /// HelperCall.Name: processDetails, processArguments, openFiles, sockets, threads, memoryMap.
        var call: UInt32 {
            switch self {
            case .folder: 2
            case .arguments: 3
            case .files, .count: 4
            case .sockets: 5
            case .threads: 6
            case .memory, .libraries: 7
            }
        }
        /// What HelperCall takes after the program: of a memory map, whether only the files are wanted.
        var more: [UInt64] {
            switch self {
            case .memory: [0]
            case .libraries: [1]
            case .folder, .arguments, .files, .sockets, .threads, .count: []
            }
        }
    }
    /// HelperResult: done, gone, protectedProgram. Every other one is no answer.
    static let done: Int32 = 0, gone: Int32 = 9, protected: Int32 = 12
    /// Seconds between two questions of one page that reads again and again. The arguments are asked by a press alone.
    static let pace = 2.0
    /// #3303: so many seconds after the first missed answer a list that is shown gives way to the page's own words.
    static let longestMiss = 10.0

    private enum Told: Sendable { case done([ProcessHelperAnswer], ProcessHelperProgram), ended, protected, nothing }
    private enum Turn { case out(Task<Told, Never>), wait(Double) }
    private struct Asked: Hashable { let program: ProcessIdentity, page: Page }
    /// Whose the last good answer was, and when one was first missed after it.
    private struct Last { let program: ProcessHelperProgram; var missedAt: Double? }

    package let source: ProcessHelperSource
    private let record: ProcessDetailSource.Record, program: @Sendable (Int32) -> ProcessHelperProgram?, path: @Sendable (Int32) -> String?
    private let pause: @Sendable (_ seconds: Double) async -> Void
    private let lock = NSLock()
    private var out: [Asked: Task<Told, Never>] = [:], askedAt: [Asked: Double] = [:], last: [Asked: Last] = [:]

    package convenience init(_ source: ProcessHelperSource) {
        self.init(source, record: ProcessDetailSource.record, program: ProcessHelperProgram.live) { try? await Task.sleep(for: .seconds($0)) }
    }
    init(_ source: ProcessHelperSource, record: @escaping ProcessDetailSource.Record, program: @escaping @Sendable (Int32) -> ProcessHelperProgram?,
         path: @escaping @Sendable (Int32) -> String? = { ProcessSource.livePath($0) }, pause: @escaping @Sendable (_ seconds: Double) async -> Void) {
        (self.source, self.record, self.program, self.path, self.pause) = (source, record, program, path, pause)
    }

    // MARK: one for each page. `own`: what the page read itself. `isShown`: it has something of an earlier answer on it. nil: nobody
    // wants it any more; `late`: this answer was missed, and what is shown stays.

    package func folder(_ id: ProcessIdentity, _ own: ProcessDetailAnswer<String>, isShown: Bool = false, isWanted: @Sendable () -> Bool) async -> ProcessDetailAnswer<String>? {
        await ask(.folder, id, own, isShown, isWanted) { $0.first.flatMap { ProcessHelperRecords.folder($0, of: id.pid) } }
    }
    package func arguments(_ id: ProcessIdentity, _ own: ProcessDetailAnswer<ProcessArguments>, isWanted: @Sendable () -> Bool) async -> ProcessDetailAnswer<ProcessArguments>? {
        await ask(.arguments, id, own, false, isWanted) { $0.first.map(ProcessHelperRecords.arguments) }
    }
    package func files(_ id: ProcessIdentity, _ own: ProcessDetailAnswer<ProcessFileReading>, isShown: Bool = false, isWanted: @Sendable () -> Bool) async -> ProcessDetailAnswer<ProcessFileReading>? {
        await ask(.files, id, own, isShown, isWanted) { all in all.first.flatMap { ProcessHelperRecords.files($0, sockets: all.dropFirst().first) } }
    }
    package func sockets(_ id: ProcessIdentity, _ own: ProcessDetailAnswer<ProcessFileReading>, isShown: Bool = false, isWanted: @Sendable () -> Bool) async -> ProcessDetailAnswer<ProcessFileReading>? {
        await ask(.sockets, id, own, isShown, isWanted) { $0.first.flatMap(ProcessHelperRecords.sockets) }
    }
    package func threads(_ id: ProcessIdentity, _ own: ProcessDetailAnswer<ProcessThreadReading>, isShown: Bool = false, isWanted: @Sendable () -> Bool) async -> ProcessDetailAnswer<ProcessThreadReading>? {
        await ask(.threads, id, own, isShown, isWanted) { $0.first.flatMap(ProcessHelperRecords.threads) }
    }
    package func memory(_ id: ProcessIdentity, _ own: ProcessDetailAnswer<MemoryMapReading>, isShown: Bool = false, isWanted: @Sendable () -> Bool) async -> ProcessDetailAnswer<MemoryMapReading>? {
        await ask(.memory, id, own, isShown, isWanted) { $0.first.flatMap { ProcessHelperRecords.memory($0, isWanted: isWanted) } }
    }
    package func libraries(_ id: ProcessIdentity, _ own: ProcessDetailAnswer<ProcessLibraryReading>, isShown: Bool = false, isWanted: @Sendable () -> Bool) async -> ProcessDetailAnswer<ProcessLibraryReading>? {
        await ask(.libraries, id, own, isShown, isWanted) { $0.first.flatMap { ProcessHelperRecords.libraries($0, program: path(id.pid), isWanted: isWanted) } }
    }
    package func fileCount(_ id: ProcessIdentity, _ own: ProcessDetailAnswer<ProcessFileCount>, isShown: Bool = false, isWanted: @Sendable () -> Bool) async -> ProcessDetailAnswer<ProcessFileCount>? {
        await ask(.count, id, own, isShown, isWanted) { $0.first.flatMap(ProcessHelperRecords.fileCount) }
    }

    // MARK: the way of asking

    private func ask<Value>(_ page: Page, _ id: ProcessIdentity, _ own: ProcessDetailAnswer<Value>, _ isShown: Bool, _ isWanted: @Sendable () -> Bool,
                            _ decode: ([ProcessHelperAnswer]) -> Value?) async -> ProcessDetailAnswer<Value>? {
        guard case .not(.belongsTo) = own, source.isOn() else { return own }
        guard let told = await turn(page, id, isWanted), isWanted() else { return nil }
        guard source.isOn() else { return own }     // turned off meanwhile
        switch told {
        case .done(let answers, let program):
            guard let value = decode(answers) else { return isWanted() ? own : nil }
            lock.withLock {
                if last.count >= 1_000 { last = [:] }       // of windows closed long ago
                last[Asked(program: id, page: page)] = Last(program: program)
            }
            return .given(value)
        case .ended: return .not(.ended)
        case .protected: return .not(.protected)
        case .nothing: return isShown && isStillGood(Asked(program: id, page: page)) ? .late : own
        }
    }

    /// A missed answer, for whatever reason: what the last one told is still shown for a while, if no exec was in between.
    private func isStillGood(_ asked: Asked) -> Bool {
        let now = source.now(), program = program(asked.program.pid)
        return lock.withLock {
            guard let old = last[asked], old.program == program else { return false }
            let since = old.missedAt ?? now
            last[asked]?.missedAt = since
            return (0...Self.longestMiss).contains(now - since)
        }
    }

    private func turn(_ page: Page, _ id: ProcessIdentity, _ isWanted: @Sendable () -> Bool) async -> Told? {
        let asked = Asked(program: id, page: page)
        while true {
            guard isWanted() else { return nil }
            guard source.isOn() else { return .nothing }
            let turn = lock.withLock { () -> Turn in
                if let out = out[asked] { return .out(out) }
                let now = source.now()
                askedAt = askedAt.filter { (0..<Self.pace).contains(now - $0.value) }
                if page != .arguments, let last = askedAt[asked] { return .wait(Self.pace - (now - last)) }
                askedAt[asked] = now
                let task = Task.detached(priority: .userInitiated) { [self] in
                    let told = await told(page, id)
                    lock.withLock { out[asked] = nil }
                    return told
                }
                out[asked] = task
                return .out(task)
            }
            switch turn {
            case .out(let task): return await task.value
            case .wait(let seconds): await pause(seconds)
            }
        }
    }

    /// An answer counts only when the same program still has the pid after it.
    private func told(_ page: Page, _ id: ProcessIdentity) async -> Told {
        let told = await answer(page, id)
        return isThere(id) ? told : .ended
    }

    /// The numbers first, then whose they are. After an exec the helper says `gone` for a program that is still there, or #3303 its
    /// answer was on its way during it: once more with the new numbers, and not a third time.
    private func answer(_ page: Page, _ id: ProcessIdentity) async -> Told {
        for _ in 0..<2 {
            guard let program = program(id.pid), isThere(id) else { return .nothing }
            let start = source.now()
            guard var first = await source.page(page.call, program.values + page.more) else { return .nothing }
            (first.time, first.cost) = (source.now(), max(source.now() - start, 0))
            switch first.result {
            case Self.done:
                var all = [first]
                // The call for files tells of a socket only that it is one.
                if page == .files, ProcessHelperRecords.hasSocket(first), isThere(id),
                   let second = await source.page(Page.sockets.call, program.values), second.result == Self.done { all.append(second) }
                if self.program(id.pid) == program { return .done(all, program) }
            case Self.gone: break
            case Self.protected: return .protected
            default: return .nothing
            }
            guard isThere(id) else { return .ended }
        }
        return .nothing
    }

    private func isThere(_ id: ProcessIdentity) -> Bool {
        guard let now = try? record(id.pid).get() else { return false }
        return now.id == id && now.state != .zombie
    }
}

/// The helper's entries as the values of the pages; their layout is at the top of ProcessHelperReads.swift. Every byte may be
/// wrong: a wrong entry is left out, and nil is an answer without anything to use.
enum ProcessHelperRecords {
    /// A record comes without the zeros at its end: copied into an empty one. nil: it is longer than the record.
    static func filled<Info>(_ bytes: Data, _ empty: Info) -> Info? {
        guard bytes.count <= MemoryLayout<Info>.size else { return nil }
        var info = empty
        withUnsafeMutableBytes(of: &info) { $0.copyBytes(from: bytes) }
        return info
    }

    /// The field holds the end of its text.
    private static func hasEnd<Field>(_ field: Field) -> Bool { withUnsafeBytes(of: field) { $0.contains(0) } }
    /// And it is a whole path, or nothing.
    private static func isPath<Field>(_ field: Field) -> Bool { withUnsafeBytes(of: field) { ($0.first == 0 || $0.first == UInt8(ascii: "/")) && $0.contains(0) } }

    /// #3303: the app's own reading, with these entries in the place of the kernel. A number that is there twice is believed in neither.
    static func threads(_ answer: ProcessHelperAnswer) -> ProcessThreadReading? {
        let size = MemoryLayout<UInt64>.size
        let all = answer.entries.compactMap { entry -> (UInt64, proc_threadinfo)? in
            guard entry.count > size, let info = filled(Data(entry.dropFirst(size)), proc_threadinfo()) else { return nil }
            let number = entry.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            return number == 0 ? nil : (number, info)
        }
        let counts = Dictionary(all.map { ($0.0, 1) }, uniquingKeysWith: +), once = all.filter { counts[$0.0] == 1 }
        let numbers = once.map(\.0), records = Dictionary(once, uniquingKeysWith: { first, _ in first })
        let calls = ProcessThreadCalls(now: { answer.time }, list: { _, _ in numbers }, count: { _ in nil }, thread: { records[$1] })
        guard var reading = ProcessThreadReading.read(0, calls), !reading.threads.isEmpty || answer.entries.isEmpty else { return nil }
        reading.isCut = answer.isCut
        return reading
    }

    /// #3303: the same for the memory. Its walk ends, and says so, at an entry that is no record and at an address that does not
    /// grow. An answer without any region is none: each program has some.
    static func memory(_ answer: ProcessHelperAnswer, isWanted: () -> Bool) -> MemoryMapReading? {
        let entries = answer.entries, next = OSAllocatedUnfairLock(initialState: 0)
        let calls = MemoryMapCalls(now: { answer.time }, next: { _, from in
            let at = next.withLock { at in
                defer { at += 1 }
                return at
            }
            guard at < entries.count else { return .end }
            guard let info = filled(entries[at], proc_regionwithpathinfo()), info.prp_prinfo.pri_address >= from else { return .failed }
            var region = MemoryRegion(info)
            // The region is there all the same; nothing is opened by such a path.
            if !isPath(info.prp_vip.vip_path) { region.file?.isPath = false }
            return .region(region)
        }, nextFile: { _, _ in .failed })
        guard var reading = MemoryMapReading.read(0, onlyFiles: false, calls, isWanted: isWanted), !reading.regions.isEmpty else { return nil }
        reading.isWhole = reading.isWhole && !answer.isCut
        reading.cost = answer.cost
        return reading
    }

    /// Of a map of files alone.
    static func libraries(_ answer: ProcessHelperAnswer, program: String?, isWanted: () -> Bool) -> ProcessLibraryReading? {
        guard var map = memory(answer, isWanted: isWanted) else { return nil }
        map.regions.removeAll { $0.file == nil }
        return map.regions.isEmpty ? nil : ProcessLibraryReading(map, program: program)
    }

    /// By what each entry begins with; what it says of the file is not looked at.
    static func fileCount(_ answer: ProcessHelperAnswer) -> ProcessFileCount? {
        let count = heads(answer).count
        return count > 0 || answer.entries.isEmpty ? ProcessFileCount(count: count, isCut: answer.isCut) : nil
    }

    static func folder(_ answer: ProcessHelperAnswer, of pid: Int32) -> String? {
        let head = MemoryLayout<kinfo_proc>.size
        guard answer.entries.count == 1, let entry = answer.entries.first, entry.count > head,
              let info = filled(Data(entry.prefix(head)), kinfo_proc()), info.kp_proc.p_pid == pid,
              let folders = filled(Data(entry.dropFirst(head)), proc_vnodepathinfo()), isPath(folders.pvi_cdir.vip_path) else { return nil }
        let path = withUnsafeBytes(of: folders.pvi_cdir.vip_path) { ProcessOpenFile.text($0).text }
        return path.isEmpty ? nil : path
    }

    /// An argument ends at its first 0: what stands behind one is not shown, and the list says that it is cut.
    static func arguments(_ answer: ProcessHelperAnswer) -> ProcessArguments {
        var isCut = answer.isCut
        let list = answer.entries.map { entry in
            let part = entry.prefix { $0 != 0 }
            if part.count < entry.count { isCut = true }
            return String(decoding: part, as: UTF8.self)
        }
        return ProcessArguments(list, isCut: isCut)
    }

    static func hasSocket(_ answer: ProcessHelperAnswer) -> Bool { heads(answer).contains { $0.0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) } }

    static func files(_ answer: ProcessHelperAnswer, sockets: ProcessHelperAnswer?) -> ProcessFileReading? {
        read(answer, sockets: sockets.map(records) ?? [:], only: nil)
    }
    static func sockets(_ answer: ProcessHelperAnswer) -> ProcessFileReading? { read(answer, sockets: records(answer), only: [PROX_FDTYPE_SOCKET]) }

    /// The app's own reading, with these entries in the place of the kernel.
    private static func read(_ answer: ProcessHelperAnswer, sockets: [Int32: Data], only: Set<Int32>?) -> ProcessFileReading? {
        let list = heads(answer).map(\.0), records = records(answer)
        let calls = ProcessFileCalls(
            list: { _ in list },
            file: { look(records[$1], vnode_fdinfowithpath(), PROX_FDTYPE_VNODE, \.pfi) { isPath($0.pvip.vip_path) && $0.pvip.vip_vi.vi_stat.vst_size >= 0 } },
            socket: { look(sockets[$1], socket_fdinfo(), PROX_FDTYPE_SOCKET, \.pfi) { _ in true } },
            pipe: { look(records[$1], pipe_fdinfo(), PROX_FDTYPE_PIPE, \.pfi) { _ in true } },
            memory: { look(records[$1], pshm_fdinfo(), PROX_FDTYPE_PSHM, \.pfi) { hasEnd($0.pshminfo.pshm_name) && $0.pshminfo.pshm_stat.vst_size >= 0 } },
            semaphore: { look(records[$1], psem_fdinfo(), PROX_FDTYPE_PSEM, \.pfi) { hasEnd($0.pseminfo.psem_name) } },
            queue: { look(records[$1], kqueue_fdinfo(), PROX_FDTYPE_KQUEUE, \.pfi) { _ in true } })
        guard var reading = ProcessFileReading.read(0, only: only, calls), !reading.files.isEmpty || answer.entries.isEmpty else { return nil }
        reading.isCut = answer.isCut
        return reading
    }

    /// Nothing behind the head: it is open, and macOS told no more. A record of another kind than the head says is a wrong
    /// one: the kernel writes the kind into both.
    private static func look<Info>(_ bytes: Data?, _ empty: Info, _ kind: Int32, _ file: (Info) -> proc_fileinfo,
                                   _ isRight: (Info) -> Bool) -> ProcessFileCalls.Answer<Info> {
        guard let bytes, !bytes.isEmpty else { return .refused }
        guard let info = filled(bytes, empty), file(info).fi_type == kind, isRight(info) else { return .closed }
        return .given(info)
    }

    private static func records(_ answer: ProcessHelperAnswer) -> [Int32: Data] {
        Dictionary(heads(answer).map { ($0.0.proc_fd, $0.1) }, uniquingKeysWith: { first, _ in first })
    }

    /// What each entry begins with, and the rest. A number that is there twice is believed in neither.
    private static func heads(_ answer: ProcessHelperAnswer) -> [(proc_fdinfo, Data)] {
        let size = MemoryLayout<proc_fdinfo>.size
        let all = answer.entries.compactMap { entry -> (proc_fdinfo, Data)? in
            guard entry.count >= size, let head = filled(Data(entry.prefix(size)), proc_fdinfo()), head.proc_fd >= 0 else { return nil }
            return (head, Data(entry.dropFirst(size)))
        }
        let counts = Dictionary(all.map { ($0.0.proc_fd, 1) }, uniquingKeysWith: +)
        return all.filter { counts[$0.0.proc_fd] == 1 }
    }
}

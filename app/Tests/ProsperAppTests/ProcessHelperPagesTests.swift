import Darwin
import Foundation
import ProcessHelperCore
@testable import ProcessHelperService
@testable import ProsperApp
@testable import StatsCore
import XCTest

// Swift has no calls with `...`; on arm64 what stands there goes on the stack, behind the eight registers.
@_silgen_name("shm_open") private func openShared(_ name: UnsafePointer<CChar>, _ flags: Int32, _: Int, _: Int, _: Int, _: Int, _: Int, _: Int, _ mode: Int) -> Int32
@_silgen_name("sem_open") private func openSemaphore(_ name: UnsafePointer<CChar>, _ flags: Int32, _: Int, _: Int, _: Int, _: Int, _: Int, _: Int, _ mode: Int, _ value: Int) -> UnsafeMutableRawPointer?
@_silgen_name("sem_close") @discardableResult private func closeSemaphore(_ semaphore: UnsafeMutableRawPointer) -> Int32
@_silgen_name("sem_unlink") @discardableResult private func unlinkSemaphore(_ name: UnsafePointer<CChar>) -> Int32

private let root = ProcessDetailFault.belongsTo("root")

private func short<Info>(_ info: Info) -> Data {
    withUnsafeBytes(of: info) { raw in Data(raw.prefix((raw.lastIndex { $0 != 0 } ?? -1) + 1)) }
}
private func put<Value>(_ text: String, in value: inout Value, fills: Bool = false) {
    withUnsafeMutableBytes(of: &value) { field in
        if fills { for at in field.indices { field[at] = UInt8(ascii: "a") } }
        field.copyBytes(from: Array(text.utf8).prefix(field.count))
    }
}
private func head(_ number: Int32, _ kind: Int32) -> Data { withUnsafeBytes(of: proc_fdinfo(proc_fd: number, proc_fdtype: UInt32(kind))) { Data($0) } }
private func vnode(_ path: String = "/opt/example/a.txt", kind: Int32 = PROX_FDTYPE_VNODE, size: Int64 = 5, fills: Bool = false) -> vnode_fdinfowithpath {
    var info = vnode_fdinfowithpath()
    (info.pfi.fi_openflags, info.pfi.fi_type) = (1, kind)
    (info.pvip.vip_vi.vi_stat.vst_mode, info.pvip.vip_vi.vi_stat.vst_ino, info.pvip.vip_vi.vi_stat.vst_size) = (S_IFREG | 0o600, 77, size)
    put(path, in: &info.pvip.vip_path, fills: fills)
    return info
}
private func file(_ number: Int32, _ path: String = "/opt/example/a.txt") -> Data { head(number, PROX_FDTYPE_VNODE) + short(vnode(path)) }
/// Listens on this port of every address.
private func socket(_ number: Int32, port: UInt16 = 8_080) -> Data {
    var info = socket_fdinfo()
    (info.pfi.fi_type, info.psi.soi_so, info.psi.soi_kind, info.psi.soi_protocol) = (PROX_FDTYPE_SOCKET, 9, Int32(SOCKINFO_TCP), IPPROTO_TCP)
    (info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_vflag, info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport) = (UInt8(INI_IPV4), Int32(port.bigEndian))
    info.psi.soi_proto.pri_tcp.tcpsi_state = TSI_S_LISTEN
    return head(number, PROX_FDTYPE_SOCKET) + short(info)
}
private func details(_ pid: Int32, _ folder: String, fills: Bool = false) -> Data {
    var info = kinfo_proc(), folders = proc_vnodepathinfo()
    info.kp_proc.p_pid = pid
    put(folder, in: &folders.pvi_cdir.vip_path, fills: fills)
    return withUnsafeBytes(of: info) { Data($0) } + short(folders)
}
private func told(_ entries: [Data], isCut: Bool = false) -> ProcessHelperAnswer { ProcessHelperAnswer(result: 0, entries: entries, isCut: isCut) }

/// The helper and the programs it is asked about, all made up.
private final class Helper: @unchecked Sendable {
    private let lock = NSLock()
    private var _isOn = true, _isHeld = false, _time = 100.0, _waited: [Double] = [], _asked: [(call: UInt32, values: [UInt64])] = [], _given = 0
    private var _record: ProcessRecord?, _version: Int32 = 1, _held: Set<UInt64> = [], _onAsk: (@Sendable (Int) -> Void)?
    private var _answers: [UInt32: ProcessHelperAnswer] = [:]
    var isOn: Bool { get { lock.withLock { _isOn } } set { lock.withLock { _isOn = newValue } } }
    var isHeld: Bool { get { lock.withLock { _isHeld } } set { lock.withLock { _isHeld = newValue } } }
    /// These programs get no answer while they are in it.
    var held: Set<UInt64> { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    /// nil: every program is there as the test names it.
    var record: ProcessRecord? { get { lock.withLock { _record } } set { lock.withLock { _record = newValue } } }
    var version: Int32 { get { lock.withLock { _version } } set { lock.withLock { _version = newValue } } }
    var answers: [UInt32: ProcessHelperAnswer] { get { lock.withLock { _answers } } set { lock.withLock { _answers = newValue } } }
    /// Runs while a question is out, with its number.
    var onAsk: (@Sendable (Int) -> Void)? { get { lock.withLock { _onAsk } } set { lock.withLock { _onAsk = newValue } } }
    var time: Double { get { lock.withLock { _time } } set { lock.withLock { _time = newValue } } }
    var asked: [UInt32] { lock.withLock { _asked.map(\.call) } }
    var versions: [UInt64] { lock.withLock { _asked.compactMap(\.values.last) } }
    var given: Int { lock.withLock { _given } }
    var waited: [Double] { lock.withLock { _waited } }

    var source: ProcessHelperSource {
        ProcessHelperSource(isOn: { self.isOn }, numbers: { nil }, page: { call, values in
            let count = self.lock.withLock { self._asked.append((call, values)); return self._asked.count }
            self.onAsk?(count)
            for _ in 0..<5_000 where self.isHeld || self.held.contains(values.first ?? 0) { try? await Task.sleep(for: .milliseconds(2)) }
            return self.lock.withLock { self._given += 1; return self._answers[call] }
        }, end: { XCTFail("no window ends the connection") }, now: { self.time })
    }
    func pages() -> ProcessHelperPages {
        ProcessHelperPages(source, record: { pid in
            if let now = self.record { return .success(now) }
            return .success(ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: 0, state: .running, nice: 0, shortName: "tool"))
        }, program: { ProcessHelperProgram(pid: $0, uniqueID: 700, pidVersion: self.version) },
        pause: { seconds in self.lock.withLock { self._waited.append(seconds); self._time += seconds } })
    }
    func become(_ pid: Int32, start: Int = 10, state: ProcessState = .running) {
        record = ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: 1, userID: 0, state: state, nice: 0, shortName: "tool")
    }
}

/// #3302: the root helper's records as the values of the pages. Every byte may be wrong.
final class ProcessHelperRecordsTests: XCTestCase {
    func testTheWorkingFolder() {
        func folder(_ entries: Data...) -> String? { ProcessHelperRecords.folder(told(entries), of: 7) }
        let good = details(7, "/opt/example")
        XCTAssertEqual(MemoryLayout<kinfo_proc>.size, 648)
        XCTAssertLessThan(good.count, 648 + MemoryLayout<proc_vnodepathinfo>.size, "it comes without the zeros at its end")
        XCTAssertEqual(folder(good), "/opt/example")
        XCTAssertEqual(folder(details(7, "/opt/a\nb")), "/opt/a\nb", "the page cleans it, as it does its own")
        XCTAssertTrue(folder(details(8, "/opt/example")) == nil, "another program's")
        XCTAssertTrue(folder(good.prefix(647)) == nil && folder(good.prefix(648)) == nil && folder(Data()) == nil, "too short")
        XCTAssertTrue(folder(good + Data(repeating: 1, count: MemoryLayout<proc_vnodepathinfo>.size)) == nil, "too long")
        XCTAssertTrue(folder(details(7, "/opt", fills: true)) == nil, "a path without an end")
        XCTAssertTrue(folder(details(7, "opt")) == nil, "no whole path")
        XCTAssertTrue(folder() == nil && folder(good, good) == nil)
    }

    func testTheArguments() {
        func arguments(_ entries: [Data], isCut: Bool = false) -> ProcessArguments { ProcessHelperRecords.arguments(told(entries, isCut: isCut)) }
        XCTAssertEqual(arguments([Data("tool".utf8), Data(), Data("a b".utf8)]), ProcessArguments(["tool", "", "a b"]))
        XCTAssertEqual(arguments([]), ProcessArguments([]))
        XCTAssertEqual(arguments([Data("tool".utf8)], isCut: true), ProcessArguments(["tool"], isCut: true))
        XCTAssertEqual(arguments([Data("tool\0SECRET=1".utf8)]), ProcessArguments(["tool"], isCut: true), "nothing from behind its end")
        XCTAssertEqual(arguments([Data([0xFF, 0x61])]).list, ["\u{FFFD}a"])
    }

    func testFiles() throws {
        var pipe = pipe_fdinfo(), queue = kqueue_fdinfo(), shared = pshm_fdinfo(), semaphore = psem_fdinfo()
        (pipe.pfi.fi_type, pipe.pipeinfo.pipe_handle) = (PROX_FDTYPE_PIPE, 5)
        (queue.pfi.fi_type, shared.pfi.fi_type, semaphore.pfi.fi_type) = (PROX_FDTYPE_KQUEUE, PROX_FDTYPE_PSHM, PROX_FDTYPE_PSEM)
        put("example.shm", in: &shared.pshminfo.pshm_name)
        put("example.sem", in: &semaphore.pseminfo.psem_name)
        let entries = [file(3), head(4, PROX_FDTYPE_PIPE) + short(pipe), head(5, PROX_FDTYPE_KQUEUE) + short(queue), head(6, PROX_FDTYPE_PSHM) + short(shared),
                       head(7, PROX_FDTYPE_PSEM) + short(semaphore), head(8, PROX_FDTYPE_SOCKET), head(9, PROX_FDTYPE_VNODE), head(10, 99)]
        let reading = try XCTUnwrap(ProcessHelperRecords.files(told(entries), sockets: told([socket(8)])))
        XCTAssertEqual(reading.files.map(\.kind), [.file, .pipe, .queue, .sharedMemory, .other, .socket, .file, .other])
        XCTAssertEqual(reading.files.map(\.name), ["/opt/example/a.txt", "", "", "example.shm", "example.sem", "", "", ""])
        XCTAssertEqual(reading.files.map(\.number), Array(3...10))
        XCTAssertTrue(reading.files.first?.isPath == true && reading.files.first?.size == 5)
        XCTAssertEqual(reading.files.first { $0.number == 8 }?.socket?.local?.port, 8_080)
        XCTAssertEqual([reading.total, reading.isCut ? 1 : 0], [8, 0])
        let without = ProcessHelperRecords.files(told(entries), sockets: nil)?.files.first { $0.number == 8 }
        XCTAssertTrue(without?.kind == .socket && without?.socket == nil, "it is a socket, and no more is known")
    }

    func testAWrongEntryIsLeftOutAndNeverTheWholePage() {
        func left(_ wrong: Data..., sockets: [Data] = []) -> [Int32]? { ProcessHelperRecords.files(told([file(3)] + wrong), sockets: told(sockets))?.files.map(\.number) }
        XCTAssertEqual(left(file(4)), [3, 4], "control")
        XCTAssertEqual(left(Data(), Data([1, 2, 3]), head(4, PROX_FDTYPE_VNODE).prefix(7)), [3], "too short for its head")
        XCTAssertEqual(left(file(-1)), [3])
        XCTAssertEqual(left(file(4) + Data(repeating: 1, count: MemoryLayout<vnode_fdinfowithpath>.size)), [3], "too long")
        XCTAssertEqual(left(head(4, PROX_FDTYPE_PIPE) + short(vnode())), [3], "too long for a pipe")
        XCTAssertEqual(left(head(4, PROX_FDTYPE_VNODE) + short(vnode(kind: PROX_FDTYPE_PIPE))), [3], "another kind")
        XCTAssertEqual(left(head(4, PROX_FDTYPE_VNODE) + short(vnode(fills: true))), [3], "a path without an end")
        XCTAssertEqual(left(head(4, PROX_FDTYPE_VNODE) + short(vnode("a.txt"))), [3], "no whole path")
        XCTAssertEqual(left(head(4, PROX_FDTYPE_VNODE) + short(vnode(size: -1))), [3])
        XCTAssertEqual(left(file(4), file(5), file(4, "/opt/example/b.txt")), [3, 5], "a number that is there twice")
        XCTAssertEqual(left(head(4, PROX_FDTYPE_SOCKET), sockets: [head(4, PROX_FDTYPE_SOCKET) + short(vnode())]), [3], "no socket")
        XCTAssertTrue(ProcessHelperRecords.files(told([Data([1])]), sockets: nil) == nil && ProcessHelperRecords.sockets(told([file(4)])) == nil, "which does not say that it has none")
        XCTAssertEqual(ProcessHelperRecords.files(told([]), sockets: nil)?.files, [], "this does")
        XCTAssertTrue(ProcessHelperRecords.files(told([file(4) + Data(repeating: 1, count: 2_000)]), sockets: nil) == nil, "nothing to use")
        let odd = ProcessFileRows(ProcessHelperRecords.files(told([file(3, "/opt/a\u{202E}\nb")]), sockets: nil) ?? ProcessFileReading()).rows.first
        XCTAssertEqual(odd?.cells.dropFirst().first?.text, ProcessText.shown("/opt/a\u{202E}\nb"))
        XCTAssertFalse(odd?.cells.contains { $0.text.contains("\n") || $0.text.contains("\u{202E}") } ?? true)
    }

    func testSockets() throws {
        let reading = try XCTUnwrap(ProcessHelperRecords.sockets(told([socket(3), file(4), socket(5, port: 9_090), socket(6) + Data(repeating: 1, count: 2_000)], isCut: true)))
        XCTAssertEqual(reading.files.map(\.socket?.local?.port), [8_080, 9_090])
        XCTAssertEqual(reading.files.map(\.socket?.tcp), [.listen, .listen])
        XCTAssertTrue(reading.isCut)
        XCTAssertEqual(ProcessHelperRecords.sockets(told([]))?.files, [], "it has none")
    }

    func testACutListSaysSo() {
        func files(_ count: Int32, isCut: Bool) -> ProcessFileReading { ProcessHelperRecords.files(told((0..<count).map { file($0) }, isCut: isCut), sockets: nil) ?? ProcessFileReading() }
        XCTAssertEqual(ProcessFilesState(files(3, isCut: true)).status, "Showing 3 of more than 3 open: 3 files")
        XCTAssertEqual(ProcessFilesState(files(3, isCut: false)).status, "3 open: 3 files")
        let many = files(5_000, isCut: true), most = ProcessFileReading.most
        XCTAssertEqual([many.files.count, many.total], [most, 5_000])
        XCTAssertTrue(ProcessFilesState(many).status.hasPrefix("Showing \(most.formatted()) of more than \(5_000.formatted()) open"))
        var times = ProcessSocketTimes()
        let sockets = ProcessHelperRecords.sockets(told([socket(3)], isCut: true)) ?? ProcessFileReading()
        XCTAssertEqual(ProcessConnectionRows(sockets, &times, now: Date(), nil).state.status, "1 connection: 1 listening. Only the first 1 of more than 1 sockets are read")
    }

    /// A child of the test: the helper's own code and the app's own reading say the same. Failures name no path.
    func testTheHelpersRecordsOfAChildAreTheAppsOwnRows() throws {
        let child = try ProcessHelperChild("/bin/sh", ["-c", "exec 3</dev/null 4</usr/share/dict; cd /usr/lib; echo a; read x", "tool", "two words", ""])
        defer { child.end() }
        XCTAssertEqual(child.line(), "a")
        let id = try ProcessDetailSource.record(child.pid).get().id, source = ProcessDetailSource.live { _, _ in nil }
        try compare(id, source, ours: getpid())
        guard case .found(let ref) = ProcessRef.live(child.pid) else { return XCTFail("it is there") }
        let mine = try XCTUnwrap(ProcessHelperProgram.live(child.pid))
        XCTAssertEqual(mine, ProcessHelperProgram(pid: ref.pid, uniqueID: ref.uniqueID, pidVersion: ref.pidVersion))
        func answer(_ call: HelperCall) throws -> ProcessHelperAnswer { try self.answer(call, ours: getpid()) }
        XCTAssertTrue(ProcessHelperRecords.folder(try answer(.processDetails(ref)), of: child.pid) == source.folder(id).value, "folder")
        XCTAssertEqual(source.folder(id).value, "/usr/lib")
        XCTAssertTrue(ProcessHelperRecords.arguments(try answer(.processArguments(ref))) == source.arguments(id).value, "arguments")
        XCTAssertEqual(source.arguments(id).value?.list.suffix(3), ["tool", "two words", ""])
    }

    /// The test program itself has the kinds that a shell has not: a queue, shared memory, a semaphore, a socket that listens.
    func testTheHelpersRecordsOfOtherKinds() throws {
        let queue = kqueue(), listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { close(queue); close(listener) }
        var address = sockaddr_in()
        (address.sin_len, address.sin_family, address.sin_addr.s_addr) = (UInt8(MemoryLayout<sockaddr_in>.size), sa_family_t(AF_INET), UInt32(INADDR_LOOPBACK).bigEndian)
        XCTAssertEqual(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }, 0)
        XCTAssertEqual(Darwin.listen(listener, 1), 0)
        let name = "/3302.\(getpid())", shared = openShared(name, O_CREAT | O_RDWR, 0, 0, 0, 0, 0, 0, 0o600)
        defer { close(shared); shm_unlink(name) }
        let semaphore = try XCTUnwrap(openSemaphore(name, O_CREAT, 0, 0, 0, 0, 0, 0, 0o600, 1))
        defer { closeSemaphore(semaphore); unlinkSemaphore(name) }
        let id = try ProcessDetailSource.record(getpid()).get().id, source = ProcessDetailSource.live { _, _ in nil }
        let number = try XCTUnwrap(source.files(id).value?.files.first { $0.detail == .semaphore && $0.name == name }?.number)
        XCTAssertGreaterThanOrEqual(shared, 0)
        try compare(id, source, ours: 1, only: [queue, listener, shared, number])
    }

    private func answer(_ call: HelperCall, ours: Int32) throws -> ProcessHelperAnswer {
        let reading = ProcessHelperReads.read(call, ours: ours, person: getuid())
        let frame = try XCTUnwrap(HelperFrame.read(try XCTUnwrap(reading.data), call.name.limits))
        return ProcessHelperAnswer(result: reading.result.rawValue, entries: frame.entries, isCut: frame.isCut)
    }

    private func compare(_ id: ProcessIdentity, _ source: ProcessDetailSource, ours: Int32, only: [Int32]? = nil) throws {
        guard case .found(let ref) = ProcessRef.live(id.pid) else { return XCTFail("it is there") }
        func some(_ reading: ProcessFileReading?) -> [ProcessOpenFile] { reading?.files.filter { only?.contains($0.number) ?? true } ?? [] }
        let sockets = try answer(.sockets(ref), ours: ours), files = try answer(.openFiles(ref), ours: ours)
        let told = some(ProcessHelperRecords.files(files, sockets: sockets)), own = some(source.files(id).value)
        XCTAssertEqual(told.count, only?.count ?? own.count)
        XCTAssertGreaterThan(told.count, 1)
        XCTAssertTrue(told == own, "the rows differ")
        XCTAssertTrue(some(ProcessHelperRecords.sockets(sockets)) == some(source.sockets(id).value), "the sockets differ")
    }
}

/// #3302: when the helper is asked, and what each of its answers becomes. No helper runs.
final class ProcessHelperAskingTests: XCTestCase {
    private let id = ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0)
    private func folder(_ helper: Helper, _ pages: ProcessHelperPages? = nil, own: ProcessDetailAnswer<String> = .not(root),
                        isWanted: @escaping @Sendable () -> Bool = { true }) async -> ProcessDetailAnswer<String>? {
        await (pages ?? helper.pages()).folder(id, own, isWanted: isWanted)
    }

    func testTheNumbersAreTheHelpersOwn() {
        let ref = ProcessRef(pid: 7, uniqueID: 700, pidVersion: -3), values = ProcessHelperProgram(pid: 7, uniqueID: 700, pidVersion: -3).values
        func call(_ page: ProcessHelperPages.Page) -> HelperCall? { HelperCall(groups: HelperCall.reads, number: page.call, values: values) }
        XCTAssertEqual([call(.folder), call(.arguments), call(.files), call(.sockets)], [.processDetails(ref), .processArguments(ref), .openFiles(ref), .sockets(ref)])
        XCTAssertEqual([ProcessHelperPages.done, ProcessHelperPages.gone, ProcessHelperPages.protected],
                       [HelperResult.done, .gone, .protectedProgram].map(\.rawValue))
        XCTAssertTrue(ProcessHelperProgram.live(.max) == nil)
        XCTAssertTrue(ProcessHelperProgram.live(1) != nil, "macOS tells it of root's programs")
    }

    func testThePagesOwnAnswerWinsAndIsNeverAskedFor() async {
        let helper = Helper()
        helper.answers = [2: told([details(7, "/opt/told")])]
        for own in [ProcessDetailAnswer.given("/opt/own"), .not(.ended), .not(.refused), .late] {
            let answer = await folder(helper, own: own)
            XCTAssertEqual(answer, own)
        }
        XCTAssertEqual(helper.asked, [])
        let answer = await folder(helper)
        XCTAssertEqual(answer, .given("/opt/told"))
        helper.isOn = false
        let off = await folder(helper), none = await ProcessHelperPages(.none).folder(id, .not(root)) { true }
        XCTAssertEqual([off, none], [.not(root), .not(root)])
        XCTAssertEqual(helper.asked, [2])
    }

    func testEachResultHasItsWords() async {
        for result in HelperResult.allCases {
            let helper = Helper(), pages = helper.pages()
            helper.answers = [3: ProcessHelperAnswer(result: result.rawValue, entries: [Data("tool".utf8)])]
            let answer = await pages.arguments(id, .not(root)) { true }
            switch result {
            case .done: XCTAssertEqual(answer, .given(ProcessArguments(["tool"])))
            case .protectedProgram: XCTAssertEqual(answer, .not(.protected))
            default: XCTAssertEqual(answer, .not(root), "\(result)")
            }
            XCTAssertEqual(helper.asked.count, result == .gone ? 2 : 1, "\(result)")
        }
        XCTAssertEqual(ProcessGeneralContent.text(.protected), "Never shown: it is a password or security program")
        let helper = Helper(), none = await helper.pages().arguments(id, .not(root)) { true }
        XCTAssertEqual(none, .not(root), "no answer")
        helper.answers = [2: told([Data([1])])]
        let bad = await folder(helper)
        XCTAssertEqual(bad, .not(root), "nothing in it to use")
    }

    func testItEndsBetweenQuestionAndAnswer() async {
        for start in [nil, 11] {        // gone; or its number is another program's
            let helper = Helper()
            helper.answers = [2: told([details(7, "/opt/another")])]
            helper.onAsk = { _ in helper.become(7, start: start ?? 10, state: start == nil ? .zombie : .running) }
            let answer = await folder(helper)
            XCTAssertEqual(answer, .not(.ended))
            XCTAssertEqual(helper.asked.count, 1)
            helper.answers = [2: ProcessHelperAnswer(result: 9)]
            let gone = await folder(helper)
            XCTAssertEqual(gone, .not(.ended))
            XCTAssertEqual(helper.asked.count, 1, "its number is not asked about")
        }
    }

    func testAfterAnExecItIsAskedOnceMoreAndNotAThirdTime() async {
        let helper = Helper()
        helper.answers = [2: ProcessHelperAnswer(result: 9)]
        helper.onAsk = { count in
            helper.version += 1
            if count == 2 { helper.answers = [2: told([details(7, "/opt/new")])] }
        }
        let answer = await folder(helper)
        XCTAssertEqual(answer, .given("/opt/new"))
        XCTAssertEqual(helper.versions, [1, 2])
        helper.onAsk = { _ in helper.version += 1 }
        helper.answers = [2: ProcessHelperAnswer(result: 9)]
        let again = await folder(helper)
        XCTAssertEqual(again, .not(root))
        XCTAssertEqual(helper.asked.count, 4)
    }

    func testOffDuringAQuestion() async {
        let helper = Helper()
        helper.answers = [2: told([details(7, "/opt/told")])]
        helper.onAsk = { _ in helper.isOn = false }
        let answer = await folder(helper)
        XCTAssertEqual(answer, .not(root))
    }

    func testOneQuestionIsOutAndTheNextOneComesTwoSecondsLater() async {
        let helper = Helper(), pages = helper.pages()
        helper.answers = [2: told([details(7, "/opt/told")])]
        helper.isHeld = true
        let id = id
        let first = Task { await pages.folder(id, .not(root)) { true } }, second = Task { await pages.folder(id, .not(root)) { true } }
        await eventually("asked") { helper.asked.count == 1 }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(helper.asked.count, 1)
        helper.isHeld = false
        let both = [await first.value, await second.value]
        XCTAssertEqual(both, [.given("/opt/told"), .given("/opt/told")])
        XCTAssertEqual(helper.asked.count, 1)
        XCTAssertEqual(helper.waited, [])
        helper.time += 0.5
        _ = await folder(helper, pages)
        XCTAssertEqual(helper.waited, [1.5])
        XCTAssertEqual(helper.asked.count, 2)
        helper.time += 2
        _ = await folder(helper, pages)
        XCTAssertEqual(helper.waited, [1.5])
        for _ in 0..<2 { _ = await pages.arguments(id, .not(root)) { true } }
        XCTAssertEqual(helper.waited, [1.5], "a press does not wait")
        XCTAssertEqual(helper.asked, [2, 2, 2, 3, 3])
    }

    func testWhatNobodyWantsIsNotAskedAndNotGiven() async {
        let helper = Helper(), pages = helper.pages()
        helper.answers = [2: told([details(7, "/opt/told")])]
        let never = await folder(helper, pages, isWanted: { false })
        XCTAssertTrue(never == nil)
        XCTAssertEqual(helper.asked, [])
        let left = await folder(helper, pages, isWanted: { helper.asked.isEmpty })
        XCTAssertTrue(left == nil, "left during the question")
        XCTAssertEqual(helper.asked.count, 1)
    }

    func testTheSocketsOfTheFilesPageAreASecondQuestion() async {
        let helper = Helper()
        helper.answers = [4: told([file(3)]), 5: told([socket(4)])]
        _ = await helper.pages().files(id, .not(root)) { true }
        XCTAssertEqual(helper.asked, [4], "it has none")
        helper.answers[4] = told([file(3), head(4, PROX_FDTYPE_SOCKET)])
        let both = await helper.pages().files(id, .not(root)) { true }
        XCTAssertEqual(both?.value?.files.last?.socket?.local?.port, 8_080)
        XCTAssertEqual(helper.asked, [4, 4, 5])
        helper.answers[5] = nil
        let one = await helper.pages().files(id, .not(root)) { true }
        XCTAssertEqual(one?.value?.files.map(\.kind), [.file, .socket], "the files are there all the same")
        helper.answers[5] = told([socket(4)])
        let sockets = await helper.pages().sockets(id, .not(root)) { true }
        XCTAssertEqual(sockets?.value?.files.map(\.number), [4])
    }

    /// With the app's client as #3202 joins them: an answer after its limit is none, and does not become the next one's.
    func testAnAnswerAfterTheLimit() async {
        final class Wire: @unchecked Sendable {
            private let lock = NSLock()
            private var replies: [HelperLine.Reply] = []
            var count: Int { lock.withLock { replies.count } }
            func add(_ reply: @escaping HelperLine.Reply) { lock.withLock { replies.append(reply) } }
            func answer(_ data: Data) { lock.withLock { replies.first }?(0, data) }
        }
        let wire = Wire(), helper = Helper()
        let client = ProcessHelperClient(isOn: { true }, limit: 0.05, pause: 0) { _ in HelperLine(send: { _, reply in wire.add(reply) }, close: {}) }
        let source = ProcessHelperSource(isOn: { true }, numbers: { nil }, page: { number, values in
            guard let call = HelperCall(groups: HelperCall.reads, number: number, values: values), let reply = await client.ask(call) else { return nil }
            return ProcessHelperAnswer(result: reply.result.rawValue, entries: reply.answer?.entries ?? [], isCut: reply.answer?.isCut ?? false)
        }, end: {}, now: { helper.time })
        helper.become(7)
        let pages = ProcessHelperPages(source, record: { _ in helper.record.map { .success($0) } ?? .failure(POSIXError(.ESRCH)) },
                                       program: { ProcessHelperProgram(pid: $0, uniqueID: 700, pidVersion: 1) }, pause: { helper.time += $0 })
        let answer = await folder(helper, pages)
        XCTAssertEqual(answer, .not(root))
        var frame = HelperFrame.Writer(HelperCall.Name.processDetails.limits)
        XCTAssertTrue(details(7, "/opt/late").withUnsafeBytes { frame.add($0) })
        wire.answer(frame.data)
        let next = await folder(helper, pages)
        XCTAssertEqual(next, .not(root))
        XCTAssertEqual(wire.count, 2)
        client.end()
    }
}

/// #3302: the pages in their windows. None is shown, no real process is read, no helper runs.
@MainActor
final class ProcessHelperPagesTests: XCTestCase {
    private typealias Rig = ProcessFilesPageTests.Rig

    /// Another user's program: macOS tells its pages nothing.
    private func rig(_ helper: Helper?, _ page: ProcessPage) -> Rig {
        let r = Rig()
        r.page = page
        if let helper { r.helper = helper.pages() }
        (r.files.answer, r.sockets.answer, r.fake.folder, r.fake.arguments) = (.not(root), .not(root), .not(root), .not(root))
        addTeardownBlock { @MainActor in helper?.isHeld = false; helper?.held = []; r.done() }
        return r
    }
    private func open(_ r: Rig) throws -> ProcessDetailModel {
        XCTAssertTrue(r.windows.open(r.row) == nil)
        return try XCTUnwrap(r.windows.model(r.row.id))
    }
    private func answering(_ pid: Int32) -> Helper {
        let helper = Helper()
        helper.answers = [2: told([details(pid, "/opt/told")]), 3: told([Data("tool".utf8), Data("--key\n".utf8)], isCut: true), 4: told([file(3)]), 5: told([socket(4)])]
        return helper
    }

    func testEachPageShowsWhatTheHelperTells() async throws {
        let helper = Helper(), r = rig(helper, .files)
        helper.answers = answering(r.row.id.pid).answers
        let model = try open(r)
        await eventually("files") { model.live.files.status == "1 open: 1 file" }
        XCTAssertEqual(model.files.visible.map(\.path), ["/opt/example/a.txt"])
        model.turn(to: .connections)
        await eventually("connections") { model.live.connections.status == "1 connection: 1 listening" }
        model.turn(to: .general)
        await eventually("folder") { model.general.folder == "/opt/told" }
        XCTAssertFalse(helper.asked.contains(3), "the arguments wait for a press")
        XCTAssertEqual(model.arguments, .hidden)
        model.showArguments()
        await eventually("arguments") { model.arguments == .shown(["tool", "--key\\n"], isCut: true) }
        XCTAssertEqual(helper.asked.filter { $0 == 3 }.count, 1)
        model.hideArguments()
        helper.answers[3] = ProcessHelperAnswer(result: 12)
        model.showArguments()
        await eventually("protected") { model.arguments == .not("Never shown: it is a password or security program") }
    }

    /// As it was before there was a helper: off, and with none at all.
    func testWithoutAHelperEachPageIsAsBefore() async throws {
        let off = Helper()
        off.isOn = false
        for helper in [off, nil] {
            let r = rig(helper, .files), model = try open(r), words = "Not told: it belongs to root"
            await eventually("files") { model.live.files == .not(words) }
            model.turn(to: .connections)
            await eventually("connections") { model.live.connections == .not(words) }
            model.turn(to: .general)
            await eventually("folder") { model.general.folder == words }
            model.showArguments()
            await eventually("arguments") { model.arguments == .not(words) }
        }
        XCTAssertEqual(off.asked, [])
        XCTAssertFalse(ProcessDetailWindows().helper.source.isOn(), "the app has none")
    }

    func testAProgramOfThePersonIsNotAskedAbout() async throws {
        let helper = Helper(), r = rig(helper, .files)
        r.files.answer = .given(ProcessFileReading([ProcessOpenFile(3, .pipe)]))
        r.sockets.answer = .given(ProcessFileReading())
        r.fake.folder = .given("/Users/example")
        r.fake.arguments = .given(ProcessArguments(["tool"]))
        let model = try open(r)
        await eventually("files") { model.live.files.status == "1 open: 1 other" }
        model.turn(to: .connections)
        await eventually("connections") { model.live.connections.instead == "There are no network connections to display." }
        model.turn(to: .general)
        await eventually("folder") { model.general.folder == "/Users/example" }
        model.showArguments()
        await eventually("arguments") { model.arguments == .shown(["tool"], isCut: false) }
        XCTAssertEqual(helper.asked, [])
    }

    func testClosedWithAQuestionOut() async throws {
        for page in [ProcessPage.files, .connections, .general] {
            let helper = Helper(), r = rig(helper, page)
            helper.isHeld = true
            weak var model = try open(r)
            await eventually("asked") { helper.asked.count == 1 }
            r.windows.window(r.row.id)?.close()
            await eventually("no model is left, though the answer has not come") { model == nil }
            helper.isHeld = false
            await eventually("told to nobody") { helper.given == 1 }
        }
    }

    /// And with the arguments out: they go to no window.
    func testTheArgumentsOfAClosedOrLeftPage() async throws {
        let helper = answering(1), r = rig(helper, .files), model = try open(r)
        await eventually("files") { model.live.files.status == "1 open: 1 file" }
        model.turn(to: .general)
        await eventually("folder") { helper.asked.contains(2) }
        helper.isHeld = true
        model.showArguments()
        await eventually("asked") { helper.asked.contains(3) }
        model.turn(to: .statistics)
        helper.isHeld = false
        await eventually("left") { model.arguments == .hidden }
        model.turn(to: .general)
        helper.isHeld = true
        model.showArguments()
        await eventually("asked again") { helper.asked.filter { $0 == 3 }.count == 2 }
        r.windows.window(r.row.id)?.close()
        helper.isHeld = false
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(model.arguments, .hidden)
    }

    func testThePageLeftAndBackDuringAQuestion() async throws {
        for (page, call) in [(ProcessPage.files, UInt32(4)), (.connections, 5), (.general, 2)] {
            let helper = Helper(), r = rig(helper, page)
            helper.answers = answering(r.row.id.pid).answers
            helper.isHeld = true
            let model = try open(r)
            await eventually("asked") { helper.asked == [call] }
            model.turn(to: .statistics)
            model.turn(to: page)
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(helper.asked, [call], "one is out")
            helper.isHeld = false
            await eventually("the page has its answer") {
                switch page {
                case .files: model.live.files.status == "1 open: 1 file"
                case .connections: model.live.connections.status == "1 connection: 1 listening"
                default: model.general.folder == "/opt/told"
                }
            }
            XCTAssertEqual(helper.asked.filter { $0 == call }.count, 2, "asked for the new visit")
            XCTAssertEqual(helper.waited.count, 1, "and not sooner than after two seconds")
        }
    }

    func testACoveredWindowAndAnotherPageAskNothing() async throws {
        let helper = answering(1), r = rig(helper, .files), model = try open(r)
        await eventually("files") { model.live.files.status == "1 open: 1 file" }
        model.isCovered = true
        model.refreshNow()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(helper.asked, [4])
        model.isCovered = false
        await eventually("seen again") { helper.asked == [4, 4] && !model.isAskingFiles }
        model.turn(to: .statistics)
        await ProcessFilesPageTests.next(r, model)
        XCTAssertEqual(helper.asked, [4, 4])
    }

    func testAHelperThatNeverAnswersStopsNobodyElse() async throws {
        let helper = answering(1), silent = rig(helper, .files), other = rig(helper, .files), own = rig(helper, .files)
        helper.held = [UInt64(silent.row.id.pid)]
        own.files.answer = .given(ProcessFileReading([ProcessOpenFile(3, .pipe)]))
        let waiting = try open(silent)
        await eventually("asked") { helper.asked.count == 1 }
        let mine = try open(own), told = try open(other)
        await eventually("its own reading") { mine.live.files.status == "1 open: 1 other" }
        await eventually("another program") { told.live.files.status == "1 open: 1 file" }
        XCTAssertEqual(waiting.live.files, .late)
    }

    /// The comment of a program's window, the notes of the list and the keeper know only what macOS tells the app.
    func testNoNoteAsksForArguments() async throws {
        let helper = answering(7), store = ProcessNoteStore(file: nil), row = fakeProcess(7, name: "tool", path: "/opt/example/tool"), fake = DetailFake()
        (fake.arguments, fake.folder, fake.look) = (.not(root), .not(root), .there(row, parent: nil))
        let model = ProcessDetailModel(row: row, source: fake.source, helper: helper.pages(), icon: { _, _ in nil },
                                       signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }), notes: store, pause: { _ in try await fake.wait() })
        model.start()
        await eventually("the page") { helper.asked.contains(2) }
        model.note?.tick(true)
        await eventually("the comment's own reading") { model.note?.isAsking == false && model.note?.message == ProcessNoteEditor.noArguments }
        XCTAssertEqual(fake.count("arguments"), 1)
        model.stop()
        XCTAssertFalse(helper.asked.contains(3))
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/ProcessWindow")
        let window = try String(contentsOf: sources.appendingPathComponent("ProcessInspectorWindow.swift"), encoding: .utf8)
        XCTAssertTrue(window.contains("readArguments: ProcessDetailSource.live {"), "the list's notes and the keeper")
        XCTAssertFalse(window.contains("elper.arguments"))
    }
}

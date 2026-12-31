import AppKit
import Combine
import ProcessMemoryCore

/// #3485: looks through one library of the opened program at a time, when a person asks for it, once for each build id. What it
/// found is in memory only, and gone with the window of Process Lab. The windows and sheets that show something of it sit on a
/// seat: with the last one gone the reading ends, and while none can be seen it waits.
@MainActor
final class ProcessLabUses {
    typealias Run = ProcessLabFiles.Run
    enum State: Equatable {
        case never, there, stopped
        case reading(ProcessLabUsesProgress)
        case failed(String)
    }

    /// Asked by the threads that read.
    final class Gate: @unchecked Sendable {
        private let state = NSCondition()
        private var isOn = true, isShut: Bool
        private var last: ProcessLabUsesProgress?
        init(isShut: Bool) { self.isShut = isShut }
        /// Waits while nobody sees it; never on the main thread.
        var isWanted: Bool {
            state.withLock {
                while isOn, isShut, !Thread.isMainThread { state.wait() }
                return isOn
            }
        }
        func end() { change { isOn = false } }
        func shut(_ isShut: Bool) { change { self.isShut = isShut } }
        private func change(_ body: () -> Void) {
            state.withLock {
                body()
                state.broadcast()
            }
        }
        /// Only what is further than the last one.
        func isNews(_ new: ProcessLabUsesProgress) -> Bool {
            state.withLock {
                if let last, new.isBehind(last) { return false }
                last = new
                return true
            }
        }
    }

    /// Bytes that the libraries looked through take together. The last one stays whatever it takes.
    static let mostKept = 512 << 20

    let session: ProcessLabSession, locale: Locale
    /// After each change.
    let changed = PassthroughSubject<Void, Never>()
    /// Set by the window of Process Lab, as those of the window of the files.
    var onGo: ((UInt64) -> Void)?, onShowBytes: ((UInt64) -> Void)?
    let namesOf: (ProcessLabSession) -> ProgramNames?
    let run: Run
    private let open: ProcessLabLibrary.Open, mostKept: Int
    private var watch: AnyCancellable?
    /// The one asked for last stands last.
    private var kept: [ProcessLabLibrary] = []
    private var ends: [ProcessLabLibrary.Key: State] = [:]
    private var reading: (key: ProcessLabLibrary.Key, gate: Gate, progress: ProcessLabUsesProgress)?
    /// Goes up with each reading and each end: an answer to an older one does not count.
    private var turn = 0
    private var seats: [ObjectIdentifier: Bool] = [:]

    init(session: ProcessLabSession, locale: Locale? = nil, mostKept: Int = ProcessLabUses.mostKept,
         run: @escaping Run = { DispatchQueue.global(qos: .utility).async(execute: $0) },
         open: @escaping ProcessLabLibrary.Open = { ProcessLabDiskFile($0) },
         names: @escaping (ProcessLabSession) -> ProgramNames? = { $0.names }) {
        (self.session, self.locale, self.mostKept, self.run, self.open, namesOf) = (session, locale ?? session.panel.locale, mostKept, run, open, names)
        watch = session.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }
    }

    private func follow(_ state: ProcessLabSession.State) {
        switch state {
        case .opening:
            end()
            (kept, ends) = ([], [:])
            changed.send()
        case .over, .none:
            stop()
            // It is told a moment before it stands there.
            DispatchQueue.main.async { [weak self] in self?.changed.send() }
        case .open: break
        }
    }

    func close() {
        end()
        watch = nil
        (kept, ends, seats) = ([], [:], [:])
    }

    // MARK: who looks

    /// Say it again whenever that changes.
    func sit(_ one: AnyObject, isSeen: Bool) {
        seats[ObjectIdentifier(one)] = isSeen
        reading?.gate.shut(!seats.values.contains(true))
    }

    /// Its window is closed, or shows another library.
    func leave(_ one: AnyObject) {
        guard seats.removeValue(forKey: ObjectIdentifier(one)) != nil else { return }
        if seats.isEmpty { stop() } else { reading?.gate.shut(!seats.values.contains(true)) }
    }

    // MARK: the reading

    func state(of module: ProgramModule) -> State {
        let key = ProcessLabLibrary.Key(module)
        if let reading, reading.key == key { return .reading(reading.progress) }
        return kept.contains { $0.key == key } ? .there : ends[key] ?? .never
    }

    func library(_ module: ProgramModule) -> ProcessLabLibrary? {
        let key = ProcessLabLibrary.Key(module)
        guard let at = kept.firstIndex(where: { $0.key == key }) else { return nil }
        kept.append(kept.remove(at: at))
        return kept.last
    }

    /// In the status line of the window.
    var words: String? { reading.map(\.progress.words) }
    var isOver: Bool { session.state != .open }

    /// Another library ends the one before.
    func read(_ module: ProgramModule, _ names: ProgramNames) {
        let key = ProcessLabLibrary.Key(module)
        guard !isOver, seats.values.contains(true), reading?.key != key, !kept.contains(where: { $0.key == key }) else { return }
        if let reading { ends[reading.key] = .stopped }
        end()
        ends[key] = nil
        let gate = Gate(isShut: false), mine = turn, open = open
        reading = (key, gate, ProcessLabUsesProgress())
        run { [weak self] in
            let result = ProcessLabLibrary.read(module, names, open: open, isWanted: { gate.isWanted }, progress: { [weak self] new in
                guard gate.isNews(new) else { return }
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.go(on: new, mine) } }
            })
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.finish(result, key, mine) } }
        }
        changed.send()
    }

    func stop() {
        guard let reading else { return }
        ends[reading.key] = .stopped
        end()
        changed.send()
    }

    private func end() {
        turn += 1
        reading?.gate.end()
        reading = nil
    }

    private func go(on new: ProcessLabUsesProgress, _ from: Int) {
        guard turn == from, let old = reading?.progress, old.isBehind(new) else { return }
        reading?.progress = new
        changed.send()
    }

    private func finish(_ result: Result<ProcessLabLibrary, ProcessLabUsesFault>, _ key: ProcessLabLibrary.Key, _ from: Int) {
        guard turn == from else { return }
        end()
        switch result {
        case .success(let library):
            kept.append(library)
            while kept.count > 1, kept.reduce(0, { $0 + $1.bytes }) > mostKept { kept.removeFirst() }
        case .failure(.stopped): ends[key] = .stopped
        case .failure(let fault): ends[key] = .failed(fault.words)
        }
        changed.send()
    }

    // MARK: words

    func size(_ module: ProgramModule) -> String { Int64(clamping: ProcessLabLibrary.size(module)).formatted(.byteCount(style: .memory).locale(locale)) }
    func number(_ number: Int) -> String { number.formatted(.number.locale(locale)) }

    /// Whether "Used By" can say something of the address: it is in a loaded file, or the files were not read yet.
    func mayAsk(_ address: UInt64, _ names: ProgramNames? = nil) -> Bool {
        guard !isOver, let names = names ?? namesOf(session) else { return false }
        return names.modules.map { $0.module(at: address) != nil } ?? true
    }
}

/// A name for an address of the program, and for a function without one what the names call it: "sub_" and its place.
struct ProcessLabPlaceNames: Sendable, PointerMapPrivate {
    let view: ProgramNamesView, library: ProcessLabLibrary, shift: UInt64

    func name(of address: UInt64) -> String {
        guard let one = view.names(of: [address]).value.first else { return ProcessLabFiles.hex(address) }
        if one.near == nil, let function = library.uses.function(at: address &- shift) {
            let start = "sub_" + String(function.lowerBound &- library.base, radix: 16), offset = address &- shift &- function.lowerBound
            return offset == 0 ? start : start + "+" + PlaceText.hex(offset)
        }
        return ProcessLabFiles.cut(one.shown)
    }
}

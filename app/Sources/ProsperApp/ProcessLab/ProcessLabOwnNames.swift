import AppKit
import Combine
import ProcessMemoryCore

/// #3443: the names a person gave to addresses, for as long as the window of Process Lab is open. All work on them is done beside the
/// main thread, one piece after the other. It has no timer: the program is asked when something of it is on screen and something new is
/// wanted. No name, note or address leaves it but for the windows, the clipboard (marked) and the list's file.
@MainActor
final class ProcessLabOwnNames: ObservableObject {
    typealias Run = ProcessLabFiles.Run

    /// Reads of pointers one behind the other: brackets inside brackets, and names that lead to names.
    static let mostRounds = 64
    /// The list of files is not looked at again before.
    static let rest = 1.0

    @Published private(set) var names: OwnNames
    /// Entries of the opened file that could not be read. The next save drops them, so they are shown before.
    @Published private(set) var unread: [OwnNameLeft] = []
    private(set) var isUnreadSeen = false
    let locale: Locale
    let session: ProcessLabSession
    private(set) lazy var goTo = ProcessLabGoTo(self)

    /// #3461: the field of the window of the bytes.
    weak var goToOfBytes: ProcessLabGoTo?

    /// Set by the window of Process Lab: where an address is shown.
    var onGoTo: (UInt64) -> Void = { _ in }
    /// Set by the table of the results: selects the one at this place.
    var showHit: ((Int) -> Void)?
    /// The tables show names.
    var onChange: () -> Void = {}
    /// Another window reads the program's files too.
    var isReadElsewhere: () -> Bool = { false }

    private let run: Run, now: () -> Double, namesOf: (ProcessLabSession) -> ProgramNames?
    private var watches: Set<AnyCancellable> = []
    /// Goes up with each program: what is still under way for the one before does not count.
    private var era = 0
    private var program: OwnNameRun?, loaded: ProgramNames?, modules: ProgramModules?, files: ProcessLabFilesByName?
    private var isUnreadable = false, isTouched = false
    private var pointers: [UInt64: AddressPointer] = [:]
    private var lastLook = -Double.infinity, looking: Task<Void, Never>?

    init(session: ProcessLabSession, limits: OwnNamesLimits = OwnNamesLimits(), now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         run: @escaping Run = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) },
         names: @escaping (ProcessLabSession) -> ProgramNames? = { $0.names }) {
        (self.session, locale, self.now, self.run, namesOf) = (session, session.panel.locale, now, run, names)
        self.names = OwnNames(limits: limits)
        // Both are told a moment before they stand there.
        session.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }.store(in: &watches)
        session.$namesTurn.dropFirst().sink { [weak self] _ in DispatchQueue.main.async { self?.come() } }.store(in: &watches)
    }

    // MARK: the program

    private func follow(_ state: ProcessLabSession.State) {
        guard state == .open else { return leave() }
        DispatchQueue.main.async { [weak self] in self?.begin() }
    }

    private func begin() {
        guard session.state == .open, loaded == nil, let chosen = session.program, let started = chosen.id.startedMicroseconds else { return }
        era += 1
        (program, loaded) = (OwnNameRun(pid: chosen.id.pid, start: started), namesOf(session))
        lastLook = -.infinity
        settle()
        look()
    }

    private func leave() {
        guard program != nil || loaded != nil else { return }
        era += 1
        (program, loaded, modules, files, isUnreadable, pointers) = (nil, nil, nil, nil, false, [:])
        settle()
        goTo.askAgain()
        goToOfBytes?.askAgain()
    }

    /// The window of Process Lab is closed, and all with it.
    func close() {
        watches = []
        seen = []
        era += 1
        (program, loaded, modules, files, pointers) = (nil, nil, nil, nil, [:])
        goTo.leave()
    }

    /// `bytes`: only while something stands in its field.
    enum Window { case lab, names, bytes }
    private var seen: Set<Window> = []
    var isVisible: Bool { !seen.isEmpty }

    /// Something of this window can be seen. While nothing can, nothing is read.
    func set(_ window: Window, isVisible: Bool) {
        let before = self.isVisible
        if isVisible { seen.insert(window) } else { seen.remove(window) }
        look()
        guard before != self.isVisible else { return }
        if self.isVisible { settle() } else if !isReadElsewhere() { loaded?.leave() }
    }

    /// Who has no names and asks for none pays nothing: the tool has one queue.
    private var isWanted: Bool { isVisible && (names.count > 0 || goTo.isShown || seen.contains(.names) || seen.contains(.bytes)) }

    /// Asks the program for its files when the last answer is old. Never twice at once.
    func look() { if isWanted, looking == nil, now() - lastLook >= Self.rest { lookNow() } }
    private func lookNow() {
        guard let loaded else { return }
        lastLook = now()
        let mine = era
        looking = Task { [weak self] in
            _ = await self?.beside { loaded.look() }
            guard let self else { return }
            looking = nil
            if era == mine { come() } else { look() }
        }
    }
    /// Without the files no name can be given a place in one.
    private func filesAreKnown() async {
        guard modules == nil, !isUnreadable, isVisible else { return }
        if looking == nil { lookNow() }
        await looking?.value
    }

    /// Other files, or more of their names.
    func come() {
        guard let loaded else { return }
        if let new = loaded.modules, new.number != modules?.number { (modules, files) = (new, nil) }
        isUnreadable = modules == nil && (loaded.listState == .unreadable || loaded.listState == .gone)
        settle()
        // What a name meant can be another place now, also after an answer that seemed to be the last one.
        goTo.askAgain()
        goToOfBytes?.askAgain()
    }

    // MARK: one after the other

    private var isBusy = false, waiting: [CheckedContinuation<Void, Never>] = []
    private func enter() async {
        guard isBusy else { return isBusy = true }
        await withCheckedContinuation { waiting.append($0) }
    }
    /// The place goes to the next one.
    private func goOut() { if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() } }

    private func beside<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in run { done.resume(returning: work()) } }
    }

    private var isDue = false, settling: Task<Void, Never>?
    /// Soon, and once for many calls.
    private func settle() {
        isDue = true
        guard settling == nil else { return }
        settling = Task { [weak self] in
            while let self, isDue {
                isDue = false
                await workOut()
            }
            self?.settling = nil
        }
    }
    /// For the rows: nothing is under way.
    var isSettled: Bool { settling == nil && !isBusy && looking == nil }

    // MARK: working out

    private struct Ground: Equatable { let run: OwnNameRun?, number: UInt64? }
    private var grounded = Ground(run: nil, number: nil)

    private func ask(_ isWanted: @escaping @Sendable () -> Bool = { true }) -> ProcessLabAddressNames {
        ProcessLabAddressNames(isComing: program != nil && modules == nil && !isUnreadable, files: files, view: loaded?.view, pointers: pointers, isWanted: isWanted)
    }

    /// All address texts anew. `readsAgain`: with the bytes that stand there now; else those read before are good enough.
    func workOut(readsAgain: Bool = false) async {
        await enter()
        defer { goOut() }
        await workOutNow(readsAgain)
    }

    private func workOutNow(_ readsAgain: Bool) async {
        let mine = era
        if readsAgain { pointers = [:] }
        var new = names
        for round in 0..<Self.mostRounds {
            if let modules, files == nil {
                let made = await beside { ProcessLabFilesByName(modules) }
                guard era == mine else { return }
                if self.modules?.number == modules.number { files = made }
            }
            let before = new, ask = ask(), program = program, modules = modules
            // Without its files a number still counts for this run.
            let next = Ground(run: modules != nil || isUnreadable ? program : nil, number: modules?.number), isOther = next != grounded
            new = await beside {
                var names = before
                if isOther {
                    names.setGround(next.run.map { run in modules.map { OwnNameGround(run: run, modules: $0) } ?? OwnNameGround(run: run, libraries: []) })
                }
                names.workOut(with: ask, again: round == 0)
                return names
            }
            guard era == mine else { return }
            grounded = next
            want(ask.open.files)
            guard !ask.open.places.isEmpty, await read(ask.open.places) else { break }
        }
        guard era == mine else { return }
        take(new)
    }

    private func take(_ new: OwnNames) {
        names = new
        onChange()
    }

    /// The names of these files too, and those of the program's own ones. Only what nobody reads yet is asked for, so that an answer never
    /// leads to the same question.
    private func want(_ some: Set<ProgramModule.ID>, own: Bool = false) {
        guard isVisible, let loaded, let modules else { return }
        let more = own ? (modules.modules(in: .program) + modules.modules(in: .others)).map(\.id) : []
        let open = (more + some).filter { id in
            switch loaded.state(of: id) {
            case .notLoaded, .names(_, isAll: false, _): true
            default: false
            }
        }
        if !open.isEmpty { loaded.ask(for: open) }
    }

    /// False: nothing was read, and asking again is of no use now.
    private func read(_ places: Set<UInt64>) async -> Bool {
        guard isVisible, session.state == .open else { return false }
        let mine = era, all = places.filter { $0 <= .max - 8 }.sorted(), isIntel = modules?.main?.processor == .x86_64
        for place in places where place > .max - 8 { pointers[place] = .unreadable }
        guard !all.isEmpty else { return true }
        guard let values = await session.values(all.map { MemorySpot(address: $0, count: 8) }), era == mine else { return false }
        for (place, bytes) in zip(all, values) {
            guard let bytes, bytes.count == 8 else { pointers[place] = .unreadable; continue }
            let number = bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            // Above the highest place there is stands a signature; Intel has none.
            pointers[place] = .value(isIntel ? number : number & 0x7FFF_FFFF_FFFF)
        }
        return true
    }

    // MARK: an address text

    struct Answer: Sendable, PointerMapPrivate {
        let result: AddressResult, suggestions: AddressSuggestions?
        /// An own name in the text that is not here now. No other name may stand for it.
        let absent: (name: String, state: OwnNameState)?
    }

    /// `caret`: names that could stand there. `readsAgain`: with the bytes and own names of now.
    func answer(_ typed: String, caret: Int? = nil, readsAgain: Bool = false, _ wanted: ProcessLabFiles.Wanted = .init()) async -> Answer {
        look()
        await filesAreKnown()
        want([], own: true)
        if readsAgain { await workOut(readsAgain: true) }
        let text = AddressText(typed)
        var isLast = false
        while true {
            for _ in 0..<AddressText.depthLimit {
                let ask = ask { wanted.isOn }, names = names, isLastNow = isLast
                let made = await beside {
                    let all = OwnNamesAnswers(names, others: ask)
                    return Answer(result: text.workedOut(with: all), suggestions: caret.flatMap { text.suggestions(at: $0, with: all) }, absent: names.notHere(in: text))
                }
                want(ask.open.files)
                if isLastNow || ask.open.places.isEmpty || !wanted.isOn { return made }
                guard await read(ask.open.places) else { return made }
            }
            isLast = true
        }
    }

    // MARK: acts

    /// The refusal, in which case nothing was changed.
    private func act(_ body: @escaping @Sendable (inout OwnNames, any AddressNames) throws(OwnNameRefusal) -> Void) async -> OwnNameRefusal? {
        await filesAreKnown()
        await enter()
        defer { goOut() }
        if grounded != Ground(run: modules != nil || isUnreadable ? program : nil, number: modules?.number) { await workOutNow(false) }
        let before = names, ask = ask()
        let (new, why) = await beside { () -> (OwnNames, OwnNameRefusal?) in
            var names = before
            do throws(OwnNameRefusal) { try body(&names, ask) } catch { return (before, error) }
            names.workOut(with: ask)
            return (names, nil)
        }
        if let why { return why }
        isTouched = true
        take(new)
        if new.needsWork { settle() }
        return nil
    }

    /// Reads what the text needs first, since an address that is still loading is refused.
    func add(_ name: String, at text: String, note: String = "") async -> OwnNameRefusal? {
        _ = await answer(text)
        return await act { names, others throws(OwnNameRefusal) in try names.add(name, at: text, note: note, with: others) }
    }
    func add(_ name: String, at address: UInt64, note: String = "") async -> OwnNameRefusal? {
        await act { names, _ throws(OwnNameRefusal) in try names.add(name, at: address, note: note) }
    }
    func rename(_ id: OwnNameID, to name: String) async -> OwnNameRefusal? {
        await act { names, _ throws(OwnNameRefusal) in try names.rename(id, to: name) }
    }
    /// Name and note in one press; the note only when the name was taken.
    func change(_ id: OwnNameID, name: String, note: String) async -> OwnNameRefusal? {
        if let why = await rename(id, to: name) { return why }
        return await setNote([id], note)
    }
    func setPlace(_ id: OwnNameID, to text: String) async -> OwnNameRefusal? {
        _ = await answer(text)
        return await act { names, others throws(OwnNameRefusal) in try names.setPlace(id, to: text, with: others) }
    }
    func setNote(_ ids: Set<OwnNameID>, _ note: String) async -> OwnNameRefusal? {
        await act { names, _ throws(OwnNameRefusal) in try names.setNote(ids, note) }
    }
    func setColor(_ ids: Set<OwnNameID>, _ color: KeptColor?) async -> OwnNameRefusal? {
        await act { names, _ throws(OwnNameRefusal) in try names.setColor(ids, color) }
    }
    /// "Use It Here".
    func confirm(_ ids: Set<OwnNameID>) async -> OwnNameRefusal? {
        await act { names, others throws(OwnNameRefusal) in try names.confirm(ids, with: others) }
    }
    func delete(_ ids: Set<OwnNameID>) async -> OwnNameRefusal? {
        await act { names, _ throws(OwnNameRefusal) in try names.delete(ids) }
    }
    func deleteAll() async -> OwnNameRefusal? {
        await act { names, _ throws(OwnNameRefusal) in try names.deleteAll() }
    }
    func step(back: Bool) async {
        _ = await act { names, _ throws(OwnNameRefusal) in _ = back ? names.undo() : names.redo() }
    }

    // MARK: from a name to its place

    /// The only way to an address that is written to or gone to through a name: its pointers are read anew right before.
    func addressNow(_ id: OwnNameID) async -> UInt64? {
        await workOut(readsAgain: true)
        return names.mayBeWritten(id)
    }

    /// Nil: it went there. Else why not.
    func go(_ id: OwnNameID) async -> String? {
        guard let address = await addressNow(id) else { return names.state(of: id).flatMap(words) ?? OwnNamesWords.refusal(.noSuchName, locale: locale) }
        onGoTo(address)
        return nil
    }

    /// Beside a name; nil: it is simply here.
    func words(_ state: OwnNameState) -> String? {
        if state == .noProgram, program != nil { return "The files of the program are still being read." }
        return OwnNamesWords.state(state, locale: locale)
    }

    /// For the tables: the first own name of exactly this address, cleaned.
    func shown(at address: UInt64) -> String? {
        guard names.count > 0, let id = names.names(at: address).first, let name = names[id]?.name else { return nil }
        return KeptTableWords.clean(ImageReadable.shown(name))
    }

    // MARK: a name for an address

    /// What the field comes with: `wish`, or the function there, or the address, as a name that is still free.
    func proposal(for address: UInt64, _ wish: String = "") -> String {
        var name = wish
        if (try? OwnNameRule(name)) == nil {
            let near = loaded?.view.names(of: [address]).value.first?.near
            let function = near.map { ImageReadable.text($0.name.name) + ($0.offset == 0 ? "" : "_" + PlaceText.hex($0.offset)) }
            name = function.flatMap { try? OwnNameRule($0) }?.name ?? "place_" + PlaceText.hex(address)
        }
        name = (try? OwnNameRule(name))?.name ?? "place"
        guard names.id(of: name) != nil else { return name }
        let start = String(name.unicodeScalars.prefix(OwnNameRule.lengthLimit - 8))
        return (2...names.count + 2).lazy.map { "\(start)_\($0)" }.first { self.names.id(of: $0) == nil } ?? name
    }

    // MARK: the file (#3444)

    enum ForFile {
        /// Hand over nil: the file's own part goes back as it was, unread entries included.
        case asItWas
        case names(OwnNames)
        /// Show this first and call `unreadWasSeen`: saving now would drop these entries.
        case sayFirst(String)
    }

    /// What a save hands to `KeptFile(names:)`.
    var forFile: ForFile {
        if unread.isEmpty { return .names(names) }
        if !isTouched { return .asItWas }
        return isUnreadSeen ? .names(names) : .sayFirst(unreadWords ?? "")
    }

    /// The names of an opened file take the place of all there are, as one act.
    func open(_ part: OwnNamesPart) async -> OwnNameRefusal? {
        if let why = await act({ names, _ throws(OwnNameRefusal) in try names.open(part) }) { return why }
        (unread, isUnreadSeen, isTouched) = (part.left, false, false)
        return nil
    }

    /// Those of a file that is added. `OwnNamesWords.question` says what to ask when some are there with another place.
    func merged(with part: OwnNamesPart) throws(OwnNameRefusal) -> OwnNamesMerge { try names.merged(with: part) }
    func merge(_ plan: OwnNamesMerge, left: [OwnNameLeft], _ choice: OwnNamesMerge.Choice = .mine) async -> OwnNameRefusal? {
        if let why = await act({ names, _ throws(OwnNameRefusal) in try names.merge(plan, choice) }) { return why }
        if !left.isEmpty { (unread, isUnreadSeen) = (unread + left, false) }
        return nil
    }

    /// The file was saved with these names: the entries are not in it any more.
    func wasSaved() { if isUnreadSeen { unread = [] } }

    var unreadWords: String? { OwnNamesWords.left(unread.count, locale: locale) }
    /// One line each, so many at most.
    func unreadLines(_ most: Int = 100) -> [String] { unread.prefix(most).map { KeptTableWords.clean(OwnNamesWords.left($0, locale: locale)) } }
    func unreadWasSeen() { if !unread.isEmpty { isUnreadSeen = true } }
}

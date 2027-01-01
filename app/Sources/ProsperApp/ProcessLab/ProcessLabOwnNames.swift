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
    /// #3454: what a file has to do with them.
    @Published private(set) var file = InFile()
    let locale: Locale
    let session: ProcessLabSession
    private(set) lazy var goTo = ProcessLabGoTo(self)

    /// #3461: the field of the window of the bytes.
    weak var goToOfBytes: ProcessLabGoTo?
    /// #3481: that of the window of the code.
    weak var goToOfCode: ProcessLabGoTo?
    /// #3502: that of the window of the picture.
    weak var goToOfPicture: ProcessLabGoTo?
    /// #3497: that of the window of the ways.
    weak var goToOfPaths: ProcessLabGoTo?

    /// Set by the window of Process Lab: where an address is shown.
    var onGoTo: (UInt64) -> Void = { _ in }
    /// Set by the table of the results: selects the one at this place.
    var showHit: ((Int) -> Void)?
    /// The tables show names.
    var onChange: () -> Void = {}
    /// #3454: the names are others now, by an act of the person or its undo.
    var onEdit: () -> Void = {}
    /// Another window reads the program's files too.
    var isReadElsewhere: () -> Bool = { false }

    private let run: Run, now: () -> Double, namesOf: (ProcessLabSession) -> ProgramNames?
    private var watches: Set<AnyCancellable> = []
    /// Goes up with each program: what is still under way for the one before does not count.
    private var era = 0
    /// #3529: a sheet keeps it, and hands it over with what was typed.
    private(set) var program: OwnNameRun?
    private var loaded: ProgramNames?, modules: ProgramModules?, files: ProcessLabFilesByName?
    private var isUnreadable = false
    private var pointers: [UInt64: AddressPointer] = [:]
    private var lastLook = -Double.infinity, looking: Task<Void, Never>?

    init(session: ProcessLabSession, limits: OwnNamesLimits = OwnNamesLimits(), now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         run: @escaping Run = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) },
         names: @escaping (ProcessLabSession) -> ProgramNames? = { $0.names }) {
        (self.session, locale, self.now, self.run, namesOf) = (session, session.locale, now, run, names)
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
        lookAgain()
        settle()
        goTo.askAgain()
        goToOfBytes?.askAgain()
        goToOfCode?.askAgain()
        goToOfPicture?.askAgain()
        goToOfPaths?.askAgain()
    }

    /// The window of Process Lab is closed, and all with it.
    func close() {
        watches = []
        seen = []
        era += 1
        (program, loaded, modules, files, pointers) = (nil, nil, nil, nil, [:])
        lookAgain()
        goTo.leave()
    }

    /// #3497: the files of the program as they were last read; nil: not yet.
    var knownModules: ProgramModules? { modules }

    /// `bytes`, `code`, `picture`, `paths`: only while something stands in their fields. `sheet`: that of a name or a note, which needs to know the place.
    /// `script` (#3545): a script that asked for a name, until it ends.
    enum Window { case lab, names, bytes, code, picture, paths, sheet, script }
    var scripts = 0 { didSet { set(.script, isVisible: scripts > 0) } }
    private var seen: Set<Window> = []
    var isVisible: Bool { !seen.isEmpty }

    /// Something of this window can be seen. While nothing can, nothing is read.
    func set(_ window: Window, isVisible: Bool) {
        let before = self.isVisible
        if isVisible { seen.insert(window) } else { seen.remove(window) }
        look()
        guard before != self.isVisible else { return }
        if self.isVisible { settle() } else {
            if !isReadElsewhere() { loaded?.leave() }
            lookAgain()
        }
    }

    /// Who has no names and asks for none pays nothing: the tool has one queue.
    private var isWanted: Bool { isVisible && (names.count > 0 || goTo.isShown || !seen.isDisjoint(with: [.names, .bytes, .code, .picture, .paths, .sheet, .script])) }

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
        lookAgain()
        settle()
        // What a name meant can be another place now, also after an answer that seemed to be the last one.
        goTo.askAgain()
        goToOfBytes?.askAgain()
        goToOfCode?.askAgain()
        goToOfPicture?.askAgain()
        goToOfPaths?.askAgain()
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
    /// Nil: the names have come from elsewhere and know no program yet.
    private var grounded: Ground? = Ground(run: nil, number: nil)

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
        let mine = era, list = books
        if readsAgain { pointers = [:] }
        var new = names
        for round in 0..<Self.mostRounds {
            if let modules, files == nil {
                let made = await beside { ProcessLabFilesByName(modules) }
                guard era == mine, books == list else { return }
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
            guard era == mine, books == list else { return }
            grounded = next
            want(ask.open.files)
            guard !ask.open.places.isEmpty, await read(ask.open.places) else { break }
        }
        guard era == mine, books == list else { return }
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

    /// #3545: what this address is called, for a script: an own name, else the nearest name before it, else its file, each with the
    /// distance. Nil: none of them, or not known yet. Not cleaned.
    func name(near address: UInt64) async -> String? {
        look()
        await filesAreKnown()
        if let id = names.names(at: address).first, let own = names[id]?.name, !own.isEmpty { return own }
        guard let loaded else { return nil }
        let mine = era
        while true {
            let found = await beside { loaded.view.names(of: [address]).value.first }
            guard era == mine, let found, let module = found.module else { return nil }
            want([module])
            // A script asks once: the names of this file are on their way, and then its answer is another one.
            if isVisible, case .loading = loaded.state(of: module) {
                await withCheckedContinuation { expecting.append($0) }
                continue
            }
            guard let near = found.near else { return PlaceText.whole(found.place) }
            return ImageReadable.text(near.name.name) + (near.offset == 0 ? "" : "+" + PlaceText.hex(near.offset))
        }
    }
    private var expecting: [CheckedContinuation<Void, Never>] = []
    private func lookAgain() {
        let all = expecting
        expecting = []
        for one in all { one.resume() }
    }
    /// #3545: what the program was built for, as it runs.
    func processor() async -> ImageProcessor? {
        look()
        await filesAreKnown()
        return modules?.main?.processor
    }

    // MARK: acts

    private var acting = 0, idle: [CheckedContinuation<Void, Never>] = []
    /// #3454: an act is under way, from its first question on. Whoever saves or closes waits for `acted`.
    var isActing: Bool { acting > 0 }
    func acted() async { while isActing { await withCheckedContinuation { idle.append($0) } } }
    private func ended() {
        acting -= 1
        guard acting == 0 else { return }
        let all = idle
        idle = []
        for one in all { one.resume() }
    }

    /// The refusal, in which case nothing was changed. `together`: what has to happen in the same moment; false: then the names stay too.
    /// `run`: the program it was meant for; nil: for whichever is open.
    private func act(in run: OwnNameRun? = nil, together: () -> Bool = { true }, _ body: @escaping @Sendable (inout OwnNames, any AddressNames) throws(OwnNameRefusal) -> Void) async -> OwnNameRefusal? {
        acting += 1
        defer { ended() }
        let list = books
        await filesAreKnown()
        await enter()
        defer { goOut() }
        if grounded != Ground(run: modules != nil || isUnreadable ? program : nil, number: modules?.number) { await workOutNow(false) }
        // Another list was opened, or came back by an undo: the act was not meant for it.
        guard books == list else { return .outdated }
        // #3529: looked at here, behind all waiting. With no program at all the act says so itself.
        if let run, let program, program != run { return .otherProgram }
        let before = names, ask = ask()
        let (new, part, why) = await beside { () -> (OwnNames, OwnNamesPart?, OwnNameRefusal?) in
            var names = before
            do throws(OwnNameRefusal) { try body(&names, ask) } catch { return (before, nil, error) }
            names.workOut(with: ask)
            return (names, OwnNamesPart(names), nil)
        }
        if let why { return why }
        guard books == list, together() else { return .outdated }
        if let part { file.part = part }
        take(new)
        onEdit()
        if new.needsWork { settle() }
        return nil
    }

    /// Reads what the text needs first, since an address that is still loading is refused.
    func add(_ name: String, at text: String, note: String = "", in run: OwnNameRun? = nil) async -> OwnNameRefusal? {
        acting += 1
        defer { ended() }
        _ = await answer(text)
        return await act(in: run) { names, others throws(OwnNameRefusal) in try names.add(name, at: text, note: note, with: others) }
    }
    func add(_ name: String, at address: UInt64, note: String = "", in run: OwnNameRun? = nil) async -> OwnNameRefusal? {
        await act(in: run) { names, _ throws(OwnNameRefusal) in try names.add(name, at: address, note: note) }
    }
    func rename(_ id: OwnNameID, to name: String, in run: OwnNameRun? = nil) async -> OwnNameRefusal? {
        await act(in: run) { names, _ throws(OwnNameRefusal) in try names.rename(id, to: name) }
    }
    /// Name and note in one press; the note only when the name was taken. #3504: with a note the name can be empty.
    func change(_ id: OwnNameID, name: String, note: String, in run: OwnNameRun? = nil) async -> OwnNameRefusal? {
        if OwnName.isBlank(name) {
            guard !OwnName.isBlank(note) else { return .empty }
            return await act(in: run) { names, _ throws(OwnNameRefusal) in
                try names.setNote([id], note)
                try names.rename(id, to: "")
            }
        }
        acting += 1
        defer { ended() }
        if let why = await rename(id, to: name, in: run) { return why }
        return await setNote([id], note, in: run)
    }
    func setPlace(_ id: OwnNameID, to text: String) async -> OwnNameRefusal? {
        acting += 1
        defer { ended() }
        _ = await answer(text)
        return await act { names, others throws(OwnNameRefusal) in try names.setPlace(id, to: text, with: others) }
    }
    func setNote(_ ids: Set<OwnNameID>, _ note: String, in run: OwnNameRun? = nil) async -> OwnNameRefusal? {
        await act(in: run) { names, _ throws(OwnNameRefusal) in try names.setNote(ids, note) }
    }
    func setColor(_ ids: Set<OwnNameID>, _ color: KeptColor?) async -> OwnNameRefusal? {
        await act { names, _ throws(OwnNameRefusal) in try names.setColor(ids, color) }
    }
    /// "Use It Here".
    func confirm(_ ids: Set<OwnNameID>) async -> OwnNameRefusal? {
        await act { names, others throws(OwnNameRefusal) in try names.confirm(ids, with: others) }
    }
    func delete(_ ids: Set<OwnNameID>, in run: OwnNameRun? = nil) async -> OwnNameRefusal? {
        await act(in: run) { names, _ throws(OwnNameRefusal) in try names.delete(ids) }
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
        guard names.count > 0, let id = names.names(at: address).first, let name = names[id]?.name, !name.isEmpty else { return nil }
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

    // MARK: the file (#3444, #3454)

    /// What a file has to do with the names of now.
    struct InFile: Equatable, Sendable, PointerMapPrivate {
        /// The names as a file would hold them now. Made with each act, so that nobody waits for 100,000 of them.
        fileprivate(set) var part = OwnNamesPart(OwnNames())
        /// Those of the file that was opened or saved. Nil: another file was added since.
        fileprivate(set) var saved: OwnNamesPart? = OwnNamesPart(OwnNames())
        /// Entries that could not be read. A save after an act drops them, so they are shown before.
        fileprivate(set) var unread = OwnNamesPart(OwnNames())
        /// The file has something else there than a list of names.
        fileprivate(set) var isOther = false
        fileprivate(set) var isSeen = false

        var isWhole: Bool { unread.left.isEmpty && !isOther }

        /// The file was saved with these names and nothing else: what could not be read is not in it any more.
        mutating func wasSaved(_ names: OwnNamesPart) { (saved, unread, isOther, isSeen) = (names, OwnNamesPart(OwnNames()), false, false) }
    }

    /// The names of one list, whole: with their own undo, and with what its file could not say.
    struct Book: Sendable, PointerMapPrivate {
        fileprivate(set) var names: OwnNames
        var file = InFile()

        /// Of a file that was read. It takes its time with many names: not for the main thread. `first`: from `reserve`.
        init(_ list: KeptFile, limits: OwnNamesLimits = OwnNamesLimits(), first: UInt64) {
            let part = list.frame.names
            (file.unread, file.isOther) = (part.unread, list.hasOtherNames)
            do throws(OwnNameRefusal) { names = try OwnNames(part, limits: limits, first: first) } catch {
                // More than there can be; the reader has the same limit. The file keeps them all.
                (names, file.isOther) = (OwnNames(limits: limits), true)
            }
            file.part = OwnNamesPart(names)
            file.saved = file.part
        }
        fileprivate init(_ names: OwnNames, _ file: InFile) { (self.names, self.file) = (names, file) }
    }

    /// Goes up with each list of names that takes the place of another. An act or a working out for the one before does not count.
    private var books: UInt64 = 0, reserved: UInt64 = 0
    /// The numbers of the names of the next book: none of them was given in another one.
    func reserve() -> UInt64 {
        reserved += 1
        return reserved << 32
    }

    var book: Book { Book(names, file) }
    /// These take the place of all there are, at once. Where their addresses are is worked out after it.
    func take(_ new: Book) {
        books += 1
        grounded = nil
        file = new.file
        take(new.names)
        settle()
    }

    enum ForFile {
        /// The file's own part goes back as it was, unread entries included.
        case asItWas
        case names(OwnNames)
        /// Show this first and call `unreadWasSeen`: saving now would drop these entries.
        case sayFirst(String)
    }

    var forFile: ForFile {
        if file.isWhole { return .names(names) }
        if file.saved == file.part { return .asItWas }
        return file.isSeen ? .names(names) : .sayFirst(unreadWords ?? "")
    }

    /// Into the file of the list. `isSaving`: without what could not be read, once the person has seen that; then it gives the names
    /// that a `wasSaved` is for.
    @discardableResult
    func put(into list: inout KeptFile, isSaving: Bool = false) -> OwnNamesPart? {
        switch forFile {
        case .asItWas: return nil
        case .names where isSaving:
            list.take(file.part)
            return file.part
        case .names, .sayFirst:
            list.take(file.part.joining(unread: file.unread), keepsOther: file.isOther)
            return nil
        }
    }

    /// What a file that is added will do. `OwnNamesWords.question` says what to ask when some are there with another place.
    func merged(with part: OwnNamesPart) async -> Result<OwnNamesMerge, OwnNameRefusal> {
        let names = names
        return await beside {
            do throws(OwnNameRefusal) { return .success(try names.merged(with: part)) } catch { return .failure(error) }
        }
    }
    /// `unread`, `isOther`: of that file too. `together`: as for each act.
    func merge(_ plan: OwnNamesMerge, unread: OwnNamesPart, isOther: Bool = false, _ choice: OwnNamesMerge.Choice = .mine, together: () -> Bool = { true }) async -> OwnNameRefusal? {
        await act(together: {
            guard together() else { return false }
            var new = file
            (new.saved, new.unread, new.isOther) = (nil, new.unread.joining(unread: unread), new.isOther || isOther)
            if isOther || new.unread != file.unread { new.isSeen = false }
            file = new
            return true
        }, { names, _ throws(OwnNameRefusal) in try names.merge(plan, choice) })
    }

    /// The file was saved with these names, which `put` gave.
    func wasSaved(_ names: OwnNamesPart) { file.wasSaved(names) }

    var isUnreadSeen: Bool { file.isSeen }
    static let other = "The names in the file are written in a way that this Prosper cannot read."
    var unreadWords: String? {
        let words = [file.isOther ? Self.other : nil, OwnNamesWords.left(file.unread.left.count, locale: locale)].compactMap { $0 }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
    /// One line each, so many at most.
    func unreadLines(_ most: Int = 100) -> [String] { file.unread.left.prefix(most).map { KeptTableWords.clean(OwnNamesWords.left($0, locale: locale)) } }
    func unreadWasSeen() { if !file.isWhole { file.isSeen = true } }
}

import AppKit
import Combine
import Foundation
import ProcessMemoryCore
import StatsCore

/// #3617: the saved starts of one window: where everything in the program lay at earlier runs of it, so that ways can be searched for that hold in
/// all of them, and checked again in the next. The files are open and have no name; this holds them and never reads them. They stay when the program
/// goes, and are gone with `forget`, with the window and with Prosper. Addresses go to the window only. What the window draws is `line`.
@MainActor
final class ProcessLabStarts: ObservableObject {
    /// Of one window, and bytes of all of them together.
    static let most = 4, mostBytes: UInt64 = 20 << 30

    struct Start: PointerMapPrivate {
        let run: ProcessIdentity, at: Date, address: UInt64, file: any MemoryStartFile
        /// What stood in the field.
        let typed: String
        /// The map has the data of macOS' libraries. All have to be alike, else every way through them would go.
        let inApple: Bool
        /// The tool does not take it any more.
        var isRefused = false
    }
    /// A list of ways and in which starts each of them held.
    struct Ways {
        /// nil: it lies in the tool only, and goes with it.
        let file: (any MemoryStartFile)?
        let count: UInt64, depth: Int, runs: Set<ProcessIdentity>
    }
    enum Work: Equatable { case none, saving, searching, checking(MemoryPathsCheckProgress?), taking }
    enum SearchEnd { case found(MemoryPathsFound), failed, refused }

    // MARK: what the window draws

    enum State: CaseIterable {
        case nothing, saving, searching, checking, taking, opening
        case waitsForRestart, ended, needsAddress, ready, several, mayCheck, checked, noneLeft, otherProgram, otherVersion, sameStart, full, noRoom, refused
    }
    enum Act: Equatable {
        case save, search, forget, check, keep, showAll, openAgain, cancel
        /// What it does.
        var help: String {
            switch self {
            case .save: ProcessLabStarts.whatSavingIsFor
            case .search: "Searches for ways that hold in all saved starts"
            case .forget: "Frees the space of the saved starts. They cannot be had back."
            case .check: "Keeps the ways that lead to the address in the field now"
            case .keep: "Goes on with these ways only"
            case .showAll: "Shows the ways from before the check again"
            case .openAgain: "Opens the program that was started again. You are asked first."
            case .cancel: "Ends this. The saved starts stay (Escape)."
            }
        }
    }
    struct Button: Equatable {
        let act: Act, title: String
        /// Why it is grey; nil: it is not.
        let whyNot: String?
        var hint: String { whyNot ?? act.help }
    }
    struct Saved: Equatable, PointerMapPrivate { let time: String, address: String, spoken: String }
    struct Line: Equatable, PointerMapPrivate {
        let state: State, sentence: String, buttons: [Button]
        /// Each saved start, in the order of time.
        let starts: [Saved]
        /// Why the last press came to nothing.
        let note: String?
        /// Before the first start is saved there is no line, only the button beside the map.
        var isShown: Bool { !starts.isEmpty }
        /// All that is said.
        var words: String { (note.map { $0 + " " } ?? "") + sentence }
        /// What is said beside the map while there is no line; nil: nothing but what the map says.
        var besideMap: String? { isShown ? nil : state == .nothing ? note : words }
        /// The whole of it with each start, also where it is cut: for the mouse, and for VoiceOver.
        var hint: String { ([words] + starts.map(\.spoken)).joined(separator: "\n") }
        var spoken: String { ([words] + starts.map { $0.spoken + "." }).joined(separator: " ") }
    }
    nonisolated static let whatSavingIsFor = "Saves where everything lies now. After the program starts again, Prosper can tell which ways still hold."

    @Published private(set) var starts: [Start] = []
    /// What was found with the starts, or kept after a check.
    @Published private(set) var list: Ways?
    /// What a check left of `list`, until the person decides.
    @Published private(set) var checked: Ways?
    @Published private(set) var work = Work.none
    @Published private(set) var note: String?
    @Published private var hasNoRoom = false
    /// At least one of the starts of the last search was of another version.
    @Published private(set) var isOtherBuild = false
    @Published private var isListRefused = false
    /// #3616, #3628: the program is another version than the one the ways were found in.
    @Published private var isListOfOther = false
    /// #3628: the starts of the search that was stopped, the one it searched first; none: that was one without starts.
    private(set) var restRuns: [ProcessIdentity] = []
    /// #3682: as `restRuns`, of the search that runs in the tool. Forget Starts leaves it: the end that is on its way may still tell of a rest, and
    /// then it is known that this is one of starts that are gone.
    private var searchedRuns: [ProcessIdentity] = []

    /// #3618: the end of a saving, a search or a check, for VoiceOver. Only while the window can be seen.
    var speak: (String) -> Void = {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
    /// #3618: whether the line waits on screen for the program to start again. The window of Process Lab reads the list of programs then, without
    /// which "Open Again" would never hear of the new start while that window is covered.
    var onWait: (Bool) -> Void = { _ in }
    private var waits = false { didSet { if waits != oldValue { onWait(waits) } } }

    private let session: ProcessLabSession
    private weak var paths: ProcessLabPaths?
    private var watches: Set<AnyCancellable> = []
    /// Of all that is saved. By the path that macOS gives for the running program; the name is for the sentence only, cleaned.
    private var program: (path: String, name: String)?
    /// Goes up with every end of a work and with every program: an answer to what was asked before changes nothing, and a file in it is closed.
    private var turn = 0
    /// The tool searches with the starts: what it has found by a cancel stays.
    private var isFinding = false
    /// The check is over, and only the file of what it left is on its way: there is nothing to cancel any more.
    private var isKeeping = false
    /// The tool has `checked`, or else `list`; and whether that was tried by itself since the program was opened.
    private var isHandedIn = false, wasTried = false
    /// The list on screen came from an earlier start, or a check made it of such a one. The tool lets go of it with the starts.
    private var isTaken = false
    /// #3687: the tool has let go of the list that stands again when it refuses the search that runs.
    private var isShownGone = false

    private var door: ProcessLabStartsDoor { session.startsDoor }
    private var locale: Locale { session.locale }

    init(_ session: ProcessLabSession) { self.session = session }

    func attach(_ paths: ProcessLabPaths) {
        self.paths = paths
        for one in [paths.objectWillChange.eraseToAnyPublisher(), paths.goTo.objectWillChange.eraseToAnyPublisher(), session.$openAgain.map { _ in () }.eraseToAnyPublisher()] {
            one.sink { [weak self] in self?.objectWillChange.send() }.store(in: &watches)
        }
        session.$state.sink { [weak self] in self?.lookForRestart($0) }.store(in: &watches)     // told a moment before it stands there
    }

    // MARK: where it stands

    var isBusy: Bool { work != .none }
    var size: UInt64 { Self.sum(starts) }
    private static func sum(_ starts: [Start]) -> UInt64 {
        starts.reduce(0) { sum, one in
            let (next, isOver) = sum.addingReportingOverflow(one.file.size)
            return isOver ? .max : next
        }
    }
    private var run: ProcessIdentity? { session.state == .open ? session.program?.id : nil }
    private var isOurs: Bool { program == nil || program?.path == session.program?.path }
    private var here: Start? { starts.first { $0.run == run } }
    private var isOpen: Bool { session.state == .open && paths?.stand == .open }
    private var hasAddress: Bool { paths?.goTo.text.contains { !$0.isWhitespace } ?? false }

    /// "each held in 2 starts", to stand behind the number of ways; nil: nothing is known of them but the start that runs.
    var heldWords: String? {
        guard let ways = checked ?? list, ways.count > 0, ways.runs.count > 1 else { return nil }
        let count = ways.runs.count
        return (ways.count == 1 ? "" : "each ") + "held in \(number(UInt64(count))) starts"
    }

    private static let busy = "Wait until it is done, or cancel it"
    private var whyNotNow: String? {
        if !isOpen { return "Open a program first" }
        if !isOurs { return otherWords }
        return isBusy || paths?.isBusy == true ? Self.busy : nil
    }
    private var whyNotAddress: String? {
        guard let goTo = paths?.goTo, hasAddress else { return "Type the address first" }
        return goTo.isWrong ? goTo.said : nil
    }

    static let moves = "macOS runs this app from a temporary place. Move it to Applications first."
    static let tooLarge = "The saved starts would be larger than 20 GB together. Forget them and save fewer."
    private static let mostWords = "\(most) starts are saved, which is the most."

    var whyNotSave: String? {
        if let no = whyNotNow { return no }
        if session.program?.path.contains("/AppTranslocation/") == true { return Self.moves }
        if starts.count >= Self.most, here == nil { return Self.mostWords }
        return whyNotAddress
    }
    var whyNotSearch: String? {
        if let no = whyNotNow { return no }
        if here == nil { return "Save this start first" }
        if starts.count < 2 { return "Save another start first" }
        return paths?.read.wrong.isEmpty == true ? nil : "Something in the options is wrong"
    }
    var whyNotCheck: String? {
        if let no = whyNotNow { return no }
        guard let ways = checked ?? list, ways.file != nil else { return "There are no ways to check" }
        // Found or checked in this very start: they all lead there, or the person has just been told which do.
        if let run, ways.runs.contains(run) { return "Start the program again first" }
        return whyNotAddress
    }

    // MARK: what one can do

    func press(_ act: Act) {
        switch act {
        case .save: save()
        case .search: search()
        case .forget: forget()
        case .check: check()
        case .keep: keep()
        case .showAll: showAll()
        case .openAgain: openAgain()
        case .cancel: cancel()
        }
    }

    private func begin(_ new: Work) -> Int {
        turn += 1
        (work, note, hasNoRoom) = (new, nil, false)
        return turn
    }
    private func end(_ words: String? = nil) {
        turn += 1
        (work, isFinding, isKeeping) = (.none, false, false)
        if let words { note = words }
    }
    /// As `end`, for one that the person neither cancelled at once nor forgot, and that no end of the program took away.
    private func done(_ words: String? = nil) {
        let was = work
        end(words)
        switch was {
        case .none, .taking: return
        case .saving, .searching, .checking: break
        }
        guard paths?.isVisible == true else { return }
        speak((was == .searching && list != nil ? paths.map { $0.countWords + ". " } ?? "" : "") + line.words)
    }

    /// A new map, always: the pointers move, and an old one may not know the address. It is saved for this start and this address; one that was
    /// saved in this start goes.
    func save() {
        guard whyNotSave == nil, let paths, let program = session.program else { return }
        let mine = begin(.saving), typed = paths.goTo.text, inApple = starts.first { $0.run != program.id }?.inApple ?? paths.form.inApple
        paths.workOut { [weak self] address in
            guard let self, turn == mine else { return }
            guard let address else { return end() }        // the field says why
            paths.makeMap(inApple: inApple) { [weak self] isThere in
                guard let self, turn == mine else { return }
                guard isThere, case .there(let map) = session.pointersMap else {
                    hasNoRoom = session.mapWasFull
                    return done()
                }
                guard fits(map.size, program.id) else { return done(Self.tooLarge) }
                Task { [weak self] in await self?.hand(Start.Plan(program: program, address: address, typed: typed, inApple: inApple), mine) }
            }
        }
    }
    private func hand(_ plan: Start.Plan, _ mine: Int) async {
        let answer = await door.handMap(plan.address)
        guard turn == mine else { return }
        switch answer {
        case .success(let file)?:
            guard fits(file.size, plan.program.id) else { return done(Self.tooLarge) }
            guard starts.count < Self.most || here != nil else { return done(Self.mostWords) }
            starts.removeAll { $0.run == plan.program.id }
            starts.append(Start(run: plan.program.id, at: session.mapMadeAt ?? Date(), address: plan.address, file: file, typed: plan.typed, inApple: plan.inApple))
            program = (plan.program.path, paths?.program ?? "")
            done()
        case .failure(let no)?: done(no.words ?? MemoryNo.cannotHand.words)
        case nil: end()
        }
    }
    /// Beside those of other starts.
    private func fits(_ size: UInt64, _ run: ProcessIdentity) -> Bool {
        let others = Self.sum(starts.filter { $0.run != run })
        return others <= Self.mostBytes && size <= Self.mostBytes - others
    }

    /// The ways to the address that was saved for this start, which hold in all others too. What stands in the field does not count.
    func search() {
        guard whyNotSearch == nil, let paths, let here else { return }
        let mine = begin(.searching), others = starts.filter { $0.run != here.run }, settings = paths.read.settings
        isOtherBuild = false
        let go: @MainActor () -> Void = { [weak self] in Task { [weak self] in await self?.compare(here, others, mine) { $0.find(here.address, settings, starts: $1) } } }
        if paths.hasMap(inApple: here.inApple) { return go() }
        paths.makeMap(inApple: here.inApple) { [weak self] isThere in
            guard let self, turn == mine else { return }
            if isThere { go() } else { done() }
        }
    }
    /// #3628: whether the starts of the stopped search are all still there, for it goes on with the same ones.
    var canGoOn: Bool { restRuns.allSatisfy { run in starts.contains { $0.run == run } } }
    /// The tool let go of the starts when the search stopped, so they are handed over once more, and compared anew.
    func goOn() {
        guard whyNotNow == nil, canGoOn, let first = restRuns.first, let here, here.run == first else { return }
        let mine = begin(.searching), others = restRuns.dropFirst().compactMap { run in starts.first { $0.run == run } }
        isOtherBuild = false
        Task { [weak self] in await self?.compare(here, others, mine) { $0.findMore(starts: $1) } }
    }

    private func compare(_ here: Start, _ others: [Start], _ mine: Int, _ find: @MainActor (ProcessLabPaths, [Int]) -> Void) async {
        guard turn == mine else { return }      // cancelled at once: what the tool is handed now nobody would let go of
        for (index, one) in others.enumerated() {
            let answer = await door.takeStart(index + 1, address: one.address, one.file)
            guard turn == mine else { return }
            switch answer {
            case .success(let isOther)?: if isOther { isOtherBuild = true }
            case .failure(let no)?:
                door.letGo()
                if no == .cannotTake { for place in starts.indices where starts[place].run == one.run { starts[place].isRefused = true } }
                return done(no.words)
            case nil: return end()
            }
        }
        (isFinding, searchedRuns) = (true, [here.run] + others.map(\.run))
        if let paths { find(paths, Array(1..<others.count + 1)) }
    }

    /// Of every search of the window, also of one without starts.
    func searchEnded(_ how: SearchEnd) {
        let wasMine = isFinding, searched = searchedRuns
        (isFinding, searchedRuns) = (false, [])
        let isGone = isShownGone
        isShownGone = false
        if case .refused = how {
            if isGone { dropShown() }
            // The tool has what it had. The starts that it took were for this search.
            if wasMine {
                door.letGo()
                done()
            }
            return
        }
        (list, checked, isListRefused, isListOfOther, isHandedIn, isTaken, restRuns) = (nil, nil, false, false, false, false, searched)
        guard wasMine else { return }
        // A search that did not even begin leaves the starts in the tool.
        guard case .found(let found) = how else {
            door.letGo()
            return done()
        }
        let runs = Set(starts.map(\.run)), depth = paths?.depth ?? 0, mine = turn
        Task { [weak self] in
            guard let self else { return }
            // At once: the program can end at any time, and the ways go with the tool.
            let answer = await door.handPaths()
            guard turn == mine else { return }
            keepList(answer) { self.list = Ways(file: $0, count: found.count, depth: depth, runs: runs) }
        }
    }
    private func keepList(_ answer: Result<any MemoryStartFile, MemoryNo>?, _ put: ((any MemoryStartFile)?) -> Void) {
        switch answer {
        case .success(let file)?: put(file)
        case .failure?: put(nil)
        case nil: return end()
        }
        isHandedIn = true
        if case .failure? = answer { done("The ways could not be saved, so they go with the program.") } else { done() }
    }

    /// Keeps the ways that lead to the address in the field now. Only the person knows it, so this is never done by itself. What was there before
    /// stays until they decide.
    func check() {
        guard whyNotCheck == nil, let paths else { return }
        if checked != nil { keep() }
        guard let run, let list, let file = list.file else { return }
        let mine = begin(.checking(nil))
        paths.workOut { [weak self] address in
            guard let self, turn == mine else { return }
            guard let address else { return end() }
            Task { [weak self] in
                guard let self, turn == mine else { return }
                if !isHandedIn { guard await take(file, depthOf: list, mine) else { return } }
                // Not `list`: whoever waits for the end of the check would hold its file open.
                // A start counts once, however often it is checked in.
                let (depth, runs) = (list.depth, list.runs.union([run]))
                door.check(address, progress: { [weak self] now in if let self, turn == mine { work = .checking(now) } }, end: { [weak self] how in
                    guard let self, turn == mine else { return }
                    switch how {
                    case .done(let new)?:
                        isKeeping = true
                        Task { [weak self] in await self?.keepChecked(new, depth, runs, mine) }
                    case .stopped(let words)?: done(words)
                    case nil: end()
                    }
                })
            }
        }
    }
    private func keepChecked(_ new: MemoryPathsChecked, _ depth: Int, _ runs: Set<ProcessIdentity>, _ mine: Int) async {
        // The starts were forgotten, or the program went, since the tool said so.
        guard turn == mine else { return }
        paths?.showOther(MemoryPathsFound(count: new.kept, end: .done, missing: new.missing, changed: new.changed), depth: depth)
        guard new.kept > 0 else {
            (checked, isHandedIn) = (Ways(file: nil, count: 0, depth: depth, runs: runs), true)
            return done()
        }
        let answer = await door.handPaths()
        guard turn == mine else { return }
        keepList(answer) { self.checked = Ways(file: $0, count: new.kept, depth: depth, runs: runs) }
    }

    /// What the check left is the list from now on.
    func keep() {
        guard !isBusy, let new = checked, new.count > 0 else { return }
        (list, checked, note) = (new, nil, nil)
    }

    /// The list before the check.
    func showAll() {
        guard whyNotNow == nil, checked != nil, let list, let file = list.file else { return }
        let mine = begin(.taking)
        Task { [weak self] in
            guard let self, await take(file, depthOf: list, mine) else { return }
            checked = nil
            end()
        }
    }

    private func take(_ file: any MemoryStartFile, depthOf ways: Ways, _ mine: Int) async -> Bool {
        guard turn == mine else { return false }        // cancelled at once: the tool keeps what it has
        let shown = session.pathsTurn, answer = await door.takePaths(file)
        if case .success? = answer, turn != mine || session.pathsTurn != shown {
            // It was done before the cancel came, or a search began meanwhile: nobody wants the new list, and the one that was on screen is not in
            // the tool any more. #3687: what came on screen since is no part of this, and stays.
            if turn == mine { end() }
            if work == .none { door.letGo() }
            if session.pathsTurn == shown || session.isFinding {
                isHandedIn = false
                dropShown()
            }
            return false
        }
        guard turn == mine else { return false }
        switch answer {
        case .success(let new)?:
            (isHandedIn, isTaken, isListOfOther) = (true, true, new.isOtherBuild)
            session.hasOtherPaths(new.found)
            paths?.showOther(new.found, depth: new.depth)
            return true
        case .failure(let no)?:
            isListRefused = no == .cannotTake
            done(no.words)
        case nil: end()
        }
        return false
    }

    func openAgain() { session.openItAgain() }

    /// What runs for the starts, and nothing else. What has ended by itself meanwhile stays.
    func cancel() {
        switch work {
        case .none: break
        case .saving:
            end()
            paths?.cancelWork()
        case .searching:
            if isFinding { paths?.cancelWork() } else {
                end()
                paths?.cancelWork()
                door.letGo()
            }
        case .checking where isKeeping: break
        case .checking:
            if door.isChecking { door.cancel() } else { stopTaking() }
        case .taking: stopTaking()
        }
    }
    private func stopTaking() {
        end()
        door.cancel()
    }

    /// Nothing of any start stays, in here and in the tool. Ways that were found in this start without handing a list in stay on screen.
    func forget() {
        let wasWorking = work, hadTaken = isTaken
        end()
        switch wasWorking {
        case .none: break
        case .saving, .searching: paths?.cancelWork()
        case .checking, .taking: door.isChecking ? door.giveUp() : door.cancel()
        }
        drop()
        guard session.state == .open else { return }
        door.letGo(restToo: true)
        if hadTaken || wasWorking == .taking { dropShown() }
    }
    /// #3687: while a search runs nothing of that list is on screen, and what the search finds is no part of it.
    private func dropShown() {
        guard !session.isFinding else { return isShownGone = true }
        session.hasOtherPaths(nil)
        paths?.dropShown()
    }
    private func drop() {
        (starts, list, checked, program) = ([], nil, nil, nil)
        (note, hasNoRoom, isOtherBuild, isListRefused, isListOfOther, isHandedIn, isTaken) = (nil, false, false, false, false, false, false)
        lookForRestart()
    }

    // MARK: from the window

    /// The starts stay, and so does a check that waits for the person. Without a way left there is nothing to decide.
    func programGone() {
        end()
        (note, hasNoRoom, isOtherBuild, isListOfOther, isHandedIn, wasTried, isTaken, isShownGone, restRuns, searchedRuns) = (nil, false, false, false, false, false, false, false, [], [])
        if checked?.file == nil { checked = nil }
    }
    func programBegan() { look() }

    /// The ways of the earlier start are handed in once when something of the window can be seen: the rows show where each leads now.
    func look() {
        lookForRestart()
        guard let paths, paths.isVisible, isOpen, isOurs, !isBusy, !paths.isBusy, !isHandedIn, !wasTried, let ways = checked ?? list, let file = ways.file else { return }
        wasTried = true
        let mine = begin(.taking)
        Task { [weak self] in if let self, await take(file, depthOf: ways, mine) { end() } }
    }

    private func lookForRestart(_ state: ProcessLabSession.State? = nil) {
        waits = !starts.isEmpty && paths?.isVisible == true && (state ?? session.state) == .over
    }

    /// With the window of Process Lab, which is closed too when the lab is switched off and when Prosper ends.
    func close() {
        forget()
        watches = []
    }

    // MARK: words

    private func number(_ count: UInt64) -> String { Int(clamping: count).formatted(.number.locale(locale)) }
    private func saved(_ count: Int) -> String { count == 1 ? "1 start is saved" : "\(count) starts are saved" }
    private var otherWords: String { "The saved starts are of \(program?.name ?? ""), not of this program." }

    private func button(_ act: Act) -> Button {
        switch act {
        case .save: Button(act: act, title: "Save This Start", whyNot: whyNotSave)
        case .search: Button(act: act, title: "Search With \(starts.count) Starts", whyNot: whyNotSearch)
        case .forget: Button(act: act, title: "Forget Starts", whyNot: nil)
        case .check: Button(act: act, title: "Check Again", whyNot: whyNotCheck)
        case .keep: Button(act: act, title: "Keep These", whyNot: nil)
        case .showAll: Button(act: act, title: "Show All Again", whyNot: whyNotNow)
        case .openAgain: Button(act: act, title: "Open Again\u{2026}", whyNot: session.openAgain == nil ? "Start the program first" : nil)
        case .cancel: Button(act: act, title: "Cancel", whyNot: nil)
        }
    }

    var line: Line {
        let (state, sentence, acts) = told
        let isFull = hasNoRoom && !isBusy
        return Line(state: isFull ? .noRoom : state, sentence: isFull ? "There is not enough free space to save this start." : sentence, buttons: acts.map(button), starts: starts.map { one in
            let time = one.at.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)), address = "0x" + PlaceText.hex(one.address)
            return Saved(time: time, address: address, spoken: "Start of \(time), address \(address)")
        }, note: note)
    }

    private var updated: String { isListOfOther ? " The program was updated since." : "" }
    private var told: (State, String, [Act]) {
        switch work {
        case .none: break
        case .saving: return (.saving, paths?.isBusy == true ? paths?.progress ?? "" : "Saving this start\u{2026}", [.cancel])
        case .searching: return (.searching, paths?.isBusy == true ? paths?.progress ?? "" : "Comparing with the saved starts\u{2026}", [.cancel])
        case .checking(let now): return (.checking, checkWords(now), [.cancel])
        case .taking: return (.taking, "Following the ways in this start\u{2026}", [.cancel])
        }
        if starts.isEmpty, list == nil {
            return (.nothing, Self.whatSavingIsFor, [.save])
        }
        if session.state == .opening { return (.opening, "Prosper is opening the program. \(saved(starts.count)).", [.forget]) }
        guard isOpen else { return (.ended, "The program has ended. \(saved(starts.count)). Start it again and open it here; Prosper asks you as before.", [.openAgain, .forget]) }
        if !isOurs { return (.otherProgram, otherWords, [.forget]) }
        if isListRefused || starts.contains(where: \.isRefused) { return (.refused, MemoryNo.cannotTake.words ?? "", [.forget]) }
        if let checked, let list {
            guard checked.count > 0 else { return (.noneLeft, "None of the \(number(list.count)) ways leads to this address. Check that it is the right one.\(updated)", [.showAll]) }
            let held = number(UInt64(checked.runs.count))
            let words = checked.count == 1 ? "1 of \(number(list.count)) ways still holds. It has held in \(held) starts." : "\(number(checked.count)) of \(number(list.count)) ways still hold. They have held in \(held) starts."
            return (.checked, words + updated, [.keep, .showAll])
        }
        if let list, list.count > 0, list.file != nil, let run, !list.runs.contains(run) {
            return (.mayCheck, "These ways held in \(number(UInt64(list.runs.count))) starts.\(updated) Find the value again and check them.", [.check])
        }
        if let here {
            if hasAddress, paths?.goTo.text != here.typed { return (.sameStart, "This start is saved already. Saving again replaces it.", [.save]) }
            guard starts.count > 1 else { return (.waitsForRestart, "This start is saved. Quit the program and start it again, then open it here.", [.forget]) }
            if isOtherBuild { return (.otherVersion, "The program was updated since. Fewer ways may be found.", [.search, .forget]) }
            return (.several, "\(starts.count) starts saved, \(Int64(clamping: size).formatted(.byteCount(style: .file).locale(locale))).", [.search, .forget])
        }
        if starts.count >= Self.most { return (.full, Self.mostWords, [.forget]) }
        if !hasAddress { return (.needsAddress, "Find the value again, then choose Find Ways to This Address.", [.save]) }
        return (.ready, starts.count == 1 ? "Save this start too, and Prosper can compare both." : "Save this start too, and Prosper can compare all of them.", [.save])
    }

    private func checkWords(_ now: MemoryPathsCheckProgress?) -> String {
        guard let now, now.all > 0 else { return "Checking the ways\u{2026}" }
        return "Checking the ways: \(Int(min(1, Double(now.done) / Double(now.all)) * 100))%, \(number(now.kept)) still hold"
    }
}

extension ProcessLabStarts.Start {
    /// What is known before there is a file.
    struct Plan { let program: ProcessLabChoice, address: UInt64, typed: String, inApple: Bool }
}

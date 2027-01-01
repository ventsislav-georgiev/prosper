import AppKit
import Combine
import ProcessMemoryCore

/// #3445: the window of the bytes: which place of the opened program it shows, and the ways to another one. The bytes go to the
/// window and, by Copy, to the clipboard with the mark that nobody should keep them; nowhere else. They are let go with the program.
@MainActor
final class ProcessLabBytes: ObservableObject, ProcessLabBytesPlaces {
    enum Stand: Equatable { case none, opening, open, over }
    /// Places that Back knows at most.
    static let mostPlaces = 100
    static let nothing = "Nothing that can be read lies at"
    /// #3462: the list of the regions is not whole.
    static let unsure = "It is not known whether anything lies at"

    let locale: Locale, find: ProcessLabBytesFind, marks: ProcessLabBytesMarks
    @Published private(set) var stand = Stand.none
    /// Cleaned. Empty: no program was opened.
    @Published private(set) var program = ""
    /// nil: there are no bytes to show; `instead` says why.
    @Published private(set) var view: ByteViewModel?
    /// #3461: the view beside it, with whether both scroll together and what differs.
    @Published private(set) var pair: ProcessLabBytesPair?
    /// #3461: the ways to a place, Find and the bookmarks are of the second view.
    @Published private(set) var isSecond = false
    var active: ByteViewModel? { isSecond ? pair?.second : view }
    /// #3461: the text of the field, with own names, functions and files, as in the window of the lab.
    let goTo: ProcessLabGoTo
    /// #3461: a digit was typed without the yes for changing. The line that says so goes with the yes.
    @Published private(set) var isLocked = false
    @Published private(set) var changing: ProcessLabChanging?
    /// #3461: the byte that fills the selection is being typed.
    @Published var filling: String?
    var undoManager: () -> UndoManager? = { nil }
    @Published private(set) var instead = ProcessLabView.none
    /// Below the field: a mistake, or what became of the last press.
    @Published private(set) var message: String?
    /// Of the chosen byte, or of the first one on screen.
    @Published private(set) var info = ""
    @Published private(set) var back: [ByteViewModel.Place] = []
    @Published private(set) var forward: [ByteViewModel.Place] = []
    /// #3446: opens the map of the regions; nil: there is none yet, and no button.
    @Published var showRegions: (() -> Void)?
    /// #3453: opens the window of structures at this address.
    var showStructure: ((UInt64) -> Void)?
    /// #3481: opens the window of the code at this address.
    var showCode: ((UInt64) -> Void)?
    /// #3502: opens the picture at this address.
    var showPicture: ((UInt64) -> Void)?
    /// #3531: opens the sheet that saves these bytes.
    var saveMemory: ((ClosedRange<UInt64>) -> Void)?
    /// #3532: the sheets that write into the program. nil: the items are not there.
    var loadMemory: (() -> Void)?, fillMemory: ((ClosedRange<UInt64>) -> Void)?
    /// #3490: a file was dropped here.
    var onOpenFile: (URL) -> Void = { _ in }

    // Seams.
    var popUp: (NSMenu, NSView) -> Void = { menu, view in menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view) }
    var made: (ByteViewModel) -> Void = { _ in }

    private let session: ProcessLabSession, clock: ProcessLabClock, now: () -> Double
    private let sourceOf: (ProcessLabSession) -> (any ProcessLabBytesMemory)?, libraries: () -> PlaceLibraries?, own: ProcessLabOwnNames
    private weak var hand: ProcessLabHand?
    /// #3461: the last writes, for the undo.
    private var writes: [ProcessLabBytesWrite] = []
    static let mostWrites = 100
    /// #3461: back and forward of the view that is not active.
    private var ways: (back: [ByteViewModel.Place], forward: [ByteViewModel.Place]) = ([], [])
    private var watches: Set<AnyCancellable> = []
    private var source: (any ProcessLabBytesMemory)?, regions: ByteRegions?, watch: AnyCancellable?
    /// Goes up with each program, and with each way to another place: what an older one still finds does not count.
    private var turn = 0, jumpTurn = 0
    private var pending: (address: UInt64, ofScript: Bool)?, lastPath: String?
    /// #3545: a way of the person that has not arrived: a Go To that is worked out, or regions that are read again for it.
    private var ownWay: Int?
    private var jumping: Task<Void, Never>?

    init(session: ProcessLabSession, libraries: @escaping () -> PlaceLibraries?, locale: Locale? = nil, clock: ProcessLabClock = .live,
         now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         source: @escaping (ProcessLabSession) -> (any ProcessLabBytesMemory)? = { $0.byteSource.map(ProcessLabBytesSource.init) },
         own: ProcessLabOwnNames? = nil, hand: ProcessLabHand? = nil) {
        (self.session, self.libraries, self.locale, self.clock, self.now, sourceOf, self.hand) = (session, libraries, locale ?? session.panel.locale, clock, now, source, hand)
        self.own = own ?? ProcessLabOwnNames(session: session)
        goTo = ProcessLabGoTo(self.own, stays: true)
        find = ProcessLabBytesFind(locale: self.locale, now: now)
        marks = ProcessLabBytesMarks()
        find.onHit = { [weak self] in self?.go(to: $0) }
        find.onGone = { [weak self] in self?.gone() }
        self.own.goToOfBytes = goTo
        marks.manager = { [weak self] in self?.undoManager() }
        goTo.$text.removeDuplicates().sink { [weak self] text in
            self?.asks(text)
            self?.say(nil)
        }.store(in: &watches)
        session.$changing.removeDuplicates().sink { [weak self] _ in DispatchQueue.main.async { self?.lookAtChanging() } }.store(in: &watches)
        // Told a moment before it stands there.
        watch = session.$state.removeDuplicates().sink { [weak self] state in
            self?.follow(state)
            DispatchQueue.main.async { [weak self] in self?.settle() }
        }
    }

    // MARK: the program

    private func follow(_ state: ProcessLabSession.State) {
        if state != .open { leave() }
        stand = switch state {
        case .none: .none
        case .opening: .opening
        case .open: .open
        case .over: .over
        }
    }

    private func settle() {
        switch stand {
        case .open: begin()
        case .opening: instead = session.words ?? "Prosper is opening the program."
        case .over: instead = [session.words ?? "The program has ended.", "Its bytes are no longer shown here."].joined(separator: " ")
        case .none: instead = session.words ?? ProcessLabView.none
        }
    }

    private func begin() {
        guard session.state == .open, source == nil, let new = sourceOf(session) else { return }
        let name = ProcessText.shown(session.program?.name ?? ""), path = session.program?.path
        // The bookmarks are of one program; started again it has the same files.
        if path != lastPath { marks.forget() }
        (source, program, lastPath, instead) = (new, name.isEmpty ? "Without a name" : name, path, "Reading\u{2026}")
        let mine = turn
        Task { [weak self] in
            let found = await new.regions()
            guard let self, turn == mine else { return }
            guard let found else { return gone() }
            regions = found
            guard let first = found.all.first else { return instead = "Nothing of this program can be read." }
            let view = newView(new)
            let start = libraries()?.entries.first(where: \.isProgram)?.start
            view.go(to: ByteViewModel.Place(top: start.flatMap { found.region(at: $0) == nil ? nil : $0 } ?? first.memory.start, selection: nil))
            self.view = view
            lookAtChanging()
            find.begin(new)
            look()
            if let (address, ofScript) = pending {
                if ofScript { if let why = showForScript(address) { say(why) } } else { show(address) }
            }
            pending = nil
        }
    }

    private func newView(_ source: any ProcessLabBytesMemory) -> ByteViewModel {
        let view = ByteViewModel(span: 0...BytePointer.last, source: source, locale: locale, clock: clock, now: now)
        view.onPlace = { [weak self] in self?.look() }
        view.onGone = { [weak self] in self?.gone() }
        view.more = { [weak self] in self?.entries() ?? [] }
        view.onFollow = { [weak self] in self?.follow(at: $0 & ~7) }
        view.onStructure = { [weak self] in self?.showStructure?($0) }
        view.onKeys = { [weak self, weak view] in if let self, let view { activate(view === pair?.second) } }
        view.onFill = { [weak self] in self?.filling = "" }
        if hand != nil {
            view.mayType = { [weak self] in self?.mayType() ?? false }
            view.write = { [weak self] piece, done in self?.write(piece, done) }
        }
        made(view)
        return view
    }

    /// Without a word of the session yet: it says the reason a moment later.
    private func gone() {
        guard source != nil else { return }
        leave()
        (stand, instead) = (.over, "The program has ended. Its bytes are no longer shown here.")
    }

    /// The bytes, and all that was made of them.
    private func leave() {
        turn += 1
        jumpTurn += 1
        jumping?.cancel()
        for write in writes { write.forget() }
        writes = []
        view?.end()
        pair?.end()
        (pair, isSecond, ways, filling, isLocked, changing) = (nil, false, ([], []), nil, false, nil)
        goTo.leave()
        find.end()
        (source, regions, view, jumping, info, back, forward, pending, scripts) = (nil, nil, nil, nil, "", [], [], nil, nil)
        say(nil)
    }

    /// The window is closed.
    func close() {
        isVisible = false
        watches = []
        watch = nil
        leave()
        marks.forget()
    }

    /// Something of the window can be seen. The view sees to itself; a find rests with it.
    var isVisible = false { didSet { if isVisible != oldValue {
        find.isVisible = isVisible
        asks(goTo.text)
        if !isVisible { pair?.stop() }
    } } }
    /// #3461: the names of the program are read only while something is typed here.
    private func asks(_ text: String) { own.set(.bytes, isVisible: isVisible && !text.allSatisfy(\.isWhitespace)) }

    // MARK: go to

    func say(_ text: String?) {
        if message != text { message = text }
    }
    /// #3461: the last of both: what became of a press, or what the typed text means.
    var words: (text: String, isWrong: Bool)? {
        message.map { ($0, false) } ?? (goTo.text.allSatisfy(\.isWhitespace) ? nil : (goTo.said, goTo.isWrong))
    }
    func help() { say(message == AddressWords.hint ? nil : AddressWords.hint) }

    /// From the other windows. Before the first bytes are there it waits for them.
    func show(_ address: UInt64) {
        guard view != nil else { return pending = (address, false) }
        jump(to: address...address)
    }

    /// #3545: from a script. nil: it goes there, else why not. What a person types here never goes to an address that a script chose.
    func showForScript(_ address: UInt64) -> String? {
        guard !isBeingTyped else { return ProcessLabScriptWords.typing }
        guard view != nil else {
            if pending?.ofScript == false { return ProcessLabScriptWords.onTheWay }
            pending = (address, true)
            return nil
        }
        guard ownWay != jumpTurn else { return ProcessLabScriptWords.onTheWay }
        jump(to: address...address, ofScript: true)
        return nil
    }
    private var isBeingTyped: Bool { filling != nil || view?.isBeingTyped == true || pair?.second.isBeingTyped == true }
    /// What a script chose last. While it still stands the person has not been elsewhere, and it is no place to come back to.
    private var scripts: ByteViewModel.Place?

    /// Return in the field: a chosen name into the text, else there. Only the last one asked for counts.
    func goToTyped() {
        guard active != nil else { return }
        jumpTurn += 1
        jumping?.cancel()
        let mine = jumpTurn
        ownWay = mine
        goTo.onGo = { [weak self] address in if let self, jumpTurn == mine { jump(to: address...address) } }
        Task { [weak self, goTo] in
            await goTo.enter()
            if let self, ownWay == mine { ownWay = nil }
        }
    }

    /// The one way to another place: it remembers the old one, and does not go where nothing lies. The list of regions is read
    /// again before it says no.
    private func jump(to range: ClosedRange<UInt64>, words: String? = nil, otherwise: String? = nil, ofScript: Bool = false) {
        guard let source, let view = active else { return }
        jumpTurn += 1
        jumping?.cancel()
        if regions?.region(at: range.lowerBound) != nil { return arrive(range, words, ofScript) }
        let mine = jumpTurn, before = turn
        ownWay = ofScript ? nil : mine
        jumping = Task { [weak self, weak view] in
            let found = await source.regions()
            guard let self, turn == before else { return }
            if ownWay == mine { ownWay = nil }
            guard let found else { return jumpTurn == mine ? gone() : () }
            regions = found
            guard jumpTurn == mine, let view, view === active else { return }
            guard found.region(at: range.lowerBound) != nil else {
                return say(found.isWhole ? otherwise ?? "\(Self.nothing) \(PlaceText.hex(range.lowerBound)). The view stays where it was."
                    : "\(Self.unsure) \(PlaceText.hex(range.lowerBound)): the list of regions is not whole. The view stays where it was.")
            }
            arrive(range, words, ofScript)
        }
    }

    private func arrive(_ range: ClosedRange<UInt64>, _ words: String?, _ ofScript: Bool) {
        guard let view = active else { return }
        // The person can have begun while the regions were read.
        if ofScript, isBeingTyped { return say(ProcessLabScriptWords.typing) }
        if !ofScript || scripts == nil || view.place.selection != scripts?.selection { remember(view.place) }
        apart { view.go(to: range) }
        scripts = ofScript ? view.place : nil
        say(words)
    }

    private func go(to hit: ClosedRange<UInt64>) {
        guard let view = active else { return }
        remember(view.place)
        apart { view.go(to: hit) }
    }

    /// #3461: linked, the other view stays, and both go on from there.
    private func apart(_ go: () -> Void) { if let pair { pair.apart(go) } else { go() } }

    // MARK: back and forward

    private func remember(_ place: ByteViewModel.Place) {
        if back.last != place { back = (back + [place]).suffix(Self.mostPlaces) }
        if !forward.isEmpty { forward = [] }
    }

    func goBack() {
        guard let view = active, let place = back.last else { return }
        back.removeLast()
        forward.append(view.place)
        step(view, place)
    }
    func goForward() {
        guard let view = active, let place = forward.last else { return }
        forward.removeLast()
        back.append(view.place)
        step(view, place)
    }
    private func step(_ view: ByteViewModel, _ place: ByteViewModel.Place) {
        jumpTurn += 1       // a way that is still being looked for is no longer wanted
        apart { view.go(to: place) }
        say(nil)
    }

    // MARK: follow

    private func pointer(at address: UInt64) -> (address: UInt64, isMarked: Bool)? {
        guard let view = active, address <= BytePointer.last - 7 else { return nil }
        return BytePointer.address((address..<address + 8).compactMap { if case .value(let byte) = view.seen[$0] { byte } else { nil } })
    }
    /// Where the eight bytes at the selection point to; nil: to no region that is known.
    var target: UInt64? {
        guard let at = active?.selection?.range.lowerBound, let found = pointer(at: at)?.address, regions?.region(at: found) != nil else { return nil }
        return found
    }
    func follow() { if let at = active?.selection?.range.lowerBound { follow(at: at) } }

    func follow(at address: UInt64) {
        guard let view = active else { return }
        guard let found = pointer(at: address) else { return say("There are no eight bytes that can be read at \(PlaceText.hex(address)).") }
        if view.selection?.range.contains(address) != true { view.go(to: address...address) }
        jump(to: found.address...found.address, words: found.isMarked ? "The signature in the top bits of this pointer was taken off." : nil,
             otherwise: "The eight bytes at \(PlaceText.hex(address)) point to nothing that can be read.")
    }

    // MARK: the line about the place

    private var spot: UInt64? { active.map { $0.selection?.range.lowerBound ?? $0.place.top } }

    func look() {
        let new = spot.map(words) ?? ""
        if new != info { info = new }
    }

    private func words(_ address: UInt64) -> String {
        var parts: [String] = []
        if let region = regions?.region(at: address) {
            let size = Int64(clamping: region.memory.size).formatted(.byteCount(style: .memory).locale(locale))
            let rights = [(1, "read"), (2, "write"), (4, "run")].filter { region.protection & $0.0 != 0 }.map(\.1).joined(separator: ", ")
            parts = ["Region \(PlaceText.hex(region.memory.start)) to \(PlaceText.hex(region.memory.start + region.memory.size - 1)), \(size)", rights]
        } else {
            parts = ["\(regions?.isWhole == false ? Self.unsure : Self.nothing) \(PlaceText.hex(address))"]
        }
        if let place = libraries()?.place(of: address), case .library = place.base { parts.append(PlaceText.short(place)) }
        return parts.joined(separator: " \u{B7} ")
    }

    // MARK: bookmarks

    /// The place as the file has it, so it stands when the program starts again.
    func addBookmark() {
        guard let spot else { return }
        let place = libraries()?.place(of: spot) ?? .address(spot)
        marks.add(ProcessText.shown(PlaceText.short(place)), place)
    }
    func go(to mark: ProcessLabBytesMarks.Mark) {
        switch mark.place.workedOut(in: libraries(), parent: nil) {
        case .at(let address): show(address)
        case .nowhere(let fault): say(PlaceWords.fault(fault))
        }
    }

    // MARK: typing over (#3461)

    private func lookAtChanging() {
        let new = source == nil ? nil : ProcessLabChanging(session)
        if changing != new { changing = new }
        if isLocked, session.changing == .yes { isLocked = false }
    }
    private func mayType() -> Bool {
        isLocked = session.changing != .yes
        return !isLocked
    }
    /// The button of that line. The question itself is that of the lab.
    func pressChanging() { session.pressChanging() }

    private func write(_ piece: ByteTyped, _ done: @escaping @MainActor (ByteTyped.End) -> Void) {
        guard mayType() else { return done(.again(over: piece.seen)) }
        guard let hand, let new = ProcessLabBytesWrite(piece, hand, locale: locale, manager: { [weak self] in self?.undoManager() }, isWritten: { [weak self] in self?.wrote($0, at: $1) },
                                                       tell: { [weak self] in self?.say($0) }) else { return done(.refused) }
        writes.append(new)
        if writes.count > Self.mostWrites { writes.removeFirst().steps.forgetValues() }
        new.start(done)
    }
    private func wrote(_ bytes: [UInt8], at address: UInt64) {
        for view in [view, pair?.second] { view?.wrote(bytes, at: address) }
        session.wrote([address: bytes])
    }

    /// Done or Return in the field for the byte; false: Escape.
    func endFilling(_ takes: Bool) {
        guard takes, let text = filling else { return filling = nil }
        let all = try? ByteCopy.bytes(hex: text)
        guard let all, all.count == 1, let byte = all[0] else { return say("Type one byte in hex, as in 00 or 90.") }
        filling = nil
        say(nil)
        active?.fill(byte)
    }

    // MARK: two views (#3461)

    func split() {
        guard pair == nil, let view, let source else { return }
        view.dropTyped()
        let other = newView(source)
        (other.way, other.code, other.length, other.group, other.start) = (view.way, view.code, view.length, view.group, view.start)
        other.go(to: ByteViewModel.Place(top: view.place.top, selection: nil))
        let new = ProcessLabBytesPair(view, other, source)
        new.willGo = { [weak self] in if let self, let view = active { remember(view.place) } }
        pair = new
    }
    /// The second view goes, with its place, and reads nothing more.
    func unsplit() {
        guard let pair else { return }
        activate(false)
        pair.first.dropTyped()
        pair.end()
        (self.pair, ways) = (nil, ([], []))
    }
    /// The view that has, or had, the keys.
    func activate(_ second: Bool) {
        guard second != isSecond, !second || pair != nil else { return }
        isSecond = second
        let other = ways
        ways = (back, forward)
        (back, forward) = other
        look()
    }
    func difference(_ way: ByteFind.Way) { if let active { pair?.look(for: way, from: active) } }

    // MARK: menus and keys

    /// Before Copy in the right click.
    private func entries() -> [NSMenuItem] {
        let follow = ProcessMenuItem(title: "Follow Pointer") { [weak self] in self?.follow() }
        follow.isEnabled = target != nil
        follow.toolTip = "Goes where the eight bytes at the selection point to, without the signature in their top bits (Command-click)"
        let add = ProcessMenuItem(title: "Add Bookmark") { [weak self] in self?.addBookmark() }
        guard let view = active else { return [follow, add] }
        let at = view.selection?.range.lowerBound ?? view.place.top      // #3481
        let code = showCode.map { show in ProcessMenuItem(title: ProcessLabCodeWindow.showTitle) { show(at) } }
        let picture = showPicture.map { show in ProcessMenuItem(title: ProcessLabPictureWindow.showTitle) { show(at) } }     // #3502
        let range = view.selection?.range ?? at...at
        let save = saveMemory.map { show in ProcessMenuItem(title: ProcessLabSaveMemory.title) { show(range) } }     // #3531
        // #3532
        let whyNot = ProcessLabLargeWrite.whyNot(session)
        let load = loadMemory.map { show in ProcessMenuItem(title: ProcessLabLoadMemory.title, run: show) }
        let fill = fillMemory.map { show in ProcessMenuItem(title: ProcessLabFill.title) { show(range) } }
        load?.toolTip = whyNot ?? ProcessLabLoadMemory.hint
        fill?.toolTip = whyNot ?? ProcessLabFill.hint
        for item in [load, fill] { item?.isEnabled = whyNot == nil }
        return [follow] + [code, picture, save, load, fill].compactMap { $0 } + [add]
    }

    /// For Command-F; Command-L has that of `goTo`.
    var findField: ProcessLabModel.Field?

    /// Wherever the keys are in the window. While a text is typed, Command-Z is the field's.
    func key(_ event: NSEvent, isTyping: Bool) -> Bool {
        guard event.type == .keyDown else { return false }
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let letter = event.typedWithoutOption ?? event.charactersIgnoringModifiers?.lowercased()
        let run: () -> Void
        switch (letter, held) {
        case ("[", .command): run = goBack
        case ("]", .command): run = goForward
        case ("l", .command): run = { [weak self] in self?.focus(self?.goTo.field) }
        case ("f", .command): run = { [weak self] in self?.focus(self?.findField) }
        case ("g", .command): run = { [weak self] in self?.look(for: .next) }
        case ("g", [.command, .shift]), ("G", [.command, .shift]): run = { [weak self] in self?.look(for: .back) }
        case ("d", .command): run = addBookmark
        case ("z", .command) where !isTyping && active?.typed != nil: run = { [weak self] in self?.active?.dropTyped() }
        case ("z", .command) where !isTyping && undoManager()?.canUndo == true: run = { [weak self] in self?.undoManager()?.undo() }
        case ("z", [.command, .shift]) where !isTyping && undoManager()?.canRedo == true, ("Z", [.command, .shift]) where !isTyping && undoManager()?.canRedo == true:
            run = { [weak self] in self?.undoManager()?.redo() }
        default: return false
        }
        if !event.isARepeat || letter == "[" || letter == "]" { run() }
        return true
    }
    private func focus(_ field: ProcessLabModel.Field?) {
        guard let field = field?.view else { return }
        field.window?.makeFirstResponder(field)
    }

    // MARK: find

    /// From the selection on, or from the first byte on screen, which then counts too.
    func look(for way: ByteFind.Way) {
        guard let view = active, let source else { return }
        let top = view.place.top, chosen = view.selection?.range.lowerBound, mine = turn
        find.prepare(way) { [weak self] in
            // The regions of now: the program may have taken new memory since.
            let found = await source.regions()
            guard let self, turn == mine else { return nil }
            guard let found else { gone(); return nil }
            regions = found
            look()
            return (found, chosen ?? (way == .next && top > 0 ? top - 1 : top))
        }
    }
}

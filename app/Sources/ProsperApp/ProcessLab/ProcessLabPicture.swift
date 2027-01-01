import AppKit
import Combine
import ProcessMemoryCore
import StatsCore

/// #3502: the window of the picture: which bytes of the opened program it shows as dots, and the ways to others. It only reads. What it
/// reads goes to the window, and into the file that the person saves; nowhere else. It is let go with the program.
@MainActor
final class ProcessLabPicture: ObservableObject {
    enum Stand: Equatable { case none, opening, open, over }
    /// Made beside the main thread; it never changes.
    struct Drawn: @unchecked Sendable {
        let bytes: ProcessLabPictureBytes, look: ProcessLabPictureLook, image: CGImage
    }
    /// Seconds between two readings of what is seen, and beats between two looks at the regions.
    static let beat = 0.5, regionBeats = 4
    /// Pieces of one question. A piece is a page of 4 KB at most, so that is `ProgramToolSource.mostBytes`: others wait behind it.
    nonisolated static let portion = 64
    static let gone = "The picture is no longer shown."

    let locale: Locale, goTo: ProcessLabGoTo
    @Published private(set) var stand = Stand.none
    /// Cleaned. Empty: no program was opened.
    @Published private(set) var program = ""
    /// Instead of the picture. nil: there is one, or it is on its way.
    @Published private(set) var instead: String? = ProcessLabView.none
    /// What became of the last press.
    @Published private(set) var message: String?
    /// The line below the picture.
    @Published private(set) var foot = ""
    @Published private(set) var row: Int
    @Published private(set) var zoom: Int
    @Published private(set) var look = ProcessLabPictureLook()
    /// As they are typed.
    @Published var rowText: String
    @Published private(set) var ends = (low: "0", high: "1")
    @Published private(set) var isSaving = false

    // What is drawn. Not published: it changes while the window is laid out.
    private(set) var layout: ProcessLabPictureLayout?, drawn: Drawn?, regions: ByteRegions?
    /// The first row and the first column on screen.
    private(set) var top = 0, left = 0
    /// Another row length or kind, at the same place: the old picture stays until the new one is there.
    private(set) var isRearranged = false
    private(set) var held: ProcessLabPictureBytes?
    private var room = CGSize.zero, pointer: CGPoint?

    /// The dots, and the strip beside them, are drawn again.
    var onChange: () -> Void = {}, onStrip: () -> Void = {}, takeKeys: () -> Void = {}
    var showBytes: ((UInt64) -> Void)?
    /// What the window looks like now, as a PNG.
    var snapshot: () -> Data? = { nil }

    // Seams.
    var put: (String) -> Void = { PlainListController.put([$0], isSecret: true) }
    var popUp: (NSMenu, NSView) -> Void = { menu, view in menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view) }
    var askWhere: (@escaping (URL?) -> Void) -> Void = { $0(nil) }
    var write: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }

    private let session: ProcessLabSession, libraries: () -> PlaceLibraries?, own: ProcessLabOwnNames, clock: ProcessLabClock, choices: ProcessLabPictureChoices
    private let sourceOf: (ProcessLabSession) -> (any ProcessLabBytesMemory)?
    private var watches: Set<AnyCancellable> = []
    private var source: (any ProcessLabBytesMemory)?, path = ""
    private var ticker: AnyObject?, beats = 0, isDue = false, isLooking = false
    /// #3529: the last look at the regions brought nothing for the moment: the next beat asks again, and nothing before it.
    private var isUnanswered = false
    private var reading: Task<Void, Never>?, painting: Task<Void, Never>?, isPaintDue = false
    /// Goes up with each program, and with each way to another place: what an older one still finds does not count.
    private var turn = 0, goTurn = 0
    private var pending: UInt64?

    init(session: ProcessLabSession, own: ProcessLabOwnNames, libraries: @escaping () -> PlaceLibraries?, clock: ProcessLabClock = .live, choices: ProcessLabPictureChoices = .shared,
         source: @escaping (ProcessLabSession) -> (any ProcessLabBytesMemory)? = { $0.byteSource.map(ProcessLabBytesSource.init) }) {
        let usual = ProcessLabPictureChoice()
        (self.session, self.own, self.libraries, self.clock, self.choices, sourceOf) = (session, own, libraries, clock, choices, source)
        (locale, goTo, row, zoom, rowText) = (session.panel.locale, ProcessLabGoTo(own, stays: true), usual.row, usual.zoom, String(usual.row))
        look.kind = usual.kind
        own.goToOfPicture = goTo
        goTo.$text.removeDuplicates().sink { [weak self] text in
            self?.asks(text)
            self?.say(nil)
        }.store(in: &watches)
        // Told a moment before it stands there.
        session.$state.removeDuplicates().sink { [weak self] state in
            self?.follow(state)
            DispatchQueue.main.async { [weak self] in self?.settle() }
        }.store(in: &watches)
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
        case .over: instead = [session.words ?? "The program has ended.", Self.gone].joined(separator: " ")
        case .none: instead = session.words ?? ProcessLabView.none
        }
    }

    private func begin() {
        guard session.state == .open, source == nil, let new = sourceOf(session) else { return }
        let name = ProcessText.shown(session.program?.name ?? "")
        (source, program, path, instead) = (new, name.isEmpty ? "Without a name" : name, session.program?.path ?? "", "Reading\u{2026}")
        let last = choices[path]
        (row, zoom, rowText) = (last.row, last.zoom, String(last.row))
        look.kind = last.kind
        keepTime()
        pump()
    }

    /// The regions are known for the first time.
    private func start(_ found: ByteRegions) {
        guard let first = found.all.first else { return instead = "Nothing of this program can be read." }
        instead = nil
        let start = libraries()?.entries.first(where: \.isProgram)?.start, asked = pending
        pending = nil
        arrive(start.flatMap { found.region(at: $0) == nil ? nil : $0 } ?? first.memory.start)
        if let asked { show(asked) }
    }

    /// Without a word of the session yet: it says the reason a moment later.
    private func end() {
        guard source != nil else { return }
        leave()
        (stand, instead) = (.over, "The program has ended. " + Self.gone)
    }

    private func leave() {
        turn += 1
        goTurn += 1
        reading?.cancel()
        painting?.cancel()
        (reading, painting, isPaintDue, isDue, isLooking, isUnanswered, isRearranged, beats) = (nil, nil, false, false, false, false, false, 0)
        (source, layout, drawn, held, regions, ticker, pending, top, left) = (nil, nil, nil, nil, nil, nil, nil, 0, 0)
        program = ""
        foot = ""
        goTo.leave()
        say(nil)
        onChange()
    }

    /// The window is closed.
    func close() {
        isVisible = false
        watches = []
        leave()
        stand = .none
    }

    /// Something of the window can be seen. Covered, nothing is read and no timer runs.
    var isVisible = false { didSet { if isVisible != oldValue {
        asks(goTo.text)
        keepTime()
        pump()
    } } }
    private func asks(_ text: String) { own.set(.picture, isVisible: isVisible && !text.allSatisfy(\.isWhitespace)) }

    // MARK: reading

    private func keepTime() {
        guard isVisible, source != nil else { return ticker = nil }
        if ticker == nil { ticker = clock.every(Self.beat) { [weak self] in self?.again() } }
    }

    private func again() {
        keepTime()
        guard ticker != nil else { return }
        beats += 1
        isDue = true
        if isUnanswered || beats % Self.regionBeats == 0 { (isLooking, isUnanswered) = (true, false) }
        pump()
    }

    private func plan(isAround: Bool) -> ProcessLabPicturePlan? {
        guard let layout, seenRows > 0 else { return nil }
        return ProcessLabPicturePlan(layout, top: top, seen: seenRows, isAround: isAround)
    }

    /// One question at a time: the regions, then what is not here yet, then with each beat what is seen.
    private func pump() {
        guard isVisible, let source, reading == nil else { return }
        let mine = turn
        if isLooking || regions == nil && !isUnanswered {
            isLooking = false
            reading = Task { [weak self] in
                let found = await ByteViewModel.away { await source.regions() }
                guard let self, turn == mine else { return }
                reading = nil
                guard let found else { return end() }
                take(found)
                pump()
            }
            return
        }
        guard let near = plan(isAround: false) else { return }
        let isNew = held?.covers(near) != true
        guard isNew || isDue, let wanted = isNew ? plan(isAround: true) : near else { return }
        isDue = false
        reading = Task { [weak self] in
            let new = await ByteViewModel.away { await Self.read(wanted, source) }
            guard let self, turn == mine else { return }
            reading = nil
            guard let new else { return end() }
            take(new)
            pump()
        }
    }

    /// In portions, so that other questions come between. nil: the program is gone.
    private nonisolated static func read(_ plan: ProcessLabPicturePlan, _ source: any ProcessLabBytesMemory) async -> ProcessLabPictureBytes? {
        let pieces = plan.pieces
        var values: [[UInt8]?] = []
        for start in stride(from: 0, to: pieces.count, by: portion) {
            guard !Task.isCancelled, let part = await source.values(pieces[start..<min(start + portion, pieces.count)].map(\.spot)) else { return nil }
            values += part
        }
        return ProcessLabPictureBytes(plan, values)
    }

    /// An answer for a place that was left meanwhile is thrown away.
    private func take(_ new: ProcessLabPictureBytes) {
        guard let near = plan(isAround: false), new.plan.layout == near.layout else { return }
        if let held, held.covers(new.plan) {
            let next = held.renewed(by: new)
            guard next != held else { return }
            self.held = next
        } else {
            guard new.covers(near) else { return }
            held = new
        }
        paint()
        tell()
    }

    private func take(_ found: ByteRegions) {
        // Empty and not whole: they could not be read just now. Empty and whole: there are none.
        guard !found.all.isEmpty || found.isWhole else { return isUnanswered = true }
        let isFirst = regions == nil
        guard found != regions else { return }
        regions = found
        if isFirst { return start(found) }
        onStrip()
        // A region that grew or shrank: the place stays. One that is gone stays too, and says so.
        if let layout, let at = topAddress, let region = found.region(at: at), Self.span(region) != layout.span {
            isRearranged = true
            arrange(Self.span(region), at)
        }
        onChange()
    }

    private func paint() {
        guard painting == nil else { return isPaintDue = true }
        guard let held else { return }
        let look = look, mine = turn
        painting = Task { [weak self] in
            let new = await ByteViewModel.away { Self.draw(held, look) }
            guard let self, turn == mine else { return }
            painting = nil
            // Of an older place, or of another kind of dot: the next one is on its way.
            if let new, new.bytes.plan.layout == layout, new.look == self.look {
                (drawn, isRearranged) = (new, false)
                onChange()
            }
            if isPaintDue {
                isPaintDue = false
                paint()
            }
        }
    }

    nonisolated static func draw(_ bytes: ProcessLabPictureBytes, _ look: ProcessLabPictureLook) -> Drawn? {
        let width = bytes.plan.layout.row, height = bytes.plan.lines
        let data = bytes.pixels(look).withUnsafeBytes { Data($0) }
        guard height > 0, data.count == width * height * 4, let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return Drawn(bytes: bytes, look: look, image: image)
    }

    /// For tests: nothing is on its way.
    var isIdle: Bool { reading == nil && painting == nil }

    // MARK: what is seen

    /// Rows and columns on screen, with those that are cut.
    var seenRows: Int { Int((room.height / CGFloat(zoom)).rounded(.up)) }
    private var seenColumns: Int { Int((room.width / CGFloat(zoom)).rounded(.up)) }
    private var wholeRows: Int { max(Int(room.height) / zoom, 1) }
    private var lastTop: Int { layout.map { max($0.rows - wholeRows, 0) } ?? 0 }
    private var lastLeft: Int { max(row - max(Int(room.width) / zoom, 1), 0) }
    private var topAddress: UInt64? { layout.map { $0.start(ofRow: top) } }
    /// From the first to the last address on screen.
    var seen: ClosedRange<UInt64>? {
        guard let layout else { return nil }
        let end = layout.start(ofRow: top) + UInt64(max(seenRows, 1)) * UInt64(layout.rowBytes) - 1
        return layout.start(ofRow: top)...max(min(end, layout.span.upperBound), layout.start(ofRow: top))
    }

    private static func span(_ region: MachRegion) -> ClosedRange<UInt64> { region.memory.start...region.memory.start + (region.memory.size - 1) }

    /// The room the picture has, in points.
    func fit(_ new: CGSize) {
        guard new != room else { return }
        room = new
        left = min(left, lastLeft)
        changed()
    }

    private func changed() {
        onStrip()
        onChange()
        tell()
        pump()
    }

    /// A row begins at this address, and it is the first one.
    private func arrange(_ span: ClosedRange<UInt64>, _ address: UInt64) {
        let new = ProcessLabPictureLayout(span: span, origin: address, size: look.kind.size, row: row)
        (layout, top) = (new, new.row(of: address))
        left = min(left, lastLeft)
        changed()
    }

    // MARK: the choices

    private func keep() { if source != nil { choices[path] = ProcessLabPictureChoice(row: row, kind: look.kind, zoom: zoom) } }

    func set(row new: Int) {
        let new = ProcessLabPictureLayout.fitted(new)
        if rowText != String(new) { rowText = String(new) }
        guard new != row else { return }
        row = new
        keep()
        rearrange()
    }
    /// Return in the field.
    func endRow() {
        guard let new = Int(rowText.filter { !$0.isWhitespace && $0 != "," && $0 != "." && $0 != "'" }) else {
            rowText = String(row)
            return say("Type a number of dots from 4 to 4,096.")
        }
        say(nil)
        set(row: new)
        takeKeys()
    }
    private func rearrange() {
        guard let layout, let at = topAddress else { return }
        isRearranged = true
        arrange(layout.span, at)
    }

    func set(kind: ProcessLabPictureKind) {
        guard kind != look.kind else { return }
        let isSame = kind.size == look.kind.size
        look.kind = kind
        keep()
        if isSame { relook() } else { rearrange() }
    }
    func ignoreAlpha(_ isOn: Bool) {
        guard isOn != look.ignoresAlpha else { return }
        look.ignoresAlpha = isOn
        relook()
    }
    func type(low: String? = nil, high: String? = nil) {
        ends = (low ?? ends.low, high ?? ends.high)
        func number(_ text: String) -> Double? { Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")).flatMap { $0.isFinite ? $0 : nil } }
        guard let low = number(ends.low), let high = number(ends.high) else { return say("The two ends are numbers, as in 0 and 1.") }
        say(nil)
        guard (low, high) != (look.low, look.high) else { return }
        (look.low, look.high) = (low, high)
        relook()
    }
    private func relook() {
        paint()
        tell()
    }

    /// The dot under the pointer, or the first one, stays where it is.
    func zoom(by steps: Int) {
        let new = ProcessLabPictureLayout.zoom(zoom, by: steps)
        guard new != zoom else { return }
        let at = pointer ?? .zero, place = (row: Int(at.y) / zoom + top, column: Int(at.x) / zoom + left)
        zoom = new
        keep()
        top = min(max(place.row - Int(at.y) / new, 0), max(lastTop, min(top, place.row)))
        left = min(max(place.column - Int(at.x) / new, 0), lastLeft)
        changed()
    }

    // MARK: going about

    func scroll(rows: Int, columns: Int = 0) {
        let before = (top, left)
        top = min(max(top + rows, 0), max(lastTop, top))
        left = min(max(left + columns, 0), lastLeft)
        if before != (top, left) {
            isRearranged = false
            changed()
        }
    }

    /// By a screen; at the end of the region to the next one, over what lies between them.
    func page(_ way: Int) {
        guard let layout, let regions else { return }
        if way > 0, top < lastTop { return scroll(rows: wholeRows) }
        if way < 0, top > 0 { return scroll(rows: -wholeRows) }
        let here = regions.index(at: layout.span.lowerBound), isHere = regions.region(at: layout.span.lowerBound) != nil
        let next = way > 0 ? (here ?? -1) + 1 : (here ?? 0) - (isHere ? 1 : 0)
        guard regions.all.indices.contains(next) else { return say(way > 0 ? "This is the last region." : "This is the first region.") }
        arrive(regions.all[next].memory.start)
        if way < 0, lastTop > 0 {
            top = lastTop
            changed()
        }
    }
    func toEdge(_ way: Int) { scroll(rows: way > 0 ? max(lastTop - top, 0) : -top) }

    private func arrive(_ address: UInt64) {
        guard let region = regions?.region(at: address) else { return }
        isRearranged = false
        left = 0
        say(nil)
        arrange(Self.span(region), address)
    }

    /// From the other windows and the strip. Before the regions are known it waits for them. They are read again before it says no.
    func show(_ address: UInt64) {
        guard let regions, let source else { return pending = address }
        goTurn += 1
        if regions.region(at: address) != nil { return arrive(address) }
        let mine = goTurn
        Task { [weak self] in
            let found = await ByteViewModel.away { await source.regions() }
            guard let self, goTurn == mine else { return }
            guard let found else { return end() }
            take(found)
            guard found.region(at: address) == nil else { return arrive(address) }
            say("\(found.isWhole ? ProcessLabBytes.nothing : ProcessLabBytes.unsure) \(ProcessLabFiles.hex(address)). The picture stays where it was.")
        }
    }

    /// Return in the field. Only the last one asked for counts.
    func goToTyped() {
        guard layout != nil else { return }
        goTurn += 1
        let mine = goTurn
        goTo.onGo = { [weak self] address in
            guard let self, goTurn == mine else { return }
            show(address)
            takeKeys()
        }
        Task { [goTo] in await goTo.enter() }
    }

    // MARK: the dot under the pointer

    func point(at new: CGPoint?) {
        guard new != pointer else { return }
        pointer = new
        tell()
    }
    /// The dot at this place of the picture, as it is drawn there.
    func dot(at point: CGPoint) -> (address: UInt64, row: Int, column: Int)? {
        guard let layout, point.x >= 0, point.y >= 0, point.x < room.width, point.y < room.height else { return nil }
        let row = Int(point.y) / zoom + top, column = Int(point.x) / zoom + left, shown = held?.plan.layout == layout ? held?.shown(row: row) ?? row : row
        guard layout.address(row: row, column: column) != nil || shown != row, let address = layout.address(row: shown, column: column) else { return nil }
        return (address, shown, column)
    }
    /// The place that Return, Copy and a double click mean: under the pointer, else the first one on screen.
    var spot: UInt64? { pointer.flatMap(dot)?.address ?? topAddress }

    private func name(_ address: UInt64) -> String? {
        if let own = own.shown(at: address) { return own }
        guard let place = libraries()?.place(of: address), case .library = place.base else { return nil }
        return PlaceText.short(place)
    }

    private func tell() {
        let new = line
        if new != foot { foot = new }
    }
    private var line: String {
        guard let layout, let seen else { return "" }
        var parts: [String] = []
        if let pointer, let dot = dot(at: pointer) {
            parts = [ProcessLabFiles.hex(dot.address)] + (name(dot.address).map { [$0] } ?? [])
            switch held?.plan.layout == layout ? held?.dot(row: dot.row, column: dot.column) : nil {
            case .value(let bytes)?: parts.append(look.words(bytes))
            case .hole?: parts.append("cannot be read")
            case .late?, nil: break
            }
        } else {
            parts = ["\(ProcessLabFiles.hex(seen.lowerBound)) to \(ProcessLabFiles.hex(seen.upperBound))"]
            if let regions, regions.region(at: seen.lowerBound) == nil { parts.append("nothing lies here any more") }
        }
        if let step = plan(isAround: false)?.step, step > 1 { parts.append("every \(Self.ordinal(step)) row") }
        return parts.joined(separator: " \u{B7} ")
    }
    static func ordinal(_ number: Int) -> String {
        let ending = (11...13).contains(number % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][number % 10] ?? "th"
        return "\(number)\(ending)"
    }

    // MARK: what one can do

    func say(_ text: String?) { if message != text { message = text } }
    /// The last of both: what became of a press, or what the typed text means.
    var words: (text: String, isWrong: Bool)? {
        message.map { ($0, false) } ?? (goTo.text.allSatisfy(\.isWhitespace) ? nil : (goTo.said, goTo.isWrong))
    }

    func copy(_ address: UInt64? = nil) { if let at = address ?? spot { put(ProcessLabFiles.hex(at)) } }
    func openBytes() { if let spot { showBytes?(spot) } }

    /// What is seen at the press, wherever it is by the time that a place is chosen.
    func save() {
        guard !isSaving, drawn != nil, let data = snapshot() else { return }
        isSaving = true
        askWhere { [weak self, write] url in
            guard let self else { return }
            isSaving = false
            guard let url else { return }
            Task { [weak self] in
                let fault = await ByteViewModel.away { () -> String? in
                    do { try write(data, url) } catch { return error.localizedDescription }
                    return nil
                }
                self?.say(fault.map { "The picture was not saved. \($0)" } ?? "The picture was saved.")
            }
        }
    }

    /// Wherever the keys are in the window.
    func key(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let letter = event.typedWithoutOption ?? event.charactersIgnoringModifiers?.lowercased()
        switch (letter, held) {
        case ("l", .command): if let field = goTo.field?.view { field.window?.makeFirstResponder(field) }
        case ("s", .command): if !event.isARepeat { save() }
        case ("+", .command), ("=", .command), ("+", [.command, .shift]), ("=", [.command, .shift]): zoom(by: 1)
        case ("-", .command): zoom(by: -1)
        default: return false
        }
        return true
    }
}

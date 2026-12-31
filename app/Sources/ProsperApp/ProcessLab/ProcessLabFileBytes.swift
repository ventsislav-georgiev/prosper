import AppKit
import ProcessMemoryCore

/// #3490: the bytes of one file, shown as the memory of a program is. Its bytes and its name are a stranger's: they go to the window and,
/// by Copy, to the clipboard; nothing of them is kept, logged or written.
@MainActor
final class ProcessLabFileBytes: ObservableObject, ProcessLabBytesPlaces {
    static let opening = "Opening the file\u{2026}", empty = "This file is empty.", readOnly = "Prosper only reads this file."
    static let hint = "A place in the file in hexadecimal, as in 1F0. With + or - in front it counts from here, as in +20."

    let path: String, name: String, locale: Locale, find: ProcessLabBytesFind, marks = ProcessLabBytesMarks()
    /// nil: there are no bytes to show; `instead` says why.
    @Published private(set) var view: ByteViewModel?
    @Published private(set) var instead = opening
    @Published private(set) var fate = ProcessLabFileReader.Fate.there
    @Published private(set) var size: UInt64?
    @Published var place = "" { didSet { if place != oldValue { say(nil) } } }
    @Published private(set) var message: String?
    private(set) var reader: ProcessLabFileReader?
    /// The file at the path could not be opened.
    private(set) var isRefused = false

    var onTitle: () -> Void = {}
    /// Whether another window has this file already; then that one is shown and this one goes.
    var isElsewhere: (ProcessLabFileReader.ID) -> Bool = { _ in false }
    var onOpenFile: (URL) -> Void = { _ in }
    var undoManager: () -> UndoManager? = { nil }
    var placeField: ProcessLabModel.Field?, findField: ProcessLabModel.Field?

    // Seams.
    var popUp: (NSMenu, NSView) -> Void = { menu, view in menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view) }
    var made: (ByteViewModel) -> Void = { _ in }

    private let clock: ProcessLabClock, now: () -> Double, will: @Sendable (ProcessLabFileReader.Step) -> Void
    private var ticker: AnyObject?, opening: Task<Void, Never>?, looking: Task<Void, Never>?
    /// Goes up with each opening and at the end: what an older one still finds does not count.
    private var turn = 0
    /// The last view: a new one is as wide and stands where it stood.
    private var before: ByteViewModel?

    init(path: String, locale: Locale, clock: ProcessLabClock = .live, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         will: @escaping @Sendable (ProcessLabFileReader.Step) -> Void = { _ in }) {
        (self.path, self.locale, self.clock, self.now, self.will) = (path, locale, clock, now, will)
        let shown = ProcessText.shown((path as NSString).lastPathComponent)
        name = shown.isEmpty ? "Without a name" : shown
        find = ProcessLabBytesFind(locale: locale, now: now)
        find.onHit = { [weak self] in self?.view?.go(to: $0) }
        marks.manager = { [weak self] in self?.undoManager() }
    }

    var title: String {
        switch fate {
        case .there: name
        case .replaced: name + " (replaced on disk)"
        case .gone: name + " (deleted or moved, still open here)"
        }
    }

    // MARK: open and close

    /// The file that is at the path now. The one that was open stays until the new one is.
    func open() {
        turn += 1
        opening?.cancel()
        let mine = turn, path = path, will = will
        if reader == nil { instead = Self.opening }
        opening = Task { [weak self] in
            let answer = await ProcessLabFileReader.open(path, will: will)
            guard let self, turn == mine else {
                if case .success(let late) = answer { late.close() }
                return
            }
            opening = nil
            switch answer {
            case .success(let new): take(new)
            case .failure(let refusal):
                isRefused = reader == nil
                if isRefused { instead = refusal.words } else { say(refusal.words) }
            }
        }
    }

    private func take(_ new: ProcessLabFileReader) {
        guard new.id == reader?.id || !isElsewhere(new.id) else { return new.close() }
        letGo()
        (reader, isRefused) = (new, false)
        find.begin(new)
        say(nil)
        apply(new.first)
        keepTime()
    }

    /// The view and the reader; the bookmarks are of the path and stay.
    private func letGo() {
        looking?.cancel()
        looking = nil
        find.end()
        reader?.close()
        reader = nil
        endView()
    }
    private func endView() {
        guard let old = view else { return }
        old.end()
        (before, view) = (old, nil)
    }

    /// The window is closed.
    func close() {
        isVisible = false
        turn += 1
        opening?.cancel()
        opening = nil
        letGo()
        before = nil
        marks.forget()
    }

    // MARK: the file changes

    /// Something of the window can be seen. The view sees to itself; a find rests with it.
    var isVisible = false { didSet { if isVisible != oldValue {
        find.isVisible = isVisible
        keepTime()
    } } }
    private func keepTime() {
        guard isVisible, reader != nil else { return ticker = nil }
        if ticker == nil { ticker = clock.every(ByteViewModel.beat) { [weak self] in self?.look() } }
    }

    private func look() {
        guard looking == nil, let reader else { return }
        looking = Task { [weak self] in
            let new = await reader.look()
            guard let self, !Task.isCancelled else { return }
            looking = nil
            if let new { apply(new) }
        }
    }

    private func apply(_ look: ProcessLabFileReader.Look) {
        if look.fate != fate || size == nil {
            fate = look.fate
            onTitle()
        }
        guard look.size != size || view == nil && look.size > 0 else { return }
        size = look.size
        guard look.size > 0 else {
            endView()
            return instead = Self.empty
        }
        let span = 0...look.size - 1
        if let view { view.resize(to: span) } else if let reader { view = newView(reader, span) }
    }

    private func newView(_ reader: ProcessLabFileReader, _ span: ClosedRange<UInt64>) -> ByteViewModel {
        let view = ByteViewModel(span: span, source: reader, locale: locale, clock: clock, now: now)
        if let old = before {
            (view.way, view.code, view.length, view.group, view.start) = (old.way, old.code, old.length, old.group, old.start)
            view.go(to: old.place)
        }
        view.more = { [weak self] in [ProcessMenuItem(title: "Add Bookmark") { self?.addBookmark() }] }
        made(view)
        return view
    }

    // MARK: go to

    private func say(_ text: String?) {
        if message != text { message = text }
    }
    func help() { say(message == Self.hint ? nil : Self.hint) }

    private var here: UInt64? { view.map { $0.selection?.range.lowerBound ?? $0.place.top } }

    enum Place: Equatable { case at(UInt64), wrong, outside }
    /// Hexadecimal, with or without 0x; with a sign it counts from `here`.
    static func place(_ text: String, from here: UInt64, size: UInt64) -> Place {
        var digits = text.filter { !$0.isWhitespace }[...]
        let sign = digits.first.flatMap { "+-\u{2212}".contains($0) ? $0 : nil }
        if sign != nil { digits = digits.dropFirst() }
        if digits.lowercased().hasPrefix("0x") { digits = digits.dropFirst(2) }
        // UInt64 would take a second sign.
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return .wrong }
        guard let number = UInt64(digits, radix: 16) else { return .outside }
        let (place, isOver) = switch sign {
        case nil: (number, false)
        case "+": here.addingReportingOverflow(number)
        default: here.subtractingReportingOverflow(number)
        }
        return isOver || place >= size ? .outside : .at(place)
    }

    func goToTyped() {
        guard let view, let here, let size, !place.allSatisfy(\.isWhitespace) else { return }
        switch Self.place(place, from: here, size: size) {
        case .at(let place):
            view.go(to: place...place)
            say(nil)
        case .wrong: say(Self.hint)
        case .outside: say("This is not in the file: its last byte is at \(PlaceText.hex(size - 1)). The view stays where it was.")
        }
    }

    // MARK: bookmarks

    func addBookmark() {
        if let here { marks.add(PlaceText.hex(here), .address(here)) }
    }
    func go(to mark: ProcessLabBytesMarks.Mark) {
        guard case .at(let at) = mark.place.workedOut(in: nil, parent: nil), let view, let size else { return }
        guard at < size else { return say("The file ends before this bookmark: its last byte is at \(PlaceText.hex(size - 1)).") }
        view.go(to: at...at)
        say(nil)
    }

    // MARK: find and keys

    func look(for way: ByteFind.Way) {
        guard let view, let reader else { return }
        let top = view.place.top, chosen = view.selection?.range.lowerBound
        find.prepare(way) {
            // As long as it is now.
            guard let found = await reader.regions() else { return nil }
            return (found, chosen ?? (way == .next && top > 0 ? top - 1 : top))
        }
    }

    /// Below the bytes.
    var line: String {
        let count = size.map { $0 == 1 ? "1 byte. " : "\($0.formatted(.number.locale(locale))) bytes. " } ?? ""
        return count + Self.readOnly
    }

    /// Wherever the keys are in the window. While a text is typed, Command-Z is the field's.
    func key(_ event: NSEvent, isTyping: Bool) -> Bool {
        guard event.type == .keyDown else { return false }
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift]), undo = undoManager()
        let run: () -> Void
        switch ((event.typedWithoutOption ?? event.charactersIgnoringModifiers)?.lowercased(), held) {
        case ("l", .command): run = { [weak self] in Self.focus(self?.placeField) }
        case ("f", .command): run = { [weak self] in Self.focus(self?.findField) }
        case ("g", .command): run = { [weak self] in self?.look(for: .next) }
        case ("g", [.command, .shift]): run = { [weak self] in self?.look(for: .back) }
        case ("d", .command): run = addBookmark
        case ("z", .command) where !isTyping && undo?.canUndo == true: run = { undo?.undo() }
        default: return false
        }
        if !event.isARepeat { run() }
        return true
    }
    private static func focus(_ field: ProcessLabModel.Field?) {
        guard let field = field?.view else { return }
        field.window?.makeFirstResponder(field)
    }

    /// For tests: nothing is on its way.
    var isIdle: Bool { opening == nil && looking == nil && view?.isIdle != false }
}

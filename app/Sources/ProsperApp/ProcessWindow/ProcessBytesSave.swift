import AppKit
import Combine
import ProcessMemoryCore
import StatsCore
import SwiftUI

/// #3563: a piece of the memory that a window shows, into a file that the person chooses. They are asked each time, and each end of the
/// access ends it: then nothing of the file stays. Nothing of it is logged or kept. One for each sheet.
@MainActor
final class ProcessBytesSave: ObservableObject {
    enum Phase: Equatable {
        case question
        /// The panel of macOS stands there.
        case choosing
        case writing
        /// Why nothing was saved.
        case over(String)
        case done(String)
    }
    /// What the question says of the range.
    struct Words: Equatable {
        let range: String, what: String
        var gap: String?, wrong: String?
    }
    static let question = "Save a piece of this memory to a file?", title = "Save Memory", plainTitle = "Only the bytes, without a description"
    static let secrets = "Such a file can hold passwords, keys and messages. Only you can read it on this Mac, but on some other disks everybody can, and a folder in a cloud or a backup takes it along."
    static let nothing = "Nothing was saved.", cancelled = "You cancelled it."
    static let gone = "Prosper does not read this program any more.", unreadable = "Nothing of it can be read any more."

    let range: ClosedRange<UInt64>, all: UInt64
    @Published private(set) var phase = Phase.question
    @Published private(set) var words: Words
    /// The kernel's list was read once more for the question.
    @Published private(set) var isKnown = false
    @Published var isPlain = false
    /// As the sheet shows it: it stands still while nobody sees it.
    @Published private(set) var done: UInt64 = 0
    private var written: UInt64 = 0

    // Seams: a row shows no panel and writes in its own folder only. What `askWhere` gives back ends the panel.
    var askWhere: (_ isPlain: Bool, _ answer: @escaping (URL?) -> Void) -> () -> Void = { $1(nil); return {} }
    var write = SaveMemoryRun.write(passing: nil)
    var isSeen: () -> Bool = { true }
    var close: () -> Void = {}

    private let program: ProcessLabChoice, run: SaveMemoryRun, readMap: @Sendable () async -> MemoryMapReading?, now: () -> Date, say: (String) -> Void, locale: Locale
    private var map: MemoryMapReading, looking: Task<Void, Never>?, watch: AnyCancellable?, closePanel: () -> Void = {}

    init(_ range: ClosedRange<UInt64>, of model: ProcessBytesModel) {
        (self.range, all, program, run, readMap, now) = (range, SavedMemoryPart(range).count, model.program, SaveMemoryRun(model.source), model.readMap, model.now)
        (say, locale, map) = ({ [weak model] in model?.say($0) }, model.locale, model.map)
        words = Self.words(range, model.map, model.locale)
        run.onStep = { [weak self] in self?.step($0) }
        // It comes before `phase` of the window is set.
        watch = model.$phase.sink { [weak self] in
            switch $0 {
            case .open: break
            case .asking: self?.ended(Self.gone)
            case .over(let why): self?.ended(why)
            }
        }
        looking = Task { [weak self, readMap] in
            let new = await readMap()
            guard let self, !Task.isCancelled, phase == .question else { return }
            if let new {
                map = new
                if Self.isLost(range, new) { return over(ProcessBytesModel.isGone) }
                words = Self.words(range, new, locale)
            }
            isKnown = true
        }
    }

    /// It asks only as long as there is something to answer.
    var heading: String { phase == .question || phase == .choosing ? Self.question : Self.title }
    var canSave: Bool { phase == .question && isKnown && words.wrong == nil }
    var progress: String { "\(Self.size(done, locale)) of \(Self.size(all, locale))" }

    // MARK: what will be written

    private static func size(_ bytes: UInt64, _ locale: Locale) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale)) }

    nonisolated private static func inside(_ range: ClosedRange<UInt64>, _ map: MemoryMapReading) -> [StatsCore.MemoryRegion] {
        map.regions.filter { $0.use != .reserved && $0.size > 0 && $0.address <= range.upperBound && last($0) >= range.lowerBound }
    }
    nonisolated private static func last(_ region: StatsCore.MemoryRegion) -> UInt64 { region.address + min(max(region.size, 1) - 1, .max - region.address) }
    /// Nothing is there any more. A list that broke off before it does not know.
    nonisolated private static func isLost(_ range: ClosedRange<UInt64>, _ map: MemoryMapReading) -> Bool {
        inside(range, map).isEmpty && (map.isWhole || map.regions.last.map { $0.address > range.upperBound } == true)
    }
    /// Bytes that cannot be read, as far as the list knows it.
    nonisolated private static func unread(_ range: ClosedRange<UInt64>, _ map: MemoryMapReading) -> UInt64 {
        inside(range, map).filter { $0.protection & 1 != 0 }.reduce(SavedMemoryPart(range).count) { left, one in
            left - min(left, min(last(one), range.upperBound) - max(one.address, range.lowerBound) + 1)
        }
    }

    private static func words(_ range: ClosedRange<UInt64>, _ map: MemoryMapReading, _ locale: Locale) -> Words {
        let count = SavedMemoryPart(range).count, regions = inside(range, map), lines = regions.map { ProcessMemoryLine(region: $0, page: MemoryMapReading.kernelPage) }
        var what = [size(count, locale)]
        for kind in lines.flatMap(\.kindAndName) where !what.contains(kind) { what.append(kind) }
        if let first = regions.first { what.append(regions.allSatisfy { $0.protection == first.protection } ? ProcessMemoryLine.words(first.protection) : "not all of it with the same rights") }
        var words = Words(range: "From \(ProcessMemoryLine.hex(range.lowerBound)) to \(ProcessMemoryLine.hex(range.upperBound))", what: what.joined(separator: ", "))
        if let refusal = SavedMemoryHead.refusal([range]) {
            words.wrong = SavedMemoryWords.refusal(refusal, locale: locale)
            return words
        }
        let gap = unread(range, map)
        if gap == 0 { return words }
        if !map.isWhole { words.gap = "Prosper does not know all regions: some of this may not be readable. That becomes zeros." }
        else if gap == count { words.wrong = "Nothing of this can be read." }
        else { words.gap = "\(size(gap, locale)) of it cannot be read and will be zero." }
        return words
    }

    nonisolated private static func part(_ range: ClosedRange<UInt64>, _ map: MemoryMapReading) -> SavedMemoryPart {
        var part = SavedMemoryPart(range), kinds: [String] = []
        let regions = inside(range, map)
        for one in regions where !kinds.contains(one.kind) { kinds.append(one.kind) }
        part.region = kinds.joined(separator: ", ")
        part.protection = regions.first.flatMap { first in regions.allSatisfy { $0.protection == first.protection } ? first.protection : nil }
        return part
    }

    // MARK: the work

    /// The person's yes. It opens the panel of macOS.
    func choose() {
        guard canSave else { return }
        phase = .choosing
        let end = askWhere(isPlain) { [weak self] url in
            guard let self, phase == .choosing else { return }
            closePanel = {}
            if let url { begin(url) } else { phase = .question }
        }
        if phase == .choosing { closePanel = end }
    }

    private func begin(_ url: URL) {
        var head = SavedMemoryHead(made: now(), parts: [Self.part(range, map)])
        (head.program, head.bundleID) = (program.name, program.bundleID)
        (phase, done, written) = (.writing, 0, 0)
        run.start(head, to: url, isPlain: isPlain, needsBytes: true, write: write, ready: { [readMap, range] head in
            // The panel may have stood there for long.
            guard let new = await readMap() else { return head }
            if Self.isLost(range, new) { return nil }
            var head = head
            head.parts = [Self.part(range, new)]
            return head
        }, onEnd: { [weak self] in self?.finished($0) })
    }

    private func finished(_ end: SaveMemoryRun.End) {
        switch end {
        case .gone: over(Self.gone)
        case .lost: over(ProcessBytesModel.isGone)
        case .unreadable: over(Self.unreadable)
        case .fault(let fault): over(SavedMemoryWords.fault(fault))
        case .saved(let holes):
            let words = "Saved \(Self.size(all, locale)).\(holes == 0 ? "" : " \(Self.size(holes, locale)) of it could not be read and is zero there.")"
            phase = .done(words)
            say(words)
        }
    }

    private func step(_ count: UInt64) {
        written += count
        look()
    }
    /// The sheet is seen again, or there is more.
    func look() { if isSeen(), done != written { done = written } }

    private func over(_ why: String) {
        let words = "\(Self.nothing) \(why)"
        phase = .over(words)
        say(words)
    }

    /// The access is over: a lock, ten minutes, the program's end, the lab, the switch. A file that has its name already stays, and the next
    /// moment says so.
    private func ended(_ why: String) {
        switch phase {
        case .over, .done: return
        case .writing: if !run.stop() { return }
        case .question, .choosing: break
        }
        looking?.cancel()
        over(why)
        let end = closePanel
        closePanel = {}
        end()
    }

    /// Escape, and the button that has the focus.
    func escape() {
        switch phase {
        case .question, .over, .done: close()
        case .choosing: break
        case .writing: ended(Self.cancelled)
        }
    }

    /// The sheet is gone, by whatever way.
    func end() {
        watch = nil
        looking?.cancel()
        run.end()
        if phase == .writing || phase == .choosing { phase = .over(Self.nothing) }
        let end = closePanel
        closePanel = {}
        end()
    }
}

/// The panel of macOS. It is given no folder and no name of the program.
enum ProcessBytesSavePanel {
    /// Where it notes in a program's settings which folder was the last one.
    static let places = ["NSNavLastRootDirectory", "NSNavLastCurrentDirectory", "NSOSPLastRootDirectory"]

    /// What these say now; the answer puts it back.
    static func keep(_ settings: UserDefaults) -> () -> Void {
        let before = places.map { ($0, settings.object(forKey: $0)) }
        return {
            for (key, value) in before {
                if let value { settings.set(value, forKey: key) } else if settings.object(forKey: key) != nil { settings.removeObject(forKey: key) }
            }
        }
    }

    /// Only on a window that is on screen: a sheet would bring it there.
    @MainActor static func ask(_ window: NSWindow, _ isPlain: Bool, _ answer: @escaping (URL?) -> Void) -> () -> Void {
        guard window.isVisible else { answer(nil); return {} }
        let panel = ProcessLabSaveMemory.panel(isPlain), putBack = keep(Preferences.defaults)
        panel.beginSheetModal(for: window) { result in
            let url = result == .OK ? panel.url : nil
            putBack()
            DispatchQueue.main.async { putBack() }
            answer(url)
        }
        return { [weak panel] in panel?.cancel(nil) }
    }
}

/// The texts of the sheet; its buttons are the window's own.
struct ProcessBytesSaveView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessBytesSave
    /// Room for the buttons.
    static let below: CGFloat = 44
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 480 * scale, height: 290 * scale) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Text(verbatim: model.heading).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).accessibilityAddTraits(.isHeader)
            switch model.phase {
            case .question, .choosing: asking
            case .writing: writing
            case .over(let words): ProcessLabWrong(text: words)
            case .done(let words): line(words, 12)
            }
            Spacer(minLength: 0)
        }
        .padding(sz(14)).padding(.bottom, sz(Self.below) - sz(14))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    private func line(_ text: String, _ size: CGFloat = 11) -> some View {
        Text(verbatim: text).monospacedDigit().font(Neon.font(size)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var asking: some View {
        line("\(model.words.range):\n\(model.words.what)", 12).lineLimit(4).truncationMode(.middle).accessibilityElement(children: .combine)
        if let gap = model.words.gap { ProcessLabWrong(text: gap) }
        if let wrong = model.words.wrong { ProcessLabWrong(text: wrong) }
        ProcessLabWrong(text: ProcessBytesSave.secrets)
        line(ProcessLabSaveMemory.goesOn)
        Toggle(isOn: Binding(get: { model.isPlain }, set: { [weak model] in model?.isPlain = $0 })) {
            Text(ProcessBytesSave.plainTitle).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
        }
        .toggleStyle(.checkbox).help("For other programs. Prosper cannot tell later where these bytes were.")
    }

    @ViewBuilder private var writing: some View {
        let part = model.all == 0 ? 0 : min(Double(model.done) / Double(model.all), 1)
        line(model.progress, 12)
        GeometryReader { space in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: sz(3)).fill(Neon.cardHi)
                RoundedRectangle(cornerRadius: sz(3)).fill(Neon.textPrimary).frame(width: space.size.width * part)
            }
        }
        .frame(height: sz(6)).accessibilityElement().accessibilityLabel("Saved so far").accessibilityValue(part.formatted(.percent.precision(.fractionLength(0))))
        line(ProcessLabSaveMemory.goesOn)
    }
}

/// Takes the keyboard whatever macOS' setting for that is.
final class ProcessBytesSaveButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled && !isHidden }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
}

/// The question, the work and its end, over the window of the bytes. Cancel has the focus. Return is never "Save…", Space only when the
/// person went there with Tab, and a key that is held down answers nothing.
final class ProcessBytesSaveSheet: NSWindow {
    let model: ProcessBytesSave
    let save = ProcessBytesSaveButton(title: "Save\u{2026}", target: nil, action: nil), cancel = ProcessBytesSaveButton(title: "Cancel", target: nil, action: nil)
    var onLeave: () -> Void = {}
    var askWhere: (NSWindow, Bool, @escaping (URL?) -> Void) -> () -> Void = { ProcessBytesSavePanel.ask($0, $1, $2) }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    private let quitting: NotificationCenter
    private var observers: [any NSObjectProtocol] = [], watch: AnyCancellable?, shown = ProcessBytesSave.Phase.question

    /// - Parameter quitting: says when Prosper quits: nothing runs after that, so the file goes then.
    init(_ model: ProcessBytesSave, quitting: NotificationCenter = .default) {
        (self.model, self.quitting) = (model, quitting)
        let size = ProcessBytesSaveView.size(scale: ThemeRuntime.scale)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false            // it holds addresses
        isExcludedFromWindowsMenu = true
        title = ProcessBytesSave.title  // never a text of the program
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessBytesSaveView(model: model) })
        hosting.sizingOptions = []
        // A view of our own holds both: a hosting view does not place what is put into it.
        let holder = NSViewController()
        holder.view = NSView(frame: NSRect(origin: .zero, size: size))
        holder.addChild(hosting)
        hosting.view.frame = holder.view.bounds
        hosting.view.autoresizingMask = [.width, .height]
        holder.view.addSubview(hosting.view)
        contentViewController = holder
        setContentSize(size)
        build(in: holder.view)
        model.askWhere = { [weak self] isPlain, answer in
            guard let self else { answer(nil); return {} }
            return askWhere(self, isPlain, answer)
        }
        model.isSeen = { [weak self] in self.map { !$0.isCovered($0) } ?? false }
        model.close = { [weak self] in self?.leave() }
        observe(quitting, NSApplication.willTerminateNotification, nil) { [weak self] in self?.leave() }
        observe(.default, NSWindow.didChangeOcclusionStateNotification, self) { [weak self] in self?.model.look() }
        // Told a moment before it stands there.
        watch = model.objectWillChange.sink { [weak self] in DispatchQueue.main.async { [weak self] in self?.mark() } }
        mark()
        focusCancel()
    }

    /// Its file waits in Process Lab's own folder, as the lab's does.
    static func live(_ model: ProcessBytesSave) -> ProcessBytesSaveSheet {
        model.write = SaveMemoryRun.write(passing: SaveMemoryRun.ownFolder)
        return ProcessBytesSaveSheet(model)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ object: AnyObject?, _ run: @escaping @MainActor () -> Void) {
        observers.append(center.addObserver(forName: name, object: object, queue: .main) { _ in MainActor.assumeIsolated { run() } })
    }

    private func build(in view: NSView) {
        (save.target, save.action, cancel.target, cancel.action) = (self, #selector(pressSave), self, #selector(pressCancel))
        save.toolTip = "Asks where, then saves"
        let row = NSStackView(views: [cancel, save]), scale = ThemeRuntime.scale
        for button in [cancel, save] {
            button.bezelStyle = .push
            button.font = .systemFont(ofSize: 12 * scale)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        row.spacing = 8 * scale
        row.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(row)
        NSLayoutConstraint.activate([row.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14 * scale), row.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12 * scale)])
    }

    /// The buttons as the phase wants them. A new phase gives the focus back to Cancel.
    private func mark() {
        let isAsking = model.phase == .question || model.phase == .choosing
        save.isHidden = !isAsking
        save.isEnabled = model.canSave
        cancel.isEnabled = model.phase != .choosing
        cancel.title = isAsking || model.phase == .writing ? "Cancel" : "Close"
        cancel.toolTip = isAsking ? "Saves nothing (Escape)" : model.phase == .writing ? "Ends it; nothing of the file stays (Escape)" : nil
        guard model.phase != shown else { return }
        shown = model.phase
        focusCancel()
    }
    func focusCancel() {
        initialFirstResponder = cancel
        makeFirstResponder(cancel)
    }

    @objc private func pressSave() { model.choose() }
    @objc private func pressCancel() { model.escape() }

    /// false: the key is for what has the focus.
    func takes(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }   // first: AppKit throws for the key code of a click
        let isReturn = event.keyCode == 36 || event.keyCode == 76, isSpace = event.keyCode == 49, isEscape = event.keyCode == 53
        guard isReturn || isSpace || isEscape else { return false }
        if event.isARepeat { return true }
        if isEscape || firstResponder === cancel {
            pressCancel()
        } else if isSpace {
            guard firstResponder === save else { return false }
            pressSave()
        }
        return true
    }
    override func sendEvent(_ event: NSEvent) { if !takes(event) { super.sendEvent(event) } }
    override func cancelOperation(_ sender: Any?) { model.escape() }

    /// Also when the window below it closes.
    func leave() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            quitting.removeObserver(observer)
        }
        (observers, watch) = ([], nil)
        model.end()
        if let sheetParent { sheetParent.endSheet(self) }
        orderOut(nil)
        onLeave()
    }
}

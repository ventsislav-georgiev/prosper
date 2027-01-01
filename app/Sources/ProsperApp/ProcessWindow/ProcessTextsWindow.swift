import AppKit
import Combine
import ProcessMemoryCore
import StatsCore
import SwiftUI

/// #3565: the windows with the texts in the memory, one for a program. Only one program is open at a time; the others here are old. They
/// share the desk and the line of questions with the windows of the bytes. #3566: and the windows with what a filter left of them.
@MainActor
final class ProcessTextsWindows {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processTextsWindow")
    static let title = "Texts in Memory", most = 5
    static let full = "\(most) windows with texts are open. Close one first."
    static let filteredIdentifier = NSUserInterfaceItemIdentifier("prosper.processFilteredTextsWindow")
    static let filteredTitle = "Filtered Texts", filteredFull = "\(most) windows with filtered texts are open. Close one first."

    private struct Entry {
        let window: NSWindow, model: ProcessTextsRows
        var observers: [NSObjectProtocol] = []
    }
    private var entries: [Entry] = []
    private let bytes: ProcessBytesWindows
    private var desk: ProcessMemoryDesk { bytes.desk }
    private var states: AnyCancellable?
    private var last: UInt32 = 0

    var extLive = false { didSet { if !extLive { close { _ in true } } } }
    var windows: [(window: NSWindow, model: ProcessTextsModel)] { of() }
    var filtered: [(window: NSWindow, model: ProcessTextsFilter)] { of() }
    /// The entries of one kind.
    private func of<Model: ProcessTextsRows>() -> [(window: NSWindow, model: Model)] { entries.compactMap { entry in (entry.model as? Model).map { (entry.window, $0) } } }

    // Seams: a row orders no window front and touches no saved frame.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (_ window: NSWindow, _ beside: NSWindow?) -> Void = { window, beside in
        if !window.setFrameUsingName(ProcessTextsWindows.frameName(window)) { window.centerOnScreen() }
        guard let beside else { return }
        window.cascadeTopLeft(from: window.cascadeTopLeft(from: NSPoint(x: beside.frame.minX, y: beside.frame.maxY)))
    }
    var keepFrame: (NSWindow) -> Void = { $0.saveFrame(usingName: ProcessTextsWindows.frameName($0)) }
    private static func frameName(_ window: NSWindow) -> String { window.identifier == filteredIdentifier ? "ProsperProcessFilteredTextsWindow" : "ProsperProcessTextsWindow" }

    init(_ bytes: ProcessBytesWindows) {
        self.bytes = bytes
        // It comes before `state` is set; program and reader are set before it.
        states = bytes.desk.$state.sink { [weak self] in self?.take($0) }
        bytes.desk.onTexts = { [weak self] news in
            guard let self, let program = desk.program else { return }
            windows.first { $0.model.program.isSame(program) }?.model.hear(news)
        }
        bytes.onTexts = { [weak self] in self?.open($0, readMap: $1) }
    }

    /// Asks the person, if this program is not open already, and opens its window; or brings the one that is there to the front.
    /// The answer: why not, or nil.
    func open(_ program: ProcessLabChoice, readMap: @escaping @Sendable () async -> MemoryMapReading?) -> String? {
        guard extLive else { return ProcessMemoryDesk.isOff }
        if let entry = windows.first(where: { $0.model.program.isSame(program) }) {
            present(entry.window)
            return nil
        }
        guard windows.count < Self.most else { return Self.full }
        if let why = desk.open(program) { return why }
        let model = ProcessTextsModel(program, line: bytes.line, takeNumber: { [weak self] in self?.next() ?? 1 })
        model.onGone = { [weak self] number, why in self?.filtered.forEach { $0.model.gone(number, why) } }
        let window = Self.build(model, Self.themedIdentifier, Self.title, ProcessTextsView.usualSize, ProcessTextsView.smallestSize) { ProcessTextsView(model: model) }
        add(window, model, beside: windows.last?.window, readMap)
        return nil
    }

    /// Only by the person, in a window that has the access, so nobody is asked. The answer: why not.
    private func filter(_ program: ProcessLabChoice, _ source: ProcessTextsSource, _ matcher: RowMatcher, _ readMap: @escaping @Sendable () async -> MemoryMapReading?) -> String? {
        guard filtered.count < Self.most else { return Self.filteredFull }
        let model = ProcessTextsFilter(program, line: bytes.line, source, matcher)
        let window = Self.build(model, Self.filteredIdentifier, Self.filteredTitle, ProcessTextsFilterView.usualSize, ProcessTextsFilterView.smallestSize) { ProcessTextsFilterView(model: model) }
        add(window, model, beside: filtered.last?.window, readMap)
        model.begin()
        return nil
    }

    private func add(_ window: NSWindow, _ model: ProcessTextsRows, beside: NSWindow?, _ readMap: @escaping @Sendable () async -> MemoryMapReading?) {
        let program = model.program
        model.onFilter = { [weak self] in self?.filter(program, $0, $1, readMap) }
        model.onCancel = { [weak self] in self?.desk.cancel() }
        model.onAsk = { [weak self, weak model] in
            guard let self, let model else { return nil }
            if let why = desk.open(program) { return why }
            hold(model)
            return nil
        }
        model.onBytes = { [weak self, weak model] range in
            Task {
                let map = await readMap()
                guard let self, let model, model.phase == .open else { return }
                if let why = self.showBytes(program, range, map, readMap) { model.tell(why) }
            }
        }
        rememberFrame(window, beside)
        window.clampToContentMinSize()
        window.keep(onTop: isOnTop())
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor (NSWindow) -> Void) -> NSObjectProtocol {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { run(window) } }
            }
        }
        entries.append(Entry(window: window, model: model, observers: [
            watch(NSWindow.didChangeOcclusionStateNotification) { [weak self] in self?.look($0) },
            watch(NSWindow.willCloseNotification) { [weak self] in self?.closed($0) },
        ]))
        hold(model)
        present(window)
        window.makeFirstResponder(nil)
        look(window)
    }

    private func next() -> UInt32 {
        last = last == .max ? 1 : last + 1
        return last
    }
    private func hold(_ model: ProcessTextsRows) {
        desk.opened(model)
        model.take(desk.state)
    }
    private func look(_ window: NSWindow) { entries.first { $0.window === window }?.model.isVisible = !isCovered(window) }

    private func showBytes(_ program: ProcessLabChoice, _ range: ClosedRange<UInt64>, _ map: MemoryMapReading?, _ readMap: @escaping @Sendable () async -> MemoryMapReading?) -> String? {
        guard let map, let region = ProcessBytesModel.region(at: range.lowerBound, in: map) else { return ProcessBytesModel.isGone }
        return bytes.open(program, region, in: map, readMap: readMap, at: range)
    }

    /// The states are of the program that the desk has; without one, of nobody's any more.
    private func take(_ state: ProcessMemoryDesk.State) {
        for entry in entries where desk.program?.isSame(entry.model.program) != false {
            // Asked for again, perhaps from a window of the bytes: this one has the access too.
            if state == .asking { desk.opened(entry.model) }
            entry.model.take(state)
        }
    }

    /// The window of the program is closed.
    func close(of id: ProcessIdentity) { close { $0.program.id == id } }
    private func close(_ which: (ProcessTextsRows) -> Bool) { for entry in entries where which(entry.model) { entry.window.close() } }
    func follow(onTop: Bool) { for entry in entries { entry.window.keep(onTop: onTop) } }

    private func closed(_ window: NSWindow) {
        guard let place = entries.firstIndex(where: { $0.window === window }) else { return }
        let entry = entries.remove(at: place)
        for observer in entry.observers { NotificationCenter.default.removeObserver(observer) }
        keepFrame(window)
        entry.model.isVisible = false
        entry.model.stop()
        desk.closed(entry.model)
        DockPolicy.windowDidHide(window)
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ProcessTextsRows, _ identifier: NSUserInterfaceItemIdentifier, _ title: String, _ usual: (CGFloat) -> NSSize, _ smallest: (CGFloat) -> NSSize,
                              @ViewBuilder _ view: @escaping () -> some View) -> NSWindow {
        // keepsViews: a new theme or size leaves the table, its selection and its place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true, content: view))
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W, not on Escape
        window.onKey = { [weak model] in model?.key($0) ?? false }
        window.title = title                // never a text, an address or what was typed
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = identifier
        window.setContentSize(usual(ThemeRuntime.scale))
        window.contentMinSize = smallest(ThemeRuntime.scale)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}

/// From top to bottom: the program, what to look for, how the access stands, the texts, and how many there are.
struct ProcessTextsView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessTextsModel
    static let voice = "Only texts that contain this"
    static let forms: [(TextForms, String, String)] = [
        (.utf8, "UTF-8 and ASCII", "Texts of one byte for each plain letter"), (.utf16, "UTF-16", "Texts of two bytes for each letter"),
    ]
    static let kinds: [(MemoryKinds, String, String)] = [
        (.own, "Own memory", "What the program made itself: heap, stacks and the like"),
        (.libraries, "Libraries", "Code and data of the program and of the libraries it brings along, without the system's own"),
        (.mapped, "Mapped files and shared memory", "Files the program has in its memory, and what it shares with other programs"),
    ]
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 900 * scale, height: 560 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 640 * scale, height: 320 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(5)) {
                Text(verbatim: model.name).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                bar
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: sz(14)) { forms; kinds }
                    VStack(alignment: .leading, spacing: sz(4)) { HStack(spacing: sz(14)) { forms }; HStack(spacing: sz(14)) { kinds } }
                }
                if let why = model.whyNot { ProcessLabWrong(text: why) }
                if model.choices.memory.contains(.libraries) { text(ProcessTextsChoices.systemLeftOut) }
                ProcessTextsQuestionLine(model: model)
                ProcessTextsAccess(model: model)
                if let note = model.note { ProcessLabWrong(text: note) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
            border
            ProcessLabRowsView(source: model, turn: model.rowsTurn, generation: liveTheme.generation, made: { [weak model] in model?.pane = $0 })
                .overlay {
                    if let instead = model.instead {
                        Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
            border
            ProcessTextsSum(model: model)
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }
    private func text(_ words: String) -> some View {
        Text(verbatim: words).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var bar: some View {
        HStack(spacing: sz(10)) {
            ProcessLabField(prompt: "Contains", voice: Self.voice, text: model.choices.typed, set: { [weak model] in model?.choices.typed = $0 }, enter: { [weak model] in model?.find() },
                            escape: { [weak model] in model?.escapeField() }, made: { [weak model] in model?.field = $0 })
                .help("Finds only the texts with this in them (\u{2318}F). Return begins the look, Escape empties the field.")
            StableMenu("processtexts.least", entries: model.choices.least, run: { [weak model] (count: Int) in model?.choices.least = count }) { now, run in
                ForEach(ProcessLabMemoryTexts.leasts, id: \.self) { count in
                    Button { run(count) } label: { if count == now { Label(ProcessLabMemoryTextsView.least(count), systemImage: "checkmark") } else { Text(ProcessLabMemoryTextsView.least(count)) } }
                }
            } label: { now in Text(ProcessLabMemoryTextsView.least(now)).font(Neon.font(11)) }
                .menuStyle(.borderlessButton).fixedSize()
                .help("The smallest length of a text. With a larger one fewer texts are found that are none.")
                .accessibilityLabel("Smallest length").accessibilityValue(ProcessLabMemoryTextsView.least(model.choices.least))
            if model.isLooking {
                ProcessButton(title: "Stop") { [weak model] in model?.stopLooking() }.help("Ends the look. The texts found until then stay.")
            } else {
                ProcessButton(title: "Find Texts", isOn: model.mayFind) { [weak model] in model?.find() }.help("Looks through the memory as it is now (\u{2318}R)")
            }
            ProcessTextsFilterButton(model: model)
        }
    }

    private var forms: some View { ForEach(Self.forms, id: \.1) { form, title, hint in box(title, hint, \.forms, form) } }
    private var kinds: some View { ForEach(Self.kinds, id: \.1) { kind, title, hint in box(title, hint, \.memory, kind) } }
    private func box<Set: OptionSet>(_ title: String, _ hint: String, _ place: WritableKeyPath<ProcessTextsChoices, Set>, _ one: Set) -> some View where Set.Element == Set {
        Toggle(isOn: Binding(get: { model.choices[keyPath: place].contains(one) }, set: { [weak model] isOn in
            if isOn { model?.choices[keyPath: place].formUnion(one) } else { model?.choices[keyPath: place].subtract(one) }
        })) {
            Text(title).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
        }
        .toggleStyle(.checkbox).help(hint)
    }
}

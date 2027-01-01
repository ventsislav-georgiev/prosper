import AppKit
import ProsperClipboard
import ProsperEngineKernel
import StatsCore

/// #3440: the Process Inspector's one item in the menu bar, off at first. It is there only while the extension is on. Without
/// it nothing is read, timed or listened to. `ProcessInspectorWindow` sets `extLive`, the settings page and the menu call `reload`.
@MainActor
final class ProcessMenuBar: NSObject, NSViewToolTipOwner {
    static let shared = ProcessMenuBar()

    /// Opens the small window under the button, at a section. false: there is none, and the main window opens.
    static var openSmall: @MainActor (_ button: NSStatusBarButton, _ section: ProcessMenuBarSection) -> Bool = { _, _ in false }

    static let title = "Process Inspector", symbol = "waveform.path.ecg.rectangle"
    static let autosaveName = "ProsperProcessInspector"
    /// The menu changed the meters: an open settings page shows them.
    static let changed = Notification.Name("ProsperProcessMenuBarChanged")

    var extLive = false { didSet { if extLive != oldValue { reload() } } }

    // Seams: a row reads nothing of this Mac, opens no window and no menu.
    var load: () -> ProcessMenuBarChoice = { Preferences.processInspectorMenuBar }
    var keep: (ProcessMenuBarChoice) -> Void = { Preferences.processInspectorMenuBar = $0 }
    var interval: () -> ProcessInterval = { Preferences.processInspectorInterval }
    /// One for each time the item starts to read, so that one that hangs holds up no later one.
    var makeRead: () -> @Sendable (Set<ProcessMenuBarPart>) async -> ProcessMenuBarSample = {
        let reader = ProcessMenuBarReader()
        return { await reader.read($0) }
    }
    var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) }
    var memory = Double(SystemFacts.current.physicalMemory)
    var isStrong: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    var screenCenter: (ScreenGate.Event) -> NotificationCenter = {
        ScreenGate.center(for: $0) == .distributed ? DistributedNotificationCenter.default() : NSWorkspace.shared.notificationCenter
    }
    var screenNow: () -> ScreenGate = { ScreenGate.atStart() }
    /// The menu hangs on the item only while it is open: else each click would open it.
    var popUp: (NSMenu, NSStatusItem) -> Void = { menu, item in
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }
    var programs = ProcessMenuBarPrograms()

    private(set) var choice = ProcessMenuBarChoice()
    private(set) var item: NSStatusItem?
    private(set) var picture: ProcessMenuBarPicture?
    private(set) var samples: [ProcessMenuBarSample] = []
    /// How often the item got another picture.
    private(set) var drawn = 0
    private var task: Task<Void, Never>?, asked: Set<ProcessMenuBarPart> = []
    private var screen = ScreenGate(), observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var area: NSTrackingArea?, tip: (tag: NSView.ToolTipTag, width: CGFloat)?
    var isReading: Bool { task != nil }

    // The program that is busiest, for the tip: only while the pointer is there.
    private var tipTask: Task<Void, Never>?
    private(set) var busiest: ProcessMenuBarBusiest?

    /// Also at every change of the choice.
    func reload() {
        choice = load()
        guard extLive, choice.isOn else { return stop() }
        if item == nil { start() }
        run()
        draw()
    }

    func change(_ edit: (inout ProcessMenuBarChoice) -> Void) {
        var new = load()
        edit(&new)
        keep(new)
        reload()
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    private func start() {
        let kept = Preferences.processInspectorFrame
        ProcessGraphStyle.set(isClassic: kept.hasClassicGraphs)
        ProcessMarkTime.set(kept.markSeconds)       // #3543: its windows of single programs have marks too
        let item = ProsperStatusItems.bar.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = Self.autosaveName
        ProsperStatusItems.register(item, role: .content, name: Self.title)
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel(Self.title)
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            button.addTrackingArea(area)
            self.area = area
        }
        self.item = item
        for (name, event) in ScreenGate.notifications {
            let center = screenCenter(event)
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screenChanged(event) }
            }))
        }
        screen = screenNow()        // after the observers: what changes from here on is heard
    }

    private func stop() {
        task?.cancel()
        task = nil
        pointerWent()
        for (center, observer) in observers { center.removeObserver(observer) }
        observers = []
        (samples, picture) = ([], nil)
        guard let item else { return }
        if let area { item.button?.removeTrackingArea(area) }
        if let tip { item.button?.removeToolTip(tip.tag) }
        (area, tip) = (nil, nil)
        ProsperStatusItems.bar.removeStatusItem(item)
        self.item = nil
    }

    private func screenChanged(_ event: ScreenGate.Event) {
        let was = screen.hidden
        screen.apply(event)
        guard screen.hidden != was else { return }
        if screen.hidden, !samples.isEmpty { samples.append(ProcessMenuBarSample()) }       // the graph has a gap there
        run()
    }

    // MARK: reading

    /// The pace of the window, but never more often than every 2 seconds.
    static func wait(_ interval: ProcessInterval) -> Duration { max(interval.time, .seconds(2)) }

    /// Starts anew: at once, then after each wait. A wait begins when the reading before it has ended.
    private func run() {
        let parts = choice.parts
        // Another form or order of the same values reads nothing more.
        if task != nil, parts == asked, !screen.hidden { return }
        task?.cancel()
        (task, asked) = (nil, parts)
        guard item != nil, !screen.hidden, !parts.isEmpty else { return }
        let read = makeRead(), pause = pause
        task = Task { [weak self] in
            while !Task.isCancelled {
                let sample = await read(parts)
                guard !Task.isCancelled, let wait = self?.take(sample) else { return }
                do { try await pause(wait) } catch { return }
            }
        }
    }

    private func take(_ sample: ProcessMenuBarSample) -> Duration {
        samples = Array((samples + [sample]).suffix(ProcessMenuBarPicture.samples))
        draw()
        return Self.wait(interval())
    }

    private func draw() {
        guard let button = item?.button else { return }
        let new = ProcessMenuBarPicture(choice.meters, samples, memory: memory, isStrong: isStrong())
        guard new != picture else { return }
        picture = new
        drawn += 1
        if new.parts.isEmpty {
            let icon = NSImage(systemSymbolName: Self.symbol, accessibilityDescription: nil) ?? NSImage()
            icon.isTemplate = true
            button.image = icon
        } else {
            button.image = new.image()
        }
        button.setAccessibilityValue(choice.meters.map { "\($0.kind.title) \($0.number(samples.last, memory: memory))" }.joined(separator: ", "))
        // Its text is asked for when the pointer rests there.
        let width = button.image?.size.width ?? 0
        guard tip?.width != width else { return }
        if let tip { button.removeToolTip(tip.tag) }
        tip = (button.addToolTip(NSRect(x: 0, y: 0, width: width + 40, height: 100), owner: self, userData: nil), width)
    }

    // MARK: the tip

    @objc func mouseEntered(with event: NSEvent) { pointerCame() }
    @objc func mouseExited(with event: NSEvent) { pointerWent() }

    /// One look at the programs, so that the busiest is known when the tip comes.
    func pointerCame() {
        guard item != nil, tipTask == nil else { return }
        let programs = programs
        tipTask = Task { [weak self] in
            let rows = await programs.list()
            guard !Task.isCancelled else { return }
            self?.busiest = rows.map(ProcessMenuBarBusiest.init)
        }
    }
    func pointerWent() {
        tipTask?.cancel()
        (tipTask, busiest) = (nil, nil)
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        pointerCame()
        return tipText
    }

    var tipText: String {
        var seen: Set<ProcessMenuBarMeter.Kind> = []
        let lines = choice.meters.filter { seen.insert($0.kind).inserted }.map { $0.line(samples.last, memory: memory) }
        return ((lines.isEmpty ? [Self.title] : lines) + [busiest.map(\.text) ?? "Busiest program: reading\u{2026}"]).joined(separator: "\n")
    }

    // MARK: a press

    @objc private func clicked(_ button: NSStatusBarButton) { press(NSApp?.currentEvent, button) }

    /// Space, Return and VoiceOver come here too, without a click.
    func press(_ event: NSEvent?, _ button: NSStatusBarButton) {
        guard let item else { return }
        if screen.hidden { screenChanged(.popoverShown) }       // somebody is here: a wake or an unlock was missed
        if Self.isMenu(event) { return popUp(menu(), item) }
        let place = event?.type == .leftMouseUp ? button.convert(event?.locationInWindow ?? .zero, from: nil).x : nil
        if !Self.openSmall(button, section(at: place, in: button.bounds.width)) { programs.show() }
    }

    static func isMenu(_ event: NSEvent?) -> Bool {
        event?.type == .rightMouseUp || event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true
    }

    /// The meter under the pointer; the first one for a key. Of an item that is a plain icon: all graphs.
    func section(at x: CGFloat?, in width: CGFloat) -> ProcessMenuBarSection {
        guard let picture, let first = choice.meters.first else { return .graphs }
        guard let x, picture.parts.count == choice.meters.count else { return first.kind.section }
        var right = (width - CGFloat(picture.width)) / 2 - CGFloat(ProcessMenuBarPicture.gap) / 2
        for (meter, part) in zip(choice.meters, picture.parts) {
            right += CGFloat(part.width + ProcessMenuBarPicture.gap)
            if x < right { return meter.kind.section }
        }
        return choice.meters.last?.kind.section ?? .graphs
    }
}

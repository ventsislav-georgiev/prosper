import AppKit
import Combine
import ProcessHelperAppSide
import StatsCore
import SwiftUI

/// #3677: the button of the page Memory that clears the memory caches. The root helper does it, after macOS asked for an administrator.
/// Only a person's press starts it. One for each window; it has no timer and reads nothing by itself.
@MainActor
final class SystemCaches: ObservableObject {
    /// One press. A test gives its own.
    struct Press {
        var start: @MainActor () async -> HelperActOutcome
        var giveUp: @MainActor () -> Void
    }

    static let title = "Clear Caches\u{2026}", busy = "Clearing\u{2026}"
    static let hint = "Clears the files that macOS keeps in memory, as Apple's tool purge does. macOS does this by itself when a program needs the memory, so it is rarely of use. Asks for an administrator."
    static let plain = "The caches were cleared."
    static let unknown = "The helper gave no answer, so it is not known whether the caches were cleared."

    @Published private(set) var isRunning = false
    /// What came of the last press.
    @Published private(set) var said: String?
    /// Why it cannot be pressed, and how to change that. nil: it can.
    @Published private(set) var way: String?

    private let helper: ProcessHelperSwitch?, make: () -> Press?
    private weak var model: SystemInfoModel?
    private var watch: AnyCancellable?, current: Press?, isOver = false
    private var before: MemorySample?
    /// Cleared, and the page is to be read anew: the last reading before that.
    private var since: Int?

    /// Without `helper` it stays grey.
    init(_ helper: ProcessHelperSwitch? = nil, make: (() -> Press?)? = nil) {
        self.helper = helper
        self.make = make ?? {
            helper.map { helper in
                let run = HelperActRun(helper.client, .purge, [])
                return Press(start: { await run.start() }, giveUp: { run.giveUp() })
            }
        }
        way = Self.way(helper?.state ?? .absent)
    }

    static func way(_ state: ProcessHelperSwitch.State) -> String? {
        switch state {
        case .on(nil): nil
        case .absent: "This needs Prosper's helper, which is not there."
        case .checking: "Prosper is asking its helper. One moment."
        case .off(nil): "This needs Prosper's helper: turn on \(ProcessHelperSwitch.title) in the menu Tools of Process Inspector."
        default: "\(state.sentence ?? "") See \(ProcessHelperSwitch.title) in the menu Tools of Process Inspector."
        }
    }

    var tip: String { way ?? Self.hint }

    /// The window is there.
    func begin(_ model: SystemInfoModel) {
        self.model = model
        watch = helper?.$state.sink { [weak self] state in
            guard let self else { return }
            if way != Self.way(state) { way = Self.way(state) }
            // After a launch nobody has asked the helper yet, and the main window may never be opened.
            if state == .checking { Task { [weak self] in self?.look() } }
        }
    }
    private func look() { if !isOver, helper?.state == .checking { helper?.look() } }

    func press() {
        guard way == nil, !isRunning, !isOver, let run = make() else { return }
        (isRunning, said, since, current, before) = (true, nil, nil, run, model?.reading.detail.memory)
        Task { [weak self] in
            let outcome = await run.start()
            self?.ended(outcome, run)
        }
    }

    private func ended(_ outcome: HelperActOutcome, _ run: Press) {
        (isRunning, current) = (false, nil)
        switch outcome {
        case .alone(.done):
            since = model?.readMemory()
            if since == nil { say(Self.plain) }
        case .busy:
            run.giveUp()        // nothing here asks a second time: a new press does
            say(outcome.sentence)
        case .notKnown: say(Self.unknown)
        default: say(outcome.sentence)
        }
    }

    /// The page was read for the reading `taken`. Only one from after the end counts.
    func take(_ memory: MemorySample?, of taken: Int) {
        guard let since, taken > since else { return }
        self.since = nil
        say(Self.words(before, memory))
    }

    /// Nobody sees the page any more: a later reading would say what other programs did meanwhile.
    func rest() {
        guard since != nil else { return }
        since = nil
        say(Self.plain)
    }

    /// Another page. What was said there is not said again an hour later.
    func leave() { if since == nil { said = nil } else { rest() } }

    /// The window is closed. What is asked is withdrawn; what macOS has begun goes on.
    func stop() {
        isOver = true
        watch = nil
        current?.giveUp()
    }

    private func say(_ text: String?) {
        guard !isOver else { return }
        said = text
        if let text { model?.announce(text) }
    }

    static func words(_ before: MemorySample?, _ after: MemorySample?) -> String {
        guard let before, let after else { return plain }
        func less(_ one: UInt64, _ other: UInt64) -> String? { one > other ? SystemText.text(Double(one - other), .bytes) : nil }
        let all = [less(before.used, after.used).map { "\($0) less memory is used" }, less(before.cached, after.cached).map { "\($0) less is kept for cached files" }].compactMap(\.self)
        return all.isEmpty ? "Cleared, and the numbers are as before." : "Cleared. \(all.joined(separator: ", and "))."
    }
}

private struct SystemCachesKey: EnvironmentKey { static var defaultValue: SystemCaches? { nil } }
extension EnvironmentValues {
    /// #3677: nil: no button.
    var systemCaches: SystemCaches? {
        get { self[SystemCachesKey.self] }
        set { self[SystemCachesKey.self] = newValue }
    }
}

/// The button, and at its right what came of it. As high with words as without, so that no graph jumps.
struct SystemCachesRow: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var caches: SystemCaches
    static var height: CGFloat { sz(30) }

    var body: some View {
        HStack(spacing: sz(10)) {
            Host(isRunning: caches.isRunning, isEnabled: caches.way == nil && !caches.isRunning, tip: caches.tip, generation: liveTheme.generation,
                 press: { [weak caches] in caches?.press() })
                .disabled(caches.way != nil || caches.isRunning).fixedSize()
            if let said = caches.said {
                Text(said).font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(2).help(said)
            }
            Spacer(minLength: 0)
        }
        .frame(height: Self.height)
    }

    private struct Host: NSViewRepresentable {
        let isRunning: Bool, isEnabled: Bool, tip: String, generation: Int, press: () -> Void
        func makeNSView(context: Context) -> SystemCachesButton { SystemCachesButton() }
        func updateNSView(_ view: SystemCachesButton, context: Context) {
            view.run = press
            view.show(isRunning ? SystemCaches.busy : SystemCaches.title, isEnabled: isEnabled, tip: tip, generation)
        }
    }
}

/// AppKit's, as the switch of the cores: the keys of the window find it, and a grey one still has its hint.
final class SystemCachesButton: NSButton {
    var run: () -> Void = {}
    private struct Shown: Equatable { let name: String, isEnabled: Bool, tip: String, generation: Int }
    private var shown: Shown?

    init() {
        super.init(frame: .zero)
        setButtonType(.momentaryChange)
        (isBordered, focusRingType) = (false, .exterior)
        (target, action) = (self, #selector(pressed))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ name: String, isEnabled: Bool, tip: String, _ generation: Int) {
        let new = Shown(name: name, isEnabled: isEnabled, tip: tip, generation: generation)
        guard shown != new else { return }
        shown = new
        self.isEnabled = isEnabled
        attributedTitle = NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: sz(12)), .foregroundColor: NSColor(isEnabled ? Neon.textPrimary : Neon.textSecondary),
        ])
        toolTip = tip
        setAccessibilityLabel(name)
        setAccessibilityHelp(tip)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private var plate: NSBezierPath { NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: sz(5), yRadius: sz(5)) }
    override var intrinsicContentSize: NSSize {
        let size = attributedTitle.size()
        return NSSize(width: size.width.rounded(.up) + sz(20), height: size.height.rounded(.up) + sz(6))
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(isHighlighted || !isEnabled ? Neon.card : Neon.cardHi).setFill()
        plate.fill()
        NSColor(Neon.stroke).setStroke()
        plate.stroke()
        super.draw(dirtyRect)
    }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { plate.fill() }

    override var acceptsFirstResponder: Bool { isEnabled }
    @objc private func pressed() { run() }
    override func keyDown(with event: NSEvent) {
        guard SystemLabel.isOpening(event), isEnabled else { return super.keyDown(with: event) }
        if !event.isARepeat { performClick(nil) }
    }
    /// AppKit's own presses it, but answers false.
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }
}

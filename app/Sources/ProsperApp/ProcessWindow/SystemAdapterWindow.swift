import AppKit
import StatsCore
import SwiftUI

/// #3578: which adapter a window is about.
struct SystemAdapterAsked {
    /// "en0"
    let id: String
    /// "Wi-Fi"; the same as `id` where System Settings has no name for it.
    let name: String
}

/// #3578: one adapter, read each second while its window can be seen. The bytes are those of the network page, from the same
/// history. No address of any kind is asked for.
@MainActor
final class SystemAdapterModel: ObservableObject, ProcessAddressModel {
    static func key(_ asked: SystemAdapterAsked) -> String { asked.id }
    static let goneWords = "This adapter is gone.", untold = "macOS does not tell this.", untoldNow = "Not known: macOS gave no list of adapters."

    /// Everything the lines are made of.
    struct Reading: Equatable {
        var detail: NetworkDetail?
        var bytes: NetworkAdapter?
        var since: Date?, at = Date()
        var isGone = false
        /// macOS gave no list the last time.
        var isUnread = false
    }
    @Published private(set) var reading = Reading()

    let asked: SystemAdapterAsked
    private let history: MacHistory?, read: @Sendable (String) -> NetworkDetailAnswer
    private var token: MacHistory.Token?, isStarted = false, isStopped = false, isReading = false
    /// Goes up when the window is hidden: an answer from before is dropped.
    private var turn = 0, taken: Int?

    init(_ asked: SystemAdapterAsked, history: MacHistory?, read: @escaping @Sendable (String) -> NetworkDetailAnswer) {
        (self.asked, self.history, self.read) = (asked, history, read)
    }

    var whom: String { asked.name == asked.id ? asked.id : "\(asked.name) (\(asked.id))" }
    var title: String { "Adapter \(whom)" }

    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            if isCovered { rest() } else { wake() }
        }
    }
    func start() {
        guard !isStarted else { return }
        isStarted = true
        wake()
    }
    func stop() {
        isStopped = true
        rest()
    }

    private func wake() {
        guard isStarted, !isStopped, !isCovered, token == nil else { return }
        token = history?.hold([.network]) { [weak self] in self?.take() }
    }
    private func rest() {
        token?.release()
        (token, taken) = (nil, nil)
        turn += 1
    }

    private func take() {
        guard token != nil, let history, !isReading else { return }
        let now = history.samples()
        guard now.taken != taken else { return }
        taken = now.taken
        isReading = true
        let mine = turn, read = read, id = asked.id
        Task { [weak self] in
            let answer = await ProcessDetailWork.kernel { read(id) }
            guard let self else { return }
            isReading = false
            guard mine == turn else { return take() }       // hidden meanwhile: then `take` does nothing, unless it is seen again
            put(answer, now.latest, at: now.samples.last?.time ?? Date())
        }
    }

    /// What is gone keeps its last values.
    private func put(_ answer: NetworkDetailAnswer, _ latest: MacNow, at time: Date) {
        var new = reading
        switch answer {
        case .there(let detail):
            new = Reading(detail: detail, bytes: latest.network?.adapters.first { $0.name == asked.id }, since: latest.networkSince, at: time)
        case .gone: (new.isGone, new.isUnread) = (true, false)
        case .unread: new.isUnread = true
        }
        if new != reading { reading = new }
    }

    // MARK: in words

    struct Line: Equatable { let title: String, text: String, hint: String }
    struct Group: Equatable { let title: String, lines: [Line] }

    /// Under the name. Empty: nothing is to be said.
    var status: String { reading.isGone ? Self.goneWords : reading.isUnread ? Self.untoldNow : "" }
    var groups: [Group] { Self.groups(asked, reading) }

    static func groups(_ asked: SystemAdapterAsked, _ now: Reading) -> [Group] {
        let detail = now.detail, bytes = now.bytes, link = detail?.link, soon = ProcessColumnSpec.tooEarly
        /// Before the first answer nothing is known of anything.
        func said(_ text: String?) -> String { detail == nil ? soon : text ?? untold }
        func count(_ title: String, _ value: UInt64?, _ hint: String) -> Line {
            Line(title: title, text: said(value.map { $0.formatted() }), hint: hint)
        }
        /// A driver that does not count them leaves a 0, as one that saw none.
        func multicast(_ title: String, _ value: UInt64?, _ hint: String) -> Line {
            value == 0 ? Line(title: title, text: "None, or not counted here", hint: hint) : count(title, value, hint)
        }
        func sum(_ title: String, _ value: UInt64?, _ hint: String) -> Line {
            Line(title: title, text: detail == nil || value == nil ? soon : SystemText.text(value.map { Double($0) }, .bytes),
                 hint: value.map { "\(hint): \($0.formatted()) bytes" } ?? hint)
        }
        func rate(_ title: String, _ value: Double?, _ hint: String) -> Line {
            Line(title: title, text: detail == nil || value == nil ? soon : SystemText.bits(bytes: value),
                 hint: "\(hint), on average since the reading before" + (value.map { ": \(SystemText.text($0, .bytesPerSecond))" } ?? ""))
        }
        let all = bytes.map { $0.received.addingReportingOverflow($0.sent) }.flatMap { $0.overflow ? nil : $0.partialValue }
        let since = now.since.map { SystemText.since($0, now: now.at) }
        return [
            Group(title: "Adapter", lines: [
                Line(title: "Name", text: asked.name == asked.id ? asked.id : "\(asked.name) (\(asked.id))", hint: "The name in System Settings, or the one macOS uses itself"),
                Line(title: "State", text: said(link?.isConnected.map { $0 ? "Up: connected" : "Down: not connected" }), hint: "As the network page has it under Link state"),
                Line(title: "Link Speed", text: said(link?.speed.map { SystemText.bits($0) }), hint: "How fast the connection can be, in bits per second"),
                Line(title: "Kind", text: said(detail?.kind), hint: "What sort of adapter it is"),
                Line(title: "Largest Packet", text: said(detail?.largestPacket.map { "\($0.formatted()) bytes" }), hint: "The most bytes that one packet carries (MTU)"),
            ]),
            Group(title: since.map { "Bytes \($0.prefix(1).lowercased())\($0.dropFirst())" } ?? "Bytes", lines: [
                sum("Received", bytes?.received, "Received while Prosper looked"),
                sum("Sent", bytes?.sent, "Sent while Prosper looked"),
                sum("Total", all, "Received and sent while Prosper looked"),
                rate("Receiving Now", bytes?.receive, "Received per second"),
                rate("Sending Now", bytes?.send, "Sent per second"),
                Line(title: "Use of the Link", text: use(link?.speed, bytes, isRead: detail != nil), hint: "The busier of the two directions, as a part of the link speed"),
            ]),
            Group(title: "Packets since the adapter began", lines: [
                count("Received", detail?.packetsReceived, "Packets received since this Mac started, or since the adapter was made"),
                count("Sent", detail?.packetsSent, "Packets sent since this Mac started, or since the adapter was made"),
                multicast("Multicast Received", detail?.multicastReceived, "Packets received that went to many computers at once"),
                multicast("Multicast Sent", detail?.multicastSent, "Packets sent that went to many computers at once"),
                count("Lost on the Way In", detail?.lostIn, "Packets that arrived and that macOS had no room for"),
                count("Errors In", detail?.errorsIn, "Packets that arrived damaged"),
                count("Errors Out", detail?.errorsOut, "Packets that could not be sent"),
                count("Collisions", detail?.collisions, "Times two computers sent at once on one cable. Networks of today have none"),
            ]),
        ]
    }

    private static func use(_ speed: Double?, _ bytes: NetworkAdapter?, isRead: Bool) -> String {
        guard isRead else { return ProcessColumnSpec.tooEarly }
        guard let speed, speed > 0 else { return "Not known without a link speed" }
        guard let receive = bytes?.receive, let send = bytes?.send else { return ProcessColumnSpec.tooEarly }
        return SystemText.text(min(max(receive, send) * 8 / speed, 1), .percent)
    }

    /// All of it, as the button Copy takes it.
    var text: String {
        ([whom, status].filter { !$0.isEmpty } + groups.flatMap { group in ["", group.title] + group.lines.map { "\($0.title): \($0.text)" } }).joined(separator: "\n")
    }
    func copy() {
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(text, forType: .string)
    }
}

/// #3578: the small windows of adapters, one for each. They stay when System Information closes.
@MainActor
final class SystemAdapterWindows: ProcessAddressWindows<SystemAdapterModel> {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.systemAdapterWindow")
    static let full = "\(most) windows of adapters are open. Close one first."
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 360 * scale, height: 532 * scale) }
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 420 * scale, height: 540 * scale) }

    /// What the windows read. Until the app sets it: nothing.
    @MainActor final class Ways {
        var history: MacHistory?, read: @Sendable (String) -> NetworkDetailAnswer = { _ in .unread }
    }
    let ways: Ways
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) || $0.isMiniaturized }

    init() {
        let ways = Ways()
        self.ways = ways
        super.init(Kind(identifier: Self.themedIdentifier, full: Self.full, frameName: "ProsperSystemAdapterWindow",
                        minSize: { SystemAdapterWindows.contentMinSize(scale: $0) }, usualSize: { SystemAdapterWindows.usualSize(scale: $0) },
                        make: { asked, _ in SystemAdapterModel(asked, history: ways.history, read: ways.read) },
                        view: { AnyView(SystemAdapterView(model: $0)) }))
    }

    func goLive() {
        ways.history = .shared
        ways.read = { NetworkLinks.shared.detail(of: $0) }
    }

    /// Nothing is read for a window that nobody sees.
    override func prepare(_ window: ProcessDetailNSWindow, _ model: SystemAdapterModel) {
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            window.watchers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window, weak model] _ in
                MainActor.assumeIsolated {
                    if let window { model?.isCovered = self?.isCovered(window) ?? true }
                }
            })
        }
    }
}

struct SystemAdapterView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: SystemAdapterModel
    @State private var place = ProcessMenuPlace()

    static let how = "Read every second while this window can be seen."

    var body: some View {
        VStack(spacing: 0) {
            ProcessAddressHeader(whom: model.whom, hint: model.whom, how: Self.how, status: model.status)
            VStack(spacing: sz(2)) {
                ForEach(Array(model.groups.enumerated()), id: \.offset) { _, group in
                    ProcessFramedGroup(title: group.title) {
                        VStack(spacing: 0) { ForEach(group.lines, id: \.title) { row($0) } }
                    }
                }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(4))
            Spacer(minLength: 0)
            HStack(spacing: sz(8)) {
                ProcessButton(title: "Copy") { model.copy() }.help("Copy all lines as text")
                Spacer(minLength: 0)
                ProcessButton(title: "Close") { place.view?.window?.performClose(nil) }.help("Close this window (Escape)")
                    .background(ProcessMenuAnchor(place: place))
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
            .background(Neon.card)
            .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
        .background(SettingsBackground())
    }

    private func row(_ line: SystemAdapterModel.Line) -> some View {
        HStack(spacing: sz(6)) {
            Text(verbatim: line.title + ":").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1)
                .frame(width: sz(112), alignment: .leading).accessibilityHidden(true)            // the value says it
            ProcessValue(title: line.title, text: line.text, isPlain: true, hint: line.hint)
        }
        .frame(height: sz(16))
    }
}

// MARK: - The lines of the table

typealias SystemAdapterOpen = @MainActor (SystemAdapter) -> Void
private struct SystemAdapterOpenKey: EnvironmentKey { static let defaultValue: SystemAdapterOpen? = nil }
extension EnvironmentValues {
    /// Opens the window of an adapter. nil: there is none.
    var openAdapter: SystemAdapterOpen? {
        get { self[SystemAdapterOpenKey.self] }
        set { self[SystemAdapterOpenKey.self] = newValue }
    }
}

/// #3578: over the lines of the adapters' table: a click chooses one, a double click, Return or its menu opens its window. One
/// stop for Tab; up and down go from line to line there.
struct SystemAdapterLines: NSViewRepresentable {
    let rows: [SystemAdapter], generation: Int
    func makeNSView(context: Context) -> SystemAdapterLinesView { SystemAdapterLinesView() }
    func updateNSView(_ view: SystemAdapterLinesView, context: Context) {
        view.open = context.environment.openAdapter
        view.show(rows, generation)
    }
}

final class SystemAdapterLinesView: NSView, NSViewToolTipOwner {
    var open: SystemAdapterOpen?
    private(set) var rows: [SystemAdapter] = []
    /// Its "en0": it stays chosen when the lines change their order.
    private(set) var chosen: String? { didSet { if chosen != oldValue { needsDisplay = true } } }
    private var generation = -1
    private var high: CGFloat { SystemAdapterTable.line }
    private var place: Int? { rows.firstIndex { $0.id == chosen } }

    func show(_ rows: [SystemAdapter], _ generation: Int) {
        let isOther = rows.map(\.id) != self.rows.map(\.id)
        self.rows = rows
        if chosen != nil, place == nil { chosen = nil }
        if isOther || generation != self.generation { setTips() }
        self.generation = generation
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { open != nil && !rows.isEmpty }
    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(size)
        if size != old { setTips() }
    }

    private func setTips() {
        removeAllToolTips()
        for n in rows.indices { addToolTip(line(n), owner: self, userData: nil) }
        needsDisplay = true
    }
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String { row(at: point)?.tip ?? "" }

    private func line(_ n: Int) -> NSRect { NSRect(x: 0, y: CGFloat(n) * high, width: bounds.width, height: high) }
    private func row(at point: NSPoint) -> SystemAdapter? {
        guard bounds.contains(point), high > 0 else { return nil }
        return rows.indices.first { line($0).contains(point) }.map { rows[$0] }
    }

    override func mouseDown(with event: NSEvent) {
        guard open != nil, let row = row(at: convert(event.locationInWindow, from: nil)) else { return super.mouseDown(with: event) }
        window?.makeFirstResponder(self)
        chosen = row.id
        if event.clickCount == 2 { open?(row) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let open, let row = row(at: convert(event.locationInWindow, from: nil)) else { return nil }
        chosen = row.id
        let menu = NSMenu()
        menu.addItem(ProcessMenuItem(title: "Details\u{2026}") { open(row) })
        return menu
    }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard held.isEmpty, event.keyCode == 36 || event.keyCode == 76, let place else { return super.keyDown(with: event) }
        if !event.isARepeat { open?(rows[place]) }
    }

    /// From the window, which has up and down for its sections. With none chosen it is the first.
    func move(by step: Int) {
        guard let last = rows.indices.last else { return }
        let next = place.map { min(max($0 + step, 0), last) } ?? 0
        chosen = rows[next].id
        scrollToVisible(line(next))
    }

    override func becomeFirstResponder() -> Bool {
        if chosen == nil { move(by: 0) }
        needsDisplay = true
        return super.becomeFirstResponder()
    }
    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let place else { return }
        let hasKeys = window?.firstResponder === self, line = line(place)
        NSColor(Neon.blue).withAlphaComponent(hasKeys ? 0.22 : 0.12).setFill()
        line.fill(using: .sourceOver)
        guard hasKeys else { return }
        NSColor(Neon.blue).setStroke()
        NSBezierPath(rect: line.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
    override func isAccessibilityElement() -> Bool { false }        // each line says it, and has the action
}

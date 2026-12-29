import SwiftUI
import ProsperDCH
import ProsperEngineKernel

// #1625 (dch #516, 1.113.0, README v1.113.0:2132-2158): "since you were last here". When the focused pane's session
// comes back into focus 30 min or more after it last left it (in memory, per session and per Mac; nothing persisted),
// one `dch --xray <n> --since <epoch> --json` read runs and a one-line strip over the pane's top names the chapters
// begun since and the refs mentioned. A title opens that chapter's card, as a Prompts row does; x or a keystroke into
// the terminal dismisses it. dch 1.113.0 and later only; a remote session's read goes over the warm --requests line.

/// #1625: when each session last left the focus, in memory. `current` is the session the focused pane of the key
/// window shows (nil: none, or the app is away).
struct XrayRecapClock {
    private(set) var left: [XrayTarget: Date] = [:]
    private(set) var current: XrayTarget?
    /// Bounds `left`: past it the oldest goes.
    static let maxKept = 256

    /// The focus moves to `target`. The one that held it is stamped left now. Returns the time to read from when
    /// `target` left the focus XrayRecap.gap or more ago; nil for the same target, a first focus, a short gap, or a
    /// clock that went back.
    mutating func focus(_ target: XrayTarget?, now: Date) -> Date? {
        guard target != current else { return nil }
        if let c = current { left[c] = now }
        current = target
        if left.count > Self.maxKept, let oldest = left.min(by: { $0.value < $1.value })?.key { left[oldest] = nil }
        guard let target, let l = left[target], now.timeIntervalSince(l) >= XrayRecap.gap else { return nil }
        return l
    }
}

/// #1625: the app's one recap: the clock, the read in flight and the strip shown (one at a time: the focused pane's).
@MainActor
final class XrayRecaps: ObservableObject {
    static let shared = XrayRecaps()

    struct Shown: Equatable {
        let target: XrayTarget
        let recap: XrayRecap
    }

    @Published private(set) var shown: Shown?
    private(set) var clock = XrayRecapClock()
    private var reading: Task<Void, Never>?
    /// Reads started (rows count them).
    private(set) var reads = 0

    var now: () -> Date = Date.init
    /// Seams: the dch path (XrayTabs.gate; nil under XCTest), its probed version, the runner (a remote target's goes
    /// over the warm --requests line, XrayRequests.run; the cold runner never runs under XCTest), the chapter jump.
    var dch: @MainActor () -> String? = { XrayPanels.dch() }
    var version: @MainActor () -> [Int]? = { XrayPanels.probed?.version }
    var run: @MainActor (XrayTarget) -> XrayPanels.Run = { XrayPanels.shared.requests.run(for: $0, cold: XrayPanels.run) }
    var openChapter: @MainActor (XrayRecap.Chapter, UUID, XrayTarget) -> Void = { XrayRecaps.jump($0, pane: $1, target: $2) }
    /// #1764: "+N more": the pane's X-ray drawer on Refs (drawer below).
    var openDrawer: @MainActor (UUID, XrayTarget) -> Void = { XrayRecaps.drawer(pane: $0, target: $1) }

    /// The key window's focused pane shows `target`. Another target than the last: the old strip and read go; after
    /// the gap, on dch 1.113.0+, one --since read from when `target` last left the focus.
    func focus(_ target: XrayTarget) {
        guard target != clock.current else { return }
        let since = clock.focus(target, now: now())
        dismiss()
        guard let since, XrayRecap.supported(self.version()), let dch = self.dch() else { return }
        let run = self.run(target), args = target.sinceArgs(since, dch: XrayPanels.hostVersion), env = target.env
        reads += 1
        reading = Task { [weak self] in
            let r = await run(dch, args, env)
            guard !Task.isCancelled, let self else { return }   // focus moved or dismissed: the answer is not news
            self.reading = nil
            self.take(r, for: target)
        }
    }

    /// `target` left the focus (its pane went, the window or the app went away): stamped now. Another target's: nothing.
    func leave(_ target: XrayTarget) {
        guard clock.current == target else { return }
        _ = clock.focus(nil, now: now())
        dismiss()
    }

    /// Exit 0 and a non-empty parse while `target` still holds the focus: the strip. Anything else: none.
    func take(_ r: (status: Int32, out: Data), for target: XrayTarget) {
        guard clock.current == target, r.status == 0, let recap = XrayRecap.parse(r.out), !recap.isEmpty else { return }
        shown = Shown(target: target, recap: recap)
    }

    /// The x, a keystroke into the terminal, a focus move: the strip goes and a read in flight is cancelled.
    func dismiss() {
        reading?.cancel()
        reading = nil
        if shown != nil { shown = nil }
    }

    /// A title's click: that chapter's card through the pane's open panel on this session, else a new one wired to the
    /// window's presenter (XrayRefLink.panel's pattern).
    static func jump(_ c: XrayRecap.Chapter, pane: UUID, target: XrayTarget) {
        let panels = XrayPanels.shared
        if let m = panels.open[pane], m.target == target { return m.openRecapChapter(c) }
        let m = XrayPanelModel(target: target, tab: .prompts)
        (m.dch, m.run) = (XrayPanels.dch(), panels.requests.run(for: target, cold: XrayPanels.run))
        panels.wire(m, pane)
        m.openRecapChapter(c)
    }

    /// #1764: the strip's "+N more": the pane's open drawer on this session goes to Refs; else the window opens its one
    /// drawer on Refs (toggleXray, as Shift-Command-X; a session without Refs falls to its first tab there).
    static func drawer(pane: UUID, target: XrayTarget) {
        if let m = XrayPanels.shared.open[pane], m.target == target { return m.tabs.contains(.refs) ? m.select(.refs) : () }
        AgentsNSWindow.window(of: pane)?.toggleXray(on: .refs)
    }
}

extension XrayPanelModel {
    /// #1625: the ordinal a recap chapter takes when the panel's chapters do not hold it (dch's are 1 and up).
    static let recapOrdinal = -1

    /// #1625: a recap title's card: the panel's own chapter for that anchor, else one titled from the recap whose
    /// --chapter read (openChapterCard; the anchor checked there) fills it.
    func openRecapChapter(_ c: XrayRecap.Chapter) {
        if let i = chapterAnchors[c.anchor], let ch = dchChapters?.last(where: { $0.ordinal == i }) { return openChapterCard(ch) }
        chapterAnchors = chapterAnchors.filter { $0.value != Self.recapOrdinal }
        chapterAnchors[c.anchor] = Self.recapOrdinal
        openChapterCard(TranscriptOutline.Chapter(id: Self.recapOrdinal, ordinal: Self.recapOrdinal, title: c.title ?? "",
                                                  kind: .prompt, hasError: false))
    }
}

/// #1625: the strip, in the focused pane's top overlay (AgentsWindow terminalPane and the remote pane); it also tells
/// XrayRecaps when this pane's session takes and leaves the focus (the window's key state is the app's).
struct XrayRecapStrip: View {
    let pane: UUID
    let target: XrayTarget?
    @ObservedObject var recaps = XrayRecaps.shared
    @Environment(\.controlActiveState) private var active

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if let target, let s = recaps.shown, s.target == target { line(s.recap, target) }
        }
        .onAppear { sync() }
        .onChange(of: target) { old, _ in
            if let old { recaps.leave(old) }
            sync()
        }
        .onChange(of: active) { _, _ in sync() }
        .onDisappear { if let target { recaps.leave(target) } }
    }

    private func sync() {
        guard let target else { return }
        if active == .inactive { recaps.leave(target) } else { recaps.focus(target) }
    }

    /// #2043 (QA R2043): the recap strip draws on the theme's card (Neon.card), where the theme's own accent reads; not XrayInk.
    private func line(_ r: XrayRecap, _ target: XrayTarget) -> some View {
        HStack(spacing: sz(8)) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(Neon.blue).accessibilityHidden(true)
            Text(verbatim: r.headline(now: recaps.now())).foregroundStyle(Neon.textPrimary).lineLimit(1).layoutPriority(1)
            ForEach(Array(r.chapters.prefix(XrayRecap.shownChapters).enumerated()), id: \.offset) { _, c in
                Button { recaps.openChapter(c, pane, target) } label: { Text(verbatim: XrayRecap.title(c)).lineLimit(1) }
                    .buttonStyle(.plain).foregroundStyle(Neon.blue)
                    .help(XrayRecap.fullTitle(c)).accessibilityLabel("Open prompt " + XrayRecap.fullTitle(c))
            }
            ForEach(Array(r.refChips.enumerated()), id: \.offset) { _, chip in
                Text(verbatim: chip).foregroundStyle(Neon.textSecondary).lineLimit(1)
                    .padding(.horizontal, sz(5)).padding(.vertical, sz(1))
                    .background(Neon.stroke.opacity(0.5), in: Capsule())
            }
            if r.moreRefs > 0 {
                Button { recaps.openDrawer(pane, target) } label: { Text(verbatim: "+\(r.moreRefs) more") }
                    .buttonStyle(.plain).foregroundStyle(Neon.blue)
                    .help("Show every reference in X-ray").accessibilityLabel("Show \(r.moreRefs) more references in X-ray")
            }
            Spacer(minLength: 0)
            Button { recaps.dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(Neon.textSecondary)
                .help("Dismiss").accessibilityLabel("Dismiss the recap")
        }
        .font(Neon.font(11))
        .padding(.horizontal, sz(12)).padding(.vertical, sz(5))
        .background(Neon.card)
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }
}

import AppKit
import ProsperDCH
import ProsperEngineKernel
import Combine
import os
import SwiftUI

// #1351 (#1346 P3a, design 3.1-3.9): the X-ray panel, a drawer over one pane (both modes; it overlays, so the terminal
// keeps its grid) with a tab strip in dch's order: Tasks and (#1352) Memory. Read when the panel opens; #1368's poller
// (XrayPoller.swift) re-reads Tasks while it is shown; Memory is read again on a switch to its tab (#1352) and every
// 30 s while it is shown (#1381).
// #1352: a task row and the memory card's "Read the prompt" jump to the prompt that last changed it (design 3.3).
// #1354 (P6 step A): Prompts and Responses from the pane's own chapters (Transcript mode), newest first; automatic rows
// hidden until shown, other sessions' messages marked and hideable (dch 1.78.0+, operator ruling Q1).
// #1389 (P6 step B): the same tabs for a Terminal-mode pane and a remote session, from `dch --xray <n> --json`'s chapters.

/// The tabs (#1815 (operator 11-21): no Responses tab, a prompt's card shows its answer; #1974: Questions, dch 1.171.0's
/// `--questions`; #2014: Schedules). #2145 (operator 2026-11-29, "by priority of the user"): the top strip is Tasks, Memory,
/// Prompts, Search, Refs; Questions and Schedules are the panel's too but drawn in the bottom pane (XrayBottomTab).
enum XrayTab: String, CaseIterable {
    case tasks = "Tasks", memory = "Memory", prompts = "Prompts", search = "Search", refs = "Refs"
    case questions = "Questions", schedules = "Schedules"

    /// #2145: drawn in the top strip (Questions and Schedules: the bottom pane's).
    var top: Bool { XrayBottomTab(self) == nil }

    /// #2145: where a tab asked for by name opens: a bottom one opens the top on Tasks and the bottom pane at it.
    var route: (top: XrayTab, bottom: XrayBottomTab?) {
        if let b = XrayBottomTab(self) { return (.tasks, b) }
        return (self, nil)
    }
}

/// #2231: the drawer's two panes, each with its own filter and focus: the top strip's tabs and the bottom pane's list.
enum XrayPane: Hashable {
    case top, bottom

    /// The pane that draws `t`'s list (XrayTab.top).
    init(_ t: XrayTab) { self = t.top ? .top : .bottom }
}

/// The session a read names: a local one by name in its socket dir, a remote one as "host:name" (design 3.5).
/// #2755: the struct, its argv and env are ProsperDCH's (Xray/XrayTarget.swift); the sidebar row rules stay here.
extension XrayTarget {
    /// The selected row's session; nil for the empty pane, or a name dch would read as a flag. #2073: a local History
    /// row's record when this Mac's probed dch reads ended records (recordMinimum); a remote History row: nil.
    @MainActor static func of(_ row: AgentSidebar.Row?) -> XrayTarget? { of(row, version: XrayPanels.probed?.version) }

    static func of(_ row: AgentSidebar.Row?, version: [Int]?) -> XrayTarget? {
        guard !shell(row) else { return nil }   // #2196: a shell pane has no X-ray
        if let r = row?.remote { return r.ended ? nil : XrayTarget(host: r.host, name: r.name) }   // #3281; #3308: its picture asks nothing there
        let t = row?.session.map { XrayTarget(name: $0.key.name, dir: $0.key.dir) }
            ?? row.flatMap { recordTarget($0, version: version) }
        guard let t, !t.session.isEmpty, !t.session.hasPrefix("-") else { return nil }
        return t
    }

    /// #2196 (operator 2026-11-30: "the whole new right sidebar is only for agentic sessions from claude and codex only"):
    /// a live session AgentKind.of names no agent for (a shell, a dch that says neither) has no X-ray: no target, so no
    /// drawer, menu item, key, count click or follow; the pane headers draw no button. The row is
    /// rebuilt when dch reports an agent, so a Claude started in a shell gets X-ray then. Remote rows: not judged (an older dch names no agent).
    static func shell(_ row: AgentSidebar.Row?) -> Bool {
        row?.session.map { AgentSidebar.AgentKind.of($0) == nil } ?? false
    }

    /// #2073: dch README "X-ray queries": "a History record name, `<file>.json`: that ended record ... answered from History
    /// only and never reads a live ring" (dch 1.174.0 adds ended Codex records; ended Claude ones read their transcript). A
    /// bare name would read a live session of that name first, so a record with no `file` (dch before 1.28.1) gets none.
    static func recordTarget(_ row: AgentSidebar.Row, version: [Int]?) -> XrayTarget? {
        // #2196: an ended shell's record (no Claude or Codex in it) has no X-ray either
        guard let r = row.record, !r.file.isEmpty, r.agent != nil || r.codex != nil else { return nil }
        // #3289: another Mac's record by the same name there (README "X-ray queries": `dch --host <h> --xray <n>` in every
        // form; `<n>` takes no ":"). Its own dch says so when it is too old.
        if AgentWindowModel.isRemote(r) {
            guard XrayTarget.takesHost(version), !r.file.contains(":"),
                  var far = XrayTarget(host: String(r.key.dir.dropFirst()), name: r.file + ".json") else { return nil }
            far.record = true
            return far
        }
        guard row.host == nil, version.map({ DchCommand.isAtLeast($0, recordMinimum) }) == true else { return nil }
        return XrayTarget(name: r.file + ".json", dir: r.key.dir, record: true)
    }
    static let recordMinimum = [1, 174, 0]
}

/// #2457: where the X-ray drawer sits. #2458 (phase B): the main area's bottom and left too. The case order is the menu's.
enum XrayPlacement: String, CaseIterable {
    /// At the pane area's trailing edge, docked or over the terminal (#2055, XrayPanels.docked).
    case right
    /// #2458: across the bottom of the pane area, its full width, always docked (the panes make room), XraySplit.bottom's
    /// height; the two bands side by side.
    case bottom
    /// #2458: at the pane area's leading edge (beside the sidebar), as right: docked or over, XrayDrawerWidth's width.
    case left
    /// At the bottom of the window's sidebar, under the session list (XraySidebarDock).
    case sidebar
    /// #2521 (operator 2026-12-10, Warp's Quake mode): drops from the top of the focused session's pane, over it (the
    /// terminal keeps its size: never docked, whatever XrayPanels.docked says), the pane's full width, XraySplit.quake's
    /// height; a click outside it or Esc in it hides it (XrayQuake), the X-ray button or key shows it again.
    case quake

    var title: String {
        switch self {
        case .right: "Dock Right"
        case .bottom: "Dock at Bottom"
        case .left: "Dock Left"
        case .sidebar: "Dock in Sidebar"
        case .quake: "Drop Down over the Terminal (Quake)"
        }
    }

    /// #2486: the layout popover's dock button.
    var short: String {
        switch self {
        case .right: "Right"
        case .bottom: "Bottom"
        case .left: "Left"
        case .sidebar: "Sidebar"
        case .quake: "Quake"
        }
    }

    /// #2458: the pane area's edge the drawer sits on (the sidebar's dock: its bottom).
    var edge: Edge {
        switch self {
        case .right: .trailing
        case .bottom, .sidebar: .bottom
        case .left: .leading
        case .quake: .top
        }
    }

    /// Where the drawer is drawn: the sidebar only while the window shows its Full sidebar (`sidebarFull`); a hidden, Mini
    /// or sliding sidebar has no room for it, so the drawer goes right, the stored choice kept for when it comes back.
    /// #2458: the bottom only in a site at least `height` tall for the drawer's and the panes' minimum (XraySplit.fits);
    /// shorter, right (the stored choice kept). Left draws wherever right does. `height` unknown (infinite): it fits.
    @MainActor static func drawn(_ stored: XrayPlacement, sidebarFull: Bool, height: CGFloat = .infinity) -> XrayPlacement {
        switch stored {
        case .sidebar: sidebarFull ? .sidebar : .right
        case .bottom: XraySplit.fits(height) ? .bottom : .right
        case .right, .left, .quake: stored
        }
    }
}

/// #2457: a drawer band: the X-ray tabs on top (Tasks, Memory, ...), the bottom tabs (PRs, Questions, ...) under them.
enum XrayBand: String, CaseIterable {
    case top, bottom

    var other: XrayBand { self == .top ? .bottom : .top }

    /// #2483: the band's name to the user. #2488 (operator 2026-12-08): Context (Tasks, Memory, ...) and Activity (PRs,
    /// Questions, ...), the tabs' own names unchanged.
    var name: String { self == .top ? "Context" : "Activity" }

    /// #2488: the band's tabs, the help on its name (the header menu's section, the layout popover's row).
    var tabs: String {
        self == .top ? "Tasks \u{00B7} Memory \u{00B7} Prompts \u{00B7} Search \u{00B7} Refs"
                     : "PRs \u{00B7} Questions \u{00B7} Schedules \u{00B7} Agents \u{00B7} Shells"
    }

    /// #2488: the band's key (AgentsNSWindow.KeyRoute.xray): the Context band's, the Activity band's.
    /// #2524: the drawer chord whose stored key it is (ShortcutStore.drawerCombo).
    var chord: AgentsDrawerChord { self == .top ? .context : .activity }

    /// #2524: a drawer chord's key as the person bound it, read from the store now (a rebind shows with no relaunch); nil
    /// while it is cleared (no modifier: never a blank glyph).
    static func keyLabel(_ chord: AgentsDrawerChord) -> String? {
        let c = ShortcutStore.drawerCombo(for: chord)
        return c.carbonModifiers == 0 ? nil : c.label
    }

    /// #2524: the band's stored key, then the both-bands key ("⇧⌘X, ⇧⌘` for both bands"); an unset one is left out; nil
    /// while neither is set. Read from the store at each call.
    var shortcut: String? {
        let own = Self.keyLabel(chord), both = Self.keyLabel(.both).map { "\($0) for both bands" }
        let keys = [own, both].compactMap { $0 }
        return keys.isEmpty ? nil : keys.joined(separator: ", ")
    }
}

/// #2488 (operator 2026-12-08: "each toggles only its band; the last one off closes the drawer"): what a band's key does
/// in a window, from the drawer (open on the focused pane or not) and the hidden band alone.
enum XrayBandKeyStep: Equatable {
    /// The drawer closed: it opens with this band alone (the other hidden).
    case openAlone
    /// The band shown, the other too: hidden.
    case hide
    /// The band shown, the other hidden: the drawer closes (the band stays shown for the next open, as the menu's Show).
    case close
    /// The band hidden: shown.
    case show

    static func of(_ band: XrayBand, drawerOpen: Bool, hidden: XrayBand?) -> XrayBandKeyStep {
        guard drawerOpen else { return .openAlone }
        if hidden == band { return .show }
        return hidden == band.other ? .close : .hide
    }
}

/// #2483: where each band is drawn in a window (nil: hidden), each band's stored placement through XrayPlacement.drawn
/// (the fallbacks apply per band: two bands falling back to one site stack there as one drawer). Two drawer slots: the
/// primary (the top band's site, or the bottom's while the top is hidden: today's one drawer, the top's views kept across
/// moves) and the apart one (the bottom band alone, while both show on different sites).
struct XrayBandSites: Equatable {
    var top: XrayPlacement?
    var bottom: XrayPlacement?
    /// #2486 (QA F1): the top band hidden while the two bands are drawn on different sites: the one drawer is the bottom
    /// band's own (its width the bottom's, as when the top shows); false while they share a site (one stacked drawer).
    var topHiddenApart = false

    @MainActor static func of(top: XrayPlacement, bottom: XrayPlacement, hidden: XrayBand?, sidebarFull: Bool,
                              height: CGFloat = .infinity) -> XrayBandSites {
        let t = XrayPlacement.drawn(top, sidebarFull: sidebarFull, height: height)
        let b = XrayPlacement.drawn(bottom, sidebarFull: sidebarFull, height: height)
        var s = XrayBandSites(top: hidden == .top ? nil : t, bottom: hidden == .bottom ? nil : b)
        s.topHiddenApart = hidden == .top && t != b
        return s
    }

    /// The primary drawer's site (it mounts the top band, hidden or not, and the bottom band when it is drawn there).
    var primary: XrayPlacement? { top ?? bottom }
    /// The apart drawer's site: the bottom band's, while the top shows on another site; else nil (no second drawer).
    var apart: XrayPlacement? { top != nil && bottom != top ? bottom : nil }
    /// The pane area's sites (the sidebar's dock is not one), primary first, each once.
    var main: [XrayPlacement] { [primary, apart].compactMap { $0 }.filter { $0 != .sidebar } }
    /// The drawer at `p` (a site) draws `b`.
    func draws(_ b: XrayBand, at p: XrayPlacement) -> Bool { (b == .top ? top : bottom) == p }
    /// #2486: whose width (XrayDrawerWidth.of) the drawer at `p` takes: the bottom band's only for its own drawer, the
    /// bands drawn apart (the apart one, or the one left while the top is hidden); else the top's. QA F1: one stacked
    /// drawer (both bands on one site, either hidden) always the top's, so hiding a band never changes its width.
    func widthBand(at p: XrayPlacement) -> XrayBand { p == apart || topHiddenApart ? .bottom : .top }
    /// #2521: whose Quake height (XraySplit.quake) the Quake drawer takes: the top band's while it is drawn there (both
    /// bands there: one drawer, the top's), else the bottom's.
    var quakeBand: XrayBand { top == .quake ? .top : .bottom }
}

/// #2521 (operator 2026-12-10: "hides on click away"): Quake's hide. A click outside the Quake drawer (in a terminal or
/// anywhere else in the window) or Esc while it holds the keys hides it as the band's own off does (XrayDrawerMenuItem's
/// toggle): every band shown is in Quake, the drawer closes (the window's X-ray toggle: the button or key shows it again);
/// a band shown elsewhere stays, the Quake band is hidden (its band key or the layout popover's switch shows it again).
enum XrayQuake: Equatable {
    /// Nothing to hide.
    case nothing
    /// Close the drawer (the window's toggle).
    case close
    /// Hide this band, the other shown elsewhere.
    case hide(XrayBand)

    /// The hide for the drawn `sites`: none while no band is drawn in Quake.
    static func step(_ sites: XrayBandSites) -> XrayQuake {
        let inQuake = XrayBand.allCases.filter { sites.draws($0, at: .quake) }
        guard let first = inQuake.first else { return .nothing }
        let elsewhere = XrayBand.allCases.contains { !inQuake.contains($0) && ($0 == .top ? sites.top : sites.bottom) != nil }
        return elsewhere ? .hide(first) : .close
    }

    /// The hide for a click at `p` (nil: Esc, no point) with the drawer `open` on the focused pane and Quake drawn at
    /// `frame` (nil: not drawn: nothing to hide). A click inside the frame, or a point that is not finite, hides nothing.
    @MainActor static func away(at p: CGPoint?, frame: CGRect?, open: Bool, panels: XrayPanels = .shared,
                                bottom: XrayBottomPane = .shared) -> XrayQuake {
        guard open, let frame else { return .nothing }
        if let p, !p.x.isFinite || !p.y.isFinite || frame.contains(p) { return .nothing }
        return step(XrayBandSites.of(top: panels.topPlacement, bottom: panels.bottomPlacement, hidden: bottom.hiddenBand,
                                     sidebarFull: true))
    }

    /// Runs the hide: `close` (the window's toggle) for the whole drawer; one band through the menu's own toggle.
    @MainActor func run(bottom: XrayBottomPane = .shared, close: @escaping () -> Void) {
        switch self {
        case .nothing: break
        case .close: close()
        case let .hide(b): XrayDrawerMenuItem.run(.toggle(b), bottom: bottom, close: close)
        }
    }
}

/// #2457: one item of the drawer header's menu (its right-click): built from the two placements and the hidden band
/// alone (`items`), so the menu is a pure function the rows read.
struct XrayDrawerMenuItem: Equatable, Identifiable {
    /// #2483 `placeBand`: one band (#2485: the header drag's drop, XrayDockDrag). #2490: the both-bands `place` went
    /// (no producer since #2485); XrayPanels.placement still sets both.
    enum Verb: Equatable { case placeBand(XrayBand, XrayPlacement), toggle(XrayBand) }
    /// #2488: the band the item is under.
    let band: XrayBand
    let title: String
    let checked: Bool
    let enabled: Bool
    /// #2488: nil: the band's section header (its name, disabled, its tabs as help).
    let verb: Verb?
    var id: String { "\(band.rawValue).\(title)" }
    /// #2488: the header's help: the band's tabs (nil on every other item).
    var help: String? { verb == nil ? band.tabs : nil }

    /// #2483, #2488 (operator 2026-12-08: "remove the repetion"): per band (top first) its header (the band's name), Show
    /// (ticked while it shows), then its four docks (Right, Bottom, Left, Sidebar; the stored one checked). Every item
    /// but the header is enabled: hiding the last band shown closes the drawer (run).
    static func items(top: XrayPlacement, bottom: XrayPlacement, hidden: XrayBand?) -> [XrayDrawerMenuItem] {
        XrayBand.allCases.flatMap { (b: XrayBand) -> [XrayDrawerMenuItem] in
            let at = b == .top ? top : bottom
            return [XrayDrawerMenuItem(band: b, title: b.name, checked: false, enabled: false, verb: nil),
                    XrayDrawerMenuItem(band: b, title: "Show", checked: hidden != b, enabled: true, verb: .toggle(b))]
                + XrayPlacement.allCases.map {
                    XrayDrawerMenuItem(band: b, title: $0.short, checked: $0 == at, enabled: true, verb: .placeBand(b, $0))
                }
        }
    }

    /// #2459 tests: every verb `run` takes, before it acts (nil in the product).
    @MainActor static var runProbe: ((Verb) -> Void)?

    /// The item's action: #2483 one band's placement is set; a band flips shown or hidden. #2483: hiding the
    /// last band shown (the other already hidden) is closing the drawer (`close`: the panel's own, as its X; the band stays
    /// shown for the next open), as XrayBottomPane.setHidden still refuses to hide both.
    @MainActor static func run(_ v: Verb, panels: XrayPanels = .shared, bottom: XrayBottomPane = .shared, close: (() -> Void)? = nil) {
        runProbe?(v)
        switch v {
        case let .placeBand(b, p): panels.place(p, band: b)
        case let .toggle(b):
            if bottom.hiddenBand == b.other { close?() } else { bottom.setHidden(b, bottom.hiddenBand != b) }
        }
    }
}

/// #2486 (operator 2026-12-08: "show two options as a dropdown/popup and allow toggle on them (without closing the popup)"):
/// one row of the header ⌄ button's popover: a band, shown or hidden, and its dock choices (the stored one checked). Built
/// from the two placements and the hidden band alone (`rows`), so the popover is a pure function its view reads.
struct XrayLayoutRow: Equatable, Identifiable {
    struct Dock: Equatable { let placement: XrayPlacement; let checked: Bool }
    let band: XrayBand
    let shown: Bool
    let docks: [Dock]
    var id: XrayBand { band }

    /// The dock buttons' order (operator: "Right / Left / Bottom / Sidebar"; #2521: Quake last).
    static let order: [XrayPlacement] = [.right, .left, .bottom, .sidebar, .quake]

    /// Per band (top first): shown unless hidden, its four docks, the stored one checked.
    static func rows(top: XrayPlacement, bottom: XrayPlacement, hidden: XrayBand?) -> [XrayLayoutRow] {
        XrayBand.allCases.map { b in
            let stored = b == .top ? top : bottom
            return XrayLayoutRow(band: b, shown: hidden != b, docks: order.map { Dock(placement: $0, checked: $0 == stored) })
        }
    }

    /// A pick in the popover: the header menu's own path (XrayDrawerMenuItem.run), at once. True: the popover stays open
    /// (a dock or a band's show or hide); false when the pick closed the drawer (the last band shown hidden) or hid
    /// `anchor`, the band whose header holds the button (QA n1: the popover would float on a hidden header).
    @MainActor static func apply(_ v: XrayDrawerMenuItem.Verb, panels: XrayPanels = .shared, bottom: XrayBottomPane = .shared,
                                 anchor: XrayBand? = nil, close: (() -> Void)?) -> Bool {
        var closed = false
        XrayDrawerMenuItem.run(v, panels: panels, bottom: bottom, close: { closed = true; close?() })
        return !closed && (anchor == nil || bottom.hiddenBand != anchor)
    }
}

/// #2486: the ⌄ button's popover: a row per band (its name, a show switch, its dock buttons). Built only while open (the
/// popover's content); observes the two models so a pick redraws it in place. Esc and an outside click close it.
struct XrayLayoutPopover: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place
    @ObservedObject var panels = XrayPanels.shared
    @ObservedObject var bottom = XrayBottomPane.shared
    /// The drawer's panel close (the last band's hide); nil: that hide does nothing.
    let close: (() -> Void)?
    /// The band whose header holds the button (XrayLayoutRow.apply's `anchor`).
    let anchor: XrayBand?
    /// Closes the popover (only after a pick that closed the drawer or hid `anchor`).
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: sz(10)) {
            ForEach(XrayLayoutRow.rows(top: panels.topPlacement, bottom: panels.bottomPlacement, hidden: bottom.hiddenBand)) { r in
                row(r)
            }
        }
        .padding(sz(10))
        .fixedSize()
        .background(XrayInk.surface)
        .modifier(XrayIslandScheme())
    }

    func row(_ r: XrayLayoutRow) -> some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            HStack(spacing: sz(8)) {
                Text(r.band.name).font(Neon.font(11.5, weight: .semibold)).foregroundStyle(XrayInk.textPrimary)
                    .help(r.band.tabs)
                Spacer(minLength: sz(8))
                Toggle("", isOn: Binding(get: { r.shown }, set: { _ in pick(.toggle(r.band)) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .accessibilityLabel("Show \(r.band.name)")
            }
            HStack(spacing: sz(4)) {
                ForEach(r.docks, id: \.placement) { d in
                    Button { pick(.placeBand(r.band, d.placement)) } label: {
                        Text(d.placement.short).font(Neon.font(10.5, weight: .medium))
                            .padding(.horizontal, sz(8)).padding(.vertical, sz(3))
                            .xrayTabLabel(selected: d.checked)
                            .contentShape(Capsule())
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(r.band.name): \(d.placement.title)")
                    .accessibilityAddTraits(d.checked ? .isSelected : [])
                }
            }
            .opacity(r.shown ? 1 : 0.5)   // a hidden band's dock is still chosen (it shows there when it comes back)
        }
    }

    func pick(_ v: XrayDrawerMenuItem.Verb) {
        if !XrayLayoutRow.apply(v, anchor: anchor, close: close) { dismiss() }
    }
}

/// #2457: the header's menu, on a right-click of the header's empty space and in its ⌄ button. Its own view observing the
/// two models, so a change redraws the menu, not the strip's owner; StableMenu keeps an open menu across poll ticks.
/// #2486: the ⌄ button opens XrayLayoutPopover instead (it stays open while toggling); the right-click keeps the menu.
struct XrayDrawerMenu: View {
    @ObservedObject var panels = XrayPanels.shared
    @ObservedObject var bottom = XrayBottomPane.shared
    /// true: the ⌄ button; false: a clear layer (behind the header's content) that takes the right-click.
    let button: Bool
    /// #2483: the drawer's panel, whose close the last band's hide runs (nil: that hide does nothing).
    var panel: XrayPanelModel? = nil
    /// #2486: the band whose header holds the ⌄ button (XrayLayoutRow.apply's `anchor`).
    var anchor: XrayBand? = nil
    /// #2485: the band whose header holds the clear layer: its drag moves this band alone (the button ignores it).
    var band: XrayBand = .top
    /// #2459: the window's header drag (nil outside an Agents window: no drag).
    @Environment(\.xrayDockDrag) private var dockDrag
    static let menuID = "xrayDrawer"

    var entries: [XrayDrawerMenuItem] {
        XrayDrawerMenuItem.items(top: panels.topPlacement, bottom: panels.bottomPlacement, hidden: bottom.hiddenBand)
    }

    var body: some View {
        if button {
            XrayLayoutButton(close: panel?.close, anchor: anchor)
        } else {
            Color.clear.contentShape(Rectangle())
                .stableContextMenu(Self.menuID, entries: entries, run: { XrayDrawerMenuItem.run($0, close: panel?.close) }) { es, run in
                    Self.items(es, run)
                }
                .modifier(XrayDockDragGesture(drag: dockDrag, band: band))   // #2459, #2485: a drag of the empty space docks its band
        }
    }

    @ViewBuilder static func items(_ es: [XrayDrawerMenuItem], _ run: @escaping (XrayDrawerMenuItem.Verb) -> Void) -> some View {
        ForEach(es) { e in
            if let verb = e.verb {
                Toggle(e.title, isOn: Binding(get: { e.checked }, set: { _ in run(verb) })).disabled(!e.enabled)
            } else {
                // #2488: a band's header: a separator before every band but the first, its name disabled, its tabs as help
                if e.band != XrayBand.allCases.first { Divider() }
                Button(e.title) {}.disabled(true).help(e.help ?? "")
            }
        }
    }
}

/// #2486: the header's ⌄ button: opens XrayLayoutPopover, which stays open while the user picks; a click on the button
/// again, outside it or Esc closes it.
struct XrayLayoutButton: View {
    let close: (() -> Void)?
    let anchor: XrayBand?
    @State private var open = false
    /// When the popover last closed (system uptime): the mouse-down on this button that closed it (an outside click) is
    /// followed by the button's action, which must not open it again.
    @State private var closedAt: TimeInterval = 0

    var body: some View {
        Button { if ProcessInfo.processInfo.systemUptime - closedAt > 0.3 { open.toggle() } } label: {
            HStack(spacing: sz(2)) {
                Image(systemName: "rectangle.split.1x2")
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize()
        .help("X-ray layout")
        .accessibilityLabel("X-ray layout")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            XrayLayoutPopover(close: close, anchor: anchor, dismiss: { open = false })
                .onDisappear { closedAt = ProcessInfo.processInfo.systemUptime }
        }
    }
}

/// #2459 (drawer docking, phase C): a drag of the drawer's header (its empty space: XrayDrawerMenu's clear layer, under
/// the tabs and buttons) docks it. One per window (AgentWindowModel.xrayDrag): the window's split records the pane area's
/// and the sidebar's frames (window coordinates, top-left origin); the header's DragGesture moves `point`; the window's
/// XrayDockHintLayer draws the zones from it. A drop on a zone places the drawer as the header's menu does
/// (XrayDrawerMenuItem.run); a drop elsewhere or Esc (cancel) changes nothing. #2485 (operator 2026-12-08, phase 3): the
/// drag carries the band whose header it started on (the Context header, the Activity strip) and places that band alone.
@MainActor
final class XrayDockDrag: ObservableObject {
    /// The drag's point while it is on; nil between drags and after Esc (the rest of that drag is ignored).
    @Published private(set) var point: CGPoint?
    /// #2485: the band the live drag moves (its header's); read only while `point` is set.
    @Published private(set) var band: XrayBand = .top
    /// The pane area (the main area's placements' site).
    var site: CGRect = .zero
    /// The sidebar column's frame as last laid out (nil: none drawn).
    var sidebarFrame: CGRect?
    /// #2521: the Quake drawer's frame as last laid out (nil: none drawn): the window's click-away rule (XrayQuake.away).
    var quakeFrame: CGRect?
    /// The window shows its Full sidebar (XrayPlacement.drawn's rule): the sidebar zone exists only then.
    let sidebarFull: @MainActor () -> Bool
    /// Esc during this drag: its later changes and its end do nothing.
    private var cancelled = false

    init(sidebarFull: @escaping @MainActor () -> Bool = { false }) { self.sidebarFull = sidebarFull }

    /// The sidebar the zones use: its frame while the Full sidebar shows, else none.
    var sidebar: CGRect? { sidebarFull() ? sidebarFrame : nil }

    /// What part of a site's width (left, right) or height (bottom) an edge zone reaches in.
    static let depth: CGFloat = 0.25
    /// What part of the sidebar's height its zone takes, from the bottom (the dock's 1/3).
    static let sidebarShare: CGFloat = 1.0 / 3

    /// The zones a drop can choose in this window: right and left always (with a site), bottom where XraySplit.fits the
    /// site's height, sidebar with a Full sidebar; in XrayPlacement.allCases' order.
    static func zones(site: CGRect, sidebar: CGRect?) -> [XrayPlacement] {
        XrayPlacement.allCases.filter { rect($0, site: site, sidebar: sidebar) != nil }
    }

    /// A zone's rectangle (the indicator's), nil where the zone is not offered: an empty site has no edge zones, a site too
    /// short for the bottom dock no bottom zone (XraySplit.fits), no Full sidebar (nil) or an empty one no sidebar zone.
    static func rect(_ z: XrayPlacement, site: CGRect, sidebar: CGRect?) -> CGRect? {
        let siteOK = site.width > 0 && site.height > 0
        let dx = site.width * depth, dy = site.height * depth
        switch z {
        case .right: return siteOK ? CGRect(x: site.maxX - dx, y: site.minY, width: dx, height: site.height) : nil
        case .left: return siteOK ? CGRect(x: site.minX, y: site.minY, width: dx, height: site.height) : nil
        case .bottom:
            return siteOK && XraySplit.fits(site.height) ? CGRect(x: site.minX, y: site.maxY - dy, width: site.width, height: dy) : nil
        case .sidebar:
            guard let s = sidebar, s.width > 0, s.height > 0 else { return nil }
            let h = s.height * sidebarShare
            return CGRect(x: s.minX, y: s.maxY - h, width: s.width, height: h)
        case .quake: return nil   // #2521: chosen in the layout popover or the menu, never by a drop
        }
    }

    /// The zone under `p`: the sidebar's lower part; in the site, the nearest edge zone by depth (each edge's distance as a
    /// share of its zone's depth, the least under 1 wins). Corner tie rule: on the diagonal where two edges are equally
    /// deep, the side edge (right, left) wins over the bottom. Anywhere else (the site's middle and top, the sidebar's
    /// upper part, outside both): nil.
    static func zone(at p: CGPoint, in site: CGRect, sidebar: CGRect?) -> XrayPlacement? {
        if let r = rect(.sidebar, site: site, sidebar: sidebar), r.contains(p) { return .sidebar }
        guard site.contains(p), site.width > 0, site.height > 0 else { return nil }
        let dx = site.width * depth, dy = site.height * depth
        var best: (zone: XrayPlacement, share: CGFloat)?
        let edges: [(XrayPlacement, CGFloat)] = [(.right, (site.maxX - p.x) / dx), (.left, (p.x - site.minX) / dx),
                                                 (.bottom, (site.maxY - p.y) / dy)]
        for (z, d) in edges where d < 1 && rect(z, site: site, sidebar: sidebar) != nil && d < (best?.share ?? .infinity) {
            best = (z, d)
        }
        return best?.zone
    }

    /// The zone under the live point (nil: no drag, or not over a zone): the indicator's lit one.
    var hover: XrayPlacement? { point.flatMap { Self.zone(at: $0, in: site, sidebar: sidebar) } }

    /// The gesture's change: the point moves (a new drag begins after an Esc'd one's end). #2485: `band`, its header's.
    func changed(_ p: CGPoint, band b: XrayBand) {
        guard !cancelled, p.x.isFinite, p.y.isFinite else { return }
        if band != b { band = b }
        if point != p { point = p }
    }

    /// The gesture's end: a drop on a zone places the drawer through the header menu's own path; elsewhere, nothing.
    /// #2485: `band` alone (the menu's per-band verb); the other band keeps its placement.
    func ended(_ p: CGPoint, band b: XrayBand, panels: XrayPanels = .shared) {
        defer { cancelled = false; if point != nil { point = nil } }
        guard !cancelled, p.x.isFinite, p.y.isFinite, let z = Self.zone(at: p, in: site, sidebar: sidebar) else { return }
        XrayDrawerMenuItem.run(.placeBand(b, z), panels: panels)
    }

    /// #2485: where each band is drawn now (the drawers' own rule, XrayBandSites.of, on the pane area's height): the
    /// indicator's preview reads the other band's site from it.
    func drawn(panels: XrayPanels = .shared) -> XrayBandSites {
        XrayBandSites.of(top: panels.topPlacement, bottom: panels.bottomPlacement, hidden: panels.hiddenBand,
                         sidebarFull: sidebarFull(), height: site.height > 0 ? site.height : .infinity)
    }

    /// #2485: the lit zone's preview for the live drag (nil: no drag, or not over a zone). #2490 (QA q1379 n1): a stack
    /// is split as the drawer will draw it after the drop: XrayBottomPane's fraction and top fold, in force once the
    /// bands share a stored placement; still drawn apart (#2491: XrayBandSites.of on the placements after the drop, as
    /// syncApart) neither folds and a folded bottom draws at the standard split (XrayBottomPane.topCollapsed, collapsed
    /// and drawn's rules).
    func preview(panels: XrayPanels = .shared, bottom: XrayBottomPane = .shared) -> [XrayDockPreview]? {
        guard let z = hover, let r = Self.rect(z, site: site, sidebar: sidebar) else { return nil }
        let sites = drawn(panels: panels)
        // #2491 (QA q1380 n1): as XrayPanels.syncApart sees the bands after the drop (the dragged one stored at `z`).
        let after = band == .top ? (top: z, bottom: panels.bottomPlacement) : (top: panels.topPlacement, bottom: z)
        let apart = XrayBandSites.of(top: after.top, bottom: after.bottom, hidden: nil, sidebarFull: sidebarFull()).apart != nil
        return XrayDockPreview.parts(band: band, zone: z, rect: r, other: band.other == .top ? sites.top : sites.bottom,
                                     fraction: apart && bottom.fraction == 0 ? XrayBottomPane.standard : bottom.fraction,
                                     topFold: bottom.topFold && !apart)
    }

    /// #2472 (QA q1340): the header left the tree mid-drag (the drawer closed, its target changed), so its DragGesture
    /// never ends: the drag goes without placing anything, and an Esc'd one's flag with it (the next drag is honoured).
    func reset() {
        cancelled = false
        if point != nil { point = nil }
    }

    /// Esc while dragging: the drag is dropped (no placement at its end). False when no drag is on (the key goes on).
    @discardableResult func cancel() -> Bool {
        guard point != nil else { return false }
        cancelled = true
        point = nil
        return true
    }
}

/// #2485 (operator 2026-12-08): one part of the lit zone's indicator. The dragged band alone where the other band is
/// not drawn at the zone: the whole zone, its name. Where the other is drawn there (the drop stacks them in one drawer):
/// the zone split in two in the drawer's own order (Context first: above, or left in the bottom dock where the bands sit
/// side by side), each half named, the dragged band's half lit. #2490 (QA q1379 n1): the halves at the drawer's own split
/// (it was 50/50): stacked, the bottom band XrayBottomPane.height of `fraction` (a fold: its strip), the top folded to
/// its strip (`topFold`); in the bottom dock, XrayDrawer.bottomColumn's widths.
struct XrayDockPreview: Equatable {
    let band: XrayBand
    let rect: CGRect
    let lit: Bool

    /// `fraction`, `topFold`: the drawer's after the drop (XrayDockDrag.preview reads them from XrayBottomPane).
    @MainActor static func parts(band: XrayBand, zone: XrayPlacement, rect r: CGRect, other: XrayPlacement?,
                                 fraction: CGFloat, topFold: Bool) -> [XrayDockPreview] {
        guard other == zone else { return [XrayDockPreview(band: band, rect: r, lit: true)] }
        let halves = zone == .bottom
            ? r.divided(atDistance: r.width - XrayDrawer.bottomColumn(r.width, hidden: nil, topFolded: topFold, bottomFolded: fraction == 0),
                        from: .minXEdge)
            : r.divided(atDistance: topFold ? min(r.height, XrayBottomPane.topStrip) : r.height - XrayBottomPane.height(fraction, in: r.height),
                        from: .minYEdge)
        return [XrayDockPreview(band: .top, rect: halves.slice, lit: band == .top),
                XrayDockPreview(band: .bottom, rect: halves.remainder, lit: band == .bottom)]
    }
}

/// #2459: the header's drag, in window coordinates, to the window's XrayDockDrag; none without one. #2485: `band`, the
/// header's band, rides with it.
struct XrayDockDragGesture: ViewModifier {
    let drag: XrayDockDrag?
    let band: XrayBand
    @ViewBuilder func body(content: Content) -> some View {
        if let drag {
            content.gesture(DragGesture(minimumDistance: sz(4), coordinateSpace: .global)
                .onChanged { drag.changed($0.location, band: band) }
                .onEnded { drag.ended($0.location, band: band) })
                .onDisappear { drag.reset() }   // #2472: no onEnded comes for a header gone mid-drag
        } else { content }
    }
}

/// The open panels, by pane; the gate and the process seams.
@MainActor
final class XrayPanels: ObservableObject {
    static let shared: XrayPanels = {   // #1561: its warm connections close on the Agents window's hide and close
        let p = XrayPanels()
        p.requests.observe(.default)
        return p
    }()
    /// #2093: not @Published: an open or close tells only the panes whose entry changed (their Slot), so the other panes'
    /// buttons, drawers and docks keep their bodies. `docked` and `publish` (the gate) still tell every view of `shared`.
    var open: [UUID: XrayPanelModel] = [:] {
        willSet { for k in Set(open.keys).union(newValue.keys) where open[k] !== newValue[k] { slots[k]?.objectWillChange.send() } }
        didSet {   // #1368: a panel that leaves stops polling and SIGTERMs its read; one that comes reads its pane's state
            for (k, m) in oldValue where open[k] !== m { m.stop() }
            for (k, m) in open where oldValue[k] !== m { m.paneState = { Self.paneState(k) }; wire(m, k) }
        }
    }

    /// #2276: every panel close passes here; the window gives back the keys the drawer held.
    func close(_ pane: UUID) {
        open[pane] = nil
        Self.window(pane)?.drawerClosed()
    }

    /// #2093: what a pane's X-ray views observe for that pane's entry in `open`; sent before the entry changes.
    final class Slot: ObservableObject {}
    /// shortcut: one empty Slot per pane a view ever showed, never dropped (a view may still hold it); prune if panes churn by the thousand.
    private var slots: [UUID: Slot] = [:]
    func slot(_ pane: UUID) -> Slot {
        if let s = slots[pane] { return s }
        let s = Slot()
        slots[pane] = s
        return s
    }

    /// #2055: the drawer docks beside the terminal, which makes room (Preferences.xrayDocked; the Settings toggle sets it).
    @Published var docked = EngineSettings.current.xrayDocked {
        didSet { if docked != oldValue { Preferences.xrayDocked = docked } }
    }

    /// #2457: where the drawer sits (the header's menu sets it). A move redraws the drawers and docks (their room), never a
    /// terminal: only paddings and overlays change (#1645). #2483: each band has its own (Preferences.xrayBandPlacement:
    /// unset, both read Preferences.xrayPlacement, so a Mac from before keeps its one drawer).
    @Published private(set) var topPlacement = EngineSettings.current.xrayBandPlacement(.top)
    @Published private(set) var bottomPlacement = EngineSettings.current.xrayBandPlacement(.bottom)
    /// #2483: the band hidden (XrayBottomPane.hiddenBand's copy, set by its setHidden), so the docks that make room observe
    /// this one model, not the bottom pane's every drag tick.
    @Published var hiddenBand = EngineSettings.current.xrayHiddenBand

    func bandPlacement(_ b: XrayBand) -> XrayPlacement { b == .top ? topPlacement : bottomPlacement }

    /// Both bands' placement (the top's when they differ). Set: both bands to it, stored as the one value (the bands' own
    /// keys removed): the header drag's drop and every caller from before #2483.
    var placement: XrayPlacement {
        get { topPlacement }
        set { place(newValue, band: nil) }
    }

    /// #2483: `band`'s placement (nil: both), stored at once; the bottom pane learns whether the bands are apart.
    /// #2486 (n3): a placement already in force and stored changes nothing (no publish, no write).
    func place(_ p: XrayPlacement, band: XrayBand?, bottom: XrayBottomPane = .shared) {
        let bands = band.map { [$0] } ?? XrayBand.allCases
        guard bands.contains(where: { bandPlacement($0) != p || EngineSettings.current.xrayBandPlacement($0) != p }) else { return }
        if let band {
            Preferences.setXrayBandPlacement(band, p)
            if band == .top { topPlacement = p } else { bottomPlacement = p }
        } else {
            Preferences.xrayPlacement = p
            for b in XrayBand.allCases { Preferences.setXrayBandPlacement(b, nil) }
            if topPlacement != p { topPlacement = p }
            if bottomPlacement != p { bottomPlacement = p }
        }
        syncApart(bottom)
    }

    /// #2486 (n1): the window shows its Full sidebar (AgentsWindow sets it; true until it does). Without it a band placed
    /// in the sidebar is drawn right (XrayPlacement.drawn), stacked with a band placed right: together, as plain stacked.
    private(set) var sidebarFull = true
    func setSidebarFull(_ on: Bool, bottom: XrayBottomPane = .shared) {
        sidebarFull = on
        syncApart(bottom)
    }

    /// #2483: the bottom pane learns whether the bands are apart; #2486 (n1): drawn apart (the sidebar's fallback applied;
    /// the bottom dock's height fallback is per site and not known here), not merely stored apart.
    private func syncApart(_ bottom: XrayBottomPane) {
        bottom.setApart(XrayBandSites.of(top: topPlacement, bottom: bottomPlacement, hidden: nil, sidebarFull: sidebarFull).apart != nil)
    }

    /// #2263: the drawer is open or closed for the whole window (Shift-Command-X, the pane's button, the panel's close);
    /// every session shown takes it. Kept in Preferences.xrayDrawerOpen (written on a change, the one place: didSet).
    var drawerOpen = EngineSettings.current.xrayDrawerOpen {
        didSet { if drawerOpen != oldValue { Preferences.xrayDrawerOpen = drawerOpen } }
    }

    /// #1416: the one --ref read in flight (XrayRefCard.swift runRef / closeRef); a new one or a card close cancels it.
    var refReading: Task<Void, Never>?

    /// #1352: the window that draws `pane` (its presenter shows the memory card); rows put theirs here.
    static var window: @MainActor (UUID) -> AgentsNSWindow? = { AgentsNSWindow.window(of: $0) }

    /// #1389, #1471: the pane reads its Prompts and Responses from dch, a local row as a remote one. Off under XCTest as `run` is: rows put `fromDch` here.
    static var chaptersRead: @MainActor (UUID, XrayTarget) -> Bool = { NSClassFromString("XCTestCase") == nil && fromDch($0, $1) }

    /// #1463: a tab chosen in the strip is remembered (Preferences.xrayLastTab). Off under XCTest so no row leaks its
    /// choice into another row's default open; rows that pin it set it and restore it.
    static var rememberTab: @MainActor () -> Bool = { NSClassFromString("XCTestCase") == nil }

    /// #1355: a new panel has a Search tab. Off under XCTest so the existing rows keep their exact tab sets; rows set
    /// XrayPanelModel.searchable themselves.
    static var searchTab: @MainActor () -> Bool = { NSClassFromString("XCTestCase") == nil }

    /// #1415 (gate A): the Refs tab and its reads. #1417: on in the product (the ref card ships); off under XCTest as
    /// searchTab is, so the rows that pin exact tab sets and read counts keep them; rows set it and restore it.
    static let refsTabShips = true
    static var refsTab: @MainActor () -> Bool = { refsTabShips && NSClassFromString("XCTestCase") == nil }

    /// #1974: the open reads `--questions` too (an older dch refuses it: no tab). Off under XCTest as searchTab is, so the
    /// rows that pin read counts keep them; rows set it and restore it.
    static var questionsTab: @MainActor () -> Bool = { NSClassFromString("XCTestCase") == nil }

    /// #1471: every pane reads dch (Terminal is the only mode); no window model for `pane`: no read.
    static func fromDch(_ pane: UUID, _ target: XrayTarget) -> Bool { model(pane) != nil }

    /// #1352: the window's presenter, the transcript, the link opener and the cwd, for the panel that came to `pane`.
    func wire(_ m: XrayPanelModel, _ pane: UUID) {   // #1418: and XrayRefLink.panel, for a transcript link's card
        let target = m.target
        // #1417: `closed` runs once when the card goes, whoever closed it (the ref card cancels its --ref read there)
        func show(_ view: AnyView, _ size: CGSize, push: Bool = false, _ closed: @escaping @MainActor () -> Void) {
            guard let w = Self.window(pane), let anchor = XrayCardAnchor.view(for: pane, in: w) ?? w.contentView else { return closed() }
            if push { w.cards.push(view, size: size, anchor: anchor, closed: closed) } else { w.cards.present(view, size: size, anchor: anchor, closed: closed) }
        }
        m.present = { show($0, $1) {} }
        m.presentRef = { show($0, $1, $2) }
        m.pushRef = { show($0, $1, push: true, $2) }
        m.panels = self
        m.dismiss = { Self.window(pane)?.cards.close() }
        m.fromDch = { Self.chaptersRead(pane, target) }
        m.openURL = { Self.model(pane)?.openURL($0) }
        m.otherMac = { Self.otherMac(target) }   // #3280
        m.remotePlace = .pane(pane)   // #3295
        m.say = { line in   // the pane has no terminal of its own while the split gate is off
            guard let w = Self.model(pane) else { return }
            (pane == w.layout.focused ? w.terminal : w.runtimes[pane]?.terminal)?.say(line)
        }
        m.cwd = { Self.cwd(pane, target) }
        m.farFolder = { Self.model(pane)?.farNow(target)?.cwd }   // #3288
        m.liveNames = { Self.liveNames(pane, target) }   // #2024
        m.refResults = { XrayRefResults.on() ? Self.window(pane).map { XrayRefResults.of($0) } : nil }   // #1567
        // #1611: a local panel's group opens its session to the side; #3288: a remote one's its own Mac's
        m.openSession = { g in
            if let host = target.host { return Self.model(pane)?.openFarGroup(g, on: host) ?? false }
            guard target.dir != nil, let w = Self.model(pane), let id = XraySearch.row(g, in: w.rows) else { return false }
            w.openToTheSide(id)
            return true
        }
    }

    /// #1475: the follows (XrayFollow.swift): one per target, shared by the panels showing it, kept in an LRU.
    let follows = XrayFollows()

    /// #1976: a closed panel's rows, for the next open of its target (a target with no follow, or whose follow has no
    /// Tasks and Memory, draws them on its first frame). The newest XrayFollows.limit targets; the oldest goes.
    struct Kept {
        var tasks: XrayTasks? = nil
        var questions: XrayTasks? = nil   // #1974
        var memory: XrayMemory? = nil
        var chapters: [TranscriptOutline.Chapter]? = nil
        var refs: XrayRefs? = nil
        var corpus: XrayChapters.Corpus? = nil
        var anchors: [String: Int]
    }
    private(set) var kept: [XrayTarget: Kept] = [:]
    private var keptOrder: [XrayTarget] = []
    func keep(_ t: XrayTarget, _ k: Kept) {
        keptOrder.removeAll { $0 == t }
        keptOrder.append(t)
        kept[t] = k
        if keptOrder.count > XrayFollows.limit { kept[keptOrder.removeFirst()] = nil }
    }
    /// #1976: off under XCTest as searchTab is, so no row's rows leak into another row's open; rows set it and restore it.
    static var keepRows: @MainActor () -> Bool = { NSClassFromString("XCTestCase") == nil }

    /// #1561: the warm `--requests` connections (XrayRequests.swift): a remote panel's request forms go through them.
    let requests = XrayRequests()

    /// #1471: the session's cwd, from the row that shows `target` (AgentSession.cwd from dch's list, a remote row's
    /// cwd, #2073: a History record's); "" (dch did not say) is none, and then the cwd the session's transcript file names, as before #1471.
    static func cwd(_ pane: UUID, _ target: XrayTarget) -> String? {
        guard let m = model(pane) else { return nil }
        if let r = m.selectedRow, XrayTarget.of(r) == target,
           let c = [r.session?.cwd, r.remote?.cwd ?? nil, r.record?.cwd].compactMap({ $0 }).first(where: { !$0.isEmpty }) { return c }
        // #3280: another Mac's session: the transcript in focus is this Mac's.
        return target.dir == nil ? nil : m.focusedRuntime?.transcript.cwd
    }

    /// #3280: the host of a session of another Mac as dch gave it (#3281: the target's own value); nil: this Mac's session.
    static func otherMac(_ target: XrayTarget) -> String? { target.host }

    /// One dch run: (path, argv, env) -> (exit status, stdout); -1 when it never ran or timed out.
    typealias Run = @Sendable (_ path: String, _ args: [String], _ env: [String: String]) async -> (status: Int32, out: Data)

    /// #1410: the bytes `run` writes to the child's stdin, bound around one call (XrayTarget.viaStdin); nil: none.
    nonisolated static let stdin = TaskLocal<Data?>(wrappedValue: nil)
    /// #2391: bound around one Tasks or Memory read (XrayPanelModel.readFresh): the local reader sets it when its answer
    /// is fresh (no "kept_ms" on a dch at XrayRequests.keptDch or later); nil: nobody asks.
    nonisolated static let fresh = TaskLocal<OSAllocatedUnfairLock<Bool>?>(wrappedValue: nil)
    /// #2519: bound true around a read that serves a tab's first fill (the open's reads; a shown tab's first read while it
    /// is not ready: XrayPanelModel.firstFill): its ask ("xray.ask.<kind>", XrayRequests) and decode ("xray.decode.<kind>")
    /// are timed, unfloored. Every other read (the steady polls, a person's search or ref) is not timed.
    /// #2695: ProsperDCH's one TaskLocal (XrayReads.firstFill), so the readers there see this binding.
    nonisolated static let firstFill = XrayReads.firstFill

    /// The product's: the shared runCapturingBoth, bounded like a Remote Terminal call. Never under XCTest (rows put a
    /// fake here; no row runs a real dch).
    static var run: Run = { path, args, env in
        guard NSClassFromString("XCTestCase") == nil else { return (-1, Data()) }
        guard let args = routed(path, args) else { return (2, Data()) }   // #2496: a form the shim has none of is refused
        let child = XrayChild(), input = XrayPanels.stdin.get()   // #1368: a cancelled read (panel closed, session switched) SIGTERMs its dch
        return await withTaskCancellationHandler {
            await offMain { runBounded(child, path, args, env, outputLimit: maxReadBytes, stdin: input) }
        } onCancel: { child.cancel() }
    }

    /// `run`'s hop to a thread that may block. #2870: at .userInitiated for a shown tab's first fill (XrayReads.urgent),
    /// else at .utility.
    nonisolated static func offMain(_ body: @escaping @Sendable () -> (status: Int32, out: Data)) async -> (status: Int32, out: Data) {
        let qos = XrayReads.qos(XrayReads.urgent)
        return await withCheckedContinuation { c in DispatchQueue.global(qos: qos).async { c.resume(returning: body()) } }
    }

    /// #1405: the most stdout one X-ray read keeps: the largest parser cap (XrayChapters' 16 MiB; Tasks and Memory cap
    /// lines and rows, not bytes). Past it the read stops, dch is ended and the answer is `overCap`.
    nonisolated static let maxReadBytes = XrayChapters.maxBytes

    /// #1407: the status of a read that went past maxReadBytes, DchCommand.overCap (#2642 2c: moved there; this name forwards).
    nonisolated static let overCap = DchCommand.overCap

    /// `run`'s blocking body, lifted so a row can drive it with a recorder child (R1380-s2): the exit is marked on the
    /// child (#1380) and on `bounded`, so neither a cancel nor the timeout signals a reaped dch's pid (R1380-s1).
    /// #2743: XrayReader.runBounded's (ProsperDCH), shared with the engine's cold runs.
    nonisolated static func runBounded(_ child: XrayChild, _ path: String, _ args: [String], _ env: [String: String],
                           timeout: TimeInterval = DchCommand.remoteTimeout, outputLimit: Int? = nil,
                           terminate: @escaping @Sendable (pid_t) -> Void = DchCommand.sigkill, stdin: Data? = nil) -> (status: Int32, out: Data) {
        XrayReader.runBounded(child, path, args, env, timeout: timeout, outputLimit: outputLimit, terminate: terminate, stdin: stdin)
    }

    /// The dch path X-ray runs, when it passes XrayTabs.gate (1.78.0); nil below it: no item, no route, no process.
    /// #2496: with a dch shim, the shim's path when its `info` lists `xray`, else nil (gate).
    static var dch: @MainActor () -> String? = { gate(probed, shim: SessionBackends.shim) }

    /// #2496 (Q2): the shim's `xray` verb, else XrayTabs.gate; the body is XrayTabs.gate(_:shim:) (#2642 2c: moved, no UI).
    static func gate(_ probed: DchCommand.Binary?, shim: DchShimBackend?) -> String? { XrayTabs.gate(probed, shim: shim) }

    /// #2496: a dch shim is set (the off reason names the shim, XrayButton.offReason; no warm request line, XrayRequests).
    static var shimmed: @MainActor () -> Bool = { SessionBackends.shim != nil }

    /// #2496: the argv one X-ray run sends to `path`: dch's unchanged; the dch shim's (`path` is its) in the `xray`
    /// verb's uniform form (DchShimBackend.xrayArgs), nil when the argv has none (the run is refused, nothing runs).
    nonisolated static func routed(_ path: String, _ args: [String], shim: DchShimBackend? = SessionBackends.shim) -> [String]? {
        guard let shim, shim.path == path else { return args }
        return DchShimBackend.xrayArgs(args)
    }

    /// The bundled (else installed) dch's version, probed off main by `warm`; nil until then and under XCTest.
    static var probed: DchCommand.Binary?   // internal: rows set it (#1443)

    /// #3281: the version every X-ray argv is built for: `probed`'s, nil with a dch shim (it has no --host, so another
    /// Mac's session stays "host:name" to it).
    static var hostVersion: [Int]? { shimmed() ? nil : probed?.version }

    /// #3307: which dch shim is in use, its path and when its file was changed; nil without one. Every shim has the same `hostVersion`.
    static var shimFile: @MainActor () -> String? = {
        guard let path = SessionBackends.shim?.path else { return nil }
        var s = stat()
        guard stat(path, &s) == 0 else { return path }
        return "\(path)\n\(s.st_ino) \(s.st_mtimespec.tv_sec) \(s.st_mtimespec.tv_nsec)"
    }

    /// #3281: the names this Mac's dch could take "host:name" for: its live sessions and its History records, as the
    /// island's store has them now. Rows put theirs here.
    static var namesHere: @MainActor () -> Set<String> = { names(AgentIslandController.shared.store) }
    static func names(_ store: AgentIslandStore?) -> Set<String> {
        guard let store else { return [] }
        return Set(store.sessions.map(\.name)).union(store.history.filter { !AgentWindowModel.isRemote($0) }.map(\.name))
    }

    /// #3281: why nothing is written to `target` (an answer, Command-K), judged at the press: another Mac's session, a dch
    /// that takes no host of its own, and a session or History record of this Mac named exactly "host:name". Nil: go on.
    static func namesakeRefusal(_ target: XrayTarget) -> String? {
        guard let host = target.host, !XrayTarget.takesHost(hostVersion),
              // #3298: an older dch looks for the socket file, and this Mac's disk ignores case
              namesHere().contains(where: { $0.compare(target.name, options: .caseInsensitive) == .orderedSame }) else { return nil }
        return "\(OutsideText.shown(target.session, max: 64)) on \(OutsideText.shown(host, max: 64)) cannot be told apart from a session of this Mac with the same name. Nothing was changed."
    }

    /// #3281: what was read of other Macs' sessions as "host:name" goes when dch becomes one that takes the host (or stops
    /// being one): it may be a namesake's of this Mac. The windows' drawers open again at the gate note.
    /// #3307: `only`: of the open drawers that pane's alone.
    func forgetFar(only: UUID? = nil) {
        for (pane, p) in open where p.target.host != nil && (only == nil || only == pane) { open[pane] = nil }
        kept = kept.filter { $0.key.host == nil }
        keptOrder.removeAll { $0.host != nil }
        for f in follows.follows where f.target.host != nil { follows.drop(f) }
    }

    /// #3307: `m`, a drawer in sight of another Mac's session, found that dch takes the host now (or no more): forgetFar,
    /// and its window opens it again. The other drawers stay: each compares for itself at its next read. False: not open.
    func reopenFar(_ m: XrayPanelModel) -> Bool {
        guard let pane = open.first(where: { $0.value === m })?.key else { return false }
        forgetFar(only: pane)
        objectWillChange.send()
        Self.window(pane)?.xrayShown()
        return true
    }

    /// #1476 b: sets `probed` and tells the views that read the gate (the header X-ray buttons drew off before it).
    /// #2068: the gate went from closed to open: each Agents window applies its focused session's drawer state, refused
    /// until now (a session shown before warm's probe landed). Only on that change: a later publish leaves the drawers.
    @MainActor static func publish(_ b: DchCommand.Binary?) {
        turn { probed = b }
    }

    /// #3298: the dch shim set or taken away (Settings): it changes hostVersion as a newer dch does, so it goes publish's way.
    /// The same shim again turns nothing.
    @MainActor static func shimChange(_ change: () -> Void) { turn(always: true, change) }

    /// `always`: also what was read before the gate closed (a shim that stopped offering xray) is forgotten at the turn.
    @MainActor private static func turn(always: Bool = false, _ change: () -> Void) {
        let closed = dch() == nil, took = XrayTarget.takesHost(hostVersion)
        change()
        let turned = XrayTarget.takesHost(hostVersion) != took && (always || !closed)   // #3281
        if turned { shared.forgetFar() }
        shared.objectWillChange.send()
        if closed || turned, dch() != nil { NotificationCenter.default.post(name: gateOpened, object: nil) }
    }

    /// #2068: posted on main by publish when the gate opens; each AgentsNSWindow (makeWindow) observes it.
    static let gateOpened = Notification.Name("ProsperXrayGateOpened")

    /// shortcut: probed once per window open, so a dch upgrade shows on the next open; re-probe per toggle if needed.
    static func warm() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        DispatchQueue.global(qos: .utility).async {
            let path = DchCommand.dchPath
            let b = DchCommand.probedVersion(path).map { DchCommand.Binary(path: path, version: $0) }
            Task { @MainActor in publish(b) }
        }
    }
}

/// #2091: one dch answer parsed (XrayPanelModel.parse), handed from the off-main parse to the main actor's take.
struct XrayParsed: @unchecked Sendable {   // values only (the parsers' structs), as XrayStateBuilder.Taken
    enum Kind: Sendable { case tasks, memory, questions, chapters, refs, schedules }
    let kind: Kind
    let status: Int32
    /// .chapters: XrayPanels.refsTab() when the read started (takeChapters puts the refs only then).
    var refsRead = false
    var tasks: XrayTasks?   // .tasks and .questions, by tasksTab's rule
    var memory: XrayMemory?   // nil for an empty list
    var chapters: [TranscriptOutline.Chapter]?
    var anchors: [String: Int] = [:]
    var refs: XrayRefs?
    var corpus: XrayChapters.Corpus?
    /// #2389: .schedules: the local reader's `--schedules` answer (the whole block, as dch printed it).
    var schedules: XraySchedules?
    /// #2183: the list is whole (XrayTasks.final, XrayMemory.final), read before tasksTab or an empty Memory drops the
    /// value. A one-shot chapters or refs read is final: its complete false is a cut that stays (the "\u{2265}" counts).
    var final = true
    /// #2199: .questions: the read's open count when its list is dch's (schema 1), rows or none; nil: not known.
    var open: Int?
    /// #2210: how a .questions read ended: an answer (rows or an empty list), a refusal of the form (an older dch's bad
    /// usage, exit 2, or a header schema this app does not read), or a failure to retry (any other non-zero exit, a
    /// timeout, no header, or dch's "source":"none" with its command's warn and no row).
    enum Outcome: Sendable { case answer, refused, failed }
    var outcome = Outcome.answer
    /// #2210 (dch #789): the header's "stale":true (dch answered from its cached list after a fresh read failed) and its
    /// "age" in whole seconds (nil: absent or not a sane number). An older dch sends neither: fresh.
    var stale = false
    var age: Int?
    /// #2380 (dch #856): the header's "refreshing":true: a kept answer shown at once while dch rewrites it (age as stale;
    /// malformed or absent: false). Re-read by the poller (XrayPoller questionsRefreshDelays).
    var refreshing = false
    /// #2268: .tasks: dch's tasks_command warn (XrayTasks.commandWarn) that made this read a failure; nil: none.
    var why: String?
    /// #2388: the local reader's snapshot asked beside a follow (readBoth): taken only by earlyFill's rule.
    var beforeFollow = false
    /// #2391: .tasks and .memory: the local reader said this answer is fresh (not kept): no #2184 hold (land).
    var fresh = false

    /// Rows count the work: every parse, and the ones run on the main thread (the reads must add none there).
    static let parses = OSAllocatedUnfairLock(initialState: (all: 0, main: 0))
    static func counted(onMain: Bool) { parses.withLock { $0.all &+= 1; if onMain { $0.main &+= 1 } } }
}

/// One pane's panel: what the read found, the shown tab and the filter.
@MainActor
final class XrayPanelModel: ObservableObject {
    let target: XrayTarget
    /// #2199: where a whole Questions read's open count goes (the sidebar row keeps it through a list row without the key);
    /// none under XCTest unless a row sets it (the shared store is the poller's).
    static var noteCounts: @MainActor (AgentSessionKey, Int) -> Void = { key, n in
        if NSClassFromString("XCTestCase") == nil { AgentKnownCounts.shared.note(key, questions: n) }
    }
    /// nil: no Tasks tab (design 3.9: exit not 0, a schema other than 1, an empty list, a shell).
    @Published var tasks: XrayTasks? {   // set here and by the poller (XrayPoller.swift)
        didSet { if tasks != oldValue { taskColsMemo = nil; XrayFarTodos.shared.took(target, tasks) } }   // #3288
    }
    /// #1974: nil: no Questions tab (Tasks' rule: exit not 0, a schema other than 1, no row; an older dch refuses the form).
    @Published var questions: XrayTasks? {   // set by the open read and the poller (XrayPoller.swift), never by the follow
        didSet {
            if questions != oldValue { questionColsMemo = nil }
            // #2626: the extension feeds' questions (a live session's read; a History record is not a session)
            // #3281: this Mac's only: they go by the bare name, where another Mac's "host:name" could stand for a namesake
            if questions != oldValue, let q = questions, !target.record, target.host == nil {
                ExtensionFeedXrayQuestions.shared.record(target.name, q.feedQuestions)
                XrayAnswerRoutes.shared.record(target, q)   // #2629: where an extension's questions.answer goes
            }
        }
    }
    /// #2024 (XrayAnswer.swift): the Open question the answer editor is on (as it was when opened, so a row that moves or
    /// goes keeps the editor and its text), the text typed, the one status line and the clock time it goes (the poller's
    /// ticker clears it: no timer of its own), the Send in flight, and the live session names next to this drawer's.
    @Published var answerQuestion: XrayTasks.Task?
    @Published var answerText = ""
    @Published var answerLine: String?
    var answerLineUntil: Date?
    @Published var sending = false
    var answerTask: Task<Void, Never>?
    var liveNames: @MainActor () -> Set<String> = { [] }
    /// nil: no Memory tab (exit not 0, no row).
    @Published private(set) var memory: XrayMemory? {
        didSet { if memory != oldValue { memoryColsMemo = nil } }
    }
    /// #2014: the follow's schedules block (XraySchedules.swift); nil: no block (or a shell's). Never read on its own.
    @Published var schedules: XraySchedules? { didSet { if schedules != oldValue { schedulesExpiry = nil } } }
    /// #2182: when the Schedules count next drops (schedulesExpiryTick); nil: not worked out for this block yet.
    var schedulesExpiry: Date?
    /// #2014: why the Schedules tab has no rows (the host refused `--follow --schedules`); nil: none.
    @Published var schedulesNote: String?
    /// #2014: the countdowns' clock last sent (schedulesTick) and the redraws it sent (the cost row counts them).
    var schedulesClock: Int?
    var schedulesRedraws = 0
    /// #1389: Prompts and Responses from dch's chapters (Terminal mode, remote); nil: none (not read, exit not 0, bad JSON).
    @Published var dchChapters: [TranscriptOutline.Chapter]? { didSet { promptMemo = nil } }   // #2090
    /// #1566: the corpus fields of the same read or snapshot (the header's second line); nil: none said.
    @Published var corpus: XrayChapters.Corpus?
    /// #1415: the refs of dch's `--json` read (gate A on only); nil: none read. "Show all kinds" (dch `a`).
    @Published var refs: XrayRefs? {
        didSet {
            if refs != oldValue { refCountMemo = nil }
            // #2671: refs.changed (a live session's read; a History record is not a session). The hub compares off main.
            if refs != oldValue, let r = refs, !target.record, target.host == nil { ExtensionFeedXrayRefs.shared.record(target.name, r) }
        }
    }
    @Published var showAllRefs = false { didSet { if showAllRefs != oldValue { listChanged() } } }
    /// #1416: the ref card's data from the last --ref read (XrayPanels.runRef), or why it has none.
    @Published var refContext: XrayRefContext?
    @Published var refNote: String?
    /// #1417: the Refs row whose card was asked for last; the panels whose --ref read it runs (XrayPanels.open wires it).
    @Published private(set) var refCard: XrayRefs.Entry?
    weak var panels: XrayPanels?
    /// #1567: the window's --ref result cache (XrayPanels.wire); nil: none, every ask reads (rows set it).
    var refResults: @MainActor () -> XrayRefResults? = { nil }
    /// #1389: this pane reads dch's chapters (XrayPanels.chaptersRead); false: never runs that read.
    var fromDch: () -> Bool = { false }
    /// #1355: the Search tab is there (false once dch answered exit 1, does not know --search, or 6, refused); the
    /// query typed, the last answer's hits (nil before a search) and the line that says why nothing ran or came.
    @Published var searchable: Bool
    @Published var query = ""
    @Published var search: XraySearch?
    @Published var searchNote: String?
    /// #2259: the query the shown hits (or the read in flight) answer; another query clears them (runSearch).
    var searchedQuery: String?
    /// #2259: a search read for a new query is in flight with no hits to show: the Search tab says "Reading…".
    var searchReading: Bool { search == nil && pending.contains(.search) }
    /// #1611: this panel's remote host refused `--scope` once (exit 1): its later searches run unscoped (runSearch).
    var unscopedHost = false
    /// #1611: "open that session" for a Search group (XrayPanels.wire); rows put a recorder. false: no row matched.
    var openSession: @MainActor (XraySearch.Group) -> Bool = { _ in false }
    /// #1355 (R1355-i1): why the Search tab went (exit 1 or 6), said where the strip lands; a new panel has none.
    @Published var searchGone: String?
    @Published private(set) var loaded = false { didSet { if loaded != oldValue { readyTick() } } }   // #2373
    /// #2182 (operator 2026-11-29, "never lie the user that there is not data"): the tabs whose source answered at least
    /// once (before: loading, never "No …" or a count), and those whose last answer failed or was refused (a non-zero
    /// exit, bad JSON, over the cap, an unreached host with no rows kept): "… unavailable". Set through mark(_:_:); not
    /// published: a change redraws only while the tab has no rows (the rows' own put publishes the rest).
    private(set) var heard: Set<XrayTab> = []
    private(set) var unavailable: Set<XrayTab> = []
    /// #2183 (dch #783; operator 2026-11-29, "never lie the user ... that the data is just 3 items"): the tabs whose
    /// latest answer was not the whole list (a partial block or read) or whose rows are kept from the last panel (#1976)
    /// with no final answer since. Rows there draw under "Updating…"; heard holds only final answers, so with no rows
    /// the tab says "Reading…". Not published, as heard (mark sends when it moves).
    private(set) var pending: Set<XrayTab> = []
    /// #2259: the tabs whose rows on screen are a partial answer, shown because its read ended with no whole list to
    /// show (land's `ended`): "Updating…" over them, no count, never kept for the next open. Not published, as pending.
    private(set) var cut: Set<XrayTab> = []
    /// #2184, #2259: the tabs whose whole one-shot answer waits for the follow's block (land); the follow ending or
    /// failing settles them (keepShown).
    /// #2519: a tab that leaves it (the follow's block, its end or failure, a failed block) ends its "xray.hold".
    var awaitFollow: Set<XrayTab> = [] { didSet { for t in oldValue where !awaitFollow.contains(t) { holdEnded(t) } } }
    /// #2519: each held tab's hold, from the land that held an answer that is not fresh (it shows under "Updating…").
    private(set) var holdFrom: [XrayTab: Date] = [:]
    /// #2373: each shown tab's show, while it is not ready (ready(_:)): when it began; readyTick records the wait once.
    private(set) var readyFrom: [XrayTab: Date] = [:]
    /// #2373: the shown tabs whose ready op this show recorded; a tab leaves it when it is hidden (the next show records).
    private(set) var readyDone: Set<XrayTab> = []
    /// #2519: the waiting tabs (readyFrom) whose first fill's read this show was already timed (the open's, or a poll's
    /// via firstFill); a tab leaves it when it is ready or hidden (readyTick), so its next waiting show times one again.
    private(set) var fillTimed: Set<XrayTab> = []
    @Published var tab: XrayTab {
        // #1972: another tab's list starts at its top; #2090: a kept list (keptTabs) is told so by listGen
        // #2373: the new tab's show begins (its ready op), the old one's ends
        didSet { if tab != oldValue { topRow = nil; listGen &+= 1; visitedTabs.insert(tab); readyTick() } }
    }
    /// #2090: the tabs shown since this panel opened; their lists stay built (keptTabs), so a switch shows one.
    private(set) var visitedTabs: Set<XrayTab> = []
    /// #1972 (operator 2026-11-26, "Keep scroll anchored"): the id of the top row the person sees in the shown tab's list
    /// (#1979: the row at the top edge writes it while they scroll, XrayScrollRow; not published: a scroll redraws nothing).
    var topRow: String?
    /// #1979: the points scrolled past topRow's top (its row's geometry writes it, XrayScrollRow; unpublished as topRow).
    var topOffset: CGFloat = 0
    /// #1979 (QA n3): bumped by a filter keystroke or a chip toggle (#2090: and a tab switch, so a kept list shows from
    /// its top as a new one did); XrayAnchoredScroll compares it to tell those
    /// (the list starts at its top) from a poll or follow update (the reader's row is kept).
    private(set) var listGen = 0
    /// #1979: the offset to add once the restored row lands flush at the top (XrayAnchoredScroll, settled(_:)).
    var settle: CGFloat?
    /// #1972 (QA f2): the clock minute the Tasks and Memory ages were last sent for (XrayPoller tick).
    var agesMinute: Int?
    @Published var filter = "" {
        didSet {
            if filter != oldValue { listChanged() }
            forgetFilterClosed(.top)   // #2240
        }
    }
    /// #2337 (QA v1113 INFO-2): a folded top has no filter field, so focusing it (find: Command-F or "/") unfolds the top.
    @Published var filterFocused = false { didSet { if filterFocused { focusPane = .top; unfoldTop() } } }
    /// #2231 (operator 2026-11-30): the bottom pane's list (XrayPane(tab) == .bottom: Questions) has its own filter, so
    /// a keystroke there neither types into nor narrows the top tabs; it starts only that list at its top (bottomListGen).
    @Published var bottomFilter = "" {
        didSet {
            if bottomFilter != oldValue { bottomListGen &+= 1 }
            forgetFilterClosed(.bottom)   // #2232
        }
    }
    private(set) var bottomListGen = 0
    /// #2232 (operator 2026-11-30, "collapsed by default"): the Questions list's Answered section as the person left it,
    /// for this drawer's run only (never in defaults). A filter that matches inside it opens it (answeredShown).
    /// #2240: every folding group's (XrayFold.groups) as the person left it; absent: its default.
    @Published private(set) var foldOpen: [XrayFold: Bool] = [:]
    /// #2232: a click that closed a group while the filter had opened it; the filter's clearing forgets it.
    @Published private(set) var foldFilterClosed: Set<XrayFold> = []
    var answeredOpen: Bool { isOpen(Self.answeredFold) }
    var answeredFilterClosed: Bool { foldFilterClosed.contains(Self.answeredFold) }
    /// #2156: the bottom field's focus (its view syncs it, as the drawer's does filterFocused), and the answer editor's.
    @Published var bottomFilterFocused = false { didSet { if bottomFilterFocused { focusPane = .bottom } } }
    @Published var answerFocused = false { didSet { if answerFocused { focusPane = XrayPane(.questions) } } }
    /// #2156: the pane that last had focus (a field, the editor or the drawer itself); ⌘F's target (findPane).
    private(set) var focusPane: XrayPane = .top
    /// The task whose card was asked for last (the presenter shows it).
    @Published private(set) var card: XrayTasks.Task?
    /// #1352: the memory whose card was asked for last.
    @Published private(set) var memoryCard: XrayMemory.Item?
    /// #1472: the chapter whose card was asked for last (no transcript: a Prompts or Responses row, Read the prompt).
    @Published private(set) var chapterCard: TranscriptOutline.Chapter?
    /// #1472 b: that card's --chapter read (XrayChapterRead), cancelled when the card closes.
    private(set) var chapterRead: XrayChapterRead?
    /// #1472: dch's chapter anchors to their `i` (ordinal); #1475: from every chapters read and the follow's state.
    var chapterAnchors: [String: Int] = [:] {   // #2090: promptLines' ids read them (a poll sets the same ones again)
        didSet { if chapterAnchors != oldValue { promptMemo = nil } }
    }
    /// #1475: the follow this panel's chapters and refs come from (XrayFollow.swift); nil: today's reads and polls.
    var follow: XrayFollow?
    var followSinks: Set<AnyCancellable> = []
    /// #1475: when this panel attached its follow (now()); the first snapshot is bounded from here (XrayPoller tick).
    var followSince: Date?
    /// #1475: the open's Tasks and Memory reads answered; with a follow the open ends at its first snapshot too.
    var answered = false
    var reading: Task<Void, Never>?   // the open read or a poll (XrayPoller.swift)
    /// #2517: the one Questions poll in flight (XrayPoller readQuestions), beside `reading`, never queued behind it.
    var questionsReading: Task<Void, Never>?
    /// #1368: the poller's state (XrayPoller.swift): the read's dch and runner, when the last read started, the dch
    /// path's mtime after a failed read (no retry until it moves), exit 4/7's "host unreachable", the ticker's stop.
    var dch: String?
    var run: XrayPanels.Run?
    /// #3307: `read`'s runner as it was handed over, and the version (XrayPanels.hostVersion) the last read was built for;
    /// outer nil: no read yet.
    private var cold: XrayPanels.Run?
    private var asked: [Int]??
    private var askedFile: String?   // XrayPanels.shimFile then
    var lastRead = Date.distantPast
    /// #2145: when the last `--questions` read started (the open's or the bottom pane's poll).
    var lastQuestions = Date.distantPast
    /// #2210: `--questions` reads that failed in a row (an answer or a refusal resets it): the poll's backoff
    /// (XrayPoller questionsInterval), and past the retries with no answer ever, "Questions unavailable".
    /// #2399: published (set through put): questionsOpen reads it, so a failed read with nothing else moving still
    /// takes the folded bottom's dot down (XrayFoldedBottom observes the panel).
    @Published var questionsFails = 0
    /// #2210 (dch #789): the shown Questions rows are dch's cached answer from this time (now less its "age");
    /// .distantPast: stale with no age; nil: fresh. The faint "Updated 5m ago" line (questionsFooter).
    @Published var questionsStaleSince: Date?
    /// #2380 (dch #856): when the next re-read of a refreshing answer is due (nil: none pending), and how many of the
    /// chain have been scheduled (XrayPoller questionsRefreshDelays caps it). A tick starts the read, no timer.
    var questionsRefreshAt: Date?
    var questionsRefreshes = 0
    /// #2382: the shown Questions answer said "refreshing" (a failure or a refusal keeps it; any other answer clears
    /// it), and a hide dropped a pending re-read of it or left its chain not over: the first tick that shows Questions
    /// again reads at once. A selection cancel during the third re-read's flight is not re-armed: the 30 s poll goes on.
    var questionsShownRefreshing = false
    var questionsRearm = false
    /// #2215 (QA n1): when the shown Questions answer was good (now at a fresh answer, a stale one's since); nil before
    /// any answer. A failure past the retries puts it in questionsStaleSince, so kept rows or a kept "No questions"
    /// say how old they are; the next answer sets both again.
    var questionsGoodAt: Date?
    var quiet = XrayQuiet()   // #1636: the poller's idle backoff (XrayPoller.swift)
    /// #2268: `--tasks` reads that failed in a row (XrayParsed.Outcome.failed; an answer or a refusal resets it): the
    /// Tasks poll's 2, 5, 15 s retries (XrayPoller interval), the rows kept meanwhile.
    var tasksFails = 0
    /// #2268: the last failed Tasks read's tasks_command warn ("Tasks unavailable" says it past the retries), the
    /// command's rows a failed read cut short (shown past the retries when nothing else is), and the follow's last
    /// failed tasks block (a state repeats it: counted once). An answer clears them.
    var tasksWhy: String?
    var tasksPartial: XrayTasks?
    var followFailedTasks: XrayTasks?
    /// A Tasks refusal (exit 2, 6, over the cap): design 3.9's stop until the dch path's mtime moves (tasksStopped).
    var failed = false
    var failedMtime: Date?
    /// #1407: the Tasks read went past the byte limit (XrayPanels.overCap): not read again while this panel is open.
    var tasksRefused = false { didSet { if tasksRefused != oldValue { objectWillChange.send() } } }   // #2259: staleLine
    /// #2259: Prompts / Refs whose poll failed (exit 1, 6, bad JSON, over the cap): kept rows stay (R3), no poll again
    /// while the panel is open (before, the rows going nil ended the poll).
    var refused: Set<XrayTab> = [] { didSet { if refused != oldValue { objectWillChange.send() } } }   // #2259: staleLine
    /// #2259 (QA n1): when land() last swapped a whole list into each tab (now()); staleLine's age.
    private(set) var landedAt: [XrayTab: Date] = [:]
    @Published var unreachable = false
    var stopTicker: (() -> Void)?
    var stopped = false
    /// #1381 (R1352-i1): a switch to Memory came while another read ran; that read's end runs the Memory read, once.
    var pendingMemory = false
    /// #1368: the pane's window visible and its session live; XrayPanels.open wires it (default: hidden, no poll).
    var paneState: () -> (visible: Bool, live: Bool) = { (false, false) }
    /// #1368: the dch path's modification date (design 3.9's retry key).
    var mtime: (String) -> Date? = { (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }

    var now: () -> Date = Date.init
    var close: () -> Void = {}
    var presentCard: (XrayTasks.Task) -> Void = { _ in }
    /// #1352 seams, wired by XrayPanels.open: any card through the window's presenter, its close, the link opener, the
    /// session's cwd (instruction paths are shown relative to it). #1471: no transcript jump; a row opens its card.
    var present: (AnyView, CGSize) -> Void = { _, _ in }
    /// #1417: as present, with the presenter's `closed` (the ref card's --ref cancel).
    var presentRef: (AnyView, CGSize, @escaping @MainActor () -> Void) -> Void = { _, _, _ in }
    /// #1944: as presentRef, for a card opened from inside a card (the presenter's push: Back returns); nil: presentRef.
    var pushRef: ((AnyView, CGSize, @escaping @MainActor () -> Void) -> Void)?
    var dismiss: () -> Void = {}
    var openURL: (URL) -> Void = { _ in }
    /// #3280: the session's host when it is another Mac's (XrayPanels.otherMac), and the line of its pane's terminal.
    lazy var otherMac: () -> String? = { [target] in XrayPanels.otherMac(target) }
    var say: (String) -> Void = { _ in }
    /// #3295: where that Mac is now, by the pane's window model.
    var remotePlace = RemoteWebLink.Place()
    /// #3280: a link from the session's own text: localhost there is that Mac's (RemoteWebLink).
    func openSessionLink(_ url: URL) {
        guard target.dir == nil else { return openURL(url) }
        RemoteWebLink.open(url, on: otherMac(), at: remotePlace, openURL: openURL, say: say)
    }
    /// #2052: the Shells tab's Stop (the window model's stopShell): nil once stopped, else the reason.
    var stopShell: @MainActor (AgentSessionKey, String) async -> String? = { _, _ in "not available here" }
    /// #2053: the Agents tab's switch (the window model's viewAgent): a subagent id, or nil for main.
    var viewAgent: @MainActor (AgentSessionKey, String?) async -> XrayAgentView = { _, _ in .refused("not available here") }
    /// #2053: which view this drawer's session shows, as far as Prosper switched it, and the switch in flight.
    let agentSwitch = XrayAgentSwitchModel()
    /// #3291: the Agents and Shells of a session of another Mac, asked while in sight.
    lazy var farList = XrayFarList(target)
    var cwd: () -> String? = { nil }
    /// What paths are shortened by. #3288: another Mac's home, read off its row's folder; none known: "", the path in full.
    var home: String {
        get { homeSet ?? (target.host == nil ? Self.homeHere : farFolder().flatMap(XrayTarget.home(ofFolder:)) ?? "") }
        set { homeSet = newValue }
    }
    private var homeSet: String?
    private static let homeHere = NSHomeDirectory()
    /// #3288: the folder the row of another Mac's session says now.
    var farFolder: () -> String? = { nil }
    /// The Todos chip's: run instead of keeping the panel when the read finds no Tasks tab (Q3).
    var fallback: (() -> Void)?
    /// #1354: Prompts shows the automatic rows (dch `n`, off at open) / hides other sessions' messages (`a`); #1815: the
    /// hide is the person's saved choice (Preferences.xrayHideAgentMessages, on unless set off), stored only behind the
    /// rememberTab seam as the last tab is.
    @Published var showAuto = false { didSet { if showAuto != oldValue { listChanged() } } }
    @Published var hidePeer = EngineSettings.current.xrayHideAgentMessages {
        didSet {
            if hidePeer != oldValue { listChanged() }   // #1979
            if XrayPanels.rememberTab() { Preferences.xrayHideAgentMessages = hidePeer }
        }
    }
    /// R1351-i1: true while this panel is still the pane's open one and the pane still shows `target`; the fallback runs
    /// only then (chosen over cancelling the read: a panel hidden by a selection change stays open, so close never fires).
    var isCurrent: () -> Bool = { true }

    init(target: XrayTarget, tab: XrayTab) {
        self.target = target
        let top = tab.route.top   // #2145: never a bottom tab on top
        self.tab = top
        visitedTabs = [top]
        searchable = XrayPanels.searchTab()
        panels = XrayPanels.shared
    }

    /// The one read on open: both forms, so the strip knows which tabs exist.
    func read(dch: String, run: @escaping XrayPanels.Run) {
        readyTick()   // #2373: the shown tabs' show begins at the open (a tab already complete records ~0)
        (self.dch, self.run) = (dch, panels?.requests.run(for: target, cold: run) ?? run)   // #1561: remote: warm
        (cold, asked) = (run, nil)   // #3307: readBoth below keeps the version these reads are built for
        if stopTicker == nil { stopTicker = XrayPanels.ticker { [weak self] in self?.tick() } }
        // #1976: the last rows, on this frame; #1974 n2: never for the Todos chip, whose Tasks answer alone decides (kept
        // rows and an unreachable host's kept-rows answer would skip its fallback and show stale rows)
        if !answered, fallback == nil, XrayPanels.keepRows(), let k = panels?.kept[target] { seed(k) }
        attachFollow(dch)   // #1475: before readBoth, so the open's chapters come from the stream (cached: at once)
        readBoth()
    }

    /// Both forms; again from the poller when a cancel left the panel unread (#1368).
    func readBoth() {
        guard let dch, let run else { return }
        lastRead = now()
        lastQuestions = lastRead   // #2145: the open's --questions read
        guard let v = versionNow() else { return }   // #3307
        let env = target.env, a = target.args("tasks", dch: v), b = target.args("memory", dch: v)
        let q = XrayPanels.questionsTab() ? target.args("questions", dch: v) : nil   // #1974
        // #1389: the third read only for a dch-chapters pane; #1415: or, gate A on, for a Transcript pane's refs alone
        // #1475: a follow carries the chapters and refs: no chapters read beside it
        let refsOnly = !fromDch(), c = follow == nil && (!refsOnly || XrayPanels.refsTab()) ? target.chaptersArgs(dch: v) : nil
        let refsRead = XrayPanels.refsTab()   // #2091: takeChapters' gate, read here: the parse runs off main
        // #2388: beside a follow with no state yet, the snapshot is asked of the window's local reader too (warm only: no
        // cold fallback, the follow is coming); its answer lands only while the follow still has none (the loop below)
        let early = c == nil && follow != nil && follow?.state == nil ? panels?.requests.warmOnly(for: target) : nil
        let snapshot = target.chaptersArgs(dch: v)
        // #2389: Schedules too, beside a follow that carries --schedules with no schedules block yet: asked of the local
        // reader warm only (it answers --schedules as of the ask, not from a kept answer); earlySchedules decides
        let sc = follow?.withSchedules == true && follow?.state?.schedules == nil ? panels?.requests.warmOnly(for: target) : nil
        let s = target.args("schedules", dch: v)
        let chapters: @Sendable () async -> (status: Int32, out: Data)? = {
            if let c { return await run(dch, c, env) }
            guard let early else { return nil }
            return await early(dch, snapshot, env)
        }
        let questions: @Sendable () async -> (status: Int32, out: Data)? = {
            guard let q else { return nil }
            return await run(dch, q, env)
        }
        // #1976: each read is taken as it answers (the chapters read, 1.5 s on a big session, gates no tab)
        // #2091: each answer is parsed off main (XrayPanelModel.parsed); this actor takes the parsed values only
        // #2519: the open's reads are every tab's first fill: each one's ask and decode timed (filling), the shown
        // waiting tabs marked so a poll of this show times none again (firstFill)
        fillTimed.formUnion(readyFrom.keys)
        // #2870: the asks of the tabs on screen go before the others when the reader's slots are taken
        var look: Set<XrayTab> = above() ? [tab] : []
        if let b = below() { look.insert(b) }
        let (onTasks, onMemory, onQuestions, onSchedules) = (look.contains(.tasks), look.contains(.memory), look.contains(.questions), look.contains(.schedules))
        let onChapters = look.contains(.prompts) || look.contains(.refs)
        reading = Task { [weak self] in
            await withTaskGroup(of: XrayParsed?.self) { g in
                g.addTask { await XrayPanelModel.filling(shown: onTasks) { await XrayPanelModel.readFresh(.tasks, run, dch, a, env).p } }   // #2391
                g.addTask { await XrayPanelModel.filling(shown: onMemory) { await XrayPanelModel.readFresh(.memory, run, dch, b, env).p } }
                g.addTask {
                    await XrayPanelModel.filling(shown: onChapters) {
                        guard let r = await chapters() else { return nil }
                        var p = await XrayPanelModel.parsed(refsOnly ? .refs : .chapters, r, refs: refsRead)
                        p.beforeFollow = c == nil
                        return p
                    }
                }
                g.addTask {
                    await XrayPanelModel.filling(shown: onQuestions) {
                        guard let r = await questions() else { return nil }
                        return await XrayPanelModel.parsed(.questions, r)
                    }
                }
                g.addTask {
                    guard let sc else { return nil }
                    return await XrayPanelModel.filling(shown: onSchedules) { await XrayPanelModel.parsed(.schedules, await sc(dch, s, env)) }
                }
                for await p in g {
                    // #1368: closed or switched away: the SIGTERMed answer is not news; #1974: the reads still out end too
                    guard !Task.isCancelled, let self else { g.cancelAll(); return }
                    guard let p else { continue }
                    // #2388: the reader's snapshot never lands over the follow's (newer) state, nor says a tab is
                    // unavailable (a failed or partial answer: the follow fills it)
                    if p.beforeFollow, !self.earlyFill(p) { continue }
                    if p.kind == .schedules, !self.earlySchedules(p) { continue }   // #2389
                    let sp = Perf.begin("xray.apply")   // #2077, #2091: the publish, on main (no parse)
                    defer { Perf.end("xray.apply", sp) }
                    self.take(p)
                    self.openStep(tasksIn: p.kind == .tasks)
                }
            }
            guard !Task.isCancelled else { return }
            self?.reading = nil
            self?.answeredAll()
        }
    }

    /// #3307: the version one read of this panel is built for, and the one place that compares it with the last read's: a
    /// dch shim's file broke, was repaired or changed outside Settings, or dch became another version. Outer nil: it is
    /// another one, so the caller reads nothing: the panel looks anew. Called only where a read starts, so a hidden or
    /// closed panel never asks. While the new one offers no X-ray (a repaired shim has not said what it can yet) nothing
    /// runs, the rows stay and the next read asks again; `kind`'s read counts as failed (its retries, then the rows' age).
    func versionNow(_ kind: XrayParsed.Kind? = nil) -> [Int]?? {
        let v = XrayPanels.hostVersion, file = XrayPanels.shimFile()
        guard let was = asked, was != v || file != askedFile else {
            (asked, askedFile) = (.some(v), file)
            return .some(v)
        }
        if let dch = XrayPanels.dch(), let cold {
            lookAnew(dch, cold, hostTurned: XrayTarget.takesHost(was) != XrayTarget.takesHost(v))
        } else if let kind {
            take(Self.parse(kind, (1, Data())))
        }
        return nil
    }

    /// #3307: every read of the open again, from `dch`. What the other one refused is asked again; its follow ends. The
    /// rows stay until the new ones are in, but for another Mac's session when `hostTurned`: they may be a namesake's.
    private func lookAnew(_ dch: String, _ cold: @escaping XrayPanels.Run, hostTurned: Bool) {
        if hostTurned, target.host != nil, panels?.reopenFar(self) == true { return }
        cancel()
        let old = follow
        detachFollow()
        if let old { panels?.follows.drop(old) }
        for t in awaitFollow { keepShown(t) }
        awaitFollow = []
        (refused, tasksRefused, failed) = ([], false, false)
        if searchGone != nil { (searchGone, searchable) = (nil, true) }
        tasksAnswered()
        quiet.reset()
        put(\.schedulesNote, nil)
        panels?.objectWillChange.send()   // the views that read the gate (XrayPanels.turn)
        read(dch: dch, run: cold)
        answered = false   // after read: the shown rows are newer than the kept ones (seed)
    }

    /// #2388: the local reader's snapshot beside a follow lands only while the follow has no state, and only a whole
    /// answer (exit 0, its chapters and, when read, its refs); else the follow's first snapshot fills the tabs, as before.
    func earlyFill(_ p: XrayParsed) -> Bool {
        follow?.state == nil && p.status == 0 && (p.kind == .refs ? p.refs != nil : p.chapters != nil && (!p.refsRead || p.refs != nil))
    }

    /// #2389: the local reader's schedules beside a follow land only while the follow has delivered no schedules block
    /// (its block always wins after), and only a whole answer (exit 0, dch's header, not partial: a done line); a
    /// failed or partial one leaves the tab to the follow, as before. Not held for the follow (#2184): dch answers a
    /// reader's --schedules as of the ask (README v1.277.0:1555-1560), so it is as new as the follow's block.
    func earlySchedules(_ p: XrayParsed) -> Bool {
        guard let sc = p.schedules, sc.schema == 1, !sc.partial else { return false }   // a non-zero exit parses none
        return follow?.withSchedules == true && follow?.state?.schedules == nil
    }

    /// The open's answers as bytes, parsed here on main (rows and the perf harness); the reads parse off main (readBoth).
    func apply(tasks tr: (status: Int32, out: Data), memory mr: (status: Int32, out: Data),
               chapters kr: (status: Int32, out: Data)? = nil, refsOnly: Bool = false) {
        apply([Self.parse(.tasks, tr), Self.parse(.memory, mr)]
              + (kr.map { [Self.parse(refsOnly ? .refs : .chapters, $0, refs: XrayPanels.refsTab())] } ?? []))
    }

    /// #2091: the open's answers already parsed: the main-thread part alone (put() and the published writes).
    func apply(_ parsed: [XrayParsed]) {
        let sp = Perf.begin("xray.apply")   // #2077
        defer { Perf.end("xray.apply", sp) }
        for p in parsed { take(p) }
        answeredAll()
    }

    func takeChapters(_ r: (status: Int32, out: Data), refsOnly: Bool) { if refsOnly { takeRefs(r) } else { takeChapters(r) } }

    /// #2091: one answer parsed, by its kind's take* rules (XrayPoller.swift); nonisolated: the reads run it off main.
    /// `refs`: the Refs tab's gate (XrayPanels.refsTab), read by the caller on main. A non-zero exit parses nothing.
    nonisolated static func parse(_ kind: XrayParsed.Kind, _ r: (status: Int32, out: Data), refs: Bool = false) -> XrayParsed {
        XrayParsed.counted(onMain: Thread.isMainThread)
        var p = XrayParsed(kind: kind, status: r.status, refsRead: refs)
        if kind == .questions, r.status != 0 { p.outcome = r.status == 2 ? .refused : .failed }   // #2210
        // #2268: Tasks by the same outcomes. A refusal is bad usage (2), a refusing host (6) or over the cap (#1407); any
        // other non-zero is a failure to retry: dch's 1 (no such session now, no corpus, an older host's dch), 3 (a read
        // failure), a local timeout's -1, a signal. 4, 7 and a remote -1 are unreached (take)
        if kind == .tasks, r.status != 0 { p.outcome = [2, 6, XrayPanels.overCap].contains(r.status) ? .refused : .failed }
        guard r.status == 0 else { return p }
        switch kind {
        case .tasks, .questions:
            let t = XrayTasks.parse(r.out); (p.tasks, p.final) = (tasksTab(t), t.final)
            // #2199 (QA n2): dch's list `questions` counts pending rows only (an `active` question is not counted there), so the
            // noted count is the pending ones, not XrayTasks.open (active + pending)
            if kind == .questions, t.schema == 1 { p.open = t.tasks.filter { $0.status == .pending }.count }
            // #2210: no header is a failed read (retried); another schema a refusal; dch's own failure line is a failure
            // #2215 (dch 1.231.0): a stale kept answer also carries the failed run's warn, and a kept empty list's source
            // is "none": stale is read first, and a stale answer (rows or none) is an answer
            if kind == .questions {
                (p.stale, p.age, p.refreshing) = staleHeader(r.out)
                p.outcome = t.schema == nil ? .failed : t.schema != 1 ? .refused
                    : !p.stale && !p.refreshing && t.tasks.isEmpty && t.source == "none" && t.headerWarn?.isEmpty == false ? .failed : .answer
            }
            // #2268 (dch 1.243.0): a failed tasks_command never makes dch exit non-zero: it answers its built-in list
            // (or none) with the warn on the header, or the command's rows cut short with it on the done line. Either is
            // a failed read of the command (whatever its source and rows); no header is one too, another schema a refusal
            if kind == .tasks {
                p.why = t.commandWarn
                p.outcome = t.schema == nil || p.why != nil ? .failed : t.schema != 1 ? .refused : .answer
            }
        case .memory: p.memory = XrayMemory.parse(r.out); p.final = p.memory?.final ?? true; if p.memory?.count == 0 { p.memory = nil }
        case .refs: p.refs = XrayRefs.parse(r.out)
        case .schedules: p.schedules = XraySchedules.parse(r.out.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) })   // #2389
        case .chapters:
            // one JSON decode for the four reads of the same bytes (each one's parse(Data) has this same guard)
            guard r.out.count <= XrayChapters.maxBytes,
                  let o = try? JSONSerialization.jsonObject(with: r.out) as? [String: Any] else { return p }
            (p.chapters, p.anchors, p.corpus) = (XrayChapters.parse(o), anchors(o), XrayChapters.corpus(o))
            if refs { p.refs = XrayRefs.parse(o) }
        }
        return p
    }

    /// #2210 (dch #789): the first line's "stale" and "age" (seconds). One decode of that line alone (at most
    /// XrayTasks.maxLine bytes), off main with the parse; a malformed or absent stale reads fresh, as an older dch's.
    /// #2215 (QA INFO 1): each key decoded on its own, so a malformed age (a string) keeps stale:true ("Updated earlier").
    /// #2380 (dch #856): also "refreshing" (a kept answer being rewritten; its "age" is read as stale's). "cached" alone
    /// is a current answer: (false, nil, false).
    nonisolated static func staleHeader(_ out: Data) -> (stale: Bool, age: Int?, refreshing: Bool) {
        struct Head: Decodable {
            let stale: Bool?, age: Double?, refreshing: Bool?
            enum K: String, CodingKey { case stale, age, refreshing }
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: K.self)
                stale = try? c.decodeIfPresent(Bool.self, forKey: .stale)   // try? flattens: a wrong type is nil
                age = try? c.decodeIfPresent(Double.self, forKey: .age)
                refreshing = try? c.decodeIfPresent(Bool.self, forKey: .refreshing)
            }
        }
        let end = out.firstIndex(of: 0x0A) ?? out.endIndex
        guard out.distance(from: out.startIndex, to: end) <= XrayTasks.maxLine,
              let h = try? JSONDecoder().decode(Head.self, from: out[out.startIndex..<end]), h.stale == true || h.refreshing == true else { return (false, nil, false) }
        // checked before Int(): finite, not negative, at most ~31 years
        return (h.stale == true, h.age.flatMap { $0.isFinite && $0 >= 0 && $0 <= 1e9 ? Int($0) : nil }, h.refreshing == true)
    }

    /// #2091: parse, off the main actor (a detached task, as XrayRichBlock.parse); the caller takes the value on main.
    /// #2519: a first fill's (XrayPanels.firstFill, read here: a detached task does not inherit it) is timed there as
    /// "xray.decode.<kind>" (off main: never a stall's op); any other parse is not timed.
    nonisolated static func parsed(_ kind: XrayParsed.Kind, _ r: (status: Int32, out: Data), refs: Bool = false) async -> XrayParsed {
        let timed = XrayPanels.firstFill.get()
        return await Task.detached(priority: .userInitiated) {
            let op = XrayPanelModel.decodeOp(kind)
            var sp = timed ? Perf.begin(op) : nil
            defer { Perf.end(op, &sp) }
            return XrayPanelModel.parse(kind, r, refs: refs)
        }.value
    }

    /// #2519: `body` (a read and its parse) as a tab's first fill: its ask and decode are timed (XrayPanels.firstFill).
    /// #2870: `shown`: the tab is on screen (XrayReads.shown).
    nonisolated static func filling(_ first: Bool = true, shown: Bool = false, _ body: @Sendable () async -> XrayParsed?) async -> XrayParsed? {
        await XrayReads.shown.withValue(shown) { await XrayPanels.firstFill.withValue(first) { await body() } }
    }

    /// #2519: a poll's read and its parse off main (#2091; `fresh`: #2391's readFresh), timed as its tab's first fill
    /// when `first` (firstFill, decided on main), else not timed. #2869: `shown`: it fills a tab the person looks at (waits).
    nonisolated static func pollRead(_ kind: XrayParsed.Kind, _ run: XrayPanels.Run, _ dch: String, _ args: [String],
                                     _ env: [String: String], refs: Bool = false, fresh: Bool = false,
                                     shown: Bool = false, first: Bool) async -> (r: (status: Int32, out: Data), p: XrayParsed) {
        await XrayReads.shown.withValue(shown) {
            await XrayPanels.firstFill.withValue(first) { () async -> (r: (status: Int32, out: Data), p: XrayParsed) in
                if fresh { return await readFresh(kind, run, dch, args, env) }
                let r = await run(dch, args, env)
                return (r, await parsed(kind, r, refs: refs))
            }
        }
    }

    /// #2519: a read's decode op by its kind, as XrayParsed names them.
    nonisolated static func decodeOp(_ kind: XrayParsed.Kind) -> StaticString {
        switch kind {
        case .tasks: return "xray.decode.tasks"
        case .memory: return "xray.decode.memory"
        case .questions: return "xray.decode.questions"
        case .chapters: return "xray.decode.chapters"
        case .refs: return "xray.decode.refs"
        case .schedules: return "xray.decode.schedules"
        }
    }

    /// #2519: a wall-time op ("xray.hold", "xray.ask.follow") written to the sink directly, as recordReady: no main-thread
    /// time, so it never names a stall's op (#2359). Nothing while diagnostics are off.
    nonisolated static func recordWall(_ op: String, _ seconds: TimeInterval, at: TimeInterval = Date().timeIntervalSince1970) {
        guard let sink = PerfRecorder.sink, seconds.isFinite else { return }
        let ns = UInt64(min(max(seconds, 0), 86_400) * 1e9)   // checked before UInt64(): finite, 0...1 day
        sink.append(PerfRecord(t: at, type: "op", ms: PerfRecord.ms(ns), op: op))
    }

    /// #2391: a Tasks or Memory read, parsed off main, `fresh` set when the local reader said so (XrayPanels.fresh).
    nonisolated static func readFresh(_ kind: XrayParsed.Kind, _ run: XrayPanels.Run, _ dch: String, _ args: [String],
                                      _ env: [String: String]) async -> (r: (status: Int32, out: Data), p: XrayParsed) {
        let box = OSAllocatedUnfairLock(initialState: false)
        let r = await XrayPanels.fresh.withValue(box) { await run(dch, args, env) }
        var p = await parsed(kind, r)
        p.fresh = box.withLock { $0 }
        return (r, p)
    }

    /// The open's reads all answered.
    func answeredAll() {
        let drawn = loaded
        answered = true
        if follow == nil || follow?.state != nil { finishOpen() }   // #1475: else the first snapshot finishes it
        // #2182: a shown tab with no source said "Reading…" while the reads ran (answered is not published): unavailable now
        if drawn, !has(tab) || below().map(has) == false { objectWillChange.send() }
        readyTick()   // #2373: a tab with no source is final now
    }

    /// #1976: one open read answered (or the kept rows were drawn): the shown tab draws once its rows are in, before
    /// the other reads; the Todos chip's list decides at the Tasks answer (never on kept rows or another read).
    /// #2481: also once a shown tab's source gave its final answer with no rows ("No tasks", "… unavailable"), or the
    /// bottom pane's tab is in: before, those waited for the slowest other read of the open (Questions, the chapters).
    func openStep(tasksIn: Bool) {
        guard !loaded else { return }
        if fallback != nil { if tasksIn { finishOpen() } } else if drawable(tab) || below().map(drawable) == true { loaded = true }
    }

    /// #2481: `t` has rows, or its source's final answer (heard: rows or none, or unavailable) is in.
    func drawable(_ t: XrayTab) -> Bool { has(t) || heard.contains(t) }

    /// The open is done: the strip draws; the Todos chip's fallback when there is no Tasks tab.
    func finishOpen() {
        if !loaded { loaded = true }   // #1976: an open drawn early publishes nothing more when the rest answer unchanged
        if let fallback, tasks == nil {
            self.fallback = nil   // #1976: once (the Tasks answer decides; the end of the open does not again)
            if isCurrent() { close(); fallback() }   // another session now shown: the list never opens over it
            return
        }
        visitedTabs = visitedTabs.filter(has).union([tab])   // #2090: a tab that went (#2182: empty) is built again only when shown
    }

    /// #1976: the rows a closed panel for this target had; the fresh reads replace them through put (changes only).
    func seed(_ k: XrayPanels.Kept) {
        put(\.tasks, k.tasks); put(\.questions, k.questions); put(\.memory, k.memory); put(\.dchChapters, k.chapters); put(\.refs, k.refs); put(\.corpus, k.corpus)
        chapterAnchors = k.anchors
        // #2183: the kept rows (Kept's kinds) are Updating until a final answer
        pending.formUnion([XrayTab.tasks, .questions, .memory, .prompts, .refs].filter { has($0) && !heard.contains($0) })
        openStep(tasksIn: false)
    }

    /// #1976: what a new panel for this target draws first (XrayPanels.keep, on stop).
    /// #2259: whole lists only (a cut one is not kept: the next open would draw it as whole).
    var keptRows: XrayPanels.Kept {
        func whole<T>(_ t: XrayTab, _ v: T?) -> T? { cut.contains(t) ? nil : v }
        return XrayPanels.Kept(tasks: whole(.tasks, tasks), questions: whole(.questions, questions), memory: whole(.memory, memory),
                               chapters: whole(.prompts, dchChapters), refs: whole(.refs, refs), corpus: corpus, anchors: chapterAnchors)
    }

    /// #1475: this panel reads its chapters and refs from the target's follow (XrayFollows.attach): a Terminal-mode or
    /// remote pane, or a Transcript pane's refs with the Refs tab on, as readBoth's chapters read; nil from attach (gate
    /// closed, no room) keeps today's reads. A state already there (a session read before) shows on this frame.
    func attachFollow(_ dch: String) {
        guard follow == nil, fromDch() || XrayPanels.refsTab(), let panels,
              let f = panels.follows.attach(target, dch: dch) else { return }
        follow = f
        followSince = now()
        f.$state.sink { [weak self] s in self?.takeFollow(s) }.store(in: &followSinks)
        f.$failed.sink { [weak self] gone in if gone { self?.followFailed() } }.store(in: &followSinks)
    }

    /// #1475: the follow's state: dch's chapters (a dch-chapters pane) and refs (the Refs tab on). The first one ends
    /// the open when Tasks and Memory answered; before them it draws the cached rows at once (no "Reading").
    /// #2259: `ended`: the follow ended (XrayPoller tick): a partial block left with no whole list shows, cut (land).
    func takeFollow(_ s: XrayFollow.State?, ended: Bool = false) {
        guard let s, !stopped else { return }
        // #2259 (QA n1): an ended follow's replay is no newer answer: its lists keep their land time (staleLine)
        let landed = landedAt
        defer { if ended { landedAt = landed } }
        // #1972: changes only. #2183: a malformed snapshot (no chapters, no refs) says unavailable, as XrayPoller.take does
        // for the same nil (QA n1 of #2182); a fast first paint or a reset before its snapshot is not final (s.complete)
        // #2259: a partial state (s.complete false) never replaces a whole list (land). Prompts keeps dch's fast first
        // paint (supervisor ruling): with nothing whole on screen its rows show under "Updating…", never kept (cut); a
        // reset's empty state (0 rows) never replaces rows
        // #2525: every tab's partial rows show at once (land); an empty partial state never replaces shown ones (`empty`)
        if fromDch() {
            land(.prompts, failed: s.chapters == nil, final: s.complete, ended: ended, empty: s.chapters?.isEmpty != false) { put(\.dchChapters, s.chapters); chapterAnchors = s.anchors; put(\.corpus, s.corpus) }
        }
        if XrayPanels.refsTab() { land(.refs, failed: s.refs == nil, final: s.complete, ended: ended, empty: s.refs?.entries.isEmpty != false) { put(\.refs, s.refs) } }
        // #1475 c: the stream's Tasks and Memory replace the reads' (a reset keeps the rows until its blocks come)
        // #1972: the same rows as the open's reads publish nothing: the drawer does not redraw under the reader
        // #2183, #2259: a partial block (the fast first paint's, a command's stand-in, a block cut by a reset) never
        // replaces the rows: Reading… with none, Updating… over them
        // #2259 (QA INFO 1): an ended follow's replay never puts its older block over a newer held one-shot answer
        let held = ended ? awaitFollow : []
        // #2268: a block whose tasks_command failed (its warn) is a failed read, never over the rows (each new one counts)
        if let t = s.tasks, !held.contains(.tasks), let w = t.commandWarn {
            if t != followFailedTasks { followFailedTasks = t; awaitFollow.remove(.tasks); tasksFailed(Self.tasksTab(t), why: w, pastRetries: true) }
        } else if let t = s.tasks, !held.contains(.tasks) {
            if t.final { tasksAnswered() }
            land(.tasks, final: t.final, ended: ended, empty: Self.tasksTab(t) == nil) { put(\.tasks, Self.tasksTab(t)) }
        }
        if let m = s.memory, !held.contains(.memory) { land(.memory, final: m.final, ended: ended, empty: m.count == 0) { put(\.memory, m.count == 0 ? nil : m) } }
        if let sc = s.schedules, !held.contains(.schedules) { land(.schedules, final: !sc.partial, ended: ended, empty: Self.schedulesTab(sc) == nil) { put(\.schedules, Self.schedulesTab(sc)) } }   // #2014
        // #2035: the note only for an agent session (the snapshot's corpus), never a shell
        if follow?.schedulesRefused == true, let c = s.corpus?.corpus, c == "claude" || c == "codex" {
            put(\.schedulesNote, "needs dch \(DchCommand.versionString(XrayFollow.schedulesDch))")   // #2014: the host's older dch
        }
        guard !loaded else { return }
        if answered { finishOpen() } else if fallback == nil { loaded = true }   // the chip's list waits for its Tasks
    }

    /// #1475: the follow ended before any snapshot (an older host's exit 2, no such session, unreachable): today's reads.
    func followFailed() {
        followSinks = []
        follow = nil
        for t in awaitFollow { keepShown(t) }   // #2259: the block will not come; the one-shot's whole list settles
        awaitFollow = []
        guard !stopped else { return }
        cancel()
        answered = false
        readBoth()
    }

    /// #1475: no first snapshot within DchCommand.remoteTimeout of the attach (a hung ssh, a stalled dch), as today's
    /// chapters read is bounded by runBounded: that follow ends, leaves the LRU, and today's reads run (followFailed).
    func giveUpFollow() {
        if let follow { panels?.follows.drop(follow) }
        followFailed()
    }

    /// #1475: the panel leaves: the follow keeps running for the next open (the LRU ends it).
    func detachFollow() {
        followSinks = []
        if let follow { panels?.follows.detach(follow) }
        follow = nil
    }

    func takeMemory(_ mr: (status: Int32, out: Data)) { take(Self.parse(.memory, mr)) }
    /// #2091: Memory's parsed rows (its setter is this file's): take(_ p:) in XrayPoller.swift.
    func takeMemory(_ m: XrayMemory?) {
        put(\.memory, m)   // #1972: one publish at most (it was two for an empty list), none when unchanged
    }

    /// #2182: `t`'s source answered: failed (true) or with its rows or none (false); one redraw when that changes what a
    /// tab with no rows says. #2183: `final` false (dch's partial, a cut read): not heard, pending (Reading… with no rows,
    /// Updating… over them); a final answer or a failure ends pending. One redraw when that changes what the tab draws.
    /// #2259: a partial answer leaves what the last whole one said ("No …", unavailable): R1, never back to Reading….
    func mark(_ t: XrayTab, _ failed: Bool, final: Bool = true) {
        let was = (heard.contains(t), unavailable.contains(t), pending.contains(t))
        if failed || final {
            heard.insert(t)
            if failed { unavailable.insert(t) } else { unavailable.remove(t) }
            pending.remove(t)
        } else { pending.insert(t) }
        let after = (heard.contains(t), unavailable.contains(t), pending.contains(t))
        if has(t) ? was.2 != after.2 : was != after { objectWillChange.send() }
        readyTick()   // #2373
    }

    /// #2259 (operator 2026-12-01, R1-R3 shared with the phone): the one place an answer for `t` reaches its rows. A
    /// final answer swaps them in one step (`rows`, then mark); a partial one never touches them (a shown list stays
    /// under "Updating…", none says "Reading…": partial rows are never shown, alone or over a list); a failure with a
    /// list shown keeps it and drops "Updating…" (keepShown), with none it says unavailable as before. `ended`: the read
    /// is over (a one-shot answer, an ended follow): #2184's hold below.
    /// #2391: `fresh` (the local reader's answer, not kept, XrayParsed.fresh): ready at once, still in awaitFollow (an
    /// ended follow's older replay never lands over it, as over a held one; the follow's next block replaces it).
    /// #2525 (operator 2026-12-10, "do it for all consistently, show cached and updating dynamically"): a partial answer
    /// with rows shows them at once, cut ("Updating…", no count), on every tab whose screen holds no whole answer, its
    /// read ended or not (before, a running follow's partial block waited for the whole one: "Reading…"); `empty`, a
    /// partial answer with no rows (a reset's state, an open block), never replaces what is shown (no empty frame).
    func land(_ t: XrayTab, failed: Bool = false, final: Bool = true, ended: Bool = false, fresh: Bool = false, empty: Bool = false,
              _ rows: () -> Void) {
        if failed, has(t) { return keepShown(t) }
        if !failed, !final, whole(t) || empty { return mark(t, false, final: false) }
        rows()
        if failed || final || !has(t) { cut.remove(t) } else { cut.insert(t) }
        if !failed, final { landedAt[t] = now() }   // QA n1: the kept list's age once its source stops (staleLine)
        // #2184 (the phone's rule, supervisor 2026-12-01): a whole one-shot answer on a tab the running follow carries
        // swaps in but stays "Updating…" until the follow's own block lands, or the follow ends or fails
        let held = ended && final && !failed && followed(t)
        if held { awaitFollow.insert(t) } else if !ended { awaitFollow.remove(t) }
        // #2519: a held answer that is not fresh begins the tab's hold (the first such land); a fresh one shows: it ends
        if held, !fresh, holdFrom[t] == nil { holdFrom[t] = now() } else if held, fresh { holdEnded(t) }
        mark(t, failed, final: final && (!held || fresh))
    }

    /// #2519: `t`'s hold is over: "xray.hold", the wall time since it began (none began: nothing).
    func holdEnded(_ t: XrayTab) {
        guard let from = holdFrom.removeValue(forKey: t) else { return }
        Self.recordWall("xray.hold", now().timeIntervalSince(from))
    }

    /// #2184: a running follow carries `t`'s block (Tasks and Memory with --tasks, Schedules with --schedules).
    func followed(_ t: XrayTab) -> Bool {
        guard let f = follow, f.running else { return false }
        return t == .schedules ? f.withSchedules : (t == .tasks || t == .memory) && f.withTasks
    }

    /// #2259: `t` shows a whole answer: its rows (not cut), or with none its "No …" line.
    func whole(_ t: XrayTab) -> Bool { has(t) ? !cut.contains(t) : heard.contains(t) && !unavailable.contains(t) }

    /// #2259 (QA n1): `t`'s source is read no more while this panel is open: Prompts / Refs / Memory refused, Tasks failed or over
    /// the cap (#1407), Schedules once the follow (its only reader) ended. Questions has its own line (#2215).
    func stopped(_ t: XrayTab) -> Bool {
        switch t {
        case .prompts, .refs, .memory: refused.contains(t)
        case .tasks: tasksStopped
        case .schedules: follow?.running != true
        case .questions, .search: false
        }
    }

    /// #2259 (QA n1): the Tasks poll's stop, shared by the tick and stopped(.tasks): over the cap (#1407), or a failed
    /// read with dch's mtime unmoved (design 3.9). One stat of the dch path per call.
    var tasksStopped: Bool { tasksRefused || failed && dch.flatMap(mtime) == failedMtime }

    /// #2259 (QA n1): over kept rows whose source stopped (stopped(_:)): "Updated <age> ago", the age of the list's
    /// landing (landedAt, XrayTaskRow.age as questionsUpdated, moving with the ticker's minute), "Updated earlier" with
    /// none known (rows kept from the last panel). Nothing while the source still polls or with no rows ("unavailable").
    func staleLine(_ t: XrayTab) -> [String] {
        // #2268: Tasks past its 2/5/15 s retries with every read failing says its age too (as Questions, #2215); cut rows
        // never do (#2280: they say "Updating…")
        guard t == .schedules ? schedules != nil : has(t), !cut.contains(t),
              stopped(t) || t == .tasks && tasksFails > Self.questionsBackoff.count else { return [] }
        let a = landedAt[t].flatMap { XrayTaskRow.age($0, now: now())?.short }
        return [a.map { "Updated \($0) ago" } ?? "Updated earlier"]
    }

    /// #2259 (R3): a refresh of `t` that failed, timed out or whose follow ended: the list on screen stays, as the last
    /// whole list, and "Updating…" goes. Nothing for a tab with no rows (its Reading… or "No …" stays).
    func keepShown(_ t: XrayTab) {
        if has(t), !cut.contains(t), pending.remove(t) != nil { objectWillChange.send(); readyTick() }   // cut rows stay marked
    }

    /// #2182: a source this panel reads for `t` (a tab with none says unavailable once the open's reads answered, never
    /// loading for good): Prompts from dch's chapters, Refs behind their gate, Questions behind theirs, Schedules from a
    /// follow that carries `--schedules`.
    func sourced(_ t: XrayTab) -> Bool {
        switch t {
        case .tasks, .memory, .search: true
        case .prompts: fromDch()
        case .refs: XrayPanels.refsTab()
        case .questions: XrayPanels.questionsTab()
        case .schedules: follow?.withSchedules == true
        }
    }

    /// #1972: sets a published value only when it changed (@Published sends on every set, an equal one too).
    func put<T: Equatable>(_ k: ReferenceWritableKeyPath<XrayPanelModel, T>, _ v: T) {
        if self[keyPath: k] != v { self[keyPath: k] = v }
    }

    /// #1972 (QA f2): put() leaves a quiet ledger's rows unsent, so the ticker sends one change when the clock minute
    /// turns while Tasks or Memory shows: their ages ("5m", "3h") are drawn from now() and move with it.
    func agesTick() {
        let m = minute()
        if m != agesMinute { agesMinute = m; objectWillChange.send() }
    }

    /// #2229: on this ticker (no timer of its own): the bottom pane's clock minute while its PRs tab shows, so a PR status
    /// read goes stale on screen in an idle session. One publish per minute at most, whatever the number of drawers.
    func prsTick(_ pane: XrayBottomPane = .shared) { pane.prsTick(minute()) }

    /// #1972: after the shown list's ids went from `old` to `new`: the row to put back at the top and (#1979) the points
    /// past its top, armed in `settle` (nil: leave the scroll).
    func restoreTop(old: [String], new: [String]) -> XrayScrollAnchor.Top? {
        settle = nil
        let r = XrayScrollAnchor.restore(old: old, new: new, anchor: topRow.map { .init(id: $0, offset: topOffset) })
        if let r { (topRow, topOffset, settle) = (r.id, r.offset, r.offset > 0 ? r.offset : nil) }
        return r
    }

    /// #1979 (QA n3): a filter or chip change: the shown list starts at its top.
    func listChanged() {
        listGen &+= 1
        promptMemo = nil   // #2090: the filter or a Prompts chip changed what Prompts shows
        (topRow, topOffset, settle) = (nil, 0, nil)
    }

    /// #2231: the filter of the pane that draws a tab's list (the field binds it, its rows and note read it).
    subscript(filter pane: XrayPane) -> String {
        get { pane == .top ? filter : bottomFilter }
        set { if pane == .top { filter = newValue } else { bottomFilter = newValue } }
    }

    /// #2231: a list's filter generation: the top's (filter, chips, tab switch) or the bottom pane's (its filter only).
    func paneGen(_ t: XrayTab) -> Int { XrayPane(t) == .top ? listGen : bottomListGen }

    /// #2156: a pane took focus (the drawer view itself: XrayPanelView's drawerFocus).
    func noteFocus(_ pane: XrayPane) { focusPane = pane }

    /// #2156: where ⌘F (or "/") puts the keys: the pane that last had focus while it shows a filter (the bottom one only
    /// at Questions, unfolded: `below`), else the top.
    var findPane: XrayPane { focusPane == .bottom && below() == .questions ? .bottom : .top }

    /// #1979: the shown list went from `old` to `new`: its top after a filter or chip change, else the reader's row.
    func shownChanged(old: XrayScrollAnchor.Shown, new: XrayScrollAnchor.Shown) -> XrayScrollAnchor.Move? {
        if old.gen != new.gen { (topRow, topOffset, settle) = (nil, 0, nil); return .top }
        return restoreTop(old: old.ids, new: new.ids).map { .row($0) }
    }

    /// #1979: a row straddling the list's top edge, `offset` points past its top (XrayScrollRow).
    func scrolled(_ id: String, offset: CGFloat) {
        (topRow, topOffset) = (id, offset)
    }

    /// #1979: the scroll's y once the restored row landed flush at the top: the y to scroll on to (its offset added), once.
    func settled(_ y: CGFloat) -> CGFloat? {
        defer { settle = nil }
        return settle.map { y + $0 }
    }

    /// #1352: a tab chosen in the strip; Memory is read again then: at once, or (#1381, R1352-i1) when the read in
    /// flight ends. The 30 s Memory poll is the poller's (XrayPoller.swift).
    func select(_ t: XrayTab) {
        let sp = Perf.begin("xray.tab")   // #2077
        defer { Perf.end("xray.tab", sp) }
        tab = t
        unfoldTop()   // #2332: a tab of a folded strip unfolds it on that tab
        quiet.reset()   // #1636
        if XrayPanels.rememberTab() { Preferences.xrayLastTab = t }   // #1463: only the person's choice, never a jump
        // #1415: a Transcript pane reads its refs again on a switch to Refs: at once, or at the next tick after the read
        if t == .refs, loaded, !fromDch(), follow == nil {   // #1475: a follow keeps the refs live
            if reading == nil, let dch, let run { readChapters(dch, run) } else { lastRead = .distantPast }
        }
        guard t == .memory, loaded, follow?.carriesTasks != true else { return }   // #1475 c: the stream keeps it
        if reading != nil { pendingMemory = true } else { readMemory() }
    }

    /// Design 3.9 and QA R1349-i2: a Tasks tab only for exit 0, header schema 1 and at least one task.
    nonisolated static func tasksTab(_ r: (status: Int32, out: Data)) -> XrayTasks? {
        r.status == 0 ? tasksTab(XrayTasks.parse(r.out)) : nil
    }

    /// #1475 c: the same rule for a parse in hand (a follow's tasks block).
    nonisolated static func tasksTab(_ t: XrayTasks) -> XrayTasks? { t.schema == 1 && !t.tasks.isEmpty ? t : nil }

    /// #2145: the top strip's tabs. #2182 (operator 2026-11-29, "all tabs to be always visible ... never dynamic hiding"):
    /// every one, always; only what is fixed at open decides the set (Refs: the refsTab gate; Search: the searchTab gate
    /// the panel opened with, kept once a refusal made it unsearchable: searchGone), never a read, a follow block or a
    /// failure. A tab with no rows says so when shown (emptyLines).
    var tabs: [XrayTab] {
        XrayTab.allCases.filter { $0.top && ($0 != .refs || XrayPanels.refsTab()) && ($0 != .search || searchable || searchGone != nil) }
    }

    /// #2145: the tab has rows to show; #2182: the shown tab draws its list then, else its emptyLines.
    func has(_ tab: XrayTab) -> Bool {
        switch tab {
        case .prompts: dchChapters != nil
        case .refs: XrayPanels.refsTab() && refs?.entries.isEmpty == false
        case .search: searchable
        case .tasks: tasks != nil
        case .questions: questions != nil
        case .memory: memory != nil
        case .schedules: schedules != nil || schedulesNote != nil   // #2014: from the follow only
        }
    }

    /// #2145: the bottom pane's tab while it is unfolded, as an X-ray tab (Questions, Schedules); nil: none of the panel's
    /// shows there. A seam: rows put the tab they show.
    var below: () -> XrayTab? = { XrayBottomPane.shared.shown?.xray }
    /// #2332: the top half shows its tab (false: folded to its strip, its polls stop). Seams, as `below`.
    var above: () -> Bool = { XrayBottomPane.shared.topShown }   // #2457: a hidden top is not shown either
    var unfoldTop: () -> Void = { XrayBottomPane.shared.showTop() }
    /// #2392: the bottom pane is folded to its strip: the Questions poll goes on (its row's dot, questionsOpen). A seam.
    var bottomFolded: () -> Bool = { XrayBottomPane.shared.collapsed }
    /// #2332: a poll found the top folded; the first tick it is unfolded again reads at once.
    var topFolded = false

    /// Design 3.1: Prompts = rows listed.
    func count(_ tab: XrayTab) -> Int {
        switch tab {
        case .prompts: shownPrompts.count
        case .refs: refs?.entries.count ?? 0   // #1415: every ref, hidden kinds included (dch's rule)
        case .search: search?.hits.count ?? 0
        case .tasks: tasks?.open ?? 0
        case .questions: questions?.open ?? 0   // #1974: open questions, as Tasks counts open tasks
        case .memory: memory?.count ?? 0
        case .schedules: schedules?.shown(now: now()).count ?? 0   // #2014: pending rows; #2180: the rows the tab lists (a derived expired one is no count)
        }
    }
    /// #2392: the open questions a folded bottom's dot is drawn from (XrayFoldedRow); nil while unknown or not current:
    /// no Questions read, none answered yet, kept rows with no answer since (pending), unavailable, a failed last read
    /// (the rows kept from before it), or dch's stale or refreshing cached answer (questionsStaleSince).
    var questionsOpen: Int? {
        guard XrayPanels.questionsTab(), heard.contains(.questions), !pending.contains(.questions), !unavailable.contains(.questions),
              questionsFails == 0, questionsStaleSince == nil else { return nil }
        return questions?.open ?? 0
    }
    /// #2182: `tab` has no rows and its source has not answered yet (its title has no count, its list says "Reading…").
    /// #2183: a partial answer is not one (mark keeps it out of heard), so no "No …" while dch says rows may be missing.
    func loading(_ tab: XrayTab) -> Bool {
        !has(tab) && tab != .search && !heard.contains(tab) && !unavailable.contains(tab) && !(answered && !sourced(tab))
    }
    /// #2373: `t` shows what its source said is complete (the operator's 2026-11-29 rule): the drawer is drawn (loaded), the
    /// tab is not Reading…, and no row on it waits for a whole list (no "Updating…" over kept or partial rows, no cut
    /// rows). Rows or a "No …" or "… unavailable" line then are final.
    func ready(_ t: XrayTab) -> Bool { loaded && !loading(t) && !pending.contains(t) && !cut.contains(t) }

    /// #2373 (operator 2026-12-03, the 10 ms rule as the person sees it): the shown tabs (the top one unless folded or
    /// Search, whose reads are the person's query; the bottom pane's Questions or Schedules) are timed from the moment
    /// they show until ready(_:), wall time, as "xray.ready.<tab>" (once per show: a tab hidden before it is ready
    /// records nothing; shown again, it records again). Called where readiness or the shown tabs move: the open, a
    /// tab switch, mark, keepShown, loaded, answeredAll, and the ticker (the bottom pane's tab, which is not the panel's).
    func readyTick() {
        var shown: Set<XrayTab> = []
        if !stopped, isCurrent() {
            if tab != .search, above() { shown.insert(tab) }
            if let b = below() { shown.insert(b) }
        }
        readyFrom = readyFrom.filter { shown.contains($0.key) }
        readyDone.formIntersection(shown)
        for t in shown where !readyDone.contains(t) {
            let at = now(), from = readyFrom[t] ?? at
            guard ready(t) else { readyFrom[t] = from; continue }
            readyFrom[t] = nil
            readyDone.insert(t)
            Self.recordReady(t, at.timeIntervalSince(from))
        }
        fillTimed.formIntersection(readyFrom.keys)   // #2519: ready or hidden: its next waiting show times a read again
    }

    /// #2519: the first-fill seam. A poll's read of `t` serves the fill xray.ready.<t> waits on when `t` is shown and not
    /// ready (readyFrom, kept by readyTick) and no read of this show was timed yet: true once (it marks `t`), then false
    /// until `t` is ready or hidden and waits again. Repeat polls of a ready tab: false (their asks are not timed).
    func firstFill(_ t: XrayTab) -> Bool {
        guard readyFrom[t] != nil, !fillTimed.contains(t) else { return false }
        fillTimed.insert(t)
        return true
    }

    /// #2869: `t` is on screen and not ready (readyFrom): a poll's read of it goes before the other asks (XrayReads.shown);
    /// a repeat poll of a ready tab stays last.
    func waits(_ t: XrayTab) -> Bool { readyFrom[t] != nil }

    /// #2373: "xray.ready.<tab>" with `seconds` of wall time, to the perf diagnostics (perf.report: count, p50/p95/max).
    /// Written to the sink directly, not through PerfRecorder.recordOp: this is no main-thread time, so it never names
    /// the slowest op of a stalled main iteration (#2359). Nothing while diagnostics are off.
    nonisolated static func recordReady(_ t: XrayTab, _ seconds: TimeInterval, at: TimeInterval = Date().timeIntervalSince1970) {
        guard let sink = PerfRecorder.sink, seconds.isFinite else { return }
        let ns = UInt64(min(max(seconds, 0), 86_400) * 1e9)   // checked before UInt64(): finite, 0...1 day
        sink.append(PerfRecord(t: at, type: "op", ms: PerfRecord.ms(ns), op: readyOp(t)))
    }

    /// #2373: the op name, the tab's rawValue lowercased ("xray.ready.tasks").
    nonisolated static func readyOp(_ t: XrayTab) -> String { "xray.ready." + t.rawValue.lowercased() }

    /// #2183: `tab` has rows and a newer whole list is on its way (kept from the last panel, or dch said partial):
    /// "Updating…" over them. #2259: the rows are the last whole list (land), so the title counts them (R4).
    func updating(_ tab: XrayTab) -> Bool { has(tab) && pending.contains(tab) && (tab != .search || search != nil) }

    /// #2525 (supervisor review, "for all consistently"): `tab`'s count is not known yet, so its pill's slot draws the
    /// #2520 loader: Reading… (loading), or partial rows under "Updating…" (cut: their title has no count). A kept whole
    /// list under "Updating…" keeps its count (R4). Search has no count slot.
    func countLoading(_ tab: XrayTab) -> Bool { loading(tab) || has(tab) && cut.contains(tab) }   // Search: neither (loading excludes it; no answer lands on it)

    /// "Tasks 3" (open tasks), "Memory 2" (every row); #1355: "Search" before a search, "Search 50+" past dch's cap;
    /// #1415: "Refs \u{2265}3" while dch says its list is not complete.
    func title(_ tab: XrayTab) -> String {
        // #2182: no count before its source answered; #2259: Updating… counts the shown whole list, never cut rows
        loading(tab) || cut.contains(tab) && has(tab) ? tab.rawValue
            : tab == .schedules && schedules?.loopActive == true ? "\(tab.rawValue) \(count(tab)) \u{21BB}"   // #2014: the /loop marker
            : tab == .search && search == nil ? tab.rawValue
            : "\(tab.rawValue) \(tab == .refs && refs?.complete == false ? "\u{2265}" : "")\(count(tab))\(tab == .search && search?.more == true ? "+" : "")"
    }
    /// VoiceOver: "Tasks, 3 open"; #1974 "Questions, 2 open"; "Memory, 2".
    func spoken(_ tab: XrayTab) -> String {
        loading(tab) ? "\(tab.rawValue), loading" : cut.contains(tab) && has(tab) ? "\(tab.rawValue), updating"
            : updating(tab) ? "\(settledSpoken(tab)), updating" : settledSpoken(tab)
    }
    private func settledSpoken(_ tab: XrayTab) -> String {
        tab == .schedules ? "Schedules, \(count(tab)) pending" + (schedules?.loopActive == true ? ", loop active" : "")
            : tab == .tasks || tab == .questions ? "\(tab.rawValue), \(count(tab)) open" : title(tab).replacingOccurrences(of: " ", with: ", ")
    }

    /// Design 3.2: case-insensitive, over id, title, note, description (#2129) and label.
    static func matches(_ t: XrayTasks.Task, _ filter: String) -> Bool {
        let q = filter.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || [t.id, t.title, t.note ?? "", t.description ?? "", t.label].contains { $0.localizedCaseInsensitiveContains(q) }
    }

    /// The groups with the filter applied; an empty group goes, with or without a filter (#1381, as Memory's).
    var shownGroups: [XrayTasks.Group] { filtered(tasks?.groups ?? [], filter) }

    /// #1974: the Questions tab's groups (Open, Answered, Dropped) with the filter applied, as shownGroups.
    /// #2231: through the bottom pane's own filter (the pane that draws it).
    var shownQuestionGroups: [XrayTasks.Group] { filtered(questions?.questionGroups ?? [], self[filter: XrayPane(.questions)]) }

    private func filtered(_ groups: [XrayTasks.Group], _ filter: String) -> [XrayTasks.Group] {
        let q = filter.trimmingCharacters(in: .whitespaces)
        return groups.map { XrayTasks.Group(title: $0.title, tasks: $0.tasks.filter { Self.matches($0, q) }) }
            .filter { !$0.tasks.isEmpty }
    }

    /// #1815: shownGroups as the list draws it, one id per line ("g<i>" a header, "g<i>.<j>" its task). The view had a
    /// ForEach per group inside a LazyVStack, which flattens them: each group's ids were 0, 1, ... again, rows sharing an
    /// id went undrawn, and the operator saw an empty gap under "Pending" (op-1121-36).
    /// #1972: the ids are stable across polls ("h:" the group's title, "t:" the task's id; a repeat made unique), so a
    /// new task above keeps the reader's row (XrayAnchoredScroll).
    /// #2227 (operator): a lone group whose count is the tab's says nothing the tab does not (Self.headed).
    /// #2230: headed on the unfiltered groups, with one groups pass (filtered from it, as shownGroups).
    /// #2240: In progress, Pending and Done fold (XrayFold.groups).
    var taskLines: [XrayTaskLine] {
        let all = tasks?.groups ?? [], shown = filtered(all, filter)
        return Self.lines(shown, row: "t:", headed: Self.headed(all, tabCount: count(.tasks))) { self.foldShown(XrayFold(.tasks, $0), shown) }
    }

    /// #1974: the Questions list as drawn: "h:" a group's header, "q:" a question's id (unique), as taskLines.
    /// #2230: the #2227 rule over the Questions tab's count (open questions, the Open group's); #2232: Answered folds.
    var questionLines: [XrayTaskLine] {
        let all = questions?.questionGroups ?? [], shown = filtered(all, self[filter: XrayPane(.questions)])
        return Self.lines(shown, row: "q:", headed: Self.headed(all, tabCount: count(.questions))) { self.foldShown(XrayFold(.questions, $0), shown) }
    }

    /// #2232: the Questions group that folds (its header is the control).
    static let answered = "Answered"
    static let answeredFold = XrayFold(.questions, answered)

    func answeredShown(_ shown: [XrayTasks.Group]) -> Bool { foldShown(Self.answeredFold, shown) ?? true }
    func toggleAnswered() { toggleFold(Self.answeredFold) }

    /// #2240: `f` as the person left it this run, else its default (XrayFold.groups; a group that does not fold: open).
    func isOpen(_ f: XrayFold) -> Bool { foldOpen[f] ?? XrayFold.groups[f] ?? true }

    /// #2232: a folding group shows its rows while its list's filter matches inside it (`shown`: the filtered groups)
    /// unless a click closed it then; otherwise as the person left it (isOpen). nil: `f` does not fold.
    func foldShown(_ f: XrayFold, _ shown: [XrayTasks.Group]) -> Bool? {
        guard XrayFold.groups[f] != nil else { return nil }
        return foldMatching(f, shown) ? !foldFilterClosed.contains(f) : isOpen(f)
    }

    /// #2232: the list's filter is typed and leaves rows of `f` in `shown` (an emptied group is gone).
    private func foldMatching(_ f: XrayFold, _ shown: [XrayTasks.Group]) -> Bool {
        !self[filter: XrayPane(f.tab)].trimmingCharacters(in: .whitespaces).isEmpty && shown.contains { $0.title == f.title }
    }

    /// #2232: a folding header's click: flips what the person sees (a filter's opening only until it clears). No
    /// list generation moves: the reader's row is kept (XrayAnchoredScroll), as for a poll.
    func toggleFold(_ f: XrayFold) {
        guard XrayFold.groups[f] != nil else { return }
        let shown = f.tab == .questions ? shownQuestionGroups : shownGroups
        if foldMatching(f, shown) { foldFilterClosed.formSymmetricDifference([f]) } else { foldOpen[f] = !isOpen(f) }
    }

    /// #2232: a cleared (or blank) filter of `pane` forgets the clicks that closed what it had opened there.
    private func forgetFilterClosed(_ pane: XrayPane) {
        guard !foldFilterClosed.isEmpty, self[filter: pane].trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let kept = foldFilterClosed.filter { XrayPane($0.tab) != pane }
        if kept.count != foldFilterClosed.count { foldFilterClosed = kept }
    }

    /// #2227 (operator, "repetition ... just removed as it is in the tab"): a list's group headers are drawn unless the
    /// list has exactly one group and its count is the tab's count; with several groups each keeps its own count.
    static func headed(_ counts: [Int], tabCount: Int?) -> Bool {
        !(counts.count == 1 && counts.first == tabCount)
    }

    /// #2230 (QA INFO 1): decided on the unfiltered groups (`all`, an empty one skipped as the list skips it), so a
    /// header neither comes nor goes while a filter is typed.
    static func headed(_ all: [XrayTasks.Group], tabCount: Int?) -> Bool {
        headed(all.map(\.tasks.count).filter { $0 > 0 }, tabCount: tabCount)
    }

    /// `headed`: Self.headed over the unfiltered groups. `fold` (#2232): a group title's disclosure state (nil: a plain
    /// group): its header is the control, its rows are built only while open (#2240: a folded group builds none).
    /// #2240: a list without headers (the #2227 rule) draws every group open: no rows hide behind a missing header.
    private static func lines(_ groups: [XrayTasks.Group], row: String, headed: Bool,
                              fold: (String) -> Bool? = { _ in nil }) -> [XrayTaskLine] {
        let lines = groups.flatMap { g in
            let folds = headed ? fold(g.title) : nil, open = folds ?? true
            return (headed ? [XrayTaskLine(id: "h:" + g.title, header: "\(g.title) \(g.tasks.count)", task: nil,
                                           fold: folds, group: folds == nil ? nil : g.title)] : [])
                + (open ? g.tasks.map { t in XrayTaskLine(id: row + t.id, header: nil, task: t) } : [])
        }
        return zip(XrayScrollAnchor.unique(lines.map(\.id)), lines).map {
            XrayTaskLine(id: $0, header: $1.header, task: $1.task, fold: $1.fold, group: $1.group)
        }
    }

    /// #1972: each shown prompt under a stable id: its dch anchor (from the same read), else its block id.
    func promptLines(_ rows: [TranscriptOutline.Chapter]) -> [(id: String, c: TranscriptOutline.Chapter)] {
        let anchor = Dictionary(chapterAnchors.map { ($0.value, $0.key) }, uniquingKeysWith: min)   // as openChapterCard's
        return zip(XrayScrollAnchor.unique(rows.map { anchor[$0.ordinal].map { "a:" + $0 } ?? "c:\($0.id)" }), rows).map { (id: $0, c: $1) }
    }

    /// #1972: each shown ref under its text (unique).
    var refLines: [(id: String, e: XrayRefs.Entry)] {
        let rows = shownRefs
        return zip(XrayScrollAnchor.unique(rows.map { "r:" + $0.text }), rows).map { (id: $0, e: $1) }
    }

    /// #1972: the Memory list as drawn, one stable id per line: "h:" a group's header, "m:" a memory's id.
    /// #2227: no header over a lone group that holds the whole tab (Self.headed).
    var memoryLines: [(id: String, header: String?, item: XrayMemory.Item?)] {
        let groups = shownMemory
        let headed = Self.headed((memory?.groups ?? []).map(\.items.count).filter { $0 > 0 }, tabCount: count(.memory))   // #2230: unfiltered
        let lines = groups.flatMap { g in
            (headed ? [(id: "h:" + g.title, header: Optional("\(g.title) \(g.items.count)"), item: XrayMemory.Item?.none)] : [])
                + g.items.map { (id: "m:" + $0.id, header: String?.none, item: Optional($0)) }
        }
        return zip(XrayScrollAnchor.unique(lines.map(\.id)), lines).map { (id: $0, header: $1.header, item: $1.item) }
    }

    // #1948: the list columns' widths over ALL items (so they hold while the filter types), computed from the source
    // fields, once per change of the data (and per clock minute for the ages), never per body.
    private var taskColsMemo: (minute: Int, cols: XrayTaskCols)?
    private var questionColsMemo: (minute: Int, cols: XrayTaskCols)?
    /// #1974: counts the Questions width computations (as colsBuilt).
    private(set) var questionColsBuilt = 0
    private var memoryColsMemo: (minute: Int, session: String, age: String)?
    private var refCountMemo: (complete: Bool, widest: String)?
    /// Counts the width computations (tests read it: N bodies, one computation).
    private(set) var colsBuilt = (tasks: 0, refs: 0, memory: 0)

    private func minute() -> Int { Int(max(-1e12, min(now().timeIntervalSince1970 / 60, 1e12)).rounded(.down)) }

    var taskCols: XrayTaskCols {
        let m = minute()
        if let c = taskColsMemo, c.minute == m { return c.cols }
        colsBuilt.tasks += 1
        let cols = XrayTaskCols(tasks: (tasks?.groups ?? []).flatMap(\.tasks), now: now())
        taskColsMemo = (m, cols)
        return cols
    }

    /// #1974: the Questions list's widths, as taskCols (over every question, once per change and clock minute).
    var questionCols: XrayTaskCols {
        let m = minute()
        if let c = questionColsMemo, c.minute == m { return c.cols }
        questionColsBuilt += 1
        let cols = XrayTaskCols(tasks: questions?.tasks ?? [], now: now())
        questionColsMemo = (m, cols)
        return cols
    }

    var memoryCols: (session: String, age: String) {
        let m = minute()
        if let c = memoryColsMemo, c.minute == m { return (c.session, c.age) }
        colsBuilt.memory += 1
        let items = (memory?.groups ?? []).flatMap(\.items), at = now()
        let s = XrayCol.widest(items.map { $0.sessionWord.flatMap { $0.isEmpty ? nil : $0 } })
        let a = XrayCol.widest(items.map { XrayTaskRow.age($0.updated, now: at)?.short })
        memoryColsMemo = (m, s, a)
        return (s, a)
    }

    /// The widest count of every ref, with the "\u{2265}" an incomplete read puts before it.
    var refCountWidest: String {
        let complete = refs?.complete ?? true
        if let c = refCountMemo, c.complete == complete { return c.widest }
        colsBuilt.refs += 1
        let w = XrayCol.widest((refs?.ordered ?? []).map { (complete ? "" : "\u{2265}") + "\($0.count)" })
        refCountMemo = (complete, w)
        return w
    }

    /// A command list's title (#2227: no "Tasks \u{00B7}", the tab says it); nil otherwise.
    var listTitle: XrayListTitle? {
        guard tasks?.source == "command", let t = tasks?.sessionTitle else { return nil }
        return XrayListTitle(t)
    }

    /// #2227 (operator): while a filter is typed, the quiet "<shown> of <total>" line under a list; none otherwise.
    /// #2231: the filter of the pane that draws the list (`pane`: Tasks and Memory the top's; #2230 Questions the bottom's).
    func filterNote(shown: Int, total: Int, pane: XrayPane = .top) -> [String] {
        let filter = self[filter: pane]
        return filter.trimmingCharacters(in: .whitespaces).isEmpty ? [] : ["\(shown) of \(total)"]
    }
    /// #2230: the Questions list's: the question lines drawn (`lines`: questionLines) of every question listed, through
    /// the bottom pane's filter.
    func questionFilterNote(_ lines: [XrayTaskLine]) -> [String] {
        filterNote(shown: lines.count(where: { $0.task != nil }), total: questions?.tasks.count ?? 0, pane: XrayPane(.questions))
    }
    /// The Tasks list's: the task lines drawn (`lines`: taskLines, read once by the view) of every task listed.
    func taskFilterNote(_ lines: [XrayTaskLine]) -> [String] {
        filterNote(shown: lines.reduce(0) { $0 + ($1.task == nil ? 0 : 1) }, total: (tasks?.groups ?? []).reduce(0) { $0 + $1.tasks.count })
    }
    /// The Memory list's: the memory lines drawn (`lines`: memoryLines) of the tab's count (every row).
    func memoryFilterNote(_ lines: [(id: String, header: String?, item: XrayMemory.Item?)]) -> [String] {
        filterNote(shown: lines.reduce(0) { $0 + ($1.item == nil ? 0 : 1) }, total: count(.memory))
    }

    /// #1566 (design 3.9, 5.5): the header's second line: dch's corpus label, then a shell's "counts in the last N
    /// rows" while dch read only part of its ring (why "range"); nil when dch's view shows none.
    var corpusLine: String? {
        let parts = [corpus?.label, corpus?.rangeNote].compactMap { $0 }
        return parts.isEmpty ? nil : OutsideText.shown(parts.joined(separator: XrayChapters.Corpus.dot), max: 240)
    }

    /// #2405: "N not shown" (dch dropped rows): a neutral note, drawn with the info glyph (footerBar's `info`), not in `footer`.
    var droppedNote: [String] { (tasks?.droppedCount ?? 0) > 0 ? ["\(tasks?.droppedCount ?? 0) not shown"] : [] }

    /// The faint footer: the warnings, "partial".
    var footer: [String] {
        guard let tasks else { return [] }
        var out = staleLine(.tasks) + [tasks.headerWarn, tasks.doneWarn].compactMap { $0 }.filter { !$0.isEmpty }
        if tasks.partial { out.append("partial") }
        if unreachable { out.append("host unreachable") }   // #1368, design 3.5: exit 4/7 kept the rows
        if let g = searchGone { out.append(g) }   // R1355-i1
        return out
    }

    /// #1353 (R1381-i1): the Memory tab's footer: "host unreachable" when the last read did not reach the host; #1389:
    /// Prompts' too.
    var memoryFooter: [String] { unreachable ? ["host unreachable"] : [] }

    /// #2182: what tab `t` draws while it has no rows (has(_:) false): "Reading…" until the open's reads answered (no "No …"
    /// before the data), then "… unavailable" after a failed or refused read (Search: dch answered exit 1 or 6, then
    /// R1355-i1's why), else its "No …" line.
    func emptyLines(_ t: XrayTab) -> [String] {
        if t == .search { return ["Search unavailable"] + (searchGone.map { [$0] } ?? []) }   // has(.search) is searchable
        if loading(t) { return [Self.reading] }   // "No …" only after an answer with none
        // #2215: a kept "No questions" says how old it is, as kept rows do (questionsUpdated)
        return heard.contains(t) && !unavailable.contains(t) ? [Self.noRows[t] ?? ""] + (t == .questions ? questionsUpdated : [])
            : ["\(t.rawValue) unavailable"] + (t == .tasks ? tasksWhy.map { [$0] } ?? [] : [])   // #2268: dch's warn, one line
    }
    static let reading = "Reading\u{2026}"
    static let updatingText = "Updating\u{2026}"
    static let noRows: [XrayTab: String] = [
        .tasks: "No tasks for this session", .memory: "No memory for this session", .prompts: "No prompts for this session",
        .refs: "No refs for this session", .questions: "No questions in this session.", .schedules: "No schedules in this session.",
    ]

    /// R1355-i1: the footer of the tabs the strip lands on: memoryFooter, then why Search went.
    var goneFooter: [String] { memoryFooter + (searchGone.map { [$0] } ?? []) }

    /// #2210 (dch #789): the Questions list's footer: "Updated 5m ago" (the rows' age, XrayTaskRow.age, moving with the
    /// ticker's minute) while they are dch's cached answer, then goneFooter.
    var questionsFooter: [String] { questionsUpdated + goneFooter }
    /// #2215: that "Updated <age> ago" line alone (none while the answer is fresh); also under a kept "No questions".
    var questionsUpdated: [String] {
        guard let s = questionsStaleSince else { return [] }
        let a = s == .distantPast ? nil : XrayTaskRow.age(s, now: now())?.short
        return [a.map { "Updated \($0) ago" } ?? "Updated earlier"]
    }

    /// Esc: clears the filter, then closes. #2156: the pane's own filter (an Esc in the bottom pane leaves the top's).
    /// #2156 (QA #1486 n1): an Esc in the bottom pane while the answer editor is open cancels the answer first (the
    /// editor has no Esc of its own), never closing the drawer under it. #2236: only when the editor has the keys or the
    /// filter is empty (Esc would close); with text typed in the filter Esc clears the filter and keeps the answer.
    func escape(_ pane: XrayPane = .top) {
        if pane == .bottom, answerQuestion != nil, answerFocused || self[filter: pane].isEmpty { cancelAnswer(); return }
        if self[filter: pane].isEmpty { close() } else { self[filter: pane] = "" }
    }

    /// Command-F, or "/" outside every field (the filters and the answer editor), puts the keys in a filter: #2156 the
    /// one of findPane.
    func key(_ chars: String, command: Bool) -> Bool {
        guard command ? chars.lowercased() == "f" : chars == "/" && !filterFocused && !bottomFilterFocused && !answerFocused
        else { return false }
        if findPane == .bottom { bottomFilterFocused = true } else { filterFocused = true }
        return true
    }

    /// The task card.
    func openCard(_ t: XrayTasks.Task) {
        card = t
        presentCard(t)
    }

    /// #1472: Read the prompt with no transcript, for a prompt dch's chapters read does not hold (not read, newer, gone).
    static let notReadNote = "The prompt is not among the prompts read."

    /// Return or a click on a task row: its card (#1471: no transcript jump).
    func activate(_ t: XrayTasks.Task) { openCard(t) }

    /// Return or a click on a memory row: its card.
    func openMemoryCard(_ m: XrayMemory.Item, note: String? = nil) {
        memoryCard = m
        let read: (() -> Void)? = XrayMemoryCard.canRead(m) ? { [weak self] in self?.readPrompt(m) } : nil
        present(AnyView(XrayMemoryCard(item: m, now: now(), note: note, readPrompt: read, match: filter)), XrayMemoryCard.size)
    }

    /// The card's "Read the prompt" (#1472, #1471: every pane): the prompt's chapter card; a prompt not among the
    /// chapters read: the memory card again with the note, never nothing.
    func readPrompt(_ m: XrayMemory.Item) {
        guard XrayMemoryCard.canRead(m) else { return }
        let i = m.chapter.flatMap { chapterAnchors[$0] }
        guard let c = dchChapters?.last(where: { $0.ordinal == i }) else { return openMemoryCard(m, note: Self.notReadNote) }
        openChapterCard(c, fromCard: true)
    }

    // MARK: #1354 Prompts

    /// The pane's chapters: dch's (#1389, #1471); a new poll or page redraws the panel.
    var chapters: [TranscriptOutline.Chapter] { dchChapters ?? [] }

    /// dch xv_vis1 (xview.c:2283-2297): the filter (title), then auto rows unless shown, then peer rows when hidden;
    /// newest first. `auto` / `peer`: true shows those rows whatever the toggles say (the footer's counts).
    func shown(_ tab: XrayTab, auto: Bool? = nil, peer: Bool? = nil) -> [TranscriptOutline.Chapter] {
        let (all, keepPeer) = (auto ?? self.showAuto, peer ?? !self.hidePeer)
        let q = filter.trimmingCharacters(in: .whitespaces)
        return chapters.reversed().filter { c in
            (q.isEmpty || c.title.localizedCaseInsensitiveContains(q))
                && (all || !c.auto) && (keepPeer || c.from != .peer)
        }
    }
    var shownPrompts: [TranscriptOutline.Chapter] { prompts.rows }

    /// The automatic rows and the other sessions' messages on `tab` (filter applied, shown or not): the footer's counts.
    func hidden(_ tab: XrayTab) -> (auto: Int, peer: Int) { prompts.hidden }

    /// #2090: the Prompts list as drawn, computed once per change of what it reads (as taskColsMemo): the shown rows,
    /// their stable ids, the ordinal column's width and the footer's counts. Cleared by a new chapters read or anchors,
    /// the filter and the chips (listChanged), never by a tab switch.
    struct PromptMemo {
        let rows: [TranscriptOutline.Chapter]
        let lines: [(id: String, c: TranscriptOutline.Chapter)]
        let ids: [String]
        let ordinalWidest: String
        let hidden: (auto: Int, peer: Int)
    }
    private var promptMemo: PromptMemo?
    /// #2090: counts the Prompts computations (tests read it: N bodies or tab switches, one computation).
    private(set) var promptsBuilt = 0

    var prompts: PromptMemo {
        if let m = promptMemo { return m }
        promptsBuilt += 1
        let rows = shown(.prompts), lines = promptLines(rows), all = shown(.prompts, auto: true, peer: true)
        let m = PromptMemo(rows: rows, lines: lines, ids: lines.map(\.id), ordinalWidest: XrayCol.widest(rows.map { "\($0.ordinal)" }),
                           hidden: (all.filter(\.auto).count, all.filter { $0.from == .peer }.count))
        promptMemo = m
        return m
    }

    /// #2090: the tabs whose lists the drawer keeps built: the shown one, then every visited tab still there with a
    /// scroll anchor (Search and Schedules have none, so they are built when shown, each starting at its top as before).
    var keptTabs: [XrayTab] {
        let have = tabs
        return XrayTab.allCases.filter {
            $0 == tab || (visitedTabs.contains($0) && have.contains($0) && $0 != .search && $0 != .schedules)
        }
    }

    /// #1950: the filter bar's chips (dch xview.c:3563-3575's toggles): "Automatic" and "Agent messages", each with the
    /// number of such rows on the tab (filter applied, shown or hidden); none when the tab has no such row.
    func promptFooter(_ tab: XrayTab) -> [XrayFilterChip] {
        let n = hidden(tab)
        var out: [XrayFilterChip] = []
        if n.auto > 0 {
            out.append(XrayFilterChip(label: "Automatic", count: n.auto, shown: showAuto) { [weak self] in self?.showAuto.toggle() })
        }
        if n.peer > 0 {
            out.append(XrayFilterChip(label: "Agent messages", count: n.peer, shown: !hidePeer) { [weak self] in self?.hidePeer.toggle() })
        }
        return out
    }

    /// Return or a click on a Prompts or Responses row: the chapter's card (#1472; #1471: every pane).
    func activate(_ c: TranscriptOutline.Chapter) { openChapterCard(c) }

    /// #1472: the prompt and its response through the window's presenter, as the memory card. #1472 b: it opens with
    /// what dch's chapters gave and runs one --chapter read for the chapter's anchor (none known, or one that is not
    /// dch's shape: no read); the card's close, or the next card, cancels that read (the product runner SIGTERMs dch).
    /// #1944: `fromCard` (a ref card's arrow or turn, Read the prompt): pushed over that card, whose read goes on until it
    /// leaves the stack (its own `closed`).
    func openChapterCard(_ c: TranscriptOutline.Chapter, fromCard: Bool = false) {
        chapterCard = c
        if !fromCard { chapterRead?.cancel() }
        let read = XrayChapterRead()
        chapterRead = read
        if let anchor = chapterAnchors.filter({ $0.value == c.ordinal }).keys.min(), DchCtl.anchorOK(anchor),
           !anchor.hasPrefix("-"), let dch, let run {
            let a = target.chapterArgs(anchor, dch: XrayPanels.hostVersion), env = target.env
            read.reading = Task { [weak read] in
                let r = await run(dch, a, env)
                guard !Task.isCancelled, let read else { return }   // cancelled: the SIGTERMed answer is not news
                read.take(r)
            }
        }
        (fromCard ? pushRef ?? presentRef : presentRef)(AnyView(chapterCardView(c, read: read)),
                   XrayChapterCard.size) { [weak read] in read?.cancel() }
    }

    /// The chapter card as openChapterCard presents it. #2527: with the "Answered together with #<n>" link when the
    /// holding prompt is among the chapters read.
    func chapterCardView(_ c: TranscriptOutline.Chapter, read: XrayChapterRead) -> XrayChapterCard {
        XrayChapterCard(chapter: c, read: read, refs: refs?.entries ?? [], link: { [weak self] in self?.openLink($0) ?? .discarded },
                        match: filter, answer: answerChapter(c) == nil ? nil : { [weak self] in self?.openHolder(c) })
    }

    /// #2527: the chapter holding a folded-in prompt's shared response (its `answeredWith`), among the chapters read;
    /// nil for a chapter that answers for itself or whose holder is not read.
    func answerChapter(_ c: TranscriptOutline.Chapter) -> TranscriptOutline.Chapter? {
        guard let n = c.answeredWith else { return nil }
        return dchChapters?.last { $0.ordinal == n }
    }

    /// #2527: the card's "Answered together with #<n>": that prompt's card, the way its row opens it (activate),
    /// pushed over this card (#1944) so Back returns here.
    func openHolder(_ c: TranscriptOutline.Chapter) {
        guard let h = answerChapter(c) else { return }
        openChapterCard(h, fromCard: true)
    }

    /// #1472: a link in the chapter card (XrayRefLink.open's rule): a ref of this panel's read opens
    /// its ref card; http, https and mailto: go to the system; anything else is dropped.
    func openLink(_ url: URL) -> XrayRefLink.Outcome {
        let outcome = XrayRefLink.open(url, refs: refs) { [weak self] in self?.openRef($0, fromCard: true) }   // #1944: over the chapter card
        guard outcome == .system, target.dir == nil else { return outcome }
        openSessionLink(url)   // #3280
        return .handled
    }

    /// #1472: dch's `anchor` -> `i` for each chapter, by XrayChapters.parse's rules (schema 1, the newest maxRows, `i`
    /// else the place in the list); empty for anything else.
    nonisolated static func anchors(_ data: Data) -> [String: Int] {
        guard data.count <= XrayChapters.maxBytes, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return anchors(o)
    }

    /// #1475: the same of an object in hand (a follow's state, XrayFollow.swift).
    nonisolated static func anchors(_ o: [String: Any]) -> [String: Int] {   // #1631: a follow's build runs off main
        guard o["schema"] as? Int == 1, let list = o["chapters"] as? [Any] else { return [:] }
        var out: [String: Int] = [:]
        for (k, c) in list.suffix(XrayChapters.maxRows).compactMap({ $0 as? [String: Any] }).enumerated() {
            guard let a = c["anchor"] as? String else { continue }
            out[a] = (c["i"] as? Int).flatMap { (1...Int(Int32.max)).contains($0) ? $0 : nil } ?? k + 1
        }
        return out
    }

    // MARK: #1352 Memory

    /// Design 3.2: case-insensitive, over id, title, note, kind, path and body.
    static func matches(_ m: XrayMemory.Item, _ filter: String) -> Bool {
        let q = filter.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || [m.id, m.title, m.note ?? "", m.kindWord ?? "", m.path, m.body ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(q) }
    }

    /// The memory groups with the filter applied; an emptied group goes.
    var shownMemory: [XrayMemory.Group] {
        guard let memory else { return [] }
        return memory.groups.map { XrayMemory.Group(title: $0.title, items: $0.items.filter { Self.matches($0, filter) }) }
            .filter { !$0.items.isEmpty }
    }

    // MARK: #1415 Refs

    /// Case-insensitive, over the ref's text and its title.
    static func matches(_ e: XrayRefs.Entry, _ filter: String) -> Bool {
        let q = filter.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || e.text.localizedCaseInsensitiveContains(q) || e.title.localizedCaseInsensitiveContains(q)
    }

    /// The rows in dch's order with the filter applied; issues, pulls and tickets unless "Show all kinds".
    var shownRefs: [XrayRefs.Entry] {
        (refs?.ordered ?? []).filter { Self.matches($0, filter) && (showAllRefs || XrayRefs.byDefault($0)) }
    }

    /// #1955: the filter bar's chip (dch `a`): "Files, commits and links" with the number of such refs (filter applied,
    /// shown or hidden); none without such a row.
    var refsChips: [XrayFilterChip] {
        let n = (refs?.entries ?? []).filter { Self.matches($0, filter) && !XrayRefs.byDefault($0) }.count
        guard n > 0 else { return [] }
        return [XrayFilterChip(label: "Files, commits and links", count: n, shown: showAllRefs) { [weak self] in self?.showAllRefs.toggle() }]
    }

    /// R1415-i1 (b): a filter that leaves no row says so (a list of hidden kinds alone has the toggle's line instead).
    var refsEmpty: String? {
        shownRefs.isEmpty && !filter.trimmingCharacters(in: .whitespaces).isEmpty ? "No refs match" : nil
    }

    /// #1417: Return or a click on a Refs row: its card at once (header from the row), then the --ref read fills it. The
    /// card's close, however it goes (presenter closed, Esc, Search), cancels that read (XrayPanels.closeRef).
    /// #1944: `fromCard` (a chapter card's link): pushed; the one --ref read is this card's now, so its close puts back
    /// the ref card state it replaced, for a ref card under it.
    func openRef(_ e: XrayRefs.Entry, fromCard: Bool = false) {
        // shortcut: a ref card under this one whose read had not landed comes back as it was (its read was cancelled);
        // re-read on Back if that shows up as stuck cards.
        let before = fromCard ? (refCard, refContext, refNote) : nil
        refCard = e
        (refContext, refNote) = (nil, nil)
        let panels = panels
        // #1489: dch keys a term by its bare text; --ref wants it in backticks (a text holding one is no ref).
        let sent = e.shape == .term ? (e.text.contains("`") ? "" : "`" + e.text + "`") : e.text
        if panels?.runRef(sent, shown: e.text, staged: true, for: self) != true {   // refused: nothing runs; #1824: light first
            refNote = panels?.refTooLong(sent, for: self) == true ? Self.refTooLong : Self.refNotARef
        }
        let read = panels?.refReading
        (fromCard ? pushRef ?? presentRef : presentRef)(AnyView(XrayRefPopover(panel: self, entry: e, complete: refs?.complete ?? true)),
                                                       XrayRefPopover.size) { [weak panels, weak self] in
            panels?.closeRef(started: read)
            if let before, let self { (self.refCard, self.refContext, self.refNote) = before }
        }
    }

    /// "N more refs not indexed" (dch's dropped_keys), then "host unreachable" and why Search went.
    var refsFooter: [String] { staleLine(.refs) + goneFooter }   // #2259 (QA n1)
    /// #2406: the neutral "N more refs not indexed", drawn as an info item (footerBar's `info:`).
    var refsInfo: [String] { (refs?.droppedKeys ?? 0) > 0 ? ["\(refs?.droppedKeys ?? 0) more refs not indexed"] : [] }
}

/// #1354: one Prompts row as drawn and spoken (design 3.2, 3.7, 3.8): the number, dch's mark (xview.c:2404 xv_mark: a
/// robot and the sender for another session's message, an inbox and the name for a subagent's hand-back, a bell for
/// another automatic prompt), the title (faint for an automatic row). #1815: the answer is the card's (no Responses tab).
struct XrayPromptRow: Equatable {
    let ordinal: String
    let mark: String?
    /// #1546: a peer's message: the view draws RobotGlyph before `mark` (the sender; "" when it has none), not an emoji.
    let robot: Bool
    let title: String
    let faint: Bool
    let spoken: String

    static func mark(_ c: TranscriptOutline.Chapter) -> String? {
        let sender = OutsideText.shown(c.peer ?? "", max: 40)
        if isRobot(c) { return sender }
        let symbol: String? = c.peer == nil ? (c.auto && c.kind != .compaction ? "\u{1F514}" : nil) : "\u{1F4E5}"
        guard let symbol else { return nil }
        return sender.isEmpty ? symbol : symbol + " " + sender
    }
    static func isRobot(_ c: TranscriptOutline.Chapter) -> Bool { c.peer != nil && !c.auto }

    init(_ c: TranscriptOutline.Chapter) {
        ordinal = "\(c.ordinal)"
        mark = Self.mark(c)
        robot = Self.isRobot(c)
        title = OutsideText.shown(c.title, max: TranscriptOutline.titleCap)
        faint = c.auto
        let sender = OutsideText.shown(c.peer ?? "", max: 40), who: String
        switch c.from {
        case .own: who = "Prompt \(c.ordinal)"
        case .auto where c.peer != nil: who = "Hand-back" + (sender.isEmpty ? "" : " from " + sender) + ", prompt \(c.ordinal)"
        case .auto: who = "Automatic prompt \(c.ordinal)"
        case .peer: who = "Message from " + (sender.isEmpty ? "another session" : sender) + ", prompt \(c.ordinal)"
        }
        spoken = who + ", " + title
    }
}

/// One memory row as drawn and spoken (design 3.2, 3.8): title; kind and note (an instruction file: its path) faint;
/// at the right "wrote"/"loaded" and the age.
struct XrayMemoryRow: Equatable {
    let title: String
    let detail: String
    let session: String?
    let age: String?
    let spoken: String

    /// Relative to the cwd (which wins when both hold), else ~ for the home dir; then the outside-text rule (160).
    static func shortPath(_ p: String, home: String, cwd: String?) -> String {
        var s = p
        if let cwd, !cwd.isEmpty, cwd != "/", p.hasPrefix(cwd + "/") { s = String(p.dropFirst(cwd.count + 1)) }
        else if !home.isEmpty, home != "/", p.hasPrefix(home + "/") { s = "~" + p.dropFirst(home.count) }
        return OutsideText.shown(s, max: 160)
    }

    init(_ m: XrayMemory.Item, now: Date, home: String, cwd: String?) {
        title = m.title
        let note = m.kind == .instructions ? Self.shortPath(m.path, home: home, cwd: cwd) : m.note
        detail = [m.kindWord, note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
        session = m.sessionWord.flatMap { $0.isEmpty ? nil : $0 }
        let a = XrayTaskRow.age(m.updated, now: now)
        age = a?.short
        spoken = ([title, m.kindWord, note, session, a?.spoken].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: ", ")
    }
}

/// One task row as drawn and spoken (design 3.2, 3.8).
struct XrayTaskRow: Equatable {
    let mark: String
    let id: String
    let title: String
    let label: String?
    let blocked: String?
    let age: String?
    let spoken: String

    static func statusName(_ s: XrayTasks.Status) -> String {
        switch s {
        case .active: "In progress"
        case .pending: "Pending"
        case .done: "Done"
        case .dropped: "Dropped"
        }
    }

    static func mark(_ s: XrayTasks.Status) -> String {
        switch s {
        case .active: "circle.dotted"
        case .pending: "circle"
        case .done: "checkmark.circle"
        case .dropped: "xmark.circle"
        }
    }

    /// The words that say no more than the status (dch shows a label only when it says more: a ledger's PARKED).
    static let statusWords: Set<String> = ["", "active", "in_progress", "pending", "done", "completed", "dropped", "deleted"]

    static func label(_ t: XrayTasks.Task) -> String? { statusWords.contains(t.label.lowercased()) ? nil : t.label }

    /// "5m", "3h", "2d" and "5 minutes ago"; from `updated`, else `created`.
    static func age(_ d: Date?, now: Date) -> (short: String, spoken: String)? {
        guard let d else { return nil }
        let s = max(0, min(now.timeIntervalSince(d), 1e10))   // bounded before Int: a far date from outside stays in range
        let m = Int(s / 60), h = m / 60, days = h / 24
        func say(_ n: Int, _ unit: String) -> String { "\(n) \(unit)\(n == 1 ? "" : "s") ago" }
        if h == 0 { return ("\(max(1, m))m", say(max(1, m), "minute")) }
        if days == 0 { return ("\(h)h", say(h, "hour")) }
        return ("\(days)d", say(days, "day"))
    }

    init(_ t: XrayTasks.Task, now: Date) {
        mark = Self.mark(t.status)
        id = t.id
        title = t.status == .active ? (t.active.flatMap { $0.isEmpty ? nil : $0 } ?? t.title) : t.title
        label = Self.label(t)
        blocked = t.blockedBy.isEmpty ? nil : "Blocked by \(t.blockedBy.joined(separator: ", "))"   // #1956: the tooltip; the row shows a link mark
        let a = Self.age(t.updated ?? t.created, now: now)
        age = a?.short
        spoken = (["\(Self.statusName(t.status)) task \(t.id)", title, label, t.blockedBy.isEmpty ? nil : "blocked by \(t.blockedBy.joined(separator: ", "))", a?.spoken].compactMap { $0 })
            .joined(separator: ", ")
    }
}

// MARK: - Views

/// #1473: the drawer's width, one for every pane and window, remembered per Mac (Preferences.xrayDrawerWidth) in points at
/// UI scale 1.0 and drawn times the scale. Dragging the drawer's leading edge resizes it; a double-click there resets it.
/// #2486: one per band (`band`): two drawers on different sides each keep their own (XrayBandSites.widthBand picks the
/// one a drawer takes); the top band's is the stored width from before, the bottom's reads it until set
/// (Preferences.xrayBandWidth).
@MainActor
final class XrayDrawerWidth: ObservableObject {
    static let shared = XrayDrawerWidth(bottom: bottomBand)
    /// #2486: the bottom band's (the PRs drawer's, while the bands are apart).
    static let bottomBand = XrayDrawerWidth(.bottom)
    static func of(_ band: XrayBand) -> XrayDrawerWidth { band == .top ? shared : bottomBand }
    let band: XrayBand
    /// #2486 (QA F1): a top band's bottom (shared: bottomBand; nil: none), which follows this width while its key is unset.
    private let bottom: XrayDrawerWidth?
    /// The default fits every tab's name at UI scale 0.7 to 1.0 (XrayDrawerWidthTests measures the strip); the narrowest
    /// usable width; the largest share of the space offered.
    static let standard: CGFloat = 480, minimum: CGFloat = 300, share: CGFloat = 0.6
    @Published private(set) var points: CGFloat

    init(_ band: XrayBand = .top, bottom: XrayDrawerWidth? = nil) {
        (self.band, self.bottom) = (band, bottom)
        points = EngineSettings.current.xrayBandWidth(band).map { CGFloat($0) } ?? Self.standard
    }
    /// The drawn width when the drag began; nil between drags.
    @Published private var start: CGFloat?   // published: ended() clears it, and a docked terminal reads `settled` (#2055)
    var dragging: Bool { start != nil }
    /// #2055: the stored points as they were when the drag began (the stored points between drags): what a docked drawer's
    /// terminal makes room for, so it resizes once, at the drag's end, never per tick.
    var settled: CGFloat { start.map { $0 / ThemeRuntime.scale } ?? points }

    /// The drawn width: the stored points times the scale, at most `share` of `offered` but not under the minimum, and
    /// never past `offered` (R1351-n1: the overlay is offered the pane's width, or the pane area's in splits).
    static func width(stored: CGFloat, offered: CGFloat, scale: CGFloat = ThemeRuntime.scale) -> CGFloat {
        max(0, min(offered, max(minimum * scale, min(stored * scale, offered * share))))
    }

    /// The leading edge moved `dx` points since the drag began (left is negative: wider). Stored as drawn, clamped.
    func dragged(by dx: CGFloat, offered: CGFloat, scale: CGFloat = ThemeRuntime.scale) {
        let from = start ?? Self.width(stored: points, offered: offered, scale: scale)
        start = from
        points = Self.width(stored: (from - dx) / scale, offered: offered, scale: scale) / scale
    }

    /// The drag is over: the width is written once (while dragging only the in-memory value moves).
    func ended() {
        start = nil
        store(Double(points))
    }

    func reset() {
        start = nil
        points = Self.standard
        store(nil)
    }

    /// #2486: this band's width written (nil: the top's key removed; the bottom's set to the standard, so it never falls
    /// back to the top's). QA F1: a top write while its bottom's key is unset moves the bottom too: together (one drawer,
    /// the top's width), its points follow (it reads the top's key on the next launch); apart, the bottom is pinned to
    /// the width it shows (its points), so the PRs drawer keeps it now and on the next launch.
    private func store(_ v: Double?) {
        if let bottom, !EngineSettings.current.xrayBandWidthSet(.bottom) {
            if XrayBottomPane.shared.apart { Preferences.setXrayBandWidth(.bottom, Double(bottom.points)) }
            else { bottom.points = points }
        }
        Preferences.setXrayBandWidth(band, v ?? (band == .top ? nil : Double(Self.standard)))
    }
}

/// #2066: the drawer's bottom pane tabs (#2051-#2053 fill their bodies). The raw value is the drawn name and the stored one.
/// #2145 (operator 2026-11-29, "prs, questions, schedules, agents, shells"): in that order; Questions and Schedules are the
/// panel's own lists (XrayTab), moved down from the top strip.
enum XrayBottomTab: String, CaseIterable {
    case prs = "PRs", questions = "Questions", schedules = "Schedules", agents = "Agents", shells = "Shells"

    /// #2145: the panel's tab drawn here; nil for a top one.
    init?(_ t: XrayTab) {
        switch t {
        case .questions: self = .questions
        case .schedules: self = .schedules
        default: return nil
        }
    }

    /// #2145: the X-ray tab this one draws (Questions, Schedules); nil for the others.
    var xray: XrayTab? {
        switch self {
        case .questions: .questions
        case .schedules: .schedules
        default: nil
        }
    }

    /// The tab a header count group opens; nil: the group is not clickable.
    init?(_ c: AgentSidebar.Count) {
        switch c {
        case .agents: self = .agents
        case .shells: self = .shells
        case .open: self = .prs
        case .questions: self = .questions   // #2145: the header's questions group opens the bottom pane at Questions (#2138)
        case .merged: return nil
        }
    }

    /// The count group's VoiceOver label (its count words stay the value).
    var showLabel: String {
        switch self {
        case .agents: "Show subagents"
        case .shells: "Show shells"
        case .prs: "Show pull requests"
        case .questions: "Show questions"
        case .schedules: "Show schedules"
        }
    }

    var spoken: String { self == .prs ? "Pull requests" : rawValue }
}

/// #2066: the drawer's bottom pane, one for every pane and window: its height as a fraction of the drawer, remembered per
/// Mac (Preferences.xrayBottomFraction; 0: folded to its strip), and its tab (Preferences.xrayBottomTab). As
/// XrayDrawerWidth: a drag previews and is stored once at its end; the X-ray content above makes room for `settled` only.
@MainActor
final class XrayBottomPane: ObservableObject {
    static let shared = XrayBottomPane()
    static let standard: CGFloat = 0.5   // #2201 (operator 2026-11-30): X-ray tabs and the bottom tabs share the drawer 50/50
    /// The X-ray content above always keeps this; the strip (divider, tabs) is the folded pane; a drag that ends within
    /// `snap` of the strip folds it.
    static var floor: CGFloat { sz(120) }
    static var strip: CGFloat { sz(32) }
    static var snap: CGFloat { sz(24) }
    /// #2457: the band hidden from the header's menu (Preferences.xrayHiddenBand), fully: no strip. The other band takes
    /// the drawer's whole height and cannot fold (its chevron goes); at most one is hidden (one optional).
    @Published private(set) var hiddenBand = EngineSettings.current.xrayHiddenBand {
        didSet { if hiddenBand != oldValue { shownMoved() } }   // a band left or came back: its tab left or joined the shown
    }
    // #2457: a stored hidden top reads with the bottom unfolded (a fold of the only band shown would leave a strip alone)
    @Published private(set) var fraction: CGFloat = XrayBottomPane.initialFraction() {
        didSet { if (fraction == 0) != (oldValue == 0) { shownMoved() } }   // #2375: folded or unfolded: `shown` moved
    }
    /// The drawn height and the fraction when the drag began; nil between drags.
    @Published private var start: (drawn: CGFloat, fraction: CGFloat)?
    @Published var tab = EngineSettings.current.xrayBottomTab {
        didSet { if tab != oldValue { Preferences.xrayBottomTab = tab; shownMoved() } }   // #2375
    }
    /// #2375: the tab shown here (`shown`) moved: each open panel (below() reads it) ticks now, so the ready clock of the
    /// tab now shown starts at the switch and a due poll for it reads at once, not at the next 1 s tick. tick() is
    /// clock-gated, so no read beyond the poll's own cadence.
    private func shownMoved() { for p in XrayPanels.shared.open.values { p.tick() } }
    /// #2332: the X-ray tabs above folded to their strip (Preferences.xrayTopCollapsed); the pane takes the rest. At most
    /// one half is folded: a stored pair of folds reads as the bottom's alone.
    @Published private(set) var topFold = EngineSettings.current.xrayTopCollapsed && EngineSettings.current.xrayBottomFraction != 0
        && EngineSettings.current.xrayHiddenBand != .bottom {   // #2457: nor with the bottom hidden
        didSet { if topFold != oldValue { shownMoved() } }   // #2376: the top folded or unfolded: its tab left or joined the shown
    }
    /// #2483: the bands' stored placements differ (XrayPanels.place sets it): each band fills its own drawer, so neither
    /// folds (the stored folds are kept for when they are together again) and the fold buttons go.
    @Published private(set) var apart = EngineSettings.current.xrayBandPlacement(.top) != EngineSettings.current.xrayBandPlacement(.bottom)
    func setApart(_ on: Bool) {
        guard apart != on else { return }
        start = nil
        apart = on
        shownMoved()   // a folded band's tab joins (or leaves) the shown
    }
    /// The top folded (#2332), in force: never while the bands are apart (#2483).
    var topCollapsed: Bool { topFold && !apart }
    /// #2332: the folded top's height: its tab strip (XrayPanelView.drawer draws it at this height).
    static var topStrip: CGFloat { sz(36) }
    var dragging: Bool { start != nil }
    var collapsed: Bool { fraction == 0 && !apart }   // #2483: apart, the bottom never folds
    /// #2145: the tab shown (nil: folded; #2457: or hidden), which the panel's Questions and Schedules polls follow (XrayPanelModel.below).
    var shown: XrayBottomTab? { collapsed || hiddenBand == .bottom ? nil : tab }
    /// #2457: the X-ray tabs above show their tab: neither folded nor hidden (XrayPanelModel.above).
    var topShown: Bool { !topCollapsed && hiddenBand != .top }

    static func initialFraction() -> CGFloat {
        let f = EngineSettings.current.xrayBottomFraction.map { CGFloat($0) } ?? standard
        return f == 0 && EngineSettings.current.xrayHiddenBand == .top ? standard : f
    }

    /// #2457: the header menu's band checkbox. Hiding refuses the last band shown (the other already hidden); a hide
    /// unfolds the band left so it fills the drawer. Stored at once.
    func setHidden(_ band: XrayBand, _ on: Bool) {
        if on {
            guard hiddenBand != band.other else { return }
            start = nil
            if band == .top, collapsed { fraction = Self.standard; Preferences.xrayBottomFraction = nil }
            if band == .bottom, topFold { topFold = false; Preferences.xrayTopCollapsed = false }
            hiddenBand = band
        } else if hiddenBand == band {
            hiddenBand = nil
        } else {
            return
        }
        Preferences.xrayHiddenBand = hiddenBand
        if self === Self.shared { XrayPanels.shared.hiddenBand = hiddenBand }   // #2483: the docks' copy
    }
    /// The fraction the content above makes room for: the one before the drag, so the X-ray lists relayout once, at its end.
    var settled: CGFloat { start?.fraction ?? fraction }

    /// The drawn height in a drawer `total` tall: the fraction of it, at least the strip, never leaving the content above
    /// under `floor` (the floor wins in a very short drawer).
    static func height(_ fraction: CGFloat, in total: CGFloat) -> CGFloat {
        max(0, min(total - floor, max(strip, total * fraction)))
    }

    /// #2332: the drawn height for `fraction`: with the top folded, all but the top's strip.
    func drawn(_ fraction: CGFloat, in total: CGFloat) -> CGFloat {
        // #2457: a hidden band gives the other the drawer's whole height
        if let hiddenBand { return hiddenBand == .top ? max(0, total) : 0 }
        // #2483: apart yet stacked (one band's fallback onto the other's site), a stored fold draws unfolded
        return topCollapsed ? max(0, total - Self.topStrip) : Self.height(apart && fraction == 0 ? Self.standard : fraction, in: total)
    }

    /// #2332: the chevron at the end of a strip: that half folds (the other unfolds) or unfolds. The bottom unfolds as
    /// reset() does; the top's fold is stored at once (no drag to wait for).
    func fold(top: Bool, _ on: Bool) {
        start = nil
        if top {
            topFold = on
            Preferences.xrayTopCollapsed = on
            if on, collapsed { fraction = Self.standard; Preferences.xrayBottomFraction = nil }
        } else if on {
            fraction = 0
            Preferences.xrayBottomFraction = 0
            if topFold { topFold = false; Preferences.xrayTopCollapsed = false }
        } else {
            reset()
        }
    }

    /// #2332: a top tab chosen (XrayPanelModel.select): the top unfolds on it.
    func showTop() {
        if hiddenBand == .top { setHidden(.top, false) }   // #2465: a tab command or Cmd-F brings a hidden top back, as show(t) does the bottom
        if topCollapsed { fold(top: true, false) }
    }

    /// The divider moved `dy` points since the drag began (down is positive: shorter). Near the strip: folded.
    func dragged(by dy: CGFloat, in total: CGFloat) {
        guard total > 0 else { return }
        let from = start?.drawn ?? drawn(fraction, in: total)
        // #2332: a drag from under a folded top unfolds it; the pane starts at the height it was drawn (the top's room:
        // its floor once moved), stored with the fraction at the drag's end
        if start == nil, topCollapsed { (fraction, topFold) = (min(1, from / total), false) }
        if start == nil { start = (from, fraction) }
        let h = min(from - dy, total - Self.floor)
        fraction = h < Self.strip + Self.snap ? 0 : min(1, h / total)
    }

    /// #2229: the clock minute while the PRs tab shows (the drawer's ticker, XrayPanelModel.prsTick); the PRs list's
    /// "Status from <age> ago" is drawn from it. Published only when it changes.
    @Published private(set) var minute = 0
    /// Tests only: how many times `minute` was published (the work of the tick: one per minute at most).
    private(set) var minutePublishes = 0

    func prsTick(_ m: Int) {
        guard shown == .prs, m != minute else { return }
        minute = m
        minutePublishes += 1
    }

    /// The drag is over: the fraction is written once.
    func ended() {
        start = nil
        Preferences.xrayBottomFraction = Double(fraction)
        Preferences.xrayTopCollapsed = topFold   // #2332: a drag unfolds a folded top
    }

    /// The double-click: 50/50, both halves unfolded (#2332).
    func reset() {
        start = nil
        fraction = Self.standard
        topFold = false
        Preferences.xrayBottomFraction = nil
        Preferences.xrayTopCollapsed = false
    }

    /// A header count group: its tab, unfolded.
    func show(_ t: XrayBottomTab) {
        let sp = Perf.begin("xray.bottomTab")   // #2077
        defer { Perf.end("xray.bottomTab", sp) }
        tab = t
        if hiddenBand == .bottom { setHidden(.bottom, false) }   // #2457: a click on its count brings the hidden band back
        if collapsed { reset() }
    }
}

/// #2066: the bottom pane: the divider (its handle), the tab strip, the chosen tab's body (folded: the strip only).
struct XrayBottomView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var bottom = XrayBottomPane.shared
    /// #2145: the drawer's panel, whose Questions and Schedules draw here (nil: their tabs say there is none).
    var panel: XrayPanelModel?
    /// #2146: the drawer's session and the island store Agents, Shells and PRs read it from (nil: those tabs say unknown).
    var target: XrayTarget? = nil
    var store: AgentIslandStore? = nil
    /// The drawer's height.
    let total: CGFloat
    /// #2458: the drawer docked at the bottom: this band is a column beside the top one, the drawer's whole height (no
    /// height share, no divider).
    var column = false
    /// #2483: the band alone in its own drawer (the bands apart): the drawer's whole height, no divider, the drawer's X.
    var alone = false
    /// #3288: the window whose list says the pull requests of a session of another Mac.
    var far: AgentWindowModel? = nil

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(XrayInk.stroke).frame(height: 1)
            strip.frame(height: XrayBottomPane.strip - 1)
            if !bottom.collapsed {
                Rectangle().fill(XrayInk.stroke).frame(height: 1)
                Group {
                    switch bottom.tab {
                    case .prs where far != nil && target?.host != nil:   // #3288
                        if let far { XrayFarPRs(model: far, target: target, minute: bottom.minute) }
                    case .agents where far != nil && panel?.target.host != nil, .shells where far != nil && panel?.target.host != nil:   // #3291
                        if let far, let list = panel?.farList { XrayFarSession(model: far, list: list, tab: bottom.tab).id(ObjectIdentifier(list)) }
                    case .agents, .shells, .prs:
                        if let store { XrayBottomSession(store: store, target: target, tab: bottom.tab, minute: bottom.minute) } else { XrayBottomLists.body(bottom.tab, nil, now: 0) }
                    case .questions, .schedules:
                        if let panel, let t = bottom.tab.xray { XrayPanelView(panel: panel, only: t) } else { XrayBottomEmpty(text: XrayPanelView.none(bottom.tab)) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // #2204: a PR row's click opens through the panel's openURL seam, read at the click (no panel: no action)
                .environment(\.xrayBottomOpen, panel.map { XrayBottomOpener(panel: $0) })   // #2204 QA n1: Equatable, so no list re-runs per body
            }
        }
        .frame(height: column || alone ? max(0, total) : bottom.drawn(bottom.fraction, in: total), alignment: .top)
        // QA R2066a n1: the handle's whole hit area inside the clip, the line at its top; #2457: none with the top hidden
        .overlay(alignment: .top) { if bottom.hiddenBand == nil && !column && !alone { handle } }
        .clipped()
        .background(XrayInk.surface)   // a drag's preview covers the content above it
    }

    /// The #821 capsule look of XrayTabStrip, for the bottom tabs.
    var strip: some View {
        let _ = XrayBottomTitles.probe?("strip")
        // #2337 (QA v1113 n2): the chevron has its own slot after a Spacer, as the top's does; an overlay drew it over the
        // last tab (and took its clicks) in a drawer narrower than the capsule and the chevron
        return HStack(spacing: sz(6)) {
            if bottom.collapsed {   // #2392: the names alone, dimmed (no capsule, no count built)
                if let panel { XrayFoldedBottom(panel: panel, bottom: bottom) } else { XrayFoldedRow(bottom: bottom, questionsOpen: nil) }
            } else {
                // #2399: a drawer narrower than the capsule (its minimum width, at every scale) scrolls the tabs, as the
                // top's strip does: the capsule yields, the chevron keeps its slot inside the strip. Picked by width alone
                // (the slots are fixed), so no count flips it.
                // #2460: a ladder, as the top's: names with counts, then names alone (the count in the pill's help and
                // VoiceOver label), then the scroll
                ViewThatFits(in: .horizontal) {
                    tabs
                    tabStrip(counts: false)
                    ScrollView(.horizontal, showsIndicators: false) { tabStrip(counts: false) }
                }
                Spacer(minLength: 0)
            }
            XrayDrawerMenu(button: true, panel: panel, anchor: .bottom)   // #2457
            XrayFoldButton(bottom: bottom, top: false)   // #2332
            // #2457: the top's X, while it is hidden; #2483: or drawn in another drawer
            // #2486: its own X: hides this band alone (closes the drawer while the top is hidden)
            if bottom.hiddenBand == .top || alone, let panel { XrayCloseButton(panel: panel, band: .bottom) }
        }
        .background { XrayDrawerMenu(button: false, panel: panel, band: .bottom) }   // #2457: a right-click on the strip's empty space; #2485: its drag moves Activity
        .padding(.horizontal, sz(10))
    }

    /// The bottom tabs' capsule.
    var tabs: some View { tabStrip(counts: true) }

    /// #2460: `counts` false is the plain capsule: no count slot, so its width is as fixed as the counted one's.
    func tabStrip(counts: Bool) -> some View {
        capsule { t in
            // #2145: Questions and Schedules carry the panel's count, redrawn by its own observer
            if let panel, t.xray != nil {
                XrayBottomTitle(panel: panel, tab: t) { button(t, title: $0, spoken: $1, counts: counts, loading: $2) }
            } else if t == .prs, let far, target?.host != nil {   // #3288
                XrayFarPRsTitle(model: far, target: target) { button(t, title: $0, spoken: $1, counts: counts, loading: $2) }
            } else if t.xray == nil, let far, let panel, panel.target.host != nil {   // #3291
                XrayFarSessionTitle(model: far, list: panel.farList, tab: t) { button(t, title: $0, spoken: $1, counts: counts, loading: $2) }
            } else if let store, t.xray == nil {
                // #2241: PRs, Agents and Shells carry the count of the rows they list, redrawn by the island store's own
                // observer (the one their lists use), not the strip's owner
                XrayBottomSessionTitle(store: store, target: target, tab: t) { button(t, title: $0, spoken: $1, counts: counts, loading: $2) }
            } else {
                button(t, title: t.rawValue, spoken: t.spoken, counts: counts)
            }
        }
    }

    /// #2397: the capsule around one pill per bottom tab (XrayDrawerFixedLayoutTests measures it with set titles).
    func capsule<P: View>(@ViewBuilder _ pill: @escaping (XrayBottomTab) -> P) -> some View {
        HStack(spacing: 0) {
            ForEach(XrayBottomTab.allCases, id: \.self) { t in pill(t) }
        }
        .padding(sz(2))
        .overlay(Capsule().stroke(XrayInk.stroke, lineWidth: 1))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(XrayBand.bottom.name) tabs")   // #2485 (QA q1377 n3): the band's name
    }

    func button(_ t: XrayBottomTab, title: String, spoken: String, counts: Bool = true, loading: Bool = false) -> some View {
        Button { bottom.show(t) } label: {
            // #2397: the count in a fixed "99+" slot (XrayPillText), so the capsule never moves as counts arrive
            XrayPillText(name: t.rawValue, count: XrayPillText.count(title, name: t.rawValue), slot: counts, loading: loading)   // #2520
                .font(Neon.font(10.5, weight: .medium))
                .padding(.horizontal, sz(8)).padding(.vertical, sz(3))
                .xrayTabLabel(selected: t == bottom.tab)
                .contentShape(Capsule())
                .fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spoken)
        .help(counts ? "" : spoken)   // #2460: the plain pill keeps its count in the help
        .accessibilityAddTraits(t == bottom.tab ? .isSelected : [])
    }

    /// XrayDrawer's width handle, turned: the top few points of the pane, the 1 pt divider at its top edge.
    var handle: some View {
        Color.clear.frame(height: sz(5)).contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.resizeUpDown.set() } else if !bottom.dragging { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { bottom.dragged(by: $0.translation.height, in: total) }
                .onEnded { _ in
                    bottom.ended()
                    NSCursor.arrow.set()   // a drag can end off the handle: no later hover end to restore it
                })
            .onTapGesture(count: 2) { bottom.reset() }
            .accessibilityElement()
            .accessibilityLabel("X-ray bottom pane height")
            // the drawn height (bounded by the drawer), never the stored value
            .accessibilityValue("\(Int(bottom.drawn(bottom.fraction, in: total) / ThemeRuntime.scale)) points")
            .accessibilityAdjustableAction { d in
                bottom.dragged(by: d == .increment ? -sz(20) : sz(20), in: total)
                bottom.ended()
            }
    }
}

/// The drawer's X (the top header's; #2457: the bottom strip's while the top is hidden).
/// #2486: a band's own X (`band`: its header drawn without the other band) hides that band only; the last band shown
/// closes the drawer, as the layout popover's switch does. nil: the drawer's X (both bands in it): closes it.
struct XrayCloseButton: View {
    let panel: XrayPanelModel
    var band: XrayBand? = nil

    /// The X closes the drawer (its own, or a band's while the other is hidden); else it hides `band`.
    static func closes(_ band: XrayBand?, hidden: XrayBand?) -> Bool { band.map { hidden == $0.other } ?? true }

    /// The X's action: a band's hide through the menu's path (XrayDrawerMenuItem.run), or the drawer's close.
    @MainActor static func press(_ band: XrayBand?, bottom: XrayBottomPane = .shared, close: @escaping () -> Void) {
        if let band { XrayDrawerMenuItem.run(.toggle(band), bottom: bottom, close: close) } else { close() }
    }

    var body: some View {
        // the hidden band read at the draw, unobserved: a hide redraws the header that holds this X (its band left alone)
        let closes = Self.closes(band, hidden: XrayBottomPane.shared.hiddenBand)
        Button { Self.press(band, close: panel.close) } label: {
            Image(systemName: "xmark").font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
        }
        .buttonStyle(.plain).fixedSize()
        .help(Self.help(band, hidden: XrayBottomPane.shared.hiddenBand))
        .accessibilityLabel(closes ? "Close X-ray" : "Hide \(band?.name ?? "")")
    }

    /// #2488: the X's help, with the band's key (which does what this X does: hides it, or closes the drawer as the last
    /// band shown). #2533: the drawer's X (both bands in it) names the both-bands key, which closes it from that state;
    /// none while that key is cleared.
    static func help(_ band: XrayBand?, hidden: XrayBand?) -> String {
        guard let band else { return XrayBand.keyLabel(.both).map { "Close X-ray (\($0))" } ?? "Close X-ray" }
        let what = closes(band, hidden: hidden) ? "Close X-ray" : "Hide \(band.name)"
        return band.shortcut.map { "\(what) (\($0))" } ?? what
    }
}

/// #2332: the chevron at the right end of a drawer half's tab strip: folds that half to its strip, or unfolds it. Its own
/// view (observing the shared pane), so a fold redraws the button, not the strip's owner.
struct XrayFoldButton: View {
    @ObservedObject var bottom = XrayBottomPane.shared
    let top: Bool

    static func label(top: Bool, folded: Bool) -> String { (folded ? "Expand " : "Collapse ") + (top ? XrayBand.top : .bottom).name }

    @ViewBuilder var body: some View {
        // #2457: the other band hidden: this one fills the drawer and never folds (a strip alone would be left)
        // #2483: nor while the bands are apart (each fills its own drawer)
        if bottom.hiddenBand == nil && !bottom.apart { button }
    }

    @ViewBuilder var button: some View {
        let folded = top ? bottom.topCollapsed : bottom.collapsed
        // the top's tabs sit above: up folds them; the bottom's sit below: down folds them
        Button { bottom.fold(top: top, !folded) } label: {
            Image(systemName: top == folded ? "chevron.down" : "chevron.up")
                .font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
                .padding(sz(3)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize()
        .help(Self.label(top: top, folded: folded))
        .accessibilityLabel(Self.label(top: top, folded: folded))
    }
}

/// #2392 (operator 2026-12-04: "the idea of collapsing is to stop seeing that info ... just show a text/name in dimmed
/// text"): a folded drawer half's row: its tab names in the strip's order, joined by " \u{00B7} ", in the dim ink, on one
/// line (the later names truncate first). No pill, no count: only Questions may carry the accent dot while a question is
/// open. A name unfolds the half on that tab; a click anywhere else on the row unfolds it on the tab it showed.
struct XrayFoldedRow: View {
    struct Name: Equatable { let title: String, spoken: String; var dot = false }
    let names: [Name]
    let pick: @MainActor (Int) -> Void
    let unfold: @MainActor () -> Void

    /// The folded names' ink: the secondary ink at the faint mark's 0.6 (the task rows' blocked link); a hovered name is
    /// drawn in the unselected tab ink (XrayTabLabelStyle.text(false)).
    static var dim: Color { XrayInk.textSecondary.opacity(0.6) }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(names.enumerated()), id: \.offset) { i, n in
                if i > 0 { Text(verbatim: " \u{00B7} ").foregroundStyle(Self.dim).accessibilityHidden(true) }
                XrayFoldedName(name: n) { pick(i) }.layoutPriority(Double(names.count - i))
            }
        }
        .font(Neon.font(10.5, weight: .medium))
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { unfold() }
    }
}

extension XrayFoldedRow {
    /// The folded top: the panel's tabs (their names only: no title or count is worked out); a name selects its tab,
    /// which unfolds the top (XrayPanelModel.select, #2332); the row unfolds it on the tab it showed.
    init(top panel: XrayPanelModel) {
        let tabs = panel.tabs
        self.init(names: tabs.map { Name(title: $0.rawValue, spoken: $0.rawValue) },
                  pick: { i in if tabs.indices.contains(i) { panel.select(tabs[i]) } }, unfold: { panel.unfoldTop() })
    }

    /// The folded bottom: its tabs; Questions with the dot and "Questions, N open" only while `open` (the panel's
    /// questionsOpen) is known and above 0. A name shows its tab (which unfolds the pane); the row unfolds it on its tab.
    init(bottom: XrayBottomPane, questionsOpen open: Int?) {
        let tabs = XrayBottomTab.allCases
        self.init(names: tabs.map { t in
            let n = t == .questions ? open.flatMap { $0 > 0 ? $0 : nil } : nil
            return Name(title: t.rawValue, spoken: n.map { "\(t.spoken), \($0) open" } ?? t.spoken, dot: n != nil)
        }, pick: { i in if tabs.indices.contains(i) { bottom.show(tabs[i]) } }, unfold: { bottom.fold(top: false, false) })
    }
}

/// #2392: one folded name: dim, brighter while hovered; Questions' accent dot after it.
struct XrayFoldedName: View {
    let name: XrayFoldedRow.Name
    let action: @MainActor () -> Void
    @State private var hover = false

    var body: some View {
        Button { action() } label: {
            HStack(spacing: sz(3)) {
                Text(verbatim: name.title).truncationMode(.tail)
                if name.dot { Circle().fill(XrayInk.accentInk).frame(width: sz(5), height: sz(5)) }
            }
            .foregroundStyle(hover ? XrayTabLabelStyle.text(false) : XrayFoldedRow.dim)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(name.spoken)
    }
}

/// #2392: the folded bottom's row, redrawn by the panel's own observer (as XrayBottomTitle) when its Questions move.
struct XrayFoldedBottom: View {
    @ObservedObject var panel: XrayPanelModel
    @ObservedObject var bottom: XrayBottomPane

    var body: some View { XrayFoldedRow(bottom: bottom, questionsOpen: panel.questionsOpen) }
}

/// #2145: a bottom tab's name; Questions and Schedules with the panel's count ("Questions 2", "Schedules 1 \u{21BB}") while
/// it has them. Its own view so a poll redraws the title, not the strip's owner.
struct XrayBottomTitle<Content: View>: View {
    @ObservedObject var panel: XrayPanelModel
    let tab: XrayBottomTab
    /// The title, the VoiceOver label and #2520: whether the count is still loading (the loader in its slot).
    @ViewBuilder let content: (String, String, Bool) -> Content

    var body: some View {
        content(XrayBottomTitles.title(panel, tab), XrayBottomTitles.spoken(panel, tab), XrayBottomTitles.state(panel, tab) == .loading)
    }
}

/// #2241: PRs, Agents and Shells with the count of the rows their list shows ("PRs 11"), from the island store the lists
/// read (the sidebar count icons' AgentSession); the name alone while the list is unknown. Its own view, as XrayBottomTitle.
struct XrayBottomSessionTitle<Content: View>: View {
    @ObservedObject var store: AgentIslandStore
    /// #2699: the open sessions' transcript PR links (PRs counts them only when dch has none on record).
    @ObservedObject var links = TranscriptPRLinks.shared
    let target: XrayTarget?
    let tab: XrayBottomTab
    @ViewBuilder let content: (String, String, Bool) -> Content

    var body: some View {
        let _ = XrayBottomTitles.probe?(tab.rawValue)
        let s = XrayBottomLists.session(store.sessions, target)
        let t = links.links(s?.key)   // #2699
        let n = XrayBottomTitles.count(tab, s, transcript: t)
        let loading = XrayBottomTitles.state(tab, s, listed: store.listed, transcript: t) == .loading   // #2520
        content(XrayBottomTitles.title(tab, count: n), XrayBottomTitles.spoken(tab, count: n, loading: loading), loading)
    }
}

/// #2520 (operator 2026-12-10, "instead of empty, you can show an unobtrusive loader in place of the number"): what a bottom
/// tab's count is right now. known: a number (0 is one); loading: not known yet, its source has not answered (the loader
/// is drawn in the slot); unavailable: no count and none coming (the name alone, as before).
enum XrayBottomCount: Equatable {
    case known(Int), loading, unavailable
}

enum XrayBottomTitles {
    /// Tests only: called with "strip" on each strip build and with the tab's name on each XrayBottomSessionTitle body.
    @MainActor static var probe: ((String) -> Void)?

    /// #2241: the rows PRs, Agents or Shells lists for `s` (XrayBottomPRs/Agents/Shells.lines.count, without building
    /// them); nil while that list is unknown (no live local session, no `subagents` from dch, #2200: no `prs` object).
    /// The merged footer is never a row.
    /// #2699: `transcript` (the open session's transcript PR links) counts PRs only when dch sent no `prs` object.
    static func count(_ t: XrayBottomTab, _ s: AgentSession?, transcript: [URL]? = nil) -> Int? {
        guard let s else { return nil }
        switch t {
        case .agents: return s.subagents?.filter(\.live).count
        case .shells: return s.shells.count
        case .prs: return s.meta.flatMap { $0.hasPRs ? $0.openPRs.filter { $0.label != nil }.count : nil } ?? XrayBottomPRs.fallback(s, transcript)?.count
        case .questions, .schedules: return nil
        }
    }

    /// #2520: the count-or-loading choice, pure: a known count wins (0 too); else `loading` (the source has not answered) is
    /// the loader; else the name alone.
    static func state(count: Int?, loading: Bool) -> XrayBottomCount {
        if let count { return .known(count) }
        return loading ? .loading : .unavailable
    }

    /// #2520: PRs, Agents or Shells: loading until the island's first listing (`listed`); after it a list that is still
    /// unknown (no live session here, no `subagents`, no `prs` object, #2200) is unavailable, as before.
    static func state(_ t: XrayBottomTab, _ s: AgentSession?, listed: Bool, transcript: [URL]? = nil) -> XrayBottomCount {
        state(count: count(t, s, transcript: transcript), loading: !listed)
    }

    /// #2520: Questions or Schedules, from the panel's own rule (XrayPanelModel.loading: no rows and its source has not
    /// answered); no panel, or a tab the panel does not draw: unavailable.
    /// #2525 (folded in from #2520's review): cut rows (a partial list under "Updating…", its title with no count) draw
    /// the loader, never a blank slot; a final empty answer ("No questions", "No schedules") is a known 0, as PRs,
    /// Agents and Shells; an empty one still waiting for a whole answer (pending) is loading.
    @MainActor static func state(_ p: XrayPanelModel?, _ t: XrayBottomTab) -> XrayBottomCount {
        guard let p, let x = t.xray else { return .unavailable }
        if p.has(x) { return p.cut.contains(x) ? .loading : .known(p.count(x)) }
        if p.heard.contains(x), !p.unavailable.contains(x) { return p.pending.contains(x) ? .loading : .known(0) }
        return state(count: nil, loading: p.loading(x))
    }

    /// #2241: "PRs 11", "Agents 2", "Shells 0" (a known empty list, as "Questions 0"); the name alone while unknown.
    static func title(_ t: XrayBottomTab, count n: Int?) -> String { n.map { "\(t.rawValue) \($0)" } ?? t.rawValue }

    /// #2241: VoiceOver, as Questions' "Questions, 2 open": "Pull requests, 11 open", "Agents, 2 running",
    /// "Shells, 1 running"; the name alone while unknown.
    static func spoken(_ t: XrayBottomTab, count n: Int?, loading: Bool = false) -> String {
        if n == nil && loading { return "\(t.spoken), loading" }   // #2520
        return n.map { "\(t.spoken), \($0) \(t == .prs ? "open" : "running")" } ?? t.spoken
    }

    @MainActor static func title(_ p: XrayPanelModel?, _ t: XrayBottomTab) -> String {
        guard let p, let x = t.xray, p.has(x) else { return state(p, t) == .known(0) ? "\(t.rawValue) 0" : t.rawValue }   // #2525
        return p.title(x)
    }

    /// VoiceOver: "Questions, 2 open", "Schedules, 1 pending"; the name alone while there is none.
    @MainActor static func spoken(_ p: XrayPanelModel?, _ t: XrayBottomTab) -> String {
        guard let p, let x = t.xray, p.has(x) else {
            let s = state(p, t)
            if s == .known(0), let p, let x = t.xray { return p.spoken(x) }   // #2525: "Questions, 0 open", "Schedules, 0 pending"
            return s == .loading ? "\(t.spoken), loading" : t.spoken   // #2520
        }
        return state(p, t) == .loading ? "\(t.spoken), loading" : p.spoken(x)   // #2525: cut rows, the loader drawn
    }
}

/// #2183: "Reading…" or "Updating…" with the mini spinner, in the drawer's faint style (no timer of ours: the spinner is
/// AppKit's own animation).
struct XrayLoadingLine: View {
    let text: String
    var body: some View {
        HStack(spacing: sz(6)) {
            ProgressView().controlSize(.mini).accessibilityHidden(true)
            Text(verbatim: text).font(Neon.font(XrayText.small, weight: .medium)).foregroundStyle(XrayInk.textSecondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// #2066: one line, centred, in the secondary ink: a bottom tab's empty state.
struct XrayBottomEmpty: View {
    let text: String
    var body: some View {
        Text(verbatim: text).font(Neon.font(XrayText.row)).foregroundStyle(XrayInk.textSecondary)
            .multilineTextAlignment(.center).padding(sz(10))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// #2146: the drawer session's Agents, Shells and PRs, read from the island store at each of its publishes (the list
/// refresh: no poll or timer of their own; the ages move with it, as the sidebar rows' do). Each body is Equatable on its
/// lines, so a publish that leaves them alone (another session, the activity, the alias) evaluates no list body.
struct XrayBottomSession: View {
    @ObservedObject var store: AgentIslandStore
    /// #2699: the open sessions' transcript PR links (the PRs list shows them only when dch has none on record).
    @ObservedObject var links = TranscriptPRLinks.shared
    let target: XrayTarget?
    let tab: XrayBottomTab
    /// #2229: the PRs tab's clock minute (XrayBottomPane.prsTick): a new one evaluates this body again, so the status
    /// age moves; the lists are Equatable, so only a changed age line draws.
    var minute = 0

    var body: some View {
        if store.listed {
            let s = XrayBottomLists.session(store.sessions, target)
            XrayBottomLists.body(tab, s, now: Date().timeIntervalSince1970, transcript: links.links(s?.key))   // #2699
        } else {   // #2183: before the island's first listing nothing is known yet: Reading…, never "not known here"
            ProsperLoadingPane(text: XrayPanelModel.reading, xray: true)   // #2205: the loader centred in the pane
        }
    }
}

enum XrayBottomLists {
    /// Tests only: called with "agents", "shells" or "prs" on each list body evaluation (nil: nothing).
    @MainActor static var bodyProbe: ((String) -> Void)?

    /// The live local session `t` names; nil for none, a remote row (no dir) or a History record.
    static func session(_ all: [AgentSession], _ t: XrayTarget?) -> AgentSession? {
        guard let t, let dir = t.dir, !t.record else { return nil }
        return all.first { $0.key.name == t.name && $0.key.dir == dir }
    }

    @MainActor @ViewBuilder static func body(_ tab: XrayBottomTab, _ s: AgentSession?, now: TimeInterval, transcript: [URL]? = nil) -> some View {
        switch tab {
        case .agents: XrayBottomAgents(s, now: now).equatable()
        case .shells: XrayBottomShells(s, now: now).equatable()
        case .prs: XrayBottomPRs(s, now: now, transcript: transcript).equatable()
        case .questions, .schedules: EmptyView()
        }
    }

    /// "4m" since `started` (epoch seconds), the sidebar's coarse age; nil when unknown.
    static func age(_ started: Int?, now: TimeInterval) -> String? {
        started.map { AgentIsland.age(now - TimeInterval($0)) }
    }
}

/// #2146: one bottom list row: the Tasks row's look (XrayTaskRowView), read only.
struct XrayBottomLine: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    var detail = ""
    var label: String? = nil
    var age: String? = nil
    /// #2204: the row's click opens it (a PR's allowlisted pullURL only); nil: plain text.
    var url: URL? = nil
    /// #2052: a Shells row: it expands to its output's tail and, with a dch id, has Stop.
    var shell: XrayShellRef? = nil
    /// #2053: an Agents row a click switches Claude Code's view to (a running subagent with an id, or Main); nil: plain.
    var agent: XrayAgentRef? = nil
    /// #2051: a PR row's known states, drawn before `label`; none when the writer sent none.
    var badges: [XrayPRBadge] = []
    /// #2051: a PR row's "repo#N" for its context menu's Copy; nil: no copy item.
    var copy: String? = nil
    /// #2229: a PR row whose status read is old ("7 minutes ago"): its CI and review badges dim, its AX value says so.
    var stale: String? = nil
    /// #3288: a PR row of a stale session of another Mac: what it was, so none of it in an ink of now.
    var quiet = false

    /// #2229: the row's AX value: the status read's age while it is stale, else none.
    var axValue: String { [quiet ? "Stale" : nil, stale.map { "Status from \($0)" }].compactMap { $0 }.joined(separator: ", ") }

    /// #2051: a linked row's AX label: what a click does, then each badge in words ("…, CI failing, 2 unresolved threads").
    var openLabel: String { (["Open \(title) in the browser"] + badges.map(\.words)).joined(separator: ", ") }
}

/// #2051: one known state of an open PR (DchSessionMeta.PR's status keys), as a small symbol on its row. An absent key
/// makes no badge (unknown is never shown as passing or as no threads).
enum XrayPRBadge: Equatable, Sendable {
    case ci(DchSessionMeta.PR.CI)
    case review(DchSessionMeta.PR.Review)
    /// Unresolved threads; #2266 `of`: every review thread, when the kit sent it (its help says "2 of 4").
    case threads(Int, of: Int? = nil)
    /// #2266: approving reviewers; conversation and inline comments. Shown only above 0, neutral.
    /// #2289 `by`: the approvers' GitHub logins when the kit sent them (the tooltip lists them; the AX label stays the count).
    case approvals(Int, by: [String] = [])
    case comments(Int)
    case conflict, draft, autoMerge

    /// good: green, bad: red, neutral: the row's secondary ink (XrayInk.statusInk).
    enum Tone: Equatable, Sendable { case good, bad, neutral }

    /// Every known state, in a fixed order: CI, review, approvals, threads, comments (each only > 0), conflict, draft, auto-merge.
    static func of(_ pr: DchSessionMeta.PR) -> [XrayPRBadge] {
        var b: [XrayPRBadge] = []
        if let c = pr.ci { b.append(.ci(c)) }
        if let r = pr.review { b.append(.review(r)) }
        if let n = pr.approvals, n > 0 { b.append(.approvals(n, by: pr.approvers)) }   // #2266
        if let n = pr.threads, n > 0 { b.append(.threads(n, of: pr.threadsTotal.flatMap { $0 >= n ? $0 : nil })) }
        if let n = pr.comments, n > 0 { b.append(.comments(n)) }   // #2266
        if pr.conflict { b.append(.conflict) }
        if pr.draft { b.append(.draft) }
        if pr.autoMerge { b.append(.autoMerge) }
        return b
    }

    /// The AX words, read in the row's label.
    var words: String {
        switch self {
        case .ci(.pass): "CI passing"
        case .ci(.fail): "CI failing"
        case .ci(.pending): "CI pending"
        case .review(.approved): "approved"
        case .review(.changesRequested): "changes requested"
        case .review(.required): "review required"
        case .threads(let n, _): n == 1 ? "1 unresolved thread" : "\(n) unresolved threads"
        case .approvals(let n, _): n == 1 ? "1 approval" : "\(n) approvals"
        case .comments(let n): n == 1 ? "1 comment" : "\(n) comments"
        case .conflict: "merge conflict"
        case .draft: "draft"
        case .autoMerge: "auto-merge on"
        }
    }

    /// The badge's help (tooltip).
    var help: String {
        switch self {
        case .ci(.pass): "CI checks passed"
        case .ci(.fail): "CI checks failed"
        case .ci(.pending): "CI checks are running"
        case .review(.approved): "Approved"
        case .review(.changesRequested): "Changes requested"
        case .review(.required): "Review required"
        case .threads(let n, nil): n == 1 ? "1 unresolved review thread" : "\(n) unresolved review threads"
        case .threads(let n, let t?): "\(n) of \(t) review \(t == 1 ? "thread" : "threads") unresolved"
        case .approvals(let n, let by): (n == 1 ? "1 approval" : "\(n) approvals") + (by.isEmpty ? "" : ": " + by.joined(separator: ", ") + (by.count < n ? ", +\(n - by.count) more" : ""))   // #2289
        case .comments(let n): n == 1 ? "1 conversation or inline comment" : "\(n) conversation and inline comments"
        case .conflict: "Merge conflict with the base branch"
        case .draft: "Draft pull request"
        case .autoMerge: "Auto-merge is on"   // #2223: the row's menu turns it off
        }
    }

    var symbol: String {
        switch self {
        case .ci(.pass): "checkmark.circle.fill"
        case .ci(.fail): "xmark.circle.fill"
        case .ci(.pending): "clock"
        case .review(.approved): "checkmark.seal.fill"
        case .review(.changesRequested): "exclamationmark.bubble.fill"
        case .review(.required): "person.badge.clock"
        case .threads: "text.bubble"
        case .approvals: "person.fill.checkmark"
        case .comments: "bubble.left"
        case .conflict: "exclamationmark.triangle.fill"
        case .draft: "pencil"
        case .autoMerge: "arrow.triangle.merge"
        }
    }

    /// Operator 2026-11-30: every known state shows; CI pass and approved green, CI fail, changes requested and a conflict
    /// red (each blocks the merge), the rest neutral.
    /// #2229: a CI or review badge: GitHub's answer at the kit's last read, so it dims when that read is old.
    /// #2266: approvals and comments come from the same read (already neutral; their help gets the age).
    var fromStatus: Bool {
        switch self {
        case .ci, .review, .approvals, .comments: true
        default: false
        }
    }

    /// The count drawn beside the symbol (threads, #2266 approvals and comments); nil: the symbol alone.
    var count: Int? {
        switch self {
        case .threads(let n, _), .approvals(let n, _), .comments(let n): n
        default: nil
        }
    }

    /// #2288: the badge's column on the PRs tab, one per kind in `of`'s order (so the AX label reads left to right):
    /// threads keeps its own column between approvals and comments; conflict, draft and auto-merge share the last.
    enum Slot: Int, CaseIterable, Sendable {
        case ci, review, approvals, threads, comments, state

        /// What the column is sized to (hidden, in the row's font): every symbol it can hold; counted kinds add "000".
        var samples: [XrayPRBadge] {
            switch self {
            case .ci: [.ci(.pass), .ci(.fail), .ci(.pending)]
            case .review: [.review(.approved), .review(.changesRequested), .review(.required)]
            case .approvals: [.approvals(0)]
            case .threads: [.threads(0)]
            case .comments: [.comments(0)]
            case .state: [.conflict, .draft, .autoMerge]
            }
        }
    }

    var slot: Slot {
        switch self {
        case .ci: .ci
        case .review: .review
        case .approvals: .approvals
        case .threads: .threads
        case .comments: .comments
        case .conflict, .draft, .autoMerge: .state
        }
    }

    /// #2288: `badges` by column, one entry per Slot in order; an absent kind is an empty column.
    static func columns(_ badges: [XrayPRBadge]) -> [[XrayPRBadge]] {
        Slot.allCases.map { s in badges.filter { $0.slot == s } }
    }

    var tone: Tone {
        switch self {
        case .ci(.pass), .review(.approved): .good
        case .ci(.fail), .review(.changesRequested), .conflict: .bad
        case .ci(.pending), .review(.required), .threads, .approvals, .comments, .draft, .autoMerge: .neutral
        }
    }
}

/// #2051: a PR row's badges: each a symbol (threads with its count) in its tone, with its help; read in words.
struct XrayPRBadges: View {
    let badges: [XrayPRBadge]
    /// #2229: the status read's age ("12 minutes ago") while it is old: CI and review draw in the neutral (secondary) ink,
    /// never green or red; nil: fresh.
    var stale: String? = nil
    /// #3288: every badge neutral.
    var quiet = false

    /// #2229: a badge's tone as drawn: CI and review neutral while dimmed, every other badge as it is.
    static func tone(_ b: XrayPRBadge, dim: Bool) -> XrayPRBadge.Tone { dim && b.fromStatus ? .neutral : b.tone }

    /// #2265: a badge's tooltip; a dimmed CI, review (#2266 approvals, comments) badge says its status is old ("… (status from 12 minutes ago)").
    static func help(_ b: XrayPRBadge, stale: String?) -> String {
        guard b.fromStatus, let stale else { return b.help }
        return "\(b.help) (status from \(stale))"
    }

    /// #2288: one fixed-width column per XrayPRBadge.Slot, so each kind sits at the same x in every row (the block is
    /// right-aligned in the row); an absent kind leaves its column empty. Each column's width is a hidden template in the
    /// row's own font (its widest symbol, "000" in tabular digits for a count; the state column two symbols), so it
    /// follows the UI scale with no measuring. shortcut: a 4-digit count or all three states widen that row only.
    /// #2336: the block is fixed at its ideal width: an empty column's template holds a hidden Text ("000"), which the row's
    /// HStack shrank like the title when the row was short of room, so the columns left of it slid by the title's length.
    var body: some View {
        HStack(spacing: sz(4)) {
            ForEach(Array(XrayPRBadge.columns(badges).enumerated()), id: \.offset) { i, col in
                let slot = XrayPRBadge.Slot.allCases[i]
                ZStack(alignment: .leading) {
                    template(slot).hidden().accessibilityHidden(true)
                    HStack(spacing: sz(4)) {
                        ForEach(Array(col.enumerated()), id: \.offset) { _, b in badge(b) }
                    }
                }
            }
        }
        .fixedSize()   // #2336
    }

    func badge(_ b: XrayPRBadge) -> some View {
        HStack(spacing: sz(2)) {
            symbol(b)
            if let n = b.count { count(Text(verbatim: "\(n)")) }
        }
        .foregroundStyle(XrayInk.statusInk(quiet ? .neutral : Self.tone(b, dim: stale != nil)))
        .fixedSize()
        .help(Self.help(b, stale: stale))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(b.words)
    }

    /// The symbol centred in the width of its column's widest one.
    func symbol(_ b: XrayPRBadge) -> some View {
        ZStack {
            ForEach(b.slot.samples.map(\.symbol), id: \.self) { Image(systemName: $0).hidden() }
            Image(systemName: b.symbol)
        }
    }

    /// A count right-aligned in the width of "000".
    func count(_ t: Text) -> some View {
        ZStack(alignment: .trailing) {
            Text(verbatim: "000").hidden()
            t
        }
        .monospacedDigit()
    }

    /// An empty column's width: what a badge of the kind takes (the state column: two symbols).
    @ViewBuilder func template(_ s: XrayPRBadge.Slot) -> some View {
        let b = s.samples[0]
        if s == .state {
            HStack(spacing: sz(4)) { symbol(b); symbol(b) }
        } else {
            HStack(spacing: sz(2)) {
                symbol(b)
                if b.count != nil { count(Text(verbatim: "")) }
            }
        }
    }
}

/// #2051: a PR row's right-click "Copy repo#N" (StableMenu.swift's stableContextMenu, #2104); a row with no number (or
/// any other tab's row) gets no menu at all. #2223: a PR row with a pullURL also gets its auto-merge item.
struct XrayCopyMenu: ViewModifier {
    let copy: String?
    /// #2223: the auto-merge item (nil: none) and what its click runs (the turn it names).
    var merge: XrayAutoMergeItem? = nil
    var toggle: (Bool) -> Void = { _ in }

    struct Entries: Equatable { let copy: String?; let merge: XrayAutoMergeItem? }
    enum Verb { case copy(String), merge(Bool) }

    @ViewBuilder func body(content: Content) -> some View {
        if copy != nil || merge != nil {
            content.stableContextMenu(XrayBottomList.copyMenuID, entries: Entries(copy: copy, merge: merge), run: { (v: Verb) in
                switch v {
                case .copy(let c): XrayBottomList.copy(c)
                case .merge(let on): toggle(on)
                }
            }) { e, run in
                if let c = e.copy { Button("Copy \(c)") { run(.copy(c)) } }
                if let m = e.merge {
                    Button(m.title) { if case .turn(let on) = m { run(.merge(on)) } }.disabled(!m.enabled)
                }
            }
        } else {
            content
        }
    }
}

/// #2223: a PR row's auto-merge menu item, from the meta's state, the row's own run and what is known of gh and the repo.
enum XrayAutoMergeItem: Equatable, Sendable {
    /// "Turn on auto-merge" (true) or "Turn off auto-merge" (false).
    case turn(Bool)
    case installGh, repoOff, working

    static let installText = "Install GitHub CLI (gh) to set auto-merge"
    static let repoOffText = "Auto-merge is off for this repo"

    var title: String {
        switch self {
        case .turn(true): "Turn on auto-merge"
        case .turn(false): "Turn off auto-merge"
        case .installGh: Self.installText
        case .repoOff: Self.repoOffText
        case .working: "Setting auto-merge…"
        }
    }
    var enabled: Bool { if case .turn = self { true } else { false } }
}

/// #2309 (operator 12-02: no auto-merge status on the PRs tab, and it should be clickable): a PR row's auto-merge state
/// in its own column at the row's end, always drawn for a row with a pullURL, from the same item as the menu.
enum XrayAutoMergeMark: Equatable, Sendable {
    case on, off, working
    /// gh missing or the repo does not allow it: dimmed, the reason as its help; `on` keeps what the row shows.
    case unavailable(on: Bool, why: String)

    /// `shown`: the row's auto-merge as drawn (Prosper's own last run, else the meta).
    static func of(_ item: XrayAutoMergeItem, shown: Bool) -> Self {
        switch item {
        case .turn(let turnOn): turnOn ? .off : .on
        case .working: .working
        case .installGh: .unavailable(on: shown, why: XrayAutoMergeItem.installText)
        case .repoOff: .unavailable(on: false, why: XrayAutoMergeItem.repoOffText)
        }
    }

    /// What a click turns it to (the menu item's turn); nil: a click does nothing.
    var turn: Bool? {
        switch self {
        case .on: false
        case .off: true
        default: nil
        }
    }

    var words: String {
        switch self {
        case .on: "Auto-merge on"
        case .off: "Auto-merge off"
        case .working: "Setting auto-merge"
        case .unavailable(let on, _): on ? "Auto-merge on, cannot be changed here" : "Auto-merge unavailable"
        }
    }

    var help: String {
        switch self {
        case .on: "Auto-merge is on: click to turn it off"
        case .off: "Auto-merge is off: click to turn it on"
        case .working: XrayAutoMergeItem.working.title
        case .unavailable(let on, let why): on ? "Auto-merge is on. \(why)" : why
        }
    }
}

/// #2309: the auto-merge column: on in full ink (the done green), off and unavailable dimmed, a spinner while a run is
/// in flight; a click on on/off runs the menu item's turn. nil: an empty column of the same width (a PR row with no
/// pullURL), so every row's badges stay in their columns.
struct XrayAutoMergeMarkView: View {
    let mark: XrayAutoMergeMark?
    var turn: (Bool) -> Void = { _ in }

    var body: some View {
        // the column's width is the glyph's in the row's font, whatever is drawn over it (the spinner too)
        Image(systemName: XrayPRBadge.autoMerge.symbol).hidden().accessibilityHidden(true)
            .overlay { if let mark { content(mark).help(mark.help).accessibilityLabel(mark.words) } }
            .fixedSize()
    }

    /// A click: on/off run the turn, the rest nothing.
    func click() { if let t = mark?.turn { turn(t) } }

    @ViewBuilder func content(_ m: XrayAutoMergeMark) -> some View {
        let glyph = Image(systemName: XrayPRBadge.autoMerge.symbol)
        switch m {
        case .on, .off:
            Button { click() } label: {
                glyph.foregroundStyle(m == .on ? XrayInk.statusInk(.good) : XrayInk.textSecondary).opacity(m == .on ? 1 : 0.45)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        case .working:
            ProgressView().controlSize(.mini)
        case .unavailable(let on, _):
            glyph.foregroundStyle(XrayInk.textSecondary).opacity(on ? 0.6 : 0.25).accessibilityElement(children: .ignore)
        }
    }
}

/// #2223: one PR row's auto-merge state, pure so the flow is tested without a view. `override` is what Prosper's own
/// last good run set (the badge shows it at once) until the meta says the same; one run at a time.
struct XrayAutoMergeRow: Equatable {
    private(set) var override: Bool?
    /// The turn in flight (true: on).
    private(set) var pending: Bool?
    /// The last run's failure, under the row.
    private(set) var line: String?

    /// What the badge shows: Prosper's own last good run, else the meta.
    func shown(meta: Bool) -> Bool { override ?? meta }
    /// A click: true when the run starts now (a click while one runs does nothing).
    mutating func begin(_ on: Bool) -> Bool {
        if pending != nil { return false }   // one run at a time
        (pending, line) = (on, nil)
        return true
    }
    /// The run's end: nil the turn took (the override), else its one-line reason.
    mutating func finish(_ failure: String?) {
        guard let on = pending else { return }
        pending = nil
        if let failure { line = failure } else { override = on }
    }
    /// The meta's value arrived: once it agrees, the override drops (true when this changed anything).
    mutating func seen(meta: Bool) -> Bool {
        guard override == meta else { return false }
        override = nil
        return true
    }
    /// The in-flight line, else the failure.
    var status: String? {
        pending.map { $0 ? "Turning on auto-merge…" : "Turning off auto-merge…" } ?? line
    }
}

/// #2223: the PRs tab's auto-merge toggle for the app's run: each row's state by its pull URL, whether gh is installed
/// (looked up off main when the tab shows, until found), each repo's merge settings and each PR's node id (read once,
/// at a pull URL's first turn).
/// Publishes only on a click's start and end or a probe's change: no timer, no poll.
@MainActor final class XrayAutoMerge: ObservableObject {
    static let shared = XrayAutoMerge()
    enum GH: Equatable { case unknown, found(String), missing }
    @Published private(set) var rows: [String: XrayAutoMergeRow] = [:]
    @Published private(set) var gh = GH.unknown
    /// Repos whose settings say auto-merge is not allowed.
    @Published private(set) var repoOff: Set<String> = []
    /// Each repo's merge settings, read with a pull URL's first turn (a failed read is not kept).
    private(set) var repos: [String: GitHubCLI.RepoMerge] = [:]
    /// Each pull URL's node id, read once per app run with its repo's settings (a failed read is not kept).
    private(set) var ids: [String: String] = [:]
    private var probing = false
    /// Seams: gh's runner (none under XCTest) and the file check behind GitHubCLI.path.
    var run: GitHubCLI.Run = GitHubCLI.run
    var isExecutableFile: @Sendable (String) -> Bool = { GitHubCLI.isExecutableFile($0) }
    var env: [String: String] = GitHubCLI.appEnv
    /// Tests only: the gh runs started (each a counted unit of work).
    private(set) var runs = 0

    /// The row's menu item: none without a pullURL; disabled with no gh, while running, or for a repo that does not
    /// allow auto-merge (turning off stays offered: it was allowed when set).
    func item(_ url: URL?, meta: Bool) -> XrayAutoMergeItem? {
        guard let url else { return nil }
        if gh == .missing { return .installGh }
        let row = rows[url.absoluteString] ?? XrayAutoMergeRow()
        if row.pending != nil { return .working }
        let on = row.shown(meta: meta)
        if !on, let repo = GitHubCLI.target(url)?.repo, repoOff.contains(repo) { return .repoOff }
        return .turn(!on)
    }

    /// The meta's value for `url`'s row: drops an override it now agrees with (no publish otherwise).
    func seen(_ url: URL, meta: Bool) {
        let k = url.absoluteString
        guard var r = rows[k], r.override == meta else { return }
        _ = r.seen(meta: meta)
        rows[k] = r
    }

    /// Looks gh up off main unless already found (so an install is seen the next time the tab shows).
    func probe() async {
        if case .found = gh { return }
        guard !probing else { return }
        probing = true
        defer { probing = false }
        let check = isExecutableFile
        let p = await Task.detached(priority: .utility) { GitHubCLI.path(isExecutableFile: check) }.value
        let now: GH = p.map { .found($0) } ?? .missing
        if gh != now { gh = now }
    }

    /// One click: turns `url`'s auto-merge on or off through GitHub's own mutation (gh api graphql), off main; the first
    /// turn of a pull URL, and (#2234) every turn on, reads its repo's settings and its node id first. The row shows the
    /// run, then the badge flips or the reason shows. It never merges or enqueues the PR now: a ready PR on a merge-queue
    /// branch gets `readyNowQueue` and no mutation.
    func toggle(_ url: URL, on: Bool) async {
        let k = url.absoluteString
        var row = rows[k] ?? XrayAutoMergeRow()
        guard row.begin(on) else { return }
        rows[k] = row
        let failure = await turn(url, on: on)
        row = rows[k] ?? row
        row.finish(failure)
        rows[k] = row
    }

    /// The run itself: nil when it took, else the row's line.
    private func turn(_ url: URL, on: Bool) async -> String? {
        if gh == .unknown { await probe() }
        guard case .found(let path) = gh else { return XrayAutoMergeItem.installText }
        guard let t = GitHubCLI.target(url) else { return "not a GitHub pull request" }
        if on, repos[t.repo]?.autoMergeAllowed == false { return XrayAutoMergeItem.repoOffText }
        let k = url.absoluteString
        var enqueuesNow = false, stillChecking = false
        // #2234: a turn on reads the PR's merge state fresh (a cached read could say not ready while it is ready now)
        if on || ids[k] == nil {
            switch await call(path, GitHubCLI.lookupArgs(t), { GitHubCLI.lookupAnswer($0) }) {
            case .failure(let f): return f.line
            case .success(let l):
                repos[t.repo] = l.repo
                ids[k] = l.id
                if !l.repo.autoMergeAllowed { repoOff.insert(t.repo) }
                enqueuesNow = l.enqueuesNow
                stillChecking = l.stillChecking
            }
        }
        guard let id = ids[k] else { return GitHubCLI.unexpected }
        guard on else { return await call(path, GitHubCLI.disableArgs(id: id), { GitHubCLI.failure($0) }) }
        guard let m = repos[t.repo], m.autoMergeAllowed else { return XrayAutoMergeItem.repoOffText }
        if enqueuesNow { return GitHubCLI.readyNowQueue }   // #2234: the mutation would enqueue it at once
        if stillChecking { return GitHubCLI.stillChecking }   // #2237: the state is not known yet: no blind mutation
        guard let method = m.method else { return "no merge method is allowed for this repo" }
        return await call(path, GitHubCLI.enableArgs(id: id, method: method), { GitHubCLI.failure($0) })
    }

    /// One gh run and the reading of its answer, both off main.
    private func call<T: Sendable>(_ path: String, _ args: [String], _ read: @escaping @Sendable (GitHubCLI.Output?) -> T) async -> T {
        runs += 1
        let run = run, env = env
        return await Task.detached(priority: .utility) { read(run(path, args, env, GitHubCLI.timeout)) }.value
    }
}

/// #2223: a PR row with a pullURL: the #2204 link (or the plain line with no opener), its badges with the auto-merge
/// override, the auto-merge item in its menu and the run's line under it.
struct XrayPRRow: View {
    let l: XrayBottomLine
    let url: URL
    let list: XrayBottomList
    @ObservedObject var merge: XrayAutoMerge
    @Environment(\.xrayBottomOpen) var open

    var body: some View {
        let meta = l.badges.contains(.autoMerge), row = merge.rows[url.absoluteString]
        let on = row?.shown(meta: meta) ?? meta
        let shown = Self.line(l, autoMerge: on)
        // #2309: auto-merge has its own column at the row's end (the mark), so the state column leaves it out
        let drawn = Self.line(l, autoMerge: false)
        let item = merge.item(url, meta: meta)
        let toggle: (Bool) -> Void = { [merge, url] on in Task { await merge.toggle(url, on: on) } }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: sz(4)) {
                Group {
                    if let open {
                        Button { open(url) } label: { list.line(drawn, tip: l.detail).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .pointerStyle(.link)
                            // #2265: the title's help is on the line's texts (tip:): a .help here wins over every .help in
                            // the label, the badges' too; AX keeps the title as the button's help
                            .accessibilityHint(l.detail)
                            .accessibilityLabel(Self.openLabel(l, autoMerge: on, marked: item != nil))   // #2051: the badges in words
                            .accessibilityValue(shown.axValue)   // #2229: "Status from 7 minutes ago" while stale
                            .accessibilityAddTraits(.isButton)
                    } else {
                        list.line(drawn)   // #2309: the mark beside it reads the auto-merge state
                    }
                }
                .modifier(XrayCopyMenu(copy: l.copy, merge: item, toggle: toggle))
                XrayAutoMergeMarkView(mark: item.map { XrayAutoMergeMark.of($0, shown: on) }, turn: toggle)   // #2309
                    .grayscale(l.quiet ? 1 : 0)   // #3288
            }
            if let status = row?.status {
                Text(verbatim: status).font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary).lineLimit(1)
                    .padding(.leading, sz(18))
            }
        }
        .onChange(of: meta, initial: true) { _, m in merge.seen(url, meta: m) }
    }

    /// #2321: the row button's AX label. A drawn mark speaks auto-merge itself, so the label leaves it out then.
    static func openLabel(_ l: XrayBottomLine, autoMerge: Bool, marked: Bool) -> String {
        line(l, autoMerge: marked ? false : autoMerge).openLabel
    }

    /// The row as drawn: its badges with auto-merge as `autoMerge` says (kept in the badges' fixed place, last).
    static func line(_ l: XrayBottomLine, autoMerge: Bool) -> XrayBottomLine {
        guard l.badges.contains(.autoMerge) != autoMerge else { return l }
        var s = l
        s.badges.removeAll { $0 == .autoMerge }
        if autoMerge { s.badges.append(.autoMerge) }
        return s
    }
}

/// #2051: a PR badge's ink. Green and red are the island's done green and a red of the same weight, each drawn only where
/// it reads on the drawer's surface as a mark (3:1), else textPrimary; checked once per surface or ink change (a memo, never
/// per row or draw). Neutral is the row's secondary ink.
extension XrayInk {
    static let goodHue = Color(red: 0.4, green: 0.75, blue: 0.45)
    static let badHue = Color(red: 1.0, green: 0.36, blue: 0.36)
    private static var statusMemo: (surface: Color, primary: Color, good: Color, bad: Color)?
    /// Tests only: how many times the badge inks were checked against the surface (a memo miss).
    static var statusResolves = 0

    static func statusInk(_ tone: XrayPRBadge.Tone) -> Color {
        guard tone != .neutral else { return textSecondary }
        let (s, p) = (surface, textPrimary)
        let m: (surface: Color, primary: Color, good: Color, bad: Color)
        if let memo = statusMemo, memo.surface == s, memo.primary == p { m = memo } else {
            m = (s, p, AgentIslandInk.readable(goodHue, on: s, else: p, dim: true), AgentIslandInk.readable(badHue, on: s, else: p, dim: true))
            statusMemo = m
            statusResolves += 1
        }
        return tone == .good ? m.good : m.bad
    }
}

/// #2053: what an Agents row's click names: the live local Claude session and the subagent id (nil: back to main).
struct XrayAgentRef: Equatable, Sendable {
    let key: AgentSessionKey
    let id: String?
    /// The row as shown (OutsideText), for "Show <name>".
    let name: String
    /// #2222: the session's `viewing` (dch 1.232.0): when set, the view Claude Code shows, over Prosper's last switch.
    var viewing: String? = nil
    /// #2222: the Main row offered only while Prosper's own last switch left a subagent shown (dch did not say
    /// `viewing` and no subagent row is clickable), so the drawer can always go back.
    var whenAway = false
    /// #2318: the session is mid-turn (dch `working`): a click opens the read-only view and queues the switch, no dch.
    var busy = false
    /// #2385: the session's dch master is at or above busySwitchDch, whose `--view-agent` switches mid-turn: a busy click
    /// then switches at once like an idle one. False (an older master, or one too old to say its version): #2318's hold.
    var switchesBusy = false
    /// #2385: dch 1.275.0 (#871): `--view-agent` drives a busy turn too.
    static let busySwitchDch = [1, 275, 0]
    /// #2419: dch 1.283.0 (#889): `--view-agent` reaches a background subagent with running shells, on an idle main only
    /// (#2430: from backgroundBusySwitchDch, a busy main too).
    static let backgroundSwitchDch = [1, 283, 0]
    /// #2430: dch 1.284.0: `--view-agent` reaches a background subagent on a busy main too (composer empty; with text in it
    /// dch still answers "busy").
    static let backgroundBusySwitchDch = [1, 284, 0]
    /// #2318: the subagent's own transcript (`transcript(_:id:)`); nil for Main or a path that cannot be built safely.
    var transcript: String? = nil
    /// dch's word for the view: the id, or "main".
    var target: String { id ?? "main" }
    var axLabel: String { "Show \(name)" }

    /// #2318: `<session transcript less .jsonl>/subagents/agent-<id>.jsonl`, where dch's --ls-json reads subagents.
    /// nil unless the session path is absolute with no `.` or `..` part, ends in `<stem>.jsonl`, and the stem and the
    /// id are [A-Za-z0-9_-]+ (both come from dch: never a path out of the session's folder).
    static func transcript(_ session: String?, id: String) -> String? {
        func safe(_ s: Substring) -> Bool {
            !s.isEmpty && s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
        }
        guard let session, session.hasPrefix("/"), session.hasSuffix(".jsonl"), safe(Substring(id)) else { return nil }
        let base = session.dropLast(6), parts = base.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard let stem = parts.last, safe(stem), !parts.contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }) else { return nil }
        return "\(base)/subagents/agent-\(id).jsonl"
    }
}

/// #2053: dch's answer to one switch, as the drawer reads it.
enum XrayAgentView: Equatable, Sendable {
    /// The view is now `target` (a subagent id, or "main").
    case shown(String)
    /// Claude Code is mid-turn: nothing was typed.
    case busy
    /// The short reason; `main` when dch's close rule took the view to main on the way out.
    case refused(String, main: Bool = false)
    /// No answer inside AgentWindowModel.viewAgentTimeout: not a failure, and the view is not known.
    case unanswered
}

/// #2053: the drawer's switch state, pure so the flow is tested without a view. `shown` is only what Prosper's own
/// last switch made it (nil: not known, never guessed); one switch at a time.
struct XrayAgentSwitch: Equatable {
    /// #2318: the line under a row whose switch waits for the turn's end (its read-only view, if any, open below it).
    static let busy = "Claude is busy: switches when the turn ends"
    private(set) var shown: String?
    /// #2318: the row whose read-only live view is open (one at a time), and the switch queued for the turn's end, with
    /// its session (a drawer moved to another session never fires it).
    private(set) var live: String?
    private(set) var queued: String?
    private(set) var queuedKey: AgentSessionKey?
    /// #2318: the session of the switch in flight, when the click named it (a busy answer queues on it).
    private var pendingKey: AgentSessionKey?
    /// The target in flight.
    private(set) var pending: String?
    /// The target the last switch named, the row `line` sits under.
    private(set) var last: String?
    private(set) var line: String?
    /// #2233: dch's `viewing` as last reported before the last switch landed, and whether that switch landed (`.shown`)
    /// with dch reporting nothing new since (`saw` clears it for good, until the next begin).
    private(set) var seen: String?
    private(set) var held = false

    /// #2222: the view the eye and the AX value "Shown" mark: dch's `viewing` when it says, else Prosper's last switch.
    /// #2233: after Prosper's own switch lands, dch's `viewing` still names the old view until its next poll: while it
    /// equals `seen`, the eye marks the switch; once dch reports anything else (`saw`), dch again, even back to `seen`.
    func view(_ viewing: String?) -> String? { held && viewing == seen ? shown : viewing ?? shown }
    /// #2233: dch reported `viewing`. In flight, a new value becomes `seen` (dch moved before the switch landed); after
    /// a landed switch, any value other than `seen` ends `held` for good. True only when the state changed.
    mutating func saw(_ viewing: String?) -> Bool {
        guard viewing != seen else { return false }
        if pending != nil { seen = viewing; return true }
        guard held else { return false }
        held = false
        return true
    }
    /// #2222: whether `ref`'s row shows: always, unless it is the whenAway Main row; that one while Prosper's last switch
    /// shows a subagent, and while its own switch runs or its answer line stands (so the answer is never dropped).
    func shows(_ ref: XrayAgentRef) -> Bool {
        guard ref.whenAway else { return true }
        return (shown.map { $0 != "main" } ?? false) || pending == ref.target || (last == ref.target && line != nil)
    }

    /// A click: true when the switch runs now (a click while one runs does nothing).
    mutating func begin(_ target: String, viewing: String? = nil, key: AgentSessionKey? = nil) -> Bool {
        guard pending == nil else { return false }
        (pending, pendingKey, last, line, seen, held) = (target, key, target, nil, viewing, false)
        (live, queued, queuedKey) = (nil, nil, nil)   // #2318: a switch now drops the read-only view and any queued one
        return true
    }
    /// #2318: a click while the session is busy: nothing runs; the row's read-only view opens and its switch waits for
    /// the turn's end. A second click on the same row closes both (the user moved on); a click on another row moves them.
    mutating func hold(_ target: String, _ key: AgentSessionKey) {
        guard pending == nil else { return }
        if queued == target, queuedKey == key {
            (live, queued, queuedKey) = (nil, nil, nil)
            if last == target { line = nil }
            return
        }
        (live, queued, queuedKey, last, line) = (target, target, key, target, Self.busy)
    }
    /// #2318: the session `key` went idle with `target`'s row shown: true once when its queued switch runs now.
    mutating func idle(_ target: String, _ key: AgentSessionKey) -> Bool {
        guard pending == nil, queued == target, queuedKey == key else { return false }
        (queued, queuedKey) = (nil, nil)
        return true
    }
    mutating func finish(_ r: XrayAgentView) {
        guard pending != nil else { return }
        pending = nil
        defer { pendingKey = nil }
        switch r {
        case .shown(let t): (shown, line, held) = (t, nil, true)
        case .busy:   // #2318: dch saw the turn first (or left its dialog for the turn's end): as a busy click
            line = Self.busy
            if let t = last, let key = pendingKey { (live, queued, queuedKey) = (t, t, key) }
        case .refused(let why, let main):
            line = "Couldn't switch: \(why)"
            if main { shown = "main" }
        case .unanswered: (shown, line) = (nil, AgentWindowModel.viewAgentNoAnswer)   // never a false final
            if let k = pendingKey, AgentWindowModel.isFar(k) { line = AgentWindowModel.farSilence }   // #3291
        }
    }
}

/// #2053: the panel's switch state, observed only by the Agents tab's clickable rows.
@MainActor final class XrayAgentSwitchModel: ObservableObject {
    @Published private(set) var state = XrayAgentSwitch()
    /// Runs `go` once for `target` unless a switch is already in flight; its answer lands in `state`.
    func run(_ target: String, viewing: String? = nil, key: AgentSessionKey? = nil, _ go: @escaping @MainActor () async -> XrayAgentView) {
        guard state.begin(target, viewing: viewing, key: key) else { return }
        Task { @MainActor in let r = await go(); self.state.finish(r) }
    }
    /// #2318: a row's click. Busy (and #2385: a master below 1.275.0): the read-only view and the queued switch, `go` (dch, which types keys) never runs;
    /// idle: the switch as before.
    func click(_ ref: XrayAgentRef, _ go: @escaping @MainActor () async -> XrayAgentView) {
        // #2385: a master that switches mid-turn runs it now; dch's own busy answer still queues it (finish(.busy))
        if ref.busy && !ref.switchesBusy { state.hold(ref.target, ref.key) } else { run(ref.target, viewing: ref.viewing, key: ref.key, go) }
    }
    /// #2318: `ref`'s row saw its session's busy flag change: on idle, a switch queued on that row runs once.
    func busyChanged(_ ref: XrayAgentRef, _ go: @escaping @MainActor () async -> XrayAgentView) {
        guard !ref.busy else { return }
        var s = state
        guard s.idle(ref.target, ref.key) else { return }
        state = s
        run(ref.target, viewing: ref.viewing, key: ref.key, go)
    }
    /// #2233: dch's `viewing` as a row sees it (on appear and on each change); writes `state` (one publish) only when
    /// that changes it, so a poll or a redraw with the same value publishes nothing. Every row of the panel shares this
    /// model and the session's one `viewing`, so the first row's call does the work and the rest are no-ops.
    func saw(_ viewing: String?) {
        var s = state
        if s.saw(viewing) { state = s }
    }
}

/// #2052: what a Shells row needs past its text: the live local session, the dch id Stop names (nil: a monitor dch
/// could not pair, no Stop) and the output file (nil: not given or not a clean absolute path).
struct XrayShellRef: Equatable, Sendable {
    let key: AgentSessionKey
    let id: String?
    let output: String?
    /// The command as shown (OutsideText), for "Stop <command>".
    let command: String
    /// #3291: false: this Mac's dch, or the name, has no Stop for a session of another Mac.
    var stops = true
    /// Stop is offered (the row is only ever built for a live session): dch can name the shell.
    var stoppable: Bool { id != nil && stops }
}

/// #2204 QA n1: the bottom lists' opener, Equatable on the panel it calls. A closure never compares equal, so the one
/// each XrayBottomView body built re-ran every list that reads it, past its Equatable wrapper, at each divider drag tick
/// and theme publish. The panel is read at the click (weak: the opener keeps no closed panel alive).
struct XrayBottomOpener: Equatable {
    weak var panel: XrayPanelModel?
    nonisolated static func == (a: Self, b: Self) -> Bool { a.panel === b.panel }
    @MainActor func callAsFunction(_ u: URL) { panel?.openSessionLink(u) }
    /// #2052: a Shells row's Stop, through the panel read at the click.
    @MainActor func stop(_ key: AgentSessionKey, _ id: String) async -> String? {
        guard let panel else { return "the drawer closed" }
        if AgentWindowModel.isFar(key) {   // #3291
            if let gone = panel.farList.gone(shell: id) { return gone }
            defer { panel.farList.ask() }
            return await panel.stopShell(key, id)
        }
        return await panel.stopShell(key, id)
    }
    /// #2053: an Agents row's switch, through the panel read at the click.
    @MainActor func view(_ key: AgentSessionKey, _ id: String?) async -> XrayAgentView {
        guard let panel else { return .refused("the drawer closed") }
        if AgentWindowModel.isFar(key) {   // #3291
            if let gone = panel.farList.gone(agent: id) { return .refused(gone) }
            defer { panel.farList.ask() }
            return await panel.viewAgent(key, id)
        }
        return await panel.viewAgent(key, id)
    }
}

private struct XrayBottomOpenKey: EnvironmentKey { static var defaultValue: XrayBottomOpener? { nil } }

extension EnvironmentValues {
    /// #2204: the bottom lists' link opener (XrayBottomView sets the panel's openURL seam; nil: rows stay plain text).
    var xrayBottomOpen: XrayBottomOpener? {
        get { self[XrayBottomOpenKey.self] }
        set { self[XrayBottomOpenKey.self] = newValue }
    }
}

/// #2146: a bottom tab's rows (nil: `unknown`, []: `empty`), then a quiet `footer`. #2207 (operator): the footer is
/// pinned to the pane's bottom edge under a hairline, outside the scrolling rows, so it stays while they scroll; the
/// rows or the empty line take the space above it (no footer under `unknown`, as before).
struct XrayBottomList: View {
    /// Tests only: called on each body evaluation (#2204 QA n1).
    @MainActor static var bodyProbe: (() -> Void)?
    let symbol: String
    let lines: [XrayBottomLine]?
    let empty: String
    let unknown: String
    var footer: String? = nil
    /// #2053: a row above the others while there are any (the Agents tab's Main).
    var lead: XrayBottomLine? = nil
    /// #2396 amend (audit): the lead's row is kept, blank, while there is none, so Main coming or going (dch's `viewing`
    /// moving) moves no row under it.
    var leadSlot = false
    /// #2403: the PRs tab's footer (its status age and Refresh, XrayPRStatusRow); nil: the plain footer line.
    var status: XrayPRStatusRow? = nil
    @Environment(\.xrayBottomOpen) var open

    var body: some View {
        let _ = Self.bodyProbe?()
        VStack(spacing: 0) {
            if let lines, !lines.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let lead { item(lead) } else if leadSlot { Color.clear.frame(height: sz(XrayText.rowHeight)).accessibilityHidden(true) }
                        ForEach(lines) { l in item(l) }
                    }
                        .font(Neon.font(XrayText.row))
                        .padding(.horizontal, sz(10)).padding(.vertical, sz(XrayText.pad))
                }
            } else {
                // #2222: the Agents tab's Main row stays above the empty line while a subagent view is shown
                if let lead, lines != nil {
                    item(lead).font(Neon.font(XrayText.row)).padding(.horizontal, sz(10)).padding(.top, sz(XrayText.pad))
                }
                XrayBottomEmpty(text: lines == nil ? unknown : empty)
            }
            // #2396: the footer is always there at its height (blank while there is none), so the PRs merged line
            // coming moves nothing. #2403: the top drawer's footer line (XrayFooterLine, same look and height); `status`
            // (the PRs tab's) draws it with its Refresh at the right end
            Rectangle().fill(XrayInk.stroke).frame(height: 1)
            Group {
                if let status { status } else { XrayFooterLine(updating: false, lines: [], resting: footerItems) }
            }
                .padding(.horizontal, sz(10))
        }
    }

    /// The footer's resting item (Agents: "N finished"): `footer` while there are rows to count (none under `unknown`).
    var footerItems: [XrayFooterItem] { lines == nil ? [] : XrayFooterItem.resting(footer, XrayFooterItem.finished) }

    @ViewBuilder func item(_ l: XrayBottomLine) -> some View {
        if let sh = l.shell { XrayShellRow(shell: sh, label: line(l)) }   // #2052
        else if let a = l.agent, let open, let sw = open.panel?.agentSwitch { XrayAgentRow(ref: a, label: line(l), open: open, sw: sw) }   // #2053
        else { row(l) }
    }

    /// #2204: a row with a url is a plain button (one click, no confirm) with the pointing hand, its help the detail (a PR's
    /// title); without one, or with no opener, the read-only line.
    @ViewBuilder func row(_ l: XrayBottomLine) -> some View {
        if let url = l.url {
            XrayPRRow(l: l, url: url, list: self, merge: XrayAutoMerge.shared)   // #2204 link, #2223 auto-merge
        } else {
            HStack(spacing: sz(4)) {
                line(l).modifier(XrayCopyMenu(copy: l.copy))
                if !l.badges.isEmpty { XrayAutoMergeMarkView(mark: nil) }   // #2309: a PR row's empty auto-merge column
            }
        }
    }

    static let copyMenuID = "xray.pr.copy"

    /// #2051: through Pasteboard.swift (a private pasteboard under XCTest), never the system pasteboard directly.
    static func copy(_ text: String) {
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(text, forType: .string)
    }

    /// #2265: `tip` (a PR link's title) is the help of the line's texts only, never its badges'.
    func line(_ l: XrayBottomLine, tip: String = "") -> some View {
        HStack(spacing: sz(6)) {
            Image(systemName: symbol).foregroundStyle(XrayInk.textSecondary).accessibilityHidden(true)
            Text(verbatim: l.title).foregroundStyle(l.quiet ? XrayInk.textSecondary : XrayInk.textPrimary).lineLimit(1).truncationMode(.tail).layoutPriority(1).help(tip)
            if !l.detail.isEmpty { Text(verbatim: l.detail).foregroundStyle(XrayInk.textSecondary).lineLimit(1).truncationMode(.tail).help(tip) }
            Spacer(minLength: sz(4))
            if !l.badges.isEmpty { XrayPRBadges(badges: l.badges, stale: l.stale, quiet: l.quiet) }   // #2051; #2229 dim; #2265 stale help
            if let label = l.label { Text(verbatim: label).foregroundStyle(XrayInk.textSecondary).lineLimit(1).fixedSize() }
            if let age = l.age { Text(verbatim: age).monospacedDigit().foregroundStyle(XrayInk.textSecondary).lineLimit(1).fixedSize() }
        }
        .frame(height: sz(XrayText.rowHeight))   // #1956's one row height
        .accessibilityElement(children: .combine)
        .accessibilityValue(l.axValue)   // #2229: a stale PR row says its status age
    }
}

/// #2146: the session's live subagents (running and background, the rule its header count uses), newest first; the
/// finished ones as a count.
struct XrayBottomAgents: View, Equatable {
    static let empty = "No running subagents"
    static let unknown = "Subagents are not known here: a remote session, or a dch before 1.195."
    let lines: [XrayBottomLine]?
    let finished: Int
    /// #2053: the Main row (back to the session's own view); nil: no switching here. #2222: offered while any subagent
    /// row is clickable, or dch's `viewing` names a subagent; with no `viewing` from dch, a whenAway row that shows only
    /// while Prosper's own last switch left a subagent shown (XrayAgentSwitch.shows). `viewing` "main": none.
    let main: XrayBottomLine?
    /// #2396 amend (audit): Main can come here (a Claude session): its row is kept while it is not offered.
    let mainSlot: Bool
    /// #3291: another Mac's says why.
    let unknownText: String

    /// #2053: a click switches Claude Code's view only for a Claude session (dch gives `subagents` on Claude rows only;
    /// Codex excluded by name too). The session here is always live and local (XrayBottomLists.session).
    static func switchable(_ s: AgentSession) -> Bool { s.subagents != nil && s.agent != "codex" }
    /// #2053: a row a click switches to: a running subagent with an id (dch's `--view-agent` refuses a background,
    /// done or failed one as not_listed). #2221: and not one dch 1.232.0 says ran in the foreground (`run_in_background`
    /// false: never in /tasks, so always refused); unknown (nil, an older dch) stays clickable as before. #2419: and a
    /// background one (its turn ended, waiting on its `shells` running shells) when `background`: the session's main is
    /// idle and its dch master is at or above XrayAgentRef.backgroundSwitchDch, or #2430: its master is at or above
    /// XrayAgentRef.backgroundBusySwitchDch (below that dch answers a busy main "busy").
    static func viewable(_ a: DchSubagent, shells: Int = 0, background: Bool = false) -> Bool {
        !a.id.isEmpty && a.runInBackground != false && (a.state == "running" || (background && a.state == "background" && shells > 0))
    }

    init(_ s: AgentSession?, now: TimeInterval) {
        unknownText = Self.unknown
        guard let s, let all = s.subagents else { (lines, finished, main, mainSlot) = (nil, 0, nil, false); return }
        let switching = Self.switchable(s)
        mainSlot = switching
        let master = DchCommand.masterVersion(s.version)
        let busy = s.state == .working, midTurn = DchCommand.isAtLeast(master, XrayAgentRef.busySwitchDch)
        // #2419: from 1.283.0 on an idle main; #2430: from 1.284.0 on a busy one too
        let background = DchCommand.isAtLeast(master, XrayAgentRef.backgroundSwitchDch)
            && (!busy || DchCommand.isAtLeast(master, XrayAgentRef.backgroundBusySwitchDch))
        let live = all.filter(\.live)
        finished = all.count - live.count
        // #2418: oldest started first (Claude Code's HUD launch order); an unknown start last; ties keep dch's order
        let order = live.enumerated().sorted { a, b in
            guard let x = a.element.started else { return b.element.started == nil && a.offset < b.offset }
            guard let y = b.element.started else { return true }
            return x != y ? x < y : a.offset < b.offset
        }
        let rows: [XrayBottomLine] = order.map { i, a in
            let shells = s.shells.filter { $0.agent == .some(.some(a.id)) }.count
            let label = a.state == "background" ? "background" + (a.id.isEmpty || shells == 0 ? "" : " · \(AgentSidebar.Count.shells.words(shells))") : nil
            let title = OutsideText.shown(a.type.isEmpty ? "agent" : a.type, max: 60), detail = OutsideText.shown(a.description, max: 160)
            return XrayBottomLine(id: "\(i) \(a.id)", title: title, detail: detail, label: label,
                                  age: XrayBottomLists.age(a.started, now: now),
                                  agent: switching && Self.viewable(a, shells: shells, background: background)
                                    // #2419: a background row is clickable on an idle main (dch >= 1.283.0), #2430: or a busy one (>= 1.284.0): never #2318's hold or its read-only view
                                    ? XrayAgentRef(key: s.key, id: a.id, name: detail.isEmpty ? title : detail, viewing: s.viewing,
                                                   busy: busy, switchesBusy: midTurn,
                                                   transcript: a.state == "running" ? XrayAgentRef.transcript(s.transcriptPath, id: a.id) : nil)
                                    : nil)
        }
        lines = rows
        // #2419: Main follows any clickable row, by the rows' own rule (a background one included)
        let viewable = rows.contains { $0.agent != nil }, away = s.viewing.map { $0 != "main" }
        main = switching && (viewable || away != false)
            ? XrayBottomLine(id: "main", title: "Main", detail: "the session's own view",
                             agent: XrayAgentRef(key: s.key, id: nil, name: "Main", viewing: s.viewing, whenAway: !viewable && away == nil,
                                                 busy: busy, switchesBusy: midTurn)) : nil
    }

    nonisolated static func == (a: Self, b: Self) -> Bool { a.lines == b.lines && a.finished == b.finished && a.main == b.main && a.mainSlot == b.mainSlot && a.unknownText == b.unknownText }

    var body: some View {
        let _ = XrayBottomLists.bodyProbe?("agents")
        XrayBottomList(symbol: AgentSidebar.Count.agents.symbol, lines: lines, empty: Self.empty, unknown: unknownText,
                       footer: finished > 0 ? "\(finished) finished" : nil, lead: main, leadSlot: mainSlot)
    }
}

/// #2146: the session's running shells (dch's `shells`), newest first as dch gives them.
struct XrayBottomShells: View, Equatable {
    static let empty = "No running shells"
    static let unknown = "Shells are not known here: a remote or ended session."
    let lines: [XrayBottomLine]?
    /// #3291: another Mac's says why.
    let unknownText: String

    init(_ s: AgentSession?, now: TimeInterval) {
        unknownText = Self.unknown
        lines = s.map { s in
            s.shells.map { sh in
                // #2052: the id is the process (pid and start), not the index, so a row keeps its open output and Stop
                // confirm when a newer shell arrives above it
                XrayBottomLine(id: "\(sh.pid) \(sh.started) \(sh.id ?? "")", title: (sh.monitor ? "Monitor: " : "") + OutsideText.shown(sh.command),
                               detail: sh.description.map { OutsideText.shown($0) } ?? "", label: sh.background ? "background" : nil,
                               age: XrayBottomLists.age(sh.started, now: now),
                               shell: XrayShellRef(key: s.key, id: sh.id, output: sh.output, command: OutsideText.shown(sh.command)))
            }
        }
    }

    nonisolated static func == (a: Self, b: Self) -> Bool { a.lines == b.lines && a.unknownText == b.unknownText }

    var body: some View {
        let _ = XrayBottomLists.bodyProbe?("shells")
        XrayBottomList(symbol: AgentSidebar.Count.shells.symbol, lines: lines, empty: Self.empty, unknown: unknownText)
    }
}

/// #2053: a clickable Agents row (a running subagent, or Main): one click switches Claude Code's own view through dch;
/// a spinner while it runs (nothing animates otherwise), an eye on the view shown (#2222: dch's `viewing` when it says,
/// else Prosper's last switch), dch's answer under the row it was about.
struct XrayAgentRow<Label: View>: View {
    let ref: XrayAgentRef
    let label: Label
    let open: XrayBottomOpener
    @ObservedObject var sw: XrayAgentSwitchModel

    var body: some View {
        let t = ref.target, st = sw.state, shown = st.view(ref.viewing)   // #2222: dch's viewing over the last switch
        if st.shows(ref) {
            VStack(alignment: .leading, spacing: 0) {
                Button { run() } label: {
                    HStack(spacing: sz(4)) {
                        Group {
                            if st.pending == t { ProgressView().controlSize(.mini) }
                            else if shown == t { Image(systemName: "eye").font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary) }
                            else { Color.clear }
                        }
                        .frame(width: sz(12)).accessibilityHidden(true)
                        label
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(ref.axLabel)
                .accessibilityValue(st.pending == t ? "Switching" : shown == t ? "Shown" : "")
                .accessibilityAddTraits(.isButton)
                if st.last == t, let line = st.line {
                    Text(verbatim: line).font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary).lineLimit(1)
                        .padding(.leading, sz(16))
                }
                // #2318: the subagent's own transcript, read-only and live, while its switch waits for the turn's end
                if st.live == t, let path = ref.transcript { XrayAgentLive(path: path).padding(.leading, sz(16)).padding(.bottom, sz(4)) }
                else if st.live == t, let id = ref.id, AgentWindowModel.isFar(ref.key) {   // #3291: over dch, no path
                    XrayFarText(open, id: id, agent: true).padding(.leading, sz(16)).padding(.bottom, sz(4))
                }
            }
            .onChange(of: ref.viewing, initial: true) { _, v in sw.saw(v) }   // #2233: on appear too (moved while closed)
            .onChange(of: ref.busy) { sw.busyChanged(ref, go) }   // #2318: the queued switch runs at the turn's end
        }
    }

    func run() { sw.click(ref, go) }

    /// The dch switch (`--view-agent`) for this row, through the panel read when it runs.
    var go: @MainActor () async -> XrayAgentView {
        let open = open, key = ref.key, id = ref.id
        return { await open.view(key, id) }
    }
}

/// #2052: a Shells row's Stop: one inline confirm (no alert or sheet), then dch's answer in the row. Pure, so the flow is
/// tested without a view.
struct XrayShellStop: Equatable {
    enum Phase: Equatable { case idle, confirming, stopping, stopped, failed(String), unanswered }
    private(set) var phase = Phase.idle
    /// #3291: the session is another Mac's.
    var far = false
    /// The confirm's lifetime: past it (or Esc, or Cancel) the button returns.
    static let confirmFor: Duration = .seconds(5)

    /// Stop pressed: the confirm (again after a failure).
    mutating func ask() {
        switch phase {
        case .idle, .failed, .unanswered: phase = .confirming
        case .confirming, .stopping, .stopped: break
        }
    }
    mutating func cancel() { if phase == .confirming { phase = .idle } }
    /// The confirm's Stop: true when the verb runs now (once: a second press while it runs does nothing).
    mutating func confirm() -> Bool {
        guard phase == .confirming else { return false }
        phase = .stopping
        return true
    }
    /// dch's answer: nil stopped, `stopShellNoAnswer` unanswered (never "Couldn't stop"), else its reason.
    mutating func finish(_ reason: String?) {
        guard phase == .stopping else { return }
        phase = reason.map { $0 == AgentWindowModel.stopShellNoAnswer ? .unanswered : .failed($0) } ?? .stopped
    }
    /// The row's line under the command; nil while idle or confirming.
    var line: String? {
        switch phase {
        case .idle, .confirming: nil
        case .stopping: "Stopping…"
        case .stopped: "Stopped"
        case .failed(let why): "Couldn't stop: \(why)"
        case .unanswered: far ? AgentWindowModel.farSilence : AgentWindowModel.stopShellNoAnswer
        }
    }
}

/// #2052: the tail of a shell's `.output` file for its open row: at most `maxBytes` from the end, decoded lossily, escape
/// sequences and every unseen scalar dropped (OutsideText), at most `maxLines` lines. Read off main.
enum XrayShellTail {
    static let maxBytes = 8192
    static let maxLines = 12
    static let unavailable = "Output not available"
    static let empty = "No output yet"

    /// The last bytes of `path` (at most `max`); nil unless a regular file (never a symbolic link, FIFO or device)
    /// that opens without blocking.
    nonisolated static func bytes(_ path: String, max: Int = maxBytes) -> [UInt8]? { tail(path, max: max)?.bytes }

    /// bytes(_:max:) and `cut`: the read starts past the file's first byte (its first line may be cut), from the file's
    /// size, never from the count read (#2318 n1: a file exactly `max` long is whole).
    nonisolated static func tail(_ path: String, max: Int) -> (bytes: [UInt8], cut: Bool)? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }   // nothing else is ever opened
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size >= 0 else { return nil }   // swapped since lstat
        let n = Int(min(st.st_size, off_t(max))), start = st.st_size - off_t(n)
        var buf = [UInt8](repeating: 0, count: n)
        let got = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, n, start) }
        guard got >= 0 else { return nil }
        return (Array(buf.prefix(got)), start > 0)
    }

    /// The shown text of `path`'s tail; nil: unavailable (the row says so).
    nonisolated static func read(_ path: String) -> String? {
        bytes(path).map(text)
    }

    /// #3291: the shown text of a tail's bytes, at most the last maxBytes.
    nonisolated static func text(_ b: [UInt8]) -> String {
        var s = String(decoding: b, as: UTF8.self)
        if b.count == maxBytes, let nl = s.unicodeScalars.firstIndex(of: "\n") {   // a cut first line (CRLF is one Character: scalars)
            s = String(s.unicodeScalars[s.unicodeScalars.index(after: nl)...])
        }
        // on scalars: String treats "\r\n" as one Character, so a Character split on "\n" never sees a CRLF
        var lines = stripEscapes(s).unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { l in
            // CRLF: the one "\r" before the newline ends the line, it redraws nothing (#2220)
            let l = l.last == "\r" ? l.dropLast() : l
            // a carriage return redraws the line: what a terminal shows is the text after the last one
            return OutsideText.shown(String(String.UnicodeScalarView(l.split(separator: "\r", omittingEmptySubsequences: false).last ?? [])), max: 300)
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    /// Drops ESC sequences: CSI (`ESC [` to its final byte), OSC (`ESC ]` to BEL or `ESC \`) and two-scalar escapes.
    /// One pass over the (bounded) text.
    nonisolated static func stripEscapes(_ s: String) -> String {
        var out = String.UnicodeScalarView(), it = s.unicodeScalars.makeIterator()
        while let u = it.next() {
            guard u == "\u{1B}" else { out.append(u); continue }
            guard let k = it.next() else { break }
            if k == "[" {
                while let c = it.next(), !(0x40...0x7E).contains(c.value) {}
            } else if k == "]" {
                var prev: Unicode.Scalar = " "
                while let c = it.next(), c != "\u{07}", !(prev == "\u{1B}" && c == "\\") { prev = c }
            }
        }
        return String(out)
    }
}

/// #2052: one Shells row: a click shows its output's tail (read only while open, again at each list refresh); with a
/// dch id, Stop with its inline confirm.
struct XrayShellRow<Label: View>: View {
    let shell: XrayShellRef
    let label: Label
    @Environment(\.xrayBottomOpen) var open
    @State private var expanded = false
    @State private var stop = XrayShellStop()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: sz(6)) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: sz(4)) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(Neon.font(XrayText.small))
                            .foregroundStyle(XrayInk.textSecondary).accessibilityHidden(true)
                        label
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(expanded ? "Hides its recent output" : "Shows its recent output")
                if shell.stoppable, open != nil { stopControl }
            }
            if let line = stop.line {
                Text(verbatim: line).font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary).lineLimit(1)
                    .padding(.leading, sz(18))
            }
            if expanded, AgentWindowModel.isFar(shell.key) {   // #3291: over dch, no path
                XrayFarText(open, id: shell.id, agent: false).padding(.leading, sz(18)).padding(.bottom, sz(4))
            } else if expanded { XrayShellOutput(path: shell.output).padding(.leading, sz(18)).padding(.bottom, sz(4)) }
        }
    }

    @ViewBuilder var stopControl: some View {
        switch stop.phase {
        case .confirming:
            HStack(spacing: sz(4)) {
                Text(verbatim: "Stop \(OutsideText.shown(shell.command, max: 24))?").foregroundStyle(XrayInk.textPrimary).lineLimit(1)
                Button("Stop") { run() }.accessibilityLabel("Stop \(shell.command)")
                Button("Cancel") { stop.cancel() }
            }
            .controlSize(.small)
            .onExitCommand { stop.cancel() }
            // one sleep for this confirm (cancelled when it ends), never a poll
            .task { try? await Task.sleep(for: XrayShellStop.confirmFor); stop.cancel() }
        case .stopping, .stopped:
            EmptyView()
        case .idle, .failed, .unanswered:
            Button("Stop") { stop.ask() }.controlSize(.small).accessibilityLabel("Stop \(shell.command)")
        }
    }

    func run() {
        guard let id = shell.id, let open, stop.confirm() else { return }
        let key = shell.key
        stop.far = AgentWindowModel.isFar(key)   // #3291
        Task { @MainActor in stop.finish(await open.stop(key, id)) }
    }
}

/// #2052: an open Shells row's output: "Reading…" until the first read, then the tail (monospaced, selectable), or the
/// honest unavailable line. Re-read off main at each island list publish while shown: no timer of its own.
struct XrayShellOutput: View {
    let path: String?
    @State private var text: String??   // nil: the first read is in flight; .some(nil): unavailable
    @State private var reads = 0

    var body: some View {
        Group {
            if path == nil {
                line(XrayShellTail.unavailable)
            } else if let text {
                if let text {
                    Text(verbatim: text.isEmpty ? XrayShellTail.empty : text)
                        .font(.system(size: sz(XrayText.small), design: .monospaced)).foregroundStyle(XrayInk.textPrimary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    line(XrayShellTail.unavailable)
                }
            } else {
                XrayLoadingLine(text: XrayPanelModel.reading)
            }
        }
        .onReceive(Self.refreshes) { _ in reads += 1 }
        .task(id: reads) {
            guard let path else { return }
            let r = await Task.detached(priority: .utility) { XrayShellTail.read(path) }.value
            if !Task.isCancelled { text = .some(r) }
        }
    }

    func line(_ s: String) -> some View {
        Text(verbatim: s).font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary)
    }

    /// The island list's publishes after the current one (the drawer's lists' own refresh); none without an island.
    @MainActor static var refreshes: AnyPublisher<Void, Never> {
        AgentIslandController.shared.store.map { $0.$sessions.dropFirst().map { _ in () }.eraseToAnyPublisher() } ?? Empty().eraseToAnyPublisher()
    }
}

/// #2318: a subagent's transcript tail as one-line texts: its prompt and answers, and each tool call as `→ Tool: arg`.
/// Bounded: at most `maxBytes` from the end (XrayShellTail.bytes: a regular file only), whole lines only, the last
/// `maxLines` shown. Read off main.
enum XrayAgentTail {
    static let maxBytes = 128 << 10
    static let maxLines = 30
    /// Only for a file with no record at all (#2318 h1).
    static let empty = "No messages yet"
    /// Records, none shown in the tail (tool results, thinking, or one record longer than maxBytes) and nothing on screen.
    static let hidden = "The latest output is not shown here (tool results, thinking or a very long record)"
    /// The input field a tool call is shown by, the first present.
    static let argKeys = ["description", "command", "file_path", "pattern", "path", "url", "query", "prompt", "subject"]

    /// A read: the shown lines (the last maxLines), and `records`: the file holds a record, shown or not, whole or cut.
    struct Tail: Equatable, Sendable { var lines: [String]; var records: Bool }

    /// nil: unavailable (no such regular file yet).
    nonisolated static func read(_ path: String) -> Tail? {
        XrayShellTail.tail(path, max: maxBytes).map(of)
    }

    /// #3291: what a tail's bytes show; `cut`: they begin inside the file.
    nonisolated static func of(_ t: (bytes: [UInt8], cut: Bool)) -> Tail {
        var d = t.bytes[...], out: [String] = [], records = t.cut
        if t.cut { d = d.firstIndex(of: 0x0A).map { d[($0 + 1)...] } ?? [] }   // the cut first line; no newline: one record over maxBytes
        for l in d.split(separator: 0x0A) where !l.isEmpty {
            records = true
            for item in TranscriptDecoder.decode(line: Data(l), cap: 400).items { if let t = text(item) { out.append(t) } }
        }
        return Tail(lines: Array(out.suffix(maxLines)), records: records)
    }

    /// The lines to show after a read, given those shown before: records but nothing showable keep a non-empty list on
    /// screen, else say so (`hidden`); [] (the view's `empty`) only for a file with no record; nil: unavailable.
    nonisolated static func shown(_ r: Tail?, before: [String]?) -> [String]? {
        guard let r else { return nil }
        guard r.lines.isEmpty, r.records else { return r.lines }
        if let before, !before.isEmpty { return before }
        return [hidden]
    }

    nonisolated static func text(_ item: DecodedEntry.Item) -> String? {
        func one(_ s: String) -> String? {
            let t = OutsideText.shown(s.split(whereSeparator: \.isNewline).joined(separator: " "), max: 200)
            return t.trimmingCharacters(in: .whitespaces).isEmpty ? nil : t
        }
        switch item {
        case .block(.user(let c), _): return one(c.text).map { "› " + $0 }
        case .block(.assistant(let c), _): return one(c.text)
        case .toolUse(_, let name, let input):
            let arg = argKeys.lazy.compactMap { input[$0] as? String }.first { !$0.isEmpty }
            return one(name + (arg.map { ": " + $0 } ?? "")).map { "→ " + $0 }
        case .toolResult(_, let r) where r.isError: return one(r.text.text).map { "✗ " + $0 }
        default: return nil
        }
    }
}

/// #2318: a subagent's read-only live view: a kqueue watch on its transcript (and the island's list refreshes, for a file
/// made after the view opened); each change is one read off main (a burst coalesced), the result published here.
@MainActor final class XrayAgentLiveModel: ObservableObject {
    /// nil: the first read is in flight; .some(nil): unavailable.
    @Published private(set) var lines: [String]?? = nil
    let path: String
    /// Tests only: reads finished.
    private(set) var reads = 0
    private var watch: TranscriptWatch?
    private var task: Task<Void, Never>?
    private var again = false
    /// A burst of writes inside this wait is one read.
    var settle: Duration = .milliseconds(150)

    init(path: String) { self.path = path }

    /// A change: one read at a time; a change during a read runs one more after it.
    func refresh() {
        if watch == nil { watch = TranscriptWatch(path: path) { [weak self] in self?.refresh() } }
        guard task == nil else { again = true; return }
        let path = path, settle = settle, first = reads == 0
        task = Task { [weak self] in
            if !first { try? await Task.sleep(for: settle) }
            let r = await Task.detached(priority: .utility) { XrayAgentTail.read(path) }.value
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            self.reads += 1
            let next = XrayAgentTail.shown(r, before: self.lines ?? nil)
            if self.lines != .some(next) { self.lines = .some(next) }
            if r == nil { self.watch = nil }   // gone or not made yet: watch again on the next refresh
            if self.again { self.again = false; self.refresh() }
        }
    }
    func stop() { task?.cancel(); task = nil; watch = nil }
}

struct XrayAgentLive: View {
    @StateObject private var m: XrayAgentLiveModel
    init(path: String) { _m = StateObject(wrappedValue: XrayAgentLiveModel(path: path)) }

    var body: some View {
        Group {
            if let lines = m.lines {
                if let lines {
                    Text(verbatim: lines.isEmpty ? XrayAgentTail.empty : lines.joined(separator: "\n"))
                        .font(.system(size: sz(XrayText.small), design: .monospaced)).foregroundStyle(XrayInk.textPrimary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(verbatim: XrayShellTail.unavailable).font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary)
                }
            } else {
                XrayLoadingLine(text: XrayPanelModel.reading)
            }
        }
        .onAppear { m.refresh() }
        .onDisappear { m.stop() }
        .onReceive(XrayShellOutput.refreshes) { _ in m.refresh() }
    }
}

/// #2146: the session's pull requests from its meta: each open one as repo#N, then the merged count (the meta keeps no
/// merged links). #2204: a row with an allowlisted pullURL opens it. #2051: its status badges and Copy repo#N.
struct XrayBottomPRs: View, Equatable {
    static let empty = "No pull requests"
    static let noneOpen = "No open pull requests"
    static let unknown = "Pull requests are not known here: a remote or ended session."
    /// #2200: a live session whose meta has no `prs` object (no meta, or the kit's dch-bridge off): unknown, never "No …".
    static let unreported = "Pull requests not reported by this session yet"
    let lines: [XrayBottomLine]?
    let merged: Int
    /// The line while `lines` is nil.
    let unknownText: String
    /// #2395 (operator 2026-12-04, "it says always even when fresh"): the footer's age text, whatever the age: "Status
    /// from just now" under `justNow`, "Status from 7m ago" past it; nil (the item left out) while no read is known.
    let status: String?
    /// #2395: the Refresh button's session; nil for a remote or ended one (its slot stays, empty).
    let refresh: XrayPRRefresh.Target?

    /// #2229: a status read older than this dims its badges (and says its age on each row).
    static let staleAfter: TimeInterval = 300
    /// #2395: a status read younger than this is "just now".
    static let justNow: TimeInterval = 60

    /// #2395: the footer's age text for the kit's last status read (`checked`, epoch seconds) at `now`; nil when no read
    /// is known (an older kit, no good read yet). A `checked` ahead of `now` (clock skew) is "just now".
    static func statusLine(_ checked: Int?, now: TimeInterval) -> String? {
        guard let checked else { return nil }
        let at = TimeInterval(checked)
        if now - at < justNow { return "Status from just now" }
        return XrayTaskRow.age(Date(timeIntervalSince1970: at), now: Date(timeIntervalSince1970: now)).map { "Status from \($0.short) ago" }
    }

    /// #2229: the age of the kit's last status read (`checked`, epoch seconds) at `now`, once it is past `staleAfter`;
    /// nil when fresh or unknown (an older kit, no good read yet): badges as they are (#2395: the row says the age anyway).
    static func statusAge(_ checked: Int?, now: TimeInterval) -> (short: String, spoken: String)? {
        guard let checked else { return nil }
        let at = TimeInterval(checked)
        guard now - at > staleAfter else { return nil }
        return XrayTaskRow.age(Date(timeIntervalSince1970: at), now: Date(timeIntervalSince1970: now))
    }

    /// #2699: under each PR found in the session's transcript (dch has none on record).
    static let fromTranscript = "From the session's transcript"

    /// #2699: the open session's transcript PR links, only when dch does not know its PRs (no `prs` object: hasPRs
    /// false, or no meta at all) and there is at least one. A known list, an empty one included, is dch's answer.
    static func fallback(_ s: AgentSession?, _ transcript: [URL]?) -> [URL]? {
        guard let s, s.meta?.hasPRs != true, let transcript, !transcript.isEmpty else { return nil }
        return transcript
    }

    init(_ s: AgentSession?, now: TimeInterval = Date().timeIntervalSince1970, transcript: [URL]? = nil) {
        merged = max(0, s?.meta?.merged ?? 0)
        unknownText = s == nil ? Self.unknown : Self.unreported
        refresh = XrayPRRefresh.Target(s)
        let checked = s?.meta.flatMap { $0.hasPRs ? $0.checked : nil }
        let age = Self.statusAge(checked, now: now)   // #2229: once per list; the dim, only past staleAfter
        status = Self.statusLine(checked, now: now)   // #2395: the row's text, at any age
        lines = Self.fallback(s, transcript).map(Self.transcriptLines) ?? s?.meta.flatMap { (m) -> [XrayBottomLine]? in
            guard m.hasPRs else { return nil }
            return m.openPRs.enumerated().compactMap { i, pr in
                pr.label.map { XrayBottomLine(id: "\(i) \($0)", title: OutsideText.shown($0, max: 120),
                                              detail: OutsideText.shown(pr.title, max: 160), url: pr.pullURL,
                                              badges: XrayPRBadge.of(pr), copy: pr.copyText, stale: age?.spoken) }   // #2051, #2229
            }
        }
    }

    /// #2699: dch does not know: the transcript's links, plain rows (no status, no badges), each opening its PR.
    static func transcriptLines(_ found: [URL]) -> [XrayBottomLine] {
        found.enumerated().compactMap { i, u in
            let pr = PRLinks.pr(u)
            return pr.label.map { XrayBottomLine(id: "\(i) \($0)", title: OutsideText.shown($0, max: 120), detail: fromTranscript,
                                                 url: pr.pullURL, badges: [], copy: pr.copyText) }
        }
    }

    /// #2395: `status` moves on its own now (a fresh read's minutes), and `refresh` holds `checked`, which ends the
    /// Refresh button's spin.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.lines == b.lines && a.merged == b.merged && a.unknownText == b.unknownText && a.status == b.status && a.refresh == b.refresh
    }

    var body: some View {
        let _ = XrayBottomLists.bodyProbe?("prs")
        // #2403 (operator 2026-12-05): no row above the list: the merged count, the status age and Refresh are its footer
        let note = lines != nil && merged > 0 ? AgentSidebar.Count.merged.words(merged) : nil
        XrayBottomList(symbol: AgentSidebar.Count.open.symbol, lines: lines, empty: merged > 0 ? Self.noneOpen : Self.empty, unknown: unknownText,
                       footer: note, status: XrayPRStatusRow(status: status, refresh: refresh, note: note))
            .task { await XrayAutoMerge.shared.probe() }   // #2223: gh looked up off main when the tab shows, until found
    }
}

/// #2395 (operator 2026-12-04, "it moves the state up and down … it will also serve as the row with the refresh button at
/// the end on right"): the PRs tab's status line (#2403: its footer), drawn in every state at one height from the first frame: the status
/// age (blank while none is known), then the Refresh arrow in a slot of fixed size at the right end, empty while there
/// is no button (a remote or ended session, no live `prs.refresh` command). So neither the text nor the button coming
/// moves a row or reflows the text. QA v1216 F2: a failed Refresh says why in place of the status text (one line,
/// truncated, its full text in the help), same font and height.
/// #2403 (operator 2026-12-05): no longer a row above the list: the PRs list's footer (XrayBottomList.status), the same
/// XrayFooterLine as every other tab's in both drawers: a failed Refresh's text, else the merged count and the age.
struct XrayPRStatusRow: View {
    let status: String?
    let refresh: XrayPRRefresh.Target?
    /// #2403: the list's own footer note (the merged count), before the age.
    var note: String? = nil
    @ObservedObject var model = XrayPRRefresh.shared
    /// The Refresh slot's side (scaled), the button's or its empty frame's. #2403: 12, within the footer's height (the
    /// placeholder line's, about 14 at 1.0), so the button never makes the footer taller.
    static let slot: CGFloat = 12, slotWidth: CGFloat = 18

    /// The footer's items: a failed Refresh's text (left, while it lasts), then the merged count and the status age
    /// (right); none: blank.
    var items: [XrayFooterItem] { footerLine.items }

    var footerLine: XrayFooterLine<EmptyView> {
        XrayFooterLine(updating: false, lines: refresh.flatMap { model.failure($0) }.map { [$0] } ?? [],
                       resting: XrayFooterItem.resting(note, AgentSidebar.Count.merged.symbol) + XrayFooterItem.resting(status, XrayFooterItem.age))
    }

    var body: some View {
        let action: XrayPRFooterAction? = refresh.flatMap { t in
            model.shows(t) ? .refresh(model, t) : model.blocked(t) ? .needsAccess : nil
        }
        let l = footerLine
        XrayFooterLine(updating: false, lines: l.lines, resting: l.resting, action: action)
    }
}

/// #2403: the PRs footer's right end: the Refresh button in its slot, or (a live kit without System Access, the
/// operator's 2026-12-05 case) a short note saying why there is none, the help naming where to grant it.
enum XrayPRFooterAction: View {
    case refresh(XrayPRRefresh, XrayPRRefresh.Target)
    case needsAccess

    var body: some View {
        switch self {
        case let .refresh(model, t):
            // a little wider than the glyph for the pointer, never taller than the line
            XrayPRRefreshButton(model: model, target: t).frame(width: sz(XrayPRStatusRow.slotWidth), height: sz(XrayPRStatusRow.slot))
                .layoutPriority(4)   // #2405: never shrinks
        case .needsAccess:
            // #2405 (QA r2): an item like the others (lock and text), not fixedSize: cut at the tail down to its lock
            XrayFooterLine<EmptyView>.plain(.access).layoutPriority(2)
        }
    }
}

/// The drawer over `pane`, drawn only while its panel is open for the session the pane shows.
struct XrayDrawer: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var panels = XrayPanels.shared   // #2093: docked and the gate; the pane's open state comes by `slot`
    @ObservedObject var width: XrayDrawerWidth   // #2486: its band's (XrayBandSites.widthBand)
    @ObservedObject var bottom = XrayBottomPane.shared   // #2066
    @ObservedObject var split = XraySplit.bottom   // #2458: the bottom dock's height
    @ObservedObject var quakeTop = XraySplit.quakeTop   // #2521: Quake's height, per band
    @ObservedObject var quakeBottom = XraySplit.quakeBottom
    @ObservedObject private var slot: XrayPanels.Slot
    @Environment(\.xraySidebarFull) private var sidebarFull
    /// #2458: the sites the XrayDock around this drawer resolved (its site's height known); nil: none above.
    @Environment(\.xrayDrawn) private var dockDrawn
    /// #2521: the window's drag model, which keeps Quake's frame for the window's click-away rule (nil: no window).
    @Environment(\.xrayDockDrag) private var dockDrag
    let pane: UUID
    let target: XrayTarget?
    /// #2457: the sidebar's dock (XraySidebarDock) draws this one: the sidebar's width, no width handle, no shade.
    let sidebar: Bool
    /// #2483: the apart slot (XrayBandSites.apart): the bottom band alone, on its own site; false: the primary slot.
    let apart: Bool

    /// #2486: `widthBand`: whose width it takes and its handle writes (XrayBandSites.widthBand).
    init(pane: UUID, target: XrayTarget?, sidebar: Bool = false, apart: Bool = false, widthBand: XrayBand = .top) {
        (self.pane, self.target, self.sidebar, self.apart) = (pane, target, sidebar, apart)
        _slot = ObservedObject(wrappedValue: XrayPanels.shared.slot(pane))
        _width = ObservedObject(wrappedValue: XrayDrawerWidth.of(widthBand))
    }

    /// #2055, #2458, #2521: the drawer at `at` takes room beside the terminal (no shade over it): right and left as the
    /// Settings toggle says (XrayPanels.docked), the sidebar's and the bottom always; Quake never, whatever the toggle says
    /// (operator 2026-12-10: "it disregards this and always is overflowing").
    static func docked(_ at: XrayPlacement, setting: Bool, sidebar: Bool) -> Bool {
        if at == .quake { return false }
        return setting || sidebar || at == .bottom   // #2458: the bottom never floats over the panes
    }

    /// #2521: Quake's shadow on the terminal under it.
    static var quakeShade: LinearGradient { LinearGradient(colors: [.black.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom) }

    /// #2483: the band the primary drawer at `at` does not draw (hidden, or drawn on another site); nil: both here.
    static func alone(_ sites: XrayBandSites, at: XrayPlacement, hidden: XrayBand?) -> XrayBand? {
        sites.draws(.bottom, at: at) ? hidden : .bottom
    }

    var body: some View {
        let _ = XrayPaneProbe.count("drawer", pane)
        // #2457: drawn by the site of the placement in force only (the main area's sites and the sidebar's dock both mount
        // one). #2458: the main area's placements (right, bottom, left) are one tree: a move changes paddings, frames and
        // alignments only, so the panel's views (tab, scroll, filter) are kept. #2483: per band; this slot's site.
        let sites = sidebar || dockDrawn == nil
            ? XrayBandSites.of(top: panels.topPlacement, bottom: panels.bottomPlacement, hidden: bottom.hiddenBand,
                               sidebarFull: sidebar || sidebarFull)
            : dockDrawn ?? XrayBandSites()
        if let at = apart ? sites.apart : sites.primary, sidebar == (at == .sidebar), let p = panels.open[pane], p.target == target {
            let docked = Self.docked(at, setting: panels.docked, sidebar: sidebar)
            // #2483: the primary slot's band left out (hidden, or apart); the apart slot draws the bottom band alone
            let alone: XrayBand? = apart ? .top : Self.alone(sites, at: at, hidden: bottom.hiddenBand)
            let hideTop = alone == .top
            let quake = at == .quake   // #2521: wide and short, from the pane's top: the bands side by side as the bottom's
            let row = at == .bottom || quake   // #2458: the bands side by side
            let edge = at.edge
            let rowSplit = quake ? (sites.quakeBand == .top ? quakeTop : quakeBottom) : split
            GeometryReader { g in
                let height = row ? XraySplit.height(rowSplit.fraction, in: g.size.height) : g.size.height
                let w = sidebar || row ? g.size.width : XrayDrawerWidth.width(stored: width.points, offered: g.size.width)
                // #2458: side by side, the bottom band's share of the width (a hidden band: the other takes it all).
                // #2472: a folded band keeps a narrow column, the other takes the rest
                let bottomWidth = !row ? w : Self.bottomColumn(w, hidden: alone, topFolded: bottom.topCollapsed,
                                                                  bottomFolded: bottom.collapsed)
                Group {
                    if apart {   // #2483: the bottom band alone, the drawer's whole size; no top band mounted here
                        XrayBottomView(panel: p, target: target, store: AgentIslandController.shared.store, total: height, alone: true,
                                       far: target?.host == nil ? nil : XrayPanels.model(pane))
                            .modifier(AgentPaneProbe(kind: "xray-bottom"))   // tests only (nil probe: nothing)
                    } else {
                        XrayPanelView(panel: p, folded: bottom.topCollapsed)   // #2332: folded, its strip alone
                            .environment(\.xrayAlone, alone)   // #2486: its X hides the top alone when the bottom is not here
                            .modifier(AgentPaneProbe(kind: "xray-top"))   // #2475: tests only, the top band's frame (nil probe: nothing)
                            // #2457: hidden, kept mounted (its tab, scroll and filter survive) but not drawn, hit or read
                            .opacity(hideTop ? 0 : 1).allowsHitTesting(!hideTop).accessibilityHidden(hideTop).disabled(hideTop)
                            // #2066: the content makes room for the settled pane; a drag's preview draws over it. #2458: side by
                            // side, for the bottom band's column instead. #2475: hidden, no room is made: padded to nothing, the
                            // top's own minimum size overflowed the drawer, which centred it and pushed the band over it off
                            // (down in a column, right side by side). #2483: the bottom band elsewhere, none either
                            .padding(.bottom, row || hideTop || alone == .bottom ? 0 : bottom.drawn(bottom.settled, in: height))
                            .padding(.trailing, row && !hideTop ? bottomWidth : 0)
                            .overlay(alignment: row ? .trailing : .bottom) {
                                if alone != .bottom {   // #2457
                                    XrayBottomView(panel: p, target: target, store: AgentIslandController.shared.store, total: height, column: row,
                                                   far: target?.host == nil ? nil : XrayPanels.model(pane))
                                        .frame(width: row ? bottomWidth : nil)
                                        .modifier(AgentPaneProbe(kind: "xray-bottom"))   // #2475: tests only (nil probe: nothing)
                                        .overlay(alignment: .leading) { if row && !hideTop { Rectangle().fill(XrayInk.stroke).frame(width: 1) } }
                                }
                            }
                    }
                }
                    .modifier(XrayIslandScheme())   // #2041: off, the dark scheme for its native controls
                    .frame(width: w, height: height)
                    .modifier(AgentPaneProbe(kind: "xray"))   // tests only (nil probe: nothing)
                    .background(XrayInk.surface)   // #2041: on, lifted off the terminal; #2144: off, the island black, the hairline sets it apart
                    // #1760: a card goes beside the drawer, never over it; #2472: on the side its edge leaves free
                    .background(XrayDrawerFrame(edge: sidebar ? nil : edge))
                    // #2041: the outline on the terminal side, and a soft shadow cast onto the terminal (a gradient strip, no blur pass)
                    // #2458: the terminal side is the placement's edge's opposite (left: trailing; bottom: top)
                    .overlay(alignment: XrayDock.alignment(edge.opposite)) {
                        if !sidebar { Rectangle().fill(XrayInk.edge).frame(width: row ? nil : 1, height: row ? 1 : nil) }
                    }
                    // #2055: docked, nothing is under it: no shade
                    .overlay(alignment: XrayDock.alignment(edge.opposite)) {
                        if quake {   // #2521: over the terminal, the shadow falls below it
                            XrayDrawer.quakeShade.frame(height: sz(8)).offset(y: sz(8)).allowsHitTesting(false)
                        } else if !docked {
                            (at == .left ? XrayDrawer.leftShade : XrayDrawer.shade).frame(width: sz(8))
                                .offset(x: at == .left ? sz(8) : -sz(8)).allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: XrayDock.alignment(edge.opposite)) {
                        // #2457: the sidebar's own width; #2458: the bottom's height divider; #2521: Quake's, on its lower
                        // edge (a drag down makes it taller)
                        if row { XraySplitHandle(split: rowSplit, total: g.size.height, label: "X-ray height", down: quake) }
                        else if !sidebar { handle(offered: g.size.width, left: at == .left) }
                    }
                    // #2521: the window's click-away rule reads Quake's frame (its own coordinates: the content's, top-left)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { if quake { dockDrag?.quakeFrame = $0 } }
                    .onChange(of: quake) { _, q in if !q { dockDrag?.quakeFrame = nil } }   // moved off Quake
                    .onDisappear { if quake { dockDrag?.quakeFrame = nil } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: XrayDock.alignment(edge))
            }
        }
    }

    /// #2472: a folded band's column side by side (its strip, the tab names and the chevron, on one line).
    static var foldedColumn: CGFloat { sz(160) }

    /// #2458: the bottom band's width when the bands sit side by side in a drawer `w` wide: half; a hidden band gives the
    /// other all of it. #2472: a folded band keeps foldedColumn (never over half) and the other takes the rest.
    static func bottomColumn(_ w: CGFloat, hidden: XrayBand?, topFolded: Bool, bottomFolded: Bool) -> CGFloat {
        let w = max(0, w), half = (w / 2).rounded(), narrow = min(half, foldedColumn)
        if let hidden { return hidden == .bottom ? 0 : w }
        if topFolded { return w - narrow }
        return bottomFolded ? narrow : half
    }

    /// #2041: the soft shadow the drawer casts onto the terminal on its leading side.
    static var shade: LinearGradient { LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .leading, endPoint: .trailing) }
    /// #2458: docked left, the shadow falls on its trailing side.
    static var leftShade: LinearGradient { LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .trailing, endPoint: .leading) }

    /// #1473: a few points of hit area on the leading edge (the 1 pt line stays the visual). The cursor is set while the
    /// pointer moves over it, as the split dividers do (no push or pop to unbalance when the drawer closes under it).
    /// #2458: `left`, the handle is the trailing edge: a drag right widens it.
    func handle(offered: CGFloat, left: Bool = false) -> some View {
        Color.clear.frame(width: sz(5)).contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.resizeLeftRight.set() } else if !width.dragging { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { width.dragged(by: left ? -$0.translation.width : $0.translation.width, offered: offered) }
                .onEnded { _ in
                    width.ended()
                    NSCursor.arrow.set()   // a drag can end off the handle: no later hover end to restore it
                })
            .onTapGesture(count: 2) { width.reset() }
            .accessibilityElement()
            .accessibilityLabel("X-ray width")
            // the drawn width (bounded by the space offered), never the stored value: that is outside data and Int( could trap
            .accessibilityValue("\(Int(XrayDrawerWidth.width(stored: width.points, offered: offered) / ThemeRuntime.scale)) points")
            .accessibilityAdjustableAction { d in
                width.dragged(by: d == .increment ? -sz(20) : sz(20), offered: offered)
                width.ended()
            }
    }
}

/// #2055: a mount site's drawer. Docked (XrayPanels.docked, the default): the content gives up the drawer's width on its
/// trailing side, so the terminal there shrinks and reflows through its own resize path; overlay: drawn over the content as
/// before (#1351). The room is made for XrayDrawerWidth.settled: during a drag the drawer previews over the terminal and the
/// terminal resizes once, at the drag's end. `on` (from the content's size; compact panes: false): no drawer at all.
/// `drawer` false: the content draws the drawer itself (the pane area, so its question card stays over it), in the room.
struct XrayDock: ViewModifier {
    @ObservedObject var panels = XrayPanels.shared   // #2093: docked and the gate; the pane's open state comes by `slot`
    @ObservedObject var width = XrayDrawerWidth.shared
    @ObservedObject var bottomWidth = XrayDrawerWidth.bottomBand   // #2486: the bottom band's own drawer
    @ObservedObject var split = XraySplit.bottom   // #2458
    @ObservedObject private var slot: XrayPanels.Slot
    @Environment(\.xraySidebarFull) private var sidebarFull
    let pane: UUID
    let target: XrayTarget?
    let drawer: Bool
    let on: @MainActor (CGSize) -> Bool
    @State private var size: CGSize = .zero

    init(pane: UUID, target: XrayTarget?, drawer: Bool = true, on: @escaping @MainActor (CGSize) -> Bool) {
        (self.pane, self.target, self.drawer, self.on) = (pane, target, drawer, on)
        _slot = ObservedObject(wrappedValue: XrayPanels.shared.slot(pane))
    }

    /// The trailing room the content gives up: docked and open for the session shown, the drawer's settled width as drawn
    /// in `offered` (XrayDrawerWidth.width's bounds), never more than its `share` of `offered`: the terminal keeps 40% of the
    /// pane even where the drawer's minimum is wider (a narrow pane: the drawer covers the rest, as overlay did); else 0.
    static func inset(open: Bool, docked: Bool, settled: CGFloat, offered: CGFloat, scale: CGFloat = ThemeRuntime.scale) -> CGFloat {
        open && docked ? min(XrayDrawerWidth.width(stored: settled, offered: offered, scale: scale), offered * XrayDrawerWidth.share) : 0
    }

    /// #2458: the bottom dock's room: open, the split's settled height in a site `offered` tall (XraySplit.height's
    /// bounds: the panes keep the minimum); else 0. Always docked: XrayPanels.docked is not read.
    static func bottomInset(open: Bool, settled: CGFloat, offered: CGFloat) -> CGFloat {
        open ? XraySplit.height(settled, in: offered) : 0
    }

    /// #2458: the room for the drawer at `at` in a site of `size`: its edge and length (the sidebar: none here).
    static func room(_ at: XrayPlacement, open: Bool, docked: Bool, width settledWidth: CGFloat, split settledSplit: CGFloat,
                     size: CGSize) -> XrayRoom {
        switch at {
        case .right, .left:
            XrayRoom(edge: at.edge, length: inset(open: open, docked: docked, settled: settledWidth, offered: size.width))
        case .bottom: XrayRoom(edge: .bottom, length: bottomInset(open: open, settled: settledSplit, offered: size.height))
        case .sidebar: XrayRoom()
        case .quake: XrayRoom()   // #2521: over the terminal, whatever `docked` says: no room
        }
    }

    /// #2483: the rooms for every pane-area site in `sites` (the sidebar's takes none here): each as `room(at)` would; with
    /// a drawer on both sides, each side's in half the width (the terminal keeps its share of each half). #2486: each side
    /// drawer's own band's width (XrayBandSites.widthBand: `bottomWidth` for the bottom band's; nil: `settledWidth`).
    static func room(_ sites: XrayBandSites, open: Bool, docked: Bool, width settledWidth: CGFloat, bottomWidth: CGFloat? = nil,
                     split settledSplit: CGFloat, size: CGSize) -> XrayRoom {
        let main = sites.main
        let half = main.contains(.left) && main.contains(.right)
        var r = XrayRoom()
        for at in main {
            let w = sites.widthBand(at: at) == .bottom ? bottomWidth ?? settledWidth : settledWidth
            let one = room(at, open: open, docked: docked, width: w, split: settledSplit,
                           size: half ? CGSize(width: size.width / 2, height: size.height) : size)
            switch at {
            case .left: r.leading = one.length
            case .right: r.trailing = one.length
            case .bottom: r.bottom = one.length
            case .sidebar, .quake: break
            }
        }
        return r
    }

    /// #2483: the site's offered size, less what the other drawers there take, for the drawer at `at`: a side, the other
    /// side's half (both sides drawn); the bottom, between the side rooms.
    static func drawerInsets(_ at: XrayPlacement, sites: XrayBandSites, room: XrayRoom, width: CGFloat) -> EdgeInsets {
        let main = sites.main
        let half = main.contains(.left) && main.contains(.right) ? max(0, width / 2) : 0
        switch at {
        case .left: return EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: half)
        case .right: return EdgeInsets(top: 0, leading: half, bottom: 0, trailing: 0)
        case .bottom: return EdgeInsets(top: 0, leading: room.leading, bottom: 0, trailing: room.trailing)
        case .sidebar: return EdgeInsets()
        // #2521: the site's full width, less the side rooms (a docked side drawer stays uncovered)
        case .quake: return EdgeInsets(top: 0, leading: room.leading, bottom: 0, trailing: room.trailing)
        }
    }

    /// #2458: the alignment that puts a view on `edge`.
    static func alignment(_ edge: Edge) -> Alignment {
        switch edge {
        case .leading: .leading
        case .trailing: .trailing
        case .top: .top
        case .bottom: .bottom
        }
    }

    func body(content: Content) -> some View {
        let _ = XrayPaneProbe.count("dock", pane)
        let shown = on(size)
        // #2457: in the sidebar, the drawer takes no room here (the overlay's XrayDrawer draws nothing either). #2458: the
        // bottom needs the site's height (unknown before the first measure: it fits)
        // #2483: per band (XrayBandSites): up to two drawers here, each with its room
        let sites = XrayBandSites.of(top: panels.topPlacement, bottom: panels.bottomPlacement, hidden: panels.hiddenBand,
                                     sidebarFull: sidebarFull, height: size.height > 0 ? size.height : .infinity)
        let open = shown && target != nil && panels.open[pane]?.target == target
        let room = Self.room(sites, open: open, docked: panels.docked, width: width.settled, bottomWidth: bottomWidth.settled,
                             split: split.settled, size: size)
        content
            // #2458: fixed paddings whose lengths move: the content's identity kept
            .padding(.leading, room.leading).padding(.trailing, room.trailing).padding(.bottom, room.bottom)
            .environment(\.xrayDockRoom, room)
            .environment(\.xrayDrawn, sites)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size = $0 }   // the whole site, room included: no loop
            .overlay {
                if shown && drawer { XrayDrawers(pane: pane, target: target, room: room, width: size.width).environment(\.xrayDrawn, sites) }
            }
    }
}

/// #2483: a pane-area site's drawers: the primary slot (today's one drawer) and, while the bands are apart there, the
/// bottom band's own; each in the site less the other drawers' room (XrayDock.drawerInsets). `header`: a side drawer that
/// takes no room (over the panes) starts that far down (the pane area's top row's headers).
struct XrayDrawers: View {
    /// The sites the XrayDock around resolved (nil: none above: the primary drawer alone resolves its own).
    @Environment(\.xrayDrawn) private var drawn
    let pane: UUID
    let target: XrayTarget?
    let room: XrayRoom
    /// The site's width (its rooms included).
    let width: CGFloat
    var header: CGFloat = 0

    var body: some View {
        let sites = drawn ?? XrayBandSites()
        ZStack {
            drawer(sites.primary, sites, apart: false)
            if let at = sites.apart, at != .sidebar { drawer(at, sites, apart: true) }
        }
    }

    func drawer(_ at: XrayPlacement?, _ sites: XrayBandSites, apart: Bool) -> some View {
        let at = at ?? .right
        return XrayDrawer(pane: pane, target: target, apart: apart, widthBand: sites.widthBand(at: at))
            .padding(XrayDock.drawerInsets(at, sites: sites, room: room, width: width))
            .padding(.top, at == .bottom || room.length(at: at) > 0 ? 0 : header)
    }
}

/// #2055: the room an XrayDock gave its drawer. #2458: on the placement's edge (right: trailing; left: leading; bottom).
/// #2483: a room on each edge at once (the bands docked apart: left and right, or a side and the bottom).
struct XrayRoom: Equatable {
    /// What it takes off the leading side (the content starts that far in), the trailing side and the bottom.
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
    var bottom: CGFloat = 0

    /// One room on `edge` (the top takes none: no placement docks there).
    init(edge: Edge = .trailing, length: CGFloat = 0) {
        switch edge {
        case .leading: leading = length
        case .trailing: trailing = length
        case .bottom: bottom = length
        case .top: break
        }
    }

    init(leading: CGFloat, trailing: CGFloat, bottom: CGFloat) { (self.leading, self.trailing, self.bottom) = (leading, trailing, bottom) }

    /// One room's edge (the leading's, then the bottom's, else trailing) and every room's total: the one-room readers'.
    var edge: Edge { leading > 0 ? .leading : bottom > 0 ? .bottom : .trailing }
    var length: CGFloat { leading + trailing + bottom }
    /// What the room takes off the site's width and height.
    var width: CGFloat { leading + trailing }
    var height: CGFloat { bottom }
    /// The room on `p`'s edge (the sidebar: none here).
    func length(at p: XrayPlacement) -> CGFloat {
        switch p {
        case .left: leading
        case .right: trailing
        case .bottom: bottom
        case .sidebar, .quake: 0
        }
    }

    /// `r` without the room (a click in the drawer is in no pane).
    func inset(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX + leading, y: r.minY, width: max(0, r.width - width), height: max(0, r.height - height))
    }
}

extension Edge {
    /// #2458: the other side (a drawer's terminal side).
    var opposite: Edge {
        switch self {
        case .leading: .trailing
        case .trailing: .leading
        case .top: .bottom
        case .bottom: .top
        }
    }
}

/// #2457: the sidebar dock's height, one for every window, remembered per Mac (Preferences.xraySidebarFraction) as a
/// fraction of the sidebar's height; 1/3 unless dragged. Drawn clamped (height) so neither the list nor the dock goes
/// under `minimum`; a drag is live (the sidebar list and the drawer relayout, no terminal) and stored once at its end.
/// #2458: one model for both vertical splits, by `key`: the sidebar's (`sidebar`) and the pane area's bottom dock
/// (`bottom`, Preferences.xrayDockBottomFraction, a fraction of the pane area's height: the panes make room for `settled`).
@MainActor
final class XraySplit: ObservableObject {
    /// #2521: `quake`, Quake's height per band (Preferences.xrayQuakeFraction), a fraction of the pane's height.
    enum Key: Equatable { case sidebar, bottom, quake(XrayBand) }
    static let sidebar = XraySplit(.sidebar)
    static let bottom = XraySplit(.bottom)
    static let quakeTop = XraySplit(.quake(.top))
    static let quakeBottom = XraySplit(.quake(.bottom))
    static let standard: CGFloat = 1.0 / 3
    /// #2521: Quake's height unless dragged (Warp's drop-down: about 40% of the pane).
    static let quakeStandard: CGFloat = 0.4
    /// The fraction unless dragged, and after a double-click: Quake's own, else `standard`.
    static func initial(_ key: Key) -> CGFloat {
        if case .quake = key { return quakeStandard }
        return standard
    }
    var initial: CGFloat { Self.initial(key) }
    /// What the session list and the dock each keep at the least.
    static var minimum: CGFloat { sz(120) }
    let key: Key
    @Published private(set) var fraction: CGFloat
    /// The fraction and the drawn height when the drag began; nil between drags. Published: ended() clears it, and the
    /// bottom dock's panes read `settled` (#2055: they resize once, at the drag's end).
    @Published private var start: (fraction: CGFloat, height: CGFloat)?
    var dragging: Bool { start != nil }
    /// #2458: the stored fraction as it was when the drag began (the fraction between drags): what the panes make room for.
    var settled: CGFloat { start?.fraction ?? fraction }

    init(_ key: Key) {
        self.key = key
        fraction = Self.stored(key).map { CGFloat($0) } ?? Self.initial(key)
    }

    static func stored(_ key: Key) -> Double? {
        switch key {
        case .sidebar: EngineSettings.current.xraySidebarFraction
        case .bottom: EngineSettings.current.xrayDockBottomFraction
        case let .quake(b): EngineSettings.current.xrayQuakeFraction(b)
        }
    }

    private func store(_ v: Double?) {
        switch key {
        case .sidebar: Preferences.xraySidebarFraction = v
        case .bottom: Preferences.xrayDockBottomFraction = v
        case let .quake(b): Preferences.setXrayQuakeFraction(b, v)
        }
    }

    /// #2458: a site `total` tall has room for the dock and what it splits from (each `minimum`); not finite: unknown, fits.
    static func fits(_ total: CGFloat, minimum: CGFloat = XraySplit.minimum) -> Bool {
        !total.isFinite || total >= 2 * minimum
    }

    /// The dock's height in a sidebar `total` tall: `fraction` of it, at least `minimum`, leaving the list at least
    /// `minimum`; a sidebar too short for both: half each. Not finite or not positive: none.
    static func height(_ fraction: CGFloat, in total: CGFloat, minimum: CGFloat = XraySplit.minimum) -> CGFloat {
        guard total.isFinite, total > 0 else { return 0 }
        guard total >= 2 * minimum else { return total / 2 }
        let f = fraction.isFinite ? fraction : standard
        return min(max(total * f, minimum), total - minimum)
    }

    /// The divider moved `dy` points since the drag began (down is positive: the dock shorter).
    func dragged(by dy: CGFloat, in total: CGFloat) {
        guard total > 0, total.isFinite, dy.isFinite else { return }
        let from = start?.height ?? Self.height(fraction, in: total)
        if start == nil { start = (fraction, from) }
        fraction = Self.height((from - dy) / total, in: total) / total
    }

    /// The drag is over: the fraction is written once.
    func ended() {
        guard start != nil else { return }
        start = nil
        store(Double(fraction))
    }

    /// The double-click: 1/3 again (#2521: Quake's 40%), the key removed.
    func reset() {
        start = nil
        fraction = initial
        store(nil)
    }
}

/// #2457: the divider of a vertical XraySplit (the sidebar dock's top edge; #2458: the bottom dock's): a few points of hit
/// area (the 1 pt line stays the visual), the cursor set while the pointer is over it; a drag is live and stored at its end,
/// a double-click resets.
struct XraySplitHandle: View {
    @ObservedObject var split: XraySplit
    let total: CGFloat
    let label: String
    /// #2521: the divider is the split's lower edge (Quake's): a drag down makes it taller.
    var down = false

    /// The split's `dragged(by:)` for a drag `dy` points down: an upper edge's as is, a lower edge's (`down`) negated.
    static func dy(_ translation: CGFloat, down: Bool) -> CGFloat { down ? -translation : translation }

    var body: some View {
        Color.clear.frame(height: sz(5)).contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.resizeUpDown.set() } else if !split.dragging { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { split.dragged(by: Self.dy($0.translation.height, down: down), in: total) }
                .onEnded { _ in
                    split.ended()
                    NSCursor.arrow.set()   // a drag can end off the handle: no later hover end to restore it
                })
            .onDisappear { split.ended() }   // gone mid-drag: its gesture never ends
            .onTapGesture(count: 2) { split.reset() }
            .accessibilityElement()
            .accessibilityLabel(label)
            // the drawn height (clamped), never the stored value: that is outside data and Int( could trap
            .accessibilityValue("\(Int(XraySplit.height(split.fraction, in: total) / ThemeRuntime.scale)) points")
            .accessibilityAdjustableAction { d in
                split.dragged(by: d == .increment ? -sz(20) : sz(20), in: total)
                split.ended()
            }
    }
}

/// #2457: the bottom of the window's Full sidebar, under the session list: the focused pane's drawer (both bands, or
/// the one shown) at XraySplit.sidebar's height, its top edge the divider, while the placement is the sidebar and the
/// drawer is open for the session shown; else nothing (the list takes the whole sidebar).
struct XraySidebarDock: View {
    @ObservedObject var panels = XrayPanels.shared
    @ObservedObject var split = XraySplit.sidebar
    @ObservedObject private var slot: XrayPanels.Slot
    let pane: UUID
    let target: XrayTarget?
    /// The sidebar's height (the list's and the dock's).
    let total: CGFloat

    init(pane: UUID, target: XrayTarget?, total: CGFloat) {
        (self.pane, self.target, self.total) = (pane, target, total)
        _slot = ObservedObject(wrappedValue: XrayPanels.shared.slot(pane))
    }

    /// The dock is drawn: the sidebar placement and the drawer open for the session shown.
    static func shows(placement: XrayPlacement, open: XrayTarget?, target: XrayTarget?) -> Bool {
        placement == .sidebar && target != nil && open == target
    }

    /// #2483: the slot the sidebar hosts: the primary drawer's site, else the apart one's (nil: neither is the sidebar).
    static func slot(_ sites: XrayBandSites) -> Bool? {
        sites.primary == .sidebar ? false : sites.apart == .sidebar ? true : nil
    }

    var body: some View {
        // #2483: per band; the dock is mounted only with the Full sidebar (AgentsWindow), so it is the sidebar's choice
        let sites = XrayBandSites.of(top: panels.topPlacement, bottom: panels.bottomPlacement, hidden: panels.hiddenBand, sidebarFull: true)
        let apart = Self.slot(sites)
        if Self.shows(placement: apart == nil ? .right : .sidebar, open: panels.open[pane]?.target, target: target) {
            XrayDrawer(pane: pane, target: target, sidebar: true, apart: apart ?? false)
                .environment(\.agentPaneID, pane)   // its links and probe: the focused pane's, as in the pane
                .frame(height: XraySplit.height(split.fraction, in: total))
                .overlay(alignment: .top) { Rectangle().fill(XrayInk.edge).frame(height: 1).allowsHitTesting(false) }
                .overlay(alignment: .top) { XraySplitHandle(split: split, total: total, label: "X-ray height in the sidebar") }
        }
    }
}

/// #2093 test seam: body passes of each pane's X-ray button, drawer and dock, keyed "<kind> <pane>"; #2124: and every
/// XrayTabStrip copy's, keyed "strip"; nil (the product): nothing counted, no key built.
enum XrayPaneProbe {
    @MainActor static var bodies: [String: Int]?
    @MainActor static func count(_ kind: String, _ pane: UUID) { bodies?["\(kind) \(pane)", default: 0] += 1 }
    /// #2869: a drawer list's row bodies, keyed "row <kind>".
    @MainActor static func row(_ kind: StaticString) { bodies?["row \(kind)", default: 0] += 1 }
}

private struct XrayDockRoomKey: EnvironmentKey { static let defaultValue = XrayRoom() }
private struct XrayDrawnKey: EnvironmentKey { static let defaultValue: XrayBandSites? = nil }
private struct XrayAloneKey: EnvironmentKey { static let defaultValue: XrayBand? = nil }
private struct XraySidebarFullKey: EnvironmentKey { static let defaultValue = false }
private struct XrayDockDragKey: EnvironmentKey { static let defaultValue: XrayDockDrag? = nil }

extension EnvironmentValues {
    /// #2459: the window's drawer-header drag (set by the window's split).
    var xrayDockDrag: XrayDockDrag? {
        get { self[XrayDockDragKey.self] }
        set { self[XrayDockDragKey.self] = newValue }
    }

    /// #2486: the band the drawer around leaves out (XrayDrawer.alone; nil: both bands there, or no drawer above).
    var xrayAlone: XrayBand? {
        get { self[XrayAloneKey.self] }
        set { self[XrayAloneKey.self] = newValue }
    }

    /// #2457: the window shows its Full sidebar, where XrayPlacement.sidebar draws the drawer (set by the window's split).
    var xraySidebarFull: Bool {
        get { self[XraySidebarFullKey.self] }
        set { self[XraySidebarFullKey.self] = newValue }
    }

    /// #2055: the room an XrayDock above gave its drawer (the pane area adds it back for its whole size). #2458: and its edge.
    var xrayDockRoom: XrayRoom {
        get { self[XrayDockRoomKey.self] }
        set { self[XrayDockRoomKey.self] = newValue }
    }

    /// #2458: the placement the XrayDock above resolved for its site (XrayPlacement.drawn with the site's height); nil: none.
    /// #2483: per band (XrayBandSites).
    var xrayDrawn: XrayBandSites? {
        get { self[XrayDrawnKey.self] }
        set { self[XrayDrawnKey.self] = newValue }
    }
}

/// #2055: a GeometryReader whose content also gets the room an XrayDock around it gave its drawer (read here, below the
/// modifier: the pane area's own environment is its parent's).
struct XrayDockGeometry<Content: View>: View {
    @Environment(\.xrayDockRoom) private var room
    @ViewBuilder let content: (GeometryProxy, XrayRoom) -> Content
    var body: some View { GeometryReader { content($0, room) } }
}

struct XrayPanelView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var panel: XrayPanelModel
    /// #2145: the bottom pane's Questions or Schedules list alone (no strip, no keys: the drawer's own view has them).
    var only: XrayTab?
    /// #2332: the top half folded (XrayBottomPane.topCollapsed): the strip alone, at the pane's topStrip height.
    var folded = false
    @FocusState private var filterFocus: XrayTab?   // #2090: the shown tab's field (kept tabs each have one)
    @State private var answerSpace = XrayAnswerSpace()   // #3078: what the open answer box takes of the Questions list
    @FocusState private var drawerFocus: Bool   // #2156: the drawer itself took focus (findPane: the top)
    /// #2486: the band its drawer leaves out (XrayDrawer.alone; nil: both bands there): the header's X hides the top alone.
    @Environment(\.xrayAlone) private var drawerAlone

    /// #2145: a bottom tab's line while the panel has none of its rows (or no panel).
    static func none(_ t: XrayBottomTab) -> String { t == .schedules ? "No schedules in this session." : "No questions in this session." }

    @ViewBuilder var body: some View {
        if let only {
            Group {
                // kept rows draw at once, as a kept top tab does (#1976)
                if panel.has(only) { rows(only) }
                else if !panel.loaded || panel.loading(only) { ProsperLoadingPane(text: XrayPanelModel.reading, xray: true) }   // #2182, #2183; #2205: the loader centred
                else { XrayBottomEmpty(text: panel.emptyLines(only).joined(separator: " \u{00B7} ")) }
            }
            // #2156: the bottom pane's own keys and focus, as the drawer's (its filter, never the top's)
            .onExitCommand { panel.escape(.bottom) }
            .onKeyPress { k in panel.key(k.characters, command: k.modifiers.contains(.command)) ? .handled : .ignored }
            .onChange(of: panel.bottomFilterFocused) { _, v in filterFocus = v ? only : nil }
            .onChange(of: filterFocus) { _, v in panel.bottomFilterFocused = v != nil }
        } else {
            drawer
        }
    }

    @ViewBuilder var drawer: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !folded {
                Rectangle().fill(XrayInk.stroke).frame(height: 1)
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .focusable()
        .focused($drawerFocus)
        .focusEffectDisabled()
        .onExitCommand { panel.escape(.top) }
        .onKeyPress { k in panel.key(k.characters, command: k.modifiers.contains(.command)) ? .handled : .ignored }
        .onChange(of: panel.filterFocused) { _, v in filterFocus = v ? panel.tab : nil }
        .onChange(of: filterFocus) { _, v in panel.filterFocused = v != nil }
        .onChange(of: drawerFocus) { _, v in if v { panel.noteFocus(.top) } }
    }

    /// The drawer's head: the strip row and (unfolded) the corpus line. #2396: the same height loaded or not, whatever
    /// the counts (XrayDrawerFixedLayoutTests measures it).
    @ViewBuilder var header: some View {
        // #2090: the titles once per body (they were counted in each strip copy); a copy redraws only when they change
        // #2182: tabs are always there; #2396: from the first frame (#2124: no count worked out while Reading…); #2392: none folded
        let strip = folded ? [] : XrayTabStrip.items(panel)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: sz(6)) {
                if folded {
                    XrayFoldedRow(top: panel)   // #2392: the names alone, dimmed (no strip, no count built)
                } else {
                    // Narrow: the counts go first, then the names scroll (design 3.1); capsule buttons ignore no UI scale.
                    // #2396: each count sits in a fixed slot (XrayPillText), so a variant's width is the drawer's alone:
                    // a count that comes or changes never flips the choice
                    if !strip.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            XrayTabStrip(items: strip, tab: panel.tab, counts: true, select: panel.select).equatable()
                            XrayTabStrip(items: strip, tab: panel.tab, counts: false, select: panel.select).equatable()
                            ScrollView(.horizontal, showsIndicators: false) {
                                XrayTabStrip(items: strip, tab: panel.tab, counts: false, select: panel.select).equatable()
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                XrayDrawerMenu(button: true, panel: panel, anchor: .top)   // #2457
                XrayFoldButton(top: true)   // #2332
                // #2486: the bottom band not in this drawer (hidden, or apart): the top's own X, which hides the top alone
                XrayCloseButton(panel: panel, band: drawerAlone == nil ? nil : .top)
            }
            .background { XrayDrawerMenu(button: false, panel: panel, band: .top) }   // #2457: a right-click on the header's empty space; #2485: its drag moves Context
            .padding(.horizontal, sz(10)).padding(.vertical, folded ? 0 : sz(6))
            .frame(height: folded ? XrayBottomPane.topStrip : nil)
            // #2403 (operator 2026-12-05): no reserved row under the strip; #1566's corpus label is the footer's resting
            // text (footerBar), so the strip is followed by the content as in the bottom pane
        }
    }

    @ViewBuilder var content: some View {
        if !panel.loaded {
            ProsperLoadingPane(text: XrayPanelModel.reading, xray: true)   // #2183; #2205: the loader centred in the pane
        } else {
            // #2090 (#2077 hotspot 7): every kept tab's list stays built, so a switch shows one that is there; the hidden
            // ones are invisible, take no click, no focus (disabled) and are not read by VoiceOver
            ZStack(alignment: .topLeading) {
                ForEach(panel.keptTabs, id: \.self) { t in
                    let on = t == panel.tab
                    XrayKeptList(on: on, rows: panel.has(t)) { if panel.has(t) { rows(t) } else { empty(t, on: on) } }.equatable()
                        .opacity(on ? 1 : 0).allowsHitTesting(on).disabled(!on).accessibilityHidden(!on)
                }
            }
        }
    }

    /// #2182: a top tab with no rows: "Reading…" until the open's reads answered, then its "No …" or "… unavailable".
    /// #2205: the shown tab's Reading… is the loader centred in the pane; a hidden kept tab's stays the plain line (opacity
    /// 0 does not stop a CA animation: never two loaders in one pane).
    @ViewBuilder func empty(_ t: XrayTab, on: Bool) -> some View {
        let lines = panel.emptyLines(t)
        if on && lines == [XrayPanelModel.reading] {
            ProsperLoadingPane(text: XrayPanelModel.reading, xray: true)
        } else {
            VStack(alignment: .leading, spacing: sz(4)) {
                ForEach(lines, id: \.self) { l in
                    if l == XrayPanelModel.reading { XrayLoadingLine(text: l) } else { faint(l) }   // #2183: the spinner with it
                }
            }
            .padding(sz(10)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// #2183: a tab's rows. #2396 (operator 2026-12-04): "Updating…" is drawn in the tab's fixed footer (footerBar), never
    /// above the list, so it coming or going moves no row.
    func rows(_ t: XrayTab) -> some View { list(t) }

    /// #2396: every tab's one footer line at one fixed height (XrayFooterLine): the spinner and "Updating…" while `t`
    /// is updating (XrayPanelModel.updating, #2183/#2259 unchanged), the tab's footer `lines`, and (#2403) at the right
    /// dch's corpus label (#1566, a shell's with its clear note), all at once; nothing: blank.
    /// #2405: `info`: the neutral notes (filter counts, "N not shown"), drawn with the info glyph, never the warning triangle.
    func footerBar(_ t: XrayTab, _ lines: [String], info: [XrayFooterItem] = []) -> some View {
        XrayFooterLine(updating: panel.updating(t), lines: lines, resting: XrayFooterItem.resting(panel.corpusLine, XrayFooterItem.corpus), info: info)
    }

    @ViewBuilder func list(_ t: XrayTab) -> some View {
        switch t {
        case .memory: memoryTab
        case .search: searchTab
        case .refs: refsTab
        case .prompts: promptsTab
        case .schedules: schedulesTab
        case .questions: questionsTab
        case .tasks: tasksTab
        }
    }

    var questionsTab: some View {   // #2230: the shown count from the lines drawn, as tasksTab
        let lines = panel.questionLines
        return taskList(lines, cols: panel.questionCols, filterLabel: "Filter questions", title: nil,
                        footer: panel.questionsFooter, info: XrayFooterItem.filters(panel.questionFilterNote(lines)), questions: true)
    }

    var tasksTab: some View {   // #1945, #1948: memoised on the model; one filter pass
        let lines = panel.taskLines   // #2227: the shown count from the lines drawn, no second filter pass
        return taskList(lines, cols: panel.taskCols, filterLabel: "Filter tasks", title: panel.listTitle,
                        footer: panel.footer,
                        info: XrayFooterItem.filters(panel.taskFilterNote(lines)) + XrayFooterItem.notices(panel.droppedNote))
    }

    /// The Tasks list; #1974: the Questions tab's too (its own lines, widths and filter label).
    /// #2024: the Questions list adds the Answer slot on every row (the button on Open rows) and the editor under the rows.
    func taskList(_ lines: [XrayTaskLine], cols: XrayTaskCols, filterLabel: String, title: XrayListTitle?, footer: [String],
                  info: [XrayFooterItem] = [], questions: Bool = false) -> some View {
        let answers = questions && panel.answerShown, tab: XrayTab = questions ? .questions : .tasks
        let space = questions && XrayAnswerSheet.shown(panel) ? answerSpace : XrayAnswerSpace()   // #3078
        return VStack(alignment: .leading, spacing: sz(4)) {
            TextField("Filter", text: $panel[filter: XrayPane(tab)])   // #2231: the drawing pane's own filter
                .font(Neon.font(XrayText.row))
                .focused($filterFocus, equals: tab)
                .accessibilityLabel(filterLabel)
                .modifier(XrayFieldBox())   // #3080
                .underAnswerBox(space.covers)   // #3078: in a short drawer
            if let t = title { listTitle(t) }   // #2227
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines) { l in
                        Group {
                            if let h = l.header, let open = l.fold, let g = l.group {   // #2232: a disclosure (Answered); #2240: Tasks' groups
                                Button { panel.toggleFold(XrayFold(tab, g)) } label: {
                                    HStack(spacing: sz(4)) {
                                        Image(systemName: open ? "chevron.down" : "chevron.right").font(Neon.font(XrayText.small))
                                            .foregroundStyle(XrayInk.textSecondary).accessibilityHidden(true)
                                        faint(h)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .padding(.top, sz(6))
                                .accessibilityAddTraits(.isHeader)
                                .accessibilityLabel(h)
                                .accessibilityValue(open ? "expanded" : "collapsed")
                                .accessibilityHint((open ? "Hides the " : "Shows the ") + (questions ? "answered questions" : g.lowercased() + " tasks"))
                            } else if let h = l.header {
                                faint(h).padding(.top, sz(6)).accessibilityAddTraits(.isHeader)
                            } else if let t = l.task {
                                XrayTaskRowView(row: XrayTaskRow(t, now: panel.now()), cols: cols,
                                                answer: answers && XrayPanelModel.isOpen(t) ? { panel.openAnswer(t) } : nil,
                                                answerSlot: answers) { panel.activate(t) }
                            }
                        }
                        .modifier(XrayScrollRow(panel: panel, id: l.id, tab: tab))   // #1979
                    }
                }
                .scrollTargetLayout()
            }
            // #2024: an inset, so opening the editor or a new status line moves no row (the list's bottom edge only)
            // #3078: the box itself is drawn over the pane (XrayAnswerSheet), so it can give way in a short drawer; the list
            // keeps the room it covers free under its last row
            .contentMargins(.bottom, space.inset, for: .scrollContent)
            .modifier(XrayAnchoredScroll(panel: panel, tab: tab, shown: .init(gen: panel.paneGen(tab), ids: lines.map(\.id))))   // #1972, #1979; #2231
            // #3078: a scroll view is never shorter than its margins, which would hold the list as tall as the box was while
            // the drawer is dragged shorter: the list takes the room there is
            .frame(minHeight: questions ? 0 : nil, maxHeight: questions ? .infinity : nil, alignment: .top)
            .anchorPreference(key: XrayAnswerListKey.self, value: .bounds) { questions ? $0 : nil }
            .underAnswerBox(space.covers)   // #3080
            footerBar(tab, footer, info: info)   // #2396
                .underAnswerBox(space.footer)   // #3080
        }
        .padding(sz(10))
        // #3078: the Questions pane is exactly the drawer's room, however short, so the box over it never hangs below
        .frame(minHeight: questions ? 0 : nil, maxHeight: questions ? .infinity : nil, alignment: .top)
        .overlayPreferenceValue(XrayAnswerListKey.self) { list in
            if questions, let list, XrayAnswerSheet.shown(panel) {
                GeometryReader { g in XrayAnswerSheet(panel: panel, pane: g.size, list: g[list], space: $answerSpace) }
            }
        }
        // #3078: Command-F while the box covers the filter: the ask ends, so the next one is a change again
        .onChange(of: panel.bottomFilterFocused) { _, v in if v, space.covers { panel.bottomFilterFocused = false } }
    }

    /// #1354: Prompts, newest first; the footer's counts and toggles (design 1.3, 3.10).
    var promptsTab: some View {
        let m = panel.prompts, lines = m.lines   // #1972: stable ids; #2090: memoised on the model
        return VStack(alignment: .leading, spacing: sz(4)) {
            TextField("Filter", text: $panel.filter)
                .font(Neon.font(XrayText.row))
                .focused($filterFocus, equals: .prompts)
                .accessibilityLabel("Filter prompts")
                .modifier(XrayFieldBox())   // #3080
            if m.rows.isEmpty { faint("No prompts shown") }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: sz(2)) {
                    ForEach(lines, id: \.id) { l in
                        XrayPromptRowView(row: XrayPromptRow(l.c), ordinalWidest: m.ordinalWidest) { panel.activate(l.c) }
                            .modifier(XrayScrollRow(panel: panel, id: l.id, tab: .prompts))   // #1979
                    }
                }
                .scrollTargetLayout()
            }
            .modifier(XrayAnchoredScroll(panel: panel, tab: .prompts, shown: .init(gen: panel.listGen, ids: m.ids)))   // #1972, #1979
            filterBar(panel.promptFooter(.prompts))
            footerBar(.prompts, panel.staleLine(.prompts) + panel.goneFooter)   // #1389: "host unreachable"; #2259; #2396
        }
        .padding(sz(10))
    }

    /// #1950: a tab's filters (Prompts: Automatic / Agent messages; #1955 Refs: files, commits and links), a bar of
    /// its own under the list (hairline above, chips with their counts inside, so no number sits in the ordinal column).
    @ViewBuilder func filterBar(_ chips: [XrayFilterChip]) -> some View {
        if !chips.isEmpty {
            Divider().overlay(XrayInk.stroke)
            HStack(spacing: sz(6)) {
                faint("Show")
                ForEach(chips, id: \.label) { XrayFilterChipView(chip: $0) }
            }
            .padding(.top, sz(2))
        }
    }

    /// #1355: the query runs on Return (never per keystroke, never polled); a hit does nothing yet (P8/P9).
    var searchTab: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            TextField("Search", text: $panel.query)
                .font(Neon.font(XrayText.row))
                .focused($filterFocus, equals: .search)
                .onSubmit { panel.runSearch() }
                .accessibilityLabel(panel.searchFieldLabel)
                .modifier(XrayFieldBox())   // #3080
            if panel.searchReading { XrayLoadingLine(text: XrayPanelModel.reading) }   // #2259: a new query, no hits yet
            if let s = panel.search {
                if s.hits.isEmpty && s.others.isEmpty { faint("No hits") }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: sz(4)) {
                        ForEach(s.moments(now: panel.now()), id: \.self) { faint($0) }   // #1611: first mentioned, latest
                        // #1823: every lazy row's id is unique in the stack (XrayRefPopover.keyed, as #1816): hits part 0, groups part 1
                        ForEach(XrayRefPopover.keyed(s.hits, part: 0), id: \.id) { r in
                            XraySearchRowView(row: XraySearchRow(r.e, now: panel.now()))
                        }
                        // #1611: the other sessions' groups in dch's order, each under its "also discussed in" header
                        ForEach(XrayRefPopover.keyed(s.others, part: 1), id: \.id) { gr in
                            let (gi, g) = (gr.id.row, gr.e)
                            let head = XraySearch.header(g, now: panel.now())
                            Button { _ = panel.openSession(g) } label: {
                                Text(verbatim: head).font(Neon.font(XrayText.row, weight: .semibold)).foregroundStyle(XrayInk.textPrimary)
                                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.top, sz(4))
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityLabel(head)
                            .accessibilityHint("Opens that session to the side")
                            ForEach(XrayRefPopover.keyed(g.hits, part: 1, block: gi), id: \.id) { h in
                                XraySearchRowView(row: XraySearchRow(h.e, now: panel.now()))
                            }
                        }
                    }
                }
            }
            // #2396 amend (audit): searchNote ("The search failed", too large, a bad query) comes with the shown hits kept
            // (takeSearch, runSearch): in the fixed footer, never above them
            footerBar(.search, (panel.searchNote.map { [$0] } ?? []) + panel.searchFooter,
                      info: XrayFooterItem.notices(panel.searchInfo))   // #2396, #2406
        }
        .padding(sz(10))
    }

    /// #1415: the Refs list; #1417: a row opens its card.
    var refsTab: some View {
        let complete = panel.refs?.complete ?? true
        let countW = panel.refCountWidest   // #1945, #1948
        let lines = panel.refLines   // #1972: keyed by the ref's text, not its place
        return VStack(alignment: .leading, spacing: sz(4)) {
            TextField("Filter", text: $panel.filter)
                .font(Neon.font(XrayText.row))
                .focused($filterFocus, equals: .refs)
                .accessibilityLabel("Filter refs")
                .modifier(XrayFieldBox())   // #3080
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines, id: \.id) { l in
                        XrayRefRowView(row: XrayRefRow(l.e, complete: complete, home: panel.home, cwd: panel.cwd()), countWidest: countW) { panel.openRef(l.e) }
                            .modifier(XrayScrollRow(panel: panel, id: l.id, tab: .refs))   // #1979
                    }
                }
                .scrollTargetLayout()
            }
            .modifier(XrayAnchoredScroll(panel: panel, tab: .refs, shown: .init(gen: panel.listGen, ids: lines.map(\.id))))   // #1972, #1979
            if let n = panel.refsEmpty { faint(n) }
            filterBar(panel.refsChips)
            footerBar(.refs, panel.refsFooter, info: XrayFooterItem.notices(panel.refsInfo))   // #2396, #2406
        }
        .padding(sz(10))
    }

    var memoryTab: some View {
        let (sessionW, ageW) = panel.memoryCols   // #1945, #1948
        let lines = panel.memoryLines   // #1972: one flat list of stable ids (#1823: unique in the lazy stack)
        return VStack(alignment: .leading, spacing: sz(4)) {
            TextField("Filter", text: $panel.filter)
                .font(Neon.font(XrayText.row))
                .focused($filterFocus, equals: .memory)
                .accessibilityLabel("Filter memory")
                .modifier(XrayFieldBox())   // #3080
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines, id: \.id) { l in
                        Group {
                            if let h = l.header {
                                faint(h).padding(.top, sz(6)).accessibilityAddTraits(.isHeader)
                            } else if let m = l.item {
                                XrayMemoryRowView(row: XrayMemoryRow(m, now: panel.now(), home: panel.home, cwd: panel.cwd()),
                                                 sessionWidest: sessionW, ageWidest: ageW) {
                                    panel.openMemoryCard(m)
                                }
                            }
                        }
                        .modifier(XrayScrollRow(panel: panel, id: l.id, tab: .memory))   // #1979
                    }
                }
                .scrollTargetLayout()
            }
            .modifier(XrayAnchoredScroll(panel: panel, tab: .memory, shown: .init(gen: panel.listGen, ids: lines.map(\.id))))   // #1972, #1979
            // #2227: "<shown> of <total>" while a filter is typed (the tab and a lone group say no count)
            footerBar(.memory, panel.staleLine(.memory) + panel.goneFooter, info: XrayFooterItem.filters(panel.memoryFilterNote(lines)))   // #2396; #2405
        }
        .padding(sz(10))
    }

    /// #2227 (operator): "Ledger  prosper": a small secondary "Ledger", then the name in the primary colour, medium;
    /// any other title as-is in the faint caption style. VoiceOver reads one element ("Ledger, prosper").
    @ViewBuilder func listTitle(_ t: XrayListTitle) -> some View {
        Group {
            if let label = t.label {
                HStack(spacing: sz(6)) {
                    faint(label)
                    Text(verbatim: t.name).font(Neon.font(XrayText.row, weight: .medium)).foregroundStyle(XrayInk.textPrimary).lineLimit(1)
                }
            } else {
                faint(t.name)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(t.spoken)
    }

    func faint(_ s: String) -> some View {
        Text(verbatim: s).font(Neon.font(XrayText.small, weight: .medium)).foregroundStyle(XrayInk.textSecondary).lineLimit(1)
    }
}

/// #2227 (operator, "more like ledger: prosper"): the Tasks list's command title. "<name> ledger" (the tasks command's
/// own title, already OutsideText-cleaned) splits into the "Ledger" label and the name; any other title is the name alone.
struct XrayListTitle: Equatable {
    let label: String?
    let name: String

    /// nil for an empty or blank title (nothing to draw).
    init?(_ title: String) {
        let t = title.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        let suffix = " ledger"
        // t starts with a non-blank, so " ledger" at its end leaves a non-empty name ("ledger" alone does not match)
        if t.lowercased().hasSuffix(suffix) {
            label = "Ledger"
            name = String(t.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        } else {
            label = nil
            name = t
        }
    }

    /// VoiceOver: "Ledger, prosper"; the title itself otherwise.
    var spoken: String { label.map { "\($0), \(name)" } ?? name }
}

/// #2090: a kept tab's list. Re-evaluated while it shows and when it shows; a hidden one stays as drawn (a poll, an apply
/// or a filter keystroke redraws only the shown list), and draws the data of the moment when shown again, from its top.
/// #2869: hiding redraws it only with no rows (its loader becomes a plain line): a tab switch drew every row of the list
/// it hid too.
struct XrayKeptList<Content: View>: View, Equatable {
    let on: Bool
    /// The tab has rows (else its one line, which differs shown and hidden).
    let rows: Bool
    @ViewBuilder let content: () -> Content

    nonisolated static func == (a: Self, b: Self) -> Bool { !b.on && (!a.on || a.rows && b.rows) }

    var body: some View { content() }
}

/// #1972 (operator 2026-11-26, "Keep scroll anchored"): a drawer list whose rows carry stable ids. The top row the person
/// sees and (#1979) the points scrolled past its top are kept on the model as they scroll (XrayScrollRow); when a poll or
/// follow update changes the rows above it (a new prompt, ref or task sorting first), that row goes back to the top and
/// then down by its offset, so the line read stays where it was. At the very top nothing moves, so new rows there show.
/// #1979 (QA n3): a filter keystroke or a chip toggle (listGen) starts the list at its top.
struct XrayAnchoredScroll: ViewModifier {
    let panel: XrayPanelModel
    /// #2090: the list's tab: a kept list that is hidden leaves the model's anchor (the shown list's) alone.
    let tab: XrayTab
    let shown: XrayScrollAnchor.Shown
    @State private var position = ScrollPosition(idType: String.self)

    func body(content: Content) -> some View {
        content
            .scrollPosition($position, anchor: .top)
            // #2092: the drawer's view stays when it follows to another pane's panel: that list starts at its top, as a new one did
            .onChange(of: ObjectIdentifier(panel)) { position.scrollTo(edge: .top) }
            .onChange(of: shown) { old, new in
                // #2090: hidden: only a filter's new gen moves it (to its top); after a tab switch it moves when shown again (#2869)
                guard panel.tab == tab else { if old.gen != new.gen { position.scrollTo(edge: .top) }; return }
                switch panel.shownChanged(old: old, new: new) {
                case .top: position.scrollTo(edge: .top)
                case .row(let t): position.scrollTo(id: t.id, anchor: .top)
                case nil: break
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
                if panel.tab == tab, let to = panel.settled(y) { position.scrollTo(y: to) }
            }
            .onScrollPhaseChange { _, p in if p == .tracking || p == .interacting { panel.settle = nil } }   // the person scrolls: no late nudge
    }
}

/// #1979: a drawer row: while it straddles the list's top edge it notes itself and the points scrolled past its top on
/// the model (unpublished: a scroll redraws nothing). Only that row's value changes as the list scrolls.
struct XrayScrollRow: ViewModifier {
    let panel: XrayPanelModel
    let id: String
    let tab: XrayTab   // #2090: a hidden kept list's rows never write the shown list's anchor

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat?.self) { XrayScrollAnchor.past($0.frame(in: .scrollView)) } action: { _, off in
            if let off, panel.tab == tab { panel.scrolled(id, offset: off) }
        }
    }
}

/// #1972: the pure part of XrayAnchoredScroll.
enum XrayScrollAnchor {
    /// #1979: the reader's top row and the points scrolled past its top.
    struct Top: Equatable {
        var id: String
        var offset: CGFloat = 0
    }

    /// #1979: what a drawer list shows: the filter and chip generation (XrayPanelModel.listGen) and its row ids.
    struct Shown: Equatable {
        var gen: Int
        var ids: [String]
    }

    /// #1979: where the list goes after it changed: its top (a filter or chip change) or back to the reader's row.
    enum Move: Equatable {
        case top
        case row(Top)
    }

    /// The row to put back at the top after the ids went from `old` to `new`, `anchor` the top row the person saw and
    /// the points past its top (kept with it; 0 for a row that stands in for it); nil: leave the scroll (no anchor, the
    /// very top: the first row, under a point into it, or nothing above it changed). An anchor that went: the next row
    /// of `old` still there, else the one before it.
    static func restore(old: [String], new: [String], anchor: Top?) -> Top? {
        guard let a = anchor, let i = old.firstIndex(of: a.id), i > 0 || a.offset >= 1 else { return nil }
        let now = Set(new)
        guard let keep = old[i...].first(where: now.contains) ?? old[..<i].last(where: now.contains),
              let j = new.firstIndex(of: keep) else { return nil }
        return old[..<i].elementsEqual(new[..<j]) ? nil : Top(id: keep, offset: keep == a.id ? a.offset : 0)
    }

    /// #1979: the points scrolled past a row's top while it straddles the scroll view's top edge (`frame` in its
    /// coordinates); nil for every other row.
    static func past(_ frame: CGRect) -> CGFloat? {
        frame.minY <= 0 && frame.maxY > 0 ? -frame.minY : nil
    }

    /// A repeated id gets "\u{1F}2", "\u{1F}3", ... (a lazy stack draws one row per id: #1815, #1823).
    static func unique(_ ids: [String]) -> [String] {
        var seen: [String: Int] = [:]
        return ids.map { id in
            let n = seen[id, default: 0] + 1
            seen[id] = n
            return n == 1 ? id : "\(id)\u{1F}\(n)"
        }
    }
}

/// #1950: one filter chip of the Prompts tab: what it filters, how many such rows there are, whether they are listed.
struct XrayFilterChip {
    let label: String, count: Int, shown: Bool, toggle: () -> Void
    var spoken: String { "\(label), \(count) \(count == 1 ? "row" : "rows")" }
}

/// #1950: the chip: outlined capsule, count badge inside; on = Neon.blue tint + eye, off = outline + eye.slash.
struct XrayFilterChipView: View {
    let chip: XrayFilterChip

    var body: some View {
        Button(action: chip.toggle) {
            HStack(spacing: sz(4)) {
                Image(systemName: chip.shown ? "eye" : "eye.slash").font(Neon.font(XrayText.small - 1))
                Text(verbatim: chip.label).font(Neon.font(XrayText.small, weight: .medium))
                Text(verbatim: "\(chip.count)").font(Neon.font(XrayText.small - 1, weight: .medium).monospacedDigit())
                    .padding(.horizontal, sz(5))
                    .background(Capsule().fill(XrayInk.stroke))
            }
            .foregroundStyle(chip.shown ? XrayInk.textPrimary : XrayInk.textSecondary)
            .padding(.horizontal, sz(8)).padding(.vertical, sz(3))
            .background(Capsule().fill(chip.shown ? XrayInk.accentRing.opacity(0.2) : .clear))
            .overlay(Capsule().stroke(chip.shown ? XrayInk.accentRing.opacity(0.6) : XrayInk.stroke, lineWidth: 1))
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(chip.spoken)
        .accessibilityValue(chip.shown ? "shown" : "hidden")
        .accessibilityAddTraits(chip.shown ? .isSelected : [])
    }
}

/// The #821 capsule-button strip: only the tabs that exist, "Name N".
/// #2090: built from values (the panel's tabs, titles and shown tab, read once per body), so a copy redraws only when
/// those change (Equatable; `select` is the same panel's).
struct XrayTabStrip: View, Equatable {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    struct Item: Equatable {
        let tab: XrayTab, title: String, spoken: String
        /// #2396: the count drawn in the pill's slot (nil: blank); Search keeps no slot (XrayPillText.slotted).
        var count: String? { XrayPillText.count(title, name: tab.rawValue) }
        /// #2525 (supervisor review, "for all consistently"): no count known yet (Reading…, or partial rows under
        /// "Updating…"): the #2520 loader in the slot, as the bottom strip's.
        var loading = false
    }
    let items: [Item]
    let tab: XrayTab
    let counts: Bool
    let select: @MainActor (XrayTab) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool { a.items == b.items && a.tab == b.tab && a.counts == b.counts }

    /// #2396: the names before the open's reads answered (not loaded), no count worked out (#2124's intent: nothing heavy
    /// while Reading…), so the strip is there at its final size from the first frame; then the titles and counts.
    static func items(_ panel: XrayPanelModel) -> [Item] {
        guard panel.loaded else { return panel.tabs.map { Item(tab: $0, title: $0.rawValue, spoken: "\($0.rawValue), loading", loading: true) } }
        return panel.tabs.map { t in
            let loading = panel.countLoading(t)   // #2525: the loader in the slot, and said so
            return Item(tab: t, title: panel.title(t), spoken: loading ? "\(t.rawValue), loading" : panel.spoken(t), loading: loading)
        }
    }

    /// The strip as XrayPanelView draws it for `panel` (XrayDrawerWidthTests measures it).
    init(panel: XrayPanelModel, counts: Bool) {
        self.init(items: Self.items(panel), tab: panel.tab, counts: counts, select: panel.select)
    }

    init(items: [Item], tab: XrayTab, counts: Bool, select: @escaping @MainActor (XrayTab) -> Void) {
        (self.items, self.tab, self.counts, self.select) = (items, tab, counts, select)
    }

    /// #2396: one pill's text; #2525: the loader in its slot while its count is not known (item.loading).
    static func pill(_ item: Item, counts: Bool) -> XrayPillText {
        XrayPillText(name: item.tab.rawValue, count: item.count, slot: counts && XrayPillText.slotted(item.tab), loading: item.loading)
    }

    var body: some View {
        let _ = XrayPaneProbe.bodies?["strip", default: 0] += 1   // #2124: tests only (nil: nothing)
        HStack(spacing: 0) {
            ForEach(items, id: \.tab) { item in
                let t = item.tab
                Button { select(t) } label: {
                    Self.pill(item, counts: counts)   // #2396, #2525
                        .font(Neon.font(10.5, weight: .medium))
                        .padding(.horizontal, sz(8)).padding(.vertical, sz(3))
                        .xrayTabLabel(selected: t == tab)
                        .contentShape(Capsule())
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.spoken)
                .accessibilityAddTraits(t == tab ? .isSelected : [])
            }
        }
        .padding(sz(2))
        .overlay(Capsule().stroke(XrayInk.stroke, lineWidth: 1))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("X-ray tabs")
    }
}

/// #2396 (operator 2026-12-04, "Fixed count slot"): a tab pill's text: the name, then a slot as wide as the widest
/// count it can show ("99+", drawn hidden, monospaced digits: the #2336 template), the count centred in it and blank
/// until known. The pill's width is the name's and the slot's alone, so no count that comes or changes moves it.
/// #2396 amend (operator 2026-12-04, "keep them over 99 or something" and "i do not want big gaps either"): the slot is
/// "99+", not "≥9999", and the count is centred in it, so a short count leaves about a digit's slack each side.
/// #2397: the bottom capsule's pills use it too. Schedules' /loop marker (#2014) is drawn with its count in the slot,
/// with no room of its own (the capsule must fit the default drawer at 0.7): it moves nothing, and a two-digit count
/// with the marker reaches a little past the slot into the pill's padding.
struct XrayPillText: View {
    let name: String
    let count: String?
    let slot: Bool
    /// #2520: the count is not known yet: a quiet mini spinner in the slot (its size and place, so nothing moves), none once known.
    var loading = false
    static let template = "99+"
    static let loop = " \u{21BB}"

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: name)
            if slot {
                Text(verbatim: " ")
                Text(verbatim: Self.template).monospacedDigit().lineLimit(1).fixedSize().hidden().accessibilityHidden(true)
                    .overlay(alignment: .center) {
                        switch Self.filling(count: count, loading: loading) {
                        case .count(let c): Text(verbatim: c).monospacedDigit().lineLimit(1).fixedSize()
                        case .loader: Self.loader
                        case .blank: EmptyView()
                        }
                    }
            }
        }
    }

    /// #2520: what the slot holds, pure: the count when there is one, else the loader while loading, else nothing.
    enum Filling: Equatable { case count(String), loader, blank }
    static func filling(count: String?, loading: Bool) -> Filling {
        if let count { return .count(count) }
        return loading ? .loader : .blank
    }

    /// #2550: the loader's side, a digit's height in the slot (the 10.5 pt digits are about 8 pt tall at scale 1).
    static var loaderSide: CGFloat { sz(8) }

    /// #2550 (operator 2026-12-13, the loader read as empty on the selected pill): a spinning arc in the pill's own text ink
    /// (it inherits the foreground style the pill's label gives: dark on the selected capsule, secondary text on the others),
    /// at full strength; hidden from VoiceOver (the pill says "loading").
    static var loader: some View {
        XrayPillSpinner().frame(width: loaderSide, height: loaderSide).accessibilityHidden(true)
    }

    /// Search's pill has no count to show (its hits are the person's query, read on Return): no slot.
    static func slotted(_ t: XrayTab) -> Bool { t != .search }

    /// The count part of a tab `title` ("Tasks 83" → "83", "Refs ≥12" → "≥12", "Schedules 2 ↻" → "2 ↻"); nil for the name
    /// alone. Three digits or more (a dch-capped "≥1999" too) it is "99+", so it never outgrows the slot (no Int
    /// conversion: the digits are counted); the /loop marker is kept after it.
    static func count(_ title: String, name: String) -> String? {
        guard title.hasPrefix(name + " ") else { return nil }
        var c = String(title.dropFirst(name.count + 1))
        let mark = c.hasSuffix(loop) ? loop : ""
        c = String(c.dropLast(mark.count))
        guard !c.isEmpty else { return nil }
        return c.filter(\.isNumber).count > 2 ? template + mark : c + mark
    }
}

/// #2403 (operator 2026-12-05, "inspire from how vscode do their status bar in the footer"): one item of a footer: a
/// small glyph and a short text, its own help and VoiceOver label. Left: the process state (Updating…, then notes,
/// warnings and failures); right: the tab's resting context (dch's corpus label; PRs: the merged count, the status age).
struct XrayFooterItem: Equatable {
    enum Side: Equatable { case left, right }
    let side: Side
    let symbol: String
    let text: String
    /// The item's help when it says more than `text` (#2405: the access note's where-to-grant line); nil: the text.
    var help: String? = nil

    /// Updating… is drawn as #2396 drew it: the mini spinner (XrayLoadingLine), not this glyph.
    static let spin = "arrow.triangle.2.circlepath", warn = "exclamationmark.triangle", corpus = "text.book.closed"
    static let finished = "checkmark.circle", age = "clock"
    /// #2405 (QA r1): `warn` is for warnings (staleness, failures, "host unreachable", "partial"); a neutral count has `info`
    /// (filter counts: `filter`; "N not shown": `notice`).
    static let notice = "info.circle", filter = "line.3.horizontal.decrease.circle", lock = "lock"
    static func note(_ t: String) -> Self { Self(side: .left, symbol: warn, text: t) }
    static func info(_ t: String, _ symbol: String = notice) -> Self { Self(side: .left, symbol: symbol, text: t) }
    static func filters(_ t: [String]) -> [Self] { t.map { info($0, filter) } }
    static func notices(_ t: [String]) -> [Self] { t.map { info($0) } }
    /// #2405: the PRs footer's access note: a lock and the short text, the full line in its help.
    @MainActor static var access: Self { Self(side: .right, symbol: lock, text: XrayPRRefresh.accessNote, help: XrayPRRefresh.accessHelp) }
    static func resting(_ t: String?, _ symbol: String) -> [Self] { t.map { [Self(side: .right, symbol: symbol, text: $0)] } ?? [] }
}

/// #2396 (operator 2026-12-04, "the updating can be in the footer, instead of pushing the list down"): a tab's footer,
/// one line at one height in every state (a hidden placeholder line holds it, the items drawn over it).
/// #2403 (operator 2026-12-05: "cant you keep the 14pt height? merge statuses on single line", then "inspire from how
/// vscode do their status bar in the footer"): the one footer of both drawers (XrayBottomList draws it too) at the top
/// drawer's pre-#2403 height (the placeholder's), every status that applies shown at once as its own item: left
/// Updating… (the spinner), then `lines` (notes, staleness, warnings, a failed Refresh); right `resting` (the tab's
/// context), then `action` (the PRs Refresh or its access note) in a slot no taller than the line. When the items do
/// not fit, the right group truncates first (the left items have the higher layout priority); never a second line.
struct XrayFooterLine<Action: View>: View {
    let updating: Bool
    let lines: [String]
    var resting: [XrayFooterItem] = []
    /// #2405: neutral left items (filter counts, "N not shown"), before `lines`: the info glyph, not the warning triangle.
    var info: [XrayFooterItem] = []
    let action: Action?
    /// The action slot's side (scaled), the button's or nothing: within the placeholder's height.
    static var slot: CGFloat { XrayPRStatusRow.slot }

    init(updating: Bool, lines: [String], resting: [XrayFooterItem] = [], info: [XrayFooterItem] = [], action: Action?) {
        (self.updating, self.lines, self.resting, self.info, self.action) = (updating, lines, resting, info, action)
    }

    /// Every item shown, in order: Updating…, the notes, the resting context. Empty: the footer is blank (height kept).
    var items: [XrayFooterItem] {
        (updating ? [XrayFooterItem(side: .left, symbol: XrayFooterItem.spin, text: XrayPanelModel.updatingText)] : [])
            + info + lines.map(XrayFooterItem.note) + resting
    }

    /// QA v1216 F1: the height holder is static (a clear box the size of the mini spinner and the same hidden text), never
    /// a hidden XrayLoadingLine: that kept an indeterminate ProgressView mounted, animating, in every shown tab.
    static var spinnerSide: CGFloat { 10 }
    static var placeholder: some View {
        HStack(spacing: sz(6)) {
            Color.clear.frame(width: spinnerSide, height: spinnerSide)
            Text(verbatim: XrayPanelModel.updatingText).font(Neon.font(XrayText.small, weight: .medium)).lineLimit(1)
        }
        // #2461 (operator: "needs just one more pt in height"): the line is one scaled point taller than its text, the
        // items centred in it (half above, half below), the same in every state
        .padding(.vertical, extra / 2)
        .hidden().accessibilityHidden(true)
    }
    static var extra: CGFloat { sz(1) }

    var body: some View {
        let items = Array(items.enumerated())
        let left = items.filter { $0.element.side == .left }, right = items.filter { $0.element.side == .right }
        let line = XrayFooterLine<EmptyView>.placeholder
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                // drawn over the placeholder, so no item makes the line taller
                // #2405 (QA r2): one row, so the priority is the order space runs out in: the left items keep theirs
                // first, then the access note (to its lock), then the resting items; the Refresh slot never shrinks
                HStack(spacing: sz(10)) {
                    ForEach(left, id: \.offset) { Self.item($0.element).layoutPriority(3) }
                    Spacer(minLength: 0)
                    ForEach(right, id: \.offset) { Self.plain($0.element).layoutPriority(1) }
                    // the slot is kept with or without an action, so the items never reflow
                    if let action { action } else { Color.clear.frame(width: sz(XrayPRStatusRow.slotWidth), height: sz(Self.slot)).accessibilityHidden(true).layoutPriority(4) }
                }
            }
        line
    }

    /// A left item: Updating… as the spinner line (the one XrayLoadingLine of the body), else a plain item.
    @ViewBuilder static func item(_ i: XrayFooterItem) -> some View {
        if i.symbol == XrayFooterItem.spin { XrayLoadingLine(text: i.text) } else { plain(i) }
    }

    /// The glyph and the text, one line, cut at the tail; its own help and VoiceOver label.
    static func plain(_ i: XrayFooterItem) -> some View {
        HStack(spacing: sz(4)) {
            Image(systemName: i.symbol).font(Neon.font(XrayText.small - 1.5, weight: .medium))
            Text(verbatim: i.text).font(Neon.font(XrayText.small, weight: .medium)).lineLimit(1).truncationMode(.tail)
        }
        .foregroundStyle(XrayInk.textSecondary)
        .help(i.help ?? i.text)
        .accessibilityElement(children: .ignore).accessibilityLabel(i.text).accessibilityHint(i.help ?? "")
    }
}

extension XrayFooterLine where Action == EmptyView {
    init(updating: Bool, lines: [String], resting: [XrayFooterItem] = [], info: [XrayFooterItem] = []) {
        self.init(updating: updating, lines: lines, resting: resting, info: info, action: nil)
    }
}

/// #2191: a tab label in either strip. Selected = the selected session's shortcut keycap (AgentDigitChip): solid accent fill,
/// dark text, 1 pt accent edge. Neon.blue, not blueBright: a theme that sets only its accent leaves blueBright at the default cyan.
struct XrayTabLabelStyle: ViewModifier {
    let selected: Bool
    static func fill(_ selected: Bool) -> Color { selected ? Neon.blue : .clear }
    static func text(_ selected: Bool) -> Color { selected ? Neon.bgTop : XrayInk.textSecondary }
    static var edge: Color { Neon.faded(Neon.blue, 0.9) }

    func body(content: Content) -> some View {
        content
            .foregroundStyle(Self.text(selected))
            .background(Capsule().fill(Self.fill(selected)))
            .overlay(Capsule().strokeBorder(selected ? Self.edge : .clear, lineWidth: 1))
    }
}

extension View {
    func xrayTabLabel(selected: Bool) -> some View { modifier(XrayTabLabelStyle(selected: selected)) }
}

/// #1945: the drawer list's text sizes (at UI scale 1.0, through Neon.font): rows and filters, the small headers and
/// footers, and the row's vertical padding.
enum XrayText {
    static let row: CGFloat = 12.5, small: CGFloat = 11.5, pad: CGFloat = 4
    /// #1956: every Tasks row is this tall (a 16 pt line for the 12.5 pt text, plus the padding), whatever it holds.
    static let rowHeight: CGFloat = 16 + 2 * pad
}

/// #1945: one column cell. The cell is as wide as `widest` (the list's longest value of the column, drawn hidden), so
/// every row's cell starts and ends at the same x; no per-row measuring. Digits are monospaced, so the longest string by
/// character count is the widest one for ids and ages. An empty `widest` (no row has the value) draws nothing.
struct XrayCol: View {
    let text: String?
    let widest: String
    var trailing = false

    var body: some View {
        if !widest.isEmpty {
            Text(verbatim: widest).monospacedDigit().lineLimit(1).fixedSize().hidden()
                .overlay(alignment: trailing ? .trailing : .leading) {
                    if let text { Text(verbatim: text).monospacedDigit().lineLimit(1).fixedSize() }
                }
        }
    }

    /// shortcut: the longest by character count; a proportional label (not digits) of equal length can differ by a few
    /// points, upgrade to a measured width if a status label ever needs it.
    static func widest(_ xs: [String?]) -> String { xs.reduce("") { m, x in (x?.count ?? 0) > m.count ? x! : m } }
    static func widest(_ xs: [String]) -> String { widest(xs.map { Optional($0) }) }
}

/// #1945: the Tasks list's column widths: the widest id, status label and age of the rows.
struct XrayTaskCols: Equatable {
    let id: String, label: String, age: String
    init(_ rows: [XrayTaskRow]) {
        id = XrayCol.widest(rows.map(\.id))
        label = XrayCol.widest(rows.map(\.label))
        age = XrayCol.widest(rows.map(\.age))
    }
    /// #1948: the same widths from the tasks' own fields, no row built (spoken join, blocked strings).
    init(tasks: [XrayTasks.Task], now: Date) {
        id = XrayCol.widest(tasks.map(\.id))
        label = XrayCol.widest(tasks.map { XrayTaskRow.label($0) })
        age = XrayCol.widest(tasks.map { XrayTaskRow.age($0.updated ?? $0.created, now: now)?.short })
    }
}

struct XrayTaskRowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let row: XrayTaskRow
    var cols: XrayTaskCols?   // nil: each cell fits its own text
    /// #2024: the Questions list's Answer (nil: none on this row); `answerSlot` keeps its width on every row of that list.
    var answer: (() -> Void)? = nil
    var answerSlot = false
    let open: () -> Void

    var body: some View {
        let _ = XrayPaneProbe.row("task")   // #2869: tests only
        HStack(spacing: sz(6)) {
            rowButton
            if answerSlot {
                Button("Answer") { answer?() }
                    .buttonStyle(.plain)
                    .font(Neon.font(XrayText.small, weight: .medium))
                    .foregroundStyle(XrayInk.accentInk)
                    .opacity(answer == nil ? 0 : 1)   // drawn on every row so the columns stay put
                    .disabled(answer == nil)
                    .accessibilityHidden(answer == nil)
                    .accessibilityLabel("Answer question \(row.id)")
            }
        }
    }

    var rowButton: some View {
        Button(action: open) {
            HStack(spacing: sz(6)) {
                Image(systemName: row.mark).foregroundStyle(XrayInk.textSecondary)
                XrayCol(text: row.id, widest: cols?.id ?? row.id, trailing: true).foregroundStyle(XrayInk.textSecondary)
                // #1956: a fixed narrow column, drawn hidden when nothing blocks the task, so the titles stay aligned
                Image(systemName: "link").font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary).opacity(0.6)
                    .opacity(row.blocked == nil ? 0 : 1)
                    .modifier(AgentPaneProbe(kind: row.blocked == nil ? "xrayNotBlocked" : "xrayBlocked"))
                Text(verbatim: row.title).foregroundStyle(XrayInk.textPrimary).lineLimit(1).truncationMode(.tail)
                    .layoutPriority(1)
                    .modifier(AgentPaneProbe(kind: "xrayTitle"))   // tests only (nil probe: nothing)
                Spacer(minLength: sz(4))
                XrayCol(text: row.label, widest: cols?.label ?? row.label ?? "").foregroundStyle(XrayInk.textSecondary)
                    .modifier(AgentPaneProbe(kind: "xrayStatus"))
                XrayCol(text: row.age, widest: cols?.age ?? row.age ?? "", trailing: true).foregroundStyle(XrayInk.textSecondary)
                    .modifier(AgentPaneProbe(kind: "xrayAge"))
            }
            .font(Neon.font(XrayText.row))
            .frame(height: sz(XrayText.rowHeight))   // #1956: one height for every row, no measuring
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(row.blocked ?? "")
        .accessibilityLabel(row.spoken)
    }
}

/// #1354: a Prompts row; a click (or Return / Space with VoiceOver) jumps to its chapter (#1472: or,
/// with no transcript, opens its card).
struct XrayPromptRowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let row: XrayPromptRow
    var ordinalWidest: String?
    let open: () -> Void

    var body: some View {
        let _ = XrayPaneProbe.row("prompt")   // #2869: tests only
        Button(action: open) {
            HStack(spacing: sz(6)) {
                XrayCol(text: row.ordinal, widest: ordinalWidest ?? row.ordinal, trailing: true).foregroundStyle(XrayInk.textSecondary)
                if row.robot { RobotGlyph(size: XrayText.row).foregroundStyle(XrayInk.textSecondary) }
                if let m = row.mark, !m.isEmpty { Text(verbatim: m).foregroundStyle(XrayInk.textSecondary).lineLimit(1) }
                Text(verbatim: row.title).foregroundStyle(row.faint ? XrayInk.textSecondary : XrayInk.textPrimary)
                    .lineLimit(1).truncationMode(.tail).layoutPriority(1).modifier(AgentPaneProbe(kind: "xrayTitle"))
            }
            .font(Neon.font(XrayText.row))
            .padding(.vertical, sz(XrayText.pad))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.spoken)
    }
}

/// #1355: one Search hit; not a button yet (P8/P9 open the hit's prompt).
struct XraySearchRowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let row: XraySearchRow

    var body: some View {
        VStack(alignment: .leading, spacing: sz(1)) {
            HStack(spacing: sz(6)) {
                Text(verbatim: row.who).foregroundStyle(XrayInk.textSecondary).lineLimit(1)
                if let a = row.age { Text(verbatim: a).foregroundStyle(XrayInk.textSecondary).fixedSize() }
                if row.answer { Text(verbatim: XraySearchRow.answerMark).foregroundStyle(XrayInk.accentInk).fixedSize() }   // #1611
            }
            Text(verbatim: row.snippet).foregroundStyle(XrayInk.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
        .font(Neon.font(XrayText.row))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.spoken)
    }
}

/// #1415: one Refs row: bold when defined or mentioned twice, the title faint, the count at the right.
struct XrayRefRowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let row: XrayRefRow
    var countWidest: String?
    let open: () -> Void

    var body: some View {
        let _ = XrayPaneProbe.row("ref")   // #2869: tests only
        Button(action: open) {
            HStack(spacing: sz(6)) {
                Text(verbatim: row.text).fontWeight(row.bold ? .semibold : .regular).foregroundStyle(XrayInk.textPrimary)
                    .lineLimit(1).truncationMode(.head).layoutPriority(1)
                if !row.title.isEmpty {
                    Text(verbatim: row.title).foregroundStyle(XrayInk.textSecondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: sz(4))
                XrayCol(text: row.count, widest: countWidest ?? row.count, trailing: true).foregroundStyle(XrayInk.textSecondary)
                    .modifier(AgentPaneProbe(kind: "xrayAge"))
            }
            .font(Neon.font(XrayText.row))
            .padding(.vertical, sz(XrayText.pad))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.spoken)
    }
}

struct XrayMemoryRowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let row: XrayMemoryRow
    var sessionWidest: String?, ageWidest: String?
    let open: () -> Void

    var body: some View {
        let _ = XrayPaneProbe.row("memory")   // #2869: tests only
        Button(action: open) {
            HStack(spacing: sz(6)) {
                Text(verbatim: row.title).foregroundStyle(XrayInk.textPrimary).lineLimit(1).truncationMode(.tail).layoutPriority(1)
                Text(verbatim: row.detail).foregroundStyle(XrayInk.textSecondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: sz(4))
                XrayCol(text: row.session, widest: sessionWidest ?? row.session ?? "").foregroundStyle(XrayInk.textSecondary)
                    .modifier(AgentPaneProbe(kind: "xrayStatus"))
                XrayCol(text: row.age, widest: ageWidest ?? row.age ?? "", trailing: true).foregroundStyle(XrayInk.textSecondary)
                    .modifier(AgentPaneProbe(kind: "xrayAge"))
            }
            .font(Neon.font(XrayText.row))
            .padding(.vertical, sz(XrayText.pad))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.spoken)
    }
}

/// #1352, the memory card (design 3.2, 3.7): path, kind, scope, updated, then the body as plain text (never Markdown),
/// its combining marks capped (OutsideText.capMarks); the cut and unreadable notes; "Read the prompt" when the memory
/// was written or loaded in this session at a known prompt.
struct XrayMemoryCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let item: XrayMemory.Item
    var now = Date()
    var note: String?
    let readPrompt: (() -> Void)?
    /// #1814: the drawer's filter when the card opened, highlighted in the title and the body.
    var match = ""

    static let size = CGSize(width: 380, height: 360)

    static func canRead(_ m: XrayMemory.Item) -> Bool { m.sessionWord != nil && m.chapter != nil }

    static func fields(_ m: XrayMemory.Item, now: Date) -> [(label: String, value: String)] {
        let pairs: [(String, String?)] = [("Path", OutsideText.shown(m.path, max: 160)), ("Kind", m.kindWord), ("Scope", m.scopeWord),
                                          ("Updated", XrayTaskRow.age(m.updated, now: now)?.spoken)]
        return pairs.compactMap { p -> (label: String, value: String)? in
            guard let v = p.1, !v.isEmpty else { return nil }
            return (p.0, v)
        }
    }

    /// The body as drawn: marks capped again here (the item may not come from the parse); nil: "not readable".
    static func bodyText(_ m: XrayMemory.Item) -> String? { m.body.map { OutsideText.capMarks($0) } }

    /// The notes under the body.
    static func notes(_ m: XrayMemory.Item) -> [String] {
        (m.body == nil ? ["not readable"] : []) + (m.cut ? ["cut at 16 KB: see \(OutsideText.shown(m.path, max: 160))"] : [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            XrayRichBlock(text: item.title, size: 12, strong: true, match: match).lineLimit(2)
            ForEach(Array(Self.fields(item, now: now).enumerated()), id: \.offset) { _, f in
                HStack(alignment: .firstTextBaseline, spacing: sz(6)) {
                    Text(verbatim: f.label).font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
                    Text(verbatim: f.value).font(Neon.font(11)).foregroundStyle(XrayInk.textPrimary).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(f.label): \(f.value)")
            }
            if let b = Self.bodyText(item) {
                ScrollView {
                    XrayRichBlock(text: b, size: 11, match: match)   // #1814: Markdown drawn, the filter highlighted
                }
                .accessibilityLabel("Body")
            }
            ForEach(Self.notes(item) + [note].compactMap { $0 }, id: \.self) {
                Text(verbatim: $0).font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
            }
            if let readPrompt {
                Button("Read the prompt", action: readPrompt)
                    .keyboardShortcut(.defaultAction)   // Return in the card (design 3.2)
                    .accessibilityLabel("Read the prompt that changed this memory")
            }
        }
        .padding(sz(12))
    }
}

/// The task card (design 3.2): title in full, status and label, doing, the description (#2129; else the note), times, blocked by, group, URL; Open
/// (http/https only, the raw url, and only when it is the shown one) and Copy (Pasteboard.swift).
struct XrayTaskCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let task: XrayTasks.Task
    let now: Date
    let open: (URL) -> Void
    /// #1352: "older than the loaded part" when a jump could not reach the prompt.
    var note: String?

    static let size = CGSize(width: 360, height: 320)
    static let cutMark = "(cut at 16 KB)"

    /// The labelled fields, in order; a field with no value is left out.
    static func fields(_ t: XrayTasks.Task, now: Date) -> [(label: String, value: String)] {
        let status = XrayTaskRow.statusName(t.status) + (XrayTaskRow.label(t).map { " (\($0))" } ?? "")
        // #2129: a cut description says so, as the memory card's "cut at 16 KB" note; Copy reuses these fields
        let desc = t.description.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 + (t.descriptionCut ? "\n" + Self.cutMark : "") }
        let pairs: [(String, String?)] = [
            ("Title", t.title), ("Status", status), ("Doing", t.status == .active ? t.active : nil), desc != nil ? ("Description", desc) : ("Note", t.note),
            ("Created", XrayTaskRow.age(t.created, now: now)?.spoken), ("Updated", XrayTaskRow.age(t.updated, now: now)?.spoken),
            ("Blocked by", t.blockedBy.isEmpty ? nil : t.blockedBy.joined(separator: ", ")), ("Group", t.group), ("URL", t.url),
        ]
        return pairs.compactMap { p -> (label: String, value: String)? in
            guard let v = p.1, !v.isEmpty else { return nil }
            return (p.0, v)
        }
    }

    /// #2350 S4: the field drawn as XrayQuestionBody's blocks: the description, for a question's card and a task's alike
    /// (a free win: a task's description gains the same inline styles and Update sections; option rows need an "(a)",
    /// "(b)" run, so prose stays prose). Copy still copies the plain fields.
    static func structured(_ label: String) -> Bool { label == "Description" }

    /// The raw url, re-checked: http or https with a host, else nil (shown as text only).
    static func openable(_ raw: String?) -> URL? {
        guard let raw, let u = URL(string: raw), let s = u.scheme?.lowercased(), s == "http" || s == "https",
              u.host?.isEmpty == false else { return nil }
        return u
    }

    static func copyText(_ t: XrayTasks.Task, now: Date) -> String {
        fields(t, now: now).map { "\($0.label): \($0.value)" }.joined(separator: "\n")
    }

    /// R1351-s1: Open only when the shown url is the raw one (cleaning dropped nothing and capped nothing); else text only.
    static func openURL(_ t: XrayTasks.Task) -> URL? { t.url == t.rawURL ? openable(t.rawURL) : nil }

    func openLink() { if let u = Self.openURL(task) { open(u) } }

    func copy() {
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(Self.copyText(task, now: now), forType: .string)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            ScrollView {
                XrayTaskFields(task: task, now: now)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let note { Text(verbatim: note).font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary) }
            HStack(spacing: sz(8)) {
                if Self.openURL(task) != nil {
                    Button("Open", action: openLink).accessibilityLabel("Open the task's link")
                }
                Button("Copy", action: copy).accessibilityLabel("Copy the task")
            }
        }
        .padding(sz(12))
    }
}

/// #2550: a three-quarter ring in the inherited foreground style, turning once a second. The turn is a repeating
/// keyframeAnimator (Core Animation-driven, no timer of ours, no @State flip): unlike a one-shot repeatForever started in
/// onAppear, a re-host or hide/show cannot strand it still (ChatWindow's WorkingBar notes the same trap). It exists only
/// while the pill's slot holds the loader, so the animation stops when the count lands.
struct XrayPillSpinner: View {
    var body: some View {
        Circle().trim(from: 0, to: 0.75)
            .stroke(.foreground, style: StrokeStyle(lineWidth: max(1, sz(1.5)), lineCap: .round))
            .padding(sz(1))
            .keyframeAnimator(initialValue: 0.0, repeating: true) { ring, angle in
                ring.rotationEffect(.degrees(angle))
            } keyframes: { _ in
                LinearKeyframe(360.0, duration: 1)
            }
    }
}

/// #2549: the task card's fields as it draws them (XrayTaskCard.fields; the Description as XrayQuestionBody's blocks),
/// shared by the task card and the ref card's first tab (XrayRefPopover), so the two never list different fields.
struct XrayTaskFields: View {
    let task: XrayTasks.Task
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            ForEach(Array(XrayTaskCard.fields(task, now: now).enumerated()), id: \.offset) { _, f in
                if XrayTaskCard.structured(f.label) {
                    // #2350 S4: the description as blocks (options, updates, inline styles), read block by block
                    VStack(alignment: .leading, spacing: sz(2)) {
                        Text(verbatim: f.label).font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
                            .accessibilityAddTraits(.isHeader)
                        XrayQuestionBodyView(text: f.value, size: 11.5)
                    }
                } else {
                    VStack(alignment: .leading, spacing: sz(1)) {
                        Text(verbatim: f.label).font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
                        Text(verbatim: f.value).font(Neon.font(11.5)).foregroundStyle(XrayInk.textPrimary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(f.label): \(f.value)")
                }
            }
        }
    }
}

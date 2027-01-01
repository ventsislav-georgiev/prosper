import AppKit
import ProsperDCH
import SwiftUI

// #2912 (#2900): the drawing of the agents map (AgentMapModel has its slots, sizes and words). Layout A: one fixed slot per
// session with a drop in it, and one vessel per kind of agent beside them. Everything is still but
// the surface of a level (AgentMapLiquid), and that only while AgentMapMotion lets it.

/// The map's marks and colours, all from the theme and the sidebar's state colours.
enum AgentMapLook {
    /// SF Symbols. Done and Idle differ here (elsewhere they share a dot), as on the map no colour stands alone.
    /// #3294: nil: another Mac that does not answer, the hollow dot of its row.
    static func symbol(_ s: AgentState?) -> String {
        switch s {
        case .blocked: "exclamationmark"
        case .working: "asterisk"
        case .done: "checkmark"
        case .idle: "moon.fill"
        case nil: "circle"
        }
    }

    /// The state's colour on a tile: at least 3:1 on the card. Increase Contrast: the full text colour.
    static func ink(_ s: AgentState?) -> Color {
        ThemeRuntime.increaseContrast ? Neon.textPrimary : agentGlyphColor(s, sidebar: Neon.card)
    }

    /// The mark on a drop: black or white, whichever reads better on it.
    static func onDrop(_ ink: Color) -> Color {
        ThemeRuntime.contrastRatio(ink, .black) >= ThemeRuntime.contrastRatio(ink, .white) ? .black : .white
    }

    /// Sizes and the level glide; nil under Reduce Motion: they change at once.
    static func motion(reduceMotion: Bool) -> Animation? { reduceMotion ? nil : .easeInOut(duration: 0.4) }

    /// The room for a drop and the words' height, in a slot of this size.
    static func parts(_ slot: CGSize) -> (pad: CGFloat, words: CGFloat, drop: CGFloat, large: Bool) {
        let large = slot.height >= sz(140), pad = sz(large ? 10 : 6), words = sz(large ? 52 : 40)
        return (pad, words, max(sz(12), min(slot.width - 2 * pad, slot.height - 2 * pad - words - sz(2))), large)
    }
    /// The dashed ring of a session without a number, as a part of the room across. The same on every tile.
    static let ring: CGFloat = 0.45

    /// #3294: another Mac's badge stands in the tile's corner, this far in, and has the room beside the drop; never less than
    /// its symbol needs, as a drop is round and leaves the corner free.
    static var badgeInset: CGFloat { sz(5) }
    static func badgeRoom(_ slot: CGSize) -> CGFloat { max(sz(22), (slot.width - parts(slot).drop) / 2 - badgeInset - sz(3)) }
}

struct AgentMapView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // re-themes in place, as AgentStatsView
    @ObservedObject var map: AgentMapModel
    /// A tile was pressed: open its session.
    let pick: (AgentSessionKey) -> Void
    let close: () -> Void
    /// #3226: whose sessions these are, for a tile's menu; nil: no menu.
    var sessions: AgentWindowModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle().fill(Neon.stroke).frame(height: 1)
            HStack(alignment: .top, spacing: sz(16)) {
                Group {
                    if map.shown.tiles.isEmpty {
                        Text(AgentMapWords.empty).font(Neon.font(13)).foregroundStyle(Neon.textSecondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        GeometryReader { geo in
                            grid(map.grid(in: geo.size))
                                .onChange(of: geo.size, initial: true) { _, new in map.size = new }
                        }
                    }
                }
                side
            }
            .padding(sz(16))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsBackground())
    }

    private var topBar: some View {
        HStack(spacing: sz(8)) {
            Button(action: close) { Image(systemName: "chevron.left").font(Neon.font(12, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(Neon.textPrimary)
                .help("Back (Esc)")
                .accessibilityLabel("Back")
            Text(AgentMapWords.title).font(Neon.font(13.5, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .accessibilityAddTraits(.isHeader)
            if !map.shown.tiles.isEmpty {
                Text(AgentMapWords.summary(map.shown.tiles) + "  " + (map.shown.useIsOld ? AgentMapWords.useIsOld : AgentMapWords.legend))
                    .font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        // the window's buttons sit at the top left: the bar starts past them
        .padding(.leading, sz(78)).padding(.trailing, sz(14))
        .padding(.top, AgentSidebarTitleRow.padTop).padding(.bottom, sz(8))
        .background(AgentWindowDragArea())
    }

    // MARK: the slots

    @ViewBuilder private func grid(_ g: AgentMapGrid) -> some View {
        if g.scrolls {
            ScrollViewReader { reader in
                // Scroll bars that take room (a mouse, "Show scroll bars: Always") are not in the room scrollTo reckons with.
                ScrollView([.vertical, .horizontal]) { slots(g).background(OverlayScrollerStyle()) }
                    // The arrows can leave what is in view: only as far as the tile needs.
                    .onChange(of: map.selected) { _, key in if let key { reader.scrollTo(key) } }
            }
        } else {
            slots(g)
        }
    }

    private func slots(_ g: AgentMapGrid) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(map.shown.tiles) { t in
                let f = g.frame(t.slot)
                AgentMapTileButton(tile: t, slot: f.size, selected: map.selected == t.key, still: reduceMotion,
                                   contrast: ThemeRuntime.increaseContrast, theme: liveTheme.generation) {
                    map.select(t.key)
                    pick(t.key)
                }
                .equatable()
                .modifier(AgentMapTileMenus(key: t.key, sessions: sessions))
                // Placed by its guides, not by an offset: the scroll view must find it where it is drawn.
                .alignmentGuide(.leading) { _ in -f.minX }
                .alignmentGuide(.top) { _ in -f.minY }
                .accessibilitySortPriority(-Double(t.slot))
            }
        }
        .frame(width: max(g.size.width, g.content.width), height: max(g.size.height, g.content.height), alignment: .topLeading)
    }

    // MARK: the levels

    private var side: some View {
        VStack(spacing: sz(16)) {
            if let line = map.shown.poolIsOff ? AgentMapWords.poolOff : map.shown.levels.isEmpty ? AgentMapWords.noAccounts : nil {
                Text(line).font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(map.shown.levels, id: \.harness) {
                AgentMapVessel(level: $0, still: reduceMotion, motion: map.motion ?? .inert, map: map,
                               limits: map.limits?.harness == $0.harness ? map.limits?.value : nil)
            }
            Spacer(minLength: 0)
        }
        .frame(width: sz(132))
    }
}

/// One session: a real button, drawn again only when something of its own changed.
struct AgentMapTileButton: View, Equatable {
    let tile: AgentMapTile
    let slot: CGSize
    let selected: Bool
    let still: Bool
    /// The look it was drawn with: a change draws it again.
    let contrast: Bool
    let theme: Int
    let action: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.tile == b.tile && a.slot == b.slot && a.selected == b.selected && a.still == b.still && a.contrast == b.contrast && a.theme == b.theme
    }

    var body: some View {
        let p = AgentMapLook.parts(slot), ink = AgentMapLook.ink(tile.state)
        Button(action: action) {
            VStack(spacing: sz(2)) {
                drop(p.drop, ink).frame(maxWidth: .infinity, maxHeight: .infinity)
                words(ink, large: p.large).frame(height: p.words)
            }
            .padding(p.pad)
            .frame(width: slot.width, height: slot.height)
            .background(RoundedRectangle(cornerRadius: sz(12)).fill(Neon.card))
            .overlay(RoundedRectangle(cornerRadius: sz(12)).strokeBorder(selected ? Neon.textPrimary : Neon.stroke, lineWidth: selected ? 2 : 1))
            .overlay(alignment: .topLeading) { if let mac = tile.mac { badge(mac) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(AgentMapWords.help(tile))
        .accessibilityLabel(AgentMapWords.spoken(tile))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// #3294: the sidebar's own badge: with the Mac's name where that fits, else its symbol alone. The button says the Mac.
    private func badge(_ mac: AgentMapMac) -> some View {
        ViewThatFits(in: .horizontal) {
            AgentSidebarRowView.hostBadge(mac.name, host: mac.host, selected: false)
            AgentSidebarRowView.hostBadge(nil, host: mac.host, selected: false)
        }
        .frame(maxWidth: AgentMapLook.badgeRoom(slot), alignment: .leading)
        .padding(AgentMapLook.badgeInset)
        .accessibilityHidden(true)
    }

    private func words(_ ink: Color, large: Bool) -> some View {
        VStack(spacing: sz(1)) {
            Text(verbatim: tile.title).font(Neon.font(large ? 13 : 10.5, weight: .semibold))
                .foregroundStyle(tile.mac?.stale == nil ? Neon.textPrimary : Neon.textSecondary)
                .truncationMode(.tail)
            if let state = AgentMapWords.state(tile) {
                HStack(spacing: sz(3)) {
                    // Hidden: SwiftUI reads a check mark image as "selected", and the button would say so of every Done tile.
                    Image(systemName: AgentMapLook.symbol(tile.state)).font(Neon.font(large ? 10 : 8, weight: .bold)).foregroundStyle(ink)
                        .accessibilityHidden(true)
                    Text(state).font(Neon.font(large ? 11 : 9.5, weight: .medium))
                        .foregroundStyle(tile.state == nil ? Neon.textSecondary : Neon.textPrimary)
                }
            }
            Text(tile.fresh ? AgentMapWords.use(tile.use, short: slot.width < sz(190)) : AgentMapWords.notFresh)
                .font(Neon.font(large ? 10.5 : 9)).foregroundStyle(Neon.textSecondary)
        }
        .lineLimit(1)
    }

    @ViewBuilder private func drop(_ room: CGFloat, _ ink: Color) -> some View {
        let across = tile.area.map { room * CGFloat($0.squareRoot()) } ?? room * AgentMapLook.ring
        ZStack {
            if tile.area != nil {
                if contrast {
                    Circle().fill(ink)
                } else {
                    Circle().fill(ink)
                        .overlay(Circle().fill(RadialGradient(colors: [.white.opacity(0.45), .clear], center: UnitPoint(x: 0.36, y: 0.24),
                                                              startRadius: 0, endRadius: across * 0.55)))
                        .overlay(Circle().fill(LinearGradient(colors: [.clear, .black.opacity(0.18)], startPoint: .center, endPoint: .bottom)))
                }
                if tile.state == .blocked {
                    Image(systemName: AgentMapLook.symbol(.blocked)).font(.system(size: max(7, min(across * 0.45, sz(40))), weight: .bold))
                        .foregroundStyle(AgentMapLook.onDrop(ink)).accessibilityHidden(true)
                }
            } else {
                Circle().strokeBorder(Neon.textSecondary, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
        }
        .frame(width: across, height: across)
        // A row kept from an older list is paler; under Increase Contrast only the words say it.
        .opacity(tile.fresh || contrast ? 1 : 0.45)
        .overlay(alignment: .topTrailing) {
            if let n = AgentMapWords.badge(tile.questions) {
                Text(n).font(Neon.font(9, weight: .bold)).foregroundStyle(Neon.card).fixedSize()
                    .padding(.horizontal, sz(4)).frame(minWidth: sz(15), minHeight: sz(15))
                    .background(Capsule().fill(Neon.textPrimary))
                    // Its own edge: under Increase Contrast the badge and the drop have one colour.
                    .background(Capsule().fill(Neon.card).padding(-1.5))
                    // On the drop's edge at half past one, not at the corner of its square.
                    .offset(x: sz(7) - across * 0.146, y: across * 0.146 - sz(7))
            }
        }
        .animation(AgentMapLook.motion(reduceMotion: still), value: across)
    }
}

/// #3226: a right-click on a tile. It holds the key and the model alone, so that no redraw of the map (a poll, the selection) or
/// of the tile declares an open menu anew.
struct AgentMapTileMenus: ViewModifier {
    let key: AgentSessionKey
    let sessions: AgentWindowModel?

    @ViewBuilder func body(content: Content) -> some View {
        if let sessions { content.contextMenu { AgentMapTileMenu(key: key, sessions: sessions) } } else { content }
    }
}

/// The menu of the session's row in the sidebar, itself. Built when it opens, as that one; that is also when its tile is selected.
struct AgentMapTileMenu: View {
    let key: AgentSessionKey
    let sessions: AgentWindowModel

    var body: some View {
        // On the next turn: a body changes nothing that is drawn.
        let _ = DispatchQueue.main.async { [weak sessions] in sessions?.map?.menuOpens(key) }
        AgentRowMenu(id: AgentWindowModel.liveRow(key), model: sessions)   // #3294: of another Mac too
    }
}

/// The week of one kind of agent: a glass with its level, and the level in words. #3225: a button that opens the plan limits
/// behind it, in the plan usage line's own popover.
struct AgentMapVessel: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // its colours and sizes are among no input of its own
    let level: AgentMapLevel
    let still: Bool
    var motion = AgentMapMotion.inert
    /// Told of a press and of the focus; not watched, `limits` is what it says.
    var map: AgentMapModel?
    /// Open at this vessel.
    var limits: AgentPlanLimits?
    @FocusState private var focused: Bool

    var body: some View {
        Button { map?.toggleLimits(level.harness) } label: { face.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .focused($focused)
            .onChange(of: focused) { _, on in map?.focusLevel(level.harness, on) }
            .help(AgentMapWords.opensLimits)
            .accessibilityLabel(AgentMapWords.spoken(level))
            // The vessels stand at the window's right edge: the limits open to their left.
            .planLimitsPopover(limits, arrowEdge: .leading, onClose: { map?.closeLimits(level.harness) },
                               onSettings: { map?.openSettings() })
    }

    /// What is drawn, pressed or not.
    var face: some View {
        let hc = ThemeRuntime.increaseContrast, glass = RoundedRectangle(cornerRadius: sz(18))
        return VStack(spacing: sz(3)) {
            ZStack {
                if let free = level.free {
                    glass.fill(Neon.card)
                    AgentMapLiquid(part: free, ink: hc ? Neon.stroke : Neon.blue, still: still,
                                   // An old reading is paler; under Increase Contrast only the words say it.
                                   opacity: hc || AgentMapWords.age(level) == nil ? 1 : 0.5, glass: glass,
                                   waves: !still && !hc && AgentMapWords.age(level) == nil, motion: motion)
                    glass.strokeBorder(hc ? Neon.textPrimary : Neon.textSecondary, lineWidth: hc ? 2 : 1)
                } else {
                    glass.strokeBorder(Neon.textSecondary, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                }
            }
            .frame(width: sz(84)).frame(minHeight: sz(48), maxHeight: sz(190))
            .padding(.bottom, sz(3))
            Text(verbatim: level.title).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            Text(AgentMapWords.week(level)).font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
            ForEach([AgentMapWords.accounts(level), AgentMapWords.age(level)].compactMap { $0 }, id: \.self) {
                Text($0).font(Neon.font(10)).foregroundStyle(Neon.textSecondary)
            }
        }
        .lineLimit(1)
    }
}

/// The liquid in a vessel, `part` of its height (0 to 1). Its surface waves (#2906) while `waves` and `motion` both let it; then
/// the liquid ends where the wave is lowest, and AgentMapWave draws the rest.
struct AgentMapLiquid: View {
    let part: Double
    let ink: Color
    let still: Bool
    let opacity: Double
    let glass: RoundedRectangle
    /// Nothing about this level or the settings is against it.
    let waves: Bool
    @ObservedObject var motion: AgentMapMotion

    /// The liquid's height in a vessel this high; 0 for a number that is none.
    static func height(_ part: Double, in whole: CGFloat) -> CGFloat { part.isFinite ? whole * CGFloat(max(0, min(1, part))) : 0 }

    /// How far a wave goes above and below a level this high: a few points, and less near the bottom and the top, so that it
    /// stays in the vessel and an empty or full one has none.
    static func lift(_ height: CGFloat, in whole: CGFloat) -> CGFloat { max(0, min(sz(3), 0.3 * min(height, whole - height))) }

    private func sizes(_ whole: CGFloat) -> (height: CGFloat, lift: CGFloat) {
        let height = Self.height(part, in: whole)
        return (height, waves && motion.isOn ? Self.lift(height, in: whole) : 0)
    }

    var body: some View {
        GeometryReader { geo in
            let (height, lift) = sizes(geo.size.height)
            Rectangle().fill(ink)
                .frame(height: height - lift)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .animation(AgentMapLook.motion(reduceMotion: still), value: part)
        .opacity(opacity)
        .clipShape(glass)
        // Beside the liquid with a clip of its own: inside the same clip its view alone changed the edge of a full level.
        .overlay {
            GeometryReader { geo in
                let (height, lift) = sizes(geo.size.height), foot = min(1, height - lift)   // they overlap: no line between
                AgentMapWave(ink: ink, lift: lift, foot: foot, motion: motion)
                    .frame(height: 2 * lift + foot)
                    .padding(.bottom, height - lift - foot)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .animation(AgentMapLook.motion(reduceMotion: still), value: part)
            .clipShape(glass)
        }
    }
}

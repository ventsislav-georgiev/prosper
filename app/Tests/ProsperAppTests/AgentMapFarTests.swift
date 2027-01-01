import AppKit
import Combine
import ProsperClipboard
@testable import ProsperDCH
import SwiftUI
import XCTest
@testable import ProsperApp

// #3294: the sessions of another Mac on the agents map. The list of the other Macs is made-up JSON handed to a fake runner; no
// dch, no host, no pool; no window and no menu is shown. Of the life cycle rows, "failed rollback" and "foreign signer" do not
// apply: the map writes nothing and loads no code.

@MainActor
final class AgentMapFarTests: XCTestCase {
    private typealias Lister = AgentWindowRemoteRowsTests.Lister

    private static let studio = "studio.local"
    private static let far = AgentSessionKey(dir: "@studio.local", name: "api")
    private static let farRow = AgentSidebar.RowID.remote(host: "studio.local", name: "api")
    private static let here = AgentWindowRemoteRowsTests.localKey

    /// `group`: nil: its Mac does not say; "": in none.
    private static func row(_ name: String = "api", host: String = studio, state: String = "idle", stale: Bool = false,
                            group: String? = nil, output: Int? = nil, more: String = "") -> String {
        let g = group.map { #","group":\#($0.isEmpty ? "null" : "\"\($0)\"")"# } ?? ""
        let u = output.map {
            #","usage":{"window_s":86400,"at":1767000000,"source":"codex","models":[{"model":"gpt-5","input":0,"output":\#($0),"cache_read":0}]}"#
        } ?? ""
        return #"{"name":"\#(name)","alias":"","host":"\#(host)","state":"\#(state)","stale":\#(stale),"cwd":"/Users/example/far","agent":"codex"\#(g)\#(u)\#(more)}"#
    }
    private static func list(_ rows: String..., hosts: [(String, [String])] = []) -> String {
        guard !hosts.isEmpty else { return "[\(rows.joined(separator: ","))]" }
        let h = hosts.map { h, g in #"{"host":"\#(h)","stale":false,"groups":[\#(g.map { #"{"name":"\#($0)"}"# }.joined(separator: ","))]}"# }
        return #"{"sessions":[\#(rows.joined(separator: ","))],"hosts":[\#(h.joined(separator: ","))]}"#
    }

    override func setUp() async throws {
        let saved = (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        _ = ThemeStore.shared
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        addTeardownBlock { @MainActor in (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = saved }
    }

    /// A visible window on a made-up list; its map has no pool, so what dch counted is there at once.
    @MainActor private final class Rig {
        let m: AgentWindowModel, store: AgentIslandStore, log: AgentWindowRemoteRowsTests.Log
        let lister: Lister
        var opened: [String] = [], time = 1_000_000.0
        private(set) var fire: (@MainActor @Sendable () -> Void)?

        init(_ json: String, _ names: [String] = ["api", "web"]) {
            let base = AgentWindowRemoteRowsTests()
            lister = Lister(json)
            (m, store, log) = base.model(lister, sessions: names.map { base.session($0) })
            store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 311, 0])
            store.sessionGroups = [SessionGroup(id: "w1", name: "Work", pattern: "zzz")]
            m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
            m.openSession = { [unowned self] in opened.append($0.key.dir + " " + $0.key.name) }
            m.statsBins = { [] }
            m.statsAXPost = { _, _ in }
            m.makeMap = { [unowned self] in
                AgentMapModel(pool: { nil }, power: MapPowerFake().power, now: { [unowned self] in time }, after: { [unowned self] _, f in
                    fire = f
                    return AnyCancellable {}
                })
            }
            m.setMapOn(true)
        }

        /// The other Macs' next list.
        func list(_ json: String?) {
            lister.answer(json)
            log.clock += AgentWindowModel.remoteEvery
            m.refresh()
        }
        /// The map's next read of the use.
        func read() {
            time += 10
            fire?()
        }
        var tiles: [AgentMapTile] { m.map?.shown.tiles ?? [] }
        func tile(_ k: AgentSessionKey) throws -> AgentMapTile { try XCTUnwrap(tiles.first { $0.key == k }, "\(k)") }
        var slots: [AgentSessionKey: Int] { Dictionary(tiles.map { ($0.key, $0.slot) }, uniquingKeysWith: { a, _ in a }) }
    }

    private func rig(_ json: String, _ names: [String] = ["api", "web"]) -> Rig {
        let r = Rig(json, names)
        addTeardownBlock { @MainActor in r.m.close() }
        return r
    }

    // MARK: M1, M7: which, and where

    func testTheMapHasEverySessionTheSidebarShowsInItsPlace() {
        let r = rig(Self.list(Self.row(group: ""), Self.row("build", state: "blocked", group: "WORK"), Self.row("night", group: "Night"),
                              Self.row("old", host: "mini.local"), hosts: [(Self.studio, ["Work", "Night"]), ("mini.local", [])]))
        let calls = r.m.remoteCalls
        r.m.openMap()
        XCTAssertEqual(r.tiles.map { ($0.mac?.name ?? "here") + " " + $0.title },
                       ["here api", "studio api", "here web", "studio build", "studio night", "mini old"],
                       "by name among those here, this Mac's group of that name, a group only that Mac has, then no word of a group")
        let sidebar = r.m.sections.flatMap(\.rows).filter { $0.record == nil }.map(\.id)
        XCTAssertEqual(Set(r.tiles.map { AgentWindowModel.liveRow($0.key) }), Set(sidebar))
        XCTAssertEqual(r.tiles.count, sidebar.count)
        XCTAssertEqual(r.m.remoteCalls, calls, "no read of its own")
    }

    func testABlockOfAnotherMacStandsAfterItsAgent() throws {
        var far = try XCTUnwrap(AgentRemoteList.parse(Data(Self.list(Self.row(group: ""), Self.row("page", group: ""), Self.row("aaa", group: "")).utf8))).rows
        let i = try XCTUnwrap(far.firstIndex { $0.name == "page" })
        far[i].block = DchListRow.Block(type: "web", title: "Preview", beside: "api")
        XCTAssertEqual(AgentMapRow.list([], groups: [], blocks: true, remote: far).map(\.title), ["aaa", "api", "Preview"])
        XCTAssertEqual(AgentMapRow.list([], groups: [], remote: far).map(\.title), ["aaa", "api", "page"], "blocks off: a row like others")
    }

    func testWithNoOtherMacTheMapIsAsItWas() {
        let base = AgentWindowRemoteRowsTests(), list = ["web", "api", "x-qa"].map { base.session($0) }, groups = SessionGroup.sidekicks("-qa")
        let alone = AgentMapRow.list(list, groups: groups)
        XCTAssertEqual(AgentMapRow.list(list, groups: groups, remote: [], remoteHosts: [.init(host: "mini", stale: true, groups: nil)]), alone)
        XCTAssertTrue(alone.allSatisfy { $0.mac == nil })
        let r = rig("[]")
        r.m.openMap()
        XCTAssertEqual(r.tiles.map(\.title), ["api", "web"])
        XCTAssertEqual(r.tiles.map { AgentMapWords.spoken($0) }, ["api, Idle, use not known", "web, Idle, use not known"])
    }

    // MARK: M2: who is who, and the slots

    func testTheSameNameOnBothMacsIsTwoTilesAndALateListMovesNobody() throws {
        let r = rig("[]", ["web", "api", "docs"])
        r.m.openMap()
        let before = r.slots
        XCTAssertEqual(before.count, 3, "precondition: this Mac's")
        // Its groups come later than its sessions, and then in another order.
        r.list(Self.list(Self.row(), Self.row("build"), Self.row("night")))
        let after = r.slots
        XCTAssertEqual(after.count, 6)
        for (k, slot) in before { XCTAssertEqual(after[k], slot, "\(k)") }
        XCTAssertNotEqual(after[Self.here], after[Self.far])
        for groups in [["Day", "Night"], ["Night", "Day"]] {
            r.list(Self.list(Self.row(group: ""), Self.row("build", group: "Day"), Self.row("night", group: "Night"), hosts: [(Self.studio, groups)]))
            XCTAssertEqual(r.slots, after, "\(groups)")
        }
        XCTAssertEqual(try r.tile(Self.here).mac, nil)
        XCTAssertEqual(try r.tile(Self.far).mac, AgentMapMac(host: Self.studio, name: "studio"))
    }

    func testAMoveToAGroupOfThisMacsNameLaysAllOutAsALocalOneDoes() {
        func row(_ n: String, _ g: String) -> AgentMapRow { AgentMapRow(key: AgentSessionKey(dir: "@h", name: n), group: g, title: n, state: .idle) }
        var s = AgentMapSlots()
        s.take([row("a", ""), row("b", ""), row("c", "w1")])
        s.take([row("b", ""), row("a", "w1"), row("c", "w1")])
        XCTAssertEqual(s.keys.compactMap { $0?.name }, ["b", "a", "c"])
    }

    func testWhatItsUseIsKeptUnderIsNeverThatOfASessionHere() throws {
        let base = AgentWindowRemoteRowsTests()
        var codex = base.session("api")
        codex.agent = "codex"
        codex.claudeSessionID = nil
        let far = try XCTUnwrap(AgentRemoteList.parse(Data(Self.list(Self.row(), Self.row(host: "mini.local")).utf8))).rows
        let ids = AgentMapRow.list([codex, base.session("web")], groups: [], remote: far).map(\.useID)
        XCTAssertEqual(Set(ids).count, 4)
        XCTAssertEqual(ids.filter { $0.hasPrefix("@") }, ["@mini.local\u{0}api", "@studio.local\u{0}api"])
    }

    // MARK: M3: what it used

    func testItsUseIsWhatItsMacSaysElseNotKnown() throws {
        let r = rig(Self.list(Self.row(output: 300), Self.row("build", output: 100), Self.row("quiet", output: 0), Self.row("night")))
        r.m.openMap()
        func words(_ name: String) throws -> String { AgentMapWords.use(try r.tile(AgentSessionKey(dir: "@studio.local", name: name)).use) }
        XCTAssertEqual(try ["api", "build", "night"].map(words), ["75% of the use seen today", "25% of the use seen today", "Use not known"])
        XCTAssertTrue(try r.tile(AgentSessionKey(dir: "@studio.local", name: "night")).area == nil, "no drop, the ring")
        XCTAssertEqual(AgentMapWords.use(try r.tile(Self.here).use), "Use not known", "its namesake here has none of it")
        XCTAssertFalse(try r.tile(Self.far).byConversation)
    }

    /// The pool is asked about it as about a session it does not know; the week levels are asked of nobody's sessions.
    func testThePoolOfThisMacIsNotToldThatItKnowsIt() throws {
        let r = rig(Self.list(Self.row(output: 300), Self.row("night")))
        var asked: [AgentMapSession] = []
        r.m.makeMap = {
            AgentMapModel(pool: {
                AgentMapPool(open: { AgentMapReader(read: { s, _ in asked = s; return Task { nil } }, close: {}) }, levels: { _ in [] })
            }, power: MapPowerFake().power, now: { 1_000_000 }, after: { _, _ in AnyCancellable {} })
        }
        r.m.openMap()
        let far = asked.filter { $0.id.hasPrefix("@") }
        XCTAssertEqual(far.map(\.id), ["@studio.local\u{0}api"], "the one that says nothing is not asked about")
        XCTAssertTrue(far.allSatisfy { !$0.isPooled && $0.usage != nil })
    }

    func testANewCountAloneAsksForNoBuildOfTheSidebar() throws {
        func list(_ n: Int) throws -> AgentRemoteList { try XCTUnwrap(AgentRemoteList.parse(Data(Self.list(Self.row(output: n)).utf8))) }
        let old = try list(1)
        XCTAssertTrue(old.rows.first?.usage != nil, "precondition: read")
        XCTAssertEqual(try list(2).change(from: old), .times)
        let r = rig(Self.list(Self.row(output: 100), Self.row("build", output: 100)))
        r.m.openMap()
        let builds = r.m.sectionBuilds
        r.list(Self.list(Self.row(output: 300), Self.row("build", output: 100)))
        r.read()
        XCTAssertEqual(AgentMapWords.use(try r.tile(Self.far).use), "75% of the use seen today", "the map has it")
        XCTAssertEqual(r.m.sectionBuilds, builds)
    }

    // MARK: M4: a click and Return

    func testAPickIsAClickOnItsRow() throws {
        let clicked = rig(Self.list(Self.row())), picked = rig(Self.list(Self.row())), returned = rig(Self.list(Self.row()))
        for r in [clicked, picked, returned] { r.m.select(.live(Self.here)) }
        clicked.m.click(Self.farRow)
        picked.m.openMap()
        picked.m.pickOnMap(Self.far)
        returned.m.openMap()
        returned.m.map?.select(Self.far)
        XCTAssertTrue(returned.m.mapKey(.open))
        XCTAssertEqual(clicked.m.selection, Self.farRow, "precondition")
        for r in [picked, returned] {
            XCTAssertTrue(r.m.map == nil)
            XCTAssertEqual(r.m.selection, Self.farRow)
            XCTAssertEqual(r.log.spawns, clicked.log.spawns)
            XCTAssertEqual(r.m.terminal.focusPending, clicked.m.terminal.focusPending)
        }
    }

    func testAPickOfOneThatEndedOrWhoseMacIsGoneDoesNothing() {
        let r = rig(Self.list(Self.row(), Self.row("build")))
        r.m.select(.live(Self.here))
        r.m.openMap()
        r.list(Self.list(Self.row("build")))
        r.m.pickOnMap(Self.far)
        XCTAssertTrue(r.m.map != nil, "ended: the map stays")
        r.list("[]")
        r.m.pickOnMap(AgentSessionKey(dir: "@studio.local", name: "build"))
        XCTAssertTrue(r.m.map != nil, "its Mac is gone")
        XCTAssertEqual(r.m.selection, .live(Self.here))
    }

    // MARK: M5: the menu

    private struct Parts {
        var items: [AgentMenuEntries] = [], switches: [AgentSwitchMenus] = [], moves: [AgentSidebarMenuEntries] = [], rows: [AgentRowMenu] = []
    }
    private func parts(_ body: Any) -> Parts {
        var p = Parts()
        func walk(_ v: Any, _ depth: Int) {
            switch v {
            case let x as AgentRowMenu: p.rows.append(x)
            case let x as AgentMenuEntries: p.items.append(x)
            case let x as AgentSwitchMenus: p.switches.append(x)
            case let x as AgentSidebarMenuEntries: p.moves.append(x)
            default: if depth < 12 { Mirror(reflecting: v).children.forEach { walk($0.value, depth + 1) } }
            }
        }
        walk(body, 0)
        return p
    }
    private func tileMenu(_ m: AgentWindowModel) throws -> Parts {
        let row = try XCTUnwrap(parts(AgentMapTileMenu(key: Self.far, sessions: m).body).rows.first)
        XCTAssertEqual(row.id, Self.farRow)
        return parts(row.body)
    }
    private static let grouped = list(row(group: ""), hosts: [(studio, ["Night"])])

    func testItsTileHasTheMenuOfItsRow() throws {
        let r = rig(Self.grouped), row = parts(AgentRowMenu(id: Self.farRow, model: r.m).body)
        r.m.openMap()
        let tile = try tileMenu(r.m)
        XCTAssertGreaterThan(row.items.first?.entries.count ?? 0, 3, "precondition: a full menu")
        XCTAssertEqual(tile.items.map(\.entries), row.items.map(\.entries))
        XCTAssertEqual(tile.switches.map(\.menus), row.switches.map(\.menus))
        XCTAssertEqual(tile.moves.map(\.entries), row.moves.map(\.entries))
        XCTAssertEqual(tile.moves.count, 1, "precondition: Move to group")
    }

    func testAnEntryThatOnlyActsLeavesTheMapAndOneThatAsksClosesIt() throws {
        let r = rig(Self.grouped)
        r.m.select(.live(Self.here))
        r.m.openMap()
        try tileMenu(r.m).items.first?.open()
        XCTAssertEqual(r.opened.count, 1)
        XCTAssertTrue(r.m.map != nil, "the map stays")
        for verb in [AgentWindowVerb.stop, .kill, .rename] {
            r.m.select(.live(Self.here))
            r.m.openMap()
            try tileMenu(r.m).items.first?.act(verb)
            XCTAssertTrue(r.m.map == nil, "\(verb)")
            XCTAssertEqual(verb == .rename ? r.m.renaming : r.m.confirming?.key, Self.far, "\(verb)")
            XCTAssertEqual(r.m.selection, Self.farRow, "\(verb)")
            XCTAssertEqual(r.m.rowToShow, Self.farRow, "\(verb)")
            r.m.confirm(false)
        }
    }

    func testNewGroupShowsAHiddenSidebar() throws {
        let saved = Preferences.agentWindowSidebarHidden
        defer { Preferences.agentWindowSidebarHidden = saved }
        Preferences.agentWindowSidebarHidden = true   // the in-memory test defaults
        let r = rig(Self.grouped)
        r.m.openMap()
        XCTAssertFalse(r.m.sidebarShown, "precondition")
        try tileMenu(r.m).moves.first?.run(.newGroup)
        XCTAssertTrue(r.m.map == nil)
        XCTAssertEqual(r.m.newGroup?.far?.name, "api")
        XCTAssertTrue(r.m.sidebarShown, "its field is there")
    }

    func testAnEntryOfOneThatEndedMeanwhileDoesNothing() throws {
        let r = rig(Self.grouped)
        r.m.select(.live(Self.here))
        r.m.openMap()
        let open = try tileMenu(r.m)
        r.list("[]")
        open.items.first?.open()
        open.items.first?.side()
        open.items.first?.act(.kill)
        open.moves.first?.run(.newGroup)
        XCTAssertTrue(r.m.map != nil, "the map stays")
        XCTAssertEqual(r.opened, [])
        XCTAssertTrue(r.m.confirming == nil && r.m.newGroup == nil)
        XCTAssertEqual(r.m.selection, .live(Self.here))
    }

    // MARK: M6: its Mac does not answer

    func testAMacThatDoesNotAnswerAndComesBack() throws {
        let asks = Self.row(state: "blocked", output: 300, more: #","questions":2"#)
        let r = rig(Self.list(asks, Self.row("build", output: 100)))
        r.m.openMap()
        let slots = r.slots, fresh = try r.tile(Self.far)
        XCTAssertEqual(AgentMapWords.spoken(fresh), "api, Needs input, 2 questions, 75 percent of the use seen today, On studio.local")
        r.list(Self.list(Self.row(state: "blocked", stale: true, output: 300, more: #","questions":2"#), Self.row("build", stale: true, output: 100)))
        let grey = try r.tile(Self.far)
        XCTAssertEqual(r.slots, slots)
        XCTAssertTrue(grey.state == nil && !grey.fresh && grey.questions == 0 && grey.area == nil)
        XCTAssertEqual(grey.use, .notKnown, "at once, not with the next read")
        XCTAssertEqual(AgentMapWords.state(grey), r.m.row(Self.farRow)?.detail, "the word of its row")
        XCTAssertEqual(AgentMapWords.spoken(grey), "api, Stale, use not known, not up to date, On studio.local")
        XCTAssertEqual(AgentMapWords.summary(r.tiles), "4 sessions.", "nobody is said to need input")
        r.read()
        XCTAssertEqual(try r.tile(Self.far), grey)
        r.list(Self.list(asks, Self.row("build", output: 100)))
        r.read()
        XCTAssertEqual(r.slots, slots, "in its slot")
        XCTAssertEqual(try r.tile(Self.far), fresh)
    }

    func testAStateItsMacDoesNotSayIsNotSaidHereEither() throws {
        let r = rig(Self.list(Self.row(state: "a word of tomorrow")))
        r.m.openMap()
        XCTAssertEqual(AgentMapWords.spoken(try r.tile(Self.far)), "api, use not known, On studio.local")
    }

    // MARK: M8: the words

    func testTheWordsNameTheMacAndShowNoOutsideTextRaw() throws {
        let host = #"stu\u202edio.local"#, r = rig(Self.list(Self.row(host: host, more: #","harness":"do\u202ecs""#)))
        r.m.openMap()
        let t = try XCTUnwrap(r.tiles.first { $0.mac != nil }), row = try XCTUnwrap(r.m.sections.flatMap(\.rows).first { $0.remote != nil })
        XCTAssertEqual(t.title, row.title)
        XCTAssertEqual(t.mac?.words, AgentSidebarRowView.hostWords(t.key.dir.dropFirst().description))
        for s in [AgentMapWords.help(t), AgentMapWords.spoken(t), t.mac?.name ?? "\u{202e}"] {
            XCTAssertFalse(s.unicodeScalars.contains("\u{202e}"), s.debugDescription)
        }
        let plain = rig(Self.list(Self.row()))
        plain.m.openMap()
        XCTAssertEqual(AgentMapWords.help(try plain.tile(Self.far)), "api\nUse not known\nOn studio.local")
        plain.list(Self.list(Self.row(stale: true)))
        XCTAssertEqual(AgentMapWords.help(try plain.tile(Self.far)), "api\nStale\nUse not known\nOn studio.local")
    }

    // MARK: the look

    func testTheBadgeFitsBesideTheDropAtEverySize() {
        func width(_ name: String?) -> CGFloat {
            NSHostingView(rootView: AgentSidebarRowView.hostBadge(name, host: Self.studio, selected: false)).fittingSize.width
        }
        for scale in [0.8, 1, 1.5] {
            ThemeRuntime.scale = scale
            let least = CGSize(width: AgentMapGrid.least.width * scale, height: AgentMapGrid.least.height * scale)
            for slot in [least, CGSize(width: least.width, height: AgentMapGrid.most * scale), CGSize(width: AgentMapGrid.most * scale, height: least.height)] {
                XCTAssertLessThanOrEqual(width(nil) + 1, AgentMapLook.badgeRoom(slot), "the symbol, \(slot) at \(scale)")
            }
            let wide = CGSize(width: AgentMapGrid.most * scale, height: 150 * scale)
            XCTAssertLessThanOrEqual(width("studio") + 1, AgentMapLook.badgeRoom(wide), "the name where there is room")
        }
    }

    private func picture(_ m: AgentMapModel, _ name: String, _ look: NSAppearance.Name) throws -> Data {
        let size = CGSize(width: 1000, height: 620)
        let (win, host) = AXTreeSupport.hosted(AgentMapView(map: m, pick: { _ in }, close: {}).environment(\._accessibilityReduceMotion, true), size)
        defer { win.contentView = nil; win.close() }
        win.appearance = NSAppearance(named: look)
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertFalse(win.isVisible)
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        if let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] {
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("map-far-\(name).png"))
        }
        return png
    }

    func testThePicturesWithBothKindsAndOneGrey() throws {
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let daylight = try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" })
        let r = rig(Self.list(Self.row(state: "working", output: 300), Self.row("build", state: "blocked", output: 100),
                              Self.row("night", host: "mini.local", stale: true)), ["api", "web", "docs"])
        r.m.openMap()
        let map = try XCTUnwrap(r.m.map)
        let without = AgentMapModel(pool: { nil }, power: MapPowerFake().power, now: { 1 }, after: { _, _ in AnyCancellable {} })
        without.open(map.shown.tiles.map { AgentMapRow(key: $0.key, title: $0.title, state: $0.state, fresh: $0.fresh) })
        defer { without.close() }
        var seen = Set<Data>()
        for (name, palette, look) in [("dark", ThemePalette.default, NSAppearance.Name.darkAqua), ("light", ThemePalette.load(for: daylight), .aqua)] {
            ThemeRuntime.palette = palette
            XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(AgentMapLook.ink(nil), Neon.card), 3, "\(name): the hollow dot")
            seen.insert(try picture(map, name, look))
            seen.insert(try picture(without, name + "-no-badge", look))
        }
        XCTAssertEqual(seen.count, 4)
    }

    func testVoiceOverReadsTheMacOnceAndOnItsTileAlone() throws {
        let r = rig(Self.list(Self.row()))
        r.m.openMap()
        let (win, host) = AXTreeSupport.hosted(AgentMapView(map: try XCTUnwrap(r.m.map), pick: { _ in }, close: {})
            .environment(\._accessibilityReduceMotion, true), CGSize(width: 1000, height: 620))
        let restore = AXTreeSupport.axOn()
        defer { restore(); win.contentView = nil; win.close() }
        let words = AgentMapWords.spoken(try r.tile(Self.far))
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads(words) } }.filter { !$0.ignored }
        XCTAssertEqual(tree.filter { $0.reads(words) }.count, 1)
        XCTAssertEqual(tree.filter { $0.label.contains("On studio.local") }.count, 1, "the badge is no element of its own")
        XCTAssertEqual(tree.first { $0.reads(words) }?.help, AgentMapWords.help(try r.tile(Self.far)))
    }
}

import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3192: a session of another Mac draws and says what a local one with the same values does, plus its Mac, exactly once.
/// Made-up names only; views are hosted in windows that are never shown.
@MainActor
final class AgentSidebarRemoteLookTests: XCTestCase {
    typealias Remote = AgentSidebar.Remote
    typealias Row = AgentSidebar.Row
    typealias Frames = [String: [String: CGRect]]
    static let now = AgentWindowD1Tests.now
    static let host = "mini.example.com"
    static let names = [host: "mini"]
    static let long = "a long name of a session that never fits"
    static let macKinds = ["hostName", "hostSymbol", "hostSymbolTwo"]
    /// Every part of a row but its Mac.
    static let parts = ["title", "age", "badges", "effort", "chipColumn", "block"]

    /// A window that is never shown, laying out on `backing` pixels per point whatever screen this Mac has.
    private final class PixelWindow: NSWindow {
        var backing: CGFloat = 2
        override var backingScaleFactor: CGFloat { backing }
    }

    static func meta(_ open: Int, merged: Int = 0) -> DchSessionMeta {
        DchSessionMeta(openPRs: (0..<open).map {
            DchSessionMeta.PR(url: "https://github.com/example/api/pull/\(12 + $0)", repo: "example/api", num: 12 + $0, title: "Fix \($0)")
        }, merged: merged)
    }

    func local(_ title: String, _ state: AgentState, model: String? = nil, effort: String? = nil, agents: Int = 0, shells: Int = 0,
               questions: Int? = nil, meta: DchSessionMeta? = nil, claude: Bool = true, details: AgentIslandRowDetails = .all) -> Row {
        var s = AgentSession(key: AgentSessionKey(dir: "/tmp/dch-test", name: title), alias: "", activity: Self.now - 840, state: state, agents: agents,
                             transcriptPath: claude ? "/Users/example/t/api.jsonl" : nil)
        s.agent = claude ? "claude" : nil
        (s.model, s.effort, s.questions, s.meta) = (model, effort, questions, meta)
        s.shells = (0..<shells).map { DchShell(id: "\($0)", pid: $0 + 1, started: 0, command: "make test") }
        return AgentSidebar.row(s, details: details, now: Self.now)
    }

    func atScales(_ scales: [CGFloat], _ body: (CGFloat) throws -> Void) rethrows {
        _ = ThemeStore.shared   // its first use seeds ThemeRuntime.scale: before the scale is set here
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for s in scales { ThemeRuntime.scale = s; try body(s) }
    }

    /// Each row's parts by its title and the probe's kind, all laid out once, each at its own width.
    func frames(_ rows: [(row: Row, width: CGFloat)], show: AgentIslandRowDetails = .all, backing: CGFloat = 2) -> Frames {
        final class Box { var seen: Frames = [:] }
        let box = Box()
        AgentSidebarRowView.probe = { kind, title, rect in box.seen[title, default: [:]][kind] = rect }
        defer { AgentSidebarRowView.probe = nil }
        let size = CGSize(width: rows.map(\.width).max() ?? 0, height: CGFloat(rows.count) * 80)
        let win = PixelWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        win.backing = backing
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 0) {
            ForEach(rows.indices, id: \.self) { i in
                AgentSidebarRowView(row: rows[i].row, selected: false, number: 4, show: show).frame(width: rows[i].width)
            }
        }.frame(maxHeight: .infinity, alignment: .top).environment(\._accessibilityReduceMotion, true))
        host.frame = CGRect(origin: .zero, size: size)
        win.contentView = host
        defer { win.contentView = nil; win.close() }
        let titles = Set(rows.map(\.row.title)), deadline = Date().addingTimeInterval(20)
        repeat {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        } while titles.contains(where: { box.seen[$0]?["title"] == nil || box.seen[$0]?["block"] == nil }) && Date() < deadline
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        return box.seen
    }

    // MARK: 5. Local rows

    /// The local rows of the table below, each title its own.
    var localRows: [Row] {
        var child = local("child", .idle)
        child.block = AgentSidebar.BlockChild(type: "page", agent: "bare", own: true)
        var ended = DchHistoryRecord(key: AgentSessionKey(dir: "/tmp/dch-test", name: "ended"), cwd: "/Users/example/api", ended: Self.now - 600, end: "exit 1", file: "ended")
        ended.updated = Self.now - 600
        return [local("bare", .idle), local("shell", .idle, claude: false),
                local("full", .working, model: "claude-opus-4-7", effort: "high", agents: 2, shells: 1, questions: 3, meta: Self.meta(2)),
                local("asks", .blocked, model: "claude-opus-4-7", effort: "high", agents: 2, meta: Self.meta(3, merged: 4)),
                local(Self.long, .done, model: "claude-opus-4-7", effort: "high", meta: Self.meta(1)), child, AgentSidebar.row(ended, now: Self.now)]
    }

    /// title, width, kind, then x, y, width, height at scale 1 on two pixels per point, from the commit before this change.
    static let before = """
    1 running shell|200|count.shells|63.21 25.0 22.0 13.0
    2 agents|200|count.agents|60.0 25.0 19.92 13.0
    3 open questions|200|count.questions|91.21 25.0 21.5 13.0
    4 merged pull requests|200|count.merged|85.93 25.0 17.0 13.0
    a long name of a session that never fits|200|age|117.0 25.5 26.0 13.0
    a long name of a session that never fits|200|block|32.0 7.0 111.0 32.0
    a long name of a session that never fits|200|chipColumn|151.0 19.0 39.0 0.0
    a long name of a session that never fits|200|slot|129.0 10.5 14.0 10.0
    a long name of a session that never fits|200|title|32.0 7.0 81.0 15.0
    asks|200|age|117.0 25.0 26.0 13.0
    asks|200|block|32.0 7.0 111.0 31.0
    asks|200|chipColumn|151.0 19.0 39.0 0.0
    asks|200|effort|103.0 10.0 40.0 12.0
    asks|200|slot|88.0 14.0 14.0 10.0
    asks|200|title|32.0 7.0 27.5 15.0
    bare|200|age|117.0 25.0 26.0 13.0
    bare|200|block|32.0 7.0 111.0 31.0
    bare|200|chipColumn|151.0 19.0 39.0 0.0
    bare|200|effort|103.0 10.0 40.0 12.0
    bare|200|slot|88.0 14.0 14.0 10.0
    bare|200|title|32.0 7.0 27.0 15.0
    child|200|age|117.0 25.0 26.0 13.0
    child|200|block|46.0 7.0 97.0 31.0
    child|200|chipColumn|151.0 19.0 39.0 0.0
    child|200|effort|103.0 10.0 40.0 12.0
    child|200|slot|88.0 14.0 14.0 10.0
    child|200|title|46.0 7.0 29.0 15.0
    ended|200|age|117.0 25.0 26.0 13.0
    ended|200|block|32.0 7.0 111.0 31.0
    ended|200|chipColumn|151.0 19.0 39.0 0.0
    ended|200|slot|129.0 10.5 14.0 10.0
    ended|200|title|32.0 7.0 38.0 15.0
    full|200|age|122.71 25.0 26.0 13.0
    full|200|block|31.79 7.0 116.92 31.0
    full|200|chipColumn|156.71 19.0 39.0 0.0
    full|200|effort|108.21 10.0 40.0 12.0
    full|200|slot|93.21 14.0 14.0 10.0
    full|200|title|31.79 7.0 19.0 15.0
    shell|200|age|117.0 25.0 26.0 13.0
    shell|200|block|32.0 7.0 111.0 31.0
    shell|200|chipColumn|151.0 19.0 39.0 0.0
    shell|200|slot|129.0 10.5 14.0 10.0
    shell|200|title|32.0 7.0 28.5 15.0
    1 running shell|274|count.shells|104.43 25.0 22.0 13.0
    2 agents|274|count.agents|98.0 25.0 19.92 13.0
    2 open pull requests|274|count.open|159.93 25.0 16.0 13.0
    3 open pull requests|274|count.open|146.93 25.0 16.0 13.0
    3 open questions|274|count.questions|132.43 25.0 21.5 13.0
    4 merged pull requests|274|count.merged|123.93 25.0 17.0 13.0
    a long name of a session that never fits|274|age|191.0 25.5 26.0 13.0
    a long name of a session that never fits|274|badges|121.5 10.0 95.5 12.0
    a long name of a session that never fits|274|block|32.0 7.0 185.0 32.0
    a long name of a session that never fits|274|chipColumn|225.0 19.0 39.0 0.0
    a long name of a session that never fits|274|slot|106.5 14.0 14.0 10.0
    a long name of a session that never fits|274|title|32.0 7.0 67.0 15.0
    asks|274|age|191.0 25.0 26.0 13.0
    asks|274|badges|121.5 10.0 95.5 12.0
    asks|274|block|32.0 7.0 185.0 31.0
    asks|274|chipColumn|225.0 19.0 39.0 0.0
    asks|274|slot|106.5 14.0 14.0 10.0
    asks|274|title|32.0 7.0 27.5 15.0
    bare|274|age|191.0 25.0 26.0 13.0
    bare|274|badges|121.5 10.0 95.5 12.0
    bare|274|block|32.0 7.0 185.0 31.0
    bare|274|chipColumn|225.0 19.0 39.0 0.0
    bare|274|slot|106.5 14.0 14.0 10.0
    bare|274|title|32.0 7.0 27.0 15.0
    child|274|age|191.0 25.0 26.0 13.0
    child|274|badges|121.5 10.0 95.5 12.0
    child|274|block|46.0 7.0 171.0 31.0
    child|274|chipColumn|225.0 19.0 39.0 0.0
    child|274|slot|106.5 14.0 14.0 10.0
    child|274|title|46.0 7.0 29.0 15.0
    ended|274|age|191.0 25.0 26.0 13.0
    ended|274|block|32.0 7.0 185.0 31.0
    ended|274|chipColumn|225.0 19.0 39.0 0.0
    ended|274|slot|203.0 10.5 14.0 10.0
    ended|274|title|32.0 7.0 38.0 15.0
    full|274|age|191.0 25.0 26.0 13.0
    full|274|badges|121.5 10.0 95.5 12.0
    full|274|block|32.0 7.0 185.0 31.0
    full|274|chipColumn|225.0 19.0 39.0 0.0
    full|274|slot|106.5 14.0 14.0 10.0
    full|274|title|32.0 7.0 19.0 15.0
    shell|274|age|191.0 25.0 26.0 13.0
    shell|274|block|32.0 7.0 185.0 31.0
    shell|274|chipColumn|225.0 19.0 39.0 0.0
    shell|274|slot|203.0 10.5 14.0 10.0
    shell|274|title|32.0 7.0 28.5 15.0
    1 running shell|420|count.shells|104.43 25.5 22.0 13.0
    2 agents|420|count.agents|98.0 25.5 19.92 13.0
    3 open questions|420|count.questions|132.43 25.5 21.5 13.0
    4 merged pull requests|420|count.merged|123.93 25.5 17.0 13.0
    a long name of a session that never fits|420|age|337.0 25.5 26.0 13.0
    a long name of a session that never fits|420|badges|267.5 10.0 95.5 12.0
    a long name of a session that never fits|420|block|32.0 7.0 331.0 32.0
    a long name of a session that never fits|420|chipColumn|371.0 19.0 39.0 0.0
    a long name of a session that never fits|420|slot|252.5 14.0 14.0 10.0
    a long name of a session that never fits|420|title|32.0 7.0 214.5 15.0
    asks|420|age|337.0 25.5 26.0 13.0
    asks|420|badges|267.5 10.0 95.5 12.0
    asks|420|block|32.0 7.0 331.0 32.0
    asks|420|chipColumn|371.0 19.0 39.0 0.0
    asks|420|slot|252.5 14.0 14.0 10.0
    asks|420|title|32.0 7.0 27.5 15.0
    bare|420|age|337.0 25.0 26.0 13.0
    bare|420|badges|267.5 10.0 95.5 12.0
    bare|420|block|32.0 7.0 331.0 31.0
    bare|420|chipColumn|371.0 19.0 39.0 0.0
    bare|420|slot|252.5 14.0 14.0 10.0
    bare|420|title|32.0 7.0 27.0 15.0
    child|420|age|337.0 25.0 26.0 13.0
    child|420|badges|267.5 10.0 95.5 12.0
    child|420|block|46.0 7.0 317.0 31.0
    child|420|chipColumn|371.0 19.0 39.0 0.0
    child|420|slot|252.5 14.0 14.0 10.0
    child|420|title|46.0 7.0 29.0 15.0
    ended|420|age|337.0 25.0 26.0 13.0
    ended|420|block|32.0 7.0 331.0 31.0
    ended|420|chipColumn|371.0 19.0 39.0 0.0
    ended|420|slot|349.0 10.5 14.0 10.0
    ended|420|title|32.0 7.0 38.0 15.0
    full|420|age|337.0 25.5 26.0 13.0
    full|420|badges|267.5 10.0 95.5 12.0
    full|420|block|32.0 7.0 331.0 32.0
    full|420|chipColumn|371.0 19.0 39.0 0.0
    full|420|slot|252.5 14.0 14.0 10.0
    full|420|title|32.0 7.0 19.0 15.0
    shell|420|age|337.0 25.0 26.0 13.0
    shell|420|block|32.0 7.0 331.0 31.0
    shell|420|chipColumn|371.0 19.0 39.0 0.0
    shell|420|slot|349.0 10.5 14.0 10.0
    shell|420|title|32.0 7.0 28.5 15.0
    """

    func testLocalRowsKeepEveryFrameTheyHadBeforeThisChange() throws {
        try atScales([1]) { _ in
            var got: [(part: String, rect: [Double])] = []
            for width in [200, 274, 420] {
                let seen = frames(localRows.map { ($0, CGFloat(width)) })
                for (title, kinds) in seen.sorted(by: { $0.key < $1.key }) {
                    for (kind, r) in kinds.sorted(by: { $0.key < $1.key }) where kind != "nameAt" && kind != "digitChip" {
                        got.append(("\(title)|\(width)|\(kind)", [r.minX, r.minY, r.width, r.height].map { (Double($0) * 100).rounded() / 100 }))
                    }
                }
            }
            if ProcessInfo.processInfo.environment["PROSPER_3192_DUMP"] != nil {
                for g in got { print("DUMP    \(g.part)|" + g.rect.map { "\($0)" }.joined(separator: " ")) }
                return
            }
            let was = Self.before.split(separator: "\n").map { l -> (part: String, rect: [Double]) in
                let f = l.split(separator: "|")
                return (f.dropLast().joined(separator: "|"), (f.last ?? "").split(separator: " ").compactMap { Double($0) })
            }
            XCTAssertEqual(got.map(\.part), was.map(\.part), "the very parts")
            for (g, b) in zip(got, was) {
                XCTAssertEqual(b.rect.count, 4, b.part)
                for (x, y) in zip(g.rect, b.rect) { XCTAssertEqual(x, y, accuracy: 0.51, "\(g) was \(b)") }
            }
        }
    }

    // MARK: Remote rows

    func far(_ title: String, _ state: AgentState?, stale: Bool = false, model: String? = nil, effort: String? = nil, agents: Int? = nil,
             shells: Int? = nil, questions: Int? = nil, meta: DchSessionMeta? = nil, activity: TimeInterval? = AgentSidebarRemoteLookTests.now - 840,
             agent: AgentSidebar.AgentKind? = .claude, details: AgentIslandRowDetails = .all) -> Row {
        AgentSidebar.row(Remote(host: Self.host, name: title, alias: "", stale: stale, cwd: nil, state: state, agent: agent, activity: activity,
                                agents: agents, shells: shells, questions: questions, meta: meta, model: model, effort: effort),
                         details: details, now: Self.now, names: Self.names)
    }

    func words(_ r: Row, _ show: AgentIslandRowDetails = .all) -> String {
        AgentSidebarRowView(row: r, selected: false, show: show).accessibilityWords
    }

    /// The usual sidebar's row.
    var usual: CGFloat { AgentWindowModel.fullSidebarWidth - sz(16) }

    /// A local and a remote row with every value the same, in `state`.
    func pair(_ title: String, _ state: AgentState, _ d: AgentIslandRowDetails = .all) -> (here: Row, there: Row) {
        (local(title, state, model: "claude-opus-4-7", effort: "high", agents: 2, shells: 1, questions: 3, meta: Self.meta(3, merged: 4), details: d),
         far(title, state, model: "Opus 4.7", effort: "high", agents: 2, shells: 1, questions: 3, meta: Self.meta(3, merged: 4), details: d))
    }

    // MARK: 1. Parity

    func testARemoteRowHasTheValuesTheWordsAndTheActionsOfALocalOneThenItsMac() {
        let full = AgentIslandRowDetails.all
        let table: [(String, AgentIslandRowDetails)] = [
            ("all", full), ("agents", with(full) { $0.agents = false }), ("open", with(full) { $0.openPRs = false }),
            ("merged", with(full) { $0.merged = false }), ("shells", with(full) { $0.shells = false }),
            ("questions", with(full) { $0.questions = false }), ("model", with(full) { $0.model = false }),
            ("effort", with(full) { $0.effort = false }), ("age", with(full) { $0.age = false }), ("state", with(full) { $0.state = false })]
        for (name, d) in table {
            for state in [AgentState.working, .idle, .blocked, .done] {
                let (l, r) = pair("api", state, d), at = "\(name) \(state)"
                XCTAssertEqual([l.title, l.detail, l.age, l.model ?? "", l.effort ?? ""], [r.title, r.detail, r.age, r.model ?? "", r.effort ?? ""], at)
                XCTAssertEqual(l.counts.map { "\($0.0) \($0.1)" }, r.counts.map { "\($0.0) \($0.1)" }, at)
                XCTAssertEqual(l.prs, r.prs, at)
                XCTAssertEqual(l.prLinks, r.prLinks, at)
                XCTAssertEqual([l.prCount, l.merged, l.agents, l.questions], [r.prCount, r.merged, r.agents, r.questions], at)
                XCTAssertTrue(l.state == r.state && l.agentKind == r.agentKind && l.modelSlot == r.modelSlot, at)
                XCTAssertEqual(words(r, d), words(l, d) + ", On mini.example.com", at)
                XCTAssertEqual(AgentSidebarRowView.countTabs(r).map(\.name), AgentSidebarRowView.countTabs(l).map(\.name), at)
                XCTAssertEqual(r.age.isEmpty, state == .working, at)
            }
        }
        let r = pair("api", .idle).there
        XCTAssertEqual(words(r), "api, Idle, Claude Code, model Opus 4.7, effort high, 2 agents, 1 running shell, 3 open questions, "
                       + "4 merged pull requests, 3 open pull requests, 14m ago, On mini.example.com")
        XCTAssertTrue(r.countHelp.isEmpty, "the shells' help is their count: the host sends no list")
        XCTAssertEqual(r.prs, ["api#12", "api#13", "+1"])
        XCTAssertEqual(far("api", .idle, activity: nil).age, "", "not said")
        XCTAssertEqual(far("api", .idle, activity: Self.now + 500).age, "now", "the two clocks differ")
        XCTAssertEqual(far("api", nil).age, "14m", "a state not said")
    }

    func with(_ d: AgentIslandRowDetails, _ change: (inout AgentIslandRowDetails) -> Void) -> AgentIslandRowDetails {
        var d = d
        change(&d)
        return d
    }

    /// Every part but the Mac stands where a local row has it: beside the Mac's name in a wide row, and on line one of a
    /// usual row whose title is long (there the Mac is on line two and the age before it).
    func testEveryPartStandsWhereALocalRowHasIt() throws {
        try atScales([0.7, 1, 1.4]) { scale in
            for state in [AgentState.working, .idle, .blocked, .done] {
                for (title, width) in [("api", sz(420)), (Self.long, usual)] {
                    let (l, r) = pair(title, state), at = "\(title) \(state) at \(scale)"
                    let a = try XCTUnwrap(frames([(l, width)])[title]), b = try XCTUnwrap(frames([(r, width)])[title])
                    let mac = Self.macKinds.filter { b[$0] != nil }
                    // At 1.4 the text is narrower for its size: the symbol just fits on line one there, or just does not.
                    if title != "api", scale > 1 { XCTAssertTrue(mac == ["hostSymbol"] || mac == ["hostSymbolTwo"], "\(mac) \(at)") } else {
                        XCTAssertEqual(mac, [title == "api" ? "hostName" : "hostSymbolTwo"], at)
                    }
                    XCTAssertTrue(a["badges"] != nil && a["age"] != nil, "control \(at)")
                    XCTAssertEqual(Set(a.keys), Set(b.keys).subtracting(Self.macKinds), at)
                    for kind in Self.parts {
                        guard let x = a[kind], let y = b[kind] else { continue }
                        XCTAssertEqual(x.minY, y.minY, accuracy: 0.51, "\(kind) \(at)")
                        XCTAssertEqual(x.height, y.height, accuracy: 0.51, "\(kind) \(at)")
                        if mac != ["hostSymbolTwo"], kind == "badges" || kind == "title" { continue }   // the Mac stands right of them
                        if mac == ["hostSymbolTwo"], kind == "age" { continue }
                        XCTAssertEqual(x.minX, y.minX, accuracy: 0.51, "\(kind) \(at)")
                        XCTAssertEqual(x.width, y.width, accuracy: 0.51, "\(kind) \(at)")
                    }
                    let end = try XCTUnwrap(b[mac.first ?? ""]), block = try XCTUnwrap(b["block"])
                    XCTAssertEqual(end.maxX, block.maxX, accuracy: 1, "one right edge \(at)")
                }
            }
        }
    }

    // MARK: 2. The model and the effort

    func testThisMacsDefaultHidesNoModelOfAnotherMacAndAbsentDrawsNoSlot() throws {
        let show = with(.all) { ($0.defaultModel, $0.defaultEffort) = ("opus", "high") }
        let (l, r) = pair("api", .idle)
        XCTAssertFalse(words(l, show).contains("model") || words(l, show).contains("effort"), "control: this Mac's own is hidden")
        XCTAssertTrue(words(r, show).contains("model Opus 4.7, effort high"))
        let both = frames([(r, 420)], show: show)["api"]
        XCTAssertTrue(both?["badges"] != nil && frames([(l, 420)], show: show)["api"]?["badges"] == nil)
        // What is drawn: the model, the effort, and whether each has a slot.
        func drawn(_ model: String?, _ effort: String?, _ d: AgentIslandRowDetails = .all) -> [String] {
            let me = AgentSidebarRowView(row: far("api", .idle, model: model, effort: effort, details: d), selected: false, show: d).modelEffort
            return [me.model ?? "-", me.effort ?? "-", me.modelSlot ? "slot" : "none", me.effortSlot ? "slot" : "none"]
        }
        XCTAssertEqual(drawn("Opus 4.7", "high"), ["Opus 4.7", "high", "slot", "slot"])
        XCTAssertEqual(drawn("Opus 4.7", nil), ["Opus 4.7", "-", "slot", "none"])
        XCTAssertEqual(drawn(nil, "high"), ["-", "high", "none", "slot"], "the effort alone")
        XCTAssertEqual(drawn(nil, nil), ["-", "-", "none", "none"])
        XCTAssertEqual(drawn("Opus 4.7", "high", with(.all) { $0.model = false }), ["-", "high", "none", "slot"])
        XCTAssertEqual(drawn("Opus 4.7", "high", with(.all) { $0.effort = false }), ["Opus 4.7", "-", "slot", "none"])
        let none = try XCTUnwrap(frames([(far("api", .idle), 420)])["api"]), one = try XCTUnwrap(frames([(far("api", .idle, effort: "high"), 420)])["api"])
        XCTAssertTrue(none["badges"] == nil && none["effort"] == nil, "no slot at all: \(none.keys)")
        let slot = try XCTUnwrap(one["badges"]), full = try XCTUnwrap(both?["badges"])
        XCTAssertLessThan(slot.width, full.width - 20, "the effort's own slot")
        XCTAssertEqual(words(far("api", .idle, effort: "high")), "api, Idle, Claude Code, effort high, 14m ago, On mini.example.com")
    }

    // MARK: 3. The Mac, once

    /// Every load of a row from 200 to 400 points: one badge, inside the row, at the row's one right edge, over nothing else.
    func testTheMacIsDrawnExactlyOnceAtEveryWidth() throws {
        var rows: [Row] = []
        for (i, title) in ["api", Self.long].enumerated() {
            rows += [far(title + " a\(i)", .idle),
                     far(title + " b\(i)", .blocked, model: "Sonnet 4.5", effort: "medium", agents: 2, shells: 1, questions: 3, meta: Self.meta(3, merged: 4)),
                     far(title + " c\(i)", .working, model: "Opus 4.7", agents: 9_999, shells: 9_999, questions: 9_999, meta: Self.meta(1, merged: 99_999)),
                     far(title + " d\(i)", nil, stale: true, model: "Opus 4.7", effort: "high", agents: 2, meta: Self.meta(2)),
                     far(title + " e\(i)", nil, effort: "high", activity: nil)]
            var child = far(title + " f\(i)", .idle, agent: nil)
            child.block = AgentSidebar.BlockChild(type: "page", agent: "api", own: false)
            rows.append(child)
        }
        var steps = Set<String>()
        try atScales([0.7, 1, 1.4]) { scale in
            for backing in [CGFloat(1), 2] {
                for width in stride(from: CGFloat(200), through: 400, by: 50) {
                    let seen = frames(rows.map { ($0, width) }, backing: backing)
                    for row in rows {
                        let at = "\(row.title) \(width) at \(scale), \(backing)x", f = try XCTUnwrap(seen[row.title], at)
                        let mac = Self.macKinds.filter { f[$0] != nil }
                        XCTAssertEqual(mac.count, 1, "\(mac) \(at)")
                        guard let kind = mac.first, let m = f[kind], let title = f["title"], let block = f["block"] else { XCTFail(at); continue }
                        steps.insert(kind)
                        XCTAssertGreaterThan(m.width, sz(8), "drawn \(at)")
                        XCTAssertGreaterThanOrEqual(m.minX, 0, at)
                        XCTAssertLessThanOrEqual(m.maxX, width, at)
                        XCTAssertEqual(m.maxX, block.maxX, accuracy: 1, "the one right edge \(at)")
                        XCTAssertEqual(m.midY < title.maxY, kind != "hostSymbolTwo", "its line \(at)")
                        // Its neighbour on that line ends before it.
                        let left = kind == "hostSymbolTwo" ? f["age"] : f["badges"] ?? f["effort"] ?? title
                        if let left { XCTAssertLessThanOrEqual(left.maxX, m.minX + 0.6, at) }
                    }
                }
            }
        }
        XCTAssertEqual(steps, Set(Self.macKinds), "control: every step was met")
    }

    /// Line one alone picks the step: a full line two gives way by itself and moves nothing above it.
    func testAFullLineTwoMovesNothingOnLineOne() throws {
        for (title, width) in [("api", CGFloat(300)), (Self.long, 420)] {
            let bare = far(title, .idle), full = far(title, .idle, agents: 2, shells: 1, questions: 3, meta: Self.meta(3, merged: 4))
            let a = try XCTUnwrap(frames([(bare, width)])[title]), b = try XCTUnwrap(frames([(full, width)])[title])
            for kind in ["title"] + Self.macKinds { XCTAssertEqual(a[kind], b[kind], "\(kind) of \(title)") }
            XCTAssertTrue(a["hostSymbolTwo"] == nil, "control: on line one")
        }
    }

    /// The cost of a remote row, held without a clock: line two's forms are built once, whatever line one shows. (A ladder of
    /// line one around line two builds and measures each of them again per step: 15 for a local row's 3.)
    func testLineTwoOfARemoteRowIsBuiltOnceWhateverLineOneShows() throws {
        var (forms, bodies) = (0, 0)
        AgentSidebarRowView.detailProbe = { _ in forms += 1 }
        AgentSidebarRowView.bodyProbe = { _ in bodies += 1 }
        defer { AgentSidebarRowView.detailProbe = nil; AgentSidebarRowView.bodyProbe = nil }
        func built(_ row: Row, _ width: CGFloat) -> (forms: Int, bodies: Int, mac: [String]) {
            (forms, bodies) = (0, 0)
            let seen = frames([(row, width)])[row.title] ?? [:]
            return (forms, bodies, Self.macKinds.filter { seen[$0] != nil })
        }
        var steps = Set<String>()
        try atScales([1]) { _ in
            for title in ["api", Self.long] {
                let (l, r) = pair(title, .idle)
                for width in [CGFloat(200), 286, 420] {
                    let here = built(l, width), there = built(r, width), at = "\(title) at \(width)"
                    XCTAssertTrue(here.forms > 0 && here.bodies > 0 && there.bodies > 0, "control \(at)")
                    // Per drawing of the row: SwiftUI may evaluate a body more than once.
                    XCTAssertLessThanOrEqual(there.forms * here.bodies, (here.forms + 2 * here.bodies) * there.bodies,
                                             "\(there.forms) in \(there.bodies), a local row \(here.forms) in \(here.bodies), \(at)")
                    steps.formUnion(there.mac)
                }
            }
        }
        XCTAssertEqual(steps, Set(Self.macKinds), "control: every step was met")
    }

    // MARK: 4. Stale

    func testAStaleRowKeepsWhatItSaidLastAndNoCountOfNow() throws {
        func line(_ stale: Bool) -> Data {
            Data((#"[{"name":"api","alias":"","host":"mini.example.com","state":"working","agent":"claude","stale":\#(stale),"cwd":null,"#
                  + #""agents":2,"shells":2,"questions":1,"model":"Opus 4.7","effort":"high","activity":\#(Int(Self.now) - 840),"#
                  + #""meta":{"prs":{"open":[{"url":"https://github.com/example/api/pull/7","title":"Fix"}],"merged":3}}}]"#).utf8)
        }
        func row(_ stale: Bool) throws -> Row {
            AgentSidebar.row(try XCTUnwrap(AgentRemoteList.parse(line(stale), now: Self.now)?.rows.first), now: Self.now, names: Self.names)
        }
        let fresh = try row(false), stale = try row(true)
        XCTAssertEqual(words(fresh), "api, Working, Claude Code, model Opus 4.7, effort high, 2 agents, 2 running shells, 1 open question, "
                       + "3 merged pull requests, 1 open pull request, On mini.example.com", "working: no age")
        XCTAssertEqual(words(stale), "api, Stale, Claude Code, model Opus 4.7, effort high, 3 merged pull requests, 1 open pull request, "
                       + "14m ago, On mini.example.com")
        XCTAssertTrue(stale.state == nil && !stale.needsYou)
        XCTAssertEqual(stale.prs, fresh.prs)
        XCTAssertEqual(stale.prLinks, fresh.prLinks)
        // Quiet: no amber chip, while the same row with a state it was not told has one.
        var control = stale
        control.remote?.stale = false
        XCTAssertGreaterThan(try amber(control), 20, "control")
        XCTAssertEqual(try amber(stale), 0)
        // Row details › Age off: the age goes from a row with no state too.
        XCTAssertFalse(words(stale, with(.all) { $0.age = false }).contains("ago"))
        XCTAssertTrue(frames([(stale, 420)], show: with(.all) { $0.age = false })["api"]?["age"] == nil)
        XCTAssertTrue(frames([(stale, 420)])["api"]?["age"] != nil)
    }

    /// How many pixels of the drawn row are the amber of a chip's text.
    func amber(_ row: Row) throws -> Int {
        let image = try drawn(AgentSidebarRowView(row: row, selected: false).frame(width: 420).background(Neon.sidebar))
        let rep = NSBitmapImageRep(cgImage: image)
        var n = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.redComponent - c.blueComponent > 0.4 { n += 1 }
            }
        }
        return n
    }

    // MARK: A block

    func testABlockOfAnotherMacHasTheIndentAndGlyphOfALocalOneAndTheBadge() throws {
        var here = local("page", .idle, claude: false), there = far("page", .idle, agent: nil)
        for flat in [true, false] {
            let block = flat ? nil : AgentSidebar.BlockChild(type: "page", agent: "api", own: false)
            (here.block, there.block) = (block, block)
            let a = try XCTUnwrap(frames([(here, 420)])["page"]), b = try XCTUnwrap(frames([(there, 420)])["page"])
            let x = try XCTUnwrap(a["title"]), y = try XCTUnwrap(b["title"])
            XCTAssertEqual(x.minX, y.minX, accuracy: 0.01, "flat \(flat)")
            XCTAssertEqual(a["block"], b["block"], "flat \(flat)")
            XCTAssertEqual(Self.macKinds.filter { b[$0] != nil }, ["hostName"])
            XCTAssertTrue(Self.macKinds.allSatisfy { a[$0] == nil }, "none on a local row")
            XCTAssertEqual(words(there), words(here) + ", On mini.example.com")
        }
    }

    // MARK: The look (only with PROSPER_RENDER_DIR set to a folder)

    /// `view` drawn offscreen at two pixels per point, a spinner at one of its frames.
    func drawn(_ view: some View) throws -> CGImage {
        let view = view.environment(\._accessibilityReduceMotion, true)
        let size = NSHostingView(rootView: view).fittingSize
        let (win, host) = AXTreeSupport.hosted(view, size)
        defer { win.close() }
        host.wantsLayer = true
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: size.height * 2)
        ctx.scaleBy(x: 2, y: -2)   // the hosting layers are flipped
        try XCTUnwrap(host.layer).render(in: ctx)
        return try XCTUnwrap(ctx.makeImage())
    }

    func testRenderTheLookOfRemoteRows() throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions")
        let light = ThemePalette.load(for: ThemeDescriptor(id: "test.3192.light", title: "theme-daylight", appearance: .light, extensionID: "test.3192",
                                                           jsonPath: themes.appendingPathComponent("theme-daylight/theme.json")))
        func line(_ rows: [Row], selected: Set<Int> = [], first: Int = 1) -> some View {
            VStack(spacing: sz(2)) {
                ForEach(rows.indices, id: \.self) { i in AgentSidebarRowView(row: rows[i], selected: selected.contains(i), number: rows[i].block == nil ? i + first : nil) }
            }
        }
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        /// A section by hand (placing the rows is #3191's); `menu`: a group of this Mac.
        func section(_ s: AgentSidebar.Section, _ color: String?, menu: Bool) -> some View {
            VStack(spacing: sz(2)) {
                AgentSectionHeader(title: s.title, count: s.rows.count, toggle: {}, group: menu ? (store: store, rows: [AgentSession]()) : nil, color: color.flatMap { Color(hex: $0) })
                line(s.rows)
            }
        }
        let work = far("api work", .working, model: "Opus 4.7", effort: "high", agents: 2, shells: 1, questions: 3, meta: Self.meta(2))
        let short = far("a long name of a session", .idle, model: "Opus 4.7", effort: "high", meta: Self.meta(1))
        let old = far("api work", nil, stale: true, model: "Opus 4.7", effort: "high", agents: 2, meta: Self.meta(1))
        var preview = far("preview", .idle, activity: Self.now - 60, agent: nil)
        preview.block = AgentSidebar.BlockChild(type: "page", agent: "api-qa", own: false)
        let ops = AgentSidebar.Section(title: "Ops", rows: [local("api", .idle, claude: false), far("api-qa", .working, agents: 1), preview])
        let night = AgentSidebar.Section(title: "Night", rows: [far("build", .blocked, questions: 1)])
        let mixed = [local("api", .blocked, model: "claude-opus-4-7", effort: "high", questions: 1), far("web", .blocked, model: "Opus 4.7", effort: "high", questions: 1),
                     local("docs", .working, model: "claude-opus-4-7", effort: "high", agents: 2), work, short, old, far("tools", nil, agent: nil)]
        for (theme, palette) in [("dark", saved), ("light", light)] {
            func save(_ name: String, width: CGFloat? = nil, _ view: some View) throws {
                let image = try drawn(view.padding(sz(8)).frame(width: width ?? AgentWindowModel.fullSidebarWidth).background(Neon.sidebar)
                    .environment(\.colorScheme, theme == "light" ? .light : .dark))
                try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(theme).png"))
            }
            ThemeRuntime.palette = palette
            try atScales([1]) { _ in
                try save("1-sketches", VStack(spacing: sz(10)) {
                    line([work]); line([short], first: 4); line([old])
                    section(ops, "#3B82F6", menu: true)
                    section(night, "#C026D3", menu: false)
                })
                try save("1-sketches-wide", width: 420, VStack(spacing: sz(10)) { line([work]); line([short], first: 4); line([old]) })
                let (l, r) = pair("api", .idle)
                try save("2-equal", line([l, r]))
                try save("2-equal-wide", width: 460, line([l, r]))
                try save("3-selected", line([work, short, old], selected: [0, 1, 2]))
                try save("4-mini", width: AgentWindowModel.miniSidebarWidth, VStack(spacing: sz(2)) {
                    ForEach([far("build", .blocked), far("web", .done), local("docs", .done)]) { AgentSidebarRowView(row: $0, selected: false, number: 2, mini: true) }
                })
                try save("5-colours", VStack(spacing: sz(10)) {
                    section(AgentSidebar.Section(title: "Close", rows: [far("build", .idle)]), theme == "light" ? "#F4F4F6" : "#14141C", menu: false)
                    section(AgentSidebar.Section(title: "None", rows: [far("web", .idle)]), nil, menu: false)
                })
                try save("6-sidebar", line(mixed))
            }
            for scale in [CGFloat(0.7), 1, 1.4] { try atScales([scale]) { _ in try save("1-short-\(scale)", line([short], first: 4)) } }
        }
    }
}

import AppKit
import ProsperControl
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperTerminal

/// #3280: a drop, a localhost link, an extension's card and a notice of a session of another Mac never touch a thing of
/// this Mac. Fakes only: private pasteboards, a fake drag, recorders for every opened address; no window, no dch, no host.
@MainActor
final class RemoteSessionThisMacTests: XCTestCase {
    typealias T = AgentTerminalTests
    typealias Rows = RemoteImagePasteTests.Rows
    typealias Card = XrayExtensionCardTests
    private let base = AgentWindowD1Tests()

    /// #3295: dch connects to that Mac at 100.64.0.7; nothing is looked up here (RemoteWebLinkTests).
    override func setUp() async throws {
        RemoteWebLink.net = .init(lookup: { name, _ in XCTFail("looked up \(name)") }, after: { _, _ in }, own: { [] })
    }
    override func tearDown() async throws { RemoteWebLink.net = .system }
    private static func entry(_ host: String) -> AgentRemoteList.Host? {
        ["studio", "fd7a:115c::1"].contains(host) ? .init(host: host, stale: false, groups: nil, addr: "100.64.0.7") : nil
    }

    private func rows(_ key: AgentSessionKey = RemoteImagePasteTests.remote, _ body: (Rows) throws -> Void) rethrows {
        let r = Rows(key)
        r.rig.c.remoteEntry = Self.entry
        defer { r.tearDown() }
        try body(r)
    }

    private static func item(_ values: [(String, String)]) -> NSPasteboardItem {
        let i = NSPasteboardItem()
        for (type, value) in values { i.setString(value, forType: NSPasteboard.PasteboardType(type)) }
        return i
    }
    private static let file = "public.file-url", address = "public.url", text = "public.utf8-plain-text"
    private static let notes = "file:///Users/example/notes.txt"

    /// Every form a file comes in, none of them the one image that is sent.
    private static let files: [(String, @MainActor (NSPasteboard) -> Void)] = [
        ("a text file", { $0.writeObjects([URL(fileURLWithPath: "/Users/example/notes.txt") as NSURL]) }),
        ("a folder", { $0.writeObjects([URL(fileURLWithPath: "/Users/example/api", isDirectory: true) as NSURL]) }),
        ("an image and a text file", { $0.writeObjects([item([(file, "file:///Users/example/a.png")]), item([(file, notes)])]) }),
        ("two images", { $0.writeObjects([item([(file, "file:///Users/example/a.png")]), item([(file, "file:///Users/example/b.png")])]) }),
        ("a text, then a file", { $0.writeObjects([item([(text, "hello")]), item([(file, notes)])]) }),
        ("a file with its name as text", { $0.writeObjects([item([(file, notes), (text, "notes.txt")])]) }),
        ("an address that is a file's", { $0.writeObjects([item([(address, "FILE:///Users/example/notes.txt")])]) }),
        ("the old list of names", { $0.declareTypes([.init("NSFilenamesPboardType")], owner: nil)
            $0.setPropertyList(["/Users/example/notes.txt"], forType: .init("NSFilenamesPboardType")) }),
        ("a promised file", { $0.writeObjects([item([("com.apple.pasteboard.promised-file-content-type", "public.plain-text"), (text, "notes")])]) }),
    ]

    // MARK: R2, a drop and a paste

    /// #3309: they are sent (RemoteFilesTests); no form of one reaches libghostty, which would type a path of this Mac.
    func testAFileInAnyFormIsSentAndNoPathOfThisMacIsTyped() {
        for (what, fill) in Self.files {
            rows { r in
                fill(r.pb)
                let link = what == "an address that is a file's", promised = what == "a promised file" || link   // neither is sent
                XCTAssertEqual(r.host.performDragOperation(AgentWindowD1Tests.PaneDropRoutingDrag(r.pb, at: .zero)), !promised, what)
                XCTAssertEqual(r.pasted, 0, "\(what): never handed to libghostty")
                XCTAssertEqual(r.jobs.count, 0, what)
                XCTAssertEqual(r.files.count, promised ? 0 : 1, what)
                XCTAssertEqual(r.files.last?.job.files.last?.path, promised ? nil : what == "a folder" ? "/Users/example/api"
                    : what == "two images" ? "/Users/example/b.png" : "/Users/example/notes.txt", what)
                XCTAssertEqual(r.rig.c.imageLine, link ? RemoteFiles.link : promised ? RemoteFiles.promise : nil, what)
                r.host.paste(nil)
                XCTAssertEqual(r.files.count, promised ? 0 : 1, "\(what): one at a time")
                XCTAssertEqual(r.jobs.count, 0, what)
                XCTAssertEqual(r.typed, [], what)
                XCTAssertEqual(r.bytes(), [], what)
            }
        }
    }

    func testTheLineStaysLongEnoughToRead() {
        rows { r in
            Self.files.last?.1(r.pb)
            r.host.paste(nil)
            r.rig.clock.advance(AgentTerminalController.noticeFor + 1)
            XCTAssertTrue(r.rig.c.imageLine != nil)
            r.rig.clock.advance(RemoteImageSender.wordsFor)
            XCTAssertTrue(r.rig.c.imageLine == nil)
        }
    }

    func testOneImageTextAndWebLinksGoOnAndSoDoesALocalSession() {
        let through: [(String, @MainActor (NSPasteboard) -> Void)] = [
            ("text", { $0.setString("hello", forType: .string) }),
            ("a web link", { $0.writeObjects([Self.item([(Self.address, "https://example.com/a"), (Self.text, "https://example.com/a")])]) }),
        ]
        for (what, fill) in through {
            rows { r in
                fill(r.pb)
                XCTAssertFalse(RemoteFiles.isIn(r.pb), what)
                _ = r.host.performDragOperation(AgentWindowD1Tests.PaneDropRoutingDrag(r.pb, at: .zero))
                XCTAssertEqual(r.pasted, 1, what)
                r.host.paste(nil)
                XCTAssertTrue(r.rig.c.notice == nil, what)
            }
        }
        rows { r in
            r.pb.writeObjects([URL(fileURLWithPath: "/Users/example/shot.png") as NSURL])
            XCTAssertTrue(r.host.performDragOperation(AgentWindowD1Tests.PaneDropRoutingDrag(r.pb, at: .zero)))
            XCTAssertEqual(r.jobs.map(\.job.source), [.file(URL(fileURLWithPath: "/Users/example/shot.png"))])
            XCTAssertTrue(r.rig.c.notice == nil)
        }
        for (what, fill) in Self.files {
            rows(T.key) { r in
                fill(r.pb)
                _ = r.host.performDragOperation(AgentWindowD1Tests.PaneDropRoutingDrag(r.pb, at: .zero))
                XCTAssertEqual(r.pasted, 1, "\(what): a local session's drop is untouched")
                XCTAssertTrue(r.rig.c.notice == nil, what)
            }
        }
    }

    // MARK: R4, a localhost link

    func testEverySpellingOfThisMacIsLoopback() {
        for h in ["localhost", "LOCALHOST", "localhost.", "app.localhost", "app.localhost.", "127.0.0.1", "127.1", "127.255.0.9",
                  "2130706433", "0x7f.1", "0x7f000001", "017700000001", "0177.0.0.1", "0", "0.0.0.0", "127.0.0.1.", "::1", "::",
                  "0x", "0X", "0x.", "0x.0x.0x.0x", "0x7f.0x.1",
                  "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1", "::ffff:7f00:1", "::ffff:0.0.0.0", "%6cocalhost", "127%2e0.0.1"] {
            XCTAssertTrue(RemoteWebLink.isLoopback(h), h)
        }
        for h in ["notlocalhost.example", "localhost.example.com", "notlocalhost", "128.0.0.1", "10.0.0.1", "0.0.0.1", "2130706432.example", "0x.example", "a.0x", "0x0a.0x.1",
                  "::2", "fd7a::1", "::ffff:10.0.0.1", "::fffe:127.0.0.1", "studio", "127.example.com", ""] {
            XCTAssertFalse(RemoteWebLink.isLoopback(h), h)
        }
    }

    func testALocalhostLinkOpensTheSamePlaceAtTheOtherMac() {
        let links = [
            ("http://localhost:3000", "http://100.64.0.7:3000"),
            ("https://localhost:8443/a%20b/c?q=1&r=%2F#part", "https://100.64.0.7:8443/a%20b/c?q=1&r=%2F#part"),
            ("http://127.1/", "http://100.64.0.7/"),
            ("http://[::1]:5173/x", "http://100.64.0.7:5173/x"),
            ("http://[::ffff:127.0.0.1]:5173/x", "http://100.64.0.7:5173/x"),
            ("http://0.0.0.0:8000/", "http://100.64.0.7:8000/"),
            ("http://0x:8/", "http://100.64.0.7:8/"),
            ("http://0x.0x.0x.0x:8/", "http://100.64.0.7:8/"),
            ("HTTP://app.localhost.:3000/x", "HTTP://100.64.0.7:3000/x"),
            ("http://user:password@localhost:3000/x", "http://100.64.0.7:3000/x"),
            ("http://user@localhost/x", "http://100.64.0.7/x"),
        ]
        for (link, want) in links {
            rows { r in
                r.host.terminalDidRequestOpenURL(link, kind: .unknown)   // a Command-click and an OSC 8 link come this way
                XCTAssertEqual(r.rig.opened.map { $0.absoluteString.lowercased() }, [want.lowercased()], link)
                XCTAssertEqual(r.rig.c.notice?.lowercased(), "opened " + want.lowercased() + " on studio", "the whole address is shown")
                XCTAssertFalse(r.rig.c.notice?.contains("password") == true)
            }
        }
    }

    func testEveryOtherLinkAndEveryLocalSessionOpensAsBefore() {
        for link in ["http://notlocalhost.example/a", "http://localhost.example.com:3000/", "https://user:pw@example.com/a", "http://10.0.0.7:3000/",
                     "http://studio:3000/", "mailto:someone@example.com"] {
            rows { r in
                r.rig.c.open(link)
                XCTAssertEqual(r.rig.opened.map(\.absoluteString), [link])
                XCTAssertTrue(r.rig.c.notice == nil, link)
            }
        }
        rows(T.key) { r in
            r.rig.c.open("http://user:pw@localhost:3000/x")
            XCTAssertEqual(r.rig.opened.map(\.absoluteString), ["http://user:pw@localhost:3000/x"])
            XCTAssertTrue(r.rig.c.notice == nil)
        }
    }

    func testAMacNamedByAnIPv6AddressOpensAtItsIPv4One() {
        rows(AgentSessionKey(dir: "@fd7a:115c::1", name: "api")) { r in
            r.rig.c.open("http://localhost:3000/x")
            XCTAssertEqual(r.rig.opened.map(\.absoluteString), ["http://100.64.0.7:3000/x"])
        }
    }

    func testALinkThatNamesNoPlaceOpensNothingAndSaysWhy() {
        rows { r in
            r.rig.c.open("http://localhost:99999/")
            XCTAssertEqual(r.rig.c.notice, "This link has no valid port. Nothing was opened.")
            r.rig.c.open("http:localhost:3000")
            XCTAssertEqual(r.rig.opened, [])
            XCTAssertEqual(r.rig.c.notice, "This link names no host. Nothing was opened.")
        }
    }

    /// X-ray's ways out, on a panel of another Mac's session that has a local namesake.
    func testXraysLinksOfTheSessionsTextGoToTheOtherMacToo() throws {
        let link = try XCTUnwrap(URL(string: "http://localhost:3000/x")), web = try XCTUnwrap(URL(string: "https://example.com/a"))
        var opened: [String] = [], said: [String] = []
        func panel(_ t: XrayTarget) -> XrayPanelModel {
            let p = XrayPanelModel(target: t, tab: .tasks)
            p.openURL = { opened.append($0.absoluteString) }
            p.say = { said.append($0) }
            p.remotePlace.entry = Self.entry
            return p
        }
        let far = panel(XrayTarget(name: "studio:api", dir: nil)), near = panel(XrayTarget(name: "studio:api", dir: "/tmp/dch-test"))
        XCTAssertEqual(far.openLink(link), .handled, "the chapter card's link")
        XrayBottomOpener(panel: far)(link)
        XCTAssertEqual(far.openLink(web), .handled)
        XCTAssertEqual(opened, ["http://100.64.0.7:3000/x", "http://100.64.0.7:3000/x", "https://example.com/a"])
        XCTAssertEqual(said, ["Opened http://100.64.0.7:3000/x on studio", "Opened http://100.64.0.7:3000/x on studio"])
        (opened, said) = ([], [])
        XCTAssertEqual(near.openLink(link), .system, "a local session of that very name: as before")
        XrayBottomOpener(panel: near)(link)
        XCTAssertEqual(opened, ["http://localhost:3000/x"])
        XCTAssertEqual(said, [])
        let unknown = panel(XrayTarget(name: "fd7a::1:api", dir: nil))   // no row lists it: the host is the target's own (#3281)
        opened = []
        unknown.openSessionLink(link)
        XCTAssertEqual(opened, [], "#3295: no entry names its address")
        XCTAssertEqual(said.map { $0.hasPrefix("The address of fd7a::1 is not known: ") }, [true])
    }

    func testTheReferenceCardsOpenGoesToTheOtherMac() {
        let p = XrayPanelModel(target: XrayTarget(name: "studio:api", dir: nil), tab: .refs)
        var opened: [String] = []
        p.openURL = { opened.append($0.absoluteString) }
        p.remotePlace.entry = Self.entry
        let e = XrayRefs.Entry(key: "url:x", shape: .url, text: "http://localhost:3000/x", full: nil, count: 1, lastOffset: nil,
                               defined: false, definitions: 0, title: "", underline: true, index: 0)
        XrayRefPopover(panel: p, entry: e, complete: true).openLink()
        XCTAssertEqual(opened, ["http://100.64.0.7:3000/x"])
    }

    // MARK: R3, an extension's card

    /// A local session's argument is byte for byte what it was; another Mac's names it, and holds no folder.
    func testTheCardsArgumentNamesTheOtherMacAndHoldsNoFolder() throws {
        let m = try Card.match(try Card.rule("ACME-{n}"), "ACME-1")
        XCTAssertEqual(XrayExtensionRefs.arg(m, dir: "/Users/example/api", session: "api"),
                       #"{"dir":"\/Users\/example\/api","parts":["1"],"session":"api","text":"ACME-1"}"#)
        XCTAssertEqual(XrayExtensionRefs.arg(m, dir: "/Users/example/api", session: "studio:api", host: "studio"),
                       #"{"dir":"","host":"studio","parts":["1"],"session":"studio:api","text":"ACME-1"}"#)
    }

    /// The panels of two sessions of one name in one window: each asks for itself, and gets its own kept answer.
    func testAKeptAnswerIsNeverTheOtherMacsNamesakes() async throws {
        let lane = Card.Lane(), calls = XrayExtensionCalls()
        calls.call = { await lane.call($0, $1, $2) }
        calls.version = { 1 }
        let m = try Card.match(try Card.rule("ACME-{n}"), "ACME-1")
        for t in [XrayTarget(name: "studio:api", dir: "/tmp/dch-test"), XrayTarget(name: "studio:api", dir: nil),
                  XrayTarget(name: "mini:api", dir: nil), XrayTarget(name: "studio:api", dir: nil)] {
            let p = XrayPanelModel(target: t, tab: .refs)
            p.extRef(XrayExtensionRefs.entry(m), m, calls: calls)
            if let f = calls.flying.last { _ = await f.task.value }
        }
        let hosts = lane.args.map { ((try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any])?["host"] as? String ?? "-" }
        XCTAssertEqual(hosts, ["-", "studio", "mini"], "the fourth is the second's kept answer")
        XCTAssertEqual(calls.keptCount, 3)
    }

    /// The panel's folder and Mac through the window model: the focused transcript's folder is a local session's only.
    func testThePanelOfAnotherMacsSessionTakesNoFolderOfThisMac() throws {
        try base.withNewSessionPrefs {
            let api = try base.startFolderSession("api", start: "", live: "/Users/example/api-now", dir: tempDir())
            let m = base.newSessionModel(base.store([api]), AgentWindowD1Tests.SpawnCalls())
            defer { m.close() }
            let model = XrayPanels.model
            defer { XrayPanels.model = model }
            XrayPanels.model = { [weak m] _ in m }
            m.select(.live(api.key))
            m.remoteListed(Data(#"[{"name":"api","alias":"","host":"studio","state":"idle","stale":false,"cwd":null},{"name":"api","alias":"","host":"fd7a::1","state":"idle","stale":false,"cwd":null}]"#.utf8))
            let pane = m.layout.focused
            XCTAssertEqual(XrayPanels.cwd(pane, XrayTarget(name: "api", dir: api.key.dir)), "/Users/example/api-now")
            XCTAssertTrue(XrayPanels.cwd(pane, XrayTarget(name: "studio:api", dir: nil)) == nil)
            XCTAssertEqual(XrayPanels.otherMac(XrayTarget(name: "fd7a::1:api", dir: nil)), "fd7a::1", "whole")
            XCTAssertTrue(XrayPanels.otherMac(XrayTarget(name: "studio:api", dir: api.key.dir)) == nil)
            // Wired: the address goes to the window's opener, the line to the pane's terminal.
            var opened: [String] = []
            m.openURL = { opened.append($0.absoluteString) }
            m.terminal.announce = { _ in }
            let p = XrayPanelModel(target: XrayTarget(name: "fd7a::1:api", dir: nil), tab: .tasks)
            XrayPanels().wire(p, pane)
            p.openSessionLink(try XCTUnwrap(URL(string: "http://localhost:3000/x")))
            // #3295: this list says no address (RemoteWebLinkTests has the ones that do).
            XCTAssertEqual(opened, [])
            XCTAssertEqual(m.terminal.notice?.hasPrefix("The address of fd7a::1 is not known: "), true)
            XCTAssertEqual(m.terminal.macName("studio.example.com"), "studio")
        }
    }

    // MARK: R5, a click on a notice

    /// A window of `local` sessions and `far` ones; what a click opened (nil: nothing), and what was said.
    private func click(_ s: ControlNoticeSession, local: [AgentSession], far: String,
                       during: @escaping @MainActor (AgentWindowModel) -> Void = { _ in }) -> (opened: AgentSidebar.RowID?, said: [String]) {
        let st = base.store(local + [base.session("start", .idle)]), m = base.windowModel(st)
        m.setVisible(true)
        defer { m.close() }
        _ = base.fakeTerminal(m)
        m.remoteListed(Data(far.utf8))
        m.select(.live(base.paneKey("start")))
        let saved = (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showForPerson, ControlSessions.say)
        defer { (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showForPerson, ControlSessions.say) = saved }
        var said: [String] = []
        ControlSessions.model = { m }
        ControlSessions.islandStore = { st }
        ControlSessions.showForPerson = { during(m); return m }
        ControlSessions.say = { said.append($0) }
        var waits: [@MainActor () -> Void] = []
        m.remoteAfter = { waits.append($1) }
        ControlSessions.open(s)
        waits.forEach { $0() }   // #3296: the wait for a row that never comes
        return (m.selection == .live(base.paneKey("start")) ? nil : m.selection, said)
    }
    private static let studioAPI = #"[{"name":"api","alias":"","host":"studio","state":"idle","stale":false,"cwd":null}]"#

    func testANoticeOpensItsOwnMacsSessionOnly() {
        let namesakes = [base.session("api", .idle), base.session("studio:api", .idle), base.session("x", .idle, alias: "api on studio")]
        let far = AgentSidebar.RowID.remote(host: "studio", name: "api")
        let other = ControlNoticeSession(name: "api", mac: .other("studio")), gone = "api on studio is not listed right now. Nothing was opened."
        var r = click(other, local: namesakes, far: Self.studioAPI)
        XCTAssertEqual(r.opened, far)
        XCTAssertEqual(r.said, [])
        r = click(other, local: namesakes, far: "[]")
        XCTAssertTrue(r.opened == nil, "gone: never a local one of that name or title")
        XCTAssertEqual(r.said, [gone])
        r = click(other, local: namesakes, far: Self.studioAPI) { $0.remoteListed(Data("[]".utf8)) }
        XCTAssertTrue(r.opened == nil, "gone while the window came up")
        XCTAssertEqual(r.said, [gone])
        r = click(ControlNoticeSession(name: "api", mac: .this), local: namesakes, far: Self.studioAPI)
        XCTAssertEqual(r.opened, .live(base.paneKey("api")))
        r = click(ControlNoticeSession(name: "studio:api", mac: .this), local: [], far: Self.studioAPI)
        XCTAssertTrue(r.opened == nil, "a local session that ended: never the other Mac's")
        XCTAssertEqual(r.said, [])
    }

    /// A change that does not say the Mac: "host:name" is another Mac's only when no local session has exactly that name.
    func testAChangeThatDoesNotSayTheMac() {
        let old = ControlNoticeSession(name: "studio:api")
        XCTAssertEqual(click(old, local: [base.session("studio:api", .idle)], far: Self.studioAPI).opened, .live(base.paneKey("studio:api")))
        let titled = [base.session("x", .idle, alias: "studio:api")]
        XCTAssertEqual(click(old, local: titled, far: Self.studioAPI).opened, .remote(host: "studio", name: "api"), "a title is not the name")
        let r = click(old, local: titled, far: "[]")
        XCTAssertTrue(r.opened == nil)
        XCTAssertEqual(r.said, ["studio:api is not listed right now. Nothing was opened."])
        XCTAssertEqual(click(ControlNoticeSession(name: "Docs"), local: [base.session("x", .idle, alias: "Docs")], far: "[]").opened, .live(base.paneKey("x")))
    }

    /// From the change to the click: the host travels beside the name.
    func testTheChangesMacReachesTheNotice() {
        let changes = ControlChanges()
        var got: [ControlNoticeSession?] = []
        changes.present = { got.append($2) }
        for c in [ControlChange(summary: "a", target: "api on studio", session: "api", host: "studio"), ControlChange(summary: "a", session: "api", host: ""),
                  ControlChange(summary: "a", session: "studio:api"), ControlChange(summary: "a", target: "studio:api", host: "studio"), ControlChange(summary: "a")] {
            changes.record(command: "sessions.new", change: c, sender: "api")
        }
        XCTAssertEqual(got, [ControlNoticeSession(name: "api", mac: .other("studio")), ControlNoticeSession(name: "api", mac: .this), ControlNoticeSession(name: "studio:api", mac: .unsaid),
                             ControlNoticeSession(name: "studio:api", mac: .this), ControlNoticeSession(name: "api", mac: .this)], "a target and a caller are this Mac's")
    }
}

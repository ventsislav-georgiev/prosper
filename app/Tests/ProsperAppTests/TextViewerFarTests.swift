import AppKit
import ProsperClipboard
import SwiftUI
import XCTest
@testable import ProsperApp

/// #3292: the Text Viewer on a file of another Mac: from memory, read-only, nothing of this Mac asked. Offscreen: windows are
/// built through the `build` seam and never shown.
@MainActor
final class TextViewerFarTests: XCTestCase {
    private typealias Mac = AgentTerminalFarFileTests.Mac
    private final class Log { var presented: [NSWindow] = [], here: [String] = [], web: [URL] = [] }

    override func setUp() async throws {
        let saved = XrayFarMacs.shared
        addTeardownBlock { @MainActor in XrayFarMacs.shared = saved }
    }

    private func windows(_ log: Log) -> TextViewerWindows {
        let w = TextViewerWindows()
        w.build = { TextViewerWindows.makeWindow($0, autosave: nil) }
        w.present = { log.presented.append($0) }
        w.dismissed = { _ in }
        w.isRemote = { _ in log.here.append("isRemote"); return false }
        w.imageLoader = { _, _, _ in nil }
        w.actions = { [unowned w] in
            TextViewerActions(defaultApp: { _ in log.here.append("defaultApp"); return URL(fileURLWithPath: "/Applications/Example.app") },
                              openWith: { _, _ in log.here.append("openWith") }, reveal: { _ in log.here.append("reveal") },
                              openURL: { log.web.append($0) }, view: { _ in log.here.append("view") }, viewFar: { w.open($0) })
        }
        return w
    }
    private func far(_ path: String = "/Users/other/api/a.md", _ text: String = "# There\n", cut: Bool = false, host: String = "studio.local") throws -> TextViewerFar {
        try XCTUnwrap(TextViewerFar(files: Mac.files(host), path: path, text: text, cut: cut))
    }
    private func until(_ what: String, _ done: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(5)
        while !done(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done(), what, file: file, line: line)
    }
    private func closeAll(_ w: TextViewerWindows) { for e in w.entries { e.window.close() } }

    func testNothingOfThisMacIsOfferedOrAsked() throws {
        let log = Log(), w = windows(log)
        defer { closeAll(w) }
        w.open(try far())
        let e = try XCTUnwrap(w.entries.first), m = e.model
        until("shown") { m.output != nil }
        XCTAssertEqual(m.editOff, "On studio: read-only here")
        XCTAssertFalse(m.canEdit)
        m.edit(); m.toggleMode(); m.save(); m.reveal(); m.openInDefaultApp()
        XCTAssertTrue(m.defaultApp == nil && m.mode == .read && m.buffer == nil && m.saving == nil && m.identity == nil)
        XCTAssertTrue(e.watcher == nil)
        XCTAssertEqual(log.here, [])
        let win = try XCTUnwrap(e.window as? TextViewerNSWindow)
        XCTAssertFalse(win.enabled(.key(.toggleMode)) || win.enabled(.key(.save)) || win.enabled(.openWith))
        XCTAssertTrue(win.representedURL == nil)
        XCTAssertEqual(win.title, "a.md")
        XCTAssertEqual(TextViewerMenu.entries(.file, openWith: nil, far: true).map { $0?.title }, ["Close"])
        XCTAssertEqual(TextViewerMenu.entries(.view, openWith: nil, far: true).map { $0?.title }, ["Full Width", "Enter Full Screen"])
        let file = try XCTUnwrap(win.menus.first { $0.kind == .file })
        file.menuNeedsUpdate(try XCTUnwrap(file.item.submenu))
        XCTAssertEqual(file.item.submenu?.items.map(\.title), ["Close"])
        m.copyPath()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "/Users/other/api/a.md")
        m.copySource()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "# There\n")
    }

    /// The header without Read | Edit, Save and Open With is a narrower one, though it has the badge.
    func testTheHeaderHasNoItemThatNeedsTheFile() throws {
        let dir = tempDir(), here = dir.appendingPathComponent("a.md")
        try Data("x".utf8).write(to: here)
        let log = Log(), w = windows(log)
        defer { closeAll(w) }
        w.open(here)
        w.open(try far())
        until("shown") { w.entries.allSatisfy { $0.model.output != nil } }
        let widths = w.entries.map { NSHostingView(rootView: TextViewerHeader(model: $0.model).fixedSize()).fittingSize.width }
        XCTAssertEqual(widths.count, 2)
        XCTAssertLessThan(widths.last ?? .infinity, widths.first ?? 0)
    }

    func testACutFileSaysSo() throws {
        let m = TextViewerModel(far: try far(cut: true), actions: .live)
        XCTAssertEqual(m.editOff, "Over 1 MiB: only its start is read, read-only")
        XCTAssertEqual(m.far?.reason, m.editOff)
    }

    func testTheSameFileAgainHasOneWindowWithTheNewText() throws {
        let log = Log(), w = windows(log)
        defer { closeAll(w) }
        w.open(try far())
        until("shown") { w.entries.first?.model.output != nil }
        w.open(try far("/Users/other/api/a.md", "# Newer\n", cut: true))
        XCTAssertEqual(w.entries.count, 1)
        XCTAssertEqual(log.presented.count, 2)
        XCTAssertTrue(log.presented.first === log.presented.last)
        until("the new text") { w.entries.first?.model.document?.text == "# Newer\n" }
        XCTAssertEqual(w.entries.first?.model.far?.cut, true)
        w.open(try far(host: "mini"))
        w.open(try far("/Users/other/api/b.md"))
        XCTAssertEqual(w.entries.count, 3, "another Mac's, and another file")
    }

    func testAFileOfThisMacAtTheSamePathHasItsOwnWindow() throws {
        let dir = tempDir().resolvingSymlinksInPath(), here = dir.appendingPathComponent("a.md")
        try Data("of this Mac".utf8).write(to: here)
        let log = Log(), w = windows(log)
        defer { closeAll(w) }
        w.open(try far(here.path, "of that Mac"))
        w.open(here)
        w.open(try far(here.path, "of that Mac"))
        XCTAssertEqual(w.entries.count, 2)
        until("both") { w.entries.allSatisfy { $0.model.document != nil } }
        XCTAssertEqual(w.entries.map { $0.model.document?.text }, ["of that Mac", "of this Mac"])
    }

    func testAnImageThereIsNeverLoadedHere() throws {
        let log = Log(), w = windows(log)
        w.imageLoader = { _, _, _ in
            CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        defer { closeAll(w) }
        w.open(try far("/Users/other/api/a.md", "![plan](img/plan.png) ![abs](/Users/other/b.png)\n"))
        until("shown") { w.entries.first?.model.output != nil }
        let text = try XCTUnwrap(w.entries.first?.model.output?.text)
        XCTAssertTrue(text.string.contains("[image: plan]") && text.string.contains("[image: abs]"), text.string)
        XCTAssertFalse(text.string.contains("\u{FFFC}"))
    }

    func testALinkIsWhatItSaysThere() throws {
        let doc = try far("/Users/other/api/docs/a.md").url
        func act(_ s: String) -> LinkPolicy.Action { URL(string: s).map { LinkPolicy.action($0, document: doc) } ?? .none }
        func view(_ p: String) -> LinkPolicy.Action { TextViewerFar.url(p).map { .view($0) } ?? .none }
        XCTAssertEqual(act("b.md"), view("/Users/other/api/docs/b.md"))
        XCTAssertEqual(act("../my%20b.md#top"), view("/Users/other/api/my b.md"))
        XCTAssertEqual(act("/etc/x.txt"), view("/etc/x.txt"))
        XCTAssertEqual(act("file:///etc/x.txt"), view("/etc/x.txt"))
        XCTAssertEqual(act("../../../../../../x.txt"), view("/x.txt"))
        for s in ["LICENSE", "sub/", "a.pdf", "page.html", "a%2Fb.md", "..", "ftp://h/x.md", "file://host/x.md"] { XCTAssertEqual(act(s), .none, s) }
        XCTAssertEqual(act("https://example.com/x"), .open(URL(string: "https://example.com/x")!))
        XCTAssertEqual(act("#top"), .scroll("top"))
    }

    func testALinkedFileIsReadThere() throws {
        let log = Log(), w = windows(log), mac = Mac()
        XrayFarMacs.shared = mac.macs
        defer { closeAll(w) }
        w.open(try far("/Users/other/api/a.md", "[b](docs/b.md) [site](https://example.com/)\n"))
        let m = try XCTUnwrap(w.entries.first?.model)
        until("shown") { m.output != nil }
        m.follow(try XCTUnwrap(URL(string: "docs/b.md")))
        mac.pass()
        XCTAssertEqual(m.notice, "Reading b.md on studio…")
        mac.answer(1, Mac.no("secret_name"))
        XCTAssertEqual(m.notice, "Not opened from studio: a file named like /Users/other/api/docs/b.md often holds secrets")
        m.follow(try XCTUnwrap(URL(string: "docs/b.md")))
        mac.answer(0, Mac.file("/Users/other/api/docs/b.md", "linked"))
        XCTAssertEqual(mac.runs.args.last, ["--host", "studio.local", "--read-file", "api", "/Users/other/api/docs/b.md", "--json"])
        XCTAssertEqual(w.entries.map { $0.model.far?.path }, ["/Users/other/api/a.md", "/Users/other/api/docs/b.md"])
        m.follow(try XCTUnwrap(URL(string: "https://example.com/")))
        XCTAssertEqual(log.web.map(\.absoluteString), ["https://example.com/"])
        XCTAssertEqual(log.here, [])
    }

    func testClosingDropsTheTextAndAReadStillOut() throws {
        let log = Log(), w = windows(log), mac = Mac()
        XrayFarMacs.shared = mac.macs
        weak var model: TextViewerModel?
        try autoreleasepool {
            w.open(try far())
            model = w.entries.first?.model
            until("shown") { model?.output != nil }
            model?.follow(try XCTUnwrap(URL(string: "b.md")))
            log.presented = []
            w.entries.first?.window.close()
        }
        XCTAssertTrue(w.entries.isEmpty)
        mac.answer(0, Mac.file("/Users/other/api/b.md", "late"))
        XCTAssertTrue(w.entries.isEmpty && log.presented.isEmpty, "no window for a click in one that closed")
        until("the model is gone") { autoreleasepool { model == nil } }
    }

    // MARK: #3340, a web link in a document of another Mac

    private typealias Host = AgentRemoteList.Host
    private static func host(_ addr: String?, stale: Bool = false) -> Host { Host(host: "studio.local", stale: stale, groups: nil, addr: addr) }
    private static let unknown = "The address of studio is not known: it is not connected right now, or dch here or on that Mac is too old. Nothing was opened."

    private static let hidden = "A link to another Mac opens only while the Agents window can be seen. Open the Agents window and click again. Nothing was opened."

    private final class Entry { var now: Host?; var isHidden = false; var asked: [String] = []; init(_ h: Host?) { now = h } }
    /// A far document's window, shown, with its Mac's entry and the lookups as the row answers them.
    private func page(_ log: Log, _ w: TextViewerWindows, _ entry: Entry) throws -> TextViewerModel {
        let files = AgentFarFiles(host: "studio.local", mac: "studio", entry: { entry.asked.append($0); return entry.now }, isHidden: { entry.isHidden }) {
            XCTFail("a web link reads no file")
            return .failure(.init(words: ""))
        }
        w.open(try XCTUnwrap(TextViewerFar(files: files, path: "/Users/other/api/a.md", text: "# There\n", cut: false)))
        let m = try XCTUnwrap(w.entries.last?.model)
        until("shown") { m.output != nil }
        return m
    }
    private func net() -> RemoteWebLinkTests.FakeNet {
        let net = RemoteWebLinkTests.FakeNet()
        net.install()
        addTeardownBlock { @MainActor in RemoteWebLink.net = .system }
        return net
    }
    /// Each form of this Mac's own address that a document can write as a link.
    private static let loopbacks = ["localhost", "LOCALHOST", "localhost.", "app.localhost", "127.0.0.1", "127.1", "2130706433", "0x7f.1",
                                    "0177.0.0.1", "0", "0.0.0.0", "[::1]", "[::]", "[::ffff:127.0.0.1]", "[::ffff:7f00:1]", "%6cocalhost"]

    func testLocalhostInAFarDocumentOpensAtThatMac() throws {
        let log = Log(), w = windows(log), net = net(), entry = Entry(Self.host("100.64.0.7"))
        defer { closeAll(w) }
        let m = try page(log, w, entry)
        for h in Self.loopbacks {
            log.web = []
            m.follow(try XCTUnwrap(URL(string: "http://\(h):3000/x?q=1"), h))
            XCTAssertEqual(log.web.map(\.absoluteString), ["http://100.64.0.7:3000/x?q=1"], h)
            XCTAssertEqual(m.notice, "Opened http://100.64.0.7:3000/x?q=1 on studio", h)
        }
        XCTAssertEqual(Set(entry.asked), ["studio.local"])
        XCTAssertTrue(net.asked.isEmpty)
    }

    func testLocalhostInAFarDocumentWithNoEntryOpensNothing() throws {
        let log = Log(), w = windows(log), net = net(), entry = Entry(nil)
        defer { closeAll(w) }
        let m = try page(log, w, entry)
        for h in Self.loopbacks {
            m.say("")
            m.follow(try XCTUnwrap(URL(string: "http://\(h):3000/x"), h))
            XCTAssertEqual(m.notice, Self.unknown, h)
        }
        entry.now = Self.host("100.64.0.7", stale: true)
        m.follow(try XCTUnwrap(URL(string: "http://localhost:3000/")))
        XCTAssertEqual(m.notice, "studio is not connected right now. Nothing was opened.")
        entry.now = Self.host("127.0.0.1")
        m.follow(try XCTUnwrap(URL(string: "http://localhost:3000/")))
        XCTAssertEqual(m.notice, "The address of studio belongs to this Mac. Nothing was opened.")
        XCTAssertTrue(log.web.isEmpty && net.asked.isEmpty)
    }

    /// The address is looked up: with the window still there it opens; closed meanwhile nothing does, though the model lives on.
    func testAWindowClosedDuringTheLookupOpensNothing() throws {
        for close in [false, true] {
            let log = Log(), w = windows(log), net = net(), entry = Entry(Self.host("studio.example"))
            defer { closeAll(w) }
            let m = try page(log, w, entry)
            m.follow(try XCTUnwrap(URL(string: "http://localhost:3000/x")))
            XCTAssertEqual(net.asked.map(\.name), ["studio.example"])
            if close { closeAll(w) }
            net.answer(0, "100.64.0.7")
            XCTAssertEqual(log.web.map(\.absoluteString), close ? [] : ["http://100.64.0.7:3000/x"])
            XCTAssertEqual(m.notice == nil, close)
        }
    }

    /// The Agents window closed during the lookup: its entry is gone.
    func testAnEntryGoneDuringTheLookupOpensNothing() throws {
        let log = Log(), w = windows(log), net = net(), entry = Entry(Self.host("studio.example"))
        defer { closeAll(w) }
        let m = try page(log, w, entry)
        m.follow(try XCTUnwrap(URL(string: "http://localhost:3000/x")))
        entry.now = nil
        net.answer(0, "100.64.0.7")
        XCTAssertTrue(log.web.isEmpty)
        XCTAssertEqual(m.notice, Self.unknown)
    }

    /// #3346: with the Agents window out of sight the line says so; shown again the same click opens. Shown with no entry (that
    /// Mac gone, the first list not here yet) it says what it always said.
    func testWithTheAgentsWindowHiddenTheLineSaysToOpenIt() throws {
        let log = Log(), w = windows(log), net = net(), entry = Entry(nil)
        defer { closeAll(w) }
        let m = try page(log, w, entry), link = try XCTUnwrap(URL(string: "http://localhost:3000/x"))
        entry.isHidden = true
        m.follow(link)
        XCTAssertEqual(m.notice, Self.hidden)
        entry.isHidden = false
        m.follow(link)
        XCTAssertEqual(m.notice, Self.unknown, "shown, no entry")
        XCTAssertTrue(log.web.isEmpty && net.asked.isEmpty)
        entry.now = Self.host("100.64.0.7")
        m.follow(link)
        XCTAssertEqual(log.web.map(\.absoluteString), ["http://100.64.0.7:3000/x"])
        XCTAssertEqual(m.notice, "Opened http://100.64.0.7:3000/x on studio")
    }

    /// #3346: hidden while the address is looked up: refused as before, in the new words.
    func testTheAgentsWindowHiddenDuringTheLookupOpensNothing() throws {
        let log = Log(), w = windows(log), net = net(), entry = Entry(Self.host("studio.example"))
        defer { closeAll(w) }
        let m = try page(log, w, entry)
        m.follow(try XCTUnwrap(URL(string: "http://localhost:3000/x")))
        (entry.now, entry.isHidden) = (nil, true)
        net.answer(0, "100.64.0.7")
        XCTAssertTrue(log.web.isEmpty)
        XCTAssertEqual(m.notice, Self.hidden)
    }

    /// #3346: hidden chooses words only: an entry there is judged as ever, and every other refusal keeps its own line.
    func testHiddenChangesNoOtherLineAndNoDecision() throws {
        let log = Log(), w = windows(log), net = net(), entry = Entry(nil)
        defer { closeAll(w) }
        let m = try page(log, w, entry), link = try XCTUnwrap(URL(string: "http://localhost:3000/x"))
        entry.isHidden = true
        for (now, line) in [(Self.host(nil), Self.unknown),
                            (Self.host("100.64.0.7", stale: true), "studio is not connected right now. Nothing was opened."),
                            (Self.host("127.0.0.1"), "The address of studio belongs to this Mac. Nothing was opened."),
                            (Self.host("::1"), "The address of studio is not one that a link can open at. Nothing was opened.")] {
            entry.now = now
            m.follow(link)
            XCTAssertEqual(m.notice, line)
        }
        entry.now = Self.host("100.64.0.7")
        net.own = nil
        m.follow(link)
        XCTAssertEqual(m.notice, "Prosper could not check the address of studio. Nothing was opened.")
        XCTAssertTrue(log.web.isEmpty && net.asked.isEmpty)
        net.own = []
        m.follow(link)
        XCTAssertEqual(log.web.map(\.absoluteString), ["http://100.64.0.7:3000/x"])
    }

    func testEveryOtherWebLinkOpensAsWritten() throws {
        let log = Log(), w = windows(log), net = net(), entry = Entry(nil), dir = tempDir()
        defer { closeAll(w) }
        let links = ["https://example.com/x?q=1#a", "http://studio:3000/", "http://10.0.0.7/", "mailto:someone@example.com"]
        let m = try page(log, w, entry)
        for l in links { m.follow(try XCTUnwrap(URL(string: l))) }
        XCTAssertEqual(log.web.map(\.absoluteString), links)
        XCTAssertTrue(m.notice == nil && entry.asked.isEmpty && net.asked.isEmpty)
        // localhost in a document of this Mac is this Mac's.
        let here = dir.appendingPathComponent("a.md")
        try Data("x".utf8).write(to: here)
        w.open(here)
        let own = try XCTUnwrap(w.entries.last?.model)
        own.follow(try XCTUnwrap(URL(string: "http://localhost:3000/x")))
        XCTAssertEqual(log.web.last?.absoluteString, "http://localhost:3000/x")
        XCTAssertTrue(own.notice == nil)
    }

    /// #3340: a read may take 30 s: its line has no 5 s timer, and an older line's does not end it.
    func testTheReadingLineStaysUntilTheAnswer() async throws {
        let log = Log(), w = windows(log), mac = Mac()
        XrayFarMacs.shared = mac.macs
        defer { closeAll(w) }
        w.open(try far())
        let m = try XCTUnwrap(w.entries.first?.model)
        m.noticeWait = {}
        m.say("an older line")
        m.follow(try XCTUnwrap(URL(string: "b.md")))
        mac.pass()
        await m.noticeTimer?.value
        XCTAssertEqual(m.notice, "Reading b.md on studio…")
        mac.answer(1, Mac.no("not_regular"))
        XCTAssertEqual(m.notice, "A folder on studio, or not a plain file: /Users/other/api/b.md")
    }

    func testAPathNoWindowCanNameIsRefused() {
        for p in ["", "a.md", "//net/a.md", "/a/", "/a\u{0}.md", "/a\u{202E}.md", "/" + String(repeating: "x", count: 4096)] {
            XCTAssertTrue(TextViewerFar(files: Mac.files(), path: p, text: "", cut: false) == nil, p)
        }
        let odd = TextViewerFar(files: Mac.files(), path: "/Users/other/a#b?c %2F;d.md", text: "", cut: false)
        XCTAssertEqual(odd?.url.path, "/Users/other/a#b?c %2F;d.md")
        XCTAssertEqual(odd?.url.lastPathComponent, "a#b?c %2F;d.md")
        XCTAssertEqual(AgentFarFiles(host: "h", mac: "\u{202E}") { .failure(.init(words: "")) }.mac, "that Mac")
    }
}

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

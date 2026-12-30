import XCTest
import UniformTypeIdentifiers
@testable import ProsperApp

/// #1106 (design #1105 D3): application(_:open:)'s branch. Text documents go to the viewer, every
/// other URL to the link path exactly as before. Recorders only: nothing is opened.
@MainActor
final class TextViewerRoutingTests: XCTestCase {

    private func route(_ urls: [URL]) -> (documents: [URL], links: [String]) {
        var documents: [URL] = [], links: [String] = []
        TextViewerRouting.route(urls, document: { documents.append($0) }, link: { links.append($0) })
        return (documents, links)
    }

    func testDocumentsGoToTheViewerAndLinksToTheRouter() throws {
        let docs = ["notes.md", "README.MD", "guide.markdown", "a.mdown", "b.mkd", "todo.txt", "plain.text"]
            .map { URL(fileURLWithPath: "/Users/example/\($0)") }
        let links = [URL(fileURLWithPath: "/Users/example/page.html"), URL(fileURLWithPath: "/Users/example/old.htm"),
                     try XCTUnwrap(URL(string: "https://example.com/x.md")), try XCTUnwrap(URL(string: "prosper://sleep"))]
        let r = route(docs + links)
        XCTAssertEqual(r.documents, docs)
        XCTAssertEqual(r.links, ["file:///Users/example/page.html", "file:///Users/example/old.htm",
                                 "https://example.com/x.md", "prosper://sleep"])
    }

    /// #3325: code and settings files, and a name with no extension, reach the viewer once each, whatever type macOS gives them.
    func testAnyFileButHTMLGoesToTheViewer() {
        let docs = ["init.lua", "main.go", "package.json", "Cargo.toml", "ci.yaml", "app.conf", "Makefile", "photo.png"]
            .map { URL(fileURLWithPath: "/Users/example/\($0)") }
        for doc in docs {
            let r = route([doc])
            XCTAssertEqual(r.documents, [doc])
            XCTAssertEqual(r.links, [], doc.lastPathComponent)
        }
    }

    /// #3325: HTML files and every URL that is no file keep the link path, with the same string.
    func testHTMLAndWebAddressesStayLinks() throws {
        let links = ["file:///Users/example/page.html", "file:///Users/example/PAGE.HTM", "file:///Users/example/page.xhtml",
                     "https://example.com/init.lua", "https://example.com/", "mailto:someone@example.com"]
        for link in links {
            let r = route([try XCTUnwrap(URL(string: link))])
            XCTAssertEqual(r.links, [link])
            XCTAssertEqual(r.documents, [], link)
        }
    }

    /// #3325: with no extension the type of the file decides; with one it is never asked.
    func testATypeIsAskedOnlyWithoutAnExtension() {
        let bare = URL(fileURLWithPath: "/Users/example/page")
        XCTAssertFalse(TextViewerRouting.isHanded(bare, typeWithoutExtension: { _ in .html }))
        XCTAssertTrue(TextViewerRouting.isHanded(bare, typeWithoutExtension: { _ in .data }))
        XCTAssertTrue(TextViewerRouting.isHanded(bare, typeWithoutExtension: { _ in nil }))
        XCTAssertTrue(TextViewerRouting.isHanded(URL(fileURLWithPath: "/Users/example/init.lua"), typeWithoutExtension: { _ in .html }))
    }

    func testAMixedBatchKeepsItsOrder() throws {
        let web = try XCTUnwrap(URL(string: "https://example.com/a"))
        let files = ["b.lua", "a.md", "z.html", "a.json", "c.html"].map { URL(fileURLWithPath: "/Users/example/\($0)") }
        var seen: [String] = []
        TextViewerRouting.route([web] + files, document: { seen.append("viewer " + $0.lastPathComponent) }, link: { seen.append("link " + $0) })
        XCTAssertEqual(seen, ["link https://example.com/a", "viewer b.lua", "viewer a.md", "link file:///Users/example/z.html",
                              "viewer a.json", "link file:///Users/example/c.html"])
    }

    /// #3325 widened only what a person hands over: agents, links and file search ask isDocument, which stays narrow.
    func testTheNarrowRuleDidNotMove() {
        for name in ["init.lua", "package.json"] {
            XCTAssertFalse(TextViewerRouting.isDocument(URL(fileURLWithPath: "/Users/example/\(name)")), name)
        }
    }

    /// The viewer refuses a bad file itself; the router never sees it (it would hand a text file to a browser).
    func testMissingFileAndFolderNamedMdReachTheViewerAndAreRefused() throws {
        let dir = tempDir("tv-route")
        let missing = dir.appendingPathComponent("x.md")
        let folder = dir.appendingPathComponent("y.md", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let r = route([missing, folder])
        XCTAssertEqual(r.documents.count, 2)
        XCTAssertTrue(r.links.isEmpty, "\(r.links)")
        XCTAssertEqual(TextViewerDocument.load(missing), .failure(.missing))
        XCTAssertEqual(TextViewerDocument.load(folder), .failure(.notRegular))
    }

    func testIsMarkdownTellsMarkdownFromText() {
        XCTAssertTrue(TextViewerRouting.isMarkdown(URL(fileURLWithPath: "/Users/example/a.md")))
        XCTAssertTrue(TextViewerRouting.isMarkdown(URL(fileURLWithPath: "/Users/example/a.MARKDOWN")))
        XCTAssertFalse(TextViewerRouting.isMarkdown(URL(fileURLWithPath: "/Users/example/a.txt")))
    }

    /// D3 cold launch and D14's gate: nothing opens before ready(); after it, an enabled viewer
    /// shows each document in order, a disabled one posts a notice (one per batch, R1118-6) and shows nothing.
    func testIntakeBuffersUntilReadyThenChecksTheGate() {
        let a = URL(fileURLWithPath: "/Users/example/a.md"), b = URL(fileURLWithPath: "/Users/example/b.txt")
        var shown: [URL] = [], notices = 0, enabled = true
        let intake = TextViewerIntake()
        intake.isEnabled = { enabled }
        intake.notifyOff = { notices += 1 }
        intake.show = { shown.append($0) }
        intake.receive(a)
        intake.receive(b)
        XCTAssertTrue(shown.isEmpty, "opened before the extensions loaded")
        intake.ready()
        XCTAssertEqual(shown, [a, b])
        enabled = false
        intake.receive(a)
        XCTAssertEqual(shown, [a, b])
        XCTAssertEqual(notices, 1)
    }

    /// R1118-6: with the viewer off, three files opened at once (one batch, one main-queue turn)
    /// post one notice, before and after ready(); the next batch posts its own.
    @MainActor
    func testOffNoticeOncePerBatch() {
        let urls = ["a.md", "b.md", "c.txt"].map { URL(fileURLWithPath: "/Users/example/\($0)") }
        var notices = 0
        let intake = TextViewerIntake()
        intake.notifyOff = { notices += 1 }
        intake.show = { XCTFail("shown while off: \($0)") }
        urls.forEach(intake.receive)
        intake.ready()
        XCTAssertEqual(notices, 1, "a batch buffered before ready")
        let deadline = Date().addingTimeInterval(5)
        while notices == 1, Date() < deadline {   // the next turn: another batch
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            urls.forEach(intake.receive)
        }
        XCTAssertEqual(notices, 2, "a later batch of three: one more notice")
    }
}

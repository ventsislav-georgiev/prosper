import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2823: where an element is, focus, and what happens to a call when the page or the view changes under it.
@MainActor final class WebReaderPlaceTests: WebReaderTestCase {
    private static let button = "<button id=b style='position:absolute;left:50px;top:40px;width:100px;height:30px'>B</button>"
    private static func cover(_ left: Int, _ width: Int) -> String {
        "<div id=c role=dialog aria-label=Cookies style='position:absolute;left:\(left)px;top:0;width:\(width)px;height:200px;background:red'></div>"
    }

    private func found(_ place: WebLocation, file: StaticString = #filePath, line: UInt = #line) throws -> (rect: CGRect, point: CGPoint, kind: WebElementKind) {
        guard case .found(let rect, let point, let kind) = place else {
            XCTFail("\(place)", file: file, line: line)
            throw WebReadFailure.failed
        }
        return (rect, point, kind)
    }

    func testKinds() async throws {
        let rows: [(String, WebElementKind)] = [
            ("<button aria-label=X>b</button>", .button), ("<input type=submit aria-label=X>", .button), ("<div role=button aria-label=X>b</div>", .button),
            ("<a href=/x aria-label=X>b</a>", .link), ("<input aria-label=X>", .text), ("<textarea aria-label=X></textarea>", .text),
            ("<div contenteditable aria-label=X>b</div>", .text), ("<select aria-label=X><option>b</select>", .select),
            ("<input type=date aria-label=X>", .picker), ("<input type=color aria-label=X>", .picker), ("<input type=file aria-label=X>", .file),
            ("<input type=password aria-label=X>", .password), ("<input type=checkbox aria-label=X>", .toggle), ("<input type=radio aria-label=X>", .toggle),
            ("<h1>X</h1>", .other), ("<input type=range aria-label=X>", .other),
        ]
        let p = try await page(rows.enumerated().map { "<div>\($0.element.0.replacingOccurrences(of: "X", with: "x\($0.offset)"))</div>" }.joined())
        let s = try await taken(p)
        for (i, row) in rows.enumerated() {
            let place = await p.reader.locate(try ref(s, "x\(i)"))
            guard case .found(_, _, let kind) = place else { XCTFail("\(row.0): \(place)"); continue }
            XCTAssertEqual(kind, row.1, row.0)
        }
    }

    func testTheRectAtAPageZoomAndUnderATransform() async throws {
        let p = try await page(Self.button)
        let b = try ref(try await taken(p), "B")
        var place = try found(await p.reader.locate(b))
        XCTAssertEqual(place.rect, CGRect(x: 50, y: 40, width: 100, height: 30))
        XCTAssertEqual(place.point, CGPoint(x: 100, y: 55))
        await run(p, "b.style.transformOrigin='0 0';b.style.transform='scale(2)'")
        place = try found(await p.reader.locate(b))
        XCTAssertEqual(place.rect, CGRect(x: 50, y: 40, width: 200, height: 60))
        await run(p, "b.style.transform=''")
        p.view.pageZoom = 2
        let zoomed = await until { await self.js(p.view, "innerWidth") == "400" }
        XCTAssertTrue(zoomed)
        place = try found(await p.reader.locate(b))
        XCTAssertEqual(place.rect, CGRect(x: 100, y: 80, width: 200, height: 60))
        XCTAssertEqual(place.point, CGPoint(x: 200, y: 110))
    }

    func testAnElementInAScaledFrameAndInAShadowRoot() async throws {
        let site = WebTestSite()
        site.page("/inner", Self.html(Self.button))
        let p = try await page("""
        <iframe src=/inner style='position:absolute;left:10px;top:20px;width:300px;height:200px;border:5px solid;padding:3px;transform-origin:0 0;transform:scale(.5)'></iframe>
        <div id=h style='position:absolute;left:400px;top:0'></div><script>h.attachShadow({mode:'open'}).innerHTML='<button>S</button>'</script>
        """, site: site)
        let s = try await taken(p)
        let inner = try found(await p.reader.locate(try ref(s, "B")))
        XCTAssertEqual(inner.rect, CGRect(x: 10 + (8 + 50) * 0.5, y: 20 + (8 + 40) * 0.5, width: 50, height: 15))
        XCTAssertTrue(inner.rect.contains(inner.point))
        let shadow = try found(await p.reader.locate(try ref(s, "S")))
        XCTAssertEqual(shadow.rect.minX, 400)
        await run(p, "document.querySelector('iframe').remove()")
        let gone = await p.reader.locate(try ref(s, "B"))
        XCTAssertEqual(gone, .replaced)
    }

    func testCoveredPartlyCoveredAndHidden() async throws {
        let p = try await page(Self.button)
        let b = try ref(try await taken(p), "B")
        await run(p, "document.body.insertAdjacentHTML('beforeend',\"\(Self.cover(0, 300))\")")
        var place = await p.reader.locate(b)
        XCTAssertEqual(place, .covered(role: "dialog", label: "Cookies"))
        await run(p, "c.style.left='70px'")
        let partly = try found(await p.reader.locate(b))
        XCTAssertEqual(partly.rect.midX, 100)
        XCTAssertTrue((50..<70).contains(partly.point.x), "\(partly.point)")
        await run(p, "c.remove();b.style.visibility='hidden'")
        place = await p.reader.locate(b)
        XCTAssertEqual(place, .hidden)
        await run(p, "b.style.visibility='';document.body.style.opacity=0")
        place = await p.reader.locate(b)
        XCTAssertEqual(place, .hidden)
    }

    func testItScrollsOnlyWhenItMust() async throws {
        let p = try await page("<button>Near</button><div style='height:5000px'></div><button>Far</button><div style='height:5000px'></div>")
        let s = try await taken(p)
        _ = try found(await p.reader.locate(try ref(s, "Near")))
        var y = await js(p.view, "scrollY")
        XCTAssertEqual(y, "0")
        let far = try found(await p.reader.locate(try ref(s, "Far")))
        XCTAssertTrue(p.view.bounds.contains(far.point))
        y = await js(p.view, "scrollY>4000")
        XCTAssertEqual(y, "true")
    }

    func testMovedMovingReplacedAndOldRefs() async throws {
        let p = try await page(Self.button)
        let old = try ref(try await taken(p), "B"), b = try ref(try await taken(p), "B")
        await run(p, "b.style.left='60px'")
        for ref in [old, b] {
            let place = try found(await p.reader.locate(ref))
            XCTAssertEqual(place.rect.minX, 60, "both of the last two are valid, and it is measured now")
        }
        let newest = try ref(try await taken(p), "B")
        var place = await p.reader.locate(old)
        XCTAssertEqual(place, .failure(.stale))
        for bad in ["", "s1", "e1", "s99999999999999999999:e1", newest + "0", newest + " "] {
            place = await p.reader.locate(bad)
            XCTAssertEqual(place, .failure(.stale), bad)
        }

        var pauses = 0
        p.reader.pause = { [view = p.view] in
            pauses += 1
            _ = try? await view.evaluateJavaScript("b.style.left=\(100 + 20 * pauses)+'px'")
        }
        place = await p.reader.locate(newest)
        XCTAssertEqual(place, .moving)
        XCTAssertEqual(pauses, 5)
        pauses = 0
        p.reader.pause = { [view = p.view] in
            pauses += 1
            if pauses < 3 { _ = try? await view.evaluateJavaScript("b.style.left=\(300 + 20 * pauses)+'px'") }
        }
        let rested = try found(await p.reader.locate(newest))
        XCTAssertEqual(rested.rect.minX, 340)
        XCTAssertEqual(pauses, 3)

        p.reader.pause = {}
        await run(p, "b.outerHTML=b.outerHTML")
        place = await p.reader.locate(newest)
        XCTAssertEqual(place, .replaced, "one that looks the same is another element")
        let focus = await p.reader.isFocused(newest)
        XCTAssertEqual(focus, .success(false))
    }

    func testFocus() async throws {
        let site = WebTestSite()
        site.page("/inner", Self.html("<input id=i aria-label=Inner>"))
        let p = try await page("<div role=button aria-label=Box><input id=i aria-label=In></div><button>Other</button><iframe src=/inner></iframe>", site: site)
        let s = try await taken(p)
        func focused() async throws -> [String] {
            var out: [String] = []
            for name in ["Box", "In", "Other", "Inner"] where await p.reader.isFocused(try ref(s, name)) == .success(true) { out.append(name) }
            return out
        }
        var now = try await focused()
        XCTAssertEqual(now, [])
        await run(p, "i.focus()")
        now = try await focused()
        XCTAssertEqual(now, ["Box", "In"])
        await run(p, "frames[0].document.getElementById('i').focus()")
        now = try await focused()
        XCTAssertEqual(now, ["Inner"])
        let again = try await taken(p)
        XCTAssertEqual(again.nodes.filter { $0.focused == true }.map(\.label), ["Inner"])
    }

    // MARK: lifecycle

    private func go(_ p: Page, _ path: String, _ title: String) async {
        p.view.load(URLRequest(url: URL(string: p.server.url(path))!))
        let there = await until { p.view.title == title && !p.view.isLoading }
        XCTAssertTrue(there, "the page \(title) came")
    }

    func testANewDocumentDuringALocateAndAfterASnapshot() async throws {
        let p = try await page(Self.button)
        p.site.page("/next", "<!doctype html><title>next</title><body>" + Self.button)
        let b = try ref(try await taken(p), "B")
        p.reader.pause = { await self.go(p, "/next", "next") }
        var place = await p.reader.locate(b)
        XCTAssertEqual(place, .failure(.stale))
        place = await p.reader.locate(b)
        XCTAssertEqual(place, .failure(.stale))
        let focus = await p.reader.isFocused(b)
        XCTAssertEqual(focus, .failure(.stale))
    }

    /// Either page may answer, or none; never a mix, and the old page's refs do not reach into the new one.
    func testANavigationDuringASnapshot() async throws {
        let p = try await page(Self.button)
        p.site.page("/next", "<!doctype html><title>next</title><body>" + Self.button)
        let navigation = Task { await self.go(p, "/next", "next") }
        await Task.yield()   // the load is asked for first
        let answer = await p.reader.snapshot()
        await navigation.value
        switch answer {
        case .success(let s):
            XCTAssertEqual(s.title, s.address.hasSuffix("/next") ? "next" : "page")
            let place = await p.reader.locate(try ref(s, "B"))
            if s.title == "page" { XCTAssertEqual(place, .failure(.stale)) } else { _ = try found(place) }
        case .failure(let f): XCTAssertEqual(f, .stale)
        }
    }

    /// Busy for 3 s: longer than the limit, and it ends, so the late answer does come.
    private func hang(_ view: NSView?) async {
        _ = await js(view, "(()=>{window.over=false;setTimeout(()=>{const e=Date.now()+3000;while(Date.now()<e);over=true},0);return 'ran'})()")
        let started = await until(.seconds(2)) {
            guard let quick = (view as? WKWebView).map(WebReader.init) else { return false }
            quick.limit = .milliseconds(200)
            return await quick.snapshot() == .failure(.unresponsive)
        }
        XCTAssertTrue(started, "the page hangs")
    }

    func testAPageThatDoesNotAnswer() async throws {
        let p = try await page(Self.button)
        XCTAssertEqual(p.reader.limit, .seconds(5))
        let b = try ref(try await taken(p), "B")
        await hang(p.view)
        p.reader.limit = .milliseconds(300)
        let start = ContinuousClock.now
        let snapshot = await p.reader.snapshot(), place = await p.reader.locate(b), focus = await p.reader.isFocused(b)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertEqual(snapshot, .failure(.unresponsive))
        XCTAssertEqual(place, .failure(.unresponsive))
        XCTAssertEqual(focus, .failure(.unresponsive))
        let over = await until { await self.js(p.view, "over") == "true" }
        XCTAssertTrue(over)
        p.reader.limit = .seconds(5)
        _ = try found(await p.reader.locate(b))   // the snapshot that came late did not push this one out
    }

    func testTheViewGoesAwayDuringACall() async throws {
        let site = WebTestSite(), server = try server(site), b = blocks(server.proxy)
        site.page("/page", Self.html(Self.button))
        _ = await b.open("a", server.url("/page"))
        let weak = WebWeak(b.view(for: "a"))
        let reader = try XCTUnwrap((b.view(for: "a") as? WKWebView).map(WebReader.init))
        await hang(b.view(for: "a"))
        let start = ContinuousClock.now
        let hung = Task { await reader.snapshot() }
        await Task.yield()
        b.closeAll()
        let answer = await hung.value
        XCTAssertEqual(answer, .failure(.stale))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), "it did not wait for the page or the limit")
        let gone = await until { weak.object == nil }
        XCTAssertTrue(gone, "the reader does not hold the view")
        let after = await reader.snapshot()
        XCTAssertEqual(after, .failure(.stale))
    }

    func testTwoCallsAtOnceAndAReaderThatIsDropped() async throws {
        let p = try await page(Self.button)
        async let one = p.reader.snapshot(), two = p.reader.snapshot()
        for answer in await [one, two] {
            let s = try answer.get()
            _ = try found(await p.reader.locate(try ref(s, "B")))
        }
        var reader: WebReader? = WebReader(p.view)
        let weak = WebWeak(reader)
        let call = Task { [reader] in await reader?.snapshot() }
        reader = nil
        let answer = await call.value
        XCTAssertEqual(try answer?.get().nodes.map(\.label), ["B"])
        let gone = await until { weak.object == nil }
        XCTAssertTrue(gone)
    }
}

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

    // MARK: the point, against what WebKit draws there

    /// "good" for green, "bad" for red, else "neither".
    private func drawn(_ p: Page, _ point: CGPoint) async throws -> String {
        let image = try await p.view.takeSnapshot(configuration: nil)
        let map = NSBitmapImageRep(cgImage: try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        let scale = CGFloat(map.pixelsWide) / p.view.bounds.width
        guard let c = map.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.usingColorSpace(.sRGB) else { return "outside" }
        return c.greenComponent > 0.7 && c.redComponent < 0.5 ? "good" : c.redComponent > 0.7 && c.greenComponent < 0.5 ? "bad" : "neither"
    }

    /// "good" when it is found and its point is on green; else what came instead.
    private func outcome(_ p: Page, _ ref: String) async throws -> String {
        let place = await p.reader.locate(ref)
        guard case .found(_, let point, _) = place else { return "\(place)" }
        return try await drawn(p, point)
    }

    private static func box(_ id: String, _ color: String, _ place: String) -> String {
        "<button id=\(id) style='position:absolute;\(place);width:60px;height:30px;border:0;font-size:1px;background:\(color);color:\(color)'>\(id)</button>"
    }
    /// Turned by half a turn, or mirrored, one button is where the other was.
    private static let two = box("Good", "#0f0", "left:10px;top:10px") + box("Bad", "#f00", "right:10px;bottom:10px")
        + box("Left", "#f00", "left:10px;bottom:10px") + box("Right", "#f00", "right:10px;top:10px")

    func testAFrameThatIsTurnedIsRefused() async throws {
        let site = WebTestSite()
        site.page("/inner", Self.html(Self.two))
        site.page("/middle", Self.html("<iframe id=g src=/inner style='position:absolute;left:0;top:0;width:300px;height:200px;border:0'></iframe>"))
        let p = try await page("<div id=o><iframe id=f src=/inner></iframe></div><div style='height:5000px'></div>", site: site)
        let good = try ref(try await taken(p), "Good")
        let frame = "position:absolute;left:100px;top:100px;width:300px;height:200px;border:0;", around = "position:absolute;left:0;top:0;width:500px;height:400px;"
        func rows(_ rows: [(String, String)], _ expected: String) async throws {
            for (inner, outer) in rows {
                await run(p, "f.style.cssText=`\(frame)\(inner)`;o.style.cssText=`\(around)\(outer)`")
                let got = try await outcome(p, good)
                XCTAssertEqual(got, expected, "frame: \(inner) around: \(outer)")
            }
        }
        try await rows([
            ("transform:rotate(180deg)", ""), ("transform:rotate(90deg)", ""), ("transform:scaleX(-1)", ""), ("transform:scaleY(-1)", ""), ("transform:skewX(30deg)", ""),
            ("transform:perspective(500px) translateZ(50px)", ""), ("rotate:180deg", ""), ("rotate:y 180deg", ""), ("scale:-1 1", ""), ("offset-path:path('M0 0L100 100')", ""),
            ("", "transform:rotate(180deg)"), ("", "rotate:180deg"), ("", "scale:1 -1"), ("", "perspective:500px"),
            ("top:3000px;rotate:180deg", ""),
        ], "turned")
        let y = await js(p.view, "scrollY")
        XCTAssertEqual(y, "0", "it does not scroll for it")
        try await rows([
            ("", ""), ("transform:scale(.5)", ""), ("scale:1.5", ""), ("translate:30px 20px;transform:translateZ(0)", ""), ("rotate:360deg", ""),
            ("zoom:1.5", ""), ("", "zoom:1.5"), ("padding:20px 7px 3px 40px;border:9px solid #00f", ""),
            ("padding:20px;border:5px solid #00f;zoom:1.2;transform:scale(.8)", "transform:scale(1.2)"),
        ], "good")

        // What is turned inside the frame is asked for in the frame's own coordinates.
        for turn in ["frames[0].document.body.style.cssText='height:200px;rotate:180deg'", "frames[0].document.getElementById('Good').style.rotate='45deg'"] {
            await run(p, "f.style.cssText=`\(frame)`;o.style.cssText='';frames[0].document.body.style.cssText='';\(turn)")
            let got = try await outcome(p, good)
            XCTAssertEqual(got, "good", turn)
        }

        // Two frames deep, only the outer one or what is between them turned.
        await run(p, "f.src='/middle'")
        let there = await until { await self.js(p.view, "frames[0].frames.length&&frames[0].frames[0].document.getElementById('Right')!==null") == "true" }
        XCTAssertTrue(there)
        let deep = try ref(try await taken(p), "Good")
        for (script, expected) in [("", "good"), ("f.style.rotate='180deg'", "turned"), ("f.style.rotate='';frames[0].document.body.style.rotate='180deg'", "turned")] {
            await run(p, script)
            let got = try await outcome(p, deep)
            XCTAssertEqual(got, expected, script)
        }
    }

    func testAFrameInADrawingAndATurnedElementOfThePageItself() async throws {
        let site = WebTestSite()
        site.page("/inner", Self.html(Self.two))
        let p = try await page("""
        <svg width=300 height=200 viewBox='0 0 300 200' style='position:absolute;left:0;top:0'><g transform='rotate(180 150 100)'><foreignObject width=300 height=200>
        <iframe src=/inner style='width:300px;height:200px;border:0;display:block'></iframe></foreignObject></g></svg>
        <div style='position:absolute;left:400px;top:300px;width:200px;height:100px;rotate:180deg'>
        \(Self.box("Own", "#0f0", "left:10px;top:10px;transform:rotate(30deg)"))\(Self.box("Other", "#f00", "right:10px;bottom:10px"))</div>
        """, site: site)
        let s = try await taken(p)
        var got = try await outcome(p, try ref(s, "Good"))
        XCTAssertEqual(got, "turned")
        got = try await outcome(p, try ref(s, "Own"))
        XCTAssertEqual(got, "good")
    }

    /// Green is the element's own, red another control's, blue a part that reacts to clicks itself.
    func testThePointIsNotOnAnotherControlInsideTheElement() async throws {
        let site = WebTestSite()
        site.page("/inner", Self.html("<p>in it</p>"))
        func block(_ attributes: String, _ inside: String, _ style: String = "") -> String {
            "<div \(attributes) style='position:relative;width:300px;height:100px;background:#0f0;\(style)'>\(inside)</div>"
        }
        func part(_ tag: String, _ place: String, _ color: String = "#f00") -> String {
            "<\(tag) style='position:absolute;box-sizing:border-box;border:0;padding:0;\(place);background:\(color);color:\(color)'>"
        }
        let middle = "left:100px;top:25px;width:100px;height:50px", all = "left:0;top:0;width:100%;height:100%"
        let p = try await page([
            block("onclick=1 aria-label=Card", part("button", middle) + "Remove</button>"),
            block("", "<span style='color:#0f0'>Words</span>" + part("button", middle) + "Delete</button>"),
            block("", "<span style='background:#0f0;color:#0f0'>Narrow</span>" + part("button", "left:55px;right:0;top:0;height:100%;width:245px") + "Wide</button>"
                + part("button", "left:0;top:30px;width:55px;height:70px") + "Low</button>"),
            block("onclick=1 aria-label=Edge", part("div onclick=1", middle, "#00f") + "</div>"),
            "<a href=/x aria-label=Inside style='display:block;width:300px'>" + block("onclick=1", "") + "</a>",
            "<a href=/x aria-label=Heading style='display:block;width:300px'><h2 style='margin:0;background:#0f0;color:#0f0'>x</h2></a>",
            block("onclick=1 aria-label=Full", part("button", all) + "Buy</button>"),
            block("onclick=1 aria-label=Framed", part("iframe src=/inner title=Ad", all) + "</iframe>"),
        ].joined(), site: site)
        let s = try await taken(p)
        for name in ["Card", "Words", "Narrow", "Edge", "Inside", "Heading"] {
            let got = try await outcome(p, try ref(s, name))
            XCTAssertEqual(got, "good", name)
        }
        let words = try found(await p.reader.locate(try ref(s, "Words")))
        XCTAssertLessThan(words.point.x, 60, "on the text, not only in its block")
        var place = await p.reader.locate(try ref(s, "Full"))
        XCTAssertEqual(place, .covered(role: "button", label: "Buy"))
        place = await p.reader.locate(try ref(s, "Framed"))
        XCTAssertEqual(place, .covered(role: "frame", label: "Ad"))
        let own = try found(await p.reader.locate(try XCTUnwrap(s.nodes.first { $0.label == "Remove" }?.ref)))
        XCTAssertEqual(own.kind, .button)
    }

    /// What a click at the point does: `did` notes each action that ran. "found: card" is the card's own action and no other.
    func testWhatAClickAtThePointDoes() async throws {
        let site = WebTestSite()
        site.page("/inner", Self.html("<p>in it</p>"))
        let all = "style='position:absolute;box-sizing:border-box;margin:0;left:0;top:0;width:100%;height:100%'"
        let middle = "style='position:absolute;left:100px;top:25px;width:100px;height:50px'"
        // Only a link's own action is called off: called off by a card or a part, a label would not reach its control.
        func act(_ name: String) -> String { "onclick=\"\(["link", "area"].contains(name) ? "return " : "")did('\(name)')\"" }
        func box(_ id: String, _ more: String = "") -> String { "<input type=checkbox id=\(id) onchange=\"did('box')\" \(more)>" }
        func card(_ inside: String) -> String { "<div \(act("card")) aria-label=X \(all)>\(inside)</div>" }
        let rows: [(String, String)] = [
            // A label inside a card.
            (card(box("a1") + "<label for=a1 \(middle)>Delete</label>"), "found: card"),
            (card(box("a2") + "<label for=a2 \(all)>Delete</label>"), "covered: checkbox Delete"),
            (card("<label \(all)>\(box("a3"))Keep</label>"), "covered: checkbox Keep"),
            (card("<label for=none \(all)>Plain</label>"), "found: card"),
            // The control, where its label is drawn over it or in it.
            (box("b1", "aria-label=X") + "<label for=b1 \(all)>Over</label>", "found: box"),
            ("<label>\(box("b2", "aria-label=X"))<span \(all)></span></label>", "found: box"),
            ("<select id=b3 aria-label=X><option>1</select><label for=b3 \(all)>Size</label>", "covered: other Size"),
            (box("b4", "aria-label=X") + "<label for=b4 \(all)><a href='#' \(act("link")) \(all)>Terms</a></label>", "covered: link Terms"),
            ("<button id=b5 aria-label=X \(act("button")) \(all)><label for=b5 \(all)>In</label></button>", "found: button"),
            // The label itself.
            (box("c1") + "<label for=c1 style='display:block'>X</label>", "found: box"),
            ("<label \(all)>X\(box("c2", all.replacingOccurrences(of: "style='", with: "style='opacity:0;")))</label>", "found: box"),
            ("<label for=c3 \(all)>X<span \(act("inner")) \(all)></span></label>" + box("c3", "style='position:absolute;left:310px'"), "found: box inner"),
            // Something clickable inside.
            (card("<div \(act("inner")) \(all)>Remove</div>"), "covered: clickable Remove"),
            (card("<div \(act("inner")) \(middle)>Remove</div>"), "found: card"),
            ("<div \(all)>X<div \(act("inner")) aria-label=Over \(all)></div></div>", "covered: clickable Over"),
            ("<a href='#' aria-label=X \(act("link")) \(all)><span onclick=\"did('inner')\" \(all)>Go</span></a>", "found: inner link"),
            // Other parts that keep the click.
            (card("<img usemap='#m' width=300 height=100 style='display:block'><map name=m><area shape=rect coords='0,0,300,100' href='#' alt=Map \(act("area"))></map>"), "covered: link Map"),
            (card("<video controls aria-label=Film \(all)></video>"), "covered: other Film"),
            (card("<video \(all)></video>"), "found: card"),
            (card("<audio controls aria-label=Song \(all)></audio>"), "covered: other Song"),
            (card("<object type='text/html' data=/inner aria-label=Doc \(all)></object>"), "covered: other Doc"),
            (card("<embed type='text/html' src=/inner aria-label=Part \(all)>"), "covered: other Part"),
            (card("<details><summary \(all)>More</summary></details>"), "covered: button More"),
            (card("<button disabled \(all)>Off</button>"), "covered: button Off"),
            (card("<div contenteditable aria-label=Note \(all)></div>"), "covered: textbox Note"),
        ]
        try await clicks(rows, site) { node, name in node.label == name || node.text == name }
    }

    private func clicks(_ rows: [(String, String)], _ site: WebTestSite = WebTestSite(), _ asked: (WebNode, String) -> Bool) async throws {
        let p = try await page("<script>let done=new Set();const did=n=>{done.add(n);return false}</script>" + rows.enumerated().map {
            "<div style='position:relative;width:300px;height:100px'>\($0.element.0.replacingOccurrences(of: "=X", with: "=x\($0.offset)").replacingOccurrences(of: ">X", with: ">x\($0.offset)"))</div>"
        }.joined(), site: site)
        let s = try await taken(p, max: 2000)
        for (i, row) in rows.enumerated() {
            guard let ref = s.nodes.first(where: { asked($0, "x\(i)") })?.ref else { XCTFail("not listed: \(row.0)"); continue }
            let got: String
            switch await p.reader.locate(ref) {
            case .found(_, let q, _):
                got = "found: " + (await js(p.view, """
                (()=>{done.clear();const x=\(q.x),y=\(q.y);let e=document.elementFromPoint(x,y);
                for(let r=e.shadowRoot;r;r=e.shadowRoot){const n=r.elementFromPoint(x,y);if(!n||n===e)break;e=n}
                e.click();return [...done].sort().join(' ')})()
                """))
            case .covered(let role, let label): got = "covered: \(role) \(label)"
            case let other: got = "\(other)"
            }
            XCTAssertEqual(got, row.1, row.0)
        }
    }

    /// #2826: boxes that are not shown themselves, on copies of the usual patterns. "found: box" is a click that switches the
    /// box and does nothing else.
    func testAClickAtThePointSwitchesADrawnBox() async throws {
        let full = "position:absolute;box-sizing:border-box;margin:0;left:0;top:0;width:100%;height:100%;", all = "style='\(full)'"
        let forReaders = "position:absolute;width:1px;height:1px;padding:0;margin:-1px;overflow:hidden;clip:rect(0,0,0,0);border:0;"
        func box(_ id: String, _ style: String, _ more: String = "", type: String = "checkbox", did: String = "box") -> String {
            "<input type=\(type) id=\(id) style='\(style)' onchange=\"did('\(did)')\" \(more)>"
        }
        func act(_ name: String) -> String { "onclick=\"did('\(name)')\"" }
        let track = "<div style='width:44px;height:24px;background:#0a0'></div>", gone = "display:none"
        let rows: [(String, String)] = [
            // Bootstrap's switch is the input itself, drawn by its own style.
            ("<div style='padding-left:40px'>" + box("d0", "appearance:none;width:32px;height:16px;border:1px solid;margin-left:-40px", "role=switch") + "<label for=d0>X</label></div>", "found: box"),
            // Under a drawn track, with no size of its own.
            ("<label style='position:relative;display:inline-block;width:60px;height:34px'>" + box("d1", "opacity:0;width:0;height:0", "aria-label=X") + "<span style='\(full)background:#0a0'></span></label>", "found: box"),
            // Material: over the drawing, the label beside it, and all of it in the label.
            ("<div style='position:relative;width:40px;height:40px'>" + box("d2", full + "opacity:0") + "<div style='\(full)background:#0a0;pointer-events:none'></div></div><label for=d2>X</label>", "found: box"),
            ("<label style='position:relative;display:block;width:200px;height:40px'>X" + box("d3", full + "opacity:0") + "</label>", "found: box"),
            // Tailwind.
            ("<label style='position:relative;display:inline-flex'>" + box("d4", forReaders) + track + "<span>X</span></label>", "found: box"),
            ("<label for=d5>X</label><div style='height:50px'></div><div>" + box("d5", forReaders) + "</div>", "found: box"),
            // Radios: the second is chosen, the first is let go without a change event.
            (box("d6", forReaders, "name=g checked", type: "radio", did: "one") + "<label for=d6>One</label> "
                + box("d6b", forReaders, "name=g", type: "radio", did: "two") + "<label for=d6b>X</label>", "found: two"),
            ("<label>" + box("d7", gone) + "X</label>", "found: box"),
            ("<label>" + box("d8", "visibility:hidden") + "X</label>", "found: box"),
            // Hidden by a wrapper.
            ("<span style='opacity:0'>" + box("d9", "") + "</span><label for=d9>X</label>", "found: box"),
            ("<div style='display:none'><p>" + box("d10", "") + "</p></div><label for=d10>X</label>", "found: box"),
            ("<div style='height:0;overflow:hidden'>" + box("d11", "") + "</div><label for=d11>X</label>", "found: box"),
            ("<div style='\(forReaders)'>" + box("d12", "") + "</div><label for=d12>X</label>", "found: box"),
            // Cut away at its full size, under something else; and moved off the page.
            (box("d13", "position:absolute;left:0;top:40px;clip-path:inset(50%)") + "<div role=dialog aria-label=Over style='position:absolute;left:0;top:30px;width:60px;height:60px'></div><label for=d13>X</label>", "found: box"),
            (box("d14", "position:absolute;left:0;top:40px;clip:rect(0,0,0,0)") + "<div role=dialog aria-label=Over style='position:absolute;left:0;top:30px;width:60px;height:60px'></div><label for=d14>X</label>", "found: box"),
            (box("d15", "position:absolute;left:-9999px") + "<label for=d15>X</label>", "found: box"),
            ("<label>" + box("d16", gone, "disabled") + "X</label>", "found: "),
            ("<div id=root></div><script>root.attachShadow({mode:'open'}).innerHTML=`<label>" + box("d17", gone) + "X</label>`</script>", "found: box"),
            // Not on a link or a part that reacts to clicks itself.
            ("<label style='display:inline-block'>X <a href='#' \(act("link"))>the long terms of use</a> ok" + box("d18", gone) + "</label>", "found: box"),
            ("<label \(all)>" + box("d19", gone, "aria-label=X") + "<a href='#' \(act("link")) \(all)>Terms</a></label>", "covered: link Terms"),
            ("<label \(all)>" + box("d20", gone, "aria-label=X") + "<span \(act("inner")) \(all)>Remove</span></label>", "covered: clickable Remove"),
            ("<label \(all)>" + box("d21", gone, "aria-label=X") + "<label id=plain for=none \(all)>Plain</label></label>", "covered: other Plain"),
            ("<label \(all)>" + box("d22", gone, "aria-label=X") + "<details id=open open \(all)><summary style='display:none'></summary>Words</details></label>", "covered: other Words"),
            // The first label is full of a link, the second is good.
            (box("d23", gone, "aria-label=X") + "<label for=d23><a href='#' \(act("link"))>Terms</a></label><br><label for=d23>Yes</label>", "found: box"),
            // Something over the label.
            (box("d24", gone, "aria-label=X") + "<label for=d24>Yes</label>" + box("d24b", gone) + "<label for=d24b \(all)>Other</label>", "covered: checkbox Other"),
            (box("d25", gone, "aria-label=X") + "<label for=d25>Yes</label><div role=dialog aria-label=Cookies \(all)></div>", "covered: dialog Cookies"),
            // Another control's label over a shown element.
            ("<button aria-label=X>b</button>" + box("d26", "") + "<label for=d26 \(all)>Delete</label>", "covered: checkbox Delete"),
        ]
        try await clicks(rows) { node, name in
            (["checkbox", "radio", "switch"].contains(node.role) || node.role == "button") && (node.label == name || node.label?.hasPrefix(name + " ") == true)
        }
        // Why a label or details inside the label is no good place: WebKit does not pass such a click on.
        let p = try await page("<label>" + box("i", gone).replacingOccurrences(of: "did('box')", with: "document.title='on'")
            + "<label id=a for=none>a</label><details open><summary>s</summary><b id=b>b</b></details><b id=c>c</b></label>")
        for (id, title) in [("a", "page"), ("b", "page"), ("c", "on")] {
            let got = await js(p.view, "(\(id).click(),document.title)")
            XCTAssertEqual(got, title, id)
        }
    }

    /// #2956: with no label, or one without a box of its own.
    func testAClickAtThePointSwitchesABoxOverItsDrawing() async throws {
        let on = "onchange=\"did('box')\" aria-label=X", gone = "<input type=checkbox \(on) style='display:none'>"
        let track = "<span role=switch aria-checked=false style='display:inline-block;width:40px;height:20px;background:#0a0'></span>"
        let rows: [(String, String)] = [
            (Drawn.mui(on), "found: box"), (Drawn.ant(on), "found: box"), (Drawn.muiSwitch(on), "found: box"),
            ("<div dir=rtl>\(Drawn.muiSwitch(on))</div>", "found: box"),
            ("<div style='zoom:1.5'>\(Drawn.ant(on))</div>", "found: box"),
            ("<div style='transform:scale(.6)'>\(Drawn.mui(on))</div>", "found: box"),
            ("<label style='display:contents'>\(gone)<b>Wifi</b></label>", "found: box"),
            ("<label style='display:contents'>\(gone)Wifi</label>", "found: box"),
            ("<label>\(gone)<span style='position:absolute;left:50px;width:40px;height:20px;background:#0a0'></span></label>", "found: box"),
            ("<div style='width:60px'><label>\(gone)Keep me signed in</label></div>", "found: box"),
            ("<label role=switch aria-checked=false>\(gone)Wifi</label>", "found: box"),
            ("<label>\(gone)\(track)</label>", "found: box"),
        ]
        try await clicks(rows) { node, name in node.role == "checkbox" && node.label == name }
    }

    /// Never clicked: the kind says what they are, and the point is on the button that shows them.
    func testAFieldOverItsDrawingIsFoundAsWhatItIs() async throws {
        let p = try await page("<div style='height:2000px'></div>" + Drawn.upload("aria-label=A id=a") + Drawn.field("type=date aria-label=B id=b") + Drawn.field("type=color aria-label=C id=c")
            + "<span style='position:relative;display:inline-block'><span>Medium</span><select id=d aria-label=D style='\(Drawn.over)'><option>M</select></span>"
            + Drawn.muiSwitch("checked aria-label=E id=e").replacingOccurrences(of: "absolute;left:0;top:0;z-index", with: "absolute;left:20px;top:0;z-index"))
        let s = try await taken(p)
        for (name, kind) in [("A", WebElementKind.file), ("B", .picker), ("C", .picker), ("D", .select), ("E", .toggle)] {
            let place = try found(await p.reader.locate(ref(s, name)))
            XCTAssertEqual(place.kind, kind, name)
            XCTAssertTrue(place.rect.contains(place.point) && place.rect.width < 200, "\(name) \(place)")
            let there = await js(p.view, "document.elementFromPoint(\(place.point.x),\(place.point.y)).id")
            XCTAssertEqual(there, name.lowercased())
        }
        let moved = await js(p.view, "[...document.querySelectorAll('span')].filter(e=>e.scrollLeft||e.scrollTop).length")
        XCTAssertEqual(moved, "0", "no drawing was scrolled out of its own frame")
        await run(p, "document.body.append(Object.assign(document.createElement('div'),{role:'dialog',ariaLabel:'Over',style:'position:fixed;inset:0;background:#fff'}))")
        let covered = await p.reader.locate(try ref(s, "A"))
        XCTAssertEqual(covered, .covered(role: "dialog", label: "Over"))
    }

    /// #2962. The page zoom, a page from right to left, a frame that is scaled, and a label below the view.
    func testThePlaceOfAnUploadFieldIsItsLabel() async throws {
        let site = WebTestSite(), none = "display:none", at = "style='position:absolute;left:50px;top:40px;width:100px;height:30px'"
        func field(_ style: String, _ inside: String = "Upload") -> String { "<label \(at)>\(inside)<input type=file onclick='return false' style='\(style)'></label>" }
        site.page("/inner", Self.html(field(none)))
        let p = try await page("<div id=root></div>", site: site), whole = CGRect(x: 50, y: 40, width: 100, height: 30)
        func place(_ body: String, waits: Bool = false, line: UInt = #line) async throws -> (rect: CGRect, point: CGPoint, kind: WebElementKind) {
            await run(p, "root.innerHTML=`\(body)`")
            if waits {
                let loaded = await until { await self.js(p.view, "!!root.querySelector('iframe').contentDocument.querySelector('label')") == "true" }
                XCTAssertTrue(loaded, line: line)
            }
            let s = try await taken(p), files = s.nodes.filter { $0.role == "file" }
            XCTAssertEqual(files.count, 1, "\(body) \(s)", line: line)
            let place = try found(await p.reader.locate(XCTUnwrap(files.first?.ref)), line: line)
            XCTAssertEqual(place.kind, .file, body, line: line)
            XCTAssertTrue(place.rect.contains(place.point), "\(body) \(place)", line: line)
            return place
        }
        let part = "<span role=button tabindex=0 style='display:block;width:100px;height:30px'>Upload</span>"
        for body in [field(none), field("visibility:hidden"), field("position:absolute;left:-9999px"), field(none, part),
                     "<input type=file id=z style='\(none)'><label for=z style='\(none)'>Old</label><label for=z \(at)>One</label><label for=z>Two</label>"] {
            let there = try await place(body)
            XCTAssertEqual(there.rect, whole, body)
        }
        // The number on a picture of the page is there too.
        let s = try await taken(p), number = try XCTUnwrap(s.nodes.firstIndex { $0.role == "file" }) + 1
        guard case .success(let places) = await p.reader.places(marks: p.reader.newest) else { return XCTFail("no places") }
        XCTAssertEqual(places.marks.filter { $0.number == number }.map(\.rect), [whole])

        await run(p, "document.documentElement.dir='rtl'")
        var there = try await place(field("position:absolute;right:-9999px"))
        XCTAssertEqual(there.rect, whole)
        await run(p, "document.documentElement.dir='ltr'")
        there = try await place("<iframe src=/inner style='position:absolute;left:10px;top:20px;width:300px;height:200px;border:0;transform-origin:0 0;transform:scale(.5)'></iframe>", waits: true)
        XCTAssertEqual(there.rect, CGRect(x: 35, y: 40, width: 50, height: 15))
        there = try await place("<div style='height:3000px'></div><label style='display:block;width:100px;height:30px'>Upload<input type=file style='\(none)'></label>")
        XCTAssertEqual(there.rect.size, whole.size)
        await run(p, "scrollTo(0,0);root.innerHTML=''")
        p.view.pageZoom = 2
        let zoomed = await until { await self.js(p.view, "innerWidth") == "400" }
        XCTAssertTrue(zoomed)
        there = try await place(field(none))
        XCTAssertEqual(there.rect, CGRect(x: 100, y: 80, width: 200, height: 60))

        let last = try await taken(p), file = try XCTUnwrap(last.nodes.first { $0.role == "file" }?.ref)
        await run(p, "document.body.append(Object.assign(document.createElement('div'),{role:'dialog',ariaLabel:'Over',style:'position:fixed;inset:0;background:#fff'}))")
        let covered = await p.reader.locate(file)
        XCTAssertEqual(covered, .covered(role: "dialog", label: "Over"))
    }

    func testTheRectOfADrawnBoxIsItsLabelsBox() async throws {
        let site = WebTestSite()
        site.page("/inner", Self.html("<input type=checkbox id=i style='display:none'><label for=i style='position:absolute;left:50px;top:40px;width:100px;height:30px'>Wifi</label>"))
        let p = try await page("<iframe id=f src=/inner style='position:absolute;left:10px;top:20px;width:300px;height:200px;border:0;transform-origin:0 0;transform:scale(.5)'></iframe>", site: site)
        let s = try await taken(p), box = try XCTUnwrap(s.nodes.first { $0.role == "checkbox" }?.ref)
        let place = try found(await p.reader.locate(box))
        XCTAssertEqual(place.rect, CGRect(x: 35, y: 40, width: 50, height: 15))
        XCTAssertTrue(place.rect.contains(place.point), "\(place.point)")
        XCTAssertEqual(place.kind, .toggle)
        await run(p, "f.style.transform='rotate(180deg)'")
        var other = await p.reader.locate(box)
        XCTAssertEqual(other, .turned)
        await run(p, "f.style.transform='';frames[0].document.querySelector('label').style.display='none'")
        other = await p.reader.locate(box)
        XCTAssertEqual(other, .hidden)
    }

    func testItScrollsToTheLabelOfADrawnBox() async throws {
        let p = try await page("<input type=checkbox id=c style='display:none'><div style='height:5000px'></div><label for=c>Far</label><div style='height:5000px'></div>")
        let s = try await taken(p), box = try XCTUnwrap(s.nodes.first { $0.role == "checkbox" }?.ref)
        let place = try found(await p.reader.locate(box))
        XCTAssertTrue(p.view.bounds.contains(place.point), "\(place.point)")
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

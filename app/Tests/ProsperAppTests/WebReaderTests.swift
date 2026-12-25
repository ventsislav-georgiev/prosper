import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2823: a page in a real block, in a window that is never shown.
@MainActor class WebReaderTestCase: WebBlockTestCase {
    struct Page {
        let reader: WebReader, view: WKWebView, blocks: WebBlocks, site: WebTestSite, server: WebTestServer, window: NSWindow
    }

    func page(_ body: String, at path: String = "/page", site: WebTestSite = WebTestSite()) async throws -> Page {
        let server = try server(site), b = blocks(server.proxy)
        site.page(path, Self.html(body))
        let opened = await b.open("a", server.url(path))
        XCTAssertEqual(opened, .loaded)
        let view = try XCTUnwrap(b.view(for: "a") as? WKWebView), window = hiddenWindow(view)
        addTeardownBlock { @MainActor in b.closeAll(); window.contentView = nil }
        return Page(reader: WebReader(view), view: view, blocks: b, site: site, server: server, window: window)
    }

    static func html(_ body: String) -> String {
        body.hasPrefix("<!doctype") ? body : "<!doctype html><meta charset=utf-8><title>page</title><style>body{margin:0;font:16px Helvetica}</style><body>\(body)"
    }

    func taken(_ p: Page, max: Int = 500, file: StaticString = #filePath, line: UInt = #line) async throws -> WebSnapshot {
        switch await p.reader.snapshot(max: max) {
        case .success(let s): return s
        case .failure(let f): XCTFail("no snapshot: \(f)", file: file, line: line); throw f
        }
    }

    /// The ref of the first node with that label or text.
    func ref(_ s: WebSnapshot, _ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        try XCTUnwrap(s.nodes.first { $0.label == name || $0.text == name }?.ref, "no node \(name)", file: file, line: line)
    }

    /// A node on one line, without its ref and depth.
    static func line(_ n: WebNode) -> String {
        var out = [n.role]
        if let v = n.label { out.append("'\(v)'") }
        if let v = n.text { out.append("text=\(v)") }
        if let v = n.value { out.append("value=\(v)") }
        for (name, flag) in [("filled", n.filled), ("checked", n.checked), ("disabled", n.disabled), ("expanded", n.expanded), ("focused", n.focused)] {
            if let flag { out.append(flag ? name : "not-\(name)") }
        }
        if let v = n.link { out.append("link=\(v)") }
        return out.joined(separator: " ")
    }

    func run(_ p: Page, _ script: String) async { _ = await js(p.view, "(()=>{\(script);return 'ran'})()") }
}

/// #2956: small copies of how usual component libraries build controls that only a drawing shows.
enum Drawn {
    static let full = "position:absolute;box-sizing:border-box;margin:0;left:0;top:0;width:100%;height:100%;", over = full + "opacity:0;"

    /// A box with room around it, over a picture beside it.
    static func mui(_ more: String) -> String {
        "<span style='position:relative;display:inline-flex;padding:9px;border-radius:50%'><input type=checkbox style='\(over)z-index:1' \(more)><svg width=24 height=24 viewBox='0 0 24 24'><path d='M3 3h18v18H3z'/></svg></span>"
    }
    /// A box over an empty part with a border. `more` can give another type.
    static func ant(_ more: String) -> String {
        "<span style='position:relative;display:inline-block;width:16px;height:16px'><input \(more.contains("type=") ? "" : "type=checkbox") style='\(over)z-index:1' \(more)><span style='display:block;box-sizing:border-box;width:16px;height:16px;border:1px solid #999'></span></span>"
    }
    /// The box is three times as wide as its thumb and cut off by the part around both.
    static func muiSwitch(_ more: String) -> String {
        "<span style='position:relative;display:inline-flex;box-sizing:border-box;width:58px;height:38px;padding:12px;overflow:hidden'><span style='position:absolute;left:0;top:0;z-index:1;padding:9px'>"
            + "<input type=checkbox style='\(over)left:-100%;width:300%' \(more)><span style='display:block;width:20px;height:20px;border-radius:50%;background:#fff'></span></span>"
            + "<span style='width:100%;height:100%;border-radius:7px;background:#000;opacity:.4'></span></span>"
    }
    /// The field is far larger than the button and cut off by the part around both.
    static func upload(_ more: String) -> String {
        "<span style='position:relative;display:inline-block;overflow:hidden'><button>Upload</button><input type=file onclick='return false' style='position:absolute;right:0;top:0;margin:0;font-size:100px;opacity:0' \(more)></span>"
    }
    static func field(_ more: String) -> String {
        "<span style='position:relative;display:inline-block'><button style='width:90px;height:30px'>Set</button><input onclick='return false' style='\(over)' \(more)></span>"
    }
}

@MainActor final class WebReaderSnapshotTests: WebReaderTestCase {
    /// Loads all rows as one page, each after a marker, and compares row by row.
    private func check(_ rows: [(String, [String])], secret: String? = nil, line: UInt = #line) async throws {
        let p = try await page(rows.enumerated().map { "<p>row \($0.offset)</p><div>\($0.element.0)</div>" }.joined(separator: "\n"))
        let snapshot = try await taken(p, max: 2000), lines = snapshot.nodes.map(Self.line)
        if let secret { XCTAssertFalse("\(snapshot)".contains(secret), "in the whole answer: \(snapshot)", line: line) }
        var got: [Int: [String]] = [:], row = -1
        for text in lines {
            if text == "text text=row \(row + 1)" { row += 1 } else { got[row, default: []].append(text.replacingOccurrences(of: p.server.url(""), with: "SITE")) }
        }
        XCTAssertEqual(row, rows.count - 1, "every marker was read", line: line)
        for (i, r) in rows.enumerated() { XCTAssertEqual(got[i] ?? [], r.1, r.0, line: line) }
    }

    func testRolesLabelsAndStates() async throws {
        try await check([
            ("<button>Save</button>", ["button 'Save'"]),
            ("<button aria-label=Close>x</button>", ["button 'Close' text=x"]),
            ("<button disabled><img alt=Print width=9 height=9></button>", ["button 'Print' disabled"]),
            ("<input type=submit>", ["button 'Submit'"]),
            ("<input type=button value=Go>", ["button 'Go'"]),
            ("<div role=button aria-expanded=false tabindex=0>Menu</div>", ["button 'Menu' not-expanded"]),
            ("<a href='/x/y?token=1#z'>Docs</a>", ["link 'Docs' link=SITE/x/y"]),
            ("<a href='http://me:pw@example.test/p?q'>Out</a>", ["link 'Out' link=http://example.test/p"]),
            ("<a href='mailto:a@example.test'>Mail</a>", ["link 'Mail' link=mailto:"]),
            ("<a>plain</a>", ["text text=plain"]),
            ("<h2>Title</h2>", ["heading 'Title'"]),
            ("<div role=heading>Part</div>", ["heading 'Part'"]),
            ("<label for=n>Name</label><input id=n value=Ann>", ["text text=Name", "textbox 'Name' value=Ann"]),
            ("<label>Age <input type=number value=7></label>", ["text text=Age", "spinbutton 'Age' value=7"]),
            ("<span id=l1>First</span> <span id=l2>part</span><input aria-labelledby='l1 l2'>", ["text text=First part", "textbox 'First part' value="]),
            ("<input type=search placeholder=Find>", ["searchbox 'Find' value="]),
            ("<input title=Tip placeholder=Hint>", ["textbox 'Tip' value="]),
            ("<textarea aria-label=Note>two\nlines</textarea>", ["textbox 'Note' value=two lines"]),
            ("<div contenteditable aria-label=Body>Hi <b>you</b></div>", ["textbox 'Body' value=Hi you"]),
            ("<select aria-label=Size><option>S<option selected>M</select>", ["combobox 'Size' value=M"]),
            ("<input type=checkbox aria-label=Yes checked>", ["checkbox 'Yes' checked"]),
            ("<input type=radio aria-label=One>", ["radio 'One' not-checked"]),
            ("<div role=switch aria-checked=true>Wifi</div>", ["switch 'Wifi' checked"]),
            ("<input type=range aria-label=Loud value=30>", ["slider 'Loud' value=30"]),
            ("<input type=date aria-label=Day value=2026-01-02>", ["date 'Day' value=2026-01-02"]),
            ("<input type=file aria-label=Upload>", ["file 'Upload' value="]),
            ("<img alt=Logo width=9 height=9>", ["image 'Logo'"]),
            ("<div onclick='1'>Card</div>", ["clickable 'Card'"]),
            ("<details open><summary>More</summary>inside</details>", ["button 'More' expanded", "text text=inside"]),
            ("<p>One <b>two</b><br>three</p><p>four</p>", ["text text=One two three", "text text=four"]),
            ("<h3>Part <a href='/k'>k</a></h3>", ["heading 'Part k'", "link 'k' link=SITE/k"]),
            ("<div role='<b>evil'>text</div>", ["text text=text"]),
            ("<button>a\u{202E}b\u{200B}c\u{0007}d&#x2066;\te</button>", ["button 'abc d e'"]),
            ("<button>a&#xE0100;b&#xE01EF;c&#xFE00;d&#xFE0F;e&#x3164;f&#x115F;g&#x1160;h&#xFFA0;i</button>", ["button 'abcdefghi'"]),
        ])
    }

    func testWhatIsLeftOut() async throws {
        try await check([
            ("<input type=password aria-label=Pin value=hunter2>", ["password 'Pin' filled"]),
            ("<input type=password aria-label=Pin>", ["password 'Pin' not-filled"]),
            ("<input autocomplete=one-time-code aria-label=Code value=123456>", ["textbox 'Code' filled"]),
            ("<input autocomplete='section-a cc-number' aria-label=Card value=4111>", ["textbox 'Card' filled"]),
            ("<input autocomplete=current-password aria-label=Shown value=hunter2>", ["textbox 'Shown' filled"]),
            ("<input type=hidden value=secret>", []),
            ("<div style='display:none'>a<button>b</button></div>", []),
            ("<div style='visibility:hidden'>a<button style='visibility:visible'>b</button></div>", ["button 'b'"]),
            ("<div style='opacity:0'>a<button>b</button></div>", []),
            ("<div style='height:0;overflow:hidden'>a<button>b</button></div>", []),
            ("<button style='width:0;height:0;padding:0;border:0;overflow:hidden'>b</button>", []),
            ("<span style='font-size:0'>a</span>", []),
            ("<div aria-hidden=true>a<button>b</button></div>", []),
            ("<details><summary>More</summary>a<button>b</button></details>", ["button 'More' not-expanded"]),
            ("<button>Seen<span style='display:none'>unseen</span></button>", ["button 'Seen'"]),
            ("<span id=no style='display:none'>unseen</span><button aria-labelledby=no>Seen</button>", ["button 'Seen'"]),
            ("<script>'a'</script><style>i{}</style><noscript>b</noscript><template>c</template>", []),
            ("<div id=c></div><script>document.currentScript.previousSibling.attachShadow({mode:'closed'}).innerHTML='<button>b</button>'</script>",
             WebFocus.world.seesClosedRoots ? ["button 'b'"] : []),
        ])
    }

    /// #2826: a box that is not shown itself is listed as a shown one is, when a label of it is shown.
    func testABoxThatOnlyItsLabelShows() async throws {
        let forReaders = "style='position:absolute;width:1px;height:1px;margin:-1px;overflow:hidden;clip:rect(0,0,0,0)'"
        try await check([
            ("<label><input type=checkbox checked>Wifi</label>", ["checkbox 'Wifi' checked", "text text=Wifi"]),
            ("<label><input type=checkbox checked style='opacity:0'>Wifi</label>", ["checkbox 'Wifi' checked", "text text=Wifi"]),
            ("<label>Wifi <input type=checkbox role=switch \(forReaders)></label>", ["text text=Wifi", "switch 'Wifi' not-checked"]),
            ("<label><input type=checkbox disabled style='display:none'>Wifi</label>", ["checkbox 'Wifi' not-checked disabled", "text text=Wifi"]),
            ("One <input type=checkbox id=a1 style='visibility:hidden'> two <label for=a1>three</label>", ["text text=One", "checkbox 'three' not-checked", "text text=two three"]),
            ("<label for=a2>Far</label><div style='display:none'><b>no</b><input type=checkbox id=a2 checked><input type=checkbox></div><button>End</button>",
             ["text text=Far", "checkbox 'Far' checked", "button 'End'"]),
            ("<input type=radio name=r id=a3 checked style='opacity:0'><label for=a3>A</label><input type=radio name=r id=a4 style='opacity:0'><label for=a4>B</label>",
             ["radio 'A' checked", "text text=A", "radio 'B' not-checked", "text text=B"]),
            ("<label style='position:relative;display:inline-block;width:60px;height:34px'><input type=checkbox style='opacity:0;width:0;height:0'></label>", ["checkbox not-checked"]),
            // Hidden with its label, without one, or left out for all readers by the page.
            ("<div style='display:none'><input type=checkbox id=b1><label for=b1>Pin</label></div>", []),
            ("<div style='opacity:0'><label><input type=checkbox>Pin</label></div>", []),
            ("<div style='height:0;overflow:hidden'><label><input type=checkbox>Pin</label></div>", []),
            ("<details><summary>More</summary><label><input type=checkbox style='opacity:0'>Pin</label></details>", ["button 'More' not-expanded"]),
            ("<input type=checkbox id=b2 style='display:none'><label for=b2 style='display:none'>Pin</label>", []),
            ("<input type=checkbox id=b3 style='display:none'><details><summary>More</summary><label for=b3>Pin</label></details>", ["button 'More' not-expanded"]),
            ("<input type=checkbox id=b4 style='display:none'><label for=b4 \(forReaders)>Pin</label>", ["text text=Pin"]),
            ("<input type=checkbox id=b5 style='display:none'><div \(forReaders)><label for=b5>Pin</label></div>", ["text text=Pin"]),
            ("<input type=checkbox id=b6 style='display:none'><div style='opacity:0'><p><label for=b6>Pin</label></p></div>", []),
            ("<input type=checkbox aria-label=Pin style='opacity:0'><input type=checkbox aria-label=Pin \(forReaders)>", []),
            ("<label><input type=checkbox aria-hidden=true style='opacity:0'>Pin</label>", ["text text=Pin"]),
            ("<label><input type=file style='display:none'>Upload</label>", ["file 'Upload' value="]),
            // The known gap.
            ("<label><input style='opacity:0'>Name</label>", ["text text=Name"]),
            ("<label><select style='opacity:0'><option>1</select>Size</label>", ["text text=Size"]),
        ])
    }

    // MARK: controls that only a drawing shows (#2956)

    /// Every row alone at the top of the page, in view, so the page is asked who gets the click.
    private func alone(_ rows: [(String, [String])], line: UInt = #line) async throws {
        let p = try await page("<div id=root></div>")
        for (body, wanted) in rows {
            await run(p, "root.innerHTML=`\(body)`")
            let s = try await taken(p, max: 2000)
            XCTAssertEqual(s.nodes.map(Self.line), wanted, body, line: line)
            XCTAssertFalse(s.truncated, body, line: line)
        }
    }

    // MARK: an upload field that only its label shows (#2962)

    func testAnUploadFieldThatOnlyItsLabelShows() async throws {
        let none = "onclick='return false' style='display:none'", icon = "<svg width=24 height=24><path d='M3 3h18v18H3z'/></svg>", one = ["file 'Upload' value="]
        func hidden(_ style: String, _ label: String = "") -> String { "<label \(label)>Upload<input type=file onclick='return false' style='\(style)'></label>" }
        try await alone([
            // The ways to hide it.
            (hidden("display:none"), one), ("<label>Upload<input type=file onclick='return false' hidden></label>", one), (hidden("visibility:hidden"), one),
            (hidden("width:0;height:0;padding:0;border:0"), one), (hidden("position:absolute;left:-9999px"), one), (hidden("position:absolute;top:-9999px"), one),
            (hidden("position:fixed;top:-900px"), one), (hidden("position:absolute;width:1px;height:1px;overflow:hidden;clip:rect(0,0,0,0)"), one),
            (hidden("position:absolute;left:300px;opacity:0"), one), ("<label>Upload<span style='display:none'><input type=file onclick='return false'></span></label>", one),
            (hidden("position:absolute;left:500px;top:0", "style='position:relative;display:inline-block;overflow:hidden'"), one),
            // The ways to give it a label.
            ("<input type=file id=z \(none)><p>Before</p><label for=z>Upload</label><p>After</p>", ["text text=Before", "file 'Upload' value=", "text text=After"]),
            ("<label for=z>Upload</label><input type=file id=z \(none)>", one),
            ("<input type=file id=z \(none)><label for=z style='display:none;border:1px solid'>Old</label><label for=z>Upload</label>", one),
            ("<input type=file id=z \(none)><label for=z>One</label> and <label for=z>Two</label>", ["file 'One Two' value=", "text text=and"]),
            ("<input type=file id=z aria-label=Photo \(none)><label for=z>One</label><p></p><label for=z role=button>Two</label>", ["file 'Photo' text=One value=", "text text=Two"]),
            ("<label style='display:contents'>Upload<input type=file \(none)></label>", one),
            // Its name, and what is in the label.
            ("<label>Upload<input type=file aria-label=Photo \(none)></label>", ["file 'Photo' text=Upload value="]),
            ("<b id=n1>Photo</b><label>Upload<input type=file aria-labelledby=n1 \(none)></label>", ["text text=Photo", "file 'Photo' text=Upload value="]),
            ("<label>\(icon)<input type=file aria-label=Photo \(none)></label>", ["file 'Photo' value="]),
            ("<label>\(icon)<input type=file \(none)></label>", ["file value="]),
            ("<label style='display:block;width:300px;height:200px'>\(icon)<img alt=Cloud width=9 height=9><h3>Drop files here</h3><p>or click to browse</p><input type=file multiple \(none)></label>",
             ["file 'Cloud Drop files here or click to browse' value="]),
            ("<label role=button tabindex=0>Upload<input type=file \(none)></label>", one),
            ("<label><span role=button tabindex=0>Upload</span><input type=file \(none)></label>", ["file 'Upload' value=", "button 'Upload'"]),
            ("<label>Upload<input type=file disabled \(none)></label>", ["file 'Upload' value= disabled"]),
        ])
    }

    func testWhatIsNoUploadFieldBehindALabel() async throws {
        let none = "onclick='return false' style='display:none'"
        try await alone([
            ("<input type=file aria-label=A \(none)>", []),
            ("<label style='display:none'>Upload<input type=file></label>", []), ("<label style='visibility:hidden'>Upload<input type=file \(none)></label>", []),
            ("<label style='opacity:0'>Upload<input type=file \(none)></label>", []), ("<div style='opacity:0'><p><label>Upload<input type=file \(none)></label></p></div>", []),
            ("<label aria-hidden=true>Upload<input type=file \(none)></label>", []),
            ("<label style='display:block;height:30px'><input type=file aria-label=A \(none)></label>", []),
            ("<label>Upload<input type=file aria-hidden=true \(none)></label>", ["text text=Upload"]),
            // One that can be seen, one over its drawing, and one that is away together with its label: as before.
            ("<label>Upload<input type=file></label>", ["text text=Upload", "file 'Upload' value="]),
            ("<label><span style='position:relative;display:inline-block'><span>Upload</span><input type=file style='\(Drawn.over)'></span></label>", ["text text=Upload", "file 'Upload' value="]),
            ("<div style='position:absolute;left:-600px;width:500px'><label>Upload<input type=file></label></div>", ["text text=Upload", "file 'Upload' value="]),
            // In a list that scrolls, and beside a part it is not placed in.
            ("<div style='height:40px;overflow:auto'><label>Upload<p style='height:90px'></p><input type=file></label></div>", ["text text=Upload", "file 'Upload' value="]),
            ("<label>Upload<span style='display:block;width:5px;height:5px;overflow:hidden'><input type=file style='position:absolute;left:100px;top:100px'></span></label>", ["text text=Upload", "file 'Upload' value="]),
        ])
        // Longer than a name can be: nothing of it is lost.
        let p = try await page("<label>\(String(repeating: "word ", count: 150))end<input type=file \(none)></label>"), s = try await taken(p)
        XCTAssertEqual(s.nodes.map(\.role), ["file", "text"])
    }

    func testAnUploadFieldInAFrameAndInAShadowRoot() async throws {
        let site = WebTestSite(), field = "<label>NAME<input type=file onclick='return false' style='display:none'></label>"
        site.page("/inner", Self.html(field.replacingOccurrences(of: "NAME", with: "Framed")))
        let p = try await page("<iframe src=/inner></iframe><div id=h></div><script>h.attachShadow({mode:'open'}).innerHTML=\"\(field.replacingOccurrences(of: "NAME", with: "Shadow"))\"</script>", site: site)
        let s = try await taken(p)
        XCTAssertEqual(s.nodes.map(Self.line), ["file 'Framed' value=", "file 'Shadow' value="])
    }

    func testAControlThatOnlyItsDrawingShows() async throws {
        let mui = Drawn.mui, ant = Drawn.ant
        try await alone([
            ("<table><tr><td>\(mui("checked aria-label='Row 1'"))</td><td>Ann</td></tr></table>", ["checkbox 'Row 1' checked", "text text=Ann"]),
            ("<table><tr><td>\(ant("aria-label='Row 1'"))</td><td>Ann</td></tr></table>", ["checkbox 'Row 1' not-checked", "text text=Ann"]),
            (ant("checked"), ["checkbox checked"]),
            (ant("title=Pick disabled"), ["checkbox 'Pick' not-checked disabled"]),
            ("<b id=n1>Ann</b>" + ant("aria-labelledby=n1"), ["text text=Ann", "checkbox 'Ann' not-checked"]),
            (ant("type=radio aria-label=One checked"), ["radio 'One' checked"]),
            (Drawn.muiSwitch("checked aria-label=Wifi"), ["checkbox 'Wifi' checked"]),
            // Opacity on what is around the box alone; drawn by a pseudo-element; by the element around it; with no clicks on the drawing.
            ("<div style='position:relative;width:40px;height:40px'><div style='opacity:0'><input type=checkbox aria-label=In style='width:40px;height:40px;margin:0'></div><div style='\(Drawn.full)background:#0a0;pointer-events:none'></div></div>",
             ["checkbox 'In' not-checked"]),
            ("<style>.k::before{content:'';display:block;width:16px;height:16px;border:1px solid}</style><span style='position:relative;display:inline-block'><input type=checkbox aria-label=Dot style='\(Drawn.over)'><i class=k style='display:block'></i></span>",
             ["checkbox 'Dot' not-checked"]),
            ("<div style='position:relative;width:20px;height:20px;background:#eee'><input type=checkbox aria-label=Bare style='\(Drawn.over)'></div>", ["checkbox 'Bare' not-checked"]),
            // The other controls over a button or a text.
            (Drawn.upload(""), ["button 'Upload'", "file value="]),
            (Drawn.upload("aria-label=Photo"), ["button 'Upload'", "file 'Photo' value="]),
            ("<span style='position:relative;display:inline-block'><span>Medium</span><select aria-label=Size style='\(Drawn.over)'><option>S<option selected>M</select></span>",
             ["text text=Medium", "combobox 'Size' value=M"]),
            (Drawn.field("type=date value=2026-01-02 aria-label=Day"), ["button 'Set'", "date 'Day' value=2026-01-02"]),
            (Drawn.field("type=time value=10:30 aria-label=At"), ["button 'Set'", "date 'At' value=10:30"]),
            (Drawn.field("type=color value='#00aa00' aria-label=Ink"), ["button 'Set'", "color 'Ink' value=#00aa00"]),
            (Drawn.field("type=date value=2026-01-02 autocomplete=cc-exp aria-label=Ends"), ["button 'Set'", "date 'Ends' filled"]),
            // One label holds two boxes: it is the first one's. Two labels name one box.
            ("<label>\(ant(""))\(ant("checked"))Both</label>", ["checkbox 'Both' not-checked", "checkbox checked", "text text=Both"]),
            ("<input type=checkbox id=z style='display:none'><label for=z>One</label> <label for=z>Two</label>", ["checkbox 'One Two' not-checked", "text text=One Two"]),
            ("<div dir=rtl>\(mui("aria-label=Right"))</div><div style='zoom:1.5'>\(ant("aria-label=Big"))</div><div style='transform:scale(.6)'>\(ant("aria-label=Small"))</div>",
             ["checkbox 'Right' not-checked", "checkbox 'Big' not-checked", "checkbox 'Small' not-checked"]),
        ])
    }

    func testWhatHasNoDrawingOrNoClickStaysOut() async throws {
        let ant = Drawn.ant, over = Drawn.over, under = "<div style='width:40px;height:40px;background:#0a0'></div>"
        func on(_ inside: String) -> String { "<div style='position:relative;width:40px;height:40px'>\(under)\(inside)</div>" }
        let trap = "position:absolute;left:0;top:0;width:16px;height:16px;margin:0;opacity:0"
        try await alone([
            (on("<input type=checkbox aria-label=A style='\(over)'>"), ["checkbox 'A' not-checked"]),   // the pattern of the rows below
            ("<div style='position:relative'><p>A line of words that is much longer than the box</p><input type=checkbox aria-label=A style='\(trap)'></div>", ["text text=A line of words that is much longer than the box"]),
            ("<div style='position:relative;width:300px;height:90px;background:#eee'><input type=checkbox aria-label=A style='\(trap)'></div>", []),
            ("<input type=checkbox aria-label=A style='opacity:0'><input type=file aria-label=A style='opacity:0'><select aria-label=A style='opacity:0'><option>1</select>", []),
            (on("<input aria-label=A value=trap style='\(over)'>"), []),
            (on("<input type=checkbox aria-label=A style='\(over)pointer-events:none'>"), []),
            (on("<input type=checkbox aria-label=A style='\(over)visibility:hidden'>"), []),
            (on("<input type=checkbox aria-label=A style='\(over)display:none'>"), []),
            (on("<input type=checkbox aria-label=A style='\(over)clip-path:inset(50%)'>"), []),
            (on("<input type=checkbox aria-label=A aria-hidden=true style='\(over)'>"), []),
            (on("<input type=checkbox aria-label=A style='\(over)width:0;height:0'>"), []),
            // Under what takes the click.
            (on("<input type=checkbox aria-label=A style='\(over)'><div style='\(Drawn.full)'></div>"), []),
            (on("<input type=checkbox aria-label=A style='\(over)'>") + "<div role=dialog style='position:fixed;inset:0;background:#fff'>Cookies</div>", ["text text=Cookies"]),
            // Faded away as a whole.
            (on("<div style='\(over)'><input type=checkbox aria-label=A><input type=checkbox aria-label=B></div>"), []),
            (on("<div style='\(over)'><input type=checkbox aria-label=A style='width:30px;height:30px'>Pin</div>"), []),
            ("<div style='opacity:0'>\(ant("aria-label=A"))</div>", []),
            (on("<a href='#main' style='\(over)'>Skip</a>"), []),
        ])
        // Out of what a box that scrolls shows, and below the view: a shown control is listed there too.
        try await alone([
            ("<div style='height:50px;overflow:auto'><div style='height:200px'></div>\(ant("aria-label=Row"))</div><div style='height:300px;background:#eee'></div>", ["checkbox 'Row' not-checked"]),
            ("<div style='height:3000px'></div>\(ant("aria-label=Far"))\(on("<input type=checkbox aria-label=A style='\(over)pointer-events:none'>"))", ["checkbox 'Far' not-checked"]),
        ])
    }

    func testALabelWithNoBoxOfItsOwn() async throws {
        let box = "<input type=checkbox style='display:none'>", block = "<span style='position:absolute;width:40px;height:20px;background:#0a0'></span>"
        try await alone([
            ("<label style='display:contents'>\(box)<b>Wifi</b></label>", ["checkbox 'Wifi' not-checked", "text text=Wifi"]),
            ("<label style='display:contents'>\(box)Wifi</label>", ["checkbox 'Wifi' not-checked", "text text=Wifi"]),
            ("<div style='position:relative;height:30px'><label aria-label=Wifi>\(box)\(block)</label></div>", ["checkbox 'Wifi' not-checked"]),
            ("<label>\(box)<div>Wifi</div></label>", ["checkbox 'Wifi' not-checked", "text text=Wifi"]),
            ("<div style='width:60px'><label>\(box)Keep me signed in</label></div>", ["checkbox 'Keep me signed in' not-checked", "text text=Keep me signed in"]),
            // Nothing of it is drawn.
            ("<label aria-label=Wifi style='display:contents'>\(box)</label>", []),
            ("<label aria-label=Wifi style='display:contents'>\(box)<b style='opacity:0'>Wifi</b></label>", []),
            ("<div style='opacity:0'><label style='display:contents'>\(box)Wifi</label></div>", []),
        ])
    }

    func testAPartThatStandsForARealBoxIsNotListedBesideIt() async throws {
        let box = "<input type=checkbox checked style='display:none'>", off = "role=switch aria-checked=false"
        let track = "<span \(off) style='display:inline-block;width:40px;height:20px;background:#0a0'></span>"
        try await alone([
            ("<label \(off)>\(box)Wifi</label>", ["checkbox 'Wifi' checked", "text text=Wifi"]),
            ("<label>\(box)\(track)Wifi</label>", ["checkbox 'Wifi' checked", "text text=Wifi"]),
            ("<label>\(track)Wifi<input type=checkbox checked></label>", ["text text=Wifi", "checkbox 'Wifi' checked"]),
            ("<label>\(box)\(track.replacingOccurrences(of: "<span", with: "<span title=Wifi"))</label>", ["checkbox 'Wifi' checked"]),
            ("<div \(off) aria-label=Wifi style='position:relative;width:40px;height:20px;background:#0a0'><input type=checkbox checked style='\(Drawn.over)'></div>", ["checkbox 'Wifi' checked"]),
            // No real box, or one that is not listed.
            ("<label role=switch aria-checked=true>Wifi</label>", ["switch 'Wifi' checked"]),
            ("<label role=switch aria-checked=true><input type=checkbox aria-hidden=true style='display:none'>Wifi</label>", ["switch 'Wifi' checked"]),
            // Controls of their own.
            ("<input type=checkbox id=k style='display:none'><label for=k>A <button role=switch aria-checked=true>B</button></label>", ["checkbox 'A B' not-checked", "text text=A", "switch 'B' checked"]),
            ("<label>\(box)A <b \(off)>B</b> <b role=switch aria-checked=true>C</b></label>", ["checkbox 'A B C' checked", "text text=A", "switch 'B' not-checked", "switch 'C' checked"]),
            ("<div role=radio aria-checked=true>Plan <input type=checkbox aria-label=More></div>", ["radio 'Plan More' checked", "checkbox 'More' not-checked"]),
        ])
    }

    func testADrawnControlInAFrameAndInAShadowRoot() async throws {
        let site = WebTestSite()
        site.page("/inner", Self.html("<div style='height:40px'></div>" + Drawn.ant("checked aria-label=Framed")))
        let p = try await page("<iframe src=/inner style='position:absolute;left:100px;top:50px;width:300px;height:100px;border:0'></iframe><div id=h></div><script>h.attachShadow({mode:'open'}).innerHTML=`\(Drawn.mui("aria-label=Shadow"))`</script>", site: site)
        let s = try await taken(p)
        XCTAssertEqual(s.nodes.map(Self.line).sorted(), ["checkbox 'Framed' checked", "checkbox 'Shadow' not-checked"])
        for n in s.nodes {
            guard case .found(let rect, let point, .toggle) = await p.reader.locate(n.ref) else { XCTFail("\(n)"); continue }
            XCTAssertTrue(rect.contains(point), "\(n) \(rect) \(point)")
            XCTAssertEqual(rect.minX > 90, n.label == "Framed", "\(rect)")
        }
    }

    /// The numbers go to the log; a limit on them would only measure the machine.
    func testManyDrawnBoxesInATable() async throws {
        let p = try await page("<table id=t></table>")
        await run(p, "t.innerHTML=Array.from({length:500},(_,i)=>`<tr><td>\(Drawn.mui("aria-label='Row ${i}'"))</td><td>Name ${i}</td></tr>`).join('')")
        for _ in 0..<5 {
            let start = ContinuousClock.now, s = try await taken(p, max: 2000)
            print("#2956 cost: 500 drawn boxes \(ContinuousClock.now - start)")
            XCTAssertEqual(s.nodes.count, 1000)
            XCTAssertEqual(s.nodes.filter { $0.role == "checkbox" }.last?.label, "Row 499")
            XCTAssertFalse(s.truncated)
        }
        // Boxes over nothing cost the longest search.
        await run(p, "t.querySelectorAll('svg').forEach(e=>e.remove())")
        for _ in 0..<3 {
            let start = ContinuousClock.now, s = try await taken(p, max: 2000)
            print("#2956 cost: 500 boxes over nothing \(ContinuousClock.now - start)")
            XCTAssertEqual(s.nodes.count, 500)
            XCTAssertFalse(s.truncated)
        }
    }

    /// Holds with the script before #2956 too.
    func testALargePageOfOtherThingsReadsAsBefore() async throws {
        let part = "<h3>Part</h3><p>One <a href='/k'>two</a></p><label><input type=checkbox checked>Wifi</label><label><input type=radio style='display:none'>Pin</label>"
            + "<div style='opacity:0'>gone<button>b</button></div><select aria-label=Size><option>S</select><input type=file aria-label=Up><div role=switch aria-checked=true>On</div><button>Go</button>"
        let lines = ["heading 'Part'", "text text=One", "link 'two' link=SITE/k", "checkbox 'Wifi' checked", "text text=Wifi", "radio 'Pin' not-checked", "text text=Pin",
                     "combobox 'Size' value=S", "file 'Up' value=", "switch 'On' checked", "button 'Go'"]
        let p = try await page(String(repeating: "<div>\(part)</div>", count: 150)), s = try await taken(p, max: 2000)
        let got = s.nodes.map { Self.line($0).replacingOccurrences(of: p.server.url(""), with: "SITE") }
        XCTAssertTrue(got == Array(repeating: lines, count: 150).flatMap { $0 }, "\(got.prefix(24))")
        XCTAssertFalse(s.truncated)
    }

    /// Hidden boxes cost next to nothing, and do not use up the bound on the work.
    func testAPageWithManyHiddenBoxes() async throws {
        let p = try await page("<div id=d style='display:none'></div><input type=checkbox id=c style='opacity:0'><label for=c>Last</label>")
        await run(p, "d.innerHTML='<label><input type=checkbox>x</label>'.repeat(10000)+'<i></i>'.repeat(90000)")
        let s = try await taken(p)
        XCTAssertEqual(s.nodes.map(Self.line), ["checkbox 'Last' not-checked", "text text=Last"])
        XCTAssertFalse(s.truncated)
    }

    func testWhatIsDrawnAsDotsIsNotRead() async throws {
        let dots = "style='-webkit-text-security:disc'"
        try await check([
            ("<input aria-label=Pin value=hunter2 \(dots)>", ["textbox 'Pin' filled"]),
            ("<div \(dots)><textarea aria-label=Pin style='-webkit-text-security:inherit'>hunter2</textarea></div>", ["textbox 'Pin' filled"]),
            ("<div contenteditable aria-label=Pin \(dots)>hunter2</div>", ["textbox 'Pin' filled"]),
            ("<div contenteditable aria-label=Pin style='-webkit-text-security:disc;height:20px'></div>", ["textbox 'Pin' not-filled"]),
            ("<div contenteditable aria-label=Pin>a <b \(dots)>hunter2</b></div>", ["textbox 'Pin' filled"]),
            ("<div role=textbox aria-label=Pin aria-valuetext=hunter2 \(dots)>hunter2</div>", ["textbox 'Pin'"]),
            ("<p \(dots)>hunter2</p><p>a<b \(dots)>hunter2</b></p>", ["text text=a"]),
            ("<button>Show <b \(dots)>hunter2</b></button>", ["button 'Show'"]),
            ("<input type=button title=Tip value=hunter2 \(dots)>", ["button 'Tip'"]),
            ("<label for=k>Key <b \(dots)>hunter2</b></label><input id=k>", ["text text=Key", "textbox 'Key' value="]),
        ])
    }

    /// The text of an editor is in the page's own nodes: not by a name that points into it, and not when it has no box.
    func testACodeInAnEditorIsNotRead() async throws {
        let code = "contenteditable autocomplete=one-time-code"
        try await check([
            ("<button aria-labelledby=k1>x</button><div \(code)><b id=k1>qzxwvk</b></div>", ["button 'x'", "textbox filled"]),
            ("<input aria-labelledby='k2 k3'><i id=k3>Name</i><div \(code) aria-label=Code><p><b id=k2>qzxwvk</b></p></div>", ["textbox 'Name' value=", "text text=Name", "textbox 'Code' filled"]),
            ("<label for=f1>Code <span \(code)>qzxwvk</span></label><input id=f1>", ["text text=Code", "textbox filled", "textbox 'Code' value="]),
            ("<div \(code)><label for=f2>qzxwvk</label></div><input id=f2>", ["textbox filled", "textbox value="]),
            ("<label>Code <span \(code)>qzxwvk</span><input></label>", ["text text=Code", "textbox filled", "textbox 'Code' value="]),
            ("<button title=Tip>Go <span \(code)>qzxwvk</span></button>", ["button 'Go'", "textbox filled"]),
            ("x <span \(code) style='display:contents'>qzxwvk</span> y", ["text text=x y"]),
            ("x <div \(code) style='height:0'>qzxwvk</div> y", ["text text=x", "text text=y"]),
            ("<div \(code) role=searchbox style='height:0'>qzxwvk</div>", []),
            ("<div \(code) style='height:0'><h2>qzxwvk</h2><button>qzxwvk</button><div contenteditable=false><p contenteditable>qzxwvk</p></div></div>", []),
            ("<div \(code)><h2>qzxwvk</h2><a href='/x'>qzxwvk</a></div>", ["textbox filled"]),
            ("<div \(code)>qz<div contenteditable=false><p contenteditable>xwvk</p></div></div>", ["textbox filled"]),
            ("<div contenteditable><h2>a note</h2></div>", ["textbox value=a note", "heading 'a note'"]),
        ], secret: "xwvk")
        // Nor as the name of what covers something.
        let box = "position:absolute;left:0;top:0;width:200px;height:50px"
        let p = try await page("<button style='\(box)'>Under</button><div \(code) style='\(box);background:#fff'><h2 style='margin:0;height:50px'>qzxwvk</h2></div>")
        let place = await p.reader.locate(try ref(try await taken(p), "Under"))
        guard case .covered = place else { return XCTFail("\(place)") }
        XCTAssertFalse("\(place)".contains("xwvk"), "\(place)")
    }

    /// The second field is text at the snapshot, and a password only while locate meets it.
    func testAPasswordFieldThatBecomesTextStaysSecret() async throws {
        let p = try await page("<input id=a type=password aria-label=A value=hunter2><input id=b aria-label=B value=hunter2><input aria-label=C value=plain>")
        let first = try await taken(p)
        XCTAssertEqual(first.nodes.map(Self.line), ["password 'A' filled", "textbox 'B' value=hunter2", "textbox 'C' value=plain"])
        await run(p, "a.type='text';b.type='password'")
        _ = await p.reader.locate(try ref(first, "B"))
        await run(p, "b.type='text'")
        let later = try await taken(p)
        XCTAssertEqual(later.nodes.map(Self.line), ["textbox 'A' filled", "textbox 'B' filled", "textbox 'C' value=plain"])
    }

    /// Tags named after what every object has.
    func testTagsNamedLikePropertiesOfAnObject() async throws {
        func made(_ name: String) -> String {
            "<script>{const e=document.createElementNS('http://www.w3.org/1999/xhtml','\(name)');e.textContent='words';document.currentScript.before(e)}</script>"
        }
        try await check([
            ("<constructor style='display:block'>words <button>In</button></constructor>", ["text text=words", "button 'In'"]),
            (made("toString"), ["text text=words"]), (made("valueOf"), ["text text=words"]), (made("__proto__"), ["text text=words"]),
            ("<button>a <constructor>b</constructor></button>", ["button 'a b'"]),
            ("<constructor tabindex=0>words</constructor>", ["clickable 'words'"]),
        ])
        let p = try await page("""
        <button style='position:absolute;left:0;top:0;width:100px;height:40px'>B</button>
        <constructor id=c tabindex=0 style='position:absolute;left:0;top:0;width:200px;height:200px'>Over</constructor>
        """)
        await run(p, "c.focus()")
        let s = try await taken(p)
        XCTAssertEqual(s.nodes.map(Self.line), ["button 'B'", "clickable 'Over' focused"])
        let place = await p.reader.locate(try ref(s, "B"))
        XCTAssertEqual(place, .covered(role: "clickable", label: "Over"))
    }

    func testAddressTitleOrderDepthAndRefs() async throws {
        let p = try await page("<!doctype html><meta charset=utf-8><title> My\u{202E} page </title><body><h1>Top <button>In</button></h1><p>end")
        await run(p, "history.replaceState(0,'','/page/sub?token=1#frag')")
        let s = try await taken(p)
        XCTAssertEqual(s.address, p.server.url("/page/sub"))
        XCTAssertEqual(s.title, "My page")
        XCTAssertEqual(s.nodes.map(\.ref), (1...3).map { "s\(s.snapshot):e\($0)" })
        XCTAssertEqual(s.nodes.map(\.depth), [0, 1, 0])
        XCTAssertFalse(s.truncated)
    }

    func testShadowRootsAndFrames() async throws {
        let site = WebTestSite(), other = try server(site)
        site.page("/inner", Self.html("<button>Inner</button>"))
        let p = try await page("""
        <div id=h><b>slotted</b></div><script>h.attachShadow({mode:'open'}).innerHTML='<button>Shadow</button><slot></slot>'</script>
        <iframe src=/inner></iframe><iframe title=Far src='\(other.url("/inner"))'></iframe>
        """, site: site)
        let lines = try await taken(p).nodes.map(Self.line)
        XCTAssertEqual(lines, ["button 'Shadow'", "text text=slotted", "button 'Inner'", "frame 'Far' text=frame not read"])
    }

    func testTheSizeLimits() async throws {
        let p = try await page("<p>\(String(repeating: "x", count: 900))</p><div id=d></div>")
        let one = try await taken(p, max: 0)
        XCTAssertEqual(one.nodes.first?.text?.count, 500)
        XCTAssertFalse(one.truncated)
        await run(p, "d.innerHTML=('<p>'+'\u{00e9}/'.repeat(240)+'</p>').repeat(3000)")
        let few = try await taken(p, max: 10)
        XCTAssertEqual(few.nodes.count, 10)
        XCTAssertTrue(few.truncated)
        let many = try await taken(p, max: 100_000)
        XCTAssertTrue(many.truncated)
        XCTAssertGreaterThan(many.nodes.count, 100)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(many).count, WebReader.byteLimit)
        await run(p, "d.innerHTML='<p>y</p>'.repeat(3000)")
        let most = try await taken(p, max: 100_000)
        XCTAssertEqual(most.nodes.count, 2000)
    }

    func testAHugeAndAVeryDeepPage() async throws {
        let p = try await page("<div id=d></div>")
        // Nothing to list in them, so only the bound on the work can end it.
        await run(p, "d.innerHTML='<i></i>'.repeat(100000)")
        _ = await js(p.view, "document.body.offsetHeight")
        let clock = ContinuousClock(), start = clock.now
        let huge = try await taken(p)
        XCTAssertLessThan(clock.now - start, .seconds(3))
        XCTAssertTrue(huge.truncated)
        await run(p, "d.innerHTML='';let e=d;for(let i=0;i<3000;i++){if(i===400)e.append('middle ');const n=document.createElement('span');e.appendChild(n);e=n}e.textContent='bottom';window.last=e")
        let deep = try await taken(p)
        // WebKit draws only so many levels, so the page itself says whether the last one is there to be read.
        let drawn = await js(p.view, "last.getBoundingClientRect().width>0")
        XCTAssertEqual(deep.nodes.map(\.text), [drawn == "true" ? "middle bottom" : "middle"])
        XCTAssertFalse(deep.truncated, "it went all the way down")
        let place = await p.reader.locate(try XCTUnwrap(deep.nodes.first?.ref))
        guard case .found = place else { return XCTFail("\(place)") }
    }

    /// The page breaks its own built-ins and names its elements after the properties a reader would use.
    func testAHostilePageChangesNothing() async throws {
        let p = try await page("""
        <form id=f><input name=firstChild aria-label=A><input name=nodeType aria-label=B><input name=localName aria-label=C>
        <input name=getAttribute aria-label=D><input name=getBoundingClientRect aria-label=E><input name=parentNode aria-label=F></form>
        <img name=body alt=G width=9 height=9><img name=activeElement alt=H width=9 height=9><img name=title alt=I width=9 height=9>
        <img name=documentElement alt=J width=9 height=9><button>K</button>
        <script>
        document.querySelector('button').before(document.createElementNS('http://www.w3.org/2000/svg','input'));
        const bad=()=>{throw new Error('page')};
        for(const k of ['push','map','filter','find','some','includes','join','slice','at','pop','every']) Array.prototype[k]=bad;
        Array.prototype[Symbol.iterator]=bad; JSON.stringify=()=>'{}'; Reflect.apply=bad; Object.getOwnPropertyDescriptor=bad;
        Object.defineProperty(Object.prototype,'role',{get:()=>'faked',set(){}}); String.prototype.replace=()=>'faked';
        Element.prototype.getBoundingClientRect=()=>({x:0,y:0,width:0,height:0}); document.querySelectorAll=bad; Document.prototype.elementFromPoint=()=>null;
        window.getComputedStyle=bad; Map.prototype.get=bad; performance.now=()=>1e9;
        </script>
        """)
        let s = try await taken(p)
        XCTAssertEqual(s.nodes.compactMap(\.label), ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K"])
        XCTAssertEqual(s.nodes.last?.role, "button")
        XCTAssertEqual(s.title, "page")
        for name in ["A", "K"] {
            let place = await p.reader.locate(try ref(s, name))
            guard case .found = place else { XCTFail("\(name): \(place)"); continue }
        }
    }

    func testThePageSeesNothing() async throws {
        let p = try await page("<input aria-label=In value=x><button>Go</button>")
        await run(p, """
        window.seen=[];window.before=Reflect.ownKeys(window).length;window.symbols=Object.getOwnPropertySymbols(window).length;
        new MutationObserver(m=>seen.push('change')).observe(document,{subtree:true,childList:true,attributes:true,characterData:true});
        for(const k of ['focus','blur','scroll','selectionchange','input','click']) document.addEventListener(k,()=>seen.push(k),true);
        window.html=document.documentElement.outerHTML
        """)
        let s = try await taken(p)
        _ = await p.reader.locate(try ref(s, "Go"))
        _ = await p.reader.isFocused(try ref(s, "In"))
        let after = await js(p.view, """
        [seen.length, Reflect.ownKeys(window).length-before, Object.getOwnPropertySymbols(window).length-symbols,
         typeof window[Symbol.for('snapshots')], html===document.documentElement.outerHTML, document.activeElement===document.body].join()
        """)
        // `before`, `symbols` and `html` are globals the row itself adds after it counted.
        XCTAssertEqual(after, "0,3,0,undefined,true,true")
    }
}

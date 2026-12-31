import AppKit
import Darwin
import ProsperBlockCore
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class ShotHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

/// Never ordered in; `seen`: it says that it is on screen.
@MainActor private final class ShotWindow: NSWindow {
    var seen = false
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var isVisible: Bool { seen }
    override var occlusionState: NSWindow.OcclusionState { seen ? .visible : [] }
}

@MainActor private final class ShotRig {
    let blocks: WebBlocks, host = ShotHost(), commands: WebBlockCommands, registry: ControlRegistry, site: WebTestSite, server: WebTestServer, root: URL
    let window = ShotWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    var id = "w-none", shots = 0
    /// Runs right before WebKit draws the picture of a try, after the first look at the places.
    var during: (@MainActor (Int) async -> Void)?

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer, root: URL) {
        (self.blocks, self.site, self.server, self.root) = (blocks, site, server, root)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
        commands.pictures.root = root
        commands.shoots = { [weak self] view, end in
            guard let self else { return .failure(.stale) }
            shots += 1
            await during?(shots)
            return await WebRawPicture.taken(of: view, until: end)
        }
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    func reader() throws -> WebReader { try XCTUnwrap(commands.owners[id]).reader(of: view()) }
    var folder: URL { root.appendingPathComponent(WebPictures.folder) }
    /// The pictures on disk.
    var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".png") }.sorted() }

    /// No event monitor is installed and the mouse is not read.
    func show() throws {
        let view = try view(), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
    }

    func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args.merging(["block": id]) { a, _ in a }, "from": "api"] as [String: Any]))
    }

    /// A button of the person that the page itself never gets.
    func takes() throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: try view().convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        try view().input.noted(event)
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    func number(_ key: String) -> Double? { if case .number(let n)? = self[key] { n } else { nil } }
    func text(_ key: String) -> String? { if case .string(let s)? = self[key] { s } else { nil } }
}

/// The dots of a picture.
private struct Dots {
    enum Colour { case magenta, green, cyan, cover }
    let width: Int, height: Int
    private let bytes: [UInt8]

    init(_ image: CGImage) throws {
        (width, height) = (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let isDrawn = bytes.withUnsafeMutableBytes { room in
            let context = CGContext(data: room.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return context != nil
        }
        XCTAssertTrue(isDrawn)
        self.bytes = bytes
    }

    init(path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(data.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]), "a PNG")
        try self.init(XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage))
    }

    /// Also a colour that is only near it, as on an edge or in another colour space.
    func count(_ colour: Colour) -> Int {
        var n = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let (r, g, b) = (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
            let isIt = switch colour {
            case .magenta: r - g > 60 && b - g > 60
            case .green: g - r > 100 && g - b > 100
            case .cyan: g - r > 100 && b - r > 100
            case .cover: abs(r - 153) < 4 && abs(g - 153) < 4 && abs(b - 153) < 4
            }
            if isIt { n += 1 }
        }
        return n
    }

    private func at(_ x: Int, _ y: Int) -> (Int, Int, Int) { let i = (y * width + x) * 4; return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2])) }
    /// All dots of the picture that are in `r`, also in part.
    private func inside(_ r: CGRect) -> [(Int, Int)] {
        let r = r.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !r.isEmpty else { return [] }
        return (Int(r.minY)..<Int(r.maxY)).flatMap { y in (Int(r.minX)..<Int(r.maxX)).map { ($0, y) } }
    }

    /// The dots in `r` that clearly differ from its first one, which is ground.
    func inks(in r: CGRect) -> [(Int, Int)] {
        let all = inside(r)
        guard let first = all.first else { return [] }
        let g = at(first.0, first.1)
        return all.filter { let d = at($0.0, $0.1); return abs(d.0 - g.0) + abs(d.1 - g.1) + abs(d.2 - g.2) > 60 }
    }
    func differs(from other: Dots, at dot: (Int, Int)) -> Bool { at(dot.0, dot.1) != other.at(dot.0, dot.1) }
    func differences(from other: Dots, in r: CGRect) -> Int { inside(r).filter { differs(from: other, at: $0) }.count }

    private static func isIt(_ d: (Int, Int, Int), _ colour: Solid) -> Bool {
        switch colour {
        case .black: d.0 < 8 && d.1 < 8 && d.2 < 8
        case .yellow: d.0 > 250 && abs(d.1 - 242) < 4 && abs(d.2 - 128) < 4
        }
    }
    enum Solid { case black, yellow }
    func count(_ colour: Solid, in r: CGRect) -> Int { inside(r).filter { Self.isIt(at($0.0, $0.1), colour) }.count }
    /// Around all dots of this colour in `r`.
    func box(_ colour: Solid, in r: CGRect) -> CGRect? {
        let all = inside(r).filter { Self.isIt(at($0.0, $0.1), colour) }
        guard let x = all.map(\.0).min(), let y = all.map(\.1).min(), let right = all.map(\.0).max(), let low = all.map(\.1).max() else { return nil }
        return CGRect(x: x, y: y, width: right - x + 1, height: low - y + 1)
    }

    /// Where in `r` the part `box` of another picture is, dot for dot.
    func places(of other: Dots, _ box: CGRect, in r: CGRect) -> [CGRect] {
        let wanted = other.inside(box).map { other.at($0.0, $0.1) }, w = Int(box.width), h = Int(box.height)
        return inside(r).compactMap { x, y in
            guard x + w <= width, y + h <= height, let first = wanted.first, at(x, y) == first else { return nil }
            for (i, dot) in wanted.enumerated() where at(x + i % w, y + i / w) != dot { return nil }
            return CGRect(x: x, y: y, width: w, height: h)
        }
    }
}

/// #2957: web.screenshot. A secret's own ground is magenta in every page here, so a magenta dot in a picture is a leak.
@MainActor final class WebScreenshotTests: WebBlockTestCase {
    private static let secret = "background:#f0f;color:#f0f;border:0;padding:0;margin:0;outline:0;width:200px;height:40px;-webkit-appearance:none;appearance:none"
    private static let log = """
    <script>
    var LOG=[];
    new MutationObserver(all=>all.forEach(m=>LOG.push('changed '+m.type))).observe(document,{subtree:true,childList:true,attributes:true,characterData:true});
    for(const t of ['focus','blur','focusin','focusout','scroll','wheel','mouseover','mousemove','mousedown','mouseup','click','pointerover','pointermove','pointerdown','keydown','keyup','input','resize','visibilitychange'])
      window.addEventListener(t,()=>LOG.push(t),true);
    document.addEventListener('selectionchange',()=>LOG.push('selection'),true);
    </script>
    """

    private static func html(_ body: String) -> String {
        "<!doctype html><meta charset=utf-8><title>page</title><style>body{margin:0;font:16px Helvetica}</style><body>\(body)"
    }

    /// `inWindow` false: the view is in no window at all.
    private func opened(_ body: String, inner: String = "", inWindow: Bool = true, line: UInt = #line) async throws -> ShotRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        let r = ShotRig(blocks: blocks(proxy.proxy), site: site, server: local, root: tempDir("shot"))
        site.page("/page", Self.html(body))
        site.page("/inner", Self.html(inner))
        site.page("/two", Self.html("<button style='width:100px;height:30px'>Second</button>"))
        addTeardownBlock { @MainActor in
            r.during = nil
            r.window.seen = false
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": local.url("/page?token=1#x")], "from": "api"] as [String: Any]))
        guard reply["state"] == .string("loaded"), let id = reply.text("block") else { XCTFail("\(reply)", line: line); return r }
        r.id = id
        if inWindow { try r.show() }
        return r
    }

    private func dots(_ reply: ControlReply, line: UInt = #line) throws -> Dots {
        try Dots(path: XCTUnwrap(reply.text("path"), "\(reply)", line: line))
    }

    /// The picture WebKit gives before anything is covered: without the secret in it a row would prove nothing.
    private func bare(_ r: ShotRig) async throws -> Dots {
        try Dots(await WebRawPicture.taken(of: try r.view(), until: .now + .seconds(5)).get().image)
    }

    /// Whether WebKit itself puts a canvas into its picture here. Where it does not, ours cannot have one either.
    private func plainPictureHasCanvas(_ body: String) async throws -> Bool {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let plain = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        plain.loadHTMLString(Self.html(body), baseURL: nil)
        let isThere = await until { plain.title == "page" && !plain.isLoading }
        XCTAssertTrue(isThere)
        // An error here says something of this machine and nothing of ours. XCTest can show another in its place, so it is printed.
        let image: NSImage
        do { image = try await plain.takeSnapshot(configuration: nil) } catch {
            print("web.screenshot a plain web view gives no picture: \(error as NSError)")
            return false
        }
        let d = try Dots(XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        XCTAssertGreaterThan(d.count(.cyan), 0, "the picture has the page")
        if d.count(.green) > 0 { return true }
        // Missing in WebKit's picture, or never drawn on this machine?
        do {
            let own = try await plain.evaluateJavaScript("[...c.getContext('2d').getImageData(10,10,1,1).data].join()")
            print("web.screenshot a dot of the canvas itself: \(own ?? "nothing")")
        } catch { print("web.screenshot the canvas itself cannot be read: \(error as NSError)") }
        return false
    }

    // MARK: the picture

    func testAPictureOfABlockNobodySeesAndOfOneOnScreenWithACanvasInIt() async throws {
        let body = "<div style='width:200px;height:100px;background:#0ff'></div><canvas id=c width=200 height=100></canvas><script>{const x=c.getContext('2d');x.fillStyle='#0f0';x.fillRect(0,0,200,100)}</script>"
        let hasCanvas = try await plainPictureHasCanvas(body)
        print("web.screenshot canvas in the picture of a plain web view: \(hasCanvas)")
        for (name, inWindow, seen) in [("in no window", false, false), ("in a window nobody sees", true, false), ("on screen", true, true)] {
            let r = try await opened(body, inWindow: inWindow)
            r.window.seen = seen
            let began = ContinuousClock.now, reply = try await r.send("web.screenshot"), time = ContinuousClock.now - began
            print("web.screenshot \(name): \(time), \(reply)")
            let d = try dots(reply), size = try r.view().bounds.size, scale = try XCTUnwrap(reply.number("scale"))
            XCTAssertEqual(reply.number("width"), Double(d.width), name)
            XCTAssertEqual(reply.number("height"), Double(d.height), name)
            XCTAssertEqual(Double(d.width) / Double(size.width), scale, accuracy: 0.01, name)
            XCTAssertLessThanOrEqual(max(d.width, d.height), 1568, name)
            XCTAssertEqual(Double(d.count(.cyan)), 200 * 100 * scale * scale, accuracy: 700 * scale * scale, name)
            if hasCanvas { XCTAssertEqual(Double(d.count(.green)), 200 * 100 * scale * scale, accuracy: 700 * scale * scale, name) }
            XCTAssertEqual(reply["covered"], .number(0), name)
            XCTAssertEqual(reply["address"], .string(r.server.url("/page")), "\(name): no query and no fragment")
        }
    }

    func testAPictureIsMadeSmallerAndNeverLarger() throws {
        func plain(_ width: Int, _ height: Int) throws -> WebRawPicture {
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return WebRawPicture(image: try XCTUnwrap(context.makeImage()))
        }
        let small = try XCTUnwrap(WebShot(plain(300, 200), of: CGSize(width: 300, height: 200), covers: [], marks: []))
        XCTAssertEqual([small.width, small.height], [300, 200])
        XCTAssertEqual(small.scale, 1)
        let view = CGSize(width: 2000, height: 1000), large = try XCTUnwrap(WebShot(plain(4000, 2000), of: view, covers: [CGRect(origin: .zero, size: view)], marks: []))
        XCTAssertEqual([large.width, large.height], [1568, 784])
        XCTAssertEqual(large.scale, 0.784, accuracy: 0.001)
        let d = try Dots(XCTUnwrap(NSBitmapImageRep(data: large.png)?.cgImage))
        XCTAssertEqual(d.count(.magenta), 0, "a cover holds at another scale")
    }

    // MARK: what is covered

    func testEveryFieldASnapshotMasksAndEveryPartItCannotReadIsCovered() async throws {
        let s = Self.secret, dots = "-webkit-text-security:disc"
        let rows: [(name: String, body: String, inner: String, covered: Int)] = [
            ("password", "<input type=password value=abc style='\(s)'>", "", 1),
            ("one-time code", "<input autocomplete=one-time-code value=1234 style='\(s)'>", "", 1),
            ("card number, and one the page hides from screen readers", "<input autocomplete=cc-number value=4111 style='\(s)'><div aria-hidden=true><input autocomplete='section-a cc-csc' value=123 style='\(s)'></div>", "", 2),
            ("card month in a list", "<select autocomplete=cc-exp-month style='\(s)'><option value=5>May</select>", "", 1),
            ("a field drawn as dots", "<textarea style='\(s);\(dots)'>abc</textarea>", "", 1),
            ("an editor with a code whose text is longer than its box", "<div contenteditable autocomplete=one-time-code style='\(s);width:60px;height:20px'><span style='background:#f0f'>one two three four five six seven eight</span></div>", "", 1),
            ("text drawn as dots", "<p style='margin:0;\(dots)'><span style='background:#f0f;color:#f0f;font-size:30px'>secret</span></p>", "", 1),
            ("open shadow root", "<div id=h></div><script>h.attachShadow({mode:'open'}).innerHTML=`<input type=password value=abc style='\(s)'>`</script>", "", 1),
            ("same-origin frame", "<iframe src=/inner style='margin:30px;border:7px solid #000;padding:5px;width:400px;height:200px'></iframe>", "<div style='height:50px'></div><input type=password value=abc style='\(s)'>", 1),
            ("same-origin frame that is turned", "<iframe src=/inner style='margin:100px;border:0;width:300px;height:200px;transform:rotate(20deg)'></iframe>", "<input type=password value=abc style='\(s)'>", 1),
            ("frame that cannot be read", "<iframe sandbox src=/inner style='border:0;width:300px;height:100px'></iframe>", "<div style='background:#f0f;height:300px'></div>", 1),
            ("one half scrolled out", "<div style='height:3000px'><input type=password value=abc style='\(s)'></div><script>scrollTo(0,20)</script>", "", 1),
            ("turned", "<input type=password value=abc style='\(s);position:absolute;left:200px;top:200px;transform:rotate(35deg) scale(1.5)'>", "", 1),
            ("zoomed", "<div style='zoom:1.7;padding:30px'><input type=password value=abc style='\(s)'></div>", "", 1),
        ]
        for row in rows {
            let r = try await opened(row.body, inner: row.inner)
            let before = try await bare(r).count(.magenta)
            XCTAssertGreaterThan(before, 100, "\(row.name): the page shows it")
            let reply = try await r.send("web.screenshot", ["marks": false]), d = try self.dots(reply)
            XCTAssertEqual(d.count(.magenta), 0, row.name)
            XCTAssertGreaterThan(d.count(.cover), 100, row.name)
            XCTAssertEqual(reply["covered"], .number(Double(row.covered)), row.name)
        }
    }

    func testAPasswordThePageShowsAsTextIsCovered() async throws {
        let r = try await opened("<input id=i type=password value=abc style='\(Self.secret)'>")
        _ = try await r.send("web.snapshot")
        _ = await js(try r.view(), "i.type='text'")
        let reply = try await r.send("web.screenshot"), d = try dots(reply)
        XCTAssertEqual(d.count(.magenta), 0)
        XCTAssertEqual(reply["covered"], .number(1))
    }

    func testAClosedRootIsCoveredWhereItCannotBeSeen() async throws {
        let field = "<input type=password value=abc style='\(Self.secret)'>"
        for (name, style) in [("in its element", "display:block"), ("the element has no box", "display:contents"), ("drawn somewhere else", "display:block;width:0;height:0")] {
            let inner = name == "drawn somewhere else" ? "<div style='position:fixed;left:300px;top:200px'>\(field)</div>" : field
            let r = try await opened("<my-card id=h style='\(style)'></my-card><script>customElements.define('my-card',class extends HTMLElement{});h.attachShadow({mode:'closed'}).innerHTML=`\(inner)`</script>")
            for sees in [true, false] {
                try r.reader().world = WebWorld("prosper-web-reader", closedRoots: sees)
                let reply = try await r.send("web.screenshot", ["marks": false]), d = try dots(reply)
                XCTAssertEqual(d.count(.magenta), 0, "\(name), closed roots seen \(sees)")
                XCTAssertEqual(reply["covered"], .number(1), "\(name), closed roots seen \(sees)")
            }
        }
    }

    func testAnElementThePageNeverRegisteredStaysReadable() async throws {
        let cyan = "<div style='background:#0ff;width:200px;height:100px'></div>"
        let r = try await opened("<app-root style='display:block;height:300px'>\(cyan)</app-root><my-card style='display:block;height:100px'><b>card</b></my-card><script>customElements.define('my-card',class extends HTMLElement{})</script>")
        for sees in [true, false] {
            let world = WebWorld("prosper-web-reader", closedRoots: sees), view = try r.view()
            try r.reader().world = world
            let told = try await view.callAsyncJavaScript("return ['app-root','my-card','div'].map(n=>Element.prototype.matches.call(document.querySelector(n),':defined')).join()", arguments: [:], in: nil, contentWorld: world.world) as? String
            XCTAssertEqual(told, "false,true,true", "our own world is told what the page registered, closed roots seen \(sees)")
            let reply = try await r.send("web.screenshot", ["marks": false]), d = try dots(reply), scale = try XCTUnwrap(reply.number("scale"))
            XCTAssertGreaterThan(Double(d.count(.cyan)), 19_000 * scale * scale, "closed roots seen \(sees)")
            XCTAssertEqual(reply["covered"], .number(sees ? 0 : 1), "only the registered one, closed roots seen \(sees)")
        }
        // Registered later, it can have a closed root like any other.
        _ = await js(try r.view(), "customElements.define('app-root',class extends HTMLElement{})")
        let reply = try await r.send("web.screenshot", ["marks": false]), d = try dots(reply)
        XCTAssertEqual(d.count(.cyan), 0)
        XCTAssertEqual(reply["covered"], .number(2))
    }

    func testWhatIsNoSecretStaysInThePicture() async throws {
        let cyan = "background:#0ff;border:0;width:200px;height:40px;-webkit-appearance:none"
        let r = try await opened("<input type=password style='\(cyan)'><input value=Ada style='\(cyan)'><iframe src=/inner style='border:0;width:200px;height:40px'></iframe>", inner: "<div style='background:#0ff;height:100px'></div>")
        let reply = try await r.send("web.screenshot", ["marks": false]), d = try dots(reply), scale = try XCTUnwrap(reply.number("scale"))
        XCTAssertEqual(reply["covered"], .number(0))
        XCTAssertEqual(d.count(.cover), 0)
        XCTAssertGreaterThan(Double(d.count(.cyan)), 22_000 * scale * scale)
    }

    func testAFieldThatMovesWhileThePictureIsTakenIsNeverInOne() async throws {
        let body = "<input id=i type=password value=abc style='\(Self.secret);position:absolute;left:0;top:0'>"
        let changes = [("moves", "i.style.left='300px'"), ("comes", "document.body.insertAdjacentHTML('beforeend',`<input type=password value=x style='\(Self.secret);position:absolute;left:0;top:200px'>`)"),
                       ("grows", "i.style.height='300px'")]
        for (name, change) in changes {
            let r = try await opened(body), view = try r.view()
            r.during = { n in if n == 1 { _ = await self.js(view, "void(\(change))") } }
            let d = try dots(try await r.send("web.screenshot"))
            XCTAssertEqual(r.shots, 2, name)
            XCTAssertEqual(d.count(.magenta), 0, name)
        }
        let r = try await opened(body), view = try r.view()
        r.during = { n in _ = await self.js(view, "i.style.left='\(n * 50)px'") }
        let reply = try await r.send("web.screenshot")
        XCTAssertEqual(reply.code, "unresponsive", "\(reply)")
        XCTAssertEqual(r.shots, 3)
        XCTAssertEqual(r.files, [], "no picture is left")
    }

    // MARK: the numbers

    private static let controls = """
    <h1>Shop</h1><button onclick="LOG.push('A')" style='width:120px;height:30px'>A</button><p>Words</p>
    <label><input type=checkbox style='position:absolute;opacity:0' onchange="LOG.push('box')"><span style='display:inline-block;width:80px;height:20px;background:#ccc'>Box</span></label>
    <button onclick="LOG.push('B')" style='position:absolute;left:300px;top:200px;width:120px;height:30px'>B</button>
    <div style='height:3000px'></div><button>Below</button>
    """

    func testANumberIsTheRefThatAClickTakesAndThePageNoticesNothing() async throws {
        let r = try await opened(Self.controls + Self.log), view = try r.view()
        let seen = try await r.send("web.snapshot"), number = try XCTUnwrap(seen.number("snapshot"))
        _ = await js(view, "LOG=[]")
        let reply = try await r.send("web.screenshot")
        XCTAssertEqual(reply["snapshot"], .string("s\(Int(number))"))
        XCTAssertEqual(reply["marked"], .number(3), "the one below is out of view, and headings and text have no number")
        await settle()
        let log = await js(view, "LOG.join(' ')+scrollY")
        XCTAssertEqual(log, "0")
        let places = try await r.reader().places(marks: Int(number)).get()
        XCTAssertEqual(places.marks.count, 3)
        for (what, x, y) in [("A", 60.0, 0.0), ("B", 360.0, 215.0)] {
            let mark = try XCTUnwrap(places.marks.first { $0.rect.width == 120 && $0.rect.minX <= x && $0.rect.maxX >= x && (y == 0 ? $0.rect.minY < 150 : $0.rect.contains(CGPoint(x: x, y: y))) }, what)
            _ = await js(view, "LOG=[]")
            let clicked = try await r.send("web.click", ["ref": "s\(Int(number)):e\(mark.number)"])
            XCTAssertEqual(clicked["done"], .bool(true), "\(clicked)")
            let log = await js(view, "LOG.filter(e=>e.length==1).join(' ')")
            XCTAssertEqual(log, what)
        }
    }

    func testItTakesASnapshotOfItsOwnOnlyWhenThereIsNoneOfThisPage() async throws {
        let r = try await opened(Self.controls + Self.log)
        let none = try await r.send("web.screenshot", ["marks": false])
        XCTAssertTrue(none["snapshot"] == nil, "\(none)")
        XCTAssertEqual(none["marked"], .number(0))
        let first = try await r.send("web.screenshot"), name = try XCTUnwrap(first.text("snapshot"))
        let second = try await r.send("web.screenshot")
        XCTAssertEqual(second["snapshot"], .string(name))
        let opened = try await r.send("web.open", ["url": r.server.url("/two")])
        XCTAssertEqual(opened["state"], .string("loaded"))
        let other = try await r.send("web.screenshot"), new = try XCTUnwrap(other.text("snapshot"))
        XCTAssertNotEqual(new, name)
        XCTAssertEqual(other["marked"], .number(1))
        let places = try await r.reader().places(marks: Int(new.dropFirst())).get(), mark = try XCTUnwrap(places.marks.first)
        let clicked = try await r.send("web.click", ["ref": "\(new):e\(mark.number)"])
        XCTAssertEqual(clicked["done"], .bool(true), "\(clicked)")
    }

    /// The same page without marks and with them, and the marks in dots of the picture.
    private func pair(_ body: String, line: UInt = #line) async throws -> (r: ShotRig, bare: Dots, marked: Dots, marks: [WebPlaces.Mark], scale: CGFloat) {
        let r = try await opened(body, line: line), bare = try dots(try await r.send("web.screenshot", ["marks": false]), line: line)
        let reply = try await r.send("web.screenshot"), marked = try dots(reply, line: line), scale = CGFloat(marked.width) / (try r.view().bounds.width)
        let places = try await r.reader().places(marks: Int(try XCTUnwrap(reply.text("snapshot"), line: line).dropFirst())).get()
        XCTAssertEqual(reply.number("marked"), Double(places.marks.count), line: line)
        let marks = places.marks.map { WebPlaces.Mark(number: $0.number, rect: CGRect(x: $0.rect.minX * scale, y: $0.rect.minY * scale, width: $0.rect.width * scale, height: $0.rect.height * scale)) }
        return (r, bare, marked, marks, scale)
    }

    /// The places of all visible texts, in dots of the picture.
    private func texts(_ r: ShotRig, _ scale: CGFloat) async throws -> [CGRect] {
        let told = await js(try r.view(), """
        (()=>{const all=[],w=document.createTreeWalker(document.body,4),g=document.createRange();
        while(w.nextNode()){if(!w.currentNode.data.trim()||['SCRIPT','STYLE','OPTION'].includes(w.currentNode.parentNode.tagName))continue;g.selectNodeContents(w.currentNode);for(const b of g.getClientRects())all.push([b.x,b.y,b.width,b.height].join())}
        return all.join(' ')})()
        """)
        return told.split(separator: " ").compactMap { part in
            let n = part.split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) * scale }
            return n.count == 4 ? CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) : nil
        }
    }

    /// The label with this number as it is drawn alone on white: its yellow part.
    private func label(_ number: Int, scale: CGFloat, line: UInt = #line) throws -> (Dots, CGRect) {
        let size = CGSize(width: 400, height: 300)
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let mark = WebPlaces.Mark(number: number, rect: CGRect(x: 60, y: 60, width: 60, height: 20))
        let shot = try XCTUnwrap(WebShot(WebRawPicture(image: try XCTUnwrap(context.makeImage())), of: CGSize(width: size.width / scale, height: size.height / scale), covers: [], marks: [mark]))
        let alone = try Dots(XCTUnwrap(NSBitmapImageRep(data: shot.png)?.cgImage))
        return (alone, try XCTUnwrap(alone.box(.yellow, in: CGRect(origin: .zero, size: size)), "a label", line: line))
    }

    /// Every number is there once, whole, so no label lies on another one.
    private func assertNumbers(_ marks: [WebPlaces.Mark], in d: Dots, scale: CGFloat, line: UInt = #line) throws {
        for mark in marks {
            let (alone, box) = try label(mark.number, scale: scale, line: line)
            let found = d.places(of: alone, box, in: mark.rect.insetBy(dx: -2 * box.width - 20, dy: -2 * box.height - 20))
            XCTAssertEqual(found.count, 1, "number \(mark.number) near \(mark.rect)", line: line)
        }
    }

    func testAFrameLiesAroundTheElementAndHidesNothingOfIt() async throws {
        let (_, bare, marked, marks, scale) = try await pair("""
        <style>a{text-decoration:none}</style><a href=/two style='position:absolute;left:0;top:0'>Hill</a><a href=/two style='position:absolute;left:200.3px;top:100.6px'>Hill</a>
        <button style='position:absolute;left:200px;top:200px'>Hill</button><div style='position:absolute;left:200px;top:300px'><a href=/two>Hill</a><a href=/two>Mill</a></div>
        <div style='position:absolute;left:300px;top:400px;background:#000;padding:30px'><a href=/two style='color:#fff'>Hill</a></div>
        """)
        XCTAssertEqual(marks.count, 6)
        let all = CGRect(x: 0, y: 0, width: bare.width, height: bare.height), line = max(1, scale).rounded()
        for mark in marks {
            let box = mark.rect.integral.intersection(all)
            XCTAssertGreaterThan(bare.inks(in: box).count, 20, "\(mark): it shows something")
            XCTAssertEqual(bare.differences(from: marked, in: box), 0, "\(mark)")
        }
        // All four sides of the one that stands alone: white, then black; nothing at the edge of the picture.
        let box = try XCTUnwrap(marks.first { abs($0.rect.minX - 200.3 * scale) < 1 && $0.rect.minY < 150 * scale }).rect.integral
        for (name, side) in [("left", CGRect(x: box.minX - 2 * line, y: box.minY, width: line, height: box.height)), ("right", CGRect(x: box.maxX + line, y: box.minY, width: line, height: box.height)),
                             ("above", CGRect(x: box.minX, y: box.minY - 2 * line, width: box.width, height: line)), ("below", CGRect(x: box.minX, y: box.maxY + line, width: box.width, height: line))] {
            XCTAssertEqual(marked.count(.black, in: side), Int(side.width * side.height), name)
        }
        let edge = try XCTUnwrap(marks.first { $0.rect.minX == 0 }).rect.integral
        let side = CGRect(x: edge.maxX + line, y: 0, width: line, height: edge.height)
        XCTAssertEqual(marked.count(.black, in: side), Int(side.width * side.height), "cut, not moved")
    }

    private static let table = "<div style='padding:30px;font:14px Helvetica'><table border=1 cellpadding=6><tr><th>Name<th>Price<th></tr>"
        + (1...12).map { "<tr><td><a href=/two>Item \($0)</a><td>\($0 * 3)<td><button>Edit</button> <button>Remove</button></tr>" }.joined() + "</table></div>"
    private static let form = "<div style='padding:40px;font:16px Helvetica'><h1>Order</h1><p><label>Name <input value=Ada></label></p><p><label>City <select><option>Sofia</select></label></p><p><label><input type=checkbox> Gift</label></p><p><button>Send</button> <a href=/two>Back</a></p></div>"

    func testLabelsHideNoText() async throws {
        for (name, body, count) in [("table", Self.table, 36), ("form", Self.form, 5)] {
            let (r, bare, marked, marks, scale) = try await pair(body), words = try await texts(r, scale)
            XCTAssertEqual(marks.count, count, name)
            XCTAssertGreaterThan(words.count, count, name)
            for text in words {
                let ink = bare.inks(in: text)
                XCTAssertGreaterThan(ink.count, 10, "\(name): \(text)")
                XCTAssertEqual(ink.filter { bare.differs(from: marked, at: $0) }.count, 0, "\(name): text at \(text)")
            }
            for mark in marks { XCTAssertEqual(bare.differences(from: marked, in: mark.rect), 0, "\(name): \(mark)") }
            try assertNumbers(marks, in: marked, scale: scale)
        }
    }

    /// The named case: text on all sides, so the label has to lie on some of it.
    func testALabelIsThereAlsoWhereEveryPlaceHasText() async throws {
        let wall = String(repeating: "WMWMWM ", count: 60)
        let (_, _, marked, marks, scale) = try await pair("<div style='width:500px;font:14px/14px Helvetica'>\(wall)<a href=/two>MW</a> \(wall)</div>")
        XCTAssertEqual(marks.count, 1)
        try assertNumbers(marks, in: marked, scale: scale)
    }

    private func canvas(_ width: Int, _ height: Int) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // y goes down, as in a picture.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        return context
    }

    /// Dots of any colour, like small text everywhere.
    private func noise(_ width: Int, _ height: Int) throws -> CGContext {
        let context = try canvas(width, height), data = try XCTUnwrap(context.data), row = context.bytesPerRow
        var seed: UInt32 = 7
        for y in 0..<height {
            for x in 0..<width {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                data.storeBytes(of: seed | 0xFF00_0000, toByteOffset: y * row + x * 4, as: UInt32.self)
            }
        }
        return context
    }

    func testALabelGoesWhereThePageShowsNothing() throws {
        let all = CGRect(x: 0, y: 0, width: 400, height: 300), size = CGSize(width: 20, height: 14), link = CGRect(x: 200, y: 100, width: 50, height: 16)
        func label(_ others: [CGRect] = [], _ draw: (CGContext) -> Void) throws -> CGRect {
            let context = try canvas(400, 300)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            draw(context)
            return try XCTUnwrap(BlockMarks.labels(for: ([link] + others).map { ($0, size) }, in: all, frame: 4, on: XCTUnwrap(BlockGround(context))).first)
        }
        let left = CGRect(x: 176, y: 100, width: 20, height: 14), above = CGRect(x: 200, y: 82, width: 20, height: 14)
        XCTAssertEqual(try label { _ in }, left)
        XCTAssertEqual(try label { $0.fill(CGRect(x: 180, y: 104, width: 3, height: 5)) }, above, "something small is on the left")
        XCTAssertEqual(try label([CGRect(x: 150, y: 100, width: 30, height: 16)]) { _ in }, above, "another element is on the left")
        XCTAssertEqual(try label([CGRect(x: 100, y: 50, width: 250, height: 150)]) { _ in }, left, "a card around it is no reason to go away")
        // In a cell: lines on all sides, and only far left is empty. A line hides nothing, so the label stays beside its link.
        let cell = [CGRect(x: 186, y: 0, width: 1, height: 300), CGRect(x: 260, y: 0, width: 1, height: 300), CGRect(x: 0, y: 90, width: 400, height: 1), CGRect(x: 0, y: 125, width: 400, height: 1)]
        func word(_ c: CGContext, _ r: CGRect) { for x in stride(from: r.minX, to: r.maxX, by: 4) { for y in stride(from: r.minY, to: r.maxY, by: 4) { c.fill(CGRect(x: x, y: y, width: 2, height: 2)) } } }
        XCTAssertEqual(try label { $0.fill(cell); word($0, link) }, left)
        XCTAssertEqual(try label { word($0, CGRect(x: 176, y: 60, width: 124, height: 90)) }, CGRect(x: 156, y: 100, width: 20, height: 14), "text on all sides")
        // Only right of it: everything else is full.
        XCTAssertEqual(try label { c in
            for x in stride(from: 0, to: 254, by: 4) { for y in stride(from: 0, to: 300, by: 4) { c.fill(CGRect(x: x, y: y, width: 2, height: 2)) } }
        }, CGRect(x: 254, y: 100, width: 20, height: 14))
        // A line everywhere, text everywhere but above: a line is less than text.
        XCTAssertEqual(try label { c in
            for y in stride(from: 0, to: 300, by: 6) { c.fill(CGRect(x: 0, y: y, width: 400, height: 1)) }
            for y in stride(from: 100, to: 300, by: 4) { for x in stride(from: 0, to: 400, by: 4) { c.fill(CGRect(x: x, y: y, width: 2, height: 2)) } }
        }, above)
    }

    /// What is covered is plain ground, so the covers are there before a place is looked for.
    func testALabelMayLieOnACover() throws {
        let raw = WebRawPicture(image: try XCTUnwrap(noise(600, 400).makeImage())), cover = CGRect(x: 200, y: 100, width: 97, height: 40)
        let shot = try XCTUnwrap(WebShot(raw, of: CGSize(width: 600, height: 400), covers: [cover], marks: [WebPlaces.Mark(number: 7, rect: CGRect(x: 300, y: 110, width: 60, height: 20))]))
        let d = try Dots(XCTUnwrap(NSBitmapImageRep(data: shot.png)?.cgImage)), (alone, box) = try label(7, scale: 1)
        let found = try XCTUnwrap(d.places(of: alone, box, in: CGRect(x: 0, y: 0, width: 600, height: 400)).first)
        XCTAssertTrue(cover.contains(found), "\(found)")
    }

    /// Printed, not held: a debug build is many times slower than what ships.
    func testWhatLookingAtThePictureCosts() throws {
        let all = CGRect(x: 0, y: 0, width: 1568, height: 1176)
        let marks = (0..<150).map { (CGRect(x: 30 + ($0 % 10) * 150, y: 40 + ($0 / 10) * 72, width: 60, height: 30), CGSize(width: 45, height: 28)) }
        for (name, context) in [("empty", try canvas(1568, 1176)), ("full", try noise(1568, 1176))] {
            let ground = try XCTUnwrap(BlockGround(context)), began = ContinuousClock.now
            let labels = BlockMarks.labels(for: marks, in: all, frame: 4, on: ground)
            print("labels, \(name) picture: \(ContinuousClock.now - began)")
            XCTAssertEqual(labels.count, 150)
        }
    }

    func testLabelsAreInThePictureAndNotOverOneAnother() throws {
        let all = CGRect(x: 0, y: 0, width: 400, height: 300), size = CGSize(width: 20, height: 14)
        let marks = [CGRect(x: 0, y: 0, width: 50, height: 20), CGRect(x: 2, y: 1, width: 50, height: 20), CGRect(x: 200, y: 100, width: 50, height: 20), CGRect(x: 202, y: 100, width: 50, height: 20),
                     CGRect(x: 390, y: 290, width: 10, height: 10), CGRect(x: 100, y: 0, width: 50, height: 20)].map { ($0, size) }
        let ground = try XCTUnwrap(BlockGround(canvas(400, 300))), labels = BlockMarks.labels(for: marks, in: all, frame: 4, on: ground)
        XCTAssertEqual(labels.count, marks.count)
        for (i, label) in labels.enumerated() {
            XCTAssertTrue(all.contains(label), "\(i): \(label)")
            for other in labels.dropFirst(i + 1) { XCTAssertFalse(label.intersects(other), "\(i): \(label) \(other)") }
        }
        XCTAssertEqual(BlockMarks.labels(for: Array(repeating: (all, size), count: 150), in: all, frame: 4, on: ground).count, 150, "over another one when no place is free")
    }

    // MARK: the files

    func testAFileIsForThisUserOnlyAndABlockKeepsFive() async throws {
        let r = try await opened("<p>x</p>")
        var paths: [String] = []
        for _ in 0..<7 {
            let reply = try await r.send("web.screenshot", ["marks": false])
            paths.append(try XCTUnwrap(reply.text("path"), "\(reply)"))
        }
        XCTAssertEqual(r.files, paths.suffix(5).map { ($0 as NSString).lastPathComponent }.sorted())
        XCTAssertEqual(Set(paths).count, 7)
        var kind = stat()
        XCTAssertEqual(lstat(try XCTUnwrap(paths.last), &kind), 0)
        XCTAssertEqual(kind.st_mode, S_IFREG | 0o600)
        XCTAssertEqual(lstat(r.folder.path, &kind), 0)
        XCTAssertEqual(kind.st_mode, S_IFDIR | 0o700)
        let closed = try await r.send("web.close")
        XCTAssertEqual(closed["closed"], .bool(true))
        XCTAssertEqual(r.files, [])
    }

    func testTheFilesGoWhenThePersonTakesThePage() async throws {
        let r = try await opened("<p>x</p>")
        _ = try await r.send("web.screenshot")
        XCTAssertEqual(r.files.count, 1)
        try r.takes()
        XCTAssertEqual(r.files, [])
        let reply = try await r.send("web.screenshot")
        XCTAssertEqual(reply.code, "busy", "\(reply)")
        XCTAssertEqual(r.files, [])
    }

    func testTheFilesGoWhenThePersonStopsSharing() async throws {
        let r = try await opened("<p>x</p>")
        guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: r.server.url("/two")) else { return XCTFail("not loaded") }
        r.id = id
        let hidden = try await r.send("web.screenshot")
        XCTAssertEqual(hidden.code, "gone", "\(hidden)")
        r.commands.setShared(true, for: id)
        _ = try await r.send("web.screenshot")
        XCTAssertEqual(r.files.count, 1)
        r.commands.setShared(false, for: id)
        XCTAssertEqual(r.files, [])
    }

    func testWhatAnEarlierRunLeftGoesAndNothingElse() throws {
        let root = tempDir("left"), png = Data("one".utf8)
        var old: WebPictures? = WebPictures()
        old?.root = root
        let left = try XCTUnwrap(old?.keep(png, for: "w-1"))
        let folder = root.appendingPathComponent(WebPictures.folder), others = folder.appendingPathComponent("\(UUID().uuidString.lowercased()).png")
        try png.write(to: others)
        // It still runs, so its files are its own.
        let beside = WebPictures()
        beside.root = root
        let second = try XCTUnwrap(beside.keep(png, for: "w-1"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: left))
        old = nil
        let next = WebPictures()
        next.root = root
        let new = try XCTUnwrap(next.keep(png, for: "w-1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: left))
        for path in [second, new, others.path] { XCTAssertTrue(FileManager.default.fileExists(atPath: path), path) }
    }

    func testALinkInTheWayOrNoPlaceToWriteGivesNoPicture() async throws {
        let r = try await opened("<p>x</p>"), elsewhere = tempDir("elsewhere")
        try FileManager.default.createSymbolicLink(at: r.folder, withDestinationURL: elsewhere)
        let linked = try await r.send("web.screenshot")
        XCTAssertEqual(linked.code, "unavailable", "\(linked)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [])
        r.commands.pictures.root = r.root.appendingPathComponent("none")
        let nowhere = try await r.send("web.screenshot")
        XCTAssertEqual(nowhere.code, "unavailable", "\(nowhere)")
        // A folder that went away meanwhile is made again.
        let again = tempDir("again"), pictures = WebPictures()
        pictures.root = again
        XCTAssertNotNil(pictures.keep(Data("a".utf8), for: "w-1"))
        try FileManager.default.moveItem(at: again.appendingPathComponent(WebPictures.folder), to: again.appendingPathComponent("moved"))
        let anew = try XCTUnwrap(pictures.keep(Data("b".utf8), for: "w-1"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: anew)), Data("b".utf8))
    }

    // MARK: what happens meanwhile

    func testNoPictureWhenTheBlockIsNotTheCallersAnyMore() async throws {
        for what in ["closed", "taken", "crashed"] {
            let r = try await opened("<p>x</p>"), view = try r.view()
            r.during = { _ in
                switch what {
                case "closed": r.blocks.close(r.id)
                case "taken": try? r.takes()
                default: _ = WebEndedViews.endProcess(of: view)
                }
            }
            let reply = try await r.send("web.screenshot")
            XCTAssertEqual(reply.code, what == "taken" ? "busy" : "gone", "\(what): \(reply)")
            XCTAssertEqual(r.files, [], what)
        }
    }

    func testNoPictureWhenTheCallerWent() async throws {
        let r = try await opened("<p>x</p>"), asked = Data(#"{"cmd":"web.screenshot","args":{"block":"\#(r.id)"},"from":"api"}"#.utf8)
        let call = Task { await r.registry.reply(to: asked) }
        r.during = { _ in call.cancel() }
        let reply = await call.value
        XCTAssertEqual(reply.code, "gone", "\(reply)")
        XCTAssertEqual(r.files, [])
        r.during = nil
        let next = try await r.send("web.screenshot")
        XCTAssertTrue(next.ok, "\(next)")
    }

    func testAnotherPageThatComesMeanwhileIsTakenAnew() async throws {
        let r = try await opened("<input type=password value=abc style='\(Self.secret)'>"), view = try r.view()
        r.during = { n in
            guard n == 1 else { return }
            _ = await self.js(view, "void(location.href='/two')")
            _ = await self.until { await self.js(view, "document.readyState+location.pathname") == "complete/two" }
        }
        let reply = try await r.send("web.screenshot")
        XCTAssertEqual(reply["address"], .string(r.server.url("/two")), "\(reply)")
        XCTAssertEqual(r.shots, 2)
        XCTAssertEqual(reply["covered"], .number(0))
        let d = try dots(reply)
        XCTAssertEqual(d.count(.magenta), 0)
    }

    func testAPageThatHangsGivesNoPicture() async throws {
        let r = try await opened("<p>x</p>"), view = try r.view()
        try r.reader().limit = .seconds(1)
        r.during = { _ in
            _ = await self.js(view, "void(setTimeout(()=>{for(;;);},0))")
            try? await Task.sleep(for: .milliseconds(100))
        }
        let reply = try await r.send("web.screenshot")
        XCTAssertEqual(reply.code, "unresponsive", "\(reply)")
        XCTAssertEqual(r.files, [])
    }

    func testASecondCommandAtOnceIsBusy() async throws {
        let r = try await opened("<p>x</p>")
        var second: ControlReply?
        r.during = { n in if n == 1 { second = try? await r.send("web.screenshot") } }
        let reply = try await r.send("web.screenshot")
        XCTAssertTrue(reply.ok, "\(reply)")
        XCTAssertEqual(second?.code, "busy")
        XCTAssertEqual(r.files.count, 1)
    }

    /// Pictures to look at: PROSPER_RENDER_DIR names the folder.
    func testPicturesToLookAt() async throws {
        guard let out = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("only with PROSPER_RENDER_DIR") }
        let pages = [
            "form": Self.form,
            "table": Self.table,
            "covered": "<div style='padding:40px;font:16px Helvetica'><p>Password <input type=password value=abcdef></p><p>Card <input autocomplete=cc-number value=4111111111111111></p><p>Name <input value=Ada></p><p style='margin:60px'><input type=password value=turned style='transform:rotate(25deg)'></p><iframe sandbox src=/inner width=300 height=80></iframe><p><button>Pay</button></p></div>",
        ]
        for (name, body) in pages {
            let r = try await opened(body, inner: "<p>Card fields of another site</p>"), reply = try await r.send("web.screenshot")
            let png = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(reply.text("path"))))
            try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
        }
    }
}

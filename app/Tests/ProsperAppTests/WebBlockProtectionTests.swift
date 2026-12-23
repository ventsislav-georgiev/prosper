import AppKit
import Network
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2793: what a page may not reach. Each way has a victim, a server that counts connections, and a control: the same page
/// in a view without the protections does reach it.
@MainActor final class WebBlockProtectionTests: WebBlockTestCase {
    private static let el = "const el=(n,a={},p=document.body)=>{const e=document.createElement(n);for(const k in a)e.setAttribute(k,a[k]);p.appendChild(e);return e};"

    /// U is the victim's address. From #2800's page.js.
    private static let ways: [(name: String, js: String)] = [
        ("img", "new Image().src=U"),
        ("script", "el('script',{src:U})"),
        ("fetch", "fetch(U,{mode:'no-cors'}).catch(()=>{})"),
        ("xhr", "{const x=new XMLHttpRequest();x.open('GET',U);x.send()}"),
        ("websocket", "new WebSocket(U.replace('http:','ws:'))"),
        ("form", "{el('iframe',{name:'ff'});const f=el('form',{method:'post',action:U,target:'ff'});el('input',{name:'q',value:'SELECT 1'},f);f.submit()}"),
        ("iframe", "el('iframe',{src:U})"),
        ("worker", "new Worker('/w.js?u='+encodeURIComponent(U))"),
        ("beacon", "navigator.sendBeacon(U,'SELECT 1')"),
        ("ping", "{el('iframe',{name:'pf'});el('a',{href:'/ok',target:'pf',ping:U}).click()}"),
        ("keepalive", "fetch(U,{method:'POST',mode:'no-cors',keepalive:true,body:'x'}).catch(()=>{})"),
        ("redirected image", "new Image().src='/r?u='+encodeURIComponent(U)"),
        ("redirected fetch", "fetch('/r?u='+encodeURIComponent(U),{mode:'no-cors'}).catch(()=>{})"),
        ("popup", "window.open(U)"),
    ]

    private func waysPage(_ victims: [String: String]) -> String {
        let calls = Self.ways.compactMap { way in victims[way.name].map { "try{const U='\($0)';\(way.js)}catch(e){}" } }
        return "<!doctype html><body><script>\(Self.el)\n\(calls.joined(separator: "\n"))\ndocument.title='fired'</script>"
    }

    func testAnInternetPagesRequestsNeverReachThisMac() async throws {
        let names = Self.ways.map(\.name)
        let site = WebTestSite(), proxy = try server(site)
        let free = try servers(names), guarded = try servers(names)

        site.page("/free", waysPage(free.mapValues { $0.url("/x") }))
        site.page("/guarded", waysPage(guarded.mapValues { $0.url("/x") }))

        let control = UnprotectedPage(proxy: proxy.proxy), window = hiddenWindow(control.view)
        control.load(Self.internet + "/free")
        _ = await until { free.values.allSatisfy { $0.connections > 0 } }
        XCTAssertEqual(free.filter { $0.value.connections == 0 }.keys.sorted(), [], "ways that prove nothing: the control did not arrive")
        control.end()

        let b = blocks(proxy.proxy)
        let opened = await b.open("a", Self.internet + "/guarded")
        XCTAssertEqual(opened, .loaded)
        let fired = await titled(b, "a", "fired")
        XCTAssertTrue(fired, "the page tried every way")
        window.contentView?.addSubview(try XCTUnwrap(b.view(for: "a")))
        await settle()
        XCTAssertEqual(guarded.filter { $0.value.connections > 0 }.keys.sorted(), [])
        b.closeAll()
    }

    /// The page itself moves to this Mac. A cancelled link click may leave an empty connection (accepted in OQ-2778), so
    /// request bytes are counted here, not connections.
    func testAnInternetPageNeverMovesToThisMac() async throws {
        let site = WebTestSite(), proxy = try server(site)
        site.page("/start", "<!doctype html><title>start</title><body>")
        let moves: [(name: String, js: String)] = [
            ("location", "location.href=U"),
            ("link", "el('a',{href:U}).click()"),
            ("meta refresh", "el('meta',{'http-equiv':'refresh',content:'0;url='+U},document.head)"),
            ("form", "{const f=el('form',{method:'post',action:U});el('input',{name:'q',value:'SELECT 1'},f);f.submit()}"),
            ("redirect of the page", "location.href='/r?u='+encodeURIComponent(U)"),
        ]
        for move in moves {
            let free = try server(), guarded = try server()
            func run(_ s: WebTestServer) -> String { "(()=>{\(Self.el)const U='\(s.url("/x"))';\(move.js);return 'ran'})()" }

            let control = UnprotectedPage(proxy: proxy.proxy), window = hiddenWindow(control.view)
            control.load(Self.internet + "/start")
            let ready = await until { control.view.title == "start" && !control.view.isLoading }
            XCTAssertTrue(ready, move.name)
            _ = await js(control.view, run(free))
            let reached = await until { !free.requests.isEmpty }
            XCTAssertTrue(reached, "\(move.name): the control did not arrive")
            control.end()

            let b = blocks(proxy.proxy)
            let opened = await b.open("a", Self.internet + "/start")
            XCTAssertEqual(opened, .loaded)
            let view = try XCTUnwrap(b.view(for: "a"))
            window.contentView?.addSubview(view)
            let ran = await js(view, run(guarded))
            XCTAssertEqual(ran, "ran", move.name)
            if move.name != "redirect of the page" {   // there the rule list may act first, which tells nobody
                let noted = await until { b.state(of: "a")?.blockedHost == "127.0.0.1" }
                XCTAssertTrue(noted, "\(move.name): the block says what it refused")
            }
            await settle()
            XCTAssertEqual(guarded.requests.map(\.target), [], move.name)
            XCTAssertEqual(b.state(of: "a")?.address, Self.internet, move.name)
            b.closeAll()
        }
    }

    /// A request that outlives its frame, answered with a redirect to this Mac once the frame is gone: neither the rule list
    /// nor the proxy stops it (#2800), only the page script, which ends it with its frame.
    func testARequestDoesNotOutliveItsFrame() async throws {
        let site = WebTestSite(), proxy = try server(site)
        func page(_ s: [String: WebTestServer], _ run: String) -> String {
            let calls = ["beacon": "w.navigator.sendBeacon(H,'SELECT 1')", "keepalive": "w.fetch(H,{method:'POST',mode:'no-cors',keepalive:true,body:'x'}).catch(()=>{})",
                         "keepalive request": "w.fetch(new w.Request(H,{method:'POST',mode:'no-cors',keepalive:true,body:'x'})).catch(()=>{})"]
            let steps = s.map { name, server in
                "{const k=encodeURIComponent('\(run) \(name)'),f=el('iframe'),w=f.contentWindow,H=location.origin+'/hold?k='+k;\(calls[name]!);"
                    + "await fetch('/held?k='+k);f.remove();await fetch('/release?k='+k+'&u='+encodeURIComponent('\(server.url("/x"))'))}"
            }
            return "<!doctype html><body><script>\(Self.el)(async()=>{\(steps.joined(separator: "\n"))\ndocument.title='done'})()</script>"
        }
        let names = ["beacon", "keepalive", "keepalive request"]
        let free = try servers(names), guarded = try servers(names)


        // #2800 saw these arrive in most runs, not in every one: up to three tries for the control.
        for attempt in 0..<3 where free.values.contains(where: { $0.requests.isEmpty }) {
            site.page("/free\(attempt)", page(free, "free\(attempt)"))
            let control = UnprotectedPage(proxy: proxy.proxy), window = hiddenWindow(control.view)
            control.load(Self.internet + "/free\(attempt)")
            _ = await until(.seconds(5)) { free.values.allSatisfy { !$0.requests.isEmpty } }
            control.end()
            window.contentView = nil
        }
        XCTAssertEqual(free.filter { $0.value.requests.isEmpty }.keys.sorted(), [], "the control did not arrive")

        site.page("/guarded", page(guarded, "guarded"))
        let b = blocks(proxy.proxy)
        let opened = await b.open("a", Self.internet + "/guarded")
        XCTAssertEqual(opened, .loaded)
        let done = await until { b.state(of: "a")?.title == "done" }
        XCTAssertTrue(done, "every request was held, its frame removed and the redirect sent")
        await settle()
        XCTAssertEqual(guarded.filter { $0.value.connections > 0 }.keys.sorted(), [])
        b.closeAll()
    }

    func testThePageScriptRunsInEveryFrameBeforeThePage() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        // Read by the page's own first script, so a script that came later would show.
        let probe = """
        [typeof RTCPeerConnection, typeof webkitRTCPeerConnection, typeof WebTransport, typeof fetchLater, typeof navigator.share,
         typeof (navigator.mediaDevices||{}).getDisplayMedia, new Request('/',{keepalive:true}).keepalive, new Request('/',{method:'POST'}).method,
         new Request('/') instanceof Request, navigator.sendBeacon('/beacon','text')].join()
        """
        site.page("/probe", "<!doctype html><body><script>const top1=\(probe)</script><iframe srcdoc=\"<script>parent.inner=\(probe.replacing("\"", with: "&quot;"))</script>\"></iframe>")
        let control = UnprotectedPage(proxy: proxy.proxy), window = hiddenWindow(control.view)
        control.load(local.url("/probe"))
        let ready = await until { !control.view.isLoading && local.saw("/beacon") == 2 }
        XCTAssertTrue(ready)
        let free = await js(control.view, "[typeof RTCPeerConnection, new Request('/',{keepalive:true}).keepalive].join()")
        XCTAssertEqual(free, "function,true", "the control has what the script removes")
        control.end()

        let before = local.saw("/beacon"), b = blocks(proxy.proxy)
        let opened = await b.open("a", local.url("/probe"))
        XCTAssertEqual(opened, .loaded)
        window.contentView?.addSubview(try XCTUnwrap(b.view(for: "a")))
        let gone = Array(repeating: "undefined", count: 6).joined(separator: ",") + ",false,POST,true,true"
        let outer = await js(b.view(for: "a"), "top1"), inner = await js(b.view(for: "a"), "window.inner")
        XCTAssertEqual(outer, gone)
        XCTAssertEqual(inner, gone, "a frame")
        // A beacon is an ordinary request now, so a local page's own beacon arrives.
        let arrived = await until { local.saw("/beacon") == before + 2 }
        XCTAssertTrue(arrived)
        XCTAssertEqual(local.requests.last { $0.path == "/beacon" }?.body, "text")
        b.closeAll()
    }

    /// What a page may do to get the originals back from the script: traps and getters on Object.prototype, another Object,
    /// deleting the replacements.
    func testAPageCannotGetTheOriginalsBack() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        site.page("/tricks", #"""
        <!doctype html><script>
        const O = Object, OP = Object.prototype, got = [];
        const traps = ['get', 'set', 'has', 'getPrototypeOf', 'getOwnPropertyDescriptor', 'ownKeys'], own = traps.map(n => Reflect[n]);
        traps.forEach((n, i) => { OP[n] = function (...a) { got.push(a[0]); return own[i](...a); }; });
        try { Request.prototype; 'x' in Request; O.getPrototypeOf(Request); O.keys(Request); } finally { traps.forEach(n => { delete OP[n]; }); }
        OP.__defineGetter__('body', function () { try { this.keepalive = true; } catch {} });
        const polluted = new Request('/').keepalive;
        delete OP.body;
        window.Object = () => 1;
        const swapped = new Request('/', {keepalive: true}).keepalive;
        window.Object = O;
        const same = Request.prototype.constructor === Request;
        delete window.fetch; delete window.Request;
        window.tricks = [got.length, polluted, swapped, same, typeof fetch, typeof Request].join();
        </script>
        """#)
        let b = blocks(proxy.proxy), opened = await b.open("a", local.url("/tricks"))
        XCTAssertEqual(opened, .loaded)
        let tricks = await js(b.view(for: "a"), "window.tricks")
        XCTAssertEqual(tricks, "0,false,false,true,undefined,undefined")
        b.closeAll()
    }

    /// Never the real clipboard: the calls the script takes away are the row's own stand-ins, put there before the script
    /// runs, so a script that let one through meets a recorder. In a real block and its control only their type is read.
    func testThePageHasNoClipboardCalls() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        site.page("/standins", """
        <!doctype html><script>
        const calls = [];
        Document.prototype.execCommand = function (n) { calls.push('exec ' + n); return true; };
        window.Clipboard = class { read() {} readText() {} write() {} writeText() {} };
        window.fetch = (u, o) => { calls.push('fetch ' + o.keepalive + ' ' + Object.getPrototypeOf(o)); return Promise.resolve(); };
        if (document.execCommand('standin') !== true) throw 'the real one is still there';
        </script><script>\(WebPageScript.source)</script><script>
        if (calls.length === 1) {
          const said = ['copy', 'CUT', 'Paste', 'pasteAndMatchStyle', 'bold'].map(n => document.execCommand(n));
          let turn = 0;
          said.push(document.execCommand({toString() { return turn++ ? 'copy' : 'italic'; }}));
          navigator.sendBeacon('/beacon', 'x');
          const left = ['read', 'readText', 'write', 'writeText'].filter(n => n in Clipboard.prototype);
          window.result = [said.join(), left.join(), calls.join()].join(';');
        }
        </script>
        """)
        site.page("/types", "<!doctype html><title>types</title>")
        let types = "[...['read','readText','write','writeText'].map(n=>typeof (navigator.clipboard||{})[n]),/native code/.test(document.execCommand)].join()"
        let control = UnprotectedPage(proxy: proxy.proxy)
        control.load(local.url("/standins"))
        let ran = await until { await self.js(control.view, "window.result") != "undefined" }
        XCTAssertTrue(ran)
        let result = await js(control.view, "window.result")
        XCTAssertEqual(result, "false,false,false,false,true,true;;exec standin,exec bold,exec italic,fetch false null")
        control.load(local.url("/types"))
        let ready = await until { control.view.title == "types" && !control.view.isLoading }
        XCTAssertTrue(ready)
        let free = await js(control.view, types)
        XCTAssertEqual(free, "function,function,function,function,true")
        control.end()

        let b = blocks(proxy.proxy), opened = await b.open("a", local.url("/types"))
        XCTAssertEqual(opened, .loaded)
        let guarded = await js(b.view(for: "a"), types)
        XCTAssertEqual(guarded, "undefined,undefined,undefined,undefined,false")
        b.closeAll()
    }

    /// A local page may use other local ports and the internet, but shows no internet page in a frame, sends no link ping
    /// and reaches no other name of this Mac.
    func testALocalPageUsesTheInternetButFramesNoneOfIt() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site), other = try server(site)
        let net = Self.internet
        site.page("/inner", "<title>inner</title>")
        site.page("/local", """
        <!doctype html><head><link rel=stylesheet href="\(net)/style"></head><body><script>\(Self.el)
        el('img',{src:'\(net)/image'}); el('script',{src:'\(net)/script'}); fetch('\(net)/fetch'); new FontFace('F','url("\(net)/font")').load().catch(()=>{});
        fetch('\(other.url("/fetch"))'); new WebSocket('ws://localhost:\(other.port)/socket'); el('iframe',{src:'\(other.url("/inner"))'}); el('iframe',{srcdoc:'<img src="\(other.url("/srcdoc"))">'});
        el('iframe',{src:'\(net)/frame'});
        el('img',{src:'http://a.localhost:\(other.port)/name'});
        {el('iframe',{name:'pf'}); el('a',{href:'/ok',target:'pf',ping:'\(other.url("/ping"))'}).click()}
        document.title='fired'</script>
        """)
        let refused = [(proxy, "/frame"), (proxy, "/name"), (other, "/ping")]
        let control = UnprotectedPage(proxy: proxy.proxy), window = hiddenWindow(control.view)
        control.load(local.url("/local"))
        let free = await until { refused.allSatisfy { $0.0.saw($0.1) > 0 } }
        XCTAssertTrue(free, "the control did not arrive: \(refused.filter { $0.0.saw($0.1) == 0 }.map { $0.1 })")
        control.end()
        let before = refused.map { $0.0.saw($0.1) }

        let wanted = [(proxy, "/style"), (proxy, "/image"), (proxy, "/script"), (proxy, "/fetch"), (proxy, "/font"),
                      (other, "/fetch"), (other, "/socket"), (other, "/inner"), (other, "/srcdoc")]
        let had = wanted.map { $0.0.saw($0.1) }, b = blocks(proxy.proxy)
        let opened = await b.open("a", local.url("/local"))
        XCTAssertEqual(opened, .loaded)
        window.contentView?.addSubview(try XCTUnwrap(b.view(for: "a")))
        _ = await until { zip(wanted, had).allSatisfy { $0.0.saw($0.1) > $1 } }
        XCTAssertEqual(zip(wanted, had).filter { $0.0.saw($0.1) <= $1 }.map { $0.0.1 }, [], "what a local page may load")
        await settle()
        XCTAssertEqual(refused.map { $0.0.saw($0.1) }, before)
        XCTAssertEqual(b.state(of: "a")?.blockedHost, "page.example.test")
        b.closeAll()
    }

    /// Only the navigation check stands between a local page and the internet as a page: the local rules let it pass.
    func testALocalPageNeverMovesToTheInternet() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        site.page("/start", "<!doctype html><title>start</title><body>")
        for (name, move) in [("location", "location.href='\(Self.internet)/moved'"), ("redirect", "location.href='/r?u=\(Self.internet)/moved'")] {
            let b = blocks(proxy.proxy)
            let opened = await b.open("a", local.url("/start"))
            XCTAssertEqual(opened, .loaded)
            let window = hiddenWindow(b.view(for: "a"))
            _ = await js(b.view(for: "a"), "(()=>{\(move);return 1})()")
            let noted = await until { b.state(of: "a")?.blockedHost == "page.example.test" }
            XCTAssertTrue(noted, name)
            await settle()
            XCTAssertEqual(proxy.connections, 0, name)
            XCTAssertEqual(b.state(of: "a")?.address, local.url(""), name)
            b.closeAll()
            window.contentView = nil
        }
        // The first load itself may redirect there too.
        let b = blocks(proxy.proxy)
        let opened = await b.open("a", local.url("/r?u=\(Self.internet)/moved"))
        XCTAssertEqual(opened, .failed("blocked page.example.test"))
        XCTAssertTrue(b.view(for: "a") == nil)
        XCTAssertEqual(proxy.connections, 0)
    }

    // MARK: everything else a page asks for

    func testQuestionsWindowsFilesAndSignInsAreTurnedDown() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/start", "<!doctype html><title>start</title><body><input type=file oncancel=\"document.title='cancelled'\">")
        let opened = await b.open("a", local.url("/start"))
        XCTAssertEqual(opened, .loaded)
        let view = b.view(for: "a"), window = hiddenWindow(view)
        let answers = await js(view, "[alert('a'),confirm('b'),prompt('c','d')].map(String).join()")
        XCTAssertEqual(answers, "undefined,false,null")
        let popup = await js(view, "window.open('/popup')")
        XCTAssertEqual(popup, "null")
        _ = await js(view, "document.querySelector('input').click()")
        let cancelled = await until { b.state(of: "a")?.title == "cancelled" }
        XCTAssertTrue(cancelled, "the file question was answered with no file")

        let signIn = await b.open("a", local.url("/login"))
        XCTAssertEqual(signIn, .loaded, "the page's own 401")
        let shown = await titled(b, "a", "sign in")
        XCTAssertTrue(shown)
        // Turning the question down makes WebKit ask once more; neither request carries a login.
        XCTAssertFalse(local.requests.contains { $0.head.lowercased().contains("authorization:") })
        XCTAssertEqual(local.saw("/popup"), 0)
        for path in ["/file", "/attached"] {
            let download = await b.open("a", local.url(path))
            XCTAssertEqual(download, .failed("blocked a download"), path)
        }
        window.contentView = nil
    }

    private final class Sender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }

    func testCertificatesGetTheSystemsCheckAndEveryOtherChallengeIsRejected() {
        let guardian = WebBlockGuard(kind: .internet), view = WKWebView()
        for (method, expected) in [(NSURLAuthenticationMethodServerTrust, URLSession.AuthChallengeDisposition.performDefaultHandling),
                                   (NSURLAuthenticationMethodClientCertificate, .rejectProtectionSpace), (NSURLAuthenticationMethodNTLM, .rejectProtectionSpace),
                                   (NSURLAuthenticationMethodNegotiate, .rejectProtectionSpace), (NSURLAuthenticationMethodHTTPBasic, .rejectProtectionSpace)] {
            let space = URLProtectionSpace(host: "page.example.test", port: 443, protocol: "https", realm: nil, authenticationMethod: method)
            let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                                                       failureResponse: nil, error: nil, sender: Sender())
            let got = WebBox<URLSession.AuthChallengeDisposition?>(nil), credential = WebBox<URLCredential?>(nil)
            guardian.webView(view, didReceive: challenge) { (got.value, credential.value) = ($0, $1) }
            XCTAssertEqual(got.value, expected, method)
            XCTAssertTrue(credential.value == nil)
        }
    }

    func testCameraAndMicrophoneAreDeniedAndTheViewIsClosedDown() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server()
        site.page("/start", "<script>webkit.messageHandlers.frame.postMessage(1)</script>")
        let control = UnprotectedPage(proxy: proxy.proxy)
        control.load(local.url("/start"))
        let there = await until { control.frame != nil }
        XCTAssertTrue(there)
        let frame = try XCTUnwrap(control.frame), guardian = WebBlockGuard(kind: .local)
        for type in [WKMediaCaptureType.camera, .microphone, .cameraAndMicrophone] {
            let got = WebBox<WKPermissionDecision?>(nil)
            guardian.webView(control.view, requestMediaCapturePermissionFor: frame.securityOrigin, initiatedByFrame: frame, type: type) { got.value = $0 }
            XCTAssertEqual(got.value, .deny)
        }
        control.end()

        let list = await WebRules(storageRoot: tempDir("rules")).list(for: .internet)
        let block = WebBlock(kind: .internet, rules: try XCTUnwrap(list), proxy: proxy.proxy), c = block.view.configuration
        XCTAssertFalse(c.allowsAirPlayForMediaPlayback)
        XCTAssertFalse(c.preferences.isElementFullscreenEnabled)
        XCTAssertEqual(c.mediaTypesRequiringUserActionForPlayback, .audio)
        XCTAssertFalse(block.view.isInspectable)
        XCTAssertFalse(block.view.allowsLinkPreview)
        XCTAssertFalse(c.websiteDataStore.isPersistent)
        XCTAssertEqual(c.websiteDataStore.proxyConfigurations.map(\.allowFailover), [false])
        block.close()
    }
}

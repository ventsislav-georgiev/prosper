import WebKit
import XCTest
@testable import ProsperWebBlock

/// #3350: a page of an ordinary block sees a browser without passkeys. No row may reach WebKit's own passkey code: a stand-in
/// of the row takes the place of WebKit's functions before our script runs, and each call of a page looks first that the
/// function is not WebKit's.
@MainActor final class WebNoPasskeyTests: WebBlockTestCase {
    private static let host = "https://shop.example"

    @MainActor private struct Room {
        let block: WebBlock, window: NSWindow
        var view: WebBlockView { block.view }
    }

    /// `reached` tells what came to the place of WebKit's own functions.
    private static let standIn = """
    (() => {
    if (window.reached) return;   // document.open runs it again in the same window
    window.reached = [];
    if (window.CredentialsContainer) for (const name of ['get', 'create']) CredentialsContainer.prototype[name] = function (o) {
      reached.push([name, this === navigator.credentials, o === Object(o) ? [String(o.publicKey), String(o.password), String(o.mediation)] : String(o)].flat().join(' '));
      return Promise.resolve('from WebKit');
    };
    })();
    """

    /// The checks of a page, `go`, which starts a call and keeps what came of it in `out`, and a good question.
    private static let helpers = """
    window.out = {};
    const names = ['PublicKeyCredential', 'AuthenticatorAttestationResponse', 'AuthenticatorAssertionResponse', 'AuthenticatorResponse'];
    const look = (w = window) => [...names.map(n => typeof w[n]), names.filter(n => n in w).length, typeof w.PublicKeyCredential?.isUserVerifyingPlatformAuthenticatorAvailable,
      typeof w.PublicKeyCredential?.isConditionalMediationAvailable, typeof w.navigator.credentials].join();
    const isWebKits = (w, name) => Function.prototype.toString.call(w.CredentialsContainer.prototype[name]).includes('[native code]');
    const go = (name, options, call = 'get', w = window) => {
      if (isWebKits(w, call)) { out[name] = "WebKit's own"; return; }
      out[name] = 'open';
      w.navigator.credentials[call](options).then(v => { out[name] = v; }, e => { out[name] = (e instanceof w.DOMException) + ' ' + (e?.name ?? String(e)); });
    };
    const asks = (more = {}) => ({publicKey: {challenge: new Uint8Array(32), rpId: 'shop.example', user: {id: new Uint8Array(8), name: 'a', displayName: 'a'},
      rp: {name: 'a'}, pubKeyCredParams: [{type: 'public-key', alg: -7}]}, ...more});
    const atStart = look();
    """
    private static let none = "undefined,undefined,undefined,undefined,0,undefined,undefined,object"
    private static let refused = "true NotSupportedError"

    /// `isBare`: without the script this is about.
    private func room(_ kind: WebBlockKind = .internet, strict: Bool = false, isBare: Bool = false, proxy: WebBlockProxy? = nil) async throws -> Room {
        let list = await WebRules(storageRoot: tempDir("rules")).list(for: kind)
        let block = WebBlock(kind: kind, rules: try XCTUnwrap(list), proxy: try proxy ?? server().proxy, strict: strict)
        let controller = block.view.configuration.userContentController, scripts = controller.userScripts.map { $0 }   // WebKit's own list goes on changing with the controller
        XCTAssertEqual(scripts.count { $0.source == WebNoPasskeyScript.source }, 1)
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: Self.standIn, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        for script in scripts where !isBare || script.source != WebNoPasskeyScript.source { controller.addUserScript(script) }
        addTeardownBlock { @MainActor in block.close() }
        return Room(block: block, window: hiddenWindow(block.view))
    }

    /// A made-up page with an https address and no server.
    private func load(_ r: Room, _ body: String = "", policy: String? = nil) async throws {
        let url = try XCTUnwrap(URL(string: Self.host + "/one"))
        var request = URLRequest(url: url)
        request.timeoutInterval = WebBlockGuard.appsTimeout   // the guard takes it for a load of the app
        let headers = ["Content-Type": "text/html"].merging(policy.map { ["Content-Security-Policy": $0] } ?? [:]) { $1 }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers))
        let html = "<!doctype html><title>one</title><body><script nonce=page>\(Self.helpers)</script>\(body)"
        r.view.loadSimulatedRequest(request, response: response, responseData: Data(html.utf8))
        let there = await until { r.view.title == "one" && !r.view.isLoading }
        XCTAssertTrue(there, "it did not load: \(r.block.address)")
    }

    private func run(_ r: Room, _ script: String, line: UInt = #line) async {
        do { _ = try await r.view.evaluateJavaScript(script + "; 0") } catch { XCTFail("\(error)", line: line) }
    }

    private func end(_ r: Room, _ name: String) async -> String {
        _ = await until(.seconds(8)) { !["open", "undefined"].contains(await js(r.view, "out['\(name)']")) }
        return await js(r.view, "out['\(name)']")
    }

    private func reached(_ r: Room) async -> String { await js(r.view, "reached.join('; ')") }

    func testAPageFindsNoPasskeysInAnOrdinaryBlock() async throws {
        let bare = try await room(isBare: true)
        try await load(bare)
        let had = await js(bare.view, "atStart")
        XCTAssertEqual(had, "function,function,function,function,4,function,function,object", "what WebKit tells a page without the script")
        for strict in [false, true] {
            let r = try await room(strict: strict)
            try await load(r)
            let has = await js(r.view, "atStart")
            XCTAssertEqual(has, Self.none, "strict \(strict)")
        }
    }

    func testAQuestionForAPasskeyIsRefusedAndNeverReachesWebKit() async throws {
        let r = try await room()
        try await load(r)
        await run(r, """
        for (const call of ['get', 'create']) {
          go(call, asks(), call); go(call + 'Null', {publicKey: null}, call); go(call + 'Both', asks({password: true}), call);
          go(call + 'Aborted', asks({signal: AbortSignal.abort('early')}), call);
        }
        go('conditional', asks({mediation: 'conditional', signal: new AbortController().signal})); go('silent', asks({mediation: 'silent'}));
        go('inherited', Object.create(asks())); go('frozen', Object.freeze(asks()));
        """)
        for name in ["get", "getNull", "getBoth", "getAborted", "create", "createNull", "createBoth", "createAborted", "conditional", "silent", "inherited", "frozen"] {
            let came = await end(r, name)
            XCTAssertEqual(came, Self.refused, name)
        }
        let all = await reached(r)
        XCTAssertEqual(all, "")
    }

    func testEveryOtherQuestionGoesToWebKit() async throws {
        let r = try await room()
        try await load(r)
        await run(r, """
        let turn = 0;
        go('password', {password: true, mediation: 'silent'}); go('nothing'); go('null', null); go('number', 7); go('empty', {}, 'create');
        go('late', {get publicKey() { return turn++ ? {} : undefined; }});
        """)
        for name in ["password", "nothing", "null", "number", "empty", "late"] {
            let came = await end(r, name)
            XCTAssertEqual(came, "from WebKit", name)
        }
        let all = await reached(r)
        XCTAssertEqual(all, ["get true undefined true silent", "get true undefined", "get true null", "get true 7", "create true undefined undefined undefined",
                             "get true undefined undefined undefined"].joined(separator: "; "), "a getter that gives one later gives WebKit none")
        let others = await js(r.view, "['store', 'preventSilentAccess'].map(n => isWebKits(window, n)).join()")
        XCTAssertEqual(others, "true,true", "left alone")
    }

    func testAPageWithAStrictPolicy() async throws {
        let r = try await room()
        try await load(r, "<script>window.isLoose = true</script>", policy: "default-src 'none'; script-src 'nonce-page'; require-trusted-types-for 'script'")
        let has = await js(r.view, "atStart")
        XCTAssertEqual(has, Self.none)
        await run(r, "go('get', asks()); go('create', asks(), 'create')")
        let came = [await end(r, "get"), await end(r, "create")], loose = await js(r.view, "window.isLoose"), all = await reached(r)
        XCTAssertEqual(came, [Self.refused, Self.refused])
        XCTAssertEqual(loose, "undefined", "the policy holds")
        XCTAssertEqual(all, "")
    }

    /// A page that wants the functions of a frame it makes itself.
    func testAFrameOfThePagesOwn() async throws {
        let r = try await room()
        try await load(r, "<iframe id=written srcdoc='<title>in</title>'></iframe><iframe id=boxed sandbox='allow-scripts allow-same-origin' srcdoc='<title>in</title>'></iframe>")
        let there = await until { await js(r.view, "['written', 'boxed'].map(i => document.getElementById(i).contentWindow.document.title).join()") == "in,in" }
        XCTAssertTrue(there)
        await run(r, """
        const make = src => { const f = document.createElement('iframe'); if (src) f.src = src; document.body.append(f); return f.contentWindow; };
        const all = {empty: make(), blank: make('about:blank'), written: document.getElementById('written').contentWindow, boxed: document.getElementById('boxed').contentWindow};
        window.looks = Object.entries(all).map(([k, w]) => k + ' ' + look(w)).join('; ');   // now, in the same turn
        for (const k in all) { go(k, asks(), 'get', all[k]); go(k + 'Create', asks(), 'create', all[k]); }
        window.first = (w => typeof w.PublicKeyCredential + ' ' + isWebKits(w, 'get'))(make('/other'));   // only looked at
        document.body.lastChild.remove();
        """)
        let looks = await js(r.view, "looks")
        XCTAssertEqual(looks, ["empty", "blank", "written", "boxed"].map { "\($0) \(Self.none)" }.joined(separator: "; "))
        for name in ["empty", "blank", "written", "boxed"] {
            let came = [await end(r, name), await end(r, name + "Create")]
            XCTAssertEqual(came, [Self.refused, Self.refused], name)
        }
        let all = await js(r.view, "[reached.length, ...['empty', 'blank', 'written', 'boxed'].map(k => all[k].reached?.length)].join()"), first = await js(r.view, "first")
        XCTAssertEqual(all, "0,0,0,0,0", "the stand-in was in each and not reached")
        print("WEB NO PASSKEY the first window of a frame with a source: \(first)")
    }

    /// Two origins of a server on this Mac, over https: 127.0.0.1 has a frame of localhost.
    func testAFrameOfAnotherOrigin() async throws {
        let all = try WebTestCertificate.all(), helpers = Self.helpers
        trusts(all.named)
        let site = try server(https: all.named) { r, done in
            let inner = "document.body.append(Object.assign(document.createElement('iframe'), {src: 'https://localhost:' + location.port + '/inner', allow: 'publickey-credentials-get *; publickey-credentials-create *'}))"
            let body = r.path == "/inner"
                ? "<script>\(helpers); go('get', asks()); go('create', asks(), 'create'); const t = setInterval(() => { if (out.get === 'open' || out.create === 'open') return; clearInterval(t); parent.postMessage([origin, isSecureContext, atStart, out.get, out.create, reached.length].join(' '), '*'); }, 10)</script>"
                : "<title>outer</title><body><script>onmessage = e => { window.told = e.data; }; \(inner)</script>"
            done(.init(type: "text/html", body: "<!doctype html>" + body))
        }
        let r = try await room(.local)
        let state = await r.block.load(try XCTUnwrap(URL(string: site.url("/outer"))), within: .seconds(15))
        XCTAssertEqual(state, .loaded)
        let came = await until { await js(r.view, "window.told") != "undefined" }, told = await js(r.view, "window.told")
        XCTAssertTrue(came)
        XCTAssertEqual(told, "https://localhost:\(site.port) true \(Self.none) \(Self.refused) \(Self.refused) 0")
    }

    /// The script runs a second time in the same window, over its own functions.
    func testDocumentOpen() async throws {
        let r = try await room()
        try await load(r)
        await run(r, "document.open(); document.write('<title>written</title>'); document.close(); go('get', asks()); go('password', {password: true})")
        let get = await end(r, "get"), password = await end(r, "password"), all = await reached(r), has = await js(r.view, "look()")
        XCTAssertEqual([get, password], [Self.refused, "from WebKit"])
        XCTAssertEqual(all, "get true undefined true undefined", "once, and no passkey")
        XCTAssertEqual(has, Self.none)
    }

    /// Over http a browser has no credentials at all.
    func testAPageThatIsNotSecure() async throws {
        let site = try server { r, done in done(.init(type: "text/html", body: "<!doctype html><title>plain</title><script>window.before = [typeof PublicKeyCredential, typeof navigator.credentials].join()</script>")) }
        let r = try await room(proxy: site.proxy)
        let state = await r.block.load(try XCTUnwrap(URL(string: Self.internet + "/plain")), within: .seconds(15))
        XCTAssertEqual(state, .loaded)
        let before = await js(r.view, "[isSecureContext, before].join()")
        XCTAssertEqual(before, "false,undefined,undefined")
        await run(r, WebNoPasskeyScript.source)   // an error of it would come out here
    }
}

import CryptoKit
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #3252: a page of a block made for a sign-in asks for a passkey, and Prosper takes the question. The pages are made up and
/// have an https address with no server (`loadSimulatedRequest`). No row may reach WebKit's own passkey code: each call of a
/// page looks first whether the function is ours.
final class WebPasskeysTests: WebBlockTestCase {
    private typealias S = PasskeySample

    /// Who gets the questions.
    @MainActor private final class Phone {
        var questions: [WebPasskeyQuestion] = [], ended: [(id: UUID, why: WebPasskeyEnd)] = []
        var ends: [WebPasskeyEnd] { ended.map(\.why) }
    }
    @MainActor private struct Room {
        let block: WebBlock, phone: Phone, signIn: WebSignIn?, window: NSWindow
        var view: WebBlockView { block.view }
        var passkeys: WebPasskeys { get throws { try XCTUnwrap(block.passkeys) } }
    }

    private func room(left: Duration = .seconds(300), isSignIn: Bool = true) async throws -> Room {
        let list = await WebRules(storageRoot: tempDir("rules")).list(for: .internet), phone = Phone()
        let signIn = isSignIn ? WebSignIn(hosts: S.hosts, ends: .now + left, asks: { phone.questions.append($0) }, ended: { phone.ended.append(($0, $1)) }) : nil
        let block = WebBlock(kind: .internet, rules: try XCTUnwrap(list), proxy: try server().proxy, signIn: signIn)
        let room = Room(block: block, phone: phone, signIn: signIn, window: hiddenWindow(block.view))
        addTeardownBlock { @MainActor in block.close() }
        return room
    }

    /// `go` starts a call and keeps what came of it in `out`; `asks` is a good question.
    private static let helpers = """
    window.out = {}; window.kept = {};
    const bytes = (n, first = 1) => Uint8Array.from({length: n}, (_, i) => first + i);
    const isOurs = (w, name) => !Function.prototype.toString.call(w.CredentialsContainer.prototype[name]).includes('[native code]');
    const go = (name, options, call = 'get', w = window) => {
      if (!isOurs(w, call)) { out[name] = 'NOT OURS'; return; }
      out[name] = 'open';
      w.navigator.credentials[call](options).then(v => { kept[name] = v; out[name] = v === null ? 'null' : 'key'; }, e => { out[name] = e?.name ?? String(e); kept[name] = e; });
    };
    const asks = (more = {}) => ({publicKey: {challenge: bytes(32), rpId: 'shop.example', ...more}});
    const tell = message => webkit.messageHandlers.passkeys.postMessage(message);
    """

    /// Another document each time, also at the same address.
    private func load(_ r: Room, _ title: String = "one", host: String = S.host, _ body: String = "") async throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://\(host)/\(title)")))
        request.timeoutInterval = WebBlockGuard.appsTimeout   // the guard takes it for a load of the app
        r.view.loadSimulatedRequest(request, responseHTML: "<!doctype html><title>\(title)</title><body><script>\(Self.helpers)</script>\(body)")
        let there = await until { r.view.title == title && !r.view.isLoading && r.block.address == "https://\(host)" }
        XCTAssertTrue(there, "\(title) did not load: \(r.block.address)")
    }

    private func run(_ r: Room, _ script: String) async {
        do { _ = try await r.view.evaluateJavaScript(script + "; 0") } catch { XCTFail("\(script): \(error)") }
    }

    /// What came of a call, once it is over.
    private func end(_ r: Room, _ name: String, line: UInt = #line) async -> String {
        _ = await until(.seconds(8)) { await js(r.view, "out['\(name)']") != "open" }
        return await js(r.view, "out['\(name)']")
    }

    private func asked(_ r: Room, _ count: Int = 1, line: UInt = #line) async throws -> WebPasskeyQuestion {
        let came = await until(.seconds(8)) { r.phone.questions.count >= count }
        XCTAssertTrue(came, "question \(count) did not come", line: line)
        return try XCTUnwrap(r.phone.questions.last, line: line)
    }

    /// As a phone would answer; the signature has only its form.
    private func raw(_ ask: PasskeyAsk, challenge: Data? = nil) -> PasskeyAnswer.Raw {
        let client = #"{"type":"webauthn.get","challenge":"\#(S.text(challenge ?? ask.challenge))","origin":"https://\#(ask.host)","crossOrigin":false}"#
        return .init(keyId: ask.keyIds.first ?? S.bytes(20), clientDataJSON: Data(client.utf8),
                     authenticatorData: Data(SHA256.hash(data: Data(ask.rpId.utf8))) + [0x1D, 0, 0, 0, 0],
                     signature: Data([0x30, 6, 2, 1, 1, 2, 1, 1]), userHandle: S.bytes(16, 250))
    }

    /// A question given straight to the native end, with the origin WebKit would name. `replies` gets every answer to it.
    @MainActor private final class Replies {
        var all: [[String: String]?] = [], times: [ContinuousClock.Instant] = []
        let start = ContinuousClock.now
        func add(_ reply: [String: String]?) { all.append(reply); times.append(.now) }
    }
    private func sends(_ r: Room, _ message: Any, from origin: PasskeyAsk.Origin = S.origin()) throws -> Replies {
        let replies = Replies()
        try r.passkeys.takes(message, from: origin) { replies.add($0) }
        return replies
    }
    private func message(_ name: String = "a", _ change: [String: Any?] = [:]) -> [String: Any] {
        S.message(change.merging(["op": "get", "n": name]) { old, _ in old })
    }

    // MARK: what a page sees

    func testAPageGetsTheAnswerToItsQuestion() async throws {
        let r = try await room()
        try await load(r)
        await run(r, """
        const large = new Uint8Array(100).fill(9); large.set(bytes(32), 7);
        const id = bytes(20);
        go('a', asks({challenge: large.subarray(7, 39), allowCredentials: [{type: 'public-key', id: new DataView(id.buffer)}, {type: 'other', id}],
                      timeout: 600000, extensions: {appid: 'https://shop.example', prf: {}}}));
        large.fill(0); id.fill(0);
        """)
        let q = try await asked(r)
        XCTAssertEqual(q.ask.challenge, S.bytes(32), "the bytes of the call, not of now, and only the part the view shows")
        XCTAssertEqual(q.ask.keyIds, [S.bytes(20)])
        XCTAssertEqual([q.ask.host, q.ask.rpId], [S.host, "shop.example"])
        XCTAssertEqual(q.answer(raw(q.ask)), .taken)
        let came = await end(r, "a")
        XCTAssertEqual(came, "key")
        let user = await js(r.view, "JSON.stringify([...new Uint8Array(kept.a.response.userHandle)])")
        XCTAssertEqual(user, "[" + S.bytes(16, 250).map(String.init).joined(separator: ",") + "]")
        let client = await js(r.view, "new TextDecoder().decode(kept.a.response.clientDataJSON)")
        XCTAssertEqual(client, String(decoding: raw(q.ask).clientDataJSON, as: UTF8.self))
        let form = await js(r.view, """
        JSON.stringify([kept.a instanceof PublicKeyCredential, kept.a.response instanceof AuthenticatorAssertionResponse, kept.a.type, kept.a.id, kept.a.rawId.byteLength,
          kept.a.response.authenticatorData.byteLength, kept.a.response.signature.byteLength, kept.a.getClientExtensionResults(), kept.a.toJSON().id])
        """)
        XCTAssertEqual(form, #"[true,true,"public-key","\#(S.text(S.bytes(20)))",20,37,8,{},"\#(S.text(S.bytes(20)))"]"#)
        XCTAssertEqual(r.phone.ends, [.answered])
    }

    /// What the page leaves out is left out of the message: an rpId, a list or a time of null would be refused.
    func testAQuestionWithOnlyAChallenge() async throws {
        let r = try await room()
        try await load(r)
        await run(r, "go('a', {publicKey: {challenge: bytes(32).buffer}})")
        let q = try await asked(r)
        XCTAssertEqual(q.ask.rpId, S.host)
        XCTAssertTrue(q.ask.keyIds.isEmpty)
        XCTAssertGreaterThan(q.ask.seconds, 200, "without a wish it is the time of the sign-in")
    }

    func testEveryOtherCallHasItsOwnEndAndIsNoQuestion() async throws {
        let r = try await room()
        try await load(r)
        await run(r, """
        const c = new AbortController();
        go('silent', {...asks(), mediation: 'silent'});
        go('conditional', {...asks(), mediation: 'conditional', signal: c.signal});
        go('none', {}); go('nothing'); go('password', {password: true}); go('digital', {digital: {requests: []}});
        go('create', asks(), 'create'); go('createEmpty', undefined, 'create'); go('store', {}, 'store');
        go('mediation', {...asks(), mediation: 'other'}); go('noChallenge', {publicKey: {}}); go('nullList', asks({allowCredentials: null}));
        go('otherKeys', asks({allowCredentials: [{type: 'other', id: bytes(20)}]}));
        go('long', asks({challenge: new Uint8Array(1025)})); go('rpId', asks({rpId: 'other.test'})); go('emptyRpId', asks({rpId: ''}));
        """)
        for (name, want) in [("silent", "null"), ("none", "NotSupportedError"), ("nothing", "NotSupportedError"), ("password", "NotSupportedError"),
                             ("digital", "NotSupportedError"), ("create", "NotAllowedError"), ("createEmpty", "NotAllowedError"), ("store", "NotSupportedError"),
                             ("mediation", "TypeError"), ("noChallenge", "TypeError"), ("nullList", "TypeError"), ("otherKeys", "NotAllowedError"),
                             ("long", "NotAllowedError"), ("rpId", "SecurityError"), ("emptyRpId", "SecurityError")] {
            let came = await end(r, name)
            XCTAssertEqual(came, want, name)
        }
        let waits = await js(r.view, "out.conditional")
        XCTAssertEqual(waits, "open")
        await run(r, "c.abort('enough')")
        let over = await end(r, "conditional")
        XCTAssertEqual(over, "enough")
        await run(r, "PublicKeyCredential.isConditionalMediationAvailable().then(v => { out.is = String(v); })")
        let isThere = await until { await js(r.view, "out.is") == "false" }
        XCTAssertTrue(isThere)
        let signals = await js(r.view, "['signalUnknownCredential', 'signalAllAcceptedCredentials', 'signalCurrentUserDetails'].filter(k => k in PublicKeyCredential).length")
        XCTAssertEqual(signals, "0")
        XCTAssertTrue(r.phone.questions.isEmpty)
        let words = await js(r.view, "Object.values(kept).map(e => String(e?.message)).join()")
        XCTAssertFalse(words.contains("shop.example") || words.contains("other.test") || words.contains(S.text(S.bytes(32))), words)
    }

    func testASubFrameIsRefused() async throws {
        let r = try await room()
        try await load(r, "one", "<iframe id=f srcdoc='<title>in</title>'></iframe>")
        let there = await until { await js(r.view, "document.getElementById('f').contentWindow.document.title") == "in" }
        XCTAssertTrue(there)
        await run(r, """
        const f = document.getElementById('f').contentWindow;
        go('frame', asks(), 'get', f); go('frameCreate', asks(), 'create', f);
        f.webkit.messageHandlers.passkeys.postMessage({op: 'get', n: 'x', challenge: 'A'.repeat(43)}).then(v => { out.straight = v.no; });
        """)
        for name in ["frame", "frameCreate"] {
            let came = await end(r, name)
            XCTAssertEqual(came, "NotAllowedError", name)
        }
        let straight = await until { await js(r.view, "out.straight") == "NotAllowedError" }
        XCTAssertTrue(straight)
        XCTAssertTrue(r.phone.questions.isEmpty)
    }

    func testAnAbortBeforeAndDuringTheCall() async throws {
        let r = try await room()
        try await load(r)
        await run(r, "go('before', {...asks(), signal: AbortSignal.abort('early')}); const c = new AbortController(); go('a', {...asks(), signal: c.signal})")
        let q = try await asked(r), before = await end(r, "before")
        XCTAssertEqual(before, "early")
        await run(r, "c.abort('changed my mind')")
        let during = await end(r, "a")
        XCTAssertEqual(during, "changed my mind")
        let told = await until { r.phone.ends == [.stopped] }
        XCTAssertTrue(told)
        XCTAssertEqual(q.answer(raw(q.ask)), .gone)
        XCTAssertEqual(r.phone.questions.count, 1, "the one before the call never came")
        await run(r, "go('b', asks())")
        let next = try await asked(r, 2)
        XCTAssertEqual(next.answer(raw(next.ask)), .taken)
        let came = await end(r, "b")
        XCTAssertEqual(came, "key", "the next question works")
    }

    /// The script runs a second time in the same window, and the page's listeners are gone.
    func testDocumentOpenDuringAQuestion() async throws {
        let r = try await room()
        try await load(r)
        await run(r, "go('a', asks()); document.open(); document.write('<title>written</title>'); document.close()")
        let q = try await asked(r)
        await run(r, "go('b', asks())")
        let second = await end(r, "b")
        XCTAssertEqual(second, "NotAllowedError", "one is open, and the function is still ours")
        XCTAssertTrue(r.phone.ended.isEmpty)
        try await load(r, "two")
        XCTAssertEqual(r.phone.ends, [.left])
        XCTAssertEqual(q.answer(raw(q.ask)), .gone)
    }

    /// The page can call the handler itself.
    func testMessagesSentStraightToTheHandler() async throws {
        let r = try await room()
        try await load(r)
        await run(r, """
        const loop = []; loop.push(loop, loop); const wide = []; for (let i = 0; i < 5000; i++) wide.push(wide);
        const inside = {op: 'get', n: 'a', challenge: loop}, good = {op: 'get', n: 'a', challenge: 'A'.repeat(43)};
        let deep = []; for (let i = 0; i < 3000; i++) deep = [deep];
        const bad = [loop, wide, deep, inside, {...good, allow: wide}, {...good, challenge: deep}, null, 7, 'get', [], {}, {op: 'get'}, {...good, op: 7}, {...good, op: 'other'},
          {...good, n: 7}, {...good, n: ''}, {...good, n: 'n'.repeat(65)}, {...good, n: null}, {...good, challenge: null}, {...good, challenge: 'AAAA'}, {...good, challenge: 'A'.repeat(42) + '='},
          {...good, allow: null}, {...good, allow: 'AAAA'}, {...good, allow: [7]}, {...good, allow: ['']}, {...good, allow: Array(65).fill('AAAA')},
          {...good, timeout: null}, {...good, timeout: 'x'}, {...good, timeout: true}, {...good, more: 'x'.repeat(70000)}];
        const names = [{...good, rpId: null}, {...good, rpId: 7}, {...good, rpId: 'evil.test'}, {...good, rpId: 'example'}];
        window.want = bad.length; window.wantNames = names.length; window.got = []; window.gotNames = [];
        for (const m of bad) tell(m).then(v => got.push(v?.no), e => got.push('threw'));
        for (const m of names) tell(m).then(v => gotNames.push(v?.no), e => gotNames.push('threw'));
        """)
        let all = await until { await js(r.view, "got.length === want && gotNames.length === wantNames") == "true" }
        XCTAssertTrue(all)
        let got = await js(r.view, "[...new Set(got)].join()"), names = await js(r.view, "[...new Set(gotNames)].join()")
        XCTAssertEqual([got, names], ["NotAllowedError", "SecurityError"])
        XCTAssertTrue(r.phone.questions.isEmpty)
        // A lie about where it comes from changes nothing, and a time that is no number is only a wish.
        await run(r, "tell({...good, origin: 'https://other.test', host: 'other.test', isMainFrame: false, timeout: NaN})")
        let q = try await asked(r)
        XCTAssertEqual([q.ask.host, q.ask.rpId], [S.host, S.host])
        XCTAssertEqual(q.ask.seconds, 180)
    }

    // MARK: the native end

    /// Where a question comes from is WebKit's word: a frame, another scheme, port or host gets nothing.
    func testTheOriginIsWebKitsAndThePageOnScreen() async throws {
        let r = try await room()
        try await load(r)
        let others = [S.origin(main: false), S.origin(scheme: "http"), S.origin(port: 8443), S.origin("evil.test"), S.origin(""),
                      S.origin("shop.example"), S.origin("other.test")]   // the last two are listed, but not the page on screen
        for origin in others {
            let replies = try sends(r, message("a", ["rpId": nil]), from: origin), came = await until { !replies.all.isEmpty }
            XCTAssertTrue(came)
            XCTAssertEqual(replies.all, [["no": "NotAllowedError"]], origin.host)
        }
        XCTAssertTrue(r.phone.questions.isEmpty)
    }

    func testOneQuestionAtATimeAndFiveInASignIn() async throws {
        let r = try await room()
        try await load(r)
        for n in 1...WebSignIn.most {
            let first = try sends(r, message("q\(n)")), q = try await asked(r, n), second = try sends(r, message("other\(n)"))
            let refused = await until { !second.all.isEmpty }
            XCTAssertTrue(refused)
            XCTAssertEqual(second.all, [["no": "NotAllowedError"]])
            XCTAssertTrue(first.all.isEmpty, "the open one goes on")
            XCTAssertEqual(q.answer(raw(q.ask)), .taken)
            XCTAssertNotNil(first.all.compactMap { $0?["sig"] }.last)
        }
        let sixth = try sends(r, message("sixth")), refused = await until { !sixth.all.isEmpty }
        XCTAssertTrue(refused)
        XCTAssertEqual(sixth.all, [["no": "NotAllowedError"]])
        XCTAssertEqual(r.phone.questions.count, WebSignIn.most, "a second one at the same time does not count")
        XCTAssertEqual(Set(r.phone.questions.map(\.id)).count, WebSignIn.most)
    }

    /// Two questions with the same content: only the id tells them apart.
    func testAnAnswerIsTakenOnceAndOnlyForItsOwnQuestion() async throws {
        let r = try await room()
        try await load(r)
        let first = try sends(r, message("a")), q1 = try await asked(r)
        XCTAssertEqual(q1.answer(raw(q1.ask, challenge: S.bytes(32, 7))), .wrong(.challenge))
        XCTAssertTrue(first.all.isEmpty && r.phone.ended.isEmpty, "a wrong answer leaves it open")
        XCTAssertEqual(q1.answer(raw(q1.ask)), .taken)
        XCTAssertEqual(q1.answer(raw(q1.ask)), .gone)
        let second = try sends(r, message("b")), q2 = try await asked(r, 2)
        XCTAssertEqual(q1.ask, q2.ask)
        XCTAssertEqual(q1.answer(raw(q1.ask)), .gone, "an answer for the question before")
        q1.refuse()
        let late = try sends(r, ["op": "stop", "n": "a"])
        XCTAssertEqual(late.all, [nil])
        XCTAssertTrue(second.all.isEmpty, "a late stop does not end a newer question")
        XCTAssertEqual(r.phone.ends, [.answered])
        XCTAssertEqual(q2.answer(raw(q2.ask)), .taken)
        XCTAssertEqual([first.all.count, second.all.count], [1, 1])
        XCTAssertEqual(r.phone.ended.map(\.id), [q1.id, q2.id])
    }

    /// Each end: the reply handler once, whoever took it once, and an answer after it changes nothing.
    func testEveryEndIsToldOnce() async throws {
        let ends: [(String, WebPasskeyEnd, @MainActor (Room) async throws -> Void)] = [
            ("reload", .left, { try await self.load($0) }),
            ("another page", .left, { try await self.load($0, "two", host: "shop.example") }),
            ("stopped", .stopped, { $0.block.stop() }),
            ("closed", .left, { $0.block.close() }),
            ("the proxy ended", .left, { $0.block.proxyDied() }),
            ("crash", .left, { _ = WebEndedViews.endProcess(of: $0.view) }),
            ("the page's stop", .stopped, { _ = try self.sends($0, ["op": "stop", "n": "a"]) }),
            ("no", .refused, { $0.phone.questions.last?.refuse() }),
        ]
        for (name, why, ends) in ends {
            let r = try await room()
            try await load(r)
            let replies = try sends(r, message("a")), q = try await asked(r)
            try await ends(r)
            let over = await until { !replies.all.isEmpty && !r.phone.ended.isEmpty }
            XCTAssertTrue(over, name)
            XCTAssertEqual(q.answer(raw(q.ask)), .gone, name)
            q.refuse()
            r.block.close()
            try? await Task.sleep(for: WebPasskeys.wait + .milliseconds(100))
            XCTAssertEqual(replies.all, [["no": "NotAllowedError"]], name)
            XCTAssertEqual(r.phone.ends, [why], name)
            XCTAssertEqual(r.phone.ended.last?.id, q.id, name)
        }
    }

    func testAQuestionEndsAtItsTime() async throws {
        let r = try await room(left: .seconds(8))
        try await load(r)
        let replies = try sends(r, message("a")), q = try await asked(r)
        XCTAssertLessThanOrEqual(q.ask.seconds, 8)
        let over = await until { r.phone.ends == [.timeOver] && !replies.all.isEmpty }
        XCTAssertTrue(over)
        XCTAssertEqual(q.answer(raw(q.ask)), .gone)
        let late = try sends(r, message("b")), refused = await until { !late.all.isEmpty }
        XCTAssertTrue(refused)
        XCTAssertEqual(replies.all + late.all, [["no": "NotAllowedError"], ["no": "NotAllowedError"]])
        XCTAssertEqual(r.phone.questions.count, 1, "nothing is asked after the sign-in's end")
    }

    /// Nothing tells a page whether the person, the phone or a check said no.
    func testEveryRefusalComesAfterTheSameWait() async throws {
        let r = try await room()
        try await load(r)
        let open = try sends(r, message("a")), q = try await asked(r)
        let rows = [("busy", try sends(r, message("b"))), ("challenge", try sends(r, message("c", ["challenge": "AAAA"]))), ("create", try sends(r, ["op": "create", "n": "d"])),
                    ("frame", try sends(r, message("e"), from: S.origin(main: false))), ("shape", try sends(r, 7))]
        q.refuse()
        let said = ContinuousClock.now, all = await until { rows.allSatisfy { !$0.1.all.isEmpty } && !open.all.isEmpty }
        XCTAssertTrue(all)
        for (name, replies) in rows {
            XCTAssertEqual(replies.all, [["no": "NotAllowedError"]], name)
            XCTAssertGreaterThanOrEqual((replies.times.first ?? replies.start) - replies.start, WebPasskeys.wait, name)
        }
        XCTAssertEqual(open.all, [["no": "NotAllowedError"]])
        XCTAssertGreaterThanOrEqual((open.times.first ?? said) - said, WebPasskeys.wait - .milliseconds(20))
    }

    /// The page's promise is over while the refusal still waits, and the block goes: WebKit raises when the handler is dropped.
    func testABlockClosedWhileARefusalWaits() async throws {
        let r = try await room()
        try await load(r)
        await run(r, "go('a', asks())")
        let q = try await asked(r)
        let replies = try sends(r, message("b"))
        q.refuse()
        r.block.close()
        let all = await until { !replies.all.isEmpty }
        XCTAssertTrue(all)
        try? await Task.sleep(for: WebPasskeys.wait)
        XCTAssertEqual(replies.all.count, 1)
        XCTAssertEqual(r.phone.ends, [.refused])
    }

    // MARK: another view on the same controller (#3260)

    func testAnotherViewOfTheControllerNeitherAsksNorStops() async throws {
        let r = try await room(), other = WebBlockView(guardian: r.view.guardian, configuration: r.view.configuration), quiet = WebQuietGuard()
        other.navigationDelegate = quiet
        r.window.contentView?.addSubview(other)
        addTeardownBlock { @MainActor in
            other.removeFromSuperview()
            if other.awaitsScreenTime { WebEndedViews.hold(other) }
        }
        try await load(r)
        other.loadSimulatedRequest(URLRequest(url: try XCTUnwrap(URL(string: "https://\(S.host)/one"))),
                                   responseHTML: "<!doctype html><title>other</title><body><script>\(Self.helpers)</script>")
        let there = await until { other.title == "other" && !other.isLoading }
        XCTAssertTrue(there)

        func tells(_ view: WebBlockView, _ name: String, _ message: [String: Any]) async throws {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)
            _ = try await view.evaluateJavaScript("out.\(name) = 'open'; tell(\(text)).then(v => { out.\(name) = JSON.stringify(v); }, e => { out.\(name) = 'error ' + e; }); 0")
        }
        func came(_ view: WebBlockView, _ name: String) async -> String {
            _ = await until { await js(view, "out.\(name)") != "open" }
            return await js(view, "out.\(name)")
        }
        let no = #"{"no":"NotAllowedError"}"#, start = ContinuousClock.now
        try await tells(other, "asked", message("a"))
        let refused = await came(other, "asked")
        XCTAssertEqual(refused, no)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, WebPasskeys.wait, "as every refusal")
        XCTAssertTrue(r.phone.questions.isEmpty)
        XCTAssertEqual(r.signIn?.asked, 0)

        try await tells(r.view, "asked", message("a"))
        let q = try await asked(r)
        try await tells(other, "stopped", ["op": "stop", "n": "a"])
        let stop = await came(other, "stopped")
        XCTAssertEqual(stop, no)
        XCTAssertTrue(r.phone.ends.isEmpty, "the question of the page is still open")
        XCTAssertEqual(q.answer(raw(q.ask)), .taken)
        let answer = await came(r.view, "asked"), others = await js(other, "out.asked")
        XCTAssertTrue(answer.contains(#""sig""#), answer)
        XCTAssertEqual(others, no)
        XCTAssertEqual(r.phone.ends, [.answered])
    }

    // MARK: only there, and nothing written down

    func testABlockWithoutASignInHasNothingOfThis() async throws {
        let plain = try await room(isSignIn: false), signIn = try await room()
        func scripts(_ r: Room) -> [String] { r.view.configuration.userContentController.userScripts.map(\.source) }
        XCTAssertNil(plain.block.passkeys)
        XCTAssertEqual(scripts(signIn).filter { $0 != WebPasskeyScript.source }, scripts(plain).filter { $0 != WebNoPasskeyScript.source })
        XCTAssertEqual([signIn, plain].map { r in [WebPasskeyScript.source, WebNoPasskeyScript.source].map { s in scripts(r).count { $0 == s } } }, [[1, 0], [0, 1]], "each has its own and not the other's")
        try await load(plain)
        try await load(signIn)
        let look = "[isOurs(window, 'get'), isOurs(window, 'create'), typeof PublicKeyCredential, !!window.webkit?.messageHandlers?.passkeys].join()"
        let without = await js(plain.view, look), with = await js(signIn.view, look)
        XCTAssertEqual([without, with], ["true,true,undefined,false", "true,true,function,true"])
    }

    /// sec-1: with one of these the system would give a page of any block the person's own passkeys.
    func testTheAppAsksForNoPasskeysOfItsOwn() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("scripts/Prosper.entitlements"))
        let keys = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]).keys
        XCTAssertTrue(keys.contains("com.apple.security.device.audio-input"), "the right file")
        XCTAssertFalse(keys.contains("com.apple.developer.web-browser.public-key-credential"))
        XCTAssertFalse(keys.contains("com.apple.developer.associated-domains"))
    }

    func testNothingOfAQuestionIsWrittenOut() async throws {
        let r = try await room()
        try await load(r)
        _ = try sends(r, message("a"))
        let q = try await asked(r)
        var out = "\(q) \(String(reflecting: q)) \(String(describing: r.signIn))"
        dump(q, to: &out)
        for part in Mirror(reflecting: try r.passkeys).children where part.label != "view" { dump(part.value, to: &out) }
        dump(r.signIn, to: &out)
        XCTAssertTrue(out.contains("challenge: 32"), out)
        for word in [S.host, "shop.example", "other.test", S.text(S.bytes(32)), S.text(S.bytes(20))] { XCTAssertFalse(out.contains(word), word) }
    }
}

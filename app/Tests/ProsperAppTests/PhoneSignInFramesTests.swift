import CryptoKit
import Network
import os.log
import ProsperControl
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperWebBlock

/// #3254: frame 0x36, byte for byte into a connection and out of it. The requests are the real ones over a made-up clock and page
/// (SignInRig); nothing is sent, and the Mac's real sign-ins are never asked.
@MainActor final class PhoneSignInFramesTests: XCTestCase {
    private typealias S = PasskeySample

    private static let phone = TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone")
    private static let other = TailscaleNode(userID: 1, nodeID: "n-other", name: "ipad")

    /// One connection and what it sent.
    private final class Line: @unchecked Sendable {
        let conn: DchConnection, queue = DispatchQueue(label: "test.signin")
        private let lock = NSLock()
        private var sent: [Data] = [], ended = 0
        var frames: [Data] { lock.withLock { sent } }
        var closes: Int { lock.withLock { ended } }

        init(_ listener: DchListenerKind, _ node: TailscaleNode?, _ signIn: DchSignIn?) {
            final class Box: @unchecked Sendable { weak var line: Line? }
            let box = Box()
            conn = DchConnection(conn: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), listener: listener, queue: queue,
                                 log: Logger(subsystem: "test", category: "dch"), onClose: { _ in box.line?.add(nil) })
            conn.sendOverride = { box.line?.add($0) }
            conn.listSessions = { [] }
            conn.clipboard.enabled = { false }
            conn.commands.enabled = { false }
            conn.node = node
            conn.signIn = signIn
            box.line = self
        }
        private func add(_ frame: Data?) { lock.withLock { if let frame { sent.append(frame) } else { ended += 1 } } }
        func takes(_ bytes: Data) { queue.sync { conn.ingest(bytes) } }
        func cut() { queue.sync { conn.close() } }
    }

    /// The page's end of a question, without a page.
    private final class Home: WebPasskeyHome {
        let ask: PasskeyAsk, signIn: WebSignIn
        var got: [PasskeyAnswer.Raw] = []
        init(_ ask: PasskeyAsk, _ signIn: WebSignIn) { (self.ask, self.signIn) = (ask, signIn) }
        func answer(_ id: UUID, _ raw: PasskeyAnswer.Raw) -> WebPasskeyQuestion.Taken {
            do throws(PasskeyAnswer.Refusal) { _ = try PasskeyAnswer(raw, for: ask) } catch { return .wrong(error) }
            got.append(raw)
            signIn.ended(id, .answered)
            return .taken
        }
        func refuse(_ id: UUID) { signIn.ended(id, .refused) }
    }

    private let rig = SignInRig()
    private var recorded: Set<String> = ["n-phone"], turnedOff = 0, lines: [Line] = [], homes: [Home] = []

    override func tearDown() async throws {
        for line in lines { line.cut() }
        lines = []
    }

    private var signIn: DchSignIn {
        DchSignIn(mayAnswer: { [unowned self] in recorded.contains($0.nodeID) }, isOn: { [unowned self] in rig.isOn },
                  turnOff: { [unowned self] in turnedOff += 1 }, engine: { [unowned self] in rig.signIns })
    }
    private func line(_ node: TailscaleNode? = phone, on listener: DchListenerKind = .tls, isInTheBuild: Bool = true) -> Line {
        let line = Line(listener, node, isInTheBuild ? signIn : nil)
        lines.append(line)
        return line
    }

    private static func frame(_ fields: [String: Any]) -> Data { DchFrame.encode(DchFrame.signIn, json: ["v": 1].merging(fields) { $1 }) }
    private static func json(_ frame: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: frame.dropFirst(5))) as? [String: Any] ?? [:] }

    /// The one reply on a connection of its own.
    private func ask(_ fields: [String: Any], from node: TailscaleNode? = phone, at: UInt = #line) async -> [String: Any] {
        await ask(raw: Self.frame(fields), from: node, at: at)
    }
    private func ask(raw: Data, from node: TailscaleNode? = phone, at: UInt = #line) async -> [String: Any] {
        let line = line(node)
        line.takes(raw)
        await rig.until({ !line.frames.isEmpty }, line: at)
        XCTAssertEqual(line.frames.count, 1, line: at)
        guard let first = line.frames.first else { return [:] }
        let fields = Self.json(first)
        XCTAssertEqual(first.first, fields["code"] == nil ? DchFrame.ok : DchFrame.error, line: at)
        return fields
    }
    private func code(_ fields: [String: Any], from node: TailscaleNode? = phone, at: UInt = #line) async -> String {
        await ask(fields, from: node, at: at)["code"] as? String ?? "none"
    }

    private static let target: [String: Any] = ["name": "work-vault", "start": "https://shop.example/ui/", "sites": ["shop.example", "login.shop.example"],
                                                "signin": ["other.test"], "parts": ["cdn.example"], "strict": false]
    /// The block's page asks, and this answers for the page.
    @discardableResult private func question() throws -> (q: String, home: Home) {
        let signIn = try XCTUnwrap(rig.starts.last).signIn, id = UUID(), home = Home(try S.ask(), signIn)
        homes.append(home)
        signIn.asks(WebPasskeyQuestion(id: id, ask: home.ask, home: home))
        return ("q-" + id.uuidString.lowercased(), home)
    }
    private func answer(_ id: String, _ q: String, challenge: Data = S.bytes(32), _ more: [String: Any] = [:]) -> [String: Any] {
        let client = #"{"type":"webauthn.get","challenge":"\#(S.text(challenge))","origin":"https://\#(S.host)","crossOrigin":false}"#
        let data = Data(SHA256.hash(data: Data("shop.example".utf8))) + [0x1D, 0, 0, 0, 0]
        return ["do": "answer", "id": id, "q": q, "key": S.text(S.bytes(20)), "clientDataJSON": S.text(Data(client.utf8)), "authenticatorData": S.text(data),
                "signature": S.text(Data([0x30, 68]) + S.bytes(68)), "userHandle": S.text(S.bytes(16))].merging(more) { $1 }
    }

    // MARK: who is let in

    func testOnThePlainListenerItIsATypeNobodyKnows() async throws {
        let request = try rig.ask()
        for (listener, isInTheBuild) in [(DchListenerKind.plain, true), (.tls, false)] {
            let line = line(on: listener, isInTheBuild: isInTheBuild), what = "\(listener) \(isInTheBuild)"
            line.takes(Self.frame(["do": "refuse", "id": request.id]) + DchFrame.encode(DchFrame.list, []))
            await rig.until { !line.frames.isEmpty }
            XCTAssertEqual(line.frames, [DchFrame.encode(DchFrame.listResp, Array("[]".utf8))], what)
            line.takes(Data([DchFrame.signIn, 0, 1, 0, 1]))
            XCTAssertEqual(line.closes, 0, "\(what): the size rule of the frame is not said there either")
        }
        XCTAssertEqual(request.state, .waiting)
        XCTAssertFalse(WebSignIns.hasPhoneFrames, "nothing is turned on in this step")
    }

    /// Each request, from each peer that is not let in: `off`, and nothing happens. Also what is no request at all.
    func testEverybodyElseGetsOffForEverything() async throws {
        let request = try await rig.page(), q = try question().q
        let all: [[String: Any]] = [["do": "list"], ["do": "open", "id": request.id, "target": Self.target], ["do": "wait", "id": request.id],
                                    answer(request.id, q), ["do": "refuse", "id": request.id], ["do": "end", "all": true], ["do": "switch", "on": false],
                                    ["do": "switch", "on": true], ["do": "what"], ["v": 9, "do": "list"]]
        func off(_ node: TailscaleNode?, _ why: String) async {
            for fields in all {
                let reply = await ask(fields, from: node)
                XCTAssertEqual(reply["code"] as? String, "off", "\(why): \(fields["do"] ?? "")")
                XCTAssertEqual(Set(reply.keys), ["code", "message"], why)
            }
            let broken = await ask(raw: DchFrame.encode(DchFrame.signIn, Array("no json".utf8)), from: node)
            XCTAssertEqual(broken["code"] as? String, "off", why)
        }
        await off(nil, "unverified")
        await off(Self.other, "another device of the same user")
        recorded = ["", "n-phone"]
        await off(TailscaleNode(userID: 1), "a node without an id")
        recorded = []
        await off(Self.phone, "no record")
        XCTAssertEqual(request.state, .question)
        XCTAssertEqual(turnedOff, 0)
        XCTAssertTrue(homes.allSatisfy(\.got.isEmpty))
        recorded = ["n-phone"]
        rig.isOn = false
        await off(Self.phone, "the switch is off")
        XCTAssertFalse(DchSignIn.live.letsIn(Self.phone), "the live answer is no")
    }

    /// #3486, with the real switch over a made-up keychain: without a record `confirmed` is the one word, and it lets nobody in.
    func testWithoutARecordOnlyConfirmedHasAnAnswer() async throws {
        let store = MadeUpPhoneStore(), phone = PhoneSignInSwitch(store: store, defaults: scratchDefaults("phone-frames"))
        phone.macKey(is: MadeUpPhone.key)
        phone.start()
        await rig.until { phone.isRead }
        let signIn = DchSignIn(mayAnswer: { phone.mayAnswer($0.nodeID) }, confirms: { phone.confirmed($0, from: $1) }, isOn: { phone.isOn },
                               turnOff: { phone.off() }, engine: { [unowned self] in rig.signIns })
        func says(_ fields: [String: Any], _ node: TailscaleNode?) async -> [String: Any] {
            let line = Line(.tls, node, signIn)
            lines.append(line)
            line.takes(Self.frame(fields))
            await rig.until { !line.frames.isEmpty }
            return line.frames.first.map(Self.json) ?? [:]
        }
        func word(_ key: Any?, _ node: TailscaleNode? = PhoneSignInFramesTests.phone) async -> String {
            var fields: [String: Any] = ["do": "confirmed"]
            fields["key"] = key
            let got = await says(fields, node)
            return [got["confirmed"], got["code"], got["why"]].compactMap { $0 as? String }.joined(separator: " ")
        }
        let request = try rig.ask()
        let six: [[String: Any]] = [["do": "list"], ["do": "open", "id": request.id, "target": Self.target], ["do": "wait", "id": request.id],
                                    answer(request.id, "q-1"), ["do": "refuse", "id": request.id], ["do": "end", "all": true], ["do": "switch", "on": true]]
        func allOff(_ node: TailscaleNode?, _ why: String) async {
            for fields in six {
                let got = await says(fields, node)
                XCTAssertEqual(got["code"] as? String, "off", "\(why): \(fields["do"] ?? "")")
            }
        }
        await allOff(Self.phone, "no record")
        for node in [nil, TailscaleNode(userID: 1, name: "iphone")] {
            let got = await word(MadeUpPhone.key, node)
            XCTAssertEqual(got, "off", "unverified")
        }
        XCTAssertEqual(phone.offers, [])
        var got = await word(MadeUpPhone.key)
        XCTAssertEqual(got, "offered")
        await allOff(Self.phone, "an offer")
        phone.turnOn(try XCTUnwrap(phone.offers.last))
        await rig.until { phone.isOn }
        got = await word(MadeUpPhone.key)
        XCTAssertEqual(got, "on")
        await allOff(Self.other, "another device of the same user")
        // Nothing broken takes the word back.
        for wrong in [nil, 1, NSNull(), ["a"], "x", MadeUpPhone.key + "k", " "] as [Any?] {
            got = await word(wrong)
            XCTAssertEqual(got, "bad_request", "\(String(describing: wrong))")
        }
        got = await word("", nil)
        XCTAssertEqual(got, "off")
        got = await word("", Self.other)
        XCTAssertEqual(got, "none")
        XCTAssertTrue(phone.isOn)
        got = await word("")
        XCTAssertEqual(got, "none", "the same answer as for the other device")
        XCTAssertFalse(phone.isOn)
        got = await word(MadeUpPhone.newKey)
        XCTAssertEqual(got, "off other_key")
        XCTAssertEqual(request.state, .waiting, "the rig has its own switch; the end of all is in AgentSignInsTests")
    }

    /// The node goes with `owner` alone, from the same whois, and with a remembered verdict too.
    func testTheOwnerCheckGivesTheNodeOnlyToAnOwner() {
        func nodes(relax: Bool = false, times: Int = 1, _ peer: @escaping @Sendable () throws -> TailscaleNode?) -> [String?] {
            let check = DchOwnerCheck(whois: { _, _ in TailscaleWhois(host: TailscaleNode(userID: 1, nodeID: "n-mac"), peer: try peer()) },
                                      allowWhenDown: { relax }, isLocalAddress: { _ in false })
            return (0..<times).map { _ in
                let came = expectation(description: "verdict"), id = OSAllocatedUnfairLock<String?>(initialState: nil)
                check.checkNode("100.64.0.2") { _, node in
                    id.withLock { $0 = node?.nodeID }
                    came.fulfill()
                }
                wait(for: [came], timeout: 20)
                return id.withLock { $0 }
            }
        }
        XCTAssertEqual(nodes(times: 2) { TailscaleNode(userID: 1, nodeID: "n-phone") }, ["n-phone", "n-phone"])
        XCTAssertEqual(nodes(relax: true) { throw WhoisUnavailable(cause: "off") }, [nil], "unverified")
        XCTAssertEqual(nodes { TailscaleNode(userID: 1, nodeID: "n-tag", tagged: true) }, [nil])
        XCTAssertEqual(nodes { TailscaleNode(userID: 1, nodeID: "n-mac") }, [nil], "the Mac itself")
        XCTAssertEqual(nodes { TailscaleNode(userID: 2, nodeID: "n-bob") }, [nil])
        XCTAssertEqual(nodes { nil }, [nil])
    }

    /// On which port it stands: RemoteFramesGoldenTests, with a real server.
    func testTheWordInOps() {
        func ops(_ signIn: Bool) -> [String] { DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, signIn: signIn)["ops"] as? [String] ?? [] }
        XCTAssertEqual(ops(true), ops(false) + ["signin_passkey"])
        XCTAssertFalse(ops(false).contains("signin_passkey"))
    }

    func testTheWordStandsInOpsOnlyWithAKeyOnTheTLSPort() async throws {
        for (listener, isInTheBuild, key, want) in [(DchListenerKind.tls, true, "k", true), (.tls, true, nil, false), (.tls, false, "k", false),
                                                    (.plain, true, "k", false)] as [(DchListenerKind, Bool, String?, Bool)] {
            let line = line(on: listener, isInTheBuild: isInTheBuild)
            line.conn.tlsHash = { key }
            line.takes(DchFrame.encode(DchFrame.machineInfo, []))
            await rig.until { !line.frames.isEmpty }
            let ops = line.frames.first.map(Self.json)?["ops"] as? [String] ?? []
            XCTAssertTrue(ops.contains("history"))
            XCTAssertEqual(ops.contains("signin_passkey"), want, "\(listener) \(isInTheBuild) \(key ?? "no key")")
        }
    }

    // MARK: a sign-in

    func testAWholeSignIn() async throws {
        let request = try rig.ask(), behind = try rig.ask("other-vault", "api-qa")
        var list = await ask(["do": "list"])
        XCTAssertEqual(list["on"] as? Bool, true)
        let rows = try XCTUnwrap(list["requests"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as? String }, [request.id, behind.id])
        let first = try XCTUnwrap(rows.first)
        XCTAssertEqual(first as NSDictionary, ["id": request.id, "kind": "passkey", "target": "work-vault", "session": "api", "asked": 1_800_000_000,
                                               "until": 1_800_001_800, "state": "waiting"])
        XCTAssertNil(rows.last?["until"], "in line")
        var state = await ask(["do": "open", "id": request.id, "target": Self.target, "more": [1]])
        XCTAssertEqual(state["state"] as? String, "page")
        XCTAssertEqual(state["until"] as? Int, 1_800_000_300)
        await rig.until { request.block != nil }
        state = await ask(["do": "open", "id": request.id, "target": Self.target])
        XCTAssertEqual(state["state"] as? String, "page", "sent again")
        XCTAssertEqual(rig.starts.count, 1)
        let (q, home) = try question()
        state = await ask(["do": "wait", "id": request.id, "seen": state["n"] ?? 0])
        XCTAssertEqual(state["state"] as? String, "question")
        XCTAssertEqual(state["question"] as? NSDictionary, ["q": q, "origin": "https://login.shop.example", "rpId": "shop.example",
                                                            "challenge": S.text(S.bytes(32)), "allow": [S.text(S.bytes(20))], "uv": "required",
                                                            "until": try XCTUnwrap(state["until"] as? Int)])
        state = await ask(answer(request.id, q))
        XCTAssertEqual(state["state"] as? String, "sent")
        XCTAssertEqual(home.got.map(\.userHandle), [S.bytes(16)])
        rig.signIns.landed("w-1", on: "shop.example")
        state = await ask(["do": "wait", "id": request.id, "seen": state["n"] ?? 0])
        XCTAssertEqual(state["state"] as? String, "signed_in")
        XCTAssertNil(state["question"])
        list = await ask(["do": "list"])
        XCTAssertEqual((list["requests"] as? [[String: Any]])?.map { $0["id"] as? String }, [behind.id])
        let login = try XCTUnwrap((list["logins"] as? [[String: Any]])?.first)
        XCTAssertEqual(login as NSDictionary, ["id": try XCTUnwrap(request.login), "target": "work-vault", "session": "api", "since": 1_800_000_000,
                                               "until": 1_800_028_800, "state": "signed_in"])
        rig.stuck = ["w-1"]
        var end = await ask(["do": "end", "login": login["id"] ?? ""])
        XCTAssertEqual([end["ended"] as? Int, end["left"] as? Int], [0, 1], "it could not be closed and says so")
        rig.stuck = []
        end = await ask(["do": "end", "all": true])
        XCTAssertEqual([end["ended"] as? Int, end["left"] as? Int], [1, 0])
        end = await ask(["do": "end", "login": login["id"] ?? ""])
        XCTAssertEqual([end["ended"] as? Int, end["left"] as? Int], [0, 0], "over already")
        XCTAssertEqual(rig.closed, ["w-1"])
    }

    /// The phone sleeps while the person is in Safari, and does not know whether its answer came.
    func testAnAnswerSentAgainGivesTheSameUntilTheRequestEnds() async throws {
        let request = try await rig.page(), (q, home) = try question()
        for _ in 0..<2 {
            let state = await ask(answer(request.id, q))
            XCTAssertEqual(state["state"] as? String, "sent")
        }
        let (second, _) = try question()   // the page asks once more, and the first answer comes again
        var state = await ask(answer(request.id, q))
        XCTAssertEqual(state["state"] as? String, "question")
        _ = await ask(answer(request.id, second))
        state = await ask(answer(request.id, q))
        XCTAssertEqual(state["state"] as? String, "sent", "the first one, after the second")
        rig.signIns.landed("w-1", on: "shop.example")
        state = await ask(answer(request.id, q))
        XCTAssertEqual(state["state"] as? String, "signed_in")
        XCTAssertEqual(home.got.count, 1, "the page heard it once")
        rig.signIns.endAll()
        let over = await code(answer(request.id, q))
        XCTAssertEqual(over, "gone")
        XCTAssertEqual(home.got.count, 1)
    }

    func testAnAnswerThatIsNotTheOne() async throws {
        let request = try await rig.page(), (q, home) = try question(), changes = request.changes
        var got = await ask(answer(request.id, "q-" + UUID().uuidString.lowercased()))
        XCTAssertEqual(got["code"] as? String, "gone", "another question")
        got = await ask(answer("si-none", q))
        XCTAssertEqual(got["code"] as? String, "gone", "another request")
        got = await ask(answer(request.id, q, challenge: S.bytes(32, 7)))
        XCTAssertEqual([got["code"] as? String, got["why"] as? String], ["bad_request", "challenge"])
        XCTAssertEqual(request.changes, changes, "the question stays open")
        XCTAssertTrue(home.got.isEmpty)
        got = await ask(answer(request.id, q, ["userHandle": ""]))
        XCTAssertEqual(got["state"] as? String, "sent")
        XCTAssertEqual(home.got.map(\.userHandle), [nil], "no bytes are none")
    }

    /// The person let another iPhone in meanwhile: what the first one opened is not its own.
    func testASignInBelongsToTheDeviceThatOpenedIt() async throws {
        recorded = ["n-phone", "n-other"]
        let request = try rig.ask()
        let opened = await ask(["do": "open", "id": request.id, "target": Self.target])
        XCTAssertEqual(opened["state"] as? String, "page")
        await rig.until { request.block != nil }
        let (q, home) = try question()
        for fields in [["do": "open", "id": request.id, "target": Self.target], ["do": "wait", "id": request.id], ["do": "refuse", "id": request.id],
                       answer(request.id, q)] as [[String: Any]] {
            let got = await code(fields, from: Self.other)
            XCTAssertEqual(got, "other_device", "\(fields["do"] ?? "")")
        }
        XCTAssertEqual(request.state, .question)
        XCTAssertTrue(home.got.isEmpty)
    }

    func testOpenOutOfTurnAndABadTarget() async throws {
        let request = try rig.ask(), behind = try rig.ask("other-vault", "api-qa")
        func open(_ id: String, _ change: [String: Any]) async -> [String: Any] { await ask(["do": "open", "id": id, "target": Self.target.merging(change) { $1 }]) }
        var got = await open(behind.id, ["name": "other-vault"])
        XCTAssertEqual(got["code"] as? String, "busy")
        got = await open("si-none", [:])
        XCTAssertEqual(got["code"] as? String, "gone")
        got = await open(request.id, ["start": "http://shop.example/"])
        XCTAssertEqual([got["code"] as? String, got["why"] as? String], ["bad_request", "start"])
        for change in [["sites": "shop.example"], ["sites": ["shop.example", 1]], ["strict": 1], ["strict": NSNull()], ["name": 1]] as [[String: Any]] {
            got = await open(request.id, change)
            XCTAssertEqual(got["code"] as? String, "bad_request", "\(change)")
            XCTAssertNil(got["why"])
        }
        XCTAssertEqual(request.state, .waiting)
        XCTAssertTrue(rig.starts.isEmpty)
    }

    func testRefuse() async throws {
        for (more, state) in [([:], "refused"), (["quiet": "15m"], "refused"), (["quiet": "day"], "refused"), (["why": "no_passkey"], "no_passkey"),
                              (["why": "not_a_site"], "not_a_site")] as [([String: String], String)] {
            let r = SignInRig(), request = try await r.page(), id = try r.question(request)
            var fields: [String: Any] = more
            (fields["v"], fields["do"], fields["id"]) = (1, "refuse", request.id)
            let frame = WebSignInFrame(engine: r.signIns, device: "n-phone", turnOff: {}, isStillIn: { true })
            func says(_ fields: [String: Any]) async -> String {
                switch await frame.reply(to: fields) {
                case .done(let data): (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["state"] as? String ?? "?"
                case .refused(let code, _): code.rawValue
                }
            }
            if more["why"] != nil {
                var got = await says(fields)
                XCTAssertEqual(got, "bad_request", "it names no question")
                fields["q"] = "q-" + UUID().uuidString
                got = await says(fields)
                XCTAssertEqual(got, "gone", "another question")
                XCTAssertEqual(request.state, .question)
                fields["q"] = "q-" + id.uuidString
            }
            let notes = r.notes.count
            for _ in 0..<2 {
                let got = await says(fields)
                XCTAssertEqual(got, state, "\(more)")
            }
            XCTAssertEqual(r.notes.count, notes + 1, "once")
            r.passes(.seconds(901))
            XCTAssertEqual(r.code("next"), more["quiet"] == "day" ? "refused" : "none", "\(more)")
        }
        let first = try rig.ask(), behind = try rig.ask("other-vault", "api-qa")
        let busy = await code(["do": "refuse", "id": behind.id])
        XCTAssertEqual(busy, "busy")
        XCTAssertEqual([first.state, behind.state], [.waiting, .waiting])
    }

    func testTheSwitchOnlyTurnsOff() async throws {
        let on = await ask(["do": "switch", "on": true])
        XCTAssertEqual([on["code"] as? String, on["why"] as? String], ["bad_request", "only_off"])
        XCTAssertEqual(turnedOff, 0)
        let off = await ask(["do": "switch", "on": false])
        XCTAssertEqual(off["on"] as? Bool, false)
        XCTAssertEqual(turnedOff, 1)
        let confirmed = await code(["do": "confirmed", "key": MadeUpPhone.key])
        XCTAssertEqual(confirmed, "off", "the real switch knows no key under test")
    }

    // MARK: wait

    func testWaitAnswersOnAChangeAndWhenItsTimeIsOver() async throws {
        let request = try await rig.page(), line = line()
        line.takes(Self.frame(["do": "wait", "id": request.id, "seen": request.changes]))
        await rig.until { rig.signIns.waiting == 1 }
        line.takes(Self.frame(["do": "list"]))   // a request at a time
        await rig.until { !line.frames.isEmpty }
        XCTAssertEqual(line.frames.first.map(Self.json)?["message"] as? String, "busy with an earlier request")
        let (q, _) = try question()
        await rig.until { line.frames.count == 2 }
        XCTAssertEqual((line.frames.last.map(Self.json)?["question"] as? [String: Any])?["q"] as? String, q)

        let naps = rig.naps, quiet = self.line()
        quiet.takes(Self.frame(["do": "wait", "id": request.id, "seen": request.changes]))
        await rig.until { rig.signIns.waiting == 1 && rig.naps >= naps + 2 }   // its own clock runs, and the requests'
        rig.passes(.seconds(19))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(rig.signIns.waiting, 1)
        XCTAssertTrue(quiet.frames.isEmpty)
        rig.passes(.seconds(1))
        await rig.until { !quiet.frames.isEmpty }
        let same = try XCTUnwrap(quiet.frames.first.map(Self.json))
        XCTAssertEqual([same["n"] as? Int, same["state"] as? String], [request.changes, "question"] as [AnyHashable?])
        XCTAssertNotNil(same["question"], "a phone that lost the first reply finds it here")

        rig.signIns.endAll()
        let over = await ask(["do": "wait", "id": request.id, "seen": request.changes])
        XCTAssertEqual(over["state"] as? String, "gone", "nothing comes after it, so it does not wait")
    }

    func testAWaitWhoseConnectionIsCutLeavesNothing() async throws {
        let request = try await rig.page(), line = line(), changes = request.changes
        line.takes(Self.frame(["do": "wait", "id": request.id, "seen": changes]))
        await rig.until { rig.signIns.waiting == 1 }
        line.cut()
        await rig.until { rig.signIns.waiting == 0 }
        XCTAssertEqual([request.changes, line.frames.count], [changes, 0])
        try question()
        let next = await ask(["do": "wait", "id": request.id, "seen": changes])
        XCTAssertEqual(next["state"] as? String, "question", "on a new connection")
    }

    /// Let go of while it waits: it gets no question any more.
    func testAWaitOfADeviceThatIsNoLongerLetIn() async throws {
        let request = try await rig.page(), line = line()
        line.takes(Self.frame(["do": "wait", "id": request.id, "seen": request.changes]))
        await rig.until { rig.signIns.waiting == 1 }
        recorded = []
        try question()
        await rig.until { !line.frames.isEmpty }
        XCTAssertEqual(line.frames.first.map(Self.json)?["code"] as? String, "off")
    }

    // MARK: what comes in

    func testTheSizeIsLookedAtBeforeTheRequest() async throws {
        let line = line()
        line.takes(Data([DchFrame.signIn, 0, 1, 0, 1]))   // the header alone: 64 KiB and one byte
        XCTAssertEqual(line.frames.map(Self.json).map { $0["code"] as? String }, ["too_large"])
        XCTAssertEqual(line.closes, 1)
        let list = Data(#"{"v":1,"do":"list"}"#.utf8)
        let most = await ask(raw: DchFrame.encode(DchFrame.signIn, [UInt8](list + Data(repeating: 0x20, count: WebSignInFrame.maxSize - list.count))))
        XCTAssertEqual(most["on"] as? Bool, true)
    }

    func testWhatIsNoRequest() async throws {
        let request = try rig.ask()
        for (text, want) in [("", "bad_request"), ("[]", "bad_request"), ("{", "bad_request"), (#"{"do":"list"}"#, "bad_request"), (#"{"v":"1","do":"list"}"#, "bad_request"),
                             (#"{"v":true,"do":"list"}"#, "bad_request"), (#"{"v":0,"do":"list"}"#, "bad_request"), (#"{"v":1.5,"do":"list"}"#, "bad_request"),
                             (#"{"v":2,"do":"list"}"#, "version"), (#"{"v":2,"do":"sing"}"#, "version"), (#"{"v":1}"#, "bad_request"), (#"{"v":1,"do":"sing"}"#, "bad_request"),
                             (#"{"v":1,"do":1}"#, "bad_request"), (#"{"v":1,"do":"end","do":"list"}"#, "bad_request"), (#"{"v":1,"do":"end"}"#, "bad_request"),
                             (#"{"v":1,"do":"end","all":false}"#, "bad_request"), (#"{"v":1,"do":"end","all":true,"login":"lo-1"}"#, "bad_request"),
                             (#"{"v":1,"do":"end","all":1}"#, "bad_request"), (#"{"v":1,"do":"switch","on":0}"#, "bad_request"), (#"{"v":1,"do":"wait"}"#, "bad_request"),
                             (#"{"v":1,"do":"wait","id":"\#(request.id)","seen":"1"}"#, "bad_request"), (#"{"v":1,"do":"wait","id":"\#(request.id)","seen":1e300}"#, "bad_request"),
                             (#"{"v":1,"do":"refuse","id":"\#(request.id)","quiet":"week"}"#, "bad_request"),
                             (#"{"v":1,"do":"refuse","id":"\#(request.id)","why":"signed_in","q":"q-1"}"#, "bad_request"),
                             (#"{"v":1,"do":"answer","id":"\#(request.id)"}"#, "bad_request")] {
            let got = await ask(raw: DchFrame.encode(DchFrame.signIn, Array(text.utf8)))
            XCTAssertEqual(got["code"] as? String, want, text)
        }
        for wrong in [["key": "a+b="], ["signature": 1], ["userHandle": NSNull()], ["clientDataJSON": "a"], ["q": "x"]] as [[String: Any]] {
            let got = await code(answer(request.id, "q-" + UUID().uuidString, wrong))
            XCTAssertEqual(got, "bad_request", "\(wrong)")
        }
        XCTAssertEqual(request.state, .waiting)
        let line = line()
        line.takes(Self.frame(["do": "sing"]))
        await rig.until { line.frames.count == 1 }
        line.takes(Self.frame(["do": "list", "later": ["a": 1]]))
        await rig.until { line.frames.count == 2 }
        XCTAssertEqual(line.frames.last.map(Self.json)?["on"] as? Bool, true, "it stays open, and an unknown key is nothing")
        XCTAssertEqual(line.closes, 0)
    }

    // MARK: secrets, the id, the push

    func testNothingOfASignInIsPrinted() async throws {
        let request = try await rig.page(), (q, _) = try question()
        let frame = WebSignInFrame(engine: rig.signIns, device: "n-phone", turnOff: {}, isStillIn: { true })
        let asked = await frame.reply(to: ["v": 1, "do": "wait", "id": request.id]), wrong = await ask(answer(request.id, q, challenge: S.bytes(32, 7)))
        var printed = "\(asked) \(String(reflecting: asked))"
        dump(asked, to: &printed)
        _ = await ask(answer(request.id, q))
        printed += rig.notes.joined(separator: " ") + "\(wrong)" + WebSignInRefused.allCases.map(\.message).joined()
        for secret in [S.text(S.bytes(32)), S.text(S.bytes(20)), S.text(S.bytes(16)), "shop.example", "work-vault", "api", request.id, q, "\(S.bytes(32) as NSData)"] {
            XCTAssertFalse(printed.contains(secret), secret)
        }
        XCTAssertEqual(rig.notes, ["waiting", "page", "question", "sent"], "a line for each state")
    }

    func testTheIdHasTheFormTheServerTakes() {
        let signIns = WebSignIns(), ids = (0..<200).map { _ in signIns.newID("si-") }
        XCTAssertTrue(ids.allSatisfy { $0.range(of: "^si-[a-z0-9]{26}$", options: .regularExpression) != nil }, ids.first ?? "")
        XCTAssertEqual(Set(ids).count, 200)
    }

    func testARequestRingsWhenItsTurnComesAndOnlyUntilItIsOpened() async throws {
        let pages = AgentWebPages()
        var rung: [(id: String, stillWaits: @MainActor () -> Bool)] = []
        pages.ring = { rung.append(($0, $1)) }
        pages.signIns.holdsUpdate = { _ in }
        pages.isOn = { true }
        pages.makeEngine = { [rig] host in
            let engine = StubEngine(host)
            engine.signIns = rig.signIns
            return engine
        }
        _ = try? await pages.run("web.list", ControlRegistry(), [:])
        XCTAssertTrue(pages.signIns.requests === rig.signIns)
        let first = try rig.ask(), second = try rig.ask("other-vault", "api-qa")
        XCTAssertEqual(rung.map(\.id), [first.id], "the other one is in line")
        XCTAssertEqual(rung.first?.stillWaits(), true)
        XCTAssertEqual(rig.signIns.open(first.id, SignInRig.raw(), by: "n-phone"), .state(.page))
        XCTAssertEqual(rung.first?.stillWaits(), false, "the person found it in the list")
        rig.signIns.refuse(row: second.id)
        await rig.until { first.block != nil }
        rig.signIns.lost("w-1")
        XCTAssertEqual(rung.map(\.id), [first.id])
    }
}

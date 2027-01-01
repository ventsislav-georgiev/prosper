import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperWebBlock

/// #3519: `look` of frame 0x39 on one connection: who may look, what ends it, and what else the connection takes. Made-up pages and dots.
@MainActor final class DchWebLookTests: XCTestCase {
    private typealias L = DchWebLine
    nonisolated private static let phone = TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone", system: "iOS")
    nonisolated private static let other = TailscaleNode(userID: 1, nodeID: "n-other", name: "iphone-2", system: "iOS")
    nonisolated private static let served = "/tmp/dch-test"

    private var on = true, pictures = DchWebShared(true), letIn = "n-phone", isOpen = true, blocks: [DchWeb.Block] = []
    private var page = WebDeviceFakePage(), lines: [DchWebLine] = []
    private let notes = DchWebShared<[String]>([])

    override func setUp() async throws {
        (page, blocks) = (WebDeviceFakePage(), [Self.block()])
    }
    override func tearDown() async throws {
        lines.forEach { $0.cut() }
        lines = []
    }

    private static func block(_ id: String = "w-1", signIn: Bool = false, unshared: Bool = false) -> DchWeb.Block {
        let url = URL(string: "https://page.example.test/made-up-7")!
        var block = DchWeb.Block(id: id, title: "Made-up title", address: "https://page.example.test", page: WebDevicePage(url: url, address: url.absoluteString, isSignIn: signIn))
        block.isUnshared = unshared
        return block
    }
    private var web: DchWeb {
        var web = DchWeb()
        web.isOn = { [unowned self] in on }
        web.folder = { Self.served }
        web.blocks = { [unowned self] in $0 == AgentSessionKey(dir: Self.served, name: "api") ? blocks : [] }
        web.carries = { DchWebCarries() }
        web.pictures = { [pictures] in pictures.value }
        web.mayLook = { [unowned self] in $0.nodeID == letIn }
        web.looks = { [unowned self] in page.looks }
        web.canDraw = { [unowned self] _ in isOpen }
        web.draws = { [unowned self] in await page.draw($1) }
        web.note = { [notes] line in notes.change { $0.append(line) } }
        return web
    }
    private func line(_ node: TailscaleNode? = phone, on listener: DchListenerKind = .tls) -> DchWebLine {
        let line = DchWebLine(node, web, on: listener)
        lines.append(line)
        return line
    }
    private func until(_ what: String, at: UInt = #line, _ met: @MainActor () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !met(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(met(), "never: \(what)", line: at)
    }
    private static func look(_ more: [String: Any] = [:]) -> Data { L.web(["do": "look", "session": "api", "block": "w-1"].merging(more) { $1 }) }
    /// The code of a refusal, which is the last frame; "picture" and "same" for the two answers.
    private func ask(_ bytes: Data = look(), _ line: DchWebLine? = nil, at: UInt = #line) async -> String {
        let line = line ?? self.line(), n = line.frames.count
        line.takes(bytes)
        await until("a reply", at: at) { line.frames.count > n }
        line.settles()
        XCTAssertEqual(line.frames.count, n + 1, line: at)
        if line.types.last == DchFrame.webPicture { return "picture" }
        if L.json(line.frames.last)["same"] as? Bool == true { return "same" }
        await until("the close", at: at) { line.closes == 1 }
        return line.code
    }
    private func number(_ frame: Data?) -> Int { (frame?.dropFirst(6).prefix(4)).map { $0.reduce(0) { $0 << 8 | Int($1) } } ?? 0 }

    // MARK: who

    /// Condition 19, in the order of the check, and before anything of the request is read.
    func testOnlyTheRecordedPhoneOnTheTLSListenerLooks() async {
        for bytes in [Self.look(), L.web(["do": "look"]), L.web(["do": "look", "v": 9])] {
            let plain = await ask(bytes, line(on: .plain)), other = await ask(bytes, line(Self.other)), none = await ask(bytes, line(nil))
            let nameless = await ask(bytes, line(TailscaleNode(userID: 1, system: "iOS")))
            XCTAssertEqual([plain, other, none, nameless], ["not_you", "not_you", "not_you", "not_you"])
            pictures.change { $0 = false }
            let off = await ask(bytes)
            on = false
            let pane = await ask(bytes), first = await ask(bytes, line(on: .plain))
            XCTAssertEqual([off, pane, first], ["off", "off", "off"])
            on = true
            pictures.change { $0 = true }
        }
        XCTAssertEqual(page.draws.count, 0)
        XCTAssertFalse(DchWeb().pictures(), "off until there is a row for it in Settings")
        let it = await ask()
        XCTAssertEqual(it, "picture")
    }

    func testTheWordStandsInOpsForThatPhoneAlone() async {
        func ops(_ node: TailscaleNode?, _ listener: DchListenerKind) async -> Bool {
            let line = line(node, on: listener)
            line.takes(DchFrame.encode(DchFrame.machineInfo, []))
            await until("0x18") { !line.frames.isEmpty }
            return (L.json(line.frames.first)["ops"] as? [String] ?? []).contains("web_look")
        }
        // The reply goes without it when the main thread is not free within 0.25 s.
        var isThere = false
        for _ in 0..<20 where !isThere { isThere = await ops(Self.phone, .tls) }
        let plain = await ops(Self.phone, .plain), other = await ops(Self.other, .tls), none = await ops(nil, .tls)
        pictures.change { $0 = false }
        let off = await ops(Self.phone, .tls)
        XCTAssertEqual([isThere, plain, other, none, off], [true, false, false, false, false])
    }

    /// Who passes the check sees the unshared pages there, whatever Tailscale calls its system. 8771 stays as it was.
    func testTheRecordedPhoneIsToldOfUnsharedPages() async {
        blocks = [Self.block(unshared: true)]
        let unnamed = TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone")
        func rows(_ listener: DchListenerKind) async -> Int {
            let line = line(unnamed, on: listener)
            line.takes(L.web(["do": "list", "session": "api"]))
            await until("the list") { !line.frames.isEmpty }
            return (L.json(line.frames.first)["blocks"] as? [Any] ?? []).count
        }
        let (tls, plain) = (await rows(.tls), await rows(.plain)), look = await ask(Self.look(), line(unnamed))
        XCTAssertEqual([tls, plain], [1, 0])
        XCTAssertEqual(look, "picture")
    }

    func testWhatIsNoLook() async {
        for after in [-1, 1.5, "7", 4_294_967_296, NSNull(), true] as [Any] {
            let code = await ask(Self.look(["after": after]))
            XCTAssertEqual(code, "bad_request", "\(after)")
        }
        let noBlock = await ask(L.web(["do": "look", "session": "api"])), version = await ask(Self.look(["v": 2]))
        let gone = await ask(Self.look(["block": "w-9"])), elsewhere = await ask(Self.look(["session": "db"]))
        XCTAssertEqual([noBlock, version, gone, elsewhere], ["bad_request", "version", "no_block", "no_block"])
        XCTAssertEqual(page.draws.count, 0)
    }

    // MARK: one connection

    func testOnePictureForEachRequestOnTheSameConnection() async {
        let line = line(), first = await ask(Self.look(), line), number = number(line.frames.last)
        XCTAssertEqual(first, "picture")
        let second = await ask(Self.look(["after": number]), line), sharp = self.number(line.frames.last)
        XCTAssertEqual(second, "picture")
        XCTAssertNotEqual(number, sharp)
        let third = await ask(Self.look(["after": sharp]), line)
        XCTAssertEqual(third, "same")
        XCTAssertEqual(line.frames.count, 3)
        XCTAssertEqual(line.closes, 0)
        XCTAssertEqual(notes.value, [], "nothing in the log says what the person looks at")
    }

    /// Condition 12, in either order.
    func testALookingConnectionTakesNothingElse() async {
        let line = line()
        _ = await ask(Self.look(), line)
        for bytes in [L.carry(), DchFrame.encode(DchFrame.attach, json: ["name": "api"]), DchFrame.encode(DchFrame.watch, []), DchFrame.encode(DchFrame.ctl, json: ["argv": ["--read", "api"]]),
                      DchFrame.encode(DchFrame.list, []), DchFrame.encode(DchFrame.chat, json: [:])] {
            line.takes(bytes)
            XCTAssertEqual(L.json(line.frames.last)["message"] as? String, DchConnection.webOwn)
        }
        XCTAssertEqual(line.frames.count, 7)
        XCTAssertEqual(line.closes, 0)
        let again = await ask(Self.look(), line)
        XCTAssertEqual(again, "picture", "what was there goes on")

        let signing = self.line()
        signing.conn.signIn = DchSignIn(isOn: { false }, turnOff: {}, engine: { nil })
        signing.takes(DchFrame.encode(DchFrame.signIn, json: ["v": 1, "do": "list"]))
        await until("signed in, or not") { signing.frames.count == 1 }
        signing.settles()
        signing.takes(Self.look())
        XCTAssertEqual(L.json(signing.frames.last)["message"] as? String, DchConnection.webOwn)
    }

    /// The phone app that is suspended keeps its connection, and no Mac awake with it.
    func testASilentLookIsNoKeepAwakeClient() async {
        let line = line(), now = DchWebShared(Date(timeIntervalSince1970: 1_000))
        line.queue.sync { line.conn.clock = { now.value } }
        _ = await ask(Self.look(), line)
        XCTAssertTrue(line.queue.sync { line.conn.keepsAwake })
        now.change { $0 += 3_600 }
        XCTAssertFalse(line.queue.sync { line.conn.keepsAwake })
    }

    func testAConnectionThatClosesEndsItsRequest() async {
        let line = line()
        _ = await ask(Self.look(), line)
        let first = number(line.frames.last)
        _ = await ask(Self.look(["after": first]), line)
        page.looks.nap = { _ in while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
        line.takes(Self.look(["after": number(line.frames.last)]))
        await until("it waits") { self.page.looks.waiting == 1 }
        line.takes(Self.look())
        XCTAssertEqual(line.code, "busy")
        line.cut()
        await until("nobody waits") { self.page.looks.waiting == 0 }
    }

    // MARK: what ends it

    /// Condition 24, and what else can change while a request waits: that word, and no picture, although the page changed in the same moment.
    func testWhatEndsARequestThatWaits() async {
        let ends: [(String, String, @MainActor (DchWebLookTests) -> Void, @MainActor (DchWebLookTests) -> Void)] = [
            ("the switch", "off", { t in t.pictures.change { $0 = false } }, { t in t.pictures.change { $0 = true } }),
            ("the pane", "off", { $0.on = false }, { $0.on = true }),
            ("the iPhone", "not_you", { $0.letIn = "n-other" }, { $0.letIn = "n-phone" }),
            ("the block", "no_block", { $0.blocks = [] }, { $0.blocks = [DchWebLookTests.block()] }),
            ("a sign-in", "no_page", { $0.blocks = [DchWebLookTests.block(signIn: true)] }, { $0.blocks = [DchWebLookTests.block()] }),
            ("the window", "no_page", { $0.isOpen = false }, { $0.isOpen = true }),
        ]
        for (name, want, ends, back) in ends {
            for atDraw in [true, false] {
                page = WebDeviceFakePage()
                let line = line()
                _ = await ask(Self.look(), line)
                _ = await ask(Self.look(["after": number(line.frames.last)]), line)
                let sharp = number(line.frames.last), n = page.draws.count, page = page
                if atDraw {
                    page.atDraw = { if $0 == n + 2 { page.shade = 9; ends(self) } }
                } else {
                    // Between the last check of the drawing and the frame.
                    page.atDraw = { if $0 == n + 2 { page.shade = 9 } }
                    page.looks.tells = { if !$1 { ends(self) } }
                }
                let code = await ask(Self.look(["after": sharp]), line)
                XCTAssertEqual(code, want, "\(name) \(atDraw)")
                XCTAssertEqual(line.types.filter { $0 == DchFrame.webPicture }.count, 2, "\(name) \(atDraw): a picture went out")
                back(self)
            }
        }
    }

    func testAPageThatIsNotDrawnGetsNoAnswer() async {
        page.failure = .unresponsive
        let code = await ask()
        XCTAssertEqual(code, "no_answer")
    }
}

import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperWebBlock

/// #3520: `act` of frame 0x39: who may, what is no act, how the answers read, and that it comes beside a `look` that waits. A made-up page.
@MainActor final class DchWebActTests: XCTestCase {
    private typealias L = DchWebLine
    nonisolated private static let phone = TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone", system: "iOS")
    nonisolated private static let other = TailscaleNode(userID: 1, nodeID: "n-other", name: "iphone-2", system: "iOS")
    private static let secret = "made-up-secret-7f3a"

    private var on = true, pictures = DchWebShared(true), isSignIn = false, blockIDs = ["w-1"]
    private var page = WebDeviceFakePage(), lines: [DchWebLine] = [], acts: [WebDeviceAct] = [], answer = WebDeviceActed.done(field: nil, taken: true)
    /// Runs in the act, before the check is asked again.
    private var during: @MainActor () async -> Void = {}
    private let notes = DchWebShared<[String]>([])

    override func setUp() async throws { page = WebDeviceFakePage() }
    override func tearDown() async throws {
        lines.forEach { $0.cut() }
        (lines, during) = ([], {})
    }

    private var web: DchWeb {
        var web = DchWeb()
        web.isOn = { [unowned self] in on }
        web.folder = { "/tmp/dch-test" }
        web.blocks = { [unowned self] _ in
            let url = URL(string: "https://page.example.test/made-up-7")!
            return blockIDs.map { DchWeb.Block(id: $0, title: "Made-up title", page: WebDevicePage(url: url, address: url.absoluteString, isSignIn: isSignIn)) }
        }
        web.pictures = { [pictures] in pictures.value }
        web.mayLook = { $0.nodeID == "n-phone" }
        web.looks = { [unowned self] in page.looks }
        web.canDraw = { _ in true }
        web.draws = { [unowned self] in await page.draw($1) }
        web.acts = { [unowned self] act, block, device, fits in
            XCTAssertEqual([block, device], ["w-1", "n-phone"])
            await during()
            guard fits() else { return .ended }
            acts.append(act)
            return answer
        }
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
    private static func act(_ more: [String: Any] = ["tap": ["x": 5, "y": 6.5]]) -> Data {
        L.web(["do": "act", "session": "api", "block": "w-1", "n": 3].merging(more) { $1 })
    }
    /// The word of the answer, or the code of a refusal, which is the last frame.
    private func ask(_ bytes: Data = act(), _ line: DchWebLine? = nil, at: UInt = #line) async -> String {
        let line = line ?? self.line(), n = line.frames.count
        line.takes(bytes)
        await until("a reply", at: at) { line.frames.count > n }
        line.settles()
        if let word = L.json(line.frames.last)["act"] as? String { return word }
        await until("the close", at: at) { line.closes == 1 }
        return line.code
    }

    /// The gate of `look`, in its order, before anything of the request is read.
    func testOnlyWhoMayLookMayAct() async {
        for bytes in [Self.act(), L.web(["do": "act"]), L.web(["do": "act", "v": 9])] {
            let plain = await ask(bytes, line(on: .plain)), other = await ask(bytes, line(Self.other)), none = await ask(bytes, line(nil))
            XCTAssertEqual([plain, other, none], ["not_you", "not_you", "not_you"])
            pictures.change { $0 = false }
            let off = await ask(bytes)
            on = false
            let pane = await ask(bytes)
            XCTAssertEqual([off, pane], ["off", "off"])
            on = true
            pictures.change { $0 = true }
        }
        isSignIn = true
        let signIn = await ask()
        isSignIn = false
        let gone = await ask(Self.act(["block": "w-9", "give": true]))
        XCTAssertEqual([signIn, gone], ["no_page", "no_block"])
        XCTAssertEqual(acts.count, 0)
        let it = await ask()
        XCTAssertEqual(it, "done")
        XCTAssertEqual(acts, [WebDeviceAct(number: 3, what: .tap(CGPoint(x: 5, y: 6.5)))])
    }

    /// The same check is handed over, for the moment right before the event.
    func testWhatEndsBetweenTheRequestAndTheEvent() async {
        let ends: [(String, @MainActor (DchWebActTests) -> Void, @MainActor (DchWebActTests) -> Void)] = [
            ("off", { t in t.pictures.change { $0 = false } }, { t in t.pictures.change { $0 = true } }),
            ("off", { $0.on = false }, { $0.on = true }),
            ("no_block", { $0.blockIDs = [] }, { $0.blockIDs = ["w-1"] }),
            ("no_page", { $0.isSignIn = true }, { $0.isSignIn = false }),
        ]
        for (want, ends, back) in ends {
            during = { ends(self) }
            let word = await ask()
            XCTAssertEqual(word, want)
            back(self)
        }
        XCTAssertEqual(acts.count, 0)
    }

    func testWhatIsNoAct() async {
        let big = String(repeating: "a", count: WebDeviceAct.textLimit + 1), tap = ["x": 1, "y": 1]
        let bad: [[String: Any]] = [
            [:], ["tap": tap, "give": true], ["tap": tap, "press": 1], ["tap": tap, "mark": 1], ["tap": tap, "n": 0], ["tap": tap, "n": -1], ["tap": tap, "n": 1.5], ["tap": tap, "n": NSNull()],
            ["tap": ["x": -1, "y": 1]], ["tap": ["x": 1, "y": -0.5]], ["tap": ["x": "1", "y": 1]], ["tap": ["x": true, "y": 1]], ["tap": ["x": 1]], ["tap": ["x": 1, "y": 1, "z": 1]], ["tap": [1, 1]],
            ["scroll": ["x": 1, "y": 1, "dx": 0, "dy": 10_001]], ["scroll": ["x": 1, "y": 1, "dx": 0]], ["scroll": ["x": -1, "y": 1, "dx": 0, "dy": 1]],
            ["text": big, "mark": 1], ["text": "", "mark": 1], ["text": 7, "mark": 1], ["text": "a"], ["text": "a", "mark": 0], ["text": "a", "mark": "1"],
            ["key": "delete", "mark": 1], ["key": "enter"], ["give": false], ["give": 1], ["give": "true"],
        ]
        for fields in bad {
            let code = await ask(Self.act(fields))
            XCTAssertEqual(code, "bad_request", "\(fields.keys.sorted())")
        }
        // No number of JSON, but a parser could take it.
        for raw in ["NaN", "1e999", "-1e999", "Infinity"] {
            let text = #"{"v":1,"do":"act","session":"api","block":"w-1","n":3,"tap":{"x":\#(raw),"y":1}}"#
            let code = await ask(DchFrame.encode(DchFrame.web, Array(text.utf8)))
            XCTAssertEqual(code, "bad_request", raw)
        }
        answer = .outside
        let outside = await ask()
        XCTAssertEqual(outside, "bad_request")
        XCTAssertEqual(acts.count, 1)

        answer = .done(field: nil, taken: true)
        acts = []
        let text = String(big.dropLast())
        for fields in [["text": text, "mark": 4], ["scroll": ["x": 1, "y": 2, "dx": -3.5, "dy": 10_000]], ["give": true]] as [[String: Any]] {
            let word = await ask(Self.act(fields))
            XCTAssertEqual(word, "done")
        }
        for key in ["enter", "tab", "escape", "backspace", "left", "right", "up", "down"] { _ = await ask(Self.act(["key": key, "mark": 4])) }
        XCTAssertEqual(acts.map(\.what), [.text(text, mark: 4), .scroll(CGPoint(x: 1, y: 2), right: -3.5, down: 10_000), .give] + WebKey.allCases.map { .key($0, mark: 4) })
    }

    func testHowTheAnswersRead() async {
        let line = line()
        for (answer, want) in [(WebDeviceActed.stale, "stale"), (.older(taken: false), "stale"), (.inUse, "in_use_there"), (.later, "later"), (.busy, "busy")] {
            self.answer = answer
            let word = await ask(Self.act(), line)
            XCTAssertEqual(word, want)
            XCTAssertEqual(Set(L.json(line.frames.last).keys), ["v", "act"])
        }
        answer = .done(field: WebDeviceField(kind: .password, mark: 12), taken: true)
        _ = await ask(Self.act(), line)
        XCTAssertEqual(L.json(line.frames.last) as NSDictionary, ["v": 1, "act": "done", "taken": true, "field": "password", "mark": 12] as NSDictionary)
        answer = .done(field: WebDeviceField.none, taken: false)
        _ = await ask(Self.act(), line)
        XCTAssertEqual(L.json(line.frames.last) as NSDictionary, ["v": 1, "act": "done", "taken": false, "field": "none"] as NSDictionary)
        // #3672, and the sample of it in docs/protocol/golden.
        answer = .older(taken: true)
        _ = await ask(Self.act(), line)
        let golden = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/protocol/golden/57-web-act-older-picture.json")
        let sample = (try? JSONSerialization.jsonObject(with: Data(contentsOf: golden)) as? [String: Any])?["sample"] as? NSDictionary
        XCTAssertEqual(sample, ["v": 1, "act": "stale", "taken": true])
        XCTAssertEqual(L.json(line.frames.last) as NSDictionary, sample)
        XCTAssertEqual(line.closes, 0, "the connection goes on")
        answer = .noAnswer
        let hangs = await ask(Self.act(), line)
        XCTAssertEqual(hangs, "no_answer")
        XCTAssertEqual(notes.value, [], "nothing in the log says what the person does")
    }

    /// The `look` waits, the `act` passes it, and each gets its answer; a second `act` has to wait for the first.
    func testAnActPassesALookThatWaits() async {
        let line = line(), gate = DchWebShared(false)
        line.takes(L.web(["do": "look", "session": "api", "block": "w-1"]))
        await until("a picture") { line.types.last == DchFrame.webPicture }
        line.settles()
        let number = line.frames.last.map { $0.dropFirst(6).prefix(4).reduce(0) { $0 << 8 | Int($1) } } ?? 0
        page.looks.nap = { _ in while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
        line.takes(L.web(["do": "look", "session": "api", "block": "w-1", "after": number]))
        await until("it waits") { self.page.looks.waiting == 1 }
        during = { while !gate.value, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
        line.takes(Self.act())
        line.takes(Self.act())
        XCTAssertEqual(line.code, "busy")
        line.takes(L.web(["do": "look", "session": "api", "block": "w-1"]))
        XCTAssertEqual(line.code, "busy", "one look at a time, as before")
        gate.change { $0 = true }
        await until("the answer") { L.json(line.frames.last)["act"] as? String == "done" }
        XCTAssertEqual(acts.count, 1)
        XCTAssertEqual(page.looks.waiting, 1, "the look goes on")
        page.shade = 9
        page.looks.acted("w-1")
        await until("its picture") { line.types.last == DchFrame.webPicture }
        XCTAssertEqual(line.closes, 0)
        line.takes(L.carry())
        line.settles()
        XCTAssertEqual(L.json(line.frames.last)["message"] as? String, DchConnection.webOwn)
    }

    /// A connection that closes in the middle sends nothing more to the page, and gives nothing back.
    func testAClosedConnectionEndsItsAct() async {
        let line = line(), isCut = DchWebShared(false), isHere = DchWebShared(false)
        during = {
            isHere.change { $0 = true }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
            isCut.change { $0 = true }
        }
        line.takes(Self.act())
        await until("it runs") { isHere.value }
        line.cut()
        await until("it is told") { isCut.value }
        line.settles()
        XCTAssertEqual(line.frames.count, 0)
    }

    func testARequestPrintsNoText() throws {
        let request = try DchWeb.read(["v": 1, "do": "act", "session": "api", "block": "w-1", "n": 3, "mark": 4, "text": Self.secret])
        var dumped = ""
        dump(request, to: &dumped)
        for text in ["\(request)", String(reflecting: request), dumped] { XCTAssertFalse(text.contains(Self.secret), text) }
    }
}

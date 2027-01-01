import Foundation
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperWebBlock

/// #3516: frame 0x39 over made-up blocks and a made-up port: who may ask, what is checked and when, what one connection may hold, every
/// kind of end and the limits. No socket, no page, no real settings.
@MainActor final class DchWebTests: XCTestCase {
    private typealias L = DchWebLine
    nonisolated private static let phone = TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone", system: "iOS")
    nonisolated private static let mac = TailscaleNode(userID: 1, nodeID: "n-laptop", name: "laptop", system: "macOS")
    nonisolated private static let served = "/tmp/dch-test"
    nonisolated private static let secret = "made-up-key-7"

    private var on = true, folder = served, blocks: [AgentSessionKey: [DchWeb.Block]] = [:], looked = 0
    private var carries = DchWebCarries(), center = NotificationCenter(), lines: [DchWebLine] = []
    private let clock = DchWebClock(), notes = DchWebShared<[String]>([])
    /// What was dialled; `port` answers each, unless `answers` is false: then the row does.
    private let dialled = DchWebShared<[String]>([]), dials = DchWebShared<[@Sendable ((any DchWebPort)?) -> Void]>([]), answers = DchWebShared(true)
    private let ports = DchWebShared<[DchWebFakePort]>([])
    /// Addresses only the row answers, whatever `answers` says; and each dial that was cut before its answer.
    private let quiet = DchWebShared<Set<String>>([]), cuts = DchWebShared<[String]>([])

    override func setUp() async throws {
        carries.center = center
        blocks = [AgentSessionKey(dir: Self.served, name: "api"): [Self.block()]]
    }
    override func tearDown() async throws {
        lines.forEach { $0.cut() }
        lines = []
    }

    private static func block(_ id: String = "w-1", _ url: String = "http://127.0.0.1:49321/r/1", opens: String? = nil, signIn: Bool = false) -> DchWeb.Block {
        let url = URL(string: url)!
        return DchWeb.Block(id: id, title: "Review", address: WebAddress.origin(url), page: WebDevicePage(url: url, address: opens ?? url.absoluteString, isSignIn: signIn))
    }
    private var mine: [DchWeb.Block] {
        get { blocks[AgentSessionKey(dir: Self.served, name: "api")] ?? [] }
        set { blocks[AgentSessionKey(dir: Self.served, name: "api")] = newValue }
    }
    private var web: DchWeb {
        var web = DchWeb()
        web.isOn = { [unowned self] in looked += 1; return on }
        web.folder = { [unowned self] in folder }
        web.blocks = { [unowned self] in blocks[$0] ?? [] }
        web.carries = { [carries] in carries }
        web.connect = { [dialled, dials, ports, answers, quiet, cuts] address, port, _, done in
            dialled.change { $0.append("\(address) \(port)") }
            if answers.value, !quiet.value.contains(address) {
                let fake = DchWebFakePort()
                ports.change { $0.append(fake) }
                done(fake)
            } else {
                dials.change { $0.append(done) }
            }
            return { cuts.change { $0.append("\(address) \(port)") } }
        }
        web.time = clock.time
        web.note = { [notes] line in notes.change { $0.append(line) } }
        return web
    }
    private func line(_ node: TailscaleNode? = phone, holds: Bool = false) -> DchWebLine {
        let line = DchWebLine(node, web, holds: holds)
        lines.append(line)
        return line
    }
    private func until(_ what: String = "", at: UInt = #line, _ met: @MainActor () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !met(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(met(), "never: \(what)", line: at)
    }
    /// The one reply to a request on a connection of its own.
    private func ask(_ fields: [String: Any], from node: TailscaleNode? = phone, at: UInt = #line) async -> [String: Any] {
        let line = line(node)
        line.takes(L.web(fields))
        await until("a reply", at: at) { !line.frames.isEmpty }
        XCTAssertEqual(line.frames.count, 1, line: at)
        let reply = L.json(line.frames.first)
        XCTAssertEqual(line.types.first, reply["code"] == nil ? DchFrame.ok : DchFrame.error, line: at)
        if reply["code"] != nil { await until("the close", at: at) { line.closes == 1 } }
        return reply
    }
    private func code(_ fields: [String: Any], from node: TailscaleNode? = phone, at: UInt = #line) async -> String {
        await ask(fields, from: node, at: at)["code"] as? String ?? "none"
    }
    /// A connection that carries, and its port.
    private func carried(_ node: TailscaleNode? = phone, block: String = "w-1", holds: Bool = false, at: UInt = #line) async throws -> (L, DchWebFakePort) {
        let line = line(node, holds: holds), before = ports.value.count
        line.takes(L.carry(block))
        await until("carried", at: at) { line.types == [DchFrame.ok] }
        line.settles()
        return (line, try XCTUnwrap(ports.value.dropFirst(before).first, line: at))
    }

    // MARK: who may ask

    /// Condition 7. What is sent is not looked at, and neither are the blocks.
    func testADeviceTheOwnerCheckDidNotNameGetsNotYouWhateverItSends() async {
        for node in [nil, TailscaleNode(userID: 1, system: "iOS")] as [TailscaleNode?] {
            for bytes in [L.web(["do": "list", "session": "api"]), L.web(["do": "open", "session": "api", "block": "w-1"]), L.carry(), L.web(["v": 9]),
                          DchFrame.encode(DchFrame.web, Array("no json".utf8))] {
                let line = line(node)
                line.takes(bytes)
                await until("closed") { line.closes == 1 }
                XCTAssertEqual(line.code, "not_you")
                XCTAssertEqual(line.frames.count, 1)
            }
        }
        XCTAssertEqual(dialled.value, [])
        on = false
        let code = await code(["do": "list", "session": "api"], from: nil), bad = await self.code(["v": 9])
        XCTAssertEqual([code, bad], ["off", "off"], "the first thing that is said")
    }

    func testTheWordsStandInOpsForANamedDeviceOnBothPorts() async {
        for (node, listener, want) in [(Self.phone, DchListenerKind.plain, true), (Self.phone, .tls, true), (Self.mac, .plain, true), (nil, .plain, false),
                                       (TailscaleNode(userID: 1), .tls, false)] as [(TailscaleNode?, DchListenerKind, Bool)] {
            let line = DchWebLine(node, web, on: listener)
            lines.append(line)
            line.takes(DchFrame.encode(DchFrame.machineInfo, []))
            await until("0x18") { !line.frames.isEmpty }
            let ops = L.json(line.frames.first)["ops"] as? [String] ?? []
            XCTAssertTrue(ops.contains("history"))
            XCTAssertEqual(ops.filter { $0.hasPrefix("web") }, want ? ["web_blocks", "web_carry"] : [], "\(listener)")
        }
        // A build without it: a type nobody knows, and nothing is said of its size.
        let line = DchWebLine(Self.phone, nil)
        lines.append(line)
        line.takes(L.carry() + Data([DchFrame.webEnd, 0, 0, 0, 0]) + DchFrame.encode(DchFrame.list, []))
        XCTAssertEqual(line.types, [DchFrame.listResp])
        XCTAssertEqual(line.closes, 0)
    }

    /// K1: the system of the whois answer. Anything that is not exactly one of the two words is no phone, and never a reason to refuse the device.
    func testTheWhoisAnswerNamesTheSystem() throws {
        func node(_ more: String) throws -> TailscaleNode? {
            try DchOwnerCheck.parsePeer(Data(#"{"Node":{"StableID":"n2","ComputedName":"my-phone"\#(more)},"UserProfile":{"ID":1}}"#.utf8))
        }
        for (more, system, isPhone) in [(#","Hostinfo":{"OS":"iOS","Hostname":"x"}"#, "iOS", true), (#","Hostinfo":{"OS":"iPadOS"}"#, "iPadOS", true),
                                        (#","Hostinfo":{"OS":"macOS"}"#, "macOS", false), (#","Hostinfo":{"OS":"ios"}"#, "ios", false),
                                        (#","Hostinfo":{"OS":"iOS 27"}"#, "iOS 27", false), (#","Hostinfo":{"OS":5}"#, "", false), (#","Hostinfo":{}"#, "", false),
                                        (#","Hostinfo":"iOS""#, "", false), (#","Hostinfo":null"#, "", false), ("", "", false)] {
            let peer = try XCTUnwrap(try node(more), more)
            XCTAssertEqual(peer.system, system, more)
            XCTAssertEqual(peer.isPhone, isPhone, more)
            XCTAssertEqual(peer.nodeID, "n2", more)
        }
    }

    /// K1: a page the person opened and did not share is there for an iPhone or iPad alone. For the rest no answer differs from that of a block that never was.
    func testAnUnsharedPageIsThereForAPhoneAlone() async {
        var hidden = Self.block("w-2", "http://127.0.0.1:3000/")
        (hidden.isPersons, hidden.isUnshared) = (true, true)
        mine.append(hidden)
        for (system, sees) in [("iOS", true), ("iPadOS", true), ("macOS", false), ("linux", false), ("", false)] {
            let node = TailscaleNode(userID: 1, nodeID: "n-x", name: "x", system: system)
            let list = await ask(["do": "list", "session": "api"], from: node)["blocks"] as? [[String: Any]] ?? []
            XCTAssertEqual(list.compactMap { $0["block"] as? String }, sees ? ["w-1", "w-2"] : ["w-1"], system)
            for request in [["do": "open", "session": "api"], ["do": "carry", "session": "api", "port": 3000]] as [[String: Any]] {
                if sees, request["port"] != nil { continue }   // carried: the row below
                let theirs = await ask(request.merging(["block": "w-2"]) { $1 }, from: node), none = await ask(request.merging(["block": "w-9"]) { $1 }, from: node)
                XCTAssertEqual(theirs["code"] as? String, sees ? nil : "no_block", system)
                if !sees { XCTAssertEqual(theirs as NSDictionary, none as NSDictionary) }
            }
        }
        XCTAssertEqual(dialled.value, [])
        let line = line()
        line.takes(L.carry("w-2", 3000))
        await until("a phone is carried") { line.types == [DchFrame.ok] }
    }

    /// The person stops sharing while another Mac of theirs has the page.
    func testStopSharingCutsAMacAndNotAPhone() async throws {
        let (theirs, port) = try await carried(Self.mac), (phone, other) = try await carried()
        mine[0].isUnshared = true
        carries.look()
        await until("cut") { theirs.closes == 1 }
        XCTAssertEqual(port.now.cuts, 1)
        phone.settles()
        XCTAssertEqual([phone.closes, other.now.cuts], [0, 0])
    }

    /// B4: what the block was opened with, when that is the page on screen and a script took the fragment away.
    func testTheAddressThatOpensThePageAgain() {
        for (asked, shown, want) in [
            ("http://127.0.0.1:3000/r#key=1", "http://127.0.0.1:3000/r", "http://127.0.0.1:3000/r#key=1"), ("http://127.0.0.1:3000#key=1", "http://127.0.0.1:3000/", "http://127.0.0.1:3000#key=1"),
            ("http://LOCALHOST:80/r?a=1#key=1", "http://localhost/r?a=1", "http://LOCALHOST:80/r?a=1#key=1"),
            ("http://127.0.0.1:3000/r#key=1", "http://127.0.0.1:3000/r#two", "http://127.0.0.1:3000/r#two"), ("http://127.0.0.1:3000/r#key=1", "http://127.0.0.1:3000/s", "http://127.0.0.1:3000/s"),
            ("http://127.0.0.1:3000/r#key=1", "http://127.0.0.1:3000/r?a=1", "http://127.0.0.1:3000/r?a=1"), ("http://127.0.0.1:3000/r#key=1", "http://127.0.0.1:3001/r", "http://127.0.0.1:3001/r"),
            ("http://127.0.0.1:3000/r#key=1", "http://localhost:3000/r", "http://localhost:3000/r"), ("http://127.0.0.1:3000/r#key=1", "https://127.0.0.1:3000/r", "https://127.0.0.1:3000/r"),
        ] { XCTAssertEqual(WebBlockCommands.toOpenAgain(asked: asked, shown: URL(string: shown)!), want, shown) }
    }

    // MARK: list and open

    func testTheListSaysWhatADeviceCanDoWithEachBlock() async throws {
        var strict = Self.block("w-2", "http://[::1]/a?token=\(Self.secret)")
        (strict.isStrict, strict.isPersons, strict.isTaken) = (true, true, true)
        mine = [Self.block(opens: "http://127.0.0.1:49321/r/1#key=\(Self.secret)"), strict, Self.block("w-3", "https://127.0.0.1:8443/"), Self.block("w-4", "https://docs.example.test/a"),
                Self.block("w-5", "http://localhost:80/", signIn: true), DchWeb.Block(id: "w-6", title: "x", address: "http://127.0.0.1:1", state: .crashed),
                DchWeb.Block(id: "w-7", state: .unloaded), DchWeb.Block(id: "w-8", state: .loading), DchWeb.Block(id: "w-9", state: .failed)]
        let reply = await ask(["do": "list", "session": "api", "new": 1]), rows = try XCTUnwrap(reply["blocks"] as? [[String: Any]])
        XCTAssertEqual(reply["v"] as? Int, 1)
        XCTAssertEqual(rows.compactMap { $0["way"] as? String }, ["page", "page", "picture", "picture", "none", "none", "none", "none", "none"])
        XCTAssertEqual(rows.compactMap { $0["state"] as? String }, ["page", "page", "page", "page", "page", "crashed", "unloaded", "loading", "failed"])
        XCTAssertEqual(rows.first.map { $0 as NSDictionary }, ["block": "w-1", "title": "Review", "address": "http://127.0.0.1:49321", "way": "page", "state": "page",
                                                              "strict": false, "mine": false, "taken": false])
        XCTAssertEqual(rows.dropFirst().first.map { row in ["strict", "mine", "taken"].map { row[$0] as? Bool } }, [true, true, true])
        XCTAssertFalse("\(reply)".contains(Self.secret))
        let none = await ask(["do": "list", "session": "db"])
        XCTAssertEqual((none["blocks"] as? [Any])?.count, 0)
        XCTAssertEqual(notes.value, [], "a list is no opening")
    }

    /// K5, and the whole address as the block gave it.
    func testOpenGivesOnlyAnAddressOfThisMac() async {
        mine = [Self.block(opens: "http://127.0.0.1:49321/r/1#key=\(Self.secret)")]
        let reply = await ask(["do": "open", "session": "api", "block": "w-1"])
        XCTAssertEqual(reply as NSDictionary, ["v": 1, "address": "http://127.0.0.1:49321/r/1#key=\(Self.secret)", "host": "127.0.0.1", "port": 49321])
        mine = [Self.block("w-1", "http://LOCALHOST/")]
        let plain = await ask(["do": "open", "session": "api", "block": "w-1"])
        XCTAssertEqual([plain["host"] as? String, (plain["port"] as? Int).map(String.init)], ["localhost", "80"])
        for bad in ["http://me:pw@127.0.0.1:49321/r/1", "http://me@127.0.0.1:49321/", "https://127.0.0.1:49321/", "http://127.0.0.1:49322/", "http://localhost:49321/",
                    "http://10.0.0.1:49321/", "file:///etc/hosts", "", "http://127.0.0.1:0/"] {
            mine = [Self.block(opens: bad)]
            let code = await code(["do": "open", "session": "api", "block": "w-1"])
            XCTAssertEqual(code, "not_here", bad)
        }
    }

    /// K9 and condition 13: one line, with the name and the port alone.
    func testAnOpeningIsOneLineOfTheLog() async throws {
        mine = [Self.block(opens: "http://127.0.0.1:49321/r/1#key=\(Self.secret)"), Self.block("w-2", "https://docs.example.test/")]
        _ = await ask(["do": "list", "session": "api"])
        _ = await ask(["do": "open", "session": "api", "block": "w-1"])
        _ = await ask(["do": "open", "session": "api", "block": "w-2"])
        _ = try await carried()
        XCTAssertEqual(notes.value, ["browser page opened from iphone, port 49321"])
        let odd = TailscaleNode(userID: 1, nodeID: "n", name: "a\nb\u{202e}" + String(repeating: "x", count: 99), system: "iOS")
        _ = await ask(["do": "open", "session": "api", "block": "w-1"], from: odd)
        _ = await ask(["do": "open", "session": "api", "block": "w-1"], from: TailscaleNode(userID: 1, nodeID: "n"))
        let last = notes.value.suffix(2)
        XCTAssertFalse(last.joined().contains("\n"))
        XCTAssertLessThan(last.first?.count ?? 999, 110)
        XCTAssertEqual(last.last, "browser page opened from a device, port 49321")
    }

    /// The only place of these files that writes to the log is `note`.
    func testNothingElseWritesToTheLog() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/Server")
        for (name, count) in [("DchWeb.swift", 1), ("DchWebCarry.swift", 0)] {
            let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            XCTAssertEqual(text.components(separatedBy: ".log.").count - 1, count, name)
            for word in ["NSLog", "print(", "os_log", "TraceLog", "Logger("] { XCTAssertFalse(text.contains(word), "\(name): \(word)") }
        }
    }

    func testWhatIsNoRequest() async {
        let open: [String: Any] = ["do": "open", "session": "api", "block": "w-1"], carry: [String: Any] = ["do": "carry", "session": "api", "block": "w-1"]
        for (fields, want) in [(["v": 2, "do": "what"], "version"), (["v": 0, "do": "list", "session": "api"], "bad_request"), (["v": "1", "do": "list", "session": "api"], "bad_request"),
                               (["do": "list"], "bad_request"), (["do": "list", "session": ""], "bad_request"), (["do": "what", "session": "api", "block": "w-1"], "bad_request"),
                               (["do": "open", "session": "api"], "bad_request"), (open.merging(["block": 5]) { $1 }, "bad_request"), (carry, "bad_request"),
                               (carry.merging(["port": 0]) { $1 }, "bad_request"), (carry.merging(["port": 65536]) { $1 }, "bad_request"), (carry.merging(["port": -1]) { $1 }, "bad_request"),
                               (carry.merging(["port": "49321"]) { $1 }, "bad_request"), (carry.merging(["port": 49321.5]) { $1 }, "bad_request")] as [([String: Any], String)] {
            let got = await code(fields)
            XCTAssertEqual(got, want, "\(fields)")
        }
        XCTAssertEqual(dialled.value, [])
    }

    // MARK: the check

    /// Conditions 1, 6 and 8, and the order of the check. Nothing is dialled.
    func testACarryThatIsRefusedDialsNothing() async {
        let all: [(String, String, Int, String, @MainActor () -> Void)] = [
            ("no_block", "w-9", 49321, "no such block", {}),
            ("moved", "w-1", 22, "another port", {}),
            ("moved", "w-1", 80, "no port named is 80, and this names one", {}),
            ("no_block", "w-1", 49321, "a namesake in another folder", { self.blocks = [AgentSessionKey(dir: "/tmp/other", name: "api"): [Self.block()]] }),
            ("no_block", "w-1", 49321, "another session's", { self.blocks = [AgentSessionKey(dir: Self.served, name: "db"): [Self.block()]] }),
            ("not_here", "w-1", 443, "public", { self.mine = [Self.block("w-1", "https://docs.example.test/")] }),
            ("not_here", "w-1", 80, "public, http", { self.mine = [Self.block("w-1", "http://docs.example.test/")] }),
            ("not_here", "w-1", 49321, "https here", { self.mine = [Self.block("w-1", "https://127.0.0.1:49321/")] }),
            ("no_page", "w-1", 49321, "a sign-in", { self.mine = [Self.block(signIn: true)] }),
            ("no_page", "w-1", 49321, "crashed", { self.mine = [DchWeb.Block(id: "w-1", state: .crashed, page: Self.block().page)] }),
            ("no_page", "w-1", 49321, "no page", { self.mine = [DchWeb.Block(id: "w-1")] }),
            ("off", "w-1", 49321, "off", { self.on = false }),
        ]
        for (want, block, port, why, change) in all {
            (on, mine) = (true, [Self.block()])
            change()
            let got = await code(["do": "carry", "session": "api", "block": block, "port": port])
            XCTAssertEqual(got, want, why)
        }
        XCTAssertEqual(dialled.value, [])
        XCTAssertEqual(carries.number, 0)
    }

    /// Condition 2.
    func testEveryCarryIsChecked() async throws {
        _ = try await carried()
        mine = []
        let got = await code(["do": "carry", "session": "api", "block": "w-1", "port": 49321])
        XCTAssertEqual(got, "no_block")
        XCTAssertEqual(dialled.value.count, 1)
    }

    /// Condition 4 and K7: what came behind the request goes nowhere.
    func testTheCheckIsAskedAgainAfterTheDial() async {
        answers.change { $0 = false }
        let changes: [(String, @MainActor () -> Void)] = [("no_block", { self.mine = [] }), ("moved", { self.mine = [Self.block("w-1", "http://127.0.0.1:5000/")] }),
                               ("moved", { self.mine = [Self.block("w-1", "http://localhost:49321/")] }), ("off", { self.on = false })]
        for (want, change) in changes {
            (on, mine) = (true, [Self.block()])
            let line = line(), port = DchWebFakePort()
            line.takes(L.carry() + L.data("POST /\(Self.secret)"))
            await until("dialled") { !self.dials.value.isEmpty }
            change()
            dials.change { let all = $0; $0 = []; return all }.forEach { $0(port) }
            await until("closed") { line.closes == 1 }
            XCTAssertEqual(line.code, want)
            XCTAssertEqual(line.frames.count, 1)
            XCTAssertEqual(port.now.written, [], "no byte passes")
            XCTAssertEqual([port.now.cuts, port.now.asked], [1, 0])
        }
        await until("the places are free") { self.carries.number == 0 }
    }

    /// Condition 5: for localhost both, and the first that answers.
    func testOnlyLiteralAddressesAreDialled() async {
        for (url, want) in [("http://127.0.0.1:81/", ["127.0.0.1 81"]), ("http://[::1]:81/", ["::1 81"]), ("http://localhost:81/", ["::1 81", "127.0.0.1 81"])] {
            dialled.change { $0 = [] }
            mine = [Self.block("w-1", url)]
            let line = line()
            line.takes(L.carry("w-1", 81))
            await until("carried") { line.types == [DchFrame.ok] }
            XCTAssertEqual(dialled.value, want)
        }
        answers.change { $0 = false }
        let line = line(), late = DchWebFakePort(), first = DchWebFakePort()
        line.takes(L.carry("w-1", 81))
        await until("both") { self.dials.value.count == 2 }
        let (a, b) = (dials.value.first, dials.value.last)
        b?(first)
        a?(late)
        await until("carried") { line.types == [DchFrame.ok] }
        XCTAssertEqual([first.now.cuts, late.now.cuts], [0, 1])
    }

    /// #3533: what is still under way is cut once, whatever ended the wait, and nothing that has answered is.
    func testWhatIsStillDialledIsCutAtOnce() async {
        let both = ["127.0.0.1 81", "::1 81"]
        mine = [Self.block("w-1", "http://localhost:81/")]
        answers.change { $0 = false }
        func dialling(at: UInt = #line) async -> (line: L, first: (@Sendable ((any DchWebPort)?) -> Void)?, second: (@Sendable ((any DchWebPort)?) -> Void)?) {
            dials.change { $0 = [] }
            cuts.change { $0 = [] }
            let line = line()
            line.takes(L.carry("w-1", 81))
            await until("both", at: at) { self.dials.value.count == 2 }
            return (line, dials.value.first, dials.value.last)
        }

        let silent = await dialling()
        clock.pass(4.9)
        silent.line.settles()
        XCTAssertEqual(cuts.value, [], "the time is not over")
        clock.pass(0.2)
        await until("too late") { silent.line.closes == 1 }
        await until("both are cut") { self.cuts.value.count == 2 }
        XCTAssertEqual(silent.line.code, "no_answer")

        let refused = await dialling()
        refused.first?(nil)
        XCTAssertEqual(cuts.value, [], "the other one may still answer")
        clock.pass(5.1)
        await until("refused") { refused.line.closes == 1 }
        await until("the other") { !self.cuts.value.isEmpty }
        XCTAssertEqual(cuts.value, ["127.0.0.1 81"])

        let answered = await dialling(), port = DchWebFakePort()
        answered.second?(port)
        await until("carried") { answered.line.types == [DchFrame.ok] }
        await until("the other") { !self.cuts.value.isEmpty }
        clock.pass(5.1)
        answered.line.cut()
        await until("free") { self.carries.number == 0 }
        XCTAssertEqual(cuts.value, ["::1 81"], "once, and not the one that answered")

        let left = await dialling()
        left.line.cut()
        await until("free") { self.carries.number == 0 }
        await until("both are cut") { self.cuts.value.count == 2 }
        clock.pass(5.1)
        XCTAssertEqual(cuts.value.sorted(), both, "once each, with no wait for the time")

        // The first answers before the second is dialled.
        cuts.change { $0 = [] }
        answers.change { $0 = true }
        quiet.change { $0 = ["127.0.0.1"] }
        let quick = line()
        quick.takes(L.carry("w-1", 81))
        await until("carried") { quick.types == [DchFrame.ok] }
        await until("the second") { !self.cuts.value.isEmpty }
        XCTAssertEqual(cuts.value, ["127.0.0.1 81"])
        XCTAssertEqual(ports.value.last?.now.cuts, 0)
    }

    func testNobodyListensOrNobodyAnswersInTime() async {
        answers.change { $0 = false }
        let refused = line()
        refused.takes(L.carry())
        await until("dialled") { self.dials.value.count == 1 }
        dials.value.first?(nil)
        await until("refused") { refused.closes == 1 }
        XCTAssertEqual(refused.code, "no_answer")
        let silent = line(), late = DchWebFakePort()
        silent.takes(L.carry())
        await until("dialled") { self.dials.value.count == 2 }
        clock.pass(4.9)
        silent.settles()
        XCTAssertEqual(silent.closes, 0)
        clock.pass(0.2)
        await until("too late") { silent.closes == 1 }
        XCTAssertEqual(silent.code, "no_answer")
        dials.value.last?(late)
        XCTAssertEqual(late.now.cuts, 1, "one that answers later is not kept")
        await until("free") { self.carries.number == 0 }
    }

    // MARK: the cut

    /// Conditions 3 and 24: each cause, by itself. A cut has no 0x3a.
    func testAPageThatIsGoneOrElsewhereCutsItsConnections() async throws {
        let all: [(String, Bool, @MainActor () -> Void)] = [
            ("closed", true, { self.mine = [] }), ("crashed", true, { self.mine[0].state = .crashed }),
            ("another scheme", true, { self.mine = [Self.block("w-1", "https://127.0.0.1:49321/")] }), ("another host", true, { self.mine = [Self.block("w-1", "http://localhost:49321/")] }),
            ("another port", true, { self.mine = [Self.block("w-1", "http://127.0.0.1:49322/")] }), ("public", true, { self.mine = [Self.block("w-1", "https://docs.example.test/")] }),
            ("switched off", true, { self.on = false }), ("another folder served", true, { self.folder = "/tmp/other" }),
            ("another path", false, { self.mine = [Self.block("w-1", "http://127.0.0.1:49321/r/2?x=1#y")] }), ("another block closed", false, { self.mine.removeLast() }),
        ]
        for (why, cuts, change) in all {
            (on, folder, mine) = (true, Self.served, [Self.block(), Self.block("w-2")])
            let (line, port) = try await carried()
            change()
            carries.look()
            if cuts { await until(why) { line.closes == 1 } } else { line.settles() }
            XCTAssertEqual([line.closes, port.now.cuts, port.now.closed], cuts ? [1, 1, 0] : [0, 0, 0], why)
            XCTAssertEqual(line.types, [DchFrame.ok], "\(why): no end is told")
            line.cut()
        }
        await until("free") { self.carries.number == 0 }
    }

    /// A setting that changed by any way, while something is carried; afterwards nothing listens.
    func testAChangedSettingIsLookedAt() async throws {
        let (line, _) = try await carried()
        center.post(name: UserDefaults.didChangeNotification, object: nil)
        line.settles()
        XCTAssertEqual(line.closes, 0)
        folder = "/tmp/other"
        center.post(name: UserDefaults.didChangeNotification, object: nil)
        await until("cut") { line.closes == 1 }
        await until("free") { self.carries.number == 0 }
        let before = looked
        center.post(name: UserDefaults.didChangeNotification, object: nil)
        XCTAssertEqual(looked, before)
    }

    // MARK: lengths, pieces and time

    /// Condition 9, on the header alone.
    func testLengthsAreJudgedOnTheHeader() async throws {
        func head(_ type: UInt8, _ length: UInt32) -> Data { Data([type]) + withUnsafeBytes(of: length.bigEndian) { Data($0) } }
        let request = line()
        request.takes(head(DchFrame.web, 65536))
        XCTAssertEqual([request.closes, request.frames.count], [0, 0])
        let long = line()
        long.takes(head(DchFrame.web, 65537))
        XCTAssertEqual([long.closes, long.frames.count], [1, 1])
        XCTAssertEqual(long.code, "too_large")
        let (most, port) = try await carried()
        most.takes(L.data(count: 65536))
        most.settles()
        XCTAssertEqual(port.now.written.map(\.count), [65536])
        for (header, why) in [(head(DchFrame.data, 65537), "data"), (head(DchFrame.webEnd, 1), "an end with bytes")] {
            let (line, port) = try await carried()
            line.takes(header)
            XCTAssertEqual([line.closes, line.frames.count], [1, 1], why)
            line.settles()
            XCTAssertEqual(port.now.cuts, 1, why)
        }
        answers.change { $0 = false }
        let early = line()
        early.takes(L.carry() + head(DchFrame.data, 65537))
        XCTAssertEqual(early.closes, 1, "before the check is done too")
    }

    /// K7.
    func testOnePieceIsHeldUntilTheCheckIsDone() async {
        answers.change { $0 = false }
        let line = line(), port = DchWebFakePort()
        line.takes(L.carry() + L.data("GET / ") + L.end)
        await until("dialled") { self.dials.value.count == 1 }
        dials.value.first?(port)
        await until("written") { port.now.finished == 1 }
        XCTAssertEqual(port.now.written, [Data("GET / ".utf8)])
        let second = self.line(), other = DchWebFakePort()
        second.takes(L.carry() + L.data("a") + L.data("b"))
        XCTAssertEqual([second.closes, second.frames.count], [1, 0])
        await until("dialled, or not any more") { self.dials.value.count == 2 || self.carries.number == 1 }
        dials.value.dropFirst().first?(other)
        await until("free") { self.carries.number == 1 }
        XCTAssertEqual(other.now.written, [])
    }

    /// Condition 10: a device that does not take its piece stops the reading, and a port that does not take its piece stops the device's.
    func testOnePieceEachWay() async throws {
        let (line, port) = try await carried(holds: true)
        XCTAssertEqual(port.now.asked, 0, "the answer itself is not taken yet")
        line.takesAll()
        await until("read") { port.now.asked == 1 }
        port.gives(.bytes(Data("one".utf8)))
        await until("sent") { line.waitingSends == 1 }
        line.settles()
        XCTAssertEqual(port.now.asked, 1)
        line.takesAll()
        await until("read again") { port.now.asked == 2 }
        XCTAssertEqual(line.frames.last, L.data("one"))

        port.state.change { $0.takes = false }
        line.takes(L.data("a") + L.data("b") + L.data("c") + L.end)
        line.settles()
        XCTAssertEqual(port.now.written, [Data("a".utf8)])
        port.takesOne()
        await until("the next") { port.now.written.count == 2 }
        XCTAssertEqual(port.now.finished, 0)
        port.state.change { $0.takes = true }
        port.takesOne()
        await until("all, then the end") { port.now.finished == 1 }
        XCTAssertEqual(port.now.written.map { String(decoding: $0, as: UTF8.self) }, ["a", "b", "c"])
        XCTAssertEqual(line.closes, 0)
    }

    /// Silence ends nothing and sets no timer; a piece nobody takes ends it after 60 s, on either side.
    func testOnlyAPieceNobodyTakesEndsIt() async throws {
        let (quiet, port) = try await carried()
        clock.pass(60)   // those of the dial and of the answer
        quiet.settles()
        XCTAssertEqual(clock.waiting, 0)
        for _ in 0..<20 { clock.pass(60); quiet.settles() }
        XCTAssertEqual([quiet.closes, clock.waiting], [0, 0])
        port.gives(.bytes(Data("late".utf8)))
        await until("the long poll's answer") { quiet.frames.last == L.data("late") }

        port.state.change { $0.takes = false }
        quiet.takes(L.data("x"))
        clock.pass(59)
        quiet.settles()
        XCTAssertEqual(quiet.closes, 0)
        clock.pass(61)
        await until("the port is stuck") { quiet.closes == 1 }
        XCTAssertEqual(port.now.cuts, 1)

        let (slow, other) = try await carried(holds: true)
        slow.takesAll()
        await until("read") { other.now.asked == 1 }
        clock.pass(30)
        other.gives(.bytes(Data("x".utf8)))
        await until("sent") { slow.waitingSends == 1 }
        clock.pass(31)   // the timer of the answer comes due; this piece is 31 s old
        slow.settles()
        XCTAssertEqual(slow.closes, 0)
        clock.pass(30)
        await until("the device is stuck") { slow.closes == 1 }
        XCTAssertEqual(slow.types, [DchFrame.ok, DchFrame.data], "no end is told")
    }

    /// The system's own buffer: nothing more is read while too much waits there, and a device that takes none of it for 60 s is gone.
    func testTheSystemsBufferIsNotFilled() async {
        let unsent = DchWebShared(200 << 10), queue = DispatchQueue(label: "test.web.room"), port = DchWebFakePort(), closes = DchWebShared(0)
        let carry = DchWebCarry(queue: queue, link: .init(send: { $1(false) }, close: { _ in closes.change { $0 += 1 } }, unsent: { unsent.value }, isFree: {}), time: clock.time)
        carry.begins(at: port)
        await until("read") { port.now.asked == 1 }
        port.gives(.bytes(Data("x".utf8)))
        await until("it waits") { self.clock.waiting == 2 }   // that of the piece, and the next look
        XCTAssertEqual(port.now.asked, 1)
        unsent.change { $0 = DchWebCarry.mostUnsent }
        clock.pass(1)
        await until("read again") { port.now.asked == 2 }
        unsent.change { $0 = 200 << 10 }
        port.gives(.bytes(Data("x".utf8)))
        for _ in 0..<400 where closes.value == 0 {
            queue.sync {}
            clock.pass(0.25)
        }
        await until("gone") { closes.value == 1 }
        XCTAssertEqual([port.now.asked, port.now.cuts], [2, 1])
    }

    // MARK: the ends

    func testAHalfCloseGoesEitherWay() async throws {
        let (line, port) = try await carried()
        line.takes(L.data("all I ask") + L.end)
        await until("told") { port.now.finished == 1 }
        port.gives(.bytes(Data("answer".utf8)))
        await until("the answer after it") { line.frames.last == L.data("answer") }
        await until("read on") { port.now.asked == 2 }
        port.gives(.end)
        await until("both ended") { line.closes == 1 }
        XCTAssertEqual(line.types, [DchFrame.ok, DchFrame.data, DchFrame.webEnd])
        line.settles()
        XCTAssertEqual([port.now.closed, port.now.cuts], [1, 0], "a whole one is no reset")

        let (second, other) = try await carried()
        other.gives(.end)
        await until("told") { second.types == [DchFrame.ok, DchFrame.webEnd] }
        second.takes(L.data("still"))
        await until("written") { other.now.written == [Data("still".utf8)] }
        XCTAssertEqual([second.closes, other.now.asked], [0, 1])
        second.takes(L.end)
        await until("both ended") { second.closes == 1 }
        XCTAssertEqual([other.now.finished, other.now.closed, other.now.cuts], [1, 1, 0])

        let (third, last) = try await carried()
        third.takes(L.end + L.data("after the end"))
        await until("against the rule") { third.closes == 1 }
        XCTAssertEqual([last.now.written.count, last.now.cuts], [0, 1])
    }

    func testACutNeverLooksLikeAnEnd() async throws {
        let (line, port) = try await carried()
        port.gives(.bytes(Data("half".utf8)))
        await until("read on") { port.now.asked == 2 }
        port.gives(.failed)
        await until("reset there") { line.closes == 1 }
        XCTAssertEqual(line.types, [DchFrame.ok, DchFrame.data])
        let (second, other) = try await carried()
        second.takes(L.data("half"))
        second.cut()
        second.settles()
        XCTAssertEqual([other.now.finished, other.now.closed, other.now.cuts], [0, 0, 1], "cut here: the server gets a reset")
        let (third, last) = try await carried()
        last.state.change { $0.takes = false }
        third.takes(L.data("x"))
        last.takesOne(false)
        await until("not taken there") { third.closes == 1 }
        XCTAssertEqual(third.types, [DchFrame.ok])
    }

    // MARK: limits and company

    /// Condition 11.
    func testTheLimits() async {
        func idle() -> DchWebCarry { DchWebCarry(queue: DispatchQueue(label: "test.web.idle"), link: .init(send: { _, _ in }, close: { _ in }, unsent: { 0 }, isFree: {}), time: clock.time) }
        func fill(_ n: Int, _ block: (Int) -> String, _ device: (Int) -> String) -> [Int] { (0..<n).compactMap { carries.enter(block: block($0), device: device($0), idle()) } }
        let port: [String: Any] = ["do": "carry", "session": "api", "block": "w-1", "port": 49321]
        for (why, n, block, device) in [("a block", 16, { _ in "w-1" }, { "d\($0)" }), ("a device", 32, { "b\($0)" }, { _ in "n-phone" }),
                                        ("all", 64, { "b\($0)" }, { "d\($0)" })] as [(String, Int, (Int) -> String, (Int) -> String)] {
            dialled.change { $0 = [] }
            let places = fill(n, block, device)
            XCTAssertEqual(places.count, n, why)
            var got = await code(port)
            XCTAssertEqual(got, "full", why)
            XCTAssertEqual(dialled.value, [], why)
            places.first.map { carries.leave($0) }
            let line = line()
            line.takes(L.carry())
            await until("the last place") { line.types == [DchFrame.ok] }
            got = await code(port)
            XCTAssertEqual(got, "full", "\(why): that was the last")
            line.cut()
            await until("free again") { self.carries.number == n - 1 }
            places.forEach { carries.leave($0) }
        }
    }

    func testEveryEndFreesThePlace() async throws {
        let all: [(String, @MainActor (DchWebLine, DchWebFakePort) -> Void)] = [("the device", { line, _ in line.cut() }), ("the server stops", { line, _ in line.queue.sync { line.conn.serverStop() } }),
                            ("a reset there", { _, port in port.gives(.failed) }), ("both ended", { line, port in port.gives(.end); line.takes(DchWebLine.end) }),
                            ("a cut", { _, _ in self.mine = []; self.carries.look() })]
        for (why, ends) in all {
            mine = [Self.block()]
            let (line, port) = try await carried()
            XCTAssertEqual(carries.number, 1, why)
            ends(line, port)
            await until(why) { self.carries.number == 0 && line.closes == 1 }
        }
        // The device leaves while the port is dialled: free at once, and the port is let go of when it answers.
        mine = [Self.block()]
        answers.change { $0 = false }
        let line = line(), port = DchWebFakePort()
        line.takes(L.carry())
        await until("dialled") { self.dials.value.count == 1 }
        line.cut()
        await until("free") { self.carries.number == 0 }
        dials.value.first?(port)
        await until("let go of") { port.now.cuts == 1 }
        XCTAssertEqual(port.now.asked, 0)
    }

    /// #3533: a page's silent connection is no reason to keep the Mac awake, whatever its server pushes; a device that sends is one.
    func testASilentCarriedConnectionIsNoKeepAwakeClient() async throws {
        let (carried, port) = try await carried(), plain = line(), now = DchWebShared(Date(timeIntervalSince1970: 1_000))
        carried.queue.sync { carried.conn.clock = { now.value } }
        func count() -> Int { carried.queue.sync { DchSessionServer.keepAwakeClients([carried.conn, plain.conn]) } }
        carried.takes(L.data("GET"))
        carried.settles()
        XCTAssertEqual(count(), 2, "the device sends")
        now.change { $0 += 10 }
        XCTAssertEqual(count(), 2, "at the next look still")
        now.change { $0 += 2 }
        XCTAssertEqual(count(), 1, "silent: only the ordinary one")
        port.gives(.bytes(Data("ping".utf8)))
        carried.settles()
        XCTAssertEqual(carried.types.last, DchFrame.data)
        XCTAssertEqual(count(), 1, "what the server pushes does not count")
        carried.takes(L.data("GET"))
        carried.settles()
        XCTAssertEqual(count(), 2, "in use again")
        now.change { $0 -= 3_600 }
        XCTAssertEqual(count(), 1, "a clock set back does not hold it for an hour")
    }

    /// Condition 12, in either order.
    func testACarriedPageHasItsConnectionForItself() async throws {
        for (type, payload) in [(DchFrame.attach, #"{"name":"api"}"#), (DchFrame.ctl, #"{"argv":["--read","api"]}"#), (DchFrame.watch, "{}"), (DchFrame.signIn, "{}"), (DchFrame.list, ""),
                                (DchFrame.web, #"{"v":1,"do":"list","session":"api"}"#), (0x7f, "")] as [(UInt8, String)] {
            let (line, port) = try await carried()
            line.takes(DchFrame.encode(type, Array(payload.utf8)))
            XCTAssertEqual(line.closes, 1, "\(type)")
            XCTAssertEqual(L.json(line.frames.last)["message"] as? String, DchConnection.carriesOnly)
            line.settles()
            XCTAssertEqual(port.now.cuts, 1)
        }
        dialled.change { $0 = [] }
        let tls = DchWebLine(Self.phone, web, on: .tls)
        lines.append(tls)
        tls.conn.signIn = DchSignIn(isOn: { false }, turnOff: {}, engine: { nil })
        tls.takes(DchFrame.encode(DchFrame.signIn, json: ["v": 1, "do": "list"]))
        await until("signed in, or not") { tls.frames.count == 1 }
        tls.settles()
        tls.takes(L.carry())
        XCTAssertEqual(L.json(tls.frames.last)["message"] as? String, DchConnection.webOwn)
        XCTAssertEqual(tls.closes, 0, "what was there goes on")

        let watching = line()
        watching.conn.watch = DchWatchHub(now: { 0 }, schedule: { _, _ in {} })
        watching.queue.sync {
            watching.conn.watch?.remoteDir = { Self.served }
            watching.conn.watch?.sidekick = { DchSidekickOps.Value(pattern: "", updated: 0) }
            watching.conn.watch?.island(DchWatchHub.Cache(dir: Self.served, rows: []))
        }
        watching.takes(DchFrame.encode(DchFrame.watch, []))
        XCTAssertTrue(watching.conn.watching)
        watching.takes(L.carry())
        XCTAssertEqual(L.json(watching.frames.last)["message"] as? String, DchConnection.webOwn)
        XCTAssertEqual(dialled.value, [])
    }

    func testASecondRequestWhileOneRunsIsBusy() async {
        let line = line()
        line.takes(L.web(["do": "list", "session": "api"]) + L.carry())
        await until("both answered") { line.frames.count == 2 }
        XCTAssertEqual(L.json(line.frames.first)["code"] as? String, "busy")
        XCTAssertEqual(line.types.last, DchFrame.ok)
        XCTAssertEqual(line.closes, 0)
        line.settles()
        line.takes(L.carry())
        await until("then it carries") { self.ports.value.count == 1 }
    }
}

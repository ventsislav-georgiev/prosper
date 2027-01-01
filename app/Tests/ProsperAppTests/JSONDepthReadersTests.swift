import Foundation
@testable import ProsperApp
import ProsperControl
@testable import ProsperDCH
@testable import ProsperEngine
import ProsperEngineKernel
import XCTest

/// #3606: what other programs write as JSON (a transcript, X-ray, History, the phone, the model server's requests, dch's
/// short answers) nests 64 levels at most, looked at before a decoder goes a call deeper for each. A deeper text is taken
/// as broken JSON is. No dch, no network, no pasteboard, no real transcript.
final class JSONDepthReadersTests: XCTestCase {
    private static func lists(_ n: Int) -> String { String(repeating: "[", count: n) + String(repeating: "]", count: n) }
    private static func maps(_ n: Int) -> String { String(repeating: #"{"a":"#, count: n) + "1" + String(repeating: "}", count: n) }

    /// `text` with a value of any shape at `@`, which stands `at` levels deep.
    private struct Reader: Sendable {
        let name: String
        let at: Int
        let text: String
        let reads: @Sendable (Data) -> Bool

        init(_ name: String, at: Int = 1, _ text: String, _ reads: @escaping @Sendable (Data) -> Bool) {
            (self.name, self.at, self.text, self.reads) = (name, at, text, reads)
        }

        func reads(_ n: Int, _ nest: (Int) -> String) -> Bool {
            reads(Data(text.replacingOccurrences(of: "@", with: nest(n - at)).utf8))
        }
    }

    private static func words(_ d: Data) -> String { String(decoding: d, as: UTF8.self) }

    /// The reason and the text of a line shown as unreadable; nil for a line that was read.
    private static func failed(_ e: DecodedEntry) -> (reason: String, raw: String?)? {
        for case .block(.failed(let reason, let raw), _) in e.items { return (reason, raw?.text) }
        return nil
    }

    private static let transcript: [Reader] = [
        Reader("transcript line", at: 4, #"{"type":"assistant","message":{"role":"assistant","model":"claude-opus-4-5","content":[{"type":"tool_use","id":"t1","name":"Deep","input":@}]}}"#) {
            let e = TranscriptDecoder.decode(line: $0)
            return failed(e) == nil && !e.items.isEmpty
        },
        Reader("model and effort", at: 2, #"{"type":"assistant","message":{"model":"claude-opus-4-5","other":@}}"#) {
            AgentModelEffort.parse($0)?.model == "claude-opus-4-5"
        },
    ]

    private static let chapters = #"{"schema":1,"chapters":[{"anchor":"f3a41c:900","offset":900,"i":7,"title":"Ship the api fix","kind":"prompt","other":@}],"refs":[]}"#

    private static let xray: [Reader] = [
        Reader("chapters", at: 3, chapters) { XrayChapters.parse($0)?.count == 1 },
        Reader("chapters in the panel", at: 3, chapters) { XrayPanelModel.parse(.chapters, (0, $0)).chapters?.count == 1 },
        Reader("anchors", at: 3, chapters) { XrayPanelModel.anchors($0).count == 1 },
        Reader("chapters for ctl", at: 3, chapters) { ControlFar.entries($0, since: nil, limit: 10) != nil },
        Reader("a follow's snapshot", at: 4, #"{"schema":1,"snapshot":"# + chapters + "}") {
            XrayStateBuilder().take([$0], 1).built?.state.chapters?.count == 1
        },
        Reader("a follow's reset", #"{"schema":1,"reset":{},"other":@}"#) { XrayFirstAnswer.reset([$0]) },
        Reader("recap", #"{"schema":1,"chapters":[],"refs":[],"other":@}"#) { XrayRecap.parse($0) != nil },
        Reader("refs", #"{"schema":1,"refs":[],"other":@}"#) { XrayRefs.parse($0) != nil },
        Reader("search", #"{"schema":1,"hits":[],"other":@}"#) { XraySearch.parse($0) != nil },
        Reader("one ref", at: 2, #"{"schema":1,"first":{"session":"api","key":"k","shape":"file","text":"t","other":@}}"#) {
            XrayRefStream.parse($0).first != nil
        },
        Reader("memory", #"{"memory":{"id":"m1","title":"Notes"},"other":@}"#) { XrayMemory.parse($0).items.count == 1 },
        Reader("tasks", #"{"task":{"id":"1","title":"Ship","status":"pending"},"other":@}"#) { XrayTasks.parse($0).tasks.count == 1 },
        Reader("schedules", #"{"schedule":{"id":"c1","kind":"cron"},"other":@}"#) { XraySchedules.parse([$0]).schedules.count == 1 },
        Reader("a kept answer", #"{"stale":true,"other":@}"#) { XrayReader.keptAnswer($0) },
        Reader("a kept answer in the panel", #"{"stale":true,"other":@}"#) { XrayPanelModel.staleHeader($0).stale },
        Reader("an answer sent", #"{"answered":true,"other":@}"#) { XrayAnswerResult.parse($0)?.answered == true },
        Reader("a far tail", #"{"ok":true,"text":"t","other":@}"#) { XrayFarWire.tail(0, $0) == .text("t", cut: false) },
        Reader("usage", AgentStatsTests.fixture.replacingOccurrences(of: #""schema": 1,"#, with: #""schema": 1, "other": @,"#)) {
            (try? AgentStatsDoc.decode($0)) != nil
        },
    ]

    private static let history: [Reader] = [
        Reader("history", at: 2, #"[{"name":"api","file":"api.json","other":@}]"#) {
            AgentIsland.parseHistory($0, dir: "/Users/example/dch-depth").map(\.name) == ["api"]
        },
        Reader("history of other Macs", at: 2, #"[{"host":"mini","name":"api","other":@}]"#) { AgentSidebar.parseRemoteHistory($0)?.count == 1 },
    ]

    private static let phone: [Reader] = [
        Reader("a request", #"{"name":"api","other":@}"#) { DchFrame.request($0)?["name"] as? String == "api" },
        Reader("sidekick", #"{"pattern":"-x$","updated":1,"other":@}"#) { DchSidekickOps.parse($0) != nil },
        Reader("groups", #"{"other":@}"#) { if case .success = DchGroupsOps.parse($0) { true } else { false } },
        Reader("chat", #"{"messages":[{"role":"user","content":"hi"}],"other":@}"#) { DchChat.parse($0) != nil },
        Reader("an upload", #"{"id":"0123ABCD-0123-4ABC-8DEF-0123456789AB","date":"2026-12-25T10:00:00.000Z","kind":"text","size":1,"sha256":"\#(String(repeating: "a", count: 64))","other":@}"#) {
            DchClipboardOps.upload($0) != nil
        },
        // a type it does not know: nothing is read or written for it
        Reader("clipboard", #"{"other":@}"#) { data in
            var ops = DchClipboardOps()
            ops.enabled = { true }
            ops.log = { _, _ in }
            let got = Box()
            ops.handle(0, data, send: { _ in false }, reply: { got.add(words($0)) })
            return got.all.last?.contains("unknown request") == true
        },
    ]

    private static let server: [Reader] = [
        Reader("chat request", #"{"model":"m","messages":[{"role":"user","content":"hi"}],"other":@}"#) { OpenAIChatRequest(data: $0) != nil },
        Reader("responses request", #"{"model":"m","input":"hi","other":@}"#) { ResponsesRequest(data: $0) != nil },
        Reader("tool calls in a list", at: 3, #"[TOOL_CALLS][{"name":"f","arguments":{"a":@}}]"#) {
            ToolCallParser.parse(words($0), format: .mistral).toolCalls.count == 1
        },
        Reader("a tool call", at: 2, #"<tool_call>{"name":"f","arguments":{"a":@}}</tool_call>"#) {
            ToolCallParser.parse(words($0), format: .hermesJSON).toolCalls.map(\.name) == ["f"]
        },
        Reader("a tool's value", at: 0, "<tool_call><function=f><parameter=a>@</parameter></function></tool_call>") {
            ToolCallParser.parse(words($0), format: .qwenXML).toolCalls.first?.argumentsJSON.hasPrefix(#"{"a":""#) == false
        },
        Reader("a tool's arguments", #"{"a":@}"#) {
            SchemaValidator.validate(toolCalls: [ParsedToolCall(id: "1", name: "f", argumentsJSON: words($0))],
                                     against: [["function": ["name": "f", "parameters": ["type": "object"] as [String: any Sendable]] as [String: any Sendable]]]).isEmpty
        },
    ]

    private static let answers: [Reader] = [
        Reader("an action", #"{"name":"api","result":"ok","other":@}"#) { AgentIsland.jsonLine(words($0))?.result == "ok" },
        Reader("a group's rename", #"{"moved":1,"result":"ok","other":@}"#) { DchGroupRename.answer($0).isOK },
        Reader("a far file", #"{"ok":true,"path":"/Users/example/a.txt","text":"t","other":@}"#) {
            AgentFarFile.answer(0, $0) == .file(path: "/Users/example/a.txt", text: "t", cut: false)
        },
        Reader("a start", #"{"name":"api","result":"started","other":@}"#) {
            var a = AgentRemoteStart.Answer(name: "api")
            return a.add($0 + Data("\n".utf8))
        },
        Reader("a message", #"{"name":"api","result":"ok","other":@}"#) { AgentWindowDriver.sayReply(words($0))?.result == "ok" },
        Reader("a message by ctl", #"{"name":"api","result":"ok","other":@}"#) {
            (try? DCHControlSessions.sayAnswer($0, title: "api")) == .object(["delivered": .bool(true)])
        },
        Reader("a shell's stop", #"{"name":"api","result":"ok","other":@}"#) { AgentWindowModel.stopShellReason($0) == nil },
        Reader("an agent's view", #"{"name":"api","result":"switched","other":@}"#) { AgentWindowModel.viewAgentResult($0, target: "a1") == .shown("a1") },
        Reader("a file put", #"{"ok":true,"path":"/Users/example/a.txt","size":3,"other":@}"#) { DchPutFile.arrived(in: $0, name: "a.txt", size: 3) != nil },
        Reader("an image put", #"{"message":"no room","other":@}"#) { DchPut.word("message", $0) == "no room" },
        Reader("a shim's handshake", #"{"interface":"1.0","name":"shim","verbs":[],"compat_dch":"1.240.0","other":@}"#) { BackendInfo.parse($0) != nil },
        Reader("gh's error", at: 1, #"{"errors":[{"message":"no"}],"other":@}"#) { GitHubCLI.errorMessage($0) == "no" },
        Reader("tailscale's peer", #"{"UserProfile":{"ID":7},"Node":{"StableID":"n1"},"other":@}"#) { (try? DchOwnerCheck.parsePeer($0))?.userID == 7 },
        Reader("tailscale's state", #"{"BackendState":"Running","Self":{"UserID":7},"other":@}"#) { (try? DchOwnerCheck.parseHost($0))?.userID == 7 },
        Reader("a folder's use", at: 2, #"[{"path":"/a","use":"none_seen","by":[],"complete":true,"conversations":[],"conversations_total":0,"other":@}]"#) {
            CleanupUse.read($0, for: ["/a"], now: Date(timeIntervalSince1970: 1_800_000_000))["/a"]?.unclear.contains(.unreadable) == false
        },
    ]

    private static let all = transcript + xray + history + phone + server + answers

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [String] = []
        func add(_ s: String) { lock.withLock { got.append(s) } }
        var all: [String] { lock.withLock { got } }
    }

    private func check(_ readers: [Reader], line: UInt = #line) {
        for reader in readers {
            for (kind, nest) in [("lists", Self.lists), ("maps", Self.maps)] {
                XCTAssertTrue(reader.reads(64, nest), "\(reader.name), \(kind): 64", line: line)
                XCTAssertFalse(reader.reads(65, nest), "\(reader.name), \(kind): 65", line: line)
            }
        }
    }

    func testATranscriptLineNestsSixtyFourLevelsAndNoMore() { check(Self.transcript) }
    func testAnXrayAnswerNestsSixtyFourLevelsAndNoMore() { check(Self.xray) }
    func testHistoryNestsSixtyFourLevelsAndNoMore() { check(Self.history) }
    func testAFrameFromThePhoneNestsSixtyFourLevelsAndNoMore() { check(Self.phone) }
    func testARequestOfTheModelServerNestsSixtyFourLevelsAndNoMore() { check(Self.server) }
    func testAShortAnswerNestsSixtyFourLevelsAndNoMore() { check(Self.answers) }

    /// A turn's card: its parse belongs to the main actor.
    @MainActor func testAChaptersTextNestsSixtyFourLevelsAndNoMore() {
        for nest in [Self.lists, Self.maps] {
            func text(_ n: Int) -> Data { Data(#"{"schema":1,"entries":[{"role":"user","text":"hi","other":\#(nest(n - 3))}]}"#.utf8) }
            XCTAssertTrue(XrayChapterRead.parse(text(64)) != nil)
            XCTAssertTrue(XrayChapterRead.parse(text(65)) == nil)
        }
    }

    /// A command from the phone: one that is read names an unknown command, a too deep one is malformed.
    func testACommandOfThePhoneNestsSixtyFourLevelsAndNoMore() async {
        let ops = DchCommandOps(enabled: { true }, registry: { nil }, fans: .init(read: { [] }))
        for nest in [Self.lists, Self.maps] {
            for (n, malformed) in [(64, false), (65, true)] {
                let got = Box()
                await ops.handle(DchFrame.runCommand, Data(#"{"id":"nobody.none","other":\#(nest(n - 1))}"#.utf8)) { got.add(Self.words($0)) }
                XCTAssertEqual(got.all.count, 1)
                XCTAssertEqual(got.all.last?.contains("malformed"), malformed, "\(n)")
            }
        }
    }

    /// The task files beside a transcript and the phone's library.
    func testAFileNestsSixtyFourLevelsAndNoMore() throws {
        for (kind, nest) in [("lists", Self.lists), ("maps", Self.maps)] {
            for (n, read) in [(64, true), (65, false)] {
                let dir = tempDir()
                try Data(#"{"id":"1","subject":"Ship","status":"pending","other":\#(nest(n - 1))}"#.utf8).write(to: dir.appendingPathComponent("1.json"))
                XCTAssertEqual(AgentTaskStore.read(dir)?.map(\.text) ?? [], read ? ["Ship"] : [], "\(kind) \(n)")
                let library = dir.appendingPathComponent("library")
                try Data(nest(n).utf8).write(to: library)
                XCTAssertEqual(DchLibraryOps.read(library).error, read ? nil : "malformed JSON", "\(kind) \(n)")
            }
        }
    }

    /// On a thread of 512 KB, where 470 nested objects end the program. 65 levels go first: a reader without the look takes
    /// those, and the 512 are then never given to it.
    private func onASmallThread(_ work: @escaping @Sendable (Box) -> Void) -> [String] {
        let box = Box(), done = expectation(description: "thread")
        let thread = Thread { work(box); done.fulfill() }
        thread.stackSize = 512 << 10
        thread.start()
        wait(for: [done], timeout: 120)
        return box.all
    }

    func testFiveHundredAndTwelveLevelsOnASmallThreadAreUnreadable() {
        let wrong = onASmallThread { box in
            for reader in Self.all {
                for nest in [Self.lists, Self.maps] {
                    guard !reader.reads(65, nest) else { box.add("\(reader.name): 65"); continue }
                    if reader.reads(512, nest) { box.add("\(reader.name): 512") }
                }
            }
        }
        XCTAssertEqual(wrong, [])
    }

    /// The line stays in the transcript with its text, as a broken one does, and the line after it is read.
    func testATooDeepLineOfATranscriptIsShownAndTheNextOneIsRead() {
        let wrong = onASmallThread { box in
            for levels in [65, 512] {
                let deep = #"{"type":"user","toolUseResult":"# + Self.maps(levels - 1) + "}"
                let next = #"{"type":"user","message":{"role":"user","content":"the next prompt"}}"#
                var buffer = LineBuffer()
                let lines = buffer.feed(Data((deep + "\n" + next + "\n").utf8), at: 0)
                guard lines.count == 2, let first = lines.first, let last = lines.last else { box.add("\(levels): \(lines.count) lines"); return }
                guard let shown = Self.failed(TranscriptDecoder.decode(first)) else { box.add("\(levels): not unreadable"); return }
                if shown.reason != "Unreadable entry" { box.add("\(levels): \(shown.reason)") }
                if shown.raw?.hasPrefix(#"{"type":"user","toolUseResult":{"a":"#) != true { box.add("\(levels): no text") }
                var said: [String] = []
                for case .block(.user(let c), _) in TranscriptDecoder.decode(last).items { said.append(c.text) }
                if said != ["the next prompt"] { box.add("\(levels): then \(said)") }
            }
        }
        XCTAssertEqual(wrong, [])
    }

    /// A line that is too deep and one that is broken are the same to each reader of many lines: passed over, the rest read.
    func testALineTooDeepIsPassedOverAsABrokenOne() {
        for bad in [Self.maps(65), "{"] {
            let tasks = XrayTasks.parse(Data((bad + "\n" + #"{"task":{"id":"1","title":"Ship","status":"pending"}}"# + "\n").utf8))
            XCTAssertEqual(tasks.tasks.count, 1)
            XCTAssertEqual(tasks.skippedLines, 1)
            let memory = XrayMemory.parse(Data((bad + "\n" + #"{"memory":{"id":"m1","title":"Notes"}}"#).utf8))
            XCTAssertEqual(memory.items.count, 1)
            XCTAssertEqual(memory.skippedLines, 1)
            XCTAssertEqual(AgentWindowDriver.sayReply(#"{"result":"ok"}"# + "\n" + bad)?.result, "ok")
            // a follow: the state it has stays
            let snapshot = #"{"schema":1,"snapshot":"# + Self.chapters.replacingOccurrences(of: "@", with: "1") + "}"
            XCTAssertEqual(XrayStateBuilder().take([Data(snapshot.utf8), Data(bad.utf8)], 1).built?.state.chapters?.count, 1)
            // a value the model wrote stays the text it is
            let call = ToolCallParser.parse("<tool_call><function=f><parameter=a>\(bad)</parameter></function></tool_call>", format: .qwenXML)
            let args = call.toolCalls.first.flatMap { JSONDepth.object(Data($0.argumentsJSON.utf8)) as? [String: String] }
            XCTAssertEqual(args, ["a": bad])
        }
    }

    /// The caller keeps the records it has, as for a call that failed: never an empty History.
    func testTooDeepAHistoryOfOtherMacsIsNoAnswer() {
        for nest in [Self.lists, Self.maps] {
            XCTAssertTrue(AgentSidebar.parseRemoteHistory(Data(#"[{"host":"mini","name":"api","other":\#(nest(63))}]"#.utf8)) == nil)
        }
        XCTAssertEqual(AgentSidebar.parseRemoteHistory(Data("[]".utf8))?.count, 0)
    }

    private struct Counted: Decodable, Equatable { let n: Int, at: Date? }

    func testTheDecoderHandedInIsUsedAndAFaultIsADecodersFault() throws {
        let iso = JSONDecoder()
        iso.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try JSONDepth.decode(Counted.self, from: Data(#"{"n":1,"at":"1970-01-01T00:00:10Z"}"#.utf8), with: iso),
                       Counted(n: 1, at: Date(timeIntervalSince1970: 10)))
        // a part of a buffer, whose first index is not 0
        XCTAssertEqual(try JSONDepth.decode([Int].self, from: Data("x[1]".utf8).dropFirst()), [1])
        for text in ["", "[", "[1]\0", Self.lists(65)] {
            XCTAssertThrowsError(try JSONDepth.decode([[Int]].self, from: Data(text.utf8)), text) { error in
                guard case DecodingError.dataCorrupted = error else { return XCTFail("\(error)") }
            }
        }
    }

    /// The values are Foundation's, as before; the times are only printed.
    func testOrdinaryTextsAreReadAsBefore() throws {
        let line = Data(#"{"type":"assistant","uuid":"u1","timestamp":"2026-12-25T10:00:00.000Z","message":{"role":"assistant","model":"claude-opus-4-5","content":[{"type":"text","text":"Fixed the [login] flow: {ok}\n\nIt says \"done\" now."},{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"/Users/example/api/a.swift","old_string":"let a = [1, 2]","new_string":"let a = [1, 2, 3]","replace_all":false}}]}}"#.utf8)
        for text in [line, Data(Self.chapters.replacingOccurrences(of: "@", with: #"[1,2.5,null,{"k":true}]"#).utf8),
                     Data(#"[{"name":"api","file":"api.json","agent":{"kind":"claude","launch":["a"]},"pinned":true}]"#.utf8)] {
            let before = try XCTUnwrap(JSONSerialization.jsonObject(with: text) as? NSObject)
            XCTAssertEqual(JSONDepth.object(text) as? NSObject, before)
        }
        func best(_ work: () -> Void) -> Duration { (0..<3).map { _ in ContinuousClock().measure(work) }.min() ?? .zero }
        let with = best { for _ in 0..<10_000 { _ = JSONDepth.object(line, options: [.fragmentsAllowed]) } }
        let without = best { for _ in 0..<10_000 { _ = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) } }
        let whole = best { for _ in 0..<10_000 { _ = TranscriptDecoder.decode(line: line) } }
        print("#3606 10,000 lines of \(line.count) bytes: with the look \(with), without \(without), the whole decode \(whole)")
    }

    /// No file of these folders asks Foundation past the look. What is left has its reason.
    func testNoReaderOfTheseFoldersGoesAround() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        let left = [
            "AgentPaneLayout.swift": 2,      // the app's own store, with a count of its own
            "PhoneSignInSwitch.swift": 1,    // the app's own record
            "ChannelDelivery.swift": 1,      // the app's own defaults
            "CleanupRecord.swift": 1,        // the app's own file
            "XrayTasks.swift": 1, "XrayMemory.swift": 1, "XraySchedules.swift": 1,   // one decoder for many lines, handed to JSONDepth.decode
        ]
        var found: [String: Int] = [:]
        for (folder, least) in [("ProsperDCH", 30), ("ProsperEngine", 3), ("ProsperApp/AgentWindow", 60), ("ProsperApp/AgentIsland", 10),
                                ("ProsperApp/Server", 15), ("ProsperApp/Control", 10), ("ProsperApp/SessionBackend", 1), ("ProsperApp/AgentCleanup", 5)] {
            var seen = 0
            let files = try XCTUnwrap(FileManager.default.enumerator(at: sources.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                seen += 1
                let text = try String(contentsOf: file, encoding: .utf8)
                let n = ["JSONSerialization.jsonObject", "JSONDecoder("].map { text.components(separatedBy: $0).count - 1 }.reduce(0, +)
                if n > 0 { found[file.lastPathComponent, default: 0] += n }
                if file.lastPathComponent.hasPrefix("Xray") {
                    XCTAssertFalse(text.contains(/\bdec\.decode\(/), "\(file.lastPathComponent): the decoder is handed in")
                }
            }
            XCTAssertGreaterThanOrEqual(seen, least, folder)
        }
        XCTAssertEqual(found, left)
        // the phone's snippets: what it sends is looked at, the one left is the app's own file
        let snippets = try String(contentsOf: sources.appendingPathComponent("ProsperSnippets/PhoneSnippetStore.swift"), encoding: .utf8)
        XCTAssertTrue(snippets.contains("JSONDepth.decode(Put.self, from: payload)"))
        XCTAssertEqual(snippets.components(separatedBy: "JSONDecoder(").count - 1, 1)
    }
}

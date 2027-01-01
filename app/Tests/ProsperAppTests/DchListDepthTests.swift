import Foundation
import LuaRuntime
@testable import ProsperApp
import ProsperControl
@testable import ProsperDCH
import ProsperEngineKernel
import ProsperExtensions
import XCTest

/// #3605: a list of dch's session rows nests 64 levels at most, looked at before Foundation goes a call deeper for each:
/// its own 512 levels may not fit a thread of 512 KB. A deeper list is unreadable, as broken JSON is. No dch is run.
final class DchListDepthTests: XCTestCase {
    private static let dir = "/Users/example/dch-depth"
    private static let sid = "0123abcd-0123-4abc-8def-0123456789ab"

    override func tearDown() {
        DchCommand.callStandIn = nil
        super.tearDown()
    }

    private static func lists(_ n: Int) -> String { String(repeating: "[", count: n) + String(repeating: "]", count: n) }
    private static func maps(_ n: Int) -> String { String(repeating: #"{"a":"#, count: n) + "1" + String(repeating: "}", count: n) }

    /// A row every reader takes, `meta` with a key none of them knows.
    private static func row(_ name: String = "api", deep: String) -> String {
        #"{"name":"\#(name)","host":"mini","alias":"","activity_epoch":1700000000,"state":"idle","agents":0,"version":"1.240.0","#
            + #""cwd":"/Users/example/api","cols":120,"rows":40,"clients":1,"claude_session_id":"\#(sid)","#
            + #""transcript_path":"/Users/example/p/\#(sid).jsonl","meta":{"prs":{"open":[],"merged":4},"other":\#(deep)}}"#
    }

    /// A list that nests `n` levels: the list, its row and `meta` are three of them.
    private static func list(_ n: Int, _ nest: (Int) -> String) -> Data { Data("[\(row(deep: nest(n - 3)))]".utf8) }

    private struct Reader: Sendable {
        let name: String
        var text: @Sendable (Int, (Int) -> String) -> Data = { DchListDepthTests.list($0, $1) }
        let reads: @Sendable (Data) -> Bool
    }

    private static let readers: [Reader] = [
        Reader(name: "parseListJSON") { DchCommand.parseListJSON($0).map(\.name) == ["api"] },
        Reader(name: "followRows") { DchListMapping.followRows($0) != nil },
        Reader(name: "transcript mapping") { AgentTranscriptMapping.parse($0)["api"] != nil },
        Reader(name: "pty sizes") { AgentTranscriptMapping.ptySizes($0)["api"] != nil },
        Reader(name: "versions") { DchConfigWriter.masters([$0]) == ["1.240.0"] },
        Reader(name: "other Macs, a list") { AgentRemoteList.parse($0)?.rows.count == 1 },
        Reader(name: "other Macs, with hosts",
               text: { n, nest in Data(#"{"sessions":[\#(row(deep: nest(n - 4)))],"hosts":[{"host":"mini"}]}"#.utf8) }) {
            AgentRemoteList.parse($0)?.rows.count == 1
        },
        // ControlFar.own is the main actor's: a row of its own below
        Reader(name: "a shim's list") { data in
            DchCommand.callStandIn = { _, _, _ in (data, "", 0) }
            return DchShimBackend(path: "/Users/example/shim", handshake: nil).list(dir: dir)?.count == 1
        },
        Reader(name: "a shim's error", text: { n, nest in Data(#"{"error":{"code":"no_session","more":\#(nest(n - 2))}}"#.utf8) }) {
            DchShimBackend.decodeError($0)?.code == "no_session"
        },
    ]

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func add(_ s: String) { lock.withLock { all.append(s) } }
        var got: [String] { lock.withLock { all } }
    }

    func testEachReaderTakesSixtyFourLevelsAndNoMore() {
        for reader in Self.readers {
            for (kind, nest) in [("lists", Self.lists), ("maps", Self.maps)] {
                XCTAssertTrue(reader.reads(reader.text(64, nest)), "\(reader.name), \(kind): 64")
                XCTAssertFalse(reader.reads(reader.text(65, nest)), "\(reader.name), \(kind): 65")
            }
        }
    }

    /// One other Mac's own list, asked by ctl: read on the main thread only.
    @MainActor func testOneOtherMacsListNestsSixtyFourLevelsAndNoMore() {
        for nest in [Self.lists, Self.maps] {
            XCTAssertEqual(ControlFar.own(Self.list(64, nest), "mini")?.count, 1)
            XCTAssertTrue(ControlFar.own(Self.list(65, nest), "mini") == nil)
        }
    }

    /// 65 levels go first: a reader without the look takes those, and the 512, which may not fit, are then never given to it.
    func testADeepListOnASmallThreadIsUnreadable() {
        let taken = Box(), done = expectation(description: "thread")
        let thread = Thread {
            defer { done.fulfill() }
            for reader in Self.readers {
                for nest in [Self.lists, Self.maps] {
                    guard !reader.reads(reader.text(65, nest)) else { taken.add("\(reader.name): 65"); continue }
                    if reader.reads(reader.text(512, nest)) { taken.add("\(reader.name): 512") }
                    if !reader.reads(reader.text(64, nest)) { taken.add("\(reader.name): not 64") }
                }
            }
        }
        thread.stackSize = 512 << 10
        thread.start()
        wait(for: [done], timeout: 120)
        XCTAssertEqual(taken.got, [])
    }

    /// Each caller does for a list that nests too deep what it does for a broken one, and what is shown stays.
    func testATooDeepListIsTakenAsABrokenOne() {
        let old = [AgentSession(key: AgentSessionKey(dir: Self.dir, name: "api"), alias: "QA", activity: 1, state: .idle, agents: 0)]
        for (name, data) in [("deep", Self.list(65, Self.maps)), ("broken", Data("[{".utf8))] {
            // the poll: dch's plain list is asked next; without that one the dir keeps its rows
            let plain = DchListMapping.fetch(dir: Self.dir) { args, _ in args == ["--ls-json"] ? data : Data("api\tQA\t1700000000\n".utf8) }
            XCTAssertEqual(plain?.rows.map(\.name), ["api"], name)
            let kept = AgentIsland.list(dirs: [Self.dir], keeping: old) { args, _ in args == ["--ls-json"] ? data : nil }
            XCTAssertEqual(kept.map(\.key.name), ["api"], name)
            XCTAssertEqual(kept.map(\.alias), ["QA"], name)
            // the watch: no answer, so the poller keeps what it has
            XCTAssertTrue(AgentIsland.followed(data, dir: Self.dir, keeping: old) == nil, name)
            XCTAssertTrue(DchListMapping.followed(data, dir: Self.dir) == nil, name)
            // a shim: no answer, so its dir keeps its rows
            DchCommand.callStandIn = { _, _, _ in (data, "", 0) }
            let shim = DchShimBackend(path: "/Users/example/shim", handshake: nil)
            XCTAssertTrue(shim.list(dir: Self.dir) == nil, name)
            XCTAssertEqual(AgentIsland.listed(dirs: [Self.dir], keeping: old, shim: shim).map(\.alias), ["QA"], name)
            // the versions: not known, never "none"
            XCTAssertTrue(DchConfigWriter.masters([data]) == nil, name)
        }
    }

    func testTheLookCountsAsTheOneForScriptsDoes() {
        XCTAssertEqual(JSONDepth.outside, ScriptJSON.outside, "the extensions read the same rows")
        for text in ["1", "[]", "[[1],{}]", "]]]][[1]]", #"{"a":"[[[[","b":[1]}"#, #"["\"[[[",[{}]]"#, #"["\\",[[]]]"#, "[[", #"["a[["#,
                     Self.lists(64), Self.maps(65)] {
            let data = Data(text.utf8), depth = LuaRuntime.depth(ofJSON: data) ?? -1
            func deeper(than n: Int) -> Bool { data.withUnsafeBytes { JSONDepth.exceeds($0, limit: n) } }
            XCTAssertFalse(deeper(than: depth), text)
            XCTAssertTrue(depth == 0 || deeper(than: depth - 1), text)
            XCTAssertEqual(ControlDepth.exceeds(data, limit: 2), depth > 2, text)
            XCTAssertEqual(ControlDepth.exceeds(Array(text.utf8).lazy.map { $0 }, limit: 2), depth > 2, "bytes that lie nowhere: \(text)")
        }
    }

    func testBracketsInATitleAreNoLevelsAndANulIsNoJSON() {
        let title = #"\""# + String(repeating: "[{", count: 60)
        XCTAssertEqual(DchCommand.parseListJSON(Data(#"[{"name":"api","alias":"\#(title)"}]"#.utf8)).map(\.alias.count), [121])
        XCTAssertTrue(JSONDepth.object(Data()) == nil)
        XCTAssertTrue(JSONDepth.object(Data("[1]\0".utf8)) == nil)
        // Foundation reads these as UTF-16, where the count says too little
        let wide = Data("[[1]]".utf16.flatMap { [UInt8($0 & 0xFF), 0] })
        XCTAssertTrue((try? JSONSerialization.jsonObject(with: wide)) != nil, "Foundation reads it")
        XCTAssertTrue(JSONDepth.object(wide) == nil)
        // a part of a buffer, whose first index is not 0
        XCTAssertEqual(DchCommand.parseListJSON(Data("x[{\"name\":\"api\"}]".utf8).dropFirst()).map(\.name), ["api"])
    }

    /// The values are Foundation's, as before; the times are only printed.
    func testAListOfTwoHundredRowsIsReadAsBefore() throws {
        let data = Data("[\((0..<200).map { Self.row("api-\($0)", deep: #"{"title":"Fix the [login] flow","n":[1,2,{"k":null}]}"#) }.joined(separator: ","))]".utf8)
        let before = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSArray)
        let now = try XCTUnwrap(JSONDepth.object(data) as? NSArray)
        XCTAssertTrue(now.isEqual(before), "the same values")
        let rows = DchCommand.parseListJSON(data)
        XCTAssertEqual(rows.map(\.name), (0..<200).map { "api-\($0)" })
        XCTAssertTrue(rows.allSatisfy { $0.meta != nil && $0.version == "1.240.0" && $0.activityEpoch == 1_700_000_000 })
        XCTAssertEqual(AgentTranscriptMapping.parse(data).count, 200)
        XCTAssertEqual(AgentTranscriptMapping.ptySizes(data).count, 200)

        func best(_ work: () -> Void) -> Duration { (0..<20).map { _ in ContinuousClock().measure(work) }.min() ?? .zero }
        let look = best { _ = data.withUnsafeBytes { JSONDepth.exceeds($0, limit: JSONDepth.outside) } }
        let inC = best { _ = LuaRuntime.depth(ofJSON: data) }
        let decode = best { _ = try? JSONSerialization.jsonObject(with: data) }
        let whole = best { _ = DchCommand.parseListJSON(data) }
        print("#3605 200 rows, \(data.count) bytes: look \(look), the C count \(inC), Foundation \(decode), parseListJSON \(whole)")
    }

    /// The files that read dch's rows ask Foundation nowhere past the look (#3606: a shim's handshake and a far recap neither).
    func testNoReaderOfRowsGoesAround() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        for (file, left) in [("ProsperDCH/DchCommand", 0), ("ProsperDCH/DchListMapping", 0), ("ProsperDCH/DchListRow", 0),
                             ("ProsperDCH/DchBackends", 0), ("ProsperDCH/TranscriptReader", 0), ("ProsperDCH/AgentIslandPoller", 0),
                             ("ProsperDCH/SessionReads/AgentTranscriptMapping", 0), ("ProsperApp/AgentIsland/AgentIslandModel", 0),
                             ("ProsperApp/AgentIsland/DchConfigWriter", 0), ("ProsperApp/AgentWindow/AgentRemoteList", 0),
                             ("ProsperApp/Control/ControlFar", 0)] {
            let text = try String(contentsOf: sources.appendingPathComponent("\(file).swift"), encoding: .utf8)
            let reads = ["JSONSerialization.jsonObject", "JSONDecoder("].map { text.components(separatedBy: $0).count - 1 }.reduce(0, +)
            XCTAssertEqual(reads, left, file)
        }
    }
}

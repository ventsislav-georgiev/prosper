import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
import ProsperTerminal

/// #3292: ⌘-click on a file in the terminal of another Mac's session. Fakes only: every read is held back and answered by
/// the row, no dch, no host, no window on screen; the viewer is a recorder.
@MainActor
final class AgentTerminalFarFileTests: XCTestCase {
    /// The other Mac: what was run, and each read held until `answer`.
    @MainActor final class Mac {
        final class Runs: @unchecked Sendable {
            private let lock = NSLock()
            private var _args: [[String]] = [], _max: Set<Int> = [], _limits: [TimeInterval] = [], _reply: (Int32, Data) = (0, Data())
            var args: [[String]] { lock.withLock { _args } }
            var max: Set<Int> { lock.withLock { _max } }
            /// #3340: each call's time.
            var limits: [TimeInterval] { lock.withLock { _limits } }
            func reply(_ s: Int32, _ d: Data) { lock.withLock { _reply = (s, d) } }
            func run(_ a: [String], _ t: TimeInterval, _ m: Int) -> (status: Int32, out: Data) {
                lock.withLock { _args.append(a); _limits.append(t); _max.insert(m); return _reply }
            }
        }
        final class Wait { let seconds: TimeInterval, go: @MainActor () -> Void; var off = false; init(_ s: TimeInterval, _ g: @escaping @MainActor () -> Void) { (seconds, go) = (s, g) } }
        let macs = XrayFarMacs(), runs = Runs()
        var held: [@Sendable () -> @MainActor @Sendable () -> Void] = [], waits: [Wait] = []
        var paths: [String] { runs.args.map { $0.dropLast().last ?? "" } }

        init() {
            let runs = runs
            macs.run = { _, _, args, limit, max in runs.run(args, limit, max) }
            macs.offMain = { [unowned self] in held.append($0) }
            macs.after = { [unowned self] s, go in
                let w = Wait(s, go)
                waits.append(w)
                return XrayFarWait { w.off = true }
            }
        }
        func answer(_ status: Int32 = 0, _ out: String = "", file: StaticString = #filePath, line: UInt = #line) {
            guard !held.isEmpty else { return XCTFail("no call is out", file: file, line: line) }
            runs.reply(status, Data(out.utf8))
            held.removeFirst()()()
        }
        /// The waits that were not stopped end.
        func pass() {
            let due = waits.filter { !$0.off }
            waits = []
            due.forEach { $0.go() }
        }
        static func file(_ path: String, _ text: String, cut: Bool = false) -> String {
            let o: [String: Any] = ["schema": 1, "ok": true, "path": path, "size": text.utf8.count, "mtime": 1, "cut": cut, "text": text]
            return String(decoding: (try? JSONSerialization.data(withJSONObject: o)) ?? Data(), as: UTF8.self)
        }
        static func no(_ code: String) -> String { #"{"schema":1,"ok":false,"code":"\#(code)"}"# }
        static func files(_ host: String = "studio.local") -> AgentFarFiles {
            AgentFarFiles(host: host, mac: "studio") { .success(.init(dch: "/opt/example/bin/dch", host: host, name: "api")) }
        }
    }

    private static let far = AgentSessionKey(dir: "@studio.local", name: "api")

    override func setUp() async throws {
        let saved = XrayFarMacs.shared
        addTeardownBlock { @MainActor in XrayFarMacs.shared = saved }
    }

    private final class Shown { var files: [TextViewerFar] = [] }
    private func rig(refs: [String] = []) -> (AgentTerminalTests.Rig, Mac, Shown) {
        let r = AgentTerminalTests.Rig(), mac = Mac(), shown = Shown()
        XrayFarMacs.shared = mac.macs
        r.c.macName = { _ in "studio" }
        r.c.farFileCall = { .success(.init(dch: "/opt/example/bin/dch", host: "studio.local", name: $0.name)) }
        r.c.showFarFile = { shown.files.append($0) }
        r.c.homeDirectory = { XCTFail("this Mac's home is no far file's"); return "/Users/example" }
        r.c.cwd = { _ in XCTFail("a folder of this Mac"); return nil }
        r.c.xrayRefs = { _ in
            XrayRefs.parse(["schema": 1, "refs": refs.enumerated().map { i, p in
                ["key": "file:" + p, "shape": "file", "text": "x", "count": 1, "last_offset": 100 - i] as [String: Any]
            }])
        }
        r.c.attach(Self.far)
        return (r, mac, shown)
    }

    func testALinkIsAskedForAsItIsWritten() {
        let (r, mac, _) = rig()
        for link in ["/Users/other/api/a.md", "~/notes.md", "docs/a.md", "-rf.md", "docs/a.md:12:3", "file:///Users/other/my%20notes.md"] {
            r.c.open(link)
            mac.answer(1, Mac.no("not_text"))
        }
        XCTAssertEqual(mac.runs.args.first, ["--host", "studio.local", "--read-file", "api", "/Users/other/api/a.md", "--json"])
        XCTAssertEqual(mac.paths, ["/Users/other/api/a.md", "~/notes.md", "docs/a.md", "./-rf.md", "docs/a.md", "/Users/other/my notes.md"])
        XCTAssertEqual(mac.runs.max, [AgentFarFile.maxBytes])
        XCTAssertTrue(r.shown.isEmpty && r.opened.isEmpty)
    }

    func testWhatNoFileCanBeCalledIsNotAsked() {
        let (r, mac, _) = rig()
        for link in ["", "a\u{1}b.md", "a\u{202E}b.md", String(repeating: "x", count: 4097)] {
            r.c.open(link)
            XCTAssertTrue(r.c.notice?.hasPrefix("Not found on studio: ") == true, r.c.notice ?? "no line")
        }
        XCTAssertTrue(mac.held.isEmpty && mac.runs.args.isEmpty)
        XCTAssertEqual(AgentTerminalFileLink.farPath(String(repeating: "x", count: 4096))?.utf8.count, 4096)
        XCTAssertTrue(AgentTerminalFileLink.farPath("-" + String(repeating: "x", count: 4094)) == nil, "the added ./ counts")
    }

    func testEachFailureHasItsLine() {
        let (r, mac, shown) = rig()
        for (status, out, line) in [
            (1, Mac.no("not_found"), "Not found on studio: a.md"),
            (1, Mac.no("not_regular"), "A folder on studio, or not a plain file: a.md"),
            (1, Mac.no("not_text"), "Not a text file on studio: a.md"),
            (1, Mac.no("secret_name"), "Not opened from studio: a file named like a.md often holds secrets"),
            (1, Mac.no("no_permission"), "No permission on studio to read a.md"), (1, Mac.no("no_session"), "studio no longer has this session"),
            (1, Mac.no("later"), "a.md on studio cannot be read"), (0, "not json", "a.md on studio cannot be read"),
            (1, Mac.file("/a.md", "x"), "a.md on studio cannot be read"), (0, Mac.file("a.md", "x"), "a.md on studio cannot be read"),
            (0, Mac.file("//a.md", "x"), "a.md on studio cannot be read"), (0, Mac.file("/a\n.md", "x"), "a.md on studio cannot be read"),
            (DchCommand.overCap, "", "a.md on studio cannot be read"),
            (6, "", "Update Prosper or dch on studio to open its files here"),
            (4, "", "studio does not answer"), (7, "", "studio does not answer"), (-1, "", "studio does not answer"),
        ] as [(Int32, String, String)] {
            r.c.open("a.md")
            mac.answer(status, out)
            XCTAssertEqual(r.c.notice, line)
        }
        XCTAssertTrue(shown.files.isEmpty)
        r.c.farFileCall = { _ in .failure(.init(words: "that Mac does not answer")) }
        r.c.open("a.md")
        XCTAssertEqual(r.c.notice, "a.md on studio not opened: that Mac does not answer")
        XCTAssertTrue(mac.held.isEmpty)
    }

    func testAFileIsShownAndACutOneSaysSo() throws {
        let (r, mac, shown) = rig()
        r.c.open("a.md")
        mac.answer(0, Mac.file("/Users/other/api/a.md", "# There\n"))
        r.c.open("b.log")
        mac.answer(0, Mac.file("/Users/other/api/b.log", "start\n", cut: true))
        XCTAssertEqual(shown.files.map(\.path), ["/Users/other/api/a.md", "/Users/other/api/b.log"])
        XCTAssertEqual(shown.files.map(\.text), ["# There\n", "start\n"])
        XCTAssertEqual(shown.files.map(\.reason), ["On studio: read-only here", "Over 1 MiB: only its start is read, read-only"])
        XCTAssertTrue(r.c.notice == nil)
    }

    func testTheLargestAnswerFitsAndOneByteMoreIsRefused() {
        var out = Data(#"{"schema":1,"ok":true,"path":"/a.log","size":1048576,"mtime":1,"cut":false,"text":""#.utf8)
        for _ in 0..<(1 << 20) { out.append(contentsOf: [0x5c, 0x75, 0x30, 0x30, 0x30, 0x31]) }   // \u0001
        out.append(contentsOf: Array(#""}"#.utf8))
        XCTAssertLessThanOrEqual(out.count, AgentFarFile.maxBytes)
        if out.count < AgentFarFile.maxBytes { out.append(Data(repeating: 0x20, count: AgentFarFile.maxBytes - out.count)) }
        guard case .file(_, let text, false) = AgentFarFile.answer(0, out) else { return XCTFail("refused") }
        XCTAssertEqual(text.utf8.count, 1 << 20)
        out.append(0x20)
        XCTAssertTrue(AgentFarFile.answer(0, out) == .problem(.unreadable))
    }

    func testTheNewestClickWins() {
        let (r, mac, shown) = rig()
        r.c.open("old.md")
        r.c.open("new.md")
        mac.answer(0, Mac.file("/Users/other/old.md", "old"))
        XCTAssertTrue(shown.files.isEmpty)
        mac.answer(0, Mac.file("/Users/other/new.md", "new"))
        XCTAssertEqual(shown.files.map(\.text), ["new"])
    }

    func testAnAnswerAfterTheSessionChangedOpensNothing() {
        let leave: [(AgentTerminalController) -> Void] = [
            { $0.attach(AgentSessionKey(dir: "@studio.local", name: "web")) }, { $0.attach(nil) }, { $0.detach() },
            { $0.attach(AgentSessionKey(dir: "@studio.local", name: "web")); $0.attach(Self.far) },
        ]
        for go in leave {
            for out in [Mac.file("/Users/other/a.md", "x"), Mac.no("not_text")] {
                let (r, mac, shown) = rig()
                r.c.open("a.md")
                mac.pass()
                XCTAssertEqual(r.c.notice, "Reading a.md on studio…")
                go(r.c)
                mac.answer(0, out)
                XCTAssertTrue(shown.files.isEmpty)
                XCTAssertTrue(r.c.notice == nil, r.c.notice ?? "")
            }
        }
    }

    func testATerminalThatWentAwayOpensNothing() {
        let mac = Mac(), shown = Shown()
        XrayFarMacs.shared = mac.macs
        var c: AgentTerminalController? = AgentTerminalController()
        weak var gone = c
        c?.request = { AgentTerminalSpawn.local($0, cols: $1, rows: $2, dch: "/opt/example/bin/dch", env: [:]) }
        c?.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        c?.makeScreen = { AgentTerminalTests.FakeScreen($0) }
        c?.farFileCall = { .success(.init(dch: "/opt/example/bin/dch", host: "studio.local", name: $0.name)) }
        c?.showFarFile = { shown.files.append($0) }
        c?.attach(Self.far)
        c?.open("a.md")
        c = nil
        XCTAssertTrue(gone == nil)
        mac.answer(0, Mac.file("/Users/other/a.md", "x"))
        XCTAssertTrue(shown.files.isEmpty)
    }

    func testItSaysThatItReadsOnlyAfterAWhile() {
        let (r, mac, shown) = rig()
        r.c.open("docs/a.md")
        XCTAssertEqual(mac.waits.map(\.seconds), [0.4])
        XCTAssertTrue(r.c.notice == nil)
        mac.pass()
        XCTAssertEqual(r.c.notice, "Reading a.md on studio…")
        mac.answer(0, Mac.file("/Users/other/docs/a.md", "x"))
        XCTAssertTrue(r.c.notice == nil, "its line goes with the answer")
        r.c.open("docs/a.md")
        mac.answer(0, Mac.file("/Users/other/docs/a.md", "x"))
        mac.pass()
        XCTAssertTrue(r.c.notice == nil, "answered in time: never said")
        XCTAssertEqual(shown.files.count, 2)
    }

    func testARelativeMissTriesTwoOfTheSessionsOwnRefs() {
        let refs = ["/Users/other/x/docs/a.md", "/Users/other/xdocs/a.md", "/Users/other/y/docs/a.md", "/Users/other/z/docs/a.md"]
        let (r, mac, shown) = rig(refs: refs)
        r.c.open("docs/a.md")
        for _ in 0..<3 { mac.answer(1, Mac.no("not_found")) }
        XCTAssertEqual(mac.paths, ["docs/a.md", refs[0], refs[2]])
        XCTAssertTrue(mac.held.isEmpty, "two at most")
        XCTAssertEqual(r.c.notice, "Not found on studio: docs/a.md")
        r.c.open("docs/a.md")
        mac.answer(1, Mac.no("not_found"))
        mac.answer(0, Mac.file(refs[0], "found"))
        XCTAssertEqual(shown.files.map(\.text), ["found"])
        let before = mac.runs.args.count
        for link in ["/docs/a.md", "~/docs/a.md", "../docs/a.md"] {
            r.c.open(link)
            mac.answer(1, Mac.no("not_found"))
        }
        r.c.open("docs/a.md")
        mac.answer(1, Mac.no("no_permission"))
        XCTAssertEqual(mac.runs.args.count, before + 4, "a rooted path, one with .., and another answer try none")
    }

    /// The same absolute path exists here with other contents: only that Mac's text is shown.
    func testAFileOfThisMacWithTheSameNameIsNeverRead() throws {
        let here = tempDir().appendingPathComponent("a.md")
        try Data("of this Mac".utf8).write(to: here)
        let (r, mac, shown) = rig()
        r.c.showFile = { _ in XCTFail("a local file opened") }
        r.c.fileCheck = { _ in XCTFail("a look at this Mac's disk") }
        r.c.open(here.path)
        mac.answer(0, Mac.file(here.path, "of that Mac"))
        let far = try XCTUnwrap(shown.files.first)
        XCTAssertFalse(far.url.isFileURL)
        let m = TextViewerModel(far: far, actions: .live)
        let end = Date().addingTimeInterval(5)
        while m.state == nil, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(m.document?.text, "of that Mac")
        XCTAssertEqual(m.output?.text.string.contains("of that Mac"), true)
    }

    /// #3340: a folder there says so; the folder of the same path here is not looked at, and Finder shows nothing.
    func testAFolderThereIsNeverTheFolderHere() throws {
        let here = tempDir()
        let (r, mac, shown) = rig()
        r.c.fileCheck = { _ in XCTFail("a look at this Mac's disk") }
        r.c.open(here.path + "/")
        mac.answer(1, Mac.no("not_regular"))
        XCTAssertEqual(r.c.notice?.hasPrefix("A folder on studio, or not a plain file: "), true, r.c.notice ?? "no line")
        XCTAssertTrue(r.inFinder.isEmpty && r.shown.isEmpty && r.opened.isEmpty && shown.files.isEmpty)
    }

    /// #3340: 30 s for a file's text, whichever path is tried; every other read of that Mac keeps its 10.
    func testOnlyAFilesReadHasTheLongerLimit() {
        let (r, mac, _) = rig(refs: ["/Users/other/x/docs/a.md"])
        r.c.open("docs/a.md")
        mac.answer(1, Mac.no("not_found"))
        mac.answer(1, Mac.no("not_found"))
        for verb in [["--tail", "api", "--json"], ["--ls-json"]] {
            _ = mac.macs.ask("studio.local", dch: "/opt/example/bin/dch", verb, max: 100) { _, _ in {} }
            mac.answer()
        }
        XCTAssertEqual(mac.runs.limits, [30, 30, DchCommand.remoteTimeout, DchCommand.remoteTimeout])
        XCTAssertLessThan(DchCommand.remoteTimeout, 30)
    }

    /// #3340: another read of 30 s first, then the path and both refs.
    func testItsLineStaysAsLongAsTheReadsMayTake() {
        let (r, mac, _) = rig()
        r.c.open("a.md")
        mac.pass()
        r.clock.advance(119)
        XCTAssertEqual(r.c.notice, "Reading a.md on studio…")
        r.c.open("b.md")
        XCTAssertTrue(r.c.notice == nil, "a new click ends it")
    }

    /// #3340: the file carries how its Mac's entry is asked for, read anew at each click in its window.
    func testAFileKnowsItsMacsEntry() throws {
        let (r, mac, shown) = rig()
        var addr = "100.64.0.7", hidden = false
        r.c.remoteHidden = { hidden }
        r.c.remoteEntry = { AgentRemoteList.Host(host: $0, stale: false, groups: nil, addr: addr) }
        r.c.open("a.md")
        mac.answer(0, Mac.file("/Users/other/a.md", "x"))
        let files = try XCTUnwrap(shown.files.first?.files)
        XCTAssertEqual(files.entry(files.host)?.addr, "100.64.0.7")
        addr = "100.64.0.8"
        XCTAssertEqual(files.entry(files.host)?.addr, "100.64.0.8")
        XCTAssertFalse(files.isHidden())
        hidden = true
        XCTAssertTrue(files.isHidden(), "#3346: asked at each click too")
    }

    /// Through the window model: the session listed now, by the dch that can.
    func testTheWindowAsksForItsListedSession() {
        let base = AgentWindowRemoteRowsTests(), mac = Mac()
        XrayFarMacs.shared = mac.macs
        let lister = AgentWindowRemoteRowsTests.Lister(
            #"[{"name":"api","alias":"","host":"studio.local","state":"idle","stale":false,"activity":5,"cwd":"/Users/other/api"}]"#)
        let (m, store, _) = base.model(lister, sessions: [base.session("api")])
        defer { m.close() }
        m.terminal.showFarFile = { _ in }
        m.terminal.attach(Self.far)
        store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 308, 0])
        m.terminal.open("a.md")
        XCTAssertTrue(mac.held.isEmpty, "a dch here without --read-file")
        store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 309, 0])
        m.terminal.open("a.md")
        mac.answer(1, Mac.no("not_found"))
        XCTAssertEqual(mac.runs.args, [["--host", "studio.local", "--read-file", "api", "a.md", "--json"]])
    }
}

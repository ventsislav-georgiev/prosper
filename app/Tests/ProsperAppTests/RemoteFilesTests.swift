import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperTerminal

/// #3309: files dropped or pasted into a session of another Mac. Fakes only: private pasteboards, a fake drag, files in the
/// row's own folder, a script in place of dch; no dch, no host.
@MainActor
final class RemoteFilesTests: XCTestCase {
    typealias T = AgentTerminalTests
    typealias Rows = RemoteImagePasteTests.Rows
    typealias Drag = AgentWindowD1Tests.PaneDropRoutingDrag
    private static let remote = RemoteImagePasteTests.remote
    private static let there = "/tmp/dch-files-501/0123456789abcdef0123456789abcdef"

    private func rows(_ key: AgentSessionKey = RemoteImagePasteTests.remote, _ body: (Rows) throws -> Void) rethrows {
        let r = Rows(key)
        defer { r.tearDown() }
        XCTAssertNotNil(r.rig.child, "the client runs")
        try body(r)
    }

    private func hop() {
        let hopped = expectation(description: "main hop")
        DispatchQueue.main.async { hopped.fulfill() }
        wait(for: [hopped], timeout: 10)
    }
    private func at(_ r: Rows, _ n: Int) { r.files.last?.at(n); hop() }
    private func end(_ r: Rows, _ e: RemoteFiles.End) { r.files.last?.done(e); hop() }

    private static func urls(_ names: String...) -> [URL] { names.map { URL(fileURLWithPath: "/Users/example/" + $0) } }
    private func drop(_ r: Rows, _ files: [URL]) {
        r.pb.clearContents()
        r.pb.writeObjects(files.map { $0 as NSURL })
        XCTAssertTrue(r.host.performDragOperation(Drag(r.pb, at: .zero)))
    }

    // MARK: A script in place of dch

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: RemoteFiles.End?, numbers: [Int] = []
        func set(_ e: RemoteFiles.End) { lock.withLock { value = e } }
        func add(_ n: Int) { lock.withLock { numbers.append(n) } }
        var end: RemoteFiles.End? { lock.withLock { value } }
        var at: [Int] { lock.withLock { numbers } }
    }

    /// Keeps each file as in-1, in-2, ... and its name as a line of `names`, then `body` (with $n), then the answer.
    private func script(_ dir: URL, _ body: String = "") throws -> String {
        let f = dir.appendingPathComponent("dch-stand-in")
        try """
        #!/bin/sh
        echo "$3" >> '\(dir.path)/names'
        n=$(wc -l < '\(dir.path)/names' | tr -d ' ')
        \(body)
        cat > '\(dir.path)/in-'$n
        size=$(wc -c < '\(dir.path)/in-'$n | tr -d ' ')
        printf '{"schema":1,"ok":true,"path":"/there/%s/%s","size":%s}\\n' "$n" "$3" "$size"
        """.write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        return f.path
    }
    private func names(_ dir: URL) -> [String] {
        (try? String(contentsOf: dir.appendingPathComponent("names"), encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }

    /// The whole run off this thread, under a ceiling.
    private func run(_ files: [URL], _ dch: String, version: [Int]? = [1, 310, 0], stop: RemoteFiles.Stop = .init(),
                     meanwhile: () -> Void = {}) -> (end: RemoteFiles.End?, at: [Int]) {
        let done = expectation(description: "the run returned"), box = Box()
        let job = RemoteFiles.Job(host: "studio", files: files, stop: stop, version: { _ in version })
        DispatchQueue.global().async {
            box.set(RemoteFiles.run(job, dch: dch) { box.add($0) })
            done.fulfill()
        }
        meanwhile()
        if XCTWaiter().wait(for: [done], timeout: 30) != .completed { stop.stop(); XCTFail("the run did not return") }
        return (box.end, box.at)
    }

    private func file(_ dir: URL, _ name: String, _ text: String = "hello") throws -> URL {
        let f = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: f)
        return f
    }
    /// `bytes` long, with nothing on disk.
    private func sparse(_ dir: URL, _ name: String, _ bytes: Int) throws -> URL {
        let f = try file(dir, name, "")
        XCTAssertEqual(truncate(f.path, off_t(bytes)), 0)
        return f
    }

    // MARK: What is taken

    func testOneFileIsSentAndItsPathThereIsTypedOnce() {
        rows { r in
            r.pb.writeObjects([Self.urls("notes.txt")[0] as NSURL])
            r.host.paste(nil)
            XCTAssertEqual(r.files.map(\.job.files), [Self.urls("notes.txt")])
            XCTAssertEqual(r.files.map(\.job.host), ["studio"])
            XCTAssertEqual(r.typed, [], "nothing before the answer")
            end(r, .arrived(["\(Self.there)/my notes.txt"]))
            XCTAssertEqual(r.typed, ["\(Self.there)/my\\ notes.txt"])
            end(r, .arrived(["\(Self.there)/my notes.txt"]))   // a late second answer
            XCTAssertEqual(r.typed.count, 1)
            XCTAssertEqual(r.bytes(), [], "no ^V and no Return")
            XCTAssertEqual(r.spoken, [], "a fast one says nothing")
        }
    }

    func testFiveFilesKeepTheirOrderAndAreOnePaste() {
        rows { r in
            let five = Self.urls("e.txt", "a.png", "d.pdf", "b.png", "c")
            drop(r, five)
            XCTAssertEqual(r.files.map(\.job.files), [five], "images among them go as files")
            XCTAssertEqual(r.jobs.count, 0)
            end(r, .arrived(["/t/1/e.txt", "/t/2/a.png", "/t/3/d.pdf", "/t/4/b.png", "/t/5/c"]))
            XCTAssertEqual(r.typed, ["/t/1/e.txt /t/2/a.png /t/3/d.pdf /t/4/b.png /t/5/c"])
        }
    }

    func testAPromisedFileIsSaidToBeSavedFirst() {
        for alone in [true, false] {
            rows { r in
                let i = NSPasteboardItem()
                i.setString("public.plain-text", forType: .init("com.apple.pasteboard.promised-file-content-type"))
                r.pb.writeObjects(alone ? [i] : [Self.urls("a.txt")[0] as NSURL, i])
                XCTAssertTrue(r.pb.availableType(from: r.host.registeredDraggedTypes) != nil, "AppKit asks the view")
                XCTAssertEqual(r.host.draggingEntered(Drag(r.pb, at: .zero)), .copy)
                XCTAssertEqual(r.host.draggingUpdated(Drag(r.pb, at: .zero)), .copy)
                XCTAssertFalse(r.host.performDragOperation(Drag(r.pb, at: .zero)))
                XCTAssertEqual(r.files.count, 0)
                XCTAssertEqual(r.rig.c.imageLine, RemoteFiles.promise)
            }
        }
        rows(T.key) { r in
            let i = NSPasteboardItem()
            i.setString("public.plain-text", forType: .init("com.apple.pasteboard.promised-file-content-type"))
            r.pb.writeObjects([i])
            XCTAssertEqual(r.host.draggingEntered(Drag(r.pb, at: .zero)), [], "a local session: as before")
        }
    }

    /// A web page can make a link to any path of this Mac: its bytes must not go, also not beside a real file or a text.
    func testALinkToAFileSendsNothing() throws {
        let real = try file(tempDir(), "notes.txt")
        func item(_ values: [(NSPasteboard.PasteboardType, String)]) -> NSPasteboardItem {
            let i = NSPasteboardItem()
            for (t, s) in values { i.setString(s, forType: t) }
            return i
        }
        let link = real.absoluteString
        let forms: [(String, [[(NSPasteboard.PasteboardType, String)]])] = [
            ("a link", [[(.URL, link)]]), ("with its text", [[(.URL, link), (.string, "notes")]]),
            ("beside a file", [[(.fileURL, link)], [(.URL, link)]]), ("before a file", [[(.URL, link)], [(.fileURL, link)]]),
            ("beside a text", [[(.string, "hello")], [(.URL, link)]])]
        for (what, items) in forms {
            for drops in [true, false] {
                rows { r in
                    r.pb.writeObjects(items.map(item))
                    if drops { XCTAssertFalse(r.host.performDragOperation(Drag(r.pb, at: .zero)), what) } else { r.host.paste(nil) }
                    XCTAssertEqual([r.files.count, r.jobs.count, r.pasted], [0, 0, 0], what)
                    XCTAssertEqual(r.typed, [], what)
                    XCTAssertEqual(r.bytes(), [], what)
                    XCTAssertEqual(r.rig.c.imageLine, RemoteFiles.link, what)
                }
            }
        }
        rows { r in
            r.pb.writeObjects([item([(.fileURL, link)])])
            r.host.paste(nil)
            XCTAssertEqual(r.files.map(\.job.files), [[real]], "the file itself goes")
        }
    }

    /// Two pictures without files: libghostty would save them on this Mac and type where.
    func testPicturesWithoutFilesTypeNoPathOfThisMac() throws {
        let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.representation(using: .png, properties: [:])
        let data = try XCTUnwrap(png)
        rows { r in
            r.pb.writeObjects((0..<2).map { _ in let i = NSPasteboardItem(); i.setData(data, forType: .png); return i })
            XCTAssertFalse(r.host.performDragOperation(Drag(r.pb, at: .zero)))
            XCTAssertTrue(r.host.acceptsFileDrops, "only for that drop")
        }
    }

    // MARK: The name and the typed text

    func testTheNameIsOneDchTakes() {
        let names = [("notes.txt", "notes.txt"), ("my notes.txt", "my notes.txt"), ("it's \"q\".txt", "it's \"q\".txt"), ("$(x)", "$(x)"),
                     ("a\nb.txt", "a b.txt"), ("a\u{202f}b.png", "a b.png"), ("a\u{200f}b\u{202e}.txt", "ab.txt"), ("a\u{1b}[31m", "a[31m"),
                     ("-rf", "_rf"), ("--x", "_-x"), ("\u{200f}-x", "_x"), ("\u{200f}", "file"), ("\n", "file"), ("..\u{200f}", "file"),
                     ("🙂.txt", "🙂.txt"), ("é.txt", "é.txt"), (".env", ".env")]
        for (raw, want) in names { XCTAssertEqual(RemoteFiles.name(raw), want) }
        let long = [String(repeating: "a", count: 300) + ".txt", String(repeating: "é", count: 200) + ".txt", String(repeating: "🙂", count: 100) + ".txt",
                    String(repeating: "a", count: 300), "a." + String(repeating: "b", count: 300), "." + String(repeating: "b", count: 300)]
        for raw in long {
            let n = RemoteFiles.name(raw)
            XCTAssertTrue(DchPutFile.takes(n) && DchPutFile.takes(n.decomposedStringWithCanonicalMapping), "\(n.utf8.count) bytes")
            XCTAssertGreaterThan(n.utf8.count, 160, "not cut more than needed")
            XCTAssertEqual(n.hasSuffix(".txt"), raw.hasSuffix(".txt"), "the extension stays")
            XCTAssertTrue(raw.hasPrefix(String(n.dropLast(4))), "cut at a whole character")
        }
        for (raw, _) in names { XCTAssertTrue(DchPutFile.takes(RemoteFiles.name(raw))) }
    }

    /// Through a real surface: a local drop of the same path, then the paths as the sender types them.
    func testTheTypedBytesAreALocalDrops() {
        let t = T(), v = t.startedView()
        defer { v.tearDown() }
        let pb = NSPasteboard(name: .init("eu.illegible.prosper.xctest.files.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let names = ["my notes.txt", "it's \"q\" (1).txt", "$(x)`y`!#&;|*?.txt", "a\nb\\c.txt", "a\u{200f}b.txt", "-rf", "🙂 é.txt", "[a]{b}<c>~=%.txt",
                     String(repeating: "a", count: 300) + ".txt"]
        let paths = names.map { "\(Self.there)/\(RemoteFiles.name($0))" }
        for bracketed in [false, true] {
            if bracketed { v.output("\u{1b}[?2004h", t) }
            for some in paths.map({ [$0] }) + [paths] {
                _ = v.take(t)
                pb.clearContents()
                pb.writeObjects(some.map { URL(fileURLWithPath: $0) as NSURL })
                XCTAssertTrue(v.host.performDragOperation(Drag(pb, at: .zero)))
                let local = v.take(t, until: { !$0.isEmpty })
                XCTAssertTrue(v.rig.c.images.paste(RemoteFiles.typed(some)))
                // By characters: Foundation spells the "é" of a local path with one byte more.
                let length = String(decoding: local, as: UTF8.self).count
                let sent = v.take(t, until: { String(decoding: $0, as: UTF8.self).count >= length })
                XCTAssertEqual(String(decoding: sent, as: UTF8.self), String(decoding: local, as: UTF8.self))
                XCTAssertFalse(sent.contains(0x0d) || sent.contains(0x0a), "never a Return")
            }
        }
        XCTAssertFalse(v.host.pastePaths("x", on: nil), "a surface that draws another screen")
    }

    // MARK: Checked before anything is sent

    func testABadFileAmongGoodOnesIsNamedAndNoDchStarts() throws {
        let dir = tempDir(), good = try file(dir, "good.txt"), dch = try script(dir)
        let folder = dir.appendingPathComponent("Example.app"), fifo = dir.appendingPathComponent("pipe"), locked = try file(dir, "locked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertEqual(chmod(locked.path, 0), 0)
        let toFolder = dir.appendingPathComponent("to-folder"), toPipe = dir.appendingPathComponent("to-pipe"), dangling = dir.appendingPathComponent("dangling")
        for (link, to) in [(toFolder, folder), (toPipe, fifo), (dangling, dir.appendingPathComponent("nowhere"))] {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: to)
        }
        let bad: [(URL, RemoteFiles.Bad)] = [
            (toFolder, .folder("to-folder")), (toPipe, .noFile("to-pipe")), (dangling, .missing("dangling")),
            (folder, .folder("Example.app")), (fifo, .noFile("pipe")), (URL(fileURLWithPath: "/dev/null"), .noFile("null")),
            (locked, .unreadable("locked")), (dir.appendingPathComponent("gone"), .missing("gone")), (try file(dir, "none", ""), .empty("none")),
            (try sparse(dir, "big", (32 << 20) + 1), .tooLarge("big"))]
        for (url, why) in bad {
            for files in [[url], [good, url, folder]] {
                let r = run(files, dch)
                XCTAssertEqual(r.end, .bad(why))
                XCTAssertEqual(r.at, [])
            }
        }
        XCTAssertEqual(run(Array(repeating: good, count: 21), dch).end, .bad(.tooMany(21)))
        XCTAssertEqual(run([folder], dch, version: [1, 309, 0]).end, .needsDch, "the version is asked first")
        XCTAssertEqual(names(dir), [], "no dch started")
        XCTAssertEqual(run(Array(repeating: good, count: 20), dch).end, .arrived((1...20).map { "/there/\($0)/good.txt" }))
    }

    func testExactly32MiBAndALinkUnderItsOwnName() throws {
        let dir = tempDir(), dch = try script(dir), target = try file(dir, "target.txt", "the target")
        let link = dir.appendingPathComponent("-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let r = run([try sparse(dir, "big", 32 << 20), link], dch)
        XCTAssertEqual(r.end, .arrived(["/there/1/big", "/there/2/_link.txt"]))
        XCTAssertEqual(r.at, [1, 2])
        XCTAssertEqual(names(dir), ["big", "_link.txt"])
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("in-2"), encoding: .utf8), "the target")
    }

    /// The name goes as one argument, through no shell, and nothing else of this Mac's path does.
    func testTheNameIsOneArgumentAndNoPathOfThisMacGoes() throws {
        let dir = tempDir(), name = "it's $(touch owned);& `x` *.txt"
        let dch = try script(dir, "printf '%s\\n' \"$@\" > '\(dir.path)/args'")
        XCTAssertEqual(run([try file(dir, name)], dch).end, .arrived(["/there/1/\(name)"]))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8), "--put-file\nstudio\n\(name)\n--json\n")
    }

    /// Two files of one name: each has a dch of its own, its own bytes and its own path (dch makes a new folder for each,
    /// so nothing there is written over).
    func testTwoFilesOfOneNameKeepTheirOwnPlaces() throws {
        let dir = tempDir(), sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        let r = run([try file(dir, "a.txt", "one"), try file(sub, "a.txt", "two")], try script(dir))
        XCTAssertEqual(r.end, .arrived(["/there/1/a.txt", "/there/2/a.txt"]))
        XCTAssertEqual(try ["in-1", "in-2"].map { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }, ["one", "two"])
    }

    // MARK: Ends

    func testTheSecondOfThreeFailsAndNothingIsTyped() throws {
        let dir = tempDir(), three = try ["a", "b", "c"].map { try file(dir, $0) }
        let r = run(three, try script(dir, "if [ $n = 2 ]; then echo '{\"schema\":1,\"ok\":false,\"code\":\"full\"}'; exit 1; fi"))
        XCTAssertEqual(r.end, .failed("b", .full, before: ["/there/1/a"]))
        XCTAssertEqual(names(dir), ["a", "b"], "the third is not tried")
        rows { w in
            drop(w, three)
            end(w, .failed("b", .full, before: ["/there/1/a"]))
            XCTAssertEqual(w.typed, [])
            XCTAssertEqual(w.rig.c.imageLine, "studio has no room for “b”: it holds 256 MB of sent files, or its disk is full."
                + " The one before it is there, in /there/1. Nothing was typed.")
            w.rig.clock.advance(RemoteImageSender.wordsFor)
            XCTAssertTrue(w.rig.c.imageLine == nil)
        }
    }

    func testTheWordsOfEachEnd() {
        func w(_ o: DchPutFile.Outcome) -> String? { RemoteFiles.words(.failed("a\u{202e}\n.txt", o, before: []), mac: "studio") }
        let ends: [(DchPutFile.Outcome, String)] = [
            (.empty, "“a.txt” is empty."), (.tooLarge, "“a.txt” is too large to send (over 32 MB)."),
            (.cut, "Only a part of “a.txt” reached studio, and it was not kept."),
            (.busy, "studio is busy with other files, so “a.txt” was not taken. Try again in a moment."),
            (.noPermission, "studio may not write its folder for sent files, so “a.txt” was not taken."),
            (.unsupported, "studio takes no files. It needs a newer Prosper, or dch 1.310.0 or later, there."),
            (.refused("not allowed."), "studio refused “a.txt”: not allowed."), (.refused(""), "studio refused “a.txt”."),
            (.lost, "studio was not reached or the connection was lost. “a.txt” may have arrived."),
            (.interrupted, "Sending “a.txt” to studio was interrupted. It may have arrived."),
            (.failed("no such host"), "Sending “a.txt” to studio failed: no such host."), (.failed(""), "Sending “a.txt” to studio failed.")]
        for (o, text) in ends { XCTAssertEqual(w(o), text + " Nothing was typed.") }
        XCTAssertEqual(RemoteFiles.words(.needsDch, mac: "studio"), "Sending a file to studio needs dch 1.310.0 or later on this Mac.")
        XCTAssertTrue(RemoteFiles.words(.arrived(["/a"]), mac: "studio") == nil)
        let bads: [(RemoteFiles.Bad, String)] = [
            (.tooMany(21), "At most 20 files can be sent at once, and these are 21."), (.folder("a"), "“a” is a folder, and only files can be sent."),
            (.missing("a"), "“a” is not there any more."), (.unreadable("a"), "“a” could not be read."), (.empty("a"), "“a” is empty."),
            (.tooLarge("a"), "“a” is too large to send (over 32 MB)."), (.noFile("a"), "“a” is no ordinary file.")]
        for (b, text) in bads { XCTAssertEqual(RemoteFiles.words(.bad(b), mac: "studio"), text + " Nothing was sent.") }
    }

    func testTheLineCountsTheFilesAfterHalfASecond() {
        rows { r in
            drop(r, Self.urls("a", "b", "c", "d", "e"))
            at(r, 1)
            r.rig.clock.advance(0.4)
            XCTAssertTrue(r.rig.c.imageLine == nil)
            at(r, 2)
            r.rig.clock.advance(0.2)
            XCTAssertEqual(r.rig.c.imageLine, "Sending 2 of 5 to studio. Escape stops it.")
            at(r, 3)
            XCTAssertEqual(r.rig.c.imageLine, "Sending 3 of 5 to studio. Escape stops it.")
            r.rig.clock.advance(60)
            XCTAssertTrue(r.rig.c.imageLine != nil, "as long as it travels")
            end(r, .arrived(["/t/a"]))
            at(r, 4)
            XCTAssertTrue(r.rig.c.imageLine == nil, "a late number says nothing")
            drop(r, Self.urls("a"))
            r.rig.clock.advance(0.6)
            XCTAssertEqual(r.rig.c.imageLine, "Sending the file to studio. Escape stops it.")
        }
    }

    // MARK: Lifecycle

    func testEscapeStopsTheFilesAndIsNotSentToTheSession() {
        rows { r in
            drop(r, Self.urls("a", "b"))
            r.key(53, "\u{1b}")
            XCTAssertEqual(r.keys, [], "the Escape goes no further")
            XCTAssertEqual(r.files.last?.job.stop.isStopped, true)
            XCTAssertEqual(r.rig.c.imageLine, "Stopped sending the files to studio. Some may have arrived.")
            at(r, 2)
            end(r, .arrived(["/t/a", "/t/b"]))   // it was too late
            XCTAssertEqual(r.typed, [])
            r.key(53, "\u{1b}")
            XCTAssertEqual(r.keys, [53], "the next Escape is the session's")
        }
    }

    /// Before the first dch, while the second one runs, and between two files.
    func testAStopEndsTheRunningDchAndStartsNoOther() throws {
        let dir = tempDir(), three = try ["a", "b", "c"].map { try file(dir, $0) }
        let early = RemoteFiles.Stop()
        early.stop()
        XCTAssertEqual(run(three, try script(dir), stop: early).end, .failed("a", .interrupted, before: []))
        XCTAssertEqual(names(dir), [])

        let running = RemoteFiles.Stop(), started = Date()
        let r = run(three, try script(dir, "if [ $n = 2 ]; then echo $$ > '\(dir.path)/pid'; exec /bin/sleep 25; fi"), stop: running) {
            let end = Date().addingTimeInterval(10)
            while (try? String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8))?.hasSuffix("\n") != true, Date() < end { usleep(5000) }
            running.stop()
        }
        XCTAssertEqual(r.end, .failed("b", .interrupted, before: ["/there/1/a"]))
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "stopped, not run out")
        XCTAssertEqual(names(dir), ["a", "b"])
        let pid = try XCTUnwrap(pid_t(try String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(Darwin.kill(pid, 0), -1, "the child is gone")

        let between = RemoteFiles.Stop()
        XCTAssertTrue(between.next() != nil)
        between.stop()
        XCTAssertTrue(between.next() == nil)
    }

    /// dch ends before it read its input: no hang, no SIGPIPE, its code counts.
    func testADchThatEndsEarly() throws {
        let dir = tempDir()
        XCTAssertEqual(run([try sparse(dir, "big", 32 << 20)], try script(dir, "exit 7")).end, .failed("big", .lost, before: []))
    }

    func testAnotherSessionShownMeansNothingIsTypedAndTheFolder() {
        rows { r in
            drop(r, Self.urls("a", "b"))
            r.rig.clock.advance(1)
            r.rig.c.attach(T.key)
            r.rig.grid(80, 24)
            XCTAssertEqual(r.rig.c.imageLine, "Sending 1 of 2 to studio.", "Escape is the shown session's")
            r.key(53, "\u{1b}")
            XCTAssertEqual(r.keys, [53])
            XCTAssertEqual(r.files.last?.job.stop.isStopped, false, "a switch keeps it going")
            end(r, .arrived(["/t/1/a", "/t/2/b"]))
            XCTAssertEqual(r.typed, [])
            XCTAssertEqual(r.rig.c.imageLine, "The 2 files are on studio, the first in /t/1. Nothing was typed.")
        }
    }

    /// Back in the same session, but with a new client: the files were for the one that ended.
    func testANewClientUnderTheSameNameGetsNothing() {
        rows { r in
            drop(r, Self.urls("a"))
            r.rig.clock.advance(1)
            r.rig.c.attach(T.key)
            r.rig.grid(80, 24)
            r.rig.c.attach(Self.remote)
            r.rig.grid(80, 24)
            XCTAssertEqual(r.rig.children.count, 3)
            XCTAssertEqual(r.rig.c.imageLine, "Sending the file to studio. Escape stops it.", "back again it can be stopped")
            end(r, .arrived(["/t/1/a"]))
            XCTAssertEqual(r.typed, [])
            XCTAssertEqual(r.rig.c.imageLine, "The file is on studio, in /t/1. Nothing was typed.")
        }
    }

    func testATerminalWithoutASurfaceSaysWhereTheFilesAre() {
        rows { r in
            r.types = false
            drop(r, Self.urls("a"))
            end(r, .arrived(["/t/1/a"]))
            XCTAssertEqual(r.rig.c.imageLine, "The file is on studio, in /t/1. Nothing was typed.")
        }
    }

    func testOneTransferAtATimeImagesAndFilesTogether() {
        rows { r in
            drop(r, Self.urls("a", "b"))
            drop(r, Self.urls("c"))
            XCTAssertEqual(r.files.count, 1)
            XCTAssertEqual(r.rig.c.imageLine, "Files are still on their way to studio. Escape stops it.")
            drop(r, Self.urls("shot.png"))
            XCTAssertEqual(r.jobs.count, 0, "an image waits for the files")
            end(r, .arrived(["/t/a", "/t/b"]))
            XCTAssertEqual(r.typed, ["/t/a /t/b"], "the first ones'")
            drop(r, Self.urls("shot.png"))
            XCTAssertEqual(r.jobs.count, 1, "then the next may go")
            drop(r, Self.urls("c"))
            XCTAssertEqual(r.files.count, 1, "and files wait for an image")
            XCTAssertEqual(r.rig.c.imageLine, RemoteImage.busy("studio"))
        }
    }

    func testATerminalThatGoesEndsItsFilesWithoutAWord() {
        rows { r in
            drop(r, Self.urls("a"))
            r.rig.c.attach(nil)
            XCTAssertEqual(r.files.last?.job.stop.isStopped, true)
            end(r, .arrived(["/t/a"]))
            XCTAssertEqual(r.typed, [])
            XCTAssertTrue(r.rig.c.imageLine == nil)
            XCTAssertEqual(r.spoken, [])
        }
        rows { r in
            var sender: RemoteImageSender? = RemoteImageSender(core: r.rig.c.core), stop: RemoteFiles.Stop?
            sender?.sendFiles = { job, _, _ in stop = job.stop }
            sender?.start(.files(Self.urls("a")))
            XCTAssertEqual(stop?.isStopped, false)
            sender = nil
            XCTAssertEqual(stop?.isStopped, true, "a sender let go of without a detach")
        }
    }
}

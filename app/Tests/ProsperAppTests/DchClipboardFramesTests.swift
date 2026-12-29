import ProsperClipboard
import AppKit
import Combine
import ImageIO
import Network
import os
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@_spi(ProsperApp) import ProsperCore

/// #617: clipboard history both ways over Remote Terminal, through DchConnection.handle
/// and the sendOverride frame sink. Every store is a ClipboardStore(dir:) on a tempDir()
/// (ClipboardCrypto's key is per-process under XCTest), the received-files folder and the
/// disk-space probe are seams, and the pasteboard is Pasteboard.general's private test one.
/// The NWConnection is never started. #632 owns the History row UI (progress bar, a paste
/// that waits, Esc); here only ClipboardStore.receiving and cancel(id) are tested.
@MainActor
final class DchClipboardFramesTests: XCTestCase {
    private final class Frames: @unchecked Sendable {
        let lock = NSLock()
        var all: [Data] = []
        var closed = 0
    }

    /// #701: what DchClipboardOps.log wrote, as "<level>: <line>" (error or notice).
    private final class Lines: @unchecked Sendable {
        let lock = NSLock()
        var all: [String] = []
        var snapshot: [String] { lock.withLock { all } }
    }

    private struct Rig {
        let conn: DchConnection
        let queue: DispatchQueue
        let frames: Frames
        let store: ClipboardStore
        let received: URL
        let lines: Lines
    }

    /// `reads` (#1067) records the thread of every blob read, "main" or "off".
    private func rig(on: Bool = true, free: Int64? = nil, memoryMax: Int? = nil, maxPixels: Int? = nil,
                     reads: Lines? = nil, onRead read: (@Sendable (String) -> Void)? = nil,
                     onSeal: (@Sendable (UUID) -> Void)? = nil, label: String = #function) -> Rig {
        var onRead = read
        if let reads { onRead = { @Sendable _ in reads.lock.withLock { reads.all.append(Thread.isMainThread ? "main" : "off") } } }
        let store = ClipboardStore(dir: tempDir(label + "-store"), onBlobRead: onRead, onSeal: onSeal)
        let received = tempDir(label + "-recv")
        var o = DchClipboardOps()
        o.enabled = { on }
        o.store = { store }
        o.receivedDir = { received }
        o.freeSpace = { _ in free }
        if let memoryMax { o.memoryMax = { _ in memoryMax } }
        if let maxPixels { o.maxPixels = maxPixels }
        let lines = Lines()
        o.log = { level, line in lines.lock.withLock { lines.all.append("\(level == .error ? "error" : "notice"): \(line)") } }
        return wire(o, store: store, received: received, lines: lines)
    }

    private func wire(_ o: DchClipboardOps, store: ClipboardStore, received: URL, lines: Lines) -> Rig {
        let queue = DispatchQueue(label: "test.dchconn.clipboard")
        let frames = Frames()
        let conn = DchConnection(conn: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), listener: .plain, queue: queue,
                                 log: Logger(subsystem: "test", category: "dch"),
                                 onClose: { @Sendable _ in frames.lock.withLock { frames.closed += 1 } })
        conn.sendOverride = { f in frames.lock.withLock { frames.all.append(f) } }
        conn.clipboard = o
        return Rig(conn: conn, queue: queue, frames: frames, store: store, received: received, lines: lines)
    }

    /// QA #493 P4: a second connection on the same store, folders and gate.
    private func peer(_ r: Rig) -> Rig { wire(r.conn.clipboard, store: r.store, received: r.received, lines: r.lines) }

    // MARK: Frame helpers

    private static func type(_ f: Data) -> UInt8 { f[f.startIndex] }
    private static func payload(_ f: Data) -> Data { f.subdata(in: (f.startIndex + 5)..<f.endIndex) }
    private static func json(_ f: Data) -> Any? { try? JSONSerialization.jsonObject(with: payload(f)) }
    private static func object(_ f: Data?) -> [String: Any] { f.flatMap { json($0) as? [String: Any] } ?? [:] }
    private static func message(_ f: Data?) -> String { object(f)["message"] as? String ?? "" }
    private static let finalTypes: Set<UInt8> = [DchFrame.ok, DchFrame.error, DchFrame.clipboardResp]

    private func all(_ r: Rig) -> [Data] { r.frames.lock.withLock { r.frames.all } }
    private func finals(_ r: Rig) -> [Data] { all(r).filter { Self.finalTypes.contains(Self.type($0)) } }

    private func handle(_ r: Rig, _ type: UInt8, _ obj: Any) {
        handle(r, type, raw: try! JSONSerialization.data(withJSONObject: obj))
    }

    private func handle(_ r: Rig, _ type: UInt8, raw: Data) {
        r.queue.sync { r.conn.handle(type: type, payload: raw) }
    }

    /// Spins main (the ops hop there) until `cond` or 10 s.
    @discardableResult
    private func spin(until cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(10)
        while !cond() {
            guard Date() < end else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return true
    }

    /// Waits for the `n`-th final reply, then checks no other final follows.
    @discardableResult
    private func final(_ r: Rig, _ n: Int = 1, file: StaticString = #filePath, line: UInt = #line) -> Data? {
        XCTAssertTrue(spin { finals(r).count >= n }, "final reply \(n)", file: file, line: line)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        r.queue.sync {}
        XCTAssertEqual(finals(r).count, n, "exactly one final reply per request", file: file, line: line)
        return finals(r).last
    }

    private func request(_ r: Rig, _ type: UInt8, _ obj: Any = [String: Any](), file: StaticString = #filePath,
                         line: UInt = #line) -> Data? {
        let before = finals(r).count
        handle(r, type, obj)
        return final(r, before + 1, file: file, line: line)
    }

    private static func bytes(_ n: Int, seed: Int = 0) -> Data {
        // ASCII a-z from `seed`, valid UTF-8 text; appended whole so a debug build stays quick.
        let abc = Array("abcdefghijklmnopqrstuvwxyz".utf8), p = Data(abc[(seed % 26)...] + abc[..<(seed % 26)])
        var d = Data(capacity: n)
        while d.count < n { d.append(p.prefix(n - d.count)) }
        return d
    }

    private static func png(_ w: Int, _ h: Int) -> Data {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dst)
        return out as Data
    }

    private func header(_ data: Data, id: UUID = UUID(), kind: String = "text", date: Date = Date(), name: String? = nil,
                        live: Bool = false, sha: String? = nil) -> [String: Any] {
        var h: [String: Any] = ["id": id.uuidString, "date": DchClipboardOps.wireDate(date), "kind": kind, "source": "iPhone",
                                "size": data.count, "sha256": sha ?? ClipboardStore.sha256(data), "live": live]
        if let name { h["name"] = name }
        return h
    }

    /// 0x10 frames of at most 1 MB over data[from..<to].
    private func feed(_ r: Rig, _ data: Data, from: Int = 0, to: Int? = nil) {
        var at = from
        let end = to ?? data.count
        while at < end {
            let next = min(at + DchClipboardOps.chunk, end)
            handle(r, DchFrame.data, raw: data.subdata(in: at..<next))
            at = next
        }
    }

    private func dir(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    private func added(_ f: Data?) -> [String] { Self.object(f)["added"] as? [String] ?? [] }
    private func skipped(_ f: Data?) -> [[String: String]] { Self.object(f)["skipped"] as? [[String: String]] ?? [] }

    // MARK: - Codes, gate, toggle

    func testFrameCodesAreThePhonesContractAndCollideWithNone() {
        XCTAssertEqual([DchFrame.clipboardList, DchFrame.clipboardItem, DchFrame.putClipboardText, DchFrame.clipboardItemResp,
                        DchFrame.clipboardResp, DchFrame.addClipboardHistory, DchFrame.clipboardUpload],
                       [0x15, 0x16, 0x17, 0x1a, 0x1d, 0x22, 0x23])
        let every: [UInt8] = [DchFrame.attach, DchFrame.create, DchFrame.list, DchFrame.kill, DchFrame.resize, DchFrame.rename,
                              DchFrame.redraw, DchFrame.machineInfo, DchFrame.snapshot, DchFrame.putClipboard, DchFrame.history,
                              DchFrame.revive, DchFrame.restart, DchFrame.stop, DchFrame.library, DchFrame.pin, DchFrame.forget,
                              DchFrame.forgetAll, DchFrame.data, DchFrame.listResp, DchFrame.exit, DchFrame.error, DchFrame.ok,
                              DchFrame.machineInfoResp, DchFrame.snapshotResp, DchFrame.historyResp, DchFrame.libraryResp,
                              DchFrame.clipboardList, DchFrame.clipboardItem, DchFrame.putClipboardText,
                              DchFrame.clipboardItemResp, DchFrame.clipboardResp, DchFrame.addClipboardHistory,
                              DchFrame.clipboardUpload]
        XCTAssertEqual(Set(every).count, every.count, "no two frames share a code")
    }

    func testClipboardIsAdvertisedOnlyWhileHistoryAndTheToggleAreOn() {
        let d = Preferences.defaults
        defer {
            d.removeObject(forKey: "clipboardSyncWithPhone")
            d.removeObject(forKey: "clipboardHistoryEnabled")
        }
        d.removeObject(forKey: "clipboardSyncWithPhone")
        d.removeObject(forKey: "clipboardHistoryEnabled")
        XCTAssertFalse(Preferences.clipboardSyncWithPhone, "default OFF")
        XCTAssertFalse(Preferences.clipboardSyncActive)
        XCTAssertFalse(SettingsModel().clipboardSyncWithPhone)
        XCTAssertFalse(DchClipboardOps().enabled(), "the default gate reads the prefs")
        Preferences.clipboardSyncWithPhone = true
        XCTAssertTrue(Preferences.clipboardSyncActive)
        XCTAssertTrue(DchClipboardOps().enabled())
        Preferences.clipboardHistoryEnabled = false
        XCTAssertFalse(Preferences.clipboardSyncActive, "history off closes it too")
        XCTAssertFalse(DchClipboardOps().enabled())

        let off = DchFrame.machineInfo(deviceID: "i", hostname: "h", wakeId: nil)["ops"] as? [String] ?? []
        XCTAssertFalse(off.contains("clipboard"))
        XCTAssertFalse(off.contains("clipboard_max_side"), "#707: never without clipboard")
        XCTAssertEqual(DchFrame.machineInfo(deviceID: "i", hostname: "h", wakeId: nil, clipboard: true)["ops"] as? [String],
                       DchFrame.ops + ["clipboard", "clipboard_max_side"])
        XCTAssertFalse(DchFrame.ops.contains("clipboard"))
        XCTAssertFalse(DchFrame.ops.contains("clipboard_max_side"))
    }

    /// Through handle: the handshake's ops follow the connection's gate.
    func testHandshakeOpsFollowTheGate() {
        for on in [false, true] {
            let r = rig(on: on)
            handle(r, DchFrame.machineInfo, raw: Data())
            XCTAssertTrue(spin { !all(r).isEmpty }, "machineInfoResp")   // #671: sent after an off-queue probe
            let ops = Self.object(all(r).first)["ops"] as? [String] ?? []
            XCTAssertEqual(ops.contains("clipboard"), on)
            XCTAssertEqual(ops.contains("clipboard_max_side"), on, "#707: only while clipboard is listed")
            XCTAssertEqual(r.lines.snapshot, ["notice: machineInfo: clipboard \(on ? "advertised" : "not advertised")"], "#701")
        }
    }

    func testEveryClipboardRequestIsRefusedWhileSyncIsOff() {
        let r = rig(on: false)
        r.store.addRemote(id: UUID(), date: Date(), source: "iPhone", sha256: "x", .text("kept"))
        let count = Pasteboard.general.changeCount
        let requests: [(UInt8, Any)] = [
            (DchFrame.clipboardList, [String: Any]()), (DchFrame.clipboardItem, ["id": r.store.items[0].id.uuidString]),
            (DchFrame.putClipboardText, ["text": "x"]),
            (DchFrame.addClipboardHistory, ["items": [["id": UUID().uuidString, "date": DchClipboardOps.wireDate(Date()), "kind": "text", "text": "y"]]]),
            (DchFrame.clipboardUpload, header(Data("z".utf8))),
        ]
        for (i, (t, o)) in requests.enumerated() {
            let f = request(r, t, o)
            XCTAssertEqual(f.map(Self.type), DchFrame.error, "\(t)")
            XCTAssertEqual(Self.message(f), "clipboard sync is off", "\(t)")
            XCTAssertEqual(finals(r).count, i + 1)
        }
        handle(r, DchFrame.data, raw: Data("z".utf8))
        r.queue.sync {}
        XCTAssertEqual(r.store.items.count, 1)
        XCTAssertTrue(r.store.receiving.isEmpty)
        XCTAssertEqual(Pasteboard.general.changeCount, count, "nothing reached the pasteboard")
        XCTAssertEqual(all(r).count, requests.count, "no stream frame either")
        XCTAssertEqual(r.lines.snapshot, ["clipboardList", "clipboardItem", "putClipboardText", "addClipboardHistory", "clipboardUpload"]
            .map { "error: \($0) refused: clipboard sync is off" }, "#701: one refusal line per request, with its reason")
    }

    /// #701: one log line per request, with its counts and reasons, and never a clip's content
    /// or name: the Mac's side of a sync is readable from `log show` alone.
    func testEachRequestLogsOneLineWithCountsAndNoContent() throws {
        let r = rig()
        let secret = "secret-\(UUID().uuidString)", t = Date(timeIntervalSince1970: 1_700_000_000)
        let kept = UUID()
        r.store.addRemote(id: kept, date: t, source: "iPhone", sha256: "k", .text(secret + " kept"))
        r.store.addRemote(id: UUID(), date: t + 1, source: "iPhone", sha256: "p", .image(Self.png(40, 20), width: 40, height: 20))
        func lines(after n: Int) -> [String] { Array(r.lines.snapshot.dropFirst(n)) }

        var n = r.lines.snapshot.count
        let rows = try XCTUnwrap(request(r, DchFrame.clipboardList, ["limit": 1]))
        XCTAssertEqual(lines(after: n), ["notice: clipboardList: 1 of 2 rows, \(Self.payload(rows).count) bytes"])
        n = r.lines.snapshot.count
        _ = request(r, DchFrame.clipboardList, ["since": DchClipboardOps.wireDate(t), "before": UUID().uuidString])
        XCTAssertEqual(lines(after: n), ["error: clipboardList refused: before: no such item"])

        n = r.lines.snapshot.count
        _ = request(r, DchFrame.clipboardItem, ["id": kept.uuidString, "offset": 3])
        let item = lines(after: n)
        XCTAssertEqual(item.count, 1)
        XCTAssertTrue(item.first?.hasPrefix("notice: clipboardItem: text, \((secret + " kept").utf8.count - 3) bytes from 3, ") == true, "\(item)")
        n = r.lines.snapshot.count
        _ = request(r, DchFrame.clipboardItem, ["id": UUID().uuidString])
        XCTAssertEqual(lines(after: n), ["error: clipboardItem refused: gone"])

        n = r.lines.snapshot.count
        func entry(_ text: String, kind: String = "text") -> [String: Any] {
            ["id": UUID().uuidString, "date": DchClipboardOps.wireDate(t), "kind": kind, "text": text]
        }
        _ = request(r, DchFrame.addClipboardHistory, ["items": [entry(secret + " added"), entry(secret + " added"), entry("x", kind: "image"),
                                                                ["id": "nope"]]])
        XCTAssertEqual(lines(after: n), ["notice: addClipboardHistory: 4 items, 1 added, 3 skipped (bad_item 1, duplicate 1, use_upload 1)"])

        let body = Data((secret + " uploaded").utf8), id = UUID()
        n = r.lines.snapshot.count
        var f = finals(r).count
        handle(r, DchFrame.clipboardUpload, header(body, id: id, kind: "file", name: secret + ".txt"))
        feed(r, body)
        XCTAssertEqual(added(final(r, f + 1)), [id.uuidString])
        f = finals(r).count
        handle(r, DchFrame.clipboardUpload, header(body, id: id))
        final(r, f + 1)
        f = finals(r).count
        handle(r, DchFrame.clipboardUpload, header(body, sha: String(repeating: "0", count: 64)))
        feed(r, body)
        final(r, f + 1)
        let up = lines(after: n)
        XCTAssertEqual(up.count, 3, "\(up)")
        XCTAssertTrue(up.first?.hasPrefix("notice: clipboardUpload: file, \(body.count) of \(body.count) bytes, ") == true, "\(up)")
        XCTAssertTrue(up.first?.hasSuffix(" s: added") == true, "\(up)")
        XCTAssertTrue(up.dropFirst().first?.hasPrefix("notice: clipboardUpload: text, 0 of \(body.count) bytes, ") == true, "\(up)")
        XCTAssertTrue(up.dropFirst().first?.hasSuffix(" s: skipped duplicate") == true, "\(up)")
        XCTAssertEqual(up.last, "error: clipboardUpload refused: hash mismatch")

        n = r.lines.snapshot.count
        XCTAssertEqual(r.conn.clipboard.putText(try JSONSerialization.data(withJSONObject: ["text": secret])).first, DchFrame.ok)
        XCTAssertEqual(r.conn.clipboard.putText(Data("{}".utf8)).first, DchFrame.error)
        XCTAssertEqual(lines(after: n).first, "notice: putClipboardText: \(secret.utf8.count) bytes")
        XCTAssertEqual(lines(after: n).count, 2)
        XCTAssertTrue(lines(after: n).last?.hasPrefix("error: putClipboardText refused: malformed putClipboardText") == true)

        XCTAssertEqual(r.lines.snapshot.filter { $0.contains("secret-") }, [], "no content, text or name in any line")
    }

    /// Settings › General › Remote Terminal: the row's label fits on one line inside the
    /// pane's narrowest card at 1.0 and 0.85, and the PNGs land for a look.
    func testSyncToggleRendersOffscreenUnclippedAt1And085() throws {
        Preferences.defaults.removeObject(forKey: "clipboardSyncWithPhone")
        let model = SettingsModel()
        XCTAssertFalse(model.clipboardSyncWithPhone)
        let out = tempDir(), saved = ThemeRuntime.scale
        let pixel = AXTreeSupport.devicePixel   // CI backs at 1x (a pixel is 1 pt there, 0.5 pt at 2x): never a literal 0.5
        let extra = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        defer { ThemeRuntime.scale = saved }
        for scale in [1.0, 0.85] as [CGFloat] {
            ThemeRuntime.scale = scale
            // The window's minimum width less the sidebar, the pane's and the card's insets.
            let room = sz(820) - sz(302) - 2 * sz(26) - 2 * sz(16)
            let natural = NSHostingView(rootView: ClipboardSyncToggle(model: model).fixedSize())
            XCTAssertLessThanOrEqual(natural.fittingSize.width, room, "label and switch fit at \(scale)")
            let fitted = NSHostingView(rootView: ClipboardSyncToggle(model: model).frame(width: room))
            XCTAssertEqual(fitted.fittingSize.height, natural.fittingSize.height, accuracy: pixel, "one line, no wrap at \(scale)")
            let card = NSHostingView(rootView: NeonSection("Remote Terminal") { ClipboardSyncToggle(model: model) }
                .frame(width: room + 2 * sz(16)).padding(sz(16)).background(Color(white: 0.1)).preferredColorScheme(.dark))
            card.frame = CGRect(origin: .zero, size: card.fittingSize)
            card.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            card.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(card.bitmapImageRepForCachingDisplay(in: card.bounds))
            card.cacheDisplay(in: card.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: out.appendingPathComponent("settings-617-clipboard-sync-\(scale).png"))
            if let extra { try png.write(to: extra.appendingPathComponent("settings-617-clipboard-sync-\(scale).png")) }
        }
    }

    // MARK: - The store

    /// An index.json from before #617 (no source, no sha256; nor pinned/title) still loads.
    func testOldStoreWithoutSourceOrShaStillLoads() throws {
        let d = tempDir()
        let id = UUID()
        let old = #"[{"id":"\#(id.uuidString)","kind":"text","createdAt":700000000,"preview":"hi","byteCount":2,"blobFile":"a.txt"}]"#
        try Data(old.utf8).write(to: d.appendingPathComponent("index.json"))
        try Data("hi".utf8).write(to: d.appendingPathComponent("a.txt"))
        let s = ClipboardStore(dir: d)
        XCTAssertEqual(s.items.map(\.id), [id])
        let first = try XCTUnwrap(s.items.first)   // a crash here would skip tempDir's teardown
        XCTAssertNil(first.source)
        XCTAssertNil(first.sha256)
        XCTAssertEqual(first.wireSource, "Mac")
        XCTAssertEqual(s.text(for: first), "hi")
        // A phone item round-trips through the sealed index with its source and hash.
        let pid = UUID()
        XCTAssertTrue(s.addRemote(id: pid, date: Date(timeIntervalSince1970: 1), source: "iPhone", sha256: "ab", .text("yo")))
        let again = ClipboardStore(dir: d)
        XCTAssertEqual(again.item(pid)?.source, "iPhone")
        XCTAssertEqual(again.item(pid)?.sha256, "ab")
        XCTAssertEqual(again.item(id)?.wireSource, "Mac")
        let index = try Data(contentsOf: d.appendingPathComponent("index.json"))
        XCTAssertNil(index.range(of: Data("iPhone".utf8)), "the index stays sealed")
    }

    /// Review R1: under XCTest the shared store never points at the operator's store.
    func testSharedStoreUnderXCTestIsAThrowawayDir() {
        let d = ClipboardStore.defaultDir.standardizedFileURL.path
        XCTAssertEqual(d, URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("prosper-xctest-clipboard").standardizedFileURL.path)
        XCTAssertFalse(d.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path + "/Application Support"))
        XCTAssertFalse(d.contains("/prosper-tests/"), "outside the leak-checked root")
        XCTAssertEqual(ClipboardStore.shared.dir.standardizedFileURL.path, d)
    }

    /// A Mac capture stores its sha256, so a phone copy of the same text dedupes against it.
    func testMacCaptureStoresItsShaForDedupe() {
        let s = ClipboardStore(dir: tempDir())
        s.addText("same words")
        XCTAssertEqual(s.items.first?.sha256, ClipboardStore.sha256(Data("same words".utf8)))
        XCTAssertTrue(s.dedupe(sha256: ClipboardStore.sha256(Data("same words".utf8)), kind: .text, date: .distantPast) != nil)
        XCTAssertTrue(s.dedupe(sha256: ClipboardStore.sha256(Data("other".utf8)), kind: .text, date: .distantPast) == nil)
    }

    /// #1067 item 3: opening a store whose index reads removes only the blobs no row references -
    /// regular files directly in its folder named as it names blobs - and keeps every other file,
    /// link and folder, a file a row names, and a blob sealed in this process but not yet inserted;
    /// and (r2) an orphan younger than sweepMinAge, which may be another process's seal.
    func testLaunchSweepRemovesOnlyUnreferencedStoreBlobs() throws {
        let fm = FileManager.default, d = tempDir("store"), outside = tempDir("outside")
        let s = ClipboardStore(dir: d)
        s.addText("kept text")
        let keptBlob = try XCTUnwrap(s.items.first?.blobFile)
        func put(_ name: String, in dir: URL? = nil) -> String {
            XCTAssertTrue(fm.createFile(atPath: (dir ?? d).appendingPathComponent(name).path, contents: Data("x".utf8)), name)
            return name
        }
        let orphans = [put("\(UUID().uuidString).txt"), put("\(UUID().uuidString).png")]
        let others = [put("\(UUID().uuidString.lowercased()).txt"), put("\(UUID().uuidString).txt.bak"), put("notes.txt"),
                      put("\(UUID().uuidString).jpg"), put(UUID().uuidString)]
        let target = put("\(UUID().uuidString).txt", in: outside)
        let link = "\(UUID().uuidString).txt"
        try fm.createSymbolicLink(atPath: d.appendingPathComponent(link).path, withDestinationPath: outside.appendingPathComponent(target).path)
        let folder = "\(UUID().uuidString).png"
        try fm.createDirectory(at: d.appendingPathComponent(folder), withIntermediateDirectories: false)
        let nested = put("\(UUID().uuidString).txt", in: d.appendingPathComponent(folder))
        let fileRow = put("\(UUID().uuidString).txt")
        s.addFile(d.appendingPathComponent(fileRow))
        let sealed = try XCTUnwrap(s.sealRemote(id: UUID(), date: Date(), source: "iPhone", sha256: "f", .text("in flight")))
        let inFlight = try XCTUnwrap(sealed.blobFile)
        // #1067 r2: everything but `fresh` is older than the sweep's minimum age; the link's own date via lutimes.
        let old = Date(timeIntervalSinceNow: -Double(ClipboardStore.sweepMinAge) - 60)
        for n in orphans + others + [keptBlob, folder, fileRow, inFlight] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: d.appendingPathComponent(n).path)
        }
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: outside.appendingPathComponent(target).path)
        var times = [timeval](repeating: timeval(tv_sec: Int(old.timeIntervalSince1970), tv_usec: 0), count: 2)
        XCTAssertEqual(lutimes(d.appendingPathComponent(link).path, &times), 0)
        let fresh = put("\(UUID().uuidString).txt")
        // #1067 r3: a far-past mtime (the volume clamps distantPast; read back below) is removed without a trap;
        // a future one stays.
        let ancient = put("\(UUID().uuidString).txt"), future = put("\(UUID().uuidString).png")
        try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: d.appendingPathComponent(ancient).path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 365 * 86_400)], ofItemAtPath: d.appendingPathComponent(future).path)
        var ast = stat()
        XCTAssertEqual(lstat(d.appendingPathComponent(ancient).path, &ast), 0)
        print("#1067 r3: distantPast stored as tv_sec \(ast.st_mtimespec.tv_sec)")
        XCTAssertLessThan(ast.st_mtimespec.tv_sec, 0, "the far-past date is stored before 1970")

        let again = ClipboardStore(dir: d)
        let left = Set((try? fm.contentsOfDirectory(atPath: d.path)) ?? [])
        for o in orphans + [ancient] { XCTAssertFalse(left.contains(o), "an unreferenced blob is removed: \(o)") }
        for k in others + [keptBlob, link, folder, fileRow, inFlight, fresh, future, "index.json"] {
            XCTAssertTrue(left.contains(k), "kept: \(k)")
        }
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent(target).path), "a link's target is never touched")
        XCTAssertTrue(fm.fileExists(atPath: d.appendingPathComponent(folder).appendingPathComponent(nested).path), "never inside a folder")
        XCTAssertEqual(again.items.compactMap { again.text(for: $0) }, ["kept text"])
        s.removeBlob(sealed)
        XCTAssertFalse(fm.fileExists(atPath: d.appendingPathComponent(inFlight).path))
        _ = ClipboardStore(dir: d)
        XCTAssertTrue(fm.fileExists(atPath: d.appendingPathComponent(keptBlob).path), "a referenced blob outlives every sweep")
        XCTAssertTrue(fm.fileExists(atPath: d.appendingPathComponent(fresh).path), "a fresh orphan may be another process's seal")
    }

    /// #1067 item 3: no sweep when the index cannot be read (garbage, or missing): nothing is deleted.
    func testNoSweepWhenTheIndexCannotBeRead() throws {
        let fm = FileManager.default
        for (label, index) in [("garbage", Data("not an index".utf8) as Data?), ("missing", nil)] {
            let d = tempDir(label)
            if let index { try index.write(to: d.appendingPathComponent("index.json")) }
            let orphan = "\(UUID().uuidString).txt"
            XCTAssertTrue(fm.createFile(atPath: d.appendingPathComponent(orphan).path, contents: Data("x".utf8)))
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -Double(ClipboardStore.sweepMinAge) - 60)],
                                 ofItemAtPath: d.appendingPathComponent(orphan).path)
            let s = ClipboardStore(dir: d)
            XCTAssertTrue(s.items.isEmpty, label)
            XCTAssertTrue(fm.fileExists(atPath: d.appendingPathComponent(orphan).path), "\(label): nothing deleted")
        }
    }

    /// A huge text skips the link detector (it ran 5 s on main for 3 MB in a debug build).
    func testClassifySkipsTheDetectorPast64KB() {
        XCTAssertEqual(ClipboardStore.classify("https://example.com/a"), .link)
        let long = "https://example.com/" + String(repeating: "a", count: 64 << 10)
        XCTAssertEqual(ClipboardStore.classify(long), .text)
    }

    /// The live:true write is in history already; the monitor's next poll records no copy.
    func testMonitorRecordsNoSecondCopyOfAnIgnoredChange() {
        let s = ClipboardStore(dir: tempDir())
        let pb = NSPasteboard(name: NSPasteboard.Name("com.prosper.tests.clipboard.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let m = ClipboardMonitor()
        m.store = { s }
        pb.clearContents()
        pb.setString("prime", forType: .string)
        m.poll(pb)
        let n0 = s.items.count
        pb.clearContents()
        pb.setString("from the phone", forType: .string)
        m.ignoreHistory(changeCount: pb.changeCount)
        m.poll(pb)
        XCTAssertEqual(s.items.count, n0, "the ignored change is not recorded")
        pb.clearContents()
        pb.setString("copied on the Mac", forType: .string)
        m.poll(pb)
        XCTAssertEqual(s.items.count, n0 + 1)
        XCTAssertEqual(s.items.first?.preview, "copied on the Mac")
    }

    // MARK: - clipboardList 0x15

    func testListIsNewestFirstWithSinceBeforeLimitAndTheWireFields() throws {
        let r = rig()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)   // 2023: before the Mac capture
        let ids = (0..<3).map { _ in UUID() }
        let long = String(repeating: "x", count: 3000)
        r.store.addRemote(id: ids[0], date: t0, source: "iPhone", sha256: "0", .text(long))
        r.store.addRemote(id: ids[1], date: t0 + 1.5, source: "iPhone", sha256: "1", .text("https://example.com"))
        r.store.addRemote(id: ids[2], date: t0 + 3, source: "iPhone", sha256: "2", .text("third"))
        r.store.addText("on the mac")   // now: the newest, a Mac capture
        r.store.togglePin(r.store.item(ids[0])!)  // pinned sorts first in the store, never on the wire

        let rows = try XCTUnwrap(Self.json(try XCTUnwrap(request(r, DchFrame.clipboardList))) as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }.dropFirst(), ids.reversed().map(\.uuidString)[...])
        guard rows.count == 4 else { return XCTFail("4 rows, got \(rows.count)") }   // no crash: tempDir teardown runs
        XCTAssertEqual(rows[0]["source"] as? String, "Mac")
        XCTAssertEqual(rows[0]["text"] as? String, "on the mac")
        XCTAssertEqual(rows[1]["source"] as? String, "iPhone")
        XCTAssertEqual(rows[2]["kind"] as? String, "text", "a link is text on the wire")
        XCTAssertEqual(rows[2]["date"] as? String, DchClipboardOps.wireDate(t0 + 1.5))
        XCTAssertEqual((rows[3]["text"] as? String)?.count, 2000, "text is the first 2000 characters")
        XCTAssertEqual(rows[3]["size"] as? Int, 3000)
        XCTAssertNil(rows[3]["thumb"])

        let since = try XCTUnwrap(Self.json(try XCTUnwrap(request(r, DchFrame.clipboardList, ["since": DchClipboardOps.wireDate(t0 + 1.5)]))) as? [[String: Any]])
        XCTAssertEqual(since.compactMap { $0["id"] as? String }.dropFirst(), [ids[2].uuidString][...], "only items dated after `since`")
        let page = try XCTUnwrap(Self.json(try XCTUnwrap(request(r, DchFrame.clipboardList, ["before": ids[2].uuidString, "limit": 1]))) as? [[String: Any]])
        XCTAssertEqual(page.compactMap { $0["id"] as? String }, [ids[1].uuidString])
        let zero = try XCTUnwrap(Self.json(try XCTUnwrap(request(r, DchFrame.clipboardList, ["limit": 0]))) as? [[String: Any]])
        XCTAssertEqual(zero.count, 1, "limit clamps to 1…100")
        let plain = try XCTUnwrap(Self.json(try XCTUnwrap(request(r, DchFrame.clipboardList, ["since": "2025-01-01T00:00:00Z"]))) as? [[String: Any]])
        XCTAssertEqual(plain.count, 1, "a date without fractional seconds parses too")

        for bad: [String: Any] in [["limit": "x"], ["limit": true], ["limit": -1], ["before": "nope"], ["since": "yesterday"]] {
            XCTAssertTrue(Self.message(request(r, DchFrame.clipboardList, bad)).contains("malformed clipboardList"), "\(bad)")
        }
        XCTAssertEqual(Self.message(request(r, DchFrame.clipboardList, ["before": UUID().uuidString])), "before: no such item")
    }

    /// Review R2: a text past 1 MB lists its stored preview; its blob is not read.
    func testListUsesThePreviewPastOneMegabyte() throws {
        let d = tempDir(), (big, small) = (UUID(), UUID())
        let index = #"[{"id":"\#(big.uuidString)","kind":"text","createdAt":700000001,"preview":"the preview","byteCount":1048577,"blobFile":"big.txt"},"# +
            #"{"id":"\#(small.uuidString)","kind":"text","createdAt":700000000,"preview":"p","byteCount":1048576,"blobFile":"small.txt"}]"#
        try Data(index.utf8).write(to: d.appendingPathComponent("index.json"))
        try Data("blob text, not the preview".utf8).write(to: d.appendingPathComponent("big.txt"))
        try Data("small blob".utf8).write(to: d.appendingPathComponent("small.txt"))
        let r = rig()
        var o = r.conn.clipboard
        let store = ClipboardStore(dir: d)
        o.store = { store }
        r.conn.clipboard = o
        let rows = try XCTUnwrap(Self.json(try XCTUnwrap(request(r, DchFrame.clipboardList))) as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["text"] as? String }, ["the preview", "small blob"], "exactly 1 MB still reads the blob")
    }

    func testListLimitIsAtMost100() throws {
        let r = rig()
        for i in 0..<105 { r.store.addRemote(id: UUID(), date: Date(timeIntervalSince1970: Double(i)), source: "iPhone", sha256: "\(i)", .text("t\(i)")) }
        let rows = try XCTUnwrap(Self.json(try XCTUnwrap(request(r, DchFrame.clipboardList, ["limit": 500]))) as? [[String: Any]])
        XCTAssertEqual(rows.count, 100)
        XCTAssertEqual(rows.first?["text"] as? String, "t104")
    }

    func testListThumbIsASmallJPEGCachedById() throws {
        let r = rig()
        let id = UUID()
        r.store.addRemote(id: id, date: Date(), source: "iPhone", sha256: "p", .image(Self.png(600, 300), width: 600, height: 300))
        let rows = try XCTUnwrap(Self.json(try XCTUnwrap(request(r, DchFrame.clipboardList))) as? [[String: Any]])
        guard rows.count == 1 else { return XCTFail("1 row, got \(rows.count)") }
        let thumb = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(rows[0]["thumb"] as? String)))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(thumb as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(src) as String?, UTType.jpeg.identifier)
        let px = try XCTUnwrap(DchClipboardUpload.pixels(thumb))
        XCTAssertEqual(max(px.0, px.1), 256)
        XCTAssertNil(rows[0]["text"])
        XCTAssertEqual(rows[0]["kind"] as? String, "image")
        XCTAssertNotNil(DchClipboardOps.thumbs.object(forKey: id as NSUUID), "cached by id")
    }

    // MARK: - addClipboardHistory 0x22

    func testAddHistoryAddsSmallTextAtItsDateAndNeverTheLivePasteboard() {
        let r = rig()
        let count = Pasteboard.general.changeCount
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        let (a, b) = (UUID(), UUID())
        func item(_ id: UUID, _ text: Any, date: Date = t, kind: String = "text") -> [String: Any] {
            ["id": id.uuidString, "date": DchClipboardOps.wireDate(date), "kind": kind, "text": text, "source": "iPhone"]
        }
        let big = String(repeating: "b", count: DchClipboardOps.smallText + 1)
        let f = request(r, DchFrame.addClipboardHistory, ["items": [
            item(a, "first"), item(b, "#ff0000", date: t + 1), item(UUID(), big), item(UUID(), "img", kind: "image"),
            ["id": "nope", "kind": "text", "text": "x", "date": DchClipboardOps.wireDate(t)], item(UUID(), 3), item(UUID(), "   "),
            item(UUID(), "first", date: t + 10),
        ]])
        XCTAssertEqual(f.map(Self.type), DchFrame.ok)
        XCTAssertEqual(added(f), [a.uuidString, b.uuidString])
        XCTAssertEqual(skipped(f).map { $0["reason"] ?? "" }, ["use_upload", "use_upload", "bad_item", "bad_item", "bad_item", "duplicate"])
        XCTAssertEqual(skipped(f).dropFirst(2).first?["id"], "nope")
        XCTAssertEqual(r.store.item(a)?.source, "iPhone")
        XCTAssertEqual(r.store.item(a)?.createdAt, t + 10, "the same content keeps one entry; the newest date wins")
        XCTAssertEqual(r.store.item(b)?.kind, .color, "classified as a Mac capture is")
        XCTAssertEqual(r.store.items.count, 2)
        XCTAssertEqual(Pasteboard.general.changeCount, count, "history only, never the live pasteboard")
        let older = request(r, DchFrame.addClipboardHistory, ["items": [item(UUID(), "first", date: t)]])
        XCTAssertEqual(skipped(older).first?["reason"], "duplicate")
        XCTAssertEqual(r.store.item(a)?.createdAt, t + 10, "an older duplicate moves nothing")
        XCTAssertEqual(skipped(request(r, DchFrame.addClipboardHistory, ["items": [item(a, "other text")]])).first?["reason"], "duplicate",
                       "a known id is a duplicate too")
        XCTAssertEqual(r.store.text(for: r.store.item(a)!), "first", "the refused item's seal never touches the kept item's blob")

        let atCap = request(r, DchFrame.addClipboardHistory, ["items": [item(UUID(), String(repeating: "c", count: DchClipboardOps.smallText))]])
        XCTAssertEqual(added(atCap).count, 1, "exactly 64 KB is small")
        let many = (0...DchClipboardOps.maxItems).map { item(UUID(), "n\($0)") }
        XCTAssertEqual(Self.message(request(r, DchFrame.addClipboardHistory, ["items": many])), "too many items (max 100)")
        XCTAssertTrue(Self.message(request(r, DchFrame.addClipboardHistory, ["nope": 1])).contains("malformed addClipboardHistory"))
    }

    /// An item older than every entry a full history keeps is evicted on insert: skipped
    /// "too_old", and an upload's received file goes with it.
    func testAnItemOlderThanAFullHistoryIsSkippedTooOld() {
        defer { Preferences.defaults.removeObject(forKey: "clipboardHistoryMaxItems") }
        Preferences.clipboardHistoryMaxItems = 10
        let r = rig()
        for i in 0..<10 { r.store.addRemote(id: UUID(), date: Date(), source: "iPhone", sha256: "\(i)", .text("t\(i)")) }
        let old = Date(timeIntervalSince1970: 0), id = UUID()
        let f = request(r, DchFrame.addClipboardHistory, ["items": [["id": id.uuidString, "date": DchClipboardOps.wireDate(old),
                                                                     "kind": "text", "text": "ancient"]]])
        XCTAssertEqual(skipped(f), [["id": id.uuidString, "reason": "too_old"]])
        let body = Self.bytes(5), fid = UUID()
        handle(r, DchFrame.clipboardUpload, header(body, id: fid, kind: "file", date: old, name: "old.txt"))
        feed(r, body)
        XCTAssertEqual(skipped(final(r, 2)), [["id": fid.uuidString, "reason": "too_old"]])
        XCTAssertEqual(dir(r.received), [], "the received file goes with it")
        XCTAssertEqual(r.store.items.count, 10)
        XCTAssertTrue(r.store.receiving.isEmpty)
    }

    // MARK: - putClipboardText 0x17

    func testPutClipboardTextSetsTheLivePasteboard() {
        let r = rig()
        defer { Pasteboard.general.clearContents() }
        handle(r, DchFrame.putClipboardText, ["text": "send to Mac now"])
        XCTAssertEqual(all(r), [DchFrame.encode(DchFrame.ok, [])], "acked at once, on the queue")
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "send to Mac now")
        handle(r, DchFrame.putClipboardText, ["text": 1])
        XCTAssertTrue(Self.message(all(r).last).contains("malformed putClipboardText"))
        XCTAssertTrue(r.store.items.isEmpty, "not history")
    }

    // MARK: - clipboardItem 0x16

    /// The data frames after clipboardItemResp, concatenated, and their sizes.
    private func pulled(_ r: Rig, from: Int = 0) -> (header: [String: Any], chunks: [Int], data: Data) {
        let frames = Array(all(r).dropFirst(from))
        let header = frames.first { Self.type($0) == DchFrame.clipboardItemResp }
        let data = frames.filter { Self.type($0) == DchFrame.data }.map(Self.payload)
        return (Self.object(header), data.map(\.count), data.reduce(Data(), +))
    }

    func testItemStreamsTextInMegabyteChunksAtExactBoundariesAndZeroBytes() throws {
        let r = rig()
        let mb = DchClipboardOps.chunk
        for (n, chunks) in [(mb, [mb]), (2 * mb + 1, [mb, mb, 1]), (0, [])] {
            let id = UUID(), body = Self.bytes(n), from = all(r).count
            r.store.addRemote(id: id, date: Date(timeIntervalSince1970: 5), source: "iPhone", sha256: "s\(n)",
                              .text(String(decoding: body, as: UTF8.self)))
            let f = request(r, DchFrame.clipboardItem, ["id": id.uuidString])
            XCTAssertEqual(f, DchFrame.encode(DchFrame.ok, []), "\(n)")
            let p = pulled(r, from: from)
            XCTAssertEqual(p.chunks, chunks, "\(n)")
            XCTAssertEqual(p.data, body)
            XCTAssertEqual(p.header["size"] as? Int, n)
            XCTAssertEqual(p.header["sha256"] as? String, ClipboardStore.sha256(body))
            XCTAssertEqual(p.header["id"] as? String, id.uuidString)
            XCTAssertEqual(p.header["kind"] as? String, "text")
            XCTAssertEqual(p.header["source"] as? String, "iPhone")
            XCTAssertEqual(p.header["date"] as? String, DchClipboardOps.wireDate(Date(timeIntervalSince1970: 5)))
            XCTAssertEqual(p.header["mime"] as? String, "text/plain; charset=utf-8")
            XCTAssertEqual(Self.type(all(r)[from]), DchFrame.clipboardItemResp, "the header comes first")
        }
    }

    func testItemResumesFromAnOffsetAndTheShaCoversTheWholeItem() throws {
        let r = rig()
        let body = Self.bytes(2 * DchClipboardOps.chunk + 1), id = UUID()
        r.store.addRemote(id: id, date: Date(), source: "iPhone", sha256: "s", .text(String(decoding: body, as: UTF8.self)))
        let off = DchClipboardOps.chunk + 5
        var from = all(r).count
        XCTAssertEqual(request(r, DchFrame.clipboardItem, ["id": id.uuidString, "offset": off]), DchFrame.encode(DchFrame.ok, []))
        var p = pulled(r, from: from)
        XCTAssertEqual(p.data, body.subdata(in: off..<body.count))
        XCTAssertEqual(p.chunks, [body.count - off], "chunks count from the offset")
        XCTAssertEqual(p.header["sha256"] as? String, ClipboardStore.sha256(body))
        XCTAssertEqual(p.header["size"] as? Int, body.count)
        from = all(r).count
        XCTAssertEqual(request(r, DchFrame.clipboardItem, ["id": id.uuidString, "offset": body.count]), DchFrame.encode(DchFrame.ok, []))
        p = pulled(r, from: from)
        XCTAssertEqual(p.chunks, [], "offset == size: the header, then ok")
        for bad: Any in [body.count + 1, -1, "1", true] {
            XCTAssertEqual(Self.message(request(r, DchFrame.clipboardItem, ["id": id.uuidString, "offset": bad])), "bad offset", "\(bad)")
        }
    }

    func testItemStreamsAFileEntryAndRefusesWhatItCannotServe() throws {
        let r = rig()
        let d = tempDir()
        let file = d.appendingPathComponent("notes.md"), body = Self.bytes(DchClipboardOps.chunk + 7)
        try body.write(to: file)
        r.store.addFile(file)
        let fid = try XCTUnwrap(r.store.items.first?.id)
        let from = all(r).count
        XCTAssertEqual(request(r, DchFrame.clipboardItem, ["id": fid.uuidString]), DchFrame.encode(DchFrame.ok, []))
        let p = pulled(r, from: from)
        XCTAssertEqual(p.data, body)
        XCTAssertEqual(p.header["name"] as? String, "notes.md")
        XCTAssertEqual(p.header["kind"] as? String, "file")
        XCTAssertEqual(p.header["sha256"] as? String, ClipboardStore.sha256(body))
        XCTAssertEqual(p.header["source"] as? String, "Mac")

        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(Self.message(request(r, DchFrame.clipboardItem, ["id": fid.uuidString])), "gone")
        let fifo = d.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        r.store.addFile(fifo)
        XCTAssertEqual(Self.message(request(r, DchFrame.clipboardItem, ["id": r.store.items[0].id.uuidString])), "not a regular file",
                       "a FIFO never blocks the reply")
        r.store.addOversizeText(byteCount: 200 << 20, preview: "huge")
        XCTAssertEqual(Self.message(request(r, DchFrame.clipboardItem, ["id": r.store.items[0].id.uuidString])), "not stored")
        XCTAssertEqual(Self.message(request(r, DchFrame.clipboardItem, ["id": UUID().uuidString])), "gone")
        XCTAssertTrue(Self.message(request(r, DchFrame.clipboardItem, ["id": "x"])).contains("malformed clipboardItem"))
        XCTAssertTrue(Self.message(request(r, DchFrame.clipboardItem, ["id": fid.uuidString, "x": 1])).contains("malformed clipboardItem"))
    }

    // MARK: - clipboardItem max_side (#707)

    /// A `type` image (PNG or JPEG): an opaque orange left half and, unless the format drops
    /// alpha, a fully clear right half.
    private static func image(_ w: Int, _ h: Int, _ type: UTType) -> Data {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dst)
        return out as Data
    }

    /// The alpha of the pixel at (x, y) from the top left, decoded from `data`.
    private static func alpha(_ data: Data, x: Int, y: Int) throws -> UInt8 {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let cg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let p = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        return p[y * cg.width * 4 + x * 4 + 3]
    }

    private func addImage(_ r: Rig, _ data: Data) -> UUID {
        let id = UUID()
        XCTAssertTrue(r.store.addRemote(id: id, date: Date(), source: "iPhone", sha256: id.uuidString, .image(data, width: 1, height: 1)))
        return id
    }

    /// One clipboardItem request's pull; its final reply must be ok.
    private func pull(_ r: Rig, _ o: [String: Any], file: StaticString = #filePath, line: UInt = #line)
        -> (header: [String: Any], chunks: [Int], data: Data) {
        let from = all(r).count
        XCTAssertEqual(request(r, DchFrame.clipboardItem, o, file: file, line: line), DchFrame.encode(DchFrame.ok, []), file: file, line: line)
        return pulled(r, from: from)
    }

    func testMaxSideDownsamplesPNGAndJPEGKeepingTheFormatAlphaAndAResumableStream() throws {
        let r = rig()
        for (type, w, h, want) in [(UTType.png, 3000, 1500, (1024, 512)), (.jpeg, 1200, 2400, (512, 1024))] {
            let original = Self.image(w, h, type), id = addImage(r, original)
            let n = r.lines.snapshot.count
            let p = pull(r, ["id": id.uuidString, "max_side": 1024])
            let px = try XCTUnwrap(DchClipboardUpload.pixels(p.data), "\(type)")
            XCTAssertEqual(px.0, want.0, "\(type): the long side is max_side, the aspect kept")
            XCTAssertEqual(px.1, want.1, "\(type)")
            let src = try XCTUnwrap(CGImageSourceCreateWithData(p.data as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(src) as String?, type.identifier, "the format is kept")
            XCTAssertEqual(p.header["mime"] as? String, type.preferredMIMEType)
            XCTAssertEqual(p.header["size"] as? Int, p.data.count, "size and sha256 describe the bytes sent")
            XCTAssertEqual(p.header["sha256"] as? String, ClipboardStore.sha256(p.data))
            XCTAssertEqual(r.lines.snapshot.dropFirst(n).count, 1)
            let line = r.lines.snapshot.last ?? ""
            XCTAssertTrue(line.hasPrefix("notice: clipboardItem: image, \(p.data.count) bytes from 0, max_side 1024, "
                + "\(original.count) to \(p.data.count) bytes, "), line)
            if type == .png {
                XCTAssertEqual(try Self.alpha(p.data, x: 10, y: 10), 255, "the opaque half stays opaque")
                XCTAssertEqual(try Self.alpha(p.data, x: 1014, y: 10), 0, "alpha is kept")
            }
            // A resumed pull gets the rest of the same bytes, under the same sha256.
            let off = p.data.count / 2
            let rest = pull(r, ["id": id.uuidString, "max_side": 1024, "offset": off])
            XCTAssertEqual(rest.data, p.data.subdata(in: off..<p.data.count), "\(type)")
            XCTAssertEqual(rest.header["sha256"] as? String, p.header["sha256"] as? String)
            XCTAssertEqual(Self.message(request(r, DchFrame.clipboardItem, ["id": id.uuidString, "max_side": 1024, "offset": p.data.count + 1])),
                           "bad offset", "the offset bound is the downsampled size")
        }
    }

    func testMaxSideKeepsAnOriginalAlreadyWithinItByteForByte() {
        let r = rig()
        for (original, side) in [(Self.image(1024, 600, .png), 1024), (Self.image(300, 200, .jpeg), 1024), (Self.image(40, 1024, .png), 1024)] {
            let id = addImage(r, original)
            let p = pull(r, ["id": id.uuidString, "max_side": side])
            XCTAssertEqual(p.data, original, "a long side of at most max_side comes back unchanged")
            XCTAssertEqual(p.header["sha256"] as? String, ClipboardStore.sha256(original))
            XCTAssertTrue(r.lines.snapshot.last?.contains("max_side \(side), \(original.count) to \(original.count) bytes, ") == true,
                          r.lines.snapshot.last ?? "")
        }
    }

    /// QA #524 LOW-1: a q0.3 JPEG just over max_side re-encodes larger at 0.85, so it goes as is.
    func testAReEncodeNoSmallerThanTheOriginalSendsTheOriginal() {
        let w = 1100, h = 733
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var seed: UInt32 = 7   // fixed noise: detail a low quality throws away
        for y in stride(from: 0, to: h, by: 4) {
            for x in stride(from: 0, to: w, by: 4) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                ctx.setFillColor(CGColor(red: CGFloat(seed >> 24) / 255, green: CGFloat((seed >> 16) & 255) / 255,
                                         blue: CGFloat((seed >> 8) & 255) / 255, alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 4, height: 4))
            }
        }
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.3] as CFDictionary)
        CGImageDestinationFinalize(dst)
        let original = out as Data
        let r = rig(), id = addImage(r, original)
        let p = pull(r, ["id": id.uuidString, "max_side": 1024])
        XCTAssertEqual(p.data, original, "a re-encode that would not shrink the clip sends the original")
        XCTAssertEqual(p.header["sha256"] as? String, ClipboardStore.sha256(original))
    }

    func testAnAbsentOrInvalidMaxSideSendsTheOriginal() throws {
        let r = rig()
        let original = Self.image(2000, 1000, .png), id = addImage(r, original)
        let bad: [Any?] = [nil, 0, -5, 1.5, "1024", true, NSNull(), [1024], ["px": 1024]]
        for v in bad {
            var o: [String: Any] = ["id": id.uuidString]
            if let v { o["max_side"] = v }
            let p = pull(r, o)
            XCTAssertEqual(p.data, original, "\(String(describing: v))")
            XCTAssertEqual(p.header["size"] as? Int, original.count)
            XCTAssertFalse(r.lines.snapshot.last?.contains("max_side") ?? true, "\(String(describing: v)): logged as a plain pull")
        }
        // An animated image keeps its frames: the original, never its first frame alone.
        let gif = NSMutableData(), frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(
            try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil)), 0, nil))
        let dst = try XCTUnwrap(CGImageDestinationCreateWithData(gif, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationAddImage(dst, frame, nil)
        CGImageDestinationAddImage(dst, frame, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        XCTAssertEqual(pull(r, ["id": addImage(r, gif as Data).uuidString, "max_side": 1024]).data, gif as Data)
        // A file entry streams its file as is: max_side is for image clips.
        let d = tempDir(), file = d.appendingPathComponent("photo.png")
        try original.write(to: file)
        r.store.addFile(file)
        let fid = try XCTUnwrap(r.store.items.first?.id)
        XCTAssertEqual(pull(r, ["id": fid.uuidString, "max_side": 16]).data, original)
        XCTAssertTrue(r.lines.snapshot.last?.contains("max_side 16, \(original.count) to \(original.count) bytes") == true)
    }

    func testATextClipIgnoresMaxSide() {
        let r = rig()
        let id = UUID(), body = Self.bytes(5000)
        r.store.addRemote(id: id, date: Date(), source: "iPhone", sha256: "t", .text(String(decoding: body, as: UTF8.self)))
        let p = pull(r, ["id": id.uuidString, "max_side": 1])
        XCTAssertEqual(p.data, body)
        XCTAssertEqual(p.header["mime"] as? String, "text/plain; charset=utf-8")
        XCTAssertTrue(r.lines.snapshot.last?.hasPrefix("notice: clipboardItem: text, 5000 bytes from 0, max_side 1, 5000 to 5000 bytes, ") == true,
                      r.lines.snapshot.last ?? "")
    }

    func testItemStreamStopsWhenTheConnectionCloses() {
        let r = rig()
        let id = UUID(), body = Self.bytes(3 * DchClipboardOps.chunk)
        r.store.addRemote(id: id, date: Date(), source: "iPhone", sha256: "s", .text(String(decoding: body, as: UTF8.self)))
        let conn = r.conn, q = r.queue
        r.conn.sendOverride = { f in
            r.frames.lock.withLock { r.frames.all.append(f) }
            if f.first == DchFrame.data { q.async { conn.close() } }   // the phone hangs up after one chunk
        }
        handle(r, DchFrame.clipboardItem, ["id": id.uuidString])
        XCTAssertTrue(spin { !r.queue.sync { r.conn.inFlight } })
        XCTAssertLessThanOrEqual(all(r).filter { $0.first == DchFrame.data }.count, 2, "no more chunks once closed")
        XCTAssertTrue(finals(r).isEmpty, "the reply to a closed connection is dropped")
    }

    // MARK: - clipboardUpload 0x23

    func testUploadedTextIsSealedIntoTheStoreWithItsReceivingStateMeanwhile() throws {
        let r = rig()
        let body = Self.bytes(2 * DchClipboardOps.chunk + 1), id = UUID(), t = Date(timeIntervalSince1970: 1_750_000_000)
        var changes = 0
        let sub = r.store.objectWillChange.sink { changes += 1 }
        defer { sub.cancel() }
        handle(r, DchFrame.clipboardUpload, header(body, id: id, date: t))
        feed(r, body, to: DchClipboardOps.chunk)
        XCTAssertTrue(spin { r.store.receiving[id]?.bytes == DchClipboardOps.chunk })
        XCTAssertEqual(r.store.receiving[id], ClipboardReceiving(id: id, kind: .text, createdAt: t, name: nil, size: body.count,
                                                                 bytes: DchClipboardOps.chunk))
        XCTAssertGreaterThan(changes, 0, "receiving is observable")
        XCTAssertNil(r.store.item(id), "not in history until complete")
        XCTAssertTrue(finals(r).isEmpty)
        feed(r, body, from: DchClipboardOps.chunk)
        let f = final(r)
        XCTAssertEqual(added(f), [id.uuidString])
        XCTAssertTrue(r.store.receiving.isEmpty)
        let it = try XCTUnwrap(r.store.item(id))
        XCTAssertEqual(it.source, "iPhone")
        XCTAssertEqual(it.sha256, ClipboardStore.sha256(body))
        XCTAssertEqual(it.createdAt, t)
        XCTAssertEqual(r.store.text(for: it), String(decoding: body, as: UTF8.self))
        let blob = try Data(contentsOf: r.store.dir.appendingPathComponent(try XCTUnwrap(it.blobFile)))
        XCTAssertNil(blob.range(of: body.prefix(64)), "sealed: no plaintext in the store dir")
        XCTAssertEqual(dir(r.received), [], "in-memory sizes never touch the received-files folder")
        XCTAssertEqual(dir(r.store.dir).filter { $0.hasSuffix(".part") }, [])
    }

    /// Past the in-memory limit a text is a file: written to the .part file as each chunk
    /// arrives (bytes on disk before the end, not held whole), renamed Finder-style.
    func testUploadOverTheMemoryLimitStreamsToAFileAndDedupesItsName() throws {
        let r = rig(memoryMax: 10)
        let body = Self.bytes(3 * DchClipboardOps.chunk), id = UUID()
        handle(r, DchFrame.clipboardUpload, header(body, id: id, name: "notes.txt"))
        feed(r, body, to: 2 * DchClipboardOps.chunk)
        let part = r.received.appendingPathComponent(".prosper-\(id.uuidString).part")
        XCTAssertTrue(spin { r.store.receiving[id]?.bytes == 2 * DchClipboardOps.chunk })
        XCTAssertEqual((try? FileManager.default.attributesOfItem(atPath: part.path))?[.size] as? Int, 2 * DchClipboardOps.chunk,
                       "each chunk is on disk once taken")
        XCTAssertEqual(r.store.receiving[id]?.name, "notes.txt")
        feed(r, body, from: 2 * DchClipboardOps.chunk)
        XCTAssertEqual(added(final(r)), [id.uuidString])
        XCTAssertEqual(dir(r.received), ["notes.txt"])
        XCTAssertEqual(try Data(contentsOf: r.received.appendingPathComponent("notes.txt")), body)
        let it = try XCTUnwrap(r.store.item(id))
        XCTAssertEqual(it.kind, .file)
        XCTAssertEqual(it.sourcePath, r.received.appendingPathComponent("notes.txt").path)
        XCTAssertEqual(it.source, "iPhone")
        XCTAssertEqual(it.byteCount, body.count)
        XCTAssertNil(it.blobFile)

        // The connection takes the next upload once that one has replied.
        let other = Self.bytes(20, seed: 3), id2 = UUID()
        handle(r, DchFrame.clipboardUpload, header(other, id: id2, kind: "file", name: "notes.txt"))
        feed(r, other)
        XCTAssertEqual(added(final(r, 2)), [id2.uuidString])
        XCTAssertEqual(dir(r.received), ["notes 2.txt", "notes.txt"], "Finder-style: name 2.ext")
        XCTAssertEqual(r.store.item(id2)?.fileName, "notes 2.txt")
        XCTAssertEqual(try Data(contentsOf: r.received.appendingPathComponent("notes.txt")), body, "never over the first")
    }

    func testASecondUploadMidStreamIsBusyAndTheFirstCarriesOn() {
        let r = rig()
        let body = Self.bytes(10), id = UUID()
        handle(r, DchFrame.clipboardUpload, header(body, id: id))
        feed(r, body, to: 4)
        XCTAssertTrue(spin { r.store.receiving[id]?.bytes == 4 })
        XCTAssertEqual(Self.message(request(r, DchFrame.clipboardUpload, header(Data("x".utf8)))), "busy with an earlier request")
        XCTAssertEqual(Self.message(request(r, DchFrame.clipboardList)), "busy with an earlier request")
        feed(r, body, from: 4)
        XCTAssertEqual(added(final(r, 3)), [id.uuidString])
        XCTAssertEqual(r.store.text(for: r.store.item(id)!), String(decoding: body, as: UTF8.self))
    }

    func testMemoryLimitIsInclusive() {
        let r = rig(memoryMax: 10)
        let ten = Self.bytes(10), id = UUID()
        handle(r, DchFrame.clipboardUpload, header(ten, id: id))
        feed(r, ten)
        XCTAssertEqual(added(final(r)), [id.uuidString])
        XCTAssertEqual(r.store.item(id)?.kind, .text, "at the limit: in memory, sealed")
        XCTAssertEqual(dir(r.received), [])
        let eleven = Self.bytes(11, seed: 1), id2 = UUID()
        handle(r, DchFrame.clipboardUpload, header(eleven, id: id2))
        feed(r, eleven)
        XCTAssertEqual(added(final(r, 2)), [id2.uuidString])
        XCTAssertEqual(r.store.item(id2)?.kind, .file, "one byte past: a file")
        XCTAssertEqual(dir(r.received), ["iPhone Clipboard.txt"])
    }

    func testZeroByteUploadCompletesOnTheHeader() throws {
        let r = rig()
        let id = UUID()
        handle(r, DchFrame.clipboardUpload, header(Data(), id: id, kind: "file", name: "empty"))
        XCTAssertEqual(added(final(r)), [id.uuidString])
        XCTAssertEqual(dir(r.received), ["empty"])
        XCTAssertEqual(try Data(contentsOf: r.received.appendingPathComponent("empty")), Data())
        XCTAssertEqual(r.store.item(id)?.sha256, ClipboardStore.sha256(Data()))
    }

    func testHashMismatchShortAndLongStreamsAreRefusedAndLeaveNothing() {
        let body = Self.bytes(DchClipboardOps.chunk + 3)
        let cases: [(String, (Rig, UUID) -> Void, String)] = [
            ("hash", { r, id in self.handle(r, DchFrame.clipboardUpload, self.header(body, id: id, kind: "file", sha: String(repeating: "0", count: 64))); self.feed(r, body) }, "hash mismatch"),
            ("short", { r, id in self.handle(r, DchFrame.clipboardUpload, self.header(body, id: id, kind: "file")); self.feed(r, body, to: 10); self.handle(r, DchFrame.data, raw: Data()) }, "short"),
            ("long", { r, id in self.handle(r, DchFrame.clipboardUpload, self.header(body, id: id, kind: "file")); self.feed(r, body + Data("x".utf8)) }, "too long"),
            ("memhash", { r, id in self.handle(r, DchFrame.clipboardUpload, self.header(body, id: id, sha: String(repeating: "a", count: 64))); self.feed(r, body) }, "hash mismatch"),
        ]
        for (label, run, message) in cases {
            let r = rig(label: label)
            let id = UUID()
            run(r, id)
            let f = final(r)
            XCTAssertEqual(f.map(Self.type), DchFrame.error, label)
            XCTAssertEqual(Self.message(f), message, label)
            XCTAssertEqual(dir(r.received), [], "\(label): the partial file is gone")
            XCTAssertTrue(r.store.receiving.isEmpty, label)
            XCTAssertTrue(r.store.items.isEmpty, label)
            XCTAssertFalse(r.queue.sync { r.conn.inFlight }, label)
        }
    }

    func testCancelOrADroppedConnectionMidStreamRemovesTheRowAndThePartFile() {
        for viaStore in [true, false] {
            let r = rig(memoryMax: 10, label: viaStore ? "cancel" : "drop")
            let body = Self.bytes(2 * DchClipboardOps.chunk), id = UUID()
            handle(r, DchFrame.clipboardUpload, header(body, id: id, name: "big.bin"))
            feed(r, body, to: DchClipboardOps.chunk)
            XCTAssertTrue(spin { r.store.receiving[id]?.bytes == DchClipboardOps.chunk })
            XCTAssertEqual(dir(r.received), [".prosper-\(id.uuidString).part"])
            if viaStore { r.store.cancel(id) } else { r.queue.sync { r.conn.close() } }
            XCTAssertTrue(spin { r.frames.lock.withLock { r.frames.closed } == 1 }, "the connection closes")
            XCTAssertTrue(spin { self.dir(r.received).isEmpty }, "the partial file is gone")
            XCTAssertTrue(spin { r.store.receiving.isEmpty }, "the row is gone")
            feed(r, body, from: DchClipboardOps.chunk)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(r.store.items.isEmpty)
            XCTAssertEqual(dir(r.received), [])
        }
    }

    func testLiveSetsThePasteboardOnlyAfterCompletion() throws {
        defer { Pasteboard.general.clearContents() }
        let r = rig()
        // The app's monitor, polling this store, in step with the pasteboard (an empty one
        // records nothing), as it is in the app before any upload.
        let monitor = ClipboardMonitor.shared, saved = monitor.store
        defer { monitor.store = saved }
        monitor.store = { r.store }
        Pasteboard.general.clearContents()
        monitor.poll(Pasteboard.general)
        // Dated before the newest entry, so the monitor's own "same as the newest" check
        // would not stop a second copy; only ignoreHistory does.
        let newer = UUID()
        r.store.addRemote(id: newer, date: Date(), source: "iPhone", sha256: "n", .text("newer"))
        let body = Self.bytes(DchClipboardOps.chunk + 9), id = UUID()
        let count = Pasteboard.general.changeCount
        handle(r, DchFrame.clipboardUpload, header(body, id: id, date: Date(timeIntervalSince1970: 1_000), live: true))
        feed(r, body, to: DchClipboardOps.chunk)
        XCTAssertTrue(spin { r.store.receiving[id]?.bytes == DchClipboardOps.chunk })
        XCTAssertEqual(Pasteboard.general.changeCount, count, "nothing live while arriving")
        feed(r, body, from: DchClipboardOps.chunk)
        XCTAssertEqual(added(final(r)), [id.uuidString])
        XCTAssertEqual(Pasteboard.general.string(forType: .string), String(decoding: body, as: UTF8.self))
        // The monitor's next poll records no second, "Mac" copy of that live write.
        monitor.poll(Pasteboard.general)
        XCTAssertEqual(r.store.items.map(\.id), [newer, id])
        // Control: the same write by anyone else is recorded.
        r.store.copyToPasteboard(r.store.item(id)!)
        monitor.poll(Pasteboard.general)
        XCTAssertEqual(r.store.items.count, 3, "the control write is recorded")

        let img = Self.png(4, 3), iid = UUID()
        let s = rig(label: "image")
        handle(s, DchFrame.clipboardUpload, header(img, id: iid, kind: "image", live: true))
        feed(s, img)
        XCTAssertEqual(added(final(s)), [iid.uuidString])
        XCTAssertEqual(s.store.item(iid)?.preview, "Image 4×3")
        XCTAssertNotNil(Pasteboard.general.data(forType: .png), "an image goes live as PNG")

        let f = rig(memoryMax: 1, label: "file")
        let fid = UUID()
        handle(f, DchFrame.clipboardUpload, header(body, id: fid, kind: "file", name: "a.bin", live: true))
        feed(f, body)
        XCTAssertEqual(added(final(f)), [fid.uuidString])
        let urls = Pasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(urls?.first?.path, f.received.appendingPathComponent("a.bin").path, "a file goes live as its URL")
    }

    func testNoSpaceRefusesAnUploadThatWouldLeaveUnder5GB() {
        let body = Self.bytes(100)
        let tight = rig(free: DchClipboardOps.minFreeAfter + 99, label: "tight")
        let id = UUID()
        handle(tight, DchFrame.clipboardUpload, header(body, id: id, kind: "file"))
        feed(tight, body)
        let f = final(tight)
        XCTAssertEqual(skipped(f), [["id": id.uuidString, "reason": "no_space"]])
        XCTAssertEqual(dir(tight.received), [])
        XCTAssertTrue(tight.store.receiving.isEmpty)
        XCTAssertTrue(tight.store.items.isEmpty)
        let enough = rig(free: DchClipboardOps.minFreeAfter + 100, label: "enough")
        handle(enough, DchFrame.clipboardUpload, header(body, id: id, kind: "file"))
        feed(enough, body)
        XCTAssertEqual(added(final(enough)), [id.uuidString], "exactly 5 GB left is allowed")
        XCTAssertEqual(DchClipboardOps.minFreeAfter, 5 << 30)
    }

    /// #1067: a content duplicate is decided once the Mac's own hash of the bytes matches, not on
    /// the header's claim; then the newest date wins and nothing new is stored.
    func testDuplicateUploadIsSkippedOnceItsBytesHashAndTheNewestDateWins() {
        let r = rig()
        let body = Data("same".utf8), kept = UUID(), t = Date(timeIntervalSince1970: 1_700_000_000)
        r.store.addRemote(id: kept, date: t, source: "iPhone", sha256: ClipboardStore.sha256(body), .text("same"))
        let id = UUID()
        handle(r, DchFrame.clipboardUpload, header(body, id: id, date: t + 60))
        XCTAssertTrue(spin { r.store.receiving[id] != nil }, "the header alone is not a duplicate")
        XCTAssertTrue(finals(r).isEmpty)
        XCTAssertEqual(r.store.item(kept)?.createdAt, t, "nothing moves on a claim")
        feed(r, body)
        XCTAssertEqual(skipped(final(r)), [["id": id.uuidString, "reason": "duplicate"]])
        XCTAssertEqual(r.store.items.map(\.id), [kept])
        XCTAssertEqual(r.store.item(kept)?.createdAt, t + 60)
        XCTAssertEqual(blobs(r).count, 1, "the duplicate stored nothing: \(blobs(r))")
        XCTAssertTrue(r.store.receiving.isEmpty)
        let s = rig(label: "older")
        s.store.addRemote(id: kept, date: t, source: "iPhone", sha256: ClipboardStore.sha256(body), .text("same"))
        handle(s, DchFrame.clipboardUpload, header(body, date: t - 60))
        feed(s, body)
        XCTAssertEqual(skipped(final(s)).first?["reason"], "duplicate")
        XCTAssertEqual(s.store.item(kept)?.createdAt, t)
    }

    /// #1067 item 4: a header whose sha256 is a kept item's, over other bytes, moves nothing and
    /// sets nothing live: the bytes do not hash to it, so it ends in "hash mismatch".
    func testAHeaderClaimingAKeptHashIsNotTrusted() {
        defer { Pasteboard.general.clearContents() }
        let r = rig()
        let kept = UUID(), t = Date(timeIntervalSince1970: 1_700_000_000), claim = ClipboardStore.sha256(Data("same".utf8))
        r.store.addRemote(id: kept, date: t, source: "iPhone", sha256: claim, .text("same"))
        let count = Pasteboard.general.changeCount
        let other = Data("not the same".utf8), id = UUID()
        handle(r, DchFrame.clipboardUpload, header(other, id: id, date: t + 60, live: true, sha: claim))
        XCTAssertTrue(spin { r.store.receiving[id] != nil }, "no early duplicate on a claim")
        XCTAssertEqual(r.store.item(kept)?.createdAt, t)
        XCTAssertEqual(Pasteboard.general.changeCount, count, "nothing live on a claim")
        feed(r, other)
        XCTAssertEqual(Self.message(final(r)), "hash mismatch")
        XCTAssertEqual(r.store.items.map(\.id), [kept])
        XCTAssertEqual(r.store.item(kept)?.createdAt, t, "the kept item is not re-dated")
        XCTAssertEqual(Pasteboard.general.changeCount, count)
        XCTAssertTrue(r.store.receiving.isEmpty)
    }

    /// #1067 items 1 and 2: a verified duplicate is decided before its seal (in a store folder no
    /// file can be written to, it is still "duplicate", where a new item fails to store), and a
    /// live one goes on the pasteboard from the bytes just received: no blob read at all, on main
    /// or off. The upload runs on its own queue; main only serves the hops.
    func testAVerifiedDuplicateUploadIsNeverSealedAndGoesLiveFromItsOwnBytes() throws {
        defer { Pasteboard.general.clearContents() }
        let reads = Lines(), r = rig(reads: reads)
        let text = "same words \(UUID())", body = Data(text.utf8), kept = UUID(), t = Date(timeIntervalSince1970: 1_700_000_000)
        r.store.addRemote(id: kept, date: t, source: "iPhone", sha256: ClipboardStore.sha256(body), .text(text))
        let fm = FileManager.default
        try XCTSkipIf(geteuid() == 0, "running as root: 0o555 permissions do not deny the write")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: r.store.dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: r.store.dir.path) }
        let fresh = Self.bytes(9, seed: 4)
        handle(r, DchFrame.clipboardUpload, header(fresh))
        feed(r, fresh)
        XCTAssertEqual(Self.message(final(r)), "cannot store the item", "control: this folder refuses a seal")
        Pasteboard.general.clearContents()
        let id = UUID()
        handle(r, DchFrame.clipboardUpload, header(body, id: id, date: t - 60, live: true))
        feed(r, body)
        XCTAssertEqual(skipped(final(r, 2)), [["id": id.uuidString, "reason": "duplicate"]], "decided before any seal")
        XCTAssertEqual(Pasteboard.general.string(forType: .string), text, "live, from the received bytes")
        XCTAssertEqual(reads.snapshot, [], "the kept blob was never read")
        XCTAssertEqual(r.store.items.map(\.id), [kept])
        XCTAssertTrue(r.store.receiving.isEmpty)
    }

    /// #1067 item 1: the same id sent again, live, puts the kept item on the pasteboard; its blob is
    /// read and opened on the upload's queue, never on main (text and image).
    func testALiveReSendOfAKeptIdReadsItsBlobOffMain() {
        defer { Pasteboard.general.clearContents() }
        let reads = Lines(), r = rig(reads: reads)
        let text = "again words \(UUID())", tid = UUID(), img = Self.png(6, 5), iid = UUID()
        r.store.addRemote(id: tid, date: Date(), source: "iPhone", sha256: ClipboardStore.sha256(Data(text.utf8)), .text(text))
        r.store.addRemote(id: iid, date: Date(), source: "iPhone", sha256: ClipboardStore.sha256(img), .image(img, width: 6, height: 5))
        Pasteboard.general.clearContents()
        handle(r, DchFrame.clipboardUpload, header(Data(text.utf8), id: tid, live: true))
        XCTAssertEqual(skipped(final(r)), [["id": tid.uuidString, "reason": "duplicate"]], "on the header: the same id")
        XCTAssertEqual(Pasteboard.general.string(forType: .string), text)
        XCTAssertEqual(reads.snapshot, ["off"], "one read, off main")
        Pasteboard.general.clearContents()
        let p = peer(r)
        handle(p, DchFrame.clipboardUpload, header(img, id: iid, kind: "image", live: true))
        XCTAssertEqual(skipped(final(p)), [["id": iid.uuidString, "reason": "duplicate"]])
        XCTAssertNotNil(Pasteboard.general.data(forType: .png), "the kept image goes live")
        XCTAssertEqual(reads.snapshot, ["off", "off"], "its blob read off main too")
    }

    /// #1067 r2: the same id sent again live, its row deleted while its blob is read on q: hop 2 finds no
    /// row, so the pasteboard is untouched and the reply is still "duplicate".
    func testALiveReSendWhoseRowIsDeletedDuringTheReadNeverGoesLive() {
        defer { Pasteboard.general.clearContents() }
        let box = StoreBox()
        let r = rig(onRead: { @Sendable name in
            // Delete the row, keep the bytes so the read still has them.
            let body: @Sendable () -> Void = {
                MainActor.assumeIsolated {
                    guard let s = box.store, let it = s.items.first(where: { $0.blobFile == name }) else { return }
                    let url = s.dir.appending(path: name), bytes = try? Data(contentsOf: url)
                    s.delete(it)
                    try? bytes?.write(to: url)
                }
            }
            // On q: hop to main, which the test spins in final(); never sync onto main from main.
            if Thread.isMainThread { body() } else { DispatchQueue.main.sync(execute: body) }
        })
        box.store = r.store
        let text = "deleted meanwhile \(UUID())", tid = UUID()
        r.store.addRemote(id: tid, date: Date(), source: "iPhone", sha256: ClipboardStore.sha256(Data(text.utf8)), .text(text))
        let blob = r.store.item(tid)?.blobFile
        Pasteboard.general.clearContents()
        let before = Pasteboard.general.changeCount
        handle(r, DchFrame.clipboardUpload, header(Data(text.utf8), id: tid, live: true))
        XCTAssertEqual(skipped(final(r)), [["id": tid.uuidString, "reason": "duplicate"]])
        XCTAssertNil(r.store.item(tid), "the row was deleted during the read")
        XCTAssertTrue(blob.map { FileManager.default.fileExists(atPath: r.store.dir.appending(path: $0).path) } ?? false,
                      "control: the read had its bytes")
        XCTAssertEqual(Pasteboard.general.changeCount, before, "a deleted row never goes live")
        XCTAssertNil(Pasteboard.general.string(forType: .string))
    }

    /// #1067 item 2: a re-sent 0x22 batch is decided before any seal: in a store folder no file can
    /// be written to, every item is still "duplicate" (by id, or by content under a new id).
    func testAReSentBatchIsDecidedBeforeAnySeal() throws {
        let r = rig()
        let t = Date(timeIntervalSince1970: 1_700_000_000), ids = (0..<3).map { _ in UUID() }
        func item(_ id: UUID, _ i: Int, date: Date = t) -> [String: Any] {
            ["id": id.uuidString, "date": DchClipboardOps.wireDate(date), "kind": "text", "text": "batch \(i)", "source": "iPhone"]
        }
        let batch = ids.enumerated().map { item($1, $0) }
        XCTAssertEqual(added(request(r, DchFrame.addClipboardHistory, ["items": batch])).count, 3)
        let fm = FileManager.default
        try XCTSkipIf(geteuid() == 0, "running as root: 0o555 permissions do not deny the write")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: r.store.dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: r.store.dir.path) }
        let again = request(r, DchFrame.addClipboardHistory, ["items": batch + [item(UUID(), 1, date: t - 60), item(UUID(), 9)]])
        XCTAssertEqual(skipped(again).map { $0["reason"] ?? "" }, ["duplicate", "duplicate", "duplicate", "duplicate", "write_failed"],
                       "only the new item reaches a seal (control: this folder refuses it)")
        XCTAssertEqual(r.store.items.count, 3)
    }

    func testImagesWithinAndBeyondThePixelLimitAndBadImages() throws {
        let img = Self.png(5, 4)
        let r = rig(maxPixels: 19)
        let id = UUID()
        handle(r, DchFrame.clipboardUpload, header(img, id: id, kind: "image", name: "photo.png"))
        feed(r, img)
        XCTAssertEqual(added(final(r)), [id.uuidString])
        XCTAssertEqual(r.store.item(id)?.kind, .file, "past the pixel limit an image is a file")
        XCTAssertEqual(dir(r.received), ["photo.png"])
        XCTAssertEqual(try Data(contentsOf: r.received.appendingPathComponent("photo.png")), img)

        let ok = rig(maxPixels: 20, label: "within")
        handle(ok, DchFrame.clipboardUpload, header(img, id: id, kind: "image"))
        feed(ok, img)
        XCTAssertEqual(added(final(ok)), [id.uuidString])
        XCTAssertEqual(ok.store.item(id)?.kind, .image)
        XCTAssertEqual(ok.store.imageData(for: ok.store.item(id)!), img)
        XCTAssertEqual(dir(ok.received), [])

        let bad = rig(label: "bad")
        let junk = Data("not an image".utf8)
        handle(bad, DchFrame.clipboardUpload, header(junk, id: id, kind: "image"))
        feed(bad, junk)
        XCTAssertEqual(skipped(final(bad)), [["id": id.uuidString, "reason": "bad_item"]])
        XCTAssertTrue(bad.store.items.isEmpty)
        XCTAssertTrue(bad.store.receiving.isEmpty)
    }

    func testMalformedUploadHeadersAndReceivedFileNames() {
        let good = header(Data("x".utf8))
        let bads: [[String: Any]] = [
            [:], good.merging(["kind": "link"]) { $1 }, good.merging(["size": -1]) { $1 }, good.merging(["sha256": "zz"]) { $1 },
            good.merging(["source": "Mac"]) { $1 }, good.merging(["live": 1]) { $1 }, good.merging(["date": "now"]) { $1 },
            good.merging(["id": "x"]) { $1 }, good.merging(["name": 3]) { $1 },
        ]
        for (i, b) in bads.enumerated() {
            let c = rig(label: "bad\(i)")
            let f = request(c, DchFrame.clipboardUpload, b)
            XCTAssertTrue(Self.message(f).hasPrefix("malformed clipboardUpload"), "\(b)")
        }
        func name(_ n: String?, kind: ClipboardKind = .file, mime: String? = nil) -> String {
            DchClipboardOps.fileName(DchClipboardOps.Upload(id: UUID(), date: Date(), kind: kind, size: 0, sha256: "", name: n, mime: mime, live: false))
        }
        XCTAssertEqual(name("../../etc/passwd"), "-..-etc-passwd")
        XCTAssertEqual(name(".hidden"), "hidden")
        XCTAssertEqual(name("a/b:c"), "a-b-c")
        XCTAssertEqual(name(nil, kind: .text), "iPhone Clipboard.txt")
        XCTAssertEqual(name("  ", kind: .image, mime: "image/jpeg"), "iPhone Clipboard.jpeg")
        XCTAssertEqual(name(nil), "iPhone Clipboard")
        XCTAssertEqual(DchClipboardOps.candidate("a.tar", 3), "a 3.tar")
        XCTAssertEqual(DchClipboardOps.candidate("README", 2), "README 2")
        XCTAssertEqual(DchClipboardOps.candidate("README", 1), "README")
    }

    /// Unstubbed: no received-files folder under XCTest, so a file upload is refused and
    /// nothing is written to the real ~/Downloads.
    func testDefaultReceivedFolderIsNoneUnderXCTest() {
        XCTAssertNil(DchClipboardOps().receivedDir())
        let r = rig()
        r.conn.clipboard.receivedDir = DchClipboardOps().receivedDir
        handle(r, DchFrame.clipboardUpload, header(Data("x".utf8), kind: "file"))
        XCTAssertEqual(Self.message(final(r)), "no folder for received files")
    }

    // MARK: - Fix round 1 (QA #493)

    /// Raw socket bytes through DchConnection.ingest, in `piece`-sized reads.
    private func ingest(_ r: Rig, _ bytes: Data, piece: Int = 64 << 10) {
        var at = 0
        while at < bytes.count {
            let d = bytes.subdata(in: at..<min(at + piece, bytes.count))
            r.queue.sync { r.conn.ingest(d) }
            at += d.count
        }
    }

    private static func lengthPrefix(_ type: UInt8, _ n: Int) -> Data {
        var d = Data([type]), be = UInt32(n).bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        return d
    }

    /// An RGB noise PNG: incompressible, so 2410 x 2410 is past 16 MiB, like a 4032 px photo.
    private static func noisePNG(_ w: Int, _ h: Int) -> Data {
        var px = Data(count: w * h * 4)
        px.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                         provider: CGDataProvider(data: px as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, cg, nil)
        CGImageDestinationFinalize(dst)
        return out as Data
    }

    private func blobs(_ r: Rig) -> [String] { dir(r.store.dir).filter { $0 != "index.json" } }

    /// F1: the shipped phone sends a pasted photo as ONE putClipboard frame, full size, on the
    /// attached connection, sync on or off. A 17 MB PNG read off the socket in pieces is set
    /// on the pasteboard and acked; the connection stays.
    func testAPutClipboardFramePastEightMegabytesIsSetAndAcked() {
        defer { Pasteboard.general.clearContents() }
        let png = Self.noisePNG(2410, 2410)
        XCTAssertGreaterThan(png.count, 16 << 20)
        let frame = DchFrame.encode(DchFrame.putClipboard, [UInt8](png))
        for on in [true, false] {
            let r = rig(on: on, label: "sync\(on)")
            Pasteboard.general.clearContents()
            ingest(r, frame)
            XCTAssertEqual(all(r), [DchFrame.encode(DchFrame.ok, [])], "sync \(on)")
            XCTAssertEqual(r.frames.lock.withLock { r.frames.closed }, 0, "sync \(on)")
            XCTAssertEqual(Pasteboard.general.data(forType: .png), png, "sync \(on)")
        }
    }

    /// The receive bound is a 256 MiB garbage guard on every frame type: a 2^31 length closes
    /// with "frame too large", a length at the bound waits for its bytes, and a big data frame
    /// with no pty and no upload is dropped with the connection kept.
    func testOnlyALengthPastTheRequestBoundClosesTheConnection() throws {
        XCTAssertEqual(DchFrame.maxRequestFrame, 256 << 20)
        XCTAssertEqual(DchFrame.maxFrame, 8 << 20, "the Mac's own sends stay within the phone's maxFrame")
        for (label, type, n) in [("2^31", DchFrame.putClipboard, 1 << 31), ("past", DchFrame.data, DchFrame.maxRequestFrame + 1)] {
            let r = rig(label: label)
            ingest(r, Self.lengthPrefix(type, n))
            XCTAssertEqual(all(r).map(Self.type), [DchFrame.error], label)
            XCTAssertEqual(Self.message(all(r).first), "frame too large", label)
            XCTAssertEqual(r.frames.lock.withLock { r.frames.closed }, 1, label)
        }
        let at = rig(label: "at")
        ingest(at, Self.lengthPrefix(DchFrame.putClipboard, DchFrame.maxRequestFrame))
        XCTAssertEqual(all(at), [], "at the bound: waits for the rest")
        XCTAssertEqual(at.frames.lock.withLock { at.frames.closed }, 0)

        let r = rig(label: "data")
        ingest(r, DchFrame.encode(DchFrame.data, [UInt8](repeating: 0x61, count: (8 << 20) + 1)), piece: 1 << 20)
        XCTAssertEqual(all(r), [], "no pty, no upload: dropped")
        XCTAssertEqual(r.frames.lock.withLock { r.frames.closed }, 0, "an 8 MiB + 1 data frame keeps the connection")
        XCTAssertEqual(request(r, DchFrame.clipboardList).map(Self.type), DchFrame.clipboardResp, "and it still answers")
    }

    /// F2 U2/U3 (QA P5): DchClipboardUpload alone. begin() is parked on main (never spun here)
    /// while 5 x 1 MB arrive from another thread: past the 4 MB backlog whenDrained holds `f`.
    /// Once main runs and the backlog drains, `f` runs exactly once.
    func testUploadBacklogHoldsTheReadUntilItDrainsThenResumesOnce() throws {
        let store = ClipboardStore(dir: tempDir("store")), received = tempDir("recv")
        var o = DchClipboardOps()
        o.enabled = { true }
        o.store = { store }
        o.receivedDir = { received }
        o.freeSpace = { _ in nil }
        let replies = Frames(), calls = Frames()
        let up = DchClipboardUpload(ops: o, reply: { f in replies.lock.withLock { replies.all.append(f) } }, closeConnection: {})
        let mb = DchClipboardOps.chunk, body = Self.bytes(6 * mb), id = UUID()
        up.start(try JSONSerialization.data(withJSONObject: header(body, id: id, kind: "file", name: "six.bin")))
        let fed = DispatchGroup()
        DispatchQueue.global().async(group: fed) { for i in 0..<5 { up.feed(body.subdata(in: i * mb..<(i + 1) * mb)) } }
        fed.wait()
        up.whenDrained { calls.lock.withLock { calls.closed += 1 } }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(calls.lock.withLock { calls.closed }, 0, "past the backlog the read waits")
        XCTAssertTrue(store.receiving.isEmpty, "begin() is still parked on main")
        up.feed(body.subdata(in: 5 * mb..<6 * mb))
        XCTAssertTrue(spin { replies.lock.withLock { replies.all.count } == 1 })
        XCTAssertEqual(added(replies.lock.withLock { replies.all.first }), [id.uuidString])
        XCTAssertTrue(spin { calls.lock.withLock { calls.closed } >= 1 }, "the read resumes once drained")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        up.sync()
        XCTAssertEqual(calls.lock.withLock { calls.closed }, 1, "exactly once")
        XCTAssertEqual(try Data(contentsOf: received.appendingPathComponent("six.bin")), body)
        up.whenDrained { calls.lock.withLock { calls.closed += 1 } }
        XCTAssertEqual(calls.lock.withLock { calls.closed }, 2, "an idle upload runs it at once")
    }

    /// F2 U4 (QA P4(b)): the same id on two connections; the second is a duplicate.
    func testTheSameIdOnTwoConnectionsIsADuplicateForTheSecond() {
        let r = rig(), p = peer(r)
        let body = Self.bytes(10), id = UUID()
        handle(r, DchFrame.clipboardUpload, header(body, id: id))
        XCTAssertTrue(spin { r.store.receiving[id] != nil })
        handle(p, DchFrame.clipboardUpload, header(Self.bytes(10, seed: 5), id: id))
        XCTAssertEqual(skipped(final(p)), [["id": id.uuidString, "reason": "duplicate"]])
        XCTAssertNotNil(r.store.receiving[id], "the first keeps its row")
        feed(r, body)
        XCTAssertEqual(added(final(r)), [id.uuidString])
        XCTAssertEqual(r.store.items.map(\.id), [id])
        XCTAssertEqual(r.store.text(for: r.store.items[0]), String(decoding: body, as: UTF8.self))
        XCTAssertTrue(r.store.receiving.isEmpty)
    }

    /// F2 U5 (QA P4(a)): the same content under two ids, both past begin() before either
    /// completes, ends in ONE row and ONE blob; the loser's blob, sealed off main, is removed.
    func testTheSameContentUnderTwoIdsAtOnceEndsInOneRowAndOneBlob() {
        let r = rig(), p = peer(r)
        let body = Self.bytes(2 * DchClipboardOps.chunk + 3), (i1, i2) = (UUID(), UUID())
        handle(r, DchFrame.clipboardUpload, header(body, id: i1))
        handle(p, DchFrame.clipboardUpload, header(body, id: i2))
        XCTAssertTrue(spin { r.store.receiving.count == 2 }, "both past begin()")
        feed(r, body)
        XCTAssertEqual(added(final(r)), [i1.uuidString])
        feed(p, body)
        XCTAssertEqual(skipped(final(p)), [["id": i2.uuidString, "reason": "duplicate"]])
        XCTAssertEqual(r.store.items.map(\.id), [i1])
        XCTAssertEqual(blobs(r).count, 1, "one blob: \(blobs(r))")
        XCTAssertEqual(blobs(r).first, r.store.items.first?.blobFile)
        XCTAssertTrue(r.store.receiving.isEmpty)
    }

    /// F2 U6: addClipboardHistory refuses an id still receiving; its sealed blob is removed.
    func testAddHistoryRefusesAnIdStillReceiving() {
        let r = rig(), p = peer(r)
        let body = Self.bytes(10), id = UUID()
        handle(r, DchFrame.clipboardUpload, header(body, id: id))
        XCTAssertTrue(spin { r.store.receiving[id] != nil })
        let f = request(p, DchFrame.addClipboardHistory, ["items": [["id": id.uuidString, "date": DchClipboardOps.wireDate(Date()),
                                                                    "kind": "text", "text": "other"]]])
        XCTAssertEqual(added(f), [])
        XCTAssertEqual(skipped(f), [["id": id.uuidString, "reason": "duplicate"]])
        XCTAssertEqual(blobs(r), [], "the refused item's sealed blob is gone")
        feed(r, body)
        XCTAssertEqual(added(final(r)), [id.uuidString])
        XCTAssertEqual(r.store.items.map(\.id), [id])
        XCTAssertEqual(r.store.text(for: r.store.items[0]), String(decoding: body, as: UTF8.self))
        XCTAssertEqual(blobs(r).count, 1)
    }

    /// The seal runs off main now: a cancel (#632's Esc) that lands while the item is sealing or
    /// waiting for its main hop still keeps it out of history, and its sealed blob is removed.
    func testACancelWhileTheItemSealsKeepsItOut() {
        let r = rig()
        let body = Self.bytes(DchClipboardOps.chunk + 1), id = UUID()
        handle(r, DchFrame.clipboardUpload, header(body, id: id))
        feed(r, body, to: DchClipboardOps.chunk)
        XCTAssertTrue(spin { r.store.receiving[id]?.bytes == DchClipboardOps.chunk })
        feed(r, body, from: DchClipboardOps.chunk)   // complete: the seal runs while main is held here
        Thread.sleep(forTimeInterval: 0.2)
        r.store.cancel(id)
        XCTAssertTrue(spin { r.frames.lock.withLock { r.frames.closed } == 1 })
        XCTAssertTrue(spin { !r.queue.sync { r.conn.inFlight } })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(r.store.items.isEmpty, "a cancelled upload never lands")
        XCTAssertEqual(blobs(r), [], "its sealed blob is gone")
        XCTAssertTrue(r.store.receiving.isEmpty)
    }

    /// F2 U8: a blank or whitespace-only streamed text is skipped bad_item and stores nothing.
    func testABlankStreamedTextIsSkippedAndStoresNothing() {
        for (i, text) in [" \n\t  ", ""].enumerated() {
            let r = rig(label: "blank\(i)")
            let body = Data(text.utf8), id = UUID()
            handle(r, DchFrame.clipboardUpload, header(body, id: id))
            feed(r, body)
            XCTAssertEqual(skipped(final(r)), [["id": id.uuidString, "reason": "bad_item"]], "\(i)")
            XCTAssertTrue(r.store.items.isEmpty, "\(i)")
            XCTAssertEqual(blobs(r), [], "\(i)")
            XCTAssertTrue(r.store.receiving.isEmpty, "\(i)")
            XCTAssertEqual(dir(r.received), [], "\(i)")
        }
    }

    /// QA #493 P3: every phone date is clamped to now BEFORE any dedupe, so a header can't
    /// re-date a kept item into the future, and no phone item sits above later Mac copies.
    func testPhoneDatesAreClampedToNowBeforeDedupe() {
        let r = rig()
        let future = Date(timeIntervalSince1970: 253_370_764_800)   // 9999-01-01
        let body = Data("same".utf8), kept = UUID(), t = Date(timeIntervalSince1970: 1_700_000_000)
        r.store.addRemote(id: kept, date: t, source: "iPhone", sha256: ClipboardStore.sha256(body), .text("same"))
        let start = Date()
        handle(r, DchFrame.clipboardUpload, header(body, date: future))
        feed(r, body)
        XCTAssertEqual(skipped(final(r)).first?["reason"], "duplicate")
        let moved = r.store.item(kept)?.createdAt ?? .distantFuture
        XCTAssertLessThanOrEqual(moved, Date(), "never re-dated into the future")
        XCTAssertGreaterThanOrEqual(moved, start, "to now, the newest date allowed")

        let a = UUID()
        let f = request(r, DchFrame.addClipboardHistory, ["items": [["id": a.uuidString, "date": DchClipboardOps.wireDate(future),
                                                                    "kind": "text", "text": "from the future"]]])
        XCTAssertEqual(added(f), [a.uuidString])
        XCTAssertLessThanOrEqual(r.store.item(a)?.createdAt ?? .distantFuture, Date())
        let u = UUID(), b = Self.bytes(7, seed: 2)
        handle(r, DchFrame.clipboardUpload, header(b, id: u, date: future))
        feed(r, b)
        XCTAssertEqual(added(final(r, 3)), [u.uuidString])
        XCTAssertLessThanOrEqual(r.store.item(u)?.createdAt ?? .distantFuture, Date())
        r.store.addText("mac copy")
        XCTAssertEqual(r.store.items.first?.preview, "mac copy", "a later Mac copy goes on top")
    }

    /// QA #493 S3: a connection that ever carried an upload never attaches or creates, even after
    /// an early reply ended it: the phone's leftover data frames would be typed into the pty.
    /// dch points at a path that does not exist, so a broken guard fails here and runs no dch.
    func testAConnectionThatUploadedNeverAttachesOrCreates() {
        let noDch = tempDir("no-dch").appendingPathComponent("no-such-dch").path
        DchCommand.dchPathOverride = noDch
        defer { DchCommand.dchPathOverride = nil }
        XCTAssertEqual(DchCommand.dchPath, noDch)
        for type in [DchFrame.attach, DchFrame.create] {
            let r = rig(label: "type\(type)")
            let body = Data("same".utf8), kept = UUID()
            r.store.addRemote(id: kept, date: Date(), source: "iPhone", sha256: ClipboardStore.sha256(body), .text("same"))
            handle(r, DchFrame.clipboardUpload, header(body, id: kept))
            XCTAssertEqual(skipped(final(r)).first?["reason"], "duplicate", "the early reply (the same id)")
            XCTAssertFalse(r.queue.sync { r.conn.inFlight })
            handle(r, type, ["name": "qa617-never", "cols": 80, "rows": 24])
            XCTAssertEqual(Self.message(all(r).last), "clipboardUpload connections cannot attach or create", "\(type)")
            XCTAssertNil(r.queue.sync { r.conn.attachedSession }, "no session started")
            feed(r, body)   // the phone's leftover data frames: dropped
            XCTAssertEqual(all(r).count, 2, "nothing else sent")
            XCTAssertEqual(r.frames.lock.withLock { r.frames.closed }, 0)
        }
    }

    /// QA #493 P2(d)-(f): a name cut at 200 Characters keeps its extension; a NUL maps to "-"
    /// as "/" does, and the file is saved instead of failing the transfer.
    func testLongReceivedNamesKeepTheirExtensionAndANulIsMapped() throws {
        func name(_ n: String) -> String {
            DchClipboardOps.fileName(DchClipboardOps.Upload(id: UUID(), date: Date(), kind: .file, size: 0, sha256: "", name: n, mime: nil, live: false))
        }
        let q = String(repeating: "q", count: 196)
        XCTAssertEqual(name(String(repeating: "q", count: 250) + ".pdf"), q + ".pdf")
        XCTAssertEqual(name(q + ".pdf"), q + ".pdf", "exactly 200 is kept whole")
        XCTAssertEqual(name(String(repeating: "あ", count: 300) + ".txt"), String(repeating: "あ", count: 196) + ".txt")
        XCTAssertEqual(name(String(repeating: "q", count: 250)), String(repeating: "q", count: 200))
        XCTAssertEqual(name("x." + String(repeating: "z", count: 250)).count, 200, "no extension that long is kept")
        XCTAssertEqual(name("a\u{0}b.txt"), "a-b.txt")
        let r = rig()
        for (i, (n, saved)) in [("a\u{0}b.txt", "a-b.txt"), (String(repeating: "q", count: 250) + ".pdf", q + ".pdf")].enumerated() {
            let body = Self.bytes(5, seed: i), id = UUID()
            handle(r, DchFrame.clipboardUpload, header(body, id: id, kind: "file", name: n))
            feed(r, body)
            XCTAssertEqual(added(final(r, finals(r).count + 1)), [id.uuidString], saved)
            XCTAssertEqual(r.store.item(id)?.fileName, saved)
            XCTAssertEqual(try Data(contentsOf: r.received.appendingPathComponent(saved)), body)
        }
    }

    /// QA #493 F2: a name long in UTF-16 (ZWJ family emoji, 11 units each) is cut to
    /// `nameUnits` units with its extension kept, and saves through a full upload.
    func testNamesLongInUTF16AreCutToFitAndSave() throws {
        func name(_ n: String) -> String {
            DchClipboardOps.fileName(DchClipboardOps.Upload(id: UUID(), date: Date(), kind: .file, size: 0, sha256: "", name: n, mime: nil, live: false))
        }
        let fam = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        XCTAssertEqual(fam.utf16.count, 11)
        XCTAssertEqual(name(String(repeating: fam, count: 200) + ".txt"), String(repeating: fam, count: 22) + ".txt")
        XCTAssertEqual(name(String(repeating: fam, count: 300)), String(repeating: fam, count: 22))
        XCTAssertEqual(name(String(repeating: fam, count: 200) + ".sixteencharsxxxx"), String(repeating: fam, count: 21) + ".sixteencharsxxxx")
        // Under 200 Characters, only the units cut applies: 254 units become 248.
        XCTAssertEqual(name(String(repeating: "\u{1F600}", count: 127)), String(repeating: "\u{1F600}", count: 124))
        XCTAssertEqual(name(String(repeating: "q", count: 260)).utf16.count, 200)
        let r = rig()
        for (i, n) in [String(repeating: fam, count: 200) + ".txt", String(repeating: fam, count: 300) + ".heic"].enumerated() {
            let saved = name(n)
            XCTAssertLessThanOrEqual(saved.utf16.count, DchClipboardOps.nameUnits)
            for k in 1...3 {   // copies 2 and 3 take the " N" suffix and still fit
                let body = Self.bytes(5, seed: i * 3 + k), id = UUID(), want = DchClipboardOps.candidate(saved, k)
                handle(r, DchFrame.clipboardUpload, header(body, id: id, kind: "file", name: n))
                feed(r, body)
                XCTAssertEqual(added(final(r, finals(r).count + 1)), [id.uuidString], want)
                XCTAssertEqual(r.store.item(id)?.fileName, want)
                XCTAssertEqual(try Data(contentsOf: r.received.appendingPathComponent(want)), body)
            }
        }
    }

    /// QA #493 V7: a long name keeps a 4-16 Character extension; F3: and a .tar.gz/.bz2/.xz pair.
    func testLongNamesKeepLongAndDoubleExtensions() {
        func name(_ n: String) -> String {
            DchClipboardOps.fileName(DchClipboardOps.Upload(id: UUID(), date: Date(), kind: .file, size: 0, sha256: "", name: n, mime: nil, live: false))
        }
        let long = String(repeating: "q", count: 250)
        for ext in ["heic", "docx", "sixteencharsxxxx"] {
            XCTAssertEqual(name(long + "." + ext), String(repeating: "q", count: 199 - ext.count) + "." + ext)
        }
        XCTAssertEqual(name(long + ".seventeencharsxxx").count, 200, "17 is not an extension")
        XCTAssertFalse(name(long + ".seventeencharsxxx").hasSuffix(".seventeencharsxxx"))
        for ext in ["tar.gz", "TAR.bz2", "tar.xz"] {
            XCTAssertEqual(name(long + "." + ext), String(repeating: "q", count: 199 - ext.count) + "." + ext)
        }
        XCTAssertEqual(name(long + ".zip.gz"), String(repeating: "q", count: 197) + ".gz", "only .tar pairs")
    }

    /// #1067 item 5: the name cut is one pass over whole Characters (counted: the Characters it
    /// takes, never a stopwatch), keeps the extension and the 255-unit limit as given.
    func testNameCutIsOnePassOverWholeCharacters() {
        func name(_ n: String) -> String {
            DchClipboardOps.fileName(DchClipboardOps.Upload(id: UUID(), date: Date(), kind: .file, size: 0, sha256: "", name: n, mime: nil, live: false))
        }
        func pulls(_ s: String, chars: Int, units: Int) -> (String, Int) {
            let p = NamePulls()
            return (DchClipboardOps.fit(CountingCharacters(chars: Array(s), pulls: p), chars: chars, units: units), p.n)
        }
        // One repeated character: the cut takes what fits plus the one that does not.
        XCTAssertEqual(name(String(repeating: "q", count: 5000) + ".txt"), String(repeating: "q", count: 196) + ".txt")
        let q = pulls(String(repeating: "q", count: 5000), chars: 5000, units: 245)
        XCTAssertEqual(q.0.count, 245)
        XCTAssertEqual(q.1, 246, "one pass: no recount per removed Character")
        // A Character of 1 + 300 units (a base and 300 combining marks) never fits: one pull, nothing cut inside it.
        let heavy = "e" + String(repeating: "\u{0301}", count: 300)
        XCTAssertEqual(heavy.count, 1)
        let h = pulls(String(repeating: heavy, count: 200), chars: 196, units: 245)
        XCTAssertEqual(h.0, "")
        XCTAssertEqual(h.1, 1)
        XCTAssertEqual(name(String(repeating: heavy, count: 200) + ".txt"), "iPhone Clipboard", "nothing fits: the default name")
        let light = "e" + String(repeating: "\u{0301}", count: 100)
        XCTAssertEqual(name("ab" + light + ".txt"), "ab" + light + ".txt", "short in Characters and units: kept whole")
        XCTAssertEqual(name(String(repeating: "a", count: 100) + heavy + "bbb.txt"), String(repeating: "a", count: 100) + ".txt",
                       "never between a base and its marks")
        // Emoji with a skin-tone modifier: 4 units, one Character; never split inside it.
        let thumb = "\u{1F44D}\u{1F3FD}"
        XCTAssertEqual(thumb.utf16.count, 4)
        let cut = name(String(repeating: thumb, count: 100) + ".png")
        XCTAssertEqual(cut, String(repeating: thumb, count: 61) + ".png")
        XCTAssertLessThanOrEqual(cut.utf16.count, DchClipboardOps.nameUnits)
        XCTAssertEqual(pulls(String(repeating: thumb, count: 100), chars: 196, units: 245).1, 62)
        // Already short: unchanged.
        XCTAssertEqual(name("photo 1.heic"), "photo 1.heic")
        XCTAssertEqual(name(String(repeating: ".", count: 10_000) + "a.txt"), "a.txt", "leading dots dropped in one pass")
        XCTAssertEqual(name(".\u{0301}x.txt"), "\u{0301}x.txt", "a dot carrying a mark still goes: no name starts with a dot byte")
    }

    /// QA #493 F2 backstop: a name the volume still refuses as too long saves as
    /// "iPhone Clipboard.<ext>" instead of failing the upload.
    func testPlaceFallsBackOnANameTooLong() throws {
        let d = tempDir()
        defer { try? FileManager.default.removeItem(at: d) }
        for (i, ext) in ["heic", "tar.gz", ""].enumerated() {
            let part = d.appendingPathComponent(".p\(i).part")
            XCTAssertTrue(FileManager.default.createFile(atPath: part.path, contents: Data([UInt8(i)])))
            let tail = ext.isEmpty ? "" : "." + ext
            let dest = DchClipboardOps.place(part, in: d, as: String(repeating: "a", count: 300) + tail)
            XCTAssertEqual(dest?.lastPathComponent, "iPhone Clipboard" + tail)
            XCTAssertEqual(dest.flatMap { try? Data(contentsOf: $0) }, Data([UInt8(i)]))
        }
    }

    /// QA #493 S4: an in-memory image that spills to a file past maxPixels re-checks the room on
    /// the received folder's volume, which can differ from the store's.
    func testAnImageSpillRechecksTheReceivedFolderRoom() {
        let img = Self.png(5, 4)
        for (label, spare) in [("tight", Int64(-1)), ("room", Int64(0))] {
            let r = rig(maxPixels: 19, label: label)
            let recv = r.received.path, need = DchClipboardOps.minFreeAfter + Int64(img.count)
            r.conn.clipboard.freeSpace = { $0.path == recv ? need + spare : nil }
            let id = UUID()
            handle(r, DchFrame.clipboardUpload, header(img, id: id, kind: "image", name: "photo.png"))
            feed(r, img)
            if spare < 0 {
                XCTAssertEqual(skipped(final(r)), [["id": id.uuidString, "reason": "no_space"]])
                XCTAssertEqual(dir(r.received), [])
                XCTAssertTrue(r.store.items.isEmpty)
            } else {
                XCTAssertEqual(added(final(r)), [id.uuidString])
                XCTAssertEqual(dir(r.received), ["photo.png"])
            }
            XCTAssertTrue(r.store.receiving.isEmpty, label)
        }
    }

    // MARK: - #1100 (QA 829 riders)

    /// #1100 rider 2: content dedupe keys on the kind as well as the bytes. A text and a file of the
    /// same bytes are two rows (0x22 and an upload, which then goes live as the text); every textual
    /// kind is one (a kept link dedupes a text), and the same kind still dedupes (a file).
    func testDedupeKeysOnTheKindAsWellAsTheBytes() throws {
        defer { Pasteboard.general.clearContents() }
        let text = "https://example.com/a", body = Data(text.utf8), sha = ClipboardStore.sha256(body)
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        func entry(_ id: UUID, _ date: Date) -> [String: Any] {
            ["id": id.uuidString, "date": DchClipboardOps.wireDate(date), "kind": "text", "text": text]
        }
        let r = rig()
        let file = r.received.appendingPathComponent("a.txt"), fid = UUID()
        try body.write(to: file)
        r.store.addRemote(id: fid, date: t, source: "iPhone", sha256: sha, .file(file))
        let tid = UUID()
        XCTAssertEqual(added(request(r, DchFrame.addClipboardHistory, ["items": [entry(tid, t + 60)]])), [tid.uuidString],
                       "a text is not the file of the same bytes")
        XCTAssertEqual(r.store.items.map(\.id), [tid, fid])
        XCTAssertEqual(r.store.item(tid)?.kind, .link)
        XCTAssertEqual(r.store.item(fid)?.createdAt, t, "the file is not re-dated")
        let again = UUID()
        XCTAssertEqual(skipped(request(r, DchFrame.addClipboardHistory, ["items": [entry(again, t + 120)]])),
                       [["id": again.uuidString, "reason": "duplicate"]], "a text dedupes against the kept link")
        XCTAssertEqual(r.store.item(tid)?.createdAt, t + 120)
        XCTAssertEqual(r.store.item(fid)?.createdAt, t)

        let u = rig(label: "upload")
        let kept = u.received.appendingPathComponent("kept.txt"), kid = UUID()
        try body.write(to: kept)
        u.store.addRemote(id: kid, date: t, source: "iPhone", sha256: sha, .file(kept))
        Pasteboard.general.clearContents()
        let uid = UUID()
        handle(u, DchFrame.clipboardUpload, header(body, id: uid, date: t + 60, live: true))
        feed(u, body)
        XCTAssertEqual(added(final(u)), [uid.uuidString], "a text upload is not the kept file")
        XCTAssertEqual(u.store.items.map(\.id), [uid, kid])
        XCTAssertEqual(Pasteboard.general.string(forType: .string), text, "the text goes live, not the kept file")
        let fid2 = UUID()
        handle(u, DchFrame.clipboardUpload, header(body, id: fid2, kind: "file", date: t + 120, name: "b.txt"))
        feed(u, body)
        XCTAssertEqual(skipped(final(u, 2)), [["id": fid2.uuidString, "reason": "duplicate"]], "a file still dedupes a file")
        XCTAssertEqual(u.store.items.map(\.id), [kid, uid])
        XCTAssertEqual(dir(u.received), ["kept.txt"])
        XCTAssertTrue(u.store.receiving.isEmpty)
    }

    /// #1100 rider 8: addHistory's insert hop decides again. A row with the same id, or the same
    /// content, landing between the first check and the insert (the store's seal seam) makes the item
    /// "duplicate": one history row, and the losing item's sealed blob is removed.
    func testAddHistoryRechecksTheIdAndTheContentAfterItsSeal() {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        for sameID in [true, false] {
            let label = sameID ? "same id" : "same content"
            let box = StoreBox(), text = "sealed meanwhile \(UUID())", sha = ClipboardStore.sha256(Data(text.utf8)), id = UUID()
            let r = rig(onSeal: { @Sendable _ in
                let land: @Sendable () -> Void = {
                    MainActor.assumeIsolated {
                        guard let s = box.store, !box.fired else { return }
                        box.fired = true   // once: the landing row's own seal calls back here too
                        s.addRemote(id: sameID ? id : UUID(), date: t, source: "iPhone", sha256: sameID ? "other" : sha,
                                    .text(sameID ? "other words" : text))
                    }
                }
                if Thread.isMainThread { land() } else { DispatchQueue.main.sync(execute: land) }
            }, label: sameID ? "sameid" : "samecontent")
            box.store = r.store
            let f = request(r, DchFrame.addClipboardHistory, ["items": [["id": id.uuidString, "date": DchClipboardOps.wireDate(t + 60),
                                                                        "kind": "text", "text": text]]])
            XCTAssertTrue(box.fired, "\(label): the seam ran between the checks")
            XCTAssertEqual(added(f), [], label)
            XCTAssertEqual(skipped(f), [["id": id.uuidString, "reason": "duplicate"]], label)
            XCTAssertEqual(r.store.items.count, 1, label)
            XCTAssertEqual(blobs(r), r.store.items.compactMap(\.blobFile), "\(label): the losing blob is removed")
        }
    }

    /// #1100 rider 4: insertRemote and removeBlob take a sealed name out of `sealing`: a later store's
    /// sweep removes an unreferenced old file of that name, and keeps one whose name is still sealing.
    func testInsertAndRemoveUnsealTheirBlobName() throws {
        let fm = FileManager.default, d = tempDir("store")
        let s = ClipboardStore(dir: d)
        let inserted = try XCTUnwrap(s.sealRemote(id: UUID(), date: Date(), source: "iPhone", sha256: "a", .text("inserted")))
        s.insertRemote(inserted)
        s.delete(inserted)
        let removed = try XCTUnwrap(s.sealRemote(id: UUID(), date: Date(), source: "iPhone", sha256: "b", .text("removed")))
        s.removeBlob(removed)
        let held = try XCTUnwrap(s.sealRemote(id: UUID(), date: Date(), source: "iPhone", sha256: "c", .text("held")))
        defer { s.removeBlob(held) }
        let a = try XCTUnwrap(inserted.blobFile), b = try XCTUnwrap(removed.blobFile), c = try XCTUnwrap(held.blobFile)
        let old = Date(timeIntervalSinceNow: -Double(ClipboardStore.sweepMinAge) - 60)
        for n in [a, b, c] {
            let path = d.appendingPathComponent(n).path
            if !fm.fileExists(atPath: path) { XCTAssertTrue(fm.createFile(atPath: path, contents: Data("x".utf8)), n) }
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: path)
        }
        XCTAssertTrue(fm.fileExists(atPath: d.appendingPathComponent("index.json").path), "control: the index reads, so the sweep runs")
        _ = ClipboardStore(dir: d)
        let left = Set(dir(d))
        XCTAssertFalse(left.contains(a), "an inserted item's name is unsealed")
        XCTAssertFalse(left.contains(b), "a removed blob's name is unsealed")
        XCTAssertTrue(left.contains(c), "control: a name still sealing is kept")
    }
}

/// #1067 r2: the store, handed to an onBlobRead seam made before the rig exists.
/// #1100: and whether a seam's one-shot action already ran.
private final class StoreBox: @unchecked Sendable {
    var store: ClipboardStore?
    var fired = false
}

private final class NamePulls { var n = 0 }

/// #1067: Characters handed to DchClipboardOps.fit, counted as they are taken. File scope, so
/// nonisolated: Sequence's requirements are nonisolated.
private struct CountingCharacters: Sequence {
    let chars: [Character], pulls: NamePulls
    func makeIterator() -> AnyIterator<Character> {
        var it = chars.makeIterator()
        return AnyIterator { it.next().map { c in pulls.n += 1; return c } }
    }
}

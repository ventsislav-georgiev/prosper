import AppKit
import CryptoKit
import XCTest
@testable import ProsperApp

/// #2363: a copy's PNG encode, sha256, sealing and the index write leave main, and a burst of copies
/// writes index.json once. Every pasteboard is a private named one, every store a tempDir() with a
/// key from the keySource seam; the quit is a willTerminate posted on a private center.
@MainActor
final class ClipboardOffMainCaptureTests: XCTestCase {

    private struct NoKey: Error {}

    private func store(_ dir: URL, key: SymmetricKey, delay: TimeInterval, center: NotificationCenter = NotificationCenter()) -> ClipboardStore {
        ClipboardStore(dir: dir, keySource: { key }, persistDelay: delay, terminateCenter: center)
    }

    /// A monitor recording into `store`, with its own capture queue when `offMain`.
    private func monitor(_ store: ClipboardStore, offMain: Bool, center: NotificationCenter = NotificationCenter()) -> ClipboardMonitor {
        let m = ClipboardMonitor(workspaceCenter: NotificationCenter(), distributedCenter: NotificationCenter(),
                                 captureQueue: offMain ? DispatchQueue(label: "test.clipboard.capture") : nil,
                                 terminateCenter: center)
        m.access = { .allowed }
        m.store = { store }
        return m
    }

    /// A private pasteboard whose change count is past the process pasteboard's, so the first poll sees a delta.
    private func pasteboard() -> NSPasteboard {
        let pb = NSPasteboard.withUniqueName()
        addTeardownBlock { pb.releaseGlobally() }
        while pb.changeCount <= Pasteboard.general.changeCount + 1 { pb.clearContents(); pb.setString("seed", forType: .string) }
        return pb
    }

    /// A 3840x2160 PNG with a gradient and a hash pattern: small to hand over, costly to re-encode.
    private func png4K() -> Data {
        let w = 3840, h = 2160
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: w * 4, bitsPerPixel: 32)!
        let p = rep.bitmapData!
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                p[i] = UInt8(truncatingIfNeeded: x); p[i + 1] = UInt8(truncatingIfNeeded: y)
                p[i + 2] = UInt8(truncatingIfNeeded: (x &* 31) ^ (y &* 17)); p[i + 3] = 255
            }
        }
        return rep.representation(using: .png, properties: [:])!
    }

    /// Spins main until `done` or `seconds` pass; the result of `done` at the end.
    private func wait(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return done()
    }

    private func blobExists(_ dir: URL, _ item: ClipboardItem?) -> Bool {
        guard let name = item?.blobFile else { return false }
        return FileManager.default.fileExists(atPath: dir.appending(path: name).path)
    }

    // MARK: - Monitor

    /// Before (inline, the parent's path) vs after (capture queue) for one 4K image copy: the poll on
    /// main is under 10 ms and below the inline one; the blob and the row land afterwards.
    func testA4KImagePollReturnsFastAndTheBlobLandsLater() {
        let key = SymmetricKey(size: .bits256)
        let png = png4K()

        let inlineDir = tempDir("inline"), inlineStore = store(inlineDir, key: key, delay: 0)
        let inline = monitor(inlineStore, offMain: false)
        let pb1 = pasteboard()
        pb1.clearContents(); pb1.setData(png, forType: .png)
        var t = Date()
        inline.poll(pb1)
        let before = Date().timeIntervalSince(t) * 1000
        XCTAssertEqual(inlineStore.items.count, 1, "inline: the row is there when poll returns")

        // Run 2 saw one off-main poll at 16 ms (run 1: 0.5 ms): the pasteboard read is IPC, so one
        // sample can be slow under a busy machine. The median of three polls is the bound.
        let dir = tempDir("offmain"), s = store(dir, key: key, delay: 0.05)
        let m = monitor(s, offMain: true)
        var samples: [Double] = []
        // One pasteboard for the three copies: each clearContents moves its change count past the
        // monitor's last one (a fresh pasteboard per copy may not, and that poll records nothing).
        let pb = pasteboard()
        for _ in 0..<3 {
            pb.clearContents(); pb.setData(png, forType: .png)
            t = Date()
            m.poll(pb)
            samples.append(Date().timeIntervalSince(t) * 1000)
        }
        let after = samples.sorted()[samples.count / 2]
        print("#2363 clip.capture 4K image on main: inline \(String(format: "%.1f", before)) ms, off main median \(String(format: "%.1f", after)) ms of \(samples)")
        // Relative, not an absolute ms bound: a CI runner is slower for both paths alike (supervisor, #2363 review).
        XCTAssertLessThan(after, before / 4, "poll on main with the encode off main is a fraction of inline (\(before) ms)")
        XCTAssertTrue(wait(20) { s.items.count == 3 && s.indexWrites >= 1 }, "the rows and the index land later")
        XCTAssertEqual(s.items.first?.kind, .image)
        XCTAssertEqual(s.items.first?.preview, inlineStore.items.first?.preview, "the same row as the inline path")
        XCTAssertTrue(blobExists(dir, s.items.first), "the sealed blob is on disk")
        s.flush()
        let reread = store(dir, key: key, delay: 0)
        XCTAssertEqual(reread.items.map(\.id), s.items.map(\.id), "index.json holds the row")
    }

    /// Copy order and the text dedupe hold through the queue: image, text, the same text again, a file.
    func testOffMainCapturesJoinHistoryInCopyOrderWithDedupe() {
        let key = SymmetricKey(size: .bits256)
        let dir = tempDir(), s = store(dir, key: key, delay: 0.05)
        let m = monitor(s, offMain: true)
        let pb = pasteboard()
        pb.clearContents(); pb.setData(png4K(), forType: .png); m.poll(pb)
        pb.clearContents(); pb.setString("example one", forType: .string); m.poll(pb)
        pb.clearContents(); pb.setString("example one", forType: .string); m.poll(pb)
        let file = tempDir("file").appending(path: "example.txt")
        FileManager.default.createFile(atPath: file.path, contents: Data("x".utf8))
        pb.clearContents(); pb.writeObjects([file as NSURL]); m.poll(pb)
        XCTAssertTrue(wait(20) { s.items.count == 3 }, "three rows: the repeated text is one")
        XCTAssertEqual(s.items.map(\.kind), [.file, .text, .image], "newest first, in copy order")
        XCTAssertTrue(wait(2) { s.indexWrites >= 1 })
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertEqual(names.filter(ClipboardStore.isBlobName).count, 2, "the duplicate's blob was removed")
    }

    /// #2501: the text payload and the whitespace test run off the pasteboard read, yet the rows and the event
    /// are as before: a whitespace-only copy is no event and no row, a padded text keeps its padding, the
    /// repeat is one row, and an image's fallback text is still read only when the image is recorded.
    func testTextCopiesKeepOrderDedupeAndTheWhitespaceRuleOffMain() {
        let key = SymmetricKey(size: .bits256)
        let dir = tempDir(), s = store(dir, key: key, delay: 0.05)
        let m = monitor(s, offMain: true)
        var kinds: [String] = []
        m.emitChange = { kinds.append($0) }
        let pb = pasteboard()
        for text in ["  example one \n", " \n\t ", "example two", "example two", "\u{00A0}\u{2003}"] {
            pb.clearContents(); pb.setString(text, forType: .string); m.poll(pb)
        }
        XCTAssertTrue(wait(20) { s.items.count == 2 }, "two rows: the blank copies and the repeat add none")
        XCTAssertEqual(s.items.map(\.preview), ["example two", "example one"], "newest first, in copy order")
        XCTAssertEqual(s.items.last.flatMap { s.text(for: $0) }, "  example one \n", "the padding is kept")
        XCTAssertEqual(kinds.count, 3, "an event for each non-blank copy, the repeat included")
        XCTAssertTrue(kinds.allSatisfy { $0.contains("\"text\"") })
    }

    /// Concealed and transient copies stay unrecorded on the queue path too.
    func testConcealedCopiesAreNeverRecordedOffMain() {
        let key = SymmetricKey(size: .bits256)
        let dir = tempDir(), s = store(dir, key: key, delay: 0.05)
        let m = monitor(s, offMain: true)
        let pb = pasteboard()
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
            pb.clearContents()
            pb.setData(png4K(), forType: .png)
            pb.setString("example secret", forType: .string)
            pb.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
            m.poll(pb)
        }
        m.flushCaptures()
        XCTAssertFalse(wait(0.3) { !s.items.isEmpty }, "nothing recorded")
        XCTAssertEqual(s.indexWrites, 0)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertEqual(names, [], "no blob, no index")
    }

    /// A quit right after a copy: the capture still on the queue reaches history and index.json.
    func testQuitWhileACaptureIsQueuedKeepsTheClip() {
        let key = SymmetricKey(size: .bits256)
        let dir = tempDir(), quit = NotificationCenter()
        let s = store(dir, key: key, delay: 60, center: quit)
        let m = monitor(s, offMain: true, center: quit)
        let pb = pasteboard()
        pb.clearContents(); pb.setData(png4K(), forType: .png)
        m.poll(pb)
        quit.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(s.items.count, 1, "the queued image is in history once the quit observers ran")
        XCTAssertEqual(s.indexWrites, 1, "and index.json was written, without waiting the 60 s delay")
        XCTAssertEqual(store(dir, key: key, delay: 0).items.map(\.id), s.items.map(\.id))
    }

    // MARK: - Store

    /// Before: an inline store writes index.json on every insert. After: ten inserts in a burst, one write,
    /// none of it on the inserting call.
    func testTenInsertsInABurstWriteTheIndexOnce() {
        let key = SymmetricKey(size: .bits256)
        let inline = store(tempDir("inline"), key: key, delay: 0)
        for i in 0..<10 { inline.addText("example \(i)") }
        XCTAssertEqual(inline.indexWrites, 10, "before: one write per insert")

        let dir = tempDir(), s = store(dir, key: key, delay: 0.2)
        for i in 0..<10 { s.addText("example \(i)") }
        XCTAssertEqual(s.indexWrites, 0, "after: no write on the inserting call")
        XCTAssertTrue(wait(5) { s.indexWrites >= 1 })
        XCTAssertFalse(wait(0.5) { s.indexWrites > 1 }, "one write for the burst")
        XCTAssertEqual(s.indexWrites, 1)
        let reread = store(dir, key: key, delay: 0)
        XCTAssertEqual(reread.items.map(\.id), s.items.map(\.id), "the one write holds all ten, in order")
        XCTAssertEqual(reread.items.count, 10)
    }

    /// A write pending at quit is made by the willTerminate observer, not lost.
    func testQuitWithAPendingIndexWriteFlushesIt() {
        let key = SymmetricKey(size: .bits256)
        let dir = tempDir(), quit = NotificationCenter()
        let s = store(dir, key: key, delay: 60, center: quit)
        s.addText("example last clip")
        XCTAssertEqual(s.indexWrites, 0)
        quit.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(s.indexWrites, 1)
        XCTAssertEqual(store(dir, key: key, delay: 0).items.first?.preview, "example last clip")
    }

    /// #1285 holds on the debounced path: no key, no index write is ever scheduled or made.
    func testNoKeyNoIndexWriteWhenDebounced() {
        let dir = tempDir(), quit = NotificationCenter()
        let s = ClipboardStore(dir: dir, keySource: { throw NoKey() }, persistDelay: 0.05, terminateCenter: quit)
        s.addText("example while locked")
        XCTAssertFalse(wait(0.3) { s.indexWrites > 0 })
        quit.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(s.indexWrites, 0)
        XCTAssertEqual(s.items.count, 1, "the clip is held in memory")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertEqual(names, [], "no blob, no index")
    }

    // MARK: - Removals skip the debounce (#2363 f1)

    // Each row: a store with a 60 s delay and a quit center that is never posted, its index flushed
    // first (so disk holds the rows), then one removal and a fresh store read from the same dir with
    // no flush and no quit: what a crash right after the removal would load at the next launch.

    /// A delete is on disk when it returns.
    func testDeleteWritesTheIndexBeforeTheDebounce() {
        let key = SymmetricKey(size: .bits256)
        let dir = tempDir(), s = store(dir, key: key, delay: 60)
        s.addText("example keep")
        s.addText("example gone")
        s.flush()
        XCTAssertEqual(store(dir, key: key, delay: 0).items.count, 2, "disk holds both rows first")
        guard let gone = s.items.first(where: { $0.preview == "example gone" }) else { return XCTFail("no row") }
        let writes = s.indexWrites
        s.delete(gone)
        XCTAssertEqual(s.indexWrites, writes + 1, "written on the delete call, not 60 s later")
        let reread = store(dir, key: key, delay: 0)
        XCTAssertEqual(reread.items.map(\.preview), ["example keep"], "the deleted row does not come back")
    }

    /// Clear All is on disk when it returns: only the pinned row is left.
    func testClearAllWritesTheIndexBeforeTheDebounce() {
        let key = SymmetricKey(size: .bits256)
        let dir = tempDir(), s = store(dir, key: key, delay: 60)
        s.addText("example pinned")
        if let first = s.items.first { s.togglePin(first) }
        s.addText("example one")
        s.addText("example two")
        s.flush()
        XCTAssertEqual(store(dir, key: key, delay: 0).items.count, 3, "disk holds all three rows first")
        s.clearAll()
        let reread = store(dir, key: key, delay: 0)
        XCTAssertEqual(reread.items.map(\.preview), ["example pinned"], "only the pinned row comes back")
        XCTAssertTrue(reread.items.allSatisfy(\.pinned))
    }

    /// A lowered retention cap is on disk when applyMaxItemsChange returns; an unchanged cap (a sync
    /// reload calls it too) drops nothing and writes nothing at once.
    func testLoweredCapWritesTheIndexBeforeTheDebounce() {
        let k = "clipboardHistoryMaxItems", d = Preferences.defaults, saved = d.object(forKey: k)
        addTeardownBlock { if let saved { d.set(saved, forKey: k) } else { d.removeObject(forKey: k) } }
        d.removeObject(forKey: k)   // the default cap, 500
        let key = SymmetricKey(size: .bits256)
        let dir = tempDir(), s = store(dir, key: key, delay: 60)
        for i in 0..<12 { s.addText("example \(i)") }
        s.flush()
        XCTAssertEqual(store(dir, key: key, delay: 0).items.count, 12, "disk holds all twelve rows first")
        let writes = s.indexWrites
        s.applyMaxItemsChange()
        XCTAssertEqual(s.indexWrites, writes, "nothing dropped: no write at once")
        Preferences.clipboardHistoryMaxItems = 10
        s.applyMaxItemsChange()
        XCTAssertEqual(s.items.count, 10)
        let reread = store(dir, key: key, delay: 0)
        XCTAssertEqual(reread.items.map(\.id), s.items.map(\.id), "the two oldest rows do not come back")
        XCTAssertFalse(reread.items.contains { $0.preview == "example 0" || $0.preview == "example 1" })
    }
}

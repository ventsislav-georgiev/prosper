#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import XCTest
@_spi(ProsperApp) @testable import ProsperCore

/// #2562: ClipboardStore in ProsperCore, run on every platform the core builds for: the files on disk and the index
/// format (sealed JSON of ClipboardItem, one sealed blob per clip), dedupe, the retention cap read through the app's
/// closure, the persist measurement, the debounced write and its flush (the app's quit hook calls it), the launch
/// sweep and the Clear All marker (the POSIX calls on the Mac, Foundation elsewhere). Every store lives in its own
/// dir under $TMPDIR/prosper-tests, removed at teardown; keys are random per test. The Mac's half (device key,
/// Settings cap, Perf op, willTerminate, NSImage, pasteboard) is the app's ClipboardStoreSeamTests.
@MainActor
final class ClipboardStoreTests: XCTestCase {

    private func storeDir(_ label: String = #function) -> URL {
        let name = label.filter { $0.isLetter || $0.isNumber }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prosper-tests", isDirectory: true)
            .appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func store(_ dir: URL, key: SymmetricKey, cap: @escaping () -> Int = { 500 },
                       persistDelay: TimeInterval = 0,
                       measure: (() -> () -> Void)? = nil) -> ClipboardStore {
        ClipboardStore(dir: dir, keySource: { key }, maxItems: cap, persistDelay: persistDelay, measurePersist: measure)
    }

    private func files(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    /// index.json is the sealed JSON array of the rows; a text clip is one sealed "<UUID>.txt" blob beside it.
    func testIndexAndBlobAreSealedInTheMacFormat() throws {
        let d = storeDir(), key = SymmetricKey(size: .bits256)
        let s = store(d, key: key)
        s.addText("a fake clip https://example.com")
        let item = try XCTUnwrap(s.items.first)
        let blob = try XCTUnwrap(item.blobFile)
        XCTAssertTrue(ClipboardStore.isBlobName(blob) && blob.hasSuffix(".txt"), blob)
        XCTAssertEqual(files(d), [blob, "index.json"].sorted())
        let index = try Data(contentsOf: d.appending(path: "index.json"))
        let rows = try JSONDecoder().decode([ClipboardItem].self, from: try ClipboardCrypto.decrypt(index, key: key))
        XCTAssertEqual(rows.map(\.id), [item.id])
        XCTAssertEqual(rows.first?.sha256, ClipboardStore.sha256(Data("a fake clip https://example.com".utf8)))
        let sealed = try Data(contentsOf: d.appending(path: blob))
        XCTAssertEqual(try ClipboardCrypto.decrypt(sealed, key: key), Data("a fake clip https://example.com".utf8))
        XCTAssertEqual(s.text(for: item), "a fake clip https://example.com")
        // A relaunch on the same dir reads the same history back.
        XCTAssertEqual(store(d, key: key).items.map(\.id), [item.id])
    }

    /// An image is its PNG bytes, sealed unless the caller says not to, titled with the width and height given.
    func testImageIsStoredAsItsPNGAtTheSizeGiven() throws {
        let d = storeDir(), key = SymmetricKey(size: .bits256)
        let s = store(d, key: key)
        let png = Data("fake png".utf8)
        s.addImage(pngData: png, width: 40, height: 30)
        let item = try XCTUnwrap(s.items.first)
        XCTAssertEqual(item.kind, .image)
        XCTAssertEqual(item.preview, "Image 40×30")
        XCTAssertEqual(s.imageData(for: item), png)
        let blob = try XCTUnwrap(item.blobFile)
        XCTAssertTrue(blob.hasSuffix(".png"))
        XCTAssertEqual(try ClipboardCrypto.decrypt(try Data(contentsOf: d.appending(path: blob)), key: key), png)
        s.addImage(pngData: Data("big png".utf8), width: 1, height: 1, encrypt: false)
        let plain = try XCTUnwrap(s.items.first?.blobFile)
        XCTAssertEqual(try Data(contentsOf: d.appending(path: plain)), Data("big png".utf8), "encrypt: false writes the bytes as-is")
    }

    /// The same text twice is one row and one blob (the second blob is removed).
    func testEqualTextIsDedupedAndItsBlobRemoved() {
        let d = storeDir()
        let s = store(d, key: SymmetricKey(size: .bits256))
        s.addText("same")
        s.addText("same")
        XCTAssertEqual(s.items.count, 1)
        XCTAssertEqual(files(d).filter { $0.hasSuffix(".txt") }.count, 1)
    }

    /// The cap is the app's closure, read on every use: unpinned rows beyond it go (their blobs too), pinned ones stay;
    /// a lowered cap applied later drops the excess at once.
    func testRetentionCapIsReadThroughTheAppsClosure() {
        let d = storeDir()
        var cap = 2
        let s = store(d, key: SymmetricKey(size: .bits256), cap: { cap })
        s.addText("one")
        if let first = s.items.first { s.togglePin(first) }
        s.addText("two"); s.addText("three"); s.addText("four")
        XCTAssertEqual(s.items.filter { !$0.pinned }.map { s.text(for: $0) }, ["four", "three"])
        XCTAssertEqual(s.items.filter(\.pinned).count, 1, "pinned rows never count toward the cap")
        XCTAssertEqual(files(d).filter { $0.hasSuffix(".txt") }.count, 3, "the evicted row's blob is gone")
        cap = 1
        s.applyMaxItemsChange()
        XCTAssertEqual(s.items.filter { !$0.pinned }.map { s.text(for: $0) }, ["four"])
    }

    /// The app's measurement opens and closes around each persist that has the key; with no key nothing is measured.
    func testPersistMeasurementBracketsEachPersistWithTheKey() {
        var begun = 0, ended = 0
        let measure: () -> () -> Void = { begun += 1; return { ended += 1 } }
        let s = store(storeDir(), key: SymmetricKey(size: .bits256), measure: measure)
        s.addText("x"); s.addText("y")
        XCTAssertEqual(begun, 2)
        XCTAssertEqual(ended, 2)
        struct NoKey: Error {}
        let refused = ClipboardStore(dir: storeDir("refused"), keySource: { throw NoKey() }, maxItems: { 500 },
                                     measurePersist: { begun += 1; return { ended += 1 } })
        refused.addText("z")
        XCTAssertEqual(begun, 2, "no key, no persist, no op")
        XCTAssertTrue(refused.notice == ClipboardStore.keyNotice)
    }

    /// A debounced store writes nothing until its delay or a flush; `flush()` (the app's quit hook) writes the pending
    /// index now, once.
    func testFlushWritesThePendingDebouncedIndexOnce() {
        let d = storeDir(), key = SymmetricKey(size: .bits256)
        let s = store(d, key: key, persistDelay: 60)
        s.addText("held for the burst")
        XCTAssertEqual(s.indexWrites, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.appending(path: "index.json").path))
        s.flush()
        XCTAssertEqual(s.indexWrites, 1)
        s.flush()
        XCTAssertEqual(s.indexWrites, 1, "nothing pending: no second write")
        XCTAssertEqual(store(d, key: key).items.count, 1)
    }

    /// The launch sweep removes an unreferenced blob-named regular file once it is older than sweepMinAge; a fresh one,
    /// a referenced one and a name of another pattern stay.
    func testLaunchSweepRemovesOnlyAgedUnreferencedBlobs() throws {
        let d = storeDir(), key = SymmetricKey(size: .bits256)
        let s = store(d, key: key)
        s.addText("kept")
        let kept = try XCTUnwrap(s.items.first?.blobFile)
        let aged = "\(UUID().uuidString).png", fresh = "\(UUID().uuidString).txt", other = "notes.txt"
        for name in [aged, fresh, other] { try Data("x".utf8).write(to: d.appending(path: name)) }
        let old = Date().addingTimeInterval(-Double(ClipboardStore.sweepMinAge) - 120)
        for name in [aged, other, kept] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: d.appending(path: name).path)
        }
        _ = store(d, key: key)
        XCTAssertEqual(files(d), [fresh, kept, "index.json", other].sorted())
    }

    /// Clear All while the index could not be read (no key) leaves the marker; the next launch with the key keeps
    /// only the pinned rows, and the next persist removes the marker.
    func testClearAllWithoutTheKeySurvivesARelaunch() throws {
        let d = storeDir(), key = SymmetricKey(size: .bits256)
        let first = store(d, key: key)
        first.addText("pinned one")
        if let row = first.items.first { first.togglePin(row) }
        first.addText("loose one")
        struct NoKey: Error {}
        let locked = ClipboardStore(dir: d, keySource: { throw NoKey() }, maxItems: { 500 })
        locked.clearAll()
        let marker = d.appending(path: "index.cleared")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "the clear is on disk without the key")
        let again = store(d, key: key)
        XCTAssertEqual(again.items.map { again.text(for: $0) }, ["pinned one"])
        again.addText("after")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a persist removes the marker")
    }

    /// #2612 (QA q1611 n3): with the key unreadable at init the index is read at the first persist with the key; that
    /// merge tells `onDeferredLoad` its unpinned rows before the cap trims it, so a cap the app raises there keeps every
    /// stored row. The load at init and later persists do not tell it.
    func testADeferredLoadTellsTheAppBeforeTheCapTrims() throws {
        let d = storeDir(), key = SymmetricKey(size: .bits256)
        let first = store(d, key: key)
        for text in ["one", "two", "three", "four"] { first.addText(text) }
        if let oldest = first.items.last { first.togglePin(oldest) }
        struct NoKey: Error {}
        let reads = ClipboardLock(initialState: 0)
        var cap = 2
        var told: [Int] = []
        let later = ClipboardStore(dir: d, keySource: {
            if reads.withLock({ (n: inout Int) -> Bool in n += 1; return n == 1 }) { throw NoKey() }
            return key
        }, maxItems: { cap })
        later.onDeferredLoad = { rows in told.append(rows); cap = rows }
        XCTAssertTrue(later.items.isEmpty, "the index was read without the key")
        later.addText("five")
        XCTAssertEqual(told, [4], "the merge did not tell its unpinned rows (pinned rows never count)")
        XCTAssertEqual(later.items.count, 5, "the cap trimmed the merge before the app was told")
        XCTAssertEqual(later.items.filter(\.pinned).map { later.text(for: $0) }, ["one"])
        later.addText("six")
        XCTAssertEqual(told, [4], "a persist after the merge told it again")
    }

    /// #2564: the off-Darwin marker write (run here on every platform): a regular 0600 file with the bytes, and no
    /// temp file left beside it; a second write replaces the first.
    func testMarkerNoFollowWritesARegular0600File() throws {
        let d = storeDir(), marker = d.appending(path: "index.cleared")
        XCTAssertTrue(ClipboardStore.writeMarkerNoFollow(Data("first".utf8), to: marker))
        XCTAssertTrue(ClipboardStore.writeMarkerNoFollow(Data("abc123".utf8), to: marker))
        let attrs = try FileManager.default.attributesOfItem(atPath: marker.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeRegular)
        #if !os(Windows)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        #endif
        XCTAssertEqual(try Data(contentsOf: marker), Data("abc123".utf8))
        XCTAssertEqual(files(d), ["index.cleared"], "no temp file is left beside the marker")
    }

    /// #2564: a link planted at the marker's name is never written through: its target keeps its bytes, and the
    /// name is a regular file holding the marker afterwards.
    func testMarkerNoFollowNeverWritesThroughALink() throws {
        let d = storeDir(), marker = d.appending(path: "index.cleared")
        let outside = storeDir("outside"), target = outside.appending(path: "target.txt")
        try Data("keep me".utf8).write(to: target)
        do {
            try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: target)
        } catch {
            #if os(Windows)
            throw XCTSkip("this Windows account may not create symbolic links: \(error)")
            #else
            throw error
            #endif
        }
        XCTAssertTrue(ClipboardStore.writeMarkerNoFollow(Data("abc123".utf8), to: marker))
        XCTAssertEqual(try Data(contentsOf: target), Data("keep me".utf8), "the link's target is untouched")
        let attrs = try FileManager.default.attributesOfItem(atPath: marker.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeRegular, "the name is a regular file now, not the link")
        XCTAssertEqual(try Data(contentsOf: marker), Data("abc123".utf8))
        XCTAssertEqual(files(d), ["index.cleared"])
    }

    /// #2564 review: a link at the marker's name that points at a FOLDER is removed as a link; the folder and what is in
    /// it survive (Foundation's removeItem must not recurse through the link, on Windows least of all).
    func testMarkerNoFollowRemovesALinkToAFolderNotTheFolder() throws {
        let d = storeDir(), marker = d.appending(path: "index.cleared")
        let outside = storeDir("outsideFolder"), inner = outside.appending(path: "keep.txt")
        try Data("keep me".utf8).write(to: inner)
        do {
            try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: outside)
        } catch {
            #if os(Windows)
            throw XCTSkip("this Windows account may not create symbolic links: \(error)")
            #else
            throw error
            #endif
        }
        XCTAssertTrue(ClipboardStore.writeMarkerNoFollow(Data("abc123".utf8), to: marker))
        XCTAssertEqual(try Data(contentsOf: inner), Data("keep me".utf8), "the linked folder's contents are untouched")
        XCTAssertEqual(try Data(contentsOf: marker), Data("abc123".utf8))
        XCTAssertEqual(files(d), ["index.cleared"])
    }

    /// #2564: a folder at the marker's name is left alone: false, the folder and what it holds stay, no temp file.
    func testMarkerNoFollowLeavesAFolderAlone() throws {
        let d = storeDir(), marker = d.appending(path: "index.cleared")
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        try Data("inside".utf8).write(to: marker.appending(path: "inner.txt"))
        XCTAssertFalse(ClipboardStore.writeMarkerNoFollow(Data("abc123".utf8), to: marker))
        let attrs = try FileManager.default.attributesOfItem(atPath: marker.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertEqual(try Data(contentsOf: marker.appending(path: "inner.txt")), Data("inside".utf8))
        XCTAssertEqual(files(d), ["index.cleared"])
    }

    /// The core's lock: one value, read and written under it from many threads.
    func testClipboardLockSerialisesItsState() {
        let lock = ClipboardLock(initialState: 0)
        // @Sendable: not main-actor isolated, so running it on the pool's threads cannot trap.
        DispatchQueue.concurrentPerform(iterations: 1000) { @Sendable _ in lock.withLock { $0 += 1 } }
        XCTAssertEqual(lock.withLock { $0 }, 1000)
    }
}

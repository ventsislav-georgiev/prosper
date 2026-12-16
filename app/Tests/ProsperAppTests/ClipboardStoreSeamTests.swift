import ProsperClipboard
import AppKit
import CryptoKit
import XCTest
@testable import ProsperApp
import ProsperCore

/// #2562: the Mac's half of ProsperCore's ClipboardStore (ClipboardServices.swift): every store the app builds reads
/// the Settings cap (`Preferences.clipboardHistoryMaxItems`), times its persist as the "clip.persist" op, and adds an
/// NSImage at its point size. The device key is ClipboardKeyTests/testDefaultStoreSealsUnderTheAppsDeviceKey; the quit
/// flush is ClipboardOffMainCaptureTests/testQuitWithAPendingIndexWriteFlushesIt. Stores live in a tempDir(), keys
/// are random, Preferences is the XCTest scratch store (restored), the perf sink is a PerfStore in a tempDir().
@MainActor
final class ClipboardStoreSeamTests: XCTestCase {

    /// An NSImage clip is stored as the PNG bytes given, its row titled with the image's point size.
    func testNSImageIsAddedAtItsPointSizeWithThePNGBytes() throws {
        let key = SymmetricKey(size: .bits256)
        let store = ClipboardStore(dir: tempDir(), keySource: { key })
        let png = Data("fake png bytes".utf8)
        store.addImage(NSImage(size: NSSize(width: 40, height: 30)), pngData: png)
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.kind, .image)
        XCTAssertEqual(item.preview, "Image 40×30")
        XCTAssertEqual(store.imageData(for: item), png)
        XCTAssertEqual(item.sha256, ClipboardStore.sha256(png))
        // The caller's encrypt flag reaches the blob: false writes the PNG as-is (the monitor's large images).
        store.addImage(NSImage(size: NSSize(width: 2, height: 1)), pngData: Data("big png".utf8), encrypt: false)
        let plain = try XCTUnwrap(store.items.first?.blobFile)
        XCTAssertEqual(try Data(contentsOf: store.dir.appending(path: plain)), Data("big png".utf8))
    }

    /// A store the app builds evicts beyond `Preferences.clipboardHistoryMaxItems`, read on every use.
    func testAppStoresReadTheSettingsCap() {
        let was = Preferences.defaults.object(forKey: "clipboardHistoryMaxItems")
        defer { Preferences.defaults.set(was, forKey: "clipboardHistoryMaxItems") }
        Preferences.clipboardHistoryMaxItems = 12
        let store = ClipboardStore(dir: tempDir(), keySource: { SymmetricKey(size: .bits256) })
        for i in 0..<14 { store.addText("clip \(i)") }
        XCTAssertEqual(store.items.count, 12)
        Preferences.clipboardHistoryMaxItems = 10
        store.applyMaxItemsChange()
        XCTAssertEqual(store.items.count, 10, "the lowered cap is read at once")
        XCTAssertEqual(store.items.first.flatMap { store.text(for: $0) }, "clip 13")
    }

    /// Each persist of an app-built store is one "clip.persist" op line while perf diagnostics record.
    func testPersistIsTimedAsTheClipPersistOp() {
        let perf = PerfStore(dir: tempDir("perf"))
        let was = PerfRecorder.sink
        PerfRecorder.sink = perf
        defer { PerfRecorder.sink = was }
        let store = ClipboardStore(dir: tempDir(), keySource: { SymmetricKey(size: .bits256) })
        store.addText("one")
        store.addText("two")
        perf.flush()
        let now = Date().timeIntervalSince1970
        XCTAssertEqual(perf.read(since: now - 86_400, until: now + 86_400).ops["clip.persist"]?.count, 2)
    }
}

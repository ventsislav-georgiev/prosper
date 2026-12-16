import ProsperClipboard
import AppKit
import CryptoKit
import XCTest
@testable import ProsperApp
import ProsperCore

/// #2566 (C2): the Mac monitor's half of the capture policy. ProsperCore's ClipboardCapture decides; the monitor
/// reads only as far as the decision reaches: a concealed clip's text is never read (the marker is tested first),
/// a file copy's text is never read, and an off-main image reads the text beside it only for a recorded copy.
/// The decision's switches (history off, the suppress, skip-history) reach the policy. Every pasteboard is a private
/// named one whose string is promised by a counting provider; every store is a tempDir() with a fresh key.
@MainActor
final class ClipboardCaptureReadTests: XCTestCase {

    /// Counts the string reads a pasteboard asks it for (on main, where the test reads).
    private final class StringProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
        let text: String
        var asked = 0
        init(_ text: String) { self.text = text }
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            asked += 1
            item.setString(text, forType: type)
        }
    }

    private func store() -> ClipboardStore {
        let key = SymmetricKey(size: .bits256)
        return ClipboardStore(dir: tempDir(), keySource: { key })
    }

    private func monitor(_ store: ClipboardStore, offMain: Bool = false) -> ClipboardMonitor {
        let m = ClipboardMonitor(workspaceCenter: NotificationCenter(), distributedCenter: NotificationCenter(),
                                 captureQueue: offMain ? DispatchQueue(label: "test.clipboard.read") : nil,
                                 terminateCenter: NotificationCenter())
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

    /// Writes one item: a promised string, plus the given raw types.
    @discardableResult
    private func write(_ pb: NSPasteboard, text: String, extra: [NSPasteboard.PasteboardType: Data] = [:]) -> StringProvider {
        let provider = StringProvider(text)
        let item = NSPasteboardItem()
        for (type, data) in extra { item.setData(data, forType: type) }
        item.setDataProvider(provider, forTypes: [.string])
        pb.clearContents()
        pb.writeObjects([item])
        return provider
    }

    private func png() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 16, bitsPerPixel: 32)!
        return rep.representation(using: .png, properties: [:])!
    }

    /// A 1-bit grey PNG of 7072 x 7072 pixels (50,013,184, over ClipboardCapture.maxImagePixels): about 6 MB of
    /// bitmap that is zeroed explicitly below (the allocation is not documented as zeroed), never a full-colour
    /// image of that size. `dpi` sets the point size (side * 72 / dpi) while the pixel count stays the same: at 72
    /// points equal pixels, at 144 the image is 3536 x 3536 points, under the cap if it were measured in points.
    private func oversizePNG(dpi: Int = 72) -> Data {
        let side = 7072
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 1, samplesPerPixel: 1,
                                   hasAlpha: false, isPlanar: false, colorSpaceName: .deviceWhite, bytesPerRow: side / 8, bitsPerPixel: 1)!
        if let data = rep.bitmapData { memset(data, 0, rep.bytesPerRow * side) }
        let points = side * 72 / dpi
        rep.size = NSSize(width: points, height: points)
        return rep.representation(using: .png, properties: [:])!
    }


    /// #2589: a one-page PDF built in memory (no file) whose page is `side` x `side` points. A vector rep reports no
    /// pixel counts (NSPDFImageRep: pixelsWide 0), so the monitor measures it in points; nothing is drawn on the page.
    private func pdf(side: Int) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: side, height: side)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    /// A concealed clip: the marker is tested before any read, so its string is never asked for, inline or off main.
    func testAConcealedClipsTextIsNeverRead() {
        for offMain in [false, true] {
            let s = store(), m = monitor(s, offMain: offMain), pb = pasteboard()
            var events: [String] = []
            m.emitChange = { events.append($0) }
            let provider = write(pb, text: "example secret", extra: [NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"): Data()])
            m.poll(pb)
            m.flushCaptures()
            XCTAssertEqual(provider.asked, 0, "offMain \(offMain): the concealed string was read")
            XCTAssertTrue(s.items.isEmpty && events.isEmpty, "offMain \(offMain)")
        }
    }

    /// A control: the same clip without the marker is read once and recorded.
    func testAPlainClipsTextIsReadOnceAndRecorded() {
        let s = store(), m = monitor(s), pb = pasteboard()
        let provider = write(pb, text: "example text")
        m.poll(pb)
        XCTAssertEqual(provider.asked, 1)
        XCTAssertEqual(s.items.count, 1)
        XCTAssertEqual(s.items.first.flatMap { s.text(for: $0) }, "example text")
    }

    /// Files come first: a file copy's string (Finder puts the names there) is never read.
    func testAFileCopyNeverReadsTheText() {
        let s = store(), m = monitor(s), pb = pasteboard()
        let url = URL(fileURLWithPath: "/Users/example/Documents/report.txt")
        let provider = write(pb, text: "report.txt", extra: [.fileURL: Data(url.absoluteString.utf8)])
        var events: [String] = []
        m.emitChange = { events.append($0) }
        m.poll(pb)
        XCTAssertEqual(provider.asked, 0, "the text beside the files was read")
        XCTAssertEqual(s.items.map(\.kind), [.file])
        XCTAssertEqual(s.items.first?.sourcePath, url.path)
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events.first?.contains("\"file\"") ?? false, "\(events)")
    }

    /// Off main, the text beside an image is read only when the copy is recorded (its fallback row).
    func testAnOffMainImageReadsItsTextOnlyWhenRecorded() {
        for record in [false, true] {
            let s = store(), m = monitor(s, offMain: true), pb = pasteboard()
            m.captureHistory = record
            var events: [String] = []
            m.emitChange = { events.append($0) }
            let provider = write(pb, text: "caption", extra: [.png: png()])
            m.poll(pb)
            m.flushCaptures()
            XCTAssertEqual(provider.asked, record ? 1 : 0, "record \(record)")
            XCTAssertEqual(s.items.map(\.kind), record ? [.image] : [], "record \(record)")
            XCTAssertTrue(events.count == 1 && (events.first?.contains("\"image\"") ?? false), "record \(record): \(events)")
        }
    }

    /// An oversize image on an off-main monitor, history on: the monitor answers "image" from its pixel size and
    /// never reads the string beside it (no fallback row is built for it); one metadata-only row is recorded.
    func testAnOffMainOversizeImageReadsNoTextAndRecordsOneOversizeRow() {
        let s = store(), m = monitor(s, offMain: true), pb = pasteboard()
        m.captureHistory = true
        var events: [String] = []
        m.emitChange = { events.append($0) }
        let provider = write(pb, text: "caption", extra: [.png: oversizePNG()])
        m.poll(pb)
        m.flushCaptures()
        XCTAssertEqual(provider.asked, 0, "the string beside an oversize image was read")
        XCTAssertEqual(s.items.map(\.kind), [.image])
        XCTAssertTrue(s.items.first?.blobFile == nil && s.items.first?.byteCount == 0, "an oversize row holds no blob")
        XCTAssertTrue(s.items.first?.preview.contains("too large") ?? false, "\(s.items.map(\.preview))")
        XCTAssertTrue(events.count == 1 && (events.first?.contains("\"image\"") ?? false), "\(events)")
    }

    /// The cap is on pixels, not points: the same 7072 px PNG at 144 dpi is 3536 x 3536 points (under the cap if the
    /// monitor measured points) and is still one oversize row with no string read.
    func testAnOversizeImageAt144DpiStaysOversizeSoTheCapIsOnPixels() {
        let s = store(), m = monitor(s, offMain: true), pb = pasteboard()
        m.captureHistory = true
        var events: [String] = []
        m.emitChange = { events.append($0) }
        let provider = write(pb, text: "caption", extra: [.png: oversizePNG(dpi: 144)])
        m.poll(pb)
        m.flushCaptures()
        XCTAssertEqual(provider.asked, 0, "the string beside an oversize image was read")
        XCTAssertEqual(s.items.map(\.kind), [.image])
        XCTAssertTrue(s.items.first?.blobFile == nil && s.items.first?.byteCount == 0, "an oversize row holds no blob")
        XCTAssertTrue(s.items.first?.preview.contains("too large") ?? false, "\(s.items.map(\.preview))")
        XCTAssertTrue(events.count == 1 && (events.first?.contains("\"image\"") ?? false), "\(events)")
    }

    /// #2589: the monitor reads com.adobe.pdf as an NSImage (NSImage.imageTypes holds it), so a PDF clip goes through
    /// pixelSize. Its rep has no pixel counts, the size falls back to points, and a 7072 x 7072 pt page (over the cap)
    /// is one oversize row with no string read; a bitmap row cannot reach that branch.
    func testAnOversizePdfPageFallsBackToPointsAndStaysOversize() {
        let s = store(), m = monitor(s, offMain: true), pb = pasteboard()
        m.captureHistory = true
        var events: [String] = []
        m.emitChange = { events.append($0) }
        let provider = write(pb, text: "caption", extra: [.pdf: pdf(side: 7072)])
        m.poll(pb)
        m.flushCaptures()
        XCTAssertEqual(provider.asked, 0, "the string beside an oversize PDF was read")
        XCTAssertEqual(s.items.map(\.kind), [.image])
        XCTAssertTrue(s.items.first?.blobFile == nil && s.items.first?.byteCount == 0, "an oversize row holds no blob")
        XCTAssertTrue(s.items.first?.preview.contains("too large") ?? false, "\(s.items.map(\.preview))")
        XCTAssertTrue(events.count == 1 && (events.first?.contains("\"image\"") ?? false), "\(events)")
    }

    /// #2589: a small PDF page is captured normally: one image row with a blob, the text beside it read once.
    func testASmallPdfPageIsCapturedNormally() {
        let s = store(), m = monitor(s, offMain: true), pb = pasteboard()
        m.captureHistory = true
        var events: [String] = []
        m.emitChange = { events.append($0) }
        let provider = write(pb, text: "caption", extra: [.pdf: pdf(side: 64)])
        m.poll(pb)
        m.flushCaptures()
        XCTAssertEqual(provider.asked, 1)
        XCTAssertEqual(s.items.map(\.kind), [.image])
        XCTAssertTrue(s.items.first?.blobFile != nil, "a small PDF page holds a blob")
        XCTAssertFalse(s.items.first?.preview.contains("too large") ?? true, "\(s.items.map(\.preview))")
        XCTAssertTrue(events.count == 1 && (events.first?.contains("\"image\"") ?? false), "\(events)")
    }

    /// The switches reach the policy: history off records nothing but still emits; a suppress drops one event and
    /// still records; ignoreHistory skips that change's row and keeps its event.
    func testTheSwitchesReachThePolicy() {
        let s = store(), m = monitor(s), pb = pasteboard()
        var events: [String] = []
        m.emitChange = { events.append($0) }
        m.captureHistory = false
        write(pb, text: "one")
        m.poll(pb)
        XCTAssertTrue(s.items.isEmpty)
        XCTAssertEqual(events.count, 1)
        m.captureHistory = true
        m.suppressNextChange()
        write(pb, text: "two")
        m.poll(pb)
        XCTAssertEqual(s.items.count, 1)
        XCTAssertEqual(events.count, 1, "the suppressed change emitted")
        write(pb, text: "three")
        m.ignoreHistory(changeCount: pb.changeCount)
        m.poll(pb)
        XCTAssertEqual(s.items.count, 1, "the ignored change was recorded")
        XCTAssertEqual(events.count, 2)
        write(pb, text: "four")
        m.poll(pb)
        XCTAssertEqual(s.items.count, 2)
        XCTAssertEqual(events.count, 3)
    }
}

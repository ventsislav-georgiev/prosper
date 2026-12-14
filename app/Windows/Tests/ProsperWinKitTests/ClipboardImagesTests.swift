import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

#if os(Windows)
import WinSDK
#endif

/// #2572 (W8): clipboard images. The listener rows drive ClipboardListener over ClipboardListenerTests' fake source
/// and a fake codec, in temp folders (the real clipboard and WIC are never touched; `Prosper.exe --selftest` "images"
/// covers them on the runner). They run on the Mac and on the Windows runner.
@MainActor
final class ClipboardImageCaptureTests: XCTestCase {
    typealias FakeSource = ClipboardListenerTests.FakeSource

    /// Converts by reading the header's size; `fails` makes both directions fail. Records every call.
    final class FakeCodec: ClipboardImageCodec {
        var fails = false
        var pngCalls: [(format: ClipboardImageFormat, count: Int)] = []
        var dibCalls: [Data] = []
        static let dib: [UInt8] = ClipboardImagesTests.dib(width: 2, height: 2)

        func png(from bytes: [UInt8], format: ClipboardImageFormat) -> ClipboardPNG? {
            pngCalls.append((format, bytes.count))
            guard !fails, let size = ClipboardImages.dimensions(of: bytes, format: format) else { return nil }
            return ClipboardPNG(png: Data(ClipboardImagesTests.png(width: size.width, height: size.height) + [0x01]),
                                width: size.width, height: size.height)
        }

        func dib(fromPNG png: Data) -> [UInt8]? {
            dibCalls.append(png)
            return fails ? nil : Self.dib
        }
    }

    /// The listener's reports, collected.
    final class Reports {
        var lines: [String] = []
    }

    /// A started listener over `source` and `codec`, its store in a temp folder, its reports collected.
    private func listen(_ source: FakeSource, _ codec: FakeCodec, _ label: String = #function) throws
        -> (ClipboardListener, Reports) {
        let store = ClipboardStore(dir: try tempFolder(label), keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                   maxItems: { 500 })
        let listener = ClipboardListener(source: source, store: store, codec: codec)
        XCTAssertTrue(listener.start())
        let reports = Reports()
        listener.report = { reports.lines.append($0) }
        return (listener, reports)
    }

    /// A "PNG" on the clipboard is converted and recorded as C2's image row ("Image W×H", the PNG blob), ahead of the
    /// text beside it; no DIB format is asked for.
    func testPNGOnTheClipboardRecordsAnImageRow() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec)
        source.put(text: "caption beside the image", images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(decision?.kind == .image && decision?.record != nil, "the PNG was not recorded as an image")
        XCTAssertEqual(listener.store.items.count, 1)
        let row = try XCTUnwrap(listener.store.items.first)
        XCTAssertEqual(row.kind, .image)
        XCTAssertEqual(row.preview, "Image 4×3")
        XCTAssertEqual(listener.store.imageData(for: row), Data(ClipboardImagesTests.png(width: 4, height: 3) + [0x01]))
        XCTAssertEqual(codec.pngCalls.map(\.format), [.png])
        XCTAssertFalse(source.imageCalls.contains { $0.hasSuffix(":dibV5") || $0.hasSuffix(":dib") }, "\(source.imageCalls)")
        XCTAssertEqual(source.opens, source.closes)
    }

    /// With no "PNG", CF_DIBV5 is converted (its whole bytes, after the header read); with only CF_DIB, CF_DIB is.
    func testDIBIsConverted() throws {
        let dib = ClipboardImagesTests.dib(width: 5, height: 2)
        for formats in [[ClipboardImageFormat.dibV5, .dib], [.dib]] {
            let source = FakeSource(), codec = FakeCodec()
            let (listener, _) = try listen(source, codec, "dib\(formats.count)")
            var images: [ClipboardImageFormat: [UInt8]] = [:]
            for format in formats { images[format] = dib }
            source.put(images: images)
            let decision = listener.clipboardDidUpdate()
            XCTAssertTrue(decision?.kind == .image && decision?.record != nil, "\(formats): not recorded")
            XCTAssertEqual(listener.store.items.first?.preview, "Image 5×2", "\(formats)")
            XCTAssertEqual(codec.pngCalls.count, 1, "\(formats)")
            XCTAssertTrue(codec.pngCalls.first.map { $0.format == formats[0] && $0.count == dib.count } == true,
                          "\(formats): converted \(codec.pngCalls)")
            XCTAssertEqual(source.imageCalls.filter { $0.hasPrefix("bytes:") },
                           ["bytes:\(formats[0].rawValue):\(ClipboardImages.headerBytes)",
                            "bytes:\(formats[0].rawValue):\(dib.count)"], "\(formats)")
        }
    }

    /// A format whose header does not read ("PNG" holding no PNG) is passed over for the next one.
    func testUnreadableFormatFallsToTheNext() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec)
        source.put(images: [.png: [1, 2, 3, 4], .dib: ClipboardImagesTests.dib(width: 3, height: 3)])
        listener.clipboardDidUpdate()
        XCTAssertEqual(codec.pngCalls.map(\.format), [.dib])
        XCTAssertEqual(listener.store.items.first?.preview, "Image 3×3")
    }

    /// A concealed clip's image is never asked for: no image call at all, no conversion, no row.
    func testConcealedImageIsNeverRead() throws {
        for marker: [String: UInt32?] in [[ClipboardListener.excludeFormat: nil], [ClipboardListener.canUploadToCloudFormat: 0]] {
            let source = FakeSource(), codec = FakeCodec()
            let (listener, _) = try listen(source, codec, "concealed\(marker.keys.first ?? "")")
            source.put(formats: marker, images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
            let decision = listener.clipboardDidUpdate()
            XCTAssertTrue(decision != nil && decision?.kind == nil && decision?.record == nil, "\(marker) did not skip")
            XCTAssertEqual(source.imageCalls, [], "\(marker): the concealed image was touched")
            XCTAssertTrue(codec.pngCalls.isEmpty)
            XCTAssertEqual(listener.store.items.count, 0)
        }
        // An ignored owner exe conceals the image the same way.
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec, "owner")
        source.ownerExe = "C:\\Program Files\\Example\\KeePassXC.exe"
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        XCTAssertEqual(source.imageCalls, [])
        XCTAssertEqual(listener.store.items.count, 0)
    }

    /// An image over C2's pixel cap becomes C2's metadata-only row from its header alone; one over the GlobalSize cap
    /// is skipped and reported, and the text beside it is recorded. Neither is converted or read past its header.
    func testOverCapImageIsNotDecoded() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, reports) = try listen(source, codec)
        source.put(text: "beside a huge image", images: [.png: ClipboardImagesTests.png(width: 10_000, height: 6_000)])
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(decision?.kind == .image && decision?.record != nil, "the oversize image was not decided by C2")
        XCTAssertEqual(listener.store.items.first?.preview, "Image 10000×6000 — too large to store")
        XCTAssertEqual(listener.store.items.first?.byteCount, 0)
        XCTAssertTrue(codec.pngCalls.isEmpty, "an image over the pixel cap was converted")
        XCTAssertEqual(source.imageCalls.filter { $0.hasPrefix("bytes:") }, ["bytes:png:\(ClipboardImages.headerBytes)"])
        XCTAssertEqual(source.textReads, 0, "C2's oversize row needs no text")

        source.imageCalls = []
        source.put(text: "beside a long image", images: [.png: ClipboardImagesTests.png(width: 100, height: 100)])
        source.imageSizeOverride = ClipboardImages.maxImageBytes + 1
        let skipped = listener.clipboardDidUpdate()
        XCTAssertTrue(skipped?.kind == .text, "the clip over the byte cap did not fall to its text")
        XCTAssertEqual(listener.store.items.count, 2)
        XCTAssertTrue(listener.store.items.first.map { listener.store.text(for: $0) } == "beside a long image")
        XCTAssertTrue(codec.pngCalls.isEmpty, "an image over the byte cap was converted")
        XCTAssertEqual(source.imageCalls.filter { $0.hasPrefix("bytes:") }, ["bytes:png:\(ClipboardImages.headerBytes)"])
        XCTAssertTrue(reports.lines.contains { $0.contains("cap; not read") }, "\(reports.lines)")
    }

    /// Copy-back of an image row puts its PNG and the codec's CF_DIB, then every own-write format, and the update
    /// of that write records nothing and converts nothing.
    func testCopyBackSetsPNGAndDIBAndTheOwnWriteFormats() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec)
        source.put(images: [.dib: ClipboardImagesTests.dib(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        let row = try XCTUnwrap(listener.store.items.first)
        let png = try XCTUnwrap(listener.store.imageData(for: row))

        XCTAssertTrue(listener.copy(row))
        XCTAssertEqual(source.written.last, .image(png: png, dib: FakeCodec.dib))
        XCTAssertEqual(codec.dibCalls, [png])
        XCTAssertEqual(source.dataSets.map(\.name), ClipboardListener.ownWriteFormats.map(\.name))
        XCTAssertEqual(source.images[.png], [UInt8](png))
        XCTAssertEqual(source.images[.dib], FakeCodec.dib)

        // The own write carries the exclude format, so its update is concealed before any image call.
        source.imageCalls = []
        let own = listener.clipboardDidUpdate()
        XCTAssertTrue(own != nil && own?.record == nil, "Prosper's own image copy-back was recorded")
        XCTAssertEqual(source.imageCalls, [])
        XCTAssertEqual(codec.pngCalls.count, 1, "Prosper's own copy-back was converted")
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// A change history does not record (Prosper's own write whose own-write formats did not set, so only the
    /// sequence number tells) is decided "image" from the header alone: nothing converted, no row.
    func testUnrecordedChangeIsNotConverted() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec)
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        let row = try XCTUnwrap(listener.store.items.first)
        XCTAssertTrue(listener.copy(row))
        source.formats = [:]  // as if no own-write format had set
        source.imageCalls = []
        let own = listener.clipboardDidUpdate()
        XCTAssertTrue(own?.kind == .image && own?.record == nil, "the unrecorded image was not decided as an image")
        XCTAssertEqual(codec.pngCalls.count, 1, "an unrecorded change was converted")
        XCTAssertEqual(source.imageCalls.filter { $0.hasPrefix("bytes:") }, ["bytes:png:\(ClipboardImages.headerBytes)"])
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// A row whose PNG does not convert to CF_DIB puts nothing on the clipboard and is reported.
    func testCopyBackWithoutADIBWritesNothing() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, reports) = try listen(source, codec)
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        let row = try XCTUnwrap(listener.store.items.first)
        codec.fails = true
        XCTAssertFalse(listener.copy(row))
        XCTAssertTrue(source.written.isEmpty)
        XCTAssertTrue(reports.lines.contains { $0.contains("converts to a DIB") }, "\(reports.lines)")
    }

    /// A failed conversion records no row and is reported; the sequence number is still seen (no re-read).
    func testDecodeFailureRecordsNothing() throws {
        let source = FakeSource(), codec = FakeCodec()
        codec.fails = true
        let (listener, reports) = try listen(source, codec)
        source.put(images: [.dibV5: ClipboardImagesTests.dib(width: 4, height: 3)])
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(decision != nil && decision?.kind == nil && decision?.record == nil, "a failed image was decided")
        XCTAssertEqual(listener.store.items.count, 0)
        XCTAssertEqual(codec.pngCalls.count, 1)
        XCTAssertTrue(reports.lines.contains { $0.contains("did not convert to PNG") }, "\(reports.lines)")
        XCTAssertTrue(listener.clipboardDidUpdate() == nil, "the same clip was read again")
    }

    /// A failed conversion with text beside the image records that text, as the Mac's failed encode falls through to
    /// the text (ClipboardMonitor.read); no image row.
    func testFailedImageFallsToItsText() throws {
        let source = FakeSource(), codec = FakeCodec()
        codec.fails = true
        let (listener, _) = try listen(source, codec)
        source.put(text: "cells copied as text and picture", images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(decision?.kind == .text && decision?.record != nil, "the text beside the failed image was lost")
        XCTAssertEqual(listener.store.items.map(\.kind), [.text])
    }
}

/// #2572: the plain parts of ClipboardImages (headers, the DIB file wrap, the copy-back DIB, the alpha rule) and the
/// image row's text. Mac and Windows.
final class ClipboardImagesTests: XCTestCase {
    /// A PNG's first 33 bytes: the signature and an IHDR chunk of `width` x `height` (8-bit RGBA; CRC zero).
    static func png(width: Int, height: Int) -> [UInt8] {
        var bytes = ClipboardImages.pngSignature + [0, 0, 0, 13] + Array("IHDR".utf8)
        for value in [UInt32(width), UInt32(height)] { withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) } }
        return bytes + [8, 6, 0, 0, 0, 0, 0, 0, 0]
    }

    /// A 32bpp DIB of `width` x `height`, opaque, built by the copy-back path.
    static func dib(width: Int, height: Int) -> [UInt8] {
        ClipboardImages.dib(fromBGRA: [UInt8](repeating: 0xFF, count: width * height * 4), width: width, height: height)
            ?? []
    }

    /// A BITMAPINFOHEADER-sized header with the given fields (the rest zero).
    static func header(size: Int = 40, width: Int32, height: Int32, bitCount: UInt16, compression: UInt32,
                       colorsUsed: UInt32 = 0) -> [UInt8] {
        var bytes: [UInt8] = []
        func put32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
        put32(UInt32(size))
        put32(UInt32(bitPattern: width))
        put32(UInt32(bitPattern: height))
        bytes += [1, 0, UInt8(bitCount & 0xFF), UInt8(bitCount >> 8)]
        put32(compression)
        put32(0); put32(0); put32(0)  // size image, resolution x and y
        put32(colorsUsed)
        put32(0)
        return bytes + [UInt8](repeating: 0, count: max(0, size - 40))
    }

    func testPNGDimensions() {
        XCTAssertTrue(ClipboardImages.dimensions(of: Self.png(width: 4, height: 3), format: .png).map { $0.width == 4 && $0.height == 3 } == true)
        var noSignature = Self.png(width: 4, height: 3)
        noSignature[1] = 0
        XCTAssertTrue(ClipboardImages.dimensions(of: noSignature, format: .png) == nil)
        XCTAssertTrue(ClipboardImages.dimensions(of: Array(Self.png(width: 4, height: 3).prefix(23)), format: .png) == nil)
        XCTAssertTrue(ClipboardImages.dimensions(of: Self.png(width: 0, height: 3), format: .png) == nil)
    }

    /// A negative biHeight (top-down rows) reads as its magnitude; a short header or a zero side is none.
    func testDIBDimensionsTopDownAndBottomUp() {
        let bottomUp = Self.header(width: 4, height: 3, bitCount: 32, compression: 0)
        let topDown = Self.header(width: 4, height: -3, bitCount: 32, compression: 0)
        XCTAssertTrue(ClipboardImages.dimensions(of: bottomUp, format: .dib).map { $0.width == 4 && $0.height == 3 } == true)
        XCTAssertTrue(ClipboardImages.dimensions(of: topDown, format: .dibV5).map { $0.width == 4 && $0.height == 3 } == true)
        XCTAssertTrue(ClipboardImages.dimensions(of: Array(bottomUp.prefix(39)), format: .dib) == nil)
        XCTAssertTrue(ClipboardImages.dimensions(of: Self.header(width: 0, height: 3, bitCount: 32, compression: 0),
                                                 format: .dib) == nil)
    }

    /// Where the pixels start: after a BITMAPINFOHEADER's BI_BITFIELDS masks, inside a V5 header, after a palette;
    /// rows that do not fit and unknown fields are refused.
    func testDIBLayout() {
        let rows32 = [UInt8](repeating: 0, count: 4 * 4 * 3)
        let plain = Self.header(width: 4, height: 3, bitCount: 32, compression: 0) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(plain)?.pixelOffset, 40)
        let bitfields = Self.header(width: 4, height: 3, bitCount: 32, compression: 3) + [UInt8](repeating: 0, count: 12) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(bitfields)?.pixelOffset, 52)
        let alphaBitfields = Self.header(width: 4, height: 3, bitCount: 32, compression: 6) + [UInt8](repeating: 0, count: 16)
            + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(alphaBitfields)?.pixelOffset, 56)
        let v5 = Self.header(size: 124, width: 4, height: -3, bitCount: 32, compression: 3) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(v5)?.pixelOffset, 124)
        let v5ExtraMasks = Self.header(size: 124, width: 4, height: 3, bitCount: 32, compression: 3)
            + [UInt8](repeating: 0, count: 12) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(v5ExtraMasks)?.pixelOffset, 136)
        let v5Profile = Self.header(size: 124, width: 4, height: 3, bitCount: 32, compression: 3) + rows32
            + [UInt8](repeating: 0, count: 200)
        XCTAssertEqual(ClipboardImages.dibLayout(v5Profile)?.pixelOffset, 124, "a trailing profile moved the pixels")
        // 8bpp: a full 256-entry palette, or biClrUsed entries.
        let rows8 = [UInt8](repeating: 0, count: 4 * 3)
        let palette = Self.header(width: 4, height: 3, bitCount: 8, compression: 0) + [UInt8](repeating: 0, count: 1024) + rows8
        XCTAssertEqual(ClipboardImages.dibLayout(palette)?.pixelOffset, 40 + 1024)
        let shortPalette = Self.header(width: 4, height: 3, bitCount: 8, compression: 0, colorsUsed: 2) + [UInt8](repeating: 0, count: 8)
            + rows8
        XCTAssertEqual(ClipboardImages.dibLayout(shortPalette)?.pixelOffset, 48)
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(width: 4, height: 3, bitCount: 8, compression: 0, colorsUsed: 257)
                                                + [UInt8](repeating: 0, count: 2000)) == nil)
        // Rows that do not fit, an unknown bit count or compression.
        XCTAssertTrue(ClipboardImages.dibLayout(Array(plain.dropLast())) == nil)
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(width: 4, height: 3, bitCount: 12, compression: 0) + rows32) == nil)
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(width: 4, height: 3, bitCount: 32, compression: 4) + rows32) == nil)
        // A width whose rows overflow is refused, not trapped.
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(width: Int32.max, height: Int32.min, bitCount: 32,
                                                            compression: 0) + rows32) == nil)
    }

    /// The .bmp wrap: "BM", the file size, and bfOffBits at the pixels.
    func testBMPFileHeader() {
        let rows32 = [UInt8](repeating: 7, count: 4 * 4 * 3)
        let dib = Self.header(width: 4, height: 3, bitCount: 32, compression: 3) + [UInt8](repeating: 0, count: 12) + rows32
        let file = ClipboardImages.bmpFile(fromDIB: dib) ?? []
        XCTAssertEqual(Array(file.prefix(2)), Array("BM".utf8))
        XCTAssertEqual(file.count, 14 + dib.count)
        XCTAssertTrue(file.count >= 14)
        if file.count >= 14 {
            XCTAssertEqual(ClipboardImages.littleEndian32(file, 2), UInt32(14 + dib.count))
            XCTAssertEqual(ClipboardImages.littleEndian32(file, 10), 14 + 52)
            XCTAssertEqual(Array(file.dropFirst(14)), dib)
        }
        XCTAssertTrue(ClipboardImages.bmpFile(fromDIB: Array(dib.prefix(30))) == nil)
    }

    /// The copy-back DIB is a BITMAPINFOHEADER with a positive height, 32bpp BI_RGB, rows stored bottom row first.
    func testDIBFromBGRAIsBottomUp() {
        let top: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8], bottom: [UInt8] = [9, 10, 11, 12, 13, 14, 15, 16]
        let dib = ClipboardImages.dib(fromBGRA: top + bottom, width: 2, height: 2) ?? []
        XCTAssertEqual(dib.count, 40 + 16)
        if dib.count == 56 {
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 0), 40)
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 4), 2)
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 8), 2, "the height is not positive (bottom-up)")
            XCTAssertEqual(Array(dib[12..<16]), [1, 0, 32, 0])
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 16), 0)
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 20), 16)
            XCTAssertEqual(Array(dib[40..<48]), bottom, "the first stored row is not the bottom one")
            XCTAssertEqual(Array(dib[48..<56]), top)
            XCTAssertEqual(ClipboardImages.dibLayout(dib)?.pixelOffset, 40)
        }
        XCTAssertTrue(ClipboardImages.dib(fromBGRA: top, width: 2, height: 2) == nil, "a short buffer was taken")
        XCTAssertTrue(ClipboardImages.dib(fromBGRA: [], width: 0, height: 0) == nil)
    }

    /// Every alpha byte 0 (BI_RGB's reserved byte) reads as opaque; any alpha present is kept.
    func testAllZeroAlphaBecomesOpaque() {
        var empty: [UInt8] = [1, 2, 3, 0, 4, 5, 6, 0]
        ClipboardImages.opaqueIfAlphaIsEmpty(&empty)
        XCTAssertEqual(empty, [1, 2, 3, 255, 4, 5, 6, 255])
        var some: [UInt8] = [1, 2, 3, 0, 4, 5, 6, 128]
        ClipboardImages.opaqueIfAlphaIsEmpty(&some)
        XCTAssertEqual(some, [1, 2, 3, 0, 4, 5, 6, 128])
    }

    /// An image row reads "Image, W x H, about N KB"; an oversize image row and a renamed one keep their text.
    @MainActor
    func testImageRowText() {
        func item(_ preview: String, bytes: Int, title: String? = nil) -> ClipboardItem {
            ClipboardItem(id: Foundation.UUID(), kind: .image, createdAt: Date(), preview: preview, byteCount: bytes,
                          blobFile: "x.png", sourcePath: nil, fileName: nil, title: title)
        }
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 4×3", bytes: 1536)), "Image, 4 x 3, about 2 KB")
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 1920×1080", bytes: 300)), "Image, 1920 x 1080, about 1 KB")
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 640×480", bytes: 10 * 1024 + 511)),
                       "Image, 640 x 480, about 10 KB")
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 10000×6000 — too large to store", bytes: 0)),
                       "Image 10000×6000 — too large to store")
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 4×3", bytes: 1536, title: "diagram")), "diagram")
        // Previews not of the "Image W×H" form keep their text.
        for preview in ["Shot: 4×3", "Image 0×3", "Image 4×3×2", "Image 4x3"] {
            XCTAssertEqual(ClipboardListModel.title(of: item(preview, bytes: 1536)), preview)
        }
    }
}

#if os(Windows)
/// #2572: the WIC rows, on the Windows runner only (COM initialized here, as the shell's loop thread does).
final class ClipboardImagesWICTests: XCTestCase {
    private var comInitialized = false

    override func setUp() {
        super.setUp()
        comInitialized = CoInitializeEx(nil, Win32.coinitApartmentThreaded) >= 0
    }

    override func tearDown() {
        if comInitialized { CoUninitialize() }
        super.tearDown()
    }

    /// Distinct BGRA pixels, top-down, alpha 255.
    private func pixels(width: Int, height: Int) -> [UInt8] {
        (0..<(width * height)).flatMap { [UInt8($0 * 7 % 256), UInt8($0 * 13 % 256), UInt8($0 * 29 % 256), 255] }
    }

    /// DIB to PNG to DIB keeps the size and every pixel in place (the bottom-up copy-back DIB comes back as built).
    func testDIBRoundTripsThroughPNG() throws {
        let codec = WICImageCodec()
        let source = pixels(width: 4, height: 3)
        let dib = try XCTUnwrap(ClipboardImages.dib(fromBGRA: source, width: 4, height: 3))
        let png = try XCTUnwrap(codec.png(from: dib, format: .dib))
        XCTAssertEqual(png.width, 4)
        XCTAssertEqual(png.height, 3)
        XCTAssertTrue(ClipboardImages.dimensions(of: [UInt8](png.png), format: .png).map { $0.width == 4 && $0.height == 3 } == true)
        XCTAssertEqual(codec.dib(fromPNG: png.png), dib)
        // The PNG path itself: decoded and encoded again, same size.
        let again = try XCTUnwrap(codec.png(from: [UInt8](png.png), format: .png))
        XCTAssertEqual(again.width, 4)
        XCTAssertEqual(codec.dib(fromPNG: again.png), dib)
    }

    /// A top-down DIB (negative height) and a BI_BITFIELDS DIB with its masks after the header decode the right way up.
    func testTopDownAndBitfieldsDIBs() throws {
        let codec = WICImageCodec()
        let source = pixels(width: 3, height: 2)
        let bottomUp = try XCTUnwrap(ClipboardImages.dib(fromBGRA: source, width: 3, height: 2))
        var topDown = ClipboardImagesTests.header(width: 3, height: -2, bitCount: 32, compression: 0)
        topDown += source
        let fromTopDown = try XCTUnwrap(codec.png(from: topDown, format: .dibV5))
        XCTAssertEqual(codec.dib(fromPNG: fromTopDown.png), bottomUp, "the top-down rows came out flipped")
        var masks: [UInt8] = []
        for mask: UInt32 in [0x00FF_0000, 0x0000_FF00, 0x0000_00FF] {
            withUnsafeBytes(of: mask.littleEndian) { masks.append(contentsOf: $0) }
        }
        let bitfields = ClipboardImagesTests.header(width: 3, height: 2, bitCount: 32, compression: 3) + masks
            + Array(bottomUp.dropFirst(40))
        let fromBitfields = try XCTUnwrap(codec.png(from: bitfields, format: .dib))
        XCTAssertEqual(fromBitfields.width, 3)
        XCTAssertEqual(fromBitfields.height, 2)
    }

    /// A 32bpp DIB whose alpha bytes are all 0 comes out opaque, not transparent.
    func testZeroAlphaDIBIsOpaque() throws {
        let codec = WICImageCodec()
        var source = pixels(width: 2, height: 2)
        for index in stride(from: 3, to: source.count, by: 4) { source[index] = 0 }
        let dib = try XCTUnwrap(ClipboardImages.dib(fromBGRA: source, width: 2, height: 2))
        let png = try XCTUnwrap(codec.png(from: dib, format: .dib))
        let back = try XCTUnwrap(codec.dib(fromPNG: png.png))
        XCTAssertEqual(back.count, 40 + 16)
        for index in stride(from: 40 + 3, to: back.count, by: 4) { XCTAssertEqual(back[index], 255) }
    }

    /// Bytes that are no image convert to nothing, in both directions.
    func testGarbageDoesNotConvert() {
        let codec = WICImageCodec()
        XCTAssertTrue(codec.png(from: [UInt8](repeating: 0x5A, count: 64), format: .png) == nil)
        XCTAssertTrue(codec.png(from: ClipboardImagesTests.png(width: 4, height: 3), format: .png) == nil,
                      "a PNG with no image data converted")
        XCTAssertTrue(codec.dib(fromPNG: Data([1, 2, 3])) == nil)
    }
}
#endif

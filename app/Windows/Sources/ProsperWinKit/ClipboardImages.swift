// Clipboard images (#2572, W8; docs/windows-app-design.md section 4 "Clipboard listener" and section 6 row W8).
//
//   - Capture (ClipboardListener.read): after the files and before the text, as C2 orders kinds, the registered "PNG"
//     format, else CF_DIBV5, else CF_DIB. Each is measured first: its header (`headerBytes`, no decoding) gives the
//     pixel size, so an image over C2's pixel cap becomes C2's metadata-only row without a decode, and GlobalSize over
//     `maxImageBytes` is skipped and reported before any decode. The bytes are copied out inside the open section
//     (#2604: once, a DIB after `fileHeaderSize` bytes of room for its BITMAPFILEHEADER) and converted after
//     CloseClipboard, so no conversion holds the clipboard open.
//   - Conversion (`ClipboardImageCodec`, WIC on Windows): the bytes are decoded (a DIB is given a BITMAPFILEHEADER in
//     that room and read by WIC's BMP decoder, which handles top-down and bottom-up rows and palettes; #2604 n2:
//     BI_BITFIELDS only with the masks `dibLayout` allows), converted to 32bpp BGRA and encoded as PNG. A DIB whose
//     every alpha byte is 0 (a 32bpp BI_RGB DIB, whose fourth byte is reserved) is made opaque, as Windows itself
//     draws it. The PNG goes into C2's image path, as the Mac's image record does (ClipboardCapture.imagePayload:
//     the soft cap, the "Image W×H" row, the blob and its sha256).
//   - Copy-back: the stored PNG under the registered "PNG" format and a CF_DIB converted from it (32bpp BI_RGB,
//     bottom-up, #2604 n4: flattened onto white), through ClipboardListener.writeOwn, so the own-write formats follow.
//
// #2604 (QA q1595 n1): no conversion runs on the main queue. Both directions run on `ClipboardImages.imageWorker`, one
// dedicated thread that initializes COM for itself (#2606 n2: CoInitializeEx with COINIT_MULTITHREADED, as the thread
// never pumps messages); the listener records or writes the result on the main queue (ClipboardListener.swift).
// #2606: every recorded capture, text and files too, is sealed there in copy order (blob encryption, disk write). Every
// interface is called by vtable slot, as UIAutomationFocus does, so nothing depends on the importer bringing
// wincodec.h into Swift.
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// #2572: the clipboard image formats, in the order the listener tries them.
public enum ClipboardImageFormat: String, Sendable, CaseIterable {
    /// The registered "PNG" format (browsers, Office, the Snipping Tool).
    case png
    /// CF_DIBV5 (Windows synthesizes it from CF_DIB and CF_BITMAP).
    case dibV5
    /// CF_DIB.
    case dib

    var isDIB: Bool { self != .png }
}

/// #2572: a converted image: the PNG and its pixel size.
public struct ClipboardPNG: Sendable, Equatable {
    public var png: Data
    public var width: Int
    public var height: Int

    public init(png: Data, width: Int, height: Int) {
        self.png = png
        self.width = width
        self.height = height
    }
}

/// #2572: the seam around the image conversion (WIC on Windows; the tests use a fake). #2604: called on the image
/// worker's thread, never on the main queue, so it is Sendable.
public protocol ClipboardImageCodec: Sendable {
    /// A clipboard image's bytes as PNG; nil when the decode or the encode failed. #2604: `bytes` is the one copy the
    /// listener read, handed over: for a DIB format its first `ClipboardImages.leadingBytes(for:)` bytes are room for
    /// the BITMAPFILEHEADER, written in place. The codec may empty it once decoded.
    func png(from bytes: inout [UInt8], format: ClipboardImageFormat) -> ClipboardPNG?
    /// CF_DIB bytes (BITMAPINFOHEADER, 32bpp BI_RGB, bottom-up, flattened onto white) from a PNG; nil when the decode
    /// failed.
    func dib(fromPNG png: Data) -> [UInt8]?
}

/// #2604: where image conversions run, off the main queue. `run` returns at once; jobs run one at a time, in order.
/// #2606: the listener's captures run here too, and rely on that order for copy order.
public protocol ClipboardImageWorker: AnyObject, Sendable {
    func run(_ job: @escaping @Sendable () -> Void)
}

/// #2604: one dedicated thread, started by the first job, that runs jobs in order. On Windows it initializes COM for
/// itself first (#2606 n2: CoInitializeEx(COINIT_MULTITHREADED): the thread waits on a condition and never pumps
/// messages, so it must not be a single-threaded apartment, whose COM calls into it need a pump; a failure leaves WIC's
/// factory uncreated, so each conversion fails and the listener reports it). `stop` ends the thread once its queue is
/// empty (tests; the shell's worker lives as long as the process).
public final class ClipboardImageThread: ClipboardImageWorker, @unchecked Sendable {
    private let name: String
    private let condition = NSCondition()
    private var jobs: [@Sendable () -> Void] = []
    private var started = false
    private var stopping = false

    public init(name: String) {
        self.name = name
    }

    public func run(_ job: @escaping @Sendable () -> Void) {
        condition.lock()
        jobs.append(job)
        if !started {
            started = true
            let thread = Thread { [self] in loop() }
            thread.name = name
            thread.start()
        }
        condition.signal()
        condition.unlock()
    }

    /// Ends the thread after the jobs already queued.
    public func stop() {
        condition.lock()
        stopping = true
        condition.signal()
        condition.unlock()
    }

    private func loop() {
        #if os(Windows)
        let com = CoInitializeEx(nil, Win32.coinitMultithreaded)
        defer { if com >= 0 { CoUninitialize() } }
        #endif
        while true {
            condition.lock()
            while jobs.isEmpty, !stopping { condition.wait() }
            if jobs.isEmpty {
                condition.unlock()
                return
            }
            let job = jobs.removeFirst()
            condition.unlock()
            job()
        }
    }
}

/// #2572: the plain parts of the image path (header parsing, the DIB file wrap, the copy-back DIB) and the codec.
public enum ClipboardImages {
    /// The registered clipboard format name for PNG bytes.
    public static let pngFormatName = "PNG"
    /// The bytes read to size an image: a BITMAPV5HEADER (124), more than a PNG's IHDR needs (24).
    public static let headerBytes = 124
    /// The GlobalSize cap, checked before any decode: a 32bpp DIB at C2's pixel cap, plus room for its header, masks,
    /// palette and colour profile. A ≤32bpp DIB over it is over the pixel cap too; a PNG over it is pathological.
    public static let maxImageBytes = ClipboardCapture.maxImagePixels * 4 + 64 * 1024
    /// The bytes every PNG starts with.
    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    /// BITMAPINFOHEADER's size; BITMAPFILEHEADER's.
    static let infoHeaderSize = 40
    static let fileHeaderSize = 14
    /// biCompression values (wingdi.h).
    static let biRGB: UInt32 = 0, biRLE8: UInt32 = 1, biRLE4: UInt32 = 2, biBitfields: UInt32 = 3
    static let biAlphaBitfields: UInt32 = 6

    /// #2604: the one worker every listener's conversions run on (started by its first job).
    public static let imageWorker: any ClipboardImageWorker = ClipboardImageThread(name: "Prosper clipboard images")

    /// #2604: the room the listener's one read leaves before an image's bytes: a DIB's BITMAPFILEHEADER, so the codec
    /// writes it in place instead of copying the DIB into a .bmp file.
    public static func leadingBytes(for format: ClipboardImageFormat) -> Int {
        format.isDIB ? fileHeaderSize : 0
    }

    /// The pixel size a header states, without decoding; nil when it is not a header of that format.
    public static func dimensions(of header: [UInt8], format: ClipboardImageFormat) -> (width: Int, height: Int)? {
        format.isDIB ? dibDimensions(header) : pngDimensions(header)
    }

    /// A PNG's IHDR width and height (big-endian, at bytes 16 and 20); nil without the signature and IHDR, or a 0 side.
    static func pngDimensions(_ bytes: [UInt8]) -> (width: Int, height: Int)? {
        guard bytes.count >= 24, Array(bytes[0..<8]) == pngSignature, Array(bytes[12..<16]) == Array("IHDR".utf8) else {
            return nil
        }
        let width = Int(bigEndian32(bytes, 16)), height = Int(bigEndian32(bytes, 20))
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }

    /// A DIB's biWidth and |biHeight| (a negative height is a top-down DIB); nil when the header is short or a side is 0.
    /// #2604: the DIB starts at `base` (`fileHeaderSize` in the listener's read, so it is not copied out).
    static func dibDimensions(_ bytes: [UInt8], at base: Int = 0) -> (width: Int, height: Int)? {
        guard base >= 0, base <= bytes.count, bytes.count - base >= infoHeaderSize,
              Int(littleEndian32(bytes, base)) >= infoHeaderSize else { return nil }
        let width = Int(Int32(bitPattern: littleEndian32(bytes, base + 4)))
        let height = Int(Int32(bitPattern: littleEndian32(bytes, base + 8))).magnitude
        guard width > 0, height > 0 else { return nil }
        return (width, Int(height))
    }

    /// #2604 n2: BI_BITFIELDS / BI_ALPHABITFIELDS channel masks.
    struct Masks: Equatable {
        var red: UInt32, green: UInt32, blue: UInt32, alpha: UInt32
    }

    /// #2604 n2: the masks WIC's BMP decoder is given, per bit count: the 16bpp 5-6-5 and 5-5-5 layouts and 32bpp BGR
    /// (alpha in the top byte or none). Any other mask (an RGBA-order 32bpp DIB, R 0xFF and B 0xFF0000, among them)
    /// is refused by `dibLayout`, so the clip falls back to its text: WIC is not proven to honour arbitrary masks
    /// (read as BGR they would swap red and blue), and a wrong-coloured image row is worse than none.
    static func masksAllowed(_ masks: Masks, bitCount: Int) -> Bool {
        let rgb = [masks.red, masks.green, masks.blue]
        switch bitCount {
        case 16:
            return masks.alpha == 0 && (rgb == [0xF800, 0x07E0, 0x001F] || rgb == [0x7C00, 0x03E0, 0x001F])
        case 32:
            return rgb == [0x00FF_0000, 0x0000_FF00, 0x0000_00FF] && (masks.alpha == 0 || masks.alpha == 0xFF00_0000)
        default:
            return false
        }
    }

    /// #2604 n2: a bitfields DIB's masks. After a BITMAPINFOHEADER they follow it (three; a fourth, alpha, for
    /// BI_ALPHABITFIELDS); a V2 or later header (52 bytes or more) holds them at the same offsets, alpha from a V3 (56)
    /// on. Nil for a header between 40 and 52 bytes, which has no room for them. The caller checked the bytes reach.
    static func bitfieldMasks(_ bytes: [UInt8], at base: Int, headerSize: Int, compression: UInt32) -> Masks? {
        let alpha: UInt32
        if headerSize == infoHeaderSize {
            alpha = compression == biAlphaBitfields ? littleEndian32(bytes, base + 52) : 0
        } else if headerSize >= 52 {
            alpha = headerSize >= 56 ? littleEndian32(bytes, base + 52) : 0
        } else {
            return nil
        }
        return Masks(red: littleEndian32(bytes, base + 40), green: littleEndian32(bytes, base + 44),
                     blue: littleEndian32(bytes, base + 48), alpha: alpha)
    }

    /// Where a DIB's pixels start and that they fit.
    struct DIBLayout: Equatable {
        var headerSize: Int
        var bitCount: Int
        var compression: UInt32
        /// The header, then (a BITMAPINFOHEADER with BI_BITFIELDS or BI_ALPHABITFIELDS) its 3 or 4 masks, then the
        /// colour table.
        var pixelOffset: Int
    }

    /// A DIB's layout; nil when its header is short or unknown, its colour table is out of range, (#2604 n2) its
    /// bitfields masks are not ones `masksAllowed` takes, or (uncompressed) its rows do not fit in the bytes. Every
    /// product is overflow-checked: the fields come from another process. #2604: the DIB starts at `base` in
    /// `bytes`; `pixelOffset` counts from the DIB's start.
    static func dibLayout(_ bytes: [UInt8], at base: Int = 0) -> DIBLayout? {
        guard let size = dibDimensions(bytes, at: base) else { return nil }
        let count = bytes.count - base  // dibDimensions checked base <= bytes.count
        let width = size.width, height = size.height
        let headerSize = Int(littleEndian32(bytes, base))
        guard headerSize <= count else { return nil }
        let bitCount = Int(UInt16(bytes[base + 14]) | UInt16(bytes[base + 15]) << 8)
        let compression = littleEndian32(bytes, base + 16)
        let colorsUsed = Int(littleEndian32(bytes, base + 32))
        guard [1, 4, 8, 16, 24, 32].contains(bitCount),
              [biRGB, biRLE8, biRLE4, biBitfields, biAlphaBitfields].contains(compression) else { return nil }
        var masks = 0
        if headerSize == infoHeaderSize, compression == biBitfields { masks = 12 }
        if headerSize == infoHeaderSize, compression == biAlphaBitfields { masks = 16 }
        let colors: Int
        if bitCount <= 8 {
            let most = 1 << bitCount
            guard colorsUsed <= most else { return nil }
            colors = colorsUsed == 0 ? most : colorsUsed
        } else {
            guard colorsUsed <= 256 else { return nil }
            colors = colorsUsed
        }
        var pixelOffset = headerSize + masks + colors * 4
        guard pixelOffset <= count else { return nil }
        if compression == biBitfields || compression == biAlphaBitfields {
            guard let found = bitfieldMasks(bytes, at: base, headerSize: headerSize, compression: compression),
                  masksAllowed(found, bitCount: bitCount) else { return nil }
        }
        if compression != biRLE8, compression != biRLE4 {
            let (bits, o1) = width.multipliedReportingOverflow(by: bitCount)
            guard !o1, bits <= Int.max - 31 else { return nil }
            let rowBytes = (bits + 31) / 32 * 4
            let (rows, o2) = rowBytes.multipliedReportingOverflow(by: height)
            guard !o2, rows <= count - pixelOffset else { return nil }
            // A V4 or V5 header holds its masks, yet a writer may still put the three BI_BITFIELDS masks after it, as
            // after a BITMAPINFOHEADER (not verified against a real writer here: a guard). Taken only when the bytes
            // are exactly that much longer than header and rows, so a DIB with a trailing colour profile is not
            // shifted.
            if headerSize > infoHeaderSize, compression == biBitfields, count - pixelOffset - rows == 12 {
                pixelOffset += 12
            }
        }
        return DIBLayout(headerSize: headerSize, bitCount: bitCount, compression: compression, pixelOffset: pixelOffset)
    }

    /// #2604: makes `file` a .bmp file for WIC's BMP decoder in place: its first `fileHeaderSize` bytes (the room the
    /// listener's read left) get the BITMAPFILEHEADER ("BM", the file size, bfOffBits at the pixels) of the DIB after
    /// them. No copy (the parent built a second array, `bmpFile`). False, `file` untouched, when it is shorter than
    /// the header, `dibLayout` refuses the DIB, or the file size does not fit a DWORD.
    static func writeFileHeader(_ file: inout [UInt8]) -> Bool {
        // dibLayout refuses bytes shorter than the header plus a BITMAPINFOHEADER (dibDimensions' base check).
        guard file.count <= Int(UInt32.max), let layout = dibLayout(file, at: fileHeaderSize) else { return false }
        var header: [UInt8] = Array("BM".utf8)
        appendLittleEndian32(UInt32(file.count), to: &header)
        appendLittleEndian32(0, to: &header)
        appendLittleEndian32(UInt32(fileHeaderSize + layout.pixelOffset), to: &header)
        for index in 0..<fileHeaderSize { file[index] = header[index] }
        return true
    }

    /// #2604 n4: straight-alpha BGRA pixels composited onto white, every alpha byte then 255: the copy-back CF_DIB is
    /// BI_RGB, whose fourth byte is reserved, so a reader that ignores it would show a transparent pixel's colour as
    /// opaque, and one that reads it as alpha would differ from the first. The PNG beside it keeps the alpha.
    static func flattenOntoWhite(_ pixels: inout [UInt8]) {
        guard pixels.count % 4 == 0 else { return }
        for start in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[start + 3])
            if alpha == 255 { continue }
            for channel in start..<(start + 3) {
                pixels[channel] = UInt8((Int(pixels[channel]) * alpha + 255 * (255 - alpha) + 127) / 255)
            }
            pixels[start + 3] = 255
        }
    }

    /// CF_DIB for copy-back: a BITMAPINFOHEADER (positive height: bottom-up, the layout every reader takes), 32bpp
    /// BI_RGB, then the rows from the bottom one up. `pixels` is top-down 32bpp BGRA. Nil when the sizes disagree.
    public static func dib(fromBGRA pixels: [UInt8], width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0, width <= Int(Int32.max), height <= Int(Int32.max) else { return nil }
        let (rowBytes, o1) = width.multipliedReportingOverflow(by: 4)
        let (size, o2) = rowBytes.multipliedReportingOverflow(by: height)
        guard !o1, !o2, size == pixels.count, size <= Int(UInt32.max) - infoHeaderSize else { return nil }
        var dib: [UInt8] = []
        dib.reserveCapacity(infoHeaderSize + size)
        appendLittleEndian32(UInt32(infoHeaderSize), to: &dib)
        appendLittleEndian32(UInt32(width), to: &dib)
        appendLittleEndian32(UInt32(height), to: &dib)
        dib.append(contentsOf: [1, 0, 32, 0])  // biPlanes 1, biBitCount 32
        appendLittleEndian32(biRGB, to: &dib)
        appendLittleEndian32(UInt32(size), to: &dib)
        for _ in 0..<4 { appendLittleEndian32(0, to: &dib) }  // resolution x and y, colours used and important
        for row in stride(from: height - 1, through: 0, by: -1) {
            dib.append(contentsOf: pixels[(row * rowBytes)..<(row * rowBytes + rowBytes)])
        }
        return dib
    }

    /// A DIB's 32bpp pixels whose every alpha byte is 0 are opaque: BI_RGB's fourth byte is reserved and most writers
    /// leave it 0, which as alpha would make the PNG fully transparent. Pixels with any alpha are left as they are.
    static func opaqueIfAlphaIsEmpty(_ pixels: inout [UInt8]) {
        guard pixels.count >= 4, pixels.count % 4 == 0 else { return }
        for index in stride(from: 3, to: pixels.count, by: 4) where pixels[index] != 0 { return }
        for index in stride(from: 3, to: pixels.count, by: 4) { pixels[index] = 255 }
    }

    /// The codec the shell uses: WIC on Windows; on the Mac (tests only) one that converts nothing.
    public static func platformCodec() -> any ClipboardImageCodec {
        #if os(Windows)
        return WICImageCodec()
        #else
        return UnavailableImageCodec()
        #endif
    }

    #if os(Windows)
    /// #2572, `Prosper.exe --selftest` "images" (CI only: it overwrites the real clipboard, as clipboardSelfTest does).
    /// With COM initialized here (this thread is not runShell's loop): a generated 4x3 32bpp DIB goes on the clipboard
    /// as CF_DIB (owned by `owner`), one ClipboardListener update over Win32ClipboardSource and WIC reads it into a
    /// store under the temp folder (removed after), which must hold one image row of 4 x 3 whose blob is a PNG of 4 x
    /// 3. That row is copied back, and the registered "PNG", CF_DIB and the exclude format must then be on the
    /// clipboard, and the copy-back's own update must record nothing. Nil when it passed, else what failed.
    /// #2604: this thread no longer initializes COM: both conversions run on `imageWorker`, which does it for itself,
    /// so a worker without COM fails here. The update answers C2's "image, encode later" at once; the test then waits
    /// up to `selfTestWait` for the conversion (ClipboardListener.waitForImageWork), and again for the copy-back's,
    /// and neither conversion may have run on this (the loop's, the main) thread.
    @MainActor
    public static func selfTest(owner: Int, log: (String) -> Void) -> String? {
        var pixels: [UInt8] = []
        for index in 0..<12 { pixels.append(contentsOf: [UInt8(index * 20), 0x80, UInt8(255 - index * 20), 0xFF]) }
        guard let dib = dib(fromBGRA: pixels, width: 4, height: 3) else { return "images: the test DIB did not build" }

        let window = HWND(bitPattern: owner)
        guard OpenClipboard(window) else { return "images: OpenClipboard failed, error \(GetLastError())" }
        let emptied = EmptyClipboard()
        let put = emptied && Win32ClipboardSource.set(Win32.cfDib, dib)
        _ = CloseClipboard()
        guard put else { return "images: putting the test DIB failed, error \(GetLastError())" }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prosper-images-selftest-\(Foundation.UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(dir: dir, keySource: { ClipboardCrypto.key(secret: "prosper-images-selftest") },
                                   maxItems: { 10 })
        // No start(): with no last sequence number this one update reads.
        let codec = MainThreadCountingCodec(platformCodec())
        let listener = ClipboardListener(source: Win32ClipboardSource(owner: window), store: store, codec: codec)
        var reports: [String] = []
        listener.report = { reports.append($0) }
        guard let decision = listener.clipboardDidUpdate() else {
            return "images: the update read nothing (\(reports.joined(separator: ", ")))"
        }
        guard listener.waitForImageWork(timeout: selfTestWait) else {
            return "images: the conversion did not finish within \(Int(selfTestWait)) s"
        }
        guard decision.kind == .image, decision.record != nil, store.items.count == 1, let row = store.items.first,
              row.kind == .image, row.preview == "Image 4×3", let png = store.imageData(for: row),
              let size = pngDimensions([UInt8](png)), size.width == 4, size.height == 3 else {
            return "images: the DIB was not recorded as a 4 x 3 image (decided \(String(describing: decision.kind)), "
                + "\(store.items.count) rows, \(store.items.first?.preview ?? "none"); \(reports.joined(separator: ", ")))"
        }
        log("images: CF_DIB 4x3 recorded as a \(png.count)-byte PNG")

        var copied: Bool?
        listener.copy(row) { copied = $0 }
        guard listener.waitForImageWork(timeout: selfTestWait) else {
            return "images: the copy-back's conversion did not finish within \(Int(selfTestWait)) s"
        }
        guard copied == true else { return "images: copy-back failed (\(reports.joined(separator: ", ")))" }
        let counts = codec.counts
        guard counts.calls == 2, counts.onMain == 0 else {
            return "images: \(counts.onMain) of \(counts.calls) conversions ran on the loop thread (2 expected, none there)"
        }
        let pngFormat = pngFormatName.withCString(encodedAs: UTF16.self) { RegisterClipboardFormatW($0) }
        let exclude = ClipboardListener.excludeFormat.withCString(encodedAs: UTF16.self) { RegisterClipboardFormatW($0) }
        guard pngFormat != 0, IsClipboardFormatAvailable(pngFormat), IsClipboardFormatAvailable(Win32.cfDib),
              exclude != 0, IsClipboardFormatAvailable(exclude) else {
            return "images: after copy-back PNG \(pngFormat != 0 && IsClipboardFormatAvailable(pngFormat)), CF_DIB "
                + "\(IsClipboardFormatAvailable(Win32.cfDib)), exclude \(exclude != 0 && IsClipboardFormatAvailable(exclude))"
        }
        guard let own = listener.clipboardDidUpdate() else { return "images: the copy-back's update read nothing" }
        if own.record != nil || store.items.count != 1 {
            return "images: Prosper's own image copy-back was recorded (\(store.items.count) rows)"
        }
        return nil
    }
    #else
    /// The Mac build's stub: there is no Win32 clipboard or WIC.
    @MainActor
    public static func selfTest(owner: Int, log: (String) -> Void) -> String? { nil }
    #endif

    /// #2604: the self-test's bound on each conversion of its 4 x 3 image (a cold WIC start included).
    static let selfTestWait: TimeInterval = 10

    static func littleEndian32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[at + $1]) << (8 * UInt32($1)) }
    }

    static func bigEndian32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[at + $1]) }
    }

    static func appendLittleEndian32(_ value: UInt32, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }
}

#if os(Windows)
extension Win32 {
    /// #2606 n2: COINIT_MULTITHREADED (objbase.h), the image worker's apartment.
    static let coinitMultithreaded: DWORD = 0x0
}
#endif

/// The Mac build's codec: no WIC, so nothing converts (the listener then records no image, as a failed decode).
final class UnavailableImageCodec: ClipboardImageCodec {
    func png(from bytes: inout [UInt8], format: ClipboardImageFormat) -> ClipboardPNG? { nil }
    func dib(fromPNG png: Data) -> [UInt8]? { nil }
}

/// #2604: a codec that counts the calls made on the main thread, around another (the self-test's proof that the
/// shell's conversions run on the worker).
final class MainThreadCountingCodec: ClipboardImageCodec, @unchecked Sendable {
    private let inner: any ClipboardImageCodec
    private let lock = NSLock()
    private var calls = 0, mainCalls = 0

    init(_ inner: any ClipboardImageCodec) {
        self.inner = inner
    }

    /// (every call, the calls made on the main thread).
    var counts: (calls: Int, onMain: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (calls, mainCalls)
    }

    private func count() {
        let onMain = Thread.isMainThread
        lock.lock()
        calls += 1
        if onMain { mainCalls += 1 }
        lock.unlock()
    }

    func png(from bytes: inout [UInt8], format: ClipboardImageFormat) -> ClipboardPNG? {
        count()
        return inner.png(from: &bytes, format: format)
    }

    func dib(fromPNG png: Data) -> [UInt8]? {
        count()
        return inner.dib(fromPNG: png)
    }
}

#if os(Windows)
/// #2572: the WIC codec. A factory per conversion (CoCreateInstance on the calling thread's apartment: #2604, the
/// image worker's); every interface it hands out is released before the call returns.
final class WICImageCodec: ClipboardImageCodec {
    /// #2604: the bytes are read where they lie (a DIB's file header written into its room), and emptied once decoded
    /// so they are not held through the encode.
    func png(from bytes: inout [UInt8], format: ClipboardImageFormat) -> ClipboardPNG? {
        if format.isDIB, !ClipboardImages.writeFileHeader(&bytes) { return nil }
        guard let factory = WIC.factory() else { return nil }
        defer { factory.release() }
        let decodedOrNil = bytes.withUnsafeBytes { WIC.decodeBGRA($0, factory: factory) }
        bytes = []
        guard var decoded = decodedOrNil else { return nil }
        if format.isDIB { ClipboardImages.opaqueIfAlphaIsEmpty(&decoded.pixels) }
        guard let png = WIC.encodePNG(decoded, factory: factory) else { return nil }
        return ClipboardPNG(png: png, width: decoded.width, height: decoded.height)
    }

    /// #2604: the PNG is read in place; n4: the pixels are flattened onto white before the DIB is built.
    func dib(fromPNG png: Data) -> [UInt8]? {
        guard let factory = WIC.factory() else { return nil }
        defer { factory.release() }
        guard var decoded = png.withUnsafeBytes({ WIC.decodeBGRA($0, factory: factory) }) else { return nil }
        ClipboardImages.flattenOntoWhite(&decoded.pixels)
        return ClipboardImages.dib(fromBGRA: decoded.pixels, width: decoded.width, height: decoded.height)
    }
}

/// One COM interface pointer this code holds a reference to.
struct COMInterface {
    let raw: UnsafeMutableRawPointer

    /// The function in vtable slot `index`.
    func method<T>(_ index: Int, _ type: T.Type) -> T {
        let vtable = raw.load(as: UnsafePointer<UnsafeRawPointer>.self)
        return unsafeBitCast(vtable[index], to: T.self)
    }

    /// IUnknown::Release (slot 2).
    func release() {
        _ = method(2, WIC.Release.self)(raw)
    }
}

/// WIC (wincodec.h) by vtable slot. Slots count IUnknown's QueryInterface, AddRef, Release as 0-2.
enum WIC {
    typealias Out = UnsafeMutablePointer<UnsafeMutableRawPointer?>
    typealias Release = @convention(c) (UnsafeMutableRawPointer) -> UInt32
    /// IWICImagingFactory::CreateStream(IWICStream**).
    typealias CreateStream = @convention(c) (UnsafeMutableRawPointer, Out) -> Int32
    /// IWICStream::InitializeFromMemory(BYTE*, DWORD).
    typealias InitializeFromMemory = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>, UInt32) -> Int32
    /// IWICImagingFactory::CreateDecoderFromStream(IStream*, const GUID* vendor, WICDecodeOptions, IWICBitmapDecoder**).
    typealias CreateDecoderFromStream = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer,
                                                        UnsafePointer<GUID>?, Int32, Out) -> Int32
    /// IWICBitmapDecoder::GetFrame(UINT, IWICBitmapFrameDecode**).
    typealias GetFrame = @convention(c) (UnsafeMutableRawPointer, UInt32, Out) -> Int32
    /// IWICImagingFactory::CreateFormatConverter(IWICFormatConverter**).
    typealias CreateFormatConverter = @convention(c) (UnsafeMutableRawPointer, Out) -> Int32
    /// IWICFormatConverter::Initialize(IWICBitmapSource*, REFWICPixelFormatGUID, WICBitmapDitherType, IWICPalette*,
    /// double alphaThresholdPercent, WICBitmapPaletteType).
    typealias ConverterInitialize = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer,
                                                    UnsafePointer<GUID>, Int32, UnsafeMutableRawPointer?, Double,
                                                    Int32) -> Int32
    /// IWICBitmapSource::GetSize(UINT*, UINT*).
    typealias GetSize = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt32>,
                                        UnsafeMutablePointer<UInt32>) -> Int32
    /// IWICBitmapSource::CopyPixels(const WICRect*, UINT stride, UINT bufferSize, BYTE*).
    typealias CopyPixels = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer?, UInt32, UInt32,
                                           UnsafeMutablePointer<UInt8>) -> Int32
    /// IWICImagingFactory::CreateEncoder(REFGUID container, const GUID* vendor, IWICBitmapEncoder**).
    typealias CreateEncoder = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<GUID>, UnsafePointer<GUID>?,
                                              Out) -> Int32
    /// IWICBitmapEncoder::Initialize(IStream*, WICBitmapEncoderCacheOption).
    typealias EncoderInitialize = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int32) -> Int32
    /// IWICBitmapEncoder::CreateNewFrame(IWICBitmapFrameEncode**, IPropertyBag2**).
    typealias CreateNewFrame = @convention(c) (UnsafeMutableRawPointer, Out, Out?) -> Int32
    /// IWICBitmapFrameEncode::Initialize(IPropertyBag2*).
    typealias FrameInitialize = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer?) -> Int32
    /// IWICBitmapFrameEncode::SetSize(UINT, UINT).
    typealias SetSize = @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32) -> Int32
    /// IWICBitmapFrameEncode::SetPixelFormat(WICPixelFormatGUID*), in and out.
    typealias SetPixelFormat = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<GUID>) -> Int32
    /// IWICBitmapFrameEncode::WritePixels(UINT lineCount, UINT stride, UINT bufferSize, BYTE*).
    typealias WritePixels = @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32, UInt32,
                                            UnsafeMutablePointer<UInt8>) -> Int32
    /// IWICBitmapFrameEncode::Commit() and IWICBitmapEncoder::Commit().
    typealias Commit = @convention(c) (UnsafeMutableRawPointer) -> Int32
    /// IStream::Seek(LARGE_INTEGER, DWORD origin, ULARGE_INTEGER*): LARGE_INTEGER is 8 bytes passed by value.
    typealias Seek = @convention(c) (UnsafeMutableRawPointer, Int64, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32
    /// ole32's CreateStreamOnHGlobal(HGLOBAL, BOOL fDeleteOnRelease, LPSTREAM*) and GetHGlobalFromStream(IStream*,
    /// HGLOBAL*), loaded by name so no IStream type from the importer is needed.
    typealias CreateStreamOnHGlobal = @convention(c) (UnsafeMutableRawPointer?, Int32, Out) -> Int32
    typealias GetHGlobalFromStream = @convention(c) (UnsafeMutableRawPointer, Out) -> Int32

    // IWICImagingFactory (IUnknown 0-2, then CreateDecoderFromFilename 3, CreateDecoderFromStream 4,
    // CreateDecoderFromFileHandle 5, CreateComponentInfo 6, CreateDecoder 7, CreateEncoder 8, CreatePalette 9,
    // CreateFormatConverter 10, CreateBitmapScaler 11, CreateBitmapClipper 12, CreateBitmapFlipRotator 13,
    // CreateStream 14).
    static let slotCreateDecoderFromStream = 4
    static let slotCreateEncoder = 8
    static let slotCreateFormatConverter = 10
    static let slotCreateStream = 14
    // IStream (ISequentialStream Read 3, Write 4; Seek 5 ... Clone 13), then IWICStream InitializeFromIStream 14,
    // InitializeFromFilename 15, InitializeFromMemory 16.
    static let slotSeek = 5
    static let slotInitializeFromMemory = 16
    // IWICBitmapDecoder (QueryCapability 3, Initialize 4, GetContainerFormat 5, GetDecoderInfo 6, CopyPalette 7,
    // GetMetadataQueryReader 8, GetPreview 9, GetColorContexts 10, GetThumbnail 11, GetFrameCount 12, GetFrame 13).
    static let slotGetFrame = 13
    // IWICBitmapSource (GetSize 3, GetPixelFormat 4, GetResolution 5, CopyPalette 6, CopyPixels 7), then
    // IWICFormatConverter Initialize 8.
    static let slotGetSize = 3
    static let slotCopyPixels = 7
    static let slotConverterInitialize = 8
    // IWICBitmapEncoder (Initialize 3, GetContainerFormat 4, GetEncoderInfo 5, SetColorContexts 6, SetPalette 7,
    // SetThumbnail 8, SetPreview 9, CreateNewFrame 10, Commit 11).
    static let slotEncoderInitialize = 3
    static let slotCreateNewFrame = 10
    static let slotEncoderCommit = 11
    // IWICBitmapFrameEncode (Initialize 3, SetSize 4, SetResolution 5, SetPixelFormat 6, SetColorContexts 7,
    // SetPalette 8, SetThumbnail 9, WritePixels 10, WriteSource 11, Commit 12).
    static let slotFrameInitialize = 3
    static let slotFrameSetSize = 4
    static let slotFrameSetPixelFormat = 6
    static let slotFrameWritePixels = 10
    static let slotFrameCommit = 12

    /// WICDecodeMetadataCacheOnDemand, WICBitmapEncoderNoCache, WICBitmapDitherTypeNone, WICBitmapPaletteTypeCustom,
    /// STREAM_SEEK_END.
    static let decodeMetadataCacheOnDemand: Int32 = 0
    static let encoderNoCache: Int32 = 2
    static let ditherTypeNone: Int32 = 0
    static let paletteTypeCustom: Int32 = 0
    static let streamSeekEnd: UInt32 = 2

    /// CLSID_WICImagingFactory1 {CACAF262-9370-4615-A13B-9F5539DA4C0A}: the factory every Windows since Vista has
    /// (CLSID_WICImagingFactory names it, or the Windows 8 factory 2, depending on the SDK's target).
    static var clsidImagingFactory: GUID {
        GUID(Data1: 0xCACA_F262, Data2: 0x9370, Data3: 0x4615, Data4: (0xA1, 0x3B, 0x9F, 0x55, 0x39, 0xDA, 0x4C, 0x0A))
    }
    /// IID_IWICImagingFactory {EC5EC8A9-C395-4314-9C77-54D7A935FF70}.
    static var iidImagingFactory: GUID {
        GUID(Data1: 0xEC5E_C8A9, Data2: 0xC395, Data3: 0x4314, Data4: (0x9C, 0x77, 0x54, 0xD7, 0xA9, 0x35, 0xFF, 0x70))
    }
    /// GUID_ContainerFormatPng {1B7CFAF4-713F-473C-BBCD-6137425FAEAF}.
    static var containerFormatPng: GUID {
        GUID(Data1: 0x1B7C_FAF4, Data2: 0x713F, Data3: 0x473C, Data4: (0xBB, 0xCD, 0x61, 0x37, 0x42, 0x5F, 0xAE, 0xAF))
    }
    /// GUID_WICPixelFormat32bppBGRA {6FDDC324-4E03-4BFE-B185-3D77768DC90F}.
    static var pixelFormat32bppBGRA: GUID {
        GUID(Data1: 0x6FDD_C324, Data2: 0x4E03, Data3: 0x4BFE, Data4: (0xB1, 0x85, 0x3D, 0x77, 0x76, 0x8D, 0xC9, 0x0F))
    }

    /// Top-down 32bpp BGRA pixels.
    struct Pixels {
        var pixels: [UInt8]
        var width: Int
        var height: Int
    }

    /// CoCreateInstance(CLSID_WICImagingFactory1, IID_IWICImagingFactory); nil when it failed (COM not initialized
    /// on this thread among the causes).
    static func factory() -> COMInterface? {
        var clsid = clsidImagingFactory
        var iid = iidImagingFactory
        var object: LPVOID?
        let created = CoCreateInstance(&clsid, nil, Win32.clsctxInprocServer, &iid, &object)
        guard created >= 0, let object else { return nil }
        return COMInterface(raw: object)
    }

    /// One `Out` call: the interface it handed out, or nil when it failed.
    static func make(_ call: (Out) -> Int32) -> COMInterface? {
        var object: UnsafeMutableRawPointer?
        guard call(&object) >= 0, let object else { return nil }
        return COMInterface(raw: object)
    }

    /// `bytes` decoded by WIC (any format it has a decoder for: here PNG and BMP), first frame, as 32bpp BGRA. Nil
    /// when any call failed or the image is over C2's pixel cap (checked on the decoder's own size, before the
    /// pixel buffer is allocated). #2604: `buffer` is read in place (the parent copied its array first); WIC's
    /// memory stream only reads it, and every interface over it is released before this returns.
    static func decodeBGRA(_ buffer: UnsafeRawBufferPointer, factory: COMInterface) -> Pixels? {
        guard let start = buffer.baseAddress, buffer.count <= Int(UInt32.max) else { return nil }
        let base = UnsafeMutableRawPointer(mutating: start).assumingMemoryBound(to: UInt8.self)
        do {
            guard let stream = make({ factory.method(slotCreateStream, CreateStream.self)(factory.raw, $0) })
            else { return nil }
            defer { stream.release() }
            let initialized = stream.method(slotInitializeFromMemory, InitializeFromMemory.self)(
                stream.raw, base, UInt32(buffer.count))
            guard initialized >= 0 else { return nil }
            guard let decoder = make({
                factory.method(slotCreateDecoderFromStream, CreateDecoderFromStream.self)(
                    factory.raw, stream.raw, nil, decodeMetadataCacheOnDemand, $0)
            }) else { return nil }
            defer { decoder.release() }
            guard let frame = make({ decoder.method(slotGetFrame, GetFrame.self)(decoder.raw, 0, $0) }) else { return nil }
            defer { frame.release() }
            guard let converter = make({
                factory.method(slotCreateFormatConverter, CreateFormatConverter.self)(factory.raw, $0)
            }) else { return nil }
            defer { converter.release() }
            var bgra = pixelFormat32bppBGRA
            let converted = converter.method(slotConverterInitialize, ConverterInitialize.self)(
                converter.raw, frame.raw, &bgra, ditherTypeNone, nil, 0, paletteTypeCustom)
            guard converted >= 0 else { return nil }
            var w: UInt32 = 0, h: UInt32 = 0
            guard converter.method(slotGetSize, GetSize.self)(converter.raw, &w, &h) >= 0 else { return nil }
            let width = Int(w), height = Int(h)
            guard width > 0, height > 0, !ClipboardCapture.isOversizeImage(width: width, height: height) else {
                return nil
            }
            let (stride, o1) = width.multipliedReportingOverflow(by: 4)
            let (size, o2) = stride.multipliedReportingOverflow(by: height)
            guard !o1, !o2, size <= Int(UInt32.max) else { return nil }
            var pixels = [UInt8](repeating: 0, count: size)
            let copied = pixels.withUnsafeMutableBufferPointer { out -> Int32 in
                converter.method(slotCopyPixels, CopyPixels.self)(converter.raw, nil, UInt32(stride), UInt32(size),
                                                                  out.baseAddress!)
            }
            guard copied >= 0 else { return nil }
            return Pixels(pixels: pixels, width: width, height: height)
        }
    }

    /// `image` as PNG through WIC's PNG encoder into an HGLOBAL stream; nil when any call failed or the encoder
    /// would not take 32bpp BGRA as it is.
    static func encodePNG(_ image: Pixels, factory: COMInterface) -> Data? {
        guard let ole32 = Ole32.shared else { return nil }
        guard let stream = make({ ole32.createStreamOnHGlobal(nil, 1, $0) }) else { return nil }
        defer { stream.release() }
        var container = containerFormatPng
        guard let encoder = make({
            factory.method(slotCreateEncoder, CreateEncoder.self)(factory.raw, &container, nil, $0)
        }) else { return nil }
        defer { encoder.release() }
        guard encoder.method(slotEncoderInitialize, EncoderInitialize.self)(encoder.raw, stream.raw, encoderNoCache) >= 0
        else { return nil }
        var frameObject: UnsafeMutableRawPointer?
        var bag: UnsafeMutableRawPointer?
        let created = encoder.method(slotCreateNewFrame, CreateNewFrame.self)(encoder.raw, &frameObject, &bag)
        defer { if let bag { COMInterface(raw: bag).release() } }
        guard created >= 0, let frameObject else { return nil }
        let frame = COMInterface(raw: frameObject)
        defer { frame.release() }
        guard frame.method(slotFrameInitialize, FrameInitialize.self)(frame.raw, bag) >= 0,
              frame.method(slotFrameSetSize, SetSize.self)(frame.raw, UInt32(image.width), UInt32(image.height)) >= 0
        else { return nil }
        var format = pixelFormat32bppBGRA
        guard frame.method(slotFrameSetPixelFormat, SetPixelFormat.self)(frame.raw, &format) >= 0,
              sameGUID(format, pixelFormat32bppBGRA) else { return nil }
        let stride = image.width * 4  // decodeBGRA checked width * 4 * height for overflow
        // #2604: the pixels are passed where they lie (the parent copied them first); WritePixels only reads them.
        let written = image.pixels.withUnsafeBufferPointer { buffer -> Int32 in
            frame.method(slotFrameWritePixels, WritePixels.self)(frame.raw, UInt32(image.height), UInt32(stride),
                                                                 UInt32(buffer.count),
                                                                 UnsafeMutablePointer(mutating: buffer.baseAddress!))
        }
        guard written >= 0,
              frame.method(slotFrameCommit, Commit.self)(frame.raw) >= 0,
              encoder.method(slotEncoderCommit, Commit.self)(encoder.raw) >= 0 else { return nil }
        var end: UInt64 = 0
        guard stream.method(slotSeek, Seek.self)(stream.raw, 0, streamSeekEnd, &end) >= 0, end > 0 else { return nil }
        var global: UnsafeMutableRawPointer?
        guard ole32.getHGlobalFromStream(stream.raw, &global) >= 0, let global else { return nil }
        // The stream's end, not GlobalSize: the HGLOBAL may be larger than what was written.
        guard end <= UInt64(GlobalSize(global)), let locked = GlobalLock(global) else { return nil }
        defer { _ = GlobalUnlock(global) }
        return Data(bytes: locked, count: Int(end))
    }

    static func sameGUID(_ a: GUID, _ b: GUID) -> Bool {
        withUnsafeBytes(of: a) { left in withUnsafeBytes(of: b) { right in left.elementsEqual(right) } }
    }
}

/// ole32's stream-on-HGLOBAL functions, from System32's ole32.dll (already loaded: ProsperWinKit links Ole32).
/// Unchecked Sendable: two C function pointers into a module that stays loaded, read-only after `load`.
struct Ole32: @unchecked Sendable {
    let createStreamOnHGlobal: WIC.CreateStreamOnHGlobal
    let getHGlobalFromStream: WIC.GetHGlobalFromStream

    /// #2604 n3: looked up once, on first use (a static let is initialized once, thread-safely); the parent called
    /// LoadLibraryExW and GetProcAddress on every encode. Nil, for the process, when either lookup failed.
    static let shared: Ole32? = load()

    static func load() -> Ole32? {
        let module = "ole32.dll".withCString(encodedAs: UTF16.self) {
            LoadLibraryExW($0, nil, Win32.loadLibrarySearchSystem32)
        }
        guard let module, let create = GetProcAddress(module, "CreateStreamOnHGlobal"),
              let get = GetProcAddress(module, "GetHGlobalFromStream") else { return nil }
        return Ole32(createStreamOnHGlobal: unsafeBitCast(create, to: WIC.CreateStreamOnHGlobal.self),
                     getHGlobalFromStream: unsafeBitCast(get, to: WIC.GetHGlobalFromStream.self))
    }
}
#endif

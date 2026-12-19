// The Windows clipboard listener (#2569, W4; docs/windows-app-design.md section 4 "Clipboard listener" and section 6
// row W4): the Windows twin of the Mac's ClipboardMonitor (app/Sources/ProsperClipboard/ClipboardMonitor.swift).
//
//   - AddClipboardFormatListener on the loop's message-only window; each WM_CLIPBOARDUPDATE calls
//     `clipboardDidUpdate()`. GetClipboardSequenceNumber is the snapshot's changeCount (the Mac's changeCount).
//   - The clipboard is opened with OpenClipboard, retried `openRetries` times with a short backoff, because another
//     process can hold it open. Read in C2's order: the privacy formats, then CF_HDROP (files, by path), then (#2572,
//     W8) the image (the registered "PNG", else CF_DIBV5, else CF_DIB; ClipboardImages.swift), then CF_UNICODETEXT.
//   - The privacy formats are the Windows equivalents of C2's concealed markers. Any one present puts
//     `concealedMarker` into the snapshot's markers, so ProsperCore's `ClipboardCapture.decide` skips the clip; the
//     policy is never re-implemented here.
//   - Copy-back (`copy`): EmptyClipboard plus SetClipboardData (CF_UNICODETEXT, or CF_HDROP built as DROPFILES), then
//     the new sequence number is C2's `skipHistoryChange`, so the WM_CLIPBOARDUPDATE of Prosper's own write records
//     no history row.
//   - #2594 (QA q1556 and q1579, binding before ship): the sequence number is read before and after each read inside
//     one open section; a read it moved under is read once more at once (a delayed render, round 2) and dropped only
//     when it moves again; CanUploadToCloudClipboard = 0 and an ignored owner exe
//     conceal like the formats above; CF_UNICODETEXT is capped by GlobalSize before decoding; every copy-back also
//     sets ExcludeClipboardContentFromMonitorProcessing and both Can* formats as DWORD 0, and reads its sequence
//     number before CloseClipboard.
//   - #2604 (QA q1595 n1): no image conversion runs on the main queue. The privacy decision and the one copy of the
//     image's bytes stay in the open section on main; the PNG encode runs on `ClipboardImages.imageWorker` and is
//     recorded on main (`finishCapture`); a copy-back's DIB is converted there too and written on main
//     (`copy(_:completion:)`).
//   - #2606 (QA q1599 n1): every recorded capture (text, files, an image) goes to that one serial worker in copy
//     order, as the Mac's ClipboardMonitor.capture submits every payload to its captureQueue (#2363): the worker
//     encodes an image (or takes the payload as it is), then seals it (ClipboardStore.sealCapture: the blob's
//     encryption and disk write), and main only inserts the sealed rows, in the order they were copied. Nothing is
//     superseded: an image whose encode is still running when the user copies text is recorded, before that text.
//     The privacy decision and the clipboard read stay on main in the open section. n3: a copy-back whose DIB comes
//     back after the clipboard changed writes nothing. n4: the copy-back's blob read and decryption run in its job.
//   - #2607 (QA q1601 n1): nor does one whose caller stopped wanting it (the history list was closed while the DIB
//     converted): `copy(_:stillWanted:completion:)` asks right before the write.
//
// Every Win32 call sits behind `ClipboardSource` (Win32ClipboardSource below); the tests drive the listener with a fake
// source and never touch the real clipboard. The listener, the DROPFILES codec and the privacy mapping are plain Swift
// and build on the Mac too.
import Foundation
@_spi(ProsperApp) import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// What Prosper puts on the clipboard.
public enum ClipboardContent: Sendable, Equatable {
    /// CF_UNICODETEXT.
    case text(String)
    /// CF_HDROP: native file paths (`C:\Users\example\a.txt`).
    case files([String])
    /// #2572: an image, as the registered "PNG" format and CF_DIB (converted from the PNG by the codec).
    case image(png: Data, dib: [UInt8])
}

/// #2607 (QA q1601 n1): one history-list copy-back request (`ClipboardListCopy`): whether the list still wants the
/// row (asked on the main queue right before an image row's write; false once that show of the list ended) and the
/// answer. Called like the completion it carries (`request(true)`), so a fake copy answers it as a closure.
public struct ClipboardCopyRequest {
    public let stillWanted: () -> Bool
    public let completion: (Bool) -> Void

    public init(stillWanted: @escaping () -> Bool = { true }, completion: @escaping (Bool) -> Void) {
        self.stillWanted = stillWanted
        self.completion = completion
    }

    /// The answer: true when the row is on the clipboard.
    public func callAsFunction(_ copied: Bool) {
        completion(copied)
    }
}

/// #2569: the seam around every Win32 clipboard call. The read calls are made only between a successful `open()` and
/// its `close()`.
public protocol ClipboardSource: AnyObject {
    /// GetClipboardSequenceNumber.
    func sequenceNumber() -> Int
    /// AddClipboardFormatListener on the owner window. False when it failed.
    func addListener() -> Bool
    /// RemoveClipboardFormatListener.
    func removeListener()
    /// OpenClipboard. False when another process holds the clipboard open.
    func open() -> Bool
    /// CloseClipboard.
    func close()
    /// IsClipboardFormatAvailable for the registered format `name`.
    func hasFormat(named name: String) -> Bool
    /// The first 4 bytes of the registered format `name` as a little-endian DWORD; nil when the format is absent or
    /// holds fewer than 4 bytes.
    func dword(named name: String) -> UInt32?
    /// #2594 (q1556 W4 d): the exe file name of the process that owns the clipboard (GetClipboardOwner,
    /// GetWindowThreadProcessId, OpenProcess with PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW),
    /// lowercased; nil when there is no owner window or its process does not open or name itself.
    func ownerExeName() -> String?
    /// CF_HDROP's paths (DragQueryFileW); empty when there is none.
    func files() -> [String]
    /// #2594 (q1579 n2): CF_UNICODETEXT's size in bytes (GlobalSize), read without decoding; nil when there is none.
    func textByteCount() -> Int?
    /// CF_UNICODETEXT, up to its first NUL and decoding at most `maxUnits` UTF-16 units; nil when there is none.
    func text(maxUnits: Int) -> String?
    /// EmptyClipboard plus SetClipboardData for `content`. False when a call failed.
    func write(_ content: ClipboardContent) -> Bool
    /// #2594: SetClipboardData of `bytes` under the registered format `name`, inside the open section after `write`.
    /// False when a call failed.
    func setData(named name: String, bytes: [UInt8]) -> Bool
    /// The backoff between two OpenClipboard attempts (Sleep).
    func pause(milliseconds: Int)
    /// #2572: IsClipboardFormatAvailable for an image format (the registered "PNG", CF_DIBV5, CF_DIB).
    func hasImage(_ format: ClipboardImageFormat) -> Bool
    /// #2572: the image format's size in bytes (GetClipboardData, then GlobalSize; no lock, no copy); nil when there
    /// is none.
    func imageByteCount(_ format: ClipboardImageFormat) -> Int?
    /// #2572: the image format's first `maxBytes` bytes (fewer when its GlobalSize is smaller); nil when there is
    /// none or it does not lock.
    func imageBytes(_ format: ClipboardImageFormat, maxBytes: Int) -> [UInt8]?
    /// #2604: the same bytes after `leading` zero bytes, in one array: the one copy of an image the listener makes
    /// (`ClipboardImages.leadingBytes(for:)` of room for a DIB's file header). Nil as above.
    func imageBytes(_ format: ClipboardImageFormat, maxBytes: Int, leading: Int) -> [UInt8]?
}

/// #2572: a source with no image formats (a clipboard that only takes text, as the launcher's copy fakes are).
extension ClipboardSource {
    public func hasImage(_ format: ClipboardImageFormat) -> Bool { false }
    public func imageByteCount(_ format: ClipboardImageFormat) -> Int? { nil }
    public func imageBytes(_ format: ClipboardImageFormat, maxBytes: Int) -> [UInt8]? { nil }
    /// #2604: for fakes: `imageBytes(_:maxBytes:)` with the room prepended (a second copy; Win32ClipboardSource reads
    /// into one array).
    public func imageBytes(_ format: ClipboardImageFormat, maxBytes: Int, leading: Int) -> [UInt8]? {
        imageBytes(format, maxBytes: maxBytes).map { [UInt8](repeating: 0, count: max(leading, 0)) + $0 }
    }
}

/// #2572: one image read inside the open section, converted after CloseClipboard. #2604: a class, so its bytes are
/// handed to the worker without a copy: main never reads them after the read, and the worker `take`s them once.
final class PendingImage: @unchecked Sendable {
    let format: ClipboardImageFormat
    /// The pixel size its header states.
    let width: Int, height: Int
    /// The clipboard bytes' count (GlobalSize; the room before them not counted), for the report.
    let byteCount: Int
    private var bytes: [UInt8]

    init(format: ClipboardImageFormat, width: Int, height: Int, byteCount: Int, bytes: [UInt8]) {
        self.format = format
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.bytes = bytes
    }

    /// The bytes, once (later calls get none): the only reference, so the codec writes the file header in place.
    func take() -> [UInt8] {
        var out: [UInt8] = []
        swap(&out, &bytes)
        return out
    }
}

/// One read inside one open section: C2's snapshot, the CF_UNICODETEXT length in units when it was over
/// `maxTextUnits` (the snapshot's text is then only the preview), and (#2572) the image bytes still to convert.
struct ClipboardRead {
    var snapshot: ClipboardSnapshot
    var oversizeUnits: Int?
    var image: PendingImage?
}

/// #2569: WM_CLIPBOARDUPDATE to ClipboardStore rows, through ProsperCore's ClipboardCapture (C2).
@MainActor
public final class ClipboardListener {
    /// OpenClipboard attempts after the first one fails. Another process holds the clipboard only for the moment of
    /// its own read or write, so a few short waits ride it out.
    public static let openRetries = 4
    /// The wait before retry n (1-based) is n times this.
    public static let backoffMilliseconds = 10

    /// The registered formats that keep a clip out of monitors and history (docs/windows-app-design.md section 4).
    public static let excludeFormat = "ExcludeClipboardContentFromMonitorProcessing"
    public static let viewerIgnoreFormat = "Clipboard Viewer Ignore"
    /// Skips only when it holds a zero DWORD; a non-zero DWORD allows history.
    public static let canIncludeInHistoryFormat = "CanIncludeInClipboardHistory"
    /// #2594 (q1556 W4 c): the same rule as CanIncludeInClipboardHistory: a zero DWORD skips.
    public static let canUploadToCloudFormat = "CanUploadToCloudClipboard"
    /// The C2 marker a privacy format maps onto (one of `ClipboardCapture.concealedMarkers`).
    public static let concealedMarker = "org.nspasteboard.ConcealedType"
    /// #2594 (q1556 W4 d): the marker an ignored clipboard owner puts into the snapshot (with `concealedMarker`).
    public static let ignoredOwnerMarker = "Prosper.IgnoredClipboardOwner"

    /// #2594 (q1556 W4 d): the exe names whose clips are never read, compared lowercased and by file name only. Web and
    /// Electron password managers set no privacy format, so their process is the only sign. Names as their Windows
    /// desktop apps install them; "lastpass.exe" and "dashlane.exe" are the least certain (Dashlane retired its
    /// desktop app; LastPass ships one through the Microsoft Store), kept because a name that never matches costs
    /// nothing. A browser extension's copy is owned by the browser and is not covered (an accepted limit).
    /// shortcut: one constant until Settings (W10) lets the user edit it; W10 reads it as the default.
    public static let ignoredOwnerExes: Set<String> = [
        "1password.exe", "bitwarden.exe", "keepass.exe", "keepassxc.exe", "dashlane.exe", "lastpass.exe",
    ]

    /// #2594 (Q1556 "W7 and W9, own writes"): what every Prosper write adds in the same open section, so its clip
    /// stays out of Win+V history, the cloud clipboard and other monitors: the exclude format with no data, and both
    /// Can* formats holding DWORD 0 (little-endian).
    public static let ownWriteFormats: [(name: String, bytes: [UInt8])] = [
        (excludeFormat, []),
        (canIncludeInHistoryFormat, [0, 0, 0, 0]),
        (canUploadToCloudFormat, [0, 0, 0, 0]),
    ]

    /// #2594 (q1579 n2): the CF_UNICODETEXT cap, in UTF-16 units (GlobalSize / 2), checked before any decoding. A
    /// unit is at least one UTF-8 byte, so a clip over it is over C2's `maxTextBytes` for certain and gets C2's
    /// oversize row; a clip at or under it is decoded and C2's own UTF-8 cap decides (a CJK clip between the two is
    /// oversize there too). No clip the Mac would keep is cut to metadata here.
    public static let maxTextUnits = ClipboardCapture.maxTextBytes
    /// The units an oversize clip's preview decodes: room for the 140 characters the Mac's oversize row keeps
    /// (`ClipboardCapture.textPayload`), surrogate pairs included.
    public static let previewUnits = 280
    /// #2594 round 2 (QA q1588 n1): reads per open section; the second runs only when the sequence number moved
    /// during the first (a delayed render, see `readChecked`).
    public static let readAttempts = 2

    public let store: ClipboardStore
    /// #2594 round 2: the reads done again because the sequence number moved during the first one (the delayed-render
    /// self-test reports it).
    public private(set) var rereads = 0
    private let source: any ClipboardSource
    /// #2572: the image conversion (WIC on Windows).
    private let codec: any ClipboardImageCodec
    /// #2604: where the codec runs (never the main queue).
    private let worker: any ClipboardImageWorker
    /// C2's policy: the concealed markers, the caps, skipHistoryChange (Prosper's own writes).
    private var policy = ClipboardCapture()
    /// The sequence number last read; an update with the same number reads nothing.
    private var lastSequence: Int?
    /// Where failures are told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }

    /// #2606: what C2 decided for an image the worker encodes: the row it records when the encode fails.
    struct ImageCapture: Sendable {
        var width: Int, height: Int
        /// C2's fallback text (the text beside the image, not blank); with `oversizeUnits` only its preview.
        var fallbackText: String?
        var oversizeUnits: Int?
        var format: ClipboardImageFormat
        var byteCount: Int
    }
    /// #2606: one worker job's answer for main: the sealed row (nil: nothing to insert) and what to report.
    typealias Sealed = (item: ClipboardItem?, problem: String?)
    /// #2604: copy-backs waiting for their DIB, by id. #2607: each with its still-wanted check
    /// (`copy(_:stillWanted:completion:)`).
    private var pendingCopies: [Int: (stillWanted: () -> Bool, completion: (Bool) -> Void)] = [:]
    private var nextWorkID = 0
    /// #2604, #2606: jobs handed to the worker (captures and copy-back conversions) whose result has not come back to
    /// main.
    public private(set) var imageWorkInFlight = 0

    public init(source: any ClipboardSource, store: ClipboardStore,
                codec: any ClipboardImageCodec = ClipboardImages.platformCodec(),
                worker: any ClipboardImageWorker = ClipboardImages.imageWorker) {
        self.source = source
        self.store = store
        self.codec = codec
        self.worker = worker
    }

    /// Starts listening. The clip already on the clipboard is not captured (the Mac's `start` does the same). False
    /// when AddClipboardFormatListener failed.
    @discardableResult
    public func start() -> Bool {
        lastSequence = source.sequenceNumber()
        return source.addListener()
    }

    public func stop() {
        source.removeListener()
    }

    /// WM_CLIPBOARDUPDATE: reads the clipboard into a snapshot, has C2 decide, and adds the decided rows to the store.
    /// Returns the decision; nil when nothing was read: the sequence number did not move, or the clipboard stayed
    /// busy through every retry (the number is then left unseen, so the next update reads this clip), or (#2594,
    /// q1556 W4 b) the sequence number moved during the read, so what was read may mix two clips: it is dropped and
    /// the number left unseen, and the WM_CLIPBOARDUPDATE the newer clip sends reads it once more. Round 2 (QA q1588
    /// n1): only a second move in a row drops it; a first move is read again at once (`readChecked`).
    ///
    /// #2604 (QA q1595 n1): an image to record is decided at once on its header (C2's "image, encode later", with the
    /// text beside it as the fallback) and converted on the worker.
    /// #2606 (QA q1599 n1): every recorded row goes to the worker (`submit`), the image's encode and every payload's
    /// seal alike, and comes back to main in copy order; none supersedes another, so no image is dropped. The decision
    /// is returned before any row is in the store.
    @discardableResult
    public func clipboardDidUpdate() -> CaptureDecision? {
        guard source.sequenceNumber() != lastSequence else { return nil }
        guard let outcome = withOpenClipboard({ readChecked() }) else {
            report("clipboard busy after \(Self.openRetries + 1) attempts; change not read")
            return nil
        }
        guard let read = outcome else {
            report("clipboard changed during the read; dropped, the next update reads it")
            return nil
        }
        lastSequence = read.snapshot.changeCount
        var decision = policy.decide(read.snapshot)
        let date = Date()
        if case .encodeImage(let width, let height, let fallback)? = decision.record {
            // `read` builds an encode-later image only with its bytes (`ImageRead.convert`).
            if let image = read.image {
                capture(image, ImageCapture(width: width, height: height, fallbackText: fallback,
                                            oversizeUnits: read.oversizeUnits, format: image.format,
                                            byteCount: image.byteCount), date: date)
            }
            return decision
        }
        // q1579 n2: an oversize CF_UNICODETEXT, decided by C2 on its preview, is recorded as C2's oversize text row
        // (byteCount and preview, no blob), never as the preview's text.
        // QA q1588 n2: byteCount here is GlobalSize / 2, the UTF-16 unit count of the allocation (its NUL and any slack
        // included), an estimate of the size and not the Mac's UTF-8 byte count (equal for ASCII, a lower bound for
        // other text): the exact UTF-8 size would need the full decode the cap exists to avoid.
        if let oversize = read.oversizeUnits, decision.kind == .text, decision.record != nil {
            let preview = read.snapshot.text ?? ""
            decision.record = .payloads([.oversizeText(byteCount: oversize, preview: String(preview.prefix(140)))])
        }
        if case .payloads(let payloads)? = decision.record {
            let store = self.store
            for payload in payloads { submit { (store.sealCapture(payload, date: date), nil) } }
        }
        return decision
    }

    /// #2606: hands `work` to the worker, behind every job handed before it; its row joins the store on main
    /// (`insertSealed`). The worker runs jobs one at a time in order and each answers main with one main-queue block,
    /// so rows reach the store in the order they were submitted (the Mac's captureQueue, #2363).
    private func submit(_ work: @escaping @Sendable () -> Sealed) {
        imageWorkInFlight += 1
        worker.run { [self] in
            let sealed = work()
            DispatchQueue.main.async { MainActor.assumeIsolated { self.insertSealed(sealed) } }
        }
    }

    /// #2606: a job's row, on the main queue: its problem reported, its row inserted (C2's dedupe against the newest
    /// row is `insertCaptured`'s).
    private func insertSealed(_ sealed: Sealed) {
        imageWorkInFlight -= 1
        if let problem = sealed.problem { report(problem) }
        store.insertCaptured(sealed.item)
    }

    /// #2604, #2606: hands `image` to the worker, which encodes it and seals the row (`imageRow`). Only the worker
    /// touches the bytes from here (`PendingImage.take`).
    private func capture(_ image: PendingImage, _ capture: ImageCapture, date: Date) {
        let codec = self.codec, store = self.store
        submit {
            // The bytes are freed when the inner closure returns, before the seal.
            let converted: ClipboardPNG? = {
                var bytes = image.take()
                return codec.png(from: &bytes, format: image.format)
            }()
            let row = Self.imageRow(converted, capture)
            return (row.payload.flatMap { store.sealCapture($0, date: date) }, row.problem)
        }
    }

    /// #2604: an encode's row. The PNG becomes C2's image row; a failed encode records C2's fallback, the text beside
    /// the image (as the Mac's failed encode falls through to the text, ClipboardMonitor.read; an oversize text as C2's
    /// oversize row, q1579 n2), or nothing, and is reported. #2606: on the worker.
    nonisolated static func imageRow(_ converted: ClipboardPNG?, _ capture: ImageCapture)
        -> (payload: ClipboardStore.CapturePayload?, problem: String?) {
        if let converted {
            return (ClipboardCapture.imagePayload(png: converted.png, width: converted.width, height: converted.height),
                    nil)
        }
        let problem = "clipboard image (\(capture.format.rawValue), \(capture.byteCount) bytes) did not convert to "
            + "PNG; not recorded"
        if let oversize = capture.oversizeUnits, let preview = capture.fallbackText {
            return (.oversizeText(byteCount: oversize, preview: String(preview.prefix(140))), problem)
        }
        return (ClipboardCapture.imagePayload(png: nil, width: capture.width, height: capture.height,
                                              fallbackText: capture.fallbackText), problem)
    }

    /// #2604: spins the main run loop (which serves the main queue) until no work is in flight on the worker (#2606:
    /// captures too) or `timeout` passes; false on the timeout. The self-tests and the tests only: the shell never
    /// waits for the worker.
    ///
    /// #2607 (QA q1602 n2): never call it from inside a main-queue block (a `DispatchQueue.main.async` body, or code
    /// that block calls). Dispatch does not drain the main queue again while one of its blocks runs, so the worker's
    /// answers, which come back as main-queue blocks, never run and this waits out `timeout` and answers false. Its
    /// callers are the self-tests (Win32ClipboardSelfTest, ClipboardImages, the shell's `--selftest`) and the tests,
    /// each on the main thread outside any main-queue block.
    @discardableResult
    public func waitForImageWork(timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while imageWorkInFlight > 0 {
            if Date() >= deadline { return false }
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        return true
    }

    /// Copy-back: puts `content` on the clipboard with the own-write formats (`writeOwn`) and records the sequence
    /// number as Prosper's own, so its update adds no history row. False when the clipboard stayed busy or the
    /// content's write failed; a failed own-write format is reported and the copy still counts (the content is on
    /// the clipboard, and its number must still be skipped).
    @discardableResult
    public func copy(_ content: ClipboardContent) -> Bool {
        let outcome = withOpenClipboard { () -> (wrote: Bool, sequence: Int, failed: [String]) in
            let written = Self.writeOwn(content, to: source)
            // q1579 n3: read inside the open section, right after the last SetClipboardData: no other writer can
            // run before CloseClipboard, so this is the number of Prosper's own write.
            return (written.wrote, source.sequenceNumber(), written.failedFormats)
        }
        guard let outcome, outcome.wrote else {
            report("clipboard copy-back failed" + (outcome == nil ? " (busy)" : ""))
            return false
        }
        if !outcome.failed.isEmpty {
            report("clipboard copy-back: own-write format not set: " + outcome.failed.joined(separator: ", "))
        }
        policy.skipHistoryChange = outcome.sequence
        return true
    }

    /// #2594 (q1556 "own writes"): `content` and then every `ownWriteFormats` entry, on a clipboard the caller has
    /// open. `wrote` is the content's write; `failedFormats` names the own-write formats that did not set (none are
    /// tried when the content failed).
    public static func writeOwn(_ content: ClipboardContent, to source: any ClipboardSource)
        -> (wrote: Bool, failedFormats: [String]) {
        guard source.write(content) else { return (false, []) }
        let failed = ownWriteFormats.filter { !source.setData(named: $0.name, bytes: $0.bytes) }.map(\.name)
        return (true, failed)
    }

    /// #2604: copy-back of a history row with an image row's DIB converted on the worker: `completion` gets `copy`'s
    /// answer on the main queue, at once (before this returns) for a row that is not an image or (#2606) an image row
    /// with no blob, after the conversion for an image row, whose write then runs on the main queue. False for a row
    /// with no stored PNG, a PNG that does not convert to a DIB (both reported) or a failed copy.
    /// #2606 n4: the blob's read and decryption run in the job, behind the captures already queued. n3: the sequence
    /// number is read at the request; when it moved by the time the DIB is back (the user copied something meanwhile,
    /// or a capture of Prosper's own write did), nothing is written over that clip: reported, and the answer is false.
    /// #2607 (QA q1601 n1): `stillWanted` is asked on the main queue right before an image row's write; false (the
    /// history list was closed or shown again while the DIB converted) writes nothing, reported, and the answer is
    /// false. A row that answers at once is written while its caller still waits, so it is not asked.
    public func copy(_ item: ClipboardItem, stillWanted: @escaping () -> Bool = { true },
                     completion: @escaping (Bool) -> Void) {
        guard item.kind == .image else { return completion(copy(item)) }
        guard let blob = item.blobFile else {
            report("clipboard copy-back: the image row has no PNG that converts to a DIB")
            return completion(false)
        }
        let id = nextWorkID
        nextWorkID += 1
        pendingCopies[id] = (stillWanted, completion)
        imageWorkInFlight += 1
        let codec = self.codec, store = self.store, sequence = source.sequenceNumber()
        worker.run { [self] in
            let png = store.readBlob(blob)
            let dib = png.flatMap { codec.dib(fromPNG: $0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finishCopy(id: id, png: png, dib: dib, sequence: sequence) }
            }
        }
    }

    /// #2607: the history list's copy-back (`ClipboardListCopy`): `copy(_:stillWanted:completion:)` with the request's
    /// check and answer, so the shell's `{ clipboard.copy($0, completion: $1) }` passes the list's check on unchanged.
    public func copy(_ item: ClipboardItem, completion request: ClipboardCopyRequest) {
        copy(item, stillWanted: request.stillWanted, completion: request.completion)
    }

    /// #2604: a copy-back's DIB, on the main queue: the write, then its completion. #2606 n3: no write when the
    /// sequence number moved since the request. #2607: none when the caller no longer wants it.
    private func finishCopy(id: Int, png: Data?, dib: [UInt8]?, sequence: Int) {
        imageWorkInFlight -= 1
        guard let pending = pendingCopies.removeValue(forKey: id) else { return }
        let completion = pending.completion
        guard let png, let dib else {
            report("clipboard copy-back: the image row has no PNG that converts to a DIB")
            return completion(false)
        }
        guard source.sequenceNumber() == sequence else {
            report("clipboard copy-back: the clipboard changed while the image converted; not written over it")
            return completion(false)
        }
        guard pending.stillWanted() else {
            report("clipboard copy-back: the image row's copy is no longer wanted (the list was closed); not written")
            return completion(false)
        }
        completion(copy(.image(png: png, dib: dib)))
    }

    /// Copy-back of a history row: a textual row's text, a file row's path. False when there is nothing to put (an
    /// oversize row, a blob that is gone) or the copy failed.
    /// #2606 (supervisor scope addition, with #2605 moving the history list's Enter to `copy(_:completion:)`): an image
    /// row is refused here, reported, false: its blob read and DIB conversion run only on the worker, through
    /// `copy(_:completion:)`, so nothing converts an image on the calling (main) thread.
    @discardableResult
    public func copy(_ item: ClipboardItem) -> Bool {
        if item.kind == .image {
            report("clipboard copy-back: an image row is copied only through copy(_:completion:); not written")
            return false
        }
        guard let content = Self.content(of: item, in: store) else { return false }
        return copy(content)
    }

    /// What copying a textual or file row back puts on the clipboard; nil for a row whose text is gone (an oversize
    /// row has none) and for any other kind (#2606: an image row goes through `copy(_:completion:)`).
    static func content(of item: ClipboardItem, in store: ClipboardStore) -> ClipboardContent? {
        if item.kind.isTextual { return store.text(for: item).map(ClipboardContent.text) }
        if item.kind == .file, let path = item.sourcePath { return .files([nativePath(path)]) }
        return nil
    }

    /// The path the file system takes (on Windows a drive-letter path with backslashes), from a stored POSIX-style
    /// path; the stored path when Foundation gives none.
    static func nativePath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return url.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? path
    }

    /// Runs `body` with the clipboard open, closing it after. OpenClipboard is tried once and then `openRetries` more
    /// times, waiting n x `backoffMilliseconds` before retry n. Nil when every attempt failed.
    ///
    /// shortcut: (#2572, QA q1590 n6) the wait stays a plain Sleep. A clipboard monitor (cbdhsvc, rdpclip) that reads a
    /// format Prosper promised sends this thread WM_RENDERFORMAT while it holds the clipboard, and a Sleep does not
    /// serve it, so the retries can run out (seen only as a self-test flake). MsgWaitForMultipleObjectsEx with
    /// QS_SENDMESSAGE plus PeekMessageW(PM_QS_SENDMESSAGE) would serve it, but it runs any sent message's window
    /// procedure inside `copy` and `clipboardDidUpdate`, which are not written to be re-entered (a sent message that
    /// reaches the listener would open a nested read mid-copy); not cheap and not safe here. Prosper writes no
    /// delayed format today (every copy-back sets its data at once), so nothing of its own can be asked for.
    private func withOpenClipboard<T>(_ body: () -> T) -> T? {
        var attempt = 0
        while !source.open() {
            guard attempt < Self.openRetries else { return nil }
            attempt += 1
            source.pause(milliseconds: attempt * Self.backoffMilliseconds)
        }
        defer { source.close() }
        return body()
    }

    /// One read inside one open section (#2594, q1556 W4 b): the sequence number before and after it. Nil when the
    /// two differ (the read is dropped). `oversizeUnits` is the CF_UNICODETEXT length in units when it was over
    /// `maxTextUnits` (the snapshot's text is then only the preview).
    ///
    /// #2594 round 2 (QA q1588 n1): a moved number is read once more at once, in the same open section, with a fresh
    /// before/after pair; only a second move drops the read. Why: Office, Excel and browsers delay-render, so the
    /// first GetClipboardData of a format sends the owner WM_RENDERFORMAT and the owner's SetClipboardData runs inside
    /// this open section. Should that move GetClipboardSequenceNumber (undocumented; Win32Clipboard's
    /// delayedRenderSelfTest reports it on CI), a drop-on-first-move would lose every delayed-render clip: the owner
    /// never opens or closes the clipboard, so no second WM_CLIPBOARDUPDATE comes. The re-read finds the formats
    /// rendered and fetches without a render. Another writer cannot change the clipboard while it is open here, so a
    /// move inside one section is a render; two renders in a row are not expected, and then the read is dropped.
    private func readChecked() -> ClipboardRead? {
        for attempt in 1...Self.readAttempts {
            let before = source.sequenceNumber()
            let read = read(sequence: before)
            if source.sequenceNumber() == before { return read }
            if attempt < Self.readAttempts { rereads += 1 }
        }
        return nil
    }

    /// The clipboard as C2's snapshot, read only as far as the decision reaches (markers, then files, then the image,
    /// then text), so a concealed clip's image and text are never read. CF_UNICODETEXT is measured by GlobalSize first
    /// (q1579 n2): over `maxTextUnits` only `previewUnits` are decoded.
    ///
    /// #2572: the image step (`readImage`) either ends the read (an image over C2's pixel cap, or one this change does
    /// not record) or hands its bytes over to be converted after CloseClipboard; the text is then read too, as the
    /// row a failed conversion falls back to (the Mac reads it for the same reason when it encodes later, #2363).
    /// #2604: the image to convert goes into the snapshot as C2's encode-later image of its header's size.
    private func read(sequence: Int) -> ClipboardRead {
        var snapshot = ClipboardSnapshot(changeCount: sequence, markers: privacyMarkers())
        if ClipboardCapture.isConcealed(snapshot.markers) { return ClipboardRead(snapshot: snapshot) }
        snapshot.fileURLs = source.files().map { URL(fileURLWithPath: $0) }
        if !snapshot.fileURLs.isEmpty { return ClipboardRead(snapshot: snapshot) }
        var pending: PendingImage?
        switch readImage(record: policy.records(changeCount: sequence)) {
        case .decided(let image):
            snapshot.image = image
            return ClipboardRead(snapshot: snapshot)
        case .convert(let image):
            pending = image
            snapshot.image = ClipboardSnapshot.Image(pixelWidth: image.width, pixelHeight: image.height,
                                                     width: image.width, height: image.height, encodeLater: true)
        case .nothing:
            break
        }
        guard let bytes = source.textByteCount(), bytes > 0 else { return ClipboardRead(snapshot: snapshot, image: pending) }
        let units = bytes / 2
        if units > Self.maxTextUnits {
            let preview = source.text(maxUnits: Self.previewUnits)
            snapshot.text = preview
            // QA q1588 n3: GlobalSize is the allocation, not the string. A preview shorter than `previewUnits` stopped
            // at the string's NUL (the decode keeps one UTF-16 unit per unit read: a lone surrogate becomes one
            // U+FFFD), so it is the whole string: plain text, decided by C2 as any other, not an oversize row.
            if let preview, preview.utf16.count < Self.previewUnits {
                return ClipboardRead(snapshot: snapshot, image: pending)
            }
            return ClipboardRead(snapshot: snapshot, oversizeUnits: units, image: pending)
        }
        snapshot.text = source.text(maxUnits: units)
        return ClipboardRead(snapshot: snapshot, image: pending)
    }

    /// #2572: what the image step found.
    enum ImageRead {
        /// No image to record: none on the clipboard, none whose header reads, or one over `maxImageBytes` (reported).
        case nothing
        /// C2 decides on this image as it stands, with no bytes read past its header: over C2's pixel cap (C2's
        /// metadata-only row, as the Mac's oversize image), or a change history does not record (Prosper's own
        /// copy-back: `encodeLater`, so C2 answers "image" and nothing is converted).
        case decided(ClipboardSnapshot.Image)
        /// The image's bytes, converted after CloseClipboard.
        case convert(PendingImage)
    }

    /// #2572: the first image format present whose header gives a pixel size, in `ClipboardImageFormat`'s order
    /// ("PNG", CF_DIBV5, CF_DIB): a format whose data or header does not read is passed over for the next. Its
    /// GlobalSize is capped by `ClipboardImages.maxImageBytes` before its bytes are copied: over it, no format is
    /// read further (the next one would be no smaller) and the skip is reported.
    func readImage(record: Bool) -> ImageRead {
        for format in ClipboardImageFormat.allCases where source.hasImage(format) {
            guard let byteCount = source.imageByteCount(format), byteCount > 0,
                  let header = source.imageBytes(format, maxBytes: ClipboardImages.headerBytes),
                  let size = ClipboardImages.dimensions(of: header, format: format) else { continue }
            if ClipboardCapture.isOversizeImage(width: size.width, height: size.height) || !record {
                return .decided(ClipboardSnapshot.Image(pixelWidth: size.width, pixelHeight: size.height,
                                                        width: size.width, height: size.height, encodeLater: !record))
            }
            guard byteCount <= ClipboardImages.maxImageBytes else {
                report("clipboard image (\(format.rawValue), \(byteCount) bytes) is over the \(ClipboardImages.maxImageBytes)"
                       + "-byte cap; not read")
                return .nothing
            }
            // #2604: the one copy, with room for a DIB's file header (the codec writes it there, no second copy).
            guard let bytes = source.imageBytes(format, maxBytes: byteCount,
                                                leading: ClipboardImages.leadingBytes(for: format)) else { continue }
            return .convert(PendingImage(format: format, width: size.width, height: size.height, byteCount: byteCount,
                                         bytes: bytes))
        }
        return .nothing
    }

    /// The Windows privacy formats present, each with `concealedMarker`: ExcludeClipboardContentFromMonitorProcessing
    /// or "Clipboard Viewer Ignore" present, or CanIncludeInClipboardHistory or (#2594) CanUploadToCloudClipboard
    /// present and not a non-zero DWORD (a value that does not read as a DWORD is treated as zero: fail closed). Then
    /// (#2594, q1556 W4 d) the owner's exe on `ignoredOwnerExes`. Every check is a format test, a marker format's own
    /// data or the owner window: no content format is fetched before the decision (q1556 W4 a).
    func privacyMarkers() -> Set<String> {
        var markers = Set<String>()
        for name in [Self.excludeFormat, Self.viewerIgnoreFormat] where source.hasFormat(named: name) {
            markers.insert(name)
        }
        for name in [Self.canIncludeInHistoryFormat, Self.canUploadToCloudFormat]
        where source.hasFormat(named: name) && (source.dword(named: name) ?? 0) == 0 {
            markers.insert(name)
        }
        // Only asked when no format concealed the clip already: OpenProcess is the costliest check.
        if markers.isEmpty, Self.ignoresOwner(source.ownerExeName()) {
            markers.insert(Self.ignoredOwnerMarker)
        }
        if !markers.isEmpty { markers.insert(Self.concealedMarker) }
        return markers
    }

    /// Whether the clipboard owner's exe is on `ignoredOwnerExes`. No owner, or a process that does not open, is not
    /// ignored (the clip is read): the ignore list is a second line after the privacy formats, and an unnamed owner
    /// is the common case for clips whose owner window has closed, which would otherwise all be lost.
    static func ignoresOwner(_ exe: String?) -> Bool {
        guard let exe, let name = SecureFocus.exeName(fromImagePath: exe) else { return false }
        return ignoredOwnerExes.contains(name)
    }

    /// #2569: the store in the data folder's clipboard folder, sealed with the DPAPI device key. The key is held in
    /// one place (QA q1571 n3): `WindowsDeviceKey.keySource` reads device.key only when the store asks, and the store
    /// keeps the one SymmetricKey its first successful call returns (ClipboardStore.key()); nothing here keeps the
    /// bytes or the secret. index.json is written once per burst; `flush()` writes a pending one (the shell calls it
    /// at WM_ENDSESSION and at quit). #2608 (QA q1608 n1): the cap is `settings`' clipboardHistoryMaxItems, read on
    /// every use (`WindowsSettingsFile.maxItemsSource`), so a lowered cap trims the store through
    /// `WindowsLiveSettings.apply`; nil `settings` (no data folder for it, the self-test) is the default cap.
    /// #2610 (QA q1610 n1): once the store has loaded, `settings.keepStoredHistory` raises a fallback cap (no valid
    /// cap read yet in this run) to the stored history's size, so a bad cap at startup never trims it; #2612: also
    /// after a load deferred for a device key unreadable at start (`ClipboardStore.onDeferredLoad`). `keySource` is
    /// a seam (the rows run on the Mac, where DPAPI fails closed); the shell passes none. #2593: `persistDelay` is the
    /// burst delay, `ClipboardIndexHold.heldDelay` in a held test run (main.swift startClipboard).
    public static func makeStore(in folder: DataFolder, settings: WindowsSettingsFile? = nil,
                                 keySource: ClipboardCrypto.KeySource? = nil,
                                 persistDelay: TimeInterval = ClipboardStore.burstDelay) -> ClipboardStore {
        let cap = settings?.maxItemsSource()
        let store = ClipboardStore(dir: folder.clipboardDir,
                                   keySource: keySource ?? WindowsDeviceKey.keySource(at: folder.deviceKeyFile),
                                   maxItems: cap ?? { SettingsKeys.Defaults.clipboardHistoryMaxItems },
                                   persistDelay: persistDelay)
        guard let settings else { return store }
        let keep: (Int) -> Void = { [weak settings] unpinnedRows in
            // The source keeps the last cap it gave for when `settings` is gone: give the raised one now.
            if settings?.keepStoredHistory(unpinnedRows: unpinnedRows) == true { _ = cap?() }
        }
        keep(store.items.filter { !$0.pinned }.count)
        // #2612 (QA q1611 n3): a load deferred for an unreadable key raises the same way, before its merge is trimmed.
        store.onDeferredLoad = keep
        return store
    }
}

/// #2593 (from the #2569 review): the test hold on the clipboard index, so windows-core.yml's update step can show that
/// WM_ENDSESSION itself writes a pending index.json. Held, the store's burst delay is `heldDelay` (longer than any CI
/// run) and the shell skips its flush after the loop ends, which stands for Windows ending the process once
/// WM_ENDSESSION returns: index.json then reaches disk only through the tray's onEndSession (WM_ENDSESSION or
/// WM_CLOSE). Only in a test run: `variable` is "1" and PROSPER_DATA_ROOT (`UpdaterConfig.testRunVariable`) is set and
/// not empty, so a user's environment never holds their history.
public enum ClipboardIndexHold {
    public static let variable = "PROSPER_TEST_HOLD_CLIPBOARD_INDEX"
    /// One hour: no burst write fires during a held run.
    public static let heldDelay: TimeInterval = 3_600

    /// Whether `environment` holds the index (see the type's comment).
    public static func isOn(environment: [String: String]) -> Bool {
        guard let root = environment[UpdaterConfig.testRunVariable], !root.isEmpty else { return false }
        return environment[variable] == "1"
    }

    /// The store's burst delay for `environment`: `heldDelay` when held, else `ClipboardStore.burstDelay`.
    public static func persistDelay(environment: [String: String]) -> TimeInterval {
        isOn(environment: environment) ? heldDelay : ClipboardStore.burstDelay
    }
}

/// #2569: the CF_HDROP payload, a DROPFILES header (pFiles, pt.x, pt.y, fNC, fWide: five 4-byte little-endian fields)
/// followed by the paths in UTF-16, each NUL-terminated, and one more NUL.
public enum DropFiles {
    public static let headerSize = 20

    /// DROPFILES with fWide TRUE and the paths after it.
    public static func encode(_ paths: [String]) -> [UInt8] {
        var bytes: [UInt8] = []
        for field: UInt32 in [UInt32(headerSize), 0, 0, 0, 1] {
            withUnsafeBytes(of: field.littleEndian) { bytes.append(contentsOf: $0) }
        }
        for path in paths {
            for unit in path.utf16 { withUnsafeBytes(of: unit.littleEndian) { bytes.append(contentsOf: $0) } }
            bytes.append(contentsOf: [0, 0])
        }
        bytes.append(contentsOf: [0, 0])
        return bytes
    }

    /// The paths of a wide DROPFILES; nil when the header is short, pFiles points outside the bytes, or fWide is
    /// FALSE (ANSI paths: the Win32 source reads those with DragQueryFileW).
    public static func decode(_ bytes: [UInt8]) -> [String]? {
        guard bytes.count >= headerSize else { return nil }
        func field(_ index: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[index * 4 + $1]) << (8 * UInt32($1)) }
        }
        let offset = field(0), wide = field(4)
        guard wide != 0, offset >= UInt32(headerSize), offset <= UInt32(bytes.count) else { return nil }
        var paths: [String] = []
        var units: [UInt16] = []
        var index = Int(offset)
        while index + 1 < bytes.count {
            let unit = UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
            index += 2
            if unit != 0 {
                units.append(unit)
                continue
            }
            if units.isEmpty { break }  // the list's closing NUL
            paths.append(String(decoding: units, as: UTF16.self))
            units.removeAll()
        }
        return paths
    }
}

#if os(Windows)
/// #2569: the real clipboard. `owner` is the window OpenClipboard gives the clipboard to (the loop's message-only
/// window): with no owner, EmptyClipboard leaves the clipboard ownerless and SetClipboardData fails.
public final class Win32ClipboardSource: ClipboardSource {
    private let owner: HWND?
    private var registered: [String: UINT] = [:]

    public init(owner: HWND?) {
        self.owner = owner
    }

    public func sequenceNumber() -> Int { Int(GetClipboardSequenceNumber()) }

    public func addListener() -> Bool { AddClipboardFormatListener(owner) }

    public func removeListener() { _ = RemoveClipboardFormatListener(owner) }

    public func open() -> Bool { OpenClipboard(owner) }

    public func close() { _ = CloseClipboard() }

    /// RegisterClipboardFormatW, cached: it returns the same number for the same name for the session. 0 when it failed.
    private func format(_ name: String) -> UINT {
        if let known = registered[name] { return known }
        let id = name.withCString(encodedAs: UTF16.self) { RegisterClipboardFormatW($0) }
        if id != 0 { registered[name] = id }
        return id
    }

    public func hasFormat(named name: String) -> Bool {
        let id = format(name)
        return id != 0 && IsClipboardFormatAvailable(id)
    }

    public func dword(named name: String) -> UInt32? {
        let id = format(name)
        guard id != 0 else { return nil }
        return withLocked(GetClipboardData(id)) { raw, size -> UInt32? in
            guard size >= 4 else { return nil }
            return UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self))
        } ?? nil
    }

    public func files() -> [String] {
        guard let handle = GetClipboardData(Win32.cfHDrop) else { return [] }
        let drop = unsafeBitCast(handle, to: HDROP.self)
        let count = DragQueryFileW(drop, 0xFFFF_FFFF, nil, 0)
        guard count > 0 else { return [] }
        var paths: [String] = []
        for index in 0..<count {
            let length = DragQueryFileW(drop, index, nil, 0)
            guard length > 0, length < 0x8000 else { continue }  // the longest Win32 path is 32,767 units
            var buffer = [WCHAR](repeating: 0, count: Int(length) + 1)
            let copied = DragQueryFileW(drop, index, &buffer, length + 1)
            guard copied > 0, copied <= length else { continue }
            paths.append(String(decoding: buffer.prefix(Int(copied)), as: UTF16.self))
        }
        return paths
    }

    /// GetClipboardOwner's window, its process id, then the exe name through Win32Focus.processFacts (OpenProcess with
    /// PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW; SecureFocus.swift, shared with W9).
    public func ownerExeName() -> String? {
        guard let owner = GetClipboardOwner() else { return nil }
        var pid: DWORD = 0
        guard GetWindowThreadProcessId(owner, &pid) != 0, pid != 0 else { return nil }
        return Win32Focus.processFacts(pid).exe
    }

    /// GlobalSize of CF_UNICODETEXT's handle; no lock, no decoding.
    public func textByteCount() -> Int? {
        guard let handle = GetClipboardData(Win32.cfUnicodeText) else { return nil }
        return Int(clamping: GlobalSize(handle))
    }

    public func text(maxUnits: Int) -> String? {
        withLocked(GetClipboardData(Win32.cfUnicodeText)) { raw, size -> String in
            let count = min(size / 2, max(maxUnits, 0))
            let units = raw.bindMemory(to: UInt16.self, capacity: count)
            let buffer = UnsafeBufferPointer(start: units, count: count)
            let end = buffer.firstIndex(of: 0) ?? buffer.count
            return String(decoding: buffer.prefix(end), as: UTF16.self)
        }
    }

    public func setData(named name: String, bytes: [UInt8]) -> Bool {
        let id = format(name)
        return id != 0 && Self.set(id, bytes)
    }

    public func write(_ content: ClipboardContent) -> Bool {
        guard EmptyClipboard() else { return false }
        switch content {
        case .text(let string):
            var bytes: [UInt8] = []
            for unit in string.utf16 { withUnsafeBytes(of: unit.littleEndian) { bytes.append(contentsOf: $0) } }
            bytes.append(contentsOf: [0, 0])
            return Self.set(Win32.cfUnicodeText, bytes)
        case .files(let paths):
            return Self.set(Win32.cfHDrop, DropFiles.encode(paths))
        case .image(let png, let dib):
            let pngFormat = format(ClipboardImages.pngFormatName)
            return pngFormat != 0 && Self.set(pngFormat, [UInt8](png)) && Self.set(Win32.cfDib, dib)
        }
    }

    /// #2572: the clipboard format number of an image format; 0 when "PNG" did not register.
    private func formatID(_ image: ClipboardImageFormat) -> UINT {
        switch image {
        case .png: return format(ClipboardImages.pngFormatName)
        case .dibV5: return Win32.cfDibV5
        case .dib: return Win32.cfDib
        }
    }

    public func hasImage(_ image: ClipboardImageFormat) -> Bool {
        let id = formatID(image)
        return id != 0 && IsClipboardFormatAvailable(id)
    }

    /// GetClipboardData (which renders a delayed or synthesized format) and GlobalSize; no lock, no copy.
    public func imageByteCount(_ image: ClipboardImageFormat) -> Int? {
        let id = formatID(image)
        guard id != 0, let handle = GetClipboardData(id) else { return nil }
        return Int(clamping: GlobalSize(handle))
    }

    public func imageBytes(_ image: ClipboardImageFormat, maxBytes: Int) -> [UInt8]? {
        imageBytes(image, maxBytes: maxBytes, leading: 0)
    }

    /// #2604: one allocation of `leading` + the bytes, the clipboard's copied in once behind the zeroed room.
    public func imageBytes(_ image: ClipboardImageFormat, maxBytes: Int, leading: Int) -> [UInt8]? {
        let id = formatID(image)
        guard id != 0 else { return nil }
        return withLocked(GetClipboardData(id)) { raw, size -> [UInt8]? in
            let count = min(size, max(maxBytes, 0)), room = max(leading, 0)
            guard count <= Int.max - room else { return nil }
            var bytes = [UInt8](repeating: 0, count: room + count)
            if count > 0 {
                bytes.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: room).copyMemory(from: raw, byteCount: count) }
            }
            return bytes
        } ?? nil
    }

    public func pause(milliseconds: Int) { Sleep(DWORD(clamping: milliseconds)) }

    /// GlobalAlloc(GMEM_MOVEABLE) with `bytes`, then SetClipboardData. On success the clipboard owns the memory; on
    /// failure it is freed here. Empty `bytes` (#2594: the exclude format, whose presence is all it says) become one
    /// zero byte: a zero-size GMEM_MOVEABLE block is allocated discarded, and GlobalLock fails on it.
    /// #2594 round 2: static so the delayed-render self-test's WM_RENDERFORMAT answer (Win32ClipboardSelfTest.swift)
    /// shares it.
    static func set(_ format: UINT, _ bytes: [UInt8]) -> Bool {
        let bytes = bytes.isEmpty ? [0] : bytes
        guard let memory = GlobalAlloc(Win32.gmemMoveable, SIZE_T(bytes.count)) else { return false }
        guard let target = GlobalLock(memory) else {
            _ = GlobalFree(memory)
            return false
        }
        bytes.withUnsafeBytes { target.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
        _ = GlobalUnlock(memory)
        if SetClipboardData(format, memory) == nil {
            _ = GlobalFree(memory)
            return false
        }
        return true
    }

    /// `body` over a clipboard handle's locked bytes and GlobalSize; nil when the handle is nil or does not lock.
    private func withLocked<T>(_ handle: HANDLE?, _ body: (UnsafeMutableRawPointer, Int) -> T) -> T? {
        guard let handle, let raw = GlobalLock(handle) else { return nil }
        defer { _ = GlobalUnlock(handle) }
        let size = Int(clamping: GlobalSize(handle))
        return body(raw, size)
    }
}
#endif

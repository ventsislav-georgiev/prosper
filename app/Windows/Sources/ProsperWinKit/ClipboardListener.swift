// The Windows clipboard listener (#2569, W4; docs/windows-app-design.md section 4 "Clipboard listener" and section 6
// row W4): the Windows twin of the Mac's ClipboardMonitor (app/Sources/ProsperApp/Clipboard/ClipboardMonitor.swift).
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
//
// Every Win32 call sits behind `ClipboardSource` (Win32ClipboardSource below); the tests drive the listener with a fake
// source and never touch the real clipboard. The listener, the DROPFILES codec and the privacy mapping are plain Swift
// and build on the Mac too.
import Foundation
import ProsperCore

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
}

/// #2572: a source with no image formats (a clipboard that only takes text, as the launcher's copy fakes are).
extension ClipboardSource {
    public func hasImage(_ format: ClipboardImageFormat) -> Bool { false }
    public func imageByteCount(_ format: ClipboardImageFormat) -> Int? { nil }
    public func imageBytes(_ format: ClipboardImageFormat, maxBytes: Int) -> [UInt8]? { nil }
}

/// #2572: one image read inside the open section, converted after CloseClipboard.
struct PendingImage {
    var format: ClipboardImageFormat
    var bytes: [UInt8]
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
    /// C2's policy: the concealed markers, the caps, skipHistoryChange (Prosper's own writes).
    private var policy = ClipboardCapture()
    /// The sequence number last read; an update with the same number reads nothing.
    private var lastSequence: Int?
    /// Where failures are told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }

    public init(source: any ClipboardSource, store: ClipboardStore,
                codec: any ClipboardImageCodec = ClipboardImages.platformCodec()) {
        self.source = source
        self.store = store
        self.codec = codec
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
    @discardableResult
    public func clipboardDidUpdate() -> CaptureDecision? {
        guard source.sequenceNumber() != lastSequence else { return nil }
        guard let outcome = withOpenClipboard({ readChecked() }) else {
            report("clipboard busy after \(Self.openRetries + 1) attempts; change not read")
            return nil
        }
        guard var read = outcome else {
            report("clipboard changed during the read; dropped, the next update reads it")
            return nil
        }
        lastSequence = read.snapshot.changeCount
        // #2572: the image's PNG, converted now that the clipboard is closed. A failed conversion records no image:
        // the snapshot loses it and C2 decides on what is left (the text beside it, as the Mac's failed encode falls
        // through to the text, ClipboardMonitor.read), and it is reported.
        if let pending = read.image {
            if let converted = codec.png(from: pending.bytes, format: pending.format) {
                read.snapshot.image = ClipboardSnapshot.Image(pixelWidth: converted.width, pixelHeight: converted.height,
                                                              width: converted.width, height: converted.height,
                                                              png: converted.png)
            } else {
                report("clipboard image (\(pending.format.rawValue), \(pending.bytes.count) bytes) did not convert "
                       + "to PNG; not recorded")
            }
        }
        var decision = policy.decide(read.snapshot)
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
            let date = Date()
            for payload in payloads { store.insertCaptured(store.sealCapture(payload, date: date)) }
        }
        return decision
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

    /// Copy-back of a history row: a textual row's text, a file row's path, (#2572) an image row's PNG and its CF_DIB.
    /// False when there is nothing to put (an oversize row, a blob that is gone, a PNG that does not convert to a DIB:
    /// reported) or the copy failed.
    @discardableResult
    public func copy(_ item: ClipboardItem) -> Bool {
        guard let content = Self.content(of: item, in: store, codec: codec) else {
            if item.kind == .image { report("clipboard copy-back: the image row has no PNG that converts to a DIB") }
            return false
        }
        return copy(content)
    }

    /// What copying `item` back puts on the clipboard; nil for a row whose text or image is gone (an oversize row has
    /// none) or (#2572) whose PNG the codec does not convert to CF_DIB.
    static func content(of item: ClipboardItem, in store: ClipboardStore,
                        codec: any ClipboardImageCodec) -> ClipboardContent? {
        if item.kind.isTextual { return store.text(for: item).map(ClipboardContent.text) }
        if item.kind == .file, let path = item.sourcePath { return .files([nativePath(path)]) }
        if item.kind == .image, let png = store.imageData(for: item), let dib = codec.dib(fromPNG: png) {
            return .image(png: png, dib: dib)
        }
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
            guard let bytes = source.imageBytes(format, maxBytes: byteCount) else { continue }
            return .convert(PendingImage(format: format, bytes: bytes))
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
    /// at WM_ENDSESSION and at quit).
    public static func makeStore(in folder: DataFolder) -> ClipboardStore {
        ClipboardStore(dir: folder.clipboardDir, keySource: WindowsDeviceKey.keySource(at: folder.deviceKeyFile),
                       maxItems: { SettingsKeys.Defaults.clipboardHistoryMaxItems },
                       persistDelay: ClipboardStore.burstDelay)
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
        let id = formatID(image)
        guard id != 0 else { return nil }
        return withLocked(GetClipboardData(id)) { raw, size -> [UInt8] in
            [UInt8](UnsafeRawBufferPointer(start: raw, count: min(size, max(maxBytes, 0))))
        }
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

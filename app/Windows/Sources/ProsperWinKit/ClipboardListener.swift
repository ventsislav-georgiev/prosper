// The Windows clipboard listener (#2569, W4; docs/windows-app-design.md section 4 "Clipboard listener" and section 6
// row W4): the Windows twin of the Mac's ClipboardMonitor (app/Sources/ProsperApp/Clipboard/ClipboardMonitor.swift).
//
//   - AddClipboardFormatListener on the loop's message-only window; each WM_CLIPBOARDUPDATE calls
//     `clipboardDidUpdate()`. GetClipboardSequenceNumber is the snapshot's changeCount (the Mac's changeCount).
//   - The clipboard is opened with OpenClipboard, retried `openRetries` times with a short backoff, because another
//     process can hold it open. Read in C2's order: the privacy formats, then CF_HDROP (files, by path), then
//     CF_UNICODETEXT. Images are W8: no image format is read, so an image-only clip classifies as nothing, as an
//     image whose PNG did not encode does in C2.
//   - The privacy formats are the Windows equivalents of C2's concealed markers. Any one present puts
//     `concealedMarker` into the snapshot's markers, so ProsperCore's `ClipboardCapture.decide` skips the clip; the
//     policy is never re-implemented here.
//   - Copy-back (`copy`): EmptyClipboard plus SetClipboardData (CF_UNICODETEXT, or CF_HDROP built as DROPFILES), then
//     the new sequence number is C2's `skipHistoryChange`, so the WM_CLIPBOARDUPDATE of Prosper's own write records
//     no history row.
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
    /// CF_HDROP's paths (DragQueryFileW); empty when there is none.
    func files() -> [String]
    /// CF_UNICODETEXT, up to its first NUL; nil when there is none.
    func text() -> String?
    /// EmptyClipboard plus SetClipboardData for `content`. False when a call failed.
    func write(_ content: ClipboardContent) -> Bool
    /// The backoff between two OpenClipboard attempts (Sleep).
    func pause(milliseconds: Int)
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
    /// The C2 marker a privacy format maps onto (one of `ClipboardCapture.concealedMarkers`).
    public static let concealedMarker = "org.nspasteboard.ConcealedType"

    public let store: ClipboardStore
    private let source: any ClipboardSource
    /// C2's policy: the concealed markers, the caps, skipHistoryChange (Prosper's own writes).
    private var policy = ClipboardCapture()
    /// The sequence number last read; an update with the same number reads nothing.
    private var lastSequence: Int?
    /// Where failures are told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }

    public init(source: any ClipboardSource, store: ClipboardStore) {
        self.source = source
        self.store = store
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
    /// busy through every retry (the number is then left unseen, so the next update reads this clip).
    @discardableResult
    public func clipboardDidUpdate() -> CaptureDecision? {
        let sequence = source.sequenceNumber()
        guard sequence != lastSequence else { return nil }
        guard let snapshot = withOpenClipboard({ read(sequence: sequence) }) else {
            report("clipboard busy after \(Self.openRetries + 1) attempts; change \(sequence) not read")
            return nil
        }
        lastSequence = sequence
        let decision = policy.decide(snapshot)
        if case .payloads(let payloads)? = decision.record {
            let date = Date()
            for payload in payloads { store.insertCaptured(store.sealCapture(payload, date: date)) }
        }
        return decision
    }

    /// Copy-back: puts `content` on the clipboard and records the new sequence number as Prosper's own, so its
    /// update adds no history row. False when the clipboard stayed busy or a write call failed.
    @discardableResult
    public func copy(_ content: ClipboardContent) -> Bool {
        let wrote = withOpenClipboard { source.write(content) }
        guard wrote == true else {
            report("clipboard copy-back failed" + (wrote == nil ? " (busy)" : ""))
            return false
        }
        // Read after CloseClipboard: the number the WM_CLIPBOARDUPDATE for this write carries.
        policy.skipHistoryChange = source.sequenceNumber()
        return true
    }

    /// Copy-back of a history row: a textual row's text, a file row's path. Images are W8: false.
    @discardableResult
    public func copy(_ item: ClipboardItem) -> Bool {
        guard let content = Self.content(of: item, in: store) else { return false }
        return copy(content)
    }

    /// What copying `item` back puts on the clipboard; nil for an image or a row whose text is gone.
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

    /// The clipboard as C2's snapshot, read only as far as the decision reaches (markers, then files, then text), so a
    /// concealed clip's text is never read.
    private func read(sequence: Int) -> ClipboardSnapshot {
        var snapshot = ClipboardSnapshot(changeCount: sequence, markers: privacyMarkers())
        if ClipboardCapture.isConcealed(snapshot.markers) { return snapshot }
        snapshot.fileURLs = source.files().map { URL(fileURLWithPath: $0) }
        if !snapshot.fileURLs.isEmpty { return snapshot }
        snapshot.text = source.text()
        return snapshot
    }

    /// The Windows privacy formats present, each with `concealedMarker`: ExcludeClipboardContentFromMonitorProcessing
    /// or "Clipboard Viewer Ignore" present, or CanIncludeInClipboardHistory present and not a non-zero DWORD (a
    /// value that does not read as a DWORD is treated as zero: fail closed).
    func privacyMarkers() -> Set<String> {
        var markers = Set<String>()
        for name in [Self.excludeFormat, Self.viewerIgnoreFormat] where source.hasFormat(named: name) {
            markers.insert(name)
        }
        if source.hasFormat(named: Self.canIncludeInHistoryFormat),
           (source.dword(named: Self.canIncludeInHistoryFormat) ?? 0) == 0 {
            markers.insert(Self.canIncludeInHistoryFormat)
        }
        if !markers.isEmpty { markers.insert(Self.concealedMarker) }
        return markers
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

    public func text() -> String? {
        withLocked(GetClipboardData(Win32.cfUnicodeText)) { raw, size -> String in
            let units = raw.bindMemory(to: UInt16.self, capacity: size / 2)
            let buffer = UnsafeBufferPointer(start: units, count: size / 2)
            let end = buffer.firstIndex(of: 0) ?? buffer.count
            return String(decoding: buffer.prefix(end), as: UTF16.self)
        }
    }

    public func write(_ content: ClipboardContent) -> Bool {
        guard EmptyClipboard() else { return false }
        switch content {
        case .text(let string):
            var bytes: [UInt8] = []
            for unit in string.utf16 { withUnsafeBytes(of: unit.littleEndian) { bytes.append(contentsOf: $0) } }
            bytes.append(contentsOf: [0, 0])
            return set(Win32.cfUnicodeText, bytes)
        case .files(let paths):
            return set(Win32.cfHDrop, DropFiles.encode(paths))
        }
    }

    public func pause(milliseconds: Int) { Sleep(DWORD(clamping: milliseconds)) }

    /// GlobalAlloc(GMEM_MOVEABLE) with `bytes`, then SetClipboardData. On success the clipboard owns the memory; on
    /// failure it is freed here.
    private func set(_ format: UINT, _ bytes: [UInt8]) -> Bool {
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

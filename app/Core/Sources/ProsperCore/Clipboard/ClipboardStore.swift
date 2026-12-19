#if canImport(Combine)
import Combine
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Persistent store for clipboard history. Index records live in `index.json`;
/// payload blobs (full text, image PNG) live as sibling files so huge clips
/// stay off the heap. `file` entries reference the source path (not copied).
///
/// `@MainActor` + `ObservableObject` so the SwiftUI panel observes it directly.
/// #2562: in ProsperCore. Where Combine exists (the Mac) the store is the same `ObservableObject` with the same
/// `@Published` properties (the conformance is the extension below); elsewhere they are plain properties. The app
/// supplies the key source, the retention cap, the "clip.persist" measurement and the quit flush
/// (Mac: ClipboardServices.swift, which also keeps `shared`, `defaultDir`, the NSImage add and the pasteboard copy).
@MainActor
public final class ClipboardStore {
    /// #2363: how long a persist waits for more changes before index.json is written once.
    public nonisolated static let burstDelay: TimeInterval = 0.5

    #if canImport(Combine)
    @Published public private(set) var items: [ClipboardItem] = [] { didSet { onChange?() } }
    #else
    public private(set) var items: [ClipboardItem] = [] { didSet { onChange?() } }
    #endif

    /// #2566 (C2): told after every change of `items`, `notice` or `receiving`, on main. A view with no Combine
    /// (Windows) redraws from it; the Mac observes the `@Published` properties instead and leaves it nil.
    public var onChange: (() -> Void)?

    /// #2612 (QA q1611 n3): told the unpinned rows' count, on main, when a deferred load (#1285: the key was unreadable
    /// at init, so index.json is read at the first persist with the key) has merged the disk history in, before the cap
    /// trims it: the app may raise its cap there (Windows: `WindowsSettingsFile.keepStoredHistory`). The load at init
    /// is not told: the app reads `items` after init. Nil (the Mac) changes nothing.
    public var onDeferredLoad: ((_ unpinnedRows: Int) -> Void)?

    /// Max retained *unpinned* entries; oldest evicted (and blobs deleted)
    /// beyond this. Pinned entries are never evicted and don't count toward it.
    /// User-configurable (Settings → General), defaults to 500.
    /// #2562: read through the app's closure on every use (Mac: `Preferences.clipboardHistoryMaxItems`).
    private var maxItems: Int { maxItemsSource() }
    private let maxItemsSource: () -> Int

    /// #617: uploads from the phone still arriving, by id: the History row's progress (#632).
    /// They join `items` only once complete; a failed or cancelled one just leaves this map.
    #if canImport(Combine)
    @_spi(ProsperApp) @Published public private(set) var receiving: [UUID: ClipboardReceiving] = [:] { didSet { onChange?() } }
    #else
    @_spi(ProsperApp) public private(set) var receiving: [UUID: ClipboardReceiving] = [:] { didSet { onChange?() } }
    #endif
    private var receivingCancel: [UUID: @Sendable () -> Void] = [:]

    public nonisolated let dir: URL
    nonisolated private let indexURL: URL
    /// #1067 test seam: told each blob name readBlob opens, on the reading thread. @Sendable, so
    /// a closure made in MainActor code is not MainActor-isolated and may run on any queue.
    public nonisolated let onBlobRead: (@Sendable (String) -> Void)?
    /// #1100 test seam: told each phone item's id once sealRemote has written its blob, on the sealing thread.
    public nonisolated let onSeal: (@Sendable (UUID) -> Void)?

    /// #1285: where the sealing key comes from (tests inject one). While it throws the store
    /// writes nothing: no blob, no index, no sweep; clips are held in memory and the next
    /// persist asks again. The key is kept only once a call succeeded.
    /// #2562: no default here: the app passes its device key (Mac: `ClipboardCrypto.deviceKey`).
    public nonisolated let keySource: ClipboardCrypto.KeySource
    nonisolated private let cachedKey = ClipboardLock<SymmetricKey?>(initialState: nil)
    /// #1285: blob bytes captured while the key is unavailable, by blob name; written by persist.
    nonisolated private let held = ClipboardLock(initialState: [String: Data]())
    /// #1285: index.json exists but was not read for want of the key; merged in before it is written.
    private var unreadIndex = false
    /// #1288: Clear All ran while unreadIndex was set; the merge then keeps only the pinned disk rows.
    private var clearedWhileUnread = false
    /// #1294: an empty file beside index.json, made by Clear All while unreadIndex (no key needed): the
    /// clear survives a quit. load() then keeps only the pinned rows; the next successful persist removes it.
    nonisolated private let clearedURL: URL
    /// #1285: a plain line for the panel while history is not being saved; nil otherwise.
    #if canImport(Combine)
    @Published public private(set) var notice: String? { didSet { onChange?() } }
    #else
    public private(set) var notice: String? { didSet { onChange?() } }
    #endif
    @_spi(ProsperApp) public static let keyNotice = "Clipboard history is not being saved: Prosper cannot read its device key. New clips are kept until Prosper quits."

    /// #2363: 0 writes index.json inline on every persist (the parent's behaviour, kept for direct
    /// `ClipboardStore(dir:)` callers); above 0 the first persist of a burst schedules one write that
    /// many seconds later, encoded, sealed and written on `writeQueue`.
    private let persistDelay: TimeInterval
    private var pendingIndexWrite: DispatchWorkItem?
    nonisolated private let writeQueue = DispatchQueue(label: "prosper.clipboard.index", qos: .utility)
    /// #2363 counter seam: index.json writes made, on any thread.
    nonisolated private let indexWriteCount = ClipboardLock(initialState: 0)
    @_spi(ProsperApp) public nonisolated var indexWrites: Int { indexWriteCount.withLock { $0 } }
    /// #2562: the app's measurement of persist's main-thread share (Mac: the Perf op "clip.persist", #2359): called
    /// where the op began, it answers the call that ends it. Nil measures nothing.
    private let measurePersist: (() -> () -> Void)?

    /// `dir` is a seam: tests pass a tempDir(), never the real store. #2562: the app supplies the rest: the key
    /// source, the retention cap, the persist measurement; a debounced store's quit flush is the app's too
    /// (it calls `flush()` when the app quits; Mac: `NSApplication.willTerminateNotification`).
    public init(dir base: URL, onBlobRead: (@Sendable (String) -> Void)? = nil,
                onSeal: (@Sendable (UUID) -> Void)? = nil, keySource: @escaping ClipboardCrypto.KeySource,
                maxItems: @escaping () -> Int, persistDelay: TimeInterval = 0,
                measurePersist: (() -> () -> Void)? = nil) {
        dir = base
        self.persistDelay = persistDelay
        self.keySource = keySource
        maxItemsSource = maxItems
        self.measurePersist = measurePersist
        indexURL = base.appending(path: "index.json")
        clearedURL = base.appending(path: "index.cleared")
        self.onBlobRead = onBlobRead
        self.onSeal = onSeal
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if load() { sweep() }
    }

    // MARK: - Public API

    /// Adds a text entry, persisting the full text to a blob file. The text is
    /// content-classified (link / email / color / plain) for icon + filtering.
    public func addText(_ string: String, encrypt: Bool = true) {
        insertCaptured(sealCapture(.text(string, encrypt: encrypt), date: Date()))
    }

    /// Adds an image entry, persisting PNG bytes to a blob file. #2562: `width`/`height` are the image's point size
    /// (the row's preview); the app measures its own image type (Mac: `addImage(_ image: NSImage, pngData:)`).
    public func addImage(pngData: Data, width: Int, height: Int, encrypt: Bool = true) {
        insertCaptured(sealCapture(.image(png: pngData, width: width, height: height, encrypt: encrypt), date: Date()))
    }

    /// Records an oversize image as a metadata-only entry: no blob is decoded or
    /// stored (it would spike memory), so the row shows its dimensions and a
    /// placeholder, and paste-back is unavailable. Keeps the UI fast on huge clips.
    public func addOversizeImage(width: Int, height: Int) {
        insertCaptured(sealCapture(.oversizeImage(width: width, height: height), date: Date()))
    }

    /// Records oversize text as a metadata-only entry (preview snippet only, no
    /// blob). Avoids persisting/encrypting multi-megabyte payloads.
    public func addOversizeText(byteCount: Int, preview: String) {
        insertCaptured(sealCapture(.oversizeText(byteCount: byteCount, preview: preview), date: Date()))
    }

    /// Adds a file reference (the file itself is not copied into the store).
    public func addFile(_ url: URL) {
        insertCaptured(sealCapture(.file(url), date: Date()))
    }

    /// #2363: one local copy as the monitor read it on main. `width`/`height` of an image are its
    /// point size (the row's preview), as `addImage` always showed.
    public enum CapturePayload: Sendable, Equatable {
        case text(String, encrypt: Bool)
        case image(png: Data, width: Int, height: Int, encrypt: Bool)
        case oversizeImage(width: Int, height: Int)
        case oversizeText(byteCount: Int, preview: String)
        case file(URL)
    }

    /// #2363: the costly half of an add, safe off main: preview, classify, sha256 and the sealed blob
    /// (a fresh name, so a duplicate never touches a kept row's blob). Nil when the blob write fails.
    public nonisolated func sealCapture(_ payload: CapturePayload, date: Date) -> ClipboardItem? {
        switch payload {
        case .text(let string, let encrypt):
            let id = UUID(), blob = "\(id.uuidString).txt", data = Data(string.utf8)
            guard writeBlob(data, to: blob, encrypt: encrypt) else {
                NSLog("prosper: clipboard text write failed")
                return nil
            }
            return ClipboardItem(id: id, kind: Self.classify(string), createdAt: date, preview: Self.textPreview(string),
                                 byteCount: data.count, blobFile: blob, sourcePath: nil, fileName: nil,
                                 sha256: Self.sha256(data))
        case .image(let png, let w, let h, let encrypt):
            let id = UUID(), blob = "\(id.uuidString).png"
            guard writeBlob(png, to: blob, encrypt: encrypt) else {
                NSLog("prosper: clipboard image write failed")
                return nil
            }
            return ClipboardItem(id: id, kind: .image, createdAt: date, preview: "Image \(w)×\(h)",
                                 byteCount: png.count, blobFile: blob, sourcePath: nil, fileName: nil,
                                 sha256: Self.sha256(png))
        case .oversizeImage(let width, let height):
            let preview = width > 0 && height > 0
                ? "Image \(width)×\(height) — too large to store"
                : "Image — too large to store"
            return ClipboardItem(id: UUID(), kind: .image, createdAt: date, preview: preview,
                                 byteCount: 0, blobFile: nil, sourcePath: nil, fileName: nil)
        case .oversizeText(let byteCount, let preview):
            let snippet = Self.textPreview(preview)
            let mb = Double(byteCount) / (1024 * 1024)
            let label = snippet.isEmpty
                ? String(format: "Large text — %.1f MB, too large to store", mb)
                : snippet
            return ClipboardItem(id: UUID(), kind: .text, createdAt: date, preview: label,
                                 byteCount: byteCount, blobFile: nil, sourcePath: nil, fileName: nil)
        case .file(let url):
            let path = url.path, name = url.lastPathComponent
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
            return ClipboardItem(id: UUID(), kind: .file, createdAt: date, preview: name,
                                 byteCount: size, blobFile: nil, sourcePath: path, fileName: name)
        }
    }

    /// #2363: the main half of an add. The parent's dedupe, checked against the newest row now: a text
    /// equal to the newest textual row, or a file whose path is the newest file row's, is dropped
    /// (and its fresh blob removed). Equal text = equal sha256 when both rows carry one (every local
    /// and phone text does, over the UTF-8 bytes), else the newest row's blob read back, as before.
    public func insertCaptured(_ item: ClipboardItem?) {
        guard let item else { return }
        if let first = items.first {
            let duplicate: Bool
            if item.kind.isTextual, first.kind.isTextual, let path = first.blobFile, let mine = item.blobFile {
                if let a = first.sha256, let b = item.sha256 { duplicate = a == b }
                else { duplicate = readBlob(path) == readBlob(mine) }
            } else if item.kind == .file, first.kind == .file {
                duplicate = first.sourcePath == item.sourcePath
            } else {
                duplicate = false
            }
            if duplicate {
                if let blob = item.blobFile { removeBlobFile(blob) }
                return
            }
        }
        insert(item)
    }

    // #2562: copyToPasteboard (the entry back onto the general pasteboard, an image decoded there) is the app's.

    /// Full text of a textual entry (for the preview pane), or nil.
    public func text(for item: ClipboardItem) -> String? {
        guard item.kind.isTextual, let blob = item.blobFile,
              let data = readBlob(blob) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Decrypted image bytes for a stored image entry (for the preview pane and
    /// thumbnails), or nil. Blobs are encrypted at rest, so callers can't read
    /// the file URL directly — they decode this in-memory `Data` instead.
    public func imageData(for item: ClipboardItem) -> Data? {
        guard item.kind == .image, let blob = item.blobFile else { return nil }
        return readBlob(blob)
    }

    public func delete(_ item: ClipboardItem) {
        if let blob = item.blobFile { removeBlobFile(blob) }
        items.removeAll { $0.id == item.id }
        persist(now: true)   // #2363 f1: a removal is on disk before this returns
    }

    /// Toggles the pinned flag and re-sorts (pinned first, newest within group).
    public func togglePin(_ item: ClipboardItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].pinned.toggle()
        sort()
        persist()
    }

    /// Renames an entry (user title). Empty string clears the title.
    public func rename(_ item: ClipboardItem, to title: String) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        items[idx].title = trimmed.isEmpty ? nil : trimmed
        persist()
    }

    public func clearAll() {
        // Pinned entries are protected from "clear all" too.
        let removed = items.filter { !$0.pinned }
        for item in removed where item.blobFile != nil {
            removeBlobFile(item.blobFile!)
        }
        items.removeAll { !$0.pinned }
        if unreadIndex { clearedWhileUnread = true; markCleared() }
        persist(now: true)   // #2363 f1: a removal is on disk before this returns
    }

    // MARK: - From the phone (#617)

    public func item(_ id: UUID) -> ClipboardItem? { items.first { $0.id == id } }

    /// Content dedupe: an entry with this sha256 and of this kind (#1100: every textual kind is one,
    /// so a text and a file of the same bytes are two entries) is kept as the one entry, moved to
    /// `date` when that is newer. The kept entry when there was one (the caller skips its item).
    @discardableResult
    public func dedupe(sha256: String, kind: ClipboardKind, date: Date) -> ClipboardItem? {
        guard let i = items.firstIndex(where: { $0.sha256 == sha256 && ($0.kind.isTextual ? kind.isTextual : $0.kind == kind) })
        else { return nil }
        guard date > items[i].createdAt else { return items[i] }
        items[i].createdAt = date
        let kept = items[i]
        sort()
        persist()
        return kept
    }

    @_spi(ProsperApp) public enum RemotePayload: Sendable {
        case text(String)
        /// Any ImageIO-decodable bytes, stored as received.
        case image(Data, width: Int, height: Int)
        /// A received file under the received-files folder, referenced like a copied Mac file.
        case file(URL)

        /// The kind dedupe compares (sealRemote classifies a text further; all textual kinds match).
        public nonisolated var kind: ClipboardKind {
            switch self {
            case .text: .text
            case .image: .image
            case .file: .file
            }
        }
    }

    /// Inserts a phone item at its own date. Text and image are sealed through writeBlob,
    /// whatever their size (#617: no plaintext in the store dir). False when the write fails.
    @discardableResult
    @_spi(ProsperApp) public func addRemote(id: UUID, date: Date, source: String, sha256: String, _ payload: RemotePayload) -> Bool {
        guard let item = sealRemote(id: id, date: date, source: source, sha256: sha256, payload) else { return false }
        insertRemote(item)
        return true
    }

    /// #617 fix round 1: addRemote's half that runs off main: classify, the preview and the
    /// sealed blob, under a fresh blob name so a losing duplicate never touches a kept item's
    /// blob. Nil when the write fails. Then insertRemote on main, or removeBlob if it loses.
    @_spi(ProsperApp) public nonisolated func sealRemote(id: UUID, date: Date, source: String, sha256: String, _ payload: RemotePayload) -> ClipboardItem? {
        let item: ClipboardItem
        switch payload {
        case .text(let s):
            let blob = "\(UUID().uuidString).txt"
            guard writeSealing(Data(s.utf8), to: blob) else { return nil }
            item = ClipboardItem(id: id, kind: Self.classify(s), createdAt: date, preview: Self.textPreview(s),
                                 byteCount: s.utf8.count, blobFile: blob, sourcePath: nil, fileName: nil,
                                 source: source, sha256: sha256)
        case .image(let data, let w, let h):
            let blob = "\(UUID().uuidString).png"
            guard writeSealing(data, to: blob) else { return nil }
            item = ClipboardItem(id: id, kind: .image, createdAt: date, preview: "Image \(w)×\(h)",
                                 byteCount: data.count, blobFile: blob, sourcePath: nil, fileName: nil,
                                 source: source, sha256: sha256)
        case .file(let url):
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
            item = ClipboardItem(id: id, kind: .file, createdAt: date, preview: url.lastPathComponent,
                                 byteCount: size, blobFile: nil, sourcePath: url.path, fileName: url.lastPathComponent,
                                 source: source, sha256: sha256)
        }
        onSeal?(id)
        return item
    }

    @_spi(ProsperApp) public func insertRemote(_ item: ClipboardItem) {
        insert(item)
        unseal(item)
    }

    /// A sealed item's blob, off main, once its insert lost.
    @_spi(ProsperApp) public nonisolated func removeBlob(_ item: ClipboardItem) {
        if let blob = item.blobFile { removeBlobFile(blob) }
        unseal(item)
    }

    /// #1067: blob names sealRemote wrote and no insertRemote or removeBlob has settled yet,
    /// process-wide. A name is a fresh UUID, so it is unique across stores. The sweep skips them.
    nonisolated private static let sealing = ClipboardLock(initialState: Set<String>())

    /// writeBlob (sealed) for a phone item, its name held in `sealing` from before the file exists.
    nonisolated private func writeSealing(_ data: Data, to name: String) -> Bool {
        Self.sealing.withLock { _ = $0.insert(name) }
        if writeBlob(data, to: name, encrypt: true) { return true }
        Self.sealing.withLock { _ = $0.remove(name) }
        return false
    }

    nonisolated private func unseal(_ item: ClipboardItem) {
        if let blob = item.blobFile { Self.sealing.withLock { _ = $0.remove(blob) } }
    }

    /// An upload starts arriving; `cancel` drops its connection (whose teardown calls endReceiving).
    @_spi(ProsperApp) public func beginReceiving(_ r: ClipboardReceiving, cancel: @escaping @Sendable () -> Void) {
        receiving[r.id] = r
        receivingCancel[r.id] = cancel
    }

    /// Bytes so far; ignored once the upload has ended.
    @_spi(ProsperApp) public func receivingProgress(_ id: UUID, bytes: Int) {
        guard receiving[id] != nil else { return }
        receiving[id]?.bytes = bytes
    }

    @_spi(ProsperApp) public func endReceiving(_ id: UUID) {
        receiving[id] = nil
        receivingCancel[id] = nil
    }

    /// Cancels an upload still arriving (#632's Esc): its connection closes, the partial
    /// payload is discarded and the row leaves `receiving`.
    @_spi(ProsperApp) public func cancel(_ id: UUID) {
        let c = receivingCancel[id]
        endReceiving(id)
        c?()
    }

    public nonisolated static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Internals

    private func insert(_ item: ClipboardItem) {
        items.insert(item, at: 0)
        sort()
        evictIfNeeded()
        persist()
    }

    /// Pinned entries first, then by recency (descending) within each group.
    private func sort() {
        items.sort { a, b in
            if a.pinned != b.pinned { return a.pinned }
            return a.createdAt > b.createdAt
        }
    }

    /// True when it dropped rows.
    @discardableResult
    private func evictIfNeeded() -> Bool {
        let unpinned = items.filter { !$0.pinned }
        guard unpinned.count > maxItems else { return false }
        // Items are already sorted (pinned first, newest first), so the oldest
        // unpinned sit at the tail — drop everything beyond the cap.
        let victims = unpinned.suffix(unpinned.count - maxItems)
        let victimIDs = Set(victims.map(\.id))
        for item in victims where item.blobFile != nil {
            removeBlobFile(item.blobFile!)
        }
        items.removeAll { victimIDs.contains($0.id) }
        return true
    }

    /// #2363 f1: `now` is a user's removal (delete, Clear All, a lowered cap): on a debounced store the
    /// index is written before this returns, behind any write already queued, so a crash cannot bring
    /// the removed rows back. With no key nothing is written or scheduled either way (#1285).
    private func persist(now: Bool = false) {
        // #1285: no key, no write: the index on disk and its blobs stay as they are.
        guard let key = self.key() else { return refuse() }
        // #2359 op, kept around this same function: since #2363 it times only the main thread's share.
        let perfEnd = measurePersist?()   // #2359: measurement only (#2562: the app's "clip.persist" op)
        defer { perfEnd?() }
        if unreadIndex {
            // The key is back: the history on disk joins the clips captured meanwhile.
            if let disk = readIndex(key) {
                let mine = Set(items.map(\.id))
                let theirs = disk.filter { !mine.contains($0.id) }
                // #1288: a Clear All in the window reaches the unpinned disk rows and their blobs now.
                let kept = clearedWhileUnread ? theirs.filter(\.pinned) : theirs
                if clearedWhileUnread {
                    for row in theirs where !row.pinned { if let blob = row.blobFile { removeBlobFile(blob) } }
                }
                items += kept
                sort()
                onDeferredLoad?(items.filter { !$0.pinned }.count)   // #2612: before the cap trims the merge
                evictIfNeeded()
            }
            unreadIndex = false
            clearedWhileUnread = false
        }
        for (name, data) in held.withLock({ $0 }) where writeBlob(data, to: name, encrypt: true) {
            held.withLock { _ = $0.removeValue(forKey: name) }
        }
        notice = nil
        guard persistDelay > 0 else { return writeIndex(items, key) }
        if now {
            // A pending burst write is folded into this one. writeQueue's jobs never wait on main, so
            // waiting on it from main cannot deadlock (flush does the same).
            pendingIndexWrite?.cancel()
            pendingIndexWrite = nil
            let snapshot = items
            return writeQueue.sync { writeIndex(snapshot, key) }
        }
        // #2363: one index write per burst: a write already scheduled will carry this change too.
        guard pendingIndexWrite == nil else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.writePendingIndex() } }
        pendingIndexWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + persistDelay, execute: work)
    }

    /// #2363: the scheduled write, now: the history as it is at this moment goes to `writeQueue`
    /// (serial, so snapshots land in the order taken). No-op when nothing is pending.
    private func writePendingIndex() {
        guard let work = pendingIndexWrite else { return }
        work.cancel()
        pendingIndexWrite = nil
        // persist scheduled it with the key in hand, and a key once read is cached.
        guard let key = self.key() else { return }
        let snapshot = items
        writeQueue.async { self.writeIndex(snapshot, key) }
    }

    /// #2363: writes a pending index now and waits for every queued write (the quit path).
    public func flush() {
        writePendingIndex()
        writeQueue.sync {}
    }

    /// JSON-encode, seal and atomically write the whole history; on main inline, or on `writeQueue`.
    nonisolated private func writeIndex(_ items: [ClipboardItem], _ key: SymmetricKey) {
        do {
            let json = try JSONEncoder().encode(items)
            let sealed = try ClipboardCrypto.encrypt(json, key: key)
            try sealed.write(to: indexURL, options: .atomic)
            protect(indexURL)
            removeMarker()  // only now: the index no longer holds the cleared rows
        } catch {
            NSLog("prosper: clipboard index write failed: \(error.localizedDescription)")
        }
        indexWriteCount.withLock { $0 += 1 }
    }

    /// True only when index.json was read and decoded: the sweep runs only then.
    private func load() -> Bool {
        // #1294: a marker with no index has nothing to clear: ignored and removed.
        guard FileManager.default.fileExists(atPath: indexURL.path) else { removeMarker(); return false }
        let marked = markerApplies()
        // #1285: without the key the index is left unread and untouched, and no sweep runs.
        guard let key = self.key() else { unreadIndex = true; clearedWhileUnread = marked; refuse(); return false }
        guard let decoded = readIndex(key) else { return false }
        // #1294: the sweep removes the dropped rows' blobs (once aged); the marker stays until a persist.
        items = marked ? decoded.filter(\.pinned) : decoded
        sort()
        return true
    }

    /// Encrypted index (current), or legacy plaintext JSON written by pre-encryption builds;
    /// either way decoded, and the next persist writes it back encrypted. Nil when unreadable.
    private func readIndex(_ key: SymmetricKey) -> [ClipboardItem]? {
        guard let raw = try? Data(contentsOf: indexURL) else { return nil }
        return try? JSONDecoder().decode([ClipboardItem].self, from: ClipboardCrypto.decryptOrPlaintext(raw, key: key))
    }

    /// #1294/#1296: the marker (0600) holds the hex SHA-256 of the sealed index it was made against (no key
    /// needed); empty when the index cannot be read, and an empty marker from a #1294 build counts too.
    /// A failure is logged, never fatal.
    private func markCleared() {
        #if canImport(Darwin)
        let fd = open(clearedURL.path, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return NSLog("prosper: clipboard clear marker not written (errno \(errno))") }
        let hex = (try? Data(contentsOf: indexURL)).map(Self.sha256Hex) ?? ""
        let wrote = hex.withCString { write(fd, $0, strlen($0)) } == hex.utf8.count
        if close(fd) != 0 || !wrote { NSLog("prosper: clipboard clear marker not written (errno \(errno))") }
        #else
        // #2564: no POSIX open here: written beside the name and moved into place, so a link there is never followed.
        let hex = (try? Data(contentsOf: indexURL)).map(Self.sha256Hex) ?? ""
        if !Self.writeMarkerNoFollow(Data(hex.utf8), to: clearedURL) { NSLog("prosper: clipboard clear marker not written") }
        #endif
    }

    /// #2564: the off-Darwin marker write, compiled everywhere so the Mac tests it (the Mac's markCleared keeps its
    /// O_NOFOLLOW open). The bytes go to a fresh 0600 file beside `url` (`.withoutOverwriting`: an exclusive create),
    /// then a rename puts it at `url`. A link already at `url` is taken away itself (removeItem never follows a link)
    /// and its target is never opened; a regular file there is replaced. A folder, FIFO or socket of that name is
    /// left alone: false. Any failure: false and the temp file removed; the caller logs it, never fatal. The move
    /// refuses a name taken again between the two steps (false), so nothing is ever written through a link.
    nonisolated static func writeMarkerNoFollow(_ data: Data, to url: URL) -> Bool {
        let fm = FileManager.default
        // attributesOfItem is lstat: it reports a link as a link. Nil: nothing has that name.
        let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        if let type, type != .typeRegular, type != .typeSymbolicLink { return false }
        let tmp = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent)-\(UUID().uuidString)")
        do {
            try data.write(to: tmp, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            if type != nil { try fm.removeItem(at: url) }
            try fm.moveItem(at: tmp, to: url)
            return true
        } catch {
            try? fm.removeItem(at: tmp)
            return false
        }
    }

    private static func sha256Hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    #if !canImport(Darwin)
    /// #2562: lstat's answer through Foundation (attributesOfItem never follows a link): a regular file?, its size
    /// and its modification time in whole seconds; nil when nothing has that name.
    nonisolated private static func fileInfo(_ path: String) -> (regular: Bool, size: Int64, mtime: Double)? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return ((a[.type] as? FileAttributeType) == .typeRegular, (a[.size] as? NSNumber)?.int64Value ?? 0,
                (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? .infinity)
    }
    #endif

    /// #1296: only lstat says regular file (never followed): a folder, link or FIFO of that name is ignored
    /// and never removed; a name that exists but is not a regular file is logged once, at load.
    nonisolated private func markerIsRegular() -> Bool {
        #if canImport(Darwin)
        var st = stat()
        return lstat(clearedURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
        #else
        return Self.fileInfo(clearedURL.path)?.regular ?? false
        #endif
    }

    nonisolated private func removeMarker() {
        #if canImport(Darwin)
        if markerIsRegular() { unlink(clearedURL.path) }
        #else
        if markerIsRegular() { try? FileManager.default.removeItem(atPath: clearedURL.path) }
        #endif
    }

    /// #1296: a regular marker that is empty, or whose hash is the index.json on disk now. A mismatch means
    /// the index was rewritten after the clear (a crash before the unlink): ignored, removed at the next persist.
    private func markerApplies() -> Bool {
        #if canImport(Darwin)
        var st = stat()
        guard lstat(clearedURL.path, &st) == 0 else { return false }
        let size = Int64(st.st_size)
        #else
        guard let size = Self.fileInfo(clearedURL.path)?.size else { return false }
        #endif
        guard markerIsRegular() else { NSLog("prosper: clipboard clear marker is not a regular file: ignored"); return false }
        guard size <= 128, let body = try? Data(contentsOf: clearedURL) else { return false }
        if body.isEmpty { return true }
        guard let raw = try? Data(contentsOf: indexURL) else { return false }
        return body == Data(Self.sha256Hex(raw).utf8)
    }

    /// #1285: the key, asking keySource again until one call succeeds; nil while it throws.
    nonisolated private func key() -> SymmetricKey? {
        if let k = cachedKey.withLock({ $0 }) { return k }
        guard let k = try? keySource() else { return nil }
        cachedKey.withLock { $0 = k }
        return k
    }

    /// #1285: the one notice (and one log line) while history is not being saved.
    private func refuse() {
        guard notice == nil else { return }
        notice = Self.keyNotice
        NSLog("prosper: clipboard history not saved: the device key is unavailable")
    }

    /// A blob's file, or its bytes held in memory while the key was unavailable.
    nonisolated private func removeBlobFile(_ name: String) {
        held.withLock { _ = $0.removeValue(forKey: name) }
        try? FileManager.default.removeItem(at: dir.appending(path: name))
    }

    /// #1067: removes the blobs no row references, as a quit between a phone item's seal and its
    /// insert leaves. Once, from init on main, after load() read the index. Only names directly in
    /// `dir` of this store's own pattern, not named by any row nor held in `sealing`; lstat, so
    /// only a regular file (never a link or a folder) unmodified for sweepMinAge; unlink, which never
    /// follows a link.
    private func sweep() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let keep = Set(items.compactMap(\.blobFile) + items.compactMap(\.sourcePath).map { NSString(string: $0).lastPathComponent })
            .union(Self.sealing.withLock { $0 })
        var removed = 0
        for name in names where Self.isBlobName(name) && !keep.contains(name) {
            let path = dir.appending(path: name).path
            // Old enough only: `sealing` is per process, so another Prosper on this folder may be mid-seal.
            // The file's mtime is never an arithmetic operand (any value a volume returns compares safely);
            // a clock set back puts the cutoff before the file's mtime: the file stays.
            #if canImport(Darwin)
            var st = stat()
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_mtimespec.tv_sec <= time(nil) - Self.sweepMinAge, unlink(path) == 0 else { continue }
            #else
            guard let info = Self.fileInfo(path), info.regular,
                  info.mtime <= Date().timeIntervalSince1970 - Double(Self.sweepMinAge),
                  (try? FileManager.default.removeItem(atPath: path)) != nil else { continue }
            #endif
            removed += 1
        }
        if removed > 0 { NSLog("prosper: clipboard sweep removed \(removed) unreferenced file(s)") }
    }

    /// Seconds an unreferenced blob must sit unmodified before the launch sweep removes it.
    public nonisolated static let sweepMinAge = 600

    /// The names this store gives its blobs, and only those: "<UUID().uuidString>.txt" or ".png".
    public nonisolated static func isBlobName(_ name: String) -> Bool {
        let ns = NSString(string: name), stem = ns.deletingPathExtension
        return ["txt", "png"].contains(ns.pathExtension) && UUID(uuidString: stem)?.uuidString == stem
    }

    // MARK: - Encrypted blob I/O

    /// Writes `data` to `name` inside the store dir, marking the file for complete
    /// at-rest protection. Small payloads are AES-GCM encrypted; larger ones are
    /// written as-is (`encrypt: false`) to skip the in-memory ciphertext copy that
    /// sealing a big blob would require — the read path (`decryptOrPlaintext`)
    /// handles either form transparently, so both still restore. Returns false on
    /// failure.
    nonisolated private func writeBlob(_ data: Data, to name: String, encrypt: Bool) -> Bool {
        // #1285: no key, no file (sealed or not): held in memory until persist has the key.
        guard let key = self.key() else {
            held.withLock { $0[name] = data }
            return true
        }
        do {
            let payload = encrypt ? try ClipboardCrypto.encrypt(data, key: key) : data
            let url = dir.appending(path: name)
            try payload.write(to: url, options: .atomic)
            protect(url)
            return true
        } catch {
            return false
        }
    }

    /// Reads and decrypts blob `name`, or nil if missing/unreadable. Bytes
    /// written by a pre-encryption build are returned as-is (legacy migration).
    @_spi(ProsperApp) public nonisolated func readBlob(_ name: String) -> Data? {
        onBlobRead?(name)
        if let data = held.withLock({ $0[name] }) { return data }
        guard let raw = try? Data(contentsOf: dir.appending(path: name)), let key = self.key() else { return nil }
        return ClipboardCrypto.decryptOrPlaintext(raw, key: key)
    }

    /// Best-effort OS-level file protection (encrypted at rest while locked),
    /// matching the typing-history store.
    nonisolated private func protect(_ url: URL) {
        #if canImport(Darwin)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
    }

    /// Re-applies the (possibly lowered) retention cap after the user changes it
    /// in Settings, evicting now-excess entries immediately.
    public func applyMaxItemsChange() {
        // #2363 f1: rows the lowered cap dropped are a removal; no drop (a sync reload calls this too) waits as before.
        persist(now: evictIfNeeded())
    }

    nonisolated private static func textPreview(_ s: String, limit: Int = 140) -> String {
        let collapsed = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count <= limit { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    // MARK: - Content classification (Raycast parity)

    #if canImport(Darwin)
    /// #617: Sendable (an immutable NSRegularExpression); classify runs off main for phone items.
    nonisolated private static let linkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue)
    #endif

    /// Classifies a string into a textual sub-kind. Order: color → link / email
    /// (a single detector match spanning the whole trimmed string) → plain text.
    public nonisolated static func classify(_ raw: String) -> ClipboardKind {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // #617: a link, an email or a color is short; a phone's 100 MB text skips the
        // detector, which runs on main.
        guard !s.isEmpty, s.utf8.count <= 64 << 10 else { return .text }
        if isColor(s) { return .color }
        #if canImport(Darwin)
        if let detector = linkDetector {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            let matches = detector.matches(in: s, options: [], range: range)
            if matches.count == 1, matches[0].range == range, let url = matches[0].url {
                return url.scheme == "mailto" ? .email : .link
            }
        }
        #else
        if let kind = plainLinkKind(s) { return kind }
        #endif
        return .text
    }

    /// #2562: the link / email answer where Foundation has no NSDataDetector (it is unimplemented off Apple
    /// platforms): the whole trimmed string, no whitespace, is an email address (or a mailto: URL), a URL with a
    /// scheme and a host, or a bare dotted host name with an optional path. Nil otherwise. Compiled everywhere,
    /// used only off Darwin; the Mac keeps the detector.
    /// #2564: a bare host is a link only with a `www.` prefix, a path after it, or a last label (letters only) that
    /// is not a common file extension: "file.txt", "readme.md" and "Package.swift" are text, "example.co.uk" a link.
    nonisolated static func plainLinkKind(_ s: String) -> ClipboardKind? {
        guard !s.isEmpty, !s.contains(where: \.isWhitespace) else { return nil }
        if s.lowercased().hasPrefix("mailto:") { return s.count > 7 ? .email : nil }
        if s.wholeMatch(of: #/[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}/#) != nil { return .email }
        if s.wholeMatch(of: #/[A-Za-z][A-Za-z0-9+.\-]*:\/\/[^\/?#]+.*/#) != nil { return .link }
        if let m = s.wholeMatch(of: #/([Ww]{3}\.)?(?:[A-Za-z0-9\-]+\.)+([A-Za-z]{2,})([\/?#].*)?/#) {
            let www = m.1 != nil, path = m.3 != nil
            if www || path || !fileExtensions.contains(m.2.lowercased()) { return .link }
        }
        return nil
    }

    /// #2564: last labels that name a file, not a host, in a bare dotted word with no `www.` and no path.
    /// shortcut: a short list of common extensions, not the IANA TLD list, so a bare "example.sh" or "example.py"
    /// (real ccTLDs) reads as text; upgrade to a TLD list when the Windows app shows link previews or users report it.
    nonisolated private static let fileExtensions: Set<String> = [
        "txt", "md", "swift", "json", "yml", "yaml", "toml", "png", "jpg", "jpeg", "gif", "pdf", "zip", "log",
        "csv", "sh", "py", "js", "ts", "html", "css", "xml", "exe", "dll",
    ]

    /// Recognizes CSS-style colors: `#rgb` / `#rgba` / `#rrggbb` / `#rrggbbaa`
    /// hex, and `rgb()/rgba()/hsl()/hsla()` functional forms.
    nonisolated static func isColor(_ s: String) -> Bool {
        let lower = s.lowercased()
        if lower.hasPrefix("#") {
            let hex = lower.dropFirst()
            let n = hex.count
            guard n == 3 || n == 4 || n == 6 || n == 8 else { return false }
            return hex.allSatisfy(\.isHexDigit)
        }
        for fn in ["rgb(", "rgba(", "hsl(", "hsla("] where lower.hasPrefix(fn) {
            return lower.hasSuffix(")")
        }
        return false
    }
}

#if canImport(Combine)
/// #2562: the Mac's SwiftUI panel observes the store (`@ObservedObject`, `$receiving`), as before the move.
extension ClipboardStore: ObservableObject {}
#endif

/// #617: one phone upload still arriving (ClipboardStore.receiving).
@_spi(ProsperApp) public struct ClipboardReceiving: Equatable, Sendable {
    public let id: UUID
    public let kind: ClipboardKind
    public let createdAt: Date
    public let name: String?
    public let size: Int
    public var bytes: Int

    public init(id: UUID, kind: ClipboardKind, createdAt: Date, name: String?, size: Int, bytes: Int) {
        self.id = id
        self.kind = kind
        self.createdAt = createdAt
        self.name = name
        self.size = size
        self.bytes = bytes
    }
}

/// #2562: the store's small locked state (the Mac build used `OSAllocatedUnfairLock`, which `os` has and Windows
/// does not): one `NSLock` around the value, the same `withLock` shape.
final class ClipboardLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    init(initialState: State) { state = initialState }

    func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}

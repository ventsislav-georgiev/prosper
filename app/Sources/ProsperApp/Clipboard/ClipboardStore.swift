import AppKit
import CryptoKit
import ProsperCore
import os

/// Persistent store for clipboard history. Index records live in `index.json`;
/// payload blobs (full text, image PNG) live as sibling files so huge clips
/// stay off the heap. `file` entries reference the source path (not copied).
///
/// `@MainActor` + `ObservableObject` so the SwiftUI panel observes it directly.
@MainActor
final class ClipboardStore: ObservableObject {
    /// #2363: the live store writes its index once per burst of copies, off main.
    static let shared = ClipboardStore(persistDelay: ClipboardStore.burstDelay)

    /// #2363: how long a persist waits for more changes before index.json is written once.
    nonisolated static let burstDelay: TimeInterval = 0.5

    @Published private(set) var items: [ClipboardItem] = []

    /// Max retained *unpinned* entries; oldest evicted (and blobs deleted)
    /// beyond this. Pinned entries are never evicted and don't count toward it.
    /// User-configurable (Settings → General), defaults to 500.
    private var maxItems: Int { Preferences.clipboardHistoryMaxItems }

    /// #617: uploads from the phone still arriving, by id: the History row's progress (#632).
    /// They join `items` only once complete; a failed or cancelled one just leaves this map.
    @Published private(set) var receiving: [UUID: ClipboardReceiving] = [:]
    private var receivingCancel: [UUID: @Sendable () -> Void] = [:]

    nonisolated let dir: URL
    nonisolated private let indexURL: URL
    /// #1067 test seam: told each blob name readBlob opens, on the reading thread. @Sendable, so
    /// a closure made in MainActor code is not MainActor-isolated and may run on any queue.
    nonisolated let onBlobRead: (@Sendable (String) -> Void)?
    /// #1100 test seam: told each phone item's id once sealRemote has written its blob, on the sealing thread.
    nonisolated let onSeal: (@Sendable (UUID) -> Void)?

    /// #1285: where the sealing key comes from (tests inject one). While it throws the store
    /// writes nothing: no blob, no index, no sweep; clips are held in memory and the next
    /// persist asks again. The key is kept only once a call succeeded.
    nonisolated let keySource: ClipboardCrypto.KeySource
    nonisolated private let cachedKey = OSAllocatedUnfairLock<SymmetricKey?>(initialState: nil)
    /// #1285: blob bytes captured while the key is unavailable, by blob name; written by persist.
    nonisolated private let held = OSAllocatedUnfairLock(initialState: [String: Data]())
    /// #1285: index.json exists but was not read for want of the key; merged in before it is written.
    private var unreadIndex = false
    /// #1288: Clear All ran while unreadIndex was set; the merge then keeps only the pinned disk rows.
    private var clearedWhileUnread = false
    /// #1294: an empty file beside index.json, made by Clear All while unreadIndex (no key needed): the
    /// clear survives a quit. load() then keeps only the pinned rows; the next successful persist removes it.
    nonisolated private let clearedURL: URL
    /// #1285: a plain line for the panel while history is not being saved; nil otherwise.
    @Published private(set) var notice: String?
    static let keyNotice = "Clipboard history is not being saved: Prosper cannot read its device key. New clips are kept until Prosper quits."

    /// #617: under XCTest a fixed throwaway dir, never the operator's store: ClipboardCrypto's
    /// test key is random per process, so a stray write to `shared` would re-seal the real index.
    static var defaultDir: URL {
        if NSClassFromString("XCTestCase") != nil {
            return URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "prosper-xctest-clipboard", directoryHint: .isDirectory)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appending(path: "Prosper", directoryHint: .isDirectory)
            .appending(path: "clipboard", directoryHint: .isDirectory)
    }

    /// #2363: 0 writes index.json inline on every persist (the parent's behaviour, kept for direct
    /// `ClipboardStore(dir:)` callers); above 0 the first persist of a burst schedules one write that
    /// many seconds later, encoded, sealed and written on `writeQueue`.
    private let persistDelay: TimeInterval
    private var pendingIndexWrite: DispatchWorkItem?
    nonisolated private let writeQueue = DispatchQueue(label: "prosper.clipboard.index", qos: .utility)
    /// #2363 counter seam: index.json writes made, on any thread.
    nonisolated private let indexWriteCount = OSAllocatedUnfairLock(initialState: 0)
    nonisolated var indexWrites: Int { indexWriteCount.withLock { $0 } }

    /// `dir` is a seam: tests pass a tempDir(), never the real store. #2363: `terminateCenter` is where
    /// a debounced store hears the app quit (tests pass a private center and post on it).
    init(dir base: URL = ClipboardStore.defaultDir, onBlobRead: (@Sendable (String) -> Void)? = nil,
         onSeal: (@Sendable (UUID) -> Void)? = nil, keySource: @escaping ClipboardCrypto.KeySource = ClipboardCrypto.deviceKey,
         persistDelay: TimeInterval = 0, terminateCenter: NotificationCenter = .default) {
        dir = base
        self.persistDelay = persistDelay
        self.keySource = keySource
        indexURL = base.appending(path: "index.json")
        clearedURL = base.appending(path: "index.cleared")
        self.onBlobRead = onBlobRead
        self.onSeal = onSeal
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if load() { sweep() }
        // #2363: a quit with an index write still pending writes it before the app exits. The app's
        // willTerminate observers all run before AppDelegate's atexit { _exit(0) } (AppDelegate.swift).
        // The token is never removed: the observer holds the store weakly.
        if persistDelay > 0 {
            _ = terminateCenter.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        }
    }

    // MARK: - Public API

    /// Adds a text entry, persisting the full text to a blob file. The text is
    /// content-classified (link / email / color / plain) for icon + filtering.
    func addText(_ string: String, encrypt: Bool = true) {
        insertCaptured(sealCapture(.text(string, encrypt: encrypt), date: Date()))
    }

    /// Adds an image entry, persisting PNG bytes to a blob file.
    func addImage(_ image: NSImage, pngData: Data, encrypt: Bool = true) {
        let size = image.size
        insertCaptured(sealCapture(.image(png: pngData, width: Int(size.width), height: Int(size.height), encrypt: encrypt), date: Date()))
    }

    /// Records an oversize image as a metadata-only entry: no blob is decoded or
    /// stored (it would spike memory), so the row shows its dimensions and a
    /// placeholder, and paste-back is unavailable. Keeps the UI fast on huge clips.
    func addOversizeImage(width: Int, height: Int) {
        insertCaptured(sealCapture(.oversizeImage(width: width, height: height), date: Date()))
    }

    /// Records oversize text as a metadata-only entry (preview snippet only, no
    /// blob). Avoids persisting/encrypting multi-megabyte payloads.
    func addOversizeText(byteCount: Int, preview: String) {
        insertCaptured(sealCapture(.oversizeText(byteCount: byteCount, preview: preview), date: Date()))
    }

    /// Adds a file reference (the file itself is not copied into the store).
    func addFile(_ url: URL) {
        insertCaptured(sealCapture(.file(url), date: Date()))
    }

    /// #2363: one local copy as the monitor read it on main. `width`/`height` of an image are its
    /// point size (the row's preview), as `addImage` always showed.
    enum CapturePayload: Sendable {
        case text(String, encrypt: Bool)
        case image(png: Data, width: Int, height: Int, encrypt: Bool)
        case oversizeImage(width: Int, height: Int)
        case oversizeText(byteCount: Int, preview: String)
        case file(URL)
    }

    /// #2363: the costly half of an add, safe off main: preview, classify, sha256 and the sealed blob
    /// (a fresh name, so a duplicate never touches a kept row's blob). Nil when the blob write fails.
    nonisolated func sealCapture(_ payload: CapturePayload, date: Date) -> ClipboardItem? {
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
    func insertCaptured(_ item: ClipboardItem?) {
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

    /// Writes the entry back onto the general pasteboard.
    func copyToPasteboard(_ item: ClipboardItem) {
        let pb = Pasteboard.general
        pb.clearContents()
        switch item.kind {
        case .text, .link, .email, .color:
            if let blob = item.blobFile,
               let data = readBlob(blob),
               let text = String(data: data, encoding: .utf8) {
                pb.setString(text, forType: .string)
            }
        case .image:
            if let blob = item.blobFile,
               let data = readBlob(blob),
               let image = NSImage(data: data) {
                pb.writeObjects([image])
            }
        case .file:
            if let path = item.sourcePath {
                pb.writeObjects([URL(fileURLWithPath: path) as NSURL])
            }
        }
    }

    /// Full text of a textual entry (for the preview pane), or nil.
    func text(for item: ClipboardItem) -> String? {
        guard item.kind.isTextual, let blob = item.blobFile,
              let data = readBlob(blob) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Decrypted image bytes for a stored image entry (for the preview pane and
    /// thumbnails), or nil. Blobs are encrypted at rest, so callers can't read
    /// the file URL directly — they decode this in-memory `Data` instead.
    func imageData(for item: ClipboardItem) -> Data? {
        guard item.kind == .image, let blob = item.blobFile else { return nil }
        return readBlob(blob)
    }

    func delete(_ item: ClipboardItem) {
        if let blob = item.blobFile { removeBlobFile(blob) }
        items.removeAll { $0.id == item.id }
        persist(now: true)   // #2363 f1: a removal is on disk before this returns
    }

    /// Toggles the pinned flag and re-sorts (pinned first, newest within group).
    func togglePin(_ item: ClipboardItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].pinned.toggle()
        sort()
        persist()
    }

    /// Renames an entry (user title). Empty string clears the title.
    func rename(_ item: ClipboardItem, to title: String) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        items[idx].title = trimmed.isEmpty ? nil : trimmed
        persist()
    }

    func clearAll() {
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

    func item(_ id: UUID) -> ClipboardItem? { items.first { $0.id == id } }

    /// Content dedupe: an entry with this sha256 and of this kind (#1100: every textual kind is one,
    /// so a text and a file of the same bytes are two entries) is kept as the one entry, moved to
    /// `date` when that is newer. The kept entry when there was one (the caller skips its item).
    @discardableResult
    func dedupe(sha256: String, kind: ClipboardKind, date: Date) -> ClipboardItem? {
        guard let i = items.firstIndex(where: { $0.sha256 == sha256 && ($0.kind.isTextual ? kind.isTextual : $0.kind == kind) })
        else { return nil }
        guard date > items[i].createdAt else { return items[i] }
        items[i].createdAt = date
        let kept = items[i]
        sort()
        persist()
        return kept
    }

    enum RemotePayload {
        case text(String)
        /// Any ImageIO-decodable bytes, stored as received.
        case image(Data, width: Int, height: Int)
        /// A received file under the received-files folder, referenced like a copied Mac file.
        case file(URL)

        /// The kind dedupe compares (sealRemote classifies a text further; all textual kinds match).
        nonisolated var kind: ClipboardKind {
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
    func addRemote(id: UUID, date: Date, source: String, sha256: String, _ payload: RemotePayload) -> Bool {
        guard let item = sealRemote(id: id, date: date, source: source, sha256: sha256, payload) else { return false }
        insertRemote(item)
        return true
    }

    /// #617 fix round 1: addRemote's half that runs off main: classify, the preview and the
    /// sealed blob, under a fresh blob name so a losing duplicate never touches a kept item's
    /// blob. Nil when the write fails. Then insertRemote on main, or removeBlob if it loses.
    nonisolated func sealRemote(id: UUID, date: Date, source: String, sha256: String, _ payload: RemotePayload) -> ClipboardItem? {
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

    func insertRemote(_ item: ClipboardItem) {
        insert(item)
        unseal(item)
    }

    /// A sealed item's blob, off main, once its insert lost.
    nonisolated func removeBlob(_ item: ClipboardItem) {
        if let blob = item.blobFile { removeBlobFile(blob) }
        unseal(item)
    }

    /// #1067: blob names sealRemote wrote and no insertRemote or removeBlob has settled yet,
    /// process-wide. A name is a fresh UUID, so it is unique across stores. The sweep skips them.
    nonisolated private static let sealing = OSAllocatedUnfairLock(initialState: Set<String>())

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
    func beginReceiving(_ r: ClipboardReceiving, cancel: @escaping @Sendable () -> Void) {
        receiving[r.id] = r
        receivingCancel[r.id] = cancel
    }

    /// Bytes so far; ignored once the upload has ended.
    func receivingProgress(_ id: UUID, bytes: Int) {
        guard receiving[id] != nil else { return }
        receiving[id]?.bytes = bytes
    }

    func endReceiving(_ id: UUID) {
        receiving[id] = nil
        receivingCancel[id] = nil
    }

    /// Cancels an upload still arriving (#632's Esc): its connection closes, the partial
    /// payload is discarded and the row leaves `receiving`.
    func cancel(_ id: UUID) {
        let c = receivingCancel[id]
        endReceiving(id)
        c?()
    }

    nonisolated static func sha256(_ data: Data) -> String {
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
        let perfOp = Perf.begin("clip.persist")   // #2359: measurement only
        defer { Perf.end("clip.persist", perfOp) }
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
    func flush() {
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
        let fd = open(clearedURL.path, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return NSLog("prosper: clipboard clear marker not written (errno \(errno))") }
        let hex = (try? Data(contentsOf: indexURL)).map(Self.sha256Hex) ?? ""
        let wrote = hex.withCString { write(fd, $0, strlen($0)) } == hex.utf8.count
        if close(fd) != 0 || !wrote { NSLog("prosper: clipboard clear marker not written (errno \(errno))") }
    }

    private static func sha256Hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    /// #1296: only lstat says regular file (never followed): a folder, link or FIFO of that name is ignored
    /// and never removed; a name that exists but is not a regular file is logged once, at load.
    nonisolated private func markerIsRegular() -> Bool {
        var st = stat()
        return lstat(clearedURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    nonisolated private func removeMarker() { if markerIsRegular() { unlink(clearedURL.path) } }

    /// #1296: a regular marker that is empty, or whose hash is the index.json on disk now. A mismatch means
    /// the index was rewritten after the clear (a crash before the unlink): ignored, removed at the next persist.
    private func markerApplies() -> Bool {
        var st = stat()
        guard lstat(clearedURL.path, &st) == 0 else { return false }
        guard markerIsRegular() else { NSLog("prosper: clipboard clear marker is not a regular file: ignored"); return false }
        guard st.st_size <= 128, let body = try? Data(contentsOf: clearedURL) else { return false }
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
        let keep = Set(items.compactMap(\.blobFile) + items.compactMap(\.sourcePath).map { ($0 as NSString).lastPathComponent })
            .union(Self.sealing.withLock { $0 })
        var removed = 0
        for name in names where Self.isBlobName(name) && !keep.contains(name) {
            let path = dir.appending(path: name).path
            var st = stat()
            // Old enough only: `sealing` is per process, so another Prosper on this folder may be mid-seal.
            // The file's mtime is never an arithmetic operand (any value a volume returns compares safely);
            // a clock set back puts the cutoff before the file's mtime: the file stays.
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_mtimespec.tv_sec <= time(nil) - Self.sweepMinAge, unlink(path) == 0 else { continue }
            removed += 1
        }
        if removed > 0 { NSLog("prosper: clipboard sweep removed \(removed) unreferenced file(s)") }
    }

    /// Seconds an unreferenced blob must sit unmodified before the launch sweep removes it.
    nonisolated static let sweepMinAge = 600

    /// The names this store gives its blobs, and only those: "<UUID().uuidString>.txt" or ".png".
    nonisolated static func isBlobName(_ name: String) -> Bool {
        let ns = name as NSString, stem = ns.deletingPathExtension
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
    nonisolated func readBlob(_ name: String) -> Data? {
        onBlobRead?(name)
        if let data = held.withLock({ $0[name] }) { return data }
        guard let raw = try? Data(contentsOf: dir.appending(path: name)), let key = self.key() else { return nil }
        return ClipboardCrypto.decryptOrPlaintext(raw, key: key)
    }

    /// Best-effort OS-level file protection (encrypted at rest while locked),
    /// matching the typing-history store.
    nonisolated private func protect(_ url: URL) {
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
    }

    /// Re-applies the (possibly lowered) retention cap after the user changes it
    /// in Settings, evicting now-excess entries immediately.
    func applyMaxItemsChange() {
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

    /// #617: Sendable (an immutable NSRegularExpression); classify runs off main for phone items.
    nonisolated private static let linkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Classifies a string into a textual sub-kind. Order: color → link / email
    /// (a single detector match spanning the whole trimmed string) → plain text.
    nonisolated static func classify(_ raw: String) -> ClipboardKind {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // #617: a link, an email or a color is short; a phone's 100 MB text skips the
        // detector, which runs on main.
        guard !s.isEmpty, s.utf8.count <= 64 << 10 else { return .text }
        if isColor(s) { return .color }
        if let detector = linkDetector {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            let matches = detector.matches(in: s, options: [], range: range)
            if matches.count == 1, matches[0].range == range, let url = matches[0].url {
                return url.scheme == "mailto" ? .email : .link
            }
        }
        return .text
    }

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

/// #617: one phone upload still arriving (ClipboardStore.receiving).
struct ClipboardReceiving: Equatable, Sendable {
    let id: UUID
    let kind: ClipboardKind
    let createdAt: Date
    let name: String?
    let size: Int
    var bytes: Int
}

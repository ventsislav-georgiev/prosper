import Foundation
import ProsperEngineKernel

/// #2624: the extensions' audit trail (docs/extension-api-v2.md section 6): an append-only JSONL file in Application
/// Support/Prosper. The live file holds at most `maxLines` lines; the append that would pass that moves it to
/// `<name>.1` (replacing the older one) and starts a new file, so at most two generations exist. One line per event:
/// `{ts, ext, grant, op, session?, outcome, detail?, dropped?}`. Message text is never written: `.text` stores only
/// its length. Thread-safe (one lock around every file touch). Rows pass their own directory.
///
/// #2660 (QA q1675 n1, n2): "refused" lines are coalesced, so an extension calling in a loop without its grant cannot
/// rotate the grant changes and action lines out of the two generations: per (ext, grant, op, reason) at most one
/// refused line is written per `refusedWindow`; the ones dropped in between are counted, and the key's next written
/// refused line carries that count as `dropped`. A user's own answer (op "grant", the first-use strip's Don't Allow) is
/// never coalesced, nor is any line whose outcome is not "refused". #2661 (QA q1677 r2): the count is kept in memory
/// only, so a dropped count still pending when the extension stops or Prosper quits is never written.
package final class ExtensionAuditLog: @unchecked Sendable {
    package static let shared = ExtensionAuditLog()

    package static let fileName = "extension-audit.jsonl"
    package static let rotatedName = "extension-audit.jsonl.1"
    package static let defaultMaxLines = 10_000
    /// The cut applied to every outside text field (an id, a session name, a reason).
    package static let fieldMax = 200
    /// #2660: one refused line per key per this many seconds.
    package static let refusedWindow: TimeInterval = 60
    /// #2660: the most keys the coalescing map holds; past it the oldest window is forgotten (its count unwritten).
    package static let refusedKeysMax = 256
    /// #2660: the refused lines of this op are a person's answers, never coalesced.
    package static let uncoalescedOp = "grant"

    /// What `detail` carries.
    package enum Detail: Sendable, Equatable {
        /// A short host-made reason, cut to `fieldMax`.
        case reason(String)
        /// Message text (an answer, typed input): only its length is written, as "length N".
        case text(String)

        package var written: String {
            switch self {
            case .reason(let r): return ExtensionAuditLog.cut(r)
            case .text(let t): return "length \(t.count)"
            }
        }
    }

    /// One line of the file.
    package struct Entry: Codable, Sendable, Equatable {
        package var ts: String
        package var ext: String
        package var grant: String
        package var op: String
        package var session: String?
        package var outcome: String
        package var detail: String?
        /// #2660: on a refused line, how many refused lines of the same key were dropped since the last one written;
        /// absent when none were (and on every other line).
        package var dropped: Int? = nil
    }

    /// #2660: what refused lines coalesce on.
    private struct RefusedKey: Hashable {
        package let ext: String, grant: String, op: String, reason: String
    }

    /// #2660: one key's window: when its last refused line was written, and how many were dropped since.
    private struct RefusedWindow {
        package var start: Date
        package var dropped: Int
    }

    package let directory: URL
    /// Lines the live file holds before it rotates (`defaultMaxLines`; rows pass a small one). At least 1.
    package let maxLines: Int
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// Lines in the live file; nil until the first append counts them.
    private var lineCount: Int?   // guarded by `lock`
    /// #2660: the refused keys seen lately; at most `refusedKeysMax`.
    private var refused: [RefusedKey: RefusedWindow] = [:]   // guarded by `lock`

    /// #2660: the keys the coalescing map holds now (rows check it stays bounded).
    package var refusedKeyCount: Int { lock.withLock { refused.count } }

    package init(directory: URL = ExtensionAuditLog.defaultDirectory, maxLines: Int = ExtensionAuditLog.defaultMaxLines,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.maxLines = max(1, maxLines)
        self.now = now
    }

    /// Application Support/Prosper (ControlServer.defaultPath's folder).
    /// #2687: the kernel's `EngineHost.standardStorageRoot`, the same expression this held.
    package static var defaultDirectory: URL { EngineHost.standardStorageRoot }

    package var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    package var rotatedURL: URL { directory.appendingPathComponent(Self.rotatedName) }

    package static func cut(_ s: String) -> String { OutsideText.shown(s, max: fieldMax) }

    /// Appends one line. False when the file could not be written (the event itself is not refused for it). #2660: a
    /// refused line inside its key's window is counted, not written, and returns true.
    @discardableResult
    package func append(ext: String, grant: String, op: String, session: String? = nil, outcome: String,
                detail: Detail? = nil) -> Bool {
        let t = now()
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var entry = Entry(ts: f.string(from: t), ext: Self.cut(ext), grant: Self.cut(grant), op: Self.cut(op),
                          session: session.map(Self.cut), outcome: Self.cut(outcome), detail: detail?.written)
        let key: RefusedKey? = outcome == "refused" && entry.op != Self.uncoalescedOp
            ? RefusedKey(ext: entry.ext, grant: entry.grant, op: entry.op, reason: entry.detail ?? "") : nil
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return lock.withLock {
            if let key {
                switch coalesce(key, at: t) {
                case .drop: return true
                case .write(let n): entry.dropped = n
                }
            }
            guard var line = try? enc.encode(entry) else { return false }
            line.append(0x0A)
            let ok = write(line)
            // A line that could not be written opens no window: its key keeps its count for the next one.
            if ok, let key { refused[key] = RefusedWindow(start: t, dropped: 0) }
            return ok
        }
    }

    /// The last `limit` lines (oldest first), of `ext` only when given, read from the rotated file then the live one.
    /// A line that does not decode is skipped. `limit` below 1 reads nothing.
    package func read(ext: String? = nil, limit: Int) -> [Entry] {
        guard limit > 0 else { return [] }
        let all: [Entry] = lock.withLock {
            [rotatedURL, fileURL].flatMap { url -> [Entry] in
                guard let data = try? Data(contentsOf: url) else { return [] }
                return data.split(separator: 0x0A).compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0)) }
            }
        }
        let wanted = ext.map { e in all.filter { $0.ext == Self.cut(e) } } ?? all
        return Array(wanted.suffix(limit))
    }

    // MARK: private (under `lock`)

    private enum Coalesce { case drop, write(dropped: Int?) }

    /// #2660: `key`'s refused line at `t`: inside its window it is dropped and counted; otherwise it is written, with
    /// the count dropped since the key's last line (nil when none). First the map is pruned: a key whose window has
    /// passed with nothing dropped is forgotten (its next line is written anyway, with no count, so nothing is lost);
    /// one still holding a count stays until its next line, and a new key past `refusedKeysMax` evicts the oldest.
    /// A clock that went back (t before the window's start) opens a new window.
    private func coalesce(_ key: RefusedKey, at t: Date) -> Coalesce {
        func open(_ w: RefusedWindow) -> Bool { t >= w.start && t.timeIntervalSince(w.start) < Self.refusedWindow }
        refused = refused.filter { open($0.value) || $0.value.dropped > 0 }
        if var w = refused[key] {
            guard !open(w) else {
                if w.dropped < Int.max { w.dropped += 1 }
                refused[key] = w
                return .drop
            }
            return .write(dropped: w.dropped > 0 ? w.dropped : nil)
        }
        while refused.count >= Self.refusedKeysMax,
              let oldest = refused.min(by: { $0.value.start < $1.value.start })?.key {
            refused[oldest] = nil
        }
        return .write(dropped: nil)
    }

    private func write(_ line: Data) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            var count = lineCount ?? Self.countLines(fileURL)
            if count >= maxLines {
                // Rotate once: the live file becomes .1, replacing the older generation.
                if fm.fileExists(atPath: rotatedURL.path) { try fm.removeItem(at: rotatedURL) }
                try fm.moveItem(at: fileURL, to: rotatedURL)
                count = 0
            }
            if !fm.fileExists(atPath: fileURL.path) {
                guard fm.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    lineCount = nil
                    return false
                }
            }
            let h = try FileHandle(forWritingTo: fileURL)
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: line)
            lineCount = count + 1
            return true
        } catch {
            lineCount = nil   // recount on the next append
            return false
        }
    }

    /// Newline count of `url` (0 when it does not exist).
    private static func countLines(_ url: URL) -> Int {
        guard let data = try? Data(contentsOf: url) else { return 0 }
        return data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
    }
}

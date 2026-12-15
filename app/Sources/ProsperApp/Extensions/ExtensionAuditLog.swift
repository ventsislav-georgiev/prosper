import Foundation

/// #2624: the extensions' audit trail (docs/extension-api-v2.md section 6): an append-only JSONL file in Application
/// Support/Prosper. The live file holds at most `maxLines` lines; the append that would pass that moves it to
/// `<name>.1` (replacing the older one) and starts a new file, so at most two generations exist. One line per event:
/// `{ts, ext, grant, op, session?, outcome, detail?}`. Message text is never written: `.text` stores only its length.
/// Thread-safe (one lock around every file touch). Rows pass their own directory.
final class ExtensionAuditLog: @unchecked Sendable {
    static let shared = ExtensionAuditLog()

    static let fileName = "extension-audit.jsonl"
    static let rotatedName = "extension-audit.jsonl.1"
    static let defaultMaxLines = 10_000
    /// The cut applied to every outside text field (an id, a session name, a reason).
    static let fieldMax = 200

    /// What `detail` carries.
    enum Detail: Sendable, Equatable {
        /// A short host-made reason, cut to `fieldMax`.
        case reason(String)
        /// Message text (an answer, typed input): only its length is written, as "length N".
        case text(String)

        var written: String {
            switch self {
            case .reason(let r): return ExtensionAuditLog.cut(r)
            case .text(let t): return "length \(t.count)"
            }
        }
    }

    /// One line of the file.
    struct Entry: Codable, Sendable, Equatable {
        var ts: String
        var ext: String
        var grant: String
        var op: String
        var session: String?
        var outcome: String
        var detail: String?
    }

    let directory: URL
    /// Lines the live file holds before it rotates (`defaultMaxLines`; rows pass a small one). At least 1.
    let maxLines: Int
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// Lines in the live file; nil until the first append counts them.
    private var lineCount: Int?   // guarded by `lock`

    init(directory: URL = ExtensionAuditLog.defaultDirectory, maxLines: Int = ExtensionAuditLog.defaultMaxLines,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.maxLines = max(1, maxLines)
        self.now = now
    }

    /// Application Support/Prosper (ControlServer.defaultPath's folder).
    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Prosper", isDirectory: true)
    }

    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    var rotatedURL: URL { directory.appendingPathComponent(Self.rotatedName) }

    static func cut(_ s: String) -> String { OutsideText.shown(s, max: fieldMax) }

    /// Appends one line. False when the file could not be written (the event itself is not refused for it).
    @discardableResult
    func append(ext: String, grant: String, op: String, session: String? = nil, outcome: String,
                detail: Detail? = nil) -> Bool {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entry = Entry(ts: f.string(from: now()), ext: Self.cut(ext), grant: Self.cut(grant), op: Self.cut(op),
                          session: session.map(Self.cut), outcome: Self.cut(outcome), detail: detail?.written)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var line = try? enc.encode(entry) else { return false }
        line.append(0x0A)
        return lock.withLock { write(line) }
    }

    /// The last `limit` lines (oldest first), of `ext` only when given, read from the rotated file then the live one.
    /// A line that does not decode is skipped. `limit` below 1 reads nothing.
    func read(ext: String? = nil, limit: Int) -> [Entry] {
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

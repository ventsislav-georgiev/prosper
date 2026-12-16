import Foundation
import SQLite3

// #2684 (docs/prosper-as-library.md section 3 step 10): the Ledger component's reader, moved out of ProsperApp's
// ExtensionLedger. It reads the agent kit's ledger, a SQLite file, and nothing else: every read opens the file
// read-only (SQLITE_OPEN_READONLY: never created, never written), runs one SELECT and closes it. It answers plain rows;
// the extension feed (ProsperApp's ExtensionLedger) turns them into its JSON and cuts each string as the other feeds do.

/// The read-only ledger reader. Each call opens, reads and closes the file on the caller's thread (the feed calls it
/// off main).
package enum LedgerReader {
    /// How long a read waits on a writer's lock (the kit writes in short transactions).
    package static let busyTimeoutMS: Int32 = 500

    /// One row of the questions table, as stored: `status` in the kit's spelling (OPEN, ANSWERED, ...), a NULL text
    /// column as "" except `session`, which stays nil; `body` at most the `bodyBytes + 1` bytes the query asked for.
    package struct Question: Sendable, Equatable {
        package let id: String
        package let project: String
        package let title: String
        package let askedAt: String
        package let status: String
        package let session: String?
        package let body: [UInt8]

        package init(id: String, project: String, title: String, askedAt: String, status: String, session: String?,
                     body: [UInt8]) {
            self.id = id
            self.project = project
            self.title = title
            self.askedAt = askedAt
            self.status = status
            self.session = session
            self.body = body
        }
    }

    /// One row of the projects table: its name, and its one-per-line `paths` text split into lines, each trimmed, the
    /// empty ones left out (no cap: the caller keeps as many as it wants).
    package struct Project: Sendable, Equatable {
        package let name: String
        package let paths: [String]

        package init(name: String, paths: [String]) {
            self.name = name
            self.paths = paths
        }
    }

    /// The database at `path` opened read-only (no create, no write), with the busy timeout; nil when it does not open.
    /// The caller closes it.
    package static func openReadOnly(_ path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        sqlite3_busy_timeout(db, busyTimeoutMS)
        return db
    }

    package static let questionsQuery = """
        SELECT qid, project, title, asked_at, status, session, substr(CAST(body AS BLOB), 1, ?4) FROM questions
        WHERE (?1 IS NULL OR project = ?1) AND (?2 IS NULL OR status = ?2)
        ORDER BY (status = 'OPEN') DESC, asked_at DESC, project, qid LIMIT ?3
        """

    /// The questions of the ledger at `path`: OPEN first, then asked_at newest first, at most `limit` (a negative one
    /// reads none). `project` matches exactly; `state` matches the status case-folded (open reads OPEN). `bodyBytes`:
    /// each body is read as at most `bodyBytes + 1` bytes, one past the cap so the caller can tell a cut body. nil: the
    /// file did not open, is not SQLite, has no questions table, or a step failed.
    package static func questions(_ path: String, project: String?, state: String?, limit: Int,
                                  bodyBytes: Int) -> [Question]? {
        guard let db = openReadOnly(path) else { return nil }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, questionsQuery, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let project { sqlite3_bind_text(stmt, 1, project, -1, transient) } else { sqlite3_bind_null(stmt, 1) }
        if let state { sqlite3_bind_text(stmt, 2, state.uppercased(), -1, transient) } else { sqlite3_bind_null(stmt, 2) }
        sqlite3_bind_int(stmt, 3, Int32(clamping: max(0, limit)))
        // Clamped below Int32.max first, so the + 1 cannot overflow.
        sqlite3_bind_int(stmt, 4, Int32(clamping: min(max(0, bodyBytes), Int(Int32.max) - 1)) + 1)
        var out: [Question] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }
            out.append(question(stmt))
        }
        return out
    }

    /// One row of `questionsQuery`.
    private static func question(_ stmt: OpaquePointer) -> Question {
        // The pointer first, then its size; a blob of n bytes, n checked positive before the Int(n) count.
        let blob = sqlite3_column_blob(stmt, 6), n = sqlite3_column_bytes(stmt, 6)
        let bytes: [UInt8] = n > 0 ? blob.map { Array(UnsafeRawBufferPointer(start: $0, count: Int(n))) } ?? [] : []
        return Question(id: text(stmt, 0) ?? "", project: text(stmt, 1) ?? "", title: text(stmt, 2) ?? "",
                        askedAt: text(stmt, 3) ?? "", status: text(stmt, 4) ?? "", session: text(stmt, 5), body: bytes)
    }

    package static let projectsQuery = "SELECT name, paths FROM projects WHERE alias_of IS NULL ORDER BY name LIMIT ?1"

    /// The projects of the ledger at `path`, by name, at most `limit` (a negative one reads none); alias rows are left
    /// out. nil: the file did not open, is not SQLite, has no projects table, or a step failed.
    package static func projects(_ path: String, limit: Int) -> [Project]? {
        guard let db = openReadOnly(path) else { return nil }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, projectsQuery, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(clamping: max(0, limit)))
        var out: [Project] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }
            let lines = (text(stmt, 1) ?? "").split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            out.append(Project(name: text(stmt, 0) ?? "", paths: lines))
        }
        return out
    }

    /// Column `i` of the current row as text; nil when it is NULL.
    private static func text(_ stmt: OpaquePointer, _ i: Int32) -> String? {
        guard sqlite3_column_type(stmt, i) != SQLITE_NULL, let c = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: c)
    }

    /// #2671: `bytes` as text, at most `limit` bytes of it: past the limit the cut moves back to the start of the
    /// character it would split, so the text never ends in part of one.
    package static func utf8Prefix(_ bytes: [UInt8], limit: Int) -> String {
        guard bytes.count > limit else { return String(decoding: bytes, as: UTF8.self) }
        var end = max(0, limit)
        while end > 0, bytes[end] & 0xC0 == 0x80 { end -= 1 }   // bytes[end] is the first byte left out
        return String(decoding: bytes[..<end], as: UTF8.self)
    }
}

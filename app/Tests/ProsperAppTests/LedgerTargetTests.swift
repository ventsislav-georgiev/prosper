import Foundation
import ProsperExtensionKit
import SQLite3
import os
import XCTest
@testable import ProsperApp
import ProsperEngineKernel
import ProsperLedger

/// #2684 (docs/prosper-as-library.md section 3 step 10): ProsperLedger is the Ledger component's internal target: the
/// read-only ledger reader and the watch target and port, moved out of ProsperApp's ExtensionLedger. It depends on the
/// kernel and ProsperCore only (SQLite3 from the SDK), never imports AppKit, SwiftUI or ProsperApp. #2742: it declares
/// `public` only the host API (Ledger.swift; the root ProsperLedger product). The reader rows run over scratch SQLite files each row builds in its own tempDir(); never the real ledger.
final class LedgerTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let ledgerDir = appDir.appendingPathComponent("Sources/ProsperLedger", isDirectory: true)
    private static let prosperAppDir = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
    static let ledgerFiles = ["Ledger.swift", "LedgerReader.swift", "LedgerWatch.swift"]   // #2742: Ledger.swift

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.ledgerDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming SwiftUI is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    // MARK: The target

    /// The reader and the watch half are in ProsperLedger; ExtensionLedger.swift keeps the glue and none of the SQLite
    /// code or the moved declarations.
    func testTheReaderLivesInProsperLedgerAndIsGoneFromTheApp() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.ledgerFiles)
        let raw = try String(contentsOf: Self.prosperAppDir.appendingPathComponent("Extensions/ExtensionLedger.swift"),
                             encoding: .utf8)
        let app = Self.code(raw)
        XCTAssertTrue(app.contains("final class ExtensionLedger"), "the feed stays in the app")
        XCTAssertTrue(app.contains("final class ExtensionLedgerPaths"), "the path setting stays in the app")
        // #2729: the live FSEvents watcher is the component's now (LedgerWatch.swift), over the kernel's ExtensionFSWatch.
        let watch = Self.code(try String(contentsOf: Self.ledgerDir.appendingPathComponent("LedgerWatch.swift"), encoding: .utf8))
        XCTAssertTrue(watch.contains("package struct LiveExtensionLedgerWatcher: LedgerWatcher"), "the live watcher is the component's")
        XCTAssertTrue(watch.contains("ExtensionFSWatch.shared.watch("), "it watches through the kernel's FS watcher")
        XCTAssertFalse(raw.contains("SELECT"), "no query in the app")
        for gone in ["import SQLite3", "sqlite3_", "SQLITE_", "struct ExtensionLedgerWatchTarget",
                     "protocol ExtensionLedgerWatcher", "bytes[end]", "trimmingCharacters",
                     "struct LiveExtensionLedgerWatcher"] {
            XCTAssertFalse(app.contains(gone), gone)
        }
        XCTAssertTrue(app.contains("LedgerReader.questions("), "the feed reads through the component")
        XCTAssertTrue(app.contains("LedgerReader.projects("), "the feed reads projects through the component")
        let all = (FileManager.default.enumerator(at: Self.prosperAppDir, includingPropertiesForKeys: nil)?.allObjects
            as? [URL] ?? [])
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        XCTAssertEqual(all.map(\.lastPathComponent).filter { Self.ledgerFiles.contains($0) }, [], "no copy in ProsperApp")
    }

    /// ProsperLedger imports Foundation, SQLite3, ProsperCore and the kernel only: never AppKit, SwiftUI or ProsperApp.
    func testProsperLedgerImportsNoUIAndNoApp() throws {
        let allowed: Set<String> = ["Foundation", "SQLite3", "ProsperCore", "ProsperEngineKernel"]
        let files = try files()
        XCTAssertEqual(files.count, Self.ledgerFiles.count, "the guard read ProsperLedger")
        var imports: [String] = [], seen = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /(?m)^\s*(?:@\w+\s+)*import\s+(?:(?:class|struct|enum|func|var|protocol)\s+)?([\w.]+)/) {
                seen += 1
                let name = String(m.1)
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperLedger builds without AppKit, SwiftUI or ProsperApp")
    }

    /// Package.swift: the target depends on exactly the kernel and ProsperCore, ProsperApp and the tests depend on it,
    /// and the package still has no product.
    func testThePackageWiresProsperLedgerAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperLedger",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperLedger","#), "ProsperApp depends on ProsperLedger")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperLedger""#), "the rows import ProsperLedger")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
    }

    /// #2742: the public declarations, per file in source order: the host API of docs 2.2 (the reader, its two value
    /// types and the change stream). The reader's internals, the watch target, the watcher port and the live watcher
    /// stay `package`: a host never implements a watcher of its own (OQ-257).
    static let publicAPI = [
        "Ledger.swift": ["struct LedgerQuestion", "let id", "let project", "let title", "let askedAt", "let status",
                         "let session", "let body", "let bodyIsCut", "struct LedgerProject", "let name", "let paths",
                         "struct Ledger", "init", "func questions", "func projects", "func changes"],
    ]

    /// #2742 (was: nothing public): `public` exactly the host API, nothing `open`.
    func testProsperLedgerDeclaresOnlyTheHostAPIPublic() throws {
        var publics: [String: [String]] = [:], packaged = 0
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+)?(?:let|var|func|init|struct|enum|class|protocol)\b/).count
            for m in text.matches(of: /\b(?:public|open)\s+(?:(?:static|final|class|indirect|mutating|nonisolated(?:\(unsafe\))?|convenience|override|private\(set\)|package\(set\))\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b\s*(\w*)/) {
                publics[f.lastPathComponent, default: []].append(m.2.isEmpty ? String(m.1) : "\(m.1) \(m.2)")
            }
            XCTAssertFalse(text.contains("open "), "\(f.lastPathComponent): nothing open")
        }
        XCTAssertTrue(packaged > 15, "the guard read the declarations")
        XCTAssertEqual(publics, Self.publicAPI, "public: only the host API")
    }

    // MARK: The reader, over scratch files

    /// The agent kit's questions and projects tables (as ExtensionLedgerTests builds them).
    private static let schema = """
        CREATE TABLE questions (project TEXT NOT NULL, qid TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL DEFAULT '', ruling TEXT NOT NULL DEFAULT '', status TEXT NOT NULL CHECK(status IN ('OPEN','ANSWERED','DROPPED','NOTE')), asked_at TEXT NOT NULL, answered_at TEXT, version INTEGER NOT NULL DEFAULT 1 CHECK(version > 0), updated_by TEXT NOT NULL, session TEXT, PRIMARY KEY (project, qid));
        CREATE TABLE projects (name TEXT PRIMARY KEY, alias_of TEXT, paths TEXT NOT NULL DEFAULT '', trailer TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL);
        """

    /// A scratch ledger in this row's own temp folder, built with `sql` after the schema; its path.
    private func makeLedger(_ sql: String) -> String {
        let path = tempDir().appendingPathComponent("ledger.sqlite3").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, Self.schema + sql, nil, nil, nil), SQLITE_OK)
        return path
    }

    private func ask(_ project: String, _ qid: String, _ status: String, _ askedAt: String, session: String? = nil,
                     body: String = "") -> String {
        let s = session.map { "'\($0)'" } ?? "NULL"
        return "INSERT INTO questions (project, qid, title, body, status, asked_at, updated_by, session) VALUES "
            + "('\(project)', '\(qid)', 'title \(qid)', '\(body)', '\(status)', '\(askedAt)', 'w', \(s));"
    }

    /// Rows come back as stored (status in the kit's spelling, a NULL session nil), OPEN first, then newest asked.
    func testQuestionsAreRawRowsOpenFirstThenNewest() throws {
        let path = makeLedger(ask("api", "Q1", "ANSWERED", "2026-12-03") + ask("api", "Q2", "OPEN", "2026-12-01", session: "api-qa")
            + ask("web", "Q3", "OPEN", "2026-12-02", body: "hello"))
        let rows = try XCTUnwrap(LedgerReader.questions(path, project: nil, state: nil, limit: 10, bodyBytes: 100))
        XCTAssertEqual(rows.map(\.id), ["Q3", "Q2", "Q1"])
        XCTAssertEqual(rows.first, LedgerReader.Question(id: "Q3", project: "web", title: "title Q3", askedAt: "2026-12-02",
                                                         status: "OPEN", session: nil, body: Array("hello".utf8)))
        XCTAssertEqual(rows.map(\.session), [nil, "api-qa", nil])
        XCTAssertEqual(rows.last?.status, "ANSWERED")
    }

    /// `project` matches exactly and `state` case-folded; a limit below zero reads none, a huge one is clamped.
    func testFiltersAndLimits() throws {
        let path = makeLedger(ask("api", "Q1", "OPEN", "2026-12-01") + ask("api", "Q2", "NOTE", "2026-12-02")
            + ask("web", "Q3", "OPEN", "2026-12-03"))
        XCTAssertEqual(LedgerReader.questions(path, project: "api", state: nil, limit: 10, bodyBytes: 10)?.map(\.id), ["Q1", "Q2"])
        XCTAssertEqual(LedgerReader.questions(path, project: nil, state: "open", limit: 10, bodyBytes: 10)?.map(\.id), ["Q3", "Q1"])
        XCTAssertEqual(LedgerReader.questions(path, project: "api", state: "note", limit: 10, bodyBytes: 10)?.map(\.id), ["Q2"])
        XCTAssertEqual(LedgerReader.questions(path, project: nil, state: nil, limit: 2, bodyBytes: 10)?.count, 2)
        XCTAssertEqual(LedgerReader.questions(path, project: nil, state: nil, limit: -1, bodyBytes: 10)?.count, 0,
                       "a negative limit reads none (SQLite's LIMIT -1 would read all)")
        XCTAssertEqual(LedgerReader.questions(path, project: nil, state: nil, limit: .max, bodyBytes: 10)?.count, 3)
    }

    /// A body is read as at most bodyBytes + 1 bytes; a negative cap reads one byte, a huge one the whole body.
    func testBodyCapIsOnePastTheLimitAndClamped() throws {
        let path = makeLedger(ask("api", "Q1", "OPEN", "2026-12-01", body: "abcdef"))
        XCTAssertEqual(LedgerReader.questions(path, project: nil, state: nil, limit: 1, bodyBytes: 3)?.first?.body,
                       Array("abcd".utf8))
        XCTAssertEqual(LedgerReader.questions(path, project: nil, state: nil, limit: 1, bodyBytes: -1)?.first?.body,
                       Array("a".utf8), "a negative cap is 0, read as one byte")
        XCTAssertEqual(LedgerReader.questions(path, project: nil, state: nil, limit: 1, bodyBytes: .max)?.first?.body,
                       Array("abcdef".utf8))
        XCTAssertEqual(LedgerReader.utf8Prefix(Array("ab\u{e9}".utf8), limit: 3), "ab", "never half of a character")
        XCTAssertEqual(LedgerReader.utf8Prefix(Array("ab\u{e9}".utf8), limit: 4), "ab\u{e9}")
    }

    /// Projects: by name, alias rows left out, paths split into trimmed non-empty lines; a limit below zero reads none.
    func testProjectsSplitTheirPathsAndLeaveOutAliases() throws {
        let path = makeLedger("""
            INSERT INTO projects (name, alias_of, paths, created_at) VALUES ('web', NULL, '/Users/example/web', 'x');
            INSERT INTO projects (name, alias_of, paths, created_at) VALUES ('api', NULL, '  /Users/example/api  \n\n/Users/example/api-qa\n', 'x');
            INSERT INTO projects (name, alias_of, paths, created_at) VALUES ('old-api', 'api', '/Users/example/old', 'x');
            """)
        XCTAssertEqual(LedgerReader.projects(path, limit: 10), [
            LedgerReader.Project(name: "api", paths: ["/Users/example/api", "/Users/example/api-qa"]),
            LedgerReader.Project(name: "web", paths: ["/Users/example/web"]),
        ])
        XCTAssertEqual(LedgerReader.projects(path, limit: 1)?.map(\.name), ["api"])
        XCTAssertEqual(LedgerReader.projects(path, limit: -1)?.count, 0, "a negative limit reads none")
    }

    /// The feed's glue over the reader keeps at most maxProjectPaths paths of a project (the reader hands it all).
    func testTheFeedKeepsAtMostMaxProjectPathsPerProject() throws {
        let lines = (1...(ExtensionLedger.maxProjectPaths + 20)).map { "/Users/example/p\($0)" }.joined(separator: "\n")
        let path = makeLedger("INSERT INTO projects (name, alias_of, paths, created_at) VALUES ('api', NULL, '\(lines)', 'x');")
        XCTAssertEqual(LedgerReader.projects(path, limit: 1)?.first?.paths.count, ExtensionLedger.maxProjectPaths + 20)
        let rows = try XCTUnwrap(ExtensionLedger.readProjects(path))
        guard case .object(let o)? = rows.first, case .array(let paths)? = o["paths"] else { return XCTFail("no row") }
        XCTAssertEqual(paths.count, ExtensionLedger.maxProjectPaths)
        XCTAssertEqual(paths.first, .string("/Users/example/p1"))
    }

    /// The handle is read-only, a missing file is not created, and a file that is not a ledger reads nil; the reads
    /// leave the file's bytes as they were.
    func testTheReaderNeverWritesNorCreates() throws {
        let path = makeLedger(ask("api", "Q1", "OPEN", "2026-12-01"))
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let db = LedgerReader.openReadOnly(path)
        XCTAssertTrue(db != nil)
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_exec(db, "UPDATE questions SET title = 'x';", nil, nil, nil), SQLITE_READONLY)
        XCTAssertEqual(LedgerReader.questions(path, project: nil, state: nil, limit: 10, bodyBytes: 10)?.count, 1)
        XCTAssertEqual(LedgerReader.projects(path, limit: 10)?.count, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), before, "the reads changed nothing")

        let dir = tempDir()
        let missing = dir.appendingPathComponent("none.sqlite3").path
        XCTAssertTrue(LedgerReader.openReadOnly(missing) == nil)
        XCTAssertTrue(LedgerReader.questions(missing, project: nil, state: nil, limit: 1, bodyBytes: 1) == nil)
        XCTAssertTrue(LedgerReader.projects(missing, limit: 1) == nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing), "read-only never creates the file")
        let text = dir.appendingPathComponent("notes.txt")
        try Data("not a database".utf8).write(to: text)
        XCTAssertTrue(LedgerReader.questions(text.path, project: nil, state: nil, limit: 1, bodyBytes: 1) == nil)
    }

    // MARK: The watch target

    /// The target is the ledger's folder and its two names; a change matches with /private folded and any case, or
    /// when the window overflowed.
    func testTheWatchTargetMatchesTheLedgerAndItsWal() {
        let t = LedgerWatchTarget("/var/folders/x/ledger.sqlite3")
        XCTAssertEqual(t.folder, "/var/folders/x")
        XCTAssertEqual(t.names, ["ledger.sqlite3", "ledger.sqlite3-wal"])
        XCTAssertTrue(t.touches(["/private/var/folders/x/ledger.sqlite3-wal"], more: 0))
        XCTAssertTrue(t.touches(["/VAR/folders/X/ledger.sqlite3"], more: 0))
        XCTAssertFalse(t.touches(["/var/folders/x/other.sqlite3", "/var/folders/y/ledger.sqlite3"], more: 0))
        XCTAssertTrue(t.touches([], more: 1), "an overflowed window may hold the ledger")
        XCTAssertTrue(ExtensionLedger.watchTarget("/var/folders/x/ledger.sqlite3") == t, "the feed builds the same target")
    }

    // MARK: The live watcher, over real FSEvents

    /// Lets the main queue run what was queued on it before this call (the live watcher's operations are async on it).
    @MainActor
    private func drainMainQueue() {
        let drained = expectation(description: "the main queue ran what was queued before")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 30)
    }

    /// #2729: the live watcher, as ExtensionLedger.shared makes it (its main-queue run path), over a real FSEvents stream
    /// on a scratch ledger's folder in a tempDir(): a write to the ledger's -wal, which did not exist when the watch
    /// started, reaches onChange on the main thread, and `stop` takes the watch away. The write is repeated each second
    /// until the change arrives (an FSEvents stream can start after the first write), and the wait is an expectation
    /// with a generous timeout, never a fixed sleep (the ExtensionFSWatchTests round trip is a known flake at 5 s).
    @MainActor
    func testTheLiveWatcherSeesAWriteToAScratchLedgerOverFSEvents() throws {
        let folder = try XCTUnwrap(SecretPaths.resolve(tempDir("ledger-fsevents").path))
        let ledger = folder + "/ledger.sqlite3"
        try Data("ledger".utf8).write(to: URL(fileURLWithPath: ledger))
        let key = "com.example.ledger-fsevents", id = LiveExtensionLedgerWatcher.watchID(key)
        let fs = ExtensionFSWatch.shared, savedSchedule = fs.schedule
        fs.schedule = nil   // the live flush (DispatchQueue.main.asyncAfter), as in the app
        defer {
            fs.removeAll(extensionID: id)
            fs.schedule = savedSchedule
        }
        let changed = expectation(description: "a change of the ledger's -wal reached onChange")
        changed.assertForOverFulfill = false
        let onMain = OSAllocatedUnfairLock(initialState: true)
        let w = LiveExtensionLedgerWatcher()
        w.watch(key: key, target: LedgerWatchTarget(ledger), onChange: {
            if !Thread.isMainThread { onMain.withLock { $0 = false } }
            changed.fulfill()
        })
        drainMainQueue()
        XCTAssertTrue(fs.deliver([], extensionID: id, path: folder), "the folder is watched once the main queue ran")
        let wal = URL(fileURLWithPath: ledger + "-wal")
        try Data("w".utf8).write(to: wal)
        let poke = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in try? Data("w".utf8).write(to: wal) }
        defer { poke.invalidate() }
        wait(for: [changed], timeout: 60)
        XCTAssertTrue(onMain.withLock { $0 }, "onChange runs on the main thread")
        w.stop(key: key)
        drainMainQueue()
        XCTAssertFalse(fs.deliver([], extensionID: id, path: folder), "stop took the watch away")
    }

    /// The component's fold is the app's SecretPaths.folded, spelling for spelling.
    func testTheFoldMatchesSecretPaths() {
        for p in ["/private/var/x", "/System/Volumes/Data/Users/example/a", "/privatex/y", "/private", "/Users/example",
                  "/System/Volumes/Data"] {
            XCTAssertEqual(LedgerWatchTarget.folded(p), SecretPaths.folded(p), p)
        }
        XCTAssertEqual(LedgerWatchTarget.folded("/private/var/x"), "/var/x")
        XCTAssertEqual(LedgerWatchTarget.folded("/System/Volumes/Data/Users/example"), "/Users/example")
    }
}

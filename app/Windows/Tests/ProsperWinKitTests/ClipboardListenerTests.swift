import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

/// #2569 (W4): the clipboard listener over a fake ClipboardSource, in temp folders; the real clipboard is never touched
/// (Prosper.exe --selftest covers it on the runner). Classification and the privacy skip are ProsperCore's (C2); these
/// rows show the listener's snapshot reaches them. They run on the Mac as well as on the Windows runner, except the
/// last class, which needs DPAPI.
@MainActor
final class ClipboardListenerTests: XCTestCase {
    /// A clipboard in memory. Another app's copy is `put`; the listener's own write goes through `write`. Every write
    /// moves the sequence number, as Windows does.
    final class FakeSource: ClipboardSource {
        var sequence = 100
        var formats: [String: UInt32?] = [:]
        var clipText: String?
        var clipFiles: [String] = []
        /// OpenClipboard fails this many more times before it succeeds.
        var busyOpens = 0
        var opens = 0, closes = 0, textReads = 0, fileReads = 0
        var pauses: [Int] = []
        var written: [ClipboardContent] = []
        var listening = false

        /// Another application's copy.
        func put(text: String? = nil, files: [String] = [], formats: [String: UInt32?] = [:]) {
            clipText = text
            clipFiles = files
            self.formats = formats
            sequence += 1
        }

        func sequenceNumber() -> Int { sequence }
        func addListener() -> Bool { listening = true; return true }
        func removeListener() { listening = false }
        func open() -> Bool {
            opens += 1
            if busyOpens > 0 {
                busyOpens -= 1
                return false
            }
            return true
        }
        func close() { closes += 1 }
        func hasFormat(named name: String) -> Bool { formats.keys.contains(name) }
        func dword(named name: String) -> UInt32? { formats[name] ?? nil }
        func files() -> [String] { fileReads += 1; return clipFiles }
        func text() -> String? { textReads += 1; return clipText }
        func write(_ content: ClipboardContent) -> Bool {
            written.append(content)
            switch content {
            case .text(let string): put(text: string)
            case .files(let paths): put(files: paths)
            }
            return true
        }
        func pause(milliseconds: Int) { pauses.append(milliseconds) }
    }

    private func makeListener(_ source: FakeSource, _ label: String = #function) throws -> ClipboardListener {
        let store = ClipboardStore(dir: try tempFolder(label), keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                   maxItems: { 500 })
        let listener = ClipboardListener(source: source, store: store)
        XCTAssertTrue(listener.start())
        return listener
    }

    private static func filePath(_ name: String) -> String {
        #if os(Windows)
        return "C:\\Users\\example\\" + name
        #else
        return "/Users/example/" + name
        #endif
    }

    /// Text, a link, an email, a color and files each come out as the store's row of that kind (the classification is
    /// ProsperCore's), newest first, and each update closes the clipboard it opened.
    func testTextLinkEmailColorAndFilesClassifyThroughCore() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        let cases: [(String, ClipboardKind)] = [
            ("hello from the example clipboard", .text),
            ("https://example.com/docs", .link),
            ("someone@example.com", .email),
            ("#ff8800", .color),
        ]
        for (text, kind) in cases {
            source.put(text: text)
            let decision = listener.clipboardDidUpdate()
            XCTAssertTrue(decision?.kind == .text && decision?.record != nil, "\(text) was not recorded as a text change")
            XCTAssertEqual(listener.store.items.first?.kind, kind, text)
            XCTAssertTrue(listener.store.items.first.map { listener.store.text(for: $0) } == text, text)
        }
        XCTAssertEqual(listener.store.items.count, cases.count)

        source.put(text: "text beside the files is ignored", files: [Self.filePath("report.txt"), Self.filePath("notes.md")])
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(decision?.kind == .file, "files did not decide .file")
        XCTAssertEqual(listener.store.items.count, cases.count + 2)
        let fileRows = listener.store.items.filter { $0.kind == .file }
        XCTAssertEqual(Set(fileRows.compactMap(\.fileName)), ["report.txt", "notes.md"])
        XCTAssertEqual(source.opens, source.closes, "an open clipboard was left open")
    }

    /// Each Windows privacy format alone keeps the clip out: no decision kind, no row, and the clip's text and files
    /// are never read. The C2 marker they map onto is one of C2's concealed markers.
    func testEachPrivacyFormatSkips() throws {
        XCTAssertTrue(ClipboardCapture.concealedMarkers.contains(ClipboardListener.concealedMarker))
        let formats: [[String: UInt32?]] = [
            [ClipboardListener.excludeFormat: nil],
            [ClipboardListener.viewerIgnoreFormat: nil],
            [ClipboardListener.canIncludeInHistoryFormat: 0],
            // Present but not readable as a DWORD (fewer than 4 bytes): fail closed.
            [ClipboardListener.canIncludeInHistoryFormat: nil],
        ]
        for format in formats {
            let source = FakeSource()
            let listener = try makeListener(source, "privacy\(format.keys.first ?? "")")
            source.put(text: "fake-password-123", formats: format)
            let decision = listener.clipboardDidUpdate()
            XCTAssertTrue(decision != nil, "\(format) read nothing")
            XCTAssertTrue(decision?.kind == nil && decision?.record == nil, "\(format) did not skip")
            XCTAssertEqual(listener.store.items.count, 0, "\(format) was recorded")
            XCTAssertEqual(source.textReads + source.fileReads, 0, "\(format): the concealed clip was read")
        }
    }

    /// CanIncludeInClipboardHistory holding a non-zero DWORD allows history: the clip is recorded.
    func testCanIncludeInHistoryNonZeroDoesNotSkip() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        source.put(text: "allowed clip", formats: [ClipboardListener.canIncludeInHistoryFormat: 1])
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(decision?.kind == .text && decision?.record != nil, "a non-zero CanIncludeInClipboardHistory skipped")
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// Prosper's own copy-back (an older row) is read but records no row, by its sequence number; the next copy by
    /// another app is recorded again.
    func testOwnCopyBackSequenceNumberIsSkipped() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        source.put(text: "first clip")
        listener.clipboardDidUpdate()
        source.put(text: "second clip")
        listener.clipboardDidUpdate()
        XCTAssertEqual(listener.store.items.count, 2)
        guard let older = listener.store.items.last else { return XCTFail("no rows") }

        XCTAssertTrue(listener.copy(older))
        XCTAssertEqual(source.written, [.text("first clip")])
        let own = listener.clipboardDidUpdate()
        XCTAssertTrue(own != nil, "the copy-back's update read nothing")
        XCTAssertTrue(own?.record == nil, "Prosper's own copy-back was recorded")
        XCTAssertEqual(listener.store.items.count, 2)

        source.put(text: "third clip")
        listener.clipboardDidUpdate()
        XCTAssertEqual(listener.store.items.count, 3, "a later copy by another app was skipped")
    }

    /// A file row copies back as its path (CF_HDROP).
    func testFileRowCopiesBackAsItsPath() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        let path = Self.filePath("report.txt")
        source.put(files: [path])
        listener.clipboardDidUpdate()
        guard let row = listener.store.items.first, row.kind == .file else { return XCTFail("no file row") }
        XCTAssertTrue(listener.copy(row))
        XCTAssertEqual(source.written.count, 1)
        if case .files(let paths)? = source.written.last {
            XCTAssertEqual(paths.count, 1)
            XCTAssertEqual(paths.last.map { URL(fileURLWithPath: $0).lastPathComponent }, "report.txt")
        } else {
            XCTFail("the copy-back was not CF_HDROP")
        }
    }

    /// OpenClipboard held by another process three times, then free: the read is retried with a growing backoff and
    /// the clip is recorded.
    func testBusyClipboardIsRetriedThenRead() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        source.put(text: "clip behind a busy clipboard")
        source.busyOpens = 3
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(decision?.record != nil, "the clip was not recorded after the retries")
        XCTAssertEqual(source.opens, 4)
        XCTAssertEqual(source.pauses, [10, 20, 30])
        XCTAssertEqual(source.closes, 1)
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// Busy through every retry: nothing is read, nothing is closed, and the change stays unseen, so the next update
    /// with the same number reads it.
    func testClipboardBusyThroughEveryRetryLeavesTheChangeUnseen() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        var reports: [String] = []
        listener.report = { reports.append($0) }
        source.put(text: "clip behind a held clipboard")
        source.busyOpens = 1_000
        XCTAssertTrue(listener.clipboardDidUpdate() == nil)
        XCTAssertEqual(source.opens, ClipboardListener.openRetries + 1)
        XCTAssertEqual(source.closes, 0)
        XCTAssertEqual(reports.count, 1)
        source.busyOpens = 0
        XCTAssertTrue(listener.clipboardDidUpdate()?.record != nil, "the unseen change was not read on the next update")
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// An update with an unchanged sequence number does not open the clipboard; the clip already there at start is not
    /// captured (the Mac's start does the same); start registers the listener and stop removes it.
    func testUnchangedSequenceNumberAndTheClipAtStartAreNotRead() throws {
        let source = FakeSource()
        source.put(text: "on the clipboard before Prosper started")
        let listener = try makeListener(source)
        XCTAssertTrue(source.listening)
        XCTAssertTrue(listener.clipboardDidUpdate() == nil)
        source.put(text: "a new clip")
        XCTAssertTrue(listener.clipboardDidUpdate() != nil)
        XCTAssertTrue(listener.clipboardDidUpdate() == nil)
        XCTAssertEqual(source.opens, 1)
        XCTAssertEqual(listener.store.items.count, 1)
        listener.stop()
        XCTAssertFalse(source.listening)
    }

    /// The DROPFILES builder round-trips paths (spaces, non-ASCII, an empty list), with a 20-byte header whose pFiles
    /// is 20 and whose fWide is TRUE; a malformed or ANSI header decodes to nil.
    func testDropFilesRoundTrip() {
        let paths = [Self.filePath("report.txt"), Self.filePath("Q3 plan (draft).md"), Self.filePath("Résumé ü 日本.pdf")]
        let bytes = DropFiles.encode(paths)
        XCTAssertEqual(Array(bytes.prefix(4)), [20, 0, 0, 0])
        XCTAssertEqual(Array(bytes.dropFirst(16).prefix(4)), [1, 0, 0, 0])
        XCTAssertEqual(Array(bytes.suffix(4)), [0, 0, 0, 0], "the list does not end in two NULs")
        XCTAssertEqual(DropFiles.decode(bytes), paths)
        XCTAssertEqual(DropFiles.decode(DropFiles.encode([])), [])

        var ansi = bytes
        ansi[16] = 0
        XCTAssertTrue(DropFiles.decode(ansi) == nil, "an ANSI DROPFILES decoded")
        var outside = bytes
        outside[0] = 0xFF
        outside[1] = 0xFF
        XCTAssertTrue(DropFiles.decode(outside) == nil, "pFiles past the end decoded")
        XCTAssertTrue(DropFiles.decode(Array(bytes.prefix(12))) == nil, "a short header decoded")
    }
}

#if os(Windows)
/// #2569: the production store, in a temp data folder, sealed with the DPAPI device key (real Win32): a captured row
/// is in the sealed index after a flush and reads back in a second store over the same folder.
@MainActor
final class ClipboardListenerStoreTests: XCTestCase {
    func testMakeStoreSealsWithTheDeviceKeyAndReloads() throws {
        let folder = try DataFolder(parent: tempFolder()).create()
        let source = ClipboardListenerTests.FakeSource()
        let listener = ClipboardListener(source: source, store: ClipboardListener.makeStore(in: folder))
        listener.start()
        source.put(text: "https://example.com/sealed")
        listener.clipboardDidUpdate()
        listener.store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.deviceKeyFile.path), "no device.key")
        let index = folder.clipboardDir.appendingPathComponent("index.json")
        let sealed = try Data(contentsOf: index)
        XCTAssertFalse(String(decoding: sealed, as: UTF8.self).contains("example.com"), "index.json is not sealed")

        let reloaded = ClipboardListener.makeStore(in: folder)
        XCTAssertEqual(reloaded.items.count, 1)
        XCTAssertEqual(reloaded.items.first?.kind, .link)
        XCTAssertTrue(reloaded.items.first.map { reloaded.text(for: $0) } == "https://example.com/sealed")
    }
}
#endif

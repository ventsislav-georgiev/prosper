import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

/// #2606: one update, then the wait for the worker (5 s): every recorded row is sealed there and joins the store on the
/// main queue afterwards.
@MainActor
@discardableResult
func settledUpdate(_ listener: ClipboardListener, file: StaticString = #filePath, line: UInt = #line)
    -> CaptureDecision? {
    let decision = listener.clipboardDidUpdate()
    XCTAssertTrue(listener.waitForImageWork(timeout: 5), "the worker did not finish", file: file, line: line)
    return decision
}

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
        /// #2594: the owner's exe path (GetClipboardOwner and its process); nil is no owner or an unopened process.
        var ownerExe: String?
        var ownerReads = 0
        /// #2594: CF_UNICODETEXT's GlobalSize when set; else the clip text's UTF-16 size with its NUL.
        var textBytesOverride: Int?
        /// #2594: the `maxUnits` of every decode (each call is one decode).
        var decodeRequests: [Int] = []
        /// #2594: the own-write formats set, in order.
        var dataSets: [(name: String, bytes: [UInt8])] = []
        /// #2594: runs inside every text decode (round 2: not cleared, so a test can move the number on each read;
        /// `textReads` is already counted) and, once, after CloseClipboard.
        var duringTextRead: (() -> Void)?
        var afterClose: (() -> Void)?
        /// #2594: the calls in order ("seq", "open", "close", "write", "set:<name>").
        var calls: [String] = []

        /// #2572: the image formats on the clip, their GlobalSize when set (else their byte count), and every image
        /// call: "has:<format>", "size:<format>", "bytes:<format>:<maxBytes>".
        var images: [ClipboardImageFormat: [UInt8]] = [:]
        var imageSizeOverride: Int?
        var imageCalls: [String] = []

        /// Another application's copy.
        func put(text: String? = nil, files: [String] = [], formats: [String: UInt32?] = [:],
                 images: [ClipboardImageFormat: [UInt8]] = [:]) {
            clipText = text
            clipFiles = files
            self.formats = formats
            self.images = images
            sequence += 1
        }

        func hasImage(_ format: ClipboardImageFormat) -> Bool {
            imageCalls.append("has:" + format.rawValue)
            return images[format] != nil
        }
        func imageByteCount(_ format: ClipboardImageFormat) -> Int? {
            imageCalls.append("size:" + format.rawValue)
            return images[format].map { imageSizeOverride ?? $0.count }
        }
        func imageBytes(_ format: ClipboardImageFormat, maxBytes: Int) -> [UInt8]? {
            imageCalls.append("bytes:\(format.rawValue):\(maxBytes)")
            return images[format].map { Array($0.prefix(maxBytes)) }
        }

        func sequenceNumber() -> Int { calls.append("seq"); return sequence }
        func addListener() -> Bool { listening = true; return true }
        func removeListener() { listening = false }
        func open() -> Bool {
            opens += 1
            calls.append("open")
            if busyOpens > 0 {
                busyOpens -= 1
                return false
            }
            return true
        }
        func close() {
            closes += 1
            calls.append("close")
            if let afterClose {
                self.afterClose = nil
                afterClose()
            }
        }
        func hasFormat(named name: String) -> Bool { formats.keys.contains(name) }
        func dword(named name: String) -> UInt32? { formats[name] ?? nil }
        func ownerExeName() -> String? { ownerReads += 1; return ownerExe }
        func files() -> [String] { fileReads += 1; return clipFiles }
        func textByteCount() -> Int? {
            if let textBytesOverride { return textBytesOverride }
            return clipText.map { ($0.utf16.count + 1) * 2 }
        }
        func text(maxUnits: Int) -> String? {
            textReads += 1
            decodeRequests.append(maxUnits)
            duringTextRead?()
            return clipText.map { String(decoding: Array($0.utf16.prefix(maxUnits)), as: UTF16.self) }
        }
        func write(_ content: ClipboardContent) -> Bool {
            calls.append("write")
            written.append(content)
            switch content {
            case .text(let string): put(text: string)
            case .files(let paths): put(files: paths)
            case .image(let png, let dib): put(images: [.png: [UInt8](png), .dib: dib])
            }
            return true
        }
        /// Adds the format to the clip without moving the sequence number (the fake's write already moved it).
        func setData(named name: String, bytes: [UInt8]) -> Bool {
            calls.append("set:" + name)
            dataSets.append((name, bytes))
            formats[name] = bytes.count >= 4
                ? UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
                : nil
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
            let decision = settledUpdate(listener)
            XCTAssertTrue(decision?.kind == .text && decision?.record != nil, "\(text) was not recorded as a text change")
            XCTAssertEqual(listener.store.items.first?.kind, kind, text)
            XCTAssertTrue(listener.store.items.first.map { listener.store.text(for: $0) } == text, text)
        }
        XCTAssertEqual(listener.store.items.count, cases.count)

        source.put(text: "text beside the files is ignored", files: [Self.filePath("report.txt"), Self.filePath("notes.md")])
        let decision = settledUpdate(listener)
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
            // #2594 (q1556 W4 c): CanUploadToCloudClipboard follows the same rule.
            [ClipboardListener.canUploadToCloudFormat: 0],
            [ClipboardListener.canUploadToCloudFormat: nil],
        ]
        for format in formats {
            let source = FakeSource()
            let listener = try makeListener(source, "privacy\(format.keys.first ?? "")")
            source.put(text: "fake-password-123", formats: format)
            let decision = settledUpdate(listener)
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
        let decision = settledUpdate(listener)
        XCTAssertTrue(decision?.kind == .text && decision?.record != nil, "a non-zero CanIncludeInClipboardHistory skipped")
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// #2594 (q1556 W4 c): CanUploadToCloudClipboard holding a non-zero DWORD allows history, alone and beside a
    /// non-zero CanIncludeInClipboardHistory.
    func testCanUploadToCloudNonZeroDoesNotSkip() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        source.put(text: "cloud allowed clip", formats: [ClipboardListener.canUploadToCloudFormat: 1])
        XCTAssertTrue(settledUpdate(listener)?.record != nil, "a non-zero CanUploadToCloudClipboard skipped")
        source.put(text: "both allowed clip", formats: [ClipboardListener.canUploadToCloudFormat: 7,
                                                         ClipboardListener.canIncludeInHistoryFormat: 1])
        XCTAssertTrue(settledUpdate(listener)?.record != nil, "two non-zero Can* formats skipped")
        XCTAssertEqual(listener.store.items.count, 2)
    }

    /// #2594 (q1556 W4 d): a clip whose owner exe is on the ignore list (any case, any folder) is concealed and its
    /// text never read; an unknown owner exe, no owner, and an owner whose process did not open (nil) are read.
    func testIgnoredOwnerExeSkipsAndAnUnknownOwnerDoesNot() throws {
        XCTAssertTrue(ClipboardListener.ignoredOwnerExes.isSuperset(of: ["1password.exe", "bitwarden.exe", "keepass.exe",
                                                                       "keepassxc.exe"]))
        for exe in ["C:\\Program Files\\Bitwarden\\Bitwarden.exe", "C:\\Users\\example\\AppData\\Local\\1Password\\app\\8\\1Password.exe",
                    "KeePassXC.exe"] {
            let source = FakeSource()
            let listener = try makeListener(source, "ignored\(exe)")
            source.ownerExe = exe
            source.put(text: "fake-password-456")
            let decision = settledUpdate(listener)
            XCTAssertTrue(decision != nil && decision?.kind == nil && decision?.record == nil, "\(exe) did not skip")
            XCTAssertEqual(listener.store.items.count, 0, "\(exe) was recorded")
            XCTAssertEqual(source.textReads + source.fileReads, 0, "\(exe): the ignored owner's clip was read")
        }
        for exe in ["C:\\Windows\\System32\\notepad.exe", nil] as [String?] {
            let source = FakeSource()
            let listener = try makeListener(source, "owner\(exe ?? "none")")
            source.ownerExe = exe
            source.put(text: "ordinary clip")
            XCTAssertTrue(settledUpdate(listener)?.record != nil, "\(exe ?? "no owner") skipped")
            XCTAssertEqual(listener.store.items.count, 1)
            XCTAssertEqual(source.ownerReads, 1)
        }
    }

    /// #2594 round 2 (QA q1588 n1): a delayed render. The owner's SetClipboardData inside the first text read moves the
    /// sequence number with the clip unchanged: the listener reads again at once in the same open section and records
    /// the clip once (two text reads, one open, no report), and the next update does not read it again.
    func testSequenceMovingDuringTheFirstReadReadsAgainAndRecords() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        var reports: [String] = []
        listener.report = { reports.append($0) }
        source.put(text: "delayed-render clip")
        source.duringTextRead = { if source.textReads == 1 { source.sequence += 1 } }
        let decision = settledUpdate(listener)
        XCTAssertTrue(decision?.kind == .text && decision?.record != nil, "the delayed-render clip was not recorded")
        XCTAssertEqual(source.textReads, 2, "the moved read was not read again exactly once")
        XCTAssertEqual(listener.rereads, 1)
        XCTAssertEqual(listener.store.items.count, 1)
        XCTAssertTrue(listener.store.items.first.map { listener.store.text(for: $0) } == "delayed-render clip")
        XCTAssertEqual(source.opens, 1, "the re-read opened the clipboard again")
        XCTAssertEqual(source.closes, 1)
        XCTAssertEqual(reports, [])
        XCTAssertTrue(settledUpdate(listener) == nil, "the delayed-render clip was read on a later update")
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// #2594 (q1556 W4 b, round 2): the number moves during both reads: the read is dropped (nothing recorded, reported
    /// once, the clipboard closed, no third read), and the next update reads the clip once.
    func testSequenceMovingDuringBothReadsDropsTheRead() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        var reports: [String] = []
        listener.report = { reports.append($0) }
        source.put(text: "unsettled clip")
        source.duringTextRead = { source.sequence += 1 }
        XCTAssertTrue(settledUpdate(listener) == nil, "a read the number moved under twice was not dropped")
        XCTAssertEqual(listener.store.items.count, 0, "the unsettled read was recorded")
        XCTAssertEqual(source.textReads, 2)
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(source.opens, 1)
        XCTAssertEqual(source.closes, 1)

        source.duringTextRead = nil
        let next = settledUpdate(listener)
        XCTAssertTrue(next?.record != nil, "the clip was not read on the next update")
        XCTAssertEqual(listener.store.items.count, 1)
        XCTAssertTrue(listener.store.items.first.map { listener.store.text(for: $0) } == "unsettled clip")
        XCTAssertTrue(settledUpdate(listener) == nil, "the clip was read twice")
    }

    /// #2594 round 2: with no move the clip is read once (one text read, one decode, no re-read).
    func testUnmovedSequenceReadsOnce() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        source.put(text: "settled clip")
        XCTAssertTrue(settledUpdate(listener)?.record != nil)
        XCTAssertEqual(source.textReads, 1)
        XCTAssertEqual(source.decodeRequests.count, 1)
        XCTAssertEqual(listener.rereads, 0)
    }

    /// #2594 (q1579 n2): a CF_UNICODETEXT over `maxTextUnits` by GlobalSize is never decoded past the preview: one
    /// decode of `previewUnits`, and C2's oversize row (byteCount, no blob). The preview fills all `previewUnits`
    /// (round 2: a full preview, no NUL in it). At the cap exactly the clip is decoded in full and C2 records it as text.
    func testOversizeTextIsNeverDecodedAndRecordsTheOversizeRow() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        let units = ClipboardListener.maxTextUnits + 1
        let large = String(repeating: "fake large clip preview ", count: 20)
        source.put(text: large)
        source.textBytesOverride = units * 2
        let decision = settledUpdate(listener)
        XCTAssertEqual(source.decodeRequests, [ClipboardListener.previewUnits], "the oversize clip was decoded past its preview")
        XCTAssertTrue(decision?.kind == .text, "the oversize clip did not decide .text")
        XCTAssertTrue(decision?.record == .payloads([.oversizeText(byteCount: units, preview: String(large.prefix(140)))]),
                      "the oversize clip was not C2's oversize row")
        XCTAssertEqual(listener.store.items.count, 1)
        XCTAssertTrue(listener.store.items.first?.blobFile == nil, "the oversize row has a blob")
        XCTAssertEqual(listener.store.items.first?.byteCount, units)

        source.put(text: "clip at the cap")
        source.textBytesOverride = ClipboardListener.maxTextUnits * 2
        let atCap = settledUpdate(listener)
        XCTAssertEqual(source.decodeRequests.last, ClipboardListener.maxTextUnits)
        XCTAssertTrue(atCap?.record == .payloads([.text("clip at the cap", encrypt: true)]), "the clip at the cap was not text")
    }

    /// #2594 round 2 (QA q1588 n3): GlobalSize is the allocation, not the string. An allocation over the cap whose
    /// preview stops at a NUL before `previewUnits` (the fake's string ends there) is plain text: C2's text row with
    /// the whole string, one preview decode, no oversize row. 279 units is plain; exactly 280 is still oversize.
    func testOversizeAllocationWithAShortStringIsPlainText() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        let allocationBytes = (ClipboardListener.maxTextUnits + 1) * 2
        for short in ["short string in a big allocation", String(repeating: "s", count: ClipboardListener.previewUnits - 1)] {
            source.put(text: short)
            source.textBytesOverride = allocationBytes
            source.decodeRequests.removeAll()
            let decision = settledUpdate(listener)
            XCTAssertEqual(source.decodeRequests, [ClipboardListener.previewUnits], "\(short.count) units: not one preview decode")
            XCTAssertTrue(decision?.record == .payloads([.text(short, encrypt: true)]),
                          "\(short.count) units ending at a NUL were not plain text")
        }
        XCTAssertEqual(listener.store.items.count, 2)

        let full = String(repeating: "f", count: ClipboardListener.previewUnits)
        source.put(text: full)
        source.textBytesOverride = allocationBytes
        let oversize = settledUpdate(listener)
        XCTAssertTrue(oversize?.record == .payloads([.oversizeText(byteCount: allocationBytes / 2,
                                                                   preview: String(full.prefix(140)))]),
                      "a preview of exactly previewUnits was not the oversize row")
    }

    /// #2594 (q1556 own writes): a copy-back writes the content, then the three own-write formats in the same open
    /// section: the exclude format empty, both Can* formats DWORD 0; its own update is then concealed.
    func testCopyBackSetsTheThreeOwnWriteFormats() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        source.calls.removeAll()
        XCTAssertTrue(listener.copy(.text("copied back")))
        XCTAssertEqual(source.dataSets.map(\.name), [ClipboardListener.excludeFormat,
                                                     ClipboardListener.canIncludeInHistoryFormat,
                                                     ClipboardListener.canUploadToCloudFormat])
        XCTAssertEqual(source.dataSets.map(\.bytes), [[], [0, 0, 0, 0], [0, 0, 0, 0]])
        let open = source.calls.firstIndex(of: "open") ?? .max, write = source.calls.firstIndex(of: "write") ?? .max
        let lastSet = source.calls.lastIndex { $0.hasPrefix("set:") } ?? .max
        let close = source.calls.lastIndex(of: "close") ?? -1
        XCTAssertTrue(open < write && write < lastSet && lastSet < close, "not one open section: \(source.calls)")
        XCTAssertEqual(source.calls.filter { $0 == "open" }.count, 1)
        let own = settledUpdate(listener)
        XCTAssertTrue(own != nil && own?.kind == nil && own?.record == nil, "Prosper's own write was not concealed")
        XCTAssertEqual(source.textReads, 0)
    }

    /// #2594 (q1579 n3): copy-back reads its sequence number after the last SetClipboardData and before
    /// CloseClipboard. Another writer right after the close is then recorded (were the number read after the close,
    /// that writer's number would be the skipped one).
    func testCopyReadsTheSequenceNumberBeforeClose() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        source.calls.removeAll()
        source.afterClose = { source.put(text: "another writer right after the copy-back") }
        XCTAssertTrue(listener.copy(.text("copied back")))
        let lastSet = source.calls.lastIndex { $0.hasPrefix("set:") } ?? .max
        let close = source.calls.lastIndex(of: "close") ?? -1
        let sequenceRead = source.calls.indices.last { source.calls[$0] == "seq" && $0 < close }
        XCTAssertTrue(sequenceRead.map { $0 > lastSet } == true, "no sequence read between the sets and close: \(source.calls)")
        XCTAssertTrue(source.calls.last == "close", "the sequence number was read after close: \(source.calls)")

        let other = settledUpdate(listener)
        XCTAssertTrue(other?.record != nil, "the writer after the close was skipped as Prosper's own")
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// Prosper's own copy-back (an older row) is read but records no row (#2594: its own-write formats conceal it, and
    /// its sequence number is skipped besides); the next copy by another app is recorded again.
    func testOwnCopyBackSequenceNumberIsSkipped() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        source.put(text: "first clip")
        settledUpdate(listener)
        source.put(text: "second clip")
        settledUpdate(listener)
        XCTAssertEqual(listener.store.items.count, 2)
        guard let older = listener.store.items.last else { return XCTFail("no rows") }

        XCTAssertTrue(listener.copy(older))
        XCTAssertEqual(source.written, [.text("first clip")])
        let own = settledUpdate(listener)
        XCTAssertTrue(own != nil, "the copy-back's update read nothing")
        XCTAssertTrue(own?.record == nil, "Prosper's own copy-back was recorded")
        XCTAssertEqual(listener.store.items.count, 2)

        source.put(text: "third clip")
        settledUpdate(listener)
        XCTAssertEqual(listener.store.items.count, 3, "a later copy by another app was skipped")
    }

    /// A file row copies back as its path (CF_HDROP).
    func testFileRowCopiesBackAsItsPath() throws {
        let source = FakeSource()
        let listener = try makeListener(source)
        let path = Self.filePath("report.txt")
        source.put(files: [path])
        settledUpdate(listener)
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
        let decision = settledUpdate(listener)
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
        XCTAssertTrue(settledUpdate(listener) == nil)
        XCTAssertEqual(source.opens, ClipboardListener.openRetries + 1)
        XCTAssertEqual(source.closes, 0)
        XCTAssertEqual(reports.count, 1)
        source.busyOpens = 0
        XCTAssertTrue(settledUpdate(listener)?.record != nil, "the unseen change was not read on the next update")
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// An update with an unchanged sequence number does not open the clipboard; the clip already there at start is not
    /// captured (the Mac's start does the same); start registers the listener and stop removes it.
    func testUnchangedSequenceNumberAndTheClipAtStartAreNotRead() throws {
        let source = FakeSource()
        source.put(text: "on the clipboard before Prosper started")
        let listener = try makeListener(source)
        XCTAssertTrue(source.listening)
        XCTAssertTrue(settledUpdate(listener) == nil)
        source.put(text: "a new clip")
        XCTAssertTrue(settledUpdate(listener) != nil)
        XCTAssertTrue(settledUpdate(listener) == nil)
        XCTAssertEqual(source.opens, 1)
        XCTAssertEqual(listener.store.items.count, 1)
        listener.stop()
        XCTAssertFalse(source.listening)
    }

    /// #2606 (QA q1599 n1): a text and a file row are sealed on the worker, never inside the update on main: with the
    /// worker holding its jobs the update returns its decision, yet no row and no blob exist; once the worker ran,
    /// the rows are in the store in copy order (newest first) with the text's blob on disk.
    func testTextAndFileAreSealedOnTheWorkerNotOnMain() throws {
        let worker = HeldImageWorker()
        let source = FakeSource()
        let dir = try tempFolder()
        let store = ClipboardStore(dir: dir, keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                   maxItems: { 500 })
        let listener = ClipboardListener(source: source, store: store, worker: worker)
        XCTAssertTrue(listener.start())
        func blobs() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter(ClipboardStore.isBlobName)
        }
        source.put(text: "fake text sealed off main")
        let text = listener.clipboardDidUpdate()
        XCTAssertTrue(text?.kind == .text && text?.record != nil, "the text was not decided")
        source.put(files: [Self.filePath("report.txt")])
        let file = listener.clipboardDidUpdate()
        XCTAssertTrue(file?.kind == .file && file?.record != nil, "the file was not decided")
        XCTAssertEqual(worker.held, 2, "not one worker job per recorded row")
        XCTAssertEqual(listener.store.items.count, 0, "a row was sealed and inserted on main")
        XCTAssertEqual(blobs(), [], "a blob was written on main")
        XCTAssertEqual(listener.imageWorkInFlight, 2)

        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(listener.store.items.map(\.kind), [.file, .text])
        XCTAssertEqual(blobs().count, 1, "the text's blob was not written")
        XCTAssertTrue(listener.store.items.last.map { listener.store.text(for: $0) } == "fake text sealed off main")
    }

    /// #2606: over the real worker thread, many quick copies each come back once. (Not their order: the store sorts by
    /// the copy's date, which a coarse clock can tie.)
    func testQuickCopiesKeepCopyOrderOverTheWorkerThread() throws {
        let worker = ClipboardImageThread(name: "Prosper clipboard images (test)")
        addTeardownBlock { worker.stop() }
        let source = FakeSource()
        let store = ClipboardStore(dir: try tempFolder(), keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                   maxItems: { 500 })
        let listener = ClipboardListener(source: source, store: store, worker: worker)
        XCTAssertTrue(listener.start())
        let texts = (0..<20).map { "fake quick copy \($0)" }
        for text in texts {
            source.put(text: text)
            XCTAssertTrue(listener.clipboardDidUpdate()?.record != nil, text)
        }
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        let stored = listener.store.items.compactMap { listener.store.text(for: $0) }
        XCTAssertEqual(stored.count, texts.count)
        XCTAssertEqual(Set(stored), Set(texts))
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

/// #2594 (q1579 n1): MainQueuePump.drain's re-entry guard. A drain started inside a drain returns at once without
/// running its body; the guard is free again after the outer one.
final class ReentryGuardTests: XCTestCase {
    func testReentrantRunReturnsAtOnce() {
        let guarding = ReentryGuard()
        var outer = 0, inner = 0
        var innerRan: Bool?
        var runningInside = false
        let outerRan = guarding.run {
            outer += 1
            runningInside = guarding.isRunning
            innerRan = guarding.run { inner += 1 }
        }
        XCTAssertTrue(outerRan)
        XCTAssertTrue(runningInside)
        XCTAssertEqual(outer, 1)
        XCTAssertEqual(inner, 0, "the re-entrant drain ran its body")
        XCTAssertTrue(innerRan == false, "the re-entrant drain did not report that it returned at once")
        XCTAssertFalse(guarding.isRunning)
        XCTAssertTrue(guarding.run { inner += 1 }, "the guard stayed shut after the outer drain")
        XCTAssertEqual(inner, 1)
    }
}

/// #2607 (QA q1601 n1): an image row's copy-back asks whether its caller still wants it on the main queue right before
/// the write (the history list closed while the DIB converted: nothing is written). Fake source, fake codec, held
/// worker, temp store; the real clipboard is never touched.
@MainActor
final class ClipboardListenerStillWantedTests: XCTestCase {
    /// A started listener over a fake source with one image row recorded, and its reports.
    private func imageRow() throws -> (ClipboardListener, ClipboardListenerTests.FakeSource, HeldImageWorker,
                                       ClipboardItem, () -> [String]) {
        let worker = HeldImageWorker()
        let source = ClipboardListenerTests.FakeSource()
        let store = ClipboardStore(dir: try tempFolder(),
                                   keySource: { ClipboardCrypto.key(secret: "fake-test-secret") }, maxItems: { 500 })
        let listener = ClipboardListener(source: source, store: store, codec: FakeImageCodec(), worker: worker)
        XCTAssertTrue(listener.start())
        var reports: [String] = []
        listener.report = { reports.append($0) }
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        let row = try XCTUnwrap(store.items.first)
        XCTAssertEqual(row.kind, .image)
        return (listener, source, worker, row, { reports })
    }

    /// Wanted at the request, not any more when the DIB is back: asked once, after the conversion; nothing written,
    /// reported, answered false.
    func testCopyBackNoLongerWantedWritesNothing() throws {
        let (listener, source, worker, row, reports) = try imageRow()
        var wanted = true
        var asked = 0
        var answer: Bool?
        listener.copy(row, stillWanted: { asked += 1; return wanted }) { answer = $0 }
        XCTAssertEqual(asked, 0, "asked before the DIB came back")
        wanted = false
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(answer, false)
        XCTAssertTrue(source.written.isEmpty, "an image the list was closed on was written")
        XCTAssertTrue(reports().contains { $0.contains("no longer wanted") }, "\(reports())")
    }

    /// The list's request form (`ClipboardListCopy`, the shell's `{ clipboard.copy($0, completion: $1) }`) carries
    /// its check through: not wanted writes nothing; wanted writes the image and answers true.
    func testRequestFormPassesItsCheckOn() throws {
        let (listener, source, worker, row, _) = try imageRow()
        var answer: Bool?
        listener.copy(row, completion: ClipboardCopyRequest(stillWanted: { false }) { answer = $0 })
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(answer, false)
        XCTAssertTrue(source.written.isEmpty, "the request's check was not asked")

        answer = nil
        listener.copy(row, completion: ClipboardCopyRequest(stillWanted: { true }) { answer = $0 })
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(answer, true)
        XCTAssertEqual(source.written.count, 1)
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
        settledUpdate(listener)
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

import XCTest
@testable import ProsperCore

/// The clipboard index record (#2560: moved from ClipboardClassificationTests with ClipboardItem): the
/// backward-compatible decode of old `index.json` records, the display title and the textual kinds.
final class ClipboardItemTests: XCTestCase {

    /// Old `index.json` records predate `pinned`/`title`; decoding must default
    /// them rather than dropping the whole history.
    func testBackwardCompatibleDecode() throws {
        let json = """
        {"id":"\(UUID().uuidString)","kind":"text","createdAt":0,
         "preview":"hi","byteCount":2,"blobFile":"x.txt"}
        """.data(using: .utf8)!
        let item = try JSONDecoder().decode(ClipboardItem.self, from: json)
        XCTAssertEqual(item.kind, .text)
        XCTAssertFalse(item.pinned)
        XCTAssertNil(item.title)
        XCTAssertEqual(item.displayTitle, "hi")
    }

    func testDisplayTitlePrefersUserTitle() {
        var item = ClipboardItem(id: UUID(), kind: .text, createdAt: Date(), preview: "raw",
                                 byteCount: 3, blobFile: nil, sourcePath: nil, fileName: nil)
        XCTAssertEqual(item.displayTitle, "raw")
        item.title = "My title"
        XCTAssertEqual(item.displayTitle, "My title")
    }

    /// New text sub-kinds must round-trip and report as textual.
    func testTextualKinds() {
        XCTAssertTrue(ClipboardKind.link.isTextual)
        XCTAssertTrue(ClipboardKind.email.isTextual)
        XCTAssertTrue(ClipboardKind.color.isTextual)
        XCTAssertTrue(ClipboardKind.text.isTextual)
        XCTAssertFalse(ClipboardKind.image.isTextual)
        XCTAssertFalse(ClipboardKind.file.isTextual)
    }

    /// #2560: a full record (every #617 field set) encodes and decodes to the same fields, on every platform.
    func testFullRecordRoundTrips() throws {
        let item = ClipboardItem(id: UUID(), kind: .image, createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                                 preview: "Image 4×3", byteCount: 42, blobFile: "b.png", sourcePath: "/Users/example/a.png",
                                 fileName: "a.png", pinned: true, title: "t", source: "iPhone", sha256: "00ff")
        let back = try JSONDecoder().decode(ClipboardItem.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(back, item)
        XCTAssertEqual([back.kind.rawValue, back.preview, back.blobFile, back.sourcePath, back.fileName, back.title,
                        back.source, back.sha256, back.wireSource],
                       ["image", "Image 4×3", "b.png", "/Users/example/a.png", "a.png", "t", "iPhone", "00ff", "iPhone"])
        XCTAssertEqual(back.createdAt, item.createdAt)
        XCTAssertEqual(back.byteCount, 42)
        XCTAssertTrue(back.pinned)
        XCTAssertEqual(ClipboardItem(id: UUID(), kind: .text, createdAt: Date(), preview: "p", byteCount: 1,
                                     blobFile: nil, sourcePath: nil, fileName: nil).wireSource, "Mac")
    }
}

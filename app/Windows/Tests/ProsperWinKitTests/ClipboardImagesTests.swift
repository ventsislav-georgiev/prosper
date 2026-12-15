import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

#if os(Windows)
import WinSDK
#endif

/// #2572: converts by reading the header's size; `fails` makes both directions fail. Records every call, and
/// (#2604) whether it ran on the main thread and whether a DIB came with its file-header room. File scope, not nested
/// in the @MainActor test class: it runs on the image worker.
final class FakeImageCodec: ClipboardImageCodec, @unchecked Sendable {
    struct PNGCall {
        var format: ClipboardImageFormat
        /// The image's own bytes, the room before them not counted.
        var count: Int
        /// The bytes began with `ClipboardImages.leadingBytes(for:)` zero bytes.
        var hadRoom: Bool
        var onMain: Bool
    }

    static let dib: [UInt8] = ClipboardImagesTests.dib(width: 2, height: 2)
    private let lock = NSLock()
    private var failing = false
    private var pngLog: [PNGCall] = []
    private var dibLog: [(png: Data, onMain: Bool)] = []

    var fails: Bool {
        get { lock.lock(); defer { lock.unlock() }; return failing }
        set { lock.lock(); failing = newValue; lock.unlock() }
    }
    var pngCalls: [PNGCall] { lock.lock(); defer { lock.unlock() }; return pngLog }
    var dibCalls: [Data] { lock.lock(); defer { lock.unlock() }; return dibLog.map(\.png) }
    var dibCallsOnMain: [Bool] { lock.lock(); defer { lock.unlock() }; return dibLog.map(\.onMain) }

    func png(from bytes: inout [UInt8], format: ClipboardImageFormat) -> ClipboardPNG? {
        let room = ClipboardImages.leadingBytes(for: format)
        let image = Array(bytes.dropFirst(room))
        let call = PNGCall(format: format, count: image.count,
                           hadRoom: bytes.count >= room && bytes.prefix(room).allSatisfy { $0 == 0 },
                           onMain: Thread.isMainThread)
        lock.lock()
        pngLog.append(call)
        let fails = failing
        lock.unlock()
        guard !fails, let size = ClipboardImages.dimensions(of: image, format: format) else { return nil }
        return ClipboardPNG(png: Data(ClipboardImagesTests.png(width: size.width, height: size.height) + [0x01]),
                            width: size.width, height: size.height)
    }

    func dib(fromPNG png: Data) -> [UInt8]? {
        lock.lock()
        dibLog.append((png, Thread.isMainThread))
        let fails = failing
        lock.unlock()
        return fails ? nil : Self.dib
    }
}

/// #2604: a worker that holds its jobs until `release` runs them, in order, on a thread of its own.
final class HeldImageWorker: ClipboardImageWorker, @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [@Sendable () -> Void] = []

    func run(_ job: @escaping @Sendable () -> Void) {
        lock.lock()
        jobs.append(job)
        lock.unlock()
    }

    var held: Int { lock.lock(); defer { lock.unlock() }; return jobs.count }

    /// Runs the held jobs and returns once they ran (their results then wait on the main queue); false when they did
    /// not finish within 10 s.
    func release() -> Bool {
        lock.lock()
        let ready = jobs
        jobs = []
        lock.unlock()
        let done = DispatchSemaphore(value: 0)
        Thread {
            for job in ready { job() }
            done.signal()
        }.start()
        return done.wait(timeout: .now() + 10) == .success
    }
}

/// #2606 n4: the threads a store's blob reads ran on (true: the main thread), from its onBlobRead seam.
final class BlobReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var onMain: [Bool] = []
    func add(_ main: Bool) { lock.lock(); onMain.append(main); lock.unlock() }
    var entries: [Bool] { lock.lock(); defer { lock.unlock() }; return onMain }
}

/// #2572 (W8): clipboard images. The listener rows drive ClipboardListener over ClipboardListenerTests' fake source
/// and a fake codec, in temp folders (the real clipboard and WIC are never touched; `Prosper.exe --selftest` "images"
/// covers them on the runner). They run on the Mac and on the Windows runner. #2604: conversions run on a worker, so
/// the rows wait for them (`update`, `copyBack`) before they look at the store.
@MainActor
final class ClipboardImageCaptureTests: XCTestCase {
    typealias FakeSource = ClipboardListenerTests.FakeSource
    typealias FakeCodec = FakeImageCodec

    /// The listener's reports, collected.
    final class Reports {
        var lines: [String] = []
    }

    /// A started listener over `source` and `codec`, its store in a temp folder, its reports collected.
    private func listen(_ source: FakeSource, _ codec: FakeCodec, _ label: String = #function,
                        worker: any ClipboardImageWorker = ClipboardImages.imageWorker) throws
        -> (ClipboardListener, Reports) {
        let store = ClipboardStore(dir: try tempFolder(label), keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                   maxItems: { 500 })
        let listener = ClipboardListener(source: source, store: store, codec: codec, worker: worker)
        XCTAssertTrue(listener.start())
        let reports = Reports()
        listener.report = { reports.lines.append($0) }
        return (listener, reports)
    }

    /// One update, then the wait for its conversion (5 s).
    @discardableResult
    private func update(_ listener: ClipboardListener, file: StaticString = #filePath, line: UInt = #line)
        -> CaptureDecision? {
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(listener.waitForImageWork(timeout: 5), "the image work did not finish", file: file, line: line)
        return decision
    }

    /// #2604: the completion copy-back, then the wait for its conversion; its answer (nil: none came).
    private func copyBack(_ listener: ClipboardListener, _ row: ClipboardItem, file: StaticString = #filePath,
                          line: UInt = #line) -> Bool? {
        var answer: Bool?
        listener.copy(row) { answer = $0 }
        XCTAssertTrue(listener.waitForImageWork(timeout: 5), "the copy-back did not finish", file: file, line: line)
        return answer
    }

    /// A "PNG" on the clipboard is decided "image, encode later" at once (the text beside it its fallback), then
    /// converted and recorded as C2's image row ("Image W×H", the PNG blob); no DIB format is asked for.
    func testPNGOnTheClipboardRecordsAnImageRow() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec)
        source.put(text: "caption beside the image", images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        let decision = update(listener)
        XCTAssertTrue(decision?.kind == .image, "the PNG was not decided as an image")
        XCTAssertTrue(decision?.record == .encodeImage(width: 4, height: 3, fallbackText: "caption beside the image"),
                      "not C2's encode-later decision: \(String(describing: decision?.record))")
        XCTAssertEqual(listener.store.items.count, 1)
        let row = try XCTUnwrap(listener.store.items.first)
        XCTAssertEqual(row.kind, .image)
        XCTAssertEqual(row.preview, "Image 4×3")
        XCTAssertEqual(listener.store.imageData(for: row), Data(ClipboardImagesTests.png(width: 4, height: 3) + [0x01]))
        XCTAssertEqual(codec.pngCalls.map(\.format), [.png])
        XCTAssertFalse(source.imageCalls.contains { $0.hasSuffix(":dibV5") || $0.hasSuffix(":dib") }, "\(source.imageCalls)")
        XCTAssertEqual(source.opens, source.closes)
    }

    /// With no "PNG", CF_DIBV5 is converted (its whole bytes, after the header read, behind the file header's room);
    /// with only CF_DIB, CF_DIB is.
    func testDIBIsConverted() throws {
        let dib = ClipboardImagesTests.dib(width: 5, height: 2)
        for formats in [[ClipboardImageFormat.dibV5, .dib], [.dib]] {
            let source = FakeSource(), codec = FakeCodec()
            let (listener, _) = try listen(source, codec, "dib\(formats.count)")
            var images: [ClipboardImageFormat: [UInt8]] = [:]
            for format in formats { images[format] = dib }
            source.put(images: images)
            let decision = update(listener)
            XCTAssertTrue(decision?.kind == .image && decision?.record != nil, "\(formats): not decided")
            XCTAssertEqual(listener.store.items.first?.preview, "Image 5×2", "\(formats)")
            XCTAssertEqual(codec.pngCalls.count, 1, "\(formats)")
            XCTAssertTrue(codec.pngCalls.first.map { $0.format == formats[0] && $0.count == dib.count && $0.hadRoom } == true,
                          "\(formats): converted \(codec.pngCalls)")
            XCTAssertEqual(source.imageCalls.filter { $0.hasPrefix("bytes:") },
                           ["bytes:\(formats[0].rawValue):\(ClipboardImages.headerBytes)",
                            "bytes:\(formats[0].rawValue):\(dib.count)"], "\(formats)")
        }
    }

    /// A format whose header does not read ("PNG" holding no PNG) is passed over for the next one.
    func testUnreadableFormatFallsToTheNext() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec)
        source.put(images: [.png: [1, 2, 3, 4], .dib: ClipboardImagesTests.dib(width: 3, height: 3)])
        update(listener)
        XCTAssertEqual(codec.pngCalls.map(\.format), [.dib])
        XCTAssertEqual(listener.store.items.first?.preview, "Image 3×3")
    }

    /// A concealed clip's image is never asked for: no image call at all, no conversion, no row.
    func testConcealedImageIsNeverRead() throws {
        for marker: [String: UInt32?] in [[ClipboardListener.excludeFormat: nil], [ClipboardListener.canUploadToCloudFormat: 0]] {
            let source = FakeSource(), codec = FakeCodec()
            let (listener, _) = try listen(source, codec, "concealed\(marker.keys.first ?? "")")
            source.put(formats: marker, images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
            let decision = update(listener)
            XCTAssertTrue(decision != nil && decision?.kind == nil && decision?.record == nil, "\(marker) did not skip")
            XCTAssertEqual(source.imageCalls, [], "\(marker): the concealed image was touched")
            XCTAssertTrue(codec.pngCalls.isEmpty)
            XCTAssertEqual(listener.imageWorkInFlight, 0)
            XCTAssertEqual(listener.store.items.count, 0)
        }
        // An ignored owner exe conceals the image the same way.
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec, "owner")
        source.ownerExe = "C:\\Program Files\\Example\\KeePassXC.exe"
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        update(listener)
        XCTAssertEqual(source.imageCalls, [])
        XCTAssertEqual(listener.store.items.count, 0)
    }

    /// An image over C2's pixel cap becomes C2's metadata-only row from its header alone; one over the GlobalSize cap
    /// is skipped and reported, and the text beside it is recorded. Neither is converted or read past its header.
    func testOverCapImageIsNotDecoded() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, reports) = try listen(source, codec)
        source.put(text: "beside a huge image", images: [.png: ClipboardImagesTests.png(width: 10_000, height: 6_000)])
        let decision = update(listener)
        XCTAssertTrue(decision?.kind == .image && decision?.record != nil, "the oversize image was not decided by C2")
        XCTAssertEqual(listener.store.items.first?.preview, "Image 10000×6000 — too large to store")
        XCTAssertEqual(listener.store.items.first?.byteCount, 0)
        XCTAssertTrue(codec.pngCalls.isEmpty, "an image over the pixel cap was converted")
        XCTAssertEqual(source.imageCalls.filter { $0.hasPrefix("bytes:") }, ["bytes:png:\(ClipboardImages.headerBytes)"])
        XCTAssertEqual(source.textReads, 0, "C2's oversize row needs no text")

        source.imageCalls = []
        source.put(text: "beside a long image", images: [.png: ClipboardImagesTests.png(width: 100, height: 100)])
        source.imageSizeOverride = ClipboardImages.maxImageBytes + 1
        let skipped = update(listener)
        XCTAssertTrue(skipped?.kind == .text, "the clip over the byte cap did not fall to its text")
        XCTAssertEqual(listener.store.items.count, 2)
        XCTAssertTrue(listener.store.items.first.map { listener.store.text(for: $0) } == "beside a long image")
        XCTAssertTrue(codec.pngCalls.isEmpty, "an image over the byte cap was converted")
        XCTAssertEqual(source.imageCalls.filter { $0.hasPrefix("bytes:") }, ["bytes:png:\(ClipboardImages.headerBytes)"])
        XCTAssertTrue(reports.lines.contains { $0.contains("cap; not read") }, "\(reports.lines)")
    }

    /// #2604 (q1595 n1): over the real worker thread, the update records nothing before it returns (the row comes on
    /// the main queue later), and neither the PNG encode nor the copy-back's DIB decode runs on the main thread.
    func testConversionNeverRunsOnTheMainThread() throws {
        let worker = ClipboardImageThread(name: "Prosper clipboard images (test)")
        addTeardownBlock { worker.stop() }
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec, worker: worker)
        source.put(images: [.dib: ClipboardImagesTests.dib(width: 4, height: 3)])
        let decision = listener.clipboardDidUpdate()
        XCTAssertTrue(decision?.kind == .image && decision?.record != nil)
        XCTAssertEqual(listener.store.items.count, 0, "the image was recorded inside the update")
        XCTAssertEqual(listener.imageWorkInFlight, 1)
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        let row = try XCTUnwrap(listener.store.items.first)
        XCTAssertEqual(row.preview, "Image 4×3")
        XCTAssertEqual(copyBack(listener, row), true)
        XCTAssertEqual(codec.pngCalls.map(\.onMain), [false], "the PNG encode ran on the main thread")
        XCTAssertEqual(codec.dibCallsOnMain, [false], "the copy-back's decode ran on the main thread")
    }

    /// #2606 (QA q1599 n1): nothing supersedes a capture still converting. An image, then text copied before the
    /// encode ended: both are recorded, the image first (copy order: the text is the newest row), and the text's seal
    /// waits behind the encode on the one worker. Two images in a row: both. A concealed change after an image
    /// records nothing and leaves the image to finish.
    func testImageThenTextBeforeTheEncodeEndsRecordsBothInCopyOrder() throws {
        let worker = HeldImageWorker()
        let source = FakeSource(), codec = FakeCodec()
        let (listener, reports) = try listen(source, codec, worker: worker)
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        XCTAssertEqual(worker.held, 1)
        source.put(text: "copied while the image converted")
        let newer = listener.clipboardDidUpdate()
        XCTAssertTrue(newer?.kind == .text && newer?.record != nil)
        XCTAssertEqual(worker.held, 2, "the text was not queued behind the image")
        XCTAssertEqual(listener.store.items.count, 0, "the text was recorded ahead of the image")
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(listener.store.items.map(\.preview), ["copied while the image converted", "Image 4×3"],
                       "the image was dropped or the rows are out of copy order")
        XCTAssertEqual(codec.pngCalls.count, 1)
        XCTAssertEqual(reports.lines, [])

        // Two images in a row: both are recorded.
        source.put(images: [.png: ClipboardImagesTests.png(width: 6, height: 1)])
        listener.clipboardDidUpdate()
        source.put(images: [.png: ClipboardImagesTests.png(width: 7, height: 1)])
        listener.clipboardDidUpdate()
        XCTAssertEqual(worker.held, 2)
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(listener.store.items.map(\.preview),
                       ["Image 7×1", "Image 6×1", "copied while the image converted", "Image 4×3"])

        // A concealed change after it records nothing: the image is recorded.
        source.put(images: [.png: ClipboardImagesTests.png(width: 5, height: 2)])
        listener.clipboardDidUpdate()
        source.put(text: "fake password", formats: [ClipboardListener.excludeFormat: nil])
        let concealed = listener.clipboardDidUpdate()
        XCTAssertTrue(concealed != nil && concealed?.record == nil, "the concealed clip was recorded")
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(listener.store.items.first?.preview, "Image 5×2", "a concealed change dropped the image")
        XCTAssertEqual(listener.store.items.count, 5)
    }

    /// #2606 n3: a copy-back whose DIB comes back after the clipboard changed (the user copied meanwhile) writes
    /// nothing over that clip: reported, answered false. With the number unmoved the same copy-back writes.
    func testCopyBackSkipsTheWriteWhenTheClipboardChangedMeanwhile() throws {
        let worker = HeldImageWorker()
        let source = FakeSource(), codec = FakeCodec()
        let (listener, reports) = try listen(source, codec, worker: worker)
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        let row = try XCTUnwrap(listener.store.items.first)

        var answer: Bool?
        listener.copy(row) { answer = $0 }
        source.put(text: "fake clip the user copied while the DIB converted")
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(answer, false, "the copy-back wrote over a newer clip")
        XCTAssertTrue(source.written.isEmpty, "the copy-back wrote over a newer clip")
        XCTAssertEqual(source.clipText, "fake clip the user copied while the DIB converted")
        XCTAssertTrue(reports.lines.contains { $0.contains("changed while the image converted") }, "\(reports.lines)")

        listener.copy(row) { answer = $0 }
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(answer, true)
        XCTAssertEqual(source.written.count, 1)
    }

    /// #2606 n4: the copy-back's blob read and decryption run in the worker's job, never on the main thread: nothing
    /// is read before the worker runs, and the read it makes is off main.
    func testCopyBackReadsTheBlobOnTheWorker() throws {
        let reads = BlobReadLog()
        let worker = HeldImageWorker()
        let source = FakeSource(), codec = FakeCodec()
        let store = ClipboardStore(dir: try tempFolder(), onBlobRead: { _ in reads.add(Thread.isMainThread) },
                                   keySource: { ClipboardCrypto.key(secret: "fake-test-secret") }, maxItems: { 500 })
        let listener = ClipboardListener(source: source, store: store, codec: codec, worker: worker)
        XCTAssertTrue(listener.start())
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        let row = try XCTUnwrap(store.items.first)
        let before = reads.entries.count

        var answer: Bool?
        listener.copy(row) { answer = $0 }
        XCTAssertEqual(reads.entries.count, before, "the blob was read on main, before the job ran")
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(answer, true)
        XCTAssertEqual(reads.entries.dropFirst(before).map { $0 }, [false], "the blob was not read once, off main")
    }

    /// Copy-back of an image row puts its PNG and the codec's CF_DIB, then every own-write format, and the update
    /// of that write records nothing and converts nothing.
    func testCopyBackSetsPNGAndDIBAndTheOwnWriteFormats() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec)
        source.put(images: [.dib: ClipboardImagesTests.dib(width: 4, height: 3)])
        update(listener)
        let row = try XCTUnwrap(listener.store.items.first)
        let png = try XCTUnwrap(listener.store.imageData(for: row))

        XCTAssertEqual(copyBack(listener, row), true)
        XCTAssertEqual(source.written.last, .image(png: png, dib: FakeCodec.dib))
        XCTAssertEqual(codec.dibCalls, [png])
        XCTAssertEqual(source.dataSets.map(\.name), ClipboardListener.ownWriteFormats.map(\.name))
        XCTAssertEqual(source.images[.png], [UInt8](png))
        XCTAssertEqual(source.images[.dib], FakeCodec.dib)

        // The own write carries the exclude format, so its update is concealed before any image call.
        source.imageCalls = []
        let own = update(listener)
        XCTAssertTrue(own != nil && own?.record == nil, "Prosper's own image copy-back was recorded")
        XCTAssertEqual(source.imageCalls, [])
        XCTAssertEqual(codec.pngCalls.count, 1, "Prosper's own copy-back was converted")
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// #2604: the completion copy-back writes nothing until its DIB came back from the worker, then writes on the
    /// main queue and answers true. A text row answers at once, with no worker job.
    func testCopyBackWritesOnlyAfterTheConversion() throws {
        let worker = HeldImageWorker()
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec, worker: worker)
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        listener.clipboardDidUpdate()
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        let row = try XCTUnwrap(listener.store.items.first)

        var answer: Bool?
        listener.copy(row) { answer = $0 }
        XCTAssertEqual(worker.held, 1)
        XCTAssertTrue(source.written.isEmpty, "the image was written before its DIB converted")
        XCTAssertTrue(answer == nil)
        XCTAssertTrue(worker.release())
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        XCTAssertEqual(answer, true)
        XCTAssertEqual(source.written.count, 1)

        source.put(text: "a text row")
        listener.clipboardDidUpdate()
        XCTAssertTrue(worker.release())  // #2606: the text row is sealed on the worker too
        XCTAssertTrue(listener.waitForImageWork(timeout: 5))
        let textRow = try XCTUnwrap(listener.store.items.first)
        var textAnswer: Bool?
        listener.copy(textRow) { textAnswer = $0 }
        XCTAssertEqual(textAnswer, true, "a text row's copy-back did not answer at once")
        XCTAssertEqual(worker.held, 0)
        XCTAssertEqual(source.written.last, .text("a text row"))
    }

    /// #2606 (scope addition): the synchronous copy-back refuses an image row (reported, false, nothing written, no
    /// conversion on the calling thread); `copy(_:completion:)` is its only path. A text row still copies at once.
    func testSynchronousCopyBackRefusesAnImageRow() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, reports) = try listen(source, codec)
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        update(listener)
        let row = try XCTUnwrap(listener.store.items.first)
        XCTAssertFalse(listener.copy(row), "the synchronous copy-back wrote an image row")
        XCTAssertTrue(source.written.isEmpty)
        XCTAssertTrue(codec.dibCalls.isEmpty, "the synchronous copy-back converted the image")
        XCTAssertTrue(reports.lines.contains { $0.contains("only through copy(_:completion:)") }, "\(reports.lines)")

        source.put(text: "a text row beside it")
        update(listener)
        let textRow = try XCTUnwrap(listener.store.items.first)
        XCTAssertTrue(listener.copy(textRow))
        XCTAssertEqual(source.written.last, .text("a text row beside it"))
    }

    /// A change history does not record (Prosper's own write whose own-write formats did not set, so only the
    /// sequence number tells) is decided "image" from the header alone: nothing converted, no row.
    func testUnrecordedChangeIsNotConverted() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, _) = try listen(source, codec)
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        update(listener)
        let row = try XCTUnwrap(listener.store.items.first)
        XCTAssertEqual(copyBack(listener, row), true)
        source.formats = [:]  // as if no own-write format had set
        source.imageCalls = []
        let own = update(listener)
        XCTAssertTrue(own?.kind == .image && own?.record == nil, "the unrecorded image was not decided as an image")
        XCTAssertEqual(codec.pngCalls.count, 1, "an unrecorded change was converted")
        XCTAssertEqual(source.imageCalls.filter { $0.hasPrefix("bytes:") }, ["bytes:png:\(ClipboardImages.headerBytes)"])
        XCTAssertEqual(listener.store.items.count, 1)
    }

    /// A row whose PNG does not convert to CF_DIB puts nothing on the clipboard and is reported; so does an image row
    /// whose blob is gone (#2606 n4: found so in the job, which reads the blob; the codec is not called) and one with
    /// no blob at all (answered at once, no worker job).
    func testCopyBackWithoutADIBWritesNothing() throws {
        let source = FakeSource(), codec = FakeCodec()
        let (listener, reports) = try listen(source, codec)
        source.put(images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        update(listener)
        let row = try XCTUnwrap(listener.store.items.first)
        codec.fails = true
        XCTAssertEqual(copyBack(listener, row), false)
        XCTAssertTrue(source.written.isEmpty)
        XCTAssertTrue(reports.lines.contains { $0.contains("converts to a DIB") }, "\(reports.lines)")

        codec.fails = false
        reports.lines = []
        let gone = ClipboardItem(id: Foundation.UUID(), kind: .image, createdAt: Date(), preview: "Image 4×3", byteCount: 10,
                                 blobFile: "gone.png", sourcePath: nil, fileName: nil, title: nil)
        XCTAssertEqual(copyBack(listener, gone), false)
        XCTAssertEqual(codec.dibCalls.count, 1, "a row with no PNG was handed to the codec")
        XCTAssertTrue(source.written.isEmpty)
        XCTAssertTrue(reports.lines.contains { $0.contains("converts to a DIB") }, "\(reports.lines)")

        let noBlob = ClipboardItem(id: Foundation.UUID(), kind: .image, createdAt: Date(), preview: "Image 4×3",
                                   byteCount: 10, blobFile: nil, sourcePath: nil, fileName: nil, title: nil)
        var answer: Bool?
        listener.copy(noBlob) { answer = $0 }
        XCTAssertEqual(answer, false)
        XCTAssertEqual(listener.imageWorkInFlight, 0)
        XCTAssertEqual(codec.dibCalls.count, 1)
    }

    /// A failed conversion records no row and is reported; the sequence number is still seen (no re-read).
    func testDecodeFailureRecordsNothing() throws {
        let source = FakeSource(), codec = FakeCodec()
        codec.fails = true
        let (listener, reports) = try listen(source, codec)
        source.put(images: [.dibV5: ClipboardImagesTests.dib(width: 4, height: 3)])
        let decision = update(listener)
        XCTAssertTrue(decision?.record == .encodeImage(width: 4, height: 3, fallbackText: nil),
                      "\(String(describing: decision?.record))")
        XCTAssertEqual(listener.store.items.count, 0)
        XCTAssertEqual(codec.pngCalls.count, 1)
        XCTAssertTrue(reports.lines.contains { $0.contains("did not convert to PNG") }, "\(reports.lines)")
        XCTAssertTrue(listener.clipboardDidUpdate() == nil, "the same clip was read again")
    }

    /// A failed conversion with text beside the image records that text, as the Mac's failed encode falls through to
    /// the text (ClipboardMonitor.read); no image row.
    func testFailedImageFallsToItsText() throws {
        let source = FakeSource(), codec = FakeCodec()
        codec.fails = true
        let (listener, _) = try listen(source, codec)
        source.put(text: "cells copied as text and picture", images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        let decision = update(listener)
        XCTAssertTrue(decision?.kind == .image && decision?.record != nil, "the image was not decided")
        XCTAssertEqual(listener.store.items.map(\.kind), [.text])
        XCTAssertTrue(listener.store.items.first.map { listener.store.text(for: $0) } == "cells copied as text and picture")
    }

    /// #2604: a failed conversion whose text beside it was over `maxTextUnits` records C2's oversize text row (the
    /// preview, the unit count, no blob), never the preview as text.
    func testFailedImageFallsToAnOversizeTextRow() throws {
        let source = FakeSource(), codec = FakeCodec()
        codec.fails = true
        let (listener, _) = try listen(source, codec)
        let large = String(repeating: "fake large clip preview ", count: 20)
        source.put(text: large, images: [.png: ClipboardImagesTests.png(width: 4, height: 3)])
        let units = ClipboardListener.maxTextUnits + 1
        source.textBytesOverride = units * 2
        update(listener)
        XCTAssertEqual(listener.store.items.count, 1)
        let row = try XCTUnwrap(listener.store.items.first)
        XCTAssertEqual(row.kind, .text)
        XCTAssertEqual(row.byteCount, units)
        XCTAssertTrue(row.blobFile == nil, "the oversize fallback has a blob")
    }
}

/// #2572: the plain parts of ClipboardImages (headers, the DIB file header, the copy-back DIB, the alpha rules) and
/// the image row's text. Mac and Windows.
final class ClipboardImagesTests: XCTestCase {
    /// A PNG's first 33 bytes: the signature and an IHDR chunk of `width` x `height` (8-bit RGBA; CRC zero).
    static func png(width: Int, height: Int) -> [UInt8] {
        var bytes = ClipboardImages.pngSignature + [0, 0, 0, 13] + Array("IHDR".utf8)
        for value in [UInt32(width), UInt32(height)] { withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) } }
        return bytes + [8, 6, 0, 0, 0, 0, 0, 0, 0]
    }

    /// A 32bpp DIB of `width` x `height`, opaque, built by the copy-back path.
    static func dib(width: Int, height: Int) -> [UInt8] {
        ClipboardImages.dib(fromBGRA: [UInt8](repeating: 0xFF, count: width * height * 4), width: width, height: height)
            ?? []
    }

    /// Little-endian DWORDs.
    static func dwords(_ values: [UInt32]) -> [UInt8] {
        var bytes: [UInt8] = []
        for value in values { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
        return bytes
    }

    /// The 32bpp BGR masks (red, green, blue).
    static let bgrMasks: [UInt32] = [0x00FF_0000, 0x0000_FF00, 0x0000_00FF]

    /// A BITMAPINFOHEADER-sized header with the given fields (the rest zero). #2604: a header over 40 bytes holds
    /// `masks` from byte 40 (a V2 to V5 header's red, green, blue and alpha masks).
    static func header(size: Int = 40, width: Int32, height: Int32, bitCount: UInt16, compression: UInt32,
                       colorsUsed: UInt32 = 0, masks: [UInt32] = []) -> [UInt8] {
        var bytes: [UInt8] = []
        func put32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
        put32(UInt32(size))
        put32(UInt32(bitPattern: width))
        put32(UInt32(bitPattern: height))
        bytes += [1, 0, UInt8(bitCount & 0xFF), UInt8(bitCount >> 8)]
        put32(compression)
        put32(0); put32(0); put32(0)  // size image, resolution x and y
        put32(colorsUsed)
        put32(0)
        var rest = [UInt8](repeating: 0, count: max(0, size - 40))
        for (index, byte) in dwords(masks).enumerated() where index < rest.count { rest[index] = byte }
        return bytes + rest
    }

    func testPNGDimensions() {
        XCTAssertTrue(ClipboardImages.dimensions(of: Self.png(width: 4, height: 3), format: .png).map { $0.width == 4 && $0.height == 3 } == true)
        var noSignature = Self.png(width: 4, height: 3)
        noSignature[1] = 0
        XCTAssertTrue(ClipboardImages.dimensions(of: noSignature, format: .png) == nil)
        XCTAssertTrue(ClipboardImages.dimensions(of: Array(Self.png(width: 4, height: 3).prefix(23)), format: .png) == nil)
        XCTAssertTrue(ClipboardImages.dimensions(of: Self.png(width: 0, height: 3), format: .png) == nil)
    }

    /// A negative biHeight (top-down rows) reads as its magnitude; a short header or a zero side is none.
    func testDIBDimensionsTopDownAndBottomUp() {
        let bottomUp = Self.header(width: 4, height: 3, bitCount: 32, compression: 0)
        let topDown = Self.header(width: 4, height: -3, bitCount: 32, compression: 0)
        XCTAssertTrue(ClipboardImages.dimensions(of: bottomUp, format: .dib).map { $0.width == 4 && $0.height == 3 } == true)
        XCTAssertTrue(ClipboardImages.dimensions(of: topDown, format: .dibV5).map { $0.width == 4 && $0.height == 3 } == true)
        XCTAssertTrue(ClipboardImages.dimensions(of: Array(bottomUp.prefix(39)), format: .dib) == nil)
        XCTAssertTrue(ClipboardImages.dimensions(of: Self.header(width: 0, height: 3, bitCount: 32, compression: 0),
                                                 format: .dib) == nil)
    }

    /// #2604: a DIB read behind the file header's room is measured and laid out from its own start; a base past the
    /// bytes, or one leaving under a header, is none (no trap).
    func testDIBAtAnOffset() {
        let dib = Self.header(width: 4, height: 3, bitCount: 32, compression: 0) + [UInt8](repeating: 0, count: 48)
        let room = [UInt8](repeating: 0, count: 14) + dib
        XCTAssertTrue(ClipboardImages.dibDimensions(room, at: 14).map { $0.width == 4 && $0.height == 3 } == true)
        XCTAssertEqual(ClipboardImages.dibLayout(room, at: 14), ClipboardImages.dibLayout(dib))
        XCTAssertEqual(ClipboardImages.dibLayout(room, at: 14)?.pixelOffset, 40)
        XCTAssertTrue(ClipboardImages.dibLayout(room, at: room.count + 1) == nil)
        XCTAssertTrue(ClipboardImages.dibLayout(room, at: room.count - 39) == nil)
        XCTAssertTrue(ClipboardImages.dibLayout(Array(room.dropLast()), at: 14) == nil, "rows that do not fit were taken")
    }

    /// Where the pixels start: after a BITMAPINFOHEADER's BI_BITFIELDS masks, inside a V5 header, after a palette;
    /// rows that do not fit and unknown fields are refused.
    func testDIBLayout() {
        let rows32 = [UInt8](repeating: 0, count: 4 * 4 * 3)
        let plain = Self.header(width: 4, height: 3, bitCount: 32, compression: 0) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(plain)?.pixelOffset, 40)
        let bitfields = Self.header(width: 4, height: 3, bitCount: 32, compression: 3) + Self.dwords(Self.bgrMasks) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(bitfields)?.pixelOffset, 52)
        let alphaBitfields = Self.header(width: 4, height: 3, bitCount: 32, compression: 6)
            + Self.dwords(Self.bgrMasks + [0xFF00_0000]) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(alphaBitfields)?.pixelOffset, 56)
        let v5 = Self.header(size: 124, width: 4, height: -3, bitCount: 32, compression: 3, masks: Self.bgrMasks) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(v5)?.pixelOffset, 124)
        let v5ExtraMasks = Self.header(size: 124, width: 4, height: 3, bitCount: 32, compression: 3, masks: Self.bgrMasks)
            + Self.dwords(Self.bgrMasks) + rows32
        XCTAssertEqual(ClipboardImages.dibLayout(v5ExtraMasks)?.pixelOffset, 136)
        let v5Profile = Self.header(size: 124, width: 4, height: 3, bitCount: 32, compression: 3, masks: Self.bgrMasks)
            + rows32 + [UInt8](repeating: 0, count: 200)
        XCTAssertEqual(ClipboardImages.dibLayout(v5Profile)?.pixelOffset, 124, "a trailing profile moved the pixels")
        // 8bpp: a full 256-entry palette, or biClrUsed entries.
        let rows8 = [UInt8](repeating: 0, count: 4 * 3)
        let palette = Self.header(width: 4, height: 3, bitCount: 8, compression: 0) + [UInt8](repeating: 0, count: 1024) + rows8
        XCTAssertEqual(ClipboardImages.dibLayout(palette)?.pixelOffset, 40 + 1024)
        let shortPalette = Self.header(width: 4, height: 3, bitCount: 8, compression: 0, colorsUsed: 2) + [UInt8](repeating: 0, count: 8)
            + rows8
        XCTAssertEqual(ClipboardImages.dibLayout(shortPalette)?.pixelOffset, 48)
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(width: 4, height: 3, bitCount: 8, compression: 0, colorsUsed: 257)
                                                + [UInt8](repeating: 0, count: 2000)) == nil)
        // Rows that do not fit, an unknown bit count or compression.
        XCTAssertTrue(ClipboardImages.dibLayout(Array(plain.dropLast())) == nil)
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(width: 4, height: 3, bitCount: 12, compression: 0) + rows32) == nil)
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(width: 4, height: 3, bitCount: 32, compression: 4) + rows32) == nil)
        // A width whose rows overflow is refused, not trapped.
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(width: Int32.max, height: Int32.min, bitCount: 32,
                                                            compression: 0) + rows32) == nil)
    }

    /// #2604 n2: bitfields masks are taken only from the allow-list (16bpp 5-6-5 and 5-5-5, 32bpp BGR with alpha in
    /// the top byte or none); an RGBA-order DIB, other 16bpp masks, a 16bpp alpha mask, a 24bpp bitfields DIB, zero
    /// masks and a header too short to hold them are refused.
    func testBitfieldsMasksAreAllowListed() {
        let rows32 = [UInt8](repeating: 0, count: 4 * 4 * 3)
        let rows16 = [UInt8](repeating: 0, count: 8 * 3)
        func info(_ bitCount: UInt16, _ compression: UInt32, _ masks: [UInt32], _ rows: [UInt8]) -> [UInt8] {
            Self.header(width: 4, height: 3, bitCount: bitCount, compression: compression) + Self.dwords(masks) + rows
        }
        XCTAssertEqual(ClipboardImages.dibLayout(info(16, 3, [0xF800, 0x07E0, 0x001F], rows16))?.pixelOffset, 52, "565")
        XCTAssertEqual(ClipboardImages.dibLayout(info(16, 3, [0x7C00, 0x03E0, 0x001F], rows16))?.pixelOffset, 52, "555")
        XCTAssertEqual(ClipboardImages.dibLayout(info(32, 6, Self.bgrMasks + [0], rows32))?.pixelOffset, 56, "no alpha")
        XCTAssertTrue(ClipboardImages.dibLayout(info(32, 3, [0x0000_00FF, 0x0000_FF00, 0x00FF_0000], rows32)) == nil,
                      "an RGBA-order DIB was taken")
        XCTAssertTrue(ClipboardImages.dibLayout(info(16, 3, [0x001F, 0x07E0, 0xF800], rows16)) == nil, "a BGR 565 was taken")
        XCTAssertTrue(ClipboardImages.dibLayout(info(16, 6, [0x7C00, 0x03E0, 0x001F, 0x8000], rows16)) == nil,
                      "a 16bpp alpha mask was taken")
        XCTAssertTrue(ClipboardImages.dibLayout(info(16, 3, Self.bgrMasks, rows16)) == nil, "32bpp masks on 16bpp were taken")
        XCTAssertTrue(ClipboardImages.dibLayout(info(32, 6, Self.bgrMasks + [0x0000_00FF], rows32)) == nil,
                      "an alpha mask in the blue byte was taken")
        XCTAssertTrue(ClipboardImages.dibLayout(info(24, 3, Self.bgrMasks, [UInt8](repeating: 0, count: 12 * 3))) == nil,
                      "a 24bpp bitfields DIB was taken")
        XCTAssertTrue(ClipboardImages.dibLayout(info(32, 3, [0, 0, 0], rows32)) == nil, "zero masks were taken")
        // In a V2+ header: zero masks refused; a V3 header's alpha mask checked; a 44-byte header has no room for them.
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(size: 124, width: 4, height: 3, bitCount: 32, compression: 3)
                                                + rows32) == nil, "a V5 header with zero masks was taken")
        XCTAssertEqual(ClipboardImages.dibLayout(Self.header(size: 56, width: 4, height: 3, bitCount: 32, compression: 3,
                                                             masks: Self.bgrMasks + [0xFF00_0000]) + rows32)?.pixelOffset, 56)
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(size: 56, width: 4, height: 3, bitCount: 32, compression: 3,
                                                            masks: Self.bgrMasks + [0x00FF_0000]) + rows32) == nil,
                      "a V3 header's odd alpha mask was taken")
        XCTAssertTrue(ClipboardImages.dibLayout(Self.header(size: 44, width: 4, height: 3, bitCount: 32, compression: 3)
                                                + Self.dwords(Self.bgrMasks) + rows32) == nil,
                      "a 44-byte bitfields header was taken")
        // BI_RGB ignores whatever a V5 header's masks hold.
        XCTAssertEqual(ClipboardImages.dibLayout(Self.header(size: 124, width: 4, height: 3, bitCount: 32, compression: 0,
                                                             masks: [1, 2, 3]) + rows32)?.pixelOffset, 124)
    }

    /// #2604: the file header is written into the room before the DIB, in place: "BM", the file size, bfOffBits at
    /// the pixels; the DIB after it is untouched. A DIB `dibLayout` refuses, or bytes shorter than the header, leave
    /// the bytes as they were.
    func testFileHeaderIsWrittenInPlace() {
        let rows32 = [UInt8](repeating: 7, count: 4 * 4 * 3)
        let dib = Self.header(width: 4, height: 3, bitCount: 32, compression: 3) + Self.dwords(Self.bgrMasks) + rows32
        var file = [UInt8](repeating: 0, count: 14) + dib
        XCTAssertTrue(ClipboardImages.writeFileHeader(&file))
        XCTAssertEqual(file.count, 14 + dib.count)
        XCTAssertEqual(Array(file.prefix(2)), Array("BM".utf8))
        XCTAssertTrue(file.count >= 14)
        if file.count >= 14 {
            XCTAssertEqual(ClipboardImages.littleEndian32(file, 2), UInt32(14 + dib.count))
            XCTAssertEqual(ClipboardImages.littleEndian32(file, 6), 0)
            XCTAssertEqual(ClipboardImages.littleEndian32(file, 10), 14 + 52)
            XCTAssertEqual(Array(file.dropFirst(14)), dib)
        }
        var refused = [UInt8](repeating: 0, count: 14) + Array(dib.prefix(30))
        let before = refused
        XCTAssertFalse(ClipboardImages.writeFileHeader(&refused))
        XCTAssertEqual(refused, before)
        var short: [UInt8] = [0, 0, 0]
        XCTAssertFalse(ClipboardImages.writeFileHeader(&short))
        XCTAssertEqual(short, [0, 0, 0])
    }

    /// The copy-back DIB is a BITMAPINFOHEADER with a positive height, 32bpp BI_RGB, rows stored bottom row first.
    func testDIBFromBGRAIsBottomUp() {
        let top: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8], bottom: [UInt8] = [9, 10, 11, 12, 13, 14, 15, 16]
        let dib = ClipboardImages.dib(fromBGRA: top + bottom, width: 2, height: 2) ?? []
        XCTAssertEqual(dib.count, 40 + 16)
        if dib.count == 56 {
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 0), 40)
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 4), 2)
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 8), 2, "the height is not positive (bottom-up)")
            XCTAssertEqual(Array(dib[12..<16]), [1, 0, 32, 0])
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 16), 0)
            XCTAssertEqual(ClipboardImages.littleEndian32(dib, 20), 16)
            XCTAssertEqual(Array(dib[40..<48]), bottom, "the first stored row is not the bottom one")
            XCTAssertEqual(Array(dib[48..<56]), top)
            XCTAssertEqual(ClipboardImages.dibLayout(dib)?.pixelOffset, 40)
        }
        XCTAssertTrue(ClipboardImages.dib(fromBGRA: top, width: 2, height: 2) == nil, "a short buffer was taken")
        XCTAssertTrue(ClipboardImages.dib(fromBGRA: [], width: 0, height: 0) == nil)
    }

    /// Every alpha byte 0 (BI_RGB's reserved byte) reads as opaque; any alpha present is kept.
    func testAllZeroAlphaBecomesOpaque() {
        var empty: [UInt8] = [1, 2, 3, 0, 4, 5, 6, 0]
        ClipboardImages.opaqueIfAlphaIsEmpty(&empty)
        XCTAssertEqual(empty, [1, 2, 3, 255, 4, 5, 6, 255])
        var some: [UInt8] = [1, 2, 3, 0, 4, 5, 6, 128]
        ClipboardImages.opaqueIfAlphaIsEmpty(&some)
        XCTAssertEqual(some, [1, 2, 3, 0, 4, 5, 6, 128])
    }

    /// #2604 n4: the copy-back DIB's pixels are composited onto white (rounded) and made opaque; opaque pixels stay as
    /// they are.
    func testFlattenOntoWhite() {
        var pixels: [UInt8] = [1, 2, 3, 255, 10, 20, 30, 0, 0, 0, 200, 128]
        ClipboardImages.flattenOntoWhite(&pixels)
        XCTAssertEqual(pixels, [1, 2, 3, 255, 255, 255, 255, 255, 127, 127, 227, 255])
    }

    /// #2604: the image thread runs jobs in the order given, none on the main thread, and ends on `stop`.
    func testImageThreadRunsJobsInOrderOffTheMainThread() {
        let worker = ClipboardImageThread(name: "Prosper clipboard images (test)")
        final class Log: @unchecked Sendable {
            let lock = NSLock()
            var entries: [(index: Int, onMain: Bool)] = []
        }
        let log = Log()
        let done = DispatchSemaphore(value: 0)
        for index in 0..<5 {
            worker.run {
                let onMain = Thread.isMainThread
                log.lock.lock()
                log.entries.append((index, onMain))
                log.lock.unlock()
                if index == 4 { done.signal() }
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        worker.stop()
        log.lock.lock()
        let entries = log.entries
        log.lock.unlock()
        XCTAssertEqual(entries.map(\.index), [0, 1, 2, 3, 4])
        XCTAssertFalse(entries.contains { $0.onMain }, "a job ran on the main thread")
    }

    /// #2606 n2: the image worker's thread never pumps messages, so it joins the multithreaded apartment, not an STA
    /// (Windows-only code, so its source is checked; the self-test "images" runs it on the runner).
    func testImageThreadJoinsTheMultithreadedApartment() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources").appendingPathComponent("ProsperWinKit")
            .appendingPathComponent("ClipboardImages.swift")
        let lines = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline)
        let calls = lines.filter { $0.contains("CoInitializeEx(nil") }
        XCTAssertEqual(calls.count, 1, "\(calls)")
        XCTAssertTrue(calls.first?.contains("Win32.coinitMultithreaded") == true, "\(calls)")
        XCTAssertTrue(lines.contains { $0.contains("static let coinitMultithreaded: DWORD = 0x0") })
    }

    /// An image row reads "Image, W x H, about N KB"; an oversize image row and a renamed one keep their text.
    @MainActor
    func testImageRowText() {
        func item(_ preview: String, bytes: Int, title: String? = nil) -> ClipboardItem {
            ClipboardItem(id: Foundation.UUID(), kind: .image, createdAt: Date(), preview: preview, byteCount: bytes,
                          blobFile: "x.png", sourcePath: nil, fileName: nil, title: title)
        }
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 4×3", bytes: 1536)), "Image, 4 x 3, about 2 KB")
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 1920×1080", bytes: 300)), "Image, 1920 x 1080, about 1 KB")
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 640×480", bytes: 10 * 1024 + 511)),
                       "Image, 640 x 480, about 10 KB")
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 10000×6000 — too large to store", bytes: 0)),
                       "Image 10000×6000 — too large to store")
        XCTAssertEqual(ClipboardListModel.title(of: item("Image 4×3", bytes: 1536, title: "diagram")), "diagram")
        // Previews not of the "Image W×H" form keep their text.
        for preview in ["Shot: 4×3", "Image 0×3", "Image 4×3×2", "Image 4x3"] {
            XCTAssertEqual(ClipboardListModel.title(of: item(preview, bytes: 1536)), preview)
        }
    }
}

#if os(Windows)
/// #2572: the WIC rows, on the Windows runner only (COM initialized here; #2606 n2: the image worker's own thread
/// joins the multithreaded apartment, the self-test "images" covers it).
final class ClipboardImagesWICTests: XCTestCase {
    private var comInitialized = false

    override func setUp() {
        super.setUp()
        comInitialized = CoInitializeEx(nil, Win32.coinitApartmentThreaded) >= 0
    }

    override func tearDown() {
        if comInitialized { CoUninitialize() }
        super.tearDown()
    }

    /// Distinct BGRA pixels, top-down, alpha 255.
    private func pixels(width: Int, height: Int) -> [UInt8] {
        (0..<(width * height)).flatMap { [UInt8($0 * 7 % 256), UInt8($0 * 13 % 256), UInt8($0 * 29 % 256), 255] }
    }

    /// #2604: `bytes` converted as the listener hands them over (a DIB behind its file header's room).
    private func convert(_ codec: WICImageCodec, _ bytes: [UInt8], _ format: ClipboardImageFormat) -> ClipboardPNG? {
        var handed = [UInt8](repeating: 0, count: ClipboardImages.leadingBytes(for: format)) + bytes
        return codec.png(from: &handed, format: format)
    }

    /// DIB to PNG to DIB keeps the size and every pixel in place (the bottom-up copy-back DIB comes back as built).
    func testDIBRoundTripsThroughPNG() throws {
        let codec = WICImageCodec()
        let source = pixels(width: 4, height: 3)
        let dib = try XCTUnwrap(ClipboardImages.dib(fromBGRA: source, width: 4, height: 3))
        let png = try XCTUnwrap(convert(codec, dib, .dib))
        XCTAssertEqual(png.width, 4)
        XCTAssertEqual(png.height, 3)
        XCTAssertTrue(ClipboardImages.dimensions(of: [UInt8](png.png), format: .png).map { $0.width == 4 && $0.height == 3 } == true)
        XCTAssertEqual(codec.dib(fromPNG: png.png), dib)
        // The PNG path itself: decoded and encoded again, same size.
        let again = try XCTUnwrap(convert(codec, [UInt8](png.png), .png))
        XCTAssertEqual(again.width, 4)
        XCTAssertEqual(codec.dib(fromPNG: again.png), dib)
    }

    /// A top-down DIB (negative height) and a BI_BITFIELDS DIB with its masks after the header decode the right way up,
    /// (#2604 n2) every pixel in place.
    func testTopDownAndBitfieldsDIBs() throws {
        let codec = WICImageCodec()
        let source = pixels(width: 3, height: 2)
        let bottomUp = try XCTUnwrap(ClipboardImages.dib(fromBGRA: source, width: 3, height: 2))
        var topDown = ClipboardImagesTests.header(width: 3, height: -2, bitCount: 32, compression: 0)
        topDown += source
        let fromTopDown = try XCTUnwrap(convert(codec, topDown, .dibV5))
        XCTAssertEqual(codec.dib(fromPNG: fromTopDown.png), bottomUp, "the top-down rows came out flipped")
        let bitfields = ClipboardImagesTests.header(width: 3, height: 2, bitCount: 32, compression: 3)
            + ClipboardImagesTests.dwords(ClipboardImagesTests.bgrMasks) + Array(bottomUp.dropFirst(40))
        let fromBitfields = try XCTUnwrap(convert(codec, bitfields, .dib))
        XCTAssertEqual(fromBitfields.width, 3)
        XCTAssertEqual(fromBitfields.height, 2)
        XCTAssertEqual(codec.dib(fromPNG: fromBitfields.png), bottomUp, "the BGR bitfields DIB's pixels moved")
    }

    /// #2604 n2: an RGBA-order bitfields DIB is refused (no image row, so the clip falls back to its text).
    func testRGBAOrderBitfieldsAreRefused() throws {
        let codec = WICImageCodec()
        let bottomUp = try XCTUnwrap(ClipboardImages.dib(fromBGRA: pixels(width: 3, height: 2), width: 3, height: 2))
        let rgba = ClipboardImagesTests.header(width: 3, height: 2, bitCount: 32, compression: 3)
            + ClipboardImagesTests.dwords([0x0000_00FF, 0x0000_FF00, 0x00FF_0000]) + Array(bottomUp.dropFirst(40))
        XCTAssertTrue(convert(codec, rgba, .dib) == nil, "an RGBA-order DIB converted")
    }

    /// #2604 n2: 16bpp 5-6-5 and 5-5-5 bitfields DIBs convert pixel-exact or not at all. The colours are full or
    /// empty channels (red, green, blue, white), which every 5- or 6-bit expansion maps to 255 and 0.
    func testSixteenBitBitfieldsAreNilOrPixelExact() throws {
        let codec = WICImageCodec()
        let top: [UInt8] = [0, 0, 255, 255, 0, 255, 0, 255], bottom: [UInt8] = [255, 0, 0, 255, 255, 255, 255, 255]
        let expected = try XCTUnwrap(ClipboardImages.dib(fromBGRA: top + bottom, width: 2, height: 2))
        let layouts: [(name: String, masks: [UInt32], red: UInt16, green: UInt16, blue: UInt16)] = [
            ("565", [0xF800, 0x07E0, 0x001F], 0xF800, 0x07E0, 0x001F),
            ("555", [0x7C00, 0x03E0, 0x001F], 0x7C00, 0x03E0, 0x001F),
        ]
        for layout in layouts {
            // Bottom-up: the bottom row (blue, white) first; each row 2 pixels x 2 bytes.
            var rows: [UInt8] = []
            for value in [layout.blue, layout.red | layout.green | layout.blue, layout.red, layout.green] {
                rows += [UInt8(value & 0xFF), UInt8(value >> 8)]
            }
            let dib = ClipboardImagesTests.header(width: 2, height: 2, bitCount: 16, compression: 3)
                + ClipboardImagesTests.dwords(layout.masks) + rows
            guard let converted = convert(codec, dib, .dib) else { continue }  // refused: allowed
            XCTAssertEqual(codec.dib(fromPNG: converted.png), expected, "\(layout.name) converted with other pixels")
        }
    }

    /// A 32bpp DIB whose alpha bytes are all 0 comes out opaque, not transparent.
    func testZeroAlphaDIBIsOpaque() throws {
        let codec = WICImageCodec()
        var source = pixels(width: 2, height: 2)
        for index in stride(from: 3, to: source.count, by: 4) { source[index] = 0 }
        let dib = try XCTUnwrap(ClipboardImages.dib(fromBGRA: source, width: 2, height: 2))
        let png = try XCTUnwrap(convert(codec, dib, .dib))
        let back = try XCTUnwrap(codec.dib(fromPNG: png.png))
        XCTAssertEqual(back.count, 40 + 16)
        for index in stride(from: 40 + 3, to: back.count, by: 4) { XCTAssertEqual(back[index], 255) }
    }

    /// #2604 n4: a PNG with translucent pixels (as a PNG clip carries them) copies back as a DIB composited onto white.
    /// The PNG is encoded straight from the pixels: WIC's BMP decoder reads a 32bpp BI_RGB DIB as opaque BGR (proved on
    /// the runner), so a CF_DIB source never brings alpha in.
    func testCopyBackDIBIsFlattenedOntoWhite() throws {
        let codec = WICImageCodec()
        let source: [UInt8] = [10, 20, 30, 255, 10, 20, 30, 0, 0, 0, 200, 128, 40, 50, 60, 255]
        let factory = try XCTUnwrap(WIC.factory())
        defer { factory.release() }
        let png = try XCTUnwrap(WIC.encodePNG(WIC.Pixels(pixels: source, width: 2, height: 2), factory: factory))
        var flattened = source
        ClipboardImages.flattenOntoWhite(&flattened)
        XCTAssertEqual(codec.dib(fromPNG: png), ClipboardImages.dib(fromBGRA: flattened, width: 2, height: 2))
    }

    /// Bytes that are no image convert to nothing, in both directions.
    func testGarbageDoesNotConvert() {
        let codec = WICImageCodec()
        XCTAssertTrue(convert(codec, [UInt8](repeating: 0x5A, count: 64), .png) == nil)
        XCTAssertTrue(convert(codec, ClipboardImagesTests.png(width: 4, height: 3), .png) == nil,
                      "a PNG with no image data converted")
        XCTAssertTrue(codec.dib(fromPNG: Data([1, 2, 3])) == nil)
    }
}
#endif

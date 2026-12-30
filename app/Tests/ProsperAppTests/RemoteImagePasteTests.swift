import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperTerminal

/// #3173: an image pasted or dropped into a session of another Mac. Fakes only: a client that records its bytes, a
/// sender that starts nothing, a private pasteboard, a fake drag; no window, no dch, no host.
@MainActor
final class RemoteImagePasteTests: XCTestCase {
    typealias T = AgentTerminalTests
    static let remote = AgentSessionKey(dir: "@studio", name: "api")

    @MainActor
    final class Rows {
        let rig: T.Rig
        let host = AgentTerminalHostView.make(frame: NSRect(x: 0, y: 0, width: 720, height: 420))
        let pb = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.image.\(UUID().uuidString)"))
        var jobs: [(job: RemoteImageSender.Job, done: @Sendable (DchPutImage.Outcome) -> Void)] = []
        /// #3309: the files handed to the sender, and what was typed as a paste.
        var files: [(job: RemoteFiles.Job, at: @Sendable (Int) -> Void, done: @Sendable (RemoteFiles.End) -> Void)] = []
        var typed: [String] = [], types = true
        var spoken: [String] = [], keys: [UInt16] = [], pasted = 0

        @MainActor init(_ key: AgentSessionKey = RemoteImagePasteTests.remote) {
            _ = NSApplication.shared
            rig = T.Rig()
            rig.c.images.send = { [unowned self] in jobs.append(($0, $1)) }
            rig.c.images.sendFiles = { [unowned self] in files.append(($0, $1, $2)) }
            rig.c.images.paste = { [unowned self] in if types { typed.append($0) }; return types }
            rig.c.announce = { [unowned self] in spoken.append($0) }
            host.owner = rig.c
            rig.c.view = host
            host.pasteboard = { [pb] in pb }
            host.passedKey = { [unowned self] in keys.append($0.keyCode) }
            host.pastedDrop = { [unowned self] _ in pasted += 1 }
            pb.clearContents()
            rig.c.attach(key)
            rig.grid(80, 24)
        }

        @MainActor func tearDown() { rig.c.detach(); pb.releaseGlobally() }
        /// What the session got since the last call.
        @MainActor func bytes() -> [UInt8] {
            rig.c.writer.flush()
            defer { rig.child?.clear() }
            return rig.child?.written ?? []
        }
        @MainActor func key(_ code: UInt16, _ chars: String, _ type: NSEvent.EventType = .keyDown, again: Bool = false) {
            let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
                                     context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: again,
                                     keyCode: code)!
            if type == .keyUp { host.keyUp(with: e) } else { host.keyDown(with: e) }
        }
    }

    private func rows(_ key: AgentSessionKey = RemoteImagePasteTests.remote, _ body: (Rows) throws -> Void) rethrows {
        let r = Rows(key)
        defer { r.tearDown() }
        XCTAssertNotNil(r.rig.child, "the client runs")
        try body(r)
    }

    /// The sender answers from another thread; its hop to main has run when this returns.
    private func answer(_ r: Rows, _ o: DchPutImage.Outcome) {
        r.jobs.last?.done(o)
        let hopped = expectation(description: "main hop")
        DispatchQueue.main.async { hopped.fulfill() }
        wait(for: [hopped], timeout: 10)
    }

    private static func picture(_ type: UTType, _ w: Int = 6, _ h: Int = 4, orientation: Int = 1) -> Data? {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, c.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        return CGImageDestinationFinalize(d) ? out as Data : nil
    }
    private static let png = picture(.png)!

    private func size(_ d: Data) -> [Int]? {
        NSBitmapImageRep(data: d).map { [$0.pixelsWide, $0.pixelsHigh] }
    }

    // MARK: The bytes

    func testPNGAndJPEGGoAsTheyAreAndOtherFormatsAsAPNG() throws {
        for type in [UTType.png, .jpeg] {
            let d = try XCTUnwrap(Self.picture(type))
            XCTAssertEqual(RemoteImage.ready(.bytes(d)), .success(d), type.identifier)
        }
        var others = [UTType.tiff]
        // A Mac without the HEIC encoder cannot make the sample.
        if (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains(UTType.heic.identifier) == true { others.append(.heic) }
        for type in others {
            guard let d = Self.picture(type, 64, 32) else {
                XCTAssertEqual(type, .heic, "only HEIC may have no encoder")
                continue
            }
            let sent = try RemoteImage.ready(.bytes(d)).get()
            XCTAssertTrue(sent.starts(with: [0x89, 0x50, 0x4e, 0x47]), type.identifier)
            XCTAssertEqual(size(sent), [64, 32], type.identifier)
        }
        let turned = try RemoteImage.ready(.bytes(try XCTUnwrap(Self.picture(.tiff, 64, 32, orientation: 6)))).get()
        XCTAssertEqual(size(turned), [32, 64], "a turned photo is sent upright")
    }

    func testWhatIsNoImageIsNotSent() throws {
        let dir = tempDir()
        let text = dir.appendingPathComponent("notes.png"), folder = dir.appendingPathComponent("folder.png")
        try Data("no picture".utf8).write(to: text)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let bad: [RemoteImage.Source] = [.unreadable, .bytes(Data("no picture".utf8)), .bytes(Data()),
                                         .bytes(Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3])),
                                         .file(text), .file(folder), .file(dir.appendingPathComponent("gone.png"))]
        for s in bad { XCTAssertEqual(RemoteImage.ready(s), .failure(.unreadable)) }
        let file = dir.appendingPathComponent("shot.png")
        try Self.png.write(to: file)
        XCTAssertEqual(RemoteImage.ready(.file(file)), .success(Self.png))
    }

    /// Below the gate the image is not even read.
    func testTheVersionIsAskedBeforeTheImageIsRead() {
        let r = Rows()
        defer { r.tearDown() }
        r.rig.c.clientVersion = { _ in [1, 303, 0] }
        r.rig.c.images.start(.unreadable)
        let job = r.jobs.last?.job
        XCTAssertEqual(job.map { RemoteImageSender.run($0, dch: "/nonexistent/dch") }, .needsDch)
    }

    // MARK: What a paste takes

    func testACopiedImageFileIsTheFileAndNotItsNameAsText() {
        rows { r in
            let item = NSPasteboardItem()
            item.setString("file:///Users/example/shot.png", forType: .fileURL)
            item.setString("shot.png", forType: .string)
            r.pb.writeObjects([item])
            r.host.paste(nil)
            XCTAssertEqual(r.jobs.map(\.job.source), [.file(URL(fileURLWithPath: "/Users/example/shot.png"))])
            XCTAssertEqual(r.jobs.map(\.job.host), ["studio"])
            XCTAssertEqual(r.bytes(), [], "no ^V before the answer")
        }
    }

    func testTextTwoFilesAndOtherFilesStayAsTheyWere() {
        rows { r in
            let png = URL(fileURLWithPath: "/Users/example/a.png") as NSURL
            r.pb.writeObjects([png, URL(fileURLWithPath: "/Users/example/b.png") as NSURL])
            XCTAssertNil(RemoteImage.source(r.pb), "two files")
            XCTAssertNil(RemoteImage.source(r.pb, dropped: true), "two files dropped")
            r.pb.clearContents()
            r.pb.writeObjects([URL(fileURLWithPath: "/Users/example/a.txt") as NSURL])
            XCTAssertNil(RemoteImage.source(r.pb), "a file that is no image")
            r.pb.clearContents()
            r.pb.setString("hello", forType: .string)
            XCTAssertNil(RemoteImage.source(r.pb), "text")
            r.pb.setData(Self.png, forType: .png)
            XCTAssertNil(RemoteImage.source(r.pb), "text beside an image pastes as text")
            r.host.paste(nil)
            XCTAssertEqual(r.jobs.count, 0)
            XCTAssertEqual(r.bytes(), [])
        }
    }

    func testALocalSessionGetsExactlyControlVAtOnce() {
        rows(T.key) { r in
            r.pb.setData(Self.png, forType: .png)
            r.host.paste(nil)
            XCTAssertEqual(r.bytes(), [0x16])
            XCTAssertEqual(r.jobs.count, 0, "nothing is sent anywhere")
        }
    }

    // MARK: ^V

    func testControlVFollowsOnceAndOnlyAfterTheHostAnswered() {
        rows { r in
            r.pb.setData(Self.png, forType: .png)
            r.host.paste(nil)
            XCTAssertEqual(r.jobs.map(\.job.source), [.bytes(Self.png)])
            XCTAssertEqual(r.bytes(), [])
            answer(r, .sent)
            XCTAssertEqual(r.bytes(), [0x16])
            answer(r, .sent)   // a late second answer
            XCTAssertEqual(r.bytes(), [])
            XCTAssertEqual(r.spoken, [], "a fast one says nothing")
        }
    }

    func testAFailureSendsNoControlVAndSaysWhyForAWhile() {
        for o in [DchPutImage.Outcome.needsDch, .unreadable, .tooLarge, .unsupported, .refused("no"), .lost, .interrupted, .failed("")] {
            rows { r in
                r.rig.c.sendImage(.bytes(Self.png))
                answer(r, o)
                XCTAssertEqual(r.bytes(), [], "\(o)")
                let words = RemoteImage.words(o, mac: "studio")
                XCTAssertEqual(r.rig.c.imageLine, words)
                XCTAssertEqual(r.spoken, [words].compactMap { $0 }, "VoiceOver hears the same words")
                r.rig.clock.advance(RemoteImageSender.wordsFor)
                XCTAssertNil(r.rig.c.imageLine)
            }
        }
    }

    func testTheQuietLineShowsAfterHalfASecondAndGoesWithTheAnswer() {
        rows { r in
            r.rig.c.sendImage(.bytes(Self.png))
            r.rig.clock.advance(0.4)
            XCTAssertNil(r.rig.c.imageLine)
            r.rig.clock.advance(0.2)
            XCTAssertEqual(r.rig.c.imageLine, "Sending the image to studio. Escape stops it.")
            r.rig.clock.advance(60)
            XCTAssertNotNil(r.rig.c.imageLine, "as long as it travels")
            answer(r, .sent)
            XCTAssertNil(r.rig.c.imageLine)
            XCTAssertEqual(r.bytes(), [0x16])
        }
    }

    /// A new image within the last one's words: they go, and their timer takes nothing of the new line.
    func testANewImageClearsTheLastWords() {
        rows { r in
            r.rig.c.sendImage(.bytes(Self.png))
            answer(r, .lost)
            r.rig.clock.advance(7)
            r.rig.c.sendImage(.bytes(Self.png))
            XCTAssertNil(r.rig.c.imageLine)
            r.rig.clock.advance(5)
            XCTAssertEqual(r.rig.c.imageLine, RemoteImage.sending("studio"))
        }
    }

    // MARK: Lifecycle

    func testEscapeStopsTheTransferAndIsNotSentToTheSession() {
        rows { r in
            r.rig.c.sendImage(.bytes(Self.png))
            r.key(0, "a")
            XCTAssertEqual(r.keys, [0], "typed keys go through")
            r.key(53, "\u{1b}")
            r.key(53, "\u{1b}", again: true)
            r.key(53, "\u{1b}", .keyUp)
            XCTAssertEqual(r.keys, [0], "the Escape and its repeat go no further")
            XCTAssertEqual(r.jobs.last?.job.child.isCancelled, true)
            XCTAssertEqual(r.rig.c.imageLine, "Stopped sending the image to studio. It may have arrived.")
            answer(r, .sent)   // it was too late
            XCTAssertEqual(r.bytes(), [], "no ^V follows a stop")
            r.key(53, "\u{1b}")
            XCTAssertEqual(r.keys, [0, 53], "the next Escape is the session's")
        }
    }

    /// Escape in another session is that session's: the image goes on, and the line no longer offers it.
    func testEscapeInAnotherSessionIsThatSessions() {
        rows { r in
            r.rig.c.sendImage(.bytes(Self.png))
            r.rig.clock.advance(1)
            r.rig.c.attach(T.key)
            r.rig.grid(80, 24)
            XCTAssertEqual(r.rig.c.imageLine, "Sending the image to studio.")
            r.key(53, "\u{1b}")
            XCTAssertEqual(r.keys, [53], "the agent shown gets it")
            XCTAssertEqual(r.jobs.last?.job.child.isCancelled, false)
            r.rig.c.attach(Self.remote)
            XCTAssertEqual(r.rig.c.imageLine, "Sending the image to studio. Escape stops it.")
            r.key(53, "\u{1b}")
            XCTAssertEqual(r.keys, [53], "back in its session it stops the image")
            XCTAssertEqual(r.jobs.last?.job.child.isCancelled, true)
        }
    }

    func testAnotherSessionShownMeansNoControlVAndTheWords() {
        rows { r in
            r.rig.c.sendImage(.bytes(Self.png))
            r.rig.c.attach(T.key)
            r.rig.grid(80, 24)
            XCTAssertEqual(r.rig.children.count, 2)
            XCTAssertEqual(r.jobs.last?.job.child.isCancelled, false, "a switch keeps it going")
            answer(r, .sent)
            r.rig.c.writer.flush()
            XCTAssertEqual(r.rig.children.map(\.written), [[], []])
            XCTAssertEqual(r.rig.c.imageLine, "The image is on the clipboard of studio. Control-V pastes it there.")
        }
    }

    /// The same session with a new client: the ^V was for the one that ended.
    func testAClientThatEndedMeansNoControlVAlsoForItsReconnect() {
        rows { r in
            r.rig.c.sendImage(.bytes(Self.png))
            r.rig.c.attach(nil, leave: .detach)
            r.rig.c.attach(Self.remote)
            r.rig.grid(80, 24)
            XCTAssertEqual(r.rig.children.count, 2)
            answer(r, .sent)
            r.rig.c.writer.flush()
            XCTAssertEqual(r.rig.children.map(\.written), [[], []])
            XCTAssertEqual(r.rig.c.imageLine, RemoteImage.waiting("studio"))
        }
    }

    func testATerminalThatGoesEndsItsTransferWithoutAWord() {
        rows { r in
            r.rig.c.sendImage(.bytes(Self.png))
            r.rig.c.attach(nil)   // the pane or the window closed
            XCTAssertEqual(r.jobs.last?.job.child.isCancelled, true)
            answer(r, .sent)
            XCTAssertNil(r.rig.c.imageLine)
            XCTAssertEqual(r.spoken, [])
        }
    }

    /// A terminal let go of without a detach.
    func testASenderThatIsReleasedEndsItsTransfer() {
        rows { r in
            var sender: RemoteImageSender? = RemoteImageSender(core: r.rig.c.core)
            var child: XrayChild?
            sender?.send = { job, _ in child = job.child }
            sender?.start(.bytes(Self.png))
            XCTAssertEqual(child?.isCancelled, false)
            sender = nil
            XCTAssertEqual(child?.isCancelled, true)
        }
    }

    func testASecondPasteWhileOneTravelsSendsNothingAndSaysSo() {
        rows { r in
            r.rig.c.sendImage(.bytes(Self.png))
            r.rig.c.sendImage(.bytes(Self.png))
            XCTAssertEqual(r.jobs.count, 1)
            XCTAssertEqual(r.rig.c.imageLine, "An image is still on its way to studio. Escape stops it.")
            r.rig.clock.advance(1)
            XCTAssertEqual(r.spoken.count, 1, "the quiet line does not follow it")
            answer(r, .sent)
            XCTAssertEqual(r.bytes(), [0x16], "one ^V, the first one's")
            XCTAssertNil(r.rig.c.imageLine)
            r.rig.c.sendImage(.bytes(Self.png))
            XCTAssertEqual(r.jobs.count, 2, "then the next may go")
        }
    }

    // MARK: Drops

    func testOneDroppedImageGoesToTheOtherMacAndEveryOtherDropStays() {
        typealias Drag = AgentWindowD1Tests.PaneDropRoutingDrag
        let file = URL(fileURLWithPath: "/Users/example/shot.png")
        func drop(_ key: AgentSessionKey, _ fill: (NSPasteboard) -> Void) -> (sent: [RemoteImage.Source], pasted: Int) {
            let r = Rows(key)
            defer { r.tearDown() }
            fill(r.pb)
            _ = r.host.performDragOperation(Drag(r.pb, at: .zero))
            return (r.jobs.map(\.job.source), r.pasted)
        }
        var d = drop(Self.remote) { $0.writeObjects([file as NSURL]) }
        XCTAssertEqual(d.sent, [.file(file)])
        XCTAssertEqual(d.pasted, 0, "no path of this Mac is pasted")
        d = drop(Self.remote) { $0.setData(Self.png, forType: .png); $0.setString("https://example.com/a.png", forType: .string) }
        XCTAssertEqual(d.sent, [.bytes(Self.png)], "a browser's image: the picture, as in a local session")
        XCTAssertEqual(d.pasted, 0)
        d = drop(Self.remote) { $0.writeObjects([file as NSURL, URL(fileURLWithPath: "/Users/example/b.png") as NSURL]) }
        XCTAssertEqual(d.sent, [])
        XCTAssertEqual(d.pasted, 0, "#3309: they go as files, no path of this Mac is pasted")
        d = drop(Self.remote) { $0.setString("hello", forType: .string) }
        XCTAssertEqual(d.sent, [])
        XCTAssertEqual(d.pasted, 1)
        d = drop(T.key) { $0.writeObjects([file as NSURL]) }
        XCTAssertEqual(d.sent, [], "a local session's drop is untouched")
        XCTAssertEqual(d.pasted, 1)
    }

    /// Nothing of the image or the files (#3309) in a log: the sources of the way write none.
    func testTheSourcesOfTheWayLogNothing() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for f in ["Sources/ProsperDCH/DchPutImage.swift", "Sources/ProsperTerminal/RemoteImage.swift",
                  "Sources/ProsperDCH/DchPutFile.swift", "Sources/ProsperTerminal/RemoteFiles.swift"] {
            let text = try String(contentsOf: app.appendingPathComponent(f), encoding: .utf8)
            for word in ["logger", "Logger", "print(", "NSLog", "os_log", "fatalError", "precondition"] {
                XCTAssertFalse(text.contains(word), "\(f): \(word)")
            }
        }
    }
}

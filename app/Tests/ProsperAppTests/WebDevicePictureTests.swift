import CoreGraphics
import ImageIO
import XCTest
@testable import ProsperWebBlock

/// A page nobody draws with WebKit: what it looks like, how often it was looked at and when. Its time goes on only by the naps.
@MainActor final class WebDeviceFakePage {
    var now = ContinuousClock.now
    private let start: ContinuousClock.Instant
    /// What the next look finds.
    var shade = 1, scroll = CGPoint.zero, document = 0, zoom = 1.0, acts: Int? = 0, scrolls: Int? = 0, failure: WebReadFailure?, makes: (Int) -> CGImage = { WebDeviceFakePage.image($0) }
    private(set) var draws: [Duration] = []
    /// Right before the n-th look (from 1) and before the n-th nap.
    var atDraw: (Int) -> Void = { _ in }, atNap: (Int) -> Void = { _ in }
    private var naps = 0
    let view = NSObject()
    let looks = WebDeviceLooks()

    init() {
        start = now
        looks.clock = { [unowned self] in now }
        looks.nap = { [unowned self] wait in
            naps += 1
            atNap(naps)
            await Task.yield()
            if !Task.isCancelled { now += wait }
        }
    }

    var passed: Duration { start.duration(to: now) }

    func draw(_ end: ContinuousClock.Instant) async -> Result<WebDeviceDrawn, WebReadFailure> {
        draws.append(passed)
        atDraw(draws.count)
        if let failure { return .failure(failure) }
        return .success(WebDeviceDrawn(makes(shade), view: CGSize(width: 20, height: 10), scroll: scroll, of: ObjectIdentifier(view), document: document,
                                       zoom: zoom, acts: acts, scrolls: scrolls))
    }

    func look(_ device: String = "n-phone", after: UInt32 = 0, block: String = "w-1", fits: @escaping @MainActor () -> Bool = { true }) async -> WebDeviceLooks.Answer {
        await looks.look(block, device: device, after: after, draw: { await self.draw($0) }, fits: fits)
    }

    /// Another image each time, with the same dots for the same shade.
    static func image(_ shade: Int, width: Int = 40, height: Int = 20, noise: Bool = false) -> CGImage {
        var dots = [UInt8](repeating: UInt8(truncatingIfNeeded: shade &* 10), count: width * height * 4), seed = UInt32(truncatingIfNeeded: shade) | 1
        if noise { for i in dots.indices { seed = seed &* 1_664_525 &+ 1_013_904_223; dots[i] = UInt8(seed >> 24) } }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(dots) as CFData)!,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
}

/// #3519: the pictures of a page for the iPhone, with made-up dots and a clock that only the naps move.
@MainActor final class WebDevicePictureTests: XCTestCase {
    private var page = WebDeviceFakePage()

    override func setUp() async throws { page = WebDeviceFakePage() }

    private func word(_ answer: WebDeviceLooks.Answer) -> String {
        switch answer {
        case .picture(let p): p.form == .png ? "png" : "jpeg"
        case .same: "same"
        case .ended: "ended"
        case .noAnswer: "no answer"
        }
    }
    private func picture(_ answer: WebDeviceLooks.Answer, line: UInt = #line) throws -> WebDevicePicture {
        guard case .picture(let p) = answer else { XCTFail(word(answer), line: line); throw CocoaError(.featureUnsupported) }
        return p
    }
    private func until(_ what: String, line: UInt = #line, _ met: @MainActor () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !met(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(met(), "never: \(what)", line: line)
    }

    /// #3520: every picture of the document that is there counts, and none of another one, of another device or of no picture.
    func testAPictureIsKnownByItsDocument() async throws {
        func document(_ number: UInt32, _ device: String = "n-phone") -> Int? {
            page.looks.document(of: number, "w-1", device: device, in: ObjectIdentifier(page.view), document: page.document)
        }
        XCTAssertTrue(document(1) == nil)
        let first = try picture(await page.look()).number
        page.shade = 2
        let second = try picture(await page.look(after: first)).number
        XCTAssertEqual([document(first), document(second)], [0, 0])
        XCTAssertTrue(document(second + 1) == nil && document(0) == nil && document(first, "n-other") == nil)
        page.document = 1
        XCTAssertTrue(document(second) == nil, "before its picture was sent")
        page.shade = 3
        let third = try picture(await page.look(after: second)).number
        XCTAssertEqual(document(third), 1)
        XCTAssertTrue(document(second) == nil && document(first) == nil)
    }

    /// #3672.
    func testHowThePageStoodIsKeptForTheLastPictures() async throws {
        func stood(_ number: UInt32, _ device: String = "n-phone") -> WebDeviceStood? {
            page.looks.stood(in: number, "w-1", device: device, of: ObjectIdentifier(page.view), document: page.document)
        }
        (page.acts, page.scroll) = (3, CGPoint(x: 0, y: 40))
        let first = try picture(await page.look()).number, sharp = try picture(await page.look(after: first)).number
        XCTAssertEqual(stood(first), WebDeviceStood(view: CGSize(width: 20, height: 10), zoom: 1, scroll: CGPoint(x: 0, y: 40), acts: 3, scrolls: 0))
        XCTAssertTrue(stood(first, "n-other") == nil && stood(sharp + 1) == nil)

        // An agent did something that nobody can see: there is no new picture, so the one the iPhone has is as good as new.
        page.acts = 5
        let same = await page.look(after: sharp)
        XCTAssertEqual(word(same), "same")
        XCTAssertEqual([stood(first)?.acts, stood(sharp)?.acts], [3, 5])

        // #3681: nor can anybody see a scroll that moved nothing. The looks while it is on its way know no count.
        let drawn = page.draws.count
        page.scrolls = nil
        page.atDraw = { if $0 == drawn + 3 { self.page.scrolls = 1 } }
        let still = await page.look(after: sharp)
        XCTAssertEqual(word(still), "same")
        XCTAssertEqual([stood(first)?.scrolls, stood(sharp)?.scrolls], [0, 1])
        page.atDraw = { _ in }

        // The same dots at another zoom are another picture.
        page.zoom = 1.25
        var last = try picture(await page.look(after: sharp)).number, sent = [last]
        XCTAssertEqual(stood(last)?.zoom, 1.25)
        page.acts = nil
        for shade in 2...20 {
            page.shade = shade
            last = try picture(await page.look(after: last)).number
            sent.append(last)
        }
        XCTAssertTrue(stood(last).map { $0.acts == nil } == true, "an agent acted right then")
        XCTAssertEqual(sent.filter { stood($0) != nil }, Array(sent.suffix(WebDeviceLooks.standsMost)))
        let oldest = page.looks.document(of: first, "w-1", device: "n-phone", in: ObjectIdentifier(page.view), document: 0)
        XCTAssertEqual(oldest, 0, "its document is known for longer")

        page.document = 1
        page.shade = 30
        let other = try picture(await page.look(after: last)).number
        XCTAssertTrue(stood(other) != nil && stood(last) == nil)
    }

    func testAJpegThenOnePngThenTheSame() async throws {
        let first = try picture(await page.look())
        XCTAssertEqual(first.form, .jpeg)
        XCTAssertEqual(page.passed, .zero, "at once")
        XCTAssertEqual(first.bytes.prefix(2), Data([0xff, 0xd8]))
        let sharp = try picture(await page.look(after: first.number))
        XCTAssertEqual(sharp.form, .png)
        XCTAssertEqual(page.passed, .milliseconds(500), "it stood still for half a second")
        XCTAssertEqual(sharp.bytes.prefix(4), Data([0x89, 0x50, 0x4e, 0x47]))
        XCTAssertNotEqual(sharp.number, first.number)
        XCTAssertEqual([sharp.width, sharp.height, Int(sharp.scale)], [40, 20, 2])
        let before = page.draws.count, last = await page.look(after: sharp.number)
        XCTAssertEqual(word(last), "same")
        XCTAssertEqual(page.passed, .milliseconds(20_500))
        XCTAssertEqual(page.draws.count - before, 79, "4 a second")
    }

    func testAChangeIsSentAsAJpegAgain() async throws {
        let first = try picture(await page.look()), sharp = try picture(await page.look(after: first.number)), n = page.draws.count
        page.atDraw = { if $0 == n + 3 { self.page.shade = 2 } }
        let other = try picture(await page.look(after: sharp.number))
        XCTAssertEqual(other.form, .jpeg)
        XCTAssertEqual(page.draws.count, n + 3)
        page.scroll = CGPoint(x: 0, y: 40)   // the same dots elsewhere on the page
        let moved = try picture(await page.look(after: other.number))
        XCTAssertEqual(moved.scroll.y, 40)
        XCTAssertEqual(moved.page, first.page)
        page.document = 1
        let new = try picture(await page.look(after: moved.number))
        XCTAssertNotEqual(new.page, first.page, "another document")
        XCTAssertEqual(Set([first.number, sharp.number, other.number, moved.number, new.number]).count, 5)
    }

    /// A device that lost its picture, or has one of an earlier run of Prosper, gets one at once.
    func testANumberThatIsNotTheLastOneGetsAPicture() async throws {
        let first = try picture(await page.look(after: 7)), again = try picture(await page.look(after: first.number &+ 5)), none = try picture(await page.look())
        XCTAssertEqual(Set([first.number, again.number, none.number]).count, 3)
        XCTAssertEqual(WebDeviceLooks.next(6, not: 7), 8)
        XCTAssertEqual(WebDeviceLooks.next(.max, not: 1), 2, "never 0")
    }

    /// A page that always changes, and a phone on a fast network.
    func testNeverMoreThanFourLooksASecond() async throws {
        page.atDraw = { self.page.shade = $0 }
        var number: UInt32 = 0
        for _ in 0..<6 { number = try picture(await page.look(after: number)).number }
        XCTAssertEqual(page.draws, (0..<6).map { .milliseconds(250 * $0) })
    }

    func testALookRightAfterACommand() async throws {
        let first = try picture(await page.look()), sharp = try picture(await page.look(after: first.number)), from = page.passed
        var at: Duration?
        page.atNap = { _ in
            guard at == nil, self.page.passed - from > .seconds(8) else { return }
            at = self.page.passed
            self.page.shade = 3
            self.page.looks.acted("w-1")
            self.page.looks.acted("w-2")   // nobody looks at that one
        }
        let answer = await page.look(after: sharp.number)
        XCTAssertEqual(word(answer), "jpeg")
        XCTAssertEqual(page.draws.last, try XCTUnwrap(at), "no wait before it")
    }

    func testTheLimitOfAPicture() async throws {
        page.makes = { WebDeviceFakePage.image($0, width: 300, height: 300, noise: true) }
        let drawn = try await page.draw(.now).get(), dots = try XCTUnwrap(WebDeviceDots(drawn))
        let png = try XCTUnwrap(dots.png()), jpeg = try XCTUnwrap(dots.jpeg())
        XCTAssertLessThan(jpeg.count, png.count)
        XCTAssertEqual(WebDeviceDots.mostBytes, 4 << 20)
        page.looks.most = jpeg.count
        let first = try picture(await page.look())
        XCTAssertEqual(first.bytes.count, jpeg.count)
        let second = await page.look(after: first.number)
        XCTAssertEqual(word(second), "same", "the PNG is too large, and the JPEG is there already")
        page.looks.most = jpeg.count - 1
        let worse = try picture(await page.look())
        XCTAssertEqual(worse.form, .jpeg)
        XCTAssertLessThan(worse.bytes.count, jpeg.count, "a smaller quality")
        page.looks.most = 10
        let none = await page.look()
        XCTAssertEqual(word(none), "no answer")
    }

    func testOneDrawingForTwoDevicesAndTheNewerRequestOfOneEndsTheOlder() async throws {
        let first = try picture(await page.look("n-a")), sharp = try picture(await page.look("n-a", after: first.number)), n = page.draws.count
        let other = try picture(await page.look("n-b")), otherSharp = other.form == .png ? other : try picture(await page.look("n-b", after: other.number))
        page.atNap = { _ in }
        var held = false
        page.looks.nap = { _ in while !held, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
        let a = Task { await self.page.look("n-a", after: sharp.number) }, b = Task { await self.page.look("n-b", after: otherSharp.number) }
        await until("both wait") { self.page.looks.waiting == 2 }
        let newer = Task { await self.page.look("n-a", after: sharp.number) }
        let older = await a.value
        XCTAssertEqual(word(older), "same")
        XCTAssertEqual(page.looks.waiting, 2)
        let before = page.draws.count
        XCTAssertGreaterThan(before, n)
        page.shade = 5
        page.now += .milliseconds(250)
        held = true
        let (x, y) = (try picture(await newer.value), try picture(await b.value))
        XCTAssertEqual(x.bytes, y.bytes)
        XCTAssertNotEqual(x.number, y.number)
        XCTAssertEqual(page.draws.count, before + 1, "one drawing for both")
    }

    /// Asked before each look and after it: nothing that was drawn meanwhile goes out.
    func testWhatNoLongerFitsEndsAndIsNotSent() async throws {
        var fits = true
        page.atDraw = { if $0 == 1 { fits = false } }
        let during = await page.look(fits: { fits })
        XCTAssertEqual(word(during), "ended")
        XCTAssertEqual(page.looks.kept, 0)
        let before = await page.look(fits: { false })
        XCTAssertEqual(word(before), "ended")
        XCTAssertEqual(page.draws.count, 1, "not drawn")
        // While it is packed.
        var asked = 0
        let packed = await page.look(fits: { asked += 1; return asked < 3 })
        XCTAssertEqual(word(packed), "ended")
        XCTAssertEqual(asked, 3, "before the look, after it, and when it was packed")
    }

    func testACallerThatLeavesEndsTheDrawing() async throws {
        let first = try picture(await page.look()), sharp = try picture(await page.look(after: first.number))
        var tells: [Bool] = []
        page.looks.tells = { tells.append($1) }
        page.looks.nap = { _ in while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
        let task = Task { await self.page.look(after: sharp.number) }
        await until("it waits") { self.page.looks.waiting == 1 }
        task.cancel()
        let answer = await task.value
        XCTAssertEqual(word(answer), "ended")
        XCTAssertEqual(tells, [true, false])
        let n = page.draws.count
        page.now += .seconds(5)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(page.draws.count, n, "nobody waits: nothing is drawn")
        XCTAssertEqual(page.looks.waiting, 0)
    }

    func testAPageThatIsNotDrawn() async throws {
        page.failure = .unresponsive
        let slow = await page.look()
        XCTAssertEqual(word(slow), "no answer")
        XCTAssertEqual(page.draws.count, 1)
        page.failure = .stale
        let from = page.passed, never = await page.look()
        XCTAssertEqual(word(never), "no answer")
        XCTAssertEqual(page.passed - from, .seconds(5))
        // Another page just came: the next look has it.
        let n = page.draws.count
        page.atDraw = { self.page.failure = $0 < n + 3 ? .stale : nil }
        let then = await page.look()
        XCTAssertEqual(word(then), "jpeg")
    }

    /// 60 s after the last request nothing of a picture is known any more.
    func testWhatIsKeptGoes() async throws {
        let first = try picture(await page.look()), sharp = try picture(await page.look(after: first.number))
        XCTAssertEqual(page.looks.kept, 1)
        page.now += .seconds(59)
        let same = await page.look(after: sharp.number)
        XCTAssertEqual(word(same), "same", "59 s later it is still known")
        page.now += .seconds(60)
        let again = await page.look(after: sharp.number)
        XCTAssertEqual(word(again), "jpeg")
        page.now += .seconds(60)
        _ = await page.look("n-b", block: "w-2")
        XCTAssertEqual(page.looks.kept, 1, "only the new one")
    }

    func testNoPictureIsLargerThanTheLongestSide() throws {
        func dots(_ width: Int, _ height: Int) throws -> WebDeviceDots {
            try XCTUnwrap(WebDeviceDots(WebDeviceDrawn(WebDeviceFakePage.image(1, width: width, height: height), view: CGSize(width: 1000, height: 500), of: ObjectIdentifier(page))))
        }
        let large = try dots(3136, 1568)
        XCTAssertEqual([large.width, large.height], [1568, 784])
        XCTAssertEqual(large.scale, 1.568, accuracy: 0.0001)
        let small = try dots(1000, 500)
        XCTAssertEqual([small.width, small.height], [1000, 500])
    }

    /// Condition 23.
    func testNothingOfItIsWrittenOrLogged() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: app.appendingPathComponent("Sources/ProsperWebBlock/WebDevicePicture.swift"), encoding: .utf8)
        for word in ["write(", "FileManager", "FileHandle", "URL(", "WebPictures", ".keep(", "note(", ".log", "print(", "Logger"] { XCTAssertFalse(text.contains(word), word) }
    }

    /// The bytes of docs/protocol/remote-frames.md.
    func testTheHead() {
        let picture = WebDevicePicture(number: 7, form: .png, width: 1568, height: 980, scale: 1.25, scroll: CGPoint(x: 0, y: -2), page: 3, bytes: Data([0xaa, 0xbb]))
        let hex = picture.payload.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hex, "01000000070200000620000003d40001400000000000fffffffe00000003aabb")
        XCTAssertEqual(picture.payload.count, WebDevicePicture.headSize + 2)
        let odd = WebDevicePicture(number: 1, form: .jpeg, width: 1, height: 1, scale: .nan, scroll: CGPoint(x: CGFloat.infinity, y: 1e30), page: 1, bytes: Data())
        XCTAssertEqual(odd.payload.count, WebDevicePicture.headSize, "no number of a page is too large for it")
        XCTAssertEqual("\(picture)", "WebDevicePicture(width: 1568, height: 980, bytes: 2)")
        var text = ""
        dump(picture, to: &text)
        XCTAssertFalse(text.contains("scroll") || text.contains("170"), text)
    }
}

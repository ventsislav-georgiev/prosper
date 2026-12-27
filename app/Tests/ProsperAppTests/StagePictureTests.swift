import CoreGraphics
import Darwin
import Foundation
import ImageIO
@testable import ProsperAppStageCore
import XCTest

/// #3109: a picture of one window in the helper, its covers and its way to Prosper. Every image, window, program and display is
/// made up: nothing here captures.
final class StagePictureTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let app = StageAppID(pid: 100, started: 1000)
    private var hand: StageHand { StageHand(app: app, window: 1000, rect: Rig.inside) }
    private var ask: StageRequest { .picture(hand, .nothing) }

    /// One app with one window on the invisible display, and its start over.
    private func rig(_ change: (inout StageServerLimits) -> Void = { _ in }, _ state: (inout StageFakeRunner.State) -> Void = { _ in }) throws -> Rig {
        var world = StageFakeRunner.State()
        state(&world)
        let rig = try Rig(world) { $0.apps.settle = 0; change(&$0) }
        rig.open()
        return rig
    }
    private func cover(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> StageCover { StageCover(x: x, y: y, width: width, height: height)! }
    private func picture(_ a: StageAnswer?, line: UInt = #line) throws -> StagePicture {
        guard case .picture(let p)? = a else { XCTFail("\(String(describing: a))", line: line); throw XCTSkip("no picture") }
        return p
    }

    /// What a decoded picture shows: every pixel is the light grey of the made-up image or the black of a cover.
    private func black(_ picture: StagePicture, line: UInt = #line) throws -> Set<[Int]> {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(picture.png as CFData, nil), line: line)
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.png", line: line)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), line: line), width = image.width, height = image.height
        XCTAssertEqual([width, height], [picture.width, picture.height], line: line)
        var bytes = [UInt8](repeating: 1, count: width * height * 4)
        try bytes.withUnsafeMutableBytes {
            let page = try XCTUnwrap(CGContext(data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), line: line)
            page.setBlendMode(.copy)
            page.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var found: Set<[Int]> = [], others = 0
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                switch (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]) {
                case (0, 0, 0, 255): found.insert([x, y])
                case (200, 200, 200, 255): break
                default: others += 1
                }
            }
        }
        XCTAssertEqual(others, 0, "neither the image nor a cover", line: line)
        return found
    }
    private func box(_ xs: Range<Int>, _ ys: Range<Int>) -> Set<[Int]> { Set(ys.flatMap { y in xs.map { [$0, y] } }) }

    private let small = StageRect(x: 5, y: 5, width: 40, height: 30)!
    private func paint(_ covers: StageCovers, scale: Double = 1, width: Int = 40, height: Int = 30) throws -> StageAnswer {
        let image = try XCTUnwrap(StageFakeRunner.image(width: width, height: height))
        return StagePainter.answer(StageTaken(image, scale: scale), of: small, covers, most: StageWire.mostPicture)
    }

    // MARK: Covers

    func testCoversAreRoundedOutwardsToWholePixels() throws {
        let covers = StageCovers.places([cover(10.5, 5.25, 4.2, 3.3)])
        XCTAssertEqual(try black(picture(paint(covers))), box(10..<15, 5..<9))
        let two = try picture(paint(covers, scale: 2, width: 80, height: 60))
        XCTAssertEqual([two.width, two.height, two.scale], [80, 60, 2])
        XCTAssertEqual(try black(two), box(21..<30, 10..<18))
        XCTAssertEqual(try black(picture(paint(.places([cover(3, 4, 5, 6)])))), box(3..<8, 4..<10), "whole ones stay as they are")
        XCTAssertEqual(try black(picture(paint(.places([cover(3.99, 0, 0.001, 1), cover(20, 20, 1, 1)])))), box(3..<4, 0..<1).union(box(20..<21, 20..<21)), "a thin one is a pixel, and all are painted")
        XCTAssertEqual(try black(picture(paint(.nothing))), [])
    }

    func testACoverPastTheEdgeIsClipped() throws {
        XCTAssertEqual(try black(picture(paint(.places([cover(-5, -5, 10.5, 6), cover(35.5, 28, 100, 1_000_000)])))), box(0..<6, 0..<1).union(box(35..<40, 28..<30)))
        XCTAssertEqual(try black(picture(paint(.places([cover(-1, -1, 100, 100)])))).count, 40 * 30)
    }

    func testWhichCoversAreRefused() throws {
        func why(_ covers: StageCovers) -> StageRefusal? { StageRequest.picture(StageHand(app: app, window: 1, rect: small), covers).refusal }
        let good = cover(0, 0, 1, 1)
        XCTAssertNil(why(.nothing))
        XCTAssertNil(why(.places(Array(repeating: good, count: 64))))
        XCTAssertEqual(why(.places(Array(repeating: good, count: 65))), .badCovers)
        XCTAssertEqual(why(.places([])), .badCovers, "nothing to cover is said with a word of its own")
        for outside in [cover(40, 0, 5, 5), cover(-5, 0, 5, 5), cover(0, 30, 5, 5), cover(0, -3, 5, 3)] {
            XCTAssertEqual(why(.places([good, outside])), .badCovers, "\(outside)")
            XCTAssertEqual(try paint(.places([good, outside])), .refused(.wrongPicture), "and the painter leaves none out either")
        }
        XCTAssertNil(StageCover(x: .nan, y: 0, width: 1, height: 1))
        XCTAssertNil(StageCover(x: 0, y: 0, width: 0, height: 1))
    }

    func testAPictureOfAnotherSizeIsRefusedWhateverTheCovers() throws {
        for covers in [.nothing, .places([cover(1, 1, 1, 1)])] as [StageCovers] {
            for (width, height) in [(39, 30), (41, 30), (40, 29), (40, 31), (80, 60)] { XCTAssertEqual(try paint(covers, width: width, height: height), .refused(.wrongPicture), "\(width) x \(height)") }
            XCTAssertEqual(try paint(covers, scale: 2, width: 80, height: 59), .refused(.wrongPicture))
            for scale in [0, 1.5, 5, -1, .nan] as [Double] { XCTAssertEqual(try paint(covers, scale: scale, width: 60, height: 45), .refused(.wrongPicture), "scale \(scale)") }
        }
        let taken = StageTaken(try XCTUnwrap(StageFakeRunner.image(width: 40, height: 30)), scale: 1)
        _ = StagePainter.answer(taken, of: small, .nothing, most: 1_000_000)
        XCTAssertTrue(taken.take() == nil, "the uncovered image is let go of")
    }

    func testAPrintedPictureShowsItsSizeOnly() {
        let p = StagePicture(png: Data("secret".utf8), width: 3, height: 4, scale: 1)!
        for text in ["\(p)", String(reflecting: p), "\(StageAnswer.picture(p))"] { XCTAssertTrue(text.contains("a picture of 3 x 4"), text) }
        XCTAssertEqual(Mirror(reflecting: p).children.count, 0)
    }

    // MARK: Which window

    func testAPictureOfAWindow() throws {
        let rig = try rig()
        let one = try picture(rig.ask(1, .picture(hand, .places([cover(1, 2, 3, 4)]))))
        XCTAssertEqual([one.width, one.height, one.scale], [800, 600, 1])
        XCTAssertEqual(try black(one), box(1..<4, 2..<6))
        rig.runner.change { $0.scale = 2 }
        let two = try picture(rig.ask(2, ask))
        XCTAssertEqual([two.width, two.height, two.scale], [1600, 1200, 2])
        rig.runner.change { $0.wider = 1 }
        XCTAssertEqual(rig.ask(3, ask), .refused(.wrongPicture))
        XCTAssertEqual(rig.ask(4, .picture(hand, .places([]))), .refused(.badCovers))
        XCTAssertEqual(rig.runner.asked("capture"), Array(repeating: "capture 1000", count: 3))
    }

    private func change(_ rect: StageRect) -> @Sendable (inout StageFakeRunner.State) -> Void {
        { $0.fixed = [1000]; $0.windows = $0.windows.map { $0.id == 1000 ? StageListed(id: 1000, pid: 100, layer: 0, rect: rect) : $0 } }
    }
    private struct Row { let what: String, why: StageRefusal, world: @Sendable (inout StageFakeRunner.State) -> Void }
    /// What makes a picture impossible, before the capture or during it.
    private var rows: [Row] {
        [Row(what: "gone", why: .noWindow) { $0.windows = [] }, Row(what: "another program's", why: .notOurs) { $0.windows = [StageListed(id: 1000, pid: 90, layer: 0, rect: Rig.inside)] },
         Row(what: "another program's, says the system", why: .notOurs) { $0.owners = [1000: 90] },
         Row(what: "on the main display", why: .notInside, world: change(Rig.home)), Row(what: "half on it", why: .notInside, world: change(StageRect(x: 1328, y: 50, width: 800, height: 600)!)),
         Row(what: "larger", why: .moved, world: change(StageRect(x: 1788, y: 50, width: 801, height: 600)!)), Row(what: "smaller", why: .moved, world: change(StageRect(x: 1788, y: 50, width: 800, height: 599)!))]
    }

    func testNoCaptureOfAWindowThatIsNotRight() throws {
        for row in rows + [Row(what: "no right", why: .cannotSee) { $0.mayCapture = false }] {
            let rig = try rig()
            rig.runner.change(row.world)
            XCTAssertEqual(rig.ask(1, ask), .refused(row.why), row.what)
            XCTAssertEqual(rig.runner.asked("capture"), [], row.what)
        }
        let rig = try rig({ _ in }) { $0.windows = [StageListed(id: 5, pid: 90, layer: 0, rect: Rig.inside)] }
        XCTAssertEqual(rig.ask(1, .picture(StageHand(app: app, window: 5, rect: Rig.inside), .nothing)), .refused(.notOurs), "a foreign window on our display")
        XCTAssertEqual(rig.ask(2, .picture(StageHand(app: StageAppID(pid: 90, started: 900), window: 5, rect: Rig.inside), .nothing)), .refused(.notOurs), "nor by its own name")
        XCTAssertEqual(rig.runner.asked("capture"), [])
        rig.runner.change(change(StageRect(x: 1800, y: 60, width: 800, height: 600)!))
        _ = try picture(rig.ask(3, ask))   // it only moved
        rig.maker.mark(locked: true)
        rig.heard("away") { $0 == .away(true) }
        XCTAssertEqual(rig.ask(4, ask), .refused(.away))
    }

    func testAWindowThatChangesDuringTheCapture() throws {
        for row in rows + [Row(what: "macOS gives none", why: .noPicture) { $0.givesPicture = false }] {
            let rig = try waiting()
            rig.runner.change(row.world)
            rig.runner.answerCapture()
            XCTAssertEqual(rig.hearWord(), .answer(1, .refused(row.why)), row.what)
        }
        let rig = try waiting()
        rig.runner.change(change(StageRect(x: 1800, y: 60, width: 800, height: 600)!))
        rig.runner.answerCapture()
        guard case .answer(1, .picture)? = rig.hearWord() else { return XCTFail("it only moved") }
    }

    /// The person may be using the first, and the second is on its way out.
    func testNoPictureOfAPausedAppNorOfOneThatIsAskedToQuit() throws {
        let one = try rig { $0.apps.after = 60 }
        click(one)
        for isPaused in [false, true] {
            one.runner.change { $0.front = 100 }
            one.heard("in front") { $0 == .tookFront(app, isPaused: isPaused) }
            one.runner.change { $0.front = 90 }
            let before = one.runner.frontQuestions
            if !isPaused { one.until("two looks") { one.runner.frontQuestions >= before + 2 } }   // nobody looks during the pause
        }
        XCTAssertEqual(one.ask(1, ask), .refused(.paused))
        XCTAssertEqual(one.ask(2, .resume(app)), .done(0))
        _ = try picture(one.ask(3, ask))
        let two = try rig({ $0.apps.quit = 60 }) { $0.quits = false }
        two.say(.request(1, .quit(app)))
        XCTAssertEqual(two.ask(2, ask), .refused(.busy))
    }

    // MARK: Time

    /// A capture that has begun and does not come back by itself.
    private func waiting(_ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try rig(change) { $0.capturesAtOnce = false }
        rig.say(.request(1, ask))
        rig.until("the capture") { !rig.runner.asked("capture").isEmpty }
        return rig
    }

    func testACaptureThatComesTooLateIsDropped() throws {
        let rig = try waiting { $0.apps.picture = 0.2 }
        XCTAssertEqual(rig.ask(2, ask), .refused(.busy), "one at a time")
        XCTAssertEqual(rig.hearWord(), .answer(1, .refused(.tooSlow)))
        XCTAssertTrue(rig.runner.answerCapture())
        XCTAssertNil(rig.hearWord(0.4), "the late one")
        rig.runner.change { $0.capturesAtOnce = true }
        _ = try picture(rig.ask(3, ask))
    }

    func testACaptureThatNeverComesDoesNotStopTheNext() throws {
        let rig = try waiting { $0.apps.picture = 0.1 }
        XCTAssertEqual(rig.hearWord(), .answer(1, .refused(.tooSlow)))
        rig.runner.change { $0.capturesAtOnce = true }
        _ = try picture(rig.ask(2, ask))
        rig.runner.answerCapture()
        XCTAssertNil(rig.hearWord(0.2))
    }

    // MARK: Thrown away

    private struct End { let what: String, why: StageRefusal, act: (Rig) -> Void }
    private var ends: [End] {
        [End(what: "quit", why: .notOurs) { [app] in $0.say(.request(9, .quit(app))) },
         End(what: "its end", why: .notOurs) { $0.runner.change(tell: 100) { $0.processes[100] = nil; $0.windows = [] } },
         End(what: "home", why: .notInside) { [app] in $0.say(.request(9, .bringHome(app))) },
         End(what: "lock", why: .away) { $0.maker.mark(locked: true) },
         End(what: "take-over", why: .tookFront) { $0.runner.change { $0.front = 100 } }]
    }
    /// A click just before, so that a take-over is seen.
    private func click(_ rig: Rig) { XCTAssertEqual(rig.ask(8, .input(hand, .click(StagePoint(x: 1, y: 1), clicks: 1))), .done(1)) }

    func testAPictureIsThrownAwayDuringTheCapture() throws {
        for end in ends {
            let rig = try rig({ $0.apps.after = 60 }) { $0.capturesAtOnce = false }
            click(rig)
            rig.say(.request(1, ask))
            rig.until("the capture") { !rig.runner.asked("capture").isEmpty }
            end.act(rig)
            XCTAssertEqual(rig.hearWord(), .answer(1, .refused(end.why)), end.what)
            rig.runner.answerCapture()
            while let more = rig.hearWord(0.1) { if case .answer(1, _) = more { XCTFail("a second answer after \(end.what)") } }
        }
    }

    func testAStopDuringTheCapture() throws {
        let rig = try waiting()
        rig.say(.stop)
        XCTAssertEqual(rig.hearWord(), .stopped)
        rig.runner.answerCapture()
        XCTAssertEqual(rig.exits.wait(5), [.done])
    }

    private func unread(_ pipe: Int32) -> Int32 {
        var n: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(pipe, SOL_SOCKET, SO_NREAD, &n, &size) == 0 ? n : -1
    }
    /// A picture of over a megabyte is on its way, the pipe is full and nobody reads.
    private func writing(_ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try rig({ $0.apps.after = 60; change(&$0) }) { $0.isNoisy = true }
        click(rig)
        rig.say(.request(1, ask))
        rig.until("a full pipe") { unread(rig.pipe) > 30_000 }
        return rig
    }

    func testAPictureIsThrownAwayOnItsWay() throws {
        for end in ends {
            let rig = try writing()
            end.act(rig)
            usleep(100_000)   // nothing of it can be heard before the picture is over
            XCTAssertEqual(rig.hearWord(), .answer(1, .refused(end.why)), end.what)
        }
    }

    /// Nobody has told of its end and no look came: the last byte asks.
    func testTheEndOfTheProgramIsSeenBeforeTheLastByte() throws {
        let rig = try writing { $0.apps.slow = 100 }
        rig.runner.change { $0.processes[100] = nil }
        XCTAssertEqual(rig.hearWord(), .answer(1, .refused(.notOurs)))
    }

    func testAStopWhileAPictureIsOnItsWay() throws {
        let rig = try writing()
        rig.say(.stop)
        usleep(50_000)
        XCTAssertEqual(rig.hearWord(), .answer(1, .refused(.notOurs)))
        XCTAssertEqual(rig.hearWord(), .stopped, "the last word comes behind it")
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertEqual(rig.rect(1000), Rig.home)
    }

    // MARK: A slow reader

    func testOtherRequestsGoOnWhileNobodyReads() throws {
        let rig = try writing()
        rig.say(.request(2, ask))
        rig.say(.request(3, .open(bundle: "/Applications/Other.app", file: nil)))
        rig.until("the other app") { rig.runner.asked("start /Applications/Other.app").count == 1 }
        rig.until("its window") { rig.rect(1010) == Rig.inside }
        guard case .answer(1, .picture(let p))? = rig.hearWord() else { return XCTFail("no picture") }
        XCTAssertGreaterThan(p.png.count, 1_000_000)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(p.png as CFData, nil))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width, 800, "whole")
        XCTAssertEqual(rig.hearWord(), .answer(2, .refused(.busy)), "one picture at a time")
        XCTAssertEqual(rig.hearWord(), .answer(3, .opened(StageAppID(pid: 101, started: 1010), windows: 1)))
        _ = try picture(rig.ask(4, ask))
    }

    func testAReaderThatNeverReadsIsABrokenPipe() throws {
        let rig = try writing { $0.write = 0.3 }
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertEqual(rig.rect(1000), Rig.home, "its windows are home, as when Prosper is gone")
    }

    func testAPictureAboveTheLimitIsRefused() throws {
        let rig = try rig({ $0.apps.pictureBytes = 1000 }) { $0.isNoisy = true }
        XCTAssertEqual(rig.ask(1, ask), .refused(.tooLarge))
    }

    /// Withdrawn before its first byte is out: the frame keeps its form.
    func testAWithdrawnPictureIsStillAFrame() throws {
        let ends = try XCTUnwrap(StagePipe.pair()), chunk = [UInt8](repeating: 0, count: 4096), out = StageOutbox(limit: 10)
        defer { close(ends.prosper); close(ends.helper) }
        while send(ends.helper, chunk, chunk.count, 0) > 0 {}
        XCTAssertTrue(out.send(.answer(5, .picture(StagePicture(png: Data(repeating: 7, count: 9000), width: 3, height: 4, scale: 1)!)), to: ends.helper, at: 0))
        XCTAssertTrue(out.send(.stopped, to: ends.helper, at: 1))
        out.withdraw(.tookFront)
        out.withdraw(.away)   // the first word stays
        while case .bytes = StagePipe.receive(ends.prosper) {}
        XCTAssertTrue(out.push(to: ends.helper, at: 2))
        XCTAssertTrue(out.isEmpty)
        var decoder = StageDecoder()
        decoder.awaitPicture(5)
        while case .bytes(let bytes) = StagePipe.receive(ends.prosper) {
            XCTAssertFalse(bytes.contains(7), "nothing of the picture")
            decoder.push(bytes)
        }
        XCTAssertEqual(try decoder.next(), .answer(5, .refused(.tookFront)))
        XCTAssertEqual(try decoder.next(), .stopped)
    }
}

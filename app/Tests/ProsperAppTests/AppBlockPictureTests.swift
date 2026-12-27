import CoreGraphics
import Darwin
import Foundation
import ImageIO
@testable import ProsperAppBlock
@testable import ProsperAppStageCore
import XCTest

/// #3125: the joined picture of an app and its files. Every program, window and image is made up, every folder is the row's own:
/// nothing here asks Accessibility or captures.
final class AppBlockPictureTests: XCTestCase {
    private typealias Box = CGRect
    private static let app = StageAppID(pid: 100, started: 1000)
    private static let black: [UInt8] = [0, 0, 0, 255], clear: [UInt8] = [0, 0, 0, 0], hidden: [UInt8] = AppPicture.hidden + [255]

    /// The made-up helper: windows in one colour each, painted by the helper's own painter.
    private final class Stage: AppPictureStage, @unchecked Sendable {
        /// From the front to the back.
        var windows: [StageWindow] = []
        var colours: [UInt32: [UInt8]] = [:], scale = 1, more: UInt32 = 0
        /// Before the answer, with the number of the call.
        var onWindows: (Int) async -> Void = { _ in }, onPicture: (Int) async -> Void = { _ in }
        var refuses: (Int, UInt32) -> StageTrouble? = { _, _ in nil }
        var windowsFail: StageTrouble?
        private(set) var looks = 0, asked: [(window: UInt32, covers: StageCovers)] = []

        func windows() async -> StageClient.Reply {
            looks += 1
            await onWindows(looks)
            if let windowsFail { return .failure(windowsFail) }
            return .success(.windows(windows, foreign: 0, more: more))
        }
        func picture(_ hand: StageHand, covers: StageCovers) async -> Result<StagePicture, StageTrouble> {
            asked.append((hand.window, covers))
            await onPicture(asked.count)
            if let no = StageRequest.picture(hand, covers).refusal { return .failure(.refused(no)) }
            if let no = refuses(asked.count, hand.window) { return .failure(no) }
            let width = hand.rect.width * scale, height = hand.rect.height * scale, colour = colours[hand.window] ?? [9, 9, 9]
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let page = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let paint = CGColor(colorSpace: space, components: colour.map { CGFloat($0) / 255 } + [1]) else { return .failure(.stopped) }
            page.setFillColor(paint)
            page.fill(CGRect(x: 0, y: 0, width: width, height: height))
            guard let image = page.makeImage() else { return .failure(.stopped) }
            switch StagePainter.answer(StageTaken(image, scale: Double(scale)), of: hand.rect, covers, most: 10_000_000) {
            case .picture(let picture): return .success(picture)
            case .refused(let why): return .failure(.refused(why))
            default: return .failure(.stopped)
            }
        }
    }

    /// One app with windows that both the made-up program and the made-up helper know.
    private final class World: @unchecked Sendable {
        let tree = MadeUpTree([]), stage = Stage(), folder: URL
        lazy var reader = tree.reader(isElectron: isElectron)
        lazy var pictures = AppPictures(app: AppBlockPictureTests.app, reader: reader, stage: stage, files: AppPictureFolder(folder, write: write))
        var isElectron = false, write: AppPictureFolder.Write = { Darwin.write($0, $1, $2) }

        init(_ folder: URL) {
            self.folder = folder
            tree.app.lists[.windows] = []
        }
        /// In front of those before. `isKnown` false: only the helper has it, as a menu.
        @discardableResult func add(_ id: UInt32, _ x: Int, _ y: Int, _ width: Int, _ height: Int, _ colour: [UInt8], isKnown: Bool = true, _ children: [MadeUpElement] = []) -> MadeUpElement {
            stage.windows.insert(StageWindow(id: id, app: AppBlockPictureTests.app, rect: StageRect(x: x, y: y, width: width, height: height)!, isInside: true, stays: false), at: 0)
            stage.colours[id] = colour
            let window = MadeUpElement("AXWindow", "Secret plans", box: CGRect(x: x, y: y, width: width, height: height), children)
            window.id = id
            if isKnown { tree.app.lists[.windows]?.append(window) }
            return window
        }
        func place(_ id: UInt32, x: Int? = nil, y: Int? = nil, width: Int? = nil, isInside: Bool = true) {
            guard let i = stage.windows.firstIndex(where: { $0.id == id }) else { return }
            let old = stage.windows[i].rect, rect = StageRect(x: x ?? old.x, y: y ?? old.y, width: width ?? old.width, height: old.height)!
            stage.windows[i] = StageWindow(id: id, app: stage.windows[i].app, rect: rect, isInside: isInside, stays: false)
            guard let window = tree.app.lists[.windows]?.first(where: { $0.id == id }) else { return }
            window.facts.box = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            for child in window.lists[.children] ?? [] { child.facts.box = child.facts.box?.offsetBy(dx: CGFloat(rect.x - old.x), dy: CGFloat(rect.y - old.y)) }
        }
        func remove(_ id: UInt32) {
            stage.windows.removeAll { $0.id == id }
            tree.app.lists[.windows]?.removeAll { $0.id == id }
        }
        var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    }

    private func world(_ name: String = #function) -> World { World(tempDir(name).appendingPathComponent("pictures")) }
    private func field(_ x: Double, _ y: Double, _ width: Double = 5, _ height: Double = 4) -> MadeUpElement {
        MadeUpElement("AXTextField", subrole: AppFacts.secret, box: CGRect(x: x, y: y, width: width, height: height))
    }
    private static func odd(_ failure: AppAskFailure) -> MadeUpElement {
        let odd = MadeUpElement("AXButton")
        odd.failure = failure
        return odd
    }
    private func why(_ world: World) async -> AppPictureFailure? {
        do { _ = try await world.pictures.take(); return nil } catch { return error }
    }

    /// What a decoded picture shows at a pixel.
    private struct Pixels {
        let bytes: [UInt8], width: Int, height: Int
        subscript(x: Int, y: Int) -> [UInt8] {
            let i = (y * width + x) * 4
            return x >= 0 && x < width && y >= 0 && i + 4 <= bytes.count ? Array(bytes[i..<i + 4]) : []
        }
        func count(_ colour: [UInt8]) -> Int { stride(from: 0, to: bytes.count, by: 4).filter { Array(bytes[$0..<$0 + 4]) == colour }.count }
    }
    private func pixels(_ picture: AppPicture, line: UInt = #line) throws -> Pixels {
        XCTAssertEqual(try Data(contentsOf: picture.file), picture.png, line: line)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(picture.png as CFData, nil), line: line), image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), line: line)
        XCTAssertEqual([image.width, image.height], [picture.width, picture.height], line: line)
        var bytes = [UInt8](repeating: 1, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes {
            let page = try XCTUnwrap(CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), line: line)
            page.setBlendMode(.copy)
            page.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Pixels(bytes: bytes, width: image.width, height: image.height)
    }
    private let red: [UInt8] = [200, 0, 0], green: [UInt8] = [0, 200, 0]

    // MARK: which windows and places

    func testTwoWindowsAtTheirPlacesWithTheirFieldsCovered() async throws {
        for scale in [1, 2] {
            let world = world()
            world.stage.scale = scale
            world.add(1, 100, 200, 40, 30, red, [field(110, 210), field(300, 900)])   // the second is scrolled out of the window
            world.add(2, 150, 210, 20, 10, green)
            let picture = try await world.pictures.take(), seen = try pixels(picture)
            XCTAssertEqual([picture.width, picture.height, picture.scale], [70 * scale, 30 * scale, scale])
            XCTAssertEqual(picture.windows.map(\.hand.window), [1, 2])
            XCTAssertEqual(picture.windows.map(\.box), [Box(x: 0, y: 0, width: 40, height: 30), Box(x: 50, y: 10, width: 20, height: 10)])
            XCTAssertEqual(picture.windows.map(\.window), [1, 2], "the numbers of AppReader")
            XCTAssertEqual(picture.left, [])
            XCTAssertEqual(world.stage.asked.map(\.window), [1, 2], "from the back to the front")
            XCTAssertEqual(world.stage.asked.map(\.covers), [.places([StageCover(x: 9, y: 9, width: 7, height: 6)!]), .nothing])
            XCTAssertEqual(seen[8 * scale, 9 * scale], red + [255])
            XCTAssertEqual(seen[9 * scale, 9 * scale], Self.black)
            XCTAssertEqual(seen[16 * scale - 1, 15 * scale - 1], Self.black)
            XCTAssertEqual(seen[16 * scale, 15 * scale], red + [255])
            XCTAssertEqual(seen.count(Self.black), 42 * scale * scale)
            XCTAssertEqual(seen[45 * scale, 5 * scale], Self.clear, "nothing between them")
            XCTAssertEqual(seen[50 * scale, 10 * scale], green + [255])
            XCTAssertEqual(seen[50 * scale, 10 * scale - 1], Self.clear)
        }
    }

    func testTheUpperWindowHidesTheOther() async throws {
        for isRedAbove in [true, false] {
            let world = world()
            if isRedAbove { world.add(2, 110, 110, 20, 20, green); world.add(1, 100, 100, 20, 20, red) } else { world.add(1, 100, 100, 20, 20, red); world.add(2, 110, 110, 20, 20, green) }
            let seen = try pixels(try await world.pictures.take())
            XCTAssertEqual(seen[15, 15], (isRedAbove ? red : green) + [255])
            XCTAssertEqual(seen[5, 5], red + [255])
            XCTAssertEqual(seen[25, 25], green + [255])
        }
    }

    func testAMenuIsLeftOutAndItsAreaPaintedOver() async throws {
        let world = world()
        world.add(1, 100, 100, 40, 40, red)
        world.add(2, 110, 110, 10, 10, green, isKnown: false)
        let picture = try await world.pictures.take(), seen = try pixels(picture)
        XCTAssertEqual(picture.left, [.init(id: 2, window: nil, reason: .unknown, box: Box(x: 10, y: 10, width: 10, height: 10))])
        XCTAssertEqual(world.stage.asked.map(\.window), [1])
        XCTAssertEqual(seen[10, 10], Self.hidden)
        XCTAssertEqual(seen.count(Self.hidden), 100)
        XCTAssertEqual(seen[9, 10], red + [255])
    }

    func testALeftOutWindowBehindIsHiddenByTheOneAbove() async throws {
        let world = world()
        world.add(2, 100, 100, 20, 20, green, isKnown: false)
        world.add(1, 110, 100, 20, 20, red)
        let seen = try pixels(try await world.pictures.take())
        XCTAssertEqual(seen[5, 5], Self.hidden)
        XCTAssertEqual(seen[15, 5], red + [255])
    }

    /// Each makes window 1 one that is not shown; window 2 is shown all the same.
    func testOneWindowThatCannotBeShownLeavesTheOther() async throws {
        let cases: [(String, AppPictureReason, (World, MadeUpElement) -> Void)] = [
            ("an element that cannot be read", .cannotCheck, { $1.lists[.children]?.append(Self.odd(.unread)) }),
            ("one that is gone", .cannotCheck, { $1.lists[.children]?.append(Self.odd(.gone)) }),
            ("one that hangs", .cannotCheck, { $1.lists[.children]?.append(MadeUpElement("AXGroup", nil, [Self.odd(.unresponsive)])) }),
            ("a field without a place", .cannotCheck, { $1.lists[.children]?.append(MadeUpElement("AXTextField", subrole: AppFacts.secret, box: nil)) }),
            ("a field without a size", .cannotCheck, { [self] in $1.lists[.children]?.append(field(110, 110, 0, 4)) }),
            ("another size than the helper says", .cannotCheck, { $1.facts.box?.size.width += 1 }),
            ("a second element for it", .cannotCheck, { world, _ in
                let twin = MadeUpElement("AXWindow", box: CGRect(x: 100, y: 100, width: 40, height: 40))
                twin.id = 1
                world.tree.app.lists[.windows]?.append(twin)
            }),
            ("a sheet", .sheet, { $1.lists[.children]?.append(MadeUpElement("AXSheet", box: CGRect(x: 105, y: 105, width: 10, height: 10))) }),
            ("not on our display", .notInside, { world, _ in world.place(1, isInside: false) }),
            ("the helper gives none", .noPicture, { world, _ in world.stage.refuses = { $1 == 1 ? .refused(.noPicture) : nil } }),
            ("the helper has another size", .noPicture, { world, _ in world.stage.refuses = { $1 == 1 ? .refused(.wrongPicture) : nil } }),
            ("it is too large", .noPicture, { world, _ in world.stage.refuses = { $1 == 1 ? .refused(.tooLarge) : nil } }),
            ("it takes too long", .noPicture, { world, _ in world.stage.refuses = { $1 == 1 ? .refused(.tooSlow) : nil } }),
        ]
        for (name, reason, change) in cases {
            let world = world(), first = world.add(1, 100, 100, 40, 40, red)
            world.add(2, 200, 100, 10, 10, green)
            change(world, first)
            let picture = try await world.pictures.take(), seen = try pixels(picture)
            XCTAssertEqual(picture.left.map(\.reason), [reason], name)
            XCTAssertEqual(picture.windows.map(\.hand.window), [2], name)
            XCTAssertEqual(seen.count(red + [255]), 0, name)
            XCTAssertEqual(seen.count(green + [255]), 100, name)
            XCTAssertEqual(world.stage.asked.contains { $0.window == 1 }, reason == .noPicture, name)
        }
    }

    func testASheetIsAWindowOfItsOwn() async throws {
        let world = world(), window = world.add(1, 100, 100, 40, 40, red), sheet = MadeUpElement("AXSheet", box: CGRect(x: 110, y: 100, width: 20, height: 20), [field(115, 105)])
        window.lists[.children] = [sheet]
        world.add(2, 110, 100, 20, 20, green, isKnown: false)
        sheet.id = 2
        let picture = try await world.pictures.take(), seen = try pixels(picture)
        XCTAssertEqual(picture.windows.map(\.hand.window), [2])
        XCTAssertEqual(picture.left.map(\.reason), [.sheet])
        XCTAssertEqual(seen[2, 2], Self.hidden)
        XCTAssertEqual(seen[11, 1], green + [255])
        XCTAssertEqual(seen.count(Self.black), 42)
    }

    func test64PlacesAreShownAnd65AreNot() async throws {
        for (count, isShown) in [(64, true), (65, false)] {
            let world = world()
            world.add(1, 0, 0, 400, 40, red, (0..<count).map { field(Double($0) * 6, 10, 2, 2) })
            world.add(2, 500, 0, 10, 10, green)
            let picture = try await world.pictures.take()
            XCTAssertEqual(picture.windows.map(\.hand.window), isShown ? [1, 2] : [2])
            XCTAssertEqual(picture.left.map(\.reason), isShown ? [] : [.tooMany])
        }
    }

    func testNoWindowThatCanBeShown() async throws {
        let world = world()
        world.add(1, 100, 100, 40, 40, red, isKnown: false)
        let why = await why(world)
        XCTAssertEqual(why, .nothing([.init(id: 1, window: nil, reason: .unknown, box: Box(x: 0, y: 0, width: 40, height: 40))]))
        XCTAssertEqual(why?.words.contains("a menu"), true)
        world.remove(1)
        let none = await self.why(world)
        XCTAssertEqual(none, .nothing([]))
        XCTAssertEqual(world.files, [])
    }

    func testWindowsOfAnotherAppAreNotTouched() async throws {
        let world = world()
        world.add(1, 100, 100, 40, 40, red)
        world.stage.windows.insert(StageWindow(id: 7, app: StageAppID(pid: 200, started: 1), rect: StageRect(x: 100, y: 100, width: 90, height: 90)!, isInside: true, stays: false), at: 0)
        world.stage.more = 3
        let picture = try await world.pictures.take()
        XCTAssertEqual([picture.width, picture.left.count, picture.more], [40, 0, 3])
    }

    // MARK: Electron

    func testASleepingElectronProgramIsWokenByThePicture() async throws {
        for wakes in [true, false] {
            let world = world()
            world.isElectron = true
            let window = world.add(1, 100, 100, 60, 40, red), field = field(110, 110)
            world.tree.onManual = { isOn throws(AppAskFailure) in
                if isOn { window.lists[.children] = (wakes ? (0..<40).map { _ in MadeUpElement("AXButton", box: CGRect(x: 101, y: 101, width: 1, height: 1)) } : []) + [field] }
                return true
            }
            if wakes {
                let seen = try pixels(try await world.pictures.take())
                XCTAssertEqual(seen.count(Self.black), 42)
            } else {
                let why = await why(world)
                XCTAssertEqual(why?.words.contains("cannot check"), true, "awake, and still nearly empty")
                XCTAssertEqual(world.stage.asked.count, 0)
            }
            XCTAssertEqual(world.tree.manual, [true])
        }
    }

    // MARK: the second look

    /// What changes between the first two looks, and in how many rounds there is a picture.
    func testWhatChangesBetweenTheLooks() async throws {
        let cases: [(String, Int, (World, MadeUpElement, AppBlockPictureTests) -> Void)] = [
            ("nothing", 1, { _, _, _ in }),
            ("a field appears", 2, { _, window, test in window.lists[.children]?.append(test.field(120, 120)) }),
            ("a field goes", 2, { _, window, _ in window.lists[.children]?.removeFirst() }),
            ("a field moves", 2, { _, window, _ in window.lists[.children]?.first?.facts.box?.origin.x += 3 }),
            ("the window moves", 1, { world, _, _ in world.place(1, x: 107, y: 90) }),
            ("the window grows", 2, { world, _, _ in world.place(1, width: 50) }),
            ("a window opens", 2, { world, _, test in world.add(3, 100, 160, 10, 10, test.green) }),
            ("a window closes", 2, { world, _, _ in world.remove(2) }),
            ("it cannot be read any more", 2, { _, window, _ in window.lists[.children]?.append(Self.odd(.unread)) }),
            ("a sheet opens", 2, { _, window, _ in window.lists[.children]?.append(MadeUpElement("AXSheet")) }),
            ("other words", 1, { _, window, _ in window.lists[.children]?.append(.text("10:42")) }),
            ("the order", 1, { world, _, _ in world.stage.windows.reverse() }),
        ]
        for (name, rounds, change) in cases {
            let world = world(), window = world.add(1, 100, 100, 40, 40, red, [field(110, 110)])
            world.add(2, 200, 100, 10, 10, green)
            world.stage.onWindows = { [self] in if $0 == 2 { change(world, window, self) } }
            let picture = try await world.pictures.take(), seen = try pixels(picture)
            XCTAssertEqual(world.stage.looks, rounds * 2, name)
            XCTAssertEqual(picture.windows.map(\.hand.rect), world.stage.windows.reversed().filter { w in picture.windows.contains { $0.hand.window == w.id } }.map(\.rect), "\(name): as it is now")
            let fields = picture.windows.contains { $0.hand.window == 1 } ? window.lists[.children]?.filter { $0.facts.isSecret }.count ?? 0 : 0
            XCTAssertEqual(seen.count(Self.black), fields * 42, name)
            XCTAssertEqual(world.files, ["picture-1.png"], "\(name): nothing of the first round")
        }
    }

    func testAWindowThatMovedByAPartOfAPointHasTheSamePlaces() async throws {
        let world = world(), window = world.add(1, 100, 100, 40, 40, red, [field(110.3, 110.7)])
        world.stage.onWindows = {
            guard $0 == 2 else { return }
            window.facts.box?.origin.x += 0.1
            window.lists[.children]?.first?.facts.box?.origin.x += 0.1
        }
        _ = try await world.pictures.take()
        XCTAssertEqual(world.stage.looks, 2)
    }

    func testAnAnimationStillGivesAPicture() async throws {
        let world = world(), label = MadeUpElement.text("0")
        world.add(1, 100, 100, 40, 40, red, [label, field(110, 110)])
        world.stage.onWindows = { label.value = .text("\($0)"); label.facts.title = "\($0)" }
        _ = try await world.pictures.take()
        XCTAssertEqual(world.stage.looks, 2)
    }

    func testThreeChangesInARowAreARefusal() async throws {
        let world = world(), window = world.add(1, 100, 100, 40, 40, red, [field(110, 110)])
        world.stage.onWindows = { _ in window.lists[.children]?.first?.facts.box?.origin.x += 2 }
        let why = await why(world)
        XCTAssertEqual(why, .changing)
        XCTAssertEqual(world.stage.looks, 6)
        XCTAssertEqual(world.files, [])
    }

    func testAWindowChangedForTheHelperCountsAsOneTry() async throws {
        for trouble in [StageRefusal.moved, .noWindow, .notInside] {
            let world = world()
            world.add(1, 100, 100, 40, 40, red)
            world.stage.refuses = { number, _ in number < 3 ? .refused(trouble) : nil }
            _ = try await world.pictures.take()
            XCTAssertEqual(world.stage.asked.count, 3, "\(trouble)")
            world.stage.refuses = { _, _ in .refused(trouble) }
            let why = await why(world)
            XCTAssertEqual(why, .changing, "\(trouble)")
            XCTAssertEqual(world.stage.asked.count, 6, "\(trouble)")
        }
    }

    /// One that cannot be read at each first look, and can at each second.
    func testAWindowThatComesAndGoesDoesNotRefuseTheOthers() async throws {
        let world = world(), odd = MadeUpElement("AXButton")
        world.add(1, 100, 100, 40, 40, red, [odd])
        world.add(2, 200, 100, 10, 10, green)
        world.stage.onWindows = { odd.failure = $0 % 2 == 1 ? .unread : nil }
        let picture = try await world.pictures.take()
        XCTAssertEqual(world.stage.looks, 6)
        XCTAssertEqual(picture.windows.map(\.hand.window), [2])
        XCTAssertEqual(picture.left.map(\.reason), [.cannotCheck])
        XCTAssertFalse(world.stage.asked.contains { $0.window == 1 })
    }

    func testTheOtherRefusalsOfTheHelperEndIt() async throws {
        for trouble in [StageTrouble.refused(.cannotSee), .refused(.tookFront), .refused(.paused), .refused(.away), .refused(.busy), .stopped, .tooManyRequests] {
            let world = world()
            world.add(1, 100, 100, 40, 40, red)
            world.stage.refuses = { _, _ in trouble }
            var why = await why(world)
            XCTAssertEqual(why, .refused(trouble))
            XCTAssertEqual(world.stage.asked.count, 1)
            (world.stage.refuses, world.stage.windowsFail) = ({ _, _ in nil }, trouble)
            why = await self.why(world)
            XCTAssertEqual(why, .refused(trouble))
            XCTAssertEqual(world.files, [])
        }
    }

    // MARK: thrown away

    private enum Ending: CaseIterable { case person, quits, ends, closes, cancelled }

    /// At each step there is: the lists, the looks, the pictures and the writing.
    func testEveryEndAtEveryStepThrowsThePictureAway() async throws {
        let reasons: [Ending: AppPictureFailure] = [.person: .over(.person), .quits: .over(.appEnded), .ends: .over(.appEnded), .closes: .over(.closed), .cancelled: .cancelled]
        for ending in Ending.allCases {
            for step in ["windows 1", "look 1", "picture 1", "picture 2", "windows 2", "look 2", "writing"] {
                let world = world(), name = "\(ending) at \(step)"
                world.add(1, 100, 100, 40, 40, red, [field(110, 110)])
                world.add(2, 200, 100, 10, 10, green)
                let task = Held(), isDue = Held()
                let end: @Sendable () -> Void = {
                    guard isDue.once() else { return }
                    switch ending {
                    case .person: world.pictures.end(.person)
                    case .quits: world.pictures.appEnded()
                    case .ends: world.tree.isThere = false; world.stage.refuses = { _, _ in .refused(.notOurs) }
                    case .closes: world.pictures.end(.closed)
                    case .cancelled: task.cancel()
                    }
                }
                world.stage.onWindows = { if step == "windows \($0)" { end() } }
                world.stage.onPicture = { if step == "picture \($0)" { end() } }
                world.tree.beforeFacts = { _ in if step == "look \(world.stage.looks)" { end() } }
                world.write = { if step == "writing" { end() }; return Darwin.write($0, $1, $2) }
                if ending == .ends, step == "writing" { continue }   // nobody can know yet that it has ended: its news comes as `appEnded`
                let pictures = world.pictures, gate = Held()
                let taking = Task { () -> AppPictureFailure? in
                    while !gate.isSet { await Task.yield() }
                    do { _ = try await pictures.take(); return nil } catch { return error as? AppPictureFailure }
                }
                task.hold(taking)
                gate.set()
                let why = await taking.value
                XCTAssertEqual(why, reasons[ending], name)
                XCTAssertTrue(isDue.isSet, name)
                XCTAssertEqual(world.files, [], name)
            }
        }
    }

    private final class Held: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<AppPictureFailure?, Never>?, isOn = false
        var isSet: Bool { lock.withLock { isOn } }
        func set() { lock.withLock { isOn = true } }
        func once() -> Bool { lock.withLock { defer { isOn = true }; return !isOn } }
        func hold(_ new: Task<AppPictureFailure?, Never>) { lock.withLock { task = new } }
        func cancel() { lock.withLock { task }?.cancel() }
    }

    func testAfterATakeOverThereIsNoPictureUntilItIsGivenBack() async throws {
        let world = world()
        world.add(1, 100, 100, 40, 40, red)
        _ = try await world.pictures.take()
        let isEmpty = await world.pictures.takeOver()
        XCTAssertTrue(isEmpty)
        XCTAssertEqual(world.files, [])
        var why = await why(world)
        XCTAssertEqual(why, .over(.person))
        world.pictures.giveBack()
        _ = try await world.pictures.take()
        XCTAssertEqual(world.files, ["picture-2.png"], "never the name of one from before")
        await world.pictures.close()
        XCTAssertEqual(world.files, [])
        world.pictures.giveBack()
        why = await self.why(world)
        XCTAssertEqual(why, .over(.closed), "for good")
    }

    func testATakeOverThatIsGivenBackAtOnceStillThrowsItAway() async throws {
        let world = world()
        world.add(1, 100, 100, 40, 40, red)
        world.stage.onPicture = { _ in
            await world.pictures.takeOver()
            world.pictures.giveBack()
        }
        let why = await why(world)
        XCTAssertEqual(why, .over(.person))
        XCTAssertEqual(world.files, [])
    }

    func testASecondPictureAtTheSameTimeIsRefused() async throws {
        let world = world(), second = Held()
        world.add(1, 100, 100, 40, 40, red)
        world.stage.onPicture = { [self] _ in
            let why = await why(world)
            if why == .busy { second.set() }
        }
        _ = try await world.pictures.take()
        XCTAssertTrue(second.isSet)
        XCTAssertEqual(world.stage.asked.count, 1)
    }

    // MARK: files

    private func mode(_ url: URL) throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) }

    func testTheSixthFileDeletesTheFirst() async throws {
        let world = world()
        world.add(1, 100, 100, 40, 40, red)
        var last: AppPicture?
        for _ in 0..<6 { last = try await world.pictures.take() }
        XCTAssertEqual(world.files, (2...6).map { "picture-\($0).png" })
        XCTAssertEqual(try mode(XCTUnwrap(last).file), 0o600)
        XCTAssertEqual(try mode(world.folder), 0o700)
    }

    func testWhatACrashLeftIsGoneAtTheNextStart() async throws {
        let world = world(), other = world.folder.deletingLastPathComponent().appendingPathComponent("other")
        try FileManager.default.createDirectory(at: world.folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for name in ["picture-3.png", "picture-4.part", "notes.txt"] { try Data([1]).write(to: world.folder.appendingPathComponent(name)) }
        try Data([1]).write(to: other)
        try FileManager.default.createSymbolicLink(at: world.folder.appendingPathComponent("picture-5.png"), withDestinationURL: other)
        try await world.pictures.start()
        XCTAssertEqual(world.files, ["notes.txt"], "what is not ours stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "the link is deleted, not what it leads to")
    }

    /// A folder that is not ours alone is refused before anything is looked at or deleted.
    func testAFolderThatIsNotSafeIsRefused() async throws {
        for kind in ["link", "0755", "0710", "file", "another person's", "no parent"] {
            let world = world(), real = world.folder.deletingLastPathComponent().appendingPathComponent("real"), files = FileManager.default
            world.add(1, 100, 100, 40, 40, red)
            var folder = AppPictureFolder(world.folder)
            switch kind {
            case "link":
                try files.createDirectory(at: real, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try Data([1]).write(to: real.appendingPathComponent("picture-1.png"))
                try files.createSymbolicLink(at: world.folder, withDestinationURL: real)
            case "file": try Data([1]).write(to: world.folder)
            case "no parent": folder = AppPictureFolder(world.folder.appendingPathComponent("a/b"))
            default:
                try files.createDirectory(at: world.folder, withIntermediateDirectories: false)
                try files.setAttributes([.posixPermissions: kind == "0755" ? 0o755 : kind == "0710" ? 0o710 : 0o700], ofItemAtPath: world.folder.path)
                try Data([1]).write(to: world.folder.appendingPathComponent("picture-1.png"))
                if kind == "another person's" { folder = AppPictureFolder(world.folder, owner: geteuid() + 1) }
            }
            let pictures = AppPictures(app: Self.app, reader: world.reader, stage: world.stage, files: folder)
            do { _ = try await pictures.take(); XCTFail(kind) } catch { XCTAssertEqual(error, .folder, kind) }
            XCTAssertEqual(world.stage.looks, 0, kind)
            if kind != "file", kind != "no parent" { XCTAssertEqual(world.files, ["picture-1.png"], kind) }
        }
    }

    func testAFolderThatChangedAfterTheStartIsNotWrittenTo() async throws {
        let world = world(), real = world.folder.deletingLastPathComponent().appendingPathComponent("real")
        world.add(1, 100, 100, 40, 40, red)
        try await world.pictures.start()
        try FileManager.default.moveItem(at: world.folder, to: real)
        try FileManager.default.createSymbolicLink(at: world.folder, withDestinationURL: real)
        let why = await why(world)
        XCTAssertEqual(why, .folder)
        XCTAssertEqual(world.files, [])
    }

    func testAFileThatCannotBeWrittenWholeIsNone() async throws {
        let full = world(), closed = world()
        full.add(1, 100, 100, 40, 40, red)
        full.write = { file, bytes, count in
            if lseek(file, 0, SEEK_CUR) > 0 { errno = ENOSPC; return -1 }
            return Darwin.write(file, bytes, min(count, 10))
        }
        var why = await why(full)
        XCTAssertEqual(why, .notSaved)
        XCTAssertEqual(full.files, [], "a full disk leaves no part of it")
        closed.add(1, 100, 100, 40, 40, red)
        try await closed.pictures.start()
        XCTAssertEqual(chmod(closed.folder.path, 0o500), 0)
        why = await self.why(closed)
        XCTAssertEqual(why, .notSaved)
        XCTAssertEqual(chmod(closed.folder.path, 0o700), 0)
        XCTAssertEqual(closed.files, [])
    }

    func testAFileWrittenInPartsIsWhole() async throws {
        let world = world(), isFirst = Held()
        world.add(1, 100, 100, 40, 40, red)
        world.write = { file, bytes, count in
            if isFirst.once() { errno = EINTR; return -1 }
            return Darwin.write(file, bytes, min(count, 7))
        }
        _ = try pixels(try await world.pictures.take())
    }

    // MARK: words

    func testNothingIsLoggedAndNoWordOfTheAppIsTold() async throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperAppBlock")
        for file in ["AppPicture", "AppPictures", "AppPictureFolder"] {
            let text = try String(contentsOf: dir.appendingPathComponent("\(file).swift"), encoding: .utf8)
            for word in ["logger(", "Logger", "os_log", "NSLog", "print(", ".title"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
        }
        let world = world()
        world.add(1, 100, 100, 40, 40, red)
        world.add(2, 100, 100, 10, 10, red, isKnown: false)
        let picture = try await world.pictures.take()
        XCTAssertFalse("\(picture)".contains("Secret plans"))
        XCTAssertEqual(picture.file.lastPathComponent, "picture-1.png")
        for reason in AppPictureReason.allCases { XCTAssertTrue(AppPictureFailure.nothing([.init(id: 1, window: nil, reason: reason, box: .zero)]).words.contains(reason.words)) }
        XCTAssertTrue(AppPicture.forThePerson.hasPrefix("A picture of this app goes to the agent, and so to the service"))
        for word in ["messages, names, numbers", "password field", "cannot know", "left out"] { XCTAssertTrue(AppPicture.forThePerson.contains(word), word) }
    }
}

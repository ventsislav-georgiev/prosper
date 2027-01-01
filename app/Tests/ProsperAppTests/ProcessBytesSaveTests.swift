import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import StatsCore

/// Made-up memory: each byte is the low part of its page's number. It answers at once, or stands still from a question on.
private final class SaveTool: MemoryTool, @unchecked Sendable {       // all under `lock`
    typealias Answer = @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void
    private let lock = NSLock()
    private var asked = 0, held: [() -> Void] = [], stopAt = Int.max, lost: Set<UInt64> = [], isBlind = false
    let news: @Sendable (MemoryNews) -> Void
    init(_ news: @escaping @Sendable (MemoryNews) -> Void) { self.news = news }

    var count: Int { lock.withLock { asked } }
    var isWaitedFor: Bool { lock.withLock { !held.isEmpty } }
    /// Pages that cannot be read.
    var bad: Set<UInt64> { get { lock.withLock { lost } } set { lock.withLock { lost = newValue } } }
    func blind() { lock.withLock { isBlind = true } }
    /// So many more are answered.
    func stop(after more: Int) { lock.withLock { stopAt = asked + more } }
    func go() { lock.withLock { stopAt = .max; defer { held = [] }; return held }.forEach { $0() } }

    func start() {}
    func stop() {}
    func cancel(set: Int?) {}
    func ask(_ question: MemoryAsk, _ answer: @escaping Answer) {
        let isHeld = lock.withLock {
            asked += 1
            if asked > stopAt { held.append { [self] in reply(question, answer) } }
            return asked > stopAt
        }
        if !isHeld { reply(question, answer) }
    }
    private func reply(_ question: MemoryAsk, _ answer: Answer) {
        guard case .values(let spots) = question else { return answer(.failure(.busy)) }
        answer(.success(.values(lock.withLock { spots.map { isBlind || lost.contains($0.address >> 12) ? nil : [UInt8](repeating: UInt8(truncatingIfNeeded: $0.address >> 12), count: $0.count) } })))
    }
}

/// #3563: a piece of memory into a file, from the window of the bytes. The tool and its memory are made up, files are only in the row's own
/// folder, and no panel and no window is shown.
@MainActor
final class ProcessBytesSaveTests: XCTestCase {
    private final class Map: @unchecked Sendable {
        private let lock = NSLock()
        private var _now: MemoryMapReading?
        init(_ now: MemoryMapReading) { _now = now }
        var now: MemoryMapReading? { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
    }
    @MainActor private final class Rig {
        var tool: SaveTool?, lock: (@MainActor () -> Void)?, taken: (@MainActor () -> Void)?
        let desk = ProcessMemoryDesk(), map: Map, quitting = NotificationCenter(), dir: URL
        private(set) var windows: ProcessBytesWindows
        var asked: [Bool] = [], url: URL?, holdsPanel = false, answer: ((URL?) -> Void)?, panelsEnded = 0, isCovered = false, said: [String] = []
        var write = SaveMemoryRun.write(passing: nil)
        init(_ all: [StatsCore.MemoryRegion], _ dir: URL) {
            (map, self.dir, windows) = (Map(MemoryMapReading(all)), dir, ProcessBytesWindows(desk))
            url = dir.appendingPathComponent("Memory.prospermemory")
            (windows.isOnTop, windows.present, windows.rememberFrame, windows.keepFrame, windows.begin) = ({ false }, { _ in }, { _, _ in }, { _ in }, { _, _ in })
            windows.makeSave = { [unowned self] model in
                model.write = write
                let sheet = ProcessBytesSaveSheet(model, quitting: quitting)
                sheet.isCovered = { [unowned self] _ in isCovered }
                sheet.askWhere = { [unowned self] _, isPlain, answer in
                    asked.append(isPlain)
                    if holdsPanel { self.answer = answer } else { answer(url) }
                    return { [unowned self] in panelsEnded += 1 }
                }
                return sheet
            }
            desk.use(ProcessMemoryDesk.Tools(make: { [unowned self] _, news, taken in
                var made: SaveTool?
                let reading = MemoryReading(news: news) { news in
                    let one = SaveTool(news)
                    made = one
                    return one
                }
                (tool, self.taken) = (made, taken)
                return reading.map { ProcessMemoryAccess(reading: $0, start: {}, stop: {}) }
            }, watch: { [unowned self] in lock = $0; return NSObject() }), isOffered: true, isOn: true)
            desk.isLive = true
            windows.extLive = true
        }
        func settle() async { for _ in 0..<12 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }
        func open(_ place: Int = 0) throws -> ProcessBytesModel {
            let all = try XCTUnwrap(map.now)
            XCTAssertNil(windows.open(LabSessionRig.program(7), all.regions[place], in: all, readMap: { [map] in map.now }))
            let model = try XCTUnwrap(windows.windows.last?.model)
            model.say = { [unowned self] in said.append($0) }
            return model
        }
        func window(_ place: Int = 0) -> NSWindow { windows.windows[place].window }
        func sheet(_ place: Int = 0) throws -> ProcessBytesSaveSheet { try XCTUnwrap(windows.saves[ObjectIdentifier(window(place))]) }
        /// Also what lies there unfinished.
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }
        func done() {
            tool?.go()
            windows.extLive = false
            desk.isLive = false
        }
    }
    private static let heap = region(0x10000, 0x4000), other = region(0x20000, 0x1000), size = UInt64(5 << 18)
    /// Five questions: four are the first piece.
    private static let large = region(0x1000000, size)
    private static let old = Data("old".utf8)
    private static func region(_ address: UInt64, _ size: UInt64, rights: UInt32 = 3) -> StatsCore.MemoryRegion {
        var one = StatsCore.MemoryRegion(address: address, size: size, protection: rights, mostProtection: 7)
        (one.share, one.tag) = (.own, 1)
        return one
    }
    private nonisolated static func bytes(_ range: ClosedRange<UInt64>) -> [UInt8] { range.map { UInt8(truncatingIfNeeded: $0 >> 12) } }
    private func text(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .memory)) }

    private func rig(_ all: [StatsCore.MemoryRegion] = [heap, other], label: String = #function) async throws -> (Rig, ProcessBytesModel) {
        _ = ThemeStore.shared
        let r = Rig(all, tempDir(label))
        addTeardownBlock { @MainActor in r.done() }
        let model = try r.open()
        r.tool?.news(.opened)
        await eventually("open") { model.phase == .open }
        return (r, model)
    }
    /// The question stands, and the kernel's list was read for it.
    private func asked(_ r: Rig, _ model: ProcessBytesModel, _ place: Int = 0) async throws -> ProcessBytesSaveSheet {
        model.save()
        let sheet = try r.sheet(place)
        await eventually("the question") { sheet.model.isKnown || sheet.model.phase != .question }
        await r.settle()
        return sheet
    }
    private func isSaved(_ sheet: ProcessBytesSaveSheet) -> Bool { if case .done = sheet.model.phase { true } else { false } }
    private func key(_ code: UInt16, _ text: String, _ held: NSEvent.ModifierFlags = [], again: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: again, keyCode: code))
    }

    // MARK: the question

    func testTheQuestionSaysWhatWillBeSavedEachTime() async throws {
        let (r, model) = try await rig([Self.heap, Self.region(0x20000, 0x1000, rights: 0)])
        for _ in 0..<2 {
            let sheet = try await asked(r, model)
            XCTAssertEqual(sheet.model.words.range, "From 0x10000 to 0x13fff")
            XCTAssertEqual(sheet.model.words.what, "\(text(0x4000)), \(Self.heap.kind), Heap, readable and writable")
            XCTAssertNil(sheet.model.words.gap)
            XCTAssertTrue(sheet.save.isEnabled)
            XCTAssertFalse(sheet.model.isPlain)
            XCTAssertEqual([sheet.title, sheet.cancel.title, sheet.save.title], ["Save Memory", "Cancel", "Save\u{2026}"])
            XCTAssertTrue(sheet.isExcludedFromWindowsMenu && !sheet.isRestorable)
            model.save()
            XCTAssertTrue(try r.sheet() === sheet, "one for a window")
            sheet.model.escape()
            XCTAssertTrue(r.windows.saves.isEmpty)
        }
        model.view?.go(to: 0x11010...0x1101F)
        XCTAssertTrue(model.key(try key(1, "s", .command)))
        let sheet = try r.sheet()
        XCTAssertEqual(sheet.model.words.range, "From 0x11010 to 0x1101f", "what is chosen")
        XCTAssertEqual(r.tool?.count, 0)
        XCTAssertEqual(r.asked, [])
    }

    func testOneChosenByteIsAPlaceAndNotAPiece() async throws {
        let (r, model) = try await rig(), view = try XCTUnwrap(model.view)
        XCTAssertEqual(model.rangeToSave, 0x10000...0x13FFF, "nothing is chosen")
        view.select(0x11010)
        XCTAssertEqual(view.selection?.range, 0x11010...0x11010)
        XCTAssertEqual(model.rangeToSave, 0x10000...0x13FFF)
        let sheet = try await asked(r, model)
        XCTAssertEqual(sheet.model.words.range, "From 0x10000 to 0x13fff")
        sheet.leave()
        view.select(0x11011, extending: true)
        XCTAssertEqual(model.rangeToSave, 0x11010...0x11011)
        let two = try await asked(r, model)
        XCTAssertEqual(two.model.words.range, "From 0x11010 to 0x11011")
        two.leave()
        model.go(to: 0x12000)
        XCTAssertEqual(view.selection?.range, 0x12000...0x12000, "Go To")
        XCTAssertEqual(model.rangeToSave, 0x10000...0x13FFF)
        // A click on a number of four bytes is a place too; two numbers are a piece.
        view.way = .hex4
        view.select(0x11010)
        XCTAssertEqual(view.selection?.range, 0x11010...0x11013)
        XCTAssertEqual(model.rangeToSave, 0x10000...0x13FFF)
        view.select(0x11014, extending: true)
        XCTAssertEqual(model.rangeToSave, 0x11010...0x11017)
    }

    func testAPartThatCannotBeReadIsSaidBefore() async throws {
        let (r, model) = try await rig([Self.heap])
        r.map.now = MemoryMapReading([Self.region(0x10000, 0x3000), Self.region(0x13000, 0x1000, rights: 0)])
        let sheet = try await asked(r, model)
        XCTAssertEqual(sheet.model.words.gap, "\(text(0x1000)) of it cannot be read and will be zero.")
        XCTAssertTrue(sheet.model.canSave)
        sheet.leave()
        r.map.now = MemoryMapReading([Self.region(0x10000, 0x4000, rights: 0)])
        let none = try await asked(r, model)
        XCTAssertEqual(none.model.words.wrong, "Nothing of this can be read.")
        none.model.choose()
        XCTAssertEqual(r.asked, [])
    }

    func testMoreThanOneGigabyteIsRefused() async throws {
        let (r, model) = try await rig([Self.region(0x10000000, 1 << 30), Self.region(0x80000000, 1 << 30 + 0x1000)])
        let most = try await asked(r, model)
        XCTAssertTrue(most.model.canSave, "control: as much as fits")
        r.windows.close(of: model.program.id)
        let large = try r.open(1)
        r.tool?.news(.opened)
        await eventually("open") { large.phase == .open }
        let sheet = try await asked(r, large)
        XCTAssertEqual(sheet.model.words.wrong, SavedMemoryWords.refusal(.tooLarge(1 << 30 + 0x1000), locale: .current))
        XCTAssertFalse(sheet.save.isEnabled)
        sheet.model.choose()
        XCTAssertEqual(r.asked, [])
    }

    func testReturnAndAHeldKeyNeverSave() async throws {
        let (r, model) = try await rig()
        r.holdsPanel = true
        var sheet = try await asked(r, model)
        XCTAssertTrue(sheet.firstResponder === sheet.cancel)
        for (code, text) in [(36, "\r"), (76, "\u{3}"), (49, " "), (53, "\u{1B}")] as [(UInt16, String)] {
            sheet.sendEvent(try key(code, text, again: true))
            XCTAssertFalse(r.windows.saves.isEmpty, "held down: \(code)")
            sheet.sendEvent(try key(code, text))
            XCTAssertTrue(r.windows.saves.isEmpty, "it is Cancel: \(code)")
            sheet = try await asked(r, model)
        }
        XCTAssertTrue(sheet.makeFirstResponder(sheet.save))
        sheet.sendEvent(try key(36, "\r"))
        sheet.sendEvent(try key(49, " ", again: true))
        XCTAssertEqual(r.asked, [], "neither Return nor a held Space")
        sheet.sendEvent(try key(49, " "))
        XCTAssertEqual(r.asked, [false], "control: the person went there and pressed")
        await r.settle()        // the panel stands there for a while
        r.answer?(nil)
        await r.settle()
        XCTAssertEqual(sheet.model.phase, .question)
        XCTAssertEqual(sheet.model.heading, ProcessBytesSave.question)
        XCTAssertTrue(sheet.firstResponder === sheet.cancel, "the focus is back")
    }

    /// The sheet looks at each event before its buttons get it: one of the mouse is theirs.
    func testAClickIsForTheButtons() async throws {
        let (r, model) = try await rig(), sheet = try await asked(r, model)
        sheet.contentView?.layoutSubtreeIfNeeded()
        sheet.setFrameOrigin(.zero)     // a window never shown has no number, so the place of a click is read as one on the screen
        let place = sheet.cancel.convert(NSPoint(x: sheet.cancel.bounds.midX, y: sheet.cancel.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: sheet.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for type in [.leftMouseDown, .leftMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDown] as [NSEvent.EventType] {
            XCTAssertFalse(sheet.takes(try mouse(type)), "\(type.rawValue)")
        }
        XCTAssertFalse(r.windows.saves.isEmpty, "none of them answered")
        sheet.sendEvent(try mouse(.leftMouseDown))      // nothing throws; macOS hands it to no view of a window that is not on screen
        XCTAssertTrue(sheet.contentView?.superview?.hitTest(place) === sheet.cancel, "on screen it is for Cancel")
        NSApplication.shared.postEvent(try mouse(.leftMouseUp), atStart: true)   // the button waits for it in this program's own line
        sheet.cancel.mouseDown(with: try mouse(.leftMouseDown))
        XCTAssertTrue(r.windows.saves.isEmpty, "a click on Cancel")
        XCTAssertEqual(r.asked, [])
    }

    func testThereIsNoSaveWithoutTheAccess() async throws {
        let (r, model) = try await rig()
        r.lock?()
        XCTAssertNil(model.rangeToSave)
        XCTAssertTrue(model.key(try key(1, "s", .command)))
        XCTAssertTrue(r.windows.saves.isEmpty)
    }

    // MARK: the file

    func testItIsSavedForThePersonAloneAndNothingIsToldOfIt() async throws {
        let before = Preferences.defaults.dictionaryRepresentation().mapValues { "\($0)" }, (r, model) = try await rig(), url = try XCTUnwrap(r.url)
        try Self.old.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
        r.tool?.bad = [0x12]
        let sheet = try await asked(r, model), title = r.window().title
        r.tool?.stop(after: 0)
        sheet.save.performClick(nil)
        await eventually("it reads") { r.tool?.isWaitedFor == true }
        let unfinished = try XCTUnwrap(r.names().first { $0 != url.lastPathComponent })
        XCTAssertEqual(try rights(r.dir.appendingPathComponent(unfinished)), 0o600, "from the first byte")
        XCTAssertEqual(try Data(contentsOf: url), Self.old)
        r.tool?.go()
        await eventually("saved") { self.isSaved(sheet) }
        XCTAssertEqual(try rights(url), 0o600)
        XCTAssertEqual(try r.names(), [url.lastPathComponent])
        let file = try SavedMemoryFile(url), part = try XCTUnwrap(file.head.parts.first)
        XCTAssertEqual([part.start, part.count], [0x10000, 0x4000])
        XCTAssertEqual(part.unread, [0x2000..<0x3000])
        XCTAssertEqual(try file.bytes(part: 0, from: 0, count: 0x4000), Self.bytes(0x10000...0x11FFF) + [UInt8](repeating: 0, count: 0x1000) + Self.bytes(0x13000...0x13FFF))
        XCTAssertEqual([file.head.program, file.head.bundleID, part.region], ["Shop", "com.example.shop", Self.heap.kind])
        XCTAssertEqual(sheet.model.phase, .done("Saved \(text(0x4000)). \(text(0x1000)) of it could not be read and is zero there."))
        XCTAssertEqual(r.window().title, title)
        XCTAssertEqual(sheet.title, "Save Memory")
        XCTAssertEqual(Preferences.defaults.dictionaryRepresentation().mapValues { "\($0)" }, before, "nothing of it is in the settings")
        await r.settle()
        XCTAssertEqual(sheet.cancel.title, "Close")
        XCTAssertTrue(sheet.save.isHidden)
    }
    private func rights(_ url: URL) throws -> NSNumber? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber }

    func testOnlyTheBytes() async throws {
        let (r, model) = try await rig(), url = r.dir.appendingPathComponent("Memory.bin")
        r.url = url
        model.view?.go(to: 0x10FF0...0x1100F)
        let sheet = try await asked(r, model)
        sheet.model.isPlain = true
        sheet.model.choose()
        await eventually("saved") { self.isSaved(sheet) }
        XCTAssertEqual(r.asked, [true])
        XCTAssertEqual(try Data(contentsOf: url), Data(Self.bytes(0x10FF0...0x1100F)))
    }

    func testALinkIsRefused() async throws {
        let (r, model) = try await rig(), url = try XCTUnwrap(r.url), target = r.dir.appendingPathComponent("target")
        try Self.old.write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let sheet = try await asked(r, model)
        sheet.model.choose()
        await eventually("refused") { sheet.model.phase != .choosing && sheet.model.phase != .writing }
        XCTAssertEqual(sheet.model.phase, .over("Nothing was saved. \(SavedMemoryWords.fault(.link))"))
        XCTAssertEqual(try Data(contentsOf: target), Self.old)
        XCTAssertEqual(try r.names(), [url.lastPathComponent, "target"])
        XCTAssertEqual(r.tool?.count, 0)
    }

    func testAFullDisk() async throws {
        for isAtOnce in [true, false] {
            let (r, model) = try await rig([Self.large], label: "full-\(isAtOnce)"), url = try XCTUnwrap(r.url)
            try Self.old.write(to: url)
            r.write = { head, url, isPlain in
                var calls = PointerMapCalls()
                if isAtOnce { calls.free = { _ in 1_000 } }
                calls.file.write = { file, bytes, count, at in
                    if at > 1 << 20 { errno = ENOSPC; return -1 }
                    return pwrite(file, bytes, count, at)
                }
                do throws(SavedMemoryFault) { return .success(try SavedMemoryWriter(head, to: url, isPlain: isPlain, calls: calls)) } catch { return .failure(error) }
            }
            let sheet = try await asked(r, model)
            sheet.model.choose()
            await eventually("full") { sheet.model.phase != .writing }
            XCTAssertEqual(sheet.model.phase, .over("Nothing was saved. \(SavedMemoryWords.fault(.diskFull))"))
            XCTAssertEqual(r.tool?.count == 0, isAtOnce, "the free space comes first")
            XCTAssertEqual(try r.names(), [url.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: url), Self.old)
        }
    }

    // MARK: each end in each step

    func testEachEndInEachStepLeavesTheOldFileAndNothingElse() async throws {
        enum Way: CaseIterable { case locked, unused, ended, lab, off, window, inspector, quitting, cancel }
        enum Step: CaseIterable { case question, panel, writing }
        let unused = MemoryOver(.stopped, "Access ended after ten minutes without use."), gone = MemoryOver(.ended, "The program has ended.")
        for way in Way.allCases {
            for step in Step.allCases {
                let what = "\(way) \(step)", (r, model) = try await rig([Self.large], label: "\(way)-\(step)"), url = try XCTUnwrap(r.url), tool = try XCTUnwrap(r.tool)
                try Self.old.write(to: url)
                let sheet = try await asked(r, model), save = sheet.model
                r.holdsPanel = step == .panel
                tool.stop(after: 4)
                if step != .question { save.choose() }
                if step == .writing {
                    await eventually("in the middle: \(what)") { tool.isWaitedFor }
                    XCTAssertEqual(save.done, 1 << 20, what)
                    XCTAssertEqual(try r.names().count, 2, what)
                }
                let count = tool.count
                var why: String?
                switch way {
                case .locked:
                    r.lock?()
                    why = ProcessMemoryDesk.Reason.locked.sentence
                case .unused:
                    tool.news(.over(unused))
                    why = unused.words
                case .ended:
                    tool.news(.over(gone))
                    why = gone.words
                case .lab:
                    r.taken?()
                    why = ProcessMemoryDesk.Reason.lab.sentence
                case .off:
                    r.desk.turn(on: false)
                    why = ProcessMemoryDesk.Reason.off.sentence
                case .window: r.window().close()
                case .inspector: r.windows.extLive = false
                case .quitting: r.quitting.post(name: NSApplication.willTerminateNotification, object: nil)
                case .cancel:
                    if step == .panel { r.answer?(nil) } else { save.escape() }
                    if step == .writing { why = ProcessBytesSave.cancelled }
                }
                if way == .unused || way == .ended { await eventually("it is heard: \(what)") { model.phase != .open } }
                XCTAssertEqual(try r.names(), [url.lastPathComponent], "\(what): at once, while the last piece is still read")
                if let why { XCTAssertEqual(save.phase, .over("Nothing was saved. \(why)"), what) }
                if step == .panel, way != .cancel { XCTAssertEqual(r.panelsEnded, 1, what) }
                if why == nil, way != .cancel || step == .question { XCTAssertTrue(r.windows.saves.isEmpty, what) }
                if way == .cancel, step == .panel { XCTAssertEqual(save.phase, .question) }
                // Late: the answer of the panel, and that of the tool.
                if way != .cancel { r.answer?(url) }
                tool.go()
                for _ in 0..<4 { await r.settle(); try await Task.sleep(for: .milliseconds(1)) }
                XCTAssertEqual(tool.count, count, "\(what): nothing is asked after it")
                XCTAssertEqual(try r.names(), [url.lastPathComponent], what)
                XCTAssertEqual(try Data(contentsOf: url), Self.old, what)
                if way == .window || way == .inspector { XCTAssertEqual(r.desk.state, .closed, "\(what): a save keeps no access") }
                r.done()
            }
        }
    }

    /// Its question stands behind another one of the windows.
    func testAQuestionThatWaitsIsNotAskedAfterCancel() async throws {
        let (r, model) = try await rig(), tool = try XCTUnwrap(r.tool), sheet = try await asked(r, model), source = model.source
        tool.stop(after: 0)
        let first = Task { await source.values([MemorySpot(address: 0x10000, count: 1)]) }
        await eventually("the first") { tool.isWaitedFor }
        sheet.model.choose()
        await eventually("its file") { (try? r.names().count) == 1 }
        await r.settle()
        sheet.model.escape()
        tool.go()
        let value = await first.value
        XCTAssertEqual(value, [[0x10]])
        for _ in 0..<4 { await r.settle(); try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(tool.count, 1)
        XCTAssertEqual(try r.names(), [])
    }

    func testARegionThatIsGone() async throws {
        let (r, model) = try await rig(), isGone = ProcessBytesSave.Phase.over("Nothing was saved. \(ProcessBytesModel.isGone)")
        // While the panel stands there.
        r.holdsPanel = true
        var sheet = try await asked(r, model)
        sheet.model.choose()
        r.map.now = MemoryMapReading([Self.other])
        r.answer?(r.url)
        await eventually("it is seen") { sheet.model.phase != .writing }
        XCTAssertEqual(sheet.model.phase, isGone)
        sheet.leave()
        // Before the question.
        sheet = try await asked(r, model)
        XCTAssertEqual(sheet.model.phase, isGone)
        sheet.leave()
        XCTAssertEqual(r.tool?.count, 0)
        // The list cannot be read, and then no byte can.
        r.map.now = nil
        r.holdsPanel = false
        r.tool?.blind()
        sheet = try await asked(r, model)
        sheet.model.choose()
        await eventually("it is over") { sheet.model.phase != .writing }
        XCTAssertEqual(sheet.model.phase, .over("Nothing was saved. \(ProcessBytesSave.unreadable)"))
        XCTAssertEqual(sheet.model.heading, "Save Memory", "nothing to answer any more")
        XCTAssertEqual(try r.names(), [])
    }

    // MARK: more than one, and unseen

    func testTwoWindowsSaveAtOnce() async throws {
        let (r, model) = try await rig(), second = try r.open(1), one = r.dir.appendingPathComponent("one"), two = r.dir.appendingPathComponent("two")
        await eventually("open") { second.phase == .open }
        r.tool?.stop(after: 0)
        r.url = one
        let first = try await asked(r, model)
        first.model.choose()
        r.url = two
        let other = try await asked(r, second, 1)
        other.model.choose()
        await eventually("both have begun") { (try? r.names().count) == 2 }
        XCTAssertEqual([first.model.phase, other.model.phase], [.writing, .writing])
        first.model.escape()
        r.tool?.go()
        await eventually("the other one goes on") { self.isSaved(other) }
        XCTAssertEqual(first.model.phase, .over("Nothing was saved. \(ProcessBytesSave.cancelled)"))
        XCTAssertEqual(try r.names(), ["two"])
        XCTAssertEqual(try SavedMemoryFile(two).head.parts.map(\.start), [0x20000])
    }

    func testCoveredItGoesOnAndDrawsNoProgress() async throws {
        let (r, model) = try await rig([Self.large]), sheet = try await asked(r, model), tool = try XCTUnwrap(r.tool)
        r.isCovered = true
        tool.stop(after: 4)
        sheet.model.choose()
        await eventually("the second piece") { tool.isWaitedFor }
        XCTAssertEqual(sheet.model.done, 0)
        r.isCovered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: sheet)
        XCTAssertEqual(sheet.model.done, 1 << 20, "seen again")
        r.isCovered = true
        tool.go()
        await eventually("saved") { self.isSaved(sheet) }
    }

    // MARK: what is told, what a crash leaves, what the panel notes

    func testItsFilesHaveNoLogNoSettingAndNoClock() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp")
        let words = #/Logger|os_log|NSLog|print\(|\.log\b|Timer\b|TimelineView|asyncAfter|\.sleep\(/#
        for file in ["ProcessWindow/ProcessBytesSave.swift", "ProcessLab/SaveMemoryRun.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            XCTAssertEqual(text.matches(of: words).map { String($0.0) }, [], file)
            XCTAssertEqual(text.matches(of: /Preferences\.\w+/).map { String($0.0) }.filter { $0 != "Preferences.defaults" }, [], file)
        }
        XCTAssertTrue(try String(contentsOf: sources.appendingPathComponent("ProcessLab/ProcessLabSaveMemory.swift"), encoding: .utf8).contains(words), "control: the lab's log")
    }

    func testWhatACrashLeftGoesAtTheNextStart() throws {
        let dir = tempDir(), left = dir.appendingPathComponent("passing-\(UUID().uuidString)"), persons = dir.appendingPathComponent("Memory.prospermemory")
        for file in [left, persons] { try Self.old.write(to: file) }
        SaveMemoryRun.sweep(dir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2, "a minute has to pass")
        PointerMapPassing.sweep(dir, now: Date().addingTimeInterval(120))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [persons.lastPathComponent])
        let none = dir.appendingPathComponent("none")
        SaveMemoryRun.sweep(none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: none.path))
    }

    func testTheFolderOfThePanelIsNotKept() {
        let settings = scratchDefaults("3563"), (first, second) = (ProcessBytesSavePanel.places[0], ProcessBytesSavePanel.places[2])
        settings.set("/Users/example/before", forKey: first)
        let putBack = ProcessBytesSavePanel.keep(settings)
        for key in [first, second] { settings.set("/Users/example/chosen", forKey: key) }
        putBack()
        XCTAssertEqual(settings.string(forKey: first), "/Users/example/before")
        XCTAssertTrue(settings.object(forKey: second) == nil)
    }

    func testTheNameSaysNothingOfTheProgram() {
        XCTAssertEqual(ProcessLabSaveMemory.fileName(false), "Memory.prospermemory")
        XCTAssertEqual(ProcessLabSaveMemory.fileName(true), "Memory.bin")
    }

    // MARK: the look

    func testEverythingFitsIntoTheSheet() async throws {
        _ = ThemeStore.shared
        let before = ThemeRuntime.scale
        defer { ThemeRuntime.scale = before }
        for scale in [1, 1.5] as [CGFloat] {
            ThemeRuntime.scale = scale
            var file = Self.region(0x10000, 0x4000)
            file.file = StatsCore.MemoryRegion.File(path: "/Users/example/" + String(repeating: "W", count: 250))
            let (r, model) = try await rig([file], label: "fits-\(scale)")
            file.size = 0x3000
            r.map.now = MemoryMapReading([file, Self.region(0x13000, 0x1000, rights: 0)])
            let sheet = try await asked(r, model), size = ProcessBytesSaveView.size(scale: scale)
            XCTAssertNotNil(sheet.model.words.gap)
            let needed = NSHostingController(rootView: ProcessBytesSaveView(model: sheet.model)).sizeThatFits(in: NSSize(width: size.width, height: 10))
            XCTAssertLessThanOrEqual(needed.width, size.width, "\(scale)")
            XCTAssertLessThanOrEqual(needed.height, size.height, "\(scale)")
            sheet.contentView?.layoutSubtreeIfNeeded()
            let content = try XCTUnwrap(sheet.contentView)
            for button in [sheet.cancel, sheet.save] {
                let place = button.convert(button.bounds, to: content)
                XCTAssertTrue(content.bounds.contains(place), "\(scale) \(button.title)")
                XCTAssertLessThanOrEqual(place.height + 12 * scale, ProcessBytesSaveView.below * scale, "no text lies under it")
                XCTAssertGreaterThanOrEqual(button.frame.width, button.intrinsicContentSize.width - 1)
            }
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua), (r, model) = try await rig(label: "pictures-\(isDark)")
            NSApp?.appearance = look
            r.map.now = MemoryMapReading([Self.region(0x10000, 0x3000), Self.region(0x13000, 0x1000, rights: 0)])
            let sheet = try await asked(r, model)
            sheet.appearance = look
            func take(_ name: String) async throws {
                await r.settle()
                try ProcessToolbarTests.picture(try XCTUnwrap(sheet.contentView), to: dir.appendingPathComponent("process-bytes-save-\(name)-\(isDark ? "dark" : "light").png"))
            }
            XCTAssertTrue(sheet.save.isEnabled)
            try await take("1-question")
            r.lock?()
            try await take("2-nothing")
        }
    }
}

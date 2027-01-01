import AppKit
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
import ProcessMemoryToolCore
import ProsperClipboard
@testable import ProsperApp
import XCTest

/// #3561: who may read, and when it ends. The tool is made up; the row of the turns and the opening are the real ones. No program is
/// opened, no screen is locked, and no center of macOS is posted to.
@MainActor
final class ProcessMemoryDeskTests: XCTestCase {
    private typealias Desk = ProcessMemoryDesk
    private final class Made {
        var tools: [(tool: LabMadeUpTool, gone: @Sendable () -> Void)] = []
        /// For each watch that is still held: what it calls.
        var watches: [() -> Watch?] = []
        var kept: [Bool] = [], isLocked = false, isThere = true, news: [MemoryNews] = []
    }
    private final class Heard: @unchecked Sendable {       // one thread
        private(set) var refused: [MemoryNo?] = []
        func add(_ answer: Result<MemoryAnswer, MemoryNo>) { if case .failure(let no) = answer { refused.append(no) } else { refused.append(nil) } }
    }
    private final class Watch {
        let ended: @MainActor () -> Void
        init(_ ended: @escaping @MainActor () -> Void) { self.ended = ended }
    }
    @MainActor private final class Rig {
        let made = Made(), turns = ProcessLabTurns()
        var desk: Desk? = Desk()
        private let clock = ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() })

        init(isOn: Bool = true) {
            let made = made, turns = turns, clock = clock
            desk?.use(Desk.Tools(make: { _, news, taken in
                guard made.isThere else { return nil }
                var opening: ProcessLabOpening?
                let reading = MemoryReading(news: news) { news in
                    opening = ProcessLabOpening(ask: { .none }, clock: clock, turns: turns, owner: .inspector, taken: taken, news: news) { _, gone in
                        let tool = LabMadeUpTool(keepsRegions: true, news)
                        made.tools.append((tool, gone))
                        return tool
                    }
                    return opening
                }
                guard let reading, let opening else { return nil }
                return ProcessMemoryAccess(reading: reading, start: { opening.start() }, stop: { opening.stop() })
            }, turns: turns, watch: {
                let watch = Watch($0)
                made.watches.append { [weak watch] in watch }
                return watch
            }, isLocked: { made.isLocked }, keep: { made.kept.append($0) }), isOffered: true, isOn: isOn)
            desk?.isLive = true
            desk?.onTexts = { made.news.append($0) }
        }

        var state: Desk.State? { desk?.state }
        var said: [[String]] { made.tools.map(\.tool.said) }
        var watching: Int { made.watches.compactMap { $0() }.count }
        func lock() { made.watches.compactMap { $0() }.forEach { $0.ended() } }
        func settle() async {
            for _ in 0..<10 {
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                await Task.yield()
            }
        }
        func say(_ news: MemoryNews, _ place: Int? = nil) async {
            (place.map { made.tools.count > $0 ? made.tools[$0].tool : nil } ?? made.tools.last?.tool)?.news(news)
            await settle()
        }
        /// Up to the question.
        func ask(_ program: ProcessLabChoice = LabSessionRig.program(7)) async {
            let before = made.tools.count
            XCTAssertTrue(desk?.open(program) == nil)
            XCTAssertEqual(state, .asking)
            await eventually("the tool asks") { made.tools.count == before + 1 }
        }
        func opened(_ program: ProcessLabChoice = LabSessionRig.program(7)) async {
            await ask(program)
            await say(.opened)
            XCTAssertEqual(state, .open)
            XCTAssertTrue(desk?.reading != nil)
        }
        func lookForTexts(_ number: UInt32 = 1) { desk?.reading?.findTexts(MemoryTextsWish(number: number)) { _ in } }
        /// Nothing can be read, nobody listens to the screen, and the tool was told once.
        func assertOver(_ reason: Desk.Reason?, line: UInt = #line) {
            XCTAssertEqual(state, reason.map { .over($0) } ?? .closed, line: line)
            XCTAssertTrue(desk?.reading == nil, line: line)
            XCTAssertEqual(watching, 0, line: line)
            XCTAssertEqual(said.last, ["start", "stop"], line: line)
        }
        /// The turn is free again: a program can be opened.
        func assertOpensAgain() async {
            made.tools.last?.gone()
            await opened(LabSessionRig.program(9))
        }
    }

    // MARK: opening

    func testAYesOpensAndTheToolsLastWordEndsIt() async {
        let r = Rig()
        XCTAssertEqual(r.state, .closed)
        XCTAssertEqual(r.watching, 0, "nobody listens while nothing is open")
        await r.ask()
        XCTAssertTrue(r.desk?.reading == nil, "not before the yes")
        XCTAssertEqual(r.watching, 1)
        await r.say(.opened)
        XCTAssertEqual(r.state, .open)
        XCTAssertEqual(r.desk?.program, LabSessionRig.program(7))
        let over = MemoryOver(.lost, "It went without a word.")
        await r.say(.over(over))
        XCTAssertEqual(r.state, .over(.tool(over)))
        XCTAssertTrue(r.desk?.reading == nil)
        XCTAssertEqual(r.watching, 0)
        XCTAssertEqual(r.desk?.program, LabSessionRig.program(7), "for Ask Again")
        await r.assertOpensAgain()
    }

    /// The tool ends itself after ten minutes (#3560). Its kind is that of a program the person closed, which the lab shows as nothing open;
    /// here the program stays, with the words, so that a window keeps what it shows.
    func testAfterTenMinutesWithoutUseTheWindowsKeepTheProgramAndSayWhy() async {
        let r = Rig(), window = NSObject(), over = MemoryToolEnd.failed(.unused).over
        XCTAssertEqual(over, MemoryOver(.stopped, "Access ended after ten minutes without use."))
        r.desk?.opened(window)
        await r.opened()
        await r.say(.over(over))
        XCTAssertEqual(r.state, .over(.tool(over)), "not closed")
        XCTAssertEqual(Desk.Reason.tool(over).sentence, "Access ended after ten minutes without use.")
        XCTAssertEqual(r.desk?.program, LabSessionRig.program(7))
        XCTAssertTrue(r.desk?.reading == nil)
        r.desk?.closed(window)
        XCTAssertEqual(r.state, .closed, "only the person closes it")
    }

    func testStopAndCancelWhileItAsksAndAYesAfterIt() async {
        let r = Rig()
        await r.ask()
        r.desk?.cancel()
        r.assertOver(.cancelled)
        await r.say(.opened)
        r.assertOver(.cancelled)
        r.desk?.cancel()
        XCTAssertEqual(r.said, [["start", "stop"]])
        // The yes of the older one comes while the newer one asks; so does its end.
        made(r, 0).gone()
        await r.ask(LabSessionRig.program(8))
        await r.say(.opened, 0)
        XCTAssertEqual(r.state, .asking)
        await r.say(.over(MemoryOver(.cancelled, "")), 0)
        XCTAssertEqual(r.state, .asking)
        await r.say(.opened)
        r.desk?.cancel()
        XCTAssertEqual(r.state, .open, "nothing is asked any more")
    }
    private func made(_ r: Rig, _ place: Int) -> (tool: LabMadeUpTool, gone: @Sendable () -> Void) {
        r.made.tools.count > place ? r.made.tools[place] : (LabMadeUpTool { _ in }, {})
    }

    func testASecondProgramAndTheSameOneAgain() async {
        let r = Rig()
        for isOpen in [false, true] {
            if isOpen { await r.say(.opened) } else { await r.ask() }
            XCTAssertEqual(r.desk?.open(LabSessionRig.program(8)), Desk.second)
            XCTAssertEqual(r.desk?.open(LabSessionRig.program(7, start: 11)), Desk.second, "its number was given out again")
            XCTAssertEqual(r.desk?.open(LabSessionRig.program(7, "/opt/example/other")), Desk.second, "it started another file")
            XCTAssertTrue(r.desk?.open(LabSessionRig.program(7)) == nil)
        }
        XCTAssertEqual(r.said, [["start"]], "one tool")
        XCTAssertEqual(r.state, .open)
    }

    /// The program ends, and another one has its number: nothing of the yes goes over to that.
    func testTheProgramEndsAndItsNumberIsUsedAgain() async {
        let r = Rig(), ended = MemoryOver(.ended, "The program ended.")
        await r.opened()
        let old = r.desk?.reading
        await r.say(.over(ended))
        XCTAssertEqual(r.state, .over(.tool(ended)))
        made(r, 0).gone()
        await r.settle()
        await r.ask(LabSessionRig.program(7, start: 11))
        XCTAssertTrue(r.desk?.reading == nil)
        XCTAssertEqual(r.said, [["start"], ["start"]], "asked anew")
        XCTAssertTrue(old !== r.desk?.reading)
        // It is not the program that was chosen any more: what stood there stays.
        let other = Rig()
        other.made.isThere = false
        XCTAssertEqual(other.desk?.open(LabSessionRig.program(7)), Desk.isGone)
        XCTAssertEqual(other.state, .closed)
        XCTAssertEqual(other.watching, 0)
    }

    // MARK: the screen

    func testALockWhileItAsksAndWhileItIsOpen() async {
        for isOpen in [false, true] {
            let r = Rig()
            if isOpen { await r.opened() } else { await r.ask() }
            r.lock()
            r.assertOver(.locked)
            XCTAssertEqual(r.desk?.isFinishing, false)
            await r.say(.opened)
            r.assertOver(.locked)
            await r.assertOpensAgain()
        }
        let r = Rig()
        r.made.isLocked = true
        XCTAssertEqual(r.desk?.open(LabSessionRig.program(7)), Desk.isLocked, "it was locked before anybody listened")
        XCTAssertEqual(r.state, .closed)
        XCTAssertEqual(r.watching, 0)
        XCTAssertEqual(r.said, [])
    }

    /// The look for texts that the person started goes on to its end. Nothing else is read, also by a window that kept the reader.
    func testALockWhileTextsAreLookedForLetsThatFinishAndNothingElse() async {
        for news in [MemoryNews.textsFound(MemoryTextsFound(number: 1, count: 3, end: .done)), .textsStopped(number: 1, .unreadable)] {
            let r = Rig()
            await r.opened()
            r.lookForTexts()
            let kept = r.desk?.reading
            r.lock()
            XCTAssertEqual(r.state, .over(.locked))
            XCTAssertTrue(r.desk?.reading == nil)
            XCTAssertEqual(r.desk?.isFinishing, true)
            XCTAssertEqual(r.said, [["start"]])
            let heard = Heard()
            kept?.values([MemorySpot(address: 1, count: 1)]) { heard.add($0) }
            kept?.regions(.usual, from: 0) { heard.add($0) }
            kept?.texts(number: 1, from: 0, count: 1) { heard.add($0) }
            kept?.findTexts(MemoryTextsWish(number: 2)) { heard.add($0) }
            XCTAssertEqual(heard.refused, [.over, .over, .over, .over])
            XCTAssertEqual(made(r, 0).tool.asked.count, 1, "only the look")
            let progress = MemoryNews.textsProgress(MemoryTextsProgress(number: 1, done: 1, all: 2, texts: 1))
            await r.say(progress)
            XCTAssertEqual(r.said, [["start"]])
            await r.say(news)
            XCTAssertEqual(r.made.news, [progress, news], "how it ended is told")
            XCTAssertEqual(r.desk?.isFinishing, false)
            r.assertOver(.locked)
            await r.assertOpensAgain()
        }
    }

    /// What is finishing at a lock ends at once by everything that ends an open program, and by its own last word.
    func testWhatIsFinishingEndsToo() async {
        let ways: [(String, @MainActor (Rig, NSObject) async -> Void)] = [
            ("the last window", { r, window in r.desk?.closed(window) }),
            ("the switch", { r, _ in r.desk?.turn(on: false) }),
            ("the extension", { r, _ in r.desk?.isLive = false }),
            ("a new program", { r, _ in XCTAssertTrue(r.desk?.open(LabSessionRig.program(8)) == nil) }),
        ]
        for (name, way) in ways {
            let r = Rig(), window = NSObject()
            r.desk?.opened(window)
            await r.opened()
            r.lookForTexts()
            r.lock()
            XCTAssertEqual(r.said, [["start"]], name)
            await way(r, window)
            XCTAssertEqual(r.desk?.isFinishing, false, name)
            XCTAssertEqual(made(r, 0).tool.said, ["start", "stop"], name)
        }
        let r = Rig()
        await r.opened()
        r.lookForTexts()
        r.lock()
        await r.say(.over(MemoryOver(.ended, "")))
        XCTAssertEqual(r.desk?.isFinishing, false)
        XCTAssertEqual(r.state, .over(.locked))
    }

    /// A look that ended, or that the tool refused, holds nothing up.
    func testALookThatIsOverDoesNotHoldTheLockUp() async {
        for isRefused in [true, false] {
            let r = Rig()
            await r.opened()
            r.lookForTexts()
            if isRefused {
                made(r, 0).tool.answer(.failure(.badTexts))
            } else {
                made(r, 0).tool.answer(.success(.started))
                await r.say(.textsFound(MemoryTextsFound(number: 1, count: 0, end: .done)))
            }
            r.lock()
            r.assertOver(.locked)
        }
    }

    /// With centers of its own, for the notifications that the app listens to.
    func testWhatTheScreenTells() {
        let workspace = NotificationCenter(), distributed = NotificationCenter()
        var heard = 0
        var watch: ProcessMemoryScreenWatch? = ProcessMemoryScreenWatch(center: { $0 == .distributed ? distributed : workspace }) { heard += 1 }
        let both: [(NotificationCenter, Notification.Name)] = [(distributed, Notification.Name("com.apple.screenIsLocked")), (workspace, NSWorkspace.sessionDidResignActiveNotification)]
        for (place, (center, name)) in both.enumerated() {
            center.post(name: name, object: nil)
            XCTAssertEqual(heard, place + 1, name.rawValue)
        }
        for (center, name) in [(distributed, Notification.Name("com.apple.screenIsUnlocked")), (workspace, NSWorkspace.screensDidWakeNotification)] { center.post(name: name, object: nil) }
        XCTAssertEqual(heard, 2)
        withExtendedLifetime(watch) {}
        watch = nil
        for (center, name) in both { center.post(name: name, object: nil) }
        XCTAssertEqual(heard, 2, "nobody listens any more")
    }

    // MARK: the windows, the switch, Prosper itself

    func testTheLastWindowClosesAndThenItEnds() async {
        for isOpen in [false, true] {
            let r = Rig(), one = NSObject(), two = NSObject()
            r.desk?.opened(one)
            r.desk?.opened(two)
            if isOpen { await r.opened() } else { await r.ask() }
            r.desk?.closed(one)
            r.desk?.closed(one)
            XCTAssertEqual(r.said, [["start"]])
            r.desk?.closed(two)
            r.assertOver(nil)
            XCTAssertTrue(r.desk?.program == nil)
            await r.assertOpensAgain()
        }
    }

    func testSwitchedOffWhileItAsksAndWhileItIsOpen() async {
        for isOpen in [false, true] {
            let r = Rig()
            if isOpen { await r.opened() } else { await r.ask() }
            r.desk?.turn(on: false)
            r.assertOver(.off)
            XCTAssertEqual(r.desk?.open(LabSessionRig.program(7)), Desk.isOff)
            r.desk?.turn(on: false)
            r.desk?.turn(on: true)
            XCTAssertEqual(r.made.kept, [false, true], "kept once for each change")
            await r.assertOpensAgain()
        }
    }

    func testNothingOpensWhileItIsOffOrTheInspectorIsOrThereIsNoTool() async {
        let off = Rig(isOn: false), dead = Rig(), none = Desk()
        XCTAssertEqual(off.desk?.open(LabSessionRig.program(7)), Desk.isOff)
        dead.desk?.isLive = false
        XCTAssertEqual(dead.desk?.open(LabSessionRig.program(7)), Desk.isOff)
        none.isLive = true
        none.turn(on: true)
        XCTAssertFalse(none.isOn, "a build without the tool")
        XCTAssertEqual(none.open(LabSessionRig.program(7)), Desk.isOff)
        let r = Rig()
        await r.opened()
        r.desk?.isLive = false
        r.assertOver(nil)
    }

    /// Prosper quits, or whatever holds the desk goes: nobody holds the tool any more, which closes its pipe.
    func testADroppedDeskLetsTheToolGo() async {
        let r = Rig()
        await r.opened()
        weak var tool = r.made.tools.last?.tool
        XCTAssertTrue(tool != nil)
        r.made.tools = []
        r.desk = nil
        await r.settle()
        XCTAssertTrue(tool == nil)
        XCTAssertEqual(r.watching, 0)
    }

    // MARK: Process Lab

    private func lab(_ r: Rig, _ made: Made) -> ProcessLabSession {
        let clock = ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() })
        return ProcessLabSession { [turns = r.turns] _, news in
            ProcessLabOpening(ask: { .none }, clock: clock, turns: turns, news: news) { _, gone in
                let tool = LabMadeUpTool(news)
                made.tools.append((tool, gone))
                return tool
            }
        }
    }

    func testTheInspectorTakesNothingFromTheLab() async {
        let r = Rig(), labs = Made(), session = lab(r, labs)
        session.open(LabSessionRig.program(5))
        await eventually("the lab asks") { labs.tools.count == 1 }
        XCTAssertEqual(r.desk?.open(LabSessionRig.program(7)), Desk.labHasOne)
        XCTAssertEqual(r.state, .closed)
        labs.tools.first?.tool.news(.opened)
        await r.settle()
        XCTAssertEqual(r.desk?.open(LabSessionRig.program(7)), Desk.labHasOne)
        XCTAssertEqual(labs.tools.map(\.tool.said), [["start"]])
        // The lab closed its program, and the tool needs a moment: this one waits, and is not told to close what is closed.
        session.close()
        XCTAssertTrue(r.desk?.open(LabSessionRig.program(7)) == nil)
        await r.settle()
        XCTAssertEqual(r.said, [], "not two questions at once")
        labs.tools.first?.gone()
        await eventually("its turn") { r.said == [["start"]] }
    }

    func testTheLabTakesTheTurn() async {
        for isOpen in [false, true] {
            let r = Rig(), labs = Made(), session = lab(r, labs)
            if isOpen { await r.opened() } else { await r.ask() }
            session.open(LabSessionRig.program(5))
            r.assertOver(.lab)
            XCTAssertEqual(Desk.Reason.lab.sentence, "Process Lab opened a program, so this one was closed.")
            XCTAssertEqual(r.desk?.open(LabSessionRig.program(7)), Desk.labHasOne, "it waits for its turn")
            made(r, 0).gone()
            await eventually("the lab asks") { labs.tools.count == 1 }
            session.close()
            labs.tools.last?.gone()
        }
    }
}

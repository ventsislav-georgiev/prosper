import Foundation
@testable import ProcessMemoryCore
import XCTest

private extension [AgentPermission.Event] {
    func then(_ events: AgentPermission.Event...) -> Self { self + events }
}

/// #3071: an agent's permission for one program, with a made-up tool and a made-up clock: events in, orders out.
/// "Row" is the number in section 9 of the design of #3057.
final class ProcessMemoryPermissionTests: XCTestCase {
    private typealias Permission = AgentPermission
    private typealias Event = AgentPermission.Event
    private typealias Order = AgentPermission.Order

    private static let session = SessionToken(masterPID: 500, start: 1_000)
    private static let laterSession = SessionToken(masterPID: 500, start: 2_000)
    private static let target = TargetToken(pid: 900, start: 5_000, version: 1)
    private static let program = ProgramIdentity(path: "/Users/example/Practice.app", id: "com.example.practice")

    private static let ask = [Event.ask(.change, from: session)]
    private static let bar = ask.then(.button(.allowReadingAndChanging))
    private static let macOS = bar.then(.barShown)
    private static let check = macOS.then(.macOSAnswered(true))
    private static let port = check.then(.sessionFound(session))
    private static let changing = port.then(.port(target))
    /// Rows 1 and 2 are changed.
    private static let changed = changing + write(1) + write(2)
    private static let reading = [Event.ask(.read, from: session), .button(.allowReading), .barShown,
                                  .macOSAnswered(true), .sessionFound(session), .port(target)]

    private static func write(_ row: Int) -> [Event] { [.writeWanted, .writeDone(.changed(row: row))] }

    /// The made-up clock, and every order so far.
    private final class Rig {
        var permission: Permission
        var time = Duration.seconds(100)
        private(set) var all: [Order] = []

        init(_ events: [Event] = [], refused: Permission.Access? = nil) {
            permission = Permission(target: target, session: session, refused: refused, at: time)
            _ = send(events)
        }

        func send(_ events: [Event], after wait: Duration = .zero) -> [Order] {
            time += wait
            let orders = events.flatMap { permission.handle($0, at: time) }
            all += orders
            return orders
        }

        func send(_ event: Event, after wait: Duration = .zero) -> [Order] { send([event], after: wait) }

        var askedForPort: Bool { all.contains { if case .askForPort = $0 { true } else { false } } }
    }

    private let cleaning: [Order] = [.letGoOfHolds, .deleteSearch]

    // MARK: Life cycle

    func testTheWayToAPortIsOneStepAfterTheOther() {
        let rig = Rig()
        XCTAssertEqual(rig.send(Self.ask), [.showQuestion(.change, readsAlready: false), .tellAgent(.asking)])
        XCTAssertEqual(rig.send(.button(.allowReadingAndChanging)), [.closeQuestion, .showBar])
        XCTAssertEqual(rig.send(.barShown), [.askMacOS])
        XCTAssertEqual(rig.send(.macOSAnswered(true)), [.checkSession], "macOS' question can stand for minutes")
        let orders = rig.send(.sessionFound(Self.session))
        XCTAssertEqual(orders.count, 1)
        guard case .askForPort(let permit)? = orders.first else { return XCTFail("\(orders)") }
        XCTAssertEqual(permit.target, Self.target)
        XCTAssertEqual(permit.session, Self.session)
        XCTAssertEqual(permit.access, .change)
        XCTAssertEqual(rig.send(.port(Self.target)), [.tellAgent(.allowed(.change))])
        XCTAssertEqual(rig.permission.state, .changing)
    }

    func testRow1AYesAfterAnEndGivesNoPort() {
        for cause in [Permission.EndCause.targetEnded, .sessionEnded, .prosperGone] {
            let rig = Rig(Self.ask)
            XCTAssertEqual(rig.send(.end(cause)), [.endCommands(cause), .closeQuestion, .closeTool])
            XCTAssertEqual(rig.send(Array(Self.changing.dropFirst())), [], "\(cause)")
            XCTAssertFalse(rig.askedForPort)
        }
        for steps in [Self.bar, Self.macOS, Self.check] {
            let rig = Rig(steps)
            _ = rig.send(.end(.targetEnded))
            XCTAssertEqual(rig.send(Array(Self.changing.dropFirst(steps.count))), [])
            XCTAssertFalse(rig.askedForPort, "ended after \(steps.count) steps")
        }
        let late = Rig(Self.port)
        XCTAssertEqual(late.send(.end(.sessionEnded)), [.endCommands(.sessionEnded), .closeTool])
        XCTAssertEqual(late.send(.port(Self.target)), [], "the port comes after the end")
        XCTAssertEqual(late.send(.command(.read, from: Self.session)), [.refuse(.ended(.sessionEnded))])
    }

    func testRow1NoAnswerFoldsTheQuestionAndIsNotANo() {
        let rig = Rig(Self.ask)
        XCTAssertEqual(rig.send(.tick, after: .milliseconds(599_999)), [])
        // No tick in between: the yes itself finds the time over.
        XCTAssertEqual(rig.send(.button(.allowReadingAndChanging), after: .milliseconds(1)),
                       [.foldQuestion, .tellAgent(.refused(.noAnswer))])
        XCTAssertEqual(rig.send(.barShown), [])
        XCTAssertFalse(rig.askedForPort)
        XCTAssertEqual(rig.send(Self.ask), [.showQuestion(.change, readsAlready: false), .tellAgent(.asking)])

        let macOS = Rig(Self.macOS)
        XCTAssertEqual(macOS.send(.macOSAnswered(true), after: .seconds(3_600)), [.checkSession], "only our question has a time")

        let reads = Rig(Self.reading + Self.ask)
        XCTAssertEqual(reads.send(.tick, after: .seconds(600)), [.foldQuestion, .tellAgent(.refused(.noAnswer))])
        XCTAssertEqual(reads.permission.state, .reading(nil))
        XCTAssertEqual(reads.send(Self.ask), [.showQuestion(.change, readsAlready: true), .tellAgent(.asking)])
    }

    func testRow2YesTwiceIsOneYesAndStopWins() {
        let rig = Rig(Self.bar)
        XCTAssertEqual(rig.send(.button(.allowReadingAndChanging)), [])
        XCTAssertEqual(rig.send(.button(.dontAllow)), [], "the question is gone")

        let stopLast = Rig(Self.ask)
        XCTAssertEqual(stopLast.send([.button(.allowReading), .end(.stopped), .barShown]),
                       [.closeQuestion, .showBar, .endCommands(.stopped), .rememberNo(.read), .closeTool])
        let stopFirst = Rig(Self.ask)
        XCTAssertEqual(stopFirst.send([.end(.stopped), .button(.allowReading), .barShown]),
                       [.endCommands(.stopped), .closeQuestion, .rememberNo(.read), .closeTool])
        XCTAssertFalse(stopLast.askedForPort || stopFirst.askedForPort)
    }

    func testStopStillCountsAsANoWhenAnotherEndCameFirst() {
        let rig = Rig(Self.changing.then(.command(.close, from: Self.session)))
        XCTAssertEqual(rig.send([.end(.stopped), .end(.stopped)]), [.rememberNo(.read)])
    }

    func testRow3AnotherProgramBehindTheNumberGetsNothingRead() {
        for found in [TargetToken(pid: 900, start: 6_000, version: 1), TargetToken(pid: 900, start: 5_000, version: 2)] {
            let rig = Rig(Self.port)
            XCTAssertEqual(rig.send(.port(found)), [.endCommands(.targetReplaced), .closeTool])
            XCTAssertEqual(rig.send(.command(.read, from: Self.session)), [.refuse(.ended(.targetReplaced))])
        }
        let search = Rig(Self.changed.then(.command(.read, from: Self.session)))
        XCTAssertEqual(search.send(.end(.targetReplaced)), [.endCommands(.targetReplaced)] + cleaning)
        XCTAssertEqual(search.send(.cleanedUp), [.closeTool], "no Put Back into another program")
    }

    func testRow4ANewSessionOfTheSameNameGetsNothing() {
        let later = Self.laterSession
        let rig = Rig(Self.changing)
        XCTAssertEqual(rig.send([.ask(.read, from: later), .command(.read, from: later), .command(.close, from: later)]),
                       [.tellAgent(.refused(.unknown)), .refuse(.unknown), .refuse(.unknown)])
        XCTAssertEqual(rig.permission.state, .changing)

        for found in [later, nil] {
            let asking = Rig(Self.check)
            XCTAssertEqual(asking.send(.sessionFound(found)), [.endCommands(.sessionEnded), .closeTool])
            XCTAssertFalse(asking.askedForPort)
        }
    }

    /// Rows 5 and 6: during a wait, a search and a write. What the agent waits on is ended by the first order.
    func testRows5And6EndsDuringACommandAndDuringAWrite() {
        let causes: [(Permission.EndCause, offers: Bool)] = [(.sessionEnded, true), (.agentControlOff, false), (.extensionOff, false)]
        for (cause, offers) in causes {
            let last: Order = offers ? .offerPutBack(count: 2) : .closeTool
            let search = Rig(Self.changed.then(.command(.read, from: Self.session), .command(.change, from: Self.session)))
            XCTAssertEqual(search.send(.end(cause)), [.endCommands(cause)] + cleaning)
            XCTAssertEqual(search.send(.cleanedUp), [last])

            let writing = Rig(Self.changing + Self.write(1).then(.writeWanted))
            XCTAssertEqual(writing.send(.end(cause)), [.endCommands(cause), .finishWrite], "the write is whole first")
            XCTAssertEqual(writing.send(.writeWanted), [.refuse(.ended(cause))])
            XCTAssertEqual(writing.send(.writeDone(.changed(row: 2))), cleaning)
            XCTAssertEqual(writing.send(.cleanedUp), [last], "\(cause): the finished write counts too")

            // Switched on again: nothing is back.
            XCTAssertEqual(writing.send(Self.ask), [.tellAgent(.refused(.ended(cause)))])
            XCTAssertEqual(writing.send(.command(.read, from: Self.session)), [.refuse(.ended(cause))])
        }
        for cause in [Permission.EndCause.agentControlOff, .extensionOff] {
            XCTAssertEqual(Rig(Self.reading + Self.ask).send(.end(cause)), [.endCommands(cause), .closeQuestion] + cleaning)
        }
    }

    func testRow7TheToolDies() {
        let lists: [[Event]] = [[], Self.ask, Self.port, Self.reading, Self.changed.then(.command(.change, from: Self.session)),
                      Self.changing.then(.writeWanted)]
        for steps in lists {
            let rig = Rig(steps)
            XCTAssertEqual(rig.send(.toolGone), [.endCommands(.toolCrashed)])
            XCTAssertEqual(rig.permission.state, .ended(.toolCrashed, .closed(.gone)))
            XCTAssertEqual(rig.send([.putBack, .leave, .cleanedUp, .writeDone(.failed), .toolGone]), [], "no offer after a crash")
            XCTAssertEqual(rig.send(.tick, after: .seconds(700)), [])
        }
    }

    func testRow8AToolThatDoesNotAnswerIsEndedAfterTwoSeconds() {
        let lists: [[Event]] = [Self.ask.then(.end(.sessionEnded)), Self.ask.then(.button(.dontAllow)), Self.changed.then(.end(.stopped)),
                      Self.changing.then(.writeWanted, .end(.sessionEnded)),
                      Self.changed.then(.end(.stopped), .cleanedUp, .putBack),
                      Self.changed.then(.end(.stopped), .cleanedUp, .leave)]
        for steps in lists {
            let rig = Rig(steps)
            XCTAssertEqual(rig.send(.tick, after: .milliseconds(1_999)), [])
            XCTAssertEqual(rig.send(.tick, after: .milliseconds(1)), [.endToolProcess], "after \(steps.count) steps")
            XCTAssertEqual(rig.send([.tick, .cleanedUp, .putBack], after: .seconds(5)), [])
        }
        let atWork = Rig(Self.changing.then(.writeWanted))
        XCTAssertEqual(atWork.send(.tick, after: .seconds(60)), [], "only an end has this time")
    }

    func testRow9TheBarClosedOrNotShown() {
        let closed = Rig(Self.reading)
        XCTAssertEqual(closed.send(.end(.stopped)), [.endCommands(.stopped), .rememberNo(.read)] + cleaning)
        XCTAssertEqual(closed.send(.cleanedUp), [.closeTool], "nothing was changed: no offer")

        let noBar = Rig(Self.bar)
        XCTAssertEqual(noBar.send([.end(.noBar), .barShown, .macOSAnswered(true)]), [.endCommands(.noBar), .closeTool])
        XCTAssertFalse(noBar.askedForPort)
        let later = Rig(Self.changed)
        XCTAssertEqual(later.send([.end(.noBar), .cleanedUp]), [.endCommands(.noBar)] + cleaning + [.closeTool])
    }

    func testRow11PutBackCountsEachRowAndGoesOnAfterAFailure() {
        let rig = Rig(Self.changed + Self.write(3).then(.end(.sessionEnded), .cleanedUp))
        XCTAssertEqual(rig.send(.putBack), [.putBack(rows: [1, 2, 3])])
        XCTAssertEqual(rig.send([.putBack, .rowPutBack(row: 1, .back), .rowPutBack(row: 1, .back), .rowPutBack(row: 2, .failed)]), [])
        let orders = rig.send(.rowPutBack(row: 3, .different))
        XCTAssertEqual(orders.count, 2)
        XCTAssertEqual(orders.last, .closeTool)
        guard case .tellPutBack(let count)? = orders.first else { return XCTFail("\(orders)") }
        XCTAssertEqual([count.back, count.different, count.failed], [1, 1, 1])
    }

    func testRow12ProsperGoneLetsGoAtOnceAndLeavesNoTool() {
        let rig = Rig(Self.changed.then(.command(.change, from: Self.session)))
        XCTAssertEqual(rig.send(.end(.prosperGone)), [.endCommands(.prosperGone)] + cleaning, "no wait before the hold is let go")
        XCTAssertEqual(rig.send(.cleanedUp), [.closeTool])
        XCTAssertEqual(rig.send([.toolGone, .tick]), [])
        XCTAssertEqual(rig.permission.state, .ended(.prosperGone, .closed(.gone)))
    }

    // MARK: Put Back

    func testTheOfferStandsTenMinutesAndOnlyWhereTheProgramStillRuns() {
        for cause in Permission.EndCause.allCases {
            let offers = [.stopped, .closedByAgent, .sessionEnded].contains(cause)
            let rig = Rig(Self.changed.then(.end(cause)))
            XCTAssertEqual(rig.send(.cleanedUp), [offers ? .offerPutBack(count: 2) : .closeTool], "\(cause)")
        }
        let rig = Rig(Self.changed.then(.end(.stopped), .cleanedUp))
        XCTAssertEqual(rig.send([.end(.sessionEnded), .displayAway, .tick], after: .milliseconds(599_999)), [])
        XCTAssertEqual(rig.send(.putBack, after: .milliseconds(1)), [.closeTool], "too late, and no new port")
        XCTAssertEqual(rig.send(.undo(row: 1)), [.refuse(.nothingToUndo)])

        for cause in [Permission.EndCause.targetEnded, .targetReplaced, .extensionOff, .agentControlOff, .prosperGone] {
            let offered = Rig(Self.changed.then(.end(.stopped), .cleanedUp))
            XCTAssertEqual(offered.send([.end(cause), .putBack]), [.closeTool], "\(cause)")
            let between = Rig(Self.changed.then(.end(.stopped), .end(cause)))
            XCTAssertEqual(between.send([.end(.sessionEnded), .cleanedUp]), [.closeTool], "\(cause) while it cleans up")
        }
    }

    func testUndoAfterTheEndGoesThroughTheOffer() {
        let rig = Rig(Self.changed.then(.end(.stopped), .cleanedUp))
        XCTAssertEqual(rig.send(.undo(row: 1)), [.putBack(rows: [1])])
        XCTAssertEqual(rig.send(.undo(row: 1)), [.refuse(.nothingToUndo)])
        XCTAssertEqual(rig.send(.rowPutBack(row: 1, .back)).count, 1, "the count; the offer stands for the other row")
        XCTAssertEqual(rig.send(.putBack), [.putBack(rows: [2])])
        XCTAssertEqual(rig.send(.rowPutBack(row: 2, .back)).last, .closeTool)

        let left = Rig(Self.changed.then(.end(.stopped), .cleanedUp, .undo(row: 1), .leave))
        XCTAssertEqual(left.send(.rowPutBack(row: 1, .back)).last, .closeTool, "Leave drops the rows not yet put back")
        let late = Rig(Self.changed.then(.end(.stopped), .cleanedUp))
        _ = late.send(.undo(row: 1), after: .seconds(599))
        XCTAssertEqual(late.send(.rowPutBack(row: 1, .back), after: .seconds(1)).last, .closeTool, "the ten minutes are over")
    }

    func testUndoWhileThePermissionStandsIsAWriteAndTheChangeIsForgotten() {
        let rig = Rig(Self.changed)
        XCTAssertEqual(rig.send([.undo(row: 9), .undo(row: 1), .undo(row: 2)]), [.refuse(.nothingToUndo), .write, .refuse(.busy)])
        XCTAssertEqual(rig.send([.writeDone(.undone(row: 1)), .writeDone(.changed(row: 7))]), [])
        XCTAssertEqual(rig.permission.changes, [2], "a result without a write counts for nothing")
        XCTAssertEqual(rig.send([.end(.stopped), .cleanedUp]).last, .offerPutBack(count: 1))
    }

    // MARK: Stop, a switch and the tool's end around Put Back

    /// After the agent's own `lab.close` nobody has said no yet.
    func testStopDuringTheOfferIsOneNoAndTheOfferStays() {
        let offer = Self.changed.then(.command(.close, from: Self.session), .cleanedUp)
        let rig = Rig(offer)
        XCTAssertEqual(rig.send(.end(.stopped)), [.rememberNo(.read)])
        XCTAssertEqual(rig.send(.end(.stopped)), [], "once")
        XCTAssertEqual(rig.send(.tick, after: .milliseconds(599_999)), [], "its ten minutes go on")
        XCTAssertEqual(rig.send(.undo(row: 1)), [.putBack(rows: [1])])
        XCTAssertEqual(rig.send(.end(.stopped)), [], "and not once more for the other state")

        let running = Rig(offer.then(.putBack))
        XCTAssertEqual(running.send([.end(.stopped), .end(.stopped)]), [.rememberNo(.read)])
        XCTAssertEqual(running.send([.rowPutBack(row: 1, .back), .rowPutBack(row: 2, .back)]).last, .closeTool, "it goes on")

        let stopped = Rig(Self.changed.then(.end(.stopped), .cleanedUp))
        XCTAssertEqual(stopped.send(.end(.stopped)), [], "the no was given at the end")
        XCTAssertEqual(Rig(offer).send(.leave), [.closeTool], "the offer's own bar closed is no no")
        XCTAssertEqual(Rig(offer.then(.undo(row: 1))).send(.leave), [])
        XCTAssertEqual(Rig(offer).send(.end(.sessionEnded)), [], "only Stop is one")
    }

    /// #3533: Ask Me Again takes the no back, so a Stop after it is a new one.
    func testStopAfterAskMeAgainIsANoOfItsOwn() {
        let close = Self.changed.then(.command(.close, from: Self.session))
        let lists: [(String, [Event])] = [("ending cleaning", close), ("ending write", Self.changed.then(.writeWanted, .command(.close, from: Self.session))),
                                          ("offered", close.then(.cleanedUp)), ("putting back", close.then(.cleanedUp, .putBack))]
        for (state, steps) in lists {
            let rig = Rig(steps)
            XCTAssertEqual(rig.send([.end(.stopped), .end(.stopped)]), [.rememberNo(.read)], state)
            XCTAssertEqual(rig.send([.askMeAgain, .askMeAgain]), [], state)
            XCTAssertEqual(rig.send([.end(.stopped), .end(.stopped)]), [.rememberNo(.read)], "\(state): the second no, once")
            XCTAssertEqual(Self.name(rig.permission.state), state, "nothing else changes")
        }
        let later = Rig(close.then(.end(.stopped), .askMeAgain, .cleanedUp))
        XCTAssertEqual(later.send(.end(.stopped)), [.rememberNo(.read)], "taken back before the offer, said in it")
        let over = Rig(close.then(.cleanedUp, .end(.stopped), .leave, .askMeAgain))
        XCTAssertEqual(over.send(.end(.stopped)), [], "nothing is left to stop")
    }

    private static func permits(_ orders: [Order]) -> [PortPermit] {
        orders.compactMap { if case .askForPort(let permit) = $0 { permit } else { nil } }
    }

    /// #3533: what the taker can tell a second honest permit from a copy by.
    func testEachYesGivesAPermitWithAHigherNumber() {
        let yes = Self.ask.then(.button(.allowReadingAndChanging), .macOSAnswered(true), .sessionFound(Self.session))
        let rig = Rig(Self.reading + yes.then(.port(nil)))
        XCTAssertEqual(Self.permits(rig.all).map(\.number), [1, 2])
        _ = rig.send(yes)
        let permits = Self.permits(rig.all)
        XCTAssertEqual(permits.map(\.number), [1, 2, 3])
        XCTAssertEqual(permits.dropFirst().map(\.access), [.change, .change])
        XCTAssertNotEqual(permits.dropFirst().first, permits.last, "alike but for the number")
        XCTAssertEqual(permits.last.map { [$0] }?.first?.number, 3, "a copy has the same")

        // A yes that got no permit through counts too.
        let refused = Rig(Self.reading + Self.ask.then(.button(.allowReadingAndChanging), .macOSAnswered(false)) + yes)
        XCTAssertEqual(Self.permits(refused.all).map(\.number), [1, 3])
        // A second press of the same button is no second yes.
        XCTAssertEqual(Self.permits(Rig(Self.bar.then(.button(.allowReadingAndChanging)) + Array(Self.port.dropFirst(2))).all).map(\.number), [1])

        XCTAssertEqual([0, 1, .max - 1, .max].map(Permission.number(after:)), [1, 2, .max, .max], "it neither traps nor begins again")
    }

    /// "Stop All Use of Process Lab": the same event to each permission.
    func testStopAllGivesOneNoEachAndLeavesTheOffers() {
        let changing = Rig(Self.changed), asking = Rig(Self.ask)
        let offering = Rig(Self.changed.then(.command(.close, from: Self.session), .cleanedUp))
        XCTAssertEqual(offering.send(.tick, after: .seconds(300)), [])
        let all = [changing, offering, asking]
        XCTAssertEqual(all.map { $0.send(.end(.stopped)) }, [
            [.endCommands(.stopped), .rememberNo(.read)] + cleaning,
            [.rememberNo(.read)],
            [.endCommands(.stopped), .closeQuestion, .rememberNo(.read), .closeTool],
        ])
        XCTAssertEqual(all.map { $0.send(.end(.stopped)) }, [[], [], []], "pressed twice")
        XCTAssertEqual(changing.send(.cleanedUp), [.offerPutBack(count: 2)])
        XCTAssertEqual(offering.send(.tick, after: .milliseconds(299_999)), [])
        XCTAssertEqual(offering.send(.tick, after: .milliseconds(1)), [.closeTool], "ten minutes from its own start")
        XCTAssertEqual(changing.send(.tick, after: .milliseconds(599_999)), [])
        XCTAssertEqual(changing.send(.putBack), [.putBack(rows: [1, 2])])
    }

    func testAnEndDuringPutBackFinishesTheRowInHandBeforeTheToolCloses() {
        let running = Self.changed.then(.command(.close, from: Self.session), .cleanedUp, .putBack)
        for cause in Permission.EndCause.allCases where ![.stopped, .closedByAgent, .sessionEnded].contains(cause) {
            let rig = Rig(running)
            XCTAssertEqual(rig.send(.end(cause)), [.finishWrite], "\(cause)")
            // Row 1 was answered before the order arrived: row 2 can be in hand, so this is no answer to it.
            XCTAssertEqual(rig.send([.rowPutBack(row: 1, .back), .end(cause), .putBack, .leave]), [], "\(cause)")
            XCTAssertEqual(rig.send(.writeDone(.failed)), [.closeTool], "holds and hits went before the offer")
            XCTAssertEqual(rig.send([.writeDone(.failed), .rowPutBack(row: 2, .back), .toolGone]), [])
        }
        let silent = Rig(running)
        XCTAssertEqual(silent.send(.end(.agentControlOff), after: .seconds(1)), [.finishWrite])
        XCTAssertEqual(silent.send(.rowPutBack(row: 1, .back), after: .milliseconds(1_999)), [])
        XCTAssertEqual(silent.send(.tick, after: .milliseconds(1)), [.endToolProcess], "2 s from the end on")
        XCTAssertEqual(silent.send([.writeDone(.failed), .toolGone]), [])
    }

    private static func isOver(_ state: Permission.State) -> Bool {
        switch state {
        case .ended(_, .closed), .refused: true
        case .none, .asking, .reading, .changing, .ending, .ended: false
        }
    }

    /// What a permission still holds. The private ones are found by name: a new name is red below.
    private static func kept(_ permission: Permission) -> [String] {
        let fields = Mirror(reflecting: permission).children.map { ($0.label ?? "", "\($0.value)") }
        let empty = ["changes": "[]", "saved": "0", "saving": "nil", "writes": "false"]
        let missing = Set(empty.keys).subtracting(fields.map(\.0)).map { "no field \($0)" }
        let filled = fields.filter { name, value in empty[name].map { $0 != value } ?? false }.map(\.0)
        return (filled + missing).sorted()
    }

    func testNothingIsKeptAfterTheLastState() {
        let save = Event.command(.save(bytes: 5), from: Self.session)
        let full = Self.changed.then(save, .saveDone(wrote: 5), save), writing = full.then(.writeWanted)
        XCTAssertEqual(Self.kept(Rig(writing).permission), ["changes", "saved", "saving", "writes"])
        let offer = full.then(.command(.close, from: Self.session), .cleanedUp)
        XCTAssertEqual(Self.kept(Rig(offer).permission), ["changes"], "the files went before the offer")

        let silentAfter: [[Event]] = [writing.then(.end(.stopped)), full.then(.end(.stopped)), offer.then(.undo(row: 1)),
                                      offer.then(.undo(row: 1), .end(.extensionOff))]
        for steps in [full, writing, offer] + silentAfter {
            let rig = Rig(steps)
            _ = rig.send(.toolGone)
            XCTAssertTrue(Self.isOver(rig.permission.state))
            XCTAssertEqual(Self.kept(rig.permission), [], "the tool went after \(steps.suffix(2))")
        }
        for steps in silentAfter {
            let rig = Rig(steps)
            XCTAssertEqual(rig.send(.tick, after: .seconds(2)), [.endToolProcess])
            XCTAssertEqual(Self.kept(rig.permission), [], "silent after \(steps.suffix(2))")
        }
        let closes: [[Event]] = [offer.then(.leave), offer.then(.end(.extensionOff)), full.then(.end(.noBar), .cleanedUp),
                                 offer.then(.undo(row: 1), .end(.extensionOff), .writeDone(.failed))]
        for steps in closes {
            let rig = Rig(steps)
            XCTAssertEqual(rig.all.last, .closeTool)
            XCTAssertEqual(Self.kept(rig.permission), [], "closed after \(steps.suffix(2))")
        }
        let late = Rig(offer)
        XCTAssertEqual(late.send(.tick, after: .seconds(600)), [.closeTool])
        XCTAssertEqual(Self.kept(late.permission), [])
    }

    // MARK: Yes, no and what may be done

    func testReadingStandsWhenOnlyChangingIsRefused() {
        for button in [Permission.Button.dontAllow, .allowReading] {
            let rig = Rig(Self.reading + Self.ask)
            XCTAssertEqual(rig.send(.button(button)), [.closeQuestion, .rememberNo(.change), .tellAgent(.refused(.byPerson))])
            XCTAssertEqual(rig.send(.command(.read, from: Self.session)), [.run(.read)])
            XCTAssertEqual(rig.send(Self.ask), [.tellAgent(.refused(.byPerson))])
            XCTAssertEqual(rig.send([.askMeAgain] + Self.ask), [.showQuestion(.change, readsAlready: true), .tellAgent(.asking)])
        }
        let yes: [Event] = Self.ask.then(.button(.allowReadingAndChanging))
        let noes: [[Event]] = [[.macOSAnswered(false)], [.macOSAnswered(true), .sessionFound(Self.session), .port(nil)]]
        for no in noes {
            let rig = Rig(Self.reading + yes)
            XCTAssertEqual(rig.send(no).last, .tellAgent(.refused(.byMacOS)))
            XCTAssertEqual(rig.permission.state, .reading(nil))
        }
        let first = Rig(Self.ask.then(.button(.allowReading), .barShown, .macOSAnswered(true), .sessionFound(Self.session)))
        XCTAssertEqual(first.send(.port(Self.target)), [.tellAgent(.allowed(.read))])
        XCTAssertEqual(first.send([.writeWanted, .command(.change, from: Self.session)]), [.refuse(.readOnly), .refuse(.readOnly)])
        XCTAssertEqual(first.send(Self.ask).first, .showQuestion(.change, readsAlready: true), "it may ask once more")
    }

    func testAQuestionForReadingNeverGivesChanging() {
        let rig = Rig([.ask(.read, from: Self.session), .button(.allowReadingAndChanging)] + Array(Self.port.dropFirst(2)).then(.port(Self.target)))
        XCTAssertEqual(rig.permission.state, .reading(nil))
        XCTAssertEqual(rig.send(.writeWanted), [.refuse(.readOnly)])
    }

    func testANoCountsForTheProgramUntilTheSessionEnds() {
        let rig = Rig(Self.ask)
        XCTAssertEqual(rig.send(.button(.dontAllow)),
                       [.closeQuestion, .rememberNo(.read), .tellAgent(.refused(.byPerson)), .closeTool])
        XCTAssertEqual(rig.send([.end(.targetEnded)] + Self.ask), [.tellAgent(.refused(.byPerson))])

        var noes = AgentRefusals()
        noes.remember(.read, Self.program, in: Self.session)
        noes.remember(.change, Self.program, in: Self.session)
        XCTAssertEqual(noes.refused(Self.program, in: Self.session), .read, "a smaller no does not lift the larger")
        XCTAssertNil(noes.refused(Self.program, in: Self.laterSession))
        XCTAssertNil(noes.refused(ProgramIdentity(path: "/Users/example/Other.app", id: Self.program.id), in: Self.session))
        // The program was started again: a new tool, the same no.
        XCTAssertEqual(Rig(Self.ask, refused: noes.refused(Self.program, in: Self.session)).all, [.tellAgent(.refused(.byPerson))])

        noes.remember(.read, Self.program, in: Self.laterSession)
        noes.ended(Self.session)
        XCTAssertNil(noes.refused(Self.program, in: Self.session))
        XCTAssertEqual(noes.refused(Self.program, in: Self.laterSession), .read)
        noes.askAgain(Self.program, in: Self.laterSession)
        XCTAssertEqual(noes, AgentRefusals())

        XCTAssertEqual(Rig(Self.ask, refused: .change).all.first, .showQuestion(.read, readsAlready: false),
                       "changing was refused before the restart: the question offers reading")
    }

    func testSavedFilesCountTogetherAgainst64MB() {
        let rig = Rig(Self.reading), mb: UInt64 = 1 << 20
        func save(_ bytes: UInt64) -> [Order] { rig.send(.command(.save(bytes: bytes), from: Self.session)) }
        XCTAssertEqual(save(64 * mb + 1), [.refuse(.tooLarge)])
        XCTAssertEqual(save(.max), [.refuse(.tooLarge)])
        XCTAssertEqual(save(40 * mb), [.run(.save(bytes: 40 * mb))])
        XCTAssertEqual(save(1), [.refuse(.busy)])
        _ = rig.send([.saveDone(wrote: .max), .saveDone(wrote: 5)])
        XCTAssertEqual(rig.permission.saved, 40 * mb, "never more than was asked for, and once")
        XCTAssertEqual(save(24 * mb + 1), [.refuse(.tooLarge)])
        _ = save(24 * mb) + rig.send(.saveDone(wrote: 0))
        XCTAssertEqual(save(24 * mb), [.run(.save(bytes: 24 * mb))], "a save that failed takes nothing")
        _ = rig.send(.saveDone(wrote: 24 * mb))
        XCTAssertEqual(save(1), [.refuse(.tooLarge)])
    }

    func testTimeNeverGoesBack() {
        let rig = Rig(Self.ask)
        XCTAssertEqual(rig.send(.tick, after: .seconds(-50)), [])
        XCTAssertEqual(rig.send(.tick, after: .seconds(649)), [])
        XCTAssertEqual(rig.send(.tick, after: .seconds(1)).first, .foldQuestion)
    }

    // MARK: Every state with every event

    private static let events: [(String, Event)] = {
        var list: [(String, Event)] = [
            ("ask read", .ask(.read, from: session)), ("ask change", .ask(.change, from: session)),
            ("ask elsewhere", .ask(.read, from: laterSession)),
            ("don't", .button(.dontAllow)), ("allow read", .button(.allowReading)), ("allow change", .button(.allowReadingAndChanging)),
            ("bar", .barShown), ("macOS yes", .macOSAnswered(true)), ("macOS no", .macOSAnswered(false)),
            ("session same", .sessionFound(session)), ("session other", .sessionFound(laterSession)), ("session none", .sessionFound(nil)),
            ("port same", .port(target)), ("port other", .port(TargetToken(pid: 900, start: 1, version: 1))), ("port none", .port(nil)),
            ("read", .command(.read, from: session)), ("change", .command(.change, from: session)),
            ("save", .command(.save(bytes: 5), from: session)), ("close", .command(.close, from: session)),
            ("read elsewhere", .command(.read, from: laterSession)), ("save done", .saveDone(wrote: 5)),
            ("write", .writeWanted), ("written", .writeDone(.changed(row: 3))), ("undone", .writeDone(.undone(row: 1))),
            ("write failed", .writeDone(.failed)), ("cleaned", .cleanedUp), ("put back", .putBack),
            ("undo 1", .undo(row: 1)), ("undo 2", .undo(row: 2)), ("undo 9", .undo(row: 9)),
            ("row 1", .rowPutBack(row: 1, .back)), ("row 2", .rowPutBack(row: 2, .failed)), ("row 9", .rowPutBack(row: 9, .different)),
            ("leave", .leave), ("tool gone", .toolGone), ("ask me again", .askMeAgain), ("display", .displayAway),
            ("tick", .tick), ("2 s", .tick), ("10 min", .tick),
        ]
        list += Permission.EndCause.allCases.map { ("end \($0)", .end($0)) }
        return list
    }()

    private static func wait(_ name: String) -> Duration { name == "2 s" ? .seconds(2) : name == "10 min" ? .seconds(600) : .zero }

    private static func text(_ orders: [Order]) -> String {
        orders.map { order in
            if case .askForPort(let permit) = order { return "askForPort(\(permit.access))" }
            return "\(order)".replacing(/(?:[A-Z]\w*\.)+/, with: "")
        }.joined(separator: " ")
    }

    private static func name(_ state: Permission.State) -> String {
        func step(_ question: Permission.Question) -> String {
            switch question.step {
            case .question: "question"
            case .bar: "bar"
            case .macOS: "macOS"
            case .session: "session"
            case .port: "port"
            }
        }
        return switch state {
        case .none: "none"
        case .asking(let question): "asking " + step(question)
        case .reading(nil): "reading"
        case .reading(let question?): "reading " + step(question)
        case .changing: "changing"
        case .ending(_, .write, _, _): "ending write"
        case .ending(_, .cleaning, _, _): "ending cleaning"
        case .ended(_, .offered): "offered"
        case .ended(_, .puttingBack): "putting back"
        case .ended(_, .closed(.waiting)): "closing"
        case .ended(_, .closed(.gone)): "gone"
        case .refused(.waiting): "refused closing"
        case .refused(.gone): "refused"
        }
    }

    /// `event | orders | state after`, one a line. What is not named gives no order and leaves the state.
    private static func cells(_ text: String) -> [String: [String]] {
        var cells: [String: [String]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 3 else { XCTFail("\(line)"); continue }
            for event in parts[0].split(separator: ",") { cells[event.trimmingCharacters(in: .whitespaces)] = [parts[1], parts[2]] }
        }
        return cells
    }

    /// The ends of a state in which the permission still stands.
    private static func ends(_ last: String, _ after: String, question: Bool = false) -> String {
        let close = question ? " closeQuestion" : ""
        return Permission.EndCause.allCases.map { cause in
            "end \(cause) | endCommands(\(cause))\(close)\(cause == .stopped ? " rememberNo(read)" : "") \(last) | \(after)\n"
        }.joined() + "close | endCommands(closedByAgent)\(close) \(last) | \(after)\ntool gone | endCommands(toolCrashed) | gone\n"
    }

    private static let table: [(state: String, steps: [Event], cells: String)] = {
        let noPort = ends("closeTool", "closing"), letGo = ends("letGoOfHolds deleteSearch", "ending cleaning")
        let open = noPort + """
        ask read, ask change | tellAgent(asking) |
        read, change, save, write | refuse(asking) |
        undo 1, undo 2, undo 9 | refuse(nothingToUndo) |

        """
        let reads = letGo + """
        ask read | tellAgent(allowed(read)) |
        ask change | tellAgent(asking) |
        read | run(read) |
        change, write | refuse(readOnly) |
        save | run(save(bytes: 5)) |
        undo 1, undo 2, undo 9 | refuse(nothingToUndo) |

        """
        let changes = """
        ask read, ask change | tellAgent(allowed(change)) |
        read | run(read) |
        change | run(change) |
        save | run(save(bytes: 5)) |

        """
        let over = """
        ask read, ask change | tellAgent(refused(ended(closedByAgent))) |
        read, change, save, close, write | refuse(ended(closedByAgent)) |

        """
        let forbids = "end targetEnded, end targetReplaced, end extensionOff, end agentControlOff, end prosperGone, "
            + "end toolCrashed, end noBar, end refusedByMacOS, end noPort"
        let no = """
        ask read, ask change | tellAgent(refused(byPerson)) |
        read, change, save, close, write | refuse(byPerson) |
        undo 1, undo 2, undo 9 | refuse(nothingToUndo) |

        """
        let silent = "| endToolProcess | gone\n"
        let more = reading + ask, moreYes = more.then(.button(.allowReadingAndChanging))
        let atEnd = changed.then(.command(.close, from: session)), offered = atEnd.then(.cleanedUp)
        var rows: [(state: String, steps: [Event], cells: String)] = []
        func add(_ state: String, _ steps: [Event], _ cells: String...) {
            rows.append((state, steps, cells.joined(separator: "\n")))
        }
        add("none", [], noPort, """
        ask read | showQuestion(read, readsAlready: false) tellAgent(asking) | asking question
        ask change | showQuestion(change, readsAlready: false) tellAgent(asking) | asking question
        read, change, save, write | refuse(notAllowedYet) |
        undo 1, undo 2, undo 9 | refuse(nothingToUndo) |
        """)
        add("asking question", ask, open, ends("closeTool", "closing", question: true), """
        don't | closeQuestion rememberNo(read) tellAgent(refused(byPerson)) closeTool | refused closing
        allow read, allow change | closeQuestion showBar | asking bar
        10 min | foldQuestion tellAgent(refused(noAnswer)) | none
        """)
        add("asking bar", bar, open, "bar | askMacOS | asking macOS")
        add("asking macOS", macOS, open, """
        macOS yes | checkSession | asking session
        macOS no | endCommands(refusedByMacOS) closeTool | closing
        """)
        add("asking session", check, open, """
        session same | askForPort(change) | asking port
        session other, session none | endCommands(sessionEnded) closeTool | closing
        """)
        add("asking port", port, open, """
        port same | tellAgent(allowed(change)) | changing
        port other | endCommands(targetReplaced) closeTool | closing
        port none | endCommands(noPort) closeTool | closing
        """)
        add("reading", reading, reads, "ask change | showQuestion(change, readsAlready: true) tellAgent(asking) | reading question")
        add("reading question", more, reads, ends("letGoOfHolds deleteSearch", "ending cleaning", question: true), """
        don't, allow read | closeQuestion rememberNo(change) tellAgent(refused(byPerson)) | reading
        allow change | closeQuestion askMacOS | reading macOS
        10 min | foldQuestion tellAgent(refused(noAnswer)) | reading
        """)
        add("reading macOS", moreYes, reads, """
        macOS yes | checkSession | reading session
        macOS no | tellAgent(refused(byMacOS)) | reading
        """)
        add("reading session", moreYes.then(.macOSAnswered(true)), reads, """
        session same | askForPort(change) | reading port
        session other, session none | endCommands(sessionEnded) letGoOfHolds deleteSearch | ending cleaning
        """)
        add("reading port", moreYes.then(.macOSAnswered(true), .sessionFound(session)), reads, """
        port same | tellAgent(allowed(change)) | changing
        port other | endCommands(targetReplaced) letGoOfHolds deleteSearch | ending cleaning
        port none | tellAgent(refused(byMacOS)) | reading
        """)
        add("changing", changed, changes + letGo, """
        write, undo 1, undo 2 | write |
        undo 9 | refuse(nothingToUndo) |
        """)
        add("changing", changed.then(.writeWanted), changes, ends("finishWrite", "ending write"), """
        write, undo 1, undo 2 | refuse(busy) |
        undo 9 | refuse(nothingToUndo) |
        """)
        add("ending write", changed.then(.writeWanted, .command(.close, from: session)), over, "2 s, 10 min " + silent, """
        undo 1, undo 2, undo 9 | refuse(ended(closedByAgent)) |
        written, undone, write failed | letGoOfHolds deleteSearch | ending cleaning
        end stopped | rememberNo(read) |
        tool gone | | gone
        """)
        add("ending cleaning", atEnd, over, "2 s, 10 min " + silent, """
        undo 1, undo 2, undo 9 | refuse(ended(closedByAgent)) |
        cleaned | offerPutBack(count: 2) | offered
        end stopped | rememberNo(read) |
        tool gone | | gone
        """)
        add("offered", offered, over, """
        put back | putBack(rows: [1, 2]) | putting back
        undo 1 | putBack(rows: [1]) | putting back
        undo 2 | putBack(rows: [2]) | putting back
        undo 9 | refuse(nothingToUndo) |
        \(forbids), leave, 10 min | closeTool | closing
        end stopped | rememberNo(read) |
        tool gone | | gone
        """)
        add("putting back", offered.then(.undo(row: 1)), over, "2 s, 10 min " + silent, """
        put back, undo 2 | putBack(rows: [2]) |
        undo 1, undo 9 | refuse(nothingToUndo) |
        row 1 | tellPutBack(PutBackCount(back: 1, different: 0, failed: 0)) | offered
        \(forbids) | finishWrite | ending write
        end stopped | rememberNo(read) |
        tool gone | | gone
        """)
        add("ending write", offered.then(.undo(row: 1), .end(.agentControlOff)), over, "2 s, 10 min " + silent, """
        undo 1, undo 2, undo 9 | refuse(ended(closedByAgent)) |
        written, undone, write failed | closeTool | closing
        end stopped | rememberNo(read) |
        tool gone | | gone
        """)
        add("closing", offered.then(.leave), over, "2 s, 10 min " + silent, """
        undo 1, undo 2, undo 9 | refuse(nothingToUndo) |
        tool gone | | gone
        """)
        add("gone", offered.then(.leave, .toolGone), over, "undo 1, undo 2, undo 9 | refuse(nothingToUndo) |")
        add("refused closing", ask.then(.button(.dontAllow)), no, "2 s, 10 min | endToolProcess | refused\n", """
        end sessionEnded, ask me again | | closing
        tool gone | | refused
        """)
        add("refused", ask.then(.button(.dontAllow), .toolGone), no, "end sessionEnded, ask me again | | gone")
        return rows
    }()

    func testEveryStateWithEveryEvent() {
        let names = Set(Self.events.map(\.0))
        XCTAssertEqual(names.count, Self.events.count)
        for (state, steps, text) in Self.table {
            XCTAssertEqual(Self.name(Rig(steps).permission.state), state, "the steps lead elsewhere")
            let elsewhere = "ask elsewhere | tellAgent(refused(unknown)) |\nread elsewhere | refuse(unknown) |\n"
            let cells = Self.cells(elsewhere + text)
            XCTAssertEqual(Set(cells.keys).subtracting(names), [], state)
            for (name, event) in Self.events {
                let rig = Rig(steps), cell = cells[name] ?? []
                let orders = rig.send(event, after: Self.wait(name))
                XCTAssertEqual(Self.text(orders), cell.first ?? "", "\(state), \(name)")
                let after = cell.last ?? ""
                XCTAssertEqual(Self.name(rig.permission.state), after.isEmpty ? state : after, "\(state), \(name)")
                // The same event again: nothing is ordered a second time but an answer or the run of a command.
                let again = rig.send(event).filter { order in
                    switch order {
                    case .tellAgent, .refuse, .run: false
                    default: orders.contains(order)
                    }
                }
                XCTAssertEqual(again, [], "\(state), \(name) twice")
            }
        }
    }

    func testNoStateIsStuck() {
        for (state, steps, _) in Self.table {
            let answers = Rig(steps)
            _ = answers.send([.end(.sessionEnded), .writeDone(.failed), .cleanedUp, .leave, .rowPutBack(row: 1, .back), .toolGone])
            XCTAssertEqual(Self.name(answers.permission.state), "gone", state)
            let silent = Rig(steps)
            _ = silent.send(.end(.sessionEnded))
            for wait in [2, 600, 2] { _ = silent.send(.tick, after: .seconds(wait)) }
            XCTAssertEqual(Self.name(silent.permission.state), "gone", "\(state), the tool never answers")
        }
    }

    // MARK: Random lists

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// What a made-up tool sees, kept apart from the state of the permission.
    private struct Tool {
        var asked: Permission.Access?, pressed: Permission.Access?, permit: PortPermit?, may: Permission.Access?
        var holding = false, over = false, dead = false, offered = false
        var once: Set<String> = [], putBack: Set<Int> = []
        /// A write of the agent, and the rows of Put Back not yet answered.
        var writing = false, rowsInHand: Set<Int> = [], finishing = false
        var writes = 0, changePorts = 0, rows = 0, rowsFinished = 0
        /// The number of the last permit it took.
        var last: UInt64 = 0

        mutating func take(_ event: Event, _ orders: [Order]) -> String? {
            if case .button(let button) = event, asked != nil {
                pressed = button == .dontAllow ? nil : button == .allowReading ? .read : .change
            }
            if case .port(target) = event, let permit, !over { may = permit.access }
            if case .port = event { permit = nil }
            if case .writeDone = event {
                writing = false
                if finishing { (rowsInHand, finishing) = ([], false) }
            }
            if case .rowPutBack(let row, _) = event { rowsInHand.remove(row) }
            // Each no can be said again after "Ask Me Again".
            if event == .askMeAgain { once.subtract(["no to change", "no to read"]) }
            for order in orders { if let problem = carryOut(order) { return "\(problem) at \(order)" } }
            if event == .toolGone { (holding, dead) = (false, true) }
            return nil
        }

        private mutating func carryOut(_ order: Order) -> String? {
            switch order {
            case .showQuestion(let access, readsAlready: _):
                (asked, pressed) = (access, nil)
                return over ? "a question after the end" : nil
            case .foldQuestion:
                asked = nil
                pressed = nil
            case .closeQuestion: asked = nil
            case .askForPort(let given):
                guard let yes = pressed, !over, !dead else { return "a port without a yes" }
                guard given.access == .read || yes == .change else { return "more than the yes" }
                guard given.target == target, given.session == session else { return "a port for another" }
                guard given.number > last else { return "a permit that was there before" }
                (permit, pressed, last) = (given, nil, given.number)
                if given.access == .change { changePorts += 1 }
            case .write:
                guard may == .change, !over, !dead else { return "a write without changing" }
                writes += 1
                writing = true
            case .run(let command):
                guard may != nil, !over, !dead else { return "a command without a permission" }
                if command == .change {
                    guard may == .change else { return "a change with reading" }
                    holding = true
                }
            case .showBar, .askMacOS, .checkSession: return over || dead ? "goes on after the end" : nil
            case .letGoOfHolds:
                holding = false
                return first("let go")
            case .endCommands:
                over = true
                return first("end")
            case .finishWrite:
                guard writing || !rowsInHand.isEmpty else { return "nothing to finish" }
                finishing = true
                if !writing { rowsFinished += 1 }
                return first(writing ? "finish" : "finish a row")
            case .deleteSearch: return first("delete")
            case .offerPutBack:
                offered = true
                return !over || holding ? "an offer too early" : first("offer")
            case .putBack(let given):
                guard offered, !dead, putBack.isDisjoint(with: given) else { return "put back without an offer, or twice" }
                putBack.formUnion(given)
                rowsInHand.formUnion(given)
                rows += given.count
            case .closeTool:
                if writing || !rowsInHand.isEmpty { return "closed in the middle of a write" }
                return holding ? "closed with a hold" : dead ? "closed when gone" : first("close")
            case .endToolProcess:
                if dead { return "ended when gone" }
                (holding, dead) = (false, true)
                return first("kill")
            case .rememberNo(let access): return first("no to \(access)")
            case .tellAgent, .refuse, .tellPutBack: break
            }
            return nil
        }

        private mutating func first(_ name: String) -> String? { once.insert(name).inserted ? nil : "a second time" }
    }

    /// The event a tool that works would send next, so that half of the way leads somewhere.
    private static func next(_ state: Permission.State, _ random: inout SplitMix) -> Event {
        switch name(state) {
        case "none", "reading": .ask(.change, from: session)
        case "asking question", "reading question": .button(.allowReadingAndChanging)
        case "asking bar": .barShown
        case "asking macOS", "reading macOS": .macOSAnswered(true)
        case "asking session", "reading session": .sessionFound(session)
        case "asking port", "reading port": .port(target)
        case "changing": [Event.command(.change, from: session), .writeWanted, .writeDone(.changed(row: .random(in: 1...4, using: &random)))]
            .randomElement(using: &random) ?? .tick
        case "ending write": .writeDone(.changed(row: 1))
        case "ending cleaning": .cleanedUp
        case "offered": .putBack
        case "putting back": .rowPutBack(row: .random(in: 1...4, using: &random), .back)
        default: .toolGone
        }
    }

    private static let silence: [(Event, Int)] = [(.end(.sessionEnded), 0), (.tick, 2), (.tick, 600), (.tick, 2)]

    func testTenThousandRandomListsKeepTheRules() {
        var random = SplitMix(state: 3071)
        var writes = 0, changePorts = 0, rows = 0, holds = 0, rowsFinished = 0
        for list in 0..<10_000 {
            let rig = Rig()
            var tool = Tool(), sent: [String] = []
            func send(_ event: Event, _ wait: Duration) -> Bool {
                let isStop = event == .end(.stopped) && wait == .zero && !Self.isOver(rig.permission.state)
                sent.append("\(event) after \(wait)")
                let orders = rig.send(event, after: wait), isOver = Self.isOver(rig.permission.state)
                let left = isOver && (!rig.permission.changes.isEmpty || rig.permission.saved != 0)
                guard let problem = tool.take(event, orders) ?? (left ? "something is kept after the last state" : nil)
                    ?? (isStop && !tool.once.contains("no to read") ? "a Stop that is no no" : nil) else { return true }
                XCTFail("list \(list): \(problem)\n\(sent.joined(separator: "\n"))")
                return false
            }
            for _ in 0..<40 {
                let usual = Int.random(in: 0..<10, using: &random) < 7
                let event = usual ? Self.next(rig.permission.state, &random) : Self.events.randomElement(using: &random)?.1 ?? .tick
                let wait: Duration = switch Int.random(in: 0..<200, using: &random) {
                case 0: .seconds(600)
                case 1...3: .seconds(2)
                case 4...40: .milliseconds(100)
                default: .zero
                }
                guard send(event, wait) else { return }
                if tool.holding { holds += 1 }
            }
            for (event, wait) in Self.silence {
                guard send(event, .seconds(wait)) else { return }
            }
            guard !tool.holding, Self.name(rig.permission.state) == "gone" else { return XCTFail("list \(list): a hold is left") }
            guard Self.kept(rig.permission) == [] else { return XCTFail("list \(list): kept \(Self.kept(rig.permission))") }
            writes += tool.writes
            rowsFinished += tool.rowsFinished
            changePorts += tool.changePorts
            rows += tool.rows
        }
        for (what, count) in [("writes", writes), ("ports", changePorts), ("rows put back", rows), ("holds", holds)] {
            XCTAssertGreaterThan(count, 500, "the lists reach too few \(what)")
        }
        XCTAssertGreaterThan(rowsFinished, 20, "the lists reach too few ends during Put Back")
    }

    // MARK: The source

    func testAPermitIsMadeInOnePlaceAndNoBranchIsLeftToADefault() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources", isDirectory: true)
        let source = try String(contentsOf: dir.appendingPathComponent("ProcessMemoryCore/AgentPermission.swift"), encoding: .utf8)
        XCTAssertEqual(source.matches(of: /PortPermit\(/).count, 1)
        XCTAssertEqual(source.matches(of: /func allowed\([^\n]*\n[^\n]*\n        permits = [^\n]*\n[^\n]*PortPermit\(target:/).count, 1, "behind the button, and counted")
        XCTAssertEqual(source.matches(of: /\bpermits (?:=|\+=|&\+=)/.wordBoundaryKind(.simple)).count, 1, "counted nowhere else")
        let type = try XCTUnwrap(source.firstMatch(of: /public struct PortPermit: Hashable, Sendable \{(?s:.*?)\n\}/)).output
        XCTAssertEqual(type.matches(of: /init\(/).count, 1)
        XCTAssertTrue(type.contains("    fileprivate init("))
        // Nothing public carries one but the order to ask for the port.
        let carriers = source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains("PortPermit") && !$0.hasPrefix("//") }
        XCTAssertEqual(carriers, [
            "public struct PortPermit: Hashable, Sendable {",
            "case askForPort(PortPermit)",
            "case question, bar(PortPermit), macOS(PortPermit), session(PortPermit), port(PortPermit)",
            "let permit = PortPermit(target: target, session: session, number: permits, access: question.wants == .read ? .read : access)",
        ])
        XCTAssertEqual(source.matches(of: /\n        enum Step: Equatable, Sendable \{\n            case question, bar\(/).count, 1)
        XCTAssertEqual(source.matches(of: /\n        var step = Step\.question\n/).count, 1, "not public, for reading either")
        XCTAssertTrue(source.firstMatch(of: /extension PortPermit|unsafeBitCast|\bdefault:|case _/.wordBoundaryKind(.simple)) == nil)
    }
}

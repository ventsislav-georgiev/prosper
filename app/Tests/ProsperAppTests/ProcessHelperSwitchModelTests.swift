import Foundation
import ProcessHelperCore
@testable import ProcessHelperAppSide
@testable import ProsperApp
import XCTest

/// #3202: macOS' list of background items and the root helper, made up. `log` has what was asked of them, in order; looking at the
/// status is only counted.
final class MadeUpHelper: @unchecked Sendable {
    struct Refused: Error {}
    private let lock = NSLock()
    private var _log: [String] = [], _looks = 0, _status = ProcessHelperStatus.unknown, _afterRegister = ProcessHelperStatus.enabled, _refuses = false
    private var _holdsUnregister = false, _unregistered: (@Sendable (Bool) -> Void)?, _version = ProcessHelper.version, _isOn = false
    private var _onAnswer: HelperResult? = .done, _offAnswer: HelperResult? = .done, _read: HelperResult?, _isSilent = false, _holdsOn = false
    private var _held: HelperLine.SwitchReply?, _yesIsLost = false, _lost: (@Sendable () -> Void)?
    private var _lostOffs = 0
    private var _refusals = 0, _waits: [TimeInterval] = [], _holdsWaitFrom = Int.max, _registerGate: DispatchSemaphore?
    private var _checks = 0, _oursTimes = Int.max, _gate: DispatchSemaphore?

    private func with<T>(_ body: () -> T) -> T { lock.withLock(body) }
    var log: [String] { with { _log } }
    var looks: Int { with { _looks } }
    var status: ProcessHelperStatus { get { with { _status } } set { with { _status = newValue } } }
    var afterRegister: ProcessHelperStatus { get { with { _afterRegister } } set { with { _afterRegister = newValue } } }
    var refuses: Bool { get { with { _refuses } } set { with { _refuses = newValue } } }
    /// So many times from now on.
    var refusals: Int { get { with { _refusals } } set { with { _refusals = newValue } } }
    /// The next register waits for this.
    var registerGate: DispatchSemaphore? { get { with { _registerGate } } set { with { _registerGate = newValue } } }
    /// The pauses between two tries, in seconds that nobody waits.
    var waits: [TimeInterval] { with { _waits } }
    /// From this pause on (the first is 1) they do not end by themselves.
    var holdsWaitFrom: Int { get { with { _holdsWaitFrom } } set { with { _holdsWaitFrom = newValue } } }
    @Sendable func wait(_ seconds: TimeInterval) async {
        let number = with { _waits.append(seconds); return _waits.count }
        while number >= holdsWaitFrom, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
    }
    var holdsUnregister: Bool { get { with { _holdsUnregister } } set { with { _holdsUnregister = newValue } } }
    var version: Int32 { get { with { _version } } set { with { _version = newValue } } }
    /// What the helper's own file says.
    var isOn: Bool { get { with { _isOn } } set { with { _isOn = newValue } } }
    /// nil: the connection is lost.
    var onAnswer: HelperResult? { get { with { _onAnswer } } set { with { _onAnswer = newValue } } }
    var offAnswer: HelperResult? { get { with { _offAnswer } } set { with { _offAnswer = newValue } } }
    /// So many times "off" gets no answer.
    var lostOffs: Int { get { with { _lostOffs } } set { with { _lostOffs = newValue } } }
    /// nil: what the file says.
    var read: HelperResult? { get { with { _read } } set { with { _read = newValue } } }
    /// Reads and the version get no answer.
    var isSilent: Bool { get { with { _isSilent } } set { with { _isSilent = newValue } } }
    var holdsOn: Bool { get { with { _holdsOn } } set { with { _holdsOn = newValue } } }
    /// The helper stored the yes, and its answer does not arrive.
    var yesIsLost: Bool { get { with { _yesIsLost } } set { with { _yesIsLost = newValue } } }

    /// How often the signature was looked at, and how often it is right from now on.
    var checks: Int { with { _checks } }
    var oursTimes: Int { get { with { _oursTimes } } set { with { _oursTimes = newValue } } }
    /// The next look at the signature waits for this.
    var gate: DispatchSemaphore? { get { with { _gate } } set { with { _gate = newValue } } }
    @Sendable func isOurs() -> Bool {
        XCTAssertFalse(Thread.isMainThread)
        _ = gate?.wait(timeout: .now() + 5)
        return with {
            _checks += 1
            guard _oursTimes > 0 else { return false }
            _oursTimes -= 1
            return true
        }
    }

    func note(_ what: String) { with { _log.append(what) } }
    func forget() { with { _log = []; _looks = 0 } }
    func finishUnregister(_ isGone: Bool = true) {
        let done = with { defer { _unregistered = nil }; _status = isGone ? .unknown : _status; return _unregistered }
        done?(isGone)
    }
    /// The person answers macOS.
    func person(_ result: HelperResult) {
        let reply = with { defer { _held = nil }; if result == .done { _isOn = true }; return _held }
        XCTAssertTrue(reply != nil, "a question is out")
        reply?(result.rawValue)
    }

    func loseTheConnection() { with { _lost }?() }

    struct Registrar: ProcessHelperRegistrar {
        let far: MadeUpHelper
        func status() -> ProcessHelperStatus {
            XCTAssertFalse(Thread.isMainThread)
            return far.with { far._looks += 1; return far._status }
        }
        func register() throws {
            XCTAssertFalse(Thread.isMainThread)
            far.note("register")
            _ = far.registerGate?.wait(timeout: .now() + 20)
            let isRefused = far.with {
                guard far._refusals > 0 else { return far._refuses }
                far._refusals -= 1
                return true
            }
            if isRefused { throw Refused() }
            far.status = far.afterRegister
            if far.afterRegister == .needsApproval { throw Refused() }      // as SMAppService.h says
        }
        func unregister(_ done: @escaping @Sendable (Bool) -> Void) {
            XCTAssertFalse(Thread.isMainThread)
            far.note("unregister")
            far.with { far._unregistered = done }
            if !far.holdsUnregister { far.finishUnregister() }
        }
        func openLoginItems() { far.note("login items") }
    }

    @Sendable func connect(_ lost: @escaping @Sendable () -> Void) -> HelperLine {
        note("connect")
        with { _lost = lost }
        return HelperLine(send: { [self] _, reply in
            note("read")
            isSilent ? lost() : reply((read ?? (isOn ? .tooEarly : .switchedOff)).rawValue, nil)
        }, info: { [self] reply in
            note("info")
            isSilent ? lost() : reply(version, 1)
        }, setReads: { [self] on, _, reply in
            note(on ? "on" : "off")
            if on, holdsOn { return with { _held = reply } }
            if on, yesIsLost { isOn = true; return lost() }
            if !on, lostOffs > 0 { lostOffs -= 1; return lost() }
            guard let answer = on ? onAnswer : offAnswer else { return lost() }
            if answer == .done { isOn = on }
            if !on { with { defer { _held = nil }; return _held }?(HelperResult.switchedOff.rawValue) }
            reply(answer.rawValue)
        }, close: { [self] in note("close") })
    }
}

/// The switch with that helper. `kept` outlives it, as the settings do.
@MainActor
final class SwitchRig {
    let far: MadeUpHelper, flag = ProcessHelperFlag(), model: ProcessHelperSwitch
    var said: [String] = []
    final class Settings { var kept: ProcessHelperSwitch.Kept? }
    let settings: Settings

    init(_ far: MadeUpHelper = MadeUpHelper(), kept: ProcessHelperSwitch.Kept? = nil,
         system: OperatingSystemVersion = .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)) {
        let settings = Settings()
        settings.kept = kept
        (self.far, self.settings) = (far, settings)
        let client = ProcessHelperClient(flag, limit: 60, pause: 0, idle: 600, personLimit: 60, system: system,
                                         permit: { HelperPermit(form: HelperForm(1, 2, 3, 4), free: {}) }, connect: far.connect)
        model = ProcessHelperSwitch(.init(registrar: MadeUpHelper.Registrar(far: far), isOurs: far.isOurs, version: "7", strip: { far.note("strip") },
                                          load: { settings.kept }, save: { settings.kept = $0 }, pause: {}, unregisterLimit: 5, wait: far.wait), flag: flag, client: client)
        model.tell = { [weak self] in self?.said.append($0) }
    }
    static func on(_ far: MadeUpHelper = MadeUpHelper()) async -> SwitchRig {
        let rig = SwitchRig(far)
        await rig.live()
        rig.model.turnOn()
        await rig.reaches(.on(nil))
        far.forget()
        return rig
    }
    /// The extension is on, and the helper was looked at.
    func live() async {
        model.setLive(true)
        await eventually("offered") { model.state != .absent }
    }
    func reaches(_ state: ProcessHelperSwitch.State, line: UInt = #line) async {
        await eventually("\(state.name), not \(model.state.name), line \(line)") { model.state == state }
    }
    /// Long enough for whatever should not happen.
    func rest() async { try? await Task.sleep(for: .milliseconds(120)) }
}

/// #3202: the switch's steps and states. macOS, the helper and the settings are made up.
@MainActor
final class ProcessHelperSwitchModelTests: XCTestCase {
    private typealias State = ProcessHelperSwitch.State
    private typealias Kept = ProcessHelperSwitch.Kept
    private static let wayOn = ["strip", "register", "connect", "info", "off", "on"]
    private static let wayOff = ["off", "close", "unregister"]

    // MARK: on

    func testTheWholeWayOn() async {
        let rig = SwitchRig()
        rig.far.holdsOn = true
        await rig.live()
        XCTAssertEqual(rig.model.state, .off(nil))
        rig.model.turnOn()
        XCTAssertEqual(rig.model.state, .turningOn)
        rig.model.turnOn()
        await rig.reaches(.asking)
        rig.model.turnOn()
        await eventually("asked") { rig.far.log.last == "on" }
        XCTAssertEqual(rig.far.log, Self.wayOn, "pressed three times, done once; from off, whatever its file said")
        XCTAssertEqual(rig.settings.kept, Kept(version: "7", mayBeOn: true), "known before the answer")
        rig.far.person(.done)
        await rig.reaches(.on(nil))
        XCTAssertTrue(rig.flag.isOn)
        XCTAssertEqual(rig.far.log, Self.wayOn)
        XCTAssertEqual(rig.said, [State.turningOn, .asking, .on(nil)].compactMap(\.sentence))
    }

    func testEachNoIsOffWithItsOwnSentence() async {
        let all: [(HelperResult, ProcessHelperSwitch.Trouble)] = [(.declined, .declined), (.timeout, .timeout), (.busy, .busy), (.wrongUser, .wrongUser),
            (.notStored, .notStored), (.unreadable, .unreadable), (.notAllowed, .notAllowed), (.tooEarly, .other)]
        for (answer, trouble) in all {
            let rig = SwitchRig()
            rig.far.onAnswer = answer
            await rig.live()
            rig.model.turnOn()
            await rig.reaches(.off(trouble))
            XCTAssertFalse(rig.flag.isOn)
            XCTAssertEqual(rig.settings.kept, Kept(version: "7", mayBeOn: false), "\(answer)")
            XCTAssertEqual(rig.far.log, Self.wayOn + ["close"], "\(answer): not asked again")
            rig.far.onAnswer = .done
            rig.model.turnOn()
            await rig.reaches(.on(nil))
            XCTAssertEqual(rig.far.log.count { $0 == "register" }, 1, "it is registered already")
        }
        XCTAssertEqual(Set(ProcessHelperSwitch.Trouble.allCases.map(\.sentence)).count, ProcessHelperSwitch.Trouble.allCases.count)
    }

    /// No answer is not a no: a read tells.
    func testNoAnswerThenTheRead() async {
        let yes = SwitchRig()
        yes.far.yesIsLost = true
        await yes.live()
        yes.model.turnOn()
        await yes.reaches(.on(nil))
        XCTAssertEqual(yes.far.log, Self.wayOn + ["close", "connect", "read"])
        XCTAssertTrue(yes.flag.isOn)

        let no = SwitchRig()
        no.far.onAnswer = nil
        await no.live()
        no.model.turnOn()
        await no.reaches(.off(.silent))
        XCTAssertFalse(ProcessHelperSwitch.Trouble.silent.sentence.contains("administrator"), "never told as a refusal")
        XCTAssertFalse(no.flag.isOn)

        let never = SwitchRig()
        never.far.holdsOn = true
        await never.live()
        never.model.turnOn()
        await never.reaches(.asking)
        await eventually("asked") { never.far.log.last == "on" }
        never.far.isSilent = true
        never.far.loseTheConnection()
        await never.reaches(.on(.silent))
        XCTAssertEqual(never.settings.kept?.mayBeOn, true, "it may be on, so it is not shown as off")
    }

    func testAHelperThatNeverAnswers() async {
        let rig = SwitchRig()
        rig.far.isSilent = true
        await rig.live()
        rig.model.turnOn()
        await rig.reaches(.off(.silent))
        XCTAssertEqual(rig.far.log.count { $0 == "info" }, 2, "asked once more")
        XCTAssertFalse(rig.far.log.contains("on"))
    }

    func testNotApprovedThenApproved() async {
        let rig = SwitchRig()
        rig.far.afterRegister = .needsApproval
        await rig.live()
        rig.model.turnOn()
        await rig.reaches(.needsApproval(wasOn: false))
        XCTAssertEqual(rig.far.log, ["strip", "register"])
        rig.model.openLoginItems()
        XCTAssertEqual(rig.far.log.last, "login items")
        rig.model.appIsActive()
        await rig.rest()
        XCTAssertEqual(rig.model.state, .needsApproval(wasOn: false))
        XCTAssertEqual(rig.far.log.count, 3, "looked at, not registered again")
        rig.far.status = .enabled
        rig.model.appIsActive()
        await rig.rest()
        XCTAssertEqual(rig.model.state, .needsApproval(wasOn: false))
        XCTAssertEqual(rig.far.log.count, 3, "no window that explains it, no question")
        rig.model.isWanted = { true }
        rig.model.look()
        await rig.reaches(.on(nil))
        XCTAssertEqual(rig.far.log, ["strip", "register", "login items", "connect", "info", "off", "on"])
    }

    func testNotApprovedThenGivenUp() async {
        let rig = SwitchRig()
        rig.far.afterRegister = .needsApproval
        await rig.live()
        rig.model.turnOn()
        await rig.reaches(.needsApproval(wasOn: false))
        rig.model.turnOff()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.log, ["strip", "register", "unregister"], "it never ran, so its file says nothing")
        XCTAssertTrue(rig.settings.kept == nil)
    }

    func testRefusedOnceIsDueAgain() async {
        let rig = SwitchRig()
        rig.far.refuses = true
        await rig.live()
        rig.model.turnOn()
        await rig.reaches(.off(.refused))
        rig.far.refuses = false
        rig.model.turnOn()
        await rig.reaches(.on(nil))
    }

    func testAnOldHelper() async {
        let rig = SwitchRig()
        rig.far.version = ProcessHelper.version - 1
        await rig.live()
        rig.model.turnOn()
        await rig.reaches(.old)
        XCTAssertEqual(rig.far.log.filter { ["register", "unregister", "on"].contains($0) }, ["register", "unregister", "register"], "replaced once, not asked")
        XCTAssertFalse(rig.flag.isOn, "nothing is read through it")
        rig.far.version = ProcessHelper.version
        rig.model.turnOn()
        await rig.reaches(.on(nil))
    }

    // MARK: off

    func testTheWholeWayOff() async {
        let rig = await SwitchRig.on()
        rig.model.turnOff()
        XCTAssertEqual(rig.model.state, .turningOff)
        rig.model.turnOff()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.log, Self.wayOff, "its answer, then the connection, then macOS")
        XCTAssertFalse(rig.far.isOn || rig.flag.isOn)
        XCTAssertTrue(rig.settings.kept == nil)
    }

    func testOffWithoutItsYesChangesNothing() async {
        for (answer, doubt) in [(nil, .offSilent), (.notStored, .offNotStored)] as [(HelperResult?, ProcessHelperSwitch.Doubt)] {
            let rig = await SwitchRig.on()
            rig.far.offAnswer = answer
            rig.model.turnOff()
            await rig.reaches(.on(doubt))
            await rig.rest()
            XCTAssertFalse(rig.far.log.contains("unregister"), "\(doubt)")
            XCTAssertTrue(rig.flag.isOn && rig.model.state.isOn)
            XCTAssertEqual(rig.settings.kept, Kept(version: "7", mayBeOn: true))
            rig.far.offAnswer = .done
            rig.model.turnOff()
            await rig.reaches(.off(nil))
            XCTAssertEqual(rig.far.log.last, "unregister")
        }
    }

    /// The client answers nil at once for a moment after a connection.
    func testOffIsAskedOnceMore() async {
        let rig = await SwitchRig.on()
        rig.far.lostOffs = 1
        rig.model.turnOff()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.log.count { $0 == "off" }, 2)
        XCTAssertEqual(rig.far.log.suffix(3), Self.wayOff[...])
        XCTAssertFalse(rig.far.isOn)
    }

    func testOffWhileThePersonIsAsked() async {
        let rig = SwitchRig()
        rig.far.holdsOn = true
        await rig.live()
        rig.model.turnOn()
        await rig.reaches(.asking)
        await eventually("asked") { rig.far.log.last == "on" }
        rig.model.turnOff()
        await rig.reaches(.off(nil))
        await rig.rest()
        XCTAssertEqual(rig.model.state, .off(nil), "the answer to the old question counts no more")
        XCTAssertEqual(rig.far.log, Self.wayOn + Self.wayOff)
        XCTAssertEqual(rig.said, [State.turningOn, .asking, .turningOff, .off(nil)].compactMap(\.sentence), "nor is it told on the way")
    }

    /// macOS does not let it run: nobody can turn its file off, so that is said, and it stays registered.
    func testOffWhenTheHelperMayNotRun() async {
        let rig = await SwitchRig.on()
        rig.far.status = .needsApproval
        rig.model.turnOff()
        await rig.reaches(.needsApproval(wasOn: true))
        XCTAssertEqual(rig.far.log, ["close"])
        XCTAssertFalse(rig.model.state.canTurnOff)
        XCTAssertEqual(rig.settings.kept?.mayBeOn, true)
        rig.far.status = .enabled
        rig.model.appIsActive()
        await rig.reaches(.on(nil))
        XCTAssertFalse(rig.far.log.contains("on"), "nobody is asked again")
    }

    func testUnregisterThatNeverEnds() async {
        let rig = await SwitchRig.on()
        rig.far.holdsUnregister = true
        rig.model.turnOff()
        await eventually("asked") { rig.far.log.last == "unregister" }
        XCTAssertEqual(rig.model.state, .turningOff)
        rig.far.finishUnregister(false)
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.settings.kept, Kept(version: "", mayBeOn: false), "looked at again when the extension goes off")
    }

    // MARK: the start

    func testAPersonWhoNeverTurnedItOn() async {
        for kept in [nil, Kept(version: "6", mayBeOn: false)] {
            let rig = SwitchRig(kept: kept)
            rig.model.isWanted = { true }
            await rig.live()
            rig.model.look()
            rig.model.appIsActive()
            rig.model.setLive(true)
            await rig.rest()
            XCTAssertEqual(rig.far.log, [])
            XCTAssertEqual([rig.far.looks, rig.far.checks], [0, 1])
            XCTAssertEqual(rig.model.state, .off(nil))
            XCTAssertEqual(rig.settings.kept, kept)
        }
        let never = SwitchRig()
        never.model.setLive(false)
        await never.rest()
        XCTAssertEqual([never.far.log.count, never.far.looks, never.far.checks], [0, 0, 0], "off at launch")
    }

    func testTheNextStartAndTheWindow() async {
        let far = MadeUpHelper()
        (far.status, far.isOn) = (.enabled, true)
        let rig = SwitchRig(far, kept: Kept(version: "7", mayBeOn: true))
        rig.model.setLive(true)
        await eventually("raised") { rig.flag.isOn }
        await rig.rest()
        XCTAssertEqual(rig.model.state, .checking, "a setting proves nothing")
        XCTAssertEqual(far.log, [], "the helper is not started at login")
        rig.model.look()
        await rig.reaches(.on(nil))
        XCTAssertEqual(far.log, ["connect", "info", "read"])
        rig.model.appIsActive()
        await rig.rest()
        XCTAssertEqual(far.log.count, 3, "no window, no question")
        far.isSilent = true
        rig.model.look()
        await rig.reaches(.on(.silent))
        far.isSilent = false
        rig.model.isWanted = { true }
        rig.model.appIsActive()
        await rig.reaches(.on(nil))
        far.read = .wrongUser
        rig.model.look()
        await rig.reaches(.on(.otherUser))
    }

    /// The app ended while macOS was asking.
    func testQuitInTheMiddle() async {
        let far = MadeUpHelper()
        far.status = .enabled
        let rig = SwitchRig(far, kept: Kept(version: "7", mayBeOn: true))
        await rig.live()
        rig.model.look()
        await rig.reaches(.off(nil))
        XCTAssertFalse(rig.flag.isOn)
        XCTAssertFalse(far.log.contains("on"), "no dialog by itself")
        XCTAssertEqual(rig.settings.kept?.mayBeOn, false)
    }

    func testAnUpdate() async {
        let far = MadeUpHelper()
        (far.status, far.isOn, far.holdsUnregister) = (.enabled, true, true)
        let rig = SwitchRig(far, kept: Kept(version: "6", mayBeOn: true))
        rig.model.setLive(true)
        await eventually("waits") { far.log == ["strip", "unregister"] }
        await rig.rest()
        XCTAssertEqual(far.log.count, 2, "not before macOS has finished")
        far.finishUnregister()
        await eventually("raised") { rig.flag.isOn }
        XCTAssertEqual(far.log, ["strip", "unregister", "register"])
        XCTAssertEqual(rig.settings.kept, Kept(version: "7", mayBeOn: true))
    }

    func testAnUpdateThatMacOSRefusesOnce() async {
        let far = MadeUpHelper()
        (far.status, far.isOn, far.refuses) = (.enabled, true, true)
        let rig = SwitchRig(far, kept: Kept(version: "6", mayBeOn: true))
        rig.model.setLive(true)
        await rig.reaches(.gone)
        XCTAssertFalse(rig.flag.isOn)
        far.refuses = false
        let next = SwitchRig(far, kept: rig.settings.kept)
        next.model.setLive(true)
        await eventually("registered") { next.flag.isOn }
        XCTAssertEqual(next.settings.kept?.version, "7")
    }

    func testGone() async {
        let rig = SwitchRig(kept: Kept(version: "7", mayBeOn: true))
        rig.far.isOn = true
        rig.model.setLive(true)
        await rig.reaches(.gone)
        XCTAssertEqual(rig.far.log, [], "a person removed it: it does not come back by itself")
        rig.far.holdsOn = true
        rig.model.turnOn()
        await rig.reaches(.asking)
        XCTAssertFalse(rig.far.isOn, "its old yes is taken back before the question")
        XCTAssertEqual(Array(rig.far.log.prefix(5)), Array(Self.wayOn.prefix(5)))
    }

    /// It was removed by the person, then Prosper was updated: the update does not bring it back.
    func testGoneBeforeAnUpdate() async {
        let rig = SwitchRig(kept: Kept(version: "6", mayBeOn: true))
        rig.far.isOn = true
        rig.model.setLive(true)
        await rig.reaches(.gone)
        XCTAssertEqual(rig.far.log, [])
        XCTAssertFalse(rig.flag.isOn)
        XCTAssertEqual(rig.settings.kept, Kept(version: "6", mayBeOn: true))
    }

    // MARK: macOS refuses for a moment (#3637)

    /// On by Prosper 6; the next one starts, and macOS refuses so many times.
    private func updated(refusals: Int, holdsFrom: Int = .max) -> SwitchRig {
        let far = MadeUpHelper()
        (far.status, far.isOn, far.refusals, far.holdsWaitFrom) = (.enabled, true, refusals, holdsFrom)
        return SwitchRig(far, kept: Kept(version: "6", mayBeOn: true))
    }

    func testAnUpdateThatMacOSRefusesThreeTimes() async {
        let rig = updated(refusals: 3)
        rig.model.setLive(true)
        await eventually("on again") { rig.flag.isOn || rig.model.state == .gone }
        XCTAssertEqual(rig.model.state, .checking)
        XCTAssertEqual(rig.said, [], "without a word")
        XCTAssertEqual(rig.settings.kept, Kept(version: "7", mayBeOn: true))
        XCTAssertEqual(rig.far.log, ["strip", "unregister", "register"] + Array(repeating: ["strip", "register"], count: 3).joined())
        XCTAssertEqual(rig.far.waits, [1, 2, 5], "the lid helper's")
        XCTAssertEqual(rig.far.checks, 6, "when offered, before unregister, and before each register")
        rig.model.look()
        await rig.reaches(.on(nil))
        XCTAssertFalse(rig.far.log.contains("on"), "nobody is asked again")
    }

    func testAnUpdateThatMacOSRefusesUntilTheLimit() async {
        let rig = updated(refusals: .max, holdsFrom: 2)
        rig.model.setLive(true)
        await eventually("the second pause") { rig.far.waits.count == 2 }
        XCTAssertEqual(rig.model.state, .checking)
        XCTAssertEqual(rig.said, [])
        XCTAssertEqual(rig.settings.kept, Kept(version: "", mayBeOn: true), "due, should the app end now")
        rig.far.holdsWaitFrom = .max
        await rig.reaches(.gone)
        XCTAssertEqual(rig.far.waits, LidSleepHelper.pauses, "each once")
        XCTAssertEqual(rig.said, [State.gone].compactMap(\.sentence))
        XCTAssertEqual(rig.settings.kept, Kept(version: "", mayBeOn: true))
        XCTAssertFalse(rig.flag.isOn)
        rig.far.refusals = 0
        let next = SwitchRig(rig.far, kept: rig.settings.kept)
        next.model.setLive(true)
        await eventually("the next launch tries again") { next.flag.isOn }
        XCTAssertEqual(next.settings.kept?.version, "7")
    }

    /// Turned off, or the extension is: no further try, not now and not at the next launch.
    func testOffBetweenTwoTries() async {
        for byThePerson in [true, false] {
            let rig = updated(refusals: 1, holdsFrom: 1)
            rig.model.setLive(true)
            await eventually("waits") { rig.far.waits.count == 1 }
            if byThePerson { rig.model.turnOff() } else { rig.model.setLive(false) }
            XCTAssertEqual(rig.model.state, .turningOff, "at once")
            await rig.reaches(.off(nil))
            XCTAssertEqual(rig.far.log, ["strip", "unregister", "register"])
            XCTAssertEqual(rig.said, [State.turningOff, .off(nil)].compactMap(\.sentence))
            XCTAssertEqual(rig.settings.kept, Kept(version: Kept.off, mayBeOn: true), "its file still says on")
            rig.far.forget()
            let next = SwitchRig(rig.far, kept: rig.settings.kept)
            next.model.setLive(true)
            await next.reaches(.off(nil))
            XCTAssertEqual(rig.far.log, [], "not registered by itself")
            XCTAssertFalse(next.flag.isOn)
            rig.far.holdsOn = true
            next.model.turnOn()
            await next.reaches(.asking)
            XCTAssertEqual(rig.far.log.prefix(5), Self.wayOn.prefix(5), "by a press, and its old yes is taken back first")
            XCTAssertFalse(rig.far.isOn)
        }
    }

    /// macOS has the register in hand when the press comes; then it refuses.
    func testOffWhileMacOSIsAsked() async {
        let rig = updated(refusals: 1), gate = DispatchSemaphore(value: 0)
        rig.far.registerGate = gate
        rig.model.setLive(true)
        await eventually("asked") { rig.far.log.last == "register" }
        rig.model.turnOff()
        XCTAssertEqual(rig.model.state, .turningOff, "at once")
        gate.signal()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.waits, [])
        XCTAssertEqual(rig.said, [State.turningOff, .off(nil)].compactMap(\.sentence), "nothing of the old try is told")
    }

    /// The same, and macOS takes it: the helper is there, so it is turned off in the usual way.
    func testOffWhileMacOSRegistersIt() async {
        let rig = updated(refusals: 0), gate = DispatchSemaphore(value: 0)
        rig.far.registerGate = gate
        rig.model.setLive(true)
        await eventually("asked") { rig.far.log.last == "register" }
        rig.model.turnOff()
        gate.signal()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.log, ["strip", "unregister", "register", "connect"] + Self.wayOff)
        XCTAssertTrue(rig.settings.kept == nil && !rig.far.isOn && !rig.flag.isOn)
    }

    /// The status still says "enabled" when the person turns it off, and nobody answers. A later look and the next launch register nothing.
    func testOffWhileTheStatusLags() async {
        let rig = updated(refusals: 1, holdsFrom: 1)
        rig.model.setLive(true)
        await eventually("waits") { rig.far.waits.count == 1 }
        (rig.far.status, rig.far.offAnswer, rig.far.isSilent) = (.enabled, nil, true)
        rig.model.turnOff()
        await rig.reaches(.on(.offSilent))
        rig.model.look()
        await eventually("asked to go off again") { rig.far.log.count { $0 == "off" } == 4 }
        await rig.reaches(.on(.offSilent))
        XCTAssertFalse(rig.far.log.contains { ["read", "info"].contains($0) })
        let next = SwitchRig(rig.far, kept: rig.settings.kept)
        next.model.setLive(true)
        await next.reaches(.on(.offSilent))
        XCTAssertEqual(rig.far.log.count { $0 == "register" }, 1)
        rig.far.status = .unknown
        next.model.look()
        await next.reaches(.off(nil))
    }

    /// The "off" came while macOS did not let it run. Approved later, it goes off: it does not read again.
    func testOffDuringTheTriesAndApprovedLater() async {
        let rig = updated(refusals: 1, holdsFrom: 1)
        rig.model.setLive(true)
        await eventually("waits") { rig.far.waits.count == 1 }
        rig.far.status = .needsApproval
        rig.model.turnOff()
        await rig.reaches(.needsApproval(wasOn: true))
        XCTAssertEqual(rig.settings.kept, Kept(version: Kept.off, mayBeOn: true))
        rig.far.forget()
        rig.far.status = .enabled
        rig.model.look()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.log, ["connect"] + Self.wayOff, "nothing was read")
        XCTAssertTrue(!rig.far.isOn && !rig.flag.isOn && rig.settings.kept == nil)
    }

    func testItIsNotOursAnyMoreAtTheSecondTry() async {
        let rig = updated(refusals: 1)
        rig.far.oursTimes = 3
        rig.model.setLive(true)
        await eventually("over") { rig.model.state == .gone || rig.flag.isOn }
        XCTAssertEqual(rig.model.state, .gone)
        XCTAssertEqual(rig.far.log, ["strip", "unregister", "register", "strip"])
        XCTAssertEqual(rig.far.waits, [1], "that ends the tries")
        XCTAssertEqual(rig.settings.kept?.version, "")
    }

    func testApprovalIsAskedForAtTheSecondTry() async {
        let rig = updated(refusals: 1)
        rig.far.afterRegister = .needsApproval
        rig.model.setLive(true)
        await rig.reaches(.needsApproval(wasOn: true))
        XCTAssertEqual(rig.far.waits, [1], "that ends the tries")
        XCTAssertEqual(rig.far.log, ["strip", "unregister", "register", "strip", "register"])
        XCTAssertFalse(rig.flag.isOn)
    }

    /// It is not turned on yet, so a press adds nothing; and the window that opens meanwhile does not end the tries.
    func testTurnOnAndTheWindowWhileTheStartTries() async {
        let rig = updated(refusals: 1, holdsFrom: 1)
        rig.model.isWanted = { true }
        rig.model.setLive(true)
        await eventually("waits") { rig.far.waits.count == 1 }
        rig.model.turnOn()
        rig.model.look()
        XCTAssertEqual(rig.model.state, .checking)
        rig.far.holdsWaitFrom = .max
        await rig.reaches(.on(nil))
        XCTAssertEqual(rig.far.log.filter { ["register", "on"].contains($0) }, ["register", "register"], "no administrator")
    }

    /// Known before macOS takes it away: the app ends on the way, and the next launch puts it back.
    func testTheAppEndsBetweenUnregisterAndRegister() async {
        let rig = updated(refusals: 0)
        rig.far.holdsUnregister = true
        rig.model.setLive(true)
        await eventually("asked") { rig.far.log.last == "unregister" }
        let kept = rig.settings.kept
        XCTAssertEqual(kept, Kept(version: "", mayBeOn: true))
        rig.model.turnOff()
        rig.far.finishUnregister()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.log, ["strip", "unregister"], "turned off meanwhile: not registered at all")
        let next = SwitchRig(rig.far, kept: kept)
        next.model.setLive(true)
        await eventually("over") { next.flag.isOn || next.model.state == .gone }
        XCTAssertEqual(next.settings.kept, Kept(version: "7", mayBeOn: true))
    }

    func testSwitchedOffInLoginItemsBetweenTwoTries() async {
        let rig = updated(refusals: 1, holdsFrom: 1)
        rig.model.setLive(true)
        await eventually("waits") { rig.far.waits.count == 1 }
        rig.far.status = .needsApproval
        rig.far.holdsWaitFrom = .max
        await eventually("over") { rig.model.state != .checking || rig.flag.isOn }
        XCTAssertEqual(rig.model.state, .needsApproval(wasOn: true))
        XCTAssertEqual(rig.far.log, ["strip", "unregister", "register"])
        XCTAssertEqual(rig.far.waits, [1])
    }

    /// A person had removed it, and macOS refused their press: that is no removal by an update, so no start registers it.
    func testARefusedPressIsNotDueAtTheNextLaunch() async {
        let rig = SwitchRig(kept: Kept(version: "7", mayBeOn: true))
        rig.far.refusals = .max
        rig.model.setLive(true)
        await rig.reaches(.gone)
        rig.model.turnOn()
        await eventually("over") { rig.far.waits.count == 3 && rig.model.state == .gone }
        XCTAssertEqual(rig.settings.kept?.version, "7")
        rig.far.forget()
        let next = SwitchRig(rig.far, kept: rig.settings.kept)
        next.model.setLive(true)
        await next.reaches(.gone)
        XCTAssertEqual(rig.far.log, [])
    }

    /// A person waits: some seconds, and then it is said.
    func testAPressThatMacOSRefuses() async {
        let rig = SwitchRig()
        (rig.far.refusals, rig.far.holdsWaitFrom) = (.max, 1)
        await rig.live()
        rig.model.turnOn()
        await eventually("waits") { rig.far.waits.count == 1 }
        XCTAssertEqual(rig.model.state, .turningOn)
        rig.far.holdsWaitFrom = .max
        await rig.reaches(.off(.refused))
        XCTAssertEqual(rig.far.waits, [1, 2, 5])

        let off = SwitchRig()
        (off.far.refusals, off.far.holdsWaitFrom) = (1, 1)
        await off.live()
        off.model.turnOn()
        await eventually("waits") { off.far.waits.count == 1 }
        off.model.turnOff()
        XCTAssertEqual(off.model.state, .turningOff)
        await off.reaches(.off(nil))
        XCTAssertEqual(off.far.log, ["strip", "register"])
        XCTAssertTrue(off.settings.kept == nil, "it never was on")
    }

    /// Updated while macOS did not let it run: it is registered anew when the person has approved it.
    func testApprovedAfterAnUpdateAndRefusedOnce() async {
        let rig = updated(refusals: 1)
        rig.far.status = .needsApproval
        rig.far.afterRegister = .needsApproval
        rig.far.refusals = 0
        rig.model.setLive(true)
        await rig.reaches(.needsApproval(wasOn: true))
        XCTAssertEqual(rig.settings.kept?.version, "6")
        (rig.far.status, rig.far.afterRegister, rig.far.refusals) = (.enabled, .enabled, 1)
        rig.model.look()
        await eventually("over") { rig.model.state != .needsApproval(wasOn: true) }
        XCTAssertEqual(rig.model.state, .on(nil))
        XCTAssertEqual(rig.far.waits, [1])
        XCTAssertEqual(rig.settings.kept?.version, "7")
    }

    // MARK: the extension goes off

    func testTheExtensionGoesOffInEachState() async {
        let on = await SwitchRig.on()
        on.model.setLive(false)
        await on.reaches(.off(nil))
        XCTAssertEqual(on.far.log, Self.wayOff)

        let asking = SwitchRig()
        asking.far.holdsOn = true
        await asking.live()
        asking.model.turnOn()
        await asking.reaches(.asking)
        await eventually("asked") { asking.far.log.last == "on" }
        asking.model.setLive(false)
        await asking.reaches(.off(nil))
        XCTAssertEqual(asking.far.log, Self.wayOn + Self.wayOff)

        let turning = SwitchRig()
        await turning.live()
        turning.model.turnOn()
        turning.model.setLive(false)
        await turning.reaches(.off(nil))
        await turning.rest()
        XCTAssertFalse(turning.far.log.contains("on"))
        XCTAssertEqual(turning.far.status, .unknown)
        XCTAssertTrue(turning.settings.kept == nil && !turning.flag.isOn)

        let declined = SwitchRig()
        declined.far.onAnswer = .declined
        await declined.live()
        declined.model.turnOn()
        await declined.reaches(.off(.declined))
        declined.model.setLive(false)
        await declined.reaches(.off(nil))
        XCTAssertEqual(declined.far.log.last, "unregister")

        let silent = await SwitchRig.on()
        silent.far.offAnswer = nil
        silent.model.setLive(false)
        await silent.reaches(.on(.offSilent))
        XCTAssertFalse(silent.far.log.contains("unregister"), "its file still says on")
        silent.far.offAnswer = .done
        let next = SwitchRig(silent.far, kept: silent.settings.kept)
        next.model.setLive(false)
        await next.reaches(.off(nil))
        XCTAssertEqual(next.far.log.last, "unregister", "tried again at the next launch")
    }

    /// The extension went off while macOS did not let the helper run; the approval comes later and turns nothing on.
    func testApprovedAfterTheExtensionWentOff() async {
        let rig = await SwitchRig.on()
        rig.model.isWanted = { true }
        rig.far.status = .needsApproval
        rig.model.setLive(false)
        await rig.reaches(.needsApproval(wasOn: true))
        rig.far.status = .enabled
        rig.model.look()
        await rig.rest()
        XCTAssertEqual(rig.model.state, .needsApproval(wasOn: true))
        XCTAssertFalse(rig.far.log.contains("read") || rig.flag.isOn)
        rig.model.appIsActive()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.log.suffix(3), Self.wayOff[...])
        XCTAssertTrue(rig.settings.kept == nil && !rig.flag.isOn)
    }

    func testOffAndOnAgainAtOnce() async {
        let rig = await SwitchRig.on()
        rig.model.setLive(false)
        rig.model.setLive(true)
        await rig.reaches(.off(nil))
        await rig.rest()
        XCTAssertEqual(rig.far.log, Self.wayOff, "nothing is registered by that")
        XCTAssertEqual(rig.model.state, .off(nil))
    }

    // MARK: a helper that is not signed as ours

    func testAHelperThatIsNotOursIsNotOffered() async {
        for kept in [nil, Kept(version: "6", mayBeOn: true)] {
            let rig = SwitchRig(kept: kept)
            (rig.far.oursTimes, rig.far.status) = (0, .enabled)
            rig.model.setLive(true)
            await eventually("looked at") { rig.far.checks == 1 }
            await rig.rest()
            rig.model.turnOn()
            rig.model.look()
            await rig.rest()
            XCTAssertEqual(rig.model.state, .absent)
            XCTAssertEqual(rig.far.log, [])
            XCTAssertEqual([rig.far.looks, rig.far.checks], [0, 1])
            XCTAssertEqual(rig.settings.kept, kept, "for a build that has it again")
            XCTAssertFalse(rig.flag.isOn)
        }
    }

    func testItIsNotOursAnyMoreAtThePress() async {
        let rig = SwitchRig()
        rig.far.oursTimes = 1
        await rig.live()
        rig.model.turnOn()
        await rig.reaches(.off(.refused))
        XCTAssertEqual(rig.far.log, ["strip"])
        XCTAssertTrue(rig.settings.kept == nil)

        let update = SwitchRig(kept: Kept(version: "6", mayBeOn: true))
        (update.far.oursTimes, update.far.status) = (1, .enabled)
        await update.live()
        await update.reaches(.gone)
        XCTAssertEqual(update.far.log, ["strip"], "the one that works is not taken away")
        XCTAssertEqual(update.settings.kept, Kept(version: "6", mayBeOn: true))

        let between = SwitchRig(kept: Kept(version: "6", mayBeOn: true))
        (between.far.oursTimes, between.far.status) = (2, .enabled)
        await between.live()
        await between.reaches(.gone)
        XCTAssertEqual(between.far.log, ["strip", "unregister"], "looked at again right before register")
        XCTAssertEqual(between.settings.kept?.version, "", "due")
    }

    func testOffNeedsNoSignature() async {
        let rig = await SwitchRig.on(), before = rig.far.checks
        rig.far.oursTimes = 0
        rig.model.turnOff()
        await rig.reaches(.off(nil))
        XCTAssertEqual(rig.far.log, Self.wayOff)
        XCTAssertEqual(rig.far.checks, before)

        let far = MadeUpHelper()
        (far.oursTimes, far.status, far.isOn) = (0, .enabled, true)
        let old = SwitchRig(far, kept: Kept(version: "6", mayBeOn: true))
        old.model.setLive(false)
        await old.reaches(.off(nil))
        XCTAssertEqual(far.log, ["connect"] + Self.wayOff, "of another version: asked as it is, not registered anew for it")
        XCTAssertEqual(far.checks, 0)
    }

    func testTheAnswerComesAfterTheExtensionWentOff() async {
        let rig = SwitchRig(), gate = DispatchSemaphore(value: 0)
        rig.far.gate = gate
        rig.model.setLive(true)
        XCTAssertEqual(rig.model.state, .absent)
        await rig.rest()
        rig.model.setLive(false)
        gate.signal()
        await eventually("looked at") { rig.far.checks == 1 }
        await rig.rest()
        XCTAssertEqual(rig.model.state, .absent)
        XCTAssertEqual(rig.far.log, [])
        XCTAssertEqual(rig.far.looks, 0)
    }

    /// The window opened before the answer: it is looked at as soon as it is offered.
    func testTheWindowIsFasterThanTheCheck() async {
        let far = MadeUpHelper(), gate = DispatchSemaphore(value: 0)
        (far.status, far.isOn, far.gate) = (.enabled, true, gate)
        let rig = SwitchRig(far, kept: Kept(version: "7", mayBeOn: true))
        rig.model.isWanted = { true }
        rig.model.setLive(true)
        rig.model.look()
        gate.signal()
        await rig.reaches(.on(nil))
    }

    /// The real check, on small programs signed by nobody, in a folder of the test.
    func testTheRealCheck() throws {
        let dir = tempDir("3202"), file = dir.appendingPathComponent("made-up"), own = "identifier \"example.made-up\""
        XCTAssertFalse(ProcessHelperSwitch.isOurs(file), "missing")
        XCTAssertFalse(ProcessHelperSwitch.isOurs(file, own))
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: file)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--identifier", "example.made-up", file.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        XCTAssertTrue(ProcessHelperSwitch.isOurs(file, own), "control: it is whole, and the requirement is asked")
        XCTAssertFalse(ProcessHelperSwitch.isOurs(file), "ad hoc")
        XCTAssertFalse(ProcessHelperSwitch.isOurs(file, "identifier"), "no requirement")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()
        XCTAssertFalse(ProcessHelperSwitch.isOurs(file, own), "changed after it was signed")
    }

    // MARK: no helper, and the setting

    func testABuildWithoutTheHelper() async {
        let none = ProcessHelperSwitch()
        none.goLive()
        none.setLive(true)
        none.turnOn()
        none.look()
        none.appIsActive()
        none.setLive(false)
        XCTAssertEqual(none.state, .absent, "and never under XCTest")
        XCTAssertFalse(none.client.isOn)
    }

    func testWhatIsKept() {
        let before = Preferences.processInspectorHelper
        defer { Preferences.processInspectorHelper = before }
        Preferences.processInspectorHelper = Kept(version: "7", mayBeOn: true)
        XCTAssertEqual(Preferences.processInspectorHelper, Kept(version: "7", mayBeOn: true))
        Preferences.processInspectorHelper = nil
        XCTAssertTrue(Preferences.processInspectorHelper == nil)
        for wrong in [nil, "on", true, ["version": "7"], ["version": 7, "mayBeOn": true]] as [Any?] { XCTAssertTrue(Kept(stored: wrong) == nil) }
        XCTAssertFalse(ControlSettings.all().contains { $0.key == "processInspectorHelper" }, "no control channel sets it")
    }
}

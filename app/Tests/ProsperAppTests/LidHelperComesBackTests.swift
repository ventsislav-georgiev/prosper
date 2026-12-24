import ProsperHelperProtocol
import ServiceManagement
import XCTest
@testable import ProsperApp

/// #2871: after an update the privileged helper comes back by itself and the lid override is claimed again. Every row
/// runs the live registration, line of tries and claim over a fake LidSleepHelper.system: no SMAppService, no XPC, no
/// pmset, and a pause ends when the row says so.
@MainActor
final class LidHelperComesBackTests: XCTestCase {

    /// What macOS and the helper answer. A pause waits for `endPause()`.
    private final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        private var _pauses: [TimeInterval] = []
        private var _status: SMAppService.Status
        private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
        private var nextWaiter = 0
        private var _clock: TimeInterval = 1000
        /// How many more register() calls are refused, and what the status is after a refusal.
        var refusals = 0
        var statusAfterRefusal = SMAppService.Status.notRegistered
        var completionComes = true
        var claimAnswers = true
        var sleepDisabledValue: Bool? = false
        var lidIsClosed = true
        var connectionOpen = true
        var offAnswers = true
        /// The off on the apply chain: confirmed, the system reads 0.
        var offConfirms = true
        /// Runs in wait(), before the completion is looked at.
        var duringWait: (@Sendable () -> Void)?

        init(_ status: SMAppService.Status) { _status = status }

        private func note(_ e: String) { lock.withLock { _events.append(e) } }
        var events: [String] { lock.withLock { _events } }
        var pauses: [TimeInterval] { lock.withLock { _pauses } }
        var waiting: Int { lock.withLock { waiters.count } }
        func count(_ e: String) -> Int { events.filter { $0 == e }.count }
        func setStatus(_ s: SMAppService.Status) { lock.withLock { _status = s } }
        func advance(_ s: TimeInterval) { lock.withLock { _clock += s } }

        func endPause() {
            let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard let k = waiters.keys.min() else { return nil }
                return waiters.removeValue(forKey: k)
            }
            c?.resume()
        }

        private func pause(_ seconds: TimeInterval) async {
            let k = lock.withLock { () -> Int in
                _pauses.append(seconds); _clock += seconds; nextWaiter += 1; return nextWaiter
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let gone = lock.withLock { () -> Bool in
                        if Task.isCancelled { return true }
                        waiters[k] = c
                        return false
                    }
                    if gone { c.resume() }
                }
            } onCancel: {
                lock.withLock { waiters.removeValue(forKey: k) }?.resume()
            }
        }

        var system: LidSleepHelper.System {
            LidSleepHelper.System(
                status: { self.lock.withLock { self._status } },
                register: {
                    self.note("register")
                    try self.lock.withLock {
                        if self.refusals > 0 {
                            self.refusals -= 1
                            self._status = self.statusAfterRefusal
                            throw NSError(domain: "SMAppServiceErrorDomain", code: 1)
                        }
                        self._status = .enabled
                    }
                },
                unregister: { done in
                    self.note("unregister")
                    self.setStatus(.notRegistered)
                    if self.completionComes { done(nil) }
                },
                wait: { semaphore, seconds in
                    self.note("wait \(Int(seconds))")
                    self.duringWait?()
                    return semaphore.wait(timeout: .now()) == .success
                },
                pause: { await self.pause($0) },
                now: { self.lock.withLock { self._clock } },
                sleepDisabled: { self.sleepDisabledValue },
                lidClosed: { self.lidIsClosed },
                claimLid: { self.note("lid"); return self.claimAnswers },
                claimOff: {
                    self.note("set off")
                    if self.offConfirms { self.sleepDisabledValue = false }
                    return self.offConfirms
                },
                sendRemoteWake: { self.note($0.enabled ? "wake" : "wake off"); return $0.enabled },
                sendLidOff: { answered in
                    guard self.connectionOpen else { return false }
                    self.note("off")
                    if self.offAnswers { answered() }
                    return true
                })
        }
    }

    private static let keys = [LidSleepHelper.cacheKey, LidSleepHelper.registeredVersionKey, LidSleepHelper.labelMigratedKey]
    private var saved: [String: Any] = [:]
    private var savedSystem: LidSleepHelper.System?
    private var savedPresent: (@MainActor @Sendable (String) -> Void)?
    private var ids: [String] = []
    private var shown = 0   // approval modals

    override func setUp() async throws {
        for k in Self.keys { saved[k] = Preferences.defaults.object(forKey: k) }
        savedSystem = LidSleepHelper.system
        savedPresent = HelperApproval.present
        HelperApproval.present = { _ in }
        LidSleepHelper.resetForTests()
        Preferences.defaults.set(true, forKey: LidSleepHelper.labelMigratedKey)
        Preferences.defaults.removeObject(forKey: LidSleepHelper.registeredVersionKey)
        Preferences.defaults.set(false, forKey: LidSleepHelper.cacheKey)
    }

    override func tearDown() async throws {
        LidSleepHelper.resetForTests()
        LidSleepHelper.endSleepSuppression()
        await settle()   // no task of this row is left to meet the live system put back below
        for id in ids { ExtensionLidResources.shared.releaseAll(extID: id) }
        if let savedSystem { LidSleepHelper.system = savedSystem }
        if let savedPresent { HelperApproval.present = savedPresent }
        HelperApproval.lastShown = .distantPast
        for k in Self.keys {
            if let v = saved[k] { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
        }
    }

    private func use(_ status: SMAppService.Status, version: String? = nil) -> Fake {
        let fake = Fake(status)
        LidSleepHelper.system = fake.system
        if let version { Preferences.defaults.set(version, forKey: LidSleepHelper.registeredVersionKey) }
        return fake
    }

    private func drain() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in LidSleepHelper.enqueueApply { c.resume() } }
    }

    private func until(_ what: String, line: UInt = #line, _ ready: () -> Bool) async {
        for _ in 0..<1000 {
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)", line: line)
    }

    /// Nothing more comes: the line has ended and what it queued has run.
    private func settle() async {
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(5)); await drain() }
    }

    /// On the apply chain, as every caller in the app: a claim is ordered behind it.
    private func onChain(_ op: @escaping @Sendable () async -> Bool) async -> Bool {
        await withCheckedContinuation { c in LidSleepHelper.enqueueApply { c.resume(returning: await op()) } }
    }
    private func set(_ on: Bool) async -> Bool { await onChain { await LidSleepHelper.setDisabled(on) } }

    private let wake = RemoteWakeConfig(enabled: true, pollURL: "https://example.com/wake/a", intervalAC: 60,
                                        intervalBatt: 300, batteryFloor: 20, trace: false)

    // MARK: 1. unregister, its completion, then register

    func testRegisterWaitsForTheUnregistersCompletion() async {
        let fake = use(.enabled, version: "old")
        fake.duringWait = { XCTAssertEqual(fake.count("register"), 0, "register ran before the wait ended") }
        let ok = await set(true)
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.events, ["unregister", "wait 30", "register", "lid"])
        XCTAssertEqual(Preferences.defaults.string(forKey: LidSleepHelper.registeredVersionKey), LidSleepHelper.currentVersion)
    }

    func testRegistersAfter30SecondsWhenTheCompletionNeverComes() async {
        let fake = use(.enabled, version: "old")
        fake.completionComes = false
        let ok = await set(true)
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.events, ["unregister", "wait 30", "register", "lid"])
    }

    // MARK: 2 and 3. the tries, and the claim

    func testRefusedTwiceThenTakenClaimsLidThenWakeOnce() async {
        let fake = use(.enabled, version: "old")
        fake.refusals = 2
        let ok = await set(true)
        XCTAssertFalse(ok)
        await until("first pause") { fake.waiting == 1 }
        let config = wake
        let resident = await onChain { await LidSleepHelper.setRemoteWake(config) }   // its own try is the second refusal
        XCTAssertFalse(resident)
        XCTAssertEqual(fake.count("register"), 2)
        fake.endPause()
        await until("claimed") { fake.count("wake") == 1 }
        await settle()
        XCTAssertEqual(fake.events, ["unregister", "wait 30", "register", "register", "register", "lid", "wake"])
        XCTAssertTrue(LidSleepHelper.holdsLidOverride, "a later teardown would release nothing")
        XCTAssertEqual(fake.waiting, 0, "success ends the tries")
    }

    func testThePausesGrowToFiveMinutesAndStayThere() async {
        let fake = use(.notRegistered)
        fake.refusals = 9
        _ = await set(true)
        for n in 1...9 {
            await until("pause \(n)") { fake.pauses.count == n && fake.waiting == 1 }
            fake.endPause()
        }
        await until("claimed") { fake.count("lid") == 1 }
        XCTAssertEqual(fake.pauses, [1, 2, 5, 10, 30, 60, 300, 300, 300])
        XCTAssertEqual(fake.count("register"), 10)
    }

    func testTurnedOffInAPauseAppliesNothing() async {
        let fake = use(.notRegistered)
        fake.refusals = 1
        _ = await set(true)
        await until("pause") { fake.waiting == 1 }
        let off = await set(false)
        XCTAssertTrue(off)
        fake.endPause()
        await until("registered") { fake.count("register") == 2 }
        await settle()
        XCTAssertEqual(fake.events, ["register", "register"], "the helper is back, and nothing is applied")
    }

    func testTheLastOfTheAppsOwnCallsInAPauseWins() async {
        let fake = use(.notRegistered)
        fake.refusals = 3
        for on in [true, false, true] { LidSleepHelper.enqueueApply { _ = await LidSleepHelper.setDisabled(on) } }
        await drain()   // a pause that stood in the chain would hang here
        XCTAssertEqual(fake.count("register"), 2, "each set(true) tries at once")
        await until("pause") { fake.waiting == 1 }
        fake.endPause()
        await until("second pause") { fake.pauses.count == 2 && fake.waiting == 1 }
        fake.endPause()
        await until("claimed") { fake.count("lid") == 1 }
        await settle()
        XCTAssertEqual(fake.count("lid"), 1)
        XCTAssertTrue(LidSleepHelper.overrideWanted)
    }

    func testApprovalEndsTheTries() async {
        let fake = use(.notRegistered)
        fake.refusals = 1
        _ = await set(true)
        await until("pause") { fake.waiting == 1 }
        fake.setStatus(.requiresApproval)
        fake.endPause()
        await settle()
        XCTAssertEqual(fake.pauses, [1])
        XCTAssertEqual(fake.events, ["register"])
    }

    /// register() throws and the status is requiresApproval: the person's to answer. Behind a closed lid no modal comes.
    func testARefusalThatNeedsApprovalStartsNoTriesAndNoModalBehindAClosedLid() async {
        HelperApproval.present = { [weak self] _ in self?.shown += 1 }
        let fake = use(.notRegistered)
        fake.refusals = 2
        fake.statusAfterRefusal = .requiresApproval
        _ = await set(true)
        await settle()
        XCTAssertEqual(fake.pauses, [])
        XCTAssertEqual(shown, 0)
        fake.lidIsClosed = false
        _ = await set(true)
        XCTAssertEqual(shown, 1, "with the lid open the person is asked, as before")
    }

    func testTwoCallersAtOnceMakeOneLine() async {
        let fake = use(.notRegistered)
        fake.refusals = 100
        async let a = LidSleepHelper.ensureRegistered(presentModal: false)
        async let b = Task.detached { LidSleepHelper.registerIfNeeded() }.value
        _ = await (a, b)
        await until("pause") { fake.waiting == 1 }
        await settle()
        XCTAssertEqual(fake.pauses, [1])
        XCTAssertEqual(fake.waiting, 1)
    }

    /// The latch: nothing is claimed while it is set, and the claim comes once it is gone (a sleep that failed).
    func testTheSleepLatchHoldsTheClaimBack() async {
        let fake = use(.notRegistered)
        fake.refusals = 1
        _ = await set(true)
        await until("pause") { fake.waiting == 1 }
        LidSleepHelper.beginSleepSuppression()
        fake.endPause()
        await until("second pause") { fake.pauses.count == 2 && fake.waiting == 1 }
        XCTAssertEqual(fake.count("lid"), 0)
        LidSleepHelper.endSleepSuppression()
        fake.endPause()
        await until("claimed") { fake.count("lid") == 1 }
    }

    /// Registered, but the new helper does not answer the claim: claimed again after a pause.
    func testAClaimThatFailsIsMadeAgain() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        fake.claimAnswers = false
        let ok = await set(true)
        XCTAssertFalse(ok)
        await until("pause") { fake.waiting == 1 }
        fake.claimAnswers = true
        let before = fake.count("lid")
        fake.endPause()
        await until("claimed") { LidSleepHelper.holdsLidOverride }
        XCTAssertEqual(fake.count("lid"), before + 1)
        XCTAssertEqual(fake.count("register"), 0)
    }

    // MARK: 4. launch

    func testALostHelperComesBackAtLaunch() async {
        for status in [SMAppService.Status.notRegistered, .notFound] {
            let fake = use(status, version: "old")
            await LidSleepHelper.healStaleRegistrationOnLaunch()?.value
            XCTAssertEqual(fake.events, ["register"])
        }
    }

    func testOneWhoNeverHadTheHelperGetsNoCall() async {
        let fake = use(.notRegistered)
        let heal = LidSleepHelper.healStaleRegistrationOnLaunch()
        XCTAssertTrue(heal == nil, "not even the status is asked")
        XCTAssertEqual(fake.events, [])
    }

    func testAHelperThatWaitsForApprovalIsLeftAloneAtLaunch() async {
        let fake = use(.requiresApproval, version: LidSleepHelper.currentVersion)
        await LidSleepHelper.healStaleRegistrationOnLaunch()?.value
        await settle()
        XCTAssertEqual(fake.events, [], "this version, switched off by the person")
        XCTAssertEqual(fake.pauses, [])
        XCTAssertEqual(Preferences.defaults.string(forKey: LidSleepHelper.registeredVersionKey), LidSleepHelper.currentVersion)
    }

    /// The Mac of 2026-12-24: an older version is stored, the cached flag is false, no helper is registered, and
    /// nobody knows which of the two statuses the refusal left. The next app brings it back by itself.
    func testARefusedUpdateComesBackAtLaunchWhateverTheStatusSays() async {
        HelperApproval.present = { [weak self] _ in self?.shown += 1 }
        for status in [SMAppService.Status.notRegistered, .requiresApproval] {
            LidSleepHelper.resetForTests()
            let fake = use(status, version: "old")
            fake.refusals = 3
            fake.statusAfterRefusal = status
            await LidSleepHelper.healStaleRegistrationOnLaunch()?.value
            if status == .requiresApproval {
                await settle()
                XCTAssertEqual(fake.events, ["register"], "one try at launch")
                XCTAssertEqual(fake.pauses, [], "nothing is wanted yet: no more tries")
            }
            _ = await set(true)   // the extension's launch claim: refused too, and the tries go on
            await until("first pause") { fake.waiting == 1 }
            XCTAssertEqual(fake.count("register"), 2)
            fake.lidIsClosed = false   // a modal could come now: the timed tries bring none
            fake.endPause()
            await until("second pause") { fake.pauses.count == 2 && fake.waiting == 1 }
            fake.endPause()
            await until("claimed") { fake.count("lid") == 1 }
            await settle()
            XCTAssertEqual(fake.events, ["register", "register", "register", "register", "lid"])
            XCTAssertEqual(fake.pauses, [1, 2])
            XCTAssertEqual(fake.waiting, 0)
            XCTAssertTrue(LidSleepHelper.holdsLidOverride)
            XCTAssertEqual(Preferences.defaults.string(forKey: LidSleepHelper.registeredVersionKey), LidSleepHelper.currentVersion)
        }
        XCTAssertEqual(shown, 0)
    }

    /// This very version is stored and lost, and the refusal leaves requiresApproval: still due, also after a relaunch.
    func testALostHelperOfThisVersionStaysDueAfterARefusal() async {
        let fake = use(.notRegistered, version: LidSleepHelper.currentVersion)
        fake.refusals = 2
        fake.statusAfterRefusal = .requiresApproval
        _ = await set(true)
        await until("pause") { fake.waiting == 1 }
        LidSleepHelper.resetForTests()   // the app ends
        await until("ended") { fake.waiting == 0 }
        await LidSleepHelper.healStaleRegistrationOnLaunch()?.value
        await settle()
        XCTAssertEqual(fake.count("register"), 2, "tried at launch, though the status reads requiresApproval")
        XCTAssertEqual(fake.waiting, 0)
        _ = await set(true)
        await until("claimed") { fake.count("lid") == 1 }
        await settle()
        XCTAssertEqual(fake.waiting, 0)
        XCTAssertEqual(Preferences.defaults.string(forKey: LidSleepHelper.registeredVersionKey), LidSleepHelper.currentVersion)
    }

    func testTheSameVersionAndEnabledMakesNoCall() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        await LidSleepHelper.healStaleRegistrationOnLaunch()?.value
        await settle()
        XCTAssertEqual(fake.events, [])
    }

    // MARK: b, c, g. who else brings a helper up

    func testAFanRegistrationClaimsTheLid() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        _ = await set(true)
        fake.setStatus(.notRegistered)   // lost behind the app's back
        let outcome = await FanControlHelper.registeredOutcome(presentModal: false, within: nil)
        XCTAssertEqual(outcome, .enabled)
        await until("claimed again") { fake.count("lid") == 2 }
        await settle()
        XCTAssertEqual(fake.events, ["lid", "register", "lid"])
    }

    func testALostConnectionClaimsAgainAfterAPauseAndSlowsDown() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        _ = await set(true)
        await settle()
        for n in 1...5 {
            LidSleepHelper.connectionLost()
            await until("pause \(n)") { fake.pauses.count == n && fake.waiting == 1 }
            XCTAssertEqual(fake.count("lid"), n, "never at once")
            fake.endPause()
            await until("claimed \(n)") { fake.count("lid") == n + 1 }
            await settle()
        }
        XCTAssertEqual(fake.pauses, [1, 2, 5, 10, 10], "a helper that keeps dying gets longer pauses, inside its grace")
        fake.advance(301)
        LidSleepHelper.connectionLost()
        await until("pause 6") { fake.pauses.count == 6 }
        XCTAssertEqual(fake.pauses.last, 1, "a calm spell starts the pauses over")
    }

    func testALostConnectionWithNothingWantedStartsNothing() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        LidSleepHelper.connectionLost()
        await settle()
        XCTAssertEqual(fake.pauses, [])
    }

    func testAnUnlockTriesAtOnce() async {
        let fake = use(.notRegistered)
        SystemEventWatchers().emitScreenLocked(false)
        await settle()
        XCTAssertEqual(fake.events, [], "no line waits: an unlock does nothing")
        fake.refusals = 1
        _ = await set(true)
        await until("pause") { fake.waiting == 1 }
        SystemEventWatchers().emitScreenLocked(true)
        await settle()
        XCTAssertEqual(fake.count("register"), 1)
        SystemEventWatchers().emitScreenLocked(false)
        await until("claimed") { fake.count("lid") == 1 }
        await settle()
        XCTAssertEqual(fake.events, ["register", "register", "lid"])
        XCTAssertEqual(fake.waiting, 0, "the waiting line has ended")
    }

    // MARK: d, f. the off

    func testAnExtensionStoppedInAPauseTakesItsWishBack() async {
        let fake = use(.notRegistered)
        fake.refusals = 1
        let id = "com.test.lid2871.\(UUID().uuidString)"
        ids.append(id)
        let services = LiveExtensionHostServices(defaults: scratchDefaults("lid2871"))
        await services.caffeinateSetDisableLidSleep(extensionID: id, on: true)
        XCTAssertTrue(ExtensionLidResources.shared.holdsLidSleepDisabled(extID: id))
        services.resetResources(extensionID: id)
        await drain()
        XCTAssertFalse(LidSleepHelper.overrideWanted)
        await until("pause") { fake.waiting == 1 }
        fake.endPause()
        await until("registered") { fake.count("register") == 2 }
        await settle()
        XCTAssertEqual(fake.count("lid"), 0)
    }

    func testOffWithoutAHelperAnswersFalseWhileTheValueIsOne() async {
        let fake = use(.notRegistered)
        fake.sleepDisabledValue = true
        let stuck = await set(false)
        XCTAssertFalse(stuck)
        fake.sleepDisabledValue = false
        let off = await set(false)
        XCTAssertTrue(off)
        fake.sleepDisabledValue = nil
        let unknown = await set(false)
        XCTAssertTrue(unknown, "unreadable reads as before")
        await settle()
        XCTAssertEqual(fake.events, [], "no helper is started for an off")
        XCTAssertEqual(fake.pauses, [])
    }

    func testAnOffReachesARegisteredHelperAtOnce() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        fake.sleepDisabledValue = true
        let off = await set(false)
        XCTAssertTrue(off)
        await settle()
        XCTAssertEqual(fake.events, ["set off"])
        XCTAssertEqual(fake.pauses, [])
    }

    func testAnOffThatFailsIsDeliveredByTheLineOnce() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        fake.sleepDisabledValue = true
        fake.offConfirms = false
        let off = await set(false)
        XCTAssertFalse(off)
        await until("pause") { fake.waiting == 1 }
        fake.endPause()
        await until("second pause") { fake.pauses.count == 2 && fake.waiting == 1 }
        fake.offConfirms = true
        fake.endPause()
        await until("delivered") { fake.count("set off") == 3 }
        await settle()
        XCTAssertEqual(fake.events, ["set off", "set off", "set off"])
        XCTAssertEqual(fake.waiting, 0)
    }

    /// A timed session that ran out during an update: the off comes before the new helper is there.
    func testAnOffDuringAnUpdateIsDeliveredOnceTheHelperIsBack() async {
        let fake = use(.notRegistered, version: "old")
        fake.sleepDisabledValue = true
        let off = await set(false)
        XCTAssertFalse(off)
        await until("pause") { fake.waiting == 1 }
        XCTAssertEqual(fake.events, [])
        fake.endPause()
        await until("delivered") { fake.count("set off") == 1 }
        await settle()
        XCTAssertEqual(fake.events, ["register", "set off"])
        XCTAssertEqual(fake.waiting, 0)
    }

    func testAnOwedOffMakesNoCallWhenTheSystemReadsZero() async {
        let fake = use(.notRegistered, version: "old")
        fake.sleepDisabledValue = true
        _ = await set(false)
        await until("pause") { fake.waiting == 1 }
        fake.sleepDisabledValue = false
        fake.endPause()
        await until("registered") { fake.count("register") == 1 }
        await settle()
        XCTAssertEqual(fake.events, ["register"])
        XCTAssertEqual(fake.waiting, 0)
    }

    func testAnOnAfterAnOwedOffLeavesNoOffBehind() async {
        let fake = use(.notRegistered, version: "old")
        fake.sleepDisabledValue = true
        _ = await set(false)
        await until("pause") { fake.waiting == 1 }
        let on = await set(true)
        XCTAssertTrue(on)
        await settle()
        XCTAssertEqual(fake.events, ["register", "lid"])
        XCTAssertEqual(fake.waiting, 0)
        XCTAssertTrue(LidSleepHelper.overrideWanted)
    }

    func testALostConnectionDeliversAnOwedOff() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        fake.sleepDisabledValue = true
        fake.offConfirms = false
        _ = await set(false)
        await until("pause") { fake.waiting == 1 }
        fake.setStatus(.requiresApproval)   // the person switched it off: the line ends, the off stays owed
        fake.endPause()
        await settle()
        XCTAssertEqual(fake.waiting, 0)
        fake.setStatus(.enabled)
        fake.offConfirms = true
        LidSleepHelper.connectionLost()
        await until("pause after the loss") { fake.waiting == 1 }
        fake.endPause()
        await until("delivered") { fake.count("set off") == 2 }
    }

    // MARK: a. the end of the app

    /// The override calls the end of the app sends, by the decision applicationWillTerminate makes.
    private func callsAtTheEnd(_ end: () -> Void) async -> [Bool] {
        final class Calls: @unchecked Sendable {
            private let lock = NSLock()
            private var all: [Bool] = []
            func add(_ on: Bool) { lock.withLock { all.append(on) } }
            var value: [Bool] { lock.withLock { all } }
        }
        let calls = Calls(), live = LidSleepHelper.applyExtensionOverride
        defer { LidSleepHelper.applyExtensionOverride = live }
        LidSleepHelper.applyExtensionOverride = { calls.add($0); return true }
        let id = "com.test.lid2871.\(UUID().uuidString)"
        ids.append(id)
        let services = LiveExtensionHostServices(defaults: scratchDefaults("lid2871"))
        await services.caffeinateSetDisableLidSleep(extensionID: id, on: true)
        end()
        services.resetResources(extensionID: id, keepsLid: !AppDelegate.personQuit)
        await drain()
        return calls.value
    }

    func testOnlyThePersonsQuitSendsTheOff() async {
        AppDelegate.endForRelaunch(terminate: {})
        let update = await callsAtTheEnd {}
        XCTAssertEqual(update, [true], "an update's end sent the off")
        let quit = await callsAtTheEnd { AppDelegate.quitByPerson(terminate: {}) }
        XCTAssertEqual(quit, [true, false])
        let restart = await callsAtTheEnd { AppDelegate.endForRelaunch(terminate: {}) }
        XCTAssertEqual(restart, [true], "Restart sent the off")
    }

    /// The person's quit sends the off itself and waits for the answer, once, 2 s at most. Every other end sends nothing.
    func testThePersonsQuitDeliversTheOff() async {
        for answers in [true, false] {   // false: the answer never comes, and the quit goes on
            LidSleepHelper.resetForTests()
            let fake = use(.enabled, version: LidSleepHelper.currentVersion)
            fake.offAnswers = answers
            LidSleepHelper.releaseLidAtQuit(personQuit: true)
            XCTAssertEqual(fake.events, [], "not held: nothing to send")
            _ = await set(true)
            await settle()
            LidSleepHelper.releaseLidAtQuit(personQuit: false)
            XCTAssertEqual(fake.events, ["lid"], "an update's end sent the off")
            XCTAssertTrue(LidSleepHelper.overrideWanted)
            LidSleepHelper.releaseLidAtQuit(personQuit: true)
            XCTAssertEqual(fake.events, ["lid", "off", "wait 2"])
            XCTAssertFalse(LidSleepHelper.overrideWanted)
            LidSleepHelper.releaseLidAtQuit(personQuit: true)
            XCTAssertEqual(fake.count("off"), 1)
        }
    }

    func testAQuitWithoutAConnectionDoesNotWait() async {
        let fake = use(.enabled, version: LidSleepHelper.currentVersion)
        fake.connectionOpen = false
        _ = await set(true)
        await settle()
        LidSleepHelper.releaseLidAtQuit(personQuit: true)
        XCTAssertEqual(fake.events, ["lid"])
    }

    /// A scan by necessity: applicationWillTerminate and the menus cannot run in a row.
    func testEveryQuitAPersonChoosesIsMarkedAndTheEndReadsTheMark() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp")
        let delegate = try String(contentsOf: app.appendingPathComponent("AppDelegate.swift"), encoding: .utf8)
        XCTAssertTrue(delegate.contains("resetResources(extensionID: record.id, keepsLid: !Self.personQuit)"))
        XCTAssertTrue(delegate.contains("LidSleepHelper.releaseLidAtQuit(personQuit: Self.personQuit)"))
        XCTAssertTrue(delegate.contains("onQuit: { AppDelegate.quitByPerson() }"))
        XCTAssertTrue(delegate.contains("@objc private func quitFromMenu() { AppDelegate.quitByPerson() }"))
        XCTAssertTrue(delegate.contains("if !$0 { Self.personQuit = false }"), "a cancelled quit is forgotten")
        XCTAssertFalse(delegate.contains("#selector(NSApplication.terminate(_:))"), "a Quit item without the mark")
        let runner = try String(contentsOf: app.appendingPathComponent("RunnerPanel.swift"), encoding: .utf8)
        XCTAssertTrue(runner.contains("AppDelegate.quitByPerson()"))
        XCTAssertFalse(runner.contains("NSApp.terminate"))
        let helper = try String(contentsOf: app.appendingPathComponent("LidSleepHelper.swift"), encoding: .utf8)
        XCTAssertTrue(helper.contains("if connection === conn { connection = nil; connectionLost() }"))
    }
}

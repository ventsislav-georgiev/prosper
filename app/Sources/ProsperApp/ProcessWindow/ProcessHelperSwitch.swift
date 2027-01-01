import AppKit
import os
import ProcessHelperAppSide
import Security
import ServiceManagement

/// #3202: what macOS says of the root helper's background item.
enum ProcessHelperStatus: Sendable { case unknown, needsApproval, enabled }

/// SMAppService behind a seam: no row registers a real helper. Everything but `openLoginItems` blocks, so never on the main thread.
protocol ProcessHelperRegistrar: Sendable {
    func status() -> ProcessHelperStatus
    func register() throws
    /// `done`: macOS has finished; false: with an error.
    func unregister(_ done: @escaping @Sendable (Bool) -> Void)
    @MainActor func openLoginItems()
}

struct SMAppServiceProcessHelper: ProcessHelperRegistrar {
    static let plist = ProcessHelperClient.label + ".plist"
    private var service: SMAppService { SMAppService.daemon(plistName: Self.plist) }

    func status() -> ProcessHelperStatus {
        switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .needsApproval
        default: .unknown
        }
    }
    func register() throws { try service.register() }
    func unregister(_ done: @escaping @Sendable (Bool) -> Void) { service.unregister { done($0 == nil) } }
    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

/// #3202: THE one switch for the facts of all programs, with the app's one flag and one client for the root helper. Only a press of
/// a person in the window turns it on. Its state is what macOS and the helper said last; what is kept only says whether to ask them.
@MainActor
final class ProcessHelperSwitch: ObservableObject {
    /// Why it was not turned on. All of them: it is off.
    enum Trouble: Equatable, CaseIterable { case refused, silent, declined, timeout, busy, wrongUser, notStored, unreadable, notAllowed, other }
    /// It is on, or may be, and something is wrong.
    enum Doubt: Equatable, CaseIterable { case silent, offSilent, offNotStored, otherUser }

    enum State: Equatable {
        /// This build has no helper, or one that is not signed as ours; or that is still being looked at.
        case absent
        case off(Trouble?)
        /// `wasOn`: the helper's own file may still say "on", and only the helper can change it.
        case turningOn, needsApproval(wasOn: Bool), asking
        /// It was on when the app was used last; nobody has been asked yet.
        case checking
        case on(Doubt?), turningOff
        /// The helper that answers is of an older version: nothing is read.
        case old
        /// It was on, and macOS does not know it any more: nothing is read.
        case gone
    }

    /// The one setting. `version`: of the app that registered the helper; empty: to be registered anew.
    struct Kept: Equatable {
        var version: String
        /// Set before "on" is sent, taken back only when the helper said that it is off.
        var mayBeOn: Bool
        /// As a version: the person turned it off while macOS did not know the helper, so the helper could not be told. No start registers it.
        static let off = "off"

        init(version: String, mayBeOn: Bool) { (self.version, self.mayBeOn) = (version, mayBeOn) }
        init?(stored: Any?) {
            guard let stored = stored as? [String: Any], let version = stored["version"] as? String, let mayBeOn = stored["mayBeOn"] as? Bool else { return nil }
            self.init(version: version, mayBeOn: mayBeOn)
        }
        var stored: [String: Any] { ["version": version, "mayBeOn": mayBeOn] }
    }

    struct Outside {
        var registrar: any ProcessHelperRegistrar
        /// The helper in the bundle is signed as the one the client talks to. Blocks.
        var isOurs: @Sendable () -> Bool
        /// Of this app.
        var version: String
        var strip: @Sendable () -> Void
        var load: @MainActor () -> Kept?
        var save: @MainActor (Kept?) -> Void
        /// Longer than the client's pause between two connections.
        var pause: @Sendable () async -> Void
        var unregisterLimit = 30.0
        /// Between two tries; ends at once when its task is cancelled.
        var wait: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    }

    @Published private(set) var state = State.absent {
        didSet {
            guard state != oldValue else { return }
            Self.log.notice("facts of all programs: \(self.state.name, privacy: .public)")
            if oldValue != .absent, let words = state.sentence { tell(words) }        // that it can be offered is no news
        }
    }
    let client: ProcessHelperClient
    /// VoiceOver of the open window.
    var tell: (String) -> Void = { _ in }
    /// A window is open that shows what the helper tells.
    var isWanted: () -> Bool = { false }

    private nonisolated static let log = Logger(subsystem: "eu.illegible.prosper", category: "processhelper")
    private let flag: ProcessHelperFlag
    private var outside: Outside?
    private var isLive: Bool?
    /// Counts each "off" and each change of the extension: no try that began before it goes on.
    private var wish = 0
    private var waiting: Task<Void, Never>?
    /// What macOS is asked waits in line here, off the main thread.
    private let queue = DispatchQueue(label: "eu.illegible.prosper.facts.registrar", qos: .userInitiated)
    /// Whoever is not of the last turn stops at its next step.
    private var turn = 0
    private var work: Task<Void, Never>?

    /// Without `outside` nothing here does anything.
    init(_ outside: Outside? = nil, flag: ProcessHelperFlag = ProcessHelperFlag(), client: ProcessHelperClient? = nil) {
        (self.outside, self.flag, self.client) = (outside, flag, client ?? ProcessHelperClient(flag))
    }

    /// The app's own. Never under XCTest, and not in a build without the helper.
    func goLive() {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/\(SMAppServiceProcessHelper.plist)")
        guard outside == nil, NSClassFromString("XCTestCase") == nil, FileManager.default.fileExists(atPath: plist.path) else { return }
        outside = Outside(registrar: SMAppServiceProcessHelper(), isOurs: { Self.isOurs(Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ProsperProcessHelper")) },
                          version: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
                          strip: { QuarantineStripper.waitForStrip() },
                          load: { Preferences.processInspectorHelper }, save: { Preferences.processInspectorHelper = $0 },
                          pause: { try? await Task.sleep(for: .seconds(ProcessHelperClient.usualPause + 0.2)) })
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appIsActive() }
        }
    }

    /// A build that is signed another way would register a root job that the client then refuses to talk to. Any error is a no.
    nonisolated static func isOurs(_ file: URL, _ signature: String = ProcessHelperClient.signature) -> Bool {
        var code: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(signature as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement) == errSecSuccess
    }

    // MARK: who asks

    /// The extension is on or off now; told at launch and at each change of any extension.
    func setLive(_ isOn: Bool) {
        guard outside != nil, isOn != isLive else { return }
        isLive = isOn
        stopTries()
        if isOn { start() } else { leave() }
    }

    /// Only for a person's press in the window.
    func turnOn() {
        guard state.canTurnOn else { return }
        run(.turningOn) { await self.goOn($0) }
    }

    func turnOff() {
        guard state.canTurnOff else { return }
        stopTries()
        run(.turningOff, always: true) { _ in await self.goOff() }
    }

    private func stopTries() {
        wish += 1
        waiting?.cancel()
    }

    func openLoginItems() { outside?.registrar.openLoginItems() }

    /// The panel that told why it was not turned on is closed.
    func forgetTrouble() { if case .off(.some) = state { state = .off(nil) } }

    /// The window is shown. With the extension off nothing comes on again.
    func look() {
        guard isLive == true else { return }
        switch state {
        case .checking, .on, .needsApproval: run(nil) { await self.lookNow($0) }
        case .absent, .off, .turningOn, .asking, .turningOff, .old, .gone: break
        }
    }

    func appIsActive() {
        switch state {
        case .needsApproval where isLive == false: leave()          // macOS may let it run again: only now can it be turned off
        case .needsApproval(wasOn: true): look()
        default: if isWanted() { look() }       // approved now: the administrator is asked for only with a window that says why
        }
    }

    /// First whether there is a helper to offer. For a person who never turned it on that is all. It asks macOS only, never the helper:
    /// that one would start.
    private func start() {
        let mine = wish
        run(state == .turningOff ? nil : .absent, always: true) { _ in
            guard mine == self.wish, let outside = self.outside else { return }
            self.state = .absent
            let isOurs = await self.offMain { outside.isOurs() }
            guard mine == self.wish else { return }
            guard isOurs else { return self.flag.set(false) }       // what is kept stays, for a build that has it again
            guard self.mayBeOn else { return self.state = .off(nil) }
            self.state = .checking
            if self.kept?.version == Kept.off {
                await self.goOff()
            } else {
                let outcome = await self.settle(.start)
                guard mine == self.wish else { return }         // "off" comes next, and says how it stands
                if outcome == .enabled { self.flag.set(true) } else { self.unreachable(outcome) }
            }
            if self.isWanted() { self.look() }          // the window was faster
        }
    }

    /// Off, in the same order as by a press. Without an answer it stays registered, and is tried again at the next launch.
    private func leave() {
        switch state {
        case .off, .absent: if kept == nil { return }
        default: break
        }
        run(.turningOff, always: true) { _ in await self.goOff() }
    }

    // MARK: the steps

    private var kept: Kept? {
        get { outside?.load() }
        set { outside?.save(newValue) }
    }
    private var mayBeOn: Bool {
        get { kept?.mayBeOn ?? false }
        set { if kept?.mayBeOn != newValue { kept = Kept(version: kept?.version ?? "", mayBeOn: newValue) } }
    }

    /// One after the other; only the question for an administrator is not waited for. `always`: runs to its end even when something
    /// newer waits.
    private func run(_ new: State?, always: Bool = false, _ body: @escaping @MainActor (Int) async -> Void) {
        turn += 1
        let mine = turn, before = state == .asking ? nil : work
        if let new { state = new }
        work = Task {
            await before?.value
            if always || mine == self.turn { await body(mine) }
        }
    }

    private func goOn(_ mine: Int) async {
        var outcome = await settle(.press), isAnew = false
        while true {
            guard mine == turn else { return }
            guard outcome == .enabled else { return unreachable(outcome) }
            flag.set(true)
            let info = await twice { await self.client.info() }
            guard mine == turn else { return }
            guard let info else { return unsure(.silent, .silent) }
            if info.version >= ProcessHelperClient.helperVersion { break }
            flag.set(false)
            guard !isAnew else { return state = .old }
            isAnew = true
            outcome = await settle(.anew)
        }
        // The file may say "on" from another time: whatever the person answers now, it starts from off.
        let cleared = await twice { await self.client.setReads(false) }
        guard mine == turn else { return }
        guard cleared == .done else { return cleared == nil ? unsure(.silent, .silent) : unsure(.offNotStored, .notStored) }
        mayBeOn = true
        state = .asking
        let answer = await client.setReads(true)
        guard mine == turn else { return }
        switch answer {
        case .done?: state = .on(nil)
        case .declined?: failed(.declined)
        case .timeout?: failed(.timeout)
        case .busy?: failed(.busy)
        case .wrongUser?: failed(.wrongUser)
        case .notStored?: failed(.notStored)
        case .unreadable?: failed(.unreadable)
        case .notAllowed?: failed(.notAllowed)
        case .some: failed(.other)
        case nil: await readTheTruth(mine, ifOff: .silent)
        }
    }

    /// No answer is neither a yes nor a no: an ordinary read tells which.
    private func readTheTruth(_ mine: Int, ifOff why: Trouble?) async {
        let reply = await twice { await self.client.ask(.processNumbers) }
        guard mine == turn else { return }
        switch reply?.result {
        case nil: state = .on(.silent)
        case .switchedOff?: failed(why)
        case .wrongUser?: state = .on(.otherUser)
        case .some: state = .on(nil)            // every other refusal comes after the switch
        }
    }

    private func lookNow(_ mine: Int) async {
        if kept?.version == Kept.off { return await goOff() }       // turned off, and not done yet: nothing is read until then
        let outcome = await settle(.look)
        guard mine == turn else { return }
        guard outcome == .enabled else { return unreachable(outcome) }
        guard mayBeOn else { return await goOn(mine) }          // approved now: the person pressed Turn On before that
        flag.set(true)
        let info = await twice { await self.client.info() }
        guard mine == turn else { return }
        guard let info else { return state = .on(.silent) }
        guard info.version >= ProcessHelperClient.helperVersion else {
            flag.set(false)
            return state = .old
        }
        await readTheTruth(mine, ifOff: nil)
    }

    /// The helper's own switch first, and its answer; then the flag, which ends the connection; then macOS. Without the answer
    /// nothing else happens: the file would stay "on", and a later helper would read without asking.
    private func goOff() async {
        guard mayBeOn else { return await remove() }
        if kept?.version == "" { kept = Kept(version: Kept.off, mayBeOn: true) }       // it was due: not any more
        let outcome = await settle(.off)
        guard outcome == .enabled else { return unreachable(outcome) }
        flag.set(true)
        switch await twice({ await self.client.setReads(false) }) {
        case .done?:
            mayBeOn = false
            await remove()
        case .notStored?: state = .on(.offNotStored)
        default: state = .on(.offSilent)
        }
    }

    /// Only when the helper's file is off.
    private func remove() async {
        flag.set(false)
        guard let outside else { return }
        let isGone = await offMain { outside.registrar.status() == .unknown || Self.unregister(outside) }
        kept = isGone ? nil : Kept(version: "", mayBeOn: false)
        state = .off(nil)
    }

    /// macOS does not let it run, so it reads nothing and answers nothing.
    private func unreachable(_ outcome: Outcome) {
        flag.set(false)
        if outcome == .unknown, kept?.version == Kept.off { return state = .off(nil) }
        state = outcome == .needsApproval ? .needsApproval(wasOn: mayBeOn) : mayBeOn ? .gone : .off(.refused)
    }

    private func unsure(_ doubt: Doubt, _ trouble: Trouble) { if mayBeOn { state = .on(doubt) } else { failed(trouble) } }

    private func failed(_ why: Trouble?) {
        mayBeOn = false
        flag.set(false)
        state = .off(why)
    }

    /// The client answers nil at once for a moment after a connection.
    private func twice<T>(_ ask: @MainActor () async -> T?) async -> T? {
        if let answer = await ask() { return answer }
        await outside?.pause()
        return await ask()
    }

    // MARK: macOS

    /// `look`: registers nothing that macOS does not know. `start`: that too, but for one that an update of ours had unregistered (kept version ""). `press`: always. `anew`: also when
    /// all looks right. `off`: nothing is registered, and nobody minds how the helper is signed.
    enum Ask: Sendable { case off, look, start, press, anew }
    /// `refused`: by macOS. `notOurs`: by us. `stopped`: refused, and then somebody turned it off.
    enum Outcome: Sendable { case enabled, needsApproval, unknown, refused, notOurs, stopped }

    /// #3637: macOS refuses a register for a moment after an unregister. The pauses are those of the lid helper, each once; where a person
    /// may wait for it, only the first ones, 8 s together.
    private nonisolated static func pauses(_ ask: Ask) -> [TimeInterval] {
        switch ask {
        case .off: []
        case .start: LidSleepHelper.pauses
        case .look, .press, .anew: Array(LidSleepHelper.pauses.prefix { $0 < 10 })
        }
    }

    /// Each try is a whole one: it looks at the status and the signature again. The pause holds neither the queue nor the main thread.
    private func settle(_ ask: Ask) async -> Outcome {
        guard let outside else { return .unknown }
        let mine = wish
        var ask = ask, number = 1, pauses = Self.pauses(ask)[...]
        while true {
            let outcome = await attempt(ask, number, mine, outside)
            guard outcome == .refused else { return outcome }
            guard mine == wish else { return .stopped }
            guard let seconds = pauses.popFirst() else { return .refused }
            let pause = Task { await outside.wait(seconds) }
            waiting = pause
            await pause.value
            guard mine == wish else { return .stopped }
            if ask == .look { ask = .start }        // we took it away ourselves: kept version ""
            number += 1
        }
    }

    /// Small, and apart from LidSleepHelper, whose rules it follows: an app that was updated registers its helper anew, after the
    /// completion of unregister, and what macOS refuses stays due.
    private func attempt(_ ask: Ask, _ number: Int, _ mine: Int, _ outside: Outside) async -> Outcome {
        let version = kept?.version
        let (before, known) = await offMain { Self.look(ask, version, number, outside) }
        if let known { return known }
        if before == .enabled {
            guard await offMain({ outside.isOurs() }) else { return .notOurs }          // one that works is not taken away for it
            guard mine == wish else { return .stopped }
            kept = Kept(version: "", mayBeOn: mayBeOn)          // before it goes: the app may end on the way
            _ = await offMain { Self.unregister(outside) }
        }
        guard mine == wish else { return .stopped }
        let outcome = await offMain { Self.register(before, number, outside) }
        if outcome == .enabled || outcome == .needsApproval && before != .needsApproval { kept = Kept(version: outside.version, mayBeOn: mayBeOn) }
        return outcome
    }

    private func offMain<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { waiting in queue.async { waiting.resume(returning: body()) } }
    }

    /// How it stands. The second value: that is all; nil: it is to be registered. Who switched it off in System Settings is not overruled
    /// by a start or a further try.
    private nonisolated static func look(_ ask: Ask, _ kept: String?, _ number: Int, _ outside: Outside) -> (ProcessHelperStatus, Outcome?) {
        let before = outside.registrar.status()
        switch before {
        case .enabled where ask == .off || ask == .look && kept == Kept.off || ask != .anew && kept == outside.version: return (before, .enabled)
        case .needsApproval where ask == .off || ask == .look || ask == .start || number > 1 || kept == outside.version: return (before, .needsApproval)
        case .unknown where ask == .off || ask == .look || ask == .start && kept?.isEmpty != true: return (before, .unknown)
        default: break
        }
        outside.strip()
        return (before, nil)
    }

    private nonisolated static func register(_ before: ProcessHelperStatus, _ number: Int, _ outside: Outside) -> Outcome {
        guard outside.isOurs() else { return .notOurs }
        var failure: NSError?
        do { try outside.registrar.register() } catch { failure = error as NSError }
        let after = outside.registrar.status(), why = failure.map { ", \($0.domain) \($0.code)" } ?? ""
        log.notice("facts helper try \(number, privacy: .public): \(String(describing: before), privacy: .public) -> \(String(describing: after), privacy: .public)\(why, privacy: .public)")
        switch after {
        case .needsApproval: return .needsApproval          // register() throws then too
        case .enabled where failure == nil: return .enabled
        default: return .refused            // the status can lag behind an unregister
        }
    }

    private nonisolated static func unregister(_ outside: Outside) -> Bool {
        let done = DispatchSemaphore(value: 0), isGone = OSAllocatedUnfairLock(initialState: false)
        outside.registrar.unregister { answer in
            isGone.withLock { $0 = answer }
            done.signal()
        }
        let isInTime = done.wait(timeout: .now() + outside.unregisterLimit) == .success
        return isInTime && isGone.withLock { $0 }
    }
}

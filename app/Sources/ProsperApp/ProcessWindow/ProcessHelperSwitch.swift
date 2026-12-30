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

    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "processhelper")
    private let flag: ProcessHelperFlag
    private var outside: Outside?
    private var isLive: Bool?, lives = 0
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
        lives += 1
        if isOn { start() } else { leave() }
    }

    /// Only for a person's press in the window.
    func turnOn() {
        guard state.canTurnOn else { return }
        run(.turningOn) { await self.goOn($0) }
    }

    func turnOff() {
        guard state.canTurnOff else { return }
        run(.turningOff, always: true) { _ in await self.goOff() }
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
        let mine = lives
        run(state == .turningOff ? nil : .absent, always: true) { _ in
            guard mine == self.lives, let outside = self.outside else { return }
            self.state = .absent
            let isOurs = await self.offMain { outside.isOurs() }
            guard mine == self.lives else { return }
            guard isOurs else { return self.flag.set(false) }       // what is kept stays, for a build that has it again
            guard self.mayBeOn else { return self.state = .off(nil) }
            self.state = .checking
            switch await self.settle(.start) {
            case .enabled: self.flag.set(true)
            case let other: self.unreachable(other)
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
    enum Outcome: Sendable { case enabled, needsApproval, unknown, refused }

    private func settle(_ ask: Ask) async -> Outcome {
        guard let outside else { return .unknown }
        let version = kept?.version
        let (outcome, new) = await offMain { Self.settle(ask, version, outside) }
        if let new { kept = Kept(version: new, mayBeOn: mayBeOn) }
        return outcome
    }

    private func offMain<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { waiting in queue.async { waiting.resume(returning: body()) } }
    }

    /// Small, and apart from LidSleepHelper's, whose rules it follows: an app that was updated registers its helper anew, after the
    /// completion of unregister, and what macOS refuses stays due. The second value: the version to keep; nil: as it was.
    private nonisolated static func settle(_ ask: Ask, _ kept: String?, _ outside: Outside) -> (Outcome, String?) {
        let before = outside.registrar.status()
        switch before {
        case .enabled where ask == .off || ask != .anew && kept == outside.version: return (.enabled, nil)
        case .needsApproval where ask == .off || ask == .look || kept == outside.version: return (.needsApproval, nil)
        case .unknown where ask == .off || ask == .look || ask == .start && kept?.isEmpty != true: return (.unknown, nil)
        default: break
        }
        outside.strip()
        if before == .enabled {
            guard outside.isOurs() else { return (.refused, nil) }          // one that works is not taken away for it
            _ = unregister(outside)
        }
        guard outside.isOurs() else { return (.refused, before == .enabled ? "" : nil) }
        let isRefused = (try? outside.registrar.register()) == nil
        switch outside.registrar.status() {
        case .needsApproval: return (.needsApproval, before == .needsApproval ? nil : outside.version)      // register() throws then too
        case .enabled where !isRefused: return (.enabled, outside.version)
        default: return (.refused, "")          // the status can lag behind an unregister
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

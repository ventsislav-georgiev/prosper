import AppKit
import Combine
import notify
import ProsperClipboard

/// Where the notices come from. Under XCTest no real centre is heard.
@MainActor
struct ProtectionNoticeNotices {
    nonisolated static let settings = "com.apple.systempreferences"
    static let tapAdded = "com.apple.coregraphics.eventTapAdded"
    static let listChanged = "com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"

    var workspace: NotificationCenter
    var distributed: NotificationCenter
    var darwin: (String, @escaping @MainActor () -> Void) -> any Cancellable
    /// The program a workspace notice is about.
    var program: @Sendable (Notification) -> String?
    var screenNow: () -> ScreenGate

    static func live(underTest: Bool = NSClassFromString("XCTestCase") != nil) -> Self {
        let program: @Sendable (Notification) -> String? = {
            ($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
        }
        guard !underTest else {
            return Self(workspace: NotificationCenter(), distributed: NotificationCenter(), darwin: { _, _ in AnyCancellable {} },
                        program: program, screenNow: { ScreenGate() })
        }
        return Self(workspace: NSWorkspace.shared.notificationCenter, distributed: DistributedNotificationCenter.default(),
                    darwin: { name, hear in
                        var token: Int32 = 0
                        guard notify_register_dispatch(name, &token, .main, { _ in MainActor.assumeIsolated { hear() } })
                                == NOTIFY_STATUS_OK else { return AnyCancellable {} }
                        let mine = token
                        return AnyCancellable { notify_cancel(mine) }
                    },
                    program: program, screenNow: { ScreenGate.atStart() })
    }

    /// Each notice as the controller's event. `tell` may still come once after a cancel (a block that was under way).
    func listen(_ tell: @escaping @MainActor @Sendable (ProtectionNoticeController.Event) -> Void) -> [any Cancellable] {
        var all: [any Cancellable] = [darwin(Self.tapAdded) { tell(.eventTapAdded) }, darwin(Self.listChanged) { tell(.hiddenListChanged) }]
        func on(_ center: NotificationCenter, _ name: Notification.Name,
                _ event: @escaping @Sendable (Notification) -> ProtectionNoticeController.Event?) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let e = event(note) else { return }
                MainActor.assumeIsolated { tell(e) }
            }
            all.append(AnyCancellable { center.removeObserver(token) })
        }
        let program = program
        on(workspace, NSWorkspace.didLaunchApplicationNotification) {
            [ProtectionNoticeBar.agent, ProtectionNoticeBar.menuBar].contains(program($0)) ? .agentLaunched : .appLaunched
        }
        on(workspace, NSWorkspace.didTerminateApplicationNotification) { program($0) == Self.settings ? .settingsClosed : nil }
        on(workspace, NSWorkspace.didWakeNotification) { _ in .wake }
        for (name, screen) in ScreenGate.notifications {
            guard let event = Self.event(screen) else { continue }
            on(ScreenGate.center(for: screen) == .distributed ? distributed : workspace, name) { _ in event }
        }
        return all
    }

    static func event(_ e: ScreenGate.Event) -> ProtectionNoticeController.Event? {
        switch e {
        case .sleep: .screensSleep
        case .wake: .screensWake
        case .lock: .locked
        case .unlock: .unlock
        case .popoverShown: nil
        }
    }
}

/// The one owner of the controller (#3338). It installs nothing (no observer, no timer, no read) until the switch is on and
/// a person allowed the access, or something of ours is left to be put back. #3339 shows `status` and `leftBehind`.
@MainActor
final class ProtectionNotice: ObservableObject {
    static let shared = ProtectionNotice()
    static let quitLimit: TimeInterval = 1.5

    @Published private(set) var status = ProtectionNoticeStatus.off
    /// A journal is there (or one of a newer Prosper): the section is shown then, on any macOS.
    @Published private(set) var leftBehind = false

    private var system: ProtectionNoticeSystem
    private let notices: ProtectionNoticeNotices
    private let wanted: () -> Bool
    private let clock: () -> TimeInterval
    private let runLoop: (TimeInterval) -> Void
    private lazy var controller: ProtectionNoticeController = {
        let c = ProtectionNoticeController(system: system)
        c.onStatus = { [weak self] in self?.told($0) }
        return c
    }()

    private var extensionLive = true
    /// The switch as last seen; nil before the first look at launch.
    private var on: Bool?
    /// The switch moved since the launch: only that is the person's own "on" (it allows a further insert).
    private var moved = false
    /// What the controller was told last; nil = it has nothing to do.
    private var running: Bool?
    private var prepared = false
    private var preparing: (any Cancellable)?
    private var observers: [any Cancellable] = []
    private var ended = false

    /// `wanted`: never, until #3339 reads `Preferences.protectionNoticeHidden` here, together with the section that names the
    /// hidden apps: any program of this user can set that key. A journal left behind is put back all the same.
    init(system: ProtectionNoticeSystem = .live(), notices: ProtectionNoticeNotices = .live(),
         wanted: @escaping () -> Bool = { false },
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         runLoop: @escaping (TimeInterval) -> Void = { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: $0)) }) {
        self.system = system
        self.notices = notices
        self.wanted = wanted
        self.clock = clock
        self.runLoop = runLoop
        self.system.saveJournal = { [weak self] data in
            let ok = system.saveJournal(data)
            self?.lookAtJournal()
            return ok
        }
    }

    // MARK: - From outside

    /// At launch and whenever the extension goes on or off. An extension that is off counts as the switch off.
    func reconcile(extensionLive: Bool) {
        self.extensionLive = extensionLive
        switchChanged()
    }

    /// #3339 calls it after it wrote `Preferences.protectionNoticeHidden`.
    func switchChanged() {
        guard !ended else { return }
        let new = wanted() && extensionLive
        if let on, on != new { moved = true }
        on = new
        lookAtJournal()
        apply()
    }

    /// The person's press on Allow, and on "Try again": looks once more, whatever was seen before.
    func allow() {
        guard !ended else { return }
        system.allow()
        preparing?.cancel()
        preparing = nil
        prepared = false
        apply()
    }

    /// Only from applicationWillTerminate: it ends the controller for good. An end that is not the person's own Quit (an
    /// update, Restart, a logout) leaves entry and journal: the next Prosper goes on with them and uses no insert up.
    func quit(personQuit: Bool) {
        guard !ended else { return }
        ended = true
        preparing?.cancel()
        preparing = nil
        defer { takeDown() }
        guard personQuit, needsRestore, system.allowed() else { return }
        var done = false
        controller.quit { done = true }
        let end = clock() + Self.quitLimit
        while !done {
            let left = end - clock()
            guard left > 0 else { return }   // the journal stays
            runLoop(min(left, 0.05))
        }
    }

    // MARK: - Inside

    private var stored: ProtectionNoticeJournal.Stored { ProtectionNoticeJournal.read(system.loadJournal()) }
    private var needsRestore: Bool {
        if case .journal(let j) = stored { return j.needsRestore }
        return false
    }

    private func lookAtJournal() {
        let new = stored == .foreign || needsRestore
        if leftBehind != new { leftBehind = new }
    }

    private func apply(looked: Bool = false) {
        guard !ended, preparing == nil else { return }   // the end of `prepare` comes back here
        let on = on ?? false
        guard on || running == true || needsRestore else { return rest(.off) }
        if on, running == nil, !needsRestore, !system.supported() { return rest(.worksDifferently) }
        guard system.allowed() || running != nil else { return rest(on ? .accessMissing : .restoreFailed) }
        guard prepared else {
            status = .working
            preparing = system.prepare { [weak self] in
                guard let self else { return }
                preparing = nil
                prepared = true
                apply(looked: true)
            }
            return
        }
        listen()
        let before = running
        running = on
        switch (before, on) {
        case (true?, true): if looked { controller.event(.settingsClosed) }   // the same as after a change in System Settings
        case (_, true): moved ? controller.setOn(true) : controller.start(on: true)
        case (true?, false): controller.setOn(false)
        case (nil, false): controller.start(on: false)
        case (false?, false): if looked { controller.retryRestore() }
        }
        if before != on { tellScreen() }
        told(controller.status)
    }

    private func told(_ new: ProtectionNoticeStatus) {
        if status != new { status = new }
        if running == false, !needsRestore { takeDown() }
    }

    private func rest(_ new: ProtectionNoticeStatus) {
        if status != new { status = new }
        takeDown()
    }

    private func listen() {
        guard observers.isEmpty else { return }
        observers = notices.listen { [weak self] event in
            guard let self, !observers.isEmpty else { return }
            controller.event(event)
        }
    }

    /// The notices only tell what changes later: a Mac that is locked now rests at once.
    private func tellScreen() {
        guard running == true else { return }
        let screen = notices.screenNow()
        if screen.screenLocked { controller.event(.locked) }
        if screen.displayAsleep { controller.event(.screensSleep) }
    }

    private func takeDown() {
        for o in observers { o.cancel() }
        observers = []
        running = nil
    }
}

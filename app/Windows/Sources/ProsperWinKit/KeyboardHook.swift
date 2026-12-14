// The keystroke feed of snippet expansion (#2577, W9; docs/windows-app-design.md section 4 "Text expansion"):
// a WH_KEYBOARD_LL hook on a thread of its own (QA q1576 n2, `HookThread`), whose callback turns each KBDLLHOOKSTRUCT
// into a `SnippetKeyEvent` and hands it through `HookHandoff` to `KeyboardHookRouter` on the main queue, the pure seam
// in front of ProsperCore's SnippetExpander (which is @MainActor, so it never runs on the hook thread).
//
// Why a thread of its own (q1576 n2): on the loop thread every main-queue job (the library re-read, the injection,
// later W4/W5 work) delayed every keystroke, and repeated LowLevelHooksTimeout overruns make Windows remove the hook
// without telling. Now the hook thread only waits for the main queue up to `HookHandoff.defaultWaitLimit`; past it the
// key goes through and the router restarts its buffer when it gets to it (`keyWentThrough`), so a stalled main queue
// costs a missed expansion and never a hook past its timeout.
//
// QA q1580 n1: `keyWentThrough` alone does not keep an expansion right. The injection is a later main-queue job than
// the judge that fired it, and the loop runs it on a later turn (after pending Win32 messages and other jobs); a key
// the hook lets through in that gap reaches the field before the batch, and the batch's backspaces would then erase
// that key and leave a keyword character behind. Its `keyWentThrough` is queued behind the injection, too late. So the
// handoff counts every key it let through (`passedThroughCount`), the keyboard takes the count of the key that fired
// (`markForKeyInFlight`), and the injection is dropped (reported, nothing typed back) when the count moved or a key
// is still waiting for the main queue (`keysWentThrough(since:)`).
//
// The router, per key down:
//   1. skips Prosper's own injected events (dwExtraInfo == 'PROS'), so an expansion never feeds itself;
//   2. reads the focus (`FocusReading`, SecureFocus.swift) and clears the expander's buffer when the focus window
//      changed since the last key (QA q1556 W9 b, c: a keyword is never completed across two fields), or (#2590) the
//      focus generation moved (another element of the same HWND); the router compares it on the key, the
//      FocusWatchThread never touches the router;
//   3. on a reading that is secure or unknown, or a terminal window, clears the buffer and lets the key through
//      without showing it to the expander, so a password keystroke never sits in the typed buffer (QA q1556 W9 c);
//   4. otherwise calls `SnippetExpander.handle`, with the foreground exe as the bundle id its `ignoresApp` checks.
// True from the router swallows the key (the expander's trigger key); the hook then returns 1, else it calls the next
// hook. The router's job must stay short, since the hook waits for it: the injection and the snippets.json re-read are
// queued through `SnippetKeyboard.afterKey` as later main-queue jobs, never run in it.
//
// The buffer is cleared through the expander's own rule: a caret-move key (VK_LEFT, typed nothing) restarts it.
//
// Tests and the self-test drive the router with fake events, and `HookHandoff` and `HookThread` with fake work; only
// `KeyboardHook.install` calls SetWindowsHookExW, and nothing under XCTest installs it.
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// One low-level key event as the router sees it.
public struct SnippetKeyEvent: Equatable, Sendable {
    /// KBDLLHOOKSTRUCT.vkCode.
    public var virtualKey: UInt32
    /// WM_KEYDOWN or WM_SYSKEYDOWN (false for the releases).
    public var isKeyDown: Bool
    /// KBDLLHOOKSTRUCT.dwExtraInfo: `WindowsSnippetKeyboard.ownEventTag` on Prosper's own events.
    public var extraInfo: UInt
    /// The text the key types in the foreground layout (ToUnicodeEx), "" for none.
    public var typed: String
    public var control: Bool
    public var alt: Bool
    /// Either Windows key.
    public var windows: Bool

    public init(virtualKey: UInt32, isKeyDown: Bool = true, extraInfo: UInt = 0, typed: String = "",
                control: Bool = false, alt: Bool = false, windows: Bool = false) {
        self.virtualKey = virtualKey
        self.isKeyDown = isKeyDown
        self.extraInfo = extraInfo
        self.typed = typed
        self.control = control
        self.alt = alt
        self.windows = windows
    }
}

/// The pure seam between the hook and the expander. See the file header.
@MainActor
public final class KeyboardHookRouter {
    public let expander: SnippetExpander
    private let focus: @MainActor () -> FocusReading
    /// The reading the last key down was judged on; the expander's `secureInputActive` reads it.
    public private(set) var lastReading: FocusReading = .unknown
    private var lastFocusWindow: UInt?
    private var lastFocusGeneration: UInt64?
    /// QA q1576 n1: the text of the key being judged, set only while the expander handles it. When the expander fires
    /// on it the key is swallowed, and the keyboard's `triggerText` reads this so it can type the key back when the
    /// injection is dropped in the same field or SendInput inserts nothing.
    public private(set) var triggerInFlight: String?
    /// QA q1580 n1: the handoff in front of this router (`HookHandoff.init(router:)` sets it); nil when keys come
    /// straight to `handle` (the self-test, tests). The keyboard asks it whether a key went through since a fire.
    public private(set) weak var handoff: HookHandoff?

    public init(expander: SnippetExpander, focus: @escaping @MainActor () -> FocusReading) {
        self.expander = expander
        self.focus = focus
    }

    /// True when the key is swallowed (an expansion fired on it).
    public func handle(_ event: SnippetKeyEvent) -> Bool {
        guard event.extraInfo != WindowsSnippetKeyboard.ownEventTag else { return false }
        guard event.isKeyDown else { return false }
        let reading = focus()
        lastReading = reading
        // #2590: a moved focus generation is another element even in the same HWND (two fields of a browser page).
        if lastFocusWindow != reading.focusWindow || lastFocusGeneration != reading.focusGeneration {
            lastFocusWindow = reading.focusWindow
            lastFocusGeneration = reading.focusGeneration
            clearBuffer()
        }
        if reading.security.readsAsSecure || SecureFocus.isTerminalWindow(reading.windowClass) {
            clearBuffer()
            return false
        }
        // AltGr arrives as Ctrl+Alt and types text ("@" on a German layout): neither modifier then counts as a chord.
        let altGr = event.control && event.alt
        triggerInFlight = event.typed
        defer { triggerInFlight = nil }
        return expander.handle(keyCode: Int64(event.virtualKey), typed: event.typed,
                               controlHeld: event.control && !altGr,
                               optionHeld: event.alt && !altGr,
                               commandHeld: event.windows || (event.alt && !altGr),
                               bundleId: reading.exeName)
    }

    /// QA q1576 n2: the hook let this key through before the router could judge it (the main queue was behind,
    /// `HookHandoff`). The field holds a character the buffer never got, so the buffer restarts: a keyword typed across
    /// the stall does not expand, and none is completed against a buffer that no longer matches the field.
    public func keyWentThrough(_ event: SnippetKeyEvent) {
        guard event.isKeyDown, event.extraInfo != WindowsSnippetKeyboard.ownEventTag else { return }
        clearBuffer()
    }

    /// QA q1580 n1: called once by `HookHandoff.init(router:)`.
    fileprivate func attach(_ handoff: HookHandoff) {
        self.handoff = handoff
    }

    /// Restarts the expander's typed buffer with a caret-move key that types nothing.
    private func clearBuffer() {
        guard !expander.buffer.isEmpty else { return }
        _ = expander.handle(keyCode: Int64(WindowsSnippetKeyboard.vkLeft), typed: "", controlHeld: false,
                            optionHeld: false, commandHeld: false, bundleId: nil)
    }
}

/// Builds the Windows expander around the three seams and the router that feeds it.
public enum WindowsSnippets {
    /// The expander's `secureInputActive` reads the router's last reading (secure when there is no router), so the
    /// core's own gate and the router agree; no fill-in panel exists on Windows, so `frontmostPID` stays nil and an
    /// `{argument}` snippet is left as typed.
    @MainActor
    public static func router(library: any SnippetLibrary, preferences: any SnippetPreferences,
                              keyboard: WindowsSnippetKeyboard,
                              focus: @escaping @MainActor () -> FocusReading) -> KeyboardHookRouter {
        let expander = SnippetExpander(preferences: preferences, library: library, keyboard: keyboard)
        let router = KeyboardHookRouter(expander: expander, focus: focus)
        expander.secureInputActive = { [weak router] in router?.lastReading.security.readsAsSecure ?? true }
        keyboard.triggerText = { [weak router] in router?.triggerInFlight }
        keyboard.handoff = { [weak router] in router?.handoff }
        // QA q1586 n3: the focus key diagnostic (Win32Focus.read) is told through the keyboard's report, on the main
        // queue, never inside the read.
        UIAutomationFocus.keyDiagnostic.report = { [weak keyboard] line in
            WindowsSnippetKeyboard.onMainQueue { keyboard?.report(line) }
        }
        return router
    }
}

/// QA q1576 n2: carries each key down from the hook thread to the main queue, where the @MainActor router judges it,
/// and waits a bounded time for the answer, so the hook callback never blocks on a busy main queue past `waitLimit`.
///
/// Thread safety: the hook thread touches no router or expander state. The only state both threads touch is each
/// request's state and the `unclaimed`/`behind` counters below, all under `lock`. The swallow decision stays correct
/// because the router's answer is used only when the main queue CLAIMED the request before the hook gave up on it:
///   - claimed first: the hook waits for the answer (the router's handle is a focus read and the pure matcher, short),
///     up to `claimedWaitLimit` more (QA q1580 n2), and swallows exactly when the router fired in that time; past it
///     the key goes through (`judgeTimedOut`);
///   - the hook gave up first (`timedOut`, or `skipped` while the main queue is still behind): the key goes through,
///     and when the main queue reaches it the router is told `keyWentThrough` instead of judging it, so nothing fires
///     on a key the field already has.
/// QA q1580 n1: every key down that went through without the router's answer (`timedOut`, `skipped`,
/// `judgeTimedOut`) moves `passedThroughCount`, under `lock`, before the hook returns. An injection fired on a key
/// claimed at count N is sent only while the count is still N and no posted key is unclaimed (`keysWentThrough`).
/// Own tagged events and key releases are answered on the hook thread at once (they never expand), so Prosper's own
/// SendInput, which runs on the main queue, never waits on the main queue through the hook.
public final class HookHandoff: @unchecked Sendable {
    public enum Decision: Equatable, Sendable {
        /// An own tagged event or a release: let through without asking the main queue.
        case passedThrough
        /// The router judged the key in time: swallow it when true.
        case answered(Bool)
        /// The main queue did not claim the key within the wait limit: it went through.
        case timedOut
        /// A key while the main queue is still behind after a timeout: through at once, no wait.
        case skipped
        /// QA q1580 n2: the main queue claimed the key but the router did not answer within `claimedWaitLimit`: it went
        /// through, whatever the router decides later.
        case judgeTimedOut

        public var swallows: Bool { self == .answered(true) }
    }

    private final class Request: @unchecked Sendable {
        /// `gaveUp`: claimed, but the hook stopped waiting for the answer (q1580 n2).
        enum State { case pending, abandoned, claimed, gaveUp, answered(Bool) }
        var state: State
        let done = DispatchSemaphore(value: 0)
        init(_ state: State) { self.state = state }
    }

    /// Well under LowLevelHooksTimeout (Windows removes a hook that overruns it repeatedly), and short enough that a
    /// stall delays one keystroke by a tenth of a second at most.
    public static let defaultWaitLimit: TimeInterval = 0.1
    /// QA q1580 n2: how much longer the hook waits for the router once the main queue claimed the key. QA q1587 n1:
    /// both waits are cut to `defaultTotalDeadline` from the callback's entry, so the sum is never reached.
    public static let defaultClaimedWaitLimit: TimeInterval = 0.15
    /// QA q1587 n1: the most the hook holds one key, from the callback's entry, whatever the two limits above add up
    /// to.
    /// LowLevelHooksTimeout is undocumented (200-300 ms is quoted, admins can lower it) and Windows 7+ silently removes
    /// a hook that overruns it, so 0.1 + 0.15 s was too close; each wait is cut to what is left of this.
    public static let defaultTotalDeadline: TimeInterval = 0.18

    private let lock = NSLock()
    private let waitLimit: TimeInterval
    private let claimedWaitLimit: TimeInterval
    private let totalDeadline: TimeInterval
    private let post: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let deliver: @MainActor @Sendable (SnippetKeyEvent, _ wentThrough: Bool) -> Bool
    /// Requests posted that the main queue has not reached yet.
    private var unclaimed = 0
    /// Set when a request timed out; cleared once the main queue has reached every posted request.
    private var behind = false
    /// QA q1580 n1: key downs that went through without the router's answer. Wraps (&+=); only equality is read.
    private var passedThrough: UInt64 = 0
    /// QA q1580 n1: `passedThrough` when the key the router is judging now was claimed; nil outside a judge.
    private var claimedAt: UInt64?

    /// `post` runs work on the main queue (Windows: DispatchQueue.main.async); `deliver` is the router: judge the key,
    /// or (`wentThrough`) tell it the key already went through. Its return value is the swallow answer.
    public init(waitLimit: TimeInterval = HookHandoff.defaultWaitLimit,
                claimedWaitLimit: TimeInterval = HookHandoff.defaultClaimedWaitLimit,
                totalDeadline: TimeInterval = HookHandoff.defaultTotalDeadline,
                post: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void,
                deliver: @escaping @MainActor @Sendable (SnippetKeyEvent, _ wentThrough: Bool) -> Bool) {
        self.waitLimit = waitLimit
        self.claimedWaitLimit = claimedWaitLimit
        self.totalDeadline = totalDeadline
        self.post = post
        self.deliver = deliver
    }

    /// The handoff in front of `router`: a key the hook let through goes to `keyWentThrough`, any other to `handle`.
    /// QA q1580 n1: the router keeps a weak reference to it, so its keyboard can check `keysWentThrough(since:)`.
    @MainActor
    public convenience init(router: KeyboardHookRouter, waitLimit: TimeInterval = HookHandoff.defaultWaitLimit,
                            claimedWaitLimit: TimeInterval = HookHandoff.defaultClaimedWaitLimit,
                            totalDeadline: TimeInterval = HookHandoff.defaultTotalDeadline,
                            post: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        self.init(waitLimit: waitLimit, claimedWaitLimit: claimedWaitLimit, totalDeadline: totalDeadline, post: post,
                  deliver: { event, wentThrough in
            if wentThrough {
                router.keyWentThrough(event)
                return false
            }
            return router.handle(event)
        })
        router.attach(self)
    }

    /// QA q1580 n1: how many key downs went through without the router's answer so far.
    public var passedThroughCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return passedThrough
    }

    /// QA q1580 n1: read by the keyboard when the expander fires (inside the judge): the count at the moment the key
    /// being judged was claimed, nil when no key is being judged (a direct `router.handle`). The claim's count, not the
    /// count at the fire, so that this key's own `judgeTimedOut` (the hook giving up while the judge runs) counts too.
    public func markForKeyInFlight() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return claimedAt
    }

    /// QA q1580 n1: true when a key may have reached the field since `mark` was taken: a key went through (the count
    /// moved) or a posted key is not claimed yet (the hook is holding it, or it went through and its `keyWentThrough`
    /// is still queued). Either way the field no longer ends where the batch's backspaces assume.
    public func keysWentThrough(since mark: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return passedThrough != mark || unclaimed > 0
    }

    /// QA q1587 n1: the end of one wait: `limit` from now, but never past `entered` + `totalDeadline`. A deadline
    /// already past gives now (the wait returns at once unless the answer is already there).
    func waitEnd(limit: TimeInterval, entered: DispatchTime) -> DispatchTime {
        let now = DispatchTime.now()
        let total = entered + totalDeadline
        let byLimit = now + limit
        guard total > now else { return now }
        return min(byLimit, total)
    }

    /// Called on the hook thread for every key event. Never called on the main queue's thread (it would wait for
    /// itself until the limit). `entered` (QA q1587 n1) is when the hook callback was entered; both waits end by
    /// `entered` + `totalDeadline` at the latest.
    public func decide(_ event: SnippetKeyEvent, entered: DispatchTime = .now()) -> Decision {
        guard event.isKeyDown, event.extraInfo != WindowsSnippetKeyboard.ownEventTag else { return .passedThrough }
        lock.lock()
        let skipping = behind
        let request = Request(skipping ? .abandoned : .pending)
        unclaimed += 1
        // q1580 n1: counted before the post, so the main queue never sees the request before the count moved.
        if skipping { passedThrough &+= 1 }
        lock.unlock()
        post { [self] in MainActor.assumeIsolated { self.run(request, event) } }
        if skipping { return .skipped }
        if request.done.wait(timeout: waitEnd(limit: waitLimit, entered: entered)) == .success {
            return answer(request)
        }
        lock.lock()
        if case .pending = request.state {
            request.state = .abandoned
            behind = true
            passedThrough &+= 1
            lock.unlock()
            return .timedOut
        }
        lock.unlock()
        // Claimed while the wait ran out: the router is judging it now; its answer decides if it comes in time.
        // QA q1587 n1: what is left of the total, at most `claimedWaitLimit`; past the total it goes through at once.
        if request.done.wait(timeout: waitEnd(limit: claimedWaitLimit, entered: entered)) == .success {
            return answer(request)
        }
        lock.lock()
        defer { lock.unlock() }
        // Answered between the timeout and the lock: that answer stands.
        if case let .answered(swallow) = request.state { return .answered(swallow) }
        // QA q1580 n2: the key goes through. The router may still fire on it after this, which is safe: the count
        // moves here, after the claim recorded it (`claimedAt`), so the injection job that fire schedules finds the
        // count moved and drops the batch (reported, nothing typed back, the key itself reached the field).
        request.state = .gaveUp
        passedThrough &+= 1
        return .judgeTimedOut
    }

    private func answer(_ request: Request) -> Decision {
        lock.lock()
        defer { lock.unlock() }
        if case let .answered(swallow) = request.state { return .answered(swallow) }
        return .answered(false)
    }

    @MainActor
    private func run(_ request: Request, _ event: SnippetKeyEvent) {
        lock.lock()
        unclaimed -= 1
        if unclaimed == 0 { behind = false }
        var wentThrough = false
        if case .abandoned = request.state {
            wentThrough = true
        } else {
            request.state = .claimed
            claimedAt = passedThrough
        }
        lock.unlock()
        let swallow = deliver(event, wentThrough)
        guard !wentThrough else { return }
        lock.lock()
        claimedAt = nil
        // On a request the hook gave up on (`gaveUp`) nobody reads this any more: its decision is already made.
        request.state = .answered(swallow)
        lock.unlock()
        request.done.signal()
    }
}

/// QA q1576 n2: runs a hook's install and its message loop on a thread of their own. `start` returns once `install`
/// answered there (or `timeout` passed); when it installed, the thread then runs `loop` (Windows: GetMessageW until
/// WM_QUIT) and `remove` after it. A thread that did not answer in time is abandoned: if it installs later it skips the
/// loop and removes at once, so no hook is left running that nobody can stop.
public final class HookThread: @unchecked Sendable {
    public struct Started: Equatable, Sendable {
        public var installed: Bool
        /// GetLastError when the install was refused, else 0.
        public var error: UInt32
        /// The hook thread's id (GetCurrentThreadId), for PostThreadMessageW(WM_QUIT).
        public var threadId: UInt32

        public init(installed: Bool, error: UInt32, threadId: UInt32) {
            self.installed = installed
            self.error = error
            self.threadId = threadId
        }
    }

    private let lock = NSLock()
    private var result: Started?
    private var abandoned = false
    private let answered = DispatchSemaphore(value: 0)
    private let exited = DispatchSemaphore(value: 0)

    private init() {}

    /// Nil `started` when the thread did not answer within `timeout`.
    /// `name` names the thread (#2590: the FocusWatchThread runs on this too).
    public static func start(timeout: TimeInterval,
                             name: String = "Prosper keyboard hook",
                             install: @escaping @Sendable () -> Started,
                             loop: @escaping @Sendable () -> Void,
                             remove: @escaping @Sendable () -> Void) -> (thread: HookThread, started: Started?) {
        let hookThread = HookThread()
        let thread = Thread { hookThread.body(install: install, loop: loop, remove: remove) }
        thread.name = name
        thread.start()
        _ = hookThread.answered.wait(timeout: .now() + timeout)
        hookThread.lock.lock()
        defer { hookThread.lock.unlock() }
        guard let result = hookThread.result else {
            hookThread.abandoned = true
            return (hookThread, nil)
        }
        return (hookThread, result)
    }

    private func body(install: () -> Started, loop: () -> Void, remove: () -> Void) {
        let started = install()
        lock.lock()
        let late = abandoned
        result = started
        lock.unlock()
        answered.signal()
        if started.installed {
            if !late { loop() }
            remove()
        }
        exited.signal()
    }

    /// Waits up to `timeout` for the thread to end; false when it did not.
    public func waitForExit(timeout: TimeInterval) -> Bool {
        exited.wait(timeout: .now() + timeout) == .success
    }
}

#if os(Windows)
extension Win32 {
    /// WH_KEYBOARD_LL (WinUser.h).
    static let whKeyboardLL: Int32 = 13
    /// HC_ACTION.
    static let hcAction: Int32 = 0
    static let wmKeyDown: UInt = 0x0100
    static let wmSysKeyDown: UInt = 0x0104
    /// ToUnicodeEx flag bit 2: do not change the keyboard state (Windows 10 1607+), so a dead key is not consumed.
    static let toUnicodeNoStateChange: UINT = 0x4
    /// VK_PACKET: a KEYEVENTF_UNICODE event; its scan code is the UTF-16 unit.
    static let vkPacket: DWORD = 0xE7
}

/// The low-level keyboard hook. Installed once, on a thread of its own (QA q1576 n2; a WH_KEYBOARD_LL callback runs on
/// the thread that installed it, while that thread waits in GetMessageW), never on the shell's loop thread, whose main
/// queue it reaches only through `HookHandoff`.
public enum KeyboardHook {
    /// Written on the loop thread before the hook thread starts (Thread.start orders it) and only read after, by the
    /// callback on the hook thread; cleared by `uninstall` only after that thread has ended or was abandoned.
    nonisolated(unsafe) fileprivate static var handoff: HookHandoff?
    /// Written and read only on the hook thread (its install and remove).
    nonisolated(unsafe) private static var hook: HHOOK?
    /// The running hook thread; main-queue state.
    @MainActor private static var running: (thread: HookThread, threadId: UInt32)?

    /// How long `install` waits for the hook thread's SetWindowsHookExW, and `uninstall` for the thread to end.
    static let installWait: TimeInterval = 5
    static let exitWait: TimeInterval = 1
    /// `error` when the hook thread did not answer within `installWait` (WAIT_TIMEOUT).
    static let installTimedOut: UInt32 = 258

    /// Starts the hook thread, which calls SetWindowsHookExW(WH_KEYBOARD_LL) and then pumps its own messages; waits
    /// for its answer. False (GetLastError in `error`, or 258 when it did not answer in time) when Windows refused it.
    @MainActor
    public static func install(_ router: KeyboardHookRouter) -> (installed: Bool, error: UInt32) {
        guard running == nil else { return (true, 0) }
        handoff = HookHandoff(router: router, post: { work in DispatchQueue.main.async(execute: work) })
        let (thread, started) = HookThread.start(timeout: installWait, install: {
            var msg = MSG()
            // Creates this thread's message queue before its id is handed out, so a PostThreadMessageW(WM_QUIT) from
            // `uninstall` cannot arrive before there is a queue to take it.
            _ = PeekMessageW(&msg, nil, Win32.wmUser, Win32.wmUser, Win32.pmNoRemove)
            let threadId = UInt32(GetCurrentThreadId())
            guard let installed = SetWindowsHookExW(Win32.whKeyboardLL, keyboardHookProc, GetModuleHandleW(nil), 0)
            else { return HookThread.Started(installed: false, error: UInt32(GetLastError()), threadId: threadId) }
            KeyboardHook.hook = installed
            return HookThread.Started(installed: true, error: 0, threadId: threadId)
        }, loop: {
            var msg = MSG()
            // False on WM_QUIT. (-1, an invalid argument, cannot happen with a nil window and a valid MSG; WinSDK
            // imports the BOOL as Swift Bool, where it would read true.)
            while GetMessageW(&msg, nil, 0, 0) {
                _ = TranslateMessage(&msg)
                _ = DispatchMessageW(&msg)
            }
        }, remove: {
            if let hook = KeyboardHook.hook { _ = UnhookWindowsHookEx(hook) }
            KeyboardHook.hook = nil
        })
        guard let started else {
            // Abandoned: if it installs later it removes the hook at once (HookThread). The handoff stays for its
            // callback until then.
            return (false, installTimedOut)
        }
        guard started.installed else {
            handoff = nil
            return (false, started.error)
        }
        running = (thread, started.threadId)
        // #2590: UI Automation on a thread of its own (UIAutomationFocus.swift), never on the hook thread above, whose
        // install, loop and remove make no UIA or COM call. Not ready: every non-classic field reads secure.
        UIAutomationFocus.startWatching()
        return (true, 0)
    }

    /// Posts WM_QUIT to the hook thread, whose loop then ends and unhooks, and waits for it up to `exitWait`. A key the
    /// hook is holding meanwhile times out in `HookHandoff` (the main queue is here), so the thread is never stuck.
    @MainActor
    public static func uninstall() {
        guard let current = KeyboardHook.running else { return }
        KeyboardHook.running = nil
        _ = PostThreadMessageW(DWORD(current.threadId), Win32.wmQuit, 0, 0)
        if current.thread.waitForExit(timeout: exitWait) { handoff = nil }
        // #2590: then the FocusWatchThread: WM_QUIT, joined within UIAutomationFocus.stopWait.
        UIAutomationFocus.stopWatching()
    }

    /// The text `vk` types in the foreground thread's layout, from the live modifier state, without changing the
    /// keyboard state; "" for none or a dead key.
    static func typedText(virtualKey vk: DWORD, scanCode: DWORD) -> String {
        if vk == Win32.vkPacket {
            guard scanCode <= 0xFFFF else { return "" }
            return String(decoding: [UInt16(scanCode)], as: UTF16.self)
        }
        var state = [BYTE](repeating: 0, count: 256)
        // VK_SHIFT, VK_CONTROL, VK_MENU and their left and right forms.
        for key in [0x10, 0x11, 0x12, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5] where GetAsyncKeyState(Int32(key)) < 0 {
            state[key] = 0x80
        }
        if GetKeyState(0x14) & 1 != 0 { state[0x14] = 0x01 }  // VK_CAPITAL toggled
        let thread = GetWindowThreadProcessId(GetForegroundWindow(), nil)
        let layout = GetKeyboardLayout(thread)
        var buffer = [WCHAR](repeating: 0, count: 8)
        let count = ToUnicodeEx(UINT(vk), UINT(scanCode), &state, &buffer, Int32(buffer.count),
                                Win32.toUnicodeNoStateChange, layout)
        guard count > 0, Int(count) <= buffer.count else { return "" }
        return String(decoding: buffer.prefix(Int(count)), as: UTF16.self)
    }
}

/// The WH_KEYBOARD_LL callback, on the hook thread. Returns 1 to swallow the key, else the next hook's answer.
func keyboardHookProc(_ code: Int32, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    // QA q1587 n1: the total deadline counts from here, before the layout and modifier reads below.
    let entered = DispatchTime.now()
    if code == Win32.hcAction, let handoff = KeyboardHook.handoff,
       let info = UnsafePointer<KBDLLHOOKSTRUCT>(bitPattern: Int(lParam))?.pointee {
        let message = UInt(wParam)
        let isDown = message == Win32.wmKeyDown || message == Win32.wmSysKeyDown
        let tag = UInt(info.dwExtraInfo)
        var event = SnippetKeyEvent(virtualKey: info.vkCode, isKeyDown: isDown, extraInfo: tag)
        if isDown, tag != WindowsSnippetKeyboard.ownEventTag {
            event.typed = KeyboardHook.typedText(virtualKey: info.vkCode, scanCode: info.scanCode)
            event.control = GetAsyncKeyState(0x11) < 0  // VK_CONTROL
            event.alt = GetAsyncKeyState(0x12) < 0      // VK_MENU
            event.windows = GetAsyncKeyState(0x5B) < 0 || GetAsyncKeyState(0x5C) < 0  // VK_LWIN, VK_RWIN
        }
        if handoff.decide(event, entered: entered).swallows { return 1 }
    }
    return CallNextHookEx(nil, code, wParam, lParam)
}
#endif

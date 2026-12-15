// The UI Automation password check (#2590, W9b; docs/windows-app-design.md section 4 "Secure input, fail closed",
// QA q1556 W9). Before it, only a classic EDIT or RichEdit without ES_PASSWORD read as not secure, so snippets never
// expanded in browsers, Electron or Office. Now UI Automation runs on a thread of its own, the FocusWatchThread
// (`FocusWatchThread`, started next to the keyboard hook's thread by `KeyboardHook.install`):
//
//   1. On that thread `UIAutomationFocus.win32Body` runs CoInitializeEx(COINIT_APARTMENTTHREADED), creates
//      IUIAutomation2 (CUIAutomation8, with its timeouts) and calls SetWinEventHook(EVENT_OBJECT_FOCUS,
//      WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS). An out-of-context event is delivered to the thread that set
//      the hook, through ITS GetMessageW loop, so every focus event and every UIA call stays on the FocusWatchThread.
//   2. On each focus event `FocusWatch.focusEvent` (`FocusEvaluator.focusChanged`) bumps the focus generation first
//      (so a key judged meanwhile sees an unevaluated focus, which reads secure), then asks the `FocusedElementProbe`
//      (real: GetFocusedElement, then GetCurrentPropertyValue(UIA_IsPasswordPropertyId 30019)), and publishes the
//      verdict, (focus HWND, pid, generation) plus secure or notSecure, in the lock-guarded cell `FocusVerdictCache`.
//   3. The hook side only reads that cell: `Win32Focus.read` (SecureFocus.swift; per key on the main queue while the
//      low-level hook thread waits, and again at injection) calls `FocusWatch.verdict`, a lookup under the cell's lock,
//      which is never held across a UIA call. Only the same HWND, pid and generation gives the published verdict.
//
// Why a thread of its own (#2590 review r1): on the WH_KEYBOARD_LL hook thread a slow UIA call (up to the connection
// plus the transaction timeout, about 400 ms) blocked that thread's GetMessageW loop, so every keystroke waited behind
// it, and Windows silently removes a low-level hook that misses LowLevelHooksTimeout (#2592 n2). The keyboard hook's
// thread now never makes a UIA or COM call and never waits on the FocusWatchThread.
//
// Fail closed. Only a definite VARIANT_FALSE gives notSecure; VT_EMPTY (or any other type, such as UIA's "not
// supported" value), a UIA error, a timeout, a focus change not yet evaluated, a FocusWatchThread that is not running,
// an elevated or unopened foreground process (SecureFocus's process facts, reused), and a secure desktop
// (OpenInputDesktop fails or its name is not "Default") all read secure. The classic ES_PASSWORD check stays the fast
// path, and UIA never turns a positive ES_PASSWORD into notSecure (`SecureFocus.control(classic:automation:)`).
//
// Bounded: the COM object is IUIAutomation2, whose ConnectionTimeout and TransactionTimeout are set to
// `uiaTimeoutMilliseconds` before the first use; a provider that does not answer in time fails the call with
// UIA_E_TIMEOUT, which reads secure. If either timeout cannot be set the object is released and the thread does not
// start (every reading then stays as before #2590: secure unless a classic edit).
//
// The COM surface is spelled out here (vtable slots, GUIDs, VARIANT offsets), not taken from WinSDK's headers, so it
// does not depend on whether the WinSDK module exposes UIAutomationClient.h. VariantClear is resolved from
// oleaut32.dll at run time (System32 only), since Package.swift does not link OleAut32.
//
// Accepted limit (QA q1556 W9): terminals (conhost, Windows Terminal, sudo, ssh, runas prompts) never report
// IsPassword, so a password typed there can read notSecure to UIA. They are kept out by the foreground exe list
// (`SecureFocus.defaultIgnoredExes`) and the console window classes (`SecureFocus.terminalWindowClasses`), not UIA.
//
// The policy (`PasswordProbeAnswer`, `FocusVerdict`, `FocusVerdictCache`, `FocusEvaluator`, `FocusWatch`) and the
// thread (`FocusWatchThread`, on `HookThread`) are pure and run on the Mac in the tests with a fake probe and a fake
// loop; only the code under #if os(Windows) calls COM or user32.
import Foundation

#if os(Windows)
import WinSDK
#endif

/// One answer of UIA_IsPasswordPropertyId for the focused element.
public enum PasswordProbeAnswer: Equatable, Sendable {
    /// A VT_BOOL: VARIANT_FALSE (0) gives false, any other value true.
    case isPassword(Bool)
    /// VT_EMPTY, or any type that is not VT_BOOL (UIA's "not supported" value is a VT_UNKNOWN).
    case empty
    /// A failed HRESULT, or no focused element.
    case failed(Int32)
    /// UIA_E_TIMEOUT: the provider did not answer within the transaction or connection timeout.
    case timedOut

    public static let vtEmpty: UInt16 = 0
    public static let vtBool: UInt16 = 11
    /// UIA_E_TIMEOUT (UIAutomationCoreApi.h).
    public static let uiaTimeout = Int32(bitPattern: 0x8013_1505)
    /// E_FAIL.
    public static let eFail = Int32(bitPattern: 0x8000_4005)

    /// GetCurrentPropertyValue's HRESULT and the VARIANT's vt and boolVal.
    public static func decode(hresult: Int32, variantType: UInt16, boolValue: Int16) -> PasswordProbeAnswer {
        if hresult == uiaTimeout { return .timedOut }
        guard hresult >= 0 else { return .failed(hresult) }
        guard variantType == vtBool else { return .empty }
        return .isPassword(boolValue != 0)
    }

    /// What the answer says about the control: only a definite "not a password field" is notSecure.
    public var control: FocusSecurity {
        switch self {
        case .isPassword(false): return .notSecure
        case .isPassword(true): return .secure
        case .empty: return .unknown
        case .failed: return .unknown
        case .timedOut: return .unknown
        }
    }
}

/// The seam in front of UI Automation: the focused element's IsPassword. Called only on the FocusWatchThread.
public protocol FocusedElementProbe: AnyObject {
    func focusedElementIsPassword() -> PasswordProbeAnswer
}

public enum FocusVerdict {
    /// What is known about the foreground when a focus event is evaluated.
    public struct Context: Equatable, Sendable {
        /// The foreground process opened (PROCESS_QUERY_LIMITED_INFORMATION).
        public var processOpened: Bool
        /// Its token's elevation, nil when the token did not answer.
        public var elevated: Bool?
        /// OpenInputDesktop succeeded and the input desktop is "Default" (not the secure desktop).
        public var onDefaultDesktop: Bool

        public init(processOpened: Bool, elevated: Bool?, onDefaultDesktop: Bool) {
            self.processOpened = processOpened
            self.elevated = elevated
            self.onDefaultDesktop = onDefaultDesktop
        }
    }

    /// The verdict for one focus event: the secure desktop is secure; otherwise SecureFocus's process rule (unopened
    /// or elevated is secure, an unanswered token unknown) over the UIA answer.
    public static func verdict(answer: PasswordProbeAnswer, context: Context) -> FocusSecurity {
        guard context.onDefaultDesktop else { return .secure }
        return SecureFocus.security(processOpened: context.processOpened, elevated: context.elevated,
                                    control: answer.control)
    }
}

/// The cell: the focus generation and the verdict of its evaluation. Written on the FocusWatchThread (focus events),
/// read on the main queue (`Win32Focus.read`, per key and at injection), so everything is under `lock`, which is held
/// only for these few assignments, never across a UIA call.
public final class FocusVerdictCache: @unchecked Sendable {
    private struct Entry {
        var window: UInt
        var pid: UInt32
        var generation: UInt64
        var verdict: FocusSecurity
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var entry: Entry?
    /// QA q1586 n3: the (event window, pid) the current generation was evaluated for, whatever its verdict (an unknown
    /// one included), so a reading that never matches it can be told apart from one not evaluated yet.
    private var evaluatedKey: (window: UInt, pid: UInt32)?

    public init() {}

    /// A focus event arrived: a new generation with no verdict yet (reads unknown until `record`). Returns it.
    public func focusMoved() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        entry = nil
        evaluatedKey = nil
        return generation
    }

    /// The evaluation of `generation`. Dropped when a later focus event superseded it, and when it is unknown (only a
    /// definite answer is kept; notSecure only comes from a definite VARIANT_FALSE). The key is kept either way
    /// (QA q1586 n3, `unmatchedKey`).
    public func record(generation: UInt64, window: UInt, pid: UInt32, verdict: FocusSecurity) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation else { return }
        evaluatedKey = (window, pid)
        guard verdict != .unknown else { return }
        entry = Entry(window: window, pid: pid, generation: generation, verdict: verdict)
    }

    /// QA q1586 n3: the key the current generation was evaluated for when it is not (`window`, `pid`), nil when it
    /// matches or no evaluation of this generation was recorded. A diagnostic read only: it decides nothing.
    public func unmatchedKey(window: UInt, pid: UInt32) -> (window: UInt, pid: UInt32)? {
        lock.lock()
        defer { lock.unlock() }
        guard let key = evaluatedKey, key.window != window || key.pid != pid else { return nil }
        return key
    }

    /// The current generation, and the verdict when it was evaluated for this same non-zero focus window and pid;
    /// anything else (unevaluated, another window, another process, no window) is unknown.
    public func lookup(window: UInt, pid: UInt32) -> (generation: UInt64, security: FocusSecurity) {
        lock.lock()
        defer { lock.unlock() }
        guard window != 0, let entry, entry.generation == generation, entry.window == window, entry.pid == pid
        else { return (generation, .unknown) }
        return (generation, entry.verdict)
    }
}

/// Turns one focus event into a cell entry. Runs on the FocusWatchThread; the probe and the context are seams.
public final class FocusEvaluator {
    public let cache: FocusVerdictCache
    private let probe: any FocusedElementProbe
    private let context: () -> FocusVerdict.Context
    private let focusWindowNow: (() -> UInt)?

    /// `focusWindowNow` (QA q1586 n1) re-reads the focus window after the probe (Windows: GetGUIThreadInfo's
    /// hwndFocus, `Win32Focus.currentFocusWindow`, 0 for none); nil skips the re-check.
    public init(cache: FocusVerdictCache, probe: any FocusedElementProbe,
                context: @escaping () -> FocusVerdict.Context, focusWindowNow: (() -> UInt)? = nil) {
        self.cache = cache
        self.probe = probe
        self.context = context
        self.focusWindowNow = focusWindowNow
    }

    /// EVENT_OBJECT_FOCUS on `window` (the event's HWND) of process `pid`. The generation moves before UIA is asked,
    /// so a key judged on the main queue while the probe runs reads secure. On the secure desktop UIA is not asked.
    ///
    /// QA q1586 n1: the probe reads GetFocusedElement, the focus NOW, not the event's element, so a stale event could
    /// be judged on a later element. The focus window is read again after the probe; when it is not the event's
    /// window the verdict is unknown (reads secure), whatever the probe answered.
    public func focusChanged(window: UInt, pid: UInt32) {
        let generation = cache.focusMoved()
        let now = context()
        let answer: PasswordProbeAnswer = now.onDefaultDesktop ? probe.focusedElementIsPassword() : .empty
        var verdict = FocusVerdict.verdict(answer: answer, context: now)
        if let focusWindowNow, focusWindowNow() != window { verdict = .unknown }
        cache.record(generation: generation, window: window, pid: pid, verdict: verdict)
    }
}

/// QA q1586 n3: the verdict is keyed by the focus EVENT's (hwnd, pid), the reading by GetGUIThreadInfo's hwndFocus and
/// the FOREGROUND window's pid. Where the two never agree (a UWP app under ApplicationFrameHost, a child window of
/// another process) nothing expands, which fails closed as intended, but silently. This logs one line per new
/// foreground window when the reading's key does not match the evaluated one; never per key, never typed text (the
/// line holds window numbers, pids and the exe name). It decides nothing. Lock-guarded (read on the main queue).
///
/// #2603 (QA q1594 n3): at a foreground switch the first key can beat the focus event, so its reading is a false
/// mismatch. A line is logged only after `missesBeforeReport` non-matching readings of the same foreground in a row;
/// a matching reading, or a reading of another foreground, starts the count again.
public final class FocusKeyDiagnostic: @unchecked Sendable {
    /// Non-matching readings of one foreground in a row before its line.
    public static let missesBeforeReport = 2

    private let lock = NSLock()
    private var lastForeground: UInt?
    /// The foreground of the last reading and its non-matching readings in a row.
    private var countedForeground: UInt?
    private var misses = 0
    private var sink: @Sendable (String) -> Void = { _ in }

    public init() {}

    /// Where the line goes (`WindowsSnippets.router` wires the keyboard's report).
    public var report: @Sendable (String) -> Void {
        get {
            lock.lock()
            defer { lock.unlock() }
            return sink
        }
        set {
            lock.lock()
            sink = newValue
            lock.unlock()
        }
    }

    /// One reading: when the evaluated key (`unmatched`, from `FocusVerdictCache.unmatchedKey`) is not the reading's
    /// for the `missesBeforeReport`th reading of `foreground` in a row (#2603), and `foreground` is not the window
    /// last logged, reports one line. Returns whether it reported.
    @discardableResult
    public func note(foreground: UInt, unmatched: (window: UInt, pid: UInt32)?, focusWindow: UInt, pid: UInt32,
                     exe: String?) -> Bool {
        lock.lock()
        if countedForeground != foreground {
            countedForeground = foreground
            misses = 0
        }
        guard let unmatched else {
            misses = 0
            lock.unlock()
            return false
        }
        guard lastForeground != foreground else {
            lock.unlock()
            return false
        }
        misses += 1
        guard misses >= Self.missesBeforeReport else {
            lock.unlock()
            return false
        }
        lastForeground = foreground
        let sink = self.sink
        lock.unlock()
        sink("snippet: focus verdict never matches this window (event window 0x\(String(unmatched.window, radix: 16)) "
             + "pid \(unmatched.pid), reading window 0x\(String(focusWindow, radix: 16)) pid \(pid) "
             + "exe \(exe ?? "unknown")); snippets stay off here")
        return true
    }
}

/// The two sides of the UIA check around one cell. The FocusWatchThread attaches its evaluator when it is ready, feeds
/// it every focus event (`focusEvent`) and detaches it when it stops; the hook side reads `verdict`, which is the cell
/// alone, so a pending or slow UIA call never reaches a keystroke.
public final class FocusWatch: @unchecked Sendable {
    public let cell: FocusVerdictCache
    private let lock = NSLock()
    /// Set and used only on the FocusWatchThread; the lock orders it against a detach from that same thread's stop.
    private var evaluator: FocusEvaluator?

    public init(cell: FocusVerdictCache = FocusVerdictCache()) {
        self.cell = cell
    }

    /// On the FocusWatchThread once it is ready: focus events are evaluated with `probe` from now on.
    /// `focusWindowNow`: QA q1586 n1, see `FocusEvaluator.init`.
    public func attach(probe: any FocusedElementProbe, context: @escaping () -> FocusVerdict.Context,
                       focusWindowNow: (() -> UInt)? = nil) {
        let evaluator = FocusEvaluator(cache: cell, probe: probe, context: context, focusWindowNow: focusWindowNow)
        lock.lock()
        self.evaluator = evaluator
        lock.unlock()
    }

    /// On the FocusWatchThread as it stops: no more evaluations, and the generation moves, so nothing evaluated before
    /// reads notSecure after.
    public func detach() {
        lock.lock()
        evaluator = nil
        lock.unlock()
        _ = cell.focusMoved()
    }

    /// One focus event, on the FocusWatchThread only (Windows: the EVENT_OBJECT_FOCUS callback, which that thread's
    /// GetMessageW loop delivers). Asks UI Automation, bounded by its timeouts. With no evaluator attached the
    /// generation still moves, so the focus reads unknown (secure).
    public func focusEvent(window: UInt, pid: UInt32) {
        lock.lock()
        let evaluator = self.evaluator
        lock.unlock()
        guard let evaluator else {
            _ = cell.focusMoved()
            return
        }
        evaluator.focusChanged(window: window, pid: pid)
    }

    /// The hook side's read (the router per key, on the main queue while the low-level hook thread waits; the
    /// injection re-check): the cell only. It never asks UI Automation and never waits for the FocusWatchThread, so a
    /// focus event still being evaluated reads unknown (secure) at once.
    public func verdict(window: UInt, pid: UInt32) -> (generation: UInt64, security: FocusSecurity) {
        cell.lookup(window: window, pid: pid)
    }
}

/// UI Automation's own thread (#2590 r2): `body.start`, then `body.loop` (its message loop, where the focus events are
/// evaluated) and `body.stop`, all on one thread of its own, never the keyboard hook's and never the caller's. Built on
/// `HookThread`: a thread that does not answer within the start timeout is abandoned and, if it gets ready later,
/// skips its loop and stops at once.
public final class FocusWatchThread: @unchecked Sendable {
    public struct Body: Sendable {
        /// On the new thread: everything it needs before it can evaluate (Windows: its message queue, COM, the UIA
        /// object, the WinEvent hook). `installed` true means ready; when not ready it has undone what it started.
        public var start: @Sendable () -> HookThread.Started
        /// Its message loop, until `quit` ends it. Focus events are evaluated in it.
        public var loop: @Sendable () -> Void
        /// After the loop, on the same thread (Windows: UnhookWinEvent, release, CoUninitialize).
        public var stop: @Sendable () -> Void
        /// From the stopping thread: ends `loop` on the thread with this id (Windows: PostThreadMessageW(WM_QUIT)).
        public var quit: @Sendable (_ threadId: UInt32) -> Void

        public init(start: @escaping @Sendable () -> HookThread.Started, loop: @escaping @Sendable () -> Void,
                    stop: @escaping @Sendable () -> Void, quit: @escaping @Sendable (_ threadId: UInt32) -> Void) {
            self.start = start
            self.loop = loop
            self.stop = stop
            self.quit = quit
        }
    }

    public static let threadName = "Prosper focus watch"

    private let thread: HookThread
    /// Nil when the thread did not answer within the start timeout.
    public let started: HookThread.Started?
    private let quit: @Sendable (UInt32) -> Void
    private let lock = NSLock()
    private var quitSent = false
    private var ended = false

    private init(thread: HookThread, started: HookThread.Started?, quit: @escaping @Sendable (UInt32) -> Void) {
        self.thread = thread
        self.started = started
        self.quit = quit
    }

    /// Ready: the thread answered in time and its start succeeded.
    public var isReady: Bool { started?.installed == true }

    /// Starts the thread and waits up to `timeout` for `body.start` to answer.
    public static func start(_ body: Body, timeout: TimeInterval) -> FocusWatchThread {
        let (thread, started) = HookThread.start(timeout: timeout, name: threadName, install: body.start,
                                                 loop: body.loop, remove: body.stop)
        return FocusWatchThread(thread: thread, started: started, quit: body.quit)
    }

    /// Ends the loop (once) when the thread is ready, and waits up to `timeout` for the thread to end; true once it
    /// ended. Callable again after a false answer (a later call waits again).
    public func stop(timeout: TimeInterval) -> Bool {
        lock.lock()
        let send = !quitSent && isReady
        quitSent = true
        let done = ended
        lock.unlock()
        if done { return true }
        if send, let started { quit(started.threadId) }
        guard thread.waitForExit(timeout: timeout) else { return false }
        lock.lock()
        ended = true
        lock.unlock()
        return true
    }
}

/// Starts and stops one FocusWatchThread at a time, on the main queue. A thread that was stopped but did not end
/// within `stopWait` (an evaluation in flight) is kept as `lingering`, and no new one starts until it ended: two would
/// share one `FocusWatch` and its evaluator. Until then every non-classic field reads unknown (secure).
@MainActor
public final class FocusWatchRunner {
    private let startWait: TimeInterval
    private let stopWait: TimeInterval
    private let body: () -> FocusWatchThread.Body
    private var running: FocusWatchThread?
    private var lingering: FocusWatchThread?

    public init(startWait: TimeInterval, stopWait: TimeInterval, body: @escaping () -> FocusWatchThread.Body) {
        self.startWait = startWait
        self.stopWait = stopWait
        self.body = body
    }

    /// Starts the thread and waits up to `startWait` for it to be ready; true when ready. A running one is kept.
    @discardableResult
    public func start() -> Bool {
        if let running { return running.isReady }
        if let lingering {
            guard lingering.stop(timeout: 0) else { return false }
            self.lingering = nil
        }
        let thread = FocusWatchThread.start(body(), timeout: startWait)
        running = thread
        return thread.isReady
    }

    /// Ends the running thread's loop and waits up to `stopWait` for it; true when it ended (or none ran).
    @discardableResult
    public func stop() -> Bool {
        guard let current = running else { return true }
        running = nil
        guard current.stop(timeout: stopWait) else {
            lingering = current
            return false
        }
        return true
    }
}

/// The process-wide focus state: `watch` (its cell) is read by `Win32Focus.read`; on Windows the FocusWatchThread
/// feeds it.
public enum UIAutomationFocus {
    public static let watch = FocusWatch()
    /// QA q1586 n3: `Win32Focus.read` notes every reading here.
    public static let keyDiagnostic = FocusKeyDiagnostic()

    /// The connection and transaction timeout given to IUIAutomation2, in milliseconds.
    public static let uiaTimeoutMilliseconds: UInt32 = 200
    /// How long the FocusWatchThread's start is waited for (the self-test's bound too).
    public static let startWait: TimeInterval = 2
    /// How long its end is waited for: past one evaluation in flight (both UIA timeouts) with room to spare.
    public static let stopWait: TimeInterval = 2

    #if !os(Windows)
    /// The self-test's COM part; nothing to check off Windows.
    public static func selfTest() -> String? { nil }
    #endif
}

#if os(Windows)
/// The real probe: IUIAutomation2 from CUIAutomation8 (UIAutomationCore.dll), created once, on the FocusWatchThread
/// (an STA). Its vtable is called by slot; see the file header.
final class Win32UIAutomationProbe: FocusedElementProbe {
    typealias Release = @convention(c) (UnsafeMutableRawPointer) -> UInt32
    typealias GetFocusedElement = @convention(c) (UnsafeMutableRawPointer,
                                                  UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Int32
    typealias GetCurrentPropertyValue = @convention(c) (UnsafeMutableRawPointer, Int32,
                                                        UnsafeMutableRawPointer) -> Int32
    typealias PutTimeout = @convention(c) (UnsafeMutableRawPointer, UInt32) -> Int32
    typealias VariantClear = @convention(c) (UnsafeMutableRawPointer) -> Int32

    /// IUnknown::Release.
    static let slotRelease = 2
    /// IUIAutomation::GetFocusedElement (UIAutomationClient.h: the 6th IUIAutomation method after IUnknown's 3).
    static let slotGetFocusedElement = 8
    /// IUIAutomation2::put_ConnectionTimeout and put_TransactionTimeout (IUIAutomation's 55 methods end at slot 57,
    /// then get/put_AutoSetFocus 58-59, get/put_ConnectionTimeout 60-61, get/put_TransactionTimeout 62-63).
    static let slotPutConnectionTimeout = 61
    static let slotPutTransactionTimeout = 63
    /// IUIAutomationElement::GetCurrentPropertyValue (SetFocus 3, GetRuntimeId 4, FindFirst 5, FindAll 6,
    /// FindFirstBuildCache 7, FindAllBuildCache 8, BuildUpdatedCache 9, GetCurrentPropertyValue 10).
    static let slotGetCurrentPropertyValue = 10
    /// A VARIANT is 16 bytes on 32-bit and 24 on 64-bit Windows; vt is its first USHORT, boolVal the SHORT at 8.
    static let variantBytes = 32

    private enum State {
        case notCreated
        case created(UnsafeMutableRawPointer)
        case failed(Int32)
    }

    private var state: State = .notCreated
    private var variantClear: VariantClear?

    func focusedElementIsPassword() -> PasswordProbeAnswer {
        let automation: UnsafeMutableRawPointer
        switch createOnce() {
        case let .success(object): automation = object
        case let .failure(error): return .failed(error.hresult)
        }
        guard let variantClear else { return .failed(PasswordProbeAnswer.eFail) }

        var element: UnsafeMutableRawPointer?
        let getFocused = unsafeBitCast(Self.slot(automation, Self.slotGetFocusedElement), to: GetFocusedElement.self)
        let focusedResult = getFocused(automation, &element)
        guard focusedResult >= 0, let element else {
            if let element { Self.release(element) }
            return PasswordProbeAnswer.decode(hresult: focusedResult < 0 ? focusedResult : PasswordProbeAnswer.eFail,
                                              variantType: PasswordProbeAnswer.vtEmpty, boolValue: 0)
        }
        defer { Self.release(element) }

        let variant = UnsafeMutableRawPointer.allocate(byteCount: Self.variantBytes, alignment: 16)
        variant.initializeMemory(as: UInt8.self, repeating: 0, count: Self.variantBytes)
        defer { variant.deallocate() }
        let getValue = unsafeBitCast(Self.slot(element, Self.slotGetCurrentPropertyValue),
                                     to: GetCurrentPropertyValue.self)
        let valueResult = getValue(element, Win32.uiaIsPasswordPropertyId, variant)
        let variantType = variant.load(as: UInt16.self)
        let boolValue = variant.load(fromByteOffset: 8, as: Int16.self)
        // QA q1586 n2: cleared whatever the HRESULT: a no-op on the zeroed VT_EMPTY, and it frees what a provider that
        // breaks the [out] rule (fills the VARIANT and then fails) left in it.
        _ = variantClear(variant)
        return PasswordProbeAnswer.decode(hresult: valueResult, variantType: variantType, boolValue: boolValue)
    }

    /// Creates the object now (CUIAutomation8 with both timeouts, and VariantClear); nil when ready, else the
    /// failing HRESULT. The FocusWatchThread's start calls it, so "ready" means UIA is up.
    func prepare() -> Int32? {
        switch createOnce() {
        case .success: return variantClear == nil ? PasswordProbeAnswer.eFail : nil
        case let .failure(error): return error.hresult
        }
    }

    /// Releases the COM object; the probe then answers E_FAIL. Called on the FocusWatchThread before CoUninitialize.
    func close() {
        if case let .created(object) = state { Self.release(object) }
        state = .failed(PasswordProbeAnswer.eFail)
    }

    struct CreateError: Error {
        var hresult: Int32
    }

    /// CoCreateInstance(CLSID_CUIAutomation8, IID_IUIAutomation2) once, then both timeouts; any failure is kept.
    private func createOnce() -> Result<UnsafeMutableRawPointer, CreateError> {
        switch state {
        case let .created(object): return .success(object)
        case let .failed(hresult): return .failure(CreateError(hresult: hresult))
        case .notCreated: break
        }
        let result = Self.create()
        switch result {
        case let .success(object):
            state = .created(object)
            variantClear = Self.loadVariantClear()
        case let .failure(error):
            state = .failed(error.hresult)
        }
        return result
    }

    /// A bounded IUIAutomation2, or the failing HRESULT. The caller has initialized COM on this thread.
    static func create() -> Result<UnsafeMutableRawPointer, CreateError> {
        var clsid = Win32.clsidCUIAutomation8
        var iid = Win32.iidIUIAutomation2
        var object: LPVOID?
        let created = CoCreateInstance(&clsid, nil, Win32.clsctxInprocServer, &iid, &object)
        guard created >= 0, let object else {
            return .failure(CreateError(hresult: created < 0 ? created : PasswordProbeAnswer.eFail))
        }
        for slotIndex in [slotPutConnectionTimeout, slotPutTransactionTimeout] {
            let put = unsafeBitCast(slot(object, slotIndex), to: PutTimeout.self)
            let set = put(object, UIAutomationFocus.uiaTimeoutMilliseconds)
            guard set >= 0 else {
                release(object)
                return .failure(CreateError(hresult: set))
            }
        }
        return .success(object)
    }

    /// VariantClear from System32's oleaut32.dll, nil when it does not load.
    static func loadVariantClear() -> VariantClear? {
        let module = "oleaut32.dll".withCString(encodedAs: UTF16.self) {
            LoadLibraryExW($0, nil, Win32.loadLibrarySearchSystem32)
        }
        guard let module, let proc = GetProcAddress(module, "VariantClear") else { return nil }
        return unsafeBitCast(proc, to: VariantClear.self)
    }

    static func slot(_ object: UnsafeMutableRawPointer, _ index: Int) -> UnsafeRawPointer {
        let vtable = object.load(as: UnsafePointer<UnsafeRawPointer>.self)
        return vtable[index]
    }

    static func release(_ object: UnsafeMutableRawPointer) {
        let release = unsafeBitCast(slot(object, slotRelease), to: Release.self)
        _ = release(object)
    }
}

/// What one FocusWatchThread holds between its start and its stop. Touched only on that thread (`HookThread` runs
/// start, loop and stop there in that order), hence unchecked.
final class Win32FocusWatchState: @unchecked Sendable {
    private var probe: Win32UIAutomationProbe?
    private var winEventHook: HWINEVENTHOOK?
    private var comInitialized = false

    /// The message queue, COM (STA), IUIAutomation2 with its timeouts, the EVENT_OBJECT_FOCUS hook, then the evaluator
    /// on `watch`. Any failure undoes what was started and answers not ready, with the HRESULT or GetLastError.
    func start(_ watch: FocusWatch) -> HookThread.Started {
        var msg = MSG()
        // The thread's message queue exists before its id is handed out, so WM_QUIT from `stop` is never lost.
        _ = PeekMessageW(&msg, nil, Win32.wmUser, Win32.wmUser, Win32.pmNoRemove)
        let threadId = UInt32(GetCurrentThreadId())
        let initialized = CoInitializeEx(nil, Win32.coinitApartmentThreaded)
        guard initialized >= 0 else {
            return HookThread.Started(installed: false, error: UInt32(bitPattern: initialized), threadId: threadId)
        }
        comInitialized = true
        let probe = Win32UIAutomationProbe()
        if let failed = probe.prepare() {
            probe.close()
            undo()
            return HookThread.Started(installed: false, error: UInt32(bitPattern: failed), threadId: threadId)
        }
        guard let hook = SetWinEventHook(Win32.eventObjectFocus, Win32.eventObjectFocus, nil, focusEventProc, 0, 0,
                                         Win32.wineventOutOfContext | Win32.wineventSkipOwnProcess)
        else {
            let lastError = UInt32(GetLastError())
            probe.close()
            undo()
            let error = lastError == 0 ? UInt32(bitPattern: PasswordProbeAnswer.eFail) : lastError
            return HookThread.Started(installed: false, error: error, threadId: threadId)
        }
        self.probe = probe
        winEventHook = hook
        // QA q1586 n1: hwndFocus again after each probe, on this thread (GetGUIThreadInfo, as `loop` reads it).
        watch.attach(probe: probe, context: { UIAutomationFocus.foregroundContext() },
                     focusWindowNow: { Win32Focus.currentFocusWindow().map { UInt(bitPattern: $0) } ?? 0 })
        return HookThread.Started(installed: true, error: 0, threadId: threadId)
    }

    /// The focus that is already there, then GetMessageW until WM_QUIT; the focus events arrive in DispatchMessageW.
    func loop() {
        UIAutomationFocus.focusEvent(Win32Focus.currentFocusWindow())
        var msg = MSG()
        // False on WM_QUIT (WinSDK imports the BOOL as Swift Bool).
        while GetMessageW(&msg, nil, 0, 0) {
            _ = TranslateMessage(&msg)
            _ = DispatchMessageW(&msg)
        }
    }

    /// Unhook, detach (the generation moves), release the COM object, uninitialize COM.
    func stop(_ watch: FocusWatch) {
        if let hook = winEventHook { _ = UnhookWinEvent(hook) }
        winEventHook = nil
        watch.detach()
        probe?.close()
        probe = nil
        undo()
    }

    private func undo() {
        if comInitialized { CoUninitialize() }
        comInitialized = false
    }
}

extension UIAutomationFocus {
    /// The one FocusWatchThread of the app, on the real body.
    @MainActor static let runner = FocusWatchRunner(startWait: startWait, stopWait: stopWait, body: { win32Body() })

    /// The FocusWatchThread's work on `watch`.
    static func win32Body(_ watch: FocusWatch = UIAutomationFocus.watch) -> FocusWatchThread.Body {
        let state = Win32FocusWatchState()
        return FocusWatchThread.Body(start: { state.start(watch) }, loop: { state.loop() },
                                     stop: { state.stop(watch) },
                                     quit: { threadId in _ = PostThreadMessageW(DWORD(threadId), Win32.wmQuit, 0, 0) })
    }

    /// Starts the FocusWatchThread (`KeyboardHook.install`, after the keyboard hook's thread started). True when ready.
    @MainActor
    @discardableResult
    public static func startWatching() -> Bool { runner.start() }

    /// Stops it, WM_QUIT and a bounded join (`KeyboardHook.uninstall`). True when it ended.
    @MainActor
    @discardableResult
    public static func stopWatching() -> Bool { runner.stop() }

    /// EVENT_OBJECT_FOCUS on `hwnd` (nil reads as no window), on the FocusWatchThread.
    static func focusEvent(_ hwnd: HWND?) {
        var pid: DWORD = 0
        if let hwnd { _ = GetWindowThreadProcessId(hwnd, &pid) }
        watch.focusEvent(window: hwnd.map { UInt(bitPattern: $0) } ?? 0, pid: UInt32(pid))
    }

    /// The foreground's process facts (SecureFocus's per-window cache) and the input desktop.
    static func foregroundContext() -> FocusVerdict.Context {
        let desktop = inputDesktopIsDefault()
        guard let foreground = GetForegroundWindow() else {
            return FocusVerdict.Context(processOpened: false, elevated: nil, onDefaultDesktop: desktop)
        }
        var pid: DWORD = 0
        guard GetWindowThreadProcessId(foreground, &pid) != 0, pid != 0 else {
            return FocusVerdict.Context(processOpened: false, elevated: nil, onDefaultDesktop: desktop)
        }
        let facts = Win32Focus.foregroundFacts(foreground, pid: pid)
        return FocusVerdict.Context(processOpened: facts.opened, elevated: facts.elevated, onDefaultDesktop: desktop)
    }

    /// OpenInputDesktop answers and the input desktop is named "Default"; false on the secure desktop (UAC,
    /// Ctrl+Alt+Del, the lock screen), where OpenInputDesktop fails for a normal process or the name is "Winlogon".
    static func inputDesktopIsDefault() -> Bool {
        guard let desktop = OpenInputDesktop(0, false, Win32.desktopReadObjects) else { return false }
        defer { _ = CloseDesktop(desktop) }
        var name = [WCHAR](repeating: 0, count: 64)
        var needed: DWORD = 0
        guard GetUserObjectInformationW(UnsafeMutableRawPointer(desktop), Win32.uoiName, &name,
                                        DWORD(name.count * MemoryLayout<WCHAR>.stride), &needed)
        else { return false }
        let length = name.firstIndex(of: 0) ?? name.count
        return String(decoding: name.prefix(length), as: UTF16.self).lowercased() == "default"
    }

    /// The --selftest's COM part (QA q1575: UIAutomationCore loads from the install folder run with PATH=System32):
    /// 1. on the calling thread, COM, then the same create as the FocusWatchThread (CoCreateInstance(CUIAutomation8)
    ///    and both timeouts, which exercises the IUIAutomation2 slots), one focused-element read whose answer is not
    ///    judged (CI has no meaningful focus; it proves the GetFocusedElement and GetCurrentPropertyValue slots do not
    ///    fault), then release and CoUninitialize;
    /// 2. (#2590 r2) the FocusWatchThread itself: started, ready within `startWait` (CoInitializeEx, CUIAutomation8
    ///    created, SetWinEventHook non-nil), then stopped and joined within `stopWait`.
    /// Nil when it passed, else what failed.
    public static func selfTest() -> String? {
        if let problem = comSelfTest() { return problem }
        let thread = FocusWatchThread.start(win32Body(), timeout: startWait)
        guard thread.isReady else {
            _ = thread.stop(timeout: stopWait)
            guard let started = thread.started else {
                return "uia: the focus watch thread did not answer within \(Int(startWait)) s"
            }
            return "uia: the focus watch thread did not start, 0x\(String(started.error, radix: 16))"
        }
        guard thread.stop(timeout: stopWait) else {
            return "uia: the focus watch thread did not end within \(Int(stopWait)) s"
        }
        return nil
    }

    private static func comSelfTest() -> String? {
        let initialized = CoInitializeEx(nil, Win32.coinitApartmentThreaded)
        // RPC_E_CHANGED_MODE: COM is already up on this thread in another apartment; it still works, but is not ours.
        defer { if initialized >= 0 { CoUninitialize() } }
        if initialized < 0, initialized != Win32.rpcEChangedMode {
            return "uia: CoInitializeEx failed, 0x\(String(UInt32(bitPattern: initialized), radix: 16))"
        }
        switch Win32UIAutomationProbe.create() {
        case let .failure(error):
            return "uia: CUIAutomation8 did not start, 0x\(String(UInt32(bitPattern: error.hresult), radix: 16))"
        case let .success(object):
            Win32UIAutomationProbe.release(object)
        }
        let probe = Win32UIAutomationProbe()
        _ = probe.focusedElementIsPassword()
        probe.close()
        return nil
    }
}

/// The EVENT_OBJECT_FOCUS callback, on the FocusWatchThread (out of context: delivered by its GetMessageW loop).
func focusEventProc(_ hook: HWINEVENTHOOK?, _ event: DWORD, _ hwnd: HWND?, _ idObject: LONG, _ idChild: LONG,
                    _ eventThread: DWORD, _ eventTime: DWORD) {
    guard event == Win32.eventObjectFocus else { return }
    UIAutomationFocus.focusEvent(hwnd)
}
#endif

import Foundation

/// One entry of the window list, numbers only.
package struct StageListed: Equatable, Sendable {
    package let id: UInt32, pid: Int32, layer: Int, rect: StageRect
    package init(id: UInt32, pid: Int32, layer: Int, rect: StageRect) { (self.id, self.pid, self.layer, self.rect) = (id, pid, layer, rect) }

    /// A window a person sees as one. Menus, tips and the Dock lie on other layers; what is smaller is a helper of its program.
    var counts: Bool { layer == 0 && rect.width > 60 && rect.height > 40 }
}

/// Programs and windows as macOS has them. Every call comes on the server's queue and returns at once, also when the program
/// hangs. Tests use StageFakeRunner: the real one (StageRealRunner in the helper's program) starts and moves what the person sees.
package protocol StageRunning: AnyObject, Sendable {
    /// The right to move windows. Only a look: macOS shows no question.
    func mayMove() -> Bool
    /// The bundle at this path, or another copy of the same app, runs.
    func isRunning(bundle: String) -> Bool
    /// Every program that runs now.
    func pids() -> Set<Int32>
    /// Starts a new copy without activation. `done` comes once, on any thread; nil: macOS did not start it.
    func start(bundle: String, file: String?, _ done: @escaping @Sendable (Int32?) -> Void)
    /// The start time of the process; nil when there is none.
    func started(_ pid: Int32) -> UInt64?
    /// What is on the screen, of all programs, front to back.
    func windows() -> [StageListed]
    /// Asks the program to move the window; whether it did shows in the window list. `resized` only when it does not fit.
    func move(_ window: UInt32, of app: StageAppID, to rect: StageRect, resized: Bool)
    /// `changed` after notices about the windows of `app`, on any thread, until `unwatch`.
    func watch(_ app: StageAppID, _ changed: @escaping @Sendable () -> Void)
    func unwatch(_ app: StageAppID)
    /// The normal request to quit. There is no other way to end a program here, and none may be added.
    func quit(_ app: StageAppID)
    func front() -> Int32?
    func giveFront(to app: StageAppID)
}

#if DEBUG
/// The stand-in for tests and for `ProsperAppStage --fake-display`: no program starts and no window moves. A release build
/// does not have it.
package final class StageFakeRunner: StageRunning, @unchecked Sendable {
    package struct State: Sendable {
        package var mayMove = true
        package var running: Set<String> = []
        /// pid to start time.
        package var processes: [Int32: UInt64] = [90: 900]
        package var windows: [StageListed] = []
        package var front: Int32? = 90
        /// The pid the next start gives; nil: macOS starts nothing.
        package var next: Int32? = 100
        /// `start` answers by itself, and the program shows one window on the main display.
        package var answers = true
        package var showsWindow = true
        /// Windows that do not move when asked.
        package var fixed: Set<UInt32> = []
        /// A window that goes along when the first of the pair moves, as a sheet does.
        package var attached: [UInt32: UInt32] = [:]
        package var quits = true
        package init() {}
    }
    package static let first = StageRect(x: 100, y: 100, width: 800, height: 600)!

    private let lock = NSLock()
    private var state: State, calls: [String] = [], watching: [Int32: @Sendable () -> Void] = [:]
    private var waiting: [@Sendable (Int32?) -> Void] = []

    package init(_ state: State = State()) { self.state = state }

    /// Every call that asks something of a program, in order.
    package var log: [String] { lock.withLock { calls } }
    package func asked(_ word: String) -> [String] { log.filter { $0.hasPrefix(word) } }
    package var now: State { lock.withLock { state } }
    package var watched: Set<Int32> { lock.withLock { Set(watching.keys) } }

    /// Changes the world; with `tell` the notice for this program comes.
    package func change(tell pid: Int32? = nil, _ body: (inout State) -> Void) {
        let told = lock.withLock { body(&state); return pid.flatMap { watching[$0] } }
        told?()
    }
    /// The answer to a start that does not answer by itself.
    package func answerStart(_ pid: Int32?) {
        let done = lock.withLock { waiting.isEmpty ? nil : waiting.removeFirst() }
        done?(pid)
    }

    package func mayMove() -> Bool { lock.withLock { state.mayMove } }
    package func isRunning(bundle: String) -> Bool { lock.withLock { state.running.contains(bundle) } }
    package func pids() -> Set<Int32> { lock.withLock { Set(state.processes.keys) } }
    package func start(bundle: String, file: String?, _ done: @escaping @Sendable (Int32?) -> Void) {
        let answer: Int32?? = lock.withLock {
            calls.append("start \(bundle)" + (file.map { " with \($0)" } ?? ""))
            guard state.answers else { waiting.append(done); return nil }
            guard let pid = state.next else { return .some(nil) }
            state.next = pid + 1
            state.processes[pid] = UInt64(pid) * 10
            if state.showsWindow { state.windows.insert(StageListed(id: UInt32(pid) * 10, pid: pid, layer: 0, rect: Self.first), at: 0) }
            return .some(pid)
        }
        if let answer { done(answer) }
    }
    package func started(_ pid: Int32) -> UInt64? { lock.withLock { state.processes[pid] } }
    package func windows() -> [StageListed] { lock.withLock { state.windows } }
    package func move(_ window: UInt32, of app: StageAppID, to rect: StageRect, resized: Bool) {
        lock.withLock {
            calls.append("move \(window)" + (resized ? " resized" : ""))
            guard !state.fixed.contains(window), let i = state.windows.firstIndex(where: { $0.id == window && $0.pid == app.pid }) else { return }
            let old = state.windows[i]
            state.windows[i] = StageListed(id: old.id, pid: old.pid, layer: old.layer, rect: rect)
            guard let other = state.attached[window], let j = state.windows.firstIndex(where: { $0.id == other }) else { return }
            let o = state.windows[j]
            guard let r = StageRect(x: o.rect.x + rect.x - old.rect.x, y: o.rect.y + rect.y - old.rect.y, width: o.rect.width, height: o.rect.height) else { return }
            state.windows[j] = StageListed(id: o.id, pid: o.pid, layer: o.layer, rect: r)
        }
    }
    package func watch(_ app: StageAppID, _ changed: @escaping @Sendable () -> Void) { lock.withLock { watching[app.pid] = changed } }
    package func unwatch(_ app: StageAppID) { lock.withLock { watching[app.pid] = nil } }
    package func quit(_ app: StageAppID) {
        lock.withLock {
            calls.append("quit \(app.pid)")
            guard state.quits else { return }
            state.processes[app.pid] = nil
            state.windows.removeAll { $0.pid == app.pid }
        }
    }
    package func front() -> Int32? { lock.withLock { state.front } }
    package func giveFront(to app: StageAppID) { lock.withLock { calls.append("front \(app.pid)"); state.front = app.pid } }
}
#endif

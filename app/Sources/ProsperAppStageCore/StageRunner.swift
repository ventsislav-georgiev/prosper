import CoreGraphics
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
    /// While the program hangs only the newest for each window waits, and none is carried out after `unwatch` (StageMoves).
    func move(_ window: UInt32, of app: StageAppID, to rect: StageRect, resized: Bool)
    /// `changed` after notices about the windows of `app`, on any thread, until `unwatch`. Moves only in between.
    func watch(_ app: StageAppID, _ changed: @escaping @Sendable () -> Void)
    func unwatch(_ app: StageAppID)
    /// The normal request to quit. There is no other way to end a program here, and none may be added.
    func quit(_ app: StageAppID)
    func front() -> Int32?
    func giveFront(to app: StageAppID)

    // #3107. Real events go to one process only, never into the stream of the person's own mouse and keyboard.
    /// This macOS has the private calls for it.
    func canSend(_ need: StageInput.Need) -> Bool
    /// Secure input is on, for any program; macOS does not say reliably for which.
    func isSecure() -> Bool
    /// #3121: the process macOS names for it, not always one that holds it. nil: none, or it does not say.
    func secureHolder() -> Int32?
    /// The app a process works for; an app answers with itself. nil: macOS does not say.
    func responsible(for pid: Int32) -> Int32?
    /// #3114: what has the focus in the program. Only a look, and no text is read. It returns at once; `done` comes once, on any
    /// thread, and late when the program hangs. It keeps the elements it has numbered until `forgetFocus`.
    func focus(of app: StageAppID, _ done: @escaping @Sendable (StageSeen) -> Void)
    /// #3121: the request is over. No number is given a second time.
    func forgetFocus(of app: StageAppID)
    /// The process the window belongs to, asked from the system apart from the window list.
    func owner(of window: UInt32) -> Int32?
    /// Sends one event at once. false: nothing went out. `rect`: where the window is.
    func post(_ event: StageEvent, to app: StageAppID, window: UInt32, at rect: StageRect) -> Bool

    // #3109
    /// The right to take pictures of windows. Only a look: macOS shows no question.
    func mayCapture() -> Bool
    /// This window alone: no sheet or menu of it, no shadow, no pointer, at the scale of its display. It returns at once; `done`
    /// comes once, on any thread, or never. nil: macOS gave none.
    func capture(_ window: UInt32, of app: StageAppID, _ done: @escaping @Sendable (StageTaken?) -> Void)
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
        /// #3112: moves wait as with the real runner, until this is false again. Set before the start of the program.
        package var hangs = false
        // #3107
        package var isSecure = false
        package var missing: Set<StageInput.Need> = []
        /// Windows whose owner is another than the window list says.
        package var owners: [UInt32: Int32] = [:]
        /// `post` answers false.
        package var takesEvents = true
        // #3114
        package var focus = StageFocus.other(window: nil)
        /// Programs that hang: a question for their focus waits for `answerFocus`.
        package var silent: Set<Int32> = []
        // #3121
        package var element: Int? = 1
        package var isArea = false
        package var holder: Int32?
        /// Processes that work for another; nil: macOS does not say. The others are apps of their own.
        package var helps: [Int32: Int32?] = [:]
        // #3110
        /// Who is in front at the next questions, one for each; the last of them stays.
        package var script: [Int32?] = []
        /// The program in front does not go when the front is given to another.
        package var holdsFront = false
        // #3109
        package var mayCapture = true
        package var scale = 1.0
        /// `capture` answers by itself; else `answerCapture` does.
        package var capturesAtOnce = true
        package var givesPicture = true
        /// The picture is so many pixels larger than its window.
        package var wider = 0, higher = 0
        /// A picture that cannot be made short; else all of it is one light grey.
        package var isNoisy = false
        package init() {}
    }
    package static let first = StageRect(x: 100, y: 100, width: 800, height: 600)!

    private let lock = NSLock()
    private var state: State, calls: [String] = [], watching: [Int32: @Sendable () -> Void] = [:]
    private var waiting: [@Sendable (Int32?) -> Void] = [], sent: [StageEvent] = [], targets: Set<String> = [], onPost: (@Sendable (Int) -> Void)?, onList: (@Sendable () -> Void)?
    private var slow: [Int32: StageMoves] = [:], questions = 0, lists = 0
    private var captures: [(UInt32, @Sendable (StageTaken?) -> Void)] = []
    private var focusAsked: [Int32] = [], focusForgotten: [Int32] = [], unanswered: [@Sendable (StageSeen) -> Void] = []

    package init(_ state: State = State()) { self.state = state }

    /// Every call that asks something of a program, in order.
    package var log: [String] { lock.withLock { calls } }
    package func asked(_ word: String) -> [String] { log.filter { $0.hasPrefix(word) } }
    package var now: State { lock.withLock { state } }
    /// So often the window list was asked for.
    package var listed: Int { lock.withLock { lists } }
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
    package func windows() -> [StageListed] {
        let first = lock.withLock { defer { onList = nil }; return onList }
        first?()
        return lock.withLock { lists += 1; return state.windows }
    }
    /// `body` runs once, in the next question for the window list and before its answer.
    package func inNextList(_ body: @escaping @Sendable () -> Void) { lock.withLock { onList = body } }
    package func move(_ window: UInt32, of app: StageAppID, to rect: StageRect, resized: Bool) {
        let slow = lock.withLock { () -> StageMoves? in
            calls.append("move \(window)" + (resized ? " resized" : ""))
            return self.slow[app.pid]
        }
        guard let slow else { return carry(window, of: app, to: rect) }
        slow.add(window) {
            while self.now.hangs { usleep(1000) }
            if !slow.isOver { self.carry(window, of: app, to: rect) }
        }
    }
    private func carry(_ window: UInt32, of app: StageAppID, to rect: StageRect) {
        lock.withLock {
            guard !state.fixed.contains(window), let i = state.windows.firstIndex(where: { $0.id == window && $0.pid == app.pid }) else { return }
            let old = state.windows[i]
            state.windows[i] = StageListed(id: old.id, pid: old.pid, layer: old.layer, rect: rect)
            guard let other = state.attached[window], let j = state.windows.firstIndex(where: { $0.id == other }) else { return }
            let o = state.windows[j]
            guard let r = StageRect(x: o.rect.x + rect.x - old.rect.x, y: o.rect.y + rect.y - old.rect.y, width: o.rect.width, height: o.rect.height) else { return }
            state.windows[j] = StageListed(id: o.id, pid: o.pid, layer: o.layer, rect: r)
        }
    }
    package func watch(_ app: StageAppID, _ changed: @escaping @Sendable () -> Void) {
        lock.withLock {
            if state.hangs { slow[app.pid] = StageMoves(on: DispatchQueue(label: "stage-fake-app")) }
            watching[app.pid] = changed
        }
    }
    package func unwatch(_ app: StageAppID) {
        lock.withLock {
            slow.removeValue(forKey: app.pid)?.end()
            watching[app.pid] = nil
        }
    }
    package func quit(_ app: StageAppID) {
        lock.withLock {
            calls.append("quit \(app.pid)")
            guard state.quits else { return }
            state.processes[app.pid] = nil
            state.windows.removeAll { $0.pid == app.pid }
        }
    }
    /// #3107: the events that went out, and to which "pid/window".
    package var events: [StageEvent] { lock.withLock { sent } }
    package var reached: Set<String> { lock.withLock { targets } }
    /// Called right after each event with its number, from 1, on the server's queue.
    package func afterEvent(_ body: @escaping @Sendable (Int) -> Void) { lock.withLock { onPost = body } }

    package func canSend(_ need: StageInput.Need) -> Bool { lock.withLock { !state.missing.contains(need) } }
    package func isSecure() -> Bool { lock.withLock { state.isSecure } }
    package func secureHolder() -> Int32? { lock.withLock { state.holder } }
    package func responsible(for pid: Int32) -> Int32? { lock.withLock { state.helps[pid] ?? pid } }
    package func focus(of app: StageAppID, _ done: @escaping @Sendable (StageSeen) -> Void) {
        let answer = lock.withLock { () -> StageSeen? in
            focusAsked.append(app.pid)
            guard state.silent.contains(app.pid) else { return StageSeen(state.focus, element: state.element, isArea: state.isArea) }
            unanswered.append(done)
            return nil
        }
        if let answer { done(answer) }
    }
    package func forgetFocus(of app: StageAppID) { lock.withLock { focusForgotten.append(app.pid) } }
    /// The programs asked for their focus, one entry for each question.
    package var focusQuestions: [Int32] { lock.withLock { focusAsked } }
    package var focusUnanswered: Int { lock.withLock { unanswered.count } }
    /// The programs whose elements were let go of, one entry for each time.
    package var focusLetGo: [Int32] { lock.withLock { focusForgotten } }
    /// The answer to the oldest question that waits. false: none does.
    @discardableResult
    package func answerFocus(_ focus: StageFocus, element: Int? = 1) -> Bool {
        let done = lock.withLock { unanswered.isEmpty ? nil : unanswered.removeFirst() }
        done?(StageSeen(focus, element: element))
        return done != nil
    }
    package func owner(of window: UInt32) -> Int32? { lock.withLock { state.owners[window] ?? state.windows.first { $0.id == window }?.pid } }
    package func post(_ event: StageEvent, to app: StageAppID, window: UInt32, at rect: StageRect) -> Bool {
        let (count, tell): (Int, (@Sendable (Int) -> Void)?) = lock.withLock {
            guard state.takesEvents else { return (0, nil) }
            sent.append(event)
            targets.insert("\(app.pid)/\(window)")
            calls.append("event")
            return (sent.count, onPost)
        }
        tell?(count)
        return count > 0
    }

    // #3109
    package func mayCapture() -> Bool { lock.withLock { state.mayCapture } }
    package func capture(_ window: UInt32, of app: StageAppID, _ done: @escaping @Sendable (StageTaken?) -> Void) {
        let taken = lock.withLock { () -> StageTaken?? in
            calls.append("capture \(window)")
            guard state.capturesAtOnce else { captures.append((window, done)); return nil }
            return .some(made(window))
        }
        if let taken { done(taken) }
    }
    /// The answer to the oldest capture that waits, as its window is now. false: none does.
    @discardableResult
    package func answerCapture() -> Bool {
        let answer = lock.withLock { captures.isEmpty ? nil : captures.removeFirst() }.map { waits in (waits.1, lock.withLock { made(waits.0) }) }
        answer.map { $0.0($0.1) }
        return answer != nil
    }
    private func made(_ window: UInt32) -> StageTaken? {
        guard state.givesPicture, let rect = state.windows.first(where: { $0.id == window })?.rect else { return nil }
        return Self.image(width: Int(Double(rect.width) * state.scale) + state.wider, height: Int(Double(rect.height) * state.scale) + state.higher, isNoisy: state.isNoisy)
            .map { StageTaken($0, scale: state.scale) }
    }
    package static func image(width: Int, height: Int, isNoisy: Bool = false) -> CGImage? {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 200, count: width * height * 4)
        if isNoisy {
            bytes.withUnsafeMutableBytes { bytes in
                var seed: UInt64 = 3109
                for i in stride(from: 0, to: bytes.count - 7, by: 8) {
                    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    bytes.storeBytes(of: seed ^ (seed >> 29), toByteOffset: i, as: UInt64.self)
                }
            }
        }
        return CGDataProvider(data: Data(bytes) as CFData).flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }

    /// #3110: so often somebody asked who is in front.
    package var frontQuestions: Int { lock.withLock { questions } }
    package func front() -> Int32? {
        lock.withLock {
            questions += 1
            if !state.script.isEmpty { state.front = state.script.removeFirst() }
            return state.front
        }
    }
    package func giveFront(to app: StageAppID) {
        lock.withLock {
            calls.append("front \(app.pid)")
            if !state.holdsFront { state.front = app.pid }
        }
    }
}
#endif

import AppKit
import Combine
import ProcessMemoryCore
import ProsperClipboard
import StatsCore

/// #3561: one opening of a program for reading. Whoever drops it lets the tool go, which then ends by itself.
struct ProcessMemoryAccess {
    let reading: MemoryReading
    let start: @MainActor () -> Void, stop: @MainActor () -> Void
}

/// #3561: who may see the memory of a program in the Process Inspector, and until when. One program at a time; the person is asked for each
/// one, in the tool's own window. It has the switch, which is off until the person turns it on in the panel (ProcessMemoryPanel), and then
/// still opens nothing by itself. Nothing is stored but the switch. The windows use `open`, `cancel`, `state` and `reading`, and say
/// which of them are there.
@MainActor
final class ProcessMemoryDesk: ObservableObject {
    enum State: Equatable {
        case closed
        /// The question stands, or macOS asks.
        case asking
        case open
        /// The access has ended. What is on screen may stay there as old.
        case over(Reason)
    }
    enum Reason: Equatable {
        case cancelled, locked, lab, off
        /// The tool's own last word: not allowed, the program ended, ten minutes without use.
        case tool(MemoryOver)

        var sentence: String {
            switch self {
            case .cancelled: "The program was not opened."
            case .locked: "Your screen was locked, so Prosper does not read this program any more."
            case .lab: "Process Lab opened a program, so this one was closed."
            case .off: "Memory Contents was turned off."
            case .tool(let over): over.words
            }
        }
    }
    static let isOff = "Turn on Memory Contents in the menu Tools first."
    static let second = "Prosper reads the memory of one program at a time. Close the memory windows of the other one first."
    static let labHasOne = "Process Lab has a program open. Close it there first."
    static let isLocked = "Your screen is locked."
    static let isGone = "This program has ended, or another one has taken its place."

    /// nil: it is not the program that was chosen any more. `taken`: Process Lab wants to open one, and this one is told to stop.
    typealias Maker = @MainActor (_ program: ProcessLabChoice, _ news: @escaping @Sendable (MemoryNews) -> Void, _ taken: @escaping @MainActor () -> Void) -> ProcessMemoryAccess?
    @MainActor struct Tools {
        var make: Maker = { _, _, _ in nil }
        var turns = ProcessLabTurns()
        /// Calls when the screen locks or another user comes to the front, as long as its answer is held.
        var watch: @MainActor (_ ended: @escaping @MainActor () -> Void) -> AnyObject = { _ in NSObject() }
        var isLocked: @MainActor () -> Bool = { false }
        var keep: @MainActor (Bool) -> Void = { _ in }
    }
    private var tools = Tools()

    @Published private(set) var state = State.closed
    /// Whose state it is; it stays after the end, for "Ask Again…".
    private(set) var program: ProcessLabChoice?
    /// Only while `state` is `open`. Take it anew for each question, and hold it nowhere.
    private(set) var reading: MemoryReading?
    /// How a look for texts goes and how it ends: no other news.
    var onTexts: ((MemoryNews) -> Void)?

    /// This Prosper has the tool. Without it there is no menu entry.
    private(set) var isOffered = false
    @Published private(set) var isOn = false
    /// The Process Inspector is on.
    var isLive = false { didSet { if !isLive { end(nil) } } }

    /// A late word of an earlier opening has another number.
    private typealias Opening = (number: Int, access: ProcessMemoryAccess)
    private var opening: Opening?
    /// The access has ended at a lock, and only the look for texts that the person had started goes on.
    @Published private var finishing: Opening?
    var isFinishing: Bool { finishing != nil }
    private var last = 0
    private var watch: AnyObject?
    private var windows: Set<ObjectIdentifier> = []

    func use(_ tools: Tools, isOffered: Bool, isOn: Bool) { (self.tools, self.isOffered, self.isOn) = (tools, isOffered, isOn) }

    // MARK: opening

    /// Asks the person. The answer: why not, or nil; the one that is open or asked for already is nil too.
    func open(_ new: ProcessLabChoice) -> String? {
        guard isOffered, isLive, isOn else { return Self.isOff }
        if opening != nil { return program?.id == new.id && program?.path == new.path ? nil : Self.second }
        if tools.turns.isTaken { return Self.labHasOne }
        last += 1
        let mine = last
        let watch = tools.watch { [weak self] in self?.end(.locked, finishes: true) }
        if tools.isLocked() { return Self.isLocked }       // after the watch: what changes from here on is heard
        let access = tools.make(new, { [weak self] news in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.hear(news, mine) } }
        }, { [weak self] in if self?.opening?.number == mine { self?.end(.lab) } })
        guard let access else { return Self.isGone }
        letGo()
        (self.watch, program, opening) = (watch, new, (mine, access))
        state = .asking
        access.start()
        return nil
    }

    /// While it asks. A yes that comes after it does not count.
    func cancel() { if state == .asking { end(.cancelled) } }

    private func hear(_ news: MemoryNews, _ number: Int) {
        if let finishing, finishing.number == number { return hearFinishing(news, finishing.access) }
        guard let opening, opening.number == number else { return }
        switch news {
        case .opened:
            guard state == .asking else { return }
            reading = opening.access.reading
            state = .open
        case .over(let over):
            self.opening = nil
            rest(.over(.tool(over)))
        case .textsProgress, .textsFound, .textsStopped: onTexts?(news)
        default: break
        }
    }

    // MARK: the ends

    /// nil: nobody looks at it any more. `finishes`: a look for texts may go on to its end, and only that.
    private func end(_ reason: Reason?, finishes: Bool = false) {
        if !finishes { letGo() }
        guard let ending = opening else {
            if reason == nil { rest(.closed) }
            return
        }
        opening = nil
        ending.access.reading.endAccess()
        if finishes, state == .open, ending.access.reading.isLooking { finishing = ending } else { ending.access.stop() }
        rest(reason.map { .over($0) } ?? .closed)
    }
    private func rest(_ new: State) {
        (watch, reading) = (nil, nil)
        if new == .closed { program = nil }
        if state != new { state = new }
    }

    private func hearFinishing(_ news: MemoryNews, _ access: ProcessMemoryAccess) {
        switch news {
        case .over: finishing = nil
        case .textsProgress, .textsFound, .textsStopped:
            if !access.reading.isLooking { letGo() }
            onTexts?(news)
        default: break
        }
    }
    private func letGo() {
        finishing?.access.stop()
        finishing = nil
    }

    /// A window that shows the memory of the program, or says why it cannot. With the last one everything ends.
    func opened(_ window: AnyObject) { windows.insert(ObjectIdentifier(window)) }
    func closed(_ window: AnyObject) {
        if windows.remove(ObjectIdentifier(window)) != nil, windows.isEmpty { end(nil) }
    }

    /// By the person, in the panel, and nowhere else (ProcessMemoryReachTests).
    func turn(on new: Bool) {
        guard isOffered, new != isOn else { return }
        isOn = new
        tools.keep(new)
        if !new { end(.off) }
    }
}

extension ProcessMemoryDesk.Tools {
    @MainActor static func live() -> Self {
        Self(make: ProcessLabToolCalls.reader(), turns: .shared, watch: { ProcessMemoryScreenWatch($0) }, isLocked: { ScreenGate.atStart().screenLocked },
             keep: { Preferences.processInspectorMemory = $0 })
    }
}

/// The screen locks, or another user comes to the front. It ends with whoever holds it. No timer.
final class ProcessMemoryScreenWatch {
    private let observers: [(center: NotificationCenter, token: any NSObjectProtocol)]

    /// `center`: as ScreenGate says where each notification is.
    @MainActor init(center: (ScreenGate.Center) -> NotificationCenter = { $0 == .distributed ? DistributedNotificationCenter.default() : NSWorkspace.shared.notificationCenter },
                    _ ended: @escaping @MainActor () -> Void) {
        let locks = ScreenGate.notifications.filter { $0.1 == .lock }.map { (center(ScreenGate.center(for: $0.1)), $0.0) }
        observers = (locks + [(center(.workspace), NSWorkspace.sessionDidResignActiveNotification)]).map { center, name in
            (center, center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { ended() } })
        }
    }
    deinit { for (center, token) in observers { center.removeObserver(token) } }
}

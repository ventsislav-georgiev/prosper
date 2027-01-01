import AppKit
import Carbon
import ProcessMemoryCore
import ProsperShortcuts

/// #3450: what one line of keys does. A new action (#3451) is a case here, in `ofSearch`, and in `ProcessLabHotkeys.run`.
enum ProcessLabKeyAct: Hashable, CaseIterable {
    case switchHold, hold, letGo, set, raise, lower
    case newSearch, next, increased, decreased, changed, notChanged, undo, stop, pause

    static let ofRow: [Self] = [.switchHold, .hold, .letGo, .set, .raise, .lower]
    static let ofSearch: [Self] = [.newSearch, .next, .increased, .decreased, .changed, .notChanged, .undo, .stop, .pause]

    var title: String {
        switch self {
        case .switchHold: "Hold On or Off"
        case .hold: "Hold"
        case .letGo: "Let Go"
        case .set: "Set To"
        case .raise: "Raise By"
        case .lower: "Lower By"
        case .newSearch: "New Search"
        case .next: "Next Search"
        case .increased: "Next: Increased"
        case .decreased: "Next: Decreased"
        case .changed: "Next: Changed"
        case .notChanged: "Next: Not Changed"
        case .undo: "Undo"
        case .stop: "Stop"
        case .pause: "Pause or Go On"
        }
    }
    var takesValue: Bool { self == .set || self == .raise || self == .lower }
    /// It can end when the keys are let go.
    var canEnd: Bool { takesValue || self == .hold }
    fileprivate var isHold: Bool { self == .switchHold || self == .hold || self == .letGo }
}

/// One line of the sheet.
struct ProcessLabKeyLine: Identifiable, Equatable {
    let id: Int
    var act: ProcessLabKeyAct
    var keys: KeyCombo?
    var value = "", onlyWhileHeld = false, hasSound = false, isOn = true
}

/// The system's hotkeys, the program in front, sounds; a row hands in made-up ones.
struct ProcessLabKeyHands {
    /// Whoever holds the answer holds the keys.
    var register: @MainActor (_ keys: KeyCombo, _ id: UInt32, _ down: @escaping () -> Void, _ up: @escaping () -> Void) -> any ShortcutHandle
    /// What Prosper has these keys for already.
    var owner: @MainActor (KeyCombo) -> String?
    var front: @MainActor () -> pid_t?
    /// Says which program comes to the front (true) or leaves it (false), as long as the answer lives.
    var watch: @MainActor (_ hear: @escaping @MainActor (pid_t, Bool) -> Void) -> AnyObject
    var play: @MainActor (_ sound: String) -> Void
    var later: @MainActor (_ seconds: Double, _ body: @escaping @MainActor () -> Void) -> AnyObject

    @MainActor static let live = ProcessLabKeyHands(
        register: { GlobalHotKey(keyCode: $0.keyCode, modifiers: $0.carbonModifiers, id: $1, isPrivate: true, released: $3, handler: $2) },
        owner: { ProcessLabKeyOwners.owner(of: $0) },
        front: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        watch: { ProcessLabFrontWatch($0) },
        play: { NSSound(named: $0)?.play() },
        later: { ProcessLabClock.live.once($0, $1) })
    /// Takes no key and makes no sound.
    @MainActor static let none = ProcessLabKeyHands(register: { keys, _, _, _ in ProcessLabNoKeys(keys) }, owner: { _ in nil }, front: { nil }, watch: { _ in NSObject() },
                                                    play: { _ in }, later: { _, _ in NSObject() })
}

private final class ProcessLabNoKeys: ShortcutHandle {
    let isRegistered = false, keyCode: UInt32, modifiers: UInt32
    init(_ keys: KeyCombo) { (keyCode, modifiers) = (keys.keyCode, keys.carbonModifiers) }
    func unregister() {}
}

/// #3450: the hotkeys of the kept rows and of the search. They are kept in memory only, with this window. The keys belong to Prosper
/// only while a program is open here; a key alone, or with Shift, only while that program is in front.
@MainActor
final class ProcessLabHotkeys: ObservableObject {
    enum Place: Hashable { case row(KeptID), search }
    static let most = 200, sounds = (done: "Tink", refused: "Basso")
    /// How long closing waits for the values that have to be put back.
    static let patience = 2.0
    static let notAllowed = "The hotkey changed nothing: Prosper may not change this program yet. Press \u{201C}\(ProcessLabChanging.ask)\u{201D} first."

    @Published private(set) var lines: [Place: [ProcessLabKeyLine]] = [:]
    /// Why a line does not work.
    @Published private(set) var faults: [Int: String] = [:]

    private struct Claim { let keys: KeyCombo, slot: UInt32, handle: any ShortcutHandle }
    private let session: ProcessLabSession, kept: KeptTableModel, hand: ProcessLabHand, hands: ProcessLabKeyHands
    private var claims: [Int: Claim] = [:], refused: Set<KeyCombo> = [], given: Set<KeyCombo> = []
    private var lastID = 0, isOpen = false, isClosed = false
    /// While a sheet shows them they do nothing: a press there is meant for the sheet.
    private(set) var isShown = false
    private var watch: AnyObject?, front: pid_t?, timer: AnyObject?
    /// Goes up when the program goes: what was under way for it does not count.
    private var turn = 0
    private var down: [Int: ProcessLabPress] = [:], going: [Int: Int] = [:]
    /// #3451: the lines for pausing whose keys are down.
    private var paused: Set<Int> = []

    init(_ session: ProcessLabSession, _ kept: KeptTableModel, _ hand: ProcessLabHand, _ hands: ProcessLabKeyHands) {
        (self.session, self.kept, self.hand, self.hands) = (session, kept, hand, hands)
    }

    // MARK: the lines

    subscript(place: Place) -> [ProcessLabKeyLine] { lines[place] ?? [] }
    var isFull: Bool { lines.values.reduce(0) { $0 + $1.count } >= Self.most }

    @discardableResult
    func add(_ place: Place) -> Int? {
        guard !isFull else { return nil }
        lastID += 1
        lines[place, default: []].append(ProcessLabKeyLine(id: lastID, act: place == .search ? .next : .switchHold))
        refresh()
        return lastID
    }
    func change(_ id: Int, in place: Place, _ body: (inout ProcessLabKeyLine) -> Void) {
        guard var all = lines[place], let index = all.firstIndex(where: { $0.id == id }) else { return }
        let old = all[index]
        body(&all[index])
        guard all[index] != old else { return }
        // Keys that are down belong to the line as it was.
        letGo(id)
        lines[place] = all
        refresh()
    }
    func remove(_ id: Int, from place: Place) {
        lines[place]?.removeAll { $0.id == id }
        refresh()
    }

    func show(_ isShown: Bool) {
        guard isShown != self.isShown else { return }
        self.isShown = isShown
        (refused, given) = ([], [])
        refresh()
    }

    // MARK: what is wrong with a line

    private func fault(_ line: ProcessLabKeyLine, _ place: Place) -> String? {
        if case .row(let id) = place, line.act.takesValue, let data = kept.list[id]?.data, let why = valueFault(line, data) { return why }
        guard let keys = line.keys else { return nil }
        return hands.owner(keys).map { "Prosper uses these keys already: \($0)." }
    }

    private func valueFault(_ line: ProcessLabKeyLine, _ data: KeptData) -> String? {
        let isStep = line.act != .set, first = line.value.trimmingCharacters(in: .whitespacesAndNewlines).first
        guard let first else { return KeptWords.miss(.typed(.empty)) }
        if isStep, !data.kind.calculates { return "Only a number can be raised or lowered." }
        if isStep, "+-\u{2212}*/".contains(first) { return Self.aboveZero }
        if !isStep, data.kind.calculates, "+*/".contains(first) { return "Type the value itself. To calculate, choose \(ProcessLabKeyAct.raise.title) or \(ProcessLabKeyAct.lower.title)." }
        do throws(KeptMiss) { return try KeptList.tries(Self.text(line), for: data, locale: kept.locale) && isStep ? Self.aboveZero : nil } catch { return KeptWords.miss(error) }
    }
    private static let aboveZero = "Type a number above zero."

    /// As it is typed in the list.
    private static func text(_ line: ProcessLabKeyLine) -> String {
        let value = line.value.trimmingCharacters(in: .whitespacesAndNewlines)
        return switch line.act {
        case .raise: "+" + value
        case .lower: "+-" + value
        default: value
        }
    }

    // MARK: which keys are taken now

    /// Of a key alone or with Shift.
    static func isPlain(_ keys: KeyCombo) -> Bool { keys.carbonModifiers & UInt32(cmdKey | controlKey | optionKey) == 0 }

    func follow(_ state: ProcessLabSession.State) {
        isOpen = state == .open
        // What is held or under way went with the program.
        if !isOpen {
            turn += 1
            (down, going) = ([:], [:])
        }
        (refused, given) = ([], [])
        refresh()
    }

    /// The keys go at once, and `then` runs when the values are back that a held key had changed.
    func close(_ then: @escaping @MainActor () -> Void) {
        let isHeld = !down.isEmpty
        letAllGo()
        isClosed = true
        refresh()
        guard isHeld else { return then() }
        var isDone = false
        let end: @MainActor () -> Void = {
            if !isDone { then() }
            isDone = true
        }
        // The hand lives until then, also without the window.
        hand.after { [self, hand] in
            withExtendedLifetime(hand) { end() }
            timer = nil
        }
        timer = hands.later(Self.patience, end)
    }

    /// Takes and gives back keys so that it is as it has to be. Each change of the list, of a line, of the program comes here.
    func refresh() {
        let all = lines.flatMap { place, lines in lines.map { (place: place, line: $0) } }.filter { one in
            if case .row(let id) = one.place { kept.list[id]?.data != nil } else { true }
        }.sorted { $0.line.id < $1.line.id }
        guard !all.isEmpty || !claims.isEmpty || !faults.isEmpty else { return }
        let mayWork = isOpen && !isClosed
        var faults: [Int: String] = [:], first: [KeyCombo: Place] = [:], good: [(id: Int, keys: KeyCombo)] = []
        for (place, line) in all where line.isOn {
            if let why = fault(line, place) { faults[line.id] = why; continue }
            guard let keys = line.keys?.chord else { continue }
            if let other = first[keys] { faults[line.id] = "Another line has these keys already: \(name(other))."; continue }
            first[keys] = place
            good.append((line.id, keys))
        }
        look(isNeeded: mayWork && !good.isEmpty)
        let now = mayWork && !isShown ? good.filter { !Self.isPlain($0.keys) || front == session.program?.id.pid } : []
        for (id, claim) in claims where !now.contains(where: { $0.id == id && $0.keys == claim.keys }) {
            letGo(id)
            claim.handle.unregister()
            claims[id] = nil
        }
        for (id, keys) in now where claims[id] == nil && !refused.contains(keys) {
            let slot = slot(), handle = claim(id, keys, slot)
            if handle.isRegistered { claims[id] = Claim(keys: keys, slot: slot, handle: handle) } else { refused.insert(keys); handle.unregister() }
        }
        // The sheet says at once what macOS refuses: the keys are taken and given back.
        if mayWork, isShown {
            for (id, keys) in good where !refused.contains(keys) && !given.contains(keys) {
                let handle = claim(id, keys, slot())
                if handle.isRegistered { given.insert(keys) } else { refused.insert(keys) }
                handle.unregister()
            }
        }
        for (id, keys) in good where refused.contains(keys) { faults[id] = "macOS did not give Prosper these keys: another program has them." }
        if faults != self.faults { self.faults = faults }
    }

    private func claim(_ id: Int, _ keys: KeyCombo, _ slot: UInt32) -> any ShortcutHandle {
        hands.register(keys, slot, { [weak self] in MainActor.assumeIsolated { self?.press(id) } }, { [weak self] in MainActor.assumeIsolated { self?.letGo(id) } })
    }
    private func slot() -> UInt32 {
        let taken = Set(claims.values.map(\.slot))
        return (GlobalHotKey.labIdBase...).first { !taken.contains($0) } ?? GlobalHotKey.labIdBase
    }

    /// Which program is in front is asked and heard only while a line could need it.
    private func look(isNeeded: Bool) {
        guard isNeeded != (watch != nil) else { return }
        guard isNeeded else { return (watch, front) = (nil, nil) }
        watch = hands.watch { [weak self] pid, isThere in self?.hear(pid, isThere) }
        front = hands.front()
    }
    private func hear(_ pid: pid_t, _ isThere: Bool) {
        let new = isThere ? pid : front == pid ? nil : front
        guard new != front else { return }
        front = new
        // The key-up may go to another program now.
        letAllGo()
        refresh()
    }

    func name(_ place: Place) -> String {
        switch place {
        case .search: "the search"
        case .row(let id): kept.list[id].map { ProcessText.shown(KeptWords.name($0)) } ?? ""
        }
    }

    /// #3535: behind the act of a line: the rows below that it goes to. Nil: none.
    func below(_ line: ProcessLabKeyLine, _ place: Place) -> String? {
        guard case .row(let id) = place else { return nil }
        let option: KeptBelow = switch line.act {
        case .set, .raise, .lower: .changes
        case .letGo: .letsGo
        case .switchHold where hand.holds[id] != nil: .letsGo
        default: .holds
        }
        let count = kept.reach(id, option)
        return count == 0 ? nil : "and " + KeptTableWords.rowsBelow(count, locale: kept.locale)
    }

    // MARK: a press

    private func press(_ id: Int) {
        for (place, all) in lines { if let line = all.first(where: { $0.id == id }) { return run(line, place) } }
    }
    private func run(_ line: ProcessLabKeyLine, _ place: Place) {
        switch place {
        case .row(let id): change(line, id)
        case .search:
            // Held keys that repeat are one press: else the program would stop and go in turns.
            if line.act == .pause, !paused.insert(line.id).inserted { return }
            let why = search(line.act)
            if let why { session.say(why) }
            sound(line, why == nil)
        }
    }

    private func letGo(_ id: Int) {
        paused.remove(id)
        if let press = down.removeValue(forKey: id) { hand.release(press) }
    }
    private func letAllGo() { for id in paused.union(down.keys).sorted() { letGo(id) } }

    private func sound(_ line: ProcessLabKeyLine, _ isDone: Bool) { if line.hasSound { hands.play(isDone ? Self.sounds.done : Self.sounds.refused) } }

    private func change(_ line: ProcessLabKeyLine, _ row: KeptID) {
        // While the keys repeat: one is under way and one waits. A second press of the same hold means the same.
        guard down[line.id] == nil, going[line.id] ?? 0 < 2, !(line.act.isHold && hand.pressed.contains(row)) else { return }
        guard line.act == .letGo || session.changing == .yes else {
            session.say(Self.notAllowed)
            return sound(line, false)
        }
        let mine = turn, press = ProcessLabPress(row, isHold: line.act.isHold) { [weak self] isDone in
            guard let self, turn == mine else { return }
            going[line.id] = (going[line.id] ?? 1) - 1
            sound(line, isDone)
        }
        going[line.id, default: 0] += 1
        if line.onlyWhileHeld, line.act.canEnd { down[line.id] = press }
        switch line.act {
        case .hold: hand.hold([row], .still, press: press)
        case .letGo: hand.hold([row], nil, press: press)
        case .switchHold: hand.hold([row], hand.holds[row] == nil ? .still : nil, press: press)
        default: hand.press(press, Self.text(line))
        }
    }

    /// Why it is of no use now; nil: it is done, as by its button. It opens no window and asks nothing.
    private func search(_ act: ProcessLabKeyAct) -> String? {
        var trial = session.panel
        func send(_ control: ScanControl, _ events: [ScanEvent], or why: String) -> String? {
            let look = trial.look(control)
            guard look.isOn else { return look.reason ?? why }
            for event in events { session.send(event) }
            return nil
        }
        func compare(_ rule: RuleKind) -> String? {
            // Tried on a copy: a press that is of no use leaves the panel as it is.
            let events: [ScanEvent] = [.rule(rule), .not(false)]
            guard trial.look(.next).isThere, trial.phase == .between else { return send(.next, [], or: "Do a first search before this.") }
            for event in events { _ = trial.handle(event) }
            guard trial.fields.rule == rule else { return "Values of this type cannot be compared this way." }
            return send(.next, events + [.next], or: "")
        }
        switch act {
        case .newSearch:
            if trial.phase == .before { return "There is no search yet that a new one could follow." }
            return send(.search, [.search], or: "")
        case .next where trial.isRepeating: return send(.cancel, [.cancel], or: "")      // #3458: ends it, as the button Stop
        case .next: return send(.next, [.next], or: "Do a first search before this.")
        case .increased: return compare(.up)
        case .decreased: return compare(.down)
        case .changed: return compare(.changed)
        case .notChanged: return compare(.same)
        case .undo: return send(.undo, [.undo], or: "There is nothing to go back to.")
        case .stop: return send(.cancel, [.cancel], or: "No search is running.")
        case .pause:            // #3451: going on needs no yes
            if session.pause.isAsking { return "The press before this one is still under way." }
            if !session.pause.isPaused, session.changing != .yes { return ProcessLabPause.needsRight }
            session.pressPause()
            return session.pause.isAsking ? nil : session.words     // #3469: refused at once
        case .switchHold, .hold, .letGo, .set, .raise, .lower: return nil
        }
    }
}

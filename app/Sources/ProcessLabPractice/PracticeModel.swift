import AppKit
import PracticeValues

/// #3556: where the steps live. The rows count the calls.
struct PracticeSource {
    var start: @MainActor (Int, UInt64) -> Bool = { practice_start(Int32($0), $1) }
    var press: @MainActor (Int, PracticeButton, UInt64) -> Bool = { practice_press(Int32($0), $1, $2) }
    var look: @MainActor (Int, UInt64) -> PracticeLook = { practice_look(Int32($0), $1) }
}

/// What the window shows of a step: finished texts. The number of step 2 is in none of them, its bar is a share of the whole.
struct PracticeShown: Equatable {
    struct Value: Equatable { let name: String, text: String }
    struct Figure: Equatable { let name: String, energy: String, group: String }
    enum Thing: Equatable {
        case values([Value])
        case bar(share: Double, PracticeWords.Bar)
        case sign(String)
        case figures([Figure])
    }
    var thing = Thing.values([])
    var happened = PracticeWords.nothing
    var isDone = false
}

/// #3556: the one that looks at the values: at each press, and four times a second while the window can be seen, at the open step
/// alone. So steps 4 and 8 go on only while somebody sees them. It publishes only what changed.
@MainActor
package final class PracticeModel: ObservableObject {
    static let steps = 1...Int(PRACTICE_STEPS), pause = 0.25

    @Published private(set) var step = 1
    @Published private(set) var shown = PracticeShown()
    @Published private(set) var done: Set<Int> = []
    @Published private(set) var isHintOpen = false
    @Published private(set) var size = PracticeSize.usual

    let words: PracticeWords
    /// For VoiceOver.
    var say: @MainActor (String) -> Void = { _ in }
    private let source: PracticeSource
    private let now: @MainActor () -> UInt64
    /// Calls again and again until what it gave back is called.
    private let every: @MainActor (@escaping @MainActor () -> Void) -> @MainActor () -> Void
    private var stop: (@MainActor () -> Void)?
    private var started: Set<Int> = []
    /// What the program did at the last press of each step; it stands while nothing came from outside.
    private var notes: [Int: String] = [:]
    /// The bar at the last look, and what it did then.
    private var bar: (share: Int64, was: PracticeWords.Bar)?

    package convenience init() { self.init(source: PracticeSource()) }

    init(source: PracticeSource, locale: Locale = .current, now: @escaping @MainActor () -> UInt64 = PracticeModel.uptime,
         every: @escaping @MainActor (@escaping @MainActor () -> Void) -> @MainActor () -> Void = PracticeModel.timer) {
        (self.source, self.now, self.every) = (source, now, every)
        words = PracticeWords(locale: locale)
        open(1)
    }

    /// Milliseconds; it stands still while the Mac sleeps.
    static func uptime() -> UInt64 { UInt64(max(0, ProcessInfo.processInfo.systemUptime) * 1_000) }

    static func timer(_ run: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let timer = Timer(timeInterval: pause, repeats: true) { _ in MainActor.assumeIsolated { run() } }
        timer.tolerance = pause / 5
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    /// Whether the window can be seen now. Without that there is no clock and no look.
    var isSeen = false {
        didSet {
            guard isSeen != oldValue else { return }
            stop?()
            stop = nil
            guard isSeen else { return }
            look()
            stop = every { [weak self] in self?.look() }
        }
    }

    // MARK: what the person does

    func open(_ step: Int) {
        guard Self.steps.contains(step) else { return }
        if step != self.step { (self.step, isHintOpen) = (step, false) }
        if !started.contains(step) { start() } else { look() }
    }

    func startAgain() {
        start()
        say(shown.happened)
    }

    func press(_ button: PracticeButton) {
        guard PracticeWords.buttons(step).contains(button) else { return }
        let isTaken = source.press(step, button, now())
        notes[step] = isTaken ? words.did(button) : PracticeWords.moving   // a broken way has its own sentence, and that one wins
        look(isPress: true)
    }

    func switchHint() { isHintOpen.toggle() }

    func set(_ size: PracticeSize) { if size != self.size { self.size = size } }

    // MARK: looking

    private func start() {
        notes[step] = nil
        if step == 2 { bar = nil }
        if source.start(step, now()) { started.insert(step) } else {
            started.remove(step)
            notes[step] = PracticeWords.noStart
        }
        look()
    }

    private func look(isPress: Bool = false) {
        let look = source.look(step, now()), before = shown, wasDone = done.contains(step)
        var new = PracticeShown(thing: thing(look, isPress: isPress), happened: words.happened(look.happened, step: step, isDone: look.done), isDone: look.done)
        if !started.contains(step) || look.happened == .nothing, let note = notes[step] { new.happened = note }
        if new != before { shown = new }
        if look.done != wasDone { if look.done { done.insert(step) } else { done.remove(step) } }
        let isNew = look.done && !wasDone
        // The air goes up and down all the time: of step 4 only the end is spoken.
        guard isPress || isNew || (new.happened != before.happened && step != 4 && isSeen) else { return }
        var text = new.happened
        if isPress, case .bar(_, let was) = new.thing { text = "\(PracticeWords.bar), \(was.rawValue). " + (look.happened == .nothing ? "" : text) }
        say(isNew ? "\(PracticeWords.done). \(text)" : text.trimmingCharacters(in: .whitespaces))
    }

    private func thing(_ look: PracticeLook, isPress: Bool) -> PracticeShown.Thing {
        let whole = [look.whole.0, look.whole.1, look.whole.2, look.whole.3], real = [look.real.0, look.real.1, look.real.2, look.real.3]
        func value(_ name: String, _ text: String) -> PracticeShown.Value { .init(name: name, text: text) }
        switch step {
        case 1: return .values([value("Points", words.number(whole[0]))])
        case 2:
            let share = min(max(whole[0], 0), 1_000)
            let was: PracticeWords.Bar = if let bar { share < bar.share ? .lower : share > bar.share ? .higher : isPress ? .same : bar.was } else { .new }
            bar = (share, was)
            return .bar(share: Double(share) / 1_000, was)
        case 3: return .values([value("Heat", words.decimal(real[0])), value("Fuel", words.decimal(real[1]))])
        case 4: return .values([value("Air", words.number(whole[0])), value("Held", words.times(whole[1], of: 10))])
        case 5: return .values([value("Left", words.number(whole[0])), value("Middle", words.number(whole[1])), value("Right", words.number(whole[2]))])
        case 6: return .sign(PracticeWords.text(withUnsafeBytes(of: look.text) { Array($0) }))
        case 7: return .values([value("Coins", words.number(whole[0]))])
        case 8: return .values([value("Key", words.number(whole[0])), value("Moves", words.times(whole[1], of: 5))])
        default: return .figures(zip(PracticeWords.figures.indices, PracticeWords.figures).map { .init(name: $1, energy: words.decimal(real[$0]), group: words.group(whole[$0])) })
        }
    }
}

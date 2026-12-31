import Foundation

/// #3157: what the engine is to do. `number` comes back with every answer to that search.
public enum ScanOrder: Equatable, Sendable {
    /// Set the range on `RangedMemory` and the pages on the reader, then `ScanSession.first`. `step` is nil with an ending.
    case first(number: Int, rule: ScanRule, step: Int?, area: ScanArea)
    /// `ScanSession.next`. Step and area are those of the first search; the session keeps to them by itself.
    case next(number: Int, rule: ScanRule, step: Int?, area: ScanArea)
    case cancel(number: Int)
    case undo
    /// `ScanSession.clear`: the hits are of no more use to anyone.
    case forget
}

public enum ScanOutcome: Equatable, Sendable {
    case done(found: Int)
    case stopped(ScanStop)

    /// `found` is the count of `ScanSession.result`.
    public init(_ end: ScanEnd, found: Int) {
        switch end {
        case .done: self = .done(found: found)
        case .stopped(let why): self = .stopped(why)
        }
    }
}

public enum ScanProgramEvent: CaseIterable, Sendable {
    /// Another one, or the same one again. It has a `ScanSession` of its own.
    case opened
    case refused
    case ended
    case closed
}

/// All that can happen to a panel: what a person does, and what the engine answers.
public enum ScanEvent: Equatable, Sendable {
    case program(ScanProgramEvent)
    /// The button that is First Search or New Search.
    case search
    case next
    case enter
    case undo
    case cancel
    case value(String), secondValue(String)
    case shape(ValueShape), sign(Bool), rule(RuleKind), hex(Bool)
    case not(Bool), percent(Bool), ignoreCase(Bool)
    case start(String), end(String), allMemory, everyByte(Bool)
    case rounding(DecimalRounding), ending(String)
    case writable(PageNeed), executable(PageNeed), copied(PageNeed), usualPages, allPages
    /// #3447: bits as a number and how many; the table of several values.
    case asNumber(Bool), bitCount(String)
    case row(ScanTableEdit), order(ScanTogether.Order), stretch(String), spacing(String)
    /// The way out beside a field.
    case takeOffer(RuleRefusal.Field)

    case progress(Int, ScanProgress)
    case finished(Int, ScanOutcome)
    /// `ScanSession` did not start it.
    case refused(Int, ScanRefusal)
    /// The time to take New Search back is over; with `ScanPanel.newSearch`.
    case newSearchIsFinal(Int)
}

public struct ScanSearch: Equatable, Sendable {
    public let number: Int
    public let isFirst: Bool
    public internal(set) var progress: ScanProgress?
    /// Cancel was pressed; the engine still ends its piece.
    public internal(set) var isStopping = false
}

/// The search panel of one tab as a plain value. The window sends every event to `handle`, does the one order it gets
/// back, and draws what `look`, `note` and `status` say.
///
///     state              First/New   Next   Undo          Cancel   kind, step, where   value, rule, switches
///     no program         grey        grey   grey          -        grey                grey
///     program refused    grey        grey   grey          -        grey                grey
///     program ended      grey        grey   grey          -        grey                grey
///     before             First       grey   New Search *  -        on                  on
///     searching          grey        grey   grey          on **    grey                grey
///     between            New         on     one step *    -        fixed               on
///
///     *  only when there is something to go back to       ** once
///
/// "Stopped" is no state of its own: a first search that stops goes back to "before", a next search to "between" with
/// the hits it had, both with the reason in `news`. That is how `ScanSession` keeps its results.
public struct ScanPanel: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case noProgram, programRefused, programEnded
        case before
        case searching(ScanSearch)
        case between
    }

    /// The last thing that happened, for the line of text.
    enum News: Equatable, Sendable {
        case found(RuleKind, isNot: Bool, isFirst: Bool)
        case stopped(ScanStop)
        case refused(ScanRefusal)
        case newSearch
        case wentBack
    }

    /// Hits the engine holds: now, and one step back.
    struct Held: Equatable, Sendable {
        var found: Int
        var before: Int?
    }

    /// The panel as it was when New Search was pressed. The engine holds its hits until the first search is done.
    struct Kept: Equatable, Sendable {
        let number: Int
        let held: Held
        let fields: ScanFields
        let news: News?
        /// Its time ran out during a search. The hits go when that search stops.
        var isFinal = false
    }

    public private(set) var phase = Phase.noProgram
    public private(set) var fields = ScanFields()
    /// Decimal mark of what is typed, and the form of every number shown.
    public let locale: Locale
    /// Goes up when a search ends: then give the keys to `focus`, with its text selected.
    public private(set) var focusTurn = 0

    private(set) var news: News?
    private(set) var held: Held?
    private(set) var kept: Kept?
    /// Enter was pressed with something missing: from now on an empty field says so.
    private(set) var isPressed = false
    /// Never goes back, also not with Undo: an answer finds the search it belongs to or none.
    private var lastNumber = 0

    public init(locale: Locale) { self.locale = locale }

    /// How many the search holds; nil when there is none.
    public var found: Int? { held?.found }
    /// Set while New Search can be taken back. Send `newSearchIsFinal` with it after a while.
    public var newSearch: Int? { kept?.isFinal == false ? kept?.number : nil }

    public var focus: ScanControl {
        if fields.rule.typedValues > 0 { return .value }
        return phase == .between ? .next : .search
    }

    /// What can be looked for now, in the order of the list.
    public var rules: [RuleKind] {
        if !fields.shape.takesNumbers { return isNext ? [.exact, .same, .changed] : [.exact] }
        return isNext ? [.exact, .more, .less, .between, .same, .changed, .up, .down, .upBy, .downBy]
            : [.exact, .more, .less, .between, .unknown]
    }

    /// What is asked for now is asked of hits, not of all memory.
    var isNext: Bool {
        switch phase {
        case .between: true
        case .searching(let search): !search.isFirst
        case .noProgram, .programRefused, .programEnded, .before: false
        }
    }

    // MARK: Events

    /// One event, at most one order. What a grey or missing control would do is not done.
    public mutating func handle(_ event: ScanEvent) -> ScanOrder? {
        if let control = Self.control(of: event), !look(control).isOn { return nil }
        let order = change(event)
        // The rule stays over a search when it still makes sense.
        if !rules.contains(fields.rule) { fields.rule = .exact }
        // A switch that is not there is never on.
        if !fields.takesNot(isNext: isNext) { fields.isNot = false }
        if !fields.takesPercent(isNext: isNext) { fields.isPercent = false }
        if !fields.hasDecimals { fields.rounding = .rounded }
        if !fields.shape.isNumber { fields.ending = "" }
        return order
    }

    private static func control(of event: ScanEvent) -> ScanControl? {
        switch event {
        case .search: .search
        case .next: .next
        case .undo: .undo
        case .cancel: .cancel
        case .value: .value
        case .secondValue: .secondValue
        case .shape, .takeOffer: .kind
        case .sign: .sign
        case .rule: .rule
        case .hex: .hex
        case .not: .not
        case .percent: .percent
        case .ignoreCase: .ignoreCase
        case .start: .start
        case .end: .end
        case .allMemory: .allMemory
        case .everyByte: .step
        case .rounding: .rounding
        case .ending: .ending
        case .writable: .writable
        case .executable: .executable
        case .copied: .copied
        case .usualPages: .usualPages
        case .allPages: .allPages
        case .asNumber: .asNumber
        case .bitCount: .bitCount
        case .row: .table
        case .order: .order
        case .stretch: .stretch
        case .spacing: .spacing
        case .program, .enter, .progress, .finished, .refused, .newSearchIsFinal: nil
        }
    }

    private mutating func change(_ event: ScanEvent) -> ScanOrder? {
        switch event {
        case .program(let what): return program(what)
        case .search:
            if phase == .before { return begin(isFirst: true) }
            startOver()
        case .next: return begin(isFirst: false)
        case .enter: return enter()
        case .undo: return undo()
        case .cancel:
            guard case .searching(var search) = phase else { return nil }
            search.isStopping = true
            phase = .searching(search)
            return .cancel(number: search.number)
        case .value(let text):
            if fields.shape == .together { fields.table.type(line: text, locale: locale) } else { fields.value = text }
            isPressed = false
        case .secondValue(let text): (fields.secondValue, isPressed) = (text, false)
        case .shape(let shape): fields.choose(shape, locale: locale)
        case .sign(let on): fields.withSign = on
        case .rule(let rule):
            if rules.contains(rule) { (fields.rule, isPressed) = (rule, false) }
        case .hex(let on): fields.setHex(on, locale: locale)
        case .not(let on): fields.isNot = on
        case .percent(let on):
            // Percent is never typed in hex.
            if on { fields.setHex(false, locale: locale) }
            (fields.isPercent, isPressed) = (on, false)
        case .ignoreCase(let on): fields.ignoresCase = on
        case .start(let text): fields.start = text
        case .end(let text): fields.end = text
        case .allMemory: (fields.start, fields.end) = ("", "")
        case .everyByte(let on): fields.everyByte = on
        case .rounding(let way): fields.rounding = way
        case .ending(let text): fields.ending = text
        case .writable(let need): fields.pages.writable = need
        case .executable(let need): fields.pages.executable = need
        case .copied(let need): fields.pages.copied = need
        case .usualPages: fields.pages = .usual
        case .allPages: fields.pages = .all
        case .asNumber(let on): fields.setAsNumber(on, locale: locale)
        case .bitCount(let text): (fields.bitCount, isPressed) = (text, false)
        case .row(let edit):
            fields.table.edit(edit, locale: locale)
            isPressed = false
        case .order(let order): fields.table.set(order: order, locale: locale)
        case .stretch(let text): fields.table.set(stretch: text, locale: locale)
        case .spacing(let text): fields.table.set(spacing: text, locale: locale)
        case .takeOffer(let field):
            if let type = fields.offer(field, locale: locale) { fields.choose(type, locale: locale) }
        case .progress(let number, let progress):
            guard case .searching(var search) = phase, search.number == number else { return nil }
            search.progress = progress
            phase = .searching(search)
        case .finished(let number, let outcome):
            guard case .searching(let search) = phase, search.number == number else { return nil }
            return finish(search, outcome)
        case .refused(let number, let why):
            guard case .searching(let search) = phase, search.number == number else { return nil }
            // The engine has no hits, whatever stands here.
            if why == .needsEarlierScan { held = nil }
            return goBack(.refused(why))
        case .newSearchIsFinal(let number):
            guard kept?.number == number else { return nil }
            if case .searching = phase {
                kept?.isFinal = true
                return nil
            }
            kept = nil
            return .forget
        }
        return nil
    }

    private mutating func program(_ what: ScanProgramEvent) -> ScanOrder? {
        var hasWork = held != nil || kept != nil
        if case .searching = phase { hasWork = true }
        (held, kept, news, isPressed) = (nil, nil, nil, false)
        phase = switch what {
        case .opened: .before
        case .refused: .programRefused
        case .ended: .programEnded
        case .closed: .noProgram
        }
        return hasWork ? .forget : nil
    }

    private mutating func enter() -> ScanOrder? {
        guard phase == .before || phase == .between else { return nil }
        if look(phase == .between ? .next : .search).isOn { return begin(isFirst: phase == .before) }
        isPressed = true
        return nil
    }

    /// The button was on, so all of this reads; if not, nothing starts.
    private mutating func begin(isFirst: Bool) -> ScanOrder? {
        guard let rule = try? fields.scanRule(locale: locale), let area = try? fields.area() else { return nil }
        let step = area.ending == nil ? fields.step : nil
        lastNumber += 1
        (news, isPressed) = (nil, false)
        phase = .searching(ScanSearch(number: lastNumber, isFirst: isFirst))
        return isFirst ? .first(number: lastNumber, rule: rule, step: step, area: area)
            : .next(number: lastNumber, rule: rule, step: step, area: area)
    }

    private mutating func startOver() {
        guard let held else { return }
        lastNumber += 1
        kept = Kept(number: lastNumber, held: held, fields: fields, news: news)
        self.held = nil
        (phase, news, isPressed) = (.before, .newSearch, false)
    }

    private mutating func undo() -> ScanOrder? {
        isPressed = false
        if let kept {
            (phase, held, fields, news) = (.between, kept.held, kept.fields, kept.news)
            self.kept = nil
            return nil
        }
        guard let before = held?.before else { return nil }
        (held, news) = (Held(found: before), .wentBack)
        return .undo
    }

    private mutating func finish(_ search: ScanSearch, _ outcome: ScanOutcome) -> ScanOrder? {
        switch outcome {
        case .stopped(.targetGone):
            return program(.ended)
        case .stopped(let why):
            focusTurn += 1
            return goBack(.stopped(why))
        case .done(let found):
            focusTurn += 1
            held = Held(found: found, before: search.isFirst ? nil : held?.found)
            // A first search that is done frees the search before it.
            kept = nil
            (phase, news) = (.between, .found(fields.rule, isNot: fields.isNot, isFirst: search.isFirst))
            return nil
        }
    }

    /// The search came to nothing: what was held before it is still held.
    private mutating func goBack(_ why: News) -> ScanOrder? {
        (phase, news) = (held == nil ? .before : .between, why)
        guard kept?.isFinal == true else { return nil }
        kept = nil
        return .forget
    }
}

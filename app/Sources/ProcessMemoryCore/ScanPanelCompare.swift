import Foundation

/// #3458: what a next search compares with, as a person chooses it.
public enum ScanBase: Equatable, Sendable {
    case last, first
    /// A finished search between these two, by its number.
    case number(Int)
}

/// #3458: a finished search that can be compared with. The engine counts them as the panel does, so both mean the same by a number.
struct ScanKept: Equatable, Sendable {
    let number: Int
    let rule: RuleKind, isNot: Bool
    /// When it was done; of a repeated one, its last run.
    var time: Date?
    let sought: ScanSought?
}

/// #3458: why a repeated search would find the same again and again.
public enum ScanStill: Sendable { case whileSearching, paused }

struct ScanCompared: Equatable, Sendable {
    var base = ScanBase.last
    /// The choice of the last search, for `undo`.
    var before = ScanBase.last
    /// The present one last.
    var kept: [ScanKept] = []
    var first = 0
    /// There was no more room for it. Said beside the choice.
    var isFirstGone = false, isChosenGone = false

    /// The search that is meant. Nil: the last one.
    func meant(_ base: ScanBase) -> ScanKept? {
        switch base {
        case .last: nil
        case .first: kept.first { $0.number == first }
        case .number(let number): kept.first { $0.number == number }
        }
    }

    /// In the order of the list.
    var bases: [ScanBase] {
        let between = kept.dropLast().filter { $0.number != first }.map { ScanBase.number($0.number) }
        return [.last] + (meant(.first) == nil ? [] : [.first]) + between
    }

    mutating func undo() {
        _ = kept.popLast()
        (base, before) = (bases.contains(before) ? before : .last, .last)
    }

    mutating func forget(_ numbers: [Int]) {
        let had = meant(base)?.number
        if numbers.contains(first) { isFirstGone = true }
        kept.removeAll { numbers.contains($0.number) }
        guard let had, numbers.contains(had) else { return }
        (base, isChosenGone) = (.last, true)
    }
}

extension ScanPanel {
    /// What the next search can compare with, in the order of the list.
    public var bases: [ScanBase] { compared.bases }
    public var base: ScanBase { compared.base }
    /// The number the engine knows it by; 0: the last search. The old values shown are of this one too.
    public var baseNumber: Int { compared.meant(compared.base)?.number ?? 0 }
    /// How the hits of that search are to be read.
    public var baseSought: ScanSought? { (compared.meant(compared.base) ?? compared.kept.last)?.sought }

    /// Each run of it is over, and it goes on.
    public var isRepeating: Bool { if case .searching(let search) = phase { search.repeats } else { false } }

    var needsOld: Bool { fields.rule.needsOldBytes || fields.isPercent || fields.asksBefore }

    /// "Last search", "First search", "3: Went up, 12:04".
    public func title(_ base: ScanBase) -> String {
        switch base {
        case .last: return "Last search"
        case .first: return "First search"
        case .number:
            guard let one = compared.meant(base) else { return "" }
            let rule = (one.isNot ? "Not: " : "") + ScanWords.name(one.rule, shape: fields.shape, isPercent: false)
            let time = one.time.map { ", " + $0.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)) } ?? ""
            return "\(ScanWords.number(one.number - compared.first + 1, locale)): \(rule)\(time)"
        }
    }

    /// Beside the choice, also when it is grey.
    var baseNote: ScanNote? {
        guard phase == .between else { return nil }
        if compared.isChosenGone { return ScanNote(text: "There was no more room for the search you chose. The next one compares with the last search.", offer: nil) }
        return compared.isFirstGone ? ScanNote(text: "There was no more room for the first search, so it is not kept any more.", offer: nil) : nil
    }

    /// A search has a result: a new step, or the first run of a repeated one.
    mutating func land(_ search: ScanSearch, _ found: Int) {
        held = Held(found: found, before: search.isFirst ? nil : held?.found)
        finished += 1
        let sought = search.sought ?? (search.isFirst ? nil : compared.kept.last?.sought)
        if search.isFirst {
            (compared, repeats) = (ScanCompared(), false)
            compared.first = finished
        } else {
            compared.before = compared.base
        }
        compared.kept.append(ScanKept(number: finished, rule: fields.rule, isNot: fields.isNot, time: moment, sought: sought))
    }

    /// The same step once more.
    mutating func landAgain(_ found: Int) {
        held?.found = found
        if let last = compared.kept.indices.last { compared.kept[last].time = moment }
    }
}

extension ScanWords {
    static func still(_ why: ScanStill) -> String {
        switch why {
        case .whileSearching: "The program stands still while Prosper searches, so nothing would change. Turn off Pause while searching first."
        case .paused: "The program is paused, so nothing would change. Let it go on first."
        }
    }
}

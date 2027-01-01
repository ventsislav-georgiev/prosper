import Foundation

public enum ScanControl: CaseIterable, Sendable {
    /// First Search or New Search, by state.
    case search
    case next, undo, cancel
    case value, secondValue, hex, rule
    /// Turn the rule round; read the values as percent; small and capital letters are the same. There only where they
    /// mean something.
    case not, percent, ignoreCase
    case kind, sign, step
    case start, end
    /// The preset for both: empty.
    case allMemory
    /// How a decimal is compared with what was typed.
    case rounding
    /// The last digits of the addresses, in place of the step.
    case ending
    /// Kinds of pages, and the two presets for them.
    case writable, executable, copied, usualPages, allPages
    /// #3570: of these only the pages that the program has changed.
    case changedOnly
    /// #3447: bits typed as a number, and how many bits it has.
    case asNumber, bitCount
    /// Several values: the lines, their order, the bytes they all stand in, and what the first place is a multiple of.
    case table, order, stretch, spacing
    /// #3458: which search the next one compares with, and the tick to go on until it is stopped.
    case base, repeats
}

public enum ScanKey: String, Sendable {
    case enter = "\u{21A9}"
    case escape = "\u{238B}"
    /// With Option, so Command-Z stays with the text in the field.
    case optionCommandZ = "\u{2325}\u{2318}Z"
    case optionCommandN = "\u{2325}\u{2318}N"
}

/// How one control stands now.
public struct ScanLook: Equatable, Sendable {
    public let isThere: Bool
    public let isOn: Bool
    /// Why it is grey: the tooltip, and the hint for VoiceOver. Nil when it is on or not there.
    public let reason: String?
    public let title: String
    /// What VoiceOver calls it.
    public let voice: String
    public let key: ScanKey?
}

/// What stands beside a field.
public struct ScanNote: Equatable, Sendable {
    public let text: String
    /// Words of the button that sends `takeOffer`; nil when there is no way out in one press.
    public let offer: String?
}

extension ScanPanel {
    private enum Standing {
        case on, hidden
        case grey(String)
    }

    public func look(_ control: ScanControl) -> ScanLook {
        let standing = standing(control)
        let words = control == .cancel && isRepeating ? (title: "Stop", voice: "Stop repeating")
            : control == .value && fields.rule == .formula ? (title: "Formula", voice: "Formula to search by")
            : ScanWords.name(control, isNew: held != nil, takesBackNew: kept != nil && phase == .before)
        var (isThere, isOn, reason) = (true, true, String?.none)
        switch standing {
        case .on: break
        case .hidden: (isThere, isOn) = (false, false)
        case .grey(let why): (isOn, reason) = (false, why)
        }
        return ScanLook(isThere: isThere, isOn: isOn, reason: reason, title: words.title, voice: words.voice,
                        key: key(control))
    }

    private func key(_ control: ScanControl) -> ScanKey? {
        switch control {
        case .search: held == nil ? .enter : .optionCommandN
        case .next: held == nil ? nil : .enter
        case .undo: .optionCommandZ
        case .cancel: .escape
        case .value, .secondValue, .hex, .rule, .not, .percent, .ignoreCase, .kind, .sign, .step, .start, .end, .allMemory,
             .rounding, .ending, .writable, .executable, .copied, .changedOnly, .usualPages, .allPages,
             .asNumber, .bitCount, .table, .order, .stretch, .spacing, .base, .repeats: nil
        }
    }

    /// #3447: why a control that the kinds with one number type have is of no use to this one. It stands there, grey.
    private func cannot(_ control: ScanControl) -> String? {
        if let own = fields.own {
            // #3589
            switch control {
            case .hex where fields.rule.typedValues > 0: return OwnTypeWords.notHex
            case .percent where fields.rule.takesPercent && isNext: return OwnTypeWords.notPercent
            case .sign where !own.type.isDecimal: return OwnTypeWords.hasSign
            default: return nil
            }
        }
        return switch (fields.shape, control) {
        case (.allNumbers, .not), (.bits, .not), (.together, .not):
            fields.rule.takesNot && !isNext ? "The first search looks for what fits. Not works from the next search on." : nil
        case (.allNumbers, .step): "Each type is looked for at multiples of its own size."
        case (.bits, .step): "Bits are looked for at every byte."
        case (.together, .step): "The step beside the values says which places to look at."
        case (.allNumbers, .ending), (.bits, .ending), (.together, .ending):
            "Only a search for one type of number can look at the last digits of an address."
        case (.allNumbers, .hex): "Type 0x before a number in hex, such as 0x1F."
        case (.allNumbers, .sign): "All Numbers finds numbers with minus and without."
        default: nil
        }
    }

    private func standing(_ control: ScanControl) -> Standing {
        let cannot = cannot(control)
        // Not there at all, whatever the state.
        switch control {
        case _ where cannot != nil: break
        case .cancel:
            guard case .searching(let search) = phase else { return .hidden }
            return search.isStopping ? .grey("The search is being stopped.") : .on
        case .value where !fields.rule.isTyped, .secondValue where fields.rule.typedValues < 2,
             .hex where !fields.hasHex, .sign where fields.type.isDecimal || !fields.shape.isNumber,
             .step where fields.type.size == 1, .not where !fields.takesNot(isNext: isNext),
             .percent where !fields.takesPercent(isNext: isNext), .ignoreCase where fields.shape != .text || fields.rule != .exact,
             .rounding where !fields.hasDecimals, .ending where !fields.shape.isNumber,
             .asNumber where fields.shape != .bits || fields.rule.typedValues < 1,
             .bitCount where fields.shape != .bits || fields.rule.typedValues < 1 || !fields.asNumber,
             .table where !hasTable, .order where !hasTable, .stretch where !hasTable, .spacing where !hasTable:
            return .hidden
        default: break
        }
        switch phase {
        case .noProgram: return .grey("Choose a program first.")
        case .programRefused: return .grey("Prosper may not read this program. Choose another one.")
        case .programEnded: return .grey("The program has ended. Choose a program to search again.")
        case .searching(let search) where control == .repeats && search.repeats && !search.isStopping: return .on
        case .searching: return .grey("Wait until the search ends, or cancel it.")
        case .before: return cannot.map(Standing.grey) ?? standingBefore(control)
        case .between: return cannot.map(Standing.grey) ?? standingBetween(control)
        }
    }

    private var hasTable: Bool { fields.shape == .together && fields.rule.typedValues > 0 }

    private func standingBefore(_ control: ScanControl) -> Standing {
        switch control {
        case .search: (busy ?? missing).map(Standing.grey) ?? .on
        case .next, .base, .repeats: .grey("Do a first search before this.")
        case .undo: kept == nil ? .grey("There is nothing to go back to.") : .on
        case .step where fields.hasEnding: .grey("The last digits of the address say which places to look at.")
        case .rounding: rounding
        default: .on
        }
    }

    private func standingBetween(_ control: ScanControl) -> Standing {
        switch control {
        case .next:
            if held?.found == 0 { return .grey("There are no results left to search in.") }
            return (busy ?? missing).map(Standing.grey) ?? .on
        case .base:
            if needsOld { return .on }
            if fields.rule == .formula { return .grey("A formula without the word before looks only at the values of now.") }
            return .grey("\u{201C}\(ScanWords.name(fields.rule, shape: fields.shape, isPercent: false))\u{201D} looks only at the values of now.")
        case .repeats:
            if let still { return .grey(ScanWords.still(still)) }
            return held?.found == 0 ? .grey("There are no results left to search in.") : .on
        case .undo: return held?.before == nil ? .grey("There is no step to go back to.") : .on
        case .kind, .sign, .step, .start, .end, .allMemory, .ending, .writable, .executable, .copied, .changedOnly, .usualPages, .allPages,
             .spacing:
            return .grey("Start a new search to change this.")
        case .rounding: return rounding
        default: return .on
        }
    }

    private var rounding: Standing {
        if fields.takesRounding { return .on }
        return .grey(fields.isPercent ? "Percent is not rounded." : "\u{201C}\(ScanWords.name(fields.rule))\u{201D} does not round.")
    }

    /// The first thing that keeps a search from starting.
    private var missing: String? {
        for control in [ScanControl.value, .secondValue, .bitCount, .start, .end, .ending] {
            if let text = problem(control) { return text }
        }
        return nil
    }

    private func problem(_ control: ScanControl) -> String? {
        switch control {
        case .value, .secondValue:
            let field: RuleRefusal.Field = control == .value ? .first : .second
            return fields.fault(field, isFirst: !isNext, locale: locale).map {
                switch $0 {
                case .number(let why): ScanWords.refusal(why, type: fields.typedType, isHex: fields.isHex, locale: locale)
                case .percent(let why): ScanWords.percent(why)
                case .pattern(let why): ScanWords.pattern(why, fields.shape, locale: locale)
                case .bits(let why): ScanWords.bits(why, locale: locale)
                case .together(let why): ScanWords.together(why, place: place(of: why), locale: locale)
                case .formula(let why): ScanWords.formula(why, in: fields.formula, locale: locale)
                case .own(let why, let rule): OwnTypeWords.search(why, rule)
                }
            }
        case .start: return fields.startFault.map(ScanWords.address)
        case .end: return fields.endFault.map(ScanWords.address)
        case .ending: return fields.endingFault.map(ScanWords.ending)
        case .bitCount: return fields.countFault.map { ScanWords.bits($0, locale: locale) }
        default: return nil
        }
    }

    /// "Value 2" of the table or "Word 3" of a typed line, for where only one line of text is shown.
    private func place(of fault: TogetherFault) -> String? {
        if case .row(let id)? = fields.table.spot, let index = fields.table.rows.firstIndex(where: { $0.id == id }) {
            return "Value \(ScanWords.number(index + 1, locale))"
        }
        guard fields.table.spot == .line else { return nil }
        return fault.at.map { "Word \(ScanWords.number($0, locale))" }
    }

    /// #3447: what is wrong in this line of the table.
    public func note(row id: Int) -> ScanNote? { note(at: .row(id), .table) }

    private func note(at spot: ScanTable.Spot, _ control: ScanControl) -> ScanNote? {
        guard look(control).isOn, let fault = fields.table.fault, fields.table.spot == spot, isPressed || fault.reason != .empty else { return nil }
        return ScanNote(text: ScanWords.together(fault, place: spot == .line ? place(of: fault) : nil, locale: locale), offer: nil)
    }

    /// #3447: said before a search that finds nearly every byte. Nil when there is no such search to start.
    public var warning: String? {
        guard phase == .before, let few = fields.fewBits else { return nil }
        return ScanWords.fewBits(few)
    }

    /// #3447: what the next press looks through. `bytes`: of a first search, as last counted; nil: not known.
    /// `all`: of these kinds of pages, when only changed ones are looked at.
    public func amount(_ bytes: UInt64?, of all: UInt64? = nil) -> String? {
        switch phase {
        case .noProgram, .programRefused, .programEnded, .searching: nil
        case .before: ScanWords.amount(bytes, of: fields.pages.changedOnly ? all : nil, locale: locale)
        case .between: held.map { "The next search looks at \(ScanWords.count($0.found, locale: locale))." }
        }
    }

    /// What stands beside a field that can be typed in now. An empty value says nothing until Enter was pressed.
    public func note(_ control: ScanControl) -> ScanNote? {
        switch control {
        case .value where fields.shape == .together: return note(at: .line, control)
        case .stretch: return note(at: .stretch, control)
        case .spacing: return note(at: .spacing, control)
        case .base: return baseNote
        case .kind: return kindNote.map { ScanNote(text: $0, offer: nil) }
        default: break
        }
        guard look(control).isOn, let text = problem(control) else { return nil }
        let field: RuleRefusal.Field
        switch control {
        case .value: field = .first
        case .secondValue: field = .second
        default: return ScanNote(text: text, offer: nil)
        }
        if !isPressed, fields.fault(field, isFirst: !isNext, locale: locale)?.isEmpty == true { return nil }
        let offer = look(.kind).isOn ? fields.offer(field, locale: locale) : nil
        return ScanNote(text: text, offer: offer.map { "Use \(ScanWords.name($0))" })
    }

    /// #3496: what a formula can say, under its field. Nil with the other rules.
    public var help: String? { fields.rule == .formula ? ScanWords.formulaHelp(isFirst: !isNext) : nil }

    /// #3570: what such a search leaves out, under the switch while it is on.
    public var leftOut: String? { fields.pages.changedOnly && look(.changedOnly).isThere ? ScanWords.changedOnly : nil }

    /// The preset is shown as chosen.
    public var isAllMemory: Bool { (try? fields.range()) == .all }
    public var isUsualPages: Bool { fields.pages.withUnchanged == .usual }
    public var isAllPages: Bool { fields.pages.withUnchanged == .all }

    /// The line that says what goes on or what happened; nil when there is nothing to say.
    public var status: String? {
        switch phase {
        case .noProgram: return nil
        case .programRefused: return "macOS does not let Prosper read this program."
        case .programEnded: return "The program has ended, and its results are gone. What you typed is still here."
        case .searching(let search):
            if search.runs > 0, !search.isStopping, let held { return "Repeating until you press Stop: \(ScanWords.count(held.found, locale: locale))" }
            return ScanWords.progress(search, locale: locale)
        case .before, .between: break
        }
        switch news {
        case nil: return nil
        case .found(let rule, let isNot, let isFirst):
            guard let found = held?.found else { return nil }
            return ScanWords.found(found, rule: rule, isNot: isNot, isFirst: isFirst, shape: fields.shape, locale: locale)
        case .stopped(let why): return "\(ScanWords.stop(why, othersHold: othersHold, locale: locale)) \(left)"
        case .refused(let why): return "\(ScanWords.refusal(why)) \(left)"
        case .newSearch: return kept == nil ? nil : left
        case .wentBack: return "One step back. \(left)"
        }
    }

    /// What is left after something ended early.
    private var left: String {
        if let held { return "Your \(ScanWords.results(held.found, locale: locale)) still here." }
        if let kept { return "Undo brings back your \(ScanWords.count(kept.held.found, locale: locale))." }
        return "Nothing was kept."
    }
}

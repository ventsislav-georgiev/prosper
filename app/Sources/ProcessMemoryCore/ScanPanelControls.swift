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
        let words = ScanWords.name(control, isNew: held != nil, takesBackNew: kept != nil && phase == .before)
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
             .rounding, .ending, .writable, .executable, .copied, .usualPages, .allPages: nil
        }
    }

    private func standing(_ control: ScanControl) -> Standing {
        // Not there at all, whatever the state.
        switch control {
        case .cancel:
            guard case .searching(let search) = phase else { return .hidden }
            return search.isStopping ? .grey("The search is being stopped.") : .on
        case .value where fields.rule.typedValues < 1, .secondValue where fields.rule.typedValues < 2,
             .hex where !fields.hasHex, .sign where fields.type.isDecimal || !fields.shape.isNumber,
             .step where fields.type.size == 1, .not where !fields.takesNot(isNext: isNext),
             .percent where !fields.takesPercent(isNext: isNext), .ignoreCase where fields.shape != .text || fields.rule != .exact,
             .rounding where !fields.type.isDecimal, .ending where !fields.shape.isNumber:
            return .hidden
        default: break
        }
        switch phase {
        case .noProgram: return .grey("Choose a program first.")
        case .programRefused: return .grey("Prosper may not read this program. Choose another one.")
        case .programEnded: return .grey("The program has ended. Choose a program to search again.")
        case .searching: return .grey("Wait until the search ends, or cancel it.")
        case .before: return standingBefore(control)
        case .between: return standingBetween(control)
        }
    }

    private func standingBefore(_ control: ScanControl) -> Standing {
        switch control {
        case .search: missing.map(Standing.grey) ?? .on
        case .next: .grey("Do a first search before this.")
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
            return missing.map(Standing.grey) ?? .on
        case .undo: return held?.before == nil ? .grey("There is no step to go back to.") : .on
        case .kind, .sign, .step, .start, .end, .allMemory, .ending, .writable, .executable, .copied, .usualPages, .allPages:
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
        for control in [ScanControl.value, .secondValue, .start, .end, .ending] {
            if let text = problem(control) { return text }
        }
        return nil
    }

    private func problem(_ control: ScanControl) -> String? {
        switch control {
        case .value, .secondValue:
            let field: RuleRefusal.Field = control == .value ? .first : .second
            return fields.fault(field, locale: locale).map {
                switch $0 {
                case .number(let why): ScanWords.refusal(why, type: fields.type, isHex: fields.isHex, locale: locale)
                case .percent(let why): ScanWords.percent(why)
                case .pattern(let why): ScanWords.pattern(why, isText: fields.shape == .text, locale: locale)
                }
            }
        case .start: return fields.startFault.map(ScanWords.address)
        case .end: return fields.endFault.map(ScanWords.address)
        case .ending: return fields.endingFault.map(ScanWords.ending)
        default: return nil
        }
    }

    /// What stands beside a field that can be typed in now. An empty value says nothing until Enter was pressed.
    public func note(_ control: ScanControl) -> ScanNote? {
        guard look(control).isOn, let text = problem(control) else { return nil }
        let field: RuleRefusal.Field
        switch control {
        case .value: field = .first
        case .secondValue: field = .second
        default: return ScanNote(text: text, offer: nil)
        }
        if !isPressed, fields.fault(field, locale: locale)?.isEmpty == true { return nil }
        let offer = look(.kind).isOn ? fields.offer(field, locale: locale) : nil
        return ScanNote(text: text, offer: offer.map { "Use \(ScanWords.name($0))" })
    }

    /// The preset is shown as chosen.
    public var isAllMemory: Bool { (try? fields.range()) == .all }
    public var isUsualPages: Bool { fields.pages == .usual }
    public var isAllPages: Bool { fields.pages == .all }

    /// The line that says what goes on or what happened; nil when there is nothing to say.
    public var status: String? {
        switch phase {
        case .noProgram: return nil
        case .programRefused: return "macOS does not let Prosper read this program."
        case .programEnded: return "The program has ended, and its results are gone. What you typed is still here."
        case .searching(let search): return ScanWords.progress(search, locale: locale)
        case .before, .between: break
        }
        switch news {
        case nil: return nil
        case .found(let rule, let isNot, let isFirst):
            guard let found = held?.found else { return nil }
            return ScanWords.found(found, rule: rule, isNot: isNot, isFirst: isFirst, shape: fields.shape, locale: locale)
        case .stopped(let why): return "\(ScanWords.stop(why, locale: locale)) \(left)"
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

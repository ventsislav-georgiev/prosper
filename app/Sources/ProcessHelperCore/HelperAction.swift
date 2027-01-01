import ProtectedPrograms

/// #3648: what the helper may be asked to do to a program, by an administrator's yes to this very request. Only the kinds and
/// their values; nothing here does any of it.
package enum HelperAction: Sendable, Equatable {
    case end
    case forceEnd
    /// 0, as macOS starts a program, to 20, the last in line.
    case priority(Int32)
    case background(Bool)

    package enum Kind: UInt32, Sendable, CaseIterable { case end = 1, forceEnd, priority, background }

    /// The group's bit, beside HelperCall.reads. The service does not offer it yet.
    package static let group: UInt32 = 2

    /// From the numbers a caller sent. nil: refused as `unknownCall`. A value is never brought into its limits, and a kind that
    /// takes none takes 0 only.
    package init?(kind: UInt32, value: UInt64) {
        switch Kind(rawValue: kind) {
        case .end where value == 0: self = .end
        case .forceEnd where value == 0: self = .forceEnd
        case .priority where value <= 20: self = .priority(Int32(value))
        case .background where value <= 1: self = .background(value == 1)
        default: return nil
        }
    }

    package var kind: Kind {
        switch self {
        case .end: .end
        case .forceEnd: .forceEnd
        case .priority: .priority
        case .background: .background
        }
    }

    package var value: UInt64 {
        switch self {
        case .end, .forceEnd: 0
        case .priority(let value): UInt64(max(value, 0))
        case .background(let isOn): isOn ? 1 : 0
        }
    }

    var asked: ActionVerdict.Action {
        switch self {
        case .end: .end
        case .forceEnd: .forceEnd
        case .priority: .priority
        case .background: .background
        }
    }
}

extension HelperResult {
    /// What the caller hears of a verdict when a program is added. nil: it may be added.
    init?(_ verdict: ActionVerdict) {
        switch verdict {
        case .may: return nil
        case .never(.unreadable), .never(.replaced), .never(.changed), .never(.protectorsUnknown): self = .unreadable
        case .never(.core), .never(.prosper), .never(.liveSession), .never(.security), .never(.keys), .never(.system), .never(.systemEndOnly):
            self = .notAllowed
        }
    }
}

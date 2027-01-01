import ProtectedPrograms

/// #3648: what the helper may be asked to do to a program, by an administrator's yes to this very request. Only the kinds and
/// their values; nothing here does any of it.
package enum HelperAction: Sendable, Equatable {
    case end
    case forceEnd
    /// 0, as macOS starts a program, to 20, the last in line.
    case priority(Int32)
    case background(Bool)
    /// #3677: clears this Mac's memory caches. The one kind without a program.
    case purge
    /// #3678: the connection with this id of the kernel's; of one program.
    case close(UInt64)
    /// #3679: of one job of the whole Mac, named by HelperActCall.addJob.
    case job(HelperJobAct)

    package enum Kind: UInt32, Sendable, CaseIterable { case end = 1, forceEnd, priority, background, purge, close, job }

    /// The group's bit, beside HelperCall.reads. Its calls are HelperActCall.
    package static let group: UInt32 = 2

    /// From the numbers a caller sent. nil: refused as `unknownCall`. A value is never brought into its limits, and a kind that
    /// takes none takes 0 only.
    package init?(kind: UInt32, value: UInt64) {
        switch Kind(rawValue: kind) {
        case .end where value == 0: self = .end
        case .forceEnd where value == 0: self = .forceEnd
        case .priority where value <= 20: self = .priority(Int32(value))
        case .background where value <= 1: self = .background(value == 1)
        case .purge where value == 0: self = .purge
        case .close where value != 0: self = .close(value)
        case .job:
            guard let number = UInt32(exactly: value), let act = HelperJobAct(rawValue: number) else { return nil }
            self = .job(act)
        default: return nil
        }
    }

    package var kind: Kind {
        switch self {
        case .end: .end
        case .forceEnd: .forceEnd
        case .priority: .priority
        case .background: .background
        case .purge: .purge
        case .close: .close
        case .job: .job
        }
    }

    package var takesPrograms: Bool { self != .purge }

    package var value: UInt64 {
        switch self {
        case .end, .forceEnd, .purge: 0
        case .priority(let value): UInt64(max(value, 0))
        case .background(let isOn): isOn ? 1 : 0
        case .close(let id): id
        case .job(let act): UInt64(act.rawValue)
        }
    }

    /// How many programs one request may have.
    package var mostPrograms: Int { kind == .close ? 1 : HelperGrants.mostPrograms }

    var asked: ActionVerdict.Action {
        switch self {
        case .end: .end
        case .forceEnd: .forceEnd
        case .priority: .priority
        case .background: .background
        // Who may be ended may lose one connection: that is less.
        case .close: .end
        case .purge: .forceEnd      // never asked: no program is added to it
        case .job(let act): act.asked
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

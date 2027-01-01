import Foundation

/// #3310: the 32 bytes by which a program hands an AuthorizationRef to another one, as four numbers in this Mac's own byte order.
/// They say in whose window session macOS asks; they prove nothing. Never logged.
package struct HelperForm: Sendable, Hashable {
    package static let size = 32
    package let first: UInt64, second: UInt64, third: UInt64, fourth: UInt64

    package init(_ first: UInt64, _ second: UInt64, _ third: UInt64, _ fourth: UInt64) {
        (self.first, self.second, self.third, self.fourth) = (first, second, third, fourth)
    }

    /// nil: not 32 bytes.
    package init?(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count == Self.size else { return nil }
        func number(_ at: Int) -> UInt64 { bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self) }
        self.init(number(0), number(8), number(16), number(24))
    }

    /// false: there is not room for exactly 32 bytes.
    package func copy(into bytes: UnsafeMutableRawBufferPointer) -> Bool {
        guard bytes.count == Self.size else { return false }
        for (at, number) in [first, second, third, fourth].enumerated() {
            bytes.storeBytes(of: number, toByteOffset: at * 8, as: UInt64.self)
        }
        return true
    }
}

/// What came of asking macOS for an administrator.
package enum HelperSaid: Sendable, Equatable {
    case yes, no
    /// What macOS keeps as the rule of our right is not our rule; nobody was asked.
    case notOurRule
    /// macOS' own number.
    case failed(Int32)
}

/// #3310: when an administrator may be asked for: one dialog at a time in the whole helper, a pause after three refusals in a row,
/// and no form twice among the last 256. Times as in HelperGate. Not thread-safe, as HelperGate.
package struct HelperQuestions: Sendable {
    /// Nanoseconds. A later yes counts for nothing.
    package static let patience: UInt64 = 120_000_000_000
    static let pause: UInt64 = 60_000_000_000
    static let mostRefusals = 3, mostForms = 256

    /// #3662: the last ones asked with, the oldest first. An older one could only bring up one more dialog, so it is given back.
    private var forms: Set<HelperForm> = [], order: [HelperForm] = []
    private var isAsking = false
    private var refusals = 0
    private var lastRefusal: UInt64 = 0

    package init() {}

    /// nil: ask, and tell `ended` when macOS has answered, however late. #3654: a form is noted only when it is asked with; `busy` uses
    /// none up, and it may come again.
    package mutating func begin(_ form: HelperForm, now: UInt64) -> HelperResult? {
        guard !forms.contains(form) else { return .notAllowed }
        guard !isAsking else { return .busy }
        if refusals >= Self.mostRefusals, now < lastRefusal || now - lastRefusal < Self.pause { return .busy }
        forms.insert(form)
        order.append(form)
        if order.count > Self.mostForms { forms.remove(order.removeFirst()) }
        isAsking = true
        return nil
    }

    /// `said` nil: nobody was asked. A refusal counts also when it came too late: somebody was bothered. A failure is neither.
    package mutating func ended(_ said: HelperSaid?, now: UInt64) {
        isAsking = false
        switch said {
        case .yes: refusals = 0
        case .no: (refusals, lastRefusal) = (min(refusals + 1, Self.mostRefusals), now)
        case .notOurRule, .failed, nil: break
        }
    }

    /// Whether a yes that comes now is in time.
    package static func isInTime(since: UInt64, now: UInt64, patience: UInt64) -> Bool { now >= since && now - since < patience }
}

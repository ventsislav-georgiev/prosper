import Foundation

/// #3662: the calls of the group "act": one request for an action on programs, from its first number to its end. As in HelperCall
/// only numbers cross the border: a program is its ref, never a name.
package enum HelperActCall: Sendable, Equatable {
    case begin(HelperAction)
    case add(UInt64, ProcessRef)
    case approve(UInt64, HelperForm)
    case perform(UInt64)
    case withdraw(UInt64)
    /// #3679: the one job of a request of the kind job, with no program beside it.
    case addJob(UInt64, HelperJobKey)

    package enum Name: UInt32, Sendable, CaseIterable { case begin = 1, add, approve, perform, withdraw, addJob }

    /// The most values a call has: approve, the request and the form; addJob, the request and the key.
    package static let mostValues = 5

    /// From the numbers a caller sent. nil: refused as `unknownCall`, as HelperCall refuses.
    package init?(groups: UInt32, number: UInt32, values: [UInt64]) {
        guard groups == HelperAction.group, let name = Name(rawValue: number) else { return nil }
        switch name {
        case .begin:
            guard values.count == 2, let kind = UInt32(exactly: values[0]), let action = HelperAction(kind: kind, value: values[1]) else { return nil }
            self = .begin(action)
        case .add:
            guard values.count == 4, let pid = Int32(exactly: values[1]), let version = UInt32(exactly: values[3]) else { return nil }
            self = .add(values[0], ProcessRef(pid: pid, uniqueID: values[2], pidVersion: Int32(bitPattern: version)))
        case .approve:
            guard values.count == 5 else { return nil }
            self = .approve(values[0], HelperForm(values[1], values[2], values[3], values[4]))
        case .addJob:
            guard values.count == 5 else { return nil }
            self = .addJob(values[0], HelperJobKey(values[1], values[2], values[3], values[4]))
        case .perform, .withdraw:
            guard values.count == 1 else { return nil }
            self = name == .perform ? .perform(values[0]) : .withdraw(values[0])
        }
    }

    package var name: Name {
        switch self {
        case .begin: .begin
        case .add: .add
        case .approve: .approve
        case .perform: .perform
        case .withdraw: .withdraw
        case .addJob: .addJob
        }
    }

    /// What the app sends for this call. A negative pid goes as 0, which the helper refuses.
    package var values: [UInt64] {
        switch self {
        case .begin(let action): [UInt64(action.kind.rawValue), action.value]
        case .add(let request, let ref): [request, UInt64(max(ref.pid, 0)), ref.uniqueID, UInt64(UInt32(bitPattern: ref.pidVersion))]
        case .approve(let request, let form): [request, form.first, form.second, form.third, form.fourth]
        case .perform(let request), .withdraw(let request): [request]
        case .addJob(let request, let key): [request, key.first, key.second, key.third, key.fourth]
        }
    }
}

/// #3662: the two answers of the group that carry data, as a HelperFrame: the number of a new request (one entry of 8 bytes) and
/// what happened to each program, in the order in which they were added (4 bytes each, a HelperResult).
package enum HelperActAnswer {
    package static let limits = HelperLimits(entries: HelperGrants.mostPrograms, bytes: 128, gap: 0)

    package static func data(request: UInt64) -> Data { frame([request.littleEndian]) }
    package static func data(_ results: [HelperResult]) -> Data { frame(results.map(\.rawValue.littleEndian)) }

    /// nil: it is no such answer.
    package static func request(_ data: Data) -> UInt64? {
        guard let numbers = numbers(data, UInt64(0)), numbers.count == 1 else { return nil }
        return numbers.first.map(UInt64.init(littleEndian:))
    }
    /// nil: it is no such answer, or a number in it is no result.
    package static func results(_ data: Data) -> [HelperResult]? {
        guard let numbers = numbers(data, Int32(0)) else { return nil }
        let results = numbers.compactMap { HelperResult(rawValue: Int32(littleEndian: $0)) }
        return results.count == numbers.count ? results : nil
    }

    /// #3679: of a job: what was done, and what the list says then. 0: nothing to say.
    package static func data(_ result: HelperResult, _ outcome: HelperJobOutcome?) -> Data {
        frame([result.rawValue.littleEndian, (outcome?.rawValue ?? 0).littleEndian])
    }
    /// Beside `jobRefused`.
    package static func data(_ why: HelperJobRefusal) -> Data { frame([why.number.littleEndian]) }
    /// nil: it is no such answer.
    package static func job(_ data: Data) -> (HelperResult, HelperJobOutcome?)? {
        guard let numbers = numbers(data, Int32(0))?.map(Int32.init(littleEndian:)), numbers.count == 2, let first = numbers.first, let last = numbers.last,
              let result = HelperResult(rawValue: first) else { return nil }
        let outcome = HelperJobOutcome(rawValue: last)
        return outcome == nil && last != 0 ? nil : (result, outcome)
    }
    package static func refusal(_ data: Data) -> HelperJobRefusal? {
        guard let numbers = numbers(data, Int32(0)), numbers.count == 1 else { return nil }
        return numbers.first.flatMap { HelperJobRefusal(number: Int32(littleEndian: $0)) }
    }

    private static func frame<Number: FixedWidthInteger>(_ numbers: [Number]) -> Data {
        var frame = HelperFrame.Writer(limits)
        for number in numbers { _ = withUnsafeBytes(of: number) { frame.add($0) } }
        return frame.data
    }
    private static func numbers<Number: FixedWidthInteger>(_ data: Data, _ kind: Number) -> [Number]? {
        guard let answer = HelperFrame.read(data, limits), !answer.isCut,
              answer.entries.allSatisfy({ $0.count == MemoryLayout<Number>.size }) else { return nil }
        return answer.entries.map { entry in entry.withUnsafeBytes { $0.loadUnaligned(as: Number.self) } }
    }
}

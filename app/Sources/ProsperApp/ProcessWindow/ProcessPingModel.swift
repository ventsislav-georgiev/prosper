import Foundation
import StatsCore

/// #3180: counted here and not taken from `NetPing`, which begins anew at each start: they go on after a pause.
struct ProcessPingNumbers: Equatable {
    static let none = "\u{2013}"
    struct Line: Equatable { let title: String, text: String, hint: String }

    /// The last `NetPing.keeps`, oldest first.
    private(set) var kept: [NetPingOutcome] = []
    /// Of all since the window opened.
    private(set) var sent = 0, lost = 0, fromOtherAddress = 0, withWrongContent = 0

    mutating func add(_ outcome: NetPingOutcome) {
        kept.append(outcome)
        if kept.count > NetPing.keeps { kept.removeFirst(kept.count - NetPing.keeps) }
        sent += 1
        switch outcome {
        case .answered: break
        case .lost, .unreachable: lost += 1
        case .otherAddress: fromOtherAddress += 1
        case .wrongContent: withWrongContent += 1
        }
    }

    /// Only right answers have a time that counts.
    private var times: [Double] { kept.compactMap { if case .answered(let ms) = $0 { ms } else { nil } } }
    var minimum: Double? { times.min() }
    var maximum: Double? { times.max() }
    var average: Double? { Self.average(times) }
    var deviation: Double? {
        let times = times
        return Self.average(times).flatMap { middle in Self.average(times.map { ($0 - middle) * ($0 - middle) }) }?.squareRoot()
    }
    private static func average(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }

    /// In the columns of the window.
    var columns: [[Line]] {
        func time(_ title: String, _ value: Double?, _ hint: String) -> Line {
            Line(title: title, text: value.map(ProcessGraphUnit.milliseconds.text) ?? Self.none, hint: hint + ", over the last \(NetPing.keeps) pings")
        }
        let share = sent == 0 ? 0 : Double(lost) / Double(sent) * 100
        let part = lost == 0 ? "0%" : String(format: "%.1f%%", share)
        var bad: [Line] = []
        if fromOtherAddress > 0 { bad.append(Line(title: "Other address", text: fromOtherAddress.formatted(), hint: "Answers that came from another address")) }
        if withWrongContent > 0 { bad.append(Line(title: "Wrong content", text: withWrongContent.formatted(), hint: "Answers that did not bring back what was sent")) }
        return [
            [time("Average", average, "The usual time for an answer"), time("Minimum", minimum, "The shortest time"), time("Maximum", maximum, "The longest time")],
            [Line(title: "Pings sent", text: sent.formatted(), hint: "Since this window opened"),
             Line(title: "Pings lost", text: sent == 0 ? Self.none : "\(lost.formatted()) (\(part))", hint: "Without an answer, since this window opened"),
             time("Deviation", deviation, "How far the times are from the average")],
        ] + (bad.isEmpty ? [] : [bad])
    }
}

/// #3180: one address that is pinged while its window is open.
@MainActor
final class ProcessPingModel: ObservableObject, ProcessAddressModel {
    enum State: Equatable {
        case running, paused
        /// It ended by itself.
        case failed(NetProbeError)
    }

    static func key(_ found: NetFound) -> NetAddress { found.used }
    let found: NetFound
    @Published private(set) var state = State.paused
    @Published private(set) var numbers = ProcessPingNumbers()
    @Published private(set) var graph = ProcessGraphData(title: "Time for an answer", first: .init(name: "Answer", color: .cpuUser), unit: .milliseconds, scale: .peak(floor: 200),
                                                         lost: .lost)
    private let ping: (NetAddress, @escaping @MainActor (NetPing.Event) -> Void) -> () -> Void, now: () -> Date
    private var end: (() -> Void)?
    private var isStopped = false

    init(_ found: NetFound, ping: @escaping (NetAddress, @escaping @MainActor (NetPing.Event) -> Void) -> () -> Void, now: @escaping () -> Date = Date.init) {
        (self.found, self.ping, self.now) = (found, ping, now)
    }

    /// "example.com (192.0.2.10)"
    var whom: String { found.whom }
    var title: String { "Ping \(found.name ?? found.used.text)" }

    // MARK: start and stop

    /// Also after a pause and after a failure; the numbers go on.
    func start() {
        guard !isStopped, state != .running else { return }
        state = .running
        end = ping(found.used) { [weak self] in self?.take($0) }
    }
    /// The ping under way is dropped and counts nowhere.
    func pause() {
        guard state == .running else { return }
        rest()
        state = .paused
    }
    func turn() { if state == .running { pause() } else { start() } }

    /// The window is closed.
    func stop() {
        isStopped = true
        rest()
    }
    private func rest() {
        end?()
        end = nil
    }

    private func take(_ event: NetPing.Event) {
        guard !isStopped, state == .running else { return }
        switch event {
        case .failed(let why):
            rest()
            state = .failed(why)
        case .ping(let update):
            numbers.add(update.outcome)
            graph = graph(with: update.outcome)
        }
    }

    // MARK: what is shown

    private func graph(with outcome: NetPingOutcome) -> ProcessGraphData {
        var graph = graph, sample = ProcessGraphSample(time: now())
        graph.cornerSaysWhy = false         // it is the graph of the ping before
        switch outcome {
        case .answered(let ms): (sample.first, graph.corner) = (ms, graph.unit.text(ms))
        case .otherAddress(_, let ms), .wrongContent(let ms): (sample.first, sample.note, graph.corner) = (ms, Self.sentence(outcome), graph.unit.text(ms))
        case .lost:
            // It is known a second after it was sent.
            sample = ProcessGraphSample(time: sample.time.addingTimeInterval(-1), lost: Self.sentence(outcome))
            graph.say(why: "No answer")
        case .unreachable:
            sample.lost = Self.sentence(outcome)
            graph.say(why: "Unreachable")
        }
        graph.samples = Array((graph.samples + [sample]).suffix(NetPing.keeps))
        graph.newest = numbers.sent
        return graph
    }

    /// nil: a right answer.
    static func sentence(_ outcome: NetPingOutcome) -> String? {
        switch outcome {
        case .answered: nil
        case .lost: "No answer within a second."
        case .unreachable(let by, let why): NetProbeError.unreachable(by: by, why).sentence
        case .otherAddress(let other, _): "\(other.text) answered instead."
        case .wrongContent: "The answer did not bring back what was sent."
        }
    }

    /// How it stands now.
    var status: String {
        switch state {
        case .paused: "Paused."
        case .failed(let why): "It has ended. \(why.sentence)"
        case .running: numbers.kept.last.map { Self.sentence($0) ?? "It answers." } ?? "Waiting for the first answer."
        }
    }

    var text: String { ([whom] + numbers.columns.joined().map { "\($0.title): \($0.text)" }).joined(separator: "\n") }
    func copy() {
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(text, forType: .string)
    }
}

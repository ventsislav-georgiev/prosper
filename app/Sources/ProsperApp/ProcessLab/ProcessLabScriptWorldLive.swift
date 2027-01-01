import Combine
import Foundation
import ProcessMemoryCore
import StatsCore

/// #3545: the open program of one window of Process Lab, for one runner. It holds neither the window nor its session.
@MainActor
final class ProcessLabScriptLab: ProcessLabScriptWorld {
    private weak var lab: ProcessLabModel?
    let desk: ProcessLabScriptDesk
    var onEnd: () -> Void = {}
    private var watch: AnyCancellable?, asksNames = false

    init(_ lab: ProcessLabModel) {
        (self.lab, desk) = (lab, lab.scripts)
        // Told a moment before it stands there. Opening another program closes this one first, in the same call.
        watch = lab.session.$state.removeDuplicates().sink { [weak self] in if $0 != .open { self?.onEnd() } }
    }

    private var session: ProcessLabSession? { lab?.session }
    var hand: ProcessLabHand? { lab?.hand }
    /// #3611: another one for each run, which asks for it once.
    var seeker: (any ProcessLabScriptSeeker)? { ProcessLabScriptSeat(session) }
    var program: ProcessIdentity? { session.flatMap { $0.state == .open ? $0.program?.id : nil } }
    var programName: String { session?.program?.name ?? "" }

    /// The names are read only for who asks for them. The first question of a run does, until the run ends.
    private var names: ProcessLabOwnNames? {
        guard let own = lab?.own else { return nil }
        if !asksNames {
            asksNames = true
            own.scripts += 1
        }
        return own
    }
    func runEnded() {
        guard asksNames else { return }
        asksNames = false
        lab?.own.scripts -= 1
    }

    func isIntel() async -> Bool? { await names?.processor().map { $0 == .x86_64 } }
    func name(at address: UInt64) async -> String? { await names?.name(near: address) }

    func values(_ spots: [MemorySpot]) async -> ProcessLabScriptRead<[[UInt8]?]> { await patiently { await $0.read(spots) } }
    func regions(from: Int) async -> ProcessLabScriptRead<(map: MachMap, bytes: UInt64, count: Int)> { await patiently { await $0.regions(.all, from: from) } }

    /// While the windows have all places at the tool it asks again, for two seconds.
    private func patiently<Value: Sendable>(_ ask: (ProcessLabSession) async -> Result<Value, MemoryNo>?) async -> ProcessLabScriptRead<Value> {
        for _ in 0..<100 {
            guard let session else { return .gone }
            switch await ask(session) {
            case .success(let value)?: return .read(value)
            case nil, .failure(.over)?: return .gone
            case .failure(.busy)?:
                guard !Task.isCancelled else { return .gone }
                try? await Task.sleep(for: .milliseconds(20))
            case .failure(let no)?: return .not(no.words ?? MemoryNo.unreadable.words ?? "This cannot be read now.")
            }
        }
        return .not(MemoryNo.busy.words ?? "This cannot be read now.")
    }

    func libraries() -> [PlaceEntry]? { lab?.libraries?.entries }

    func address(_ text: String) async -> ProcessLabScriptFound<UInt64> {
        guard let own = names else { return .not(ProcessLabScriptWords.gone) }
        let wanted = ProcessLabFiles.Wanted()
        let answer = await withTaskCancellationHandler { await own.answer(text, readsAgain: true, wanted) } onCancel: { wanted.end() }
        if let absent = answer.absent { return .not("\u{201C}\(KeptTableWords.clean(ImageReadable.shown(absent.name)))\u{201D} is one of your names. \(own.words(absent.state) ?? "")") }
        if case .value(let address) = answer.result.outcome { return .found(address) }
        return .not(AddressWords.sentence(answer.result.outcome, locale: own.locale))
    }

    func list() -> KeptList { lab?.kept.list ?? KeptList() }
    func show(_ address: UInt64) -> String? { lab.map { $0.showInOpenBytes(address) } ?? ProcessLabScriptWords.noBytes }
}

extension ProcessLabScriptRunner {
    /// For the program that is open in this window, with all calls.
    static func live(_ lab: ProcessLabModel) -> ProcessLabScriptRunner {
        let world = ProcessLabScriptLab(lab)
        return ProcessLabScriptRunner(calls: ProcessLabScriptCall.basic + ProcessLabScriptCall.reading(world) + ProcessLabScriptCall.searching(world) + ProcessLabScriptCall.writing(world), world: world)
    }
}

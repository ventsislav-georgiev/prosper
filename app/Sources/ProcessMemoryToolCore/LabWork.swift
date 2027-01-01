import Foundation
import ProcessMemoryCore

/// #3053: the opened program: its memory and the searches in it (#3600: LabSets), one at a time. `answer` may wait for the target's memory, so it runs on a
/// queue of its own, one call after the other; `cancel` and `clear` come from any thread.
final class LabWork: @unchecked Sendable {   // `list` in `answer` only
    private let reader: MachReader
    /// #3600. Each search that runs holds it too, until it is over.
    let sets: LabSets
    /// #3467
    let map: LabMap
    /// #3478
    let paths: LabPaths
    /// #3514
    let texts: LabTexts
    /// #3615
    let starts: LabStarts
    private let source: PointerMapJob.Source
    private let onScanEnd: @Sendable (LabNews?) -> Void
    /// Of the last `regions` from 0 on.
    private var list = MachMap(regions: [], isWhole: false)
    /// Of the last `modules` from 0 on; nil: it gave none.
    private var modules: ProgramModuleReader.List?

    /// `onScanEnd`, on a thread of the scan, the map or the search for paths: how it ended; nil: the target is gone. Also what is no end
    /// (LabNews.isEnd): #3458 `repeated` after each run of a repeated search, and `forgot` when there was no more room for earlier ones;
    /// #3478 each question of the search for paths.
    init(_ reader: MachReader, settings: ScanSettings, mapSource: PointerMapJob.Source? = nil, pathLimits: PointerResultsWriter.Limits = .init(),
         textSource: MemoryTextsJob.Source? = nil, textLimits: MemoryTextsLimits = .init(), onBeside: @escaping @Sendable () -> Void = {}, onScanEnd: @escaping @Sendable (LabNews?) -> Void) {
        self.reader = reader
        sets = LabSets(LabSets.Source(pageSize: reader.pageSize, regions: { filter throws(ReadFault) in try reader.map(filter).regions.map(\.memory) },
                                      read: { address, buffer throws(ReadFault) in try reader.read(address, into: buffer) }), settings: settings, onBeside: onBeside)
        source = mapSource ?? PointerMapJob.Source(reader)
        map = LabMap(source, settings: settings)
        starts = LabStarts(settings)
        paths = LabPaths(settings, limits: pathLimits, starts: starts)
        texts = LabTexts(textSource ?? MemoryTextsJob.Source(reader), limits: textLimits)
        self.onScanEnd = onScanEnd
    }
    /// A tool that goes takes the search along.
    deinit { sets.clear() }

    /// What runs instead of a scan, which then does not begin.
    private var other: LabNo? { map.isRunning ? .mapRuns : paths.running ?? (texts.isRunning ? .textsRun : nil) }

    /// How far the scan, the map or the search for paths or texts is; nil: none runs.
    var telling: LabNews? { map.news ?? paths.news ?? texts.news ?? sets.telling }
    /// #3600: `set` 0: whatever runs. Else the search of this set, and nothing when another one runs.
    /// `isAgain`: the same one once more, behind the calls that came before it. It ends no taking, which may have been asked for after it.
    func cancel(set number: UInt32 = 0, isAgain: Bool = false) {
        sets.cancel(number)
        guard number == 0 else { return }
        map.cancel()
        paths.cancel(isAgain: isAgain)
        texts.stop(keeps: true)
    }
    func clear() {
        sets.clear()
        map.clear()
        paths.clear()
        starts.clear()
        texts.clear()
    }

    /// #3617: how many came so far.
    var cancels: Int { paths.cancels }

    /// Throws only `.targetGone`. `since`: `cancels` when the call came; nil: now.
    func answer(_ call: LabCall, since cancels: Int? = nil) throws(ReadFault) -> LabReply {
        switch call {
        case .regions(let filter, let from):
            do throws(ReadFault) {
                if from == 0 { list = try reader.map(filter) }
            } catch {
                if error == .targetGone { throw error }
                return .refused(.unreadable)
            }
            // The regions do not overlap, so the sum fits.
            let part = list.regions.dropFirst(Int(from)).prefix(LabWire.mostRegions)
            return .regions(LabRegions(count: UInt32(clamping: list.regions.count), bytes: list.regions.reduce(0) { $0 + $1.memory.size },
                                       isWhole: list.isWhole, regions: Array(part)))
        case .readMany(let pieces):
            var found: [[UInt8]?] = []
            for piece in pieces { found.append(try bytes(piece.address, Int(piece.count))) }
            return .pieces(found)
        case .scanStart(let rule, let step, let filter, let range, let ending, let number, let isSmall):
            // Before any other no: a number that was sent is used. After a no without a set Prosper takes a new one.
            let place = sets.first(number)
            if case .gone = place { return .refused(.setGone) }
            guard call.makesSense, let rule = Self.rule(rule) else { return .refused(.badRule) }
            if sets.isSearching { return .refused(.alreadyScanning) }   // before the filter: the running one may still ask for it
            if let other { return .refused(other) }
            let found: LabSets.One? = if case .there(let one) = place { one } else { sets.make(number, isSmall: isSmall) }
            guard let one = found else { return .refused(.tooManySets) }
            one.look(in: filter, range)
            let reply = start(one) { done throws(ScanRefusal) in try one.session.first(rule, step: step == 0 ? nil : Int(step), ending: ending, done: done) }
            if case .new = place, reply != .started { sets.drop(number) }
            return reply
        case .scanNext(let rule, let base, let repeats, let number):
            guard let rule = Self.rule(rule) else { return .refused(.badRule) }
            if let other { return .refused(other) }
            guard let one = sets[number] else { return .refused(.setGone) }
            if sets.isSearching { return .refused(.alreadyScanning) }
            let chosen = base == 0 ? nil : Int(base)
            let tell: @Sendable (ScanResult) -> Void = { [weak one, onScanEnd] result in
                Self.tellForgotten(one, onScanEnd)
                onScanEnd(.repeated(Self.hits(result), set: number))
            }
            return start(one) { done throws(ScanRefusal) in try one.session.next(rule, base: chosen, again: repeats ? tell : nil, done: done) }
        case .scanUndo(let number):
            guard let one = sets[number] else { return .refused(.setGone) }
            guard !sets.isSearching(one) else { return .refused(.alreadyScanning) }
            guard one.session.undo() else { return .refused(.nothingToUndo) }
            return .undone(Self.hits(one.session.result))
        case .dropSet(let number):
            sets.drop(number)
            return .forgotten
        case .forget(let number):
            guard let one = sets[number] else { return .forgotten }   // nothing is held: as ever no fault
            // Calls come one after the other, so no scan starts between these two lines. One that runs was asked for before
            // this call: its hits are not those meant.
            if sets.isSearching(one) { return .refused(.alreadyScanning) }
            one.session.clear()
            return .forgotten
        case .results(let from, let count, let base, let number):
            guard let one = sets[number] else { return .refused(.setGone) }
            guard let from = Int(exactly: from) else { return .results([]) }
            let places: [ScanPlace]
            do {
                guard case .success(let found) = try one.session.places(from: from, limit: Int(count), base: base == 0 ? nil : Int(base)) else { return .refused(.baseGone) }
                places = found
            } catch { return .refused(.file) }
            // As many whole rows as fit, and always one: it takes 2 KB at most. The caller goes on behind them.
            var rows: [LabRow] = [], room = LabWire.mostBytes
            for place in places {
                let row = LabRow(address: place.address, old: place.bytes, now: try now(place), form: place.form, detail: place.detail)
                room -= LabWire.size(row)
                guard room >= 0 else { break }
                rows.append(row)
            }
            return .results(rows)
        case .modulesStamp:
            return try listed { () throws(ProgramModuleFault) in .modulesStamp(try reader.modules.stamp()) }
        case .modules(let from):
            if from == 0 { modules = nil }
            return try listed { () throws(ProgramModuleFault) in
                if from == 0 { modules = try reader.modules.list() }
                return modules.map { .modules($0.page(from: Int(from))) } ?? .changing
            }
        case .mapStart(let wish):
            guard call.makesSense else { return .refused(.badStep) }
            if let other, other != .mapRuns { return .refused(other) }
            if sets.isSearching { return .refused(.alreadyScanning) }
            guard map.start(wish, onEnd: onScanEnd) else { return .refused(.mapRuns) }
            paths.dropRest()
            return .started
        case .pathsStart(let wish, let numbers):
            guard call.makesSense else { return .refused(.badPaths) }
            if sets.isSearching { return .refused(.alreadyScanning) }
            if let other { return .refused(other) }
            guard let made = map.made else { return .refused(.noMap) }
            guard let chosen = starts.chosen(numbers) else { return .refused(.noStart) }
            return paths.start(wish, on: made, comparing: chosen, onNews: onScanEnd) ? .started : .refused(paths.running ?? .pathsRun)
        case .pathsGoOn(let numbers):
            if sets.isSearching { return .refused(.alreadyScanning) }
            if let other { return .refused(other) }
            guard let made = map.made, paths.hasRest else { return .refused(.restGone) }
            guard let chosen = starts.chosen(numbers) else { return .refused(.noStart) }
            return paths.goOn(on: made, comparing: chosen, onNews: onScanEnd) ? .started : .refused(paths.running ?? .restGone)
        case .pathsAnswer(let number, let goOn):
            return paths.answer(number, goOn: goOn) ? .heard : .refused(.noLimit)
        case .paths(let from, let count, let size):
            return try paths.page(from: from, count: Int(count), bytes: Int(size)) { address, count throws(ReadFault) in try bytes(address, count) }
        case .textsStart(let wish):
            guard call.makesSense else { return .refused(.badTexts) }
            if sets.isSearching { return .refused(.alreadyScanning) }
            if let other, other != .textsRun { return .refused(other) }
            return texts.start(wish, onEnd: onScanEnd) ? .started : .refused(.textsGone)   // closed: no call comes here any more
        case .textsStop(let keeps):
            texts.stop(keeps: keeps)
            return .heard
        case .texts(let number, let from, let count):
            return try texts.page(number, from: from, count: Int(count)) { address, count throws(ReadFault) in try bytes(address, count) }
        case .handMap(let address):
            if map.isRunning { return .refused(.mapRuns) }
            guard let made = map.made else { return .refused(.noMap) }
            guard made.region(of: address) != nil else { return .refused(.notInMap) }
            return Self.handed { () throws(PointerHandFault) in try made.handed() }
        case .handPaths:
            if let no = paths.running { return .refused(no) }
            guard let found = paths.found else { return .refused(.noPaths) }
            return Self.handed { () throws(PointerHandFault) in try found.results.handed() }
        case .takeStart(let number, let address, let handed):
            guard handed.isRight else { return .refused(.cannotTake) }
            if let no = paths.running { return .refused(no) }   // its end would let go of this one too
            return try listed { () throws(ProgramModuleFault) in
                guard let program = try source.program() else { return .refused(.unreadable) }
                return starts.take(handed, as: number, address: address, for: program)
            }
        case .takePaths(let handed):
            guard handed.isRight else { return .refused(.cannotTake) }
            if let no = paths.running { return .refused(no) }
            return try listed { () throws(ProgramModuleFault) in try paths.take(handed, in: source, since: cancels) }
        case .checkPaths(let address):
            if sets.isSearching { return .refused(.alreadyScanning) }
            if let other { return .refused(other) }
            guard paths.found != nil else { return .refused(.noPaths) }
            // A broken pointer is 0, so paths through one would all "lead" there, and a wrong address would throw away every path.
            guard try source.isThere(address) else { return .refused(.notInMemory) }
            return paths.check(for: address, in: source, onNews: onScanEnd) ? .started : .refused(paths.running ?? .noPaths)
        case .letGoStarts(let restToo):
            paths.letGoOfStarts(restToo: restToo)
            return .forgotten
        case .askToChange, .takeBack, .change, .hold, .letGo, .pause, .goOn: return .refused(.onlyReading)   // LabServer's and LabHand's; none comes here
        }
    }

    /// Also why one is not given: what a person typed never leaves the tool (`hasOwnNames`).
    static func handed(_ open: () throws(PointerHandFault) -> PointerHandedFile) -> LabReply {
        guard let file = try? open(), let handed = LabHanded(file) else { return .refused(.cannotHand) }
        return .handed(handed)
    }

    private func listed(_ answer: () throws(ProgramModuleFault) -> LabReply) throws(ReadFault) -> LabReply {
        do throws(ProgramModuleFault) { return try answer() } catch {
            switch error {
            case .targetGone: throw .targetGone
            case .unreadable: return .refused(.unreadable)
            case .noList: return .refused(.noModuleList)
            case .tooMany: return .refused(.tooManyModules)
            }
        }
    }

    /// Several values have room between them: read in one go, at most as far as a line reaches, then cut out.
    private func now(_ place: ScanPlace) throws(ReadFault) -> [UInt8]? {
        guard case .parts(let parts)? = place.detail else { return try bytes(place.address, place.bytes.count) }
        let all = try bytes(place.address, parts.map { $0.distance + $0.count }.max() ?? 0)
        return all.map { all in parts.flatMap { all[$0.distance..<$0.distance + $0.count] } }
    }

    /// nil: a part of it cannot be read.
    private func bytes(_ address: UInt64, _ count: Int) throws(ReadFault) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count), fault: ReadFault?, got = 0
        bytes.withUnsafeMutableBytes { room in
            do throws(ReadFault) { got = try reader.read(address, into: room) } catch { fault = error }
        }
        if fault == .targetGone { throw .targetGone }
        return fault == nil && got == count ? bytes : nil
    }

    /// nil: its parts contradict each other, or ScanRule cannot read what was typed.
    private static func rule(_ rule: LabRule) -> ScanRule? {
        guard rule.makesSense else { return nil }
        switch rule.subject {
        case .number where rule.kind == .formula: return try? ScanRule(formula: rule.first, for: .number(rule.type))
        case .number:
            return try? ScanRule(rule.kind, type: rule.type, text: rule.first, secondText: rule.second, isNot: rule.isNot, isPercent: rule.isPercent,
                                 rounding: rule.rounding, locale: Locale(identifier: rule.locale))
        case .text: return try? ScanRule(rule.kind, searchText: rule.first, ignoresCase: rule.ignoresCase, isNot: rule.isNot)
        case .bytes: return try? ScanRule(rule.kind, searchBytes: rule.first, isNot: rule.isNot)
        case .allNumbers:
            return try? ScanRule(rule.kind, allNumbers: rule.first, secondText: rule.second, isNot: rule.isNot, isPercent: rule.isPercent,
                                 rounding: rule.rounding, locale: Locale(identifier: rule.locale))
        case .bits: return try? ScanRule(rule.kind, searchBits: rule.first, isNot: rule.isNot)
        case .together: return try? ScanRule(rule.kind, searchLine: rule.first, isNot: rule.isNot)
        }
    }

    private func start(_ one: LabSets.One, _ scan: (@escaping @Sendable (ScanEnd) -> Void) throws(ScanRefusal) -> Void) -> LabReply {
        if let other { return .refused(other) }
        let number = one.number
        sets.begin(one)
        do throws(ScanRefusal) {
            // #3601: holds the sets until the search is over. It asks for the others under its own lock, and were it the last that lets go of
            // them there, its session would go on that thread and stop it, which waits for the same lock. Nothing keeps this after the end.
            try scan { [sets, weak one, onScanEnd] end in
                Self.tellForgotten(one, onScanEnd)
                let news = Self.news(end, one?.session.result, set: number)   // a line of its own: who hears of the end holds no result by it
                sets.ended(number)
                onScanEnd(news)
            }
            return .started
        } catch {
            sets.ended(number)
            let no: LabNo = switch error {
            case .alreadyScanning: .alreadyScanning
            case .badStep: .badStep
            case .needsEarlierScan: .needsEarlierScan
            case .firstScanOnly: .firstScanOnly
            case .otherType: .otherType
            case .otherSubject: .otherSubject
            case .badRule: .badRule
            case .baseGone: .baseGone
            }
            return .refused(no)
        }
    }

    private static func tellForgotten(_ one: LabSets.One?, _ tell: @Sendable (LabNews?) -> Void) {
        guard let one else { return }
        let gone = one.session.takeDropped()
        if !gone.isEmpty { tell(.forgot(gone.map { UInt32(clamping: $0) }, set: one.number)) }
    }

    private static func hits(_ result: ScanResult?) -> LabHits {
        LabHits(count: UInt64(result?.count ?? 0), notReadBytes: result?.notReadBytes ?? 0, dropped: UInt64(result?.droppedCount ?? 0))
    }

    static func news(_ end: ScanEnd, _ result: ScanResult?, set number: UInt32) -> LabNews? {
        switch end {
        case .done: .scanDone(hits(result), set: number)
        case .stopped(.targetGone): nil
        case .stopped(.cancelled): .scanStopped(.cancelled, limit: 0, set: number)
        case .stopped(.noRegions): .scanStopped(.noRegions, limit: 0, set: number)
        case .stopped(.results(let limit)): .scanStopped(.results, limit: UInt64(clamping: limit), set: number)
        case .stopped(.memory(let limit)): .scanStopped(.memory, limit: UInt64(clamping: limit), set: number)
        case .stopped(.disk(let limit)): .scanStopped(.disk, limit: limit, set: number)
        case .stopped(.freeSpace(let limit)): .scanStopped(.freeSpace, limit: limit, set: number)
        case .stopped(.file): .scanStopped(.file, limit: 0, set: number)
        case .stopped(.baseGone): .scanStopped(.baseGone, limit: 0, set: number)
        }
    }
}

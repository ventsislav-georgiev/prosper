import Foundation
import ProcessMemoryCore

/// #3567: which kind of object lies behind the pointers in view.
struct ProcessLabKinds {
    /// What is loaded in the program.
    struct Files: Sendable { let modules: ProgramModules, names: ProgramNamesView }
    /// Addresses of one search: all that the core takes.
    static let most = 512

    /// The classes that are known, for as long as the loaded files stay the same.
    var store = ObjectKindStore()
    private(set) var modules: UInt64?
    /// By the number that stands in the pointer, so that no answer is shown beside another value.
    private(set) var answers: [UInt64: ObjectAnswer] = [:]
    /// In which search each was looked at last.
    private var looked: [UInt64: Int] = [:]
    private var searches = 0
    /// One search at a time.
    var isBusy = false
    /// Of the look at the loaded files.
    var wanted: ProcessLabFiles.Wanted?

    /// The whole number, with a mark in its upper bits: a small object is known by it. Nil: it leads nowhere.
    static func number(_ bytes: [UInt8]?) -> UInt64? {
        guard let bytes, ProcessLabStructureReads.pointer(bytes) != nil else { return nil }
        return bytes.reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// What to look up for it. A signed pointer into a loaded file can look like a small object.
    static func address(_ number: UInt64, _ modules: ProgramModules) -> UInt64 {
        let place = number & ProcessLabStructureReads.mask
        return number >> 63 == 0 || modules.spot(of: place) != nil ? place : number
    }

    /// Those to look at now: the new ones first, then those whose last look is the longest ago. `again`: the known ones too, as
    /// another object can have come to the same address. What is not in view any more is forgotten.
    mutating func next(_ inView: [UInt64], again: Bool) -> [UInt64] {
        let all = Set(inView)
        answers = answers.filter { all.contains($0.key) }
        looked = looked.filter { all.contains($0.key) }
        guard again || inView.contains(where: { looked[$0] == nil }) else { return [] }
        let order = inView.enumerated().map { (last: looked[$1] ?? 0, at: $0, number: $1) }.sorted { ($0.last, $0.at) < ($1.last, $1.at) }
        return order.prefix(Self.most).map(\.number)
    }

    /// true: something else is to be shown.
    mutating func take(_ numbers: [UInt64], _ new: [ObjectAnswer?], modules number: UInt64) -> Bool {
        let old = answers
        if modules != number { (modules, answers, looked) = (number, [:], [:]) }
        searches += 1
        for (number, answer) in zip(numbers, new) { (answers[number], looked[number]) = (answer, searches) }
        return answers != old
    }
}
extension ProcessLabKinds: SizesOnly { var sizes: String { "\(answers.count) answers, \(store.count) classes" } }

enum ProcessLabKindWords {
    /// What stands behind the value.
    static func text(_ answer: ObjectAnswer) -> String {
        if case .object(let kind) = answer, let real = observed(kind) { return real }
        return ObjectKindWords.text(answer)
    }

    /// The system puts a class of its own before that of an object that is observed: the one below this mark is the real one.
    static func observed(_ kind: ObjectKind) -> String? { kind.name.drop { $0 == "." }.hasPrefix("NSKVONotifying_") ? kind.above : nil }

    static func tip(_ answer: ObjectAnswer, _ locale: Locale) -> String {
        guard case .object(let kind) = answer else { return "Small object: its value stands in the pointer itself" }
        func bytes(_ count: Int) -> String { count == 1 ? "1 byte" : "\(count.formatted(.number.locale(locale))) bytes" }
        let language = switch kind.language { case .objectiveC: "Objective-C"; case .swift: "Swift"; case .cxx: "C++" }, real = observed(kind)
        return ["\(real ?? kind.name), \(language)", kind.size.map { "Size: \(bytes($0))" }, real == nil ? kind.above.map { "Class above: \($0)" } : "Something observes this object",
                kind.inside.map { "Inside: \(bytes($0)) behind the start of the object" }].compactMap { $0 }.joined(separator: "\n")
    }
}

extension ProcessLabStructures {
    private typealias Ask = @MainActor @Sendable (_ spots: [MemorySpot]) async -> [[UInt8]?]?

    /// The kind behind the value of a cell.
    func kind(_ row: StructureRow, _ bytes: [UInt8]) -> ObjectAnswer? {
        guard case .pointer = row.field.type else { return nil }
        return ProcessLabKinds.number(bytes).flatMap { kinds.answers[$0] }
    }

    /// Bytes to guess behind these pointers: as many as the largest object has, when all are known from their start on.
    func length(behind numbers: [UInt64]) -> Int {
        let sizes = numbers.compactMap { number -> Int? in
            guard case .object(let kind)? = kinds.answers[number], kind.inside == nil else { return nil }
            return kind.size
        }
        guard sizes.count == numbers.count, let most = sizes.max(), most > 0 else { return Self.length }
        return min(most, StructureGuessLimits().length)
    }

    /// After each reading of the values, and never by itself: so it rests whenever they do.
    func findKinds(_ rows: Range<Int>, again: Bool) {
        guard !kinds.isBusy else { return }
        var inView: [UInt64] = [], seen = Set<UInt64>()
        for number in rows {
            guard let row = row(number), case .pointer = row.field.type, let found = cells[row.id] else { continue }
            for object in ordered { if let number = ProcessLabKinds.number(found.bytes[object.id]), seen.insert(number).inserted { inView.append(number) } }
        }
        let numbers = kinds.next(inView, again: again), mine = turn, of = edition
        guard !numbers.isEmpty else { return }
        kinds.isBusy = true
        Task { [weak self] in
            let done = await self?.searchKinds(numbers, mine)
            guard let self, mine == turn else { return }
            kinds.isBusy = false
            guard let done else { return }
            kinds.store = done.search.store
            // Of another structure, or other addresses: the next reading asks anew.
            guard of == edition else { return }
            if kinds.take(numbers, done.search.answers, modules: done.modules) { onValues() }
        }
    }

    /// Nil: nobody can see it any more, or the program is gone.
    private func searchKinds(_ numbers: [UInt64], _ mine: Int) async -> (search: ObjectKindSearch, modules: UInt64)? {
        guard let files = await kindFiles(self), mine == turn, isVisible,
              let search = ObjectKindSearch(addresses: numbers.map { ProcessLabKinds.address($0, files.modules) }, modules: files.modules, names: files.names, store: kinds.store),
              let done = await Self.run(search, { [weak self] spots in await self?.kindValues(spots, mine) }) else { return nil }
        return (done, files.modules.number)
    }

    /// Beside the main thread, as the search along pointers.
    private nonisolated static func run(_ search: ObjectKindSearch, _ ask: Ask) async -> ObjectKindSearch? {
        var search = search
        while true {
            let spots = search.question()
            if spots.isEmpty { return search }
            guard let values = await ask(spots) else { return nil }
            search.take(values)
        }
    }

    private func kindValues(_ spots: [MemorySpot], _ mine: Int) async -> [[UInt8]?]? {
        guard mine == turn, isVisible, let values = await values(spots), mine == turn else { return nil }
        return values
    }

    /// Looks whether the program loaded something else. That reads the program, so it is done beside the main thread. Nil: not known just now.
    func loadedFiles() async -> ProcessLabKinds.Files? {
        guard let names = session.names else { return nil }
        let wanted = ProcessLabFiles.Wanted()
        kinds.wanted = wanted
        let state = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { done.resume(returning: names.look(isWanted: { wanted.isOn })) }
        }
        guard state == .known, wanted.isOn, let modules = names.modules else { return nil }
        return .init(modules: modules, names: names.view)
    }
}

import Foundation
import ProcessMemoryCore

/// #3472: what the search along pointers is doing, and what it found. #3540: the one below an object too: there is one of both at a time.
enum ProcessLabWays {
    case none
    /// What the line above the tree says meanwhile.
    case running(String)
    case done(StructureWaySearch)
    case below(StructureBelowSearch)
}
extension ProcessLabWays: SizesOnly {
    var sizes: String { switch self { case .none: "none"; case .running: "running"; case .done(let search): search.sizes; case .below(let search): search.sizes } }
}

/// #3472: what of the search is not for the view.
struct ProcessLabWaysWork {
    var settings = StructureWaySettings.usual
    /// Between and behind the pages while nobody can see the window.
    var waiting: CheckedContinuation<Void, Never>?
    /// Goes up with each search and with its end: an answer from before does not count.
    var turn = 0
    /// Those that were searched: another address, or another group, and what was found means nothing.
    var objects: [ProcessLabObject] = []
    /// #3540: it is the one below an object, so `objects` has that one only.
    var isBelow = false
    /// What was typed for it last. It goes with the program.
    var below: ProcessLabBelowForm?
    /// The row to show as soon as it is there.
    var wanted: StructureRowID?
}

/// What both searches are for the window: they say what to read and take the answers.
protocol ProcessLabWaySearch: Sendable {
    mutating func question() -> [MemorySpot]
    mutating func take(_ answers: [[UInt8]?])
    func progress(_ locale: Locale) -> String
}
extension StructureWaySearch: ProcessLabWaySearch { func progress(_ locale: Locale) -> String { StructureWayWords.progress(self, locale: locale) } }
extension StructureBelowSearch: ProcessLabWaySearch { func progress(_ locale: Locale) -> String { StructureBelowWords.progress(self, locale: locale) } }

extension ProcessLabStructures {
    static let waysTitle = "Find Differences Along Pointers\u{2026}"
    private typealias Ask = @MainActor @Sendable (_ spots: [MemorySpot], _ words: String) async -> [[UInt8]?]?

    /// Why there is nothing to search; nil: there is.
    var whyNoWays: String? {
        if stand != .open { return "Open a program first" }
        if objects.count < 2 { return "Add a second address first" }
        if Set(objects.map(\.group)).count < 2 { return "Put the addresses into two groups first: Addresses, then Group" }
        return isFindingWays && !waysWork.isBelow ? "It is looking already" : nil
    }
    /// The same for the search below an object.
    var whyNoBelow: String? {
        if stand != .open { return "Open a program first" }
        if objects.isEmpty { return "Add an address first" }
        return isFindingWays && waysWork.isBelow ? "It is looking already" : nil
    }
    var isFindingWays: Bool { if case .running = ways { true } else { false } }
    var foundWays: StructureWaySearch? { if case .done(let search) = ways { search } else { nil } }
    var foundBelow: StructureBelowSearch? { if case .below(let search) = ways { search } else { nil } }

    // MARK: the search

    /// What was typed: nil: it was started.
    func startWays(bytes: String, steps: String) -> String? {
        let (settings, why) = waySettings(bytes: bytes, steps: steps)
        guard let settings else { return why }
        if let why = whyNoWays { return why + "." }
        findWays(settings)
        return nil
    }

    /// How far either search goes, or what is wrong with it.
    func waySettings(bytes: String, steps: String) -> (settings: StructureWaySettings?, fault: String?) {
        let allowed = (StructureWaySettings.bytesAllowed, StructureWaySettings.stepsAllowed)
        guard let bytes = Int(bytes.trimmingCharacters(in: .whitespaces)), allowed.0.contains(bytes) else { return (nil, "Type \(number(allowed.0.lowerBound)) to \(number(allowed.0.upperBound)) bytes, without a sign between the digits.") }
        guard let steps = Int(steps.trimmingCharacters(in: .whitespaces)), allowed.1.contains(steps), let settings = StructureWaySettings(bytes: bytes, steps: steps) else {
            return (nil, "Type \(number(allowed.1.lowerBound)) to \(number(allowed.1.upperBound)) pointers in a row.")
        }
        return (settings, nil)
    }

    @discardableResult
    func findWays(_ settings: StructureWaySettings) -> Task<Void, Never>? {
        let objects = ordered
        guard whyNoWays == nil, let search = StructureWaySearch(addresses: objects.map(\.address), groups: objects.map(\.group), settings: settings) else { return nil }
        waysWork.settings = settings
        return start(search, objects, isBelow: false) { .done($0) }
    }

    /// #3540: from this object on. A search of the other kind ends.
    @discardableResult
    func findBelow(_ object: Int, _ wish: StructureBelowWish, _ settings: StructureWaySettings) -> Task<Void, Never>? {
        guard whyNoBelow == nil, let object = objects.first(where: { $0.id == object }) else { return nil }
        return start(StructureBelowSearch(address: object.address, wish: wish, settings: settings), [object], isBelow: true) { .below($0) }
    }

    private func start<Search: ProcessLabWaySearch>(_ search: Search, _ objects: [ProcessLabObject], isBelow: Bool, _ end: @escaping @MainActor (Search) -> ProcessLabWays) -> Task<Void, Never> {
        // Whoever waits for the window is let go too.
        endWays()
        let mine = waysWork.turn, locale = locale
        (waysWork.objects, waysWork.isBelow, note) = (objects, isBelow, nil)
        ways = .running(search.progress(locale))
        return Task { [weak self] in
            let done = await Self.run(search, locale) { spots, words in await self?.wayValues(spots, words, mine) }
            guard let self, mine == waysWork.turn, let done else { return }
            ways = end(done)
        }
    }

    /// Beside the main thread: only its questions go there. Nil: it was ended.
    private nonisolated static func run<Search: ProcessLabWaySearch>(_ search: Search, _ locale: Locale, _ ask: Ask) async -> Search? {
        var search = search
        while true {
            let spots = search.question()
            if spots.isEmpty { return search }
            guard let values = await ask(spots, search.progress(locale)) else { return nil }
            search.take(values)
        }
    }

    private func wayValues(_ spots: [MemorySpot], _ words: String, _ mine: Int) async -> [[UInt8]?]? {
        guard mine == waysWork.turn else { return nil }
        ways = .running(words)
        // Nothing is read while the window is covered; it goes on where it was.
        while !isVisible {
            await withCheckedContinuation { waysWork.waiting = $0 }
            guard mine == waysWork.turn else { return nil }
        }
        let values = await values(spots)
        return mine == waysWork.turn ? values : nil
    }

    /// Whoever waits looks again whether it may go on.
    func wakeWays() {
        let waiting = waysWork.waiting
        waysWork.waiting = nil
        waiting?.resume()
    }

    /// Cancel, and the end of a list.
    func endWays() {
        waysWork.turn += 1
        (waysWork.objects, waysWork.wanted) = ([], nil)
        if case .none = ways {} else { ways = .none }
        if chosenWay != nil { chosenWay = nil }
        wakeWays()
    }

    /// The program ended: what was found stays to look at, as the values do. It was closed: nothing stays. What to say when a search ran.
    func leaveWays(isClosed: Bool) -> String? {
        let wasRunning = isFindingWays
        if wasRunning || isClosed { endWays() }
        return !wasRunning ? nil : isClosed ? "The program was closed, so the search ended." : "The program ended, so the search ended too."
    }

    /// After every change of the addresses.
    func checkWays() {
        if waysWork.isBelow {
            guard let object = waysWork.objects.first, !objects.contains(where: { $0.id == object.id }) else { return }
            let wasRunning = isFindingWays
            endWays()
            return note = wasRunning ? "The address is not here any more, so the search ended." : "The address is not here any more, so what was found below it is gone."
        }
        guard !waysWork.objects.isEmpty, waysWork.objects.map({ [$0.id, $0.group] }) != ordered.map({ [$0.id, $0.group] }) else { return }
        let wasRunning = isFindingWays
        endWays()
        note = wasRunning ? "The addresses changed, so the search ended." : "The addresses changed: search again for what differs along the pointers."
    }

    // MARK: what was found

    /// Of either search.
    private func foundWay(_ number: Int) -> (path: StructurePath, type: StructureType, kept: (kind: KeptKind, show: KeptShow)?)? {
        if let found = foundWays?.found, found.indices.contains(number) { return (found[number].path, .value(found[number].type), (.number(found[number].type), .usual)) }
        if let found = foundBelow?.found, found.indices.contains(number) { return (found[number].path, found[number].type, found[number].kept) }
        return nil
    }

    /// Which search the list is of.
    var foundTitle: String {
        guard waysWork.isBelow, let object = waysWork.objects.first.map({ old in objects.first { $0.id == old.id } ?? old }) else { return "Differences Along Pointers" }
        return "Below " + title(object)
    }
    /// The columns behind the way: type, value, address.
    func belowTexts(_ find: StructureBelowFind) -> [String] {
        [StructureWords.type(find.type, locale: locale), ProcessLabStructureText.value(find.bytes, find.type, .usual, locale), PlaceText.hex(find.address)]
    }
    func spokenBelow(_ find: StructureBelowFind) -> String { ([StructureWords.path(find.path)] + belowTexts(find)).joined(separator: "; ") }

    /// Values of a program can be a password, so the clipboard says that nobody should keep them.
    func copyWay(_ number: Int) {
        var line: [String]?
        if let found = foundWays?.found, found.indices.contains(number) {
            line = [StructureWords.path(found[number].path), StructureWords.type(.value(found[number].type), locale: locale)] + wayTexts(found[number])
        } else if let found = foundBelow?.found, found.indices.contains(number) { line = [StructureWords.path(found[number].path)] + belowTexts(found[number]) }
        if let line { PlainListController.put([line.joined(separator: "\t")], isSecret: true) }
    }

    /// One text for each group: the value in its first address.
    func wayTexts(_ way: StructureWay) -> [String] {
        groups.map { group in
            guard let at = waysWork.objects.firstIndex(where: { $0.group == group.id }), way.values.indices.contains(at) else { return "" }
            return ProcessLabStructureText.value(way.values[at], .value(way.type), .usual, locale)
        }
    }
    func spokenWay(_ way: StructureWay) -> String {
        ([StructureWords.path(way.path), StructureWords.type(.value(way.type), locale: locale)] + zip(groups, wayTexts(way)).map { "\(groupName($0.id)): \($1)" }).joined(separator: "; ")
    }

    /// Opens the pointers on the way and shows its row. Fields that are missing are added, all in one step of the undo; those of the
    /// person stay as they are.
    func showWay(_ number: Int) {
        guard let way = foundWay(number) else { return }
        var fields: [StructureFieldID] = [], base: StructureID?
        let isDone = act(named: "Show Way") { list throws(StructureRefusal) in
            let name = freeName()
            var at = if let root { root } else { try list.addStructure(named: name) }
            var into: Int64 = 0
            base = at
            for (step, pointer) in way.path.pointers.enumerated() {
                guard let offset = Int64(exactly: pointer + Int128(into)) else { throw .outside }
                let field = try Self.field(at: offset, in: at, of: &list, new: .pointer(nil)) { if case .pointer = $0 { true } else { false } }
                fields.append(field)
                if case .pointer(let link?)? = list[field]?.type {
                    (at, into) = (link.structure, link.into)
                } else {
                    let isLast = step == way.path.pointers.count - 1
                    // The next field right away: a structure needs one to be seen.
                    let first = StructureField(offset: Int64(exactly: isLast ? way.path.offset : way.path.pointers[step + 1]) ?? 0, type: isLast ? way.type : .pointer(nil))
                    (at, into) = (try list.addLocal([first], to: field), 0)
                }
            }
            guard let offset = Int64(exactly: way.path.offset + Int128(into)) else { throw .outside }
            fields.append(try Self.field(at: offset, in: at, of: &list, new: way.type) { Self.isAlike($0, way.type) })
        }
        guard isDone, let base else { return }
        chosenWay = number
        if root != base { choose(base) }
        if fields.count > 1 {
            do throws(StructureRefusal) { try opened.open(StructureRowID(Array(fields.dropLast())), limits: list.limits) } catch { return note = StructureWords.refusal(error, locale: locale) }
        }
        waysWork.wanted = StructureRowID(fields)
        changed()
        // While only differences are shown, the rows are known after the next reading.
        if !onlyDifferences { showWanted() }
    }

    /// A pointer may lead to a structure already, and a text may be longer in the structure.
    private static func isAlike(_ a: StructureType, _ b: StructureType) -> Bool {
        switch (a, b) {
        case (.pointer, .pointer), (.text, .text), (.wideText, .wideText): true
        default: a == b
        }
    }
    private static func field(at offset: Int64, in structure: StructureID, of list: inout StructureList, new: StructureType, _ fits: (StructureType) -> Bool) throws(StructureRefusal) -> StructureFieldID {
        for id in list.fields(of: structure) { if let field = list[id], field.offset == offset, fits(field.type) { return id } }
        guard let id = try list.add([StructureField(offset: offset, type: new)], to: structure).first else { throw .noSuchField }
        return id
    }

    /// The row of the chosen way, once.
    func showWanted() {
        guard let wanted = waysWork.wanted else { return }
        waysWork.wanted = nil
        if let at = (0..<fieldRows).first(where: { row($0)?.id == wanted }) { onReveal(at) } else { note = "The row of this way is not among those that are shown." }
    }

    /// For each address a row that follows the pointers.
    func keepWay(_ number: Int) {
        guard let way = foundWay(number), let kind = way.kept else { return }
        let name = StructureWords.path(way.path)
        var rows: [KeptContent] = []
        for object in waysWork.objects {
            let own = objects.first { $0.id == object.id }?.name ?? object.name
            do throws(StructureRefusal) {
                let (place, path) = try way.path.following(from: libraries()?.place(of: object.address) ?? .address(object.address))
                rows.append(KeptContent(name: own.isEmpty ? name : "\(own) \(name)", data: KeptData(place: place, kind: kind.kind, show: kind.show, path: path)))
            } catch { return note = StructureWords.refusal(error, locale: locale) }
        }
        note = keep(rows) ? "Kept \(self.number(rows.count))." : "The kept list did not take them."
    }
}

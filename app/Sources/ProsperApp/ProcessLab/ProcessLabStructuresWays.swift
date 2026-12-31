import Foundation
import ProcessMemoryCore

/// #3472: what the search along pointers is doing, and what it found.
enum ProcessLabWays {
    case none
    /// What the line above the tree says meanwhile.
    case running(String)
    case done(StructureWaySearch)
}
extension ProcessLabWays: SizesOnly {
    var sizes: String { switch self { case .none: "none"; case .running: "running"; case .done(let search): search.sizes } }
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
    /// The row to show as soon as it is there.
    var wanted: StructureRowID?
}

extension ProcessLabStructures {
    static let waysTitle = "Find Differences Along Pointers\u{2026}"
    private typealias Ask = @MainActor @Sendable (_ spots: [MemorySpot], _ words: String) async -> [[UInt8]?]?

    /// Why there is nothing to search; nil: there is.
    var whyNoWays: String? {
        if stand != .open { return "Open a program first" }
        if objects.count < 2 { return "Add a second address first" }
        if Set(objects.map(\.group)).count < 2 { return "Put the addresses into two groups first: Addresses, then Group" }
        return isFindingWays ? "It is looking already" : nil
    }
    var isFindingWays: Bool { if case .running = ways { true } else { false } }
    var foundWays: StructureWaySearch? { if case .done(let search) = ways { search } else { nil } }

    // MARK: the search

    /// What was typed: nil: it was started.
    func startWays(bytes: String, steps: String) -> String? {
        let allowed = (StructureWaySettings.bytesAllowed, StructureWaySettings.stepsAllowed)
        guard let bytes = Int(bytes.trimmingCharacters(in: .whitespaces)), allowed.0.contains(bytes) else { return "Type \(number(allowed.0.lowerBound)) to \(number(allowed.0.upperBound)) bytes, without a sign between the digits." }
        guard let steps = Int(steps.trimmingCharacters(in: .whitespaces)), allowed.1.contains(steps), let settings = StructureWaySettings(bytes: bytes, steps: steps) else {
            return "Type \(number(allowed.1.lowerBound)) to \(number(allowed.1.upperBound)) pointers in a row."
        }
        if let why = whyNoWays { return why + "." }
        findWays(settings)
        return nil
    }

    @discardableResult
    func findWays(_ settings: StructureWaySettings) -> Task<Void, Never>? {
        let objects = ordered
        guard whyNoWays == nil, let search = StructureWaySearch(addresses: objects.map(\.address), groups: objects.map(\.group), settings: settings) else { return nil }
        waysWork.turn += 1
        let mine = waysWork.turn, locale = locale
        (waysWork.settings, waysWork.objects, waysWork.wanted, chosenWay, note) = (settings, objects, nil, nil, nil)
        ways = .running(StructureWayWords.progress(search, locale: locale))
        return Task { [weak self] in
            let done = await Self.run(search, locale) { spots, words in await self?.wayValues(spots, words, mine) }
            guard let self, mine == waysWork.turn, let done else { return }
            ways = .done(done)
        }
    }

    /// Beside the main thread: only its questions go there. Nil: it was ended.
    private nonisolated static func run(_ search: StructureWaySearch, _ locale: Locale, _ ask: Ask) async -> StructureWaySearch? {
        var search = search
        while true {
            let spots = search.question()
            if spots.isEmpty { return search }
            guard let values = await ask(spots, StructureWayWords.progress(search, locale: locale)) else { return nil }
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
        guard !waysWork.objects.isEmpty, waysWork.objects.map({ [$0.id, $0.group] }) != ordered.map({ [$0.id, $0.group] }) else { return }
        let wasRunning = isFindingWays
        endWays()
        note = wasRunning ? "The addresses changed, so the search ended." : "The addresses changed: search again for what differs along the pointers."
    }

    // MARK: what was found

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
        guard let ways = foundWays?.found, ways.indices.contains(number) else { return }
        let way = ways[number]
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
                    let first = StructureField(offset: Int64(exactly: isLast ? way.path.offset : way.path.pointers[step + 1]) ?? 0, type: isLast ? .value(way.type) : .pointer(nil))
                    (at, into) = (try list.addLocal([first], to: field), 0)
                }
            }
            guard let offset = Int64(exactly: way.path.offset + Int128(into)) else { throw .outside }
            fields.append(try Self.field(at: offset, in: at, of: &list, new: .value(way.type)) { $0 == .value(way.type) })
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
        guard let ways = foundWays?.found, ways.indices.contains(number) else { return }
        let way = ways[number], name = StructureWords.path(way.path)
        var rows: [KeptContent] = []
        for object in waysWork.objects {
            let own = objects.first { $0.id == object.id }?.name ?? object.name
            do throws(StructureRefusal) {
                let (place, path) = try way.path.following(from: libraries()?.place(of: object.address) ?? .address(object.address))
                rows.append(KeptContent(name: own.isEmpty ? name : "\(own) \(name)", data: KeptData(place: place, kind: way.type, show: .usual, path: path)))
            } catch { return note = StructureWords.refusal(error, locale: locale) }
        }
        note = keep(rows) ? "Kept \(self.number(rows.count))." : "The kept list did not take them."
    }
}

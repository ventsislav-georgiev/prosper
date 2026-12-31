import CoreGraphics
import Dispatch
import Foundation

/// #3063: reads the windows of one program for an agent: what they show, where an element of the last snapshot is now, and what a
/// picture must cover. One reader per block. It changes nothing in the program but AXManualAccessibility of an Electron one.
/// A question can wait a second, so all of them run on a queue of the reader's own, neither the main thread nor Swift's shared
/// ones. Nothing of the program is logged, stands in an error or goes to a file. Nothing in Prosper uses it yet.
package actor AppReader<Tree: AppTree> {
    package typealias Element = Tree.Element

    /// Where an element of a snapshot is.
    package struct Spot: Equatable, Sendable {
        package var element: Element, window: Element
        /// In points, from the upper left corner of the window; nil when it cannot be told.
        package var box: CGRect?
        package var isDisabled: Bool
    }

    private enum Waking { case untried, set, no }

    private let queue = DispatchSerialQueue(label: "eu.illegible.prosper.app-reader")
    package nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let tree: Tree, limits: AppReadLimits, isElectron: Bool
    private let now: @Sendable () -> ContinuousClock.Instant, pause: @Sendable (Duration) async -> Void
    private var waking = Waking.untried, isClosed = false
    /// The numbers of the windows, as an agent names them. A window keeps its number while it is there.
    private var numbers: [Element: Int] = [:], lastNumber = 0
    /// Goes up when the refs are over: a snapshot from before gives none.
    private var life = 0
    /// #3111: what was a password field in this block. Only `close` empties it.
    private let memory = AppMemory<Element>()
    /// Only how many, for the tests.
    var remembered: Int { memory.count }
    /// The last snapshot, whose refs are good.
    package private(set) var last: AppRead<Element>?

    package init(_ tree: Tree, isElectron: Bool, limits: AppReadLimits = AppReadLimits(), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                 pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        (self.tree, self.isElectron, self.limits, self.now, self.pause) = (tree, isElectron, limits, now, pause)
    }

    // MARK: windows

    package static var mostWindows: Int { 20 }

    package func windows() throws(AppReadFailure) -> AppWindows {
        let (found, more, focused) = try listed()
        return AppWindows(windows: found.map { window, facts in
            let size = facts.box.flatMap { AppBox($0) }
            return AppWindow(window: number(of: window), role: facts.role == "AXSheet" ? "sheet" : facts.subrole?.hasSuffix("Dialog") == true ? "dialog" : "window",
                             title: AppText.field(facts.title) ?? "", width: size?.width, height: size?.height, focused: window == focused ? true : nil)
        }, more: more)
    }

    /// #3125: the numbers of `windows` by those of the window list of macOS. Two for one: nobody knows which is right. One of
    /// macOS that is missing here is a menu, a tooltip or the like, or a window that did not answer or is over `mostWindows`.
    package func numbersByID() throws(AppReadFailure) -> [UInt32: [Int]] {
        var numbers: [UInt32: [Int]] = [:]
        for (window, _) in try listed().found {
            guard let id = try ask({ () throws(AppAskFailure) in try tree.id(of: window) }) else { continue }
            numbers[id, default: []].append(number(of: window))
        }
        return numbers
    }

    private func listed() throws(AppReadFailure) -> (found: [(Element, AppFacts)], more: Int, focused: Element?) {
        try check()
        let end = now() + limits.time
        guard let all = try ask({ () throws(AppAskFailure) in try tree.list(.windows, of: tree.program, from: 0, limit: 200) }) else { return ([], 0, nil) }
        let focused = try ask { () throws(AppAskFailure) in try tree.link(.focusedWindow, of: tree.program) }
        var found: [(Element, AppFacts)] = [], more = all.total - all.elements.count
        for window in all.elements {
            guard found.count < Self.mostWindows, now() < end else { more += 1; continue }
            guard let facts = try ask({ () throws(AppAskFailure) in try tree.facts(of: window) }) else { continue }
            found.append((window, facts))
            // A sheet is among the children of its window.
            for child in try ask({ () throws(AppAskFailure) in try tree.list(.children, of: window, from: 0, limit: 200) })?.elements ?? [] where now() < end {
                guard let facts = try ask({ () throws(AppAskFailure) in try tree.facts(of: child) }), facts.role == "AXSheet" else { continue }
                if found.count < Self.mostWindows { found.append((child, facts)) } else { more += 1 }
            }
        }
        try check()
        let present = Set(found.map(\.0)).union(all.elements)
        numbers = numbers.filter { present.contains($0.key) || $0.key == last?.window }
        try dropGoneWindows(but: present)
        return (found, more, focused)
    }

    /// Their remembered fields go with them. One that is only not listed, as on another Space, still answers and keeps them.
    private func dropGoneWindows(but present: Set<Element> = []) throws(AppReadFailure) {
        let end = now() + limits.time
        for home in memory.homes where !present.contains(home) && now() < end {
            _ = try ask { () throws(AppAskFailure) -> AppFacts? in
                do throws(AppAskFailure) { return try tree.facts(of: home) } catch {
                    if error == .gone, tree.isRunning() { memory.drop(home) }
                    throw error
                }
            }
        }
    }

    private func number(of window: Element) -> Int {
        if let number = numbers[window] { return number }
        lastNumber += 1
        numbers[window] = lastNumber
        return lastNumber
    }

    /// `window`: a number of `windows`; without one the window that has the focus in the program, or its main or first one.
    private func window(_ number: Int?) throws(AppReadFailure) -> Element {
        if let number {
            guard let window = numbers.first(where: { $0.value == number })?.key else { throw .noWindow }
            return window
        }
        for link in [AppLink.focusedWindow, .mainWindow] {
            if let window = try ask({ () throws(AppAskFailure) in try tree.link(link, of: tree.program) }) { return window }
        }
        guard let first = try ask({ () throws(AppAskFailure) in try tree.list(.windows, of: tree.program, from: 0, limit: 1) })?.elements.first else { throw .noWindow }
        return first
    }

    // MARK: snapshot

    /// `under`: a ref of the last snapshot, whose window is taken then. `find`: only what has this text in its label, text or value.
    /// The refs of the one before are over once this one is there; when it fails they stay.
    package func snapshot(window number: Int? = nil, max: Int = 500, under: String? = nil, find: String? = nil) async throws(AppReadFailure) -> AppSnapshot {
        try check()
        let life = life, root: Element, home: Element, window: Element, areas: [Element]
        if let under {
            let (entry, spot) = try resolve(under)
            (root, home, window, areas) = (entry.element, entry.home, spot.window, entry.areas)
        } else {
            window = try self.window(number)
            (root, home, areas) = (window, window, [])
        }
        let most = Swift.min(Swift.max(max, 1), 2_000), aim = AppWalk<Tree>.Aim.nodes(max: most, find: find)
        let walk = try await read(aim, root, home, window, areas)
        guard life == self.life else { throw .ended }
        return tell(walk, window, walk.title, under: under == nil ? nil : root, find: find)
    }

    /// The one way of every look: a nearly empty Electron program is woken first, by whichever look comes first.
    private func read(_ aim: AppWalk<Tree>.Aim, _ root: Element, _ home: Element, _ window: Element, _ areas: [Element]) async throws(AppReadFailure) -> AppWalk<Tree> {
        if memory.isFull { try dropGoneWindows() }
        var walk = try look(aim, root, home, window, areas)
        if root == window, isElectron, waking == .untried, walk.walked <= limits.few, walk.left.stopped == nil {
            walk = try await wake(walk) { () throws(AppReadFailure) in try self.look(aim, root, home, window, areas) }
        }
        try check()
        return walk
    }

    /// Twice when only the end of the first told that a field from its beginning is or may be a password field (AppWalk.settle).
    private func look(_ aim: AppWalk<Tree>.Aim, _ root: Element, _ home: Element, _ window: Element, _ areas: [Element]) throws(AppReadFailure) -> AppWalk<Tree> {
        for _ in 0..<2 {
            guard let facts = try ask({ () throws(AppAskFailure) in try tree.facts(of: window) }) else { throw .noWindow }
            var walk = AppWalk(tree, limits, aim, window: window, frame: facts.box, memory: memory, now: now)
            walk.title = AppText.field(facts.title) ?? ""
            try walk.run(from: root, home: home, areas: areas)
            // An Electron program that sleeps shows no field, which says nothing.
            if isElectron, root == window, walk.walked <= limits.few { walk.secrets.isComplete = false }
            var isCover = false
            if case .secrets = aim { isCover = true }
            // Places are counted from the windows, so these must stand where they stood. Nothing is asked when no place counts.
            var moved: Set<Element> = []
            for (home, box) in walk.frames where (isCover && home == window) || memory.guards(home) {
                guard let now = try ask({ () throws(AppAskFailure) in try tree.facts(of: home) }), now.box == box else { moved.insert(home); continue }
            }
            if !walk.settle(moved: moved) { return walk }
        }
        throw .replaced
    }

    /// Cuts the nodes at the end so that the whole is at most `limits.bytes` as JSON, and gives the rest their refs.
    private func tell(_ walk: AppWalk<Tree>, _ window: Element, _ title: String, under: Element?, find: String?) -> AppSnapshot {
        let number = AppCount.next(), encoder = JSONEncoder()
        var out = AppSnapshot(snapshot: number, window: self.number(of: window), title: title, nodes: [], truncated: false, left: walk.left)
        // 256: for the counts, which can still get longer.
        var room = limits.bytes - 256 - ((try? encoder.encode(out).count) ?? limits.bytes)
        for (i, var node) in walk.nodes.enumerated() {
            if !walk.entries[i].isSecret { node.ref = "s\(number):e\(i + 1)" }
            room -= ((try? encoder.encode(node).count) ?? limits.bytes) + 1
            guard room >= 0 else { break }
            out.nodes.append(node)
        }
        out.left.nodes += walk.nodes.count - out.nodes.count
        let left = out.left
        out.truncated = left.nodes > 0 || left.elements > 0 || left.unread > 0 || left.stopped != nil
        last = AppRead(number: number, window: window, under: under, find: find, nodes: out.nodes, entries: Array(walk.entries.prefix(out.nodes.count)), isCut: out.truncated)
        return out
    }

    // MARK: refs

    /// Looks whether the element still answers, with the same role and in the same window, and where it is.
    package func locate(_ ref: String) throws(AppReadFailure) -> Spot {
        try check()
        return try resolve(ref).spot
    }

    private func resolve(_ ref: String) throws(AppReadFailure) -> (entry: AppEntry<Element>, spot: Spot) {
        guard let last, let parts = ref.wholeMatch(of: /s([0-9]{1,9}):e([0-9]{1,9})/), Int(parts.1) == last.number,
              let i = Int(parts.2), i > 0, i <= last.entries.count else { throw .stale }
        let entry = last.entries[i - 1], facts = try facts(of: entry, in: last.window)
        guard let frame = try ask({ () throws(AppAskFailure) in try tree.facts(of: last.window) }) else { throw .replaced }
        var box: CGRect?
        if let place = facts.box, let origin = frame.box, AppBox.isPlace(place), AppBox.isPlace(origin) { box = place.offsetBy(dx: -origin.minX, dy: -origin.minY) }
        return (entry, Spot(element: entry.element, window: last.window, box: box, isDisabled: facts.enabled == false))
    }

    /// What it is like now, when it is still the element that the snapshot told and no password field.
    private func facts(of entry: AppEntry<Element>, in window: Element) throws(AppReadFailure) -> AppFacts {
        if entry.isSecret || memory.holds(entry.element) { throw .secret }
        guard let facts = try ask({ () throws(AppAskFailure) in try tree.facts(of: entry.element) }) else { throw .replaced }
        if facts.isSecret {
            memory.found(entry.element, facts, in: entry.home, rect: nil, size: nil)   // the next look asks where it is
            throw .secret
        }
        guard facts.role == entry.role, try isIn(entry, window) else { throw .replaced }
        return facts
    }

    /// #3448: where the elements of the last snapshot are now that can be pressed or typed into, for the numbers on a picture; one in a
    /// sheet belongs to the window of the sheet. Without those that are disabled, out of view or no longer what the snapshot told.
    /// nil: there is no snapshot, or not `snapshot` any more, or its window is gone, or each of these elements was replaced.
    /// Known limits: what another element of the same window covers, or a scroll area that the program does not tell, is not noticed.
    package func marks(of snapshot: Int? = nil) throws(AppReadFailure) -> AppMarks? {
        try check()
        guard let last, snapshot == nil || snapshot == last.number,
              try ask({ () throws(AppAskFailure) in try tree.facts(of: last.window) }) != nil else { return nil }
        let end = now() + limits.time
        var frames: [Element: CGRect?] = [:], out = AppMarks(snapshot: last.number, marks: []), good = 0, replaced = 0
        func frame(of element: Element) throws(AppReadFailure) -> CGRect? {
            if let known = frames[element] { return known }
            let box = try ask { () throws(AppAskFailure) in try tree.facts(of: element) }?.box, frame = box.flatMap { AppBox.isPlace($0) ? $0 : nil }
            frames.updateValue(frame, forKey: element)
            return frame
        }
        for (i, entry) in last.entries.enumerated() where i < last.nodes.count && AppRole.marked.contains(last.nodes[i].role) {
            guard out.marks.count < AppMarks.most, now() < end else { break }
            if Task.isCancelled { throw .cancelled }
            let facts: AppFacts
            do { facts = try self.facts(of: entry, in: last.window) } catch {
                switch error {
                case .replaced: replaced += 1
                case .secret: good += 1
                default: throw error
                }
                continue
            }
            good += 1
            guard facts.enabled != false, let window = numbers[entry.home], var seen = facts.box, AppBox.isPlace(seen), let home = try frame(of: entry.home) else { continue }
            for area in entry.areas { seen = seen.intersection(try frame(of: area) ?? .null) }
            guard !seen.isNull, seen.width > 0, seen.height > 0 else { continue }
            out.marks.append(.init(number: i + 1, window: window, box: seen.offsetBy(dx: -home.minX, dy: -home.minY)))
        }
        return good == 0 && replaced > 0 ? nil : out
    }

    /// An element in a sheet may name the sheet or the window under it, so both are right. One that names none is followed up.
    private func isIn(_ entry: AppEntry<Element>, _ window: Element) throws(AppReadFailure) -> Bool {
        let homes: Set = [entry.home, window], end = now() + limits.time
        if homes.contains(entry.element) { return true }
        if let named = try ask({ () throws(AppAskFailure) in try tree.link(.window, of: entry.element) }) { return homes.contains(named) }
        var at = entry.element
        for _ in 0..<200 where now() < end {
            guard let above = try ask({ () throws(AppAskFailure) in try tree.link(.parent, of: at) }) else { return false }
            if homes.contains(above) { return true }
            at = above
        }
        return false
    }

    /// The refs so far are over, as when the person takes the block. What was a password field stays one: the person may be
    /// the one who shows it.
    package func forget() {
        last = nil
        life += 1
    }

    // MARK: covers

    /// All places in the window that a picture must cover, from a look of its own that asks no value of anything. The window's own
    /// place is read before and after: when it moved meanwhile, no place is certain.
    package func secrets(window number: Int? = nil) async throws(AppReadFailure) -> AppSecrets {
        try check()
        let window = try self.window(number)
        let walk = try await read(.secrets, window, window, window, [])
        var out = walk.secrets
        out.window = self.number(of: window)
        out.sheets = walk.sheets.compactMap { numbers[$0] }.sorted()
        out.size = (walk.frames[window] ?? nil).flatMap { AppBox.isPlace($0) ? $0.size : nil }
        out.sort()
        return out
    }

    // MARK: Electron

    /// Chromium inside the bundle builds its elements only when asked.
    package nonisolated static func hasElectron(_ bundle: URL) -> Bool {
        var isFolder: ObjCBool = false
        let path = bundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// Asks once and looks until there are more than a few elements and two looks in a row find as many.
    private func wake(_ first: AppWalk<Tree>, _ look: () throws(AppReadFailure) -> AppWalk<Tree>) async throws(AppReadFailure) -> AppWalk<Tree> {
        waking = .set   // before the question: one without an answer may have been heard
        let tree = tree
        _ = try ask { () throws(AppAskFailure) in try tree.setManualAccessibility(true) }
        let end = now() + limits.waking
        var walk = first
        while now() < end {
            await pause(.milliseconds(250))
            if Task.isCancelled { throw .cancelled }
            try check()
            let before = walk.walked
            walk = try look()
            if walk.walked > limits.few, walk.walked == before { break }
        }
        return walk
    }

    /// The end of the block. False: AXManualAccessibility was set here and the program did not say that it is off again.
    @discardableResult package func close() -> Bool {
        forget()
        isClosed = true
        numbers = [:]
        memory.clear()
        guard waking == .set, tree.isRunning() else { return true }
        waking = .no
        return (try? tree.setManualAccessibility(false)) == true
    }

    // MARK: -

    private func check() throws(AppReadFailure) {
        if isClosed || !tree.isRunning() { throw .ended }
    }

    /// nil: the element is gone or this question failed.
    private func ask<T>(_ question: () throws(AppAskFailure) -> T?) throws(AppReadFailure) -> T? {
        do { return try question() } catch {
            switch error {
            case .unresponsive: throw .unresponsive
            case .denied: throw .denied
            case .gone, .unread:
                if !tree.isRunning() { throw .ended }
                return nil
            }
        }
    }
}

/// One count for all blocks, so that a ref of another one is never taken for one of this.
enum AppCount {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var count = 0
    static func next() -> Int { lock.withLock { count += 1; return count } }
}

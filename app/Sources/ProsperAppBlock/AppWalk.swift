import CoreGraphics
import Foundation

package struct AppReadLimits: Sendable {
    /// Elements that one look asks.
    package var elements = 5_000
    /// For one look; no question begins after it, and one takes a second at most.
    package var time = Duration.seconds(5)
    /// The same two for a look for covers, which asks less of each element and is worth nothing unless it is complete.
    package var coverElements = 20_000
    package var coverTime = Duration.seconds(10)
    /// Of an answer, as JSON.
    package var bytes = 64 * 1024
    /// Rows asked when a list does not say which are in view.
    package var guessed = 100
    /// Rows that `find` takes at a time from outside the view.
    package var page = 500
    /// Children asked at each end of a table for what is no row.
    package var beside = 200
    /// So few elements are nearly none.
    package var few = 30
    /// For an Electron program to build its elements, once.
    package var waking = Duration.seconds(5)
    package init() {}
}

/// #3063: one look through a part of a window. Each element is asked once, however often the program lists it, and the first
/// question that gets no answer in time ends it all.
struct AppWalk<Tree: AppTree> {
    typealias Element = Tree.Element
    enum Aim { case nodes(max: Int, find: String?), secrets }

    /// `above`: the place in `links` of the one it was found in. `isBeside`: a child of a table that is no row.
    private struct Step { var element: Element, depth: Int, home: Element, above: Int?, isBeside = false, areas: [Element] = [] }
    /// A list of which not all is looked at. `next`: where `find` goes on.
    private struct Rows { var element: Element, list: AppList, total: Int, taken: Int, next: Int, depth: Int, home: Element, node: Int?, link: Int, areas: [Element] }
    /// One that was looked into. `isMute`: its words may be put together from a field below that is secret only to us.
    private struct Link { var above: Int?, node: Int?, isCounted: Bool, hasOwnWords: Bool, isMute = false }
    /// A text field or a remembered element. `isTold`: as a plain one.
    private struct Seen { var element: Element, home: Element, facts: AppFacts, isTold: Bool }

    private let tree: Tree, limits: AppReadLimits, aim: Aim, end: ContinuousClock.Instant, now: () -> ContinuousClock.Instant
    private let memory: AppMemory<Element>
    /// Of the window, on the screen.
    private let frame: CGRect?
    private let find: String?, most: Int, maxElements: Int
    private var known: Set<Element> = [], stack: [Step] = [], rows: [Rows] = [], links: [Link] = [], seen: [Seen] = []
    private var met: Set<Element> = []
    /// Windows, sheets, drawers and popovers of which this look began at the top.
    private var whole: Set<Element> = []

    /// Where the windows were on the screen when their elements were asked.
    private(set) var frames: [Element: CGRect?] = [:]
    private(set) var walked = 0
    private(set) var nodes: [AppNode] = [], entries: [AppEntry<Element>] = []
    private(set) var left = AppLeftOut()
    var secrets = AppSecrets(), title = ""
    private(set) var sheets: [Element] = []

    init(_ tree: Tree, _ limits: AppReadLimits, _ aim: Aim, window: Element, frame: CGRect?, memory: AppMemory<Element>, now: @escaping () -> ContinuousClock.Instant) {
        (self.tree, self.limits, self.aim, self.memory, self.now) = (tree, limits, aim, memory, now)
        self.frame = frame.flatMap { AppBox.isPlace($0) ? $0 : nil }
        frames.updateValue(frame, forKey: window)
        switch aim {
        case .nodes(let max, let find):
            (most, self.find) = (max, find.map(AppText.folded).flatMap { $0.isEmpty ? nil : $0 })
            (maxElements, end) = (limits.elements, now() + limits.time)
        case .secrets:
            (most, find) = (0, nil)
            (maxElements, end) = (limits.coverElements, now() + limits.coverTime)
        }
    }

    /// `areas`: the scroll areas around `element`.
    mutating func run(from element: Element, home: Element, areas: [Element]) throws(AppReadFailure) {
        known.insert(element)
        stack = [Step(element: element, depth: 0, home: home, above: nil, areas: areas)]
        while left.stopped == nil {
            if Task.isCancelled { throw .cancelled }
            guard let step = stack.popLast() else {
                if try takeMore() { continue }
                break
            }
            guard walked < maxElements else { stack.append(step); left.stopped = "elements"; break }
            walked += 1
            try visit(step)
        }
        left.elements += stack.count
        for list in rows {
            let more = list.total - list.taken
            guard more > 0 else { continue }
            left.rows += more
            if let node = list.node, nodes.indices.contains(node) { nodes[node].more = more }
        }
        if left.stopped != nil || left.elements > 0 { secrets.isComplete = false }
        for step in stack where memory.guards(step.home) { mute(step.above) }
        dropWords()
    }

    /// One question; nil also when it failed alone, which is counted, or when the time is over.
    private mutating func ask<T>(_ question: () throws(AppAskFailure) -> T?) throws(AppReadFailure) -> T? {
        guard now() < end else { left.stopped = "time"; return nil }
        do { return try question() } catch {
            switch error {
            case .unresponsive: throw .unresponsive
            case .denied: throw .denied
            case .gone, .unread:
                guard tree.isRunning() else { throw .ended }
                // The program may have put a new one in the place of one that is gone, and that one was never seen.
                if error == .unread { left.unread += 1 } else { secrets.isComplete = false }
                return nil
            }
        }
    }

    private mutating func visit(_ step: Step) throws(AppReadFailure) {
        let tree = tree, element = step.element, failed = left.unread
        guard let facts = try ask({ () throws(AppAskFailure) in try tree.facts(of: element) }) else {
            // Nobody knows what it is, so it may be a password field too.
            if left.stopped != nil { left.elements += 1 } else if left.unread > failed { secrets.places.append(.unknown) }
            if memory.guards(step.home) { mute(step.above) }
            return
        }
        let isHome = facts.role.map(AppRole.homes.contains) == true, home = isHome ? element : step.home
        if isHome || element == step.home { whole.insert(home) }
        if isHome { open(home, facts.box) }
        if facts.role == "AXSheet", step.above != nil {   // not the one the look began at
            secrets.hasSheet = true
            sheets.append(element)
        }
        // Before anything else is asked of it: its value may be a password.
        let isSecret = try judge(element, facts, home)
        if isSecret { secrets.places.append(place(facts.box).map { .at($0) } ?? .unknown) }
        // What is in a password field is not looked at: it could be its text. One of an unknown kind is looked into, or a
        // whole part of the window would be missing, but not when people type into it.
        let isField = facts.isSecure || isSecret && (AppRole.typed.contains(facts.role ?? "") || memory.isField(element))
        if isField, !facts.isSecure { mute(step.above) }
        // The cells of a column are those of the rows.
        if step.isBeside, facts.role == "AXColumn", !isSecret { return }
        var node: Int?
        let counted = left.nodes
        if case .nodes = aim { node = try tell(step, facts, home, isSecret: isSecret) }
        if left.stopped != nil {
            if memory.guards(home) { mute(step.above) }
            return
        }
        if isField { return }
        links.append(Link(above: step.above, node: node, isCounted: left.nodes > counted, hasOwnWords: isHome || facts.role == "AXWebArea"))
        try enter(element, facts, node: node, depth: step.depth + (node == nil ? 0 : 1), home: home, areas: (isHome ? [] : step.areas) + (facts.role == "AXScrollArea" ? [element] : []))
    }

    private func place(_ box: CGRect?) -> CGRect? {
        guard let box, let frame, AppBox.isPlace(box) else { return nil }
        return box.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    // MARK: what was a password field once (#3111)

    /// From the corner of its own window; nil also for an empty one, as a hidden field has.
    private func place(_ box: CGRect?, in home: Element) -> CGRect? {
        guard let box, let frame = frames[home] ?? nil, AppBox.isPlace(box), AppBox.isPlace(frame), box.width > 0, box.height > 0 else { return nil }
        return box.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    private func size(of home: Element) -> CGSize? { (frames[home] ?? nil).flatMap { AppBox.isPlace($0) ? $0.size : nil } }

    private mutating func open(_ home: Element, _ box: CGRect?) {
        if !frames.keys.contains(home) { frames.updateValue(box, forKey: home) }
    }

    /// A look that began below its window does not know where that is.
    private mutating func open(_ home: Element) throws(AppReadFailure) {
        guard !frames.keys.contains(home) else { return }
        let tree = tree
        let facts = try ask { () throws(AppAskFailure) in try tree.facts(of: home) }
        open(home, facts?.box)
    }

    /// Whether it is a password field, was one, or is or may be the successor of one.
    private mutating func judge(_ element: Element, _ facts: AppFacts, _ home: Element) throws(AppReadFailure) -> Bool {
        let isKnown = facts.isSecret || memory.holds(element)
        guard isKnown || AppRole.typed.contains(facts.role ?? "") else { return false }
        var isSecret = isKnown
        if isKnown {
            try open(home)
            memory.found(element, facts, in: home, rect: place(facts.box, in: home), size: size(of: home))
        } else if memory.guards(home) || memory.knows(facts, in: home), !memory.isPlain(element, facts) {
            try open(home)
            let match = self.match(facts, home, isWhole: false)
            isSecret = match != .no
            if match == .yes { memory.found(element, facts, in: home, rect: place(facts.box, in: home), size: size(of: home)) }
        }
        seen.append(Seen(element: element, home: home, facts: facts, isTold: !isSecret))
        met.insert(element)
        return isSecret
    }

    /// One without a place may be anywhere; it is judged again once it has one.
    private func match(_ facts: AppFacts, _ home: Element, isWhole: Bool) -> AppMemory<Element>.Match {
        guard let rect = place(facts.box, in: home) else { return .maybe }
        return memory.match(rect, AppMemory<Element>.name(facts), in: home, size: size(of: home), met: met, isWhole: isWhole)
    }

    /// After the look, with all password fields known. `moved`: the windows that did not stand still, whose places say nothing. True: a
    /// field was told as a plain one that is or may be a password field, so nothing of this look may be used.
    mutating func settle(moved: Set<Element>) -> Bool {
        if !moved.isEmpty { secrets.isComplete = false }
        let isAll = secrets.isComplete && left.unread == 0
        var isLate = false, plain: [Seen] = [], isNew = true
        while isNew {   // one found here has a place and a name too
            (isNew, plain) = (false, [])
            for one in seen where !memory.holds(one.element) && !memory.isPlain(one.element, one.facts) {
                let isGuarded = memory.guards(one.home) || memory.knows(one.facts, in: one.home)
                let match: AppMemory<Element>.Match = !isGuarded ? .no : moved.contains(one.home) ? .maybe : self.match(one.facts, one.home, isWhole: isAll && whole.contains(one.home))
                if match != .no, one.isTold { isLate = true }
                if match == .yes {
                    memory.found(one.element, one.facts, in: one.home, rect: place(one.facts.box, in: one.home), size: size(of: one.home))
                    isNew = true
                } else if match == .no, place(one.facts.box, in: one.home) != nil { plain.append(one) }
            }
        }
        for one in seen where moved.contains(one.home) { memory.doubt(one.element, in: one.home) }
        if isLate { return true }
        // Also one that a doubt hid in this look: the next one tells it.
        for one in plain { memory.meet(one.element, one.facts) }
        for one in seen where one.facts.isKindKnown { memory.letGo(one.element) }
        if isAll {
            for home in whole where memory.homes.contains(home) {
                let here = seen.filter { $0.home == home }.map { (element: $0.element, facts: $0.facts, rect: place($0.facts.box, in: home)) }
                memory.forget(in: home, size: size(of: home), seen: Dictionary(here.filter { memory.holds($0.element) }.map { ($0.element, $0.rect) }, uniquingKeysWith: { first, _ in first }),
                              texts: here.filter { $0.facts.isSecure || AppRole.typed.contains($0.facts.role ?? "") }.map { ($0.element, $0.rect, AppMemory<Element>.name($0.facts)) })
            }
        }
        // A full memory may miss the next field, so no look is complete for a picture then. It still forgets, above, or it stayed full.
        if memory.isFull { secrets.isComplete = false }
        return false
    }

    private mutating func mute(_ link: Int?) {
        var at = link
        while let i = at, !links[i].isMute {
            links[i].isMute = true
            at = links[i].above
        }
    }

    /// With `find` such a node is not told at all, nor counted: that it was found would say what its words are.
    private mutating func dropWords() {
        var over: Set<Int> = []
        for link in links where link.isMute && !link.hasOwnWords {
            if let node = link.node {
                (nodes[node].label, nodes[node].text, nodes[node].value) = (nil, nil, nil)
                if find != nil { over.insert(node) }
            } else if link.isCounted, find != nil { left.nodes -= 1 }
        }
        guard !over.isEmpty else { return }
        nodes = nodes.enumerated().filter { !over.contains($0.offset) }.map(\.element)
        entries = entries.enumerated().filter { !over.contains($0.offset) }.map(\.element)
    }

    // MARK: what is below

    private mutating func enter(_ element: Element, _ facts: AppFacts, node: Int?, depth: Int, home: Element, areas: [Element]) throws(AppReadFailure) {
        var below: [Element] = [], beside: [Element] = []
        let lists: (seen: AppList, all: AppList)? = switch facts.role {
        case "AXTable", "AXOutline": (.visibleRows, .rows)
        case "AXList", "AXGrid": (.visibleChildren, .children)
        default: nil
        }
        let tree = tree, failed = left.unread, link = links.count - 1, unseen = left.elements
        if let lists, let all = try ask({ () throws(AppAskFailure) in try tree.list(lists.all, of: element, from: 0, limit: 1) }), all.total > 0 {
            if lists.all == .rows, let header = try ask({ () throws(AppAskFailure) in try tree.link(.header, of: element) }) { below.append(header) }
            let room = room
            var seen = try ask { () throws(AppAskFailure) in try tree.list(lists.seen, of: element, from: 0, limit: room) }
            if seen == nil {   // it does not say which are in view
                let count = min(limits.guessed, room)
                seen = try ask { () throws(AppAskFailure) in try tree.list(lists.all, of: element, from: 0, limit: count) }
                if all.total > count { secrets.isComplete = false }
            } else if let seen, seen.total > seen.elements.count { secrets.isComplete = false }
            let shown = seen?.elements ?? []
            if shown.isEmpty { secrets.isComplete = false }   // it has some, so some may be in view
            if shown.count < all.total {
                rows.append(Rows(element: element, list: lists.all, total: all.total, taken: shown.count, next: 0, depth: depth, home: home, node: node, link: link, areas: areas))
            }
            below += shown
            if lists.all == .rows { beside = try others(in: element, isAllShown: shown.count >= all.total) }
        } else if left.stopped == nil {
            let room = room
            if let all = try ask({ () throws(AppAskFailure) in try tree.list(.children, of: element, from: 0, limit: room) }) {
                below = all.elements
                left.elements += max(0, all.total - all.elements.count)
            }
        }
        if left.unread > failed || left.stopped != nil { secrets.isComplete = false }
        if left.unread > failed || left.stopped != nil || left.elements > unseen, memory.guards(home) { mute(link) }
        let taken = Set(below)
        push(beside.filter { !taken.contains($0) }, depth: depth, home: home, link: link, areas: areas, isBeside: true)
        push(below, depth: depth, home: home, link: link, areas: areas)
    }

    /// The children of a table that are no rows, as a field laid over the cell that is edited. Rows and children are compared at
    /// both ends only, four lists at most however long the table is; what may stand between them is counted as not looked at.
    private mutating func others(in table: Element, isAllShown: Bool) throws(AppReadFailure) -> [Element] {
        let tree = tree, some = min(limits.beside, room)
        guard let head = try ask({ () throws(AppAskFailure) in try tree.list(.children, of: table, from: 0, limit: some) }), head.total > 0,
              let first = try ask({ () throws(AppAskFailure) in try tree.list(.rows, of: table, from: 0, limit: some) }) else { return [] }
        var children = head.elements, rows = Set(first.elements)
        if head.total > some {
            let from = max(some, head.total - some), rowsFrom = max(0, first.total - some)
            children += try ask({ () throws(AppAskFailure) in try tree.list(.children, of: table, from: from, limit: some) })?.elements ?? []
            rows.formUnion(try ask({ () throws(AppAskFailure) in try tree.list(.rows, of: table, from: rowsFrom, limit: some) })?.elements ?? [])
        }
        let others = children.filter { !rows.contains($0) }, hasRows = others.count < children.count
        // Where the rows are not among the children but below one, looking into that one would read them all.
        guard hasRows || isAllShown else { left.elements += head.total; return [] }
        left.elements += max(0, head.total - (hasRows ? first.total : 0) - others.count)
        return others
    }

    /// More than this is never looked at, so it is not fetched either.
    private var room: Int { max(1, maxElements - known.count + 1) }

    /// How many of them were not known yet.
    @discardableResult private mutating func push(_ elements: [Element], depth: Int, home: Element, link: Int, areas: [Element], isBeside: Bool = false) -> Int {
        let fresh = elements.filter { known.insert($0).inserted }
        stack += fresh.reversed().map { Step(element: $0, depth: depth, home: home, above: link, isBeside: isBeside, areas: areas) }
        return fresh.count
    }

    /// `find` goes on outside the view when all in it was looked at. False: nothing is left.
    private mutating func takeMore() throws(AppReadFailure) -> Bool {
        guard find != nil, let i = rows.firstIndex(where: { $0.next < $0.total && $0.taken < $0.total }) else { return false }
        let list = rows[i], tree = tree, count = min(limits.page, room)
        let page = try ask { () throws(AppAskFailure) in try tree.list(list.list, of: list.element, from: list.next, limit: count) }
        guard let page, !page.elements.isEmpty else { rows[i].next = list.total; return left.stopped == nil }
        rows[i].next += page.elements.count
        rows[i].taken = min(list.total, list.taken + push(page.elements, depth: list.depth, home: list.home, link: list.link, areas: list.areas))
        return true
    }

    // MARK: what is told

    /// The place of its node; nil when it is not told.
    private mutating func tell(_ step: Step, _ facts: AppFacts, _ home: Element, isSecret: Bool) throws(AppReadFailure) -> Int? {
        let role = facts.role ?? "", element = step.element, tree = tree
        if AppRole.parts.contains(role) || facts.subrole.map(AppRole.parts.contains) == true { return nil }
        var node = AppNode(role: AppRole.word(facts), depth: step.depth), words: [String?] = [facts.title, facts.help, facts.placeholder]
        node.label = AppText.field(facts.title) ?? facts.subrole.flatMap { AppRole.names[$0] } ?? AppText.field(facts.help) ?? AppText.field(facts.placeholder)
        let isFull = nodes.count >= most && find == nil   // then it is only counted
        if isSecret {
            node.secret = true
            if !facts.isSecret, AppRole.typed.contains(role) || memory.isField(element) {
                node.role = AppRole.password
                // The name of a text field is its own; that of a label or a button can be its text.
                if !AppRole.typed.contains(role) { (node.label, words) = (nil, []) }
            }
            if !isFull, let letters = try ask({ () throws(AppAskFailure) in try tree.letters(in: element) }), letters > 0 { node.filled = true }
        } else if AppRole.valued.contains(role), !isFull {
            if let value = try ask({ () throws(AppAskFailure) in try tree.value(of: element) }) { words.append(take(value, role, &node)) }
            if role == "AXStaticText" {
                if node.text == nil { (node.text, node.label) = (node.label, nil) }
                if node.text == nil { return nil }
            }
        } else if AppRole.quiet.contains(role) || node.role == "other", node.label == nil || role != "AXImage" {
            // Where a name is missing or the kind says little, whether it can be pressed decides.
            let canPress = try ask({ () throws(AppAskFailure) in try tree.actions(of: element) })?.contains("AXPress") == true
            if canPress { node.role = "clickable" } else if node.label == nil { return nil }
        }
        if left.stopped != nil { left.elements += 1; return nil }   // half read
        if let find, !words.contains(where: { $0.map { AppText.folded($0).contains(find) } == true }) { return nil }
        if nodes.count >= most { left.nodes += 1; return nil }
        if facts.enabled == false { node.disabled = true }
        if facts.focused == true { node.focused = true }
        if facts.selected == true { node.selected = true }
        node.expanded = facts.expanded ?? node.expanded
        node.box = place(facts.box).flatMap { AppBox($0) }
        nodes.append(node)
        entries.append(AppEntry(element: element, home: home, role: facts.role, isSecret: isSecret, areas: step.areas))
        return nodes.count - 1
    }

    /// The whole text of the value, for `find`.
    private func take(_ value: AppValue, _ role: String, _ node: inout AppNode) -> String? {
        switch (role, value) {
        case ("AXCheckBox", .number(let n)), ("AXRadioButton", .number(let n)): node.checked = n == 1
        case ("AXDisclosureTriangle", .number(let n)): node.expanded = n == 1
        case ("AXStaticText", .text(let text)): node.text = AppText.field(text); return text
        case (_, .text(let text)): node.value = AppText.field(text); return text
        case (_, .number(let n)):
            let text = Int(exactly: n).map(String.init) ?? String(n)
            node.value = text
            return text
        }
        return nil
    }
}

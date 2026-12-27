import CoreGraphics
import Foundation

package struct AppReadLimits: Sendable {
    /// Elements that one look asks.
    package var elements = 5_000
    /// For one look; no question begins after it, and one takes a second at most.
    package var time = Duration.seconds(5)
    /// Of an answer, as JSON.
    package var bytes = 64 * 1024
    /// Rows asked when a list does not say which are in view.
    package var guessed = 100
    /// Rows that `find` takes at a time from outside the view.
    package var page = 500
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

    private struct Step { var element: Element, depth: Int, home: Element }
    /// A list of which not all is looked at. `next`: where `find` goes on.
    private struct Rows { var element: Element, list: AppList, total: Int, taken: Int, next: Int, depth: Int, home: Element, node: Int? }

    private let tree: Tree, limits: AppReadLimits, aim: Aim, end: ContinuousClock.Instant, now: () -> ContinuousClock.Instant
    /// Of the window, on the screen.
    private let frame: CGRect?
    private let find: String?, most: Int
    private var known: Set<Element> = [], stack: [Step] = [], rows: [Rows] = []

    private(set) var walked = 0
    private(set) var nodes: [AppNode] = [], entries: [AppEntry<Element>] = []
    private(set) var left = AppLeftOut()
    private(set) var secrets = AppSecrets()

    init(_ tree: Tree, _ limits: AppReadLimits, _ aim: Aim, frame: CGRect?, now: @escaping () -> ContinuousClock.Instant) {
        (self.tree, self.limits, self.aim, self.now) = (tree, limits, aim, now)
        self.frame = frame.flatMap { AppBox.isPlace($0) ? $0 : nil }
        end = now() + limits.time
        switch aim {
        case .nodes(let max, let find): (most, self.find) = (max, find.map(AppText.folded).flatMap { $0.isEmpty ? nil : $0 })
        case .secrets: (most, find) = (0, nil)
        }
    }

    mutating func run(from element: Element, home: Element) throws(AppReadFailure) {
        known.insert(element)
        stack = [Step(element: element, depth: 0, home: home)]
        while left.stopped == nil {
            if Task.isCancelled { throw .cancelled }
            guard let step = stack.popLast() else {
                if try takeMore() { continue }
                break
            }
            guard walked < limits.elements else { stack.append(step); left.stopped = "elements"; break }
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
                if error == .unread { left.unread += 1 }
                return nil
            }
        }
    }

    private mutating func visit(_ step: Step) throws(AppReadFailure) {
        let tree = tree, element = step.element, failed = left.unread
        guard let facts = try ask({ () throws(AppAskFailure) in try tree.facts(of: element) }) else {
            // Nobody knows what it is, so it may be a password field too. One that is gone is none.
            if left.stopped != nil { left.elements += 1 } else if left.unread > failed { secrets.places.append(.unknown) }
            return
        }
        if facts.isSecret { secrets.places.append(place(facts.box).map { .at($0) } ?? .unknown) }
        let home = facts.role.map(AppRole.homes.contains) == true ? element : step.home
        var node: Int?
        if case .nodes = aim { node = try tell(step, facts, home) }
        // What is in a password field is not looked at: it could be its text. One of an unknown kind is looked into, or a
        // whole part of the window would be missing.
        if left.stopped != nil || facts.role == AppFacts.secret || facts.subrole == AppFacts.secret { return }
        try enter(element, facts, node: node, depth: step.depth + (node == nil ? 0 : 1), home: home)
    }

    private func place(_ box: CGRect?) -> CGRect? {
        guard let box, let frame, AppBox.isPlace(box) else { return nil }
        return box.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    // MARK: what is below

    private mutating func enter(_ element: Element, _ facts: AppFacts, node: Int?, depth: Int, home: Element) throws(AppReadFailure) {
        var below: [Element] = []
        let lists: (seen: AppList, all: AppList)? = switch facts.role {
        case "AXTable", "AXOutline": (.visibleRows, .rows)
        case "AXList", "AXGrid": (.visibleChildren, .children)
        default: nil
        }
        let tree = tree, failed = left.unread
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
            if shown.count < all.total {
                rows.append(Rows(element: element, list: lists.all, total: all.total, taken: shown.count, next: 0, depth: depth, home: home, node: node))
            }
            below += shown
        } else if left.stopped == nil {
            let room = room
            if let all = try ask({ () throws(AppAskFailure) in try tree.list(.children, of: element, from: 0, limit: room) }) {
                below = all.elements
                left.elements += max(0, all.total - all.elements.count)
            }
        }
        if left.unread > failed || left.stopped != nil { secrets.isComplete = false }
        push(below, depth: depth, home: home)
    }

    /// More than this is never looked at, so it is not fetched either.
    private var room: Int { max(1, limits.elements - known.count + 1) }

    /// How many of them were not known yet.
    @discardableResult private mutating func push(_ elements: [Element], depth: Int, home: Element) -> Int {
        let fresh = elements.filter { known.insert($0).inserted }
        stack += fresh.reversed().map { Step(element: $0, depth: depth, home: home) }
        return fresh.count
    }

    /// `find` goes on outside the view when all in it was looked at. False: nothing is left.
    private mutating func takeMore() throws(AppReadFailure) -> Bool {
        guard find != nil, let i = rows.firstIndex(where: { $0.next < $0.total && $0.taken < $0.total }) else { return false }
        let list = rows[i], tree = tree, count = min(limits.page, room)
        let page = try ask { () throws(AppAskFailure) in try tree.list(list.list, of: list.element, from: list.next, limit: count) }
        guard let page, !page.elements.isEmpty else { rows[i].next = list.total; return left.stopped == nil }
        rows[i].next += page.elements.count
        rows[i].taken = min(list.total, list.taken + push(page.elements, depth: list.depth, home: list.home))
        return true
    }

    // MARK: what is told

    /// The place of its node; nil when it is not told.
    private mutating func tell(_ step: Step, _ facts: AppFacts, _ home: Element) throws(AppReadFailure) -> Int? {
        let role = facts.role ?? "", element = step.element, tree = tree
        if AppRole.parts.contains(role) || facts.subrole.map(AppRole.parts.contains) == true { return nil }
        var node = AppNode(role: AppRole.word(facts), depth: step.depth), words: [String?] = [facts.title, facts.help, facts.placeholder]
        node.label = AppText.field(facts.title) ?? facts.subrole.flatMap { AppRole.names[$0] } ?? AppText.field(facts.help) ?? AppText.field(facts.placeholder)
        let isFull = nodes.count >= most && find == nil   // then it is only counted
        if facts.isSecret {
            node.secret = true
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
        entries.append(AppEntry(element: element, home: home, role: facts.role, isSecret: facts.isSecret))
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

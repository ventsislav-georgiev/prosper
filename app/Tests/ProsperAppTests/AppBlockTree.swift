import CoreGraphics
import Foundation
@testable import ProsperAppBlock

/// #3063: a made-up program for the rows of AppReader. No row asks a real one.
final class MadeUpElement: @unchecked Sendable {
    var facts: AppFacts
    var value: AppValue?
    var letters: Int?
    var actions: [String] = []
    var lists: [AppList: [MadeUpElement]] = [:]
    var links: [AppLink: MadeUpElement] = [:]
    /// Every question about it fails so.
    var failure: AppAskFailure?
    var valueFailure: AppAskFailure?
    /// Of a window, in the made-up window list.
    var id: UInt32?

    init(_ role: String, _ title: String? = nil, subrole: String? = nil, value: String? = nil, box: CGRect? = CGRect(x: 110, y: 220, width: 30, height: 10),
         _ children: [MadeUpElement] = []) {
        facts = AppFacts(role: role, subrole: subrole)
        (facts.title, facts.box) = (title, box)
        self.value = value.map { .text($0) }
        lists[.children] = children
    }

    static func text(_ words: String) -> MadeUpElement { MadeUpElement("AXStaticText", value: words) }
}

/// Every question is one step of a made-up clock, a hanging one a second, so no row waits.
final class MadeUpTree: AppTree, @unchecked Sendable {
    /// Always another object for the same element, as the system gives them: only comparing tells.
    struct Element: Hashable, @unchecked Sendable {
        final class Copy { let of: MadeUpElement; init(_ of: MadeUpElement) { self.of = of } }
        let copy: Copy
        init(_ of: MadeUpElement) { copy = Copy(of) }
        var made: MadeUpElement { copy.of }
        static func == (a: Element, b: Element) -> Bool { a.made === b.made }
        func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(made)) }
    }

    let app = MadeUpElement("AXApplication"), window: MadeUpElement
    private let lock = NSLock(), start = ContinuousClock.now
    private var time = Duration.zero
    var cost = Duration.microseconds(10)
    var isThere = true
    /// Runs before each question about facts, with how many there were.
    var beforeFacts: (Int) -> Void = { _ in }
    private(set) var asked = 0, hung = 0, valuesOf: [ObjectIdentifier] = [], manual: [Bool] = [], queues: Set<String> = [], wasOnMain = false
    var onManual: (Bool) throws(AppAskFailure) -> Bool = { _ throws(AppAskFailure) in true }

    init(_ children: [MadeUpElement]) {
        window = MadeUpElement("AXWindow", "Notes", subrole: "AXStandardWindow", box: CGRect(x: 100, y: 200, width: 400, height: 300), children)
        app.lists[.windows] = [window]
        app.links[.focusedWindow] = window
        for child in children { child.links[.window] = window }
    }

    var program: Element { Element(app) }
    func isRunning() -> Bool { isThere }
    var now: ContinuousClock.Instant { lock.withLock { start + time } }
    func waits(_ duration: Duration) { lock.withLock { time += duration } }

    /// All questions of every kind.
    private(set) var questions = 0

    private func ask(_ element: Element) throws(AppAskFailure) -> MadeUpElement {
        questions += 1
        queues.insert(String(cString: __dispatch_queue_get_label(nil)))
        wasOnMain = wasOnMain || Thread.isMainThread
        waits(element.made.failure == .unresponsive ? .seconds(1) : cost)
        guard isThere else { throw .unread }   // as a quick kAXErrorCannotComplete
        if let failure = element.made.failure {
            if failure == .unresponsive { hung += 1 }
            throw failure
        }
        return element.made
    }

    func facts(of element: Element) throws(AppAskFailure) -> AppFacts {
        asked += 1
        beforeFacts(asked)
        return try ask(element).facts
    }
    func value(of element: Element) throws(AppAskFailure) -> AppValue? {
        valuesOf.append(ObjectIdentifier(element.made))
        kept.append(element.made)
        if let failure = element.made.valueFailure { throw failure }
        return try ask(element).value
    }
    func letters(in element: Element) throws(AppAskFailure) -> Int? { try ask(element).letters }
    func actions(of element: Element) throws(AppAskFailure) -> [String] { try ask(element).actions }
    func list(_ list: AppList, of element: Element, from: Int, limit: Int) throws(AppAskFailure) -> AppElements<Element>? {
        guard let all = try ask(element).lists[list] else { return nil }
        return AppElements(all.dropFirst(from).prefix(limit).map(Element.init), total: all.count)
    }
    func link(_ link: AppLink, of element: Element) throws(AppAskFailure) -> Element? { try ask(element).links[link].map(Element.init) }
    func id(of window: Element) throws(AppAskFailure) -> UInt32? { try ask(window).id }
    func setManualAccessibility(_ isOn: Bool) throws(AppAskFailure) -> Bool {
        manual.append(isOn)
        return try onManual(isOn)
    }

    func reader(isElectron: Bool = false, _ change: (inout AppReadLimits) -> Void = { _ in }) -> AppReader<MadeUpTree> {
        var limits = AppReadLimits()
        change(&limits)
        return AppReader(self, isElectron: isElectron, limits: limits, now: { self.now }, pause: { self.waits($0) })
    }
    /// Or a new element could get the address of one that was asked.
    private var kept: [MadeUpElement] = []
    func wasValueAsked(_ element: MadeUpElement) -> Bool { valuesOf.contains(ObjectIdentifier(element)) }
}

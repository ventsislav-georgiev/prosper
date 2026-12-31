import Foundation
import ProcessMemoryCore

/// #3434: the window's undo and that of one KeptList go step by step together, also where a step needs the answer of the tool.
@MainActor
final class KeptUndoSteps {
    /// Lives as long as its step does, since the step holds it. The window can outlive the list.
    private final class Link {
        weak var steps: KeptUndoSteps?
        let act: KeptAct
        init(_ steps: KeptUndoSteps, _ act: KeptAct) { (self.steps, self.act) = (steps, act) }
    }
    private struct Weak { weak var link: Link? }
    private struct Step { let act: KeptAct, back: Bool, opposite: Weak }

    var manager: () -> UndoManager? = { nil }
    /// #3461: what Undo says; nil: the words of the list.
    var name: String?
    private let locale: Locale
    private let has: (_ back: Bool) -> Bool
    /// `done` hears whether the list has the opposite step now.
    private let go: (_ back: Bool, _ done: @escaping @MainActor (Bool) -> Void) -> Void
    private var values: [Weak] = [], queue: [Step] = [], isGoing = false
    /// An answer for a program that is gone does not count.
    private var turn = 0

    init(locale: Locale, has: @escaping (Bool) -> Bool, go: @escaping (Bool, @escaping @MainActor (Bool) -> Void) -> Void) {
        (self.locale, self.has, self.go) = (locale, has, go)
    }

    /// The list has steps that the window has given out already.
    var isWaiting: Bool { isGoing || !queue.isEmpty }

    /// Each act of the list once.
    @discardableResult
    func register(_ act: KeptAct, back: Bool = true) -> AnyObject? { link(act, back) }
    /// #3450: the list has dropped this step, and so does the window.
    func forget(_ step: AnyObject?) { if let step { manager()?.removeAllActions(withTarget: step) } }

    private func link(_ act: KeptAct, _ back: Bool) -> Link? {
        guard let manager = manager() else { return nil }
        let link = Link(self, act)
        manager.registerUndo(withTarget: link) { [link] _ in MainActor.assumeIsolated { link.steps?.step(link.act, back) } }
        manager.setActionName(name ?? KeptWords.act(act, locale: locale))
        if act.kind == .value { values = values.filter { $0.link != nil } + [Weak(link: link)] }
        return link
    }

    /// The opposite step has to come now: the window takes it as one only while it goes back itself.
    private func step(_ act: KeptAct, _ back: Bool) {
        guard isWaiting || has(back) else { return }
        queue.append(Step(act: act, back: back, opposite: Weak(link: link(act, !back))))
        goOn()
    }

    private func goOn() {
        guard !isGoing, !queue.isEmpty else { return }
        let step = queue.removeFirst(), mine = turn
        isGoing = true
        go(step.back) { [weak self] isDone in
            guard let self, turn == mine else { return }
            isGoing = false
            if !isDone, let link = step.opposite.link { manager()?.removeAllActions(withTarget: link) }
            goOn()
        }
    }

    /// The program is gone, and the list has forgotten its steps with values.
    func forgetValues() {
        for value in values { if let link = value.link { manager()?.removeAllActions(withTarget: link) } }
        (values, isGoing) = ([], false)
        queue.removeAll { $0.act.kind == .value }
        turn += 1
        goOn()
    }
}

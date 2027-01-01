import Foundation
import ProcessMemoryCore

/// #3461: one write of the window of the bytes, with its own undo. The hand of the lab writes it and takes it back, as it does the
/// values of results: one after the other with those, and back only over the bytes that were written.
@MainActor
final class ProcessLabBytesWrite: ProcessLabWritten {
    static let name = "Typed Bytes"
    /// Bytes that a message shows at most.
    static let mostShown = 16

    private(set) var list = KeptList()
    private(set) lazy var steps = KeptUndoSteps(locale: locale, has: { [weak self] in ($0 ? self?.list.undoAct : self?.list.redoAct)?.kind == .value }, go: { [weak self] back, done in
        guard let self, let hand else { return done(false) }
        others = nil
        hand.goBack(self, back) { [weak self] isDone in
            if isDone, let self { tell("\(back ? "Took back" : "Wrote again") \(size) at \(PlaceText.hex(typed.start)).\(heldWords.map { " " + $0 } ?? "")") }
            done(isDone)
        }
    })
    let canPutBackAnyway = false
    private let typed: ByteTyped, locale: Locale, row: KeptID, isWritten: ([UInt8], UInt64) -> Void, tell: (String?) -> Void
    private weak var hand: ProcessLabHand?
    /// What lies there instead of the bytes that were seen.
    private var others: [UInt8]?, isTakenBack = false, isOver = false
    private var size: String { typed.bytes.count == 1 ? "1 byte" : "\(typed.bytes.count.formatted(.number.locale(locale))) bytes" }
    /// #3477: the tool writes a held value again a moment later. nil: the kept list holds none there.
    private var heldWords: String? { typed.range.flatMap { hand?.heldWords(in: $0) } }

    /// nil: that many cannot be written at once.
    init?(_ typed: ByteTyped, _ hand: ProcessLabHand, locale: Locale, manager: @escaping () -> UndoManager?, isWritten: @escaping ([UInt8], UInt64) -> Void, tell: @escaping (String?) -> Void) {
        guard let length = KeptLength(typed.bytes.count), typed.seen.count == typed.bytes.count else { return nil }
        var list = KeptList()
        guard let row = try? list.add([KeptContent(data: KeptData(place: .address(typed.start), kind: .bytes(length)))]).first else { return nil }
        // The bytes that the person saw: only over them it is written.
        list.take([typed.seen], for: list.reads(for: [row]))
        (self.typed, self.hand, self.locale, self.row, self.isWritten, self.tell, self.list) = (typed, hand, locale, row, isWritten, tell, list)
        steps.manager = manager
        steps.name = Self.name
    }

    func start(_ done: @escaping @MainActor (ByteTyped.End) -> Void) {
        guard let hand else { return done(.refused) }
        tell(nil)
        hand.overwrite(row, with: ByteTyped.text(typed.bytes), in: self) { [weak self] report in
            guard let self, !isOver else { return }
            isTakenBack = true          // from now on only the undo and the redo come here
            if report?.changed ?? 0 > 0 {
                if let heldWords { tell("Wrote \(size) at \(PlaceText.hex(typed.start)). \(heldWords)") }
                return done(.written)
            }
            if let others { return done(.again(over: others)) }
            if report == nil { tell("Nothing was written: changing is not allowed any more.") }
            done(report == nil ? .again(over: typed.seen) : .refused)
        }
    }

    /// The window is closed or the program gone. What was not begun is never begun, what is under way ends in the tool, and no undo of
    /// it is left: without its row nothing can be written, and without a manager no step comes.
    func forget() {
        isOver = true
        steps.forgetValues()
        steps.manager = { nil }
        (list, others) = (KeptList(), nil)
    }

    func edit<T>(_ body: (inout KeptList) -> T) -> T { body(&list) }
    func show() {}
    func wrote(_ values: [UInt64: [UInt8]]) { for (address, bytes) in values { isWritten(bytes, address) } }
    var from: ProcessLabChangeFrom { .bytes }
    func found(_ now: [UInt8]) { others = now }
    /// The words of the hand are of values and rows; what lies there is said here.
    func say(_ text: String?) {
        guard let text, !isOver else { return }
        let what = isTakenBack ? "Nothing was changed" : "Nothing was written"
        guard let others else { return tell("\(what) at \(PlaceText.hex(typed.start)). \(note ?? text)") }
        tell("\(what): the program has other bytes at \(PlaceText.hex(typed.start)) by now, \(ByteTyped.text(others, most: Self.mostShown)).")
    }
    /// Why, without the count of rows in front.
    private var note: String? {
        switch list.note(of: row) {
        case .notChanged(let why)?, .notPutBack(let why)?: KeptWords.miss(why)
        case nil: nil
        }
    }
}

import AppKit
import SwiftUI

/// #3024: a button in the theme's solid colours. `isMarked`: Space presses it, in a question.
struct ProcessButton: View {
    let title: String
    var isOn = true
    var isMarked = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(Neon.font(12, weight: .semibold)).lineLimit(1).fixedSize()
                .foregroundStyle(Neon.textPrimary)              // `disabled` dims it
                .padding(.horizontal, sz(10)).padding(.vertical, sz(4))
                .background(RoundedRectangle(cornerRadius: sz(7)).fill(Neon.cardHi))
                .overlay(RoundedRectangle(cornerRadius: sz(7)).stroke(isMarked ? Neon.textPrimary : Neon.stroke, lineWidth: isMarked ? 2 : 1))
        }
        .buttonStyle(.plain)
        .disabled(!isOn)
    }
}

/// The programs that were not ended, suspended or resumed, one line each. Nothing while all went well.
struct ProcessEndResults: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var actions: ProcessActions

    var body: some View {
        if !actions.notes.isEmpty { ProcessResultBar(count: actions.notes.count, again: again, clear: { actions.clearNotes() }) { lines } }
    }

    private var again: ProcessBarAgain? {
        let failed = actions.failed
        guard !failed.isEmpty else { return nil }
        return ProcessBarAgain(title: ProcessActions.againTitle(failed.count), spoken: ProcessActions.againSpoken(failed)) { actions.tryAgain() }
    }

    private var lines: some View {
        LazyVStack(alignment: .leading, spacing: sz(4)) {
            ForEach(actions.notes) { note in
                HStack(spacing: sz(8)) {
                    Text(note.text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(6)
                    if note.offersForce { ProcessButton(title: "Force End\u{2026}") { actions.ask(force: true, [note.id]) } }
                    if note.isHidden { ProcessButton(title: "Show It") { actions.showHidden?(note.id) }.help("Take away what hides it, and choose it") }
                    if let more = note.more { ProcessButton(title: more.title) { actions.askMore(note) } }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// #3639: the button "Try Again" of a bar; `spoken`: its name for VoiceOver.
struct ProcessBarAgain {
    let title: String, spoken: String
    let press: () -> Void
}

/// #3149: what holds the lines, here and in the tab Services.
struct ProcessResultBar<Lines: View>: View {
    let count: Int
    var again: ProcessBarAgain?
    /// nil: there is nothing to clear.
    let clear: (() -> Void)?
    @ViewBuilder let lines: Lines

    var body: some View {
        HStack(alignment: .top, spacing: sz(8)) {
            if count <= 3 { lines } else { ScrollView { lines }.frame(height: sz(96)) }
            if let again {
                ProcessButton(title: again.title, action: again.press).help("The same once more, only for the programs where it failed")
                    .accessibilityLabel(again.spoken)
            }
            if let clear { ProcessButton(title: "Clear", action: clear).help("Take these lines away") }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.cardHi)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}

/// #3149: what the card asks: about programs, or about services.
protocol ProcessAsking {
    var title: String { get }
    var names: [String] { get }
    var warning: String { get }
    var hidden: String? { get }
    var leftOut: [String] { get }
    var verb: String { get }
    var spoken: String { get }
    /// The title of a third button, which does more than `verb`.
    var also: String? { get }
    /// #3670: programs of root and other users stand below the person's own, under a line of their own; more than fit in one run; what can come of it.
    var othersLine: String? { get }
    var othersNames: [String] { get }
    var tooMany: String? { get }
    var risk: String? { get }
}
extension ProcessAsking {
    var othersLine: String? { nil }
    var othersNames: [String] { [] }
    var tooMany: String? { nil }
    var risk: String? { nil }
}
extension EndQuestion: ProcessAsking { var also: String? { nil } }

/// The question over the whole window, while there is one.
struct ProcessQuestionLayer: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var actions: ProcessActions

    var body: some View {
        if let question = actions.question { ProcessQuestionCard(question: question) { actions.answer($0) }.id(actions.posed) } else if let card = actions.othersCard {
            ProcessQuestionCard(question: card) { [weak others = actions.others] in if $0 { others?.askAgain() } else { others?.giveUp() } }.id(card.title)
        }
    }
}

struct ProcessQuestionCard: View {
    let question: any ProcessAsking
    let answer: (Bool) -> Void
    var answerAlso: () -> Void = {}
    /// Tab moves the mark to the next button, Space presses the marked one. It starts on Cancel, 0.
    @State private var mark = 0
    private func press() { if mark == 2 { answerAlso() } else { answer(mark == 1) } }

    var body: some View {
        ZStack {
            QuestionKeys(spoken: question.spoken, cancel: { answer(false) }, turn: { mark = (mark + 1) % (question.verb.isEmpty ? 1 : question.also == nil ? 2 : 3) }, press: press)
            VStack(alignment: .leading, spacing: sz(10)) {
                Text(question.title).font(Neon.font(14, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                    .lineLimit(2).truncationMode(.middle).accessibilityAddTraits(.isHeader)
                ViewThatFits(in: .vertical) {
                    text
                    ScrollView { text }
                }
                HStack(spacing: sz(8)) {
                    Spacer(minLength: 0)
                    ProcessButton(title: "Cancel", isMarked: mark == 0) { answer(false) }.keyboardShortcut(.defaultAction).help("Do nothing (Esc)")
                    if !question.verb.isEmpty { ProcessButton(title: question.verb, isMarked: mark == 1) { answer(true) }.help(question.title) }
                    if let also = question.also { ProcessButton(title: also, isMarked: mark == 2) { answerAlso() }.help("\(question.verb), then end what runs") }
                }
            }
            .padding(sz(16))
            .frame(width: sz(400))
            .background(RoundedRectangle(cornerRadius: sz(10)).fill(Neon.card))
            .overlay(RoundedRectangle(cornerRadius: sz(10)).stroke(Neon.stroke, lineWidth: 1))
            .padding(sz(12))
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            if !question.names.isEmpty { list(question.names) }
            if let line = question.othersLine { Text(line).fixedSize(horizontal: false, vertical: true) }
            if !question.othersNames.isEmpty { list(question.othersNames) }
            Text(question.warning).fixedSize(horizontal: false, vertical: true)
            if let risk = question.risk { Text(risk).fixedSize(horizontal: false, vertical: true) }
            if let hidden = question.hidden { Text(hidden).fixedSize(horizontal: false, vertical: true) }
            if let more = question.tooMany { Text(more).fixedSize(horizontal: false, vertical: true) }
            if !question.leftOut.isEmpty { list(question.leftOut) }
        }
        .font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func list(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: sz(2)) {
            ForEach(Array(lines.enumerated()), id: \.offset) { Text($0.element).lineLimit(1).truncationMode(.middle) }
        }
    }
}

/// The shade under the question. It takes the keys and the clicks, so none reaches the table or the search field.
struct QuestionKeys: NSViewRepresentable {
    let spoken: String
    let cancel: () -> Void, turn: () -> Void, press: () -> Void

    func makeNSView(context: Context) -> QuestionKeysView { QuestionKeysView() }
    func updateNSView(_ view: QuestionKeysView, context: Context) {
        (view.cancel, view.turn, view.press) = (cancel, turn, press)
        view.setAccessibilityLabel(spoken)
    }
}

final class QuestionKeysView: NSView {
    var cancel: (() -> Void)?, turn: (() -> Void)?, press: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }
    /// Not a stop for Tab, which would not get on from here: AppKit makes the order of the views in this window itself.
    override var canBecomeKeyView: Bool { false }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()
    }

    /// Return and Escape are the safe answer, whichever button has the mark. Every other key ends here.
    override func keyDown(with event: NSEvent) {
        guard !event.isARepeat else { return }          // held since before the question
        switch event.keyCode {
        case 36, 76, 53: cancel?()
        case 48, 123, 124: turn?()
        case 49: press?()
        default: break
        }
    }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

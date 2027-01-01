import PracticeValues
import SwiftUI

/// #3556: left the nine steps, right the open one. No text is ever cut: it breaks into lines, and both sides scroll.
struct PracticeView: View {
    @ObservedObject var model: PracticeModel
    @Environment(\.colorScheme) private var scheme

    private var colors: PracticeColors { .of(scheme) }
    private var scale: CGFloat { model.size.scale }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView { list }.frame(width: 200 * scale).background(colors.side.color)
            Rectangle().fill(colors.line.color).frame(width: 1).accessibilityHidden(true)
            ScrollView { step.padding(20 * scale).frame(maxWidth: .infinity, alignment: .leading) }
                .id(model.step)   // another step begins at its top
        }
        .background(colors.ground.color)
    }

    private func words(_ text: String, _ size: CGFloat, _ tone: PracticeColors.Tone, _ weight: Font.Weight = .regular) -> some View {
        Text(verbatim: text).font(.system(size: size * scale, weight: weight)).foregroundStyle(tone.color).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: the steps

    private var list: some View {
        VStack(alignment: .leading, spacing: 2 * scale) { ForEach(PracticeModel.steps, id: \.self, content: row) }
            .padding(8 * scale).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ step: Int) -> some View {
        let isDone = model.done.contains(step), isOpen = model.step == step
        return Button { model.open(step) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6 * scale) {
                Image(systemName: isDone ? "checkmark.circle.fill" : "circle").font(.system(size: 13 * scale))
                    .foregroundStyle((isDone ? colors.good : colors.quiet).color)
                words("\(step). \(PracticeWords.title(step))", 13, colors.text, isOpen ? .semibold : .regular).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8 * scale).padding(.vertical, 6 * scale)
            .background((isOpen ? colors.chosen : colors.side).color, in: RoundedRectangle(cornerRadius: 6 * scale))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Step \(step), \(PracticeWords.title(step))")
        .accessibilityValue(isDone ? PracticeWords.done : PracticeWords.notDone)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    // MARK: the open one

    private var step: some View {
        VStack(alignment: .leading, spacing: 16 * scale) {
            VStack(alignment: .leading, spacing: 10 * scale) {
                words(PracticeWords.title(model.step), 20, colors.text, .semibold).accessibilityAddTraits(.isHeader)
                if model.shown.isDone {
                    HStack(spacing: 5 * scale) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 13 * scale)).foregroundStyle(colors.good.color).accessibilityHidden(true)
                        words(PracticeWords.done, 13, colors.good, .semibold)
                    }
                }
                words(model.words.task(model.step), 13, colors.text)
                thing.padding(.top, 4 * scale)
            }
            .accessibilityElement(children: .contain).accessibilityLabel(PracticeWords.title(model.step))
            if !PracticeWords.buttons(model.step).isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8 * scale) { ownButtons }
                    VStack(alignment: .leading, spacing: 8 * scale) { ownButtons }
                }
            }
            VStack(alignment: .leading, spacing: 4 * scale) {
                words(PracticeWords.happened, 12, colors.quiet, .semibold)
                words(model.shown.happened, 13, colors.text)
            }
            .modifier(PracticeSpoken(name: PracticeWords.happened, text: model.shown.happened))
            button(model.isHintOpen ? PracticeWords.hideHint : PracticeWords.showHint) { model.switchHint() }
            if model.isHintOpen { hint }
            button(PracticeWords.again) { model.startAgain() }
        }
    }

    private var hint: some View {
        VStack(alignment: .leading, spacing: 8 * scale) {
            ForEach(Array(model.words.hint(model.step).enumerated()), id: \.offset) { at, line in
                HStack(alignment: .firstTextBaseline, spacing: 6 * scale) {
                    words("\(at + 1).", 13, colors.quiet)
                    words(line, 13, colors.text)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var ownButtons: some View {
        ForEach(PracticeWords.buttons(model.step), id: \.rawValue) { one in button(PracticeWords.name(one)) { model.press(one) } }
    }

    private func button(_ title: String, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run).buttonStyle(PracticeButtonStyle(colors: colors, scale: scale))
    }

    // MARK: the thing itself

    @ViewBuilder private var thing: some View {
        switch model.shown.thing {
        case .values(let values):
            VStack(alignment: .leading, spacing: 8 * scale) {
                ForEach(values, id: \.name) { value in
                    HStack(alignment: .firstTextBaseline, spacing: 10 * scale) {
                        words(value.name + ":", 13, colors.quiet).frame(minWidth: 52 * scale, alignment: .leading)
                        words(value.text, 24, colors.text, .semibold).monospacedDigit()
                    }
                    .modifier(PracticeSpoken(name: value.name, text: value.text))
                }
            }
            .modifier(PracticeCard(colors: colors, scale: scale))
        case .bar(let share, let was):
            VStack(alignment: .leading, spacing: 8 * scale) {
                GeometryReader { room in
                    Rectangle().fill(colors.accent.color).frame(width: room.size.width * share)
                }
                .frame(height: 20 * scale).background(colors.card.color)
                .overlay(Rectangle().strokeBorder(colors.line.color, lineWidth: 1))
                words("\(PracticeWords.bar): \(was.rawValue)", 13, colors.text)
            }
            // Its share of the whole is never spoken: that would be the number.
            .modifier(PracticeSpoken(name: PracticeWords.bar, text: was.rawValue))
        case .sign(let text):
            words(text, 28, colors.text, .bold)
                .modifier(PracticeCard(colors: colors, scale: scale))
                .modifier(PracticeSpoken(name: PracticeWords.sign, text: text))
        case .figures(let figures):
            VStack(alignment: .leading, spacing: 8 * scale) {
                ForEach(figures, id: \.name) { one in
                    HStack(alignment: .firstTextBaseline, spacing: 10 * scale) {
                        words(one.name, 14, colors.text, .semibold).frame(width: 52 * scale, alignment: .leading)
                        words(one.energy, 14, colors.text).monospacedDigit().frame(width: 96 * scale, alignment: .leading)
                        words(one.group, 14, colors.text)
                    }
                    .modifier(PracticeSpoken(name: one.name, text: "Energy \(one.energy), \(one.group)"))
                }
            }
            .modifier(PracticeCard(colors: colors, scale: scale))
        }
    }
}

/// One element for VoiceOver, with all of it in its name: macOS gives the value of a plain group to nobody.
private struct PracticeSpoken: ViewModifier {
    let name: String, text: String
    func body(content: Content) -> some View { content.accessibilityElement(children: .ignore).accessibilityLabel("\(name), \(text)") }
}

private struct PracticeCard: ViewModifier {
    let colors: PracticeColors, scale: CGFloat
    func body(content: Content) -> some View {
        content.padding(12 * scale).frame(maxWidth: .infinity, alignment: .leading)
            .background(colors.card.color, in: RoundedRectangle(cornerRadius: 8 * scale))
    }
}

private struct PracticeButtonStyle: ButtonStyle {
    let colors: PracticeColors, scale: CGFloat
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13 * scale, weight: .medium)).foregroundStyle(colors.text.color).lineLimit(1).fixedSize()
            .padding(.horizontal, 12 * scale).padding(.vertical, 5 * scale)
            .background((configuration.isPressed ? colors.chosen : colors.card).color, in: RoundedRectangle(cornerRadius: 6 * scale))
            .overlay(RoundedRectangle(cornerRadius: 6 * scale).strokeBorder(colors.line.color, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

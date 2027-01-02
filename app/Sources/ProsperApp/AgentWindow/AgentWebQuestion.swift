import ProsperEngineKernel
import ProsperWebBlock
import SwiftUI

/// #3622: a question to the person over the top edge of the page in front, with two answers. It is ours, not the page's: no event
/// that goes into a page reaches it. It takes no focus and has no key of its own, so what the person types on the page answers nothing.
struct AgentWebQuestionBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let sentence: String
    var yes = AgentWebQuestions.allow, no = AgentWebQuestions.refuse
    /// It came on screen, or went.
    let appears: (Bool) -> Void
    let answer: (Bool) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: sz(10)) {
                text.lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                buttons
            }
            VStack(alignment: .leading, spacing: sz(6)) {
                text.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                buttons
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(7))
        .frame(maxWidth: .infinity)
        .background(Neon.card.contentShape(Rectangle()).onTapGesture {}.accessibilityHidden(true))   // what lies beside the buttons is not the page's
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.blue).frame(height: 1).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AgentWebQuestions.label)
        .modifier(AgentPaneProbe(kind: "webQuestion"))
        .onAppear { appears(true) }
        .onDisappear { appears(false) }
    }

    private var text: some View {
        Text(verbatim: sentence).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.leading)
    }

    private var buttons: some View {
        HStack(spacing: sz(8)) {
            AgentPillButton(title: no, icon: "xmark", tint: Neon.textPrimary) { answer(false) }
            AgentPillButton(title: yes, icon: "checkmark", tint: Neon.blue) { answer(true) }
        }
    }
}

/// #3622: the words of the questions, and since when each is on screen.
@MainActor final class AgentWebQuestions {
    nonisolated static let allow = "Allow", refuse = "Don\u{2019}t Allow", label = "Claude asks you", symbol = "questionmark.bubble"
    nonisolated static let allowAfterAll = "Allow Claude on This Site"
    /// So long a new question takes no press: somebody may just be clicking there.
    nonisolated static let deaf: Duration = .milliseconds(500)

    var clock: @MainActor () -> ContinuousClock.Instant = { .now }
    private var since: [Int: ContinuousClock.Instant] = [:]

    func appears(_ number: Int, _ isThere: Bool) { since[number] = isThere ? clock() : nil }
    func hears(_ number: Int) -> Bool { since[number].map { clock() - $0 >= Self.deaf } ?? false }

    nonisolated static func sentence(_ question: WebQuestion) -> String {
        question.isHeld ? "You signed in, and it led to \(shown(question.host)). May Claude read and use it?"   // #3704
            : "Claude wants to press and type on \(shown(question.host)), where you signed in."
    }

    nonisolated static func allowHelp(_ host: String) -> String { "You said no on \(shown(host)). Allow lets Claude use the page there after all." }

    /// Cut in the middle: its end says whose it is.
    nonisolated static func shown(_ host: String) -> String {
        let host = OutsideText.shown(host, max: 300)
        return host.count <= 64 ? host : host.prefix(20) + "\u{2026}" + host.suffix(43)
    }
}

extension AgentWebPages {
    /// The person's press on an answer.
    func answer(_ question: WebQuestion, _ isYes: Bool, of id: String) {
        guard questions.hears(question.number) else { return }
        engine?.answer(question.number, isYes, of: id)
        refresh()
    }

    /// The small Allow after a Don't Allow.
    func allow(_ id: String) {
        guard let host = engine?.refusedHost(of: id) else { return }
        engine?.allow(host, in: id)
        refresh()
    }
}

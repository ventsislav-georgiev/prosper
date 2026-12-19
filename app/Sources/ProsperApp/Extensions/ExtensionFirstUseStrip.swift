import ProsperExtensions
import ProsperExtensionKit
import ProsperEngineKernel
import SwiftUI

// #2653: the first-use strip of docs/extension-api-v2.md section 6 ("Grant scopes"): the first use of each action grant
// (act.*, terminal.write) shows a one-time host strip, "Allow <ext> to <action>?", once per extension, not per session.
// The answer is stored as the action grant's first-use answer (ExtensionGrantStore.answerFirstUse, which writes it
// through setGrant) and logged as the Grants section logs a grant change. No action op exists yet: phase 3 (#2629) calls
// `requestFirstUse(holder:grant:)` before it runs an action and mounts the strip; rows drive it directly.
// #2629: mounted once, at the top of every Agents window (AgentWindowRootView), over the panes so no terminal resizes;
// questions.answer (ExtensionActions) is the first op that asks.

@MainActor
final class ExtensionFirstUseModel: ObservableObject {
    /// One question on the strip.
    struct Ask: Equatable, Identifiable {
        let id: UUID
        let holder: GrantHolder
        let grant: Grant
        /// "Allow <ext> to <action>?", the title cleaned and cut.
        let text: String
    }

    /// The app's strip, on the app's grant store and audit log. Phase 3 sets `titleFor` from the registry.
    static let shared = ExtensionFirstUseModel(store: .shared, log: ExtensionRegistry.appGrantAudit)

    static let allowReason = "first use: allowed"
    static let refuseReason = "first use: not allowed"
    nonisolated static let titleMax = 80

    let store: ExtensionGrantStore
    let log: ExtensionAuditLog?
    /// The record's title for an id; nil: the id is shown.
    var titleFor: @MainActor (String) -> String? = { _ in nil }
    /// #2629 (QA q1672 n1): how long one caller waits for an answer. The strip shows only in an Agents window, so with
    /// none open a caller would wait (holding its rate slot) until one opens or its connection ends. Past the deadline
    /// the caller gets false and nothing is stored, as a withdraw; its question goes when it was the last caller.
    /// Rows set it short.
    nonisolated static let defaultDeadline: Duration = .seconds(120)
    var deadline: Duration = ExtensionFirstUseModel.defaultDeadline

    /// The question shown now (the first one waiting); nil: no strip.
    @Published private(set) var current: Ask?

    private struct Waiting {
        let ask: Ask
        /// #2629: each caller by its token, so a cancelled one leaves alone.
        var answers: [(token: UUID, c: CheckedContinuation<Bool, Never>)]
    }
    private var queue: [Waiting] = []
    /// #2629: each waiting caller's deadline, by its token; cancelled once the caller is answered or withdrawn.
    private var timers: [UUID: Task<Void, Never>] = [:]

    init(store: ExtensionGrantStore, log: ExtensionAuditLog?) {
        self.store = store
        self.log = log
    }

    /// #2629: the strip names an extension by its registry title (the id when the registry has no such record).
    func useTitles(of registry: ExtensionRegistry) {
        titleFor = { [weak registry] id in registry?.record(id: id)?.manifest.`extension`.title }
    }

    /// How many callers wait on the strip now (rows).
    var waitingCount: Int { queue.reduce(0) { $0 + $1.answers.count } }

    /// The entry point an action op calls before it runs: true when the extension may use `grant`. An action grant
    /// still waiting for its answer (ExtensionGrantStore.needsFirstUse) shows the strip and waits for the person; a
    /// second call for the same extension and grant while it is shown waits for the same answer. Anything else
    /// (answered, not requested, untrusted, built-in, not an action grant) is answered by the store at once.
    /// #2629: questions are queued and shown one at a time. A caller whose task is cancelled (its connection ended, so
    /// the host cancels its requests, ExtensionRequestTasks) gets false at once and stores no answer; when it was the
    /// last caller of its question, the question leaves the strip.
    func requestFirstUse(holder: GrantHolder, grant: Grant) async -> Bool {
        guard store.needsFirstUse(holder, grant) else { return store.isGranted(holder, grant) }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                // Cancelled before this ran: onCancel already ran and found nothing to withdraw.
                guard !Task.isCancelled else { return c.resume(returning: false) }
                if let i = queue.firstIndex(where: { $0.ask.holder.id == holder.id && $0.ask.grant == grant }) {
                    queue[i].answers.append((token, c))
                } else {
                    queue.append(Waiting(ask: Ask(id: UUID(), holder: holder, grant: grant,
                                                  text: Self.text(title: titleFor(holder.id) ?? holder.id, grant)),
                                         answers: [(token, c)]))
                }
                current = queue.first?.ask
                // #2629 (QA q1672 n1): nobody answered in time: this caller gets false, nothing is stored.
                let wait = deadline
                timers[token] = Task { @MainActor [weak self] in
                    guard (try? await Task.sleep(for: wait)) != nil else { return }   // cancelled: answered or withdrawn
                    self?.withdraw(token)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.withdraw(token) }
        }
    }

    /// #2629: the cancelled (or, QA q1672 n1, timed out) caller `token` gets false and nothing is stored; its question
    /// goes when nobody else waits on it.
    private func withdraw(_ token: UUID) {
        timers.removeValue(forKey: token)?.cancel()
        guard let i = queue.firstIndex(where: { w in w.answers.contains { $0.token == token } }) else { return }
        guard let j = queue[i].answers.firstIndex(where: { $0.token == token }) else { return }
        let c = queue[i].answers.remove(at: j).c
        if queue[i].answers.isEmpty { queue.remove(at: i) }
        current = queue.first?.ask
        c.resume(returning: false)
    }

    /// Allow or Don't Allow on the strip: the answer is stored once (a later one is refused by the store until a revoke
    /// or a Settings reset clears it) and logged; every caller waiting on it gets what the store now holds.
    func answer(allow: Bool) {
        guard !queue.isEmpty else { return }
        let w = queue.removeFirst()
        let h = w.ask.holder, g = w.ask.grant
        if store.answerFirstUse(h, g, allow: allow) {
            log?.append(ext: h.id, grant: g.rawValue, op: "grant", outcome: allow ? "ok" : "refused",
                        detail: .reason(allow ? Self.allowReason : Self.refuseReason))
        }
        let granted = store.isGranted(h, g)
        for a in w.answers {
            timers.removeValue(forKey: a.token)?.cancel()
            a.c.resume(returning: granted)
        }
        current = queue.first?.ask
    }

    /// "Allow Board to type into your sessions?": the action is the Grants section's line without its "can ".
    nonisolated static func text(title: String, _ grant: Grant) -> String {
        let line = ExtensionGrantText.line(grant)
        let action = line.hasPrefix("can ") ? String(line.dropFirst(4)) : line
        return "Allow \(OutsideText.shown(title, max: titleMax)) to \(action)?"
    }
}

/// The host strip: the question, Don't Allow and Allow. Draws nothing while no question waits.
struct ExtensionFirstUseStrip: View {
    @ObservedObject var model: ExtensionFirstUseModel

    static let allowTitle = "Allow"
    static let refuseTitle = "Don't Allow"

    var body: some View {
        if let ask = model.current {
            HStack(spacing: sz(10)) {
                Image(systemName: "hand.raised").foregroundStyle(Neon.magenta).accessibilityHidden(true)
                Text(verbatim: ask.text).font(Neon.font(.callout)).foregroundStyle(Neon.textPrimary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: sz(8))
                Button(Self.refuseTitle) { model.answer(allow: false) }.buttonStyle(.neon)
                Button(Self.allowTitle) { model.answer(allow: true) }.buttonStyle(.neon)
                    .help("Allowed once for this extension, in every session, until you revoke it in Settings > Extensions")
            }
            .padding(.horizontal, sz(12)).padding(.vertical, sz(8))
            .background(SettingsBackground())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: ask.text))
        }
    }
}

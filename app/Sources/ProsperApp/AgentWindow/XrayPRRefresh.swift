import Foundation
import SwiftUI

/// #2395: the PRs tab's Refresh button. It runs an installed extension's `prs.refresh` command (the agent kit's) for
/// the drawer's session: the kit re-reads the session's pull requests now, adds the ones its transcripts show opened
/// that its hook missed, and pushes them to dch at once; the list then moves through the meta as always. Prosper knows
/// no kit path: without a live extension that has the command there is no button.
/// Spins from the click until the meta's `checked` moves or `timeout` passes; a click while it spins does nothing.
/// Publishes only on a click and its timeout: no poll.
@MainActor final class XrayPRRefresh: ObservableObject {
    static let shared = XrayPRRefresh()
    static let commandID = "prs.refresh"
    static let label = "Refresh pull requests"

    typealias Target = XrayPRRefreshTarget

    /// Each spinning session's `checked` at its click.
    @Published private(set) var started: [AgentSessionKey: Int?] = [:]
    private var timers: [AgentSessionKey: Task<Void, Never>] = [:]

    /// Seams: whether a live extension has the command, and the run (the registry's off-main lane).
    var available: @MainActor () -> Bool = {
        CommandRouter.registry?.command(id: XrayPRRefresh.commandID)?.record.isLive == true
    }
    var run: @MainActor (String) async -> Void = { query in
        _ = await CommandRouter.registry?.invokeAsync(commandID: XrayPRRefresh.commandID, query: query)
    }
    var timeout: Duration = .seconds(15)

    /// The button is drawn: a live session and a live command. One dictionary lookup, no I/O.
    func shows(_ t: Target?) -> Bool { t != nil && available() }

    /// Spinning: clicked, and the meta's `checked` has not moved since (a timeout drops the click).
    func spinning(_ t: Target) -> Bool {
        guard let at = started[t.key] else { return false }
        return at == t.checked
    }

    func click(_ t: Target) {
        guard !spinning(t) else { return }
        started[t.key] = .some(t.checked)
        let query = t.query, key = t.key, run = run, timeout = timeout
        timers[key]?.cancel()
        timers[key] = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self else { return }
            self.started[key] = nil
            self.timers[key] = nil
        }
        Task { await run(query) }
    }

    /// Tests only: back to no click.
    func reset() {
        timers.values.forEach { $0.cancel() }
        (timers, started) = ([:], [:])
    }
}

/// What a click needs of the session, kept by the PRs list (Equatable, so a moved `checked` draws it again).
struct XrayPRRefreshTarget: Equatable {
    let key: AgentSessionKey
    let sid: String?
    let transcript: String?
    let checked: Int?

    /// A live local session only: none for a remote or ended one (the list's `unknown` text).
    init?(_ s: AgentSession?) {
        guard let s else { return nil }
        (key, sid, transcript, checked) = (s.key, s.claudeSessionID, s.transcriptPath, s.meta?.checked)
    }

    /// The command's query: {"session": <dch name>, "sid": …, "transcript": …}, the last two only when known.
    var query: String {
        var o = ["session": key.name]
        if let sid, !sid.isEmpty { o["sid"] = sid }
        if let transcript, !transcript.isEmpty { o["transcript"] = transcript }
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}

/// #2395: the small borderless arrow at the right end of the PRs tab's status row (XrayPRStatusRow); a spinner while it runs.
struct XrayPRRefreshButton: View {
    @ObservedObject var model = XrayPRRefresh.shared
    let target: XrayPRRefresh.Target

    var body: some View {
        let spinning = model.spinning(target)
        Button { model.click(target) } label: {
            if spinning {
                ProgressView().controlSize(.mini).frame(width: sz(12), height: sz(12))
            } else {
                Image(systemName: "arrow.clockwise").font(.system(size: sz(10), weight: .semibold))
                    .foregroundStyle(XrayInk.textSecondary).frame(width: sz(12), height: sz(12))
            }
        }
        .buttonStyle(.borderless)
        .help(XrayPRRefresh.label)
        .accessibilityLabel(XrayPRRefresh.label)
        .accessibilityValue(spinning ? "Refreshing" : "")
    }
}

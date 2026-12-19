import ProsperExtensions
import Foundation
import ProsperDCH
import ProsperEngineKernel
import SwiftUI

/// #2395: the PRs tab's Refresh button. It runs an installed extension's `prs.refresh` command (the agent kit's) for
/// the drawer's session: the kit re-reads the session's pull requests now, adds the ones its transcripts show opened
/// that its hook missed, and pushes them to dch at once; the list then moves through the meta as always. Prosper knows
/// no kit path: without a live extension that has the command there is no button.
/// Spins from the click until the meta's `checked` moves or `timeout` passes; a click while it spins does nothing.
/// QA v1216 F2: the button needs the command's extension live AND granted System Access (the kit's handler runs
/// host.process.run, which only the privileged tier has); a run that fails (no reply, or the kit's "failed: <why>")
/// ends the spin at once and the footer says why until the next click, a moved `checked` or `failureShown`.
/// Publishes only on a click, its reply and its timers: no poll.
@MainActor final class XrayPRRefresh: ObservableObject {
    static let shared = XrayPRRefresh()
    static let commandID = "prs.refresh"
    static let label = "Refresh pull requests"

    typealias Target = XrayPRRefreshTarget

    /// Each spinning session's `checked` at its click.
    @Published private(set) var started: [AgentSessionKey: Int?] = [:]
    /// QA v1216 F2: each session's last failed run: the row's text and the `checked` it was clicked at.
    @Published private(set) var failed: [AgentSessionKey: (text: String, checked: Int?)] = [:]
    private var timers: [AgentSessionKey: Task<Void, Never>] = [:]
    /// Each session's click count: a reply from an older click is dropped.
    private var clicks: [AgentSessionKey: Int] = [:]

    /// Seams: whether a live extension with System Access has the command (the same `record.privileged` that picks the
    /// host tier in `invokeAsync`), and the run (the registry's off-main lane), whose reply comes back.
    var available: @MainActor () -> Bool = { XrayPRRefresh.runs(CommandRouter.registry?.command(id: XrayPRRefresh.commandID)?.record) }
    /// #2403: the command is there from a live extension that lacks System Access (the footer says so in the button's place).
    var needsAccess: @MainActor () -> Bool = { XrayPRRefresh.lacksAccess(CommandRouter.registry?.command(id: XrayPRRefresh.commandID)?.record) }
    var run: @MainActor (String) async -> String? = { query in
        await CommandRouter.registry?.invokeAsync(commandID: XrayPRRefresh.commandID, query: query, userAction: true)
    }
    var timeout: Duration = .seconds(15)
    var failureShown: Duration = .seconds(30)

    /// The command's extension can run it: live (enabled and trusted) and with System Access, the `record.privileged`
    /// that `ExtensionRegistry.invokeAsync` hands the host as its tier (only that tier has host.process.run).
    static func runs(_ record: ExtensionRecord?) -> Bool {
        guard let record else { return false }
        return record.isLive && record.privileged
    }

    /// #2403: live (enabled and trusted) but not privileged: the one state where granting System Access makes Refresh
    /// work. No record (no kit, or its prs-tools piece off) or a dead one: false (the slot stays empty).
    static func lacksAccess(_ record: ExtensionRecord?) -> Bool {
        guard let record else { return false }
        return record.isLive && !record.privileged
    }
    static let accessNote = "Refresh needs System Access"
    static let accessHelp = "Grant the agent kit System Access in Settings, Extensions to refresh pull requests from here"

    /// The row's text for a run's reply; nil for a success. A nil reply (the kit declined, its extension went away or
    /// timed out) and the kit's "failed: <why>" are failures; any other line (empty included) is its success.
    static func failure(_ reply: String?) -> String? {
        guard let reply else { return "Refresh failed: no reply from the kit" }
        guard reply.hasPrefix("failed:") else { return nil }
        let why = OutsideText.shown(reply.dropFirst("failed:".count).trimmingCharacters(in: .whitespacesAndNewlines), max: 300)
        return why.isEmpty ? "Refresh failed" : "Refresh failed: \(why)"
    }

    /// The failure the row shows for `t`, while its `checked` has not moved since the click.
    func failure(_ t: Target) -> String? {
        guard let f = failed[t.key], f.checked == t.checked else { return nil }
        return f.text
    }

    /// The button is drawn: a live session and a command its extension can run (`runs`). One dictionary lookup, no I/O.
    func shows(_ t: Target?) -> Bool { t != nil && available() }
    /// #2403: no button, but a live session whose kit could run it with System Access: the footer's note instead.
    func blocked(_ t: Target?) -> Bool { t != nil && !available() && needsAccess() }

    /// Spinning: clicked, and the meta's `checked` has not moved since (a timeout drops the click).
    func spinning(_ t: Target) -> Bool {
        guard let at = started[t.key] else { return false }
        return at == t.checked
    }

    func click(_ t: Target) {
        guard !spinning(t) else { return }
        started[t.key] = .some(t.checked)
        failed[t.key] = nil
        let query = t.query, key = t.key, checked = t.checked, run = run
        let n = (clicks[key] ?? 0) &+ 1
        clicks[key] = n
        clear(key, after: timeout)
        Task { [weak self] in
            let reply = await run(query)
            guard let self, self.clicks[key] == n, let text = Self.failure(reply) else { return }   // a success spins on
            self.started[key] = nil
            self.failed[key] = (text, checked)
            self.clear(key, after: self.failureShown)
        }
    }

    /// After `delay`, ends the session's spin and its failure text; replaces the session's last timer.
    private func clear(_ key: AgentSessionKey, after delay: Duration) {
        timers[key]?.cancel()
        timers[key] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.started[key] = nil
            self.failed[key] = nil
            self.timers[key] = nil
        }
    }

    /// Tests only: back to no click.
    func reset() {
        timers.values.forEach { $0.cancel() }
        (timers, started, failed, clicks) = ([:], [:], [:], [:])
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

/// #2395: the small borderless arrow at the right end of the PRs tab's footer (XrayPRStatusRow); a spinner while it runs.
struct XrayPRRefreshButton: View {
    @ObservedObject var model = XrayPRRefresh.shared
    let target: XrayPRRefresh.Target
    /// #2403: a clickable footer item lights under the pointer (VS Code's status bar).
    @State var hovered = false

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
        .background(RoundedRectangle(cornerRadius: sz(3)).fill(hovered ? XrayInk.card : .clear))
        .onHover { hovered = $0 }
        .help(XrayPRRefresh.label)
        .accessibilityLabel(XrayPRRefresh.label)
        .accessibilityValue(spinning ? "Refreshing" : "")
    }
}

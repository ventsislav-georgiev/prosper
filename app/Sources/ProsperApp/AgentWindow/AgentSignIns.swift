import Combine
import Foundation
import ProsperEngineKernel
import ProsperWebBlock
import SwiftUI

/// #3255: the person's side of the sign-ins from the phone: the switch, the list with End, and an update that waits. What is open
/// and signed in is only in the engine (WebSignIns); this passes on that it changed and keeps nothing.
@MainActor final class AgentSignIns: ObservableObject {
    nonisolated static let setting = "Sign in from iPhone"
    nonisolated static let settingDetail = "Claude can ask for a sign-in to a site you set up on your iPhone. You allow each one there, with your passkey."
    nonisolated static let needsBrowser = "Turn on \u{201C}Browser pane for Claude\u{201D} first."
    nonisolated static let needsPhone = "Pair an iPhone with this Mac first: Pair iPhone, under Remote Terminal."

    /// nil: no browser pane was used since the start, or it is off.
    private weak var engine: WebSignIns?
    /// #3254: for the phone's frames.
    var requests: WebSignIns? { engine }

    // The rows replace these.
    var isConfirmed: @MainActor () -> Bool = WebSignIns.phoneIsConfirmed
    var defaults: @MainActor () -> UserDefaults = { EngineHost.current.defaults }
    var holdsUpdate: @MainActor (Bool) -> Void = { TextViewerDirty.shared.signIn(isOpen: $0) }
    /// After a change, for the tabs of the browser panes.
    var onChange: @MainActor () -> Void = {}

    /// The engine was made, or it is gone (nil).
    func follow(_ engine: WebSignIns?) {
        self.engine?.changed = {}
        self.engine = engine
        engine?.changed = { [weak self] in self?.changed() }
        engine?.isConfirmed = { [weak self] in self?.isConfirmed() == true }
        changed()
    }

    private func changed() {
        objectWillChange.send()
        holdsUpdate(engine?.hasOpen == true)
        onChange()
    }

    // MARK: the switch

    /// Why it is off whatever the person chose; nil: nothing is missing.
    func missing(browserPane: Bool) -> String? {
        browserPane ? isConfirmed() ? nil : Self.needsPhone : Self.needsBrowser
    }

    func isOn(browserPane: Bool) -> Bool {
        missing(browserPane: browserPane) == nil && EngineSettings(store: defaults()).phoneSignIn
    }

    /// The switch in Settings, the only place that writes the choice. Off ends every request and every login.
    func choose(_ on: Bool, browserPane: Bool) {
        if on, missing(browserPane: browserPane) != nil { return }
        defaults().set(on, forKey: EngineSettings.Key.phoneSignIn)
        if !on { engine?.endAll() }
        objectWillChange.send()
    }

    /// An iPhone was confirmed, or is no longer: without one everything ends now. The choice stays.
    func phoneChanged() {
        if !isConfirmed() { engine?.endAll() }
        objectWillChange.send()
    }

    // MARK: the list

    var rows: [WebSignInRow] { engine?.rows ?? [] }
    var hasLogins: Bool { rows.contains(where: \.isLogin) }
    func login(of block: String) -> String? { engine?.login(of: block) }
    func end(_ id: String) { engine?.end(row: id) }
    func refuse(_ id: String) { engine?.refuse(row: id) }
    /// The logins alone: an open request has its own button.
    func endAllLogins() { for row in rows where row.isLogin { end(row.id) } }
}

enum AgentSignInText {
    static let title = "Signed in now", none = "Nothing is signed in from your iPhone."
    static let end = "End", endAll = "End All", refuse = "Refuse"
    static let notTheSite = "End closes the page on this Mac. It does not sign you out at the site."

    static func line(_ row: WebSignInRow, time: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) }) -> String {
        let session = OutsideText.shown(row.session, max: 60)
        guard let since = row.since else { return "\(session): \(words(row.state))" }
        guard let ends = row.ends else { return "\(session): could not be closed. It has no way to the network any more." }
        return "\(session), since \(time(since)). Ends at \(time(ends)) unless it is used."
    }

    static func words(_ state: WebSignInState) -> String {
        switch state {
        case .waiting: "waits for you on the iPhone"
        case .page: "the page is open and has not asked for the passkey yet"
        case .question: "asks for your passkey on the iPhone"
        case .sent: "the page has the answer and signs in"
        case .signedIn: "signed in"
        case .refused: "refused"
        case .timedOut: "took too long"
        case .noPasskey: "the iPhone has no passkey for it"
        case .notASite: "the page belongs to another site"
        case .failed: "did not work"
        case .gone: "ended"
        }
    }

    static func spoken(_ row: WebSignInRow) -> String {
        let session = OutsideText.shown(row.session, max: 60)
        return row.isLogin ? "End the sign-in to \(row.target) of \(session)" : "Refuse the sign-in to \(row.target) for \(session)"
    }
}

/// The switch and the list, in Settings, General, Agent control. Only in a build that can reach the phone (WebSignIns.hasPhoneFrames).
struct AgentSignInRows: View {
    @ObservedObject var signIns: AgentSignIns
    /// The switch "Browser pane for Claude".
    let browserPane: Bool

    var body: some View {
        let missing = signIns.missing(browserPane: browserPane), rows = signIns.rows
        VStack(alignment: .leading, spacing: sz(10)) {
            // By its name and not as words here: the search index would list a row that is out of sight.
            NeonRow(AgentSignIns.setting, subtitle: missing ?? AgentSignIns.settingDetail) {
                Toggle(AgentSignIns.setting, isOn: Binding(
                    get: { signIns.isOn(browserPane: browserPane) },
                    set: { signIns.choose($0, browserPane: browserPane) }))
                    .labelsHidden()
                    .disabled(missing != nil)
            }
            if signIns.isOn(browserPane: browserPane) || !rows.isEmpty { list(rows) }
        }
    }

    @ViewBuilder private func list(_ rows: [WebSignInRow]) -> some View {
        NeonDivider()
        if rows.isEmpty {
            caption(AgentSignInText.none)
        } else {
            let logins = rows.filter(\.isLogin).count
            HStack {
                Text(AgentSignInText.title).font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: sz(12))
                if logins > 1 {
                    Button(AgentSignInText.endAll) { signIns.endAllLogins() }.buttonStyle(.neon).fixedSize()
                        .accessibilityLabel("End all sign-ins from iPhone")
                }
            }
            ForEach(rows) { row in
                NeonRow(row.target, subtitle: AgentSignInText.line(row)) {
                    Button(row.isLogin ? AgentSignInText.end : AgentSignInText.refuse) {
                        if row.isLogin { signIns.end(row.id) } else { signIns.refuse(row.id) }
                    }
                    .buttonStyle(.neon).fixedSize()
                    .accessibilityLabel(AgentSignInText.spoken(row))
                }
            }
            if logins > 0 { caption(AgentSignInText.notTheSite) }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}

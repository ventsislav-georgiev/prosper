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
    nonisolated static let needsPhone = "No iPhone has confirmed this Mac yet. In Prosper Remote on the iPhone, scan the code of \u{201C}Pair iPhone\u{201D}, under Remote Terminal here."
    nonisolated static let needsChoice = "More than one device says that it has confirmed this Mac. Turn it on for yours, by its name."
    nonisolated static let locked = "The Keychain is locked, so no iPhone counts now. Prosper reads it again when you unlock this Mac."

    /// nil: no browser pane was used since the start, or it is off.
    private weak var engine: WebSignIns?
    /// #3254: for the phone's frames.
    var requests: WebSignIns? { engine }

    // The rows replace these.
    /// #3486: the iPhone that was let in, which is the switch, and those that say they have confirmed this Mac.
    var phone: PhoneSignInSwitch = .shared
    var holdsUpdate: @MainActor (Bool) -> Void = { TextViewerDirty.shared.signIn(isOpen: $0) }
    /// After a change, for the tabs of the browser panes.
    var onChange: @MainActor () -> Void = {}

    /// The engine was made, or it is gone (nil).
    func follow(_ engine: WebSignIns?) {
        self.engine?.changed = {}
        self.engine = engine
        engine?.changed = { [weak self] in self?.changed() }
        engine?.isConfirmed = { [weak self] in self?.phone.isOn == true }
        changed()
    }

    private func changed() {
        objectWillChange.send()
        holdsUpdate(engine?.hasOpen == true)
        onChange()
    }

    // MARK: the switch

    func isOn(browserPane: Bool) -> Bool { browserPane && phone.isOn }

    /// The switch in Settings is the only caller: no command, no agent and no phone comes here. `offer`: the one the person saw.
    func turnOn(_ offer: PhoneSignInSwitch.Offer, browserPane: Bool) {
        if browserPane { phone.turnOn(offer) }
    }
    /// Settings and the phone. Every request and every login ends (`phoneChanged`).
    func turnOff() { phone.off() }

    /// Another iPhone counts, or none, or one offers itself. Without one that counts everything ends now.
    func phoneChanged() {
        if !phone.isOn { engine?.endAll() }
        objectWillChange.send()
    }

    /// The one offer the switch itself can take; with more of them each has its own button.
    func onlyOffer(browserPane: Bool) -> PhoneSignInSwitch.Offer? {
        browserPane && phone.record == nil && phone.offers.count == 1 ? phone.offers.first : nil
    }
    func choices(browserPane: Bool) -> [PhoneSignInSwitch.Offer] {
        browserPane && onlyOffer(browserPane: true) == nil ? phone.offers : []
    }

    /// Under the switch: for which device it is on, or what is missing.
    func says(browserPane: Bool) -> String {
        let isToGo = phone.isToGo
        if !browserPane { return Self.needsBrowser }
        if let record = phone.record {
            let name = AgentSignInText.device(record.name)
            return phone.isOn ? "On for \(name). \(Self.settingDetail)" : "On for \(name), but it does not count now: this Mac has no key to compare. See \u{201C}Pair iPhone\u{201D}, under Remote Terminal."
        }
        let problem = phone.problem.map { AgentSignInText.words($0, isToGo: isToGo) }
        // First of all whom the switch would let in.
        if let offer = onlyOffer(browserPane: true) {
            let asks = "\(AgentSignInText.device(offer.name)) says that it has confirmed this Mac. Turn this on only if that is your iPhone."
            return [asks, problem].compactMap { $0 }.joined(separator: " ")
        }
        if let problem { return problem }
        return phone.offers.isEmpty ? Self.needsPhone : Self.needsChoice
    }

    // MARK: the list

    var rows: [WebSignInRow] { engine?.rows ?? [] }
    var hasLogins: Bool { rows.contains(where: \.isLogin) }
    func login(of block: String) -> String? { engine?.login(of: block) }
    func end(_ id: String) { engine?.end(row: id) }
    func refuse(_ id: String) { engine?.refuse(row: id) }
    /// #3591: the hosts the page of a row was refused; nil: none.
    func missing(_ id: String) -> WebSignInMissing? { engine?.missing(row: id) }
    func clears(_ id: String) { engine?.clears(row: id) }
    /// The logins alone: an open request has its own button.
    func endAllLogins() { for row in rows where row.isLogin { end(row.id) } }
}

enum AgentSignInText {
    static let title = "Signed in now", none = "Nothing is signed in from your iPhone."
    static let end = "End", endAll = "End All", refuse = "Refuse"
    static let on = "Turn On", off = "Turn Off", says = "Says that it has confirmed this Mac."
    static let instead = "Says that it has confirmed this Mac. Turning it on takes the place of the iPhone above and ends what that one opened."
    static let notTheSite = "End closes the page on this Mac. It does not sign you out at the site."

    static func line(_ row: WebSignInRow, time: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) }) -> String {
        let session = OutsideText.shown(row.session, max: 60)
        if row.isDone { return "\(session): \(words(row.state)). \(AgentRefusedText.kept)" }
        guard let since = row.since else { return "\(session): \(words(row.state))" }
        guard let ends = row.ends else { return "\(session): could not be closed. It has no way to the network any more." }
        return "\(session), since \(time(since)). Ends at \(time(ends)) unless it is used."
    }

    static func device(_ name: String) -> String { name.isEmpty ? "A device without a name" : "\u{201C}\(name)\u{201D}" }

    static func words(_ problem: PhoneSignInProblem, isToGo: Bool) -> String {
        if isToGo {
            return "It is off. The Keychain did not do what Prosper asked, so the iPhone may still stand in it; it does not count, and Prosper tries again to remove it."
        }
        return switch problem {
        case .noGroup, .underTest: "This build of Prosper has no place in the Keychain, so this cannot be turned on."
        case .locked: AgentSignIns.locked
        case .refused(let status): "The Keychain refused (\(status)), so no iPhone counts."
        case .unreadable: "Prosper cannot read which iPhone was let in, so none counts. Turn it on again from the iPhone\u{2019}s offer, or turn it off."
        }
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
        if row.isDone { return "Clear the hosts that were refused in the sign-in to \(row.target) of \(session)" }
        return row.isLogin ? "End the sign-in to \(row.target) of \(session)" : "Refuse the sign-in to \(row.target) for \(session)"
    }
}

/// The switch and the list, in Settings, General, Agent control. Only in a build that can reach the phone (WebSignIns.hasPhoneFrames).
struct AgentSignInRows: View {
    @ObservedObject var signIns: AgentSignIns
    /// The switch "Browser pane for Claude".
    let browserPane: Bool
    /// #3591: for the pictures of the tests: the refused hosts are unfolded from the start.
    var opensRefused = false

    var body: some View {
        let rows = signIns.rows, phone = signIns.phone, isSet = phone.record != nil
        let offer = signIns.onlyOffer(browserPane: browserPane), choices = signIns.choices(browserPane: browserPane)
        VStack(alignment: .leading, spacing: sz(10)) {
            // By its name and not as words here: the search index would list a row that is out of sight.
            NeonRow(AgentSignIns.setting, subtitle: signIns.says(browserPane: browserPane)) {
                // What could not be read is off and may come back: it can be turned off for good.
                if !isSet, phone.problem != nil {
                    Button(AgentSignInText.off) { signIns.turnOff() }.buttonStyle(.neon).fixedSize()
                        .accessibilityLabel("Turn off \(AgentSignIns.setting)")
                }
                Toggle(AgentSignIns.setting, isOn: Binding(
                    get: { isSet },
                    set: { on in
                        // The offer that is drawn here, so the yes is for the device the person read.
                        if !on { signIns.turnOff() } else if let offer { signIns.turnOn(offer, browserPane: browserPane) }
                    }))
                    .labelsHidden()
                    .disabled(!isSet && offer == nil)
            }
            ForEach(choices) { offer in
                NeonRow(AgentSignInText.device(offer.name), subtitle: isSet ? AgentSignInText.instead : AgentSignInText.says) {
                    Button(AgentSignInText.on) { signIns.turnOn(offer, browserPane: browserPane) }.buttonStyle(.neon).fixedSize()
                        .accessibilityLabel("Turn on \(AgentSignIns.setting) for \(AgentSignInText.device(offer.name))")
                }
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
                    Button(row.isDone ? AgentRefusedText.clear : row.isLogin ? AgentSignInText.end : AgentSignInText.refuse) {
                        if row.isDone { signIns.clears(row.id) } else if row.isLogin { signIns.end(row.id) } else { signIns.refuse(row.id) }
                    }
                    .buttonStyle(.neon).fixedSize()
                    .accessibilityLabel(AgentSignInText.spoken(row))
                }
                if let missing = signIns.missing(row.id) { AgentRefusedHosts(missing: missing, target: row.target, isOpen: opensRefused) }
            }
            if logins > 0 { caption(AgentSignInText.notTheSite) }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}

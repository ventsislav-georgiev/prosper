import StatsCore
import SwiftUI

/// #3180: what the network tools reach. As it stands, nothing does; each call gives back what ends it.
struct ProcessNetTools {
    var lookUp: (NetTarget, @escaping @MainActor (Result<NetFound, NetTargetError>) -> Void) -> () -> Void = { _, _ in {} }
    var ping: (NetAddress, @escaping @MainActor (NetPing.Event) -> Void) -> () -> Void = { _, _ in {} }
    /// #3181: one for each window; it stops when nobody has it any more.
    var trace: () -> ProcessTracer = { ProcessTracer() }
    /// #3238: the kept sets of columns for its list.
    var hopSets: (@MainActor () -> ProcessSetBook)?
    /// #3184
    var whois: (NetTarget, @escaping @MainActor (NetWhoisStep) -> Void) -> () -> Void = { _, _ in {} }

    static func live() -> Self {
        Self(lookUp: { target, done in
            let lookup = NetLookup()
            lookup.start(target) { result in MainActor.assumeIsolated { done(result) } }
            return { lookup.stop() }
        }, ping: { address, onEvent in
            let ping = NetPing()
            ping.start(address) { event in MainActor.assumeIsolated { onEvent(event) } }
            return { ping.stop() }
        }, trace: { ProcessTracer(NetTrace()) }, hopSets: { .live("hops") }, whois: { target, onStep in
            let whois = NetWhois()
            whois.start(target) { step in MainActor.assumeIsolated { onStep(step) } }
            return { whois.stop() }
        })
    }
}

/// #3180, #3181, #3184: the question "Ping Address…", "Traceroute Address…" and "Whois Address…". What was typed lives here while the panel is open, and nowhere else.
@MainActor
final class ProcessAddressQuestion: ObservableObject {
    static let looking = "Looking up the name\u{2026}"

    @Published private(set) var text = ""
    /// Why nothing opened, or that a name is being looked up.
    @Published private(set) var note: String?
    @Published private(set) var isLooking = false
    /// What it is asked for; set before the panel opens.
    @Published var tool = ProcessNetTool.ping
    weak var choice: ProcessColumnChoice?
    var lookUp = ProcessNetTools().lookUp
    private var end: (() -> Void)?

    /// The lookup under way is ended too.
    func forget() {
        giveUp()
        text = ""
    }

    private func giveUp() {
        end?()
        (end, isLooking, note) = (nil, false, nil)
    }

    /// Another text: the lookup of the old one is of no use.
    func type(_ new: String) {
        guard new != text else { return }
        giveUp()
        text = new
    }

    /// Return and the button with the name of the tool. An address goes the same way, which does not touch the network for it.
    func press() {
        guard choice?.panel == .address, !isLooking else { return }
        switch NetTarget.parse(text) {
        case .failure(let why): say(why.sentence)
        // #3184: whois asks about what was typed, so nothing is looked up first.
        case .success(let target) where tool == .whois: if let why = choice?.model?.frame.openWhois(target) { say(why) } else { choice?.close() }
        case .success(let target):
            (isLooking, note) = (true, nil)
            if case .name = target { say(Self.looking) }
            end = lookUp(target) { [weak self] in self?.take($0) }
        }
    }

    private func take(_ result: Result<NetFound, NetTargetError>) {
        giveUp()
        switch result {
        case .failure(let why): say(why.sentence)
        case .success(let found): if let why = choice?.model?.frame.openNet(tool, found) { say(why) } else { choice?.close() }
        }
    }

    /// Escape and the button Cancel: first the lookup, so that a name can be corrected, then the panel.
    func cancel() { if isLooking { giveUp() } else { choice?.close() } }

    private func say(_ sentence: String) {
        note = sentence
        choice?.model?.announce(sentence)
    }
}

struct ProcessAddressCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var question: ProcessAddressQuestion
    @State private var keys = ProcessChooserKeys()

    static let field = "Address or name"
    static let whois = "What you type is sent to public whois servers, unencrypted."

    var body: some View {
        ProcessPanel(title: "\(question.tool.title) Address", size: CGSize(width: sz(400), height: 0), close: { question.cancel() }, first: { [keys] in keys.field }) {
            ScaledTextField(placeholder: Self.field, text: Binding(get: { question.text }, set: { question.type($0) }),
                            onSubmit: { question.press() }, fontSize: 12.5, plain: true, ground: Neon.cardHi, focusOnAppear: true, onCancel: { question.cancel() },
                            onTab: { [keys] in keys.turn(from: keys.field, back: $0) },
                            onMake: { [keys] in
                                $0.setAccessibilityLabel(Self.field)
                                keys.add($0, at: 0)
                                keys.field = $0
                            })
                .processField()
            if question.tool == .whois {
                Text(Self.whois).font(Neon.font(11)).foregroundStyle(Neon.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            if let note = question.note {
                Text(verbatim: note).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: sz(8)) {
                Spacer(minLength: 0)
                ProcessPanelButton(keys: keys, place: 1, title: "Cancel", hint: question.isLooking ? "Stop looking up the name (Escape)" : "Close this panel (Escape)",
                                   cancel: { question.cancel() }) { question.cancel() }
                ProcessPanelButton(keys: keys, place: 2, title: question.tool.title, isOn: !question.isLooking, hint: question.tool.hint("it") + " (Return)",
                                   cancel: { question.cancel() }) { question.press() }
            }
        }
    }
}

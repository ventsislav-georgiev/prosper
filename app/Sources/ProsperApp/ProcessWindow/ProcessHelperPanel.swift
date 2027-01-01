import SwiftUI

/// #3202: the words of the switch for the facts of all programs, and its panel and field.
extension ProcessHelperSwitch {
    static let title = "Show Facts of All Programs"
    /// #3466: at the menu entry, in the field of the status bar and at the title of the panel, so that the three are seen as one
    /// thing. Always in the colour of the text.
    static let symbol = "shield"
    /// Never "every program": the helper tells nothing of launchd and of itself, and macOS keeps some.
    static let about = [
        "Shows CPU, memory, disk, energy, the working folder, open files, connections and libraries also for programs of other users and of macOS. Arguments only when you press for them. Some facts macOS keeps to itself. These facts include the files that are read and written by programs.",
        "For this a small program of Prosper runs as root. It only reads, and ends nothing.",
        "macOS tells you once that Prosper added a background item. Each time you turn this on, macOS asks for an administrator: name and password, or fingerprint.",
        "Turning it off needs no password.",
    ]
}

extension ProcessHelperSwitch.Trouble {
    var sentence: String {
        switch self {
        case .refused: "The helper could not be registered. Try again in a moment."
        case .silent: "The helper did not answer, so this was not turned on."
        case .declined: "macOS asked for an administrator and got none, so this stays off."
        case .timeout: "Nobody answered macOS within two minutes, so this stays off."
        case .busy: "macOS is still asking, or was refused several times just now. Try again in a minute."
        case .wrongUser: "Only the user at the screen can turn this on."
        case .notStored: "The helper could not store that this is on, so it stays off. Is the disk full?"
        case .unreadable: "macOS could not ask for an administrator, so this stays off."
        case .notAllowed: "The helper did not accept the question. Try again."
        case .other: "The helper refused, so this stays off."
        }
    }
}

extension ProcessHelperSwitch.State {
    var isOn: Bool { if case .on = self { true } else { self == .old } }

    var canTurnOn: Bool {
        switch self {
        case .off, .gone, .old: true
        default: false
        }
    }
    var canTurnOff: Bool {
        switch self {
        case .on, .old, .asking, .checking, .turningOn, .needsApproval(wasOn: false): true
        default: false
        }
    }
    /// A press of the menu entry does nothing now.
    var isBusy: Bool { self == .turningOff }

    /// For the log.
    var name: String {
        switch self {
        case .absent: "absent"
        case .off(let why): why.map { "off, \($0)" } ?? "off"
        case .turningOn: "turning on"
        case .needsApproval(let wasOn): wasOn ? "needs approval, was on" : "needs approval"
        case .asking: "asking"
        case .checking: "checking"
        case .on(let doubt): doubt.map { "on, \($0)" } ?? "on"
        case .turningOff: "turning off"
        case .old: "old"
        case .gone: "gone"
        }
    }

    /// How it stands. nil: there is nothing to say.
    var sentence: String? {
        switch self {
        case .absent, .checking: nil
        case .off(let why): why?.sentence ?? "Facts of all programs are off."
        case .turningOn: "Turning on\u{2026}"
        case .needsApproval(wasOn: false): "macOS wants your approval first. Turn on Prosper under Login Items & Extensions in System Settings, then come back here."
        case .needsApproval(wasOn: true): "macOS does not let the helper run, so it reads nothing. Its own switch may still be on, and only the helper can turn that off: approve Prosper under Login Items & Extensions in System Settings, then turn it off here."
        case .asking: "macOS is asking for an administrator\u{2026}"
        case .on(nil): "Facts of all programs are on."
        case .on(.silent?): "The helper does not answer. It may be on."
        case .on(.offSilent?): "The helper did not answer, so this may still be on. Try to turn it off again."
        case .on(.offNotStored?): "The helper could not store that this is off, so it is still on. Is the disk full?"
        case .on(.otherUser?): "This is on for another user of this Mac. Turn it off first to use it yourself."
        case .turningOff: "Turning off\u{2026}"
        case .old: "The helper that runs is of an older Prosper, so nothing is read. Turn it on again, or off."
        case .gone: "The helper is not registered as it should be, so nothing is read. Turn it on again."
        }
    }

    /// In the status bar. nil: no field, as before there was a switch.
    var field: String? {
        let more: String? = switch self {
        case .absent, .off(nil), .checking: nil
        case .on(nil): ""
        case .off: "not turned on"
        case .turningOn: "turning on"
        case .needsApproval: "approve in System Settings"
        case .asking: "waiting for an administrator"
        case .on(.silent?): "no answer"
        case .on(.offSilent?), .on(.offNotStored?): "still on"
        case .on(.otherUser?): "for another user"
        case .turningOff: "turning off"
        case .old: "old helper"
        case .gone: "turn on again"
        }
        return more.map { $0.isEmpty ? Self.shortField : "\(Self.shortField): \($0)" }
    }
    static let shortField = "All programs"

    var tip: String {
        switch self {
        case .on(nil): "On: a small program of Prosper reads as root. Press to turn it off"
        case .asking: "macOS is asking for an administrator. Press to give up"
        case .checking: "Asking macOS and the helper. Press to turn it off"
        case .off(nil), .absent: "CPU, memory, files, connections and more also for programs of other users and of macOS"
        default: sentence ?? ""
        }
    }
}

struct ProcessHelperCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var helper: ProcessHelperSwitch
    let choice: ProcessColumnChoice
    @State private var keys = ProcessChooserKeys()

    static let title = "Facts of All Programs"
    private func close() { choice.close() }

    var body: some View {
        ProcessPanel(symbol: ProcessHelperSwitch.symbol, title: Self.title, size: CGSize(width: sz(440), height: 0), close: close, first: { [keys] in keys.stop(at: 1) }) {
            ViewThatFits(in: .vertical) {
                words
                ScrollView { words }
            }
            HStack(spacing: sz(8)) {
                Spacer(minLength: 0)
                button(1, helper.state.canTurnOn ? "Cancel" : "Close", "Close this panel (Escape)", close)
                if helper.state.canTurnOff { button(2, "Turn Off", "Needs no password") { helper.turnOff() } }
                if case .needsApproval = helper.state {
                    button(3, "Open Login Items", "Opens System Settings, where macOS wants your approval") { helper.openLoginItems() }
                }
                if helper.state.canTurnOn { button(4, "Turn On", "macOS will ask for an administrator") { helper.turnOn() } }
            }
        }
        .onChange(of: helper.state) { _, new in if new == .on(nil) || new == .off(nil) { close() } }
    }

    private func button(_ place: Int, _ title: String, _ hint: String, _ action: @escaping () -> Void) -> some View {
        ProcessPanelButton(keys: keys, place: place, title: title, hint: hint, cancel: close, action: action)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            if helper.state != .off(nil), let sentence = helper.state.sentence {
                Text(sentence).font(Neon.font(12, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(ProcessHelperSwitch.about, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
        }
        .font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The last field of the status bar. Its click opens the panel, which says more and has the buttons.
struct ProcessHelperField<Content: View>: View {
    let state: ProcessHelperSwitch.State
    let choice: ProcessColumnChoice
    @ViewBuilder let content: () -> Content
    @State private var isUnder = false

    var body: some View {
        Button { choice.openHelper() } label: {
            content().frame(maxHeight: .infinity).background(isUnder ? Neon.cardHi : .clear).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isUnder = $0 }
        .pointerStyle(.link)
        .help(state.sentence ?? "")
        .accessibilityLabel(state.sentence ?? "")
        .accessibilityHint("Opens \(ProcessHelperCard.title)")
    }
}

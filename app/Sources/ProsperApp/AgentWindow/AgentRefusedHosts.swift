import AppKit
import ProsperWebBlock
import SwiftUI

/// #3591: the words about the hosts a sign-in page was refused.
enum AgentRefusedText {
    static let title = "Hosts that were refused", copy = "Copy", clear = "Clear"
    static let kept = "The refused hosts stay here for an hour at most."
    static let intro = "The page asked for these, and they are not in the target. Prosper only shows the names and adds none. Add a name on your iPhone only if you know whose it is: it is then open at each later sign-in, also for what leaves the page."
    static let script = "A script from a name you add can do everything in this page that you can."
    static let lacks = "Some can be missing here: what a script loads by itself, the fonts and pictures of a style sheet, and what one page asks for beyond 16 names."
    static let before = "Until the sign-in was through", after = "After the sign-in"
    /// Before the signature the agent can use the page too (WebSignIns.sight).
    static let beforeWho = "An agent can have worked in the page then too.", afterWho = "An agent was working in the page then."
    static let more = "More were asked for."

    static func line(_ count: Int) -> String { count > 0 ? "\(title) (\(count))" : title }

    static func use(_ use: WebSignInMissing.Use) -> String {
        switch use {
        case .page: "a page"
        case .frame: "a frame"
        case .script: "a script"
        case .style: "a style sheet"
        case .picture: "a picture"
        case .media: "sound or video"
        case .connection: "a connection"
        }
    }

    /// What it was for, and where in a target such a name belongs. A part is never offered as a site.
    static func what(_ name: WebSignInMissing.Name) -> String {
        let uses = name.uses.map(use).joined(separator: ", ")
        let first = uses.prefix(1).uppercased() + uses.dropFirst()
        let place = name.uses.contains(.page) ? (name.never == nil ? "a sign-in host or a site" : "a sign-in host") : "a part"
        return "\(first). In a target it would be \(place)."
    }

    static func frame(_ name: WebSignInMissing.Name) -> String? {
        name.frame.map { $0.isEmpty ? "Asked for in a frame without a name." : "Asked for in a frame of \($0)" }
    }

    static func warning(_ why: WebSignInNever.Reason) -> String {
        let what = switch why {
        case .account: "Accounts are managed there."
        case .identity: "Other people\u{2019}s sign-ins are managed there."
        case .passwords: "Passwords are kept there."
        }
        return "\(what) It cannot be a site."
    }

    static func unnamed(_ count: Int) -> String {
        switch count {
        case 1: "1 address without a name."
        case WebSignInMissing.mostUnnamed...: "\(count) or more addresses without a name."
        default: "\(count) addresses without a name."
        }
    }
}

/// #3591: under the row of a sign-in, folded. It shows and copies; nothing here adds a name to a target.
struct AgentRefusedHosts: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    let missing: WebSignInMissing
    let target: String
    @State var isOpen = false
    /// With the mark for secrets: Prosper's own clipboard history would write the name to disk.
    var copy: @MainActor (String) -> Void = { PlainListController.put([$0], isSecret: true) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            CleanupMoreButton(name: AgentRefusedText.line(missing.count), isOpen: isOpen) { isOpen.toggle() }
            if isOpen {
                VStack(alignment: .leading, spacing: sz(8)) {
                    caption(AgentRefusedText.intro)
                    caption(AgentRefusedText.script)
                    group(AgentRefusedText.before, AgentRefusedText.beforeWho, missing.before)
                    group(AgentRefusedText.after, AgentRefusedText.afterWho, missing.after)
                    caption(AgentRefusedText.lacks)
                }
                .padding(.leading, sz(15))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(AgentRefusedText.title), \(target)"))
    }

    @ViewBuilder private func group(_ title: String, _ who: String, _ group: WebSignInMissing.Group) -> some View {
        if !group.isEmpty {
            VStack(alignment: .leading, spacing: sz(2)) {
                Text(verbatim: title).font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary).accessibilityAddTraits(.isHeader)
                caption(who)
            }
            .padding(.top, sz(4))
            ForEach(group.names) { row($0) }
            if group.unnamed > 0 { caption(AgentRefusedText.unnamed(group.unnamed)) }
            if group.isMore { caption(AgentRefusedText.more) }
        }
    }

    private func row(_ name: WebSignInMissing.Name) -> some View {
        HStack(alignment: .top, spacing: sz(12)) {
            VStack(alignment: .leading, spacing: sz(2)) {
                // Whole, over as many lines as it takes: whose name it is stands at its end.
                Text(verbatim: name.name).font(Neon.font(12, design: .monospaced)).foregroundStyle(Neon.textPrimary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                caption(AgentRefusedText.what(name))
                if let frame = AgentRefusedText.frame(name) { caption(frame) }
                if let why = name.never {
                    Label { caption(AgentRefusedText.warning(why)) } icon: {
                        Image(systemName: "exclamationmark.triangle").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).accessibilityHidden(true)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(AgentRefusedText.copy) { copy(name.name) }.buttonStyle(.neon).fixedSize()
                .accessibilityLabel(Text(verbatim: "Copy \(name.name)"))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}

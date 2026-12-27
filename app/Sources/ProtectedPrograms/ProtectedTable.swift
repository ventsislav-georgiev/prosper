/// #3072: the programs an agent may never touch, and those that can run commands for it. The one place with this data,
/// sorted by id, then by team; ids in small letters. Read by Process Lab for agents, app blocks and the process helper.
package enum ProtectedTable {
    package enum Group: String, Sendable, CaseIterable {
        case passwords, authenticator, wallet
        /// Prosper, System Settings, Keychain Access, macOS' own questions.
        case prosper, system
        /// The makers of Claude and Codex.
        case agentMaker
        /// Security and management programs.
        case security
    }

    package enum Maker: Sendable, Equatable {
        /// Every program of this team belongs to the entry's group.
        case team(String)
        /// Apple's programs are known by the platform flag, not by a team.
        case apple
        case notKnown
    }

    package struct Entry: Sendable {
        /// nil: the team alone. An own build under such a maker's id is a normal question.
        package let id: String?
        package let maker: Maker
        package let group: Group
        /// Inline completion stays off in it (AppProfile).
        package let noCompletion: Bool

        init(_ id: String?, _ maker: Maker, _ group: Group, noCompletion: Bool = false) {
            (self.id, self.maker, self.group, self.noCompletion) = (id, maker, group, noCompletion)
        }
    }

    package static let entries: [Entry] = [
        Entry(nil, .team("2DC432GLL2"), .agentMaker),   // OpenAI
        Entry(nil, .team("483DWKW443"), .security),     // Jamf
        Entry(nil, .team("4AYE5J54KN"), .security),     // SentinelOne
        Entry(nil, .team("Q6L2SF6YDW"), .agentMaker),   // Anthropic
        Entry(nil, .team("X9E956P446"), .security),     // CrowdStrike
        Entry("com.1password.1password", .team("2BUA8C4S2C"), .passwords, noCompletion: true),
        Entry("com.1password.1password-launcher", .team("2BUA8C4S2C"), .passwords, noCompletion: true),
        Entry("com.agilebits.onepassword", .team("2BUA8C4S2C"), .passwords, noCompletion: true),
        Entry("com.agilebits.onepassword4", .team("2BUA8C4S2C"), .passwords, noCompletion: true),
        Entry("com.apple.keychainaccess", .apple, .system),
        Entry("com.apple.passwords", .apple, .passwords, noCompletion: true),
        Entry("com.apple.securityagent", .apple, .system),          // asks for the Mac's password
        Entry("com.apple.systempreferences", .apple, .system),      // System Settings
        Entry("com.apple.usernotificationcenter", .apple, .system), // asks for permissions
        Entry("com.authy.authy-mac", .notKnown, .authenticator),
        Entry("com.bitwarden.desktop", .team("LTZ2PFU5D6"), .passwords, noCompletion: true),
        Entry("com.dashlane.dashlanephoenix", .notKnown, .passwords, noCompletion: true),
        Entry("com.lastpass.lastpassmacdesktop", .notKnown, .passwords, noCompletion: true),
        Entry("com.ledger.live", .notKnown, .wallet),
        Entry("eu.illegible.prosper", .team("V5XV3994L8"), .prosper),   // ProsperExtensionXPC.hostTeamID
        Entry("in.sinew.enpass.mac", .notKnown, .passwords, noCompletion: true),
        Entry("io.trezor.trezorsuite", .notKnown, .wallet),
        Entry("org.keepassxc.keepassxc", .notKnown, .passwords),
    ]

    /// Terminals, editors with a terminal, database and container clients: a question with a line of its own.
    package static let commandPrograms: [String] = [
        "co.zeit.hyper",
        "com.apple.dt.xcode",
        "com.apple.terminal",
        "com.docker.docker",
        "com.github.atom",
        "com.googlecode.iterm2",
        "com.jetbrains",                    // every program of theirs, DataGrip too
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.mitchellh.ghostty",
        "com.sequel-ace.sequel-ace",
        "com.sublimetext.4",
        "com.tinyapp.tableplus",
        "com.todesktop.230313mzl4w4u92",    // Cursor
        "com.vscodium",
        "dev.kdrag0n.macvirt",              // OrbStack
        "dev.warp.warp-stable",
        "dev.zed.zed",
        "io.alacritty",
        "net.kovidgoyal.kitty",
        "org.jkiss.dbeaver.core.product",
        "org.tabby",
    ]

    /// The ids AppProfile never completes in.
    package static let noCompletionIDs: Set<String> = Set(entries.filter(\.noCompletion).compactMap(\.id))

    static func group(id: String) -> Group? {
        entries.first { $0.id.map { covers($0, id) } ?? false }?.group
    }

    static func group(team: String) -> Group? { entries.first { $0.maker == .team(team) }?.group }

    static func runsCommands(id: String) -> Bool { commandPrograms.contains { covers($0, id) } }

    /// The id itself and its helpers ("com.example.app.helper"), in any case of letters.
    private static func covers(_ listed: String, _ id: String) -> Bool {
        let id = id.lowercased()
        return id == listed || id.hasPrefix(listed + ".")
    }
}

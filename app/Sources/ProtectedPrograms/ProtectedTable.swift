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
        /// #3152: the person's phone behind one window: its codes, wallet and messages. For `.using` only.
        case phone
    }

    package enum Maker: Sendable, Equatable {
        /// Every program of this team belongs to the entry's group.
        case team(String)
        /// Apple's programs are known by the platform flag, not by a team.
        case apple
        /// Not known, or it makes other programs too: the id alone counts.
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
        Entry(nil, .team("234QNB7GCA"), .passwords),   // Keeper
        Entry(nil, .team("24W52P9M7W"), .security),   // Netskope
        Entry(nil, .team("2DC432GLL2"), .agentMaker),   // OpenAI
        Entry(nil, .team("2H5GFH3774"), .security),   // Sophos
        Entry(nil, .team("483DWKW443"), .security),     // Jamf
        Entry(nil, .team("4AYE5J54KN"), .security),     // SentinelOne
        Entry(nil, .team("55SM4L4Z97"), .passwords),   // MacPass
        Entry(nil, .team("7ADB8CC6TF"), .passwords),   // Enpass
        Entry(nil, .team("7AGZNQ2S2T"), .security),   // Carbon Black
        Entry(nil, .team("8VBZ3948LU"), .security),   // Fleet
        Entry(nil, .team("E8P47U2H32"), .security),   // Trend Micro
        Entry(nil, .team("G2S7P7J672"), .passwords),   // KeePassXC
        Entry(nil, .team("GUNFMW623Y"), .security),   // Bitdefender, from a weak source
        Entry(nil, .team("GVZRY6KDKR"), .security),   // Malwarebytes
        Entry(nil, .team("LQA3CS5MM7"), .authenticator),   // Yubico
        Entry(nil, .team("N24REP3BMN"), .passwords),   // LastPass
        Entry(nil, .team("N985MXSH85"), .security),   // JumpCloud
        Entry(nil, .team("P3FGV63VK7"), .security),   // Kandji, Iru
        Entry(nil, .team("P8DQRXPVLP"), .security),   // ESET
        Entry(nil, .team("PCBCQZJ7S7"), .security),   // Zscaler
        Entry(nil, .team("PXPZ95SK77"), .security),   // Palo Alto Networks
        Entry(nil, .team("Q6L2SF6YDW"), .agentMaker),   // Anthropic
        Entry(nil, .team("R5LEJ8Y242"), .security),   // Addigy
        Entry(nil, .team("RNDLY9ZML8"), .passwords),   // LastPass
        Entry(nil, .team("S2ZMFGQM93"), .security),   // Workspace ONE Hub
        Entry(nil, .team("TZTPM3VTUU"), .security),   // Tanium
        Entry(nil, .team("VBG97UB4TA"), .security),   // Objective-See: LuLu and others
        Entry(nil, .team("X6LFS5BQKN"), .wallet),   // Ledger
        Entry(nil, .team("X9E956P446"), .security),     // CrowdStrike
        Entry("at.obdev.littlesnitch", .notKnown, .security),   // the team makes LaunchBar too
        Entry("com.1password.1password", .team("2BUA8C4S2C"), .passwords, noCompletion: true),
        Entry("com.1password.1password-launcher", .team("2BUA8C4S2C"), .passwords, noCompletion: true),
        Entry("com.2stable.2fa", .notKnown, .authenticator),
        Entry("com.2stable.passwords", .notKnown, .passwords),
        Entry("com.agilebits.onepassword", .team("2BUA8C4S2C"), .passwords, noCompletion: true),
        Entry("com.agilebits.onepassword4", .team("2BUA8C4S2C"), .passwords, noCompletion: true),
        Entry("com.apple.keychainaccess", .apple, .system),
        Entry("com.apple.passwords", .apple, .passwords, noCompletion: true),
        Entry("com.apple.securityagent", .apple, .system),          // asks for the Mac's password
        Entry("com.apple.systempreferences", .apple, .system),      // System Settings
        Entry("com.apple.usernotificationcenter", .apple, .system), // asks for permissions
        Entry("com.authy", .notKnown, .authenticator),   // its iPad app
        Entry("com.authy.authy-mac", .notKnown, .authenticator),
        Entry("com.bitwarden.desktop", .team("LTZ2PFU5D6"), .passwords, noCompletion: true),
        Entry("com.callpod.keepermac", .notKnown, .passwords),   // Keeper from the App Store
        Entry("com.cisco.anyconnect", .notKnown, .security),   // the team makes programs for meetings too
        Entry("com.cisco.endpoint", .notKnown, .security),
        Entry("com.cisco.secureclient", .notKnown, .security),
        Entry("com.dashlane.dashlanephoenix", .notKnown, .passwords, noCompletion: true),
        Entry("com.google.authenticator", .notKnown, .authenticator),   // an iPad app
        Entry("com.googlecode.munki", .notKnown, .security),
        Entry("com.hexnode", .notKnown, .security),
        Entry("com.hicknhacksoftware.macpass", .notKnown, .passwords),
        Entry("com.keepassium", .notKnown, .passwords),
        Entry("com.keepersecurity.passwordmanager", .notKnown, .passwords),
        Entry("com.lastpass", .notKnown, .passwords),   // its Safari app
        Entry("com.lastpass.lastpassmacdesktop", .notKnown, .passwords, noCompletion: true),
        Entry("com.ledger.live", .notKnown, .wallet),
        Entry("com.markmcguill.strongbox", .notKnown, .passwords),
        Entry("com.microsoft.azureauthenticator", .notKnown, .authenticator),   // an iPad app
        Entry("com.microsoft.companyportalmac", .notKnown, .security),   // Intune
        Entry("com.microsoft.wdav", .notKnown, .security),   // Defender; the team makes Office too
        Entry("com.mosyle", .notKnown, .security),
        Entry("com.neilsardesai.step-two-mac", .notKnown, .authenticator),
        Entry("com.nordsec.nordpass", .notKnown, .passwords),
        Entry("com.outercorner.secrets", .notKnown, .passwords),
        Entry("com.sibersystems.roboform", .notKnown, .passwords),
        Entry("com.sibersystems.roboformmac", .notKnown, .passwords),
        Entry("com.sparrowwallet.sparrow", .notKnown, .wallet),
        Entry("com.twofas", .notKnown, .authenticator),   // 2FAS
        Entry("com.yourcompany.monero-wallet-gui", .notKnown, .wallet),   // Monero, as it ships
        Entry("com.yubico", .notKnown, .authenticator),
        Entry("eu.illegible.prosper", .team("V5XV3994L8"), .prosper),   // ProsperExtensionXPC.hostTeamID
        Entry("in.sinew.enpass-desktop", .notKnown, .passwords),
        Entry("in.sinew.enpass.mac", .notKnown, .passwords, noCompletion: true),
        Entry("io.atomicwallet", .notKnown, .wallet),
        Entry("io.ente.auth", .notKnown, .authenticator),   // the team makes Photos too
        Entry("io.trezor.trezorsuite", .notKnown, .wallet),
        Entry("maccatalyst.de.cooperrs.authenticator", .notKnown, .authenticator),   // OTP Auth
        Entry("me.proton.authenticator", .notKnown, .authenticator),
        Entry("me.proton.pass", .notKnown, .passwords),   // the team makes Mail and Drive too
        Entry("org.bitcoin.bitcoin-qt", .notKnown, .wallet),
        Entry("org.bitcoinfoundation.bitcoin-qt", .notKnown, .wallet),
        Entry("org.getmonero.monero-core", .notKnown, .wallet),
        Entry("org.keepassx.keepassxc", .notKnown, .passwords),   // KeePassXC before 2.5.4
        Entry("org.keepassxc.keepassxc", .notKnown, .passwords),
        Entry("org.monero-project.monero-wallet-gui", .notKnown, .wallet),
        Entry("org.org.pythonmac.unspecified.electrum", .notKnown, .wallet),
    ]

    /// #3152: never to be used either. What `.changing` answers does not know them, nor the lists marked so below.
    package static let usingEntries: [Entry] = [
        Entry("com.apple.screencontinuity", .apple, .phone),     // iPhone Mirroring
        Entry("eu.illegible.prosperios", .notKnown, .prosper),   // Prosper's phone app: no dot after "prosper"
    ]

    /// Terminals, editors with a terminal, container clients, launchers, automation: a question with a line of its own.
    package static let commandPrograms: [String] = [
        "at.obdev.launchbar",
        "co.zeit.hyper",
        "com.apple.automator",
        "com.apple.dt.xcode",
        "com.apple.scripteditor2",
        "com.apple.shortcuts",
        "com.apple.terminal",
        "com.blacktree.quicksilver",
        "com.docker.docker",
        "com.github.atom",
        "com.github.wez.wezterm",
        "com.googlecode.iterm2",
        "com.hegenberg.bettertouchtool",
        "com.jetbrains",                    // every program of theirs, DataGrip too
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.mitchellh.ghostty",
        "com.panic.nova",
        "com.raphaelamorim.rio",
        "com.raycast.macos",
        "com.runningwithcrayons.alfred",
        "com.stairways.keyboardmaestro",    // its editor and its engine
        "com.sublimetext.4",
        "com.todesktop.230313mzl4w4u92",    // Cursor
        "com.vscodium",
        "dev.kdrag0n.macvirt",              // OrbStack
        "dev.warp.warp-stable",
        "dev.zed.zed",
        "io.alacritty",
        "io.podmandesktop.podmandesktop",
        "io.rancherdesktop.app",
        "net.kovidgoyal.kitty",
        "org.hammerspoon.hammerspoon",
        "org.tabby",
    ]

    /// `.using` only: other releases of the programs above, whose ids have no dot after the listed one.
    package static let commandPreviews: [String] = [
        "dev.warp.warp-preview",
        "dev.zed.zed-dev",
        "dev.zed.zed-nightly",
        "dev.zed.zed-preview",
    ]

    /// #3152: database clients, which may hold a connection to production.
    package static let productionPrograms: [String] = [
        "at.eggerapps.postico",
        "com.mongodb.compass",
        "com.sequel-ace.sequel-ace",
        "com.sequelpro.sequelpro",
        "com.tinyapp.tableplus",
        "org.jkiss.dbeaver.core.product",
    ]

    /// #3152: VPN clients and Activity Monitor, which can switch a protection off. The group `security` can too.
    package static let protectionPrograms: [String] = [
        "ch.protonvpn.mac",
        "com.apple.activitymonitor",
        "com.cloudflare.1dot1dot1dot1.macos",
        "com.tailscale.ipn.macos",          // from the App Store
        "com.viscosityvpn.viscosity",
        "com.wireguard.macos",
        "io.tailscale.ipn.macsys",
        "net.mullvad.vpn",
        "net.tunnelblick.tunnelblick",
    ]

    /// `.using` only: at work in the pages the person is signed in to. Browsers are known by ProgramFacts.links.
    package static let accountPrograms: [String] = [
        "net.tampermonkey.safariwebext",
    ]

    /// `.using` only: chat, phone, assistants. Mail programs are known by ProgramFacts.links too.
    package static let sendingPrograms: [String] = [
        "com.apple.campo",                  // Siri AI
        "com.apple.facetime",
        "com.apple.mail",
        "com.apple.mobilephone",
        "com.apple.mobilesms",              // Messages
        "com.apple.siri.launcher",
        "com.hnc.discord",
        "com.hnc.discordcanary",
        "com.hnc.discordptb",
        "com.microsoft.outlook",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.tdesktop.telegram",
        "com.tinyspeck.slackmacgap",
        "com.viber.osx",
        "net.whatsapp.whatsapp",
        "org.whispersystems.signal-desktop",
        "org.whispersystems.signal-desktop-beta",
        "ru.keepcoder.telegram",
        "us.zoom.xos",
    ]

    /// `.using` only: remote desktops and virtual machines.
    package static let remotePrograms: [String] = [
        "com.apple.remotedesktop",
        "com.apple.screensharing",
        "com.carriez.rustdesk",
        "com.microsoft.rdc.macos",
        "com.p5sys.jump.mac.viewer",
        "com.parallels.desktop",
        "com.philandro.anydesk",
        "com.realvnc.vncviewer",
        "com.teamviewer.teamviewer",
        "com.utmapp.utm",
        "com.vmware.fusion",
        "org.virtualbox.app",
    ]

    /// `.using` only.
    package static let erasingPrograms: [String] = [
        "com.apple.diskutility",
        "com.apple.migrateassistant",
    ]

    /// `.using` only.
    package static let secretPrograms: [String] = [
        "org.gpgtools.gpgkeychain",
    ]

    /// #3085: the programs of the Claude and Codex command-line packages, exactly as their signatures name them. Own builds
    /// ship them, so as a part they do not make a changed copy; a running one is protected by its own team. The Claude and
    /// Codex apps have many other parts by these teams, and those still count.
    static let agentCommandParts: [String] = [
        "codex",
        "codex-code-mode-host",
        "codex-exec-server",
        "com.anthropic.claude-code",
        "com.openai.codex.voice-host",
    ]

    static func isCommandPart(_ identifier: String, of group: Group) -> Bool {
        group == .agentMaker && agentCommandParts.contains(identifier)
    }

    /// The ids AppProfile never completes in.
    package static let noCompletionIDs: Set<String> = Set(entries.filter(\.noCompletion).compactMap(\.id))

    static func group(id: String, for purpose: ProgramVerdict.Purpose) -> Group? {
        (purpose == .using ? entries + usingEntries : entries).first { $0.id.map { covers($0, id) } ?? false }?.group
    }

    static func group(team: String) -> Group? { entries.first { $0.maker == .team(team) }?.group }

    /// Whether a program, or a part, of Prosper's own team is Prosper. Its helpers (ProsperHelper, dch) are signed under
    /// their file's name, so a name without a dot counts as none at all does; and it ships Sparkle, its updater.
    static func isProsper(_ names: [String]) -> Bool {
        names.isEmpty || names.contains { name in
            !name.contains(".") || group(id: name, for: .using) == .prosper || covers("org.sparkle-project", name)
        }
    }

    /// What the question names about it.
    static func lines(id: String, for purpose: ProgramVerdict.Purpose) -> [ProgramVerdict.Line] {
        let always: [([String], ProgramVerdict.Line)] = [
            (commandPrograms, .runsCommands), (productionPrograms, .production), (protectionPrograms, .protection),
        ]
        let using: [([String], ProgramVerdict.Line)] = [
            (commandPreviews, .runsCommands), (accountPrograms, .accounts), (sendingPrograms, .sends),
            (remotePrograms, .otherComputer), (erasingPrograms, .erases), (secretPrograms, .secrets),
        ]
        return (purpose == .using ? always + using : always).filter { $0.0.contains { covers($0, id) } }.map(\.1)
    }

    /// The id itself and its helpers ("com.example.app.helper"), in any case of letters; `listed` is in small ones.
    static func covers(_ listed: String, _ id: String) -> Bool {
        let id = id.lowercased()
        return id == listed || id.hasPrefix(listed + ".")
    }
}

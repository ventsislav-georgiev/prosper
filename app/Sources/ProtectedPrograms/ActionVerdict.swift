import Foundation

/// #3638: whether the root helper may act on a program once an administrator has said yes to this very request. Pure: the
/// caller reads the facts by the audit token of the program it will act on. Names and claims only ever say never.
package enum ActionVerdict: Sendable, Equatable {
    package enum Action: Sendable, Equatable, CaseIterable { case end, forceEnd, priority, background }

    package enum Reason: Sendable, Equatable, CaseIterable {
        /// Process 0 or 1, or no process number at all.
        case core
        /// Prosper, its helper, any program of its team.
        case prosper
        case unreadable
        /// Its file was replaced while it runs.
        case replaced
        /// Its signature does not hold, or names a team that did not sign it.
        case changed
        case liveSession
        /// A security or management program, or one by the maker of a protecting extension.
        case security
        /// Which extensions protect this Mac could not be found out.
        case protectorsUnknown
        /// A password, code or wallet program: it may be asked to end, no more.
        case keys
        case system
        /// A program of macOS that may be ended, no more.
        case systemEndOnly

        /// For the person: what is refused, and why.
        package var sentence: String {
            switch self {
            case .core: "All of macOS depends on this process, so Prosper leaves it alone."
            case .prosper: "This is a part of Prosper, and Prosper does not do this to itself."
            case .unreadable: "Prosper could not check this program, so it leaves it alone."
            case .replaced: "This program was updated while it was open, so Prosper leaves it alone until it is opened again."
            case .changed: "This program is not as its maker left it, so Prosper leaves it alone."
            case .liveSession: "A running agent session needs this program, so Prosper leaves it alone."
            case .security: "This program protects or manages this Mac, so Prosper leaves it alone."
            case .protectorsUnknown: "Prosper could not find out which programs protect this Mac, so it leaves this one alone."
            case .keys: "This program keeps passwords or keys, so Prosper can only ask it to quit."
            case .system: "macOS needs this program, so Prosper leaves it alone."
            case .systemEndOnly: "macOS needs this program, so Prosper can end it but not slow it down."
            }
        }
    }

    case may
    case never(Reason)

    /// The programs of macOS an administrator may end: macOS starts them again. By their full real path, and only with the
    /// platform flag. Each was ended by hand once before the action ships; one that did not come back well is taken out here.
    static let endable: Set<String> = [
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds",
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds_stores",
        "/usr/sbin/bluetoothd",
        "/usr/sbin/cfprefsd",
        "/usr/sbin/coreaudiod",
    ]

    /// Only macOS' own programs are here, on its sealed volume. One without the platform flag is not what it seems.
    static let systemPlaces = ["/System/Applications/", "/System/Library/", "/bin/", "/sbin/", "/usr/bin/", "/usr/lib/", "/usr/libexec/", "/usr/sbin/"]

    /// The user does not count: what is another user's or root's own is for the administrator to decide, each time.
    /// - Parameters:
    ///   - ours: the helper's own process number.
    ///   - extensionTeams: ExtensionTeams.read() of this request.
    package static func of(_ facts: ProgramFacts, pid: Int32, ours: Int32, action: Action, extensionTeams: Set<String>?) -> ActionVerdict {
        if pid <= 1 { return .never(.core) }
        if pid == ours { return .never(.prosper) }
        // Before all that is read from it: from here on a team is the one that signed.
        switch facts.signature {
        case .unreadable: return .never(facts.isReplaced ? .replaced : .unreadable)
        case .invalid: return .never(.changed)
        case .valid, .development, .unsigned: break
        }
        switch facts.session {
        case .agent, .master: return .never(.liveSession)
        case .unknown: return .never(.unreadable)
        case .none: break
        }
        if let team = facts.team, !team.isEmpty {
            if team == facts.ourTeam { return .never(.prosper) }
            if let group = ProtectedTable.group(team: team), let reason = refusal(group, action) { return .never(reason) }
        }
        for name in facts.names {
            // `.using` knows every entry, `.changing` not the phone's.
            if let group = ProtectedTable.group(id: name, for: .using), let reason = refusal(group, action) { return .never(reason) }
        }
        if !facts.entitlements.isEmpty { return .never(.security) }
        guard let extensionTeams else { return .never(.protectorsUnknown) }
        if let team = facts.team, extensionTeams.contains(team) { return .never(.security) }

        guard facts.isPlatform || systemPlaces.contains(where: { facts.path?.hasPrefix($0) == true }) else { return .may }
        guard facts.isPlatform, facts.signature == .valid, let path = facts.path, endable.contains(path) else { return .never(.system) }
        switch action {
        case .end, .forceEnd: return .may
        case .priority, .background: return .never(.systemEndOnly)
        }
    }

    /// nil: the group is no reason against this action.
    private static func refusal(_ group: ProtectedTable.Group, _ action: Action) -> Reason? {
        switch group {
        case .prosper: .prosper
        case .security: .security
        case .system, .phone: .system
        // To be ended by force in the middle of writing could cost the person all they keep there.
        case .passwords, .authenticator, .wallet: action == .end ? nil : .keys
        // Outside a live session these are programs as others are: no agent asks here, a person does.
        case .agentMaker: nil
        }
    }
}

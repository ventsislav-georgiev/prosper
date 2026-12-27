import Foundation

/// #3072: what is known of one program. ProgramReader collects it; a session's part comes from the caller.
package struct ProgramFacts: Sendable, Equatable {
    package enum Signature: Sendable, Equatable {
        /// Valid; with a `team` it is a maker's, chained to Apple. Without one: ad hoc or self-made.
        case valid
        case unsigned
        /// There is a signature and it does not hold.
        case invalid
        case unreadable
    }

    package enum Session: Sendable, Equatable {
        case none
        /// The agent of a live session, or anything between it and its dch master.
        case agent
        case master
        /// The caller could not find out.
        case unknown
    }

    package enum Entitlement: Sendable, Hashable { case endpointSecurity, networkFilter }

    /// A program or library inside the bundle, as its own signature names it.
    package struct Part: Sendable, Equatable {
        package var identifier: String
        package var team: String?
        package init(identifier: String, team: String?) { (self.identifier, self.team) = (identifier, team) }
    }

    /// The team of the asking program; nil when it has none.
    package var ourTeam: String?
    /// The user the agent works for.
    package var person: uid_t
    package var session: Session
    package var signature: Signature = .unreadable
    package var isPlatform = false
    /// As written in the signature: a claim unless `maker` gives it.
    package var team: String?
    package var identifier: String?
    package var bundleID: String?
    package var entitlements: Set<Entitlement> = []
    package var user: uid_t?
    /// The real path of the bundle, or of the program when it has none.
    package var path: String?
    package var codeHash: Data?
    /// nil: could not be read, or not looked at because there is a maker.
    package var parts: [Part]?
    /// Whether an installed program with the same bundle id has a maker's signature; nil: could not be found out.
    package var makersCopyInstalled: Bool?
    /// The file was replaced while the program runs. Its signature is unreadable until it is started again, and the
    /// caller can say so.
    package var isReplaced = false

    package init(ourTeam: String?, person: uid_t, session: Session) {
        (self.ourTeam, self.person, self.session) = (ourTeam, person, session)
    }

    /// The team that vouches for this program, for the question's text.
    package var maker: String? { signature == .valid ? team.flatMap { $0.isEmpty ? nil : $0 } : nil }
}

/// #3072: whether an agent may ask for a program. Names and claims may say never; nothing but the person says yes.
package enum ProgramVerdict: Sendable, Equatable {
    package enum Reason: Sendable, Equatable {
        case listed(ProtectedTable.Group)
        case liveSession
        case otherUser
        /// Changed from a maker's program.
        case changedCopy
        case unreadable
    }

    package enum Line: Sendable, Equatable {
        case noMaker
        /// It can run commands without the agent's own checks.
        case runsCommands
    }

    case never(Reason)
    /// A question, with these extra lines. `ownBuildBox`: the box "This is my own build of X" must be ticked first.
    case ask(lines: [Line], ownBuildBox: Bool)

    /// - Parameter notedCopies: the code hashes of the changed copies Process Lab made.
    package static func of(_ facts: ProgramFacts, notedCopies: Set<Data> = []) -> ProgramVerdict {
        switch facts.session {
        case .agent, .master: return .never(.liveSession)
        case .unknown: return .never(.unreadable)
        case .none: break
        }
        // A team counts here even when the signature does not hold: it only says no.
        if let team = facts.team, let group = protectedGroup(team, facts) { return .never(.listed(group)) }
        let names = [facts.bundleID, facts.identifier].compactMap { $0 }.filter { !$0.isEmpty }
        if let group = names.lazy.compactMap(ProtectedTable.group(id:)).first { return .never(.listed(group)) }
        if facts.isPlatform { return .never(.listed(.system)) }
        if !facts.entitlements.isEmpty { return .never(.listed(.security)) }
        guard let user = facts.user else { return .never(.unreadable) }
        if user != facts.person { return .never(.otherUser) }
        if let hash = facts.codeHash, notedCopies.contains(hash) { return .never(.changedCopy) }
        if facts.signature == .unreadable { return .never(.unreadable) }

        let commands: [Line] = names.contains(where: ProtectedTable.runsCommands(id:)) ? [.runsCommands] : []
        if facts.maker != nil { return .ask(lines: commands, ownBuildBox: false) }

        guard let parts = facts.parts else { return .never(.unreadable) }
        let own = names.first?.lowercased()
        for part in parts {
            guard let team = part.team, !team.isEmpty else { continue }
            // Parts of other makers are normal in an own build (engines, updaters).
            if protectedGroup(team, facts) != nil { return .never(.changedCopy) }
            if let own, part.identifier.lowercased().hasPrefix(own) { return .never(.changedCopy) }
        }
        return .ask(lines: [.noMaker] + commands, ownBuildBox: own != nil && facts.makersCopyInstalled != false)
    }

    private static func protectedGroup(_ team: String, _ facts: ProgramFacts) -> ProtectedTable.Group? {
        guard !team.isEmpty else { return nil }
        return team == facts.ourTeam ? .prosper : ProtectedTable.group(team: team)
    }
}

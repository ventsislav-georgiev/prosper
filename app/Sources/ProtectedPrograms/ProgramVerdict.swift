import Foundation

/// #3072: what is known of one program. ProgramReader collects it; a session's part comes from the caller.
package struct ProgramFacts: Sendable, Equatable {
    package enum Signature: Sendable, Equatable {
        /// Valid; with a `team` it is a maker's, by Developer ID or the App Store. Without one: ad hoc or self-made.
        case valid
        /// Holds, by another certificate Apple gave to `team` (#3085: Apple Development, which any Apple account gets): the
        /// person's own build most often, and no maker's.
        case development
        case unsigned
        /// There is a signature and it does not hold, or it names a team that did not sign it.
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

    /// #3152: links the program says it opens, by the property list its signature covers: a browser, a mail program.
    package enum Link: Sendable, Hashable { case web, mail }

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
    package var links: Set<Link> = []
    package var user: uid_t?
    /// The real path of the bundle, or of the program when it has none.
    package var path: String?
    package var codeHash: Data?
    /// nil: could not be read, or not looked at because there is a maker.
    package var parts: [Part]?
    /// The signature was read, but the time was up during the look at the parts (or at the installed copies).
    package var tookTooLong = false
    /// Whether an installed program under one of its `names` has a maker's signature; nil: could not be found out.
    package var makersCopyInstalled: Bool?
    /// The file was replaced while the program runs. Its signature is unreadable until it is started again, and the
    /// caller can say so.
    package var isReplaced = false

    package init(ourTeam: String?, person: uid_t, session: Session) {
        (self.ourTeam, self.person, self.session) = (ourTeam, person, session)
    }

    /// What it calls itself: the bundle id, then the identifier in its signature when that is another. A changed copy may
    /// have a new one and still the old other.
    var names: [String] {
        var names = [bundleID, identifier].compactMap { $0 }.filter { !$0.isEmpty }
        if names.count == 2, names.first?.lowercased() == names.last?.lowercased() { names.removeLast() }
        return names
    }

    /// The team that vouches for this program, for the question's text.
    package var maker: String? { signature == .valid ? team.flatMap { $0.isEmpty ? nil : $0 } : nil }

    /// Safari's real place, on a volume of macOS' own. Exactly this one: nothing beside it or inside it.
    static let safari = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"

    /// #3152: one of Apple's own apps (Notes, Terminal). A file can claim to be Apple's, so its place counts too: that folder
    /// is on the sealed system volume. Finder, the Dock, the login window and macOS' own questions are elsewhere.
    package var isAppleApp: Bool {
        isPlatform && signature == .valid && (path?.hasPrefix("/System/Applications/") == true || path == Self.safari)
    }

    /// Somebody stands for this program: a maker's team, or Apple for its own apps.
    package var isVouchedFor: Bool { maker != nil || isAppleApp }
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
        /// It has no maker, and its parts could not all be looked at in time.
        case tookTooLong
    }

    /// A question to use a program has them in this order.
    package enum Line: Sendable, Equatable, CaseIterable {
        case noMaker
        /// #3152: it can switch off protection.
        case protection
        /// It can run commands without the agent's own checks.
        case runsCommands
        /// #3152: it may be connected to production.
        case production
        /// #3152: a browser. From here on for `.using` only.
        case accounts
        /// Mail, chat, phone, assistants.
        case sends
        /// Remote desktops and virtual machines.
        case otherComputer
        /// It can erase or move the person's data.
        case erases
        /// It holds secret keys.
        case secrets
    }

    /// #3152: what the agent wants of the program.
    package enum Purpose: Sendable, Equatable {
        /// Its memory or its processes: Apple's programs and security programs are never touched.
        case changing
        /// To see and use its windows, as the person does: both are a question.
        case using

        func refuses(_ group: ProtectedTable.Group) -> Bool { self == .changing || group != .security }
    }

    case never(Reason)
    /// A question, with these extra lines. `ownBuildBox`: the box "This is my own build of X" must be ticked first.
    case ask(lines: [Line], ownBuildBox: Bool)

    /// - Parameter notedCopies: the code hashes of the changed copies Process Lab made.
    package static func of(_ facts: ProgramFacts, for purpose: Purpose = .changing, notedCopies: Set<Data> = []) -> ProgramVerdict {
        switch facts.session {
        case .agent, .master: return .never(.liveSession)
        case .unknown: return .never(.unreadable)
        case .none: break
        }
        // A team counts here even when the signature does not hold: it only says no.
        let names = facts.names
        let teams = facts.team.flatMap { protectedGroup($0, names: names, facts, purpose) }
        if let group = teams, purpose.refuses(group) { return .never(.listed(group)) }
        if let group = names.lazy.compactMap({ ProtectedTable.group(id: $0, for: purpose) }).first(where: purpose.refuses) { return .never(.listed(group)) }
        if facts.isPlatform, purpose == .changing || !facts.isAppleApp { return .never(.listed(.system)) }
        if !facts.entitlements.isEmpty, purpose.refuses(.security) { return .never(.listed(.security)) }
        guard let user = facts.user else { return .never(.unreadable) }
        if user != facts.person { return .never(.otherUser) }
        if let hash = facts.codeHash, notedCopies.contains(hash) { return .never(.changedCopy) }
        if facts.signature == .unreadable { return .never(.unreadable) }

        // Apple gives its own apps (Shortcuts) such entitlements too; there only the list says it.
        let isSecurity = teams == .security || (!facts.isAppleApp && !facts.entitlements.isEmpty)
            || names.contains { ProtectedTable.group(id: $0, for: purpose) == .security }
        var lines = names.reduce(into: isSecurity ? [Line.protection] : []) { lines, name in
            lines += ProtectedTable.lines(id: name, for: purpose).filter { !lines.contains($0) }
        }
        if purpose == .using {
            if facts.links.contains(.web) { lines.append(.accounts) }
            if facts.links.contains(.mail) { lines.append(.sends) }
            lines = Line.allCases.filter(lines.contains)
        }
        if facts.isVouchedFor { return .ask(lines: lines, ownBuildBox: false) }

        guard let parts = facts.parts else { return .never(facts.tookTooLong ? .tookTooLong : .unreadable) }
        for part in parts {
            guard let team = part.team, !team.isEmpty else { continue }
            // Parts of other makers are normal in an own build (engines, updaters).
            if let group = protectedGroup(team, names: [part.identifier], facts, purpose), !ProtectedTable.isCommandPart(part.identifier, of: group) {
                return .never(.changedCopy)
            }
            // Parts by the program's own signer, as in every development build with a helper, are no sign of a change.
            if facts.signature == .development, team == facts.team { continue }
            if names.contains(where: { ProtectedTable.covers($0.lowercased(), part.identifier) }) { return .never(.changedCopy) }
        }
        return .ask(lines: [.noMaker] + lines, ownBuildBox: !names.isEmpty && facts.makersCopyInstalled != false)
    }

    /// `names`: what the program, or the part, of that team calls itself.
    private static func protectedGroup(_ team: String, names: [String], _ facts: ProgramFacts, _ purpose: Purpose) -> ProtectedTable.Group? {
        guard !team.isEmpty else { return nil }
        let group: ProtectedTable.Group? = team == facts.ourTeam ? .prosper : ProtectedTable.group(team: team)
        // To be used, another program of Prosper's team is as any maker's. Its memory stays closed.
        if group == .prosper, purpose == .using, !ProtectedTable.isProsper(names) { return nil }
        return group
    }
}

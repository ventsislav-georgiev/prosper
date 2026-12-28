import Foundation
@testable import ProsperApp
@testable import ProtectedPrograms
import XCTest

/// #3072: the table and the verdict, by made-up facts only.
final class ProgramVerdictTests: XCTestCase {
    private let ours = "OURTEAM001", stranger = "STRANGER01"
    private let passwordTeam = "2BUA8C4S2C", agentTeam = "Q6L2SF6YDW"

    /// A program of the person's own, signed by a maker nobody listed.
    private func signed(_ change: (inout ProgramFacts) -> Void = { _ in }) -> ProgramFacts {
        var facts = ProgramFacts(ourTeam: ours, person: 501, session: .none)
        facts.signature = .valid
        facts.team = stranger
        facts.identifier = "com.example.practice"
        facts.bundleID = "com.example.practice"
        facts.user = 501
        facts.path = "/Users/example/Practice.app"
        facts.codeHash = Data([1, 2, 3])
        change(&facts)
        return facts
    }

    /// The same without a maker, as a debug build is.
    private func own(_ change: (inout ProgramFacts) -> Void = { _ in }) -> ProgramFacts {
        signed {
            $0.team = nil
            $0.parts = []
            $0.makersCopyInstalled = false
            change(&$0)
        }
    }

    private func verdict(_ facts: ProgramFacts, _ copies: Set<Data> = []) -> ProgramVerdict { .of(facts, notedCopies: copies) }
    private let plain = ProgramVerdict.ask(lines: [], ownBuildBox: false)
    private let noMaker = ProgramVerdict.ask(lines: [.noMaker], ownBuildBox: false)
    private let boxed = ProgramVerdict.ask(lines: [.noMaker], ownBuildBox: true)

    /// The lists both purposes know, and those only `.using` does.
    private let lists: [([String], ProgramVerdict.Line)] = [
        (ProtectedTable.commandPrograms, .runsCommands), (ProtectedTable.productionPrograms, .production), (ProtectedTable.protectionPrograms, .protection),
    ]
    private let usingLists: [([String], ProgramVerdict.Line)] = [
        (ProtectedTable.commandPreviews, .runsCommands), (ProtectedTable.accountPrograms, .accounts), (ProtectedTable.sendingPrograms, .sends),
        (ProtectedTable.remotePrograms, .otherComputer), (ProtectedTable.erasingPrograms, .erases), (ProtectedTable.secretPrograms, .secrets),
    ]

    // MARK: the table

    func testTheTableIsSortedAndNoIdStandsTwice() {
        let keys = ProtectedTable.entries.map { entry -> String in
            if let id = entry.id { return "1 " + id }
            guard case .team(let team) = entry.maker else { XCTFail("neither id nor team"); return "" }
            return "0 " + team
        }
        XCTAssertEqual(keys, keys.sorted())
        let using = ProtectedTable.usingEntries.compactMap(\.id), lines = (lists + usingLists).map(\.0)
        for list in lines + [using] { XCTAssertEqual(list, list.sorted()) }
        let ids = ProtectedTable.entries.compactMap(\.id) + using + lines.joined()
        XCTAssertEqual(Set(ids).count, ids.count)
        for id in ids {
            XCTAssertEqual(id, id.lowercased())
            XCTAssertFalse(id.isEmpty)
        }
    }

    func testEveryTeamIsWellFormedAndInOneGroup() {
        var groups: [String: ProtectedTable.Group] = [:]
        for entry in ProtectedTable.entries {
            guard case .team(let team) = entry.maker else { continue }
            XCTAssertNotNil(team.wholeMatch(of: /[A-Z0-9]{10}/), team)
            XCTAssertEqual(groups[team] ?? entry.group, entry.group, team)
            groups[team] = entry.group
        }
        XCTAssertEqual(Set((ProtectedTable.entries + ProtectedTable.usingEntries).map(\.group)), Set(ProtectedTable.Group.allCases))
    }

    func testAppProfileKeepsItsNineAndItsTerminalsRunCommands() {
        XCTAssertEqual(AppProfile.secureBundleIds, [
            "com.1password.1password", "com.1password.1password-launcher", "com.agilebits.onepassword",
            "com.agilebits.onepassword4", "com.apple.passwords", "com.lastpass.lastpassmacdesktop", "com.bitwarden.desktop",
            "in.sinew.enpass.mac", "com.dashlane.dashlanephoenix",
        ])
        XCTAssertEqual(AppProfile.terminalBundleIds.subtracting(ProtectedTable.commandPrograms), [])
    }

    // MARK: never

    func testEveryIdOfTheTableIsNeverWhoeverSignedIt() {
        for entry in ProtectedTable.entries {
            guard let id = entry.id else { continue }
            for name in [id, id.uppercased(), id + ".helper"] {
                XCTAssertEqual(verdict(signed { $0.bundleID = name }), .never(.listed(entry.group)), name)
                XCTAssertEqual(verdict(signed { $0.identifier = name }), .never(.listed(entry.group)), name)
                // Without a signature, the original not installed (N3).
                XCTAssertEqual(verdict(own { $0.signature = .unsigned; $0.bundleID = name }), .never(.listed(entry.group)), name)
            }
        }
        XCTAssertEqual(verdict(signed { $0.bundleID = "com.ledger.lively" }), plain, "another program's id")
    }

    func testEveryTeamOfTheTableIsNeverUnderAnyName() {
        for entry in ProtectedTable.entries {
            guard case .team(let team) = entry.maker else { continue }
            XCTAssertEqual(verdict(signed { $0.team = team }), .never(.listed(entry.group)), team)
            XCTAssertEqual(verdict(own { $0.team = team; $0.signature = .invalid }), .never(.listed(entry.group)), "a broken signature: \(team)")
        }
    }

    func testOurOwnTeamAppleSecurityAndOtherUsers() {
        XCTAssertEqual(verdict(signed { $0.team = ours }), .never(.listed(.prosper)))
        XCTAssertEqual(verdict(signed { $0.isPlatform = true; $0.team = nil }), .never(.listed(.system)))
        XCTAssertEqual(verdict(signed { $0.entitlements = [.endpointSecurity] }), .never(.listed(.security)))
        XCTAssertEqual(verdict(signed { $0.entitlements = [.networkFilter] }), .never(.listed(.security)))
        XCTAssertEqual(verdict(signed { $0.user = 0 }), .never(.otherUser))
        XCTAssertEqual(verdict(signed { $0.user = 502 }), .never(.otherUser))
        XCTAssertEqual(verdict(signed { $0.user = nil }), .never(.unreadable))
    }

    /// A Prosper without a team takes no other program without one for its own.
    func testNoTeamIsNotOurTeam() {
        XCTAssertEqual(verdict(own { $0.ourTeam = nil }), noMaker)
        XCTAssertEqual(verdict(own { $0.ourTeam = ""; $0.team = "" }), noMaker)
    }

    func testTheAgentOfALiveSessionIsNeverAndTheSameProgramOutsideIsAsked() {
        let codex: (ProgramFacts.Session) -> ProgramFacts = { session in
            self.own { $0.session = session; $0.bundleID = "com.openai.codex"; $0.identifier = "codex" }
        }
        XCTAssertEqual(verdict(codex(.agent)), .never(.liveSession))
        XCTAssertEqual(verdict(codex(.master)), .never(.liveSession))
        XCTAssertEqual(verdict(codex(.unknown)), .never(.unreadable))
        XCTAssertEqual(verdict(codex(.none)), noMaker)
        XCTAssertEqual(verdict(signed { $0.session = .agent }), .never(.liveSession))
    }

    func testUnreadableIsNeverFine() {
        XCTAssertEqual(verdict(ProgramFacts(ourTeam: ours, person: 501, session: .none)), .never(.unreadable))
        XCTAssertEqual(verdict(signed { $0.signature = .unreadable }), .never(.unreadable), "with a maker's team")
        XCTAssertEqual(verdict(own { $0.signature = .unreadable }), .never(.unreadable))
        XCTAssertEqual(verdict(own { $0.parts = nil }), .never(.unreadable))
    }

    // MARK: changed copies and own builds

    func testACopyProcessLabNotedIsNever() {
        XCTAssertEqual(verdict(own(), [Data([1, 2, 3])]), .never(.changedCopy))
        XCTAssertEqual(verdict(own(), [Data([9])]), noMaker)
    }

    func testPartsOfTheMakerGiveAChangedCopyAway() {
        for name in ["com.example.practice", "com.example.practice.updater", "COM.example.Practice.helper"] {
            let copy = own { $0.parts = [.init(identifier: name, team: self.stranger)] }
            XCTAssertEqual(verdict(copy), .never(.changedCopy), name)
        }
        let listed = own { $0.parts = [.init(identifier: "org.example.other", team: self.passwordTeam)] }
        XCTAssertEqual(verdict(listed), .never(.changedCopy))
        XCTAssertEqual(verdict(own { $0.parts = [.init(identifier: "x", team: self.ours)] }), .never(.changedCopy))
    }

    func testAnOwnBuildWithForeignPartsIsAsked() {
        let build = own {
            $0.parts = [.init(identifier: "org.example.engine", team: self.stranger), .init(identifier: "org.example.updater", team: self.stranger),
                        .init(identifier: "com.example.practice.helper", team: nil)]
        }
        XCTAssertEqual(verdict(build), noMaker)
        // Without an id of its own nothing begins with it.
        XCTAssertEqual(verdict(own { $0.bundleID = nil; $0.identifier = ""; $0.parts = [.init(identifier: "x", team: self.stranger)] }), noMaker)
    }

    /// #3085: signed with an Apple Development certificate, which any Apple account gets.
    func testADevelopmentSignatureIsNoMakerAndItsPartsCount() {
        func build(_ parts: [ProgramFacts.Part]? = [], _ change: (inout ProgramFacts) -> Void = { _ in }) -> ProgramFacts {
            own { $0.signature = .development; $0.team = "PERSON0001"; $0.parts = parts; change(&$0) }
        }
        XCTAssertTrue(build().maker == nil)
        XCTAssertEqual(verdict(build()), noMaker)
        XCTAssertEqual(verdict(build { $0.makersCopyInstalled = true }), boxed)
        XCTAssertEqual(verdict(build(nil)), .never(.unreadable))
        XCTAssertEqual(verdict(build([.init(identifier: "com.example.practice.helper", team: stranger)])), .never(.changedCopy))
        XCTAssertEqual(verdict(build([.init(identifier: "org.example.other", team: passwordTeam)])), .never(.changedCopy))
        // Its own helper, by the same certificate; a signature that does not hold has no such say.
        let helper = ProgramFacts.Part(identifier: "com.example.practice.helper", team: "PERSON0001")
        XCTAssertEqual(verdict(build([helper])), noMaker)
        XCTAssertEqual(verdict(build([helper]) { $0.signature = .invalid }), .never(.changedCopy))
        XCTAssertEqual(verdict(build { $0.team = passwordTeam }), .never(.listed(.passwords)))
        XCTAssertEqual(verdict(build { $0.team = ours }), .never(.listed(.prosper)))
    }

    /// #3085: an own build may ship the claude and codex commands.
    func testTheCommandLinePartsOfTheAgentMakersAreAllowed() {
        let openAI = "2DC432GLL2"
        func with(_ identifier: String, _ team: String, id: String = "com.example.practice") -> ProgramVerdict {
            verdict(own { $0.bundleID = id; $0.parts = [.init(identifier: identifier, team: team)] })
        }
        XCTAssertEqual(ProtectedTable.agentCommandParts, ["codex", "codex-code-mode-host", "codex-exec-server", "com.anthropic.claude-code",
                                                          "com.openai.codex.voice-host"])
        XCTAssertEqual(ProtectedTable.agentCommandParts, ProtectedTable.agentCommandParts.sorted())
        for name in ProtectedTable.agentCommandParts {
            for team in [agentTeam, openAI] {
                XCTAssertEqual(with(name, team), noMaker, name)
                XCTAssertEqual(with(name, team, id: name), .never(.changedCopy), "covered by the program's own id: \(name)")
                XCTAssertEqual(with(name + ".helper", team), .never(.changedCopy), "exactly these: \(name)")
            }
            XCTAssertEqual(with(name, passwordTeam), .never(.changedCopy), name)
            XCTAssertEqual(with(name, ours), .never(.changedCopy), name)
        }
        XCTAssertEqual(with("com.anthropic.claudefordesktop.helper", agentTeam), .never(.changedCopy))
        XCTAssertEqual(with("com.openai.codex", openAI), .never(.changedCopy))
        // One allowed part does not excuse the next.
        let both = own { $0.parts = [.init(identifier: "codex", team: openAI), .init(identifier: "com.openai.codex.framework", team: openAI)] }
        XCTAssertEqual(verdict(both), .never(.changedCopy))
    }

    /// #3085: the program's own id, or that id and a dot.
    func testAPartWhoseIdOnlyBeginsLikeTheProgramsIsForeign() {
        func with(_ identifier: String) -> ProgramVerdict {
            verdict(own { $0.bundleID = "com.me.App"; $0.parts = [.init(identifier: identifier, team: self.stranger)] })
        }
        XCTAssertEqual(with("com.me.apple"), noMaker)
        XCTAssertEqual(with("com.me.app.helper"), .never(.changedCopy))
        XCTAssertEqual(with("com.me.app"), .never(.changedCopy))
    }

    /// #3085: a changed copy with a new bundle id that kept its old signed identifier, and the other way round.
    func testPartsUnderEitherNameGiveAChangedCopyAway() {
        for (bundle, signed) in [("com.example.new", "com.example.old"), ("com.example.old", "com.example.new")] {
            func with(_ identifier: String) -> ProgramVerdict {
                verdict(own { $0.bundleID = bundle; $0.identifier = signed; $0.parts = [.init(identifier: identifier, team: self.stranger)] })
            }
            XCTAssertEqual(with("com.example.old.helper"), .never(.changedCopy))
            XCTAssertEqual(with("com.example.new.helper"), .never(.changedCopy))
            XCTAssertEqual(with("com.example.older"), noMaker)
        }
    }

    /// #3085: only the parts were missing. What refuses without them does so with its own reason.
    func testALookThatTookTooLongIsNeverWithItsOwnReason() {
        let slow = own { $0.parts = nil; $0.tookTooLong = true }
        XCTAssertEqual(verdict(slow), .never(.tookTooLong))
        XCTAssertEqual(verdict(slow, [Data([1, 2, 3])]), .never(.changedCopy))
        XCTAssertEqual(verdict(own { $0.parts = nil; $0.tookTooLong = true; $0.bundleID = "com.bitwarden.desktop" }), .never(.listed(.passwords)))
    }

    /// Its own parts carry its team and begin with its id, as in every signed app.
    func testAProgramWithAMakerIsNeverAskedForItsParts() {
        XCTAssertEqual(verdict(signed { $0.parts = nil }), plain)
        XCTAssertEqual(verdict(signed { $0.parts = [.init(identifier: "com.example.practice.helper", team: self.stranger)] }), plain)
        XCTAssertEqual(verdict(signed { $0.parts = [.init(identifier: "claude", team: self.agentTeam)] }), plain)
    }

    func testTheBoxStandsWhereAMakersCopyIsInstalled() {
        XCTAssertEqual(verdict(own { $0.makersCopyInstalled = true }), boxed)
        XCTAssertEqual(verdict(own { $0.makersCopyInstalled = nil }), boxed, "could not be found out")
        XCTAssertEqual(verdict(own { $0.makersCopyInstalled = true; $0.signature = .unsigned }), boxed)
        XCTAssertEqual(verdict(own { $0.makersCopyInstalled = true; $0.signature = .invalid; $0.team = self.stranger }), boxed)
        XCTAssertEqual(verdict(signed { $0.makersCopyInstalled = true }), plain)
        XCTAssertEqual(verdict(own { $0.makersCopyInstalled = true; $0.bundleID = "com.bitwarden.desktop" }), .never(.listed(.passwords)))
    }

    // MARK: ask

    func testAnUnknownProgramIsAskedAndAFamiliarNameDoesNotHelp() {
        XCTAssertEqual(verdict(signed()), plain)
        XCTAssertEqual(verdict(own()), noMaker)
        // A name or a claimed team without a signature that holds is no maker.
        let false1 = own { $0.signature = .invalid; $0.team = self.stranger }
        XCTAssertEqual(verdict(false1), noMaker)
        XCTAssertTrue(false1.maker == nil)
        XCTAssertEqual(signed().maker, stranger)
    }

    func testProgramsThatRunCommandsHaveTheirLine() {
        let line = ProgramVerdict.ask(lines: [.runsCommands], ownBuildBox: false)
        for id in ProtectedTable.commandPrograms {
            XCTAssertEqual(verdict(signed { $0.bundleID = id }), line, id)
            XCTAssertEqual(verdict(own { $0.identifier = id }), .ask(lines: [.noMaker, .runsCommands], ownBuildBox: false), id)
        }
        XCTAssertEqual(verdict(signed { $0.bundleID = "com.jetbrains.datagrip" }), line)
    }

    // MARK: #3152, to use a program's windows

    private func using(_ facts: ProgramFacts) -> ProgramVerdict { .of(facts, for: .using) }

    func testDatabaseClientsAndVPNsHaveTheirOneLine() {
        for (ids, line) in [(ProtectedTable.commandPrograms, ProgramVerdict.Line.runsCommands), (ProtectedTable.productionPrograms, .production),
                            (ProtectedTable.protectionPrograms, .protection)] {
            for id in ids {
                XCTAssertEqual(verdict(signed { $0.bundleID = id }), .ask(lines: [line], ownBuildBox: false), id)
                XCTAssertEqual(using(signed { $0.bundleID = id }), .ask(lines: [line], ownBuildBox: false), id)
            }
        }
    }

    /// All others of the table are never, for this too; a security program is a question with its line.
    func testToUseASecurityProgramIsAQuestionAndTheOthersOfTheTableStayNever() {
        let line = ProgramVerdict.ask(lines: [.protection], ownBuildBox: false)
        for entry in ProtectedTable.entries {
            let facts = signed { facts in
                if let id = entry.id { facts.bundleID = id }
                if case .team(let team) = entry.maker { facts.team = team }
            }
            XCTAssertEqual(using(facts), entry.group == .security ? line : .never(.listed(entry.group)), "\(entry)")
        }
        XCTAssertEqual(using(signed { $0.entitlements = [.endpointSecurity] }), line)
        XCTAssertEqual(using(signed { $0.team = self.ours; $0.bundleID = "eu.illegible.prosper" }), .never(.listed(.prosper)))
        XCTAssertEqual(using(signed { $0.team = self.ours }), plain, "another program of the same maker")
        // One name of a security program does not hide the other.
        XCTAssertEqual(using(signed { $0.bundleID = "com.microsoft.wdav"; $0.identifier = "com.bitwarden.desktop" }), .never(.listed(.passwords)))
        for session in [ProgramFacts.Session.agent, .master, .unknown] { XCTAssertNotEqual(using(signed { $0.session = session }), plain) }
    }

    /// Apple's own apps are asked for by their place on the system volume; the rest of macOS is never.
    func testToUseAnAppOfApplesIsAQuestionByItsPlace() {
        func apple(_ id: String, _ path: String, _ signature: ProgramFacts.Signature = .valid) -> ProgramFacts {
            signed { ($0.team, $0.isPlatform, $0.bundleID, $0.identifier, $0.path, $0.signature) = (nil, true, id, id, path, signature) }
        }
        let notes = apple("com.apple.Notes", "/System/Applications/Notes.app")
        XCTAssertEqual(using(notes), plain)
        XCTAssertEqual(verdict(notes), .never(.listed(.system)), "its memory never")
        XCTAssertEqual(using(apple("com.apple.ActivityMonitor", "/System/Applications/Utilities/Activity Monitor.app")), .ask(lines: [.protection], ownBuildBox: false))
        XCTAssertEqual(using(apple("com.apple.Terminal", "/System/Applications/Utilities/Terminal.app")), .ask(lines: [.runsCommands], ownBuildBox: false))
        for (id, path) in [("com.apple.finder", "/System/Library/CoreServices/Finder.app"), ("com.apple.Notes", "/Applications/Notes.app"),
                           ("com.apple.Notes", "/Users/example/System/Applications/Notes.app"),
                           ("com.apple.systempreferences", "/System/Applications/System Settings.app"),
                           ("com.apple.LocalAuthentication.UIAgent", "/System/Library/Frameworks/LocalAuthentication.framework/Support/coreautha.bundle")] {
            XCTAssertEqual(using(apple(id, path)), .never(.listed(.system)), path)
        }
        XCTAssertEqual(using(apple("com.apple.Passwords", "/System/Applications/Passwords.app")), .never(.listed(.passwords)))
        XCTAssertEqual(using(apple("com.apple.Notes", "/System/Applications/Notes.app", .invalid)), .never(.listed(.system)))
        // Shortcuts has a content filter from Apple; that switches nothing off. Activity Monitor is in the list.
        var shortcuts = apple("com.apple.shortcuts", "/System/Applications/Shortcuts.app")
        shortcuts.entitlements = [.networkFilter]
        XCTAssertEqual(using(shortcuts), .ask(lines: [.runsCommands], ownBuildBox: false))
        XCTAssertEqual(using(signed { $0.path = "/System/Applications/Practice.app"; $0.entitlements = [.networkFilter] }),
                       .ask(lines: [.protection], ownBuildBox: false), "not Apple's")
    }

    /// What `.changing` answers for every entry of every table, beside what `.using` does: the new ones are `.using`'s only.
    func testBothPurposesForEveryEntryOfTheTables() {
        for entry in ProtectedTable.entries {
            let facts = signed { facts in
                if let id = entry.id { facts.bundleID = id }
                if case .team(let team) = entry.maker { facts.team = team }
            }
            XCTAssertEqual(verdict(facts), .never(.listed(entry.group)), "\(entry)")
            XCTAssertEqual(using(facts), entry.group == .security ? .ask(lines: [.protection], ownBuildBox: false) : .never(.listed(entry.group)), "\(entry)")
        }
        for entry in ProtectedTable.usingEntries {
            let id = entry.id ?? ""
            for name in [id, id.uppercased(), id + ".helper"] {
                for facts in [signed { $0.bundleID = name }, signed { $0.identifier = name }] {
                    XCTAssertEqual(verdict(facts), plain, name)
                    XCTAssertEqual(using(facts), .never(.listed(entry.group)), name)
                }
            }
        }
        for (ids, line) in lists {
            for id in ids {
                XCTAssertEqual(verdict(signed { $0.bundleID = id }), .ask(lines: [line], ownBuildBox: false), id)
                XCTAssertEqual(using(signed { $0.bundleID = id }), .ask(lines: [line], ownBuildBox: false), id)
            }
        }
        for (ids, line) in usingLists {
            for id in ids {
                XCTAssertEqual(verdict(signed { $0.bundleID = id }), plain, id)
                XCTAssertEqual(using(signed { $0.bundleID = id }), .ask(lines: [line], ownBuildBox: false), id)
                XCTAssertEqual(using(own { $0.identifier = id }), .ask(lines: [.noMaker, line], ownBuildBox: false), id)
            }
        }
        XCTAssertEqual(verdict(signed { $0.links = [.web, .mail] }), plain)
    }

    func testIPhoneMirroringIsNeverInAGroupOfItsOwn() {
        let mirroring = signed {
            ($0.team, $0.isPlatform, $0.path) = (nil, true, "/System/Applications/iPhone Mirroring.app")
            ($0.bundleID, $0.identifier) = ("com.apple.ScreenContinuity", "com.apple.ScreenContinuity")
        }
        XCTAssertEqual(using(mirroring), .never(.listed(.phone)))
        XCTAssertEqual(verdict(mirroring), .never(.listed(.system)))
    }

    /// By their links, whoever made them; and all lines in one order, whichever name or link gave them.
    func testBrowsersAndMailProgramsAreKnownByTheirLinks() {
        XCTAssertEqual(using(signed { $0.links = [.web] }), .ask(lines: [.accounts], ownBuildBox: false))
        XCTAssertEqual(using(signed { $0.links = [.mail] }), .ask(lines: [.sends], ownBuildBox: false))
        XCTAssertEqual(using(own { $0.links = [.web] }), .ask(lines: [.noMaker, .accounts], ownBuildBox: false))
        XCTAssertEqual(using(signed { $0.links = [.mail]; $0.bundleID = "com.microsoft.Outlook" }), .ask(lines: [.sends], ownBuildBox: false), "once")
        for (one, two) in [("com.carriez.rustdesk", "com.googlecode.iterm2"), ("com.googlecode.iterm2", "com.carriez.rustdesk")] {
            let many = signed { ($0.bundleID, $0.identifier, $0.links, $0.entitlements) = (one, two, [.mail, .web], [.networkFilter]) }
            XCTAssertEqual(using(many), .ask(lines: [.protection, .runsCommands, .accounts, .sends, .otherComputer], ownBuildBox: false))
        }
    }

    func testSafariIsABrowserAtItsOnePlace() {
        let place = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/"
        func safari(_ path: String, _ change: (inout ProgramFacts) -> Void = { _ in }) -> ProgramFacts {
            signed {
                ($0.team, $0.isPlatform, $0.path, $0.links) = (nil, true, path, [.web])
                ($0.bundleID, $0.identifier) = ("com.apple.Safari", "com.apple.Safari")
                change(&$0)
            }
        }
        let real = safari(place + "Safari.app")
        XCTAssertEqual(using(real), .ask(lines: [.accounts], ownBuildBox: false))
        XCTAssertTrue(real.isAppleApp)
        XCTAssertEqual(verdict(real), .never(.listed(.system)))
        for path in [place + "Other.app", place + "Safari.app/Contents/Other.app", place + "Safari.app.other", place + "safari.app", place,
                     "/Applications/Safari.app", "/Users/example" + place + "Safari.app"] {
            XCTAssertEqual(using(safari(path)), .never(.listed(.system)), path)
        }
        XCTAssertEqual(using(safari(place + "Safari.app") { $0.signature = .invalid }), .never(.listed(.system)))
        let claims = safari(place + "Safari.app") { ($0.isPlatform, $0.parts, $0.makersCopyInstalled) = (false, [], true) }
        XCTAssertFalse(claims.isVouchedFor)
        XCTAssertEqual(using(claims), .ask(lines: [.noMaker, .accounts], ownBuildBox: true))
    }

    /// Of Prosper's team only what is Prosper is never to be used; to be changed, all of it.
    func testAnotherProgramOfOurTeamIsAQuestionAndProsperIsNever() {
        func program(_ bundleID: String?, _ identifier: String?, _ change: (inout ProgramFacts) -> Void = { _ in }) -> ProgramFacts {
            signed { ($0.team, $0.bundleID, $0.identifier) = (ours, bundleID, identifier); change(&$0) }
        }
        for id in ["eu.illegible.dobbyios", "eu.illegible.prosperous"] {
            XCTAssertEqual(using(program(id, id)), plain, id)
            XCTAssertEqual(verdict(program(id, id)), .never(.listed(.prosper)), id)
        }
        let never: [(String?, String?)] = [
            ("eu.illegible.prosper", "eu.illegible.prosper"), ("eu.illegible.prosper.dev", nil), ("eu.illegible.prosperios", nil),
            ("eu.illegible.prosperios.widget", nil), ("com.example.new", "eu.illegible.prosper"), ("eu.illegible.Prosper", "com.example.old"),
            (nil, "eu.illegible.prosper.extensions"), (nil, "ProsperHelper"), (nil, "dch"), ("org.sparkle-project.Sparkle.Updater", nil),
            (nil, nil), ("", ""),
        ]
        for (bundle, identifier) in never {
            XCTAssertEqual(using(program(bundle, identifier)), .never(.listed(.prosper)), "\(bundle ?? "-") \(identifier ?? "-")")
        }
        // The same when the asking Prosper is a build without that team.
        XCTAssertEqual(using(program("eu.illegible.dobbyios", nil) { ($0.ourTeam, $0.team) = (nil, "V5XV3994L8") }), plain)
        XCTAssertEqual(using(program(nil, "dch") { ($0.ourTeam, $0.team) = (nil, "V5XV3994L8") }), .never(.listed(.prosper)))

        func copy(_ part: String) -> ProgramFacts { own { $0.parts = [.init(identifier: part, team: ours)] } }
        for part in ["eu.illegible.prosper", "eu.illegible.prosper.extensions", "eu.illegible.prosperios", "ProsperHelper", ""] {
            XCTAssertEqual(using(copy(part)), .never(.changedCopy), part)
        }
        XCTAssertEqual(using(copy("eu.illegible.dobbyios.engine")), noMaker)
        XCTAssertEqual(verdict(copy("eu.illegible.dobbyios.engine")), .never(.changedCopy))
        let changed = own { ($0.bundleID, $0.parts) = ("eu.illegible.dobbyios", [.init(identifier: "eu.illegible.dobbyios.engine", team: ours)]) }
        XCTAssertEqual(using(changed), .never(.changedCopy), "as a changed copy of any maker's")
    }
}

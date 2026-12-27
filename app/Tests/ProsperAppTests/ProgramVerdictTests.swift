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

    // MARK: the table

    func testTheTableIsSortedAndNoIdStandsTwice() {
        let keys = ProtectedTable.entries.map { entry -> String in
            if let id = entry.id { return "1 " + id }
            guard case .team(let team) = entry.maker else { XCTFail("neither id nor team"); return "" }
            return "0 " + team
        }
        XCTAssertEqual(keys, keys.sorted())
        XCTAssertEqual(ProtectedTable.commandPrograms, ProtectedTable.commandPrograms.sorted())
        let ids = ProtectedTable.entries.compactMap(\.id) + ProtectedTable.commandPrograms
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
        XCTAssertEqual(Set(ProtectedTable.entries.map(\.group)), Set(ProtectedTable.Group.allCases))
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
}

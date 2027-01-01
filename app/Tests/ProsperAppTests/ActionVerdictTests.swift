@testable import ProtectedPrograms
import XCTest

/// #3638: what the root helper may never act on, by made-up facts only.
final class ActionVerdictTests: XCTestCase {
    private typealias Action = ActionVerdict.Action
    private typealias Reason = ActionVerdict.Reason
    private let ours = "OURTEAM001", stranger = "STRANGER01"
    private let listed = "/usr/sbin/coreaudiod"

    /// Another user's program by a maker nobody listed.
    private func program(_ change: (inout ProgramFacts) -> Void = { _ in }) -> ProgramFacts {
        var facts = ProgramFacts(ourTeam: ours, person: 501, session: .none)
        facts.signature = .valid
        facts.team = stranger
        facts.identifier = "com.example.practice"
        facts.user = 502
        facts.path = "/Applications/Practice.app"
        change(&facts)
        return facts
    }

    /// A program of macOS: no team, the platform flag.
    private func apple(_ path: String?, _ change: (inout ProgramFacts) -> Void = { _ in }) -> ProgramFacts {
        program {
            ($0.team, $0.isPlatform, $0.user, $0.path) = (nil, true, 0, path)
            $0.identifier = "com.apple.example"
            change(&$0)
        }
    }

    private func verdict(_ facts: ProgramFacts, _ action: Action = .end, pid: Int32 = 400, teams: Set<String>? = []) -> ActionVerdict {
        .of(facts, pid: pid, ours: 300, action: action, extensionTeams: teams)
    }

    private func each(_ facts: ProgramFacts, pid: Int32 = 400, teams: Set<String>? = [], _ expected: (Action) -> ActionVerdict,
                      _ note: String = "", line: UInt = #line) {
        for action in Action.allCases {
            XCTAssertEqual(verdict(facts, action, pid: pid, teams: teams), expected(action), "\(action) \(note)", line: line)
        }
    }

    // MARK: every refusal, every yes

    /// A new reason does not compile here until it has its program.
    func testEveryReasonIsReachedAndHasItsOwnShortSentence() {
        func example(_ reason: Reason) -> ActionVerdict {
            switch reason {
            case .core: verdict(program(), pid: 1)
            case .prosper: verdict(program { $0.team = ours })
            case .unreadable: verdict(program { $0.signature = .unreadable })
            case .replaced: verdict(program { ($0.signature, $0.isReplaced) = (.unreadable, true) })
            case .changed: verdict(program { $0.signature = .invalid })
            case .liveSession: verdict(program { $0.session = .agent })
            case .security: verdict(program { $0.entitlements = [.endpointSecurity] })
            case .protectorsUnknown: verdict(program(), teams: nil)
            case .keys: verdict(program { $0.bundleID = "com.bitwarden.desktop" }, .forceEnd)
            case .system: verdict(apple("/usr/libexec/opendirectoryd"))
            case .systemEndOnly: verdict(apple(listed), .priority)
            }
        }
        for reason in Reason.allCases {
            XCTAssertEqual(example(reason), .never(reason))
            XCTAssertTrue(reason.sentence.hasSuffix("."), reason.sentence)
            XCTAssertEqual(reason.sentence.filter { $0 == "." }.count, 1, reason.sentence)
            XCTAssertLessThan(reason.sentence.count, 110, reason.sentence)
            for word in ["signature", "team", "root", "helper", "platform", "extension"] {
                XCTAssertFalse(reason.sentence.lowercased().contains(word), reason.sentence)
            }
        }
        XCTAssertEqual(Set(Reason.allCases.map(\.sentence)).count, Reason.allCases.count)
    }

    func testAnyUsersOrdinaryProgramMay() {
        for user in [501, 502, 0, nil] as [uid_t?] {
            each(program { $0.user = user }, { _ in .may }, "a maker's")
            each(program { ($0.user, $0.team) = (user, nil) }, { _ in .may }, "signed by nobody known")
            each(program { ($0.user, $0.team, $0.signature) = (user, nil, .unsigned) }, { _ in .may }, "unsigned")
            each(program { ($0.user, $0.signature) = (user, .development) }, { _ in .may }, "an own build")
        }
    }

    func testTheFirstProcessesAndTheHelperItself() {
        for pid in [Int32.min, -1, 0, 1] { each(program(), pid: pid, { _ in .never(.core) }, "\(pid)") }
        each(program(), pid: 300, { _ in .never(.prosper) })
        each(program(), pid: 2, { _ in .may })
    }

    // MARK: the signature

    /// The signature comes first: no user, place, claim or list makes an unreadable or changed program a yes, and its claims
    /// are not even the reason.
    func testWithoutASignatureThatHoldsNothingIsDone() {
        for (signature, reason) in [(.unreadable, .unreadable), (.invalid, .changed)] as [(ProgramFacts.Signature, Reason)] {
            for user in [501, 502, 0, nil] as [uid_t?] {
                each(program { ($0.signature, $0.user) = (signature, user) }, { _ in .never(reason) }, "\(signature)")
            }
            each(apple(listed) { $0.signature = signature }, { _ in .never(reason) })
            each(program { ($0.signature, $0.team) = (signature, "2BUA8C4S2C") }, { _ in .never(reason) }, "a claimed team")
            each(program { ($0.signature, $0.bundleID) = (signature, "com.bitwarden.desktop") }, { _ in .never(reason) }, "a claimed name")
            each(program { ($0.signature, $0.team) = (signature, ours) }, { _ in .never(reason) }, "our team, claimed")
        }
        each(program { ($0.signature, $0.isReplaced) = (.unreadable, true) }, { _ in .never(.replaced) })
    }

    // MARK: who is left alone

    func testALiveSessionAndOneThatCouldNotBeLookedUp() {
        each(program { $0.session = .agent }, { _ in .never(.liveSession) })
        each(program { $0.session = .master }, { _ in .never(.liveSession) })
        each(program { $0.session = .unknown }, { _ in .never(.unreadable) })
    }

    func testProspersOwnTeamAndNoTeamIsNotOurs() {
        each(program { $0.team = ours }, { _ in .never(.prosper) })
        each(program { ($0.team, $0.ourTeam) = (nil, nil) }, { _ in .may })
        each(program { ($0.team, $0.ourTeam) = ("", "") }, { _ in .may })
    }

    /// Every team and every id of the table, those of `.using` too, by the group each has.
    func testEveryEntryOfTheTable() {
        func expected(_ group: ProtectedTable.Group, _ action: Action) -> ActionVerdict {
            switch group {
            case .prosper: .never(.prosper)
            case .security: .never(.security)
            case .system, .phone: .never(.system)
            case .passwords, .authenticator, .wallet: action == .end ? .may : .never(.keys)
            case .agentMaker: .may
            }
        }
        for entry in ProtectedTable.entries + ProtectedTable.usingEntries {
            if let id = entry.id {
                each(program { $0.bundleID = id.uppercased() }, { expected(entry.group, $0) }, id)
                each(program { ($0.team, $0.signature, $0.identifier) = (nil, .unsigned, id + ".helper") }, { expected(entry.group, $0) }, id)
            }
            if case .team(let team) = entry.maker {
                each(program { $0.team = team }, { expected(entry.group, $0) }, team)
            }
        }
    }

    /// #3638: a maker that falls out of the table is missed by no other row.
    func testTheMakersOfSecurityAndManagementPrograms() {
        for team in ["24W52P9M7W", "2H5GFH3774", "7AGZNQ2S2T", "8VBZ3948LU", "E8P47U2H32", "GUNFMW623Y", "P8DQRXPVLP", "PCBCQZJ7S7",
                     "S2ZMFGQM93", "TZTPM3VTUU"] {
            each(program { $0.team = team }, { _ in .never(.security) }, team)
        }
        for id in ["com.cisco.anyconnect.gui", "com.cisco.secureclient.vpn", "com.cisco.endpoint.svc", "com.mosyle.agent", "com.hexnode.agent",
                   "com.googlecode.munki.managedsoftwarecenter"] {
            each(program { $0.bundleID = id }, { _ in .never(.security) }, id)
        }
    }

    /// The same team makes both, so only the id tells them apart.
    func testTheMeetingsProgramOfASecurityMakerStaysUsable() {
        let meetings = program { ($0.bundleID, $0.identifier, $0.user) = ("com.cisco.webexmeetingsapp", "com.cisco.webexmeetingsapp", 501) }
        let tunnel = program { ($0.bundleID, $0.identifier, $0.user) = ("com.cisco.secureclient.gui", "com.cisco.secureclient.gui", 501) }
        XCTAssertEqual(ProgramVerdict.of(meetings, for: .using), .ask(lines: [], ownBuildBox: false))
        XCTAssertEqual(ProgramVerdict.of(tunnel, for: .using), .ask(lines: [.protection], ownBuildBox: false))
        each(meetings, { _ in .may })
        each(tunnel, { _ in .never(.security) })
    }

    func testProgramsThatWatchOrFilterAndTheTeamsOfExtensions() {
        each(program { $0.entitlements = [.endpointSecurity] }, { _ in .never(.security) })
        each(program { $0.entitlements = [.networkFilter] }, { _ in .never(.security) })
        each(program(), teams: [stranger], { _ in .never(.security) })
        each(program { $0.signature = .development }, teams: [stranger], { _ in .never(.security) })
        each(program(), teams: ["ANOTHER001"], { _ in .may })
        each(program { $0.team = nil }, teams: ["ANOTHER001"], { _ in .may })
        // Not known which: nothing at all, macOS' own short list too.
        each(program(), teams: nil, { _ in .never(.protectorsUnknown) })
        each(apple(listed), teams: nil, { _ in .never(.protectorsUnknown) })
    }

    // MARK: macOS' own

    func testTheShortListOfMacOS() {
        XCTAssertEqual(ActionVerdict.endable.count, 5)
        for path in ActionVerdict.endable {
            each(apple(path), { $0 == .end || $0 == .forceEnd ? .may : .never(.systemEndOnly) }, path)
            each(apple(path) { $0.isPlatform = false }, { _ in .never(.system) }, "without the flag")
            each(apple(path) { $0.signature = .unsigned }, { _ in .never(.system) }, "the flag alone")
            each(apple(path + "x"), { _ in .never(.system) }, "a longer path")
            each(apple("/Users/example" + path), { _ in .never(.system) }, "the right name elsewhere")
        }
    }

    func testAllOtherProgramsOfMacOSAreLeftAlone() {
        for path in ["/usr/libexec/configd", "/System/Library/CoreServices/loginwindow.app", "/System/Applications/Notes.app", nil] as [String?] {
            each(apple(path), { _ in .never(.system) }, path ?? "no path")
            each(apple(path) { $0.identifier = "com.apple.audio.coreaudiod" }, { _ in .never(.system) }, "the right name")
        }
        // In a place only macOS has, without its flag.
        for place in ActionVerdict.systemPlaces { each(program { $0.path = place + "practice" }, { _ in .never(.system) }, place) }
        for path in ["/usr/local/bin/practice", "/Users/example/bin/practice", "/Library/Practice"] { each(program { $0.path = path }, { _ in .may }, path) }
    }
}

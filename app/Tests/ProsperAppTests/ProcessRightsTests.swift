import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

final class ProcessRightsReadingTests: XCTestCase {
    private static let top = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\">"
    private func big(_ number: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: number >> (24 - 8 * $0)) } }
    private func blob(_ text: String, mark: Int = 0xFADE_7171, length: Int? = nil) -> [UInt8] {
        let body = Array(text.utf8)
        return big(mark) + big(length ?? body.count + 8) + body
    }
    /// As the kernel answers: too little room is ERANGE and the length; none is 0 and zeros. `told`: another length at first.
    private func read(_ blob: [UInt8], packed: [UInt8] = [], told: Int? = nil) -> ProcessEntitlements {
        ProcessEntitlements.read { question, room in
            let all = question == 7 ? blob : packed
            room.initializeMemory(as: UInt8.self, repeating: 0)
            guard !all.isEmpty else { return 0 }
            guard room.count >= all.count, told == nil || room.count > 8 else {
                room.baseAddress.map { ($0 + 4).copyMemory(from: big(question == 7 ? told ?? all.count : all.count), byteCount: 4) }
                return ERANGE
            }
            room.copyBytes(from: all)
            return 0
        }
    }
    private func plist(_ inside: String) -> String { Self.top + inside + "</plist>\n\0" }

    func testEntitlementsFromABlob() {
        let usual = plist("<dict><key>com.example.b</key><true/><key>com.example.a</key><false/><key>names</key><array><string>one</string><string>two</string></array><key>text</key><string>x</string><key>number</key><integer>5</integer></dict>")
        XCTAssertEqual(read(blob(usual)), .given([.init("com.example.a", .flag(false)), .init("com.example.b", .flag(true)), .init("names", .list(["one", "two"])), .init("number", .text("5")), .init("text", .text("x"))]))
        let nested = plist("<dict><key>a</key><dict><key>z</key><array><true/><integer>1</integer></array><key>b</key><string>c</string></dict><key>d</key><array><dict><key>k</key><false/></dict><data>AAEC</data></array><key>e</key><array/></dict>")
        XCTAssertEqual(read(blob(nested)), .given([.init("a", .text("{b: c, z: [On, 1]}")), .init("d", .list(["{k: Off}", "3 bytes"])), .init("e", .list([]))]))
        XCTAssertEqual(read([]), .given([]), "it has none")
        XCTAssertEqual(read(blob("")), .given([]), "an empty blob")
        XCTAssertEqual(read(blob("\0")), .given([]))
        XCTAssertEqual(read(blob(plist("<dict/>"))), .given([]), "an empty list")
        XCTAssertEqual(read([], packed: blob("0123456789")), .not(.packed), "only in the newer form: not the same as none")
    }

    func testADamagedBlobIsNotTold() {
        let good = plist("<dict><key>a</key><true/></dict>")
        for (what, found) in [("half a list", read(blob(String(good.prefix(good.count / 2))))), ("no dictionary", read(blob(plist("<array><string>a</string></array>")))), ("a text", read(blob("{ a = b; }"))),
                              ("no list at all", read(blob("<<<<>>>"))), ("another mark", read(blob(good, mark: 0xFADE_7172))), ("a length inside that differs", read(blob(good, length: 20))),
                              ("longer than it is", read(blob(good), told: good.utf8.count + 90)), ("4 bytes long", read(blob(good), told: 4)), ("the greatest length", read(blob(good), told: 0xFFFF_FFFF)),
                              ("2 MB", read(blob(plist("<dict><key>a</key><string>" + String(repeating: "x", count: 2 << 20) + "</string></dict>"))))] {
            XCTAssertEqual(found, .not(.unreadable), what)
        }
        XCTAssertEqual(read(blob(good), told: 20), .not(.refused), "it grew between the two questions")
        XCTAssertEqual(ProcessEntitlements.read { _, _ in EPERM }, .not(.refused))
        // Such a text takes the reader of property lists as deep as it goes itself.
        func deep(_ count: Int) -> String { plist("<dict><key>a</key>" + String(repeating: "<array>", count: count) + String(repeating: "</array>", count: count) + "</dict>") }
        XCTAssertTrue(read(blob(deep(60))).list?.count == 1)
        XCTAssertEqual(read(blob(deep(50_000))), .not(.unreadable))
        XCTAssertEqual(read(blob(deep(20_000).replacingOccurrences(of: "<array>", with: "<array><!--</array>-->"))), .not(.unreadable), "a comment closes nothing")
        XCTAssertTrue(read(blob(plist("<dict>" + (0..<200).map { "<key>\($0)</key><array/>" }.joined() + "</dict>"))).list?.count == 200, "beside each other they are not deep")
    }

    func testMissingCallAndUnsigned() {
        XCTAssertEqual(ProcessRightsReading.entitlements(1, nil, .refused), .not(.missing))
        XCTAssertEqual(ProcessRightsReading.entitlements(1, { _, _, _, _ in errno = EINVAL; return -1 }, .given(ProcessSigning(flags: 0, team: nil))), .given([]), "no signature, no entitlements")
        XCTAssertEqual(ProcessRightsReading.entitlements(1, { _, _, _, _ in errno = EINVAL; return -1 }, .given(ProcessSigning(flags: 0x2000_0000, team: nil))), .not(.refused))
        XCTAssertEqual(ProcessRightsReading.entitlements(1, { _, _, _, _ in errno = EINVAL; return -1 }, .refused), .not(.refused), "nothing is known of its signature")
    }

    private func info(real: (UInt32, UInt32), user: UInt32, _ groups: [UInt32], count: Int16? = nil) -> kinfo_proc {
        var info = kinfo_proc()
        (info.kp_eproc.e_pcred.p_ruid, info.kp_eproc.e_pcred.p_rgid, info.kp_eproc.e_ucred.cr_uid) = (real.0, real.1, user)
        info.kp_eproc.e_ucred.cr_ngroups = count ?? Int16(groups.count)
        withUnsafeMutableBytes(of: &info.kp_eproc.e_ucred.cr_groups) { $0.copyBytes(from: groups.withUnsafeBytes { Array($0) }) }
        return info
    }
    private func who(_ info: kinfo_proc) -> ProcessWho { ProcessWho(info, userName: { $0 == 0 ? "root" : $0 == 501 ? "example" : nil }, groupName: { $0 == 20 ? "staff" : $0 == 0 ? "wheel" : nil }) }

    func testUserAndGroupsFromTheKernelsRecord() {
        let usual = who(info(real: (501, 20), user: 501, [20, 9_001, 20]))
        XCTAssertEqual(usual, ProcessWho(realUser: .init(501, "example"), user: .init(501, "example"), realGroup: .init(20, "staff"), groups: [.init(20, "staff"), .init(9_001, nil)]), "each group once")
        let raised = who(info(real: (501, 20), user: 0, [0]))
        XCTAssertEqual([raised.realUser.name, raised.user.name, raised.realGroup.name, raised.groups.first?.name], ["example", "root", "staff", "wheel"])
        let full = who(info(real: (501, 20), user: 501, (0..<16).map { $0 + 100 }))
        XCTAssertEqual(full.groups.count, 16)
        XCTAssertTrue(full.mayHaveMore && !usual.mayHaveMore)
        XCTAssertEqual(who(info(real: (501, 20), user: 501, (0..<16).map { $0 + 100 }, count: 900)).groups.count, 16, "never past the sixteen places")
        XCTAssertEqual([who(info(real: (501, 20), user: 501, [20], count: -3)).groups.count, who(info(real: (501, 20), user: 501, [], count: 0)).groups.count], [0, 0])
    }

    func testTheFlagsOfTheSigning() {
        func signing(_ flags: UInt32) -> ProcessSigning { ProcessSigning(flags: flags, team: nil) }
        XCTAssertEqual([0x10, 0x2000, 0x2010, 0x800, 0].map { signing($0).checksLibraries }, [true, true, true, false, false])
        XCTAssertEqual([0x800, 0x10].map { signing($0).isRestricted }, [true, false])
    }

    /// Only counts and states are looked at, never a key.
    func testThisProcessAChildAndNoProcess() throws {
        let source = ProcessDetailSource.live { _, _ in nil }
        func check(_ pid: Int32, _ what: String) throws {
            let id = try ProcessDetailSource.record(pid).get().id, found = try XCTUnwrap(source.rights(id).value, what)
            let who = try XCTUnwrap(found.who, what)
            XCTAssertEqual([who.realUser.id, who.user.id, who.realGroup.id], [getuid(), geteuid(), getgid()], what)
            XCTAssertTrue(who.groups.first?.id == getegid() && who.groups.count <= 16, what)
            XCTAssertTrue(who.user.name?.isEmpty != true && who.groups.allSatisfy { $0.name?.isEmpty != true }, what)
            // Told or not, but never damaged: that would be a wrong reading here.
            XCTAssertTrue(found.entitlements != .not(.unreadable) && found.entitlements != .not(.missing), what)
            XCTAssertTrue(found.entitlements.list?.allSatisfy { !$0.key.isEmpty } ?? true, what)
            XCTAssertTrue(found.signing != .missing && found.isSandboxed != .missing, what)
            XCTAssertTrue(source.rights(ProcessIdentity(pid: pid, startSeconds: id.startSeconds - 1, startMicroseconds: 0)) == .not(.ended), "\(what): the pid is another program's by now")
        }
        try check(getpid(), "this process")
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED))
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("60"), nil], variables: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { for text in arguments { free(text) } }
        var pid: pid_t = 0
        XCTAssertEqual(posix_spawn(&pid, "/bin/sleep", nil, &attributes, &arguments, &variables), 0)
        guard pid > 0 else { return }
        let id = try? ProcessDetailSource.record(pid).get().id
        do {
            defer { kill(pid, SIGKILL); waitpid(pid, nil, 0) }
            try check(pid, "a child")
        }
        XCTAssertTrue(try source.rights(XCTUnwrap(id)) == .not(.ended), "gone")
    }
}

final class ProcessRightsLineTests: XCTestCase {
    static let who = ProcessWho(realUser: .init(501, "example"), user: .init(501, "example"), realGroup: .init(20, "staff"), groups: [.init(20, "staff"), .init(9_001, nil)])
    static let hardened = ProcessSigning(flags: 0x2001_2001, team: "EXAMPLE123")
    private func texts(_ rows: ProcessRightsRows, _ prefix: String) -> [[String]] { rows.rows.filter { $0.id.hasPrefix(prefix) }.map { $0.cells.map(\.text) } }

    func testTheTableOfWords() {
        let table = ProcessRightsWords.table
        XCTAssertEqual(Set(table.map(\.key)).count, table.count, "no key twice")
        XCTAssertGreaterThanOrEqual(table.count, 40)
        for (key, meaning) in table {
            let line = ProcessRightsLine(ProcessEntitlement(key, .flag(true)))
            XCTAssertEqual(line.meaning, meaning, key)
            XCTAssertTrue(!meaning.isEmpty && meaning.count <= 80 && !meaning.hasSuffix(".") && meaning.first?.isUppercase == true, key)
            XCTAssertFalse(ProcessRightsWords.isOnlyForMacOS(key), key)
        }
        XCTAssertEqual(ProcessRightsLine(ProcessEntitlement("com.apple.security.network.client", .flag(true))).meaning, "Makes connections to the network")
    }

    func testAnUnknownEntitlementIsShownAsItIs() throws {
        let rows = ProcessRightsRows(ProcessRightsReading(entitlements: .given([.init("com.apple.private.example", .flag(true)), .init("com.apple.privateer", .flag(false)), .init("com.example.some", .list(["a", "b"]))])), [])
        XCTAssertEqual(texts(rows, "e "), [["com.apple.private.example", "", "On", "Entitlement"], ["com.apple.privateer", "", "Off", "Entitlement"], ["com.example.some", "", "a, b", "Entitlement"]])
        let own = rows.rows.filter { $0.id.hasPrefix("e ") }
        XCTAssertEqual(own.map { $0.cells[1].hint }, ["Apple does not describe it", "Not known to Prosper", "Not known to Prosper"])
        XCTAssertEqual(own.map(\.spoken), ["com.apple.private.example, meaning not known, On", "com.apple.privateer, meaning not known, Off", "com.example.some, meaning not known, a, b"])
        XCTAssertEqual(own.map(\.option), ["hideSystem", nil, nil])
        XCTAssertEqual(rows.state.status, "3 entitlements, 1 of them only for macOS; groups not told")
    }

    func testValuesLongEmptyAndOfOddSigns() throws {
        let many = (0..<900).map { "group.example.\($0)" }, whole = many.joined(separator: ", ")
        let rows = ProcessRightsRows(ProcessRightsReading(entitlements: .given([.init("a", .list(many)), .init("b", .list([])), .init("c", .text("")), .init("d", .text("x\ny\u{202E}"))])), []).rows.filter { $0.id.hasPrefix("e ") }
        let long = try XCTUnwrap(rows.first?.cells.dropFirst(2).first)
        XCTAssertEqual([long.text.count, long.hint?.count], [1_001, 10_001])
        XCTAssertEqual(long.whole, whole, "for Copy and the filter")
        XCTAssertLessThan(rows.first?.spoken.count ?? .max, 300)
        XCTAssertEqual(rows.dropFirst().map { $0.cells[2].text }, ["", "", "x y"])
        XCTAssertEqual(rows.dropFirst().map { $0.cells[2].hint }, ["The list is empty.", "The value is empty.", "x y"])
        XCTAssertEqual(rows.dropFirst().first?.spoken, "b, meaning not known, empty")
        let short = ProcessRightsLine(ProcessEntitlement("a", .list(Array(many.prefix(100))))).row([]).cells[2]
        XCTAssertEqual(short.hint, many.prefix(100).joined(separator: ", "), "the tooltip has the whole")
    }

    func testProtectionGroupsColoursAndHead() {
        let reading = ProcessRightsReading(who: Self.who, signing: .given(Self.hardened), isSandboxed: .given(true),
                                           entitlements: .given([.init("com.apple.security.app-sandbox", .flag(true)), .init("com.apple.security.cs.disable-library-validation", .flag(true)), .init("com.apple.security.cs.allow-unsigned-executable-memory", .flag(false)),
                                                                 .init("com.apple.private.example", .list(["x"]))]))
        let rows = ProcessRightsRows(reading, [.highlightReach, .highlightGuards])
        XCTAssertEqual(texts(rows, "p ").map { [$0[0], $0[2]] }, [["Sandbox", "On"], ["Hardened runtime", "On"], ["Library validation", "On"], ["Debugging allowed", "Off"], ["Restricted by the system", "Off"], ["Part of macOS", "Off"]])
        XCTAssertEqual(texts(rows, "g "), [["staff", "It runs with this group's rights", "20", "Group"], ["Group 9001", "It may use what this group may", "9001", "Group"]])
        XCTAssertEqual(rows.rows.map(\.kind), [.job, .job, .job, nil, nil, nil, nil, .unsigned, nil, .unsigned, nil, nil], "one that is Off widens nothing")
        XCTAssertTrue(rows.rows.filter { $0.kind == .unsigned }.allSatisfy { $0.spoken.hasSuffix(", widens its reach") } && rows.rows[0].spoken == "Sandbox, Keeps it to what its entitlements allow, On, protects it")
        XCTAssertTrue(ProcessRightsRows(reading, []).rows.allSatisfy { $0.kind == nil })
        XCTAssertEqual(["get-task-allow", "cs.debugger", "cs.allow-dyld-environment-variables", "cs.disable-executable-page-protection", "cs.allow-jit", "network.client"].map { ProcessRightsWords.widens("com.apple.security.\($0)") },
                       [true, true, true, true, false, false])
        XCTAssertEqual(ProcessRightsRows(reading, [.highlightReach]).rows.filter { $0.kind != nil }.count, 2)
        XCTAssertEqual(rows.rows.filter { $0.option == "hideGroups" }.count, 2)
        XCTAssertEqual(rows.state.status, "4 entitlements, 1 of them only for macOS; 2 groups")
        XCTAssertEqual(rows.state.head, ProcessRightsHead(reading))
        let head = rows.state.head
        XCTAssertEqual([head.user, head.runsAs, head.sandbox, head.protection], ["example (501), group staff (20)", nil, "Yes", "Hardened runtime, library validation"])
        let debugged = ProcessRightsReading(signing: .given(ProcessSigning(flags: 0x2400_0805, team: nil)), isSandboxed: .given(false), entitlements: .given([.init("com.apple.security.get-task-allow", .flag(true))]))
        XCTAssertEqual(ProcessRightsHead(debugged).protection, "Part of macOS, restricted by the system, debugging allowed")
        XCTAssertEqual(ProcessRightsRows(debugged, [.highlightReach]).rows.filter { $0.kind == .unsigned }.map { $0.cells[0].text }, ["Debugging allowed", "com.apple.security.get-task-allow"])
        XCTAssertEqual(ProcessRightsRows(debugged, []).state.status, "1 entitlement; groups not told")
    }

    func testWithTheRightsOfAnother() {
        func said(_ user: ProcessAccount, _ group: ProcessAccount?) -> String? {
            ProcessRightsHead(ProcessRightsReading(who: ProcessWho(realUser: .init(501, "example"), user: user, realGroup: .init(20, "staff"), groups: group.map { [$0] } ?? []))).runsAs
        }
        XCTAssertEqual(said(.init(0, "root"), .init(20, "staff")), "Runs with the rights of root (0)")
        XCTAssertEqual(said(.init(0, "root"), .init(0, "wheel")), "Runs with the rights of root (0) and the group wheel (0)")
        XCTAssertEqual(said(.init(501, "example"), .init(90, nil)), "Runs with the rights of the group 90")
        XCTAssertTrue(said(.init(501, "example"), .init(20, "staff")) == nil && said(.init(501, "example"), nil) == nil)
    }

    /// Each part alone, while the others are told.
    func testNotToldForEachPartAlone() {
        let all = ProcessRightsReading(who: Self.who, signing: .given(Self.hardened), isSandboxed: .given(false), entitlements: .given([]))
        func read(_ change: (inout ProcessRightsReading) -> Void) -> (ProcessRightsRows, ProcessRightsHead) {
            var one = all
            change(&one)
            return (ProcessRightsRows(one, []), ProcessRightsHead(one))
        }
        func dashes(_ rows: ProcessRightsRows) -> [String] { rows.rows.filter { $0.cells[2].order == .unknown }.map { $0.cells[0].text } }
        let whole = read { _ in }
        XCTAssertEqual([whole.0.state.status, whole.1.sandbox], ["No entitlements; 2 groups", "No"])
        XCTAssertEqual(dashes(whole.0), [])

        let nobody = read { $0.who = nil }
        XCTAssertEqual([nobody.0.state.status, nobody.1.user, nobody.1.sandbox], ["No entitlements; groups not told", "Not told: macOS refuses", "No"])
        let sandbox = read { $0.isSandboxed = .refused }
        XCTAssertEqual([sandbox.1.sandbox, sandbox.1.protection], ["Not told: macOS refuses", "Hardened runtime, library validation"])
        XCTAssertEqual(dashes(sandbox.0), ["Sandbox"])
        XCTAssertEqual(sandbox.0.rows.first?.spoken, "Sandbox, Keeps it to what its entitlements allow, not told")
        XCTAssertEqual(sandbox.0.rows.first?.cells[2].hint, "Not told: macOS refuses")
        let signing = read { $0.signing = .missing }
        XCTAssertEqual([signing.1.sandbox, signing.1.protection], ["No", "This macOS does not tell"])
        XCTAssertEqual(dashes(signing.0).count, 5)
        for (why, said) in [(ProcessEntitlementsFault.refused, "macOS refuses"), (.missing, "this macOS has no call for it"), (.unreadable, "the answer cannot be read"), (.packed, "they are in a form that Prosper does not read")] {
            XCTAssertEqual(read { $0.entitlements = .not(why) }.0.state.status, "Entitlements not told: \(said); 2 groups")
        }
        let full = read { $0.who = ProcessWho(realUser: .init(501, nil), user: .init(501, nil), realGroup: .init(1, nil), groups: (1...16).map { ProcessAccount($0, nil) }, mayHaveMore: true) }
        XCTAssertEqual(full.0.state.status, "No entitlements; 16 groups. There may be more groups: macOS tells 16 at most")
        XCTAssertEqual(full.1.user, "501, group 1")
        XCTAssertEqual(read { $0.signing = .given(ProcessSigning(flags: 0, team: nil)) }.1.protection, "None")
    }
}

@MainActor
final class ProcessRightsPageTests: XCTestCase {
    private typealias Files = ProcessFilesPageTests
    struct Stage { let r: ProcessFilesPageTests.Rig, map = ProcessFilesPageTests.Answers(ProcessRightsReading()) }
    static let usual = ProcessRightsReading(who: ProcessRightsLineTests.who, signing: .given(ProcessRightsLineTests.hardened), isSandboxed: .given(true),
                                            entitlements: .given([.init("com.apple.private.example", .flag(true)), .init("com.apple.security.network.client", .flag(true)), .init("keychain-access-groups", .list(["one", "two"]))]))

    static func stage(_ reading: ProcessRightsReading, _ page: ProcessPage = .rights) -> Stage {
        let s = Stage(r: Files.Rig())
        s.map.answer = .given(reading)
        s.r.page = page
        s.r.answers = { [map = s.map] in $0.rights = { _ in map.read() } }
        return s
    }
    private func stage(_ reading: ProcessRightsReading = ProcessRightsPageTests.usual, _ page: ProcessPage = .rights) -> Stage {
        let s = Self.stage(reading, page)
        addTeardownBlock { @MainActor in
            s.map.held = false
            s.r.done()
        }
        return s
    }
    private func names(_ list: PlainList) -> [String] { list.visible.map { $0.cells.first?.text ?? "" } }
    private func cover(_ s: Stage, _ window: NSWindow, _ isCovered: Bool) {
        s.r.covered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }
    private func other(_ row: ProcessRow) -> ProcessRow {
        ProcessRow(id: row.id, parentPID: 1, userID: row.userID, user: row.user, state: .running, nice: 0, name: "other", path: "/opt/example/other", numbers: nil, rates: nil, age: 100)
    }
    private let guards = ["Debugging allowed", "Hardened runtime", "Library validation", "Part of macOS", "Restricted by the system", "Sandbox"]
    private let asked = ["com.apple.private.example", "com.apple.security.network.client", "keychain-access-groups"]

    func testOrderFilterCopyAndOptions() async throws {
        defer { Pasteboard.general.clearContents() }
        let s = stage(), (model, window) = try await Files.opened(s.r), list = model.rights
        XCTAssertEqual(names(list), guards + asked + ["Group 9001", "staff"], "by kind, then by name")
        XCTAssertEqual(model.live.rights.status, "3 entitlements, 1 of them only for macOS; 2 groups")
        XCTAssertFalse(model.live.rights.hint.isEmpty)
        for (word, found) in [("network connections", ["com.apple.security.network.client"]), ("one, two", ["keychain-access-groups"]), ("9001", ["Group 9001"]), ("sandbox entitlements", ["Sandbox"]), ("nothing-like-it", [])] {
            list.filter = word
            XCTAssertEqual(names(list), found, word)
        }
        XCTAssertTrue(model.escape(), "Escape empties the filter")
        await Files.settle(window)
        let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first?.delegate as? PlainListController)
        table.update()
        XCTAssertEqual(table.columnMenu().items.map(\.title), ["Name", "Meaning", "Value", "Kind", "", "Column Sets", "Usual Columns"])
        XCTAssertEqual(table.columnMenu().items.prefix(4).map(\.state), [.on, .on, .on, .off])
        XCTAssertTrue(list.columns.allSatisfy { !$0.hint.isEmpty } && PlainListView.options(list).items.allSatisfy { $0.toolTip?.isEmpty == false })
        XCTAssertEqual(PlainListView.options(list).items.map(\.title), ["Hide Groups", "Hide Entitlements of the System", "Highlight What Widens Its Reach", "Highlight Protections"])
        XCTAssertTrue(PlainListView.options(list).items.allSatisfy { $0.state == .off })
        XCTAssertTrue(table.table.onOpen?(8) == false && list.visible.allSatisfy { !$0.canOpen }, "Return and a double click do nothing")

        let place = try XCTUnwrap(names(list).firstIndex(of: "keychain-access-groups")), menu = table.menu(row: place, column: 0)
        XCTAssertEqual(menu.items.map(\.title), ["Copy Name", "Copy Value", "", "Copy", "Copy \"Name\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
        for (title, text) in [("Copy Name", "keychain-access-groups"), ("Copy Value", "one, two"), ("Copy", "keychain-access-groups\tShares keychain items with the programs of these groups\tone, two")] {
            try XCTUnwrap(menu.items.first { $0.title == title } as? ProcessMenuItem).press()
            XCTAssertEqual(Pasteboard.general.string(forType: .string), text)
        }

        list.turn("highlightReach")
        await eventually("lit") { list.visible.filter { $0.kind == .unsigned }.count == 1 && model.rightsReader.isIdle }
        list.turn("hideGroups")
        await eventually("no groups") { self.names(list) == self.guards + self.asked && model.rightsReader.isIdle }
        list.turn("hideSystem")
        await eventually("nor those of the system") { self.names(list) == self.guards + self.asked.dropFirst() && model.rightsReader.isIdle }
        XCTAssertEqual(list.counts.unnamed, 3)
        XCTAssertEqual(s.map.reads, 1, "no option reads")
        XCTAssertEqual(s.r.kept["rights"]?.turned, ["highlightReach", "hideGroups", "hideSystem"])
    }

    func testAValueThatIsNotToldIsNotCopied() async throws {
        let s = stage(ProcessRightsReading(who: ProcessRightsLineTests.who)), (model, window) = try await Files.opened(s.r)
        await Files.settle(window)
        let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first?.delegate as? PlainListController), menu = table.menu(row: 0, column: 0)
        XCTAssertEqual(menu.items.prefix(2).map(\.isEnabled), [true, false])
        XCTAssertEqual(model.live.rights.head, ProcessRightsHead(ProcessRightsReading(who: ProcessRightsLineTests.who)))
    }

    func testItReadsOnceAndWhenAsked() async throws {
        let s = stage(Self.usual, .general), (model, window) = try await Files.opened(s.r)
        await Files.next(s.r, model)
        XCTAssertEqual(s.map.reads, 0, "another page")
        XCTAssertEqual([model.live.rights.instead, model.live.rights.head.user], ["Reading what it may do\u{2026}", "Reading\u{2026}"])
        model.turn(to: .rights)
        await eventually("at once") { model.rights.visible.count == 11 && model.rightsReader.isIdle }
        for _ in 0..<3 { await Files.next(s.r, model) }
        XCTAssertEqual(s.map.reads, 1, "not with each look at the program")
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15))
        XCTAssertTrue(window.performKeyEquivalent(with: key))
        await eventually("Command-R") { s.map.reads == 2 && model.rightsReader.isIdle }
        s.map.held = true
        model.rightsReader.refresh()
        XCTAssertTrue(model.live.isReadingRights)
        await eventually("it reads") { s.map.reads == 3 }
        model.rightsReader.refresh()
        s.map.held = false
        await eventually("done") { !model.live.isReadingRights && model.rightsReader.isIdle }
        XCTAssertEqual(s.map.reads, 3, "pressed again while it reads: the same reading")
        cover(s, window, true)
        cover(s, window, false)
        await eventually("seen again") { s.map.reads == 4 && model.rightsReader.isIdle }
        model.turn(to: .general)
        XCTAssertEqual(model.rights.rows.count, 11, "nothing in it is secret: it stays until the next reading")
        model.turn(to: .rights)
        await eventually("opened again") { s.map.reads == 5 && model.rightsReader.isIdle }
        XCTAssertEqual(ProcessPage(stored: "rights"), .rights)
    }

    func testLeftCoveredClosedOrAnotherProgramDuringTheCall() async throws {
        for step in ["left", "left and back", "covered", "closed", "another program", "ended"] {
            let s = stage()
            s.map.held = true
            XCTAssertTrue(s.r.windows.open(s.r.row) == nil)
            await eventually(step) { s.map.reads == 1 }
            let window = try XCTUnwrap(s.r.windows.window(s.r.row.id))
            weak var gone = s.r.windows.model(s.r.row.id)
            if step == "closed" {
                XCTAssertTrue(gone != nil)
                window.close()
                await eventually("no model is left, though the call has not come back") { gone == nil }
                s.map.held = false
                continue
            }
            let model = try XCTUnwrap(gone)
            switch step {
            case "left": model.turn(to: .general)
            case "left and back":
                model.turn(to: .general)
                model.turn(to: .rights)
            case "covered": cover(s, window, true)
            case "ended":
                s.r.fake.look = .ended
                s.r.fake.go()
                await eventually("it is seen") { model.ended != nil }
                XCTAssertEqual([model.live.rights.instead, model.live.rights.head.sandbox], Array(repeating: "Not known: it ended before this was read", count: 2))
                s.map.answer = .not(.ended)
            default:
                s.r.fake.look = .there(other(s.r.row), parent: nil)
                s.r.fake.go()
                await eventually("seen") { model.state.row.path == "/opt/example/other" }
                s.map.answer = .given(ProcessRightsReading(entitlements: .given([.init("new", .flag(true))])))
            }
            let isReadAgain = step == "left and back" || step == "another program"
            s.map.held = false
            await eventually("it came back") { model.rightsReader.isIdle && s.map.reads == (isReadAgain ? 2 : 1) && (!isReadAgain || !model.rights.rows.isEmpty) }
            if step == "another program" { XCTAssertEqual(names(model.rights), guards + ["new"], "asked anew") }
            if !isReadAgain { XCTAssertTrue(model.rights.rows.isEmpty, step) }
        }
    }

    func testAnotherProgramRefusedAndEnded() async throws {
        let s = stage(), (model, window) = try await Files.opened(s.r), list = model.rights
        s.map.held = true
        s.r.fake.look = .there(other(s.r.row), parent: nil)
        s.r.fake.go()
        await eventually("another program") { s.map.reads == 2 }
        XCTAssertTrue(list.rows.isEmpty && model.live.rights == .late, "the first one's are gone")
        s.map.held = false
        await eventually("read") { list.visible.count == 11 && model.rightsReader.isIdle }
        s.map.answer = .not(.belongsTo("root"))
        model.rightsReader.refresh()
        await eventually("refused") { model.live.rights.instead == "Not told: it belongs to root" && list.rows.isEmpty }
        XCTAssertEqual(model.live.rights.head.protection, "Not told: it belongs to root")
        s.map.answer = .given(Self.usual)
        model.rightsReader.refresh()
        await eventually("told") { list.visible.count == 11 && model.rightsReader.isIdle }
        // The pid was taken by another program while the call was out; the window has not seen it yet.
        s.map.answer = .not(.ended)
        model.rightsReader.refresh()
        await eventually("not its own any more") { s.map.reads == 5 && model.rightsReader.isIdle }
        XCTAssertEqual(list.visible.count, 11, "the last list")
        s.r.fake.look = .ended
        await Files.next(s.r, model)
        XCTAssertTrue(model.ended != nil)
        list.turn("hideGroups")
        await eventually("the last list, and its options work") { list.visible.count == 9 && model.rightsReader.isIdle }
        let reads = s.map.reads
        model.turn(to: .general)
        model.turn(to: .rights)
        XCTAssertEqual([list.visible.count, s.map.reads], [9, reads])
        window.close()
        XCTAssertTrue(list.rows.isEmpty, "closed: nothing is kept")
    }

    /// A new window has room for the eleven tabs; one whose size was kept has that.
    func testTheFirstWidth() throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.45] as [CGFloat] {
            ThemeRuntime.scale = size
            for isKept in [false, true] {
                let s = stage()
                let kept = NSSize(width: (700 * size).rounded(), height: (500 * size).rounded())
                if isKept { s.r.windows.rememberFrame = { window, _ in window.setContentSize(kept) } }
                XCTAssertTrue(s.r.windows.open(s.r.row) == nil)
                let width = try XCTUnwrap(s.r.windows.window(s.r.row.id)?.contentView?.frame.width)
                XCTAssertEqual(width, isKept ? kept.width : 846 * size, accuracy: 1, "\(size), kept: \(isKept)")
                s.r.done()
            }
        }
    }

    func testAllFitsAtEachSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        var reading = Self.usual
        reading.who = ProcessWho(realUser: .init(501, "example"), user: .init(0, "root"), realGroup: .init(20, "staff"), groups: (0..<16).map { ProcessAccount($0, "group\($0)") }, mayHaveMore: true)
        for (size, still) in [(0.85, true), (1, false), (1.45, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            let s = stage(reading), (model, window) = try await Files.opened(s.r)
            window.contentView = NSHostingView(rootView: ProcessDetailView(model: model).environment(\._accessibilityReduceMotion, still))
            window.setContentSize(ProcessDetailWindows.contentMinSize(scale: size))
            await Files.settle(window)
            let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
            XCTAssertEqual(table.numberOfRows, 25)
            XCTAssertEqual(table.tableColumns.map(\.headerCell.stringValue), ["Name", "Meaning", "Value"])
            XCTAssertEqual(table.tableColumns.map(\.width).reduce(0, +), clip.bounds.width, accuracy: 1, "no horizontal scroller at \(size)")
            XCTAssertGreaterThan(clip.bounds.height, table.rowHeight * 6, "rows are left to see at \(size)")
            let values = Files.views(ProcessValueField.self, in: window.contentView)
            XCTAssertEqual(values.map { $0.accessibilityLabel() ?? "" }, ["User", "Runs as", "Sandbox", "Protection"])
            XCTAssertTrue(values.allSatisfy { $0.toolTip?.contains("\n") == true && $0.acceptsFirstResponder && $0.intrinsicContentSize.width <= $0.frame.width + 1 }, "at \(size)")
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: 7, makeIfNecessary: true) as? PlainListCellView)
            cell.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width, cell.label.frame.width + 1, "a usual name at \(size)")
            s.r.done()
        }
    }
}

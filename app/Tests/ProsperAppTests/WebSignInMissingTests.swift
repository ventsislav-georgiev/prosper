import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperWebBlock

/// #3591: the hosts a sign-in page was refused: what counts, how many, how long, and how Settings shows them. Made-up names only; the
/// rows with a real page are in WebHostListsTests.
@MainActor final class WebSignInMissingTests: XCTestCase {
    private func made() throws -> WebSignInMissing { WebSignInMissing(try WebSignInTarget(SignInRig.raw(), for: "work-vault")) }

    // MARK: what counts

    func testANameOfTheTargetAndWhatIsNoNameDoNotCount() throws {
        let m = try made()
        for hasLanded in [false, true] {
            for host in ["shop.example", "login.shop.example", "other.test", "cdn.example"] { m.notes(host, .page, hasLanded: hasLanded); m.notes(host, .script, hasLanded: hasLanded) }
        }
        XCTAssertTrue(m.isEmpty, "the sign-in host after the landing too")
        let bad = ["192.0.2.1", "one", "Big.test", "dot.test.", "a b.test", "", "x.test:8443", "x.test/path", "b\u{fc}cher.test", "::1", "a_b.test"]
        for host in bad { m.notes(host, .picture, hasLanded: false) }
        XCTAssertEqual(m.before.unnamed, bad.count)
        XCTAssertEqual(m.count, 0)
        let long = Array(repeating: String(repeating: "a", count: 62), count: 4).joined(separator: ".") + ".b"
        XCTAssertEqual(long.utf8.count, 253)
        m.notes("a" + long, .picture, hasLanded: false)
        XCTAssertEqual(m.before.unnamed, bad.count, "too long: not even looked at")
        m.notes(long, .picture, hasLanded: false)
        XCTAssertEqual(m.before.parts.map(\.name), [long])
        for _ in 0..<200 { m.notes("one", .picture, hasLanded: false) }
        XCTAssertEqual(m.before.unnamed, WebSignInMissing.mostUnnamed)
    }

    func testPicturesTakeNoPlaceOfAPageAndTheFirstStay() throws {
        let m = try made()
        for i in 0..<40 { m.notes("p\(i).test", .picture, hasLanded: false) }
        XCTAssertEqual(m.before.parts.map(\.name), (0..<16).map { "p\($0).test" })
        XCTAssertTrue(m.before.isMore)
        for i in 0..<9 { m.notes("f\(i).test", i == 0 ? .page : .frame, hasLanded: false) }
        XCTAssertEqual(m.before.pages.map(\.name), (0..<8).map { "f\($0).test" })
        m.notes("late.test", .page, hasLanded: true)
        XCTAssertTrue(m.after.names.isEmpty, "the places are those of both groups")
        XCTAssertTrue(m.after.isMore)
        XCTAssertEqual(m.count, 24)
    }

    func testAnAgentsPageAddsNothingToANameFromBeforeTheLanding() throws {
        let m = try made()
        var told = 0
        m.changed = { told += 1 }
        m.notes("x.test", .picture, hasLanded: false)
        m.notes("x.test", .script, hasLanded: false)
        m.notes("x.test", .script, hasLanded: false)
        m.notes("x.test", .media, hasLanded: true)
        XCTAssertEqual(m.before.parts.last?.uses, [.picture, .script])
        XCTAssertTrue(m.after.isEmpty)
        XCTAssertEqual(told, 2, "the same once more is no news")
        m.notes("x.test", .page, hasLanded: true)
        XCTAssertEqual(m.after.pages.last?.name, "x.test", "as a page it is another question")
        m.notes("y.test", .script, in: "cdn.example", hasLanded: true)
        m.notes("z.test", .script, in: "", hasLanded: true)
        XCTAssertEqual(m.after.parts.map(\.frame), ["cdn.example", ""])
    }

    // MARK: how long

    private func ended(_ rig: SignInRig) async throws -> WebSignInRequest {
        let request = try await rig.page()
        try XCTUnwrap(rig.starts.last?.missing).notes("x.test", .script, hasLanded: false)
        rig.signIns.refuse(row: request.id)
        XCTAssertEqual(request.state, .refused)
        return request
    }

    func testTheNamesStayAnHourAfterTheEndAndGoByThemselves() async throws {
        let rig = SignInRig(), request = try await ended(rig), start = try XCTUnwrap(rig.starts.last)
        weak var names = start.missing
        XCTAssertEqual(rig.signIns.rows.map(\.isDone), [true])
        names?.notes("late.test", .script, hasLanded: false)
        XCTAssertEqual(rig.signIns.missing(row: request.id)?.before.parts.map(\.name), ["x.test"], "nothing comes after the end")
        let waits = WebBox<[Duration]>([]), isOver = WebBox(false)
        rig.signIns.nap = {
            waits.value.append($0)
            while !isOver.value, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(3)) }
        }
        rig.passes(.seconds(3590))
        rig.signIns.tick()
        XCTAssertEqual(rig.signIns.rows.count, 1)
        await rig.until { waits.value.last == .seconds(10) }
        rig.passes(.seconds(10))
        isOver.value = true   // nobody asks: the one wait is over
        await rig.until { rig.signIns.rows.isEmpty }
        XCTAssertTrue(names == nil)
    }

    func testAnEndWithoutNamesLeavesNoRow() async throws {
        let rig = SignInRig(), request = try await rig.page()
        rig.signIns.refuse(row: request.id)
        XCTAssertEqual(rig.signIns.rows, [])
        XCTAssertTrue(rig.starts.last?.missing?.isEmpty == true)
    }

    func testClearTheSwitchAndAStuckBlockLetThemGoToo() async throws {
        let one = SignInRig(), request = try await ended(one)
        one.signIns.clears(row: request.id)
        XCTAssertEqual(one.signIns.rows, [])
        XCTAssertTrue(request.missed == nil)

        let two = SignInRig(), off = try await ended(two)
        two.isOn = false
        two.signIns.tick()
        XCTAssertEqual(two.signIns.rows, [])
        XCTAssertTrue(off.missed == nil)

        let three = SignInRig(), stuck = try await three.login()
        try XCTUnwrap(three.starts.last?.missing).notes("x.test", .script, hasLanded: true)
        three.stuck = ["w-1"]
        three.signIns.end(row: stuck.id)
        let row = try XCTUnwrap(three.signIns.rows.last)
        XCTAssertTrue(row.isLogin && !row.isDone, "End tries again")
        three.passes(.seconds(3600))
        three.signIns.tick()
        XCTAssertTrue(stuck.missed == nil)
        XCTAssertEqual(three.signIns.rows.count, 1, "the row stays for End")
    }

    func testAnOpenOneIsNotCleared() async throws {
        let rig = SignInRig(), request = try await rig.page()
        try XCTUnwrap(rig.starts.last?.missing).notes("x.test", .script, hasLanded: false)
        rig.signIns.clears(row: request.id)
        XCTAssertEqual(rig.signIns.missing(row: request.id)?.count, 1)
    }

    // MARK: Settings

    /// 90 letters, and another site's at the end.
    private static let long = "accounts.google.com.sign-in.a-very-long-name-that-goes-on.and-on.and-on.until-the-end.example"

    private func host(_ view: some View, width: CGFloat = 460) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(view.environment(\._accessibilityReduceMotion, true).environment(\.colorScheme, .dark).frame(width: width)))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        return host
    }
    private func height(_ view: some View, width: CGFloat = 460) -> CGFloat { host(view, width: width).fittingSize.height }

    func testTheLineIsThereOnlyWhenSomethingWasRefusedAndItIsFolded() async throws {
        _ = ThemeStore.shared
        let rig = SignInRig(), side = AgentSignIns()
        side.phone = PhoneSignInSwitch(store: MadeUpPhoneStore(), defaults: scratchDefaults("missing"))
        side.holdsUpdate = { _ in }
        side.follow(rig.signIns)
        rig.signIns.isOn = { true }
        let request = try await rig.page()
        let none = height(AgentSignInRows(signIns: side, browserPane: true))
        var told = 0
        let watch = side.objectWillChange.sink { told += 1 }
        defer { watch.cancel() }
        try XCTUnwrap(rig.starts.last?.missing).notes(Self.long, .script, hasLanded: false)
        XCTAssertEqual(told, 1, "Settings is told")
        let folded = height(AgentSignInRows(signIns: side, browserPane: true)), open = height(AgentSignInRows(signIns: side, browserPane: true, opensRefused: true))
        XCTAssertGreaterThan(folded, none)
        XCTAssertGreaterThan(open, folded + 60)
        side.refuse(request.id)
        let row = try XCTUnwrap(side.rows.last)
        XCTAssertEqual(AgentSignInText.line(row), "api: refused. The refused hosts stay here for an hour at most.")
        XCTAssertEqual(AgentSignInText.spoken(row), "Clear the hosts that were refused in the sign-in to work-vault of api")
        side.clears(row.id)
        XCTAssertNil(side.missing(row.id).map { _ in 0 })
    }

    /// As many lines as it takes: twice as narrow, more lines, and never wider than its place.
    func testALongNameIsWholeAndWrapped() throws {
        _ = ThemeStore.shared
        func view(_ name: String) throws -> AgentRefusedHosts {
            let m = try made()
            m.notes(name, .picture, hasLanded: false)
            return AgentRefusedHosts(missing: m, target: "work-vault", isOpen: true)
        }
        let short = try view("accounts.google.com.x.example"), long = try view(String(repeating: "abcdefghi.", count: 24) + "x.example")
        let line = height(Text(verbatim: "x").font(Neon.font(12, design: .monospaced)))
        XCTAssertGreaterThan(height(long), height(short) + 3 * line)
        XCTAssertGreaterThan(height(long, width: 300), height(long) + 3 * line)
        XCTAssertEqual(host(long, width: 300).fittingSize.width, 300, accuracy: 1)
    }

    func testTheWordsSayWhatItWasForAndNeverOfferAPartOrAWarnedOneAsASite() throws {
        let m = try made()
        m.notes("page.test", .page, hasLanded: false)
        m.notes("accounts.google.com", .page, hasLanded: false)
        m.notes("vault.bitwarden.com", .script, in: "cdn.example", hasLanded: false)
        m.notes("acme.okta.com", .frame, hasLanded: false)
        let names = m.before.names
        XCTAssertEqual(names.map(AgentRefusedText.what), [
            "A page. In a target it would be a sign-in host or a site.", "A page. In a target it would be a sign-in host.",
            "A frame. In a target it would be a part.", "A script. In a target it would be a part.",
        ])
        XCTAssertEqual(names.map { $0.never.map(AgentRefusedText.warning) ?? "" }, [
            "", "Accounts are managed there. It cannot be a site.", "Other people\u{2019}s sign-ins are managed there. It cannot be a site.",
            "Passwords are kept there. It cannot be a site.",
        ])
        XCTAssertEqual(names.compactMap(AgentRefusedText.frame), ["Asked for in a frame of cdn.example"])
        XCTAssertEqual(AgentRefusedText.line(3), "Hosts that were refused (3)")
        XCTAssertEqual(AgentRefusedText.line(0), "Hosts that were refused")
        XCTAssertEqual([1, 2, 99].map(AgentRefusedText.unnamed), ["1 address without a name.", "2 addresses without a name.", "99 or more addresses without a name."])
        XCTAssertEqual(Set(WebSignInMissing.Use.allCases.map(AgentRefusedText.use)).count, WebSignInMissing.Use.allCases.count)
    }
}

extension WebProxyTests {
    /// #3591: any program on this Mac can knock at the port, so without the right password nothing is told.
    func testThePortTellsARefusedNameOnlyWithTheRightPassword() async throws {
        let r = try await rig(), told = WebBox<[String]>([])
        let port = try await r.proxy.openPort(names: ["page.test"]) { _ in }
        port.onMissing { name in DispatchQueue.main.async { told.value.append(name) } }
        func status(_ text: String) async -> Int {
            let c = client(port.at)
            c.send(text)
            let status = await c.status()
            c.c.cancel()
            return status
        }
        let none = await status("CONNECT none.test:443 HTTP/1.1\r\nHost: none.test\r\n\r\n")
        let wrong = await status(head("wrong.test:443", .init(port: port.at.port, username: port.at.username, password: "x")))
        let other = await status(head("other.test:8443", port.at)), listed = await status(head("page.test:80", port.at)), right = await status(head("right.test:443", port.at))
        XCTAssertEqual([none, wrong, other, listed, right], [407, 403, 403, 403, 403])
        try await until("the name", { !told.value.isEmpty })
        XCTAssertEqual(told.value, ["right.test"])
        XCTAssertEqual(r.world.asked, [], "and nothing is looked up")
    }
}

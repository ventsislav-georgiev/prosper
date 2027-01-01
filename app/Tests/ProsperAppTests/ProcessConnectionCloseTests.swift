import AppKit
import XCTest
@testable import ProcessHelperAppSide
@testable import ProcessHelperCore
@testable import ProsperApp
@testable import StatsCore

/// #3678: "Close Connection" in the tab Network. The helper, the programs and the connections are made up: nothing is asked or sent.
@MainActor
final class ProcessConnectionCloseTests: XCTestCase {
    private typealias Stage = ProcessNetworkTabTests.Stage
    private static let title = "Close Connection\u{2026}"

    /// Each run waits for `answer`.
    private final class Helper: @unchecked Sendable {
        private let lock = NSLock()
        private var _runs: [String] = [], _answer: HelperActOutcome?, _id: UInt64? = 9, _cancelled = 0
        var runs: [String] { lock.withLock { _runs } }
        var cancelled: Int { lock.withLock { _cancelled } }
        var answer: HelperActOutcome? { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }
        var id: UInt64? { get { lock.withLock { _id } } set { lock.withLock { _id = newValue } } }

        var closing: ConnectionClosing {
            ConnectionClosing(refusal: { $0.name == "browser" ? "protected: browser" : nil }, connection: { _ in self.id },
                              program: { HelperActProgram(pid: $0.id.pid, uniqueID: 1, pidVersion: 1, name: $0.name) }, run: { _, id, program in
                self.lock.withLock { self._runs.append("\(id) \(program.pid)") }
                while self.answer == nil {
                    if Task.isCancelled { self.lock.withLock { self._cancelled += 1 }; return .nothing(.givenUp) }
                    try? await Task.sleep(for: .milliseconds(1))
                }
                return self.answer ?? .notKnown
            })
        }
    }
    private func stage(_ helper: Helper, _ state: ProcessHelperSwitch.State = .on(nil)) async throws -> Stage {
        let s = try Stage(size: NSSize(width: 980, height: 420), tab: .network, paused: false)
        addTeardownBlock { @MainActor in s.feed.held = false; s.w.window?.close() }
        await eventually("connections") { s.feed.waits == 1 }
        await s.settle()
        (s.live.closing, s.live.helperState) = (helper.closing, { state })
        return s
    }
    private func item(_ s: Stage, _ port: String) throws -> NSMenuItem { try XCTUnwrap(try s.menu(port).items.first { $0.title == Self.title }) }
    private static let syncer = HelperActProgram(pid: 1, uniqueID: 1, pidVersion: 1, name: "syncer")

    func testAPressClosesThisOneAndTheLineSaysSo() async throws {
        let helper = Helper(), s = try await stage(helper), reads = s.feed.reads
        XCTAssertTrue(try item(s, "50001").isEnabled)
        try s.run(Self.title, try s.menu("50001"))
        await eventually("asked") { helper.runs == ["9 1"] }
        XCTAssertEqual(try item(s, "50001").toolTip, "Close Connection is not possible: another one is being closed")
        try s.run(Self.title, try s.menu("50001"))
        helper.answer = .results([HelperActDone(program: Self.syncer, what: .done)])
        s.feed.flows.removeFirst()
        await eventually("said") { s.notes == ["The connection of \u{2068}syncer\u{2069} (1) was closed. The other side hears of it only when it sends something."] }
        // Nobody let the time between two readings go by.
        await eventually("the list is read again") { s.feed.reads > reads && !s.live.isReading }
        await eventually("the row goes") { (try? self.item(s, "50001"))?.isEnabled != true }
        XCTAssertEqual(helper.runs.count, 1, "the second press came while the first was asked")

        // Once is enough.
        s.feed.fill()
        await s.next()
        await eventually("it is there again") { (try? self.item(s, "50001"))?.isEnabled == true }
        try s.run(Self.title, try s.menu("50001"))
        await eventually("said again") { s.notes == ["The connection of \u{2068}syncer\u{2069} (1) was closed."] }
    }

    func testWhyItIsGrey() async throws {
        let helper = Helper(), s = try await stage(helper)
        func why(_ port: String) throws -> String? {
            let item = try item(s, port)
            XCTAssertFalse(item.isEnabled, port)
            return item.toolTip?.replacingOccurrences(of: "Close Connection is not possible: ", with: "")
        }
        XCTAssertEqual(try why("8080"), "it waits for connections and is none itself")
        XCTAssertEqual(try why("50002"), "it is not established")
        XCTAssertEqual(try why("5353"), "UDP has no connection that could be closed")
        XCTAssertEqual(try why("50003"), "protected: browser")
        s.live.helperState = { .off(nil) }
        XCTAssertEqual(try why("50001"), "it needs Show Facts of All Programs in the menu Tools")
        s.live.helperState = { .absent }
        XCTAssertEqual(try why("50001"), "this build of Prosper has no helper for it")
        // #3688: the helper of the window would refuse it, so nobody is asked first.
        s.model.frame.helper = SwitchRig(system: .init(majorVersion: 15, minorVersion: 3, patchVersion: 0)).model
        XCTAssertEqual(try why("50001"), "this build of Prosper has no helper for it")
        for state in [ProcessHelperSwitch.State.on(nil), .off(nil)] {
            s.live.helperState = { state }
            XCTAssertEqual(try why("50001"), "this needs macOS 15.4 or later", "the switch would not help")
        }
        s.model.frame.helper = SwitchRig(system: .init(majorVersion: 15, minorVersion: 4, patchVersion: 0)).model
        s.live.helperState = { .on(nil) }
        XCTAssertTrue(try item(s, "50001").isEnabled)
        s.live.closing = nil
        XCTAssertEqual(try why("50001"), "this build of Prosper has no helper for it")
        XCTAssertEqual(s.live.closeEntry(s.list.visible).hint, "Close Connection is not possible: select one connection")
        XCTAssertEqual(helper.runs, [])

        var six = ProcessSocket(family: .ipv6, kind: .tcp, local: .init(host: "2001:db8::1", port: 1), remote: .init(host: "2001:db8::2", port: 2))
        six.tcp = .established
        XCTAssertEqual(ConnectionClosing.refusal(six), "macOS lets Prosper close IPv4 connections only")
        six.family = .ipv4
        XCTAssertTrue(ConnectionClosing.refusal(six) == nil)
    }

    /// It stands in Tools while this tab is shown, for the chosen row.
    func testTheMenuOfTheWindow() async throws {
        let helper = Helper(), s = try await stage(helper), tools = try XCTUnwrap(ProcessMenu.all.first { $0.name == "Tools" })
        func entry() -> NSMenuItem? { ProcessMenu.menu(tools.entries(in: s.model), in: s.model).items.first { $0.title == Self.title } }
        XCTAssertEqual(entry()?.toolTip, "Close Connection is not possible: select one connection")
        let table = try XCTUnwrap(s.table), row = try XCTUnwrap(s.ports.firstIndex(of: "50001"))
        table.selectRowIndexes([row], byExtendingSelection: false)
        await eventually("chosen") { entry()?.isEnabled == true }
        (entry() as? ProcessMenuItem)?.press()
        await eventually("asked") { helper.runs == ["9 1"] }
        s.model.frame.change { $0.tab = ProcessTab.processes.name }
        XCTAssertTrue(entry() == nil)
    }

    func testWhatIsNotCertainIsNotAskedFor() async throws {
        let helper = Helper(), s = try await stage(helper)
        let unsure = "It could not be told for certain which connection this is, or it has just ended. Nothing was done."
        helper.id = nil
        try s.run(Self.title, try s.menu("50001"))
        await eventually("said") { s.notes == [unsure] }
        helper.id = 9
        let menu = try s.menu("50001")
        s.feed.ended = [1]
        try s.run(Self.title, menu)
        await eventually("the line is made anew") { s.notes == [unsure] }
        XCTAssertEqual(helper.runs, [])
    }

    func testTheWindowClosesWhileThePersonIsAsked() async throws {
        let helper = Helper(), s = try await stage(helper)
        try s.run(Self.title, try s.menu("50001"))
        await eventually("asked") { helper.runs.count == 1 }
        s.w.window?.close()
        await eventually("given up") { helper.cancelled == 1 }
    }

    func testEachEndHasItsWords() {
        func said(_ what: HelperActDone.What) -> String? { ConnectionClosing.words(.results([HelperActDone(program: Self.syncer, what: what)]), isFirst: true) }
        XCTAssertEqual(said(.stillThere), "The connection of \u{2068}syncer\u{2069} (1) is still there: macOS did not close it.")
        XCTAssertEqual(said(.gone), "Nothing was done: this connection of \u{2068}syncer\u{2069} (1) is not there any more, or it is not as it was.")
        XCTAssertEqual(said(.notKnown), "It is not known what was done to \u{2068}syncer\u{2069} (1). Look at the list again.")
        func refused(_ why: HelperResult) -> String? { ConnectionClosing.words(.nothing(.program(Self.syncer, why)), isFirst: true) }
        XCTAssertEqual(refused(.gone), "This connection of \u{2068}syncer\u{2069} (1) is not there any more. Nothing was done.")
        XCTAssertTrue(refused(.notAllowed)?.hasPrefix("Prosper leaves the connections of \u{2068}syncer\u{2069} (1) alone: ") == true)
        XCTAssertEqual(refused(.usedByAnother), "\u{2068}syncer\u{2069} (1) was not the last program to use this connection, so Prosper leaves it alone. Nothing was done.")
        XCTAssertEqual(refused(.unreadable), "This connection of \u{2068}syncer\u{2069} (1) could not be checked. Nothing was done.")
        XCTAssertEqual(ConnectionClosing.words(.nothing(.helper(.notThisWay)), isFirst: true), "macOS lets Prosper close IPv4 connections only. Nothing was done.")
        XCTAssertTrue(ConnectionClosing.words(.nothing(.helper(.declined)), isFirst: true) == nil)
    }

    /// The id from the open files: only when one open connection alone has these ends.
    func testWhichOfTheOpenFilesItIs() {
        func socket(_ id: UInt64, _ port: UInt16 = 50_001, _ state: ProcessSocket.TCP = .established) -> ProcessSocket {
            var one = ProcessSocket(family: .ipv4, kind: .tcp, local: .init(host: "192.0.2.10", port: port), remote: .init(host: "198.51.100.4", port: 443))
            (one.tcp, one.connectionID) = (state, id)
            return one
        }
        let asked = socket(0)
        XCTAssertEqual(asked.connectionID(in: [socket(7), socket(8, 50_002)]), 7)
        XCTAssertEqual(asked.connectionID(in: [socket(7), socket(7)]), 7, "the same one, open twice")
        XCTAssertTrue(asked.connectionID(in: [socket(7), socket(8)]) == nil)
        XCTAssertTrue(asked.connectionID(in: [socket(0)]) == nil)
        XCTAssertTrue(asked.connectionID(in: [socket(7, 50_001, .closeWait)]) == nil)
        XCTAssertTrue(asked.connectionID(in: []) == nil)
        XCTAssertEqual(SocketList([SocketBlock.made { $0.connection = 12 }.data]).all.first?.socket.connectionID, 12, "and in the list of all")
    }

    /// In the light and the dark; with a folder for it the pictures are kept.
    func testTheLookOfTheLine() async throws {
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3678"), cacheDir: tempDir("3678-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        var pictures: [Data] = []
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let helper = Helper(), s = try await stage(helper)
            s.window.appearance = NSApp?.appearance
            helper.answer = .results([HelperActDone(program: Self.syncer, what: .done)])
            try s.run(Self.title, try s.menu("50001"))
            await eventually("said") { s.notes.count == 1 }
            await s.settle()
            let page = try XCTUnwrap(s.window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            XCTAssertGreaterThan(picture.pixelsWide, 900)
            let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
            pictures.append(png)
            if let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] { try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("close-\(theme).png")) }
        }
        XCTAssertNotEqual(pictures[0], pictures[1], "both in one theme")
    }
}

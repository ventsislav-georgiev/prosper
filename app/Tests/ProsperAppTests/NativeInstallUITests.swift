import Foundation
import ProsperEngineKernel
import XCTest
@testable import ProsperApp

/// #2722 (Ext v2 8b2c): the model behind the Marketplace's native Install and the Settings > Extensions rows of native
/// apps installed from the Marketplace (NativeInstallModel). Model level, no window: the installer's actions, the
/// latest version and the live grant path are recorders; the records file is the row's own tempDir(). No real
/// ~/Applications, no LaunchServices, no network, no defaults, no sheet.
@MainActor
final class NativeInstallUITests: XCTestCase {
    private let id = "io.github.example.board"
    private nonisolated static let fixed = Date(timeIntervalSince1970: 1_800_000_000)

    /// An install or update that waits until the row opens it.
    @MainActor private final class Gate {
        private var opened = false
        private var waiting: CheckedContinuation<Void, Never>?
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiting = $0 }
        }
        func open() {
            opened = true
            waiting?.resume()
            waiting = nil
        }
    }

    @MainActor private final class Calls {
        var installs: [String] = []
        var updates: [String] = []
        var uninstalls: [String] = []
        var applied: [NativeInstallRecord] = []
        var appliedOnly: [[String]] = []
        var refreshed: [String] = []
    }

    private func record(version: String, manifestGrants: [String], grants: [String]) -> NativeInstallRecord {
        let m = MarketClient.NativeManifest(kind: "native", id: id, title: "Board", version: version,
                                            app_bundle_id: "io.github.example.Board", grants: manifestGrants,
                                            archive: .init(sha256: String(repeating: "0f", count: 32), bytes: 1024))
        return NativeInstallRecord(id: id, path: "/Users/example/Applications/Board.app", appBundleID: "io.github.example.Board",
                                   appexBundleID: nil, version: version, manifest: m, manifestText: nil, grants: grants,
                                   installedAt: Self.fixed)
    }

    private func model(records: NativeInstallRecords, calls: Calls, gate: Gate? = nil,
                       install: NativeInstaller.Outcome? = nil,
                       update: @escaping @MainActor () -> Result<NativeInstaller.Outcome, NativeInstaller.Refusal>
                           = { .failure(.noListing("x")) },
                       installRefusal: NativeInstaller.Refusal = .registerFailed) -> NativeInstallModel {
        NativeInstallModel(records: records, actions: .init(
            install: { id, version in
                calls.installs.append("\(id)@\(version)")
                await gate?.wait()
                return install.map { .success($0) } ?? .failure(installRefusal)
            },
            update: { id in
                calls.updates.append(id)
                await gate?.wait()
                return update()
            },
            uninstall: { id in
                calls.uninstalls.append(id)
                return .failure(.notInstalled(id))
            },
            latestVersion: { _ in nil },
            applyGrants: { record, only in
                calls.applied.append(record)
                calls.appliedOnly.append(only)
                return nil
            },
            refreshGrants: { record in
                calls.refreshed.append(record.version)
                return nil
            }))
    }

    private func records() -> NativeInstallRecords {
        NativeInstallRecords(file: tempDir("native-install-ui").appendingPathComponent("native-installs.json"))
    }

    // MARK: in flight

    /// While an install of the id runs, its Install and Update are off and a second start is refused; NativeInstaller
    /// does not serialize two installs of one id across its stage await. Once it ends, both are offered again.
    func testInstallDisablesTheButtonsWhileInFlight() async throws {
        let calls = Calls(), gate = Gate()
        let m = model(records: records(), calls: calls, gate: gate)
        guard let first = m.install(id: id, version: "1.4.0") else { return XCTFail("the first install did not start") }
        XCTAssertTrue(m.isRunning(id))
        XCTAssertTrue(m.install(id: id, version: "1.4.0") == nil, "a second install of the same id started")
        XCTAssertTrue(m.update(id: id) == nil, "an update of the same id started while its install runs")
        XCTAssertTrue(m.isRunning(id))
        gate.open()
        await first.value
        XCTAssertFalse(m.isRunning(id))
        XCTAssertEqual(calls.installs, ["\(id)@1.4.0"])
        XCTAssertEqual(calls.updates, [])
        // the refusal's own sentence is the Marketplace's error line and the row's note
        XCTAssertEqual(m.installError, NativeInstaller.Refusal.registerFailed.errorDescription)
        XCTAssertEqual(m.notes[id], .init(text: NativeInstaller.Refusal.registerFailed.errorDescription ?? "", isError: true))
        // another id is not held up by this one
        let other = m.install(id: "io.github.example.other", version: "1.0.0")
        XCTAssertTrue(other != nil)
        await other?.value
    }

    /// nameChanged, rollbackFailed and leftInApplications show their full text: they name paths the person needs.
    func testRefusalsThatNamePathsShowTheirWholeText() async {
        let refusals: [NativeInstaller.Refusal] = [
            .nameChanged(old: "Board.app", new: "Board Pro.app"),
            .rollbackFailed(where: "/Users/example/.Trash/Board.app"),
            .leftInApplications(at: "/Users/example/Applications/Board.app", old: "/Users/example/.Trash/Board 2.app"),
        ]
        for r in refusals {
            let m = model(records: records(), calls: Calls(), installRefusal: r)
            await m.install(id: id, version: "1.5.0")?.value
            XCTAssertEqual(m.installError, r.errorDescription)
            XCTAssertTrue(m.installError?.contains("/Users/example/") == true || m.installError?.contains("Board Pro.app") == true,
                          "\(r)")
        }
    }

    // MARK: update outcomes

    /// An update whose latest Marketplace version is below the record (a newer one yanked) is notNewer: it reads as
    /// Up to date, not as an error; so does upToDate.
    func testNotNewerFromUpdateReadsAsUpToDate() async {
        let store = records()
        try? store.set(record(version: "1.5.0", manifestGrants: [], grants: []), for: id)
        let calls = Calls()
        let m = model(records: store, calls: calls, update: { .failure(.notNewer(installed: "1.5.0", asked: "1.4.0")) })
        await m.update(id: id)?.value
        XCTAssertEqual(calls.updates, [id])
        XCTAssertEqual(m.notes[id], .init(text: NativeInstallModel.upToDate, isError: false))
        XCTAssertTrue(m.installError == nil)
        XCTAssertFalse(m.updateOffered(id))

        let same = model(records: store, calls: Calls(),
                         update: { [self] in .success(.upToDate(record(version: "1.5.0", manifestGrants: [], grants: []))) })
        await same.update(id: id)?.value
        XCTAssertEqual(same.notes[id], .init(text: NativeInstallModel.upToDate, isError: false))
    }

    /// An updated version's held grants wait for review; Accept writes them into the record's grants (dropping the ones
    /// the new version no longer asks for) and makes them live through the injected Enable path, once.
    func testHeldGrantAcceptWritesTheRecordGrantsAndCallsTheLivePath() async throws {
        let store = records()
        try store.set(record(version: "1.4.0", manifestGrants: ["feed.sessions", "feed.questions"],
                             grants: ["feed.sessions", "feed.questions"]), for: id)
        let updated = record(version: "1.5.0", manifestGrants: ["feed.sessions", "terminal.read"], grants: ["feed.sessions"])
        let calls = Calls()
        let m = model(records: store, calls: calls, update: {
            try? store.set(updated, for: self.id)   // as NativeInstaller.place records it
            return .success(.updated(updated, held: ["terminal.read"]))
        })
        await m.update(id: id)?.value
        XCTAssertEqual(m.reviews[id], .init(id: id, added: ["terminal.read"], dropped: ["feed.questions"]))
        XCTAssertEqual(calls.applied.count, 0, "nothing goes live before Accept")
        m.accept(id)
        XCTAssertEqual(store.record(id)?.grants, ["feed.sessions", "terminal.read"])
        XCTAssertEqual(NativeInstallRecords(file: store.file).record(id)?.grants, ["feed.sessions", "terminal.read"],
                       "written to the file")
        XCTAssertEqual(calls.applied.count, 1)
        XCTAssertEqual(calls.appliedOnly.last, ["terminal.read"], "Accept applies exactly the reviewed grants")
        XCTAssertEqual(calls.applied.last?.grants, ["feed.sessions"], "applied before the record is rewritten")
        XCTAssertEqual(calls.refreshed, ["1.5.0"], "the update step ran once, before the review")
        XCTAssertTrue(m.reviews[id] == nil)
    }

    /// Not now closes the review and writes nothing: the record (and its file) stay as the update left them, and the
    /// live grant path is not called.
    func testNotNowLeavesTheRecordUnchanged() async throws {
        let store = records()
        try store.set(record(version: "1.4.0", manifestGrants: ["feed.sessions"], grants: ["feed.sessions"]), for: id)
        let updated = record(version: "1.5.0", manifestGrants: ["feed.sessions", "terminal.read"], grants: ["feed.sessions"])
        let calls = Calls()
        let m = model(records: store, calls: calls, update: {
            try? store.set(updated, for: self.id)
            return .success(.updated(updated, held: ["terminal.read"]))
        })
        await m.update(id: id)?.value
        XCTAssertEqual(m.reviews[id]?.added, ["terminal.read"])
        let bytes = try Data(contentsOf: store.file)
        m.notNow(id)
        XCTAssertTrue(m.reviews[id] == nil)
        XCTAssertTrue(store.record(id) == updated)
        XCTAssertEqual(try Data(contentsOf: store.file), bytes)
        XCTAssertEqual(calls.applied.count, 0)
    }

    // MARK: uninstall

    /// Uninstall asks first: the confirmation names the Trash, nothing runs until its Move to Trash, Cancel runs nothing.
    func testUninstallConfirmTextNamesTheTrash() throws {
        let store = records()
        let rec = record(version: "1.4.0", manifestGrants: [], grants: [])
        try store.set(rec, for: id)
        let calls = Calls()
        let m = model(records: store, calls: calls)
        XCTAssertTrue(NativeInstallModel.removalText(rec).contains("to the Trash"))
        XCTAssertTrue(NativeInstallModel.removalText(rec).contains("Board.app"))
        m.askRemoval(id)
        XCTAssertEqual(m.confirmingRemoval, id)
        XCTAssertEqual(calls.uninstalls, [])
        m.cancelRemoval()
        XCTAssertTrue(m.confirmingRemoval == nil)
        XCTAssertEqual(calls.uninstalls, [])
        m.askRemoval(id)
        m.confirmRemoval()
        XCTAssertEqual(calls.uninstalls, [id])
        XCTAssertEqual(m.notes[id]?.isError, true, "the uninstall's refusal shows on the row")
    }
}

import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool

/// #871 P2a: the (unmounted) ccpool pane. Hosted offscreen only: the window is never ordered front
/// or made key, nothing is clicked, no global event is posted.
@MainActor
final class AgentPoolPaneTests: XCTestCase {
    private final class BackingWindow: NSWindow {
        var fixedBacking: CGFloat?
        override var backingScaleFactor: CGFloat { fixedBacking ?? super.backingScaleFactor }
    }

    private func flush(_ v: NSView) {
        v.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        v.layoutSubtreeIfNeeded()
        v.displayIfNeeded()
    }

    /// The Settings detail width at `scale`: SettingsWindow.contentMinSize minus the sidebar.
    private func room(_ scale: CGFloat) -> CGFloat { 820 * max(scale, 0.85) - 302 * scale }

    /// Hosts the pane in an offscreen window at `width`; returns the host and its controller.
    private func host(_ model: AgentPoolPaneModel, width: CGFloat, backing: CGFloat) -> (NSHostingController<AgentPoolPane>, BackingWindow) {
        let hc = NSHostingController(rootView: AgentPoolPane(model: model))
        let win = BackingWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 1600), styleMask: [.titled],
                                backing: .buffered, defer: false)
        win.fixedBacking = backing
        win.contentView = hc.view
        hc.view.frame = CGRect(x: 0, y: 0, width: width, height: 1600)
        flush(hc.view)
        return (hc, win)
    }

    /// Every string the pane's view values hold, walked by reflection: the AX tree of a SwiftUI host
    /// is empty in a window that is never shown. Section, row and ForEach content closures are
    /// called (AgentPoolViewInner); class instances (the model, fonts, colours) are not entered, except
    /// SwiftUI's text storage, which holds a localized title's key.
    private func viewStrings(_ model: AgentPoolPaneModel) -> [String] {
        var out: [String] = []
        func walk(_ v: Any, _ depth: Int) {
            guard depth < 120 else { return }
            if let s = v as? String { out.append(s); return }
            let mirror = Mirror(reflecting: v)
            if mirror.displayStyle == .class, !"\(type(of: v))".contains("TextStorage") { return }
            if let inner = v as? AgentPoolViewInner { inner.ccpoolInner.forEach { walk($0, depth + 1) } }
            for c in mirror.children { walk(c.value, depth + 1) }
        }
        walk(AgentPoolPane(model: model).sections, 0)
        return out
    }

    private func dumped(_ x: Any, maxDepth: Int = 12) -> String {
        var s = ""
        dump(x, to: &s, maxDepth: maxDepth)
        return s
    }

    /// The model's published state: each @Published storage, nothing it merely references.
    private func publishedState(_ m: AgentPoolPaneModel) -> String {
        Mirror(reflecting: m).children.filter { ($0.label ?? "").hasPrefix("_") }.map { dumped($0.value) }.joined(separator: "\n")
    }

    /// A model showing as much as the pane can: long labels, an open action strip with its remove
    /// confirm, a notice, a limit, a hold, a refresh report, the import row.
    private func busyModel() async throws -> AgentPoolPaneRig {
        let r = try ccpoolPaneRig()
        try r.add(["work-account-with-a-long-label@example.com", "personal", "spare"])
        r.store.mutate { st in
            st.current = "personal"
            st.bench("spare", claim: "seven_day_overage_included", until: 1_800_000_000 + 3600, now: 1_800_000_000)
            st.hold("personal", hours: 3, now: 1_800_000_000)
            st.accounts["spare"]?.cooldown["mystery_claim"] = 1_800_000_000 + 60
        }
        await r.model.refreshUsage()?.value
        r.model.select("work-account-with-a-long-label@example.com")
        r.model.requestRemove("work-account-with-a-long-label@example.com")
        r.model.notice = "Token rejected: someone-with-a-long-label@example.com was not added."
        try FileManager.default.createDirectory(at: r.vault.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"accounts": {"personal": {"token": "tok-p"}, "other": {"token": "tok-o"}}}"#.utf8).write(to: r.vault)
        r.model.checkVault()
        return r
    }

    func testAgentPoolPaneFitsAtEveryScaleAndBacking() async throws {
        let r = try await busyModel()
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        // QA #739 INFO-12 (B9): the import's result states too, with the Trash offered and refused.
        for phase in ["accounts", "import review", "imported", "finished", "imported, vault kept"] {
            switch phase {
            case "import review":
                await r.model.beginImport().value
                guard case .review = r.model.importPhase else { return XCTFail("\(r.model.importPhase)") }
            case "imported":
                r.model.importChoices = ["personal": .replace]
                await r.model.runImport()?.value
                guard case .imported = r.model.importPhase else { return XCTFail("\(r.model.importPhase)") }
                XCTAssertNil(r.model.trashBlockedReason, "both buttons on one row")
            case "finished":
                r.model.finishImport(trash: false)
                guard case .finished = r.model.importPhase else { return XCTFail("\(r.model.importPhase)") }
            case "imported, vault kept":
                r.model.dismissImport()
                try Data(#"{"accounts": {"personal": {"token": "tok-p2"}, "other": {"token": "tok-o"}, "broken-entry-with-a-long-label": {}}}"#.utf8)
                    .write(to: r.vault)
                await r.model.beginImport().value
                r.model.importChoices = ["personal": .skip, "other": .skip]
                await r.model.runImport()?.value
                guard case .imported = r.model.importPhase else { return XCTFail("\(r.model.importPhase)") }
                XCTAssertNotNil(r.model.trashBlockedReason, "the reason caption and Keep it")
            default: break
            }
            for backing in [1, 2] as [CGFloat] {
                for scale in [1.0, 0.85, 0.7] as [CGFloat] {
                    ThemeRuntime.scale = scale
                    let width = room(scale) - 2 * sz(16)
                    let (hc, win) = host(r.model, width: width, backing: backing)
                    defer { win.contentView = NSView() }
                    let pixel = 1 / win.backingScaleFactor
                    let fit = hc.sizeThatFits(in: CGSize(width: width, height: 100_000))
                    XCTAssertLessThanOrEqual(fit.width, width + pixel,
                                             "\(phase): pane wider than its room at scale \(scale), backing \(backing): \(fit.width) > \(width)")
                    XCTAssertGreaterThan(fit.height, 200, "\(phase): the pane laid out at scale \(scale)")
                }
            }
        }
    }

    // P2b-1 item 8: the mounted pane's own states fit at 0.7, 0.85 and 1.0 (both backings), offscreen.
    func testAgentPoolPaneMountedStatesFit() async throws {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        let t0 = 1_800_000_000
        var states: [(String, AgentPoolPaneModel)] = []
        let empty = try ccpoolPaneRig()
        states.append(("no accounts", empty.model))

        let two = try ccpoolPaneRig()
        try two.add(["work-account-with-a-long-label@example.com", "personal"])
        two.store.mutate { $0.bench("personal", claim: "seven_day", until: t0 + 86400, now: Double(t0)) }
        // #1838: rows are alphabetical, so "personal" is first.
        guard case .limited? = two.model.rows.first?.state else { return XCTFail("\(two.model.rows)") }
        states.append(("two accounts, one limited", two.model))

        // The Python ccpool holds the port: the probe is a fake, nothing is dialled or bound.
        let held = try ccpoolPaneRig()
        try held.add(["personal"])
        var cfg = held.service.config
        cfg.port = 47_011
        cfg.portProbe = { _, _ in .ccpool(pid: 4242, impl: "python") }
        let svc = AgentPoolService(config: cfg, store: held.store, secrets: held.secrets, logger: held.log)
        XCTAssertEqual(svc.start(), .heldByAgentPool(pid: 4242))
        let heldModel = AgentPoolPaneModel(store: held.store, secrets: held.secrets, service: svc, logger: held.log,
                                        defaults: held.defaults, probeBase: held.base, vaultURL: held.vault)
        XCTAssertTrue(heldModel.proxyText.hasPrefix("Another ccpool proxy (pid 4242)"), heldModel.proxyText)
        // #1660: the button (and its accessibility label) offers the takeover; nothing is clicked here.
        XCTAssertTrue(viewStrings(heldModel).contains("Stop ccpool and start"), "\(viewStrings(heldModel).prefix(30))")
        XCTAssertFalse(viewStrings(heldModel).contains("Start proxy"))
        states.append(("python proxy holds the port", heldModel))

        let offered = try ccpoolPaneRig()
        try offered.add(["personal"])
        try FileManager.default.createDirectory(at: offered.vault.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"accounts": {"personal": {"token": "tok-p"}}}"#.utf8).write(to: offered.vault)
        offered.model.checkVault()
        XCTAssertTrue(offered.model.importVisible)
        states.append(("import offered", offered.model))

        for (name, m) in states {
            for backing in [1, 2] as [CGFloat] {
                for scale in [1.0, 0.85, 0.7] as [CGFloat] {
                    ThemeRuntime.scale = scale
                    let width = room(scale) - 2 * sz(16)
                    let (hc, win) = host(m, width: width, backing: backing)
                    defer { win.contentView = NSView() }
                    let fit = hc.sizeThatFits(in: CGSize(width: width, height: 100_000))
                    XCTAssertLessThanOrEqual(fit.width, width + 1 / win.backingScaleFactor,
                                             "\(name): wider than its room at scale \(scale), backing \(backing): \(fit.width) > \(width)")
                    XCTAssertGreaterThan(fit.height, 200, "\(name): laid out at scale \(scale)")
                }
            }
        }
    }

    // P2b-2 (was P2b-1 item 5, mutant h5): the pane as Settings mounts it, on a runtime's model, shows the
    // routing row now that the spawn path applies it; the proxy is not running, so it says why it is off.
    func testAgentPoolMountedPaneShowsTheRoutingRow() throws {
        let dir = tempDir()
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        let rt = AgentPoolRuntime(directory: dir.appendingPathComponent("ccpool"), secrets: AgentPoolMemorySecrets(), config: cfg,
                               vaultURL: dir.appendingPathComponent("old"), defaults: scratchDefaults("ccpool-mounted"),
                               probeBase: cfg.upstream, logger: AgentPoolCapturingLogger())
        try rt.store.addAccount(label: "alpha", token: "tok-alpha", secrets: rt.secrets)
        let s = viewStrings(rt.model)
        XCTAssertTrue(s.contains { $0.contains("alpha") }, "the walk saw the pane")
        XCTAssertTrue(s.contains { $0.contains(AgentPoolPane.routeTitle) }, "the routing switch is shown")
        XCTAssertTrue(s.contains { $0.contains("Agent Sessions") })
        XCTAssertTrue(s.contains { $0.contains("The proxy is not running.") }, "stopped: the row says why it is disabled")
    }

    // The token is in none of: the view tree, the published state, the log seam, any error.
    func testAgentPoolPaneTokenNeverShownStoredOrLogged() async throws {
        let r = try ccpoolPaneRig()
        let m = r.model
        let token = "tok-alpha-secret"
        m.labelDraft = "alpha"
        m.tokenDraft = token
        let add = m.addAccount()
        XCTAssertEqual(m.tokenDraft, "", "the buffer is empty right after commit")
        await add.value
        XCTAssertEqual(m.notice, "Added alpha.")
        let id = try XCTUnwrap(r.store.snapshot.accounts["alpha"]?.id)
        XCTAssertEqual(try r.secrets.token(id: id), token, "the flow really stored it")
        XCTAssertTrue(r.anthropic.get { $0.seen }.contains("Bearer \(token)"), "and probed with it")

        // Errors on the way: a duplicate, a rejected token, an empty label.
        var errors: [String] = []
        r.anthropic.set { $0.reject = ["tok-beta": 401] }
        for (label, tok) in [("alpha", "tok-dup"), ("beta", "tok-beta"), ("", "tok-gamma")] {
            m.labelDraft = label
            m.tokenDraft = tok
            await m.addAccount().value
            XCTAssertEqual(m.tokenDraft, "")
            errors.append(m.notice ?? "")
        }
        m.select("alpha")
        let strings = viewStrings(m)
        XCTAssertTrue(strings.contains { $0.contains("alpha") }, "the walk saw the pane: \(strings.prefix(20))")
        XCTAssertTrue(publishedState(m).contains("alpha"), "the published state was read")
        let texts = strings + [publishedState(m)] + r.log.lines + errors
        for t in texts { XCTAssertFalse(t.contains("tok-"), "token leaked into: \(t.prefix(300))") }
        XCTAssertFalse(r.log.lines.contains { $0.lowercased().contains("bearer") })
    }

    // Remove asks first, inline: the confirm row shows, nothing is removed until it is confirmed.
    func testAgentPoolPaneRemoveNeedsTheInlineConfirm() async throws {
        let r = try ccpoolPaneRig()
        try r.add(["alpha", "beta"])
        r.model.select("alpha")
        XCTAssertFalse(viewStrings(r.model).contains { $0.contains("Remove alpha and its Keychain item?") })
        r.model.requestRemove("alpha")
        XCTAssertTrue(viewStrings(r.model).contains { $0.contains("Remove alpha and its Keychain item?") }, "the inline confirm row")
        XCTAssertEqual(r.store.snapshot.order, ["alpha", "beta"], "nothing removed yet")
        await r.model.confirmRemove()?.value
        XCTAssertEqual(r.store.snapshot.order, ["beta"])
        XCTAssertEqual(r.secrets.count, 1)
        XCTAssertFalse(viewStrings(r.model).contains { $0.contains("Remove alpha") })
    }

    // QA #734 INFO-4: an unreadable state.json is said in one line; an add is refused before any probe.
    func testAgentPoolPaneSaysWhenTheStateCannotBeRead() async throws {
        let dir = tempDir().appendingPathComponent("ccpool")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state.json"), withIntermediateDirectories: true)
        let log = AgentPoolCapturingLogger()
        let store = AgentPoolStore(directory: dir, logger: log)
        let secrets = AgentPoolMemorySecrets()
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        let service = AgentPoolService(config: cfg, store: store, secrets: secrets, logger: log)
        let model = AgentPoolPaneModel(store: store, secrets: secrets, service: service, logger: log,
                                    defaults: scratchDefaults("ccpool-pane-unreadable"),
                                    probeBase: cfg.upstream, vaultURL: dir.appendingPathComponent("old"))
        XCTAssertEqual(model.storeProblem, AgentPoolStore.unreadableNote)
        XCTAssertTrue(viewStrings(model).contains(AgentPoolStore.unreadableNote), "one line in the Accounts card")
        model.labelDraft = "alpha"
        model.tokenDraft = "tok-alpha"
        await model.addAccount().value
        XCTAssertEqual(model.notice, AgentPoolStore.unreadableNote)
        XCTAssertEqual(secrets.count, 0)
    }

    // #1677: the share is a soft preference (the caption says so) and the stepper reads its value (n21).
    func testThresholdCaptionAndStepperValue() throws {
        let r = try ccpoolPaneRig()
        XCTAssertEqual(AgentPoolPane.thresholdCaption,
                       "Below 100 %, new sessions start on an account under this share when one is; nothing is paused.")
        XCTAssertTrue(viewStrings(r.model).contains { $0.contains(AgentPoolPane.thresholdCaption) }, "the caption is shown")
        XCTAssertFalse(viewStrings(r.model).contains { $0.contains("moves new requests to another account") }, "the old caption is gone")
        XCTAssertEqual(AgentPoolPane.thresholdValue(80), "80 percent")
        XCTAssertEqual(AgentPoolPane.thresholdValue(100), "100 percent")
    }

    func testAgentPoolPaneCopy() async throws {
        let r = try ccpoolPaneRig()
        XCTAssertTrue(AgentPoolPane.mintHint.contains("claude setup-token"))
        // #1190 INFO-6: caption() is Text(String), which shows Markdown marks as typed.
        XCTAssertFalse(AgentPoolPane.mintHint.contains("`"))
        XCTAssertTrue(AgentPoolPane.labelHint.contains("Labels are not secret"), "errata C6")
        // #1838: the footer states the spread model; the list order breaks no tie any more.
        XCTAssertTrue(AgentPoolPane.accountsFooter.contains("Each new session gets the account with the most room"))
        XCTAssertTrue(AgentPoolPane.accountsFooter.contains("other clients share one account"))
        XCTAssertFalse(AgentPoolPane.accountsFooter.contains("order"))
        XCTAssertTrue(AgentPoolPane.refreshHint.contains("one tiny request per account"))
        // QA #739 INFO-1 (B8): the order only breaks ties.
        XCTAssertFalse(AgentPoolPane.accountsFooter.contains("Tried in this order"))
        var s = viewStrings(r.model)
        // P2b-2: the spawn path applies the routing, so the row is shown, with what it reaches as built:
        // Prosper's own new sessions of claude, never a terminal's (no global routing in v1).
        XCTAssertTrue(AgentPool.routingWired)
        XCTAssertTrue(s.contains { $0.contains(AgentPoolPane.routeTitle) }, "the Agent Sessions row is shown")
        XCTAssertTrue(s.contains { $0.contains("Add an account first.") }, "no account: the row says why it is disabled")
        XCTAssertEqual(AgentPoolPane.routeScope, "New sessions started from Prosper that run claude. "
                       + "Shells, headroom, other programs and sessions started in a terminal are not routed. "
                       + "Resume interrupted is not routed.")
        XCTAssertTrue(s.contains { $0.contains(AgentPoolPane.routeScope) }, "the scope line is shown")
        // #1499: the shell-startup limit holds below dch 1.94.0 (or with no control dch); from it Resume passes --env.
        // OQ-132 (#1570): keys and tokens are kept, so the limit names only the base URL.
        let limited = AgentPoolPane.routeScope + " A resumed session is not routed if your shell startup files set ANTHROPIC_BASE_URL."
        XCTAssertEqual(AgentPoolPane.shellLimit, " A resumed session is not routed if your shell startup files set ANTHROPIC_BASE_URL.")
        XCTAssertFalse(AgentPoolPane.shellLimit.contains("API key"))
        XCTAssertEqual(AgentPoolPane.routeScope(dch: nil), limited)
        XCTAssertEqual(AgentPoolPane.routeScope(dch: [1, 93, 9]), limited)
        XCTAssertEqual(AgentPoolPane.routeScope(dch: [1, 94, 0]), AgentPoolPane.routeScope)
        XCTAssertEqual(AgentPoolPane.routeScope(dch: [1, 95, 0]), AgentPoolPane.routeScope)
        XCTAssertTrue(s.contains { $0.contains("Starts when the first account is added.") }, "the proxy row says why it is stopped")
        XCTAssertTrue(s.contains { $0.contains("ANTHROPIC_BASE_URL=") }, "terminal use, read-only text")
        XCTAssertFalse(s.contains { $0.contains("Import from ccpool") }, "no old vault: no import row")
        try FileManager.default.createDirectory(at: r.vault.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"accounts": {}}"#.utf8).write(to: r.vault)
        r.model.checkVault()
        s = viewStrings(r.model)
        XCTAssertTrue(s.contains { $0.contains("Import from ccpool") }, "shown while a vault exists")
    }
}

/// View values whose content sits behind a closure: the walk calls it.
@MainActor protocol AgentPoolViewInner { var ccpoolInner: [Any] { get } }
extension NeonSection: AgentPoolViewInner { var ccpoolInner: [Any] { [content()] } }
extension NeonRow: AgentPoolViewInner { var ccpoolInner: [Any] { [trailing()] } }
extension ForEach: AgentPoolViewInner { var ccpoolInner: [Any] { data.map { content($0) as Any } } }

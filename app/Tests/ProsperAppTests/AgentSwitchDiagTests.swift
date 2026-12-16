import AppKit
import ProsperTerminal
import ObjectiveC
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2094 step 1 (diagnosis, heavy only): where a session switch's main-thread time goes. Prints, per op, the harness's
/// split (AgentPanePerfTests.measure) and, untimed, per run: the model's objectWillChange sends, the NSView layout() and
/// real frame-size changes by class (a counting IMP over NSView's own, put back after), and the pane parts whose frame
/// changed (AgentPaneArea.probe). Two controls: a bare objectWillChange (every observer re-runs, nothing changed) and a
/// select of the row already selected (select's writes, the same values).
@MainActor
final class AgentSwitchDiagTests: XCTestCase {
    private let perf = AgentPanePerfTests()

    nonisolated(unsafe) static var layouts: [String: Int] = [:], sizes: [String: Int] = [:]
    /// #2125 r3: inclusive ms of the outermost size-changing setFrameSize per receiver class, NSControl resizes by label,
    /// intrinsicContentSize asks per class, and the terminal host's viewDidMoveToWindow (count, ms, distinct views).
    nonisolated(unsafe) static var sizeMs: [String: Double] = [:], controls: [String: Int] = [:], intrinsic: [String: Int] = [:]
    nonisolated(unsafe) static var depth = 0, hostMoves = 0, hostMoveMs = 0.0, hosts = Set<ObjectIdentifier>()

    /// Counts NSView.layout and setFrameSize (size changed only) by class while `body` runs; the IMPs are put back after.
    func counting(_ body: () throws -> Void) rethrows {
        let lm = class_getInstanceMethod(NSView.self, #selector(NSView.layout))!
        let sm = class_getInstanceMethod(NSView.self, #selector(NSView.setFrameSize(_:)))!
        let lo = method_getImplementation(lm), so = method_getImplementation(sm)
        typealias L = @convention(c) (AnyObject, Selector) -> Void
        typealias S = @convention(c) (AnyObject, Selector, NSSize) -> Void
        let lf = unsafeBitCast(lo, to: L.self), sf = unsafeBitCast(so, to: S.self)
        let lb: @convention(block) (AnyObject) -> Void = { v in
            AgentSwitchDiagTests.layouts[String(describing: type(of: v)), default: 0] += 1
            lf(v, #selector(NSView.layout))
        }
        let sb: @convention(block) (AnyObject, NSSize) -> Void = { v, s in
            let nv = v as? NSView, changed = nv.map { $0.frame.size != s } ?? false, k = String(describing: type(of: v))
            if changed { AgentSwitchDiagTests.sizes[k, default: 0] += 1 }
            if changed, let c = v as? NSControl {
                let label = c.accessibilityLabel() ?? c.toolTip ?? ""
                AgentSwitchDiagTests.controls["\(k)<\(String(describing: type(of: c.superview ?? c)))>'\(label)' \(Int(c.frame.width))->\(Int(s.width))", default: 0] += 1
            }
            let top = changed && AgentSwitchDiagTests.depth == 0
            AgentSwitchDiagTests.depth += 1
            let t = AgentPanePerfTests.ms { sf(v, #selector(NSView.setFrameSize(_:)), s) }
            AgentSwitchDiagTests.depth -= 1
            if top { AgentSwitchDiagTests.sizeMs[k, default: 0] += t }
        }
        let im = class_getInstanceMethod(NSButton.self, #selector(getter: NSView.intrinsicContentSize))!
        let io = method_getImplementation(im)
        typealias I = @convention(c) (AnyObject, Selector) -> NSSize
        let iff = unsafeBitCast(io, to: I.self)
        let ib: @convention(block) (AnyObject) -> NSSize = { v in
            AgentSwitchDiagTests.intrinsic[String(describing: type(of: v)), default: 0] += 1
            return iff(v, #selector(getter: NSView.intrinsicContentSize))
        }
        let hm = class_getInstanceMethod(AgentTerminalHostView.self, #selector(NSView.viewDidMoveToWindow))!
        let ho = method_getImplementation(hm)
        typealias H = @convention(c) (AnyObject, Selector) -> Void
        let hf = unsafeBitCast(ho, to: H.self)
        let hb: @convention(block) (AnyObject) -> Void = { v in
            AgentSwitchDiagTests.hostMoves += 1
            AgentSwitchDiagTests.hosts.insert(ObjectIdentifier(v))
            AgentSwitchDiagTests.hostMoveMs += AgentPanePerfTests.ms { hf(v, #selector(NSView.viewDidMoveToWindow)) }
        }
        method_setImplementation(lm, imp_implementationWithBlock(lb))
        method_setImplementation(sm, imp_implementationWithBlock(sb))
        method_setImplementation(im, imp_implementationWithBlock(ib))
        method_setImplementation(hm, imp_implementationWithBlock(hb))
        defer {
            method_setImplementation(lm, lo); method_setImplementation(sm, so)
            method_setImplementation(im, io); method_setImplementation(hm, ho)
        }
        try body()
    }

    /// `op` 10 times after the timed runs, with every counter; prints per-run averages.
    func census(_ name: String, _ m: AgentWindowModel, _ v: NSView, _ op: (Int) -> Void) {
        perf.measure(name, v, op)
        var sends = 0, parts: [String: Int] = [:]
        let sub = m.objectWillChange.sink { _ in sends += 1 }
        defer { sub.cancel(); AgentPaneArea.probe = nil }
        AgentPaneArea.probe = { k, _, _ in parts[k, default: 0] += 1 }
        AgentPaneArea.probeOwner.claim(v)   // #2238: set over this rig's own live window
        perf.settle(v)
        parts = [:]
        Self.layouts = [:]; Self.sizes = [:]
        Self.sizeMs = [:]; Self.controls = [:]; Self.intrinsic = [:]; Self.hostMoves = 0; Self.hostMoveMs = 0; Self.hosts = []
        var opMs = 0.0, layoutMs = 0.0, displayMs = 0.0
        counting {
            for i in 0..<10 {
                opMs += AgentPanePerfTests.ms { op(i) }
                layoutMs += AgentPanePerfTests.ms { v.layoutSubtreeIfNeeded() }
                displayMs += AgentPanePerfTests.ms { v.displayIfNeeded(); CATransaction.flush() }
                perf.settle(v)
            }
        }
        let ms = { (d: [String: Double]) in d.sorted { $0.value > $1.value }.prefix(14).map { String(format: "%@=%.3f", $0.key, $0.value / 10) }.joined(separator: " ") }
        print(String(format: "DIAG %@: counted run ms/run action %.3f layout %.3f display %.3f | outermost resize ms/run: %@", name,
                     opMs / 10, layoutMs / 10, displayMs / 10, ms(Self.sizeMs)))
        print(String(format: "DIAG %@: terminal host viewDidMoveToWindow/run %.1f ms/run %.3f distinct hosts %d", name,
                     Double(Self.hostMoves) / 10, Self.hostMoveMs / 10, Self.hosts.count))
        print("DIAG \(name): control resizes (class<superview>'label' w->w) x10: \(Self.controls.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        print("DIAG \(name): intrinsicContentSize asks/run: \(Self.intrinsic.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key)=\(Double($0.value) / 10)" }.joined(separator: " "))")
        let fmt = { (d: [String: Int]) in d.sorted { $0.value > $1.value }.prefix(14).map { "\($0.key)=\(Double($0.value) / 10)" }.joined(separator: " ") }
        print("DIAG \(name): willChange/run \(Double(sends) / 10) | layout() total/run \(Double(Self.layouts.values.reduce(0, +)) / 10): \(fmt(Self.layouts))")
        print("DIAG \(name): frame-size changes/run \(Double(Self.sizes.values.reduce(0, +)) / 10): \(fmt(Self.sizes))")
        print("DIAG \(name): pane parts moved/run: \(fmt(parts))")
    }

    /// `view` alone in its own never-shown window at `size`: a bare publish and a focus switch, timed on its host only.
    func alone<V: View>(_ name: String, _ size: CGSize, _ m: AgentWindowModel, _ shown: [AgentSidebar.RowID], _ view: V) {
        let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Themed(keepsViews: true) { view })
        host.frame = CGRect(origin: .zero, size: size)
        w.contentView = host
        defer { w.contentView = nil; w.close() }
        perf.settle(host)
        perf.measure("diag.alone \(name) willChange only", host) { _ in m.objectWillChange.send() }
        perf.measure("diag.alone \(name) focus pane", host) { i in m.select(shown[(i + 1) % shown.count]) }
        XCTAssertFalse(w.isVisible)
    }

    /// #2125 r4: the sidebar view alone on a session switch, part by part: as shipped, with the scroll to the selection
    /// off (AgentSidebarList.scrollsToSelection), the selection's two row flags flipped alone (no model publish), the
    /// bodies a switch evaluates and which of the content's Inputs a switch changes.
    func testDiagnoseSidebarSelection() throws {
        for panes in [1, 3] {
            try perf.rig(panes: panes) { m, win, _ in
                win.contentViewController = nil
                let shown = panes == 1 ? perf.ids(m) : AgentPanePerfTests.names.prefix(3).map { AgentSidebar.RowID.live(perf.key($0)) }
                let size = CGSize(width: 290, height: 900)
                let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
                w.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: Themed(keepsViews: true) { AgentSidebarView(model: m) })
                host.frame = CGRect(origin: .zero, size: size)
                w.contentView = host
                defer { w.contentView = nil; w.close(); AgentSidebarList.scrollsToSelection = true }
                perf.settle(host)
                let n = "diag.sidebar \(panes)pane"
                let next = { (i: Int) in shown[(i + 1) % shown.count] }
                perf.measure("\(n) willChange only", host) { _ in m.objectWillChange.send() }
                perf.measure("\(n) switch", host) { i in m.select(next(i)) }
                AgentSidebarList.scrollsToSelection = false
                perf.measure("\(n) switch, no scroll", host) { i in m.select(next(i)) }
                AgentSidebarList.scrollsToSelection = true
                perf.measure("\(n) row flags only", host) { i in m.rowFlags.sync(selection: next(i), inView: m.rowFlags.inView) }
                m.select(shown[0]); perf.settle(host)
                var bodies: [String: Int] = [:], scrolls = 0
                AgentSidebarContent.bodyProbe = { bodies[$0, default: 0] += 1 }
                AgentSidebarList.bodyProbe = { bodies["list", default: 0] += 1 }
                AgentSidebarRowSlot.bodyProbe = { _ in bodies["row slot", default: 0] += 1 }
                AgentSidebarList.scrollProbe = { _ in scrolls += 1 }
                defer { AgentSidebarContent.bodyProbe = nil; AgentSidebarList.bodyProbe = nil; AgentSidebarRowSlot.bodyProbe = nil; AgentSidebarList.scrollProbe = nil }
                var changed: [String: Int] = [:]
                for i in 0..<10 {
                    let a = AgentSidebarContent.Inputs(m, show: m.store?.details ?? .all)
                    m.select(next(i)); host.layoutSubtreeIfNeeded(); perf.settle(host)
                    let b = AgentSidebarContent.Inputs(m, show: m.store?.details ?? .all)
                    for (k, d) in [("title", a.title != b.title), ("alwaysAllow", a.askingAlwaysAllow != b.askingAlwaysAllow),
                                   ("newGroup", a.newGroup != b.newGroup), ("mode", a.mode != b.mode),
                                   ("list.sections", a.list.sections != b.list.sections), ("list.numbers", a.list.numbers != b.list.numbers),
                                   ("list.layoutRows", a.list.layoutRows != b.list.layoutRows), ("list.collapsed", a.list.collapsed != b.list.collapsed),
                                   ("list.groupColors", a.list.groupColors != b.list.groupColors)] where d { changed[k, default: 0] += 1 }
                }
                print("DIAG \(n) switch x10: bodies \(bodies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) scrolls \(scrolls) | Inputs changed: \(changed.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
                XCTAssertFalse(w.isVisible)
            }
        }
    }

    /// #2131 r1: each switch in a loop of `seconds` wall time for an outside sampler (/usr/bin/sample on this xctest pid):
    /// the op, the layout, the display with its flush and a zero-length run loop pass, back to back, no settle (so the
    /// samples hold the switch, not idle). A marker line "SAMPLE-MARK start|end <name> pid <pid> wall <epoch s>" goes to
    /// stderr and, when PROSPER_SAMPLE_MARKS names a file, is appended there too (the ticket script waits on it).
    /// PROSPER_SAMPLE_SECONDS sets the loop's length (1...120 s, else 10): sample attaches ~10 s after it starts.
    func sampleLoop(_ name: String, _ v: NSView, _ op: (Int) -> Void) {
        let env = ProcessInfo.processInfo.environment
        let seconds = Double(env["PROSPER_SAMPLE_SECONDS"] ?? "").flatMap { (1...120).contains($0) ? $0 : nil } ?? 10
        let mark = { (what: String) in
            let line = String(format: "SAMPLE-MARK %@ %@ pid %d wall %.3f\n", what, name, getpid(), Date().timeIntervalSince1970)
            FileHandle.standardError.write(Data(line.utf8))
            if let p = env["PROSPER_SAMPLE_MARKS"], let h = FileHandle(forWritingAtPath: p) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
            }
        }
        perf.settle(v)
        mark("start")
        let end = Date().addingTimeInterval(seconds)
        var n = 0, a = 0.0, l = 0.0, d = 0.0, t = 0.0
        while Date() < end {
            a += AgentPanePerfTests.ms { op(n) }
            l += AgentPanePerfTests.ms { v.layoutSubtreeIfNeeded() }
            d += AgentPanePerfTests.ms { v.displayIfNeeded(); CATransaction.flush() }
            t += AgentPanePerfTests.ms { RunLoop.current.run(until: Date()); v.layoutSubtreeIfNeeded(); v.displayIfNeeded(); CATransaction.flush() }
            n += 1
        }
        mark("end")
        let k = Double(max(n, 1))
        print(String(format: "SAMPLE-LOOP %@: %d switches, mean ms action %.3f layout %.3f display %.3f tail %.3f total %.3f",
                     name, n, a / k, l / k, d / k, t / k, (a + l + d + t) / k))
        XCTAssertGreaterThan(n, 0)
    }

    /// #2131 r1 (heavy only, run by the sampling ticket): the 1-pane click switch, then the 3-pane focus switch, each in a
    /// sampleLoop. Run alone: `--filter AgentSwitchDiagTests/testSampleSwitchLoops`.
    func testSampleSwitchLoops() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["PROSPER_SAMPLE_MARKS"] == nil,
                      "a sampling diagnostic (2 x 10 s busy loops): runs only when PROSPER_SAMPLE_MARKS names the sampler's marker file")
        try perf.rig(panes: 1) { m, _, v in
            let ids = perf.ids(m)
            sampleLoop("1pane-click", v) { i in m.select(ids[(i + 1) % ids.count]) }
            sampleLoop("1pane-warm", v) { i in m.select(ids[(i + 1) % 4]) }   // #2135: within shown + 3 kept
        }
        try perf.rig(panes: 3) { m, _, v in
            let shown = AgentPanePerfTests.names.prefix(3).map { AgentSidebar.RowID.live(perf.key($0)) }
            sampleLoop("3pane-focus", v) { i in m.select(shown[(i + 1) % 3]) }
            XCTAssertEqual(m.layout.panes.count, 3, "a shown session focuses its pane, no park")
        }
    }

    func testDiagnoseSwitch() throws {
        try perf.rig(panes: 1) { m, _, v in
            let ids = perf.ids(m)
            census("diag.1pane willChange only", m, v) { _ in m.objectWillChange.send() }
            census("diag.1pane select same row", m, v) { _ in m.select(m.selection) }
            census("diag.1pane switch click", m, v) { i in m.select(ids[(i + 1) % ids.count]) }
            // #2125 r3 (a)+(c): a fresh host view (the marks view inside it) into a slot of the pane's size vs two hosts
            // already at that size swapped, each in its own never-shown window, timed with its layout and display.
            @MainActor func slots(_ n: NSView) -> [AgentTerminalHostSlot] { (n as? AgentTerminalHostSlot).map { [$0] } ?? n.subviews.flatMap(slots) }
            let size = slots(v).first?.bounds.size ?? CGSize(width: 1309, height: 840)
            let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
            w.isReleasedWhenClosed = false
            let slot = AgentTerminalHostSlot(frame: CGRect(origin: .zero, size: size))
            w.contentView = slot
            defer { w.contentView = nil; w.close() }
            let pair = [AgentTerminalHostView.make(frame: .zero), AgentTerminalHostView.make(frame: .zero)]
            for h in pair { slot.hold(h) }
            @MainActor func time(_ name: String, _ host: (Int) -> AgentTerminalHostView) {
                let t = (0..<40).map { i in AgentPanePerfTests.ms { slot.hold(host(i)); slot.layoutSubtreeIfNeeded(); slot.displayIfNeeded(); CATransaction.flush() } }
                print(String(format: "DIAG slot %@ (%.0fx%.0f) p50 %.3f p95 %.3f ms", name, size.width, size.height,
                             AgentPanePerfTests.Samples.pct(t, 0.5), AgentPanePerfTests.Samples.pct(t, 0.95)))
            }
            time("fresh host into the slot") { _ in AgentTerminalHostView.make(frame: .zero) }
            time("sized host swapped back") { i in pair[i % 2] }
            XCTAssertFalse(w.isVisible)
        }
        try perf.rig(panes: 3) { m, _, v in
            let shown = AgentPanePerfTests.names.prefix(3).map { AgentSidebar.RowID.live(perf.key($0)) }
            census("diag.3pane willChange only", m, v) { _ in m.objectWillChange.send() }
            census("diag.3pane select same row", m, v) { _ in m.select(m.selection) }
            census("diag.3pane focus pane", m, v) { i in m.select(shown[(i + 1) % 3]) }
        }
        // Each subtree alone in its own never-shown window (the main window's content dropped first, so a terminal view is
        // held by one slot only): a bare publish and a focus switch, per subtree.
        try perf.rig(panes: 3) { m, win, _ in
            win.contentViewController = nil
            let shown = AgentPanePerfTests.names.prefix(3).map { AgentSidebar.RowID.live(perf.key($0)) }
            alone("root", CGSize(width: 1600, height: 900), m, shown, AgentWindowRootView(model: m))
            alone("sidebar column", CGSize(width: 290, height: 900), m, shown, AgentSidebarColumn(model: m, width: m.sidebarWidth))
            alone("sidebar view", CGSize(width: 290, height: 900), m, shown, AgentSidebarView(model: m))
            alone("sidebar title row", CGSize(width: 290, height: 60), m, shown, AgentSidebarTitleRow(model: m))
            alone("pane area", CGSize(width: 1309, height: 900), m, shown, AgentPaneArea(model: m))
            // The model helpers the bodies call on every publish, timed bare (our Swift, not SwiftUI's diff).
            let panes = m.layout.order
            let t = (0..<200).map { _ in AgentPanePerfTests.ms {
                _ = m.drawnItems; _ = m.numbers; _ = m.layoutRows; _ = m.inViewRows; _ = m.selectedRow
            } }
            let u = (0..<200).map { _ in AgentPanePerfTests.ms {
                for p in panes {
                    _ = AgentWindowControls.paneMenu(m, pane: p); _ = AgentWindowControls.swapMenu(m, pane: p)
                    _ = m.paneDragToken(p)
                }
                _ = AgentsNSWindow.xrayItem(m)
            } }
            print(String(format: "DIAG helpers: sidebar (drawnItems, numbers, layoutRows, inViewRows, selectedRow) p50 %.3f ms; pane menus x%d p50 %.3f ms",
                         AgentPanePerfTests.Samples.pct(t, 0.5), panes.count, AgentPanePerfTests.Samples.pct(u, 0.5)))
        }
    }
}

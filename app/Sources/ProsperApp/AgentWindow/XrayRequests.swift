import AppKit
import ProsperDCH
import ProsperEngineKernel
import Foundation
import os

// #1561 (Phase H, X-R b): the warm `dch --xray host:name --requests --json` connection (dch README v1.99.0:1278-1323,
// dch.1 :2567). A remote pane's --json, --ref, --chapter and --clear reads go to the host as NDJSON requests on one
// child, one at a time, instead of one dch per read. --tasks, --memory and the follow stay cold spawns: dch takes
// only the request forms there. #1611: --search (with --scope) is one since dch 1.110.0 (#501), sent warm from there on.
// #2388 (dch #847, 1.274.0; README v1.277.0:1522-1565): a LOCAL target's read forms go to one resident
// `dch --xray --requests --json` reader per window and socket dir (XrayLocalReader): no session in the dial, the session
// is argv[0] of each ask, up to 8 asks at once, answers out of order (routed by req). Below 1.274.0, a failed dial, a
// ready line that is not local:true, an ask refused or lost: the cold one-shot, as before.
// #2695 (phase 5c3): the child port, XrayRequestLine, XrayLocalReader, XrayRequestProcess and the request forms are
// ProsperDCH's (ProsperDCH/Xray/XrayRequestReaders.swift). This router stays: it is @MainActor, reads XrayTarget and
// XrayPanels (probed, shimmed, stdin, fresh) and watches the Agents window (NSWindow, AgentsNSWindow).

/// The window's warm connections, one per remote target ("host:name": dch's form binds the name, so per (window,
/// host) is per (window, host:name)). Owned by XrayPanels (one Agents window), closed on its hide or close.
@MainActor
final class XrayRequests: NSObject {
    typealias Spawn = XrayRequestSpawn

    /// nil: no warm connection, every read is cold (under XCTest, so no row runs a process; rows put a fake here).
    var spawn: Spawn? = NSClassFromString("XCTestCase") == nil ? XrayRequests.process : nil
    nonisolated static let process: Spawn = { path, args, env in XrayRequestProcess.start(path, args, env) }
    /// #2496: a dch shim is set (XrayPanels.shimmed); rows set it.
    var shimmed: @MainActor () -> Bool = { XrayPanels.shimmed() }
    private(set) var lines: [XrayTarget: XrayRequestLine] = [:]   // #3281: by host and name, never the one word
    /// #2388: the window's local readers, by socket dir (the dial's env names it; one dir in practice, so one reader).
    private(set) var locals: [String: XrayLocalReader] = [:]
    /// #3298: behind the socket dir, the slot of the reader for names with ":" (no path has a NUL).
    static let hereSlot = "\u{0}here"
    /// #2388: the local dch that takes `--xray --requests --json` with no session (dch #847). #2695: XrayRequestForms'.
    nonisolated static let localDch = XrayRequestForms.localDch
    /// #2391 (dch #886, 1.280.0): the local dch whose reader marks a kept answer "kept_ms". #2695: XrayRequestForms'.
    nonisolated static let keptDch = XrayRequestForms.keptDch

    /// #2388: a local target's reads may go to the local reader: a spawn (not XCTest with no fake) and the probed dch
    /// at localDch or later.
    func localOn(_ target: XrayTarget) -> Bool {
        target.dir != nil && spawn != nil && XrayPanels.probed.map { DchCommand.isAtLeast($0.version, Self.localDch) } == true
    }

    /// No spawn: `cold`. A local target (dir set): its read forms through the window's local reader when localOn, else
    /// `cold` (#2388). A remote one: a Run that sends the request forms through the target's connection, dialled on its
    /// first request. Any other form, bound stdin (remote), a dial that failed or `busy`: `cold`.
    func run(for target: XrayTarget, cold: @escaping XrayPanels.Run) -> XrayPanels.Run {
        // #2496: a dch shim has no request line or local reader (dch's own protocols): every read is cold, in its xray form
        guard let spawn, !shimmed() else { return cold }
        if let dir = target.dir {
            guard localOn(target) else { return cold }
            // #3298: the reader keeps the env of its first ask, so names with ":" (DchHere) have one of their own
            let name = target.name, slot = DchHere.needs([name]) ? dir + Self.hereSlot : dir
            let reader = locals[slot] ?? XrayLocalReader(spawn: spawn)
            locals[slot] = reader
            let marks = XrayPanels.probed.map { DchCommand.isAtLeast($0.version, Self.keptDch) } == true   // #2391
            return { path, args, env in
                guard let argv = XrayRequests.localForm(args, name: name, stdin: XrayPanels.stdin.get()),
                      let r = await reader.ask(path, argv, env) else { return await cold(path, args, env) }
                // #2391: an answer with no kept_ms from a dch that marks kept ones is fresh: told to the caller's box
                if marks, !r.kept { XrayPanels.fresh.get()?.withLock { $0 = true } }
                return (r.status, r.out)
            }
        }
        let line = lines[target] ?? XrayRequestLine(name: target.name, spawn: spawn)
        lines[target] = line
        let name = target.name, search = XraySearch.scoped(XrayPanels.probed?.version)   // #1611: dch 1.110.0 takes --search
        let since = XrayRecap.supported(XrayPanels.probed?.version)   // #1625: dch 1.113.0 takes --since
        return { path, args, env in
            guard XrayPanels.stdin.get() == nil, let argv = XrayRequests.form(args, name: name, search: search, since: since),
                  let r = await line.request(path, argv, env, head: XrayTarget.split(args)?.head) else { return await cold(path, args, env) }
            return r
        }
    }

    /// dch's request forms (XrayRequestForms.form, ProsperDCH's since #2695): nil for anything that runs cold.
    nonisolated static func form(_ args: [String], name: String, search: Bool = false, since: Bool = false) -> [String]? {
        XrayRequestForms.form(args, name: name, search: search, since: since)
    }

    /// #2388: a local target's reader run with no cold fallback (a cold answer reads -1), for the snapshot asked beside
    /// a follow (XrayPanelModel.readBoth); nil when the local reader is off for it.
    func warmOnly(for target: XrayTarget) -> XrayPanels.Run? {
        localOn(target) ? run(for: target, cold: { _, _, _ in (-1, Data()) }) : nil
    }

    /// #2388: the local reader's ask forms (XrayRequestForms, ProsperDCH's since #2695).
    nonisolated static let localForms = XrayRequestForms.localForms
    nonisolated static func localForm(_ args: [String], name: String, stdin: Data? = nil) -> [String]? {
        XrayRequestForms.localForm(args, name: name, stdin: stdin)
    }

    /// #2519: an ask's perf op, "xray.ask.<kind>" (XrayRequestForms.askOp, ProsperDCH's since #2695).
    nonisolated static func askOp(_ flag: String?) -> StaticString { XrayRequestForms.askOp(flag) }

    /// Hide: every child gets stdin EOF (a running request ends cancelled); the next request dials again.
    /// #2388: the local readers too (their running asks answer, then dch exits).
    func closeAll() {
        for l in lines.values { Task { await l.close() } }
        for r in locals.values { Task { await r.close() } }
    }

    /// Close: as hide, and the connections go.
    func windowClosed() {
        closeAll()
        lines = [:]
        locals = [:]
    }

    /// The Agents window's hide (not visible: miniaturized, covered, another Space, the app hidden) and close.
    func observe(_ center: NotificationCenter) {
        center.addObserver(self, selector: #selector(occlusionChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        center.addObserver(self, selector: #selector(willClose(_:)), name: NSWindow.willCloseNotification, object: nil)
    }

    @objc private func occlusionChanged(_ n: Notification) {
        guard let w = n.object as? AgentsNSWindow, !w.occlusionState.contains(.visible) else { return }
        closeAll()
    }

    @objc private func willClose(_ n: Notification) {
        guard n.object is AgentsNSWindow else { return }
        windowClosed()
    }
}

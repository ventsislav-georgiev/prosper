import ProsperExtensions
import AppKit
import Foundation
import os
import SwiftUI
import ProsperShortcuts

// #2619 (docs/extension-api-v2.md section 8, phase 2a): Lua live panels. An extension declares
// `[[contributes.views]] kind = "panel"` and owns one window per such view: host.panel.open / update / close push
// v1 trees (list, detail, grid) and, since #2621, boards and panel node kinds (ExtensionPanelNodes.swift) into it,
// row and button actions come back as the `panel.action` event, a close by the person as `panel.closed`, and an optional manifest hotkey toggles it. ExtensionPanels holds the state and every
// rule; the window itself is behind ExtensionPanelPresenting, so no row ever puts one on screen.

// MARK: - Manifest fields

/// #2619: where a panel opens. `top` drops down at the top centre of the active screen (Quake style); `center`
/// restores the saved frame, or centres the panel on the active screen.
enum ExtensionPanelAnchor: String, Sendable, Equatable {
    case top, center
}

extension ViewContribution {
    /// The smallest panel, in points; a smaller declared size is raised to it.
    static let panelMinSize = CGSize(width: 320, height: 240)
    /// A panel with no `size` (or one that is not "WxH").
    static let panelDefaultSize = CGSize(width: 480, height: 360)
    /// A side longer than this is not a size anyone means; it is read as malformed.
    static let panelMaxSide = 10_000

    /// "640x420" (or "640X420", spaces around the parts allowed) as whole points; nil when it is not two positive
    /// whole numbers of at most five digits each. Checked before `Int(`: only ASCII digits reach it.
    static func parsePanelSize(_ text: String) -> (width: Int, height: Int)? {
        let parts = text.lowercased().split(separator: "x", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }
        var sides: [Int] = []
        for p in parts {
            guard (1...5).contains(p.count), p.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(p),
                  n > 0, n <= panelMaxSide else { return nil }
            sides.append(n)
        }
        guard let w = sides.first, let h = sides.last else { return nil }
        return (w, h)
    }

    /// The size the panel opens at before the person resizes it: `size` raised to the minimum, or the default.
    var panelSize: CGSize {
        guard let size, let p = Self.parsePanelSize(size) else { return Self.panelDefaultSize }
        return CGSize(width: max(CGFloat(p.width), Self.panelMinSize.width),
                      height: max(CGFloat(p.height), Self.panelMinSize.height))
    }

    /// `anchor`, or center when absent or not one of the two.
    var panelAnchor: ExtensionPanelAnchor {
        anchor.flatMap { ExtensionPanelAnchor(rawValue: $0.lowercased()) } ?? .center
    }

    /// The declared hotkey when it parses and holds a modifier (a bare key is never registered); nil otherwise.
    var panelHotkey: KeyCombo? {
        guard let hotkey, let combo = KeyCombo.parse(hotkey), combo.carbonModifiers != 0 else { return nil }
        return combo
    }

    /// One load-log line per panel field that was ignored or corrected.
    var panelWarnings: [String] {
        var out = unreadable.map { "view \(id): \($0) must be a string; ignored" }
        if let size {
            if let p = Self.parsePanelSize(size) {
                if CGFloat(p.width) < Self.panelMinSize.width || CGFloat(p.height) < Self.panelMinSize.height {
                    out.append("view \(id): size \"\(size)\" is below 320x240; raised to \(Int(panelSize.width))x\(Int(panelSize.height))")
                }
            } else {
                out.append("view \(id): size \"\(size)\" is not WxH; 480x360 used")
            }
        }
        if let anchor, ExtensionPanelAnchor(rawValue: anchor.lowercased()) == nil {
            out.append("view \(id): anchor \"\(anchor)\" is not top or center; center used")
        }
        if let hotkey, panelHotkey == nil {
            out.append("view \(id): hotkey \"\(hotkey)\" is not a key combination with a modifier; no hotkey")
        }
        return out
    }
}

extension Contributes {
    /// #2619: one load-log line per view that is not wired yet (sidebar, overlay) and per panel field that was
    /// ignored or corrected. menu-bar views are left as they were (no line). #2687: here, beside `panelWarnings`,
    /// since the manifest moved to ProsperExtensions and a panel's warnings read its hotkey.
    var viewWarnings: [String] {
        allViews.flatMap { v -> [String] in
            switch v.kind {
            case .sidebar, .overlay: return ["view \(v.id): kind \"\(v.kind.rawValue)\" is not supported yet; the view does nothing"]
            case .panel: return v.panelWarnings
            case .menuBar: return []
            }
        }
    }
}

// MARK: - Identity, frames, geometry

/// #2619: one panel: the extension and its view id.
struct ExtensionPanelKey: Hashable, Sendable {
    let extensionID: String
    let viewID: String
}

/// #2619: each panel's last frame, per extension and view, in the app's own defaults suite (`Preferences.defaults`;
/// rows pass a scratch suite). Stored as NSStringFromRect.
struct ExtensionPanelFrames {
    let defaults: UserDefaults

    static let keyPrefix = "extensionPanelFrame."

    /// The defaults key of one panel's frame. The extension id and the view id are joined by "/", which no
    /// reverse-DNS extension id holds, so two panels never share a key.
    static func key(_ panel: ExtensionPanelKey) -> String { keyPrefix + panel.extensionID + "/" + panel.viewID }

    /// The saved frame; nil when none is saved, or the stored value is not a finite rect with a positive size.
    func load(_ panel: ExtensionPanelKey) -> NSRect? {
        guard let text = defaults.string(forKey: Self.key(panel)) else { return nil }
        let r = NSRectFromString(text)
        guard r.origin.x.isFinite, r.origin.y.isFinite, r.width.isFinite, r.height.isFinite,
              r.width > 0, r.height > 0 else { return nil }
        return r
    }

    func save(_ panel: ExtensionPanelKey, _ frame: NSRect) {
        defaults.set(NSStringFromRect(frame), forKey: Self.key(panel))
    }
}

/// #2619: where a panel window goes when it is shown from closed. Pure: the screens are handed in.
enum ExtensionPanelGeometry {
    /// `size`: the manifest size; `saved`: the last frame of this panel, if any; `active`: the visible frame of the
    /// active screen; `screens`: every screen's visible frame. The size is the saved one (else the manifest's), never
    /// below the minimum and never larger than the active screen. `top` sits at the top centre of the active screen.
    /// `center` keeps the saved origin while the panel's title row there is still on some screen (#2897: not just any part
    /// of the frame, which a screen that is gone or a cut to this one's size can leave), else centres on the active one.
    static func frame(size: CGSize, anchor: ExtensionPanelAnchor, saved: NSRect?, active: NSRect,
                      screens: [NSRect]) -> NSRect {
        let want = saved?.size ?? size
        let w = min(max(want.width, ViewContribution.panelMinSize.width), max(active.width, ViewContribution.panelMinSize.width))
        let h = min(max(want.height, ViewContribution.panelMinSize.height), max(active.height, ViewContribution.panelMinSize.height))
        switch anchor {
        case .top:
            return NSRect(x: (active.midX - w / 2).rounded(), y: active.maxY - h, width: w, height: h)
        case .center:
            if let saved {
                let kept = NSRect(x: saved.origin.x, y: saved.origin.y, width: w, height: h)
                let title = NSRect(x: kept.minX, y: kept.maxY - 28, width: w, height: 28)
                if screens.contains(where: { $0.intersects(title) }) { return kept }
            }
            return NSRect(x: (active.midX - w / 2).rounded(), y: (active.midY - h / 2).rounded(), width: w, height: h)
        }
    }
}

// MARK: - Presenter seam

/// #2619: the windows, behind a seam: rows hand ExtensionPanels a recording fake, so no test shows a window,
/// orders one front or makes one key. The live one is LiveExtensionPanelPresenter.
@MainActor
protocol ExtensionPanelPresenting: AnyObject {
    /// Show `key`'s window with `node`, creating it on first use. `frame` nil keeps the window where it is (it is
    /// already up). `activate`: a person asked for it (a command, the hotkey): activate Prosper and make the panel
    /// key; false: order it in without activating Prosper or taking the keys.
    func show(_ key: ExtensionPanelKey, title: String, node: ExtensionPanelTree, frame: NSRect?, activate: Bool)
    /// Replace the tree of `key`'s window, which is up.
    func render(_ key: ExtensionPanelKey, node: ExtensionPanelTree)
    /// Close `key`'s window without telling the extension (host.panel.close, disable, uninstall).
    func hide(_ key: ExtensionPanelKey)
    /// True while `key`'s window is the key window (the hotkey then hides it).
    func isFocused(_ key: ExtensionPanelKey) -> Bool
}

// MARK: - The panels

/// #2619: every extension panel's state and rules, on the main actor. The services' host.panel.* calls land here
/// (main-bridged); the presenter reports actions, closes and frame changes back.
@MainActor
final class ExtensionPanels {
    static let shared = ExtensionPanels()

    /// host.panel.update applies at most this often per panel; the latest tree in between wins.
    static let minUpdateInterval: TimeInterval = 0.1
    static let actionEvent = "panel.action"
    static let closedEvent = "panel.closed"

    /// The view `viewID` of the live extension `extensionID`, or nil (no such live extension or view). AppDelegate
    /// wires the registry; unwired, every call answers "unknown view".
    var view: @MainActor (_ extensionID: String, _ viewID: String) -> ViewContribution? = { _, _ in nil }
    /// Hands `event` with its JSON payload to the extension's `[[contributes.events]]` handlers (the v1 event path,
    /// ExtensionRegistry.deliverPanelEvent). AppDelegate wires it.
    var emit: @MainActor (_ extensionID: String, _ event: String, _ payloadJSON: String) -> Void = { _, _, _ in }
    /// True while the extension is loaded and live (reconcile sends panel.closed only then). AppDelegate wires the
    /// registry.
    var isLoaded: @MainActor (_ extensionID: String) -> Bool = { _ in false }
    /// #2621: one line to the extension's log (a tree the limits cut). The live one is the extensions' os_log
    /// category, the line prefixed with the extension id as host.log's are; rows pass a recorder.
    var log: @MainActor (_ extensionID: String, _ line: String) -> Void = { ext, line in
        ExtensionPanels.extensionLog.warning("\(ext, privacy: .public): \(line, privacy: .public)")
    }
    static let extensionLog = Logger(subsystem: "com.prosper.app", category: "extension")
    /// nil (headless, before wiring): the state still changes, nothing is shown.
    var presenter: ExtensionPanelPresenting?
    /// The visible frames: the active screen's and every screen's; nil when there is no screen.
    var screens: @MainActor () -> (active: NSRect, all: [NSRect])? = ExtensionPanels.liveScreens

    private let now: @MainActor () -> TimeInterval
    private let schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let frames: ExtensionPanelFrames

    private struct State {
        var open: Bool
        var tree: ExtensionPanelTree
        var lastShown: TimeInterval
        var pending: ExtensionPanelTree?
        var flushScheduled: Bool
    }
    private var states: [ExtensionPanelKey: State] = [:]

    /// `now` and `schedule` are the coalescing clock (rows pass a fake one); `defaults` holds the frames.
    init(defaults: UserDefaults = Preferences.defaults,
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         schedule: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, f in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { f() } }
         }) {
        self.frames = ExtensionPanelFrames(defaults: defaults)
        self.now = now
        self.schedule = schedule
    }

    /// True while `key`'s panel is open.
    func isOpen(_ key: ExtensionPanelKey) -> Bool { states[key]?.open == true }

    /// The tree `key`'s panel shows (or last showed); nil when it never opened or its extension went off.
    func tree(_ key: ExtensionPanelKey) -> ExtensionPanelTree? { states[key]?.tree }

    // MARK: host.panel.*

    /// The roots a panel takes: v1's list, detail and grid (#2619) and the board (#2621), with the panel node kinds
    /// inside them. nil for anything else, or a tree with an unknown kind, a missing field or a bad token.
    static func decodeTree(_ json: String) -> ExtensionPanelTree? { ExtensionPanelTree.decode(json: json)?.tree }

    static let badTree = "panel tree must be a list, detail, grid or board view of known node kinds and fields"

    /// #2621: the tree to show, or nil after logging nothing (a bad tree is the call's error, not a log line). A tree
    /// the limits cut writes one line to the extension's log.
    private func decodeLogged(_ json: String, _ key: ExtensionPanelKey) -> ExtensionPanelTree? {
        guard let decoded = ExtensionPanelTree.decode(json: json) else { return nil }
        if let cut = decoded.cut { log(key.extensionID, "panel \(key.viewID): \(cut)") }
        return decoded.tree
    }

    /// The view when `viewID` names a panel of `extensionID`, else the error host.panel.* returns.
    private func panelView(_ extensionID: String, _ viewID: String) -> Result<ViewContribution, PanelError> {
        guard let v = view(extensionID, viewID) else { return .failure(PanelError("unknown view \"\(viewID)\"")) }
        guard v.kind == .panel else { return .failure(PanelError("view \"\(viewID)\" is not a panel")) }
        return .success(v)
    }

    struct PanelError: Error { let message: String; init(_ m: String) { message = m } }

    /// host.panel.open: show `viewID`'s window with the tree (or raise it, with the tree replaced). nil on success,
    /// else the error. `activate`: the call comes from a person's action (ExtensionHost decides) and did not opt out.
    func open(extensionID: String, viewID: String, nodeJSON: String, activate: Bool) -> String? {
        let v: ViewContribution
        switch panelView(extensionID, viewID) {
        case .failure(let e): return e.message
        case .success(let found): v = found
        }
        let key = ExtensionPanelKey(extensionID: extensionID, viewID: viewID)
        guard let node = decodeLogged(nodeJSON, key) else { return Self.badTree }
        let wasOpen = isOpen(key)
        states[key] = State(open: true, tree: node, lastShown: now(), pending: nil,
                            flushScheduled: states[key]?.flushScheduled ?? false)
        presenter?.show(key, title: v.title, node: node, frame: wasOpen ? nil : frame(for: v, key), activate: activate)
        return nil
    }

    /// host.panel.update: replace the tree of an open panel, at most once per `minUpdateInterval` (the latest tree in
    /// a burst is the one shown). A closed panel ignores it. nil on success (applied, queued or ignored), else the error.
    func update(extensionID: String, viewID: String, nodeJSON: String) -> String? {
        if case .failure(let e) = panelView(extensionID, viewID) { return e.message }
        let key = ExtensionPanelKey(extensionID: extensionID, viewID: viewID)
        guard let node = decodeLogged(nodeJSON, key) else { return Self.badTree }
        guard var s = states[key], s.open else { return nil }
        let t = now()
        if !s.flushScheduled, t - s.lastShown >= Self.minUpdateInterval {
            s.tree = node
            s.lastShown = t
            states[key] = s
            presenter?.render(key, node: node)
            return nil
        }
        s.pending = node
        if !s.flushScheduled {
            s.flushScheduled = true
            schedule(max(0, s.lastShown + Self.minUpdateInterval - t)) { [weak self] in self?.flush(key) }
        }
        states[key] = s
        return nil
    }

    /// The scheduled end of a burst: the latest queued tree, if one is still queued (a close drops it).
    private func flush(_ key: ExtensionPanelKey) {
        guard var s = states[key] else { return }
        s.flushScheduled = false
        let next = s.pending
        s.pending = nil
        guard let next else { states[key] = s; return }   // closed since: markClosed dropped it
        s.tree = next
        s.lastShown = now()
        states[key] = s
        presenter?.render(key, node: next)
    }

    /// host.panel.close: close the panel without a `panel.closed` event (the extension asked). An unknown or closed
    /// one is ignored.
    func close(extensionID: String, viewID: String) {
        let key = ExtensionPanelKey(extensionID: extensionID, viewID: viewID)
        guard markClosed(key) else { return }
        presenter?.hide(key)
    }

    /// Open -> closed, dropping a queued tree; false when it was not open. Before any hide, so the window's own
    /// close notification finds it closed and reports nothing.
    private func markClosed(_ key: ExtensionPanelKey) -> Bool {
        guard var s = states[key], s.open else { return false }
        s.open = false
        s.pending = nil
        states[key] = s
        return true
    }

    // MARK: The person

    /// The manifest hotkey: closed, the panel shows (the last tree, or a placeholder until the extension's next
    /// update) and takes the keys; up but not key, it is raised; key, it closes as a close by the person does.
    func toggle(extensionID: String, viewID: String) {
        guard case .success(let v) = panelView(extensionID, viewID) else { return }
        let key = ExtensionPanelKey(extensionID: extensionID, viewID: viewID)
        if let s = states[key], s.open {
            if presenter?.isFocused(key) == true {
                guard markClosed(key) else { return }
                presenter?.hide(key)
                emitClosed(key)
            } else {
                presenter?.show(key, title: v.title, node: s.tree, frame: nil, activate: true)
            }
            return
        }
        let tree = states[key]?.tree ?? Self.placeholder(v)
        states[key] = State(open: true, tree: tree, lastShown: now(), pending: nil,
                            flushScheduled: states[key]?.flushScheduled ?? false)
        presenter?.show(key, title: v.title, node: tree, frame: frame(for: v, key), activate: true)
    }

    /// What a panel shows when the hotkey opens it before the extension ever filled it.
    static func placeholder(_ v: ViewContribution) -> ExtensionPanelTree {
        .view(.spinner(v.title, subtitle: "Waiting for the extension"))
    }

    /// The presenter's report: the person closed the window (close button, Esc, Cmd-W). Fires `panel.closed` once;
    /// a window the host closed itself is already marked closed and reports nothing.
    func userClosed(_ key: ExtensionPanelKey) {
        guard markClosed(key) else { return }
        emitClosed(key)
    }

    /// The presenter's report: a row or button action in an open panel. Fires `panel.action {view, action, value?}`.
    func action(_ key: ExtensionPanelKey, id: String, value: String?) {
        guard isOpen(key) else { return }
        var payload: [String: String] = ["view": key.viewID, "action": id]
        if let value { payload["value"] = value }
        emit(key.extensionID, Self.actionEvent, Self.json(payload))
    }

    /// The presenter's report: the person moved or resized the window.
    func frameChanged(_ key: ExtensionPanelKey, _ frame: NSRect) {
        guard isOpen(key) else { return }
        frames.save(key, frame)
    }

    private func emitClosed(_ key: ExtensionPanelKey) {
        emit(key.extensionID, Self.closedEvent, Self.json(["view": key.viewID]))
    }

    static func json(_ payload: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    // MARK: Lifecycle

    /// Disable, untrust or uninstall: every panel of the extension closes with no event, and its trees are dropped.
    /// A reload (reinstall, reset, rescan) does not come here: the window stays and shows the next update.
    func closeAll(extensionID: String) {
        for key in states.keys.filter({ $0.extensionID == extensionID }) {
            let wasOpen = markClosed(key)
            states[key] = nil
            if wasOpen { presenter?.hide(key) }
        }
    }

    /// After a rescan: an open panel whose view is gone, or is no longer a panel, closes. `panel.closed` goes out when
    /// the extension is still loaded (`isLoaded`); a removed extension gets nothing.
    func reconcile() {
        for key in states.filter({ $0.value.open }).map(\.key) {
            if let v = view(key.extensionID, key.viewID), v.kind == .panel { continue }
            guard markClosed(key) else { continue }
            presenter?.hide(key)
            if isLoaded(key.extensionID) { emitClosed(key) }
        }
    }

    // MARK: Frames

    private func frame(for v: ViewContribution, _ key: ExtensionPanelKey) -> NSRect? {
        guard let s = screens() else { return nil }
        return ExtensionPanelGeometry.frame(size: v.panelSize, anchor: v.panelAnchor, saved: frames.load(key),
                                            active: s.active, screens: s.all)
    }

    /// The screen under the pointer (the one the person is on), else the main one.
    static func liveScreens() -> (active: NSRect, all: [NSRect])? {
        let mouse = NSEvent.mouseLocation
        guard let active = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        else { return nil }
        return (active.visibleFrame, NSScreen.screens.map(\.visibleFrame))
    }
}

// MARK: - Live windows

/// #2619: a panel's window. Esc and Cmd-W close it as the close button does (a close by the person).
private final class ExtensionPanelWindow: MinimumKeepingWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command),
           event.keyCode == 13 || event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        performClose(nil)
    }
}

/// #2619: the AppKit side: one window per panel, reused across opens. Built only by AppDelegate.
@MainActor
final class LiveExtensionPanelPresenter: ExtensionPanelPresenting {
    private weak var panels: ExtensionPanels?
    private var windows: [ExtensionPanelKey: NSWindow] = [:]
    private var hosts: [ExtensionPanelKey: NSHostingController<AnyView>] = [:]
    private var observers: [ExtensionPanelKey: [NSObjectProtocol]] = [:]

    init(panels: ExtensionPanels) { self.panels = panels }

    func show(_ key: ExtensionPanelKey, title: String, node: ExtensionPanelTree, frame: NSRect?, activate: Bool) {
        let win = windows[key] ?? makeWindow(key)
        win.title = title
        render(key, node: node)
        if let frame { win.setFrame(frame, display: false) }
        if activate {
            DockPolicy.present(win)
        } else {
            // Never the keys, never an activation: in front of the other apps' windows, nothing more.
            win.orderFrontRegardless()
        }
    }

    func render(_ key: ExtensionPanelKey, node: ExtensionPanelTree) {
        let content = AnyView(Themed {
            ExtensionPanelTreeView(tree: node, onAction: { [weak self] id, value, _ in
                self?.panels?.action(key, id: id, value: value)
            })
        })
        if let host = hosts[key] { host.rootView = content; return }
        let host = NSHostingController(rootView: content)
        host.sizingOptions = []   // the panel owns its frame; the tree never resizes it
        hosts[key] = host
        windows[key]?.contentViewController = host
    }

    func hide(_ key: ExtensionPanelKey) {
        windows[key]?.close()
    }

    func isFocused(_ key: ExtensionPanelKey) -> Bool {
        guard let w = windows[key] else { return false }
        return w.isVisible && w.isKeyWindow
    }

    private func makeWindow(_ key: ExtensionPanelKey) -> NSWindow {
        let win = ExtensionPanelWindow(contentRect: NSRect(origin: .zero, size: ViewContribution.panelDefaultSize),
                                       styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.backgroundColor = NSColor(Neon.bgTop)
        win.minSize = ViewContribution.panelMinSize
        win.collectionBehavior.insert(.moveToActiveSpace)
        windows[key] = win
        if let host = hosts[key] { win.contentViewController = host }
        let center = NotificationCenter.default
        let closed = center.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self, weak win] _ in
            MainActor.assumeIsolated {
                if let win { DockPolicy.windowDidHide(win) }
                self?.panels?.userClosed(key)
            }
        }
        let moved = center.addObserver(forName: NSWindow.didMoveNotification, object: win, queue: .main) { [weak self, weak win] _ in
            MainActor.assumeIsolated { if let win { self?.panels?.frameChanged(key, win.frame) } }
        }
        let resized = center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: win, queue: .main) { [weak self, weak win] _ in
            MainActor.assumeIsolated { if let win { self?.panels?.frameChanged(key, win.frame) } }
        }
        observers[key] = [closed, moved, resized]
        return win
    }
}

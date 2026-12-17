import AppKit
import GhosttyTerminal
import ProsperDCH
import ProsperEngineKernel

// #2705 (docs/prosper-as-library.md section 2.2, "Terminal"; step 9c): the Terminal component's public API. A thin shell
// over the pieces Prosper's own panes run (AgentTerminalCore's attach, back-pressured drain and phases, AgentGhosttyScreen
// and AgentTerminalHostView's libghostty surface): no copy of the drain or the attach. What it leaves out of 2.2 is named
// in the docs: the attach mode (a passive client needs the session's backend and key, a BackendSpawn carries neither),
// find, and the look's size and scrollback budget (the size is `fontSize` here).

/// A host's theme mapped into a TerminalLook, for a theme that can change while views are open: every TerminalView
/// that follows it takes the new look as `onChange` fires.
@MainActor public protocol TerminalLookProvider: AnyObject {
    var look: TerminalLook { get }
    var onChange: (@MainActor (TerminalLook) -> Void)? { get set }
}

/// One attach's terminal: a libghostty surface fed by the program a BackendSpawn runs (as `SessionActions.attach`
/// returns it) on its own pty. The client starts once the view is in a window (the surface reports its grid then); it
/// is never ordered front or made key by the view.
@MainActor public final class TerminalView: NSView {
    /// The attach ended by itself: nil when the session ended, else the reason (detached elsewhere, refused, the spawn
    /// failed). Not called for `detach()`.
    public var onExit: (@MainActor (_ reason: String?) -> Void)?
    /// The program set the window title.
    public var onTitle: (@MainActor (String) -> Void)?
    /// The look the next show and every change applies (a reconfigure of this view's ghostty app, no new attach).
    public var look: TerminalLook {
        didSet { if core.screen != nil { TerminalLook.refresh(controller, look) } }
    }
    /// The font size, in points, a new surface is shown with.
    public var fontSize: Double = 12

    /// The attach (Prosper's pane core); rows hand in their spawn here (no real child under XCTest).
    package let core: AgentTerminalCore
    package let host: AgentTerminalHostView
    /// This view's ghostty app (rows read its config after a look change).
    package let controller: TerminalController
    private let owner = TerminalViewOwner()

    public init(look: TerminalLook) {
        self.look = look
        controller = TerminalLook.make(look)
        core = AgentTerminalCore(makeScreen: { AgentGhosttyScreen($0) })
        host = AgentTerminalHostView(frame: .zero, overlay: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        // One attach at a time: a new attach detaches the old client (TerminalKeep keeps whole views instead).
        core.keptCap = 1
        // The spawn is the host's whole command: no dch version probe and no `--scrollback` appended to it.
        core.clientVersion = { _ in nil }
        core.knownVersion = { _ in nil }
        core.probeOffMain = false
        core.published = { [weak self] p in self?.published(p) }
        owner.core = core
        host.hostOwner = owner
        host.look = { [controller] in controller }
        host.currentLook = { [weak self] in self?.look ?? TerminalLook() }
        host.fontPoints = { [weak self] in self?.fontSize ?? 12 }
        host.titleChanged = { [weak self] in self?.onTitle?($0) }
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    /// Follows `provider`: its look now and on every change.
    public convenience init(lookProvider: TerminalLookProvider) {
        self.init(look: lookProvider.look)
        follow(lookProvider)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A view ARC drops while attached detaches as `detach()` does (QA q1793 r1): without it the client, its pty and its
    /// read loop (which holds itself) would outlive the view until the session ended. The deinit is nonisolated, so the
    /// detach hops to the main actor; `onExit` stays silent (its handler went with the view, and `published` holds the
    /// view weakly). Nothing keeps a dropped view alive: the core, host and owner hold it weakly or not at all.
    deinit {
        let core = core
        Task { @MainActor in core.attach(nil, leave: .end) }
    }

    /// Takes `provider`'s look now and each time it changes; a handler set before keeps running first. Each call adds
    /// one link to the provider's `onChange` that stays after this view is gone (a no-op then, forwarding to the handler
    /// before it): follow a provider from a long-lived view, or set `look` from the host's own handler where views churn.
    public func follow(_ provider: TerminalLookProvider) {
        look = provider.look
        let before = provider.onChange
        provider.onChange = { [weak self] look in
            before?(look)
            self?.look = look
        }
    }

    /// Runs `spawn` on a new pty and shows it here; an attach already shown detaches first.
    public func attach(_ spawn: BackendSpawn) {
        core.request = Self.request(spawn)
        core.attach(AgentSessionKey(dir: "", name: UUID().uuidString), leave: .detach)
    }

    /// The client goes (SIGHUP, then SIGKILL); the session itself is not touched.
    public func detach() {
        core.attach(nil, leave: .end)
    }

    /// The visible screen, one line per row.
    public func screenText() -> String {
        (core.screen as? AgentGhosttyScreen)?.session.readViewportText() ?? ""
    }

    /// The spawn at the view's grid: the host's path, argv and env unchanged.
    nonisolated package static func request(_ spawn: BackendSpawn) -> (AgentSessionKey, Int, Int) -> AgentTerminalSpawn {
        { _, cols, rows in AgentTerminalSpawn(exe: spawn.path, args: spawn.args, env: spawn.env, cols: cols, rows: rows) }
    }

    private func published(_ p: AgentTerminalCore.Published) {
        switch p {
        case .screen: host.show(core.screen as? AgentGhosttyScreen)
        case .phase:
            // The phases that end an attach by themselves; idle is our own detach (or nothing attached yet).
            switch core.phase {
            case .ended: onExit?(nil)
            case .detached(let why), .failed(let why): onExit?(why)
            case .idle, .attaching, .live: break
            }
        case .revealed, .reconnecting: break
        }
    }
}

/// The host view's owner for a TerminalView: the grid, focus, live resize, remount and input go to the core; links,
/// Command-K, X-ray, clipboard writes and find counts are Prosper's and do nothing here.
@MainActor final class TerminalViewOwner: AgentTerminalHostOwner {
    weak var core: AgentTerminalCore?

    var key: AgentSessionKey? { core?.key }
    var remoteHost: String? { nil }
    var focusPending: Bool { false }
    var paneFocused: () -> Bool { { true } }
    var focusSent: ((Bool) -> Void)? { nil }
    var fontAction: @MainActor (AgentTerminalHostView?, String) -> Void { { v, action in _ = v?.surface?.performBindingAction(action) } }
    func followFocus() {}
    func focus() {}
    func focusIn() { core?.focusIn() }
    func remount(_ s: AgentTerminalScreen) { core?.remount(s) }
    func liveResizeStarted() { core?.liveResizeStarted() }
    func liveResizeEnded() { core?.liveResizeEnded() }
    func gridChanged(cols: Int, rows: Int, generation: Int?) { core?.gridChanged(cols: cols, rows: rows, generation: generation) }
    func commandK() {}
    func open(_ link: String) {}
    func input(_ bytes: [UInt8]) { core?.input(bytes) }
    func clipboardWriteAllowed() -> Bool { false }
    func searchTotal(_ n: Int?) {}
    func searchSelected(_ n: Int?) {}
}

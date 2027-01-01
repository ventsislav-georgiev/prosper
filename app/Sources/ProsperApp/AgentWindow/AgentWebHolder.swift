import AppKit
import Combine
import ProsperDCH
import ProsperWebBlock

/// #3352: a page a session uses goes on while the person does not see it: its pane is zoomed away or in another layout, another
/// tab is in front, or its window is covered, minimised, or behind a locked screen or a closed lid. Its view then lives in one
/// window that is never on screen (WebHolderWindow), and is back in its pane as soon as that is seen again.
///
/// Only what the session may use goes in: never a page the person did not share or has taken over. After `usedFor` without a
/// command a page leaves it, to its pane or to no window, where it is throttled; the next command puts it back first. While the
/// Agents window is closed nothing is in it.
///
/// #3519: a second reason, apart from that one: the person looks at the page on their iPhone. Then it also goes in when it is not shared or
/// taken over, until `lookedFor` after the last request.
@MainActor final class AgentWebHolder: ObservableObject {
    /// So long after its last command a page stays awake.
    static let usedFor = Duration.seconds(10 * 60)
    /// So long after the iPhone asked last.
    static let lookedFor = Duration.seconds(10)
    /// So long a page in a pane is out of sight before it moves: a window that is covered for a second moves nothing.
    static let moment = Duration.seconds(2)

    /// The sessions with a page in here whose browser pane is not drawn: the mark on the globe.
    @Published private(set) var away: Set<AgentSessionKey> = []
    /// #2792: the sessions with a page that waits for the person; the globe says so while the pane is not drawn.
    @Published private(set) var waiting: Set<AgentSessionKey> = []
    private(set) var window: WebHolderWindow?
    private(set) var timer: Task<Void, Never>?
    private var armed: ContinuousClock.Instant?
    private weak var pages: AgentWebPages?
    /// When the last command on a page began or ended, and since when the person does not see it.
    private var used: [String: ContinuousClock.Instant] = [:], unseen: [String: ContinuousClock.Instant] = [:]
    /// The requests of the iPhone that wait, for each page, and when the last one began or ended.
    private var looked: [String: (waiting: Int, at: ContinuousClock.Instant)] = [:]
    /// How large the pages of a session last were in its pane.
    private var sizes: [AgentSessionKey: NSSize] = [:]
    private let panes = NSHashTable<AgentWebPageView>.weakObjects()
    private var willLook = false
    private var occlusion: AnyCancellable?

    // The rows replace these.
    /// The rows of other classes have windows that are never on screen, and their pages stay in them.
    var isOn = NSClassFromString("XCTestCase") == nil
    var clock: @MainActor () -> ContinuousClock.Instant = { .now }
    var nap: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0, tolerance: min($0 / 10, .seconds(30)), clock: .continuous) }

    init(_ pages: AgentWebPages) { self.pages = pages }

    deinit { timer?.cancel() }

    func has(_ view: NSView) -> Bool { window.map { view.superview === $0.contentView } == true }

    // MARK: what happens to a page

    /// A command on it begins or ends. One that begins finds the page awake.
    func uses(_ id: String) {
        used[id] = clock()
        look()
    }

    /// A request of the iPhone for a picture of it begins or ends.
    func phone(_ id: String, looks begins: Bool) {
        looked[id] = (max(0, (looked[id]?.waiting ?? 0) + (begins ? 1 : -1)), clock())
        look()
    }

    func isLooked(_ id: String) -> Bool { looked[id].map { $0.waiting > 0 || $0.at.duration(to: clock()) < Self.lookedFor } == true }

    func add(_ pane: AgentWebPageView) { panes.add(pane) }

    /// Its pane goes. False: the page may not go on, and is in no window then.
    func takes(_ view: NSView) -> Bool {
        guard let (key, tab) = owner(of: view), goesOn(tab) else { return false }
        unseen[tab.id] = unseen[tab.id] ?? clock()
        take(view, tab.id, key)
        soon()
        return true
    }

    func sized(_ view: NSView, _ size: NSSize) { if let (key, _) = owner(of: view) { sizes[key] = size } }

    /// On the next turn: some of what asks comes in the middle of a view's update.
    func soon() {
        if willLook { return }
        willLook = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.willLook = false
                self?.look()
            }
        }
    }

    /// Puts every page where it belongs now, and sets the timer for the next one that is due.
    func look() {
        guard let pages else { return }
        panes.allObjects.forEach { $0.arrange() }   // what is seen again goes back
        let now = clock()
        var next: ContinuousClock.Instant?, there: Set<String> = [], current: Set<ObjectIdentifier> = []
        func due(_ at: ContinuousClock.Instant) { next = next.map { min($0, at) } ?? at }
        for (key, mine) in pages.pages {
            for tab in mine.tabs {
                there.insert(tab.id)
                guard let view = pages.engine?.view(for: tab.id) else { continue }
                current.insert(ObjectIdentifier(view))
                if AgentWebPageView.isSeen(view) {
                    unseen[tab.id] = nil
                    continue
                }
                let since = unseen[tab.id] ?? now
                unseen[tab.id] = since
                guard goesOn(tab) else {
                    if has(view) { letGo(view) }
                    continue
                }
                if !has(view) {
                    let moves = since.advanced(by: Self.moment)
                    if now < moves, view.superview is AgentWebPageView || view.superview == nil && panes.allObjects.contains(where: { $0.awaits(tab.id) }) {
                        due(moves)
                        continue
                    }
                    take(view, tab.id, key)
                }
                if mayHold(tab), isUsed(tab) { due((tab.running > 0 ? now : used[tab.id] ?? now).advanced(by: Self.usedFor)) }
                if isLooked(tab.id), let one = looked[tab.id] { due((one.waiting > 0 ? now : one.at).advanced(by: Self.lookedFor)) }
            }
        }
        window?.pages.forEach { if !current.contains(ObjectIdentifier($0)) { $0.removeFromSuperview() } }   // closed, or a new view took its place
        used = used.filter { there.contains($0.key) }
        unseen = unseen.filter { there.contains($0.key) }
        let before = looked.count
        looked = looked.filter { there.contains($0.key) && isLooked($0.key) }
        if looked.count != before { pages.looksSoon() }   // it can be idle from now on
        sizes = sizes.filter { pages.pages[$0.key] != nil }
        if window?.pages.isEmpty == true { ends() }
        arm(next)
        marks()
    }

    // MARK: steps

    private func owner(of view: NSView) -> (AgentSessionKey, AgentWebPages.Tab)? {
        guard let pages, let engine = pages.engine else { return nil }
        for (key, mine) in pages.pages { if let tab = mine.tabs.first(where: { engine.view(for: $0.id) === view }) { return (key, tab) } }
        return nil
    }

    /// The engine is asked, not the tab: that is as old as the last refresh.
    private func mayHold(_ tab: AgentWebPages.Tab) -> Bool {
        guard let engine = pages?.engine, canHold(tab) else { return false }
        guard let sharing = engine.sharing(of: tab.id), sharing != .unshared, engine.taking(of: tab.id) == nil else { return false }
        return true
    }

    /// Whoever it is for.
    private func canHold(_ tab: AgentWebPages.Tab) -> Bool {
        guard isOn, let engine = pages?.engine, ControlSessions.model() != nil, ControlSessions.windowOpen() else { return false }
        return engine.state(of: tab.id)?.isCrashed == false
    }

    /// A session uses it and may, or the person looks at it on the iPhone.
    private func goesOn(_ tab: AgentWebPages.Tab) -> Bool { mayHold(tab) && isUsed(tab) || canHold(tab) && isLooked(tab.id) }

    private func isUsed(_ tab: AgentWebPages.Tab) -> Bool {
        tab.running > 0 || used[tab.id].map { $0.duration(to: clock()) < Self.usedFor } == true
    }

    private func take(_ view: NSView, _ id: String, _ key: AgentSessionKey) {
        let holder = window ?? WebHolderWindow()
        if window == nil {
            window = holder
            // Also of a window whose pane is gone: it can be closed while its pages are in here.
            occlusion = NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.soon() } }
        }
        let pane = view.superview as? AgentWebPageView
        var size = pane == nil ? sizes[key] ?? view.frame.size : view.frame.size
        if size.width < 1 || size.height < 1 { size = NSSize(width: 800, height: 600) }
        let from = pane?.window
        if let pane { pane.lends(view) { holder.take(view, size: size, from: from) } } else { holder.take(view, size: size, from: nil) }
    }

    private func letGo(_ view: NSView) {
        if let pane = panes.allObjects.first(where: { $0.wants(view) }) { pane.arrange(back: view) } else { view.removeFromSuperview() }
    }

    private func ends() {
        (window, occlusion) = (nil, nil)
    }

    private func arm(_ at: ContinuousClock.Instant?) {
        if at == armed, timer != nil || at == nil { return }
        timer?.cancel()
        (timer, armed) = (nil, at)
        guard let at else { return }
        timer = Task { [weak self, nap, wait = clock().duration(to: at)] in
            await nap(wait)
            guard !Task.isCancelled, let self else { return }
            (self.timer, self.armed) = (nil, nil)
            self.look()
        }
    }

    private func marks() {
        defer { waits() }
        guard let pages else { return }
        let m = ControlSessions.model(), drawn = m?.shownPanes ?? []
        let now = Set(pages.pages.filter { key, mine in
            if let pane = m?.layout.pane(showing: .web(dir: key.dir, name: key.name)), drawn.contains(pane) { return false }
            return mine.tabs.contains { pages.engine?.view(for: $0.id).map(has) == true && mayHold($0) && isUsed($0) }   // not one that is there for the iPhone alone
        }.keys)
        if now != away { away = now }
    }

    /// Also at every refresh of the tabs.
    func waits() {
        guard let pages else { return }
        let now = Set(pages.pages.filter { $0.value.tabs.contains(where: pages.waitsForPerson) }.keys)
        if now != waiting { waiting = now }
    }
}

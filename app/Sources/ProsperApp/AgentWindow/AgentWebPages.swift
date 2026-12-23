import AppKit
import Combine
import ProsperControl
import ProsperDCH
import ProsperEngineKernel
import ProsperWebBlock

/// #2791: what the app uses of the web block engine (ProsperWebBlock); the rows put a stub here.
@MainActor protocol AgentWebEngine: AnyObject {
    /// `registry`: the caller's, which knows its session and the change log.
    func run(_ command: String, _ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON
    func view(for id: String) -> NSView?
    func state(of id: String) -> WebBlockState?
    /// Whether its next open is strict; nil: no such block.
    func opensStrict(_ id: String) -> Bool?
    func setStrict(_ on: Bool, for id: String)
    func close(_ id: String)
    func closeAll()
}

/// The engine itself.
@MainActor final class AgentWebBlocks: AgentWebEngine {
    let blocks: WebBlocks
    private let commands: WebBlockCommands
    private var registry = ControlRegistry()

    init(_ blocks: WebBlocks, host: any WebBlockHost) {
        self.blocks = blocks
        commands = WebBlockCommands(blocks: blocks, host: host)
        commands.register(into: &registry)
    }

    func run(_ command: String, _ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        guard let run = self.registry.commands[command]?.runAsync else { throw ControlError("unknown command: \(command)") }
        return try await run(registry, args)
    }
    func view(for id: String) -> NSView? { blocks.view(for: id) }
    func state(of id: String) -> WebBlockState? { blocks.state(of: id) }
    func opensStrict(_ id: String) -> Bool? { commands.opensStrict(id) }
    func setStrict(_ on: Bool, for id: String) { commands.setStrict(on, for: id) }
    func close(_ id: String) { blocks.close(id) }
    func closeAll() { blocks.closeAll() }
}

/// #2791: the pages of the sessions' browser panes: a pane per session, a tab per block. It outlives the window, so the
/// pages do too. The engine is made by the first command while the switch is on.
///
/// Two ways a page ends. A command ends it: the engine calls `remove`, and the last tab takes the pane along. The person
/// ends it: `close` for a tab, `paneGone` for the pane.
@MainActor final class AgentWebPages: ObservableObject, WebBlockHost {
    static var shared = AgentWebPages()

    nonisolated static let setting = "Browser pane for Claude"
    /// "Blocks", not "cannot": only a strict block is sure to have no WebRTC (WebPageScript), which goes around the proxy.
    nonisolated static let settingDetail = "Claude can open web pages beside its session. Pages start signed out, and Prosper blocks their access to your private network and, unless the page comes from this Mac, to this Mac."
    nonisolated static let off = "the browser pane is off: only a person can turn on \"\(setting)\", in Settings > General > Agent control"

    struct Tab: Equatable, Identifiable {
        enum Phase { case loading, page, failed, crashed }
        let id: String
        /// Scheme, host and port the last open asked for: all there is to show before the page is there, or when it failed.
        var asked = ""
        /// nil: the first load has not begun, or the last one failed.
        var state: WebBlockState?
        /// #2850: what the next open of the page will be, which the Strict switch shows; nil: the engine has no such block (yet).
        var opensStrict: Bool?
        /// The commands that run on it.
        var running = 0
        /// Which view it has: an open can make a new one.
        var view: ObjectIdentifier?

        var phase: Phase {
            guard let state else { return running > 0 ? .loading : .failed }
            return state.isCrashed ? .crashed : .page
        }
        var isLoading: Bool { phase == .loading || phase == .page && state?.isLoading == true }
        var isStrict: Bool { state?.isStrict == true }
        /// Said while the switch and the page on screen differ.
        var strictNote: String? {
            guard let state, let opensStrict, state.isStrict != opensStrict else { return nil }
            return opensStrict ? "strict from the next open" : "normal from the next open"
        }
        // What a page wrote or chose, on one line: no control or direction character, and cut.
        var address: String { OutsideText.shown(state.map { $0.address.isEmpty ? asked : $0.address } ?? asked, max: 200) }
        var title: String {
            let title = OutsideText.shown(state?.title ?? "", max: 60).trimmingCharacters(in: .whitespaces)
            return title.isEmpty ? address : title
        }
        var blocked: String? { (state?.blockedHost).map { "blocked \(OutsideText.shown($0, max: 100))" } }
    }

    struct Pages: Equatable {
        var tabs: [Tab] = []
        /// Only the person changes it, and the end of that tab.
        var front: String?
        var shown: Tab? { tabs.first { $0.id == front } }
    }

    @Published private(set) var pages: [AgentSessionKey: Pages] = [:]
    /// The pane an open made and the panes that were there before, to put the layout back as it was.
    private var opened: [AgentSessionKey: (pane: AgentWindowModel.BesidePane, beside: Set<UUID>)] = [:]
    /// Their pages ended while the pane could not close: no window, or the New session form open in it.
    private var late: Set<AgentSessionKey> = []
    private var formClosed: AnyCancellable?
    private(set) var engine: (any AgentWebEngine)?
    /// #2849: inside the person's own close of a tab or a pane: only that hands the keyboard on to another pane.
    private(set) var personCloses = false

    // The rows replace these.
    var listedDirs: @MainActor () -> [String] = { AgentIslandController.shared.listedDirs }
    var isOn: @MainActor () -> Bool = { EngineSettings.current.agentBrowserPane }
    var makeEngine: @MainActor (any WebBlockHost) -> any AgentWebEngine = { AgentWebBlocks(WebBlocks(host: EngineHost.current), host: $0) }

    // MARK: the commands

    /// One command, so that its tab can say "Claude is using this page": the engine does not tell.
    @MainActor private final class Call {
        let asked: String
        var id: String?
        init(asked: String) { self.asked = asked }
    }
    @TaskLocal private static var call: Call?

    func run(_ command: String, _ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        guard isOn() else {
            if engine != nil { switched(on: false) }   // turned off by something else than the switch
            throw ControlError(Self.off, code: "unavailable")
        }
        let engine = self.engine ?? makeEngine(self)
        self.engine = engine
        endPagesOfNamesake(registry.from?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        var url = "", id: String?
        if case .string(let s)? = args["url"] { url = WebAddress.origin(URL(string: s)) }
        if case .string(let s)? = args["block"] { id = s }
        let call = Call(asked: url)
        // Another session's block is refused by the engine; nothing may show on it.
        if let id, let key = key(of: id), key.name == registry.from?.trimmingCharacters(in: .whitespacesAndNewlines) { begin(call, on: id) }
        defer {
            if let id = call.id { change(id) { $0.running -= 1 } }
            refresh()
        }
        return try await Self.$call.withValue(call) { try await engine.run(command, registry, args) }
    }

    private func begin(_ call: Call, on id: String) {
        guard call.id == nil else { return }
        call.id = id
        change(id) { $0.running += 1 }
    }

    // MARK: WebBlockHost

    /// "Shown" is a pane on screen: openWebPane answers for the layout that is shown now, so a pane that is only in another
    /// layout, too small to be drawn or behind a zoom is refused or opened here too. A tab that is not in front counts as
    /// shown: the person sees the tab.
    func place(_ id: String, beside session: String) -> WebPlacement {
        typealias Refusal = AgentWindowModel.BesideRefusal
        guard let key = key(of: id) ?? live(session)?.key else { return .notShown(reason: Refusal.besideNotShown.rawValue) }
        guard let m = ControlSessions.model(), ControlSessions.windowOpen() else { return .notShown(reason: Refusal.windowClosed.rawValue) }
        let before = Set(m.layout.order)
        switch m.openWebPane(of: key) {
        case .failure(let why): return .notShown(reason: why.rawValue)
        case .success(let made): if let made { opened[key] = (made, before) }
        }
        late.remove(key)
        var mine = pages[key] ?? Pages()
        if !mine.tabs.contains(where: { $0.id == id }) { mine.tabs.append(Tab(id: id)) }
        if mine.front == nil { mine.front = id }
        pages[key] = mine
        if let call = Self.call {
            change(id) { $0.asked = call.asked }
            begin(call, on: id)
        }
        return .shown
    }

    func remove(_ id: String) {
        guard let key = key(of: id), var mine = pages[key], let i = mine.tabs.firstIndex(where: { $0.id == id }) else { return }
        mine.tabs.remove(at: i)
        if mine.front == id { mine.front = mine.tabs.isEmpty ? nil : mine.tabs[min(i, mine.tabs.count - 1)].id }
        pages[key] = mine.tabs.isEmpty ? nil : mine   // before the pane goes: paneGone then finds nothing to end
        if mine.tabs.isEmpty { closePane(key) }
    }

    /// The commands' own source of the sessions; two of one name in different folders: neither, as for the sender's name.
    func isLive(session: String) -> Bool { live(session) != nil }

    /// Only a list that has come says so, and only of a session in a folder it reads. The island off or a session that restarts
    /// right now: not known, so no. Asked by key: a live session of the same name in another folder is another one.
    func hasEnded(session: String) -> Bool {
        guard let store = try? ControlSessions.store(), store.listed else { return false }
        let keys = pages.keys.filter { $0.name == session }, dirs = listedDirs()
        return !keys.isEmpty && keys.allSatisfy { key in
            dirs.contains(key.dir) && !store.sessions.contains { $0.key == key }
                && ![key, AgentSessionKey(dir: key.dir, name: "")].contains { AgentIsland.runningTexts.contains(store.actions[$0] ?? "") }
        }
    }

    /// The engine knows a session by its name only. A live one in another folder than that of the pages under its name is another
    /// session, so those pages, with their sign-ins, end before its command reaches the engine. Not known which: nothing ends, and
    /// the engine refuses the command.
    private func endPagesOfNamesake(_ name: String) {
        guard let key = live(name)?.key else { return }
        for (other, mine) in pages where other.name == name && other != key { mine.tabs.forEach { end($0.id) } }
    }

    private func live(_ name: String) -> AgentSession? {
        let hits = (try? ControlSessions.store())?.sessions.filter { $0.name == name } ?? []
        return hits.count == 1 ? hits.first : nil
    }

    // MARK: the pane

    /// The window's model is new: once per window, before it is on screen.
    func attach(_ m: AgentWindowModel) {
        m.webPaneGone = { [weak self] in self?.paneGone($0) }
        opened = [:]
        // Nobody was told of the panes that went with no window, or with layouts that could not be read.
        if let owners = m.layouts?.webOwners { for key in pages.keys where !owners.contains(key) { paneGone(key) } }
        if !isOn() { late.formUnion(m.layouts?.webOwners ?? []) }
        closeLate(m)
        // On the next turn: the form also closes in the middle of a pick, which has its own layout to write first.
        formClosed = m.$newSession.map { $0 == nil }.removeDuplicates().dropFirst().filter { $0 }.receive(on: DispatchQueue.main)
            .sink { [weak self, weak m] _ in MainActor.assumeIsolated { if let m { self?.closeLate(m) } } }
    }

    /// Those that still cannot close stay for the next time.
    private func closeLate(_ m: AgentWindowModel) {
        guard let owners = m.layouts?.webOwners else { return }
        for key in late where pages[key] != nil || !owners.contains(key) || keys(m, { m.closeWebPane(of: key) }) { late.remove(key) }
    }

    /// #2849: a pane that closes for any other reason than the person's own act gives the keyboard to no other pane.
    private func keys(_ m: AgentWindowModel, _ body: () -> Bool) -> Bool { personCloses ? body() : m.keepingKeys(body) }

    /// Runs in the middle of a layout change: it ends the pages and nothing else.
    private func paneGone(_ key: AgentSessionKey) {
        opened[key] = nil
        let was = personCloses
        personCloses = ControlSessions.model()?.keysStay != true
        defer { personCloses = was }
        guard let gone = pages.removeValue(forKey: key) else { return }
        for tab in gone.tabs { engine?.close(tab.id) }
    }

    private func closePane(_ key: AgentSessionKey) {
        let mine = opened.removeValue(forKey: key), m = ControlSessions.model()
        if let m, let mine, Set(m.layout.order).subtracting([mine.pane.pane]) == mine.beside { _ = keys(m) { m.closeBeside(mine.pane, webOf: key) } }
        late.insert(key)   // it may be in other layouts too
        if let m { closeLate(m) }
    }

    // MARK: the person

    func select(_ id: String) {
        guard let key = key(of: id) else { return }
        pages[key]?.front = id
    }

    /// The Strict switch. It counts from the next open; the session's new pages follow it, its other open ones do not.
    func setStrict(_ on: Bool, for id: String) {
        engine?.setStrict(on, for: id)
        refresh()
    }

    /// A tab's close button.
    func close(_ id: String) {
        personCloses = true
        defer { personCloses = false }
        end(id)
    }

    private func end(_ id: String) {
        engine?.close(id)   // does not call `remove`: only the commands do
        remove(id)
    }

    /// The switch in Settings. Off ends every page and closes every browser pane, also one without pages.
    func switched(on: Bool) {
        if on { return }
        let engine = self.engine, m = ControlSessions.model()
        self.engine = nil
        (pages, opened, late) = ([:], [:], [])
        engine?.closeAll()
        guard let m else { return }   // no window: attach
        late = m.layouts?.webOwners ?? []
        closeLate(m)
    }

    // MARK: what the tabs show

    /// The engine tells of no change, so the pane asks while it is on screen (AgentWebPageView), and every command at its end.
    func refresh() {
        var now = pages
        for key in now.keys {
            for i in now[key]?.tabs.indices ?? 0..<0 {
                guard let id = now[key]?.tabs[i].id else { continue }
                now[key]?.tabs[i].state = engine?.state(of: id)
                now[key]?.tabs[i].opensStrict = engine?.opensStrict(id)
                now[key]?.tabs[i].view = engine?.view(for: id).map(ObjectIdentifier.init)
            }
        }
        if now != pages { pages = now }
    }

    private func key(of id: String) -> AgentSessionKey? { pages.first { $0.value.tabs.contains { $0.id == id } }?.key }

    private func change(_ id: String, _ body: (inout Tab) -> Void) {
        guard let key = key(of: id), let i = pages[key]?.tabs.firstIndex(where: { $0.id == id }), var tab = pages[key]?.tabs[i] else { return }
        body(&tab)
        pages[key]?.tabs[i] = tab
    }
}

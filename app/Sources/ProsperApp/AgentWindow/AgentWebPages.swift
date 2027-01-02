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
    /// #3255: the sign-ins from the phone; nil: it has none.
    var signIns: WebSignIns? { get }
    // #2853: the person's own way to pages (WebPerson.swift).
    func openForPerson(beside session: String, address: String) async -> WebPersonAnswer
    func go(_ id: String, to address: String) async -> WebPersonAnswer
    func reload(_ id: String) async -> WebPersonAnswer
    @discardableResult func back(_ id: String) -> Bool
    @discardableResult func forward(_ id: String) -> Bool
    func stop(_ id: String)
    func moves(of id: String) -> WebMoves?
    func sharing(of id: String) -> WebSharing?
    func setShared(_ on: Bool, for id: String)
    func fullAddress(of id: String) -> String?
    // #2879: what the person took from a page.
    func selection(of id: String) async -> WebSelectionAnswer
    func point(at point: CGPoint, of id: String) async -> WebPointAnswer
    func pick(at point: CGPoint, of id: String) async -> WebPickAnswer
    func step(_ step: WebStep, from point: CGPoint?, of id: String) async -> WebPointAnswer
    func pickPresent(of id: String) async -> WebPickAnswer
    @discardableResult func offer(_ pick: WebPick) -> Bool
    // #2952: the person has the page (WebPerson.swift).
    func taking(of id: String) -> Int?
    @discardableResult func giveBack(_ id: String, as number: Int?) -> Bool
    // #2954: what an agent points at (WebPointing.swift).
    func pointing(of id: String) -> WebPointing?
    func pointingPlace(of id: String) async -> CGRect?
    func endPointing(_ id: String, _ number: Int?)
    // #2796: a page that is closed to save memory, and its way back (WebPerson.swift).
    /// #3224: what the page asked for a moment ago and did not get, and what the agent did last while its command runs.
    func notice(of id: String) -> WebNotice?
    func acting(of id: String) -> WebAct?
    func isSpare(_ id: String) -> Bool
    func openAgain(_ id: String, beside session: String, address: String, strict: Bool) async -> WebPersonAnswer
    /// #3516: the page on screen, for a device of the person, and who is told when one comes, goes or moves.
    func devicePage(of id: String) -> WebDevicePage?
    func whenPagesChange(_ tell: @escaping @MainActor () -> Void)
    // #3622: what the person is asked about a page, and their no (WebFoundSignIns.swift).
    func question(of id: String) -> WebQuestion?
    func answer(_ number: Int, _ isYes: Bool, of id: String)
    func refusedHost(of id: String) -> String?
    func allow(_ host: String, in id: String)
    /// #3265: the window its page opened (AgentWebWindow.swift).
    func window(of id: String) -> AgentWebWindow?
    func windowView(of id: String) -> NSView?
    func windowBack(of id: String)
    func closeWindow(of id: String)
    /// #3520: the person acts on it from their iPhone (WebDeviceAct.swift).
    func act(_ act: WebDeviceAct, on id: String, device: String, document: Int?, saw: WebDeviceStood?, fits: @escaping @MainActor () -> Bool) async -> WebDeviceActed
}

extension AgentWebEngine {
    var signIns: WebSignIns? { nil }
    func devicePage(of id: String) -> WebDevicePage? { nil }
    func whenPagesChange(_ tell: @escaping @MainActor () -> Void) {}
    func question(of id: String) -> WebQuestion? { nil }
    func answer(_ number: Int, _ isYes: Bool, of id: String) {}
    func refusedHost(of id: String) -> String? { nil }
    func allow(_ host: String, in id: String) {}
    func window(of id: String) -> AgentWebWindow? { nil }
    func windowView(of id: String) -> NSView? { nil }
    func windowBack(of id: String) {}
    func closeWindow(of id: String) {}
    func act(_ act: WebDeviceAct, on id: String, device: String, document: Int?, saw: WebDeviceStood?, fits: @escaping @MainActor () -> Bool) async -> WebDeviceActed { .noPage }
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
        commands.questioned = { [weak host] in (host as? AgentWebPages)?.refresh() }   // #3622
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
    var signIns: WebSignIns? { commands.signIns }
    func openForPerson(beside session: String, address: String) async -> WebPersonAnswer { await commands.openForPerson(beside: session, address: address) }
    func go(_ id: String, to address: String) async -> WebPersonAnswer { await commands.go(id, to: address) }
    func reload(_ id: String) async -> WebPersonAnswer { await commands.reload(id) }
    func back(_ id: String) -> Bool { commands.back(id) }
    func forward(_ id: String) -> Bool { commands.forward(id) }
    func stop(_ id: String) { commands.stop(id) }
    func moves(of id: String) -> WebMoves? { commands.moves(of: id) }
    func sharing(of id: String) -> WebSharing? { commands.sharing(of: id) }
    func setShared(_ on: Bool, for id: String) { commands.setShared(on, for: id) }
    func fullAddress(of id: String) -> String? { commands.fullAddress(of: id) }
    func selection(of id: String) async -> WebSelectionAnswer { await commands.selection(of: id) }
    func point(at point: CGPoint, of id: String) async -> WebPointAnswer { await commands.point(at: point, of: id) }
    func pick(at point: CGPoint, of id: String) async -> WebPickAnswer { await commands.pick(at: point, of: id) }
    func step(_ step: WebStep, from point: CGPoint?, of id: String) async -> WebPointAnswer { await commands.step(step, from: point, of: id) }
    func pickPresent(of id: String) async -> WebPickAnswer { await commands.pickPresent(of: id) }
    func offer(_ pick: WebPick) -> Bool { commands.offer(pick) }
    func taking(of id: String) -> Int? { commands.taking(of: id) }
    func giveBack(_ id: String, as number: Int?) -> Bool { commands.giveBack(id, as: number) }
    func pointing(of id: String) -> WebPointing? { commands.pointing(of: id) }
    func pointingPlace(of id: String) async -> CGRect? { await commands.pointingPlace(of: id) }
    func endPointing(_ id: String, _ number: Int?) { commands.endPointing(id, number) }
    func notice(of id: String) -> WebNotice? { commands.notice(of: id) }
    func acting(of id: String) -> WebAct? { commands.acting(of: id) }
    func isSpare(_ id: String) -> Bool { commands.isSpare(id) }
    func openAgain(_ id: String, beside session: String, address: String, strict: Bool) async -> WebPersonAnswer {
        await commands.openAgain(id, beside: session, address: address, strict: strict)
    }
    func devicePage(of id: String) -> WebDevicePage? { commands.devicePage(of: id) }
    func act(_ act: WebDeviceAct, on id: String, device: String, document: Int?, saw: WebDeviceStood?, fits: @escaping @MainActor () -> Bool) async -> WebDeviceActed {
        await commands.act(act, on: id, device: device, document: document, saw: saw, fits: fits)
    }
    func whenPagesChange(_ tell: @escaping @MainActor () -> Void) { blocks.onPages = tell }
    func question(of id: String) -> WebQuestion? { commands.question(of: id) }
    func answer(_ number: Int, _ isYes: Bool, of id: String) { commands.answer(number, isYes, of: id) }
    func refusedHost(of id: String) -> String? { commands.refusedHost(of: id) }
    func allow(_ host: String, in id: String) { commands.allow(host, in: id) }
    /// #3265: who wanted the window, as its block has it (#3708). Read here and nowhere else.
    var opening: @MainActor (WebBlock) -> AgentWebWindow.Opening = { block in
        guard let wanted = block.wanted else { return .init() }
        let press: AgentWebWindow.Opening.Press = switch wanted.press { case .click: .click; case .key: .key; case .agent: .agent }
        return .init(press: press, frame: wanted.frame)
    }
    func window(of id: String) -> AgentWebWindow? {
        blocks.window(of: id).map { now in
            AgentWebWindow(view: ObjectIdentifier(now.block.view), address: now.block.address, isLoading: now.block.view.isLoading, canGoBack: now.block.view.canGoBack,
                           opener: now.opener, opening: opening(now.block), awaitsClick: now.awaitsClick)
        }
    }
    func windowView(of id: String) -> NSView? { blocks.window(of: id)?.block.view }
    func windowBack(of id: String) { commands.windowBack(id) }
    func closeWindow(of id: String) { blocks.closeWindow(of: id) }
}

/// #2791: the pages of the sessions' browser panes: a pane per session, a tab per block. It outlives the window, so the
/// pages do too. The engine is made by the first command while the switch is on.
///
/// Two ways a page ends. A command ends it: the engine calls `remove`, and the last tab takes the pane along. The person
/// ends it: `close` for a tab, `paneGone` for the pane.
@MainActor final class AgentWebPages: ObservableObject, WebBlockHost {
    static var shared = AgentWebPages()
    let questions = AgentWebQuestions()   // #3622

    nonisolated static let setting = "Browser pane for Claude"
    /// "Blocks", not "cannot": only a strict block is sure to have no WebRTC (WebPageScript), which goes around the proxy.
    nonisolated static let settingDetail = "Claude can open web pages beside its session. Pages start signed out, and Prosper blocks their access to your private network and, unless the page comes from this Mac, to this Mac."
    nonisolated static let off = "the browser pane is off: only a person can turn on \"\(setting)\", in Settings > General > Agent control"

    struct Tab: Equatable, Identifiable {
        enum Phase { case loading, page, failed, crashed, unloaded }
        /// #2796: what is left of a page that was closed to save memory. In memory only; `address` is the whole one, for the way back
        /// alone: a tab shows `asked`.
        struct Unloaded: Equatable {
            let address: String, title: String, strict: Bool
        }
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
        /// #2853: the person opened it: the id of its address field, the draft's before. nil: an agent did.
        var field: UUID?
        /// The person's opens, addresses and reloads that run on it.
        var moving = 0
        var moves: WebMoves?
        /// How the person's last move ended, when there is something to tell; until the next one.
        var said: String?
        /// #2862: as the engine has it; nil: not asked yet, or no such block.
        var sharing: WebSharing?
        /// #2952: the person has the page, and Claude waits until they give it back.
        var isTaken = false
        /// #2954: what an agent points at on it, and the number of the last one VoiceOver said.
        var pointing: WebPointing?
        var saidPoint: Int?
        /// #3224.
        var notice: WebNotice?
        var act: WebAct?
        /// As Draft.asks.
        var asks = 0
        /// #2796: the engine has no block of it until the person opens it again.
        var unloaded: Unloaded?
        /// #3255: the row of its login from the phone (AgentSignIns); nil: none.
        var login: String?
        /// #3622: what the person is asked about it, and the host of its page when they said no there.
        var question: WebQuestion?
        var refusedHost: String?
        /// #3265: the window its page opened; when the last one ended, until another page is on its way; and that it crashed.
        var window: AgentWebWindow?
        var windowEnded: ContinuousClock.Instant?
        var windowCrashed = false

        /// The person opened it and has not shared it; not known counts as not shared.
        var isUnshared: Bool { field != nil && sharing != .shared }
        /// "Claude is using this page": a command that the person's Stop Sharing ends says so no more, also before it has ended.
        /// Nor one on a page the person has: it is on its way to a refusal.
        var isUsed: Bool { running > 0 && !isUnshared && !isTaken }

        var phase: Phase {
            if unloaded != nil { return .unloaded }
            guard let state else { return running > 0 || moving > 0 || moves?.isLoading == true ? .loading : .failed }
            return state.isCrashed ? .crashed : .page
        }
        var isLoading: Bool { phase == .loading || moving > 0 || moves?.isLoading == true || phase == .page && state?.isLoading == true }
        /// The line under the address.
        var sentence: String? { said ?? (moves?.wouldResend == true ? AgentWebPages.resends : nil) }
        var isStrict: Bool { state?.isStrict == true }
        /// Said while the switch and the page on screen differ.
        var strictNote: String? {
            guard let state, let opensStrict, state.isStrict != opensStrict else { return nil }
            return opensStrict ? "strict from the next open" : "normal from the next open"
        }
        // What a page wrote or chose, on one line: no control or direction character, and cut.
        var address: String { OutsideText.shown(state.map { $0.address.isEmpty ? asked : $0.address } ?? asked, max: 200) }
        var title: String {
            let title = OutsideText.shown(state?.title ?? unloaded?.title ?? "", max: 60).trimmingCharacters(in: .whitespaces)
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

    /// #2853: a new page of the person before its address: a tab without a block of the engine. In no command, and gone with the window.
    struct Draft: Equatable {
        let id = UUID()
        var isFront = true
        var said: String?
        var asks = 0
    }

    @Published private(set) var pages: [AgentSessionKey: Pages] = [:] { didSet { dropAsks(); dropPicks(); looksSoon(); holder.soon(); carries.look() } }
    @Published private(set) var drafts: [AgentSessionKey: Draft] = [:] { didSet { dropPicks() } }
    /// What is typed in the drafts; not published, so a key draws nothing.
    private var draftTexts: [UUID: String] = [:]
    /// The field the person asked the keyboard for.
    private var wants: UUID?
    /// #2879: the bars under the pages, by block, their words, and the one asked the keyboard for (AgentWebAsk.swift).
    @Published var asks: [String: AgentWebAsk] = [:]
    var askTexts: [String: String] = [:]
    var askWants: String?
    /// Around the person's open: `place` puts the page where this draft was.
    @TaskLocal private static var persons: (field: UUID, asked: String)?
    /// The pane an open made and the panes that were there before, to put the layout back as it was.
    private var opened: [AgentSessionKey: (pane: AgentWindowModel.BesidePane, beside: Set<UUID>)] = [:]
    /// Their pages ended while the pane could not close: no window, or the New session form open in it.
    private var late: Set<AgentSessionKey> = []
    private var formClosed: AnyCancellable?
    private(set) var engine: (any AgentWebEngine)?
    /// #3255: the sign-ins from the phone, for Settings and the updater.
    let signIns: AgentSignIns = AgentSignIns()
    /// #3254: a request has its turn: the push to the phone, as long as `stillWaits`. The rows replace it.
    var ring: @MainActor (_ id: String, _ stillWaits: @escaping @MainActor () -> Bool) -> Void = { ChannelClient.shared.ringSignIn($0, while: $1) }
    /// #3352: where the pages are that a session uses and the person does not see.
    private(set) lazy var holder = AgentWebHolder(self)
    /// #3516: the connections to pages that a device of the person has open.
    let carries = DchWebCarries()
    /// #3519: the requests of the iPhone for pictures of pages.
    private(set) lazy var looks: WebDeviceLooks = {
        let looks = WebDeviceLooks()
        looks.tells = { [weak self] in self?.holder.phone($0, looks: $1) }
        return looks
    }()
    /// #2849: inside the person's own close of a tab or a pane: only that hands the keyboard on to another pane.
    private(set) var personCloses = false
    /// #2796: since when each page is idle, by block; the timer for the first that is due, and when that is; a look is on its way;
    /// and the session lists it goes by.
    private var idle: [String: ContinuousClock.Instant] = [:]
    private(set) var timer: Task<Void, Never>?
    private var armed: ContinuousClock.Instant?
    private var willLook = false
    /// When a new list was asked for that has not come.
    private var question: ContinuousClock.Instant?
    private weak var listStore: AgentIslandStore?
    private var lists: AnyCancellable?

    // The rows replace these.
    /// It goes on while the Mac sleeps, and so does the wait.
    var clock: @MainActor () -> ContinuousClock.Instant = { .now }
    var nap: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0, tolerance: .seconds(30), clock: .continuous) }
    var freshList: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void = { AgentIslandController.shared.freshList($0) }
    var listedDirs: @MainActor () -> [String] = { AgentIslandController.shared.listedDirs }
    var isOn: @MainActor () -> Bool = { EngineSettings.current.agentBrowserPane }
    var agentsControl: @MainActor () -> Bool = { EngineSettings.current.agentControlEnabled }
    /// #2879: how the words go out. nil: Send is off and says so.
    var askSender: AgentWebAsk.Sender? = AgentWebAsk.through()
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
        let engine = ready()
        guard endPagesOfNamesake(registry.from?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") else { throw ControlError(Self.namesakeHas, code: "busy") }
        var url = "", id: String?
        if case .string(let s)? = args["url"] { url = WebAddress.origin(URL(string: s)) }
        if case .string(let s)? = args["block"] { id = s }
        let call = Call(asked: url)
        // Another session's block, or one the person has not shared, is refused by the engine; nothing may show on it.
        if let id, engine.sharing(of: id) != .unshared, let key = key(of: id), key.name == registry.from?.trimmingCharacters(in: .whitespacesAndNewlines) { begin(call, on: id) }
        defer {
            if let id = call.id {
                change(id) { $0.running -= 1 }
                holder.uses(id)
                looks.acted(id)   // #3519
            }
            refresh()
        }
        return try await Self.$call.withValue(call) { try await engine.run(command, registry, args) }
    }

    private func ready() -> any AgentWebEngine {
        if let engine { return engine }
        let engine = makeEngine(self)
        self.engine = engine
        engine.whenPagesChange { [weak self] in self?.carries.look() }   // #3516
        signIns.onChange = { [weak self] in self?.refresh() }
        engine.signIns?.seams.ring = { [weak self, weak requests = engine.signIns] id in self?.ring(id) { requests?.rings(id) == true } }
        signIns.follow(engine.signIns)
        return engine
    }

    private func begin(_ call: Call, on id: String) {
        guard call.id == nil else { return }
        call.id = id
        idle[id] = nil   // #2796: it can be over before the next look
        change(id) { $0.running += 1 }
        holder.uses(id)   // #3352: before the command acts
    }

    // MARK: WebBlockHost

    /// "Shown" is a pane on screen: openWebPane answers for the layout that is shown now, so a pane that is only in another
    /// layout, too small to be drawn or behind a zoom is refused or opened here too. A tab that is not in front counts as
    /// shown: the person sees the tab.
    /// #3352: for a command, a session that has a browser pane somewhere keeps its pages in it, seen or not; nothing on screen
    /// changes for that. One without any is refused as before.
    func place(_ id: String, beside session: String) -> WebPlacement {
        typealias Refusal = AgentWindowModel.BesideRefusal
        guard let key = key(of: id) ?? live(session)?.key else { return .notShown(reason: Refusal.besideNotShown.rawValue) }
        guard let m = ControlSessions.model(), ControlSessions.windowOpen() else { return .notShown(reason: Refusal.windowClosed.rawValue) }
        let before = Set(m.layout.order)
        // #2792: hidden by the person, also right after their Return in a draft: it stays so.
        let isHidden = m.hidesWebPane(of: key)
        var isUnseen = isHidden
        switch m.openWebPane(of: key, byAgent: Self.persons == nil || isHidden) {
        case .failure(let why):
            guard Self.persons == nil, holder.isOn, why != .splitsOff, why != .windowClosed, hasPane(key, m) else { return .notShown(reason: why.rawValue) }
            isUnseen = true
        case .success(let made): if let made { opened[key] = (made, before) }
        }
        late.remove(key)
        var mine = pages[key] ?? Pages()
        if !mine.tabs.contains(where: { $0.id == id }) { mine.tabs.append(Tab(id: id)) }
        if mine.front == nil { mine.front = id }
        if let (field, asked) = Self.persons, let i = mine.tabs.firstIndex(where: { $0.id == id }) {
            (mine.tabs[i].field, mine.tabs[i].asked, mine.tabs[i].moving, mine.front) = (field, asked, 1, id)
            if let draft = drafts[key], draft.id == field { (mine.tabs[i].asks, drafts[key]) = (draft.asks, nil) }
            draftTexts[field] = nil
        }
        pages[key] = mine
        if let call = Self.call {
            change(id) { $0.asked = call.asked }
            begin(call, on: id)
        }
        return isUnseen ? .outOfSight : .shown
    }

    /// A browser pane of `key` in any layout.
    private func hasPane(_ key: AgentSessionKey, _ m: AgentWindowModel) -> Bool {
        m.layouts?.webOwners.contains(key) == true || m.layout.pane(showing: .web(dir: key.dir, name: key.name)) != nil
    }

    /// #3352: a page that nobody sees goes to the holder before it loads.
    func made(_ id: String) { holder.look() }

    func remove(_ id: String) {
        guard let key = key(of: id), var mine = pages[key], let i = mine.tabs.firstIndex(where: { $0.id == id }) else { return }
        mine.tabs.remove(at: i)
        if mine.front == id { mine.front = mine.tabs.isEmpty ? nil : mine.tabs[min(i, mine.tabs.count - 1)].id }
        pages[key] = mine.tabs.isEmpty ? nil : mine   // before the pane goes: paneGone then finds nothing to end
        if drafts[key] != nil { return }   // the person's draft keeps the pane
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
    /// the engine refuses the command. #2952: a page the person has stays, and then the answer is false: the engine would take the
    /// new session for the page's own, so nothing of it may go there before they give the page back or close it.
    private func endPagesOfNamesake(_ name: String) -> Bool {
        guard let key = live(name)?.key else { return true }
        for (other, mine) in pages where other.name == name && other != key { mine.tabs.forEach { if !has($0.id) { end($0.id) } } }
        return !pages.contains { $0.key.name == name && $0.key != key }
    }

    static let namesakeHas = "the person has the page of an earlier session with your session's name; nothing was sent, and trying again does not help before they give it back or close it"
    static let youHaveNamesakes = "You have the page of an earlier session with this name. Give it back to Claude or close it, then try again."

    func live(_ name: String) -> AgentSession? {
        let hits = (try? ControlSessions.store())?.sessions.filter { $0.name == name } ?? []
        return hits.count == 1 ? hits.first : nil
    }

    // MARK: the pane

    /// The window's model is new: once per window, before it is on screen.
    func attach(_ m: AgentWindowModel) {
        m.webPaneGone = { [weak self] in self?.paneGone($0) }
        // #2853: the drafts went with their window, and so do the panes made for them.
        late.formUnion(drafts.keys.filter { opened[$0] != nil && pages[$0] == nil })
        clearDrafts()
        opened = [:]
        // Nobody was told of the panes that went with no window, or with layouts that could not be read.
        if let owners = m.layouts?.webOwners { for key in pages.keys where !owners.contains(key) { paneGone(key) } }
        if !isOn() { late.formUnion(m.layouts?.webOwners ?? []) }
        looksSoon()   // #2796
        closeLate(m)
        // On the next turn: the form also closes in the middle of a pick, which has its own layout to write first.
        formClosed = m.$newSession.map { $0 == nil }.removeDuplicates().dropFirst().filter { $0 }.receive(on: DispatchQueue.main)
            .sink { [weak self, weak m] _ in MainActor.assumeIsolated { if let m { self?.closeLate(m) } } }
    }

    /// Those that still cannot close stay for the next time.
    private func closeLate(_ m: AgentWindowModel) {
        guard let owners = m.layouts?.webOwners else { return }
        for key in late where pages[key] != nil || drafts[key] != nil || !owners.contains(key) || keys(m, { m.closeWebPane(of: key) }) { late.remove(key) }
    }

    /// #2849: a pane that closes for any other reason than the person's own act gives the keyboard to no other pane.
    private func keys(_ m: AgentWindowModel, _ body: () -> Bool) -> Bool { personCloses ? body() : m.keepingKeys(body) }

    /// Runs in the middle of a layout change: it ends the pages and nothing else.
    private func paneGone(_ key: AgentSessionKey) {
        opened[key] = nil
        let was = personCloses
        personCloses = ControlSessions.model()?.keysStay != true
        defer { personCloses = was }
        if let draft = drafts.removeValue(forKey: key) { draftTexts[draft.id] = nil }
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
        let keys = ControlSessions.model()?.webKeys, typed = keys?.typesAddress == true || keys?.typedAsk != nil
        if typed { keys?.leaveAddress(); keys?.leaveAsk() }   // the field goes with its tab
        askWants = nil
        if drafts[key]?.isFront == true { drafts[key]?.isFront = false }
        pages[key]?.front = id
        if typed { keys?.give() }
    }

    // MARK: the person's own pages (#2853)

    nonisolated static let resends = "Going there would send a form again, so the page stays."
    static let sessionOver = "The session does not run any more."

    /// The person can open pages beside `key`: the switch is on and it runs on this Mac, the only one of its name (the engine
    /// knows a session by its name).
    func offers(_ key: AgentSessionKey) -> Bool { AgentPaneLayout.splitsEnabled && isOn() && live(key.name)?.key == key }

    /// #2861: the browser pane of `key` has something the person opened: a page, shared or not, or a draft. #2952: or a page of
    /// Claude that they have.
    func hasPersons(_ key: AgentSessionKey) -> Bool { drafts[key] != nil || pages[key]?.tabs.contains { $0.field != nil || has($0.id) } == true }

    /// The draft of `key`, when it is what its pane shows.
    func frontDraft(_ key: AgentSessionKey) -> Draft? { drafts[key].flatMap { $0.isFront || pages[key]?.shown == nil ? $0 : nil } }

    /// The page in front of `key`'s pane; none behind a draft.
    func front(_ key: AgentSessionKey) -> Tab? { frontDraft(key) == nil ? pages[key]?.shown : nil }

    /// The globe, the menu item and the plus: a draft in front of the session's browser pane, which opens for it, and the
    /// keyboard in its address. No place: `pane`, where the person clicked, says why. False: nothing opened.
    @discardableResult func draft(for key: AgentSessionKey, in m: AgentWindowModel, from pane: UUID? = nil) -> Bool {
        guard offers(key) else { return false }
        let before = Set(m.layout.order)
        switch m.openWebPane(of: key) {
        case .failure(let why):
            m.refuseWebPane(why.words, at: pane)
            return false
        case .success(let made): if let made { opened[key] = (made, before) }
        }
        late.remove(key)
        m.webKeys?.drop()   // before its page gets hidden: AppKit would hand the keyboard to the next key view
        var draft = drafts[key] ?? Draft()
        draft.isFront = true
        drafts[key] = draft
        if let web = m.layout.pane(showing: .web(dir: key.dir, name: key.name)) { m.focusPane(web) }
        return askDraft(key)
    }

    /// #3352: the mark on the globe of `pane`: the browser pane of `key` is drawn again. Its zoom ends for that; a pane that is only
    /// in another layout opens here.
    /// #2792: or the person hid it.
    func bringBack(_ key: AgentSessionKey, in m: AgentWindowModel, from pane: UUID) {
        if m.layout.zoomed != nil, !m.layout.hides(.web(dir: key.dir, name: key.name)) { AgentWindowControls.runPane(.action(.zoom), pane: pane, in: m) }
        let before = Set(m.layout.order)
        switch m.openWebPane(of: key) {
        case .failure(let why): m.refuseWebPane(why.words, at: pane)
        case .success(let made): if let made { opened[key] = (made, before) }
        }
        holder.soon()
    }

    // MARK: hide and show (#2792)

    /// What a press of the globe in the header of the session `key` does in `m`.
    enum Press { case open, show, hide }

    func press(_ key: AgentSessionKey, in m: AgentWindowModel) -> Press {
        let web = PaneTarget.web(dir: key.dir, name: key.name)
        if let pane = m.layout.pane(showing: web) { return !m.shownPanes.contains(pane) ? .show : m.layout.hiding(web) == nil ? .open : .hide }
        return m.hidesWebPane(of: key) ? .show : .open
    }

    /// The pane goes, its pages and a draft stay.
    func hide(_ key: AgentSessionKey, in m: AgentWindowModel) {
        m.webKeys?.leaveAddress()
        m.webKeys?.leaveAsk()
        m.hideWebPane(of: key)
        holder.soon()
    }

    /// The shortcut: the globe's press, for the session of the focused pane; in the browser pane it hides that.
    func toggle(in m: AgentWindowModel) {
        let pane = m.layout.focused
        guard let key = AgentWindowControls.webKey(m, pane: pane) else { return }
        switch press(key, in: m) {
        case .hide: AgentWindowControls.runPane(.webHide, pane: pane, in: m)
        case .show: AgentWindowControls.runPane(.webShow, pane: pane, in: m)
        case .open:
            if m.webOwner(pane) != nil { return }
            if holder.away.contains(key) { AgentWindowControls.runPane(.webShow, pane: pane, in: m) } else { openAddress(in: m) }
        }
    }

    /// The page waits for the person, which the globe says while its pane is hidden: they have it, or Claude points at something
    /// on it. #3253: a sign-in the session asks for goes here too.
    func waitsForPerson(_ tab: Tab) -> Bool { has(tab.id) || engine?.pointing(of: tab.id) != nil || engine?.question(of: tab.id) != nil }

    /// The person moved to the pane of a draft: the keyboard goes into its address. False: no draft is in front.
    @discardableResult func askDraft(_ key: AgentSessionKey) -> Bool {
        guard let draft = frontDraft(key) else { return false }
        wants = draft.id
        drafts[key]?.asks += 1
        return true
    }

    /// Asked by the field once it is in a window: the person may have moved on meanwhile.
    func takesKeys(_ field: UUID) -> Bool {
        guard wants == field else { return false }
        wants = nil
        guard let m = ControlSessions.model(), m.newSession == nil, let key = m.webOwner(m.layout.focused) else { return false }
        return (frontDraft(key)?.id ?? front(key)?.field) == field
    }

    /// #2862: the shortcut. In a browser pane the keyboard goes into the address, over an agent's page into that of a draft; in
    /// any other pane it is the globe. Nothing opens: nothing, and the sidebar keeps the keys it had (#2861).
    func openAddress(in m: AgentWindowModel) {
        let pane = m.layout.focused, was = m.keyFocus
        m.keyFocus = .pane   // before: the keyboard follows the focus into the pane that opens
        guard let key = m.webOwner(pane) else {
            if case let .session(dir, name)? = m.focusedTarget, draft(for: AgentSessionKey(dir: dir, name: name), in: m, from: pane) { return }
            m.keyFocus = was
            return
        }
        if let keys = m.webKeys, keys.typesAddress { keys.typedField?.selectAll(nil); return }
        guard let tab = front(key), let field = tab.field else {
            if !draft(for: key, in: m, from: pane) { m.keyFocus = was }
            return
        }
        wants = field
        change(tab.id) { $0.asks += 1 }
    }

    /// The x of a draft.
    func closeDraft(_ key: AgentSessionKey) {
        guard let draft = drafts[key] else { return }
        let was = personCloses, keys = ControlSessions.model()?.webKeys
        personCloses = true
        defer { personCloses = was }
        let typed = keys?.typesAddress == true && frontDraft(key) != nil
        if typed { keys?.leaveAddress() }
        drafts[key] = nil
        draftTexts[draft.id] = nil
        if pages[key] == nil { if opened[key] != nil { closePane(key) } } else if typed { keys?.give() }
    }

    private func clearDrafts() { (drafts, draftTexts, wants) = ([:], [:], nil) }

    private func tab(_ field: UUID) -> Tab? { pages.values.lazy.compactMap { $0.tabs.first { $0.field == field } }.first }

    func typed(_ text: String, in field: UUID) { if drafts.values.contains(where: { $0.id == field }) { draftTexts[field] = text } }

    /// The field while nobody types in it.
    func shownAddress(_ field: UUID) -> String { tab(field)?.address ?? draftTexts[field] ?? "" }

    /// The field while the person types: with path and query, which nothing else may show.
    func wholeAddress(_ field: UUID) -> String { tab(field).flatMap { engine?.fullAddress(of: $0.id) } ?? shownAddress(field) }

    /// Escape.
    func escape(_ field: UUID) {
        if let key = drafts.first(where: { $0.value.id == field })?.key { closeDraft(key) } else { leave(field) }
    }

    /// Tab, and Escape in the address of a page: the page gets the keyboard. A draft has none to give it to.
    func leave(_ field: UUID) {
        guard tab(field) != nil else { return }
        let keys = ControlSessions.model()?.webKeys
        keys?.leaveAddress()
        keys?.give()
    }

    /// Return. `stays`: the keyboard is still in the field and the text is the one sent; only then the loaded page gets it.
    func submit(_ text: String, in field: UUID, stays: @escaping @MainActor () -> Bool = { false }) {
        if !isOn() { return switched(on: false) }   // turned off by something else than the switch
        if let id = tab(field)?.id { return move(id, stays) { await $0.go(id, to: text) } }
        guard let key = drafts.first(where: { $0.value.id == field })?.key else { return }
        say(nil, in: field)
        guard live(key.name)?.key == key else { return say(Self.sessionOver, in: field) }
        guard endPagesOfNamesake(key.name) else { return say(Self.youHaveNamesakes, in: field) }
        let engine = ready()
        let asked = if case .address(let whole) = WebTyped(text) { WebAddress.origin(URL(string: whole)) } else { "" }
        Task {
            guard drafts[key]?.id == field else { return }   // closed in the same moment, or a second Return: the first one placed the page
            let answer = await Self.$persons.withValue((field, asked)) { await engine.openForPerson(beside: key.name, address: text) }
            ended(answer, in: field, hadPage: false, stays)
        }
    }

    /// #3223: also a page Claude opened, from its card. That page stays Claude's: only a press on it takes it over.
    func reload(_ id: String) { move(id, { false }) { await $0.reload(id) } }

    func step(_ id: String, back: Bool) {
        guard let engine, let field = pageField(id) else { return }
        closeWindow(of: id)   // #3265
        say(nil, in: field)
        if back { engine.back(id) } else { engine.forward(id) }
        refresh()
    }

    func stop(_ id: String) {
        engine?.stop(id)
        refresh()
    }

    private func pageField(_ id: String) -> UUID? { tab(of: id)?.field }

    private func tab(of id: String) -> Tab? { key(of: id).flatMap { pages[$0]?.tabs.first { $0.id == id } } }

    private func move(_ id: String, _ stays: @escaping @MainActor () -> Bool, _ run: @escaping @MainActor (any AgentWebEngine) async -> WebPersonAnswer) {
        closeWindow(of: id)   // #3265
        guard let engine, let was = tab(of: id) else { return }
        let asked = WebAddress.origin(URL(string: engine.fullAddress(of: id) ?? ""))   // `refresh` asks it for a page of the person only
        change(id) {
            ($0.said, $0.moving) = (nil, $0.moving + 1)
            if !asked.isEmpty { $0.asked = asked }
        }
        Task {
            let answer = await run(engine)
            ended(answer, on: id, in: was.field, hadPage: was.phase == .page, stays)
        }
    }

    /// `id` nil: the open of a new page. `field` nil: a page Claude opened.
    private func ended(_ answer: WebPersonAnswer, on id: String? = nil, in field: UUID?, hadPage: Bool, _ stays: @MainActor () -> Bool) {
        func now() -> Tab? { id.map { self.tab(of: $0) } ?? field.flatMap { self.tab($0) } }
        func say(_ text: String) { self.say(text, on: now(), in: field) }
        if let id = now()?.id { change(id) { $0.moving -= 1 } }
        refresh()
        switch answer {
        case .loaded: if let field, stays() { leave(field) }
        case .failed(_, let reason): say(Self.failed(now()?.asked ?? "", reason, hadPage: hadPage))
        case .refused(let why): say(Self.sentence(why))
        case .notShown(let reason): say(AgentWindowModel.BesideRefusal(rawValue: reason)?.words ?? Self.sentence(reason))
        case .over: break
        }
    }

    /// `address` without the path: the line can be read by others than the person.
    static func failed(_ address: String, _ reason: String, hadPage: Bool) -> String {
        "\(address.isEmpty ? "The page" : OutsideText.shown(address, max: 200)) did not load (\(OutsideText.shown(reason, max: 200)))."
            + (hadPage ? " The page before it, its history and its sign-ins are closed." : "") + " Reload tries the address again."
    }

    /// The engine's few words.
    static func sentence(_ why: String) -> String {
        let text = OutsideText.shown(why, max: 300)
        return text.prefix(1).uppercased() + text.dropFirst() + "."
    }

    private func say(_ text: String?, in field: UUID) { say(text, on: tab(field), in: field) }

    private func say(_ text: String?, on tab: Tab?, in field: UUID?) {
        if let tab {
            if tab.said != text { change(tab.id) { $0.said = text } }
        } else if let key = drafts.first(where: { $0.value.id == field })?.key {
            if drafts[key]?.said != text { drafts[key]?.said = text }
        } else { return }
        if let text { RecorderView.announce(text) }
    }

    /// The Strict switch. It counts from the next open; the session's new pages follow it, its other open ones do not.
    func setStrict(_ on: Bool, for id: String) {
        engine?.setStrict(on, for: id)
        refresh()
    }

    /// #2862: Share with Claude and Stop Sharing, for a page the person opened. Off ends what an agent runs on it (the engine).
    func share(_ on: Bool, for id: String) {
        if asks[id]?.didShare == true { asks[id]?.didShare = false }   // #2879: now it is the person's choice
        engine?.setShared(on, for: id)
        holder.look()   // #3352: out of it at once
        refresh()
    }

    /// #2952: the person has the page right now. What a tab shows (`isTaken`) is as old as the last refresh.
    private func has(_ id: String) -> Bool { engine?.taking(of: id) != nil }

    /// Give Back to Claude: whatever they did on the page before this press.
    func giveBack(_ id: String) {
        engine?.giveBack(id, as: nil)
        refresh()
    }

    /// An item of a tab's menu.
    func choose(_ item: AgentWebTabItem, for id: String) {
        switch item.verb {
        case .strict: setStrict(!item.on, for: id)
        case .share: share(!item.on, for: id)
        case .giveBack: giveBack(id)
        case .allow: allow(id)   // #3622
        case .endSignIn: if let login = signIns.login(of: id) { signIns.end(login) }
        case .ask:   // the bar shows, and its field gets the keyboard, only under the page in front
            if let key = key(of: id), front(key)?.id != id { select(id) }
            ask(id)
        }
    }

    /// A tab's close button. #2861: while they type in its address, the page now in front gets the keyboard, as in select.
    func close(_ id: String) {
        personCloses = true
        defer { personCloses = false }
        let keys = ControlSessions.model()?.webKeys, typed = pageField(id).map { $0 == keys?.typedAddress } == true || keys?.typedAsk == id
        if typed { keys?.leaveAddress(); keys?.leaveAsk() }
        end(id)
        if typed { keys?.give() }
    }

    private func end(_ id: String) {
        engine?.close(id)   // does not call `remove`: only the commands do
        remove(id)
    }

    /// The switch in Settings. Off ends every page and closes every browser pane, also one without pages.
    func switched(on: Bool) {
        ControlSessions.model()?.objectWillChange.send()   // the globe and its menu item come or go
        if on { return }
        clearDrafts()
        let engine = self.engine, m = ControlSessions.model()
        self.engine = nil
        (pages, opened, late) = ([:], [:], [])
        engine?.closeAll()
        signIns.follow(nil)
        guard let m else { return }   // no window: attach
        late = m.layouts?.webOwners ?? []
        closeLate(m)
    }

    // MARK: pages that nobody needs (#2796)

    /// So long a page is idle before it is closed to save memory.
    static let unloadsAfter = Duration.seconds(30 * 60)
    /// And so long a list may take that is asked for then, before the next one is.
    static let asksAgainAfter = Duration.seconds(60)

    deinit { timer?.cancel() }

    /// After anything that can begin or end an idle time: the sessions, the pages, what is on screen. On the next turn, because
    /// some of these come in the middle of a view's update or before the new value is there.
    func looksSoon() {
        if willLook { return }
        willLook = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.willLook = false
                self?.look()
            }
        }
    }

    /// Counts anew for what is not idle now, and sets the timer. A page that is due is closed only on a list that was read after
    /// that (`isFresh`): the one that is here can be from before the Mac slept. No list comes: it stays, and the timer asks again.
    private func look(isFresh: Bool = false) {
        follow(try? (pages.isEmpty ? nil : ControlSessions.store()))
        let now = clock()
        var still: [String: ContinuousClock.Instant] = [:]
        for (key, mine) in pages where hasEnded(session: key.name) {
            for tab in mine.tabs where isIdle(tab) { still[tab.id] = idle[tab.id] ?? now }
        }
        idle = still
        let due = still.filter { $0.value.duration(to: now) >= Self.unloadsAfter }.keys
        if due.isEmpty { return arm(still.values.min()?.advanced(by: Self.unloadsAfter)) }
        if isFresh { return due.forEach { unload($0) } }   // the pages changed: the next look sets the timer for the rest
        if let question, question.duration(to: now) < Self.asksAgainAfter { return arm(question.advanced(by: Self.asksAgainAfter)) }
        question = now
        arm(now.advanced(by: Self.asksAgainAfter))
        freshList { [weak self] in self?.answered(now) }
    }

    /// Too late is no answer: that list too can be from before a sleep.
    private func answered(_ at: ContinuousClock.Instant) {
        guard question == at, at.duration(to: clock()) < Self.asksAgainAfter else { return }
        question = nil
        look(isFresh: true)
    }

    /// Another store than before: nobody saw the sessions in between.
    private func follow(_ store: AgentIslandStore?) {
        guard store !== listStore else { return }
        (listStore, idle) = (store, [:])
        lists = store.map { store in
            store.$sessions.map { _ in }.merge(with: store.$actions.map { _ in }).sink { [weak self] _ in MainActor.assumeIsolated { self?.looksSoon() } }
        }
    }

    /// Words or a pick for Claude under the page are the person's work on it.
    private func isIdle(_ tab: Tab) -> Bool {
        guard tab.field == nil, tab.running == 0, tab.moving == 0, asks[tab.id] == nil, let engine, engine.isSpare(tab.id), !holder.isLooked(tab.id) else { return false }
        return !AgentWebPageView.isSeen(engine.view(for: tab.id))
    }

    private func arm(_ at: ContinuousClock.Instant?) {
        if at == armed { return }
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

    /// The block ends as by any close; the tab stays.
    private func unload(_ id: String) {
        guard let engine, let state = engine.state(of: id), let address = engine.fullAddress(of: id) else { return }
        let left = Tab.Unloaded(address: address, title: state.title, strict: engine.opensStrict(id) == true)
        change(id) {
            if !state.address.isEmpty { $0.asked = state.address }
            ($0.unloaded, $0.said) = (left, nil)
        }
        engine.close(id)
        refresh()
    }

    /// The person's press on an unloaded page. It did not load: it is unloaded again, and the line over it says why.
    func openAgain(_ id: String) {
        if !isOn() { return switched(on: false) }   // turned off by something else than the switch
        guard let engine, let key = key(of: id), let left = pages[key]?.tabs.first(where: { $0.id == id })?.unloaded else { return }
        change(id) { ($0.unloaded, $0.said, $0.moving) = (nil, nil, $0.moving + 1) }
        Task {
            guard self.key(of: id) != nil else { return }   // closed in the same moment
            let answer = await engine.openAgain(id, beside: key.name, address: left.address, strict: left.strict)
            change(id) { $0.moving -= 1 }
            let why: String
            switch answer {
            case .loaded, .over: return refresh()
            case .failed(_, let reason): why = "The page did not load (\(OutsideText.shown(reason, max: 200)))."
            case .refused(let reason), .notShown(let reason): why = Self.sentence(reason)
            }
            guard self.key(of: id) != nil else { return }
            engine.close(id)
            change(id) { ($0.unloaded, $0.said) = (left, why) }
            refresh()
            RecorderView.announce(why)
        }
    }

    // MARK: what the tabs show

    /// The engine tells of no change, so the pane asks while it is on screen (AgentWebPageView), and every command at its end.
    func refresh() {
        var now = pages, resent = false, took = false, news: WebNotice?, asked: WebQuestion?, ofWindow: String?
        for key in now.keys {
            for i in now[key]?.tabs.indices ?? 0..<0 {
                guard let id = now[key]?.tabs[i].id else { continue }
                let loaded = now[key]?.tabs[i].state?.isLoading == true
                now[key]?.tabs[i].state = engine?.state(of: id)
                if let said = now[key]?.tabs[i].sees(engine?.window(of: id), at: clock()) { ofWindow = said }   // #3265
                now[key]?.tabs[i].opensStrict = engine?.opensStrict(id)
                now[key]?.tabs[i].sharing = engine?.sharing(of: id)
                let theirs = has(id)
                if theirs, now[key]?.tabs[i].isTaken == false { took = true }
                now[key]?.tabs[i].isTaken = theirs
                now[key]?.tabs[i].pointing = engine?.pointing(of: id)
                now[key]?.tabs[i].view = engine?.view(for: id).map(ObjectIdentifier.init)
                let notice = engine?.notice(of: id)
                if let notice, notice != now[key]?.tabs[i].notice { news = notice }
                now[key]?.tabs[i].notice = notice
                let act = now[key]?.tabs[i].isUsed == true ? engine?.acting(of: id) : nil
                now[key]?.tabs[i].act = act
                now[key]?.tabs[i].login = signIns.login(of: id)
                let question = engine?.question(of: id)   // #3622
                if let question, question != now[key]?.tabs[i].question { asked = question }
                now[key]?.tabs[i].question = question
                now[key]?.tabs[i].refusedHost = engine?.refusedHost(of: id)
                guard let was = now[key]?.tabs[i] else { continue }
                if was.field == nil {
                    // #3223: what the last reload of Claude's page said is old once a page is there or Claude opens one.
                    if was.said != nil, was.phase == .page || was.phase == .loading { now[key]?.tabs[i].said = nil }
                    continue
                }
                let moves = engine?.moves(of: id), asked = WebAddress.origin(URL(string: engine?.fullAddress(of: id) ?? ""))
                now[key]?.tabs[i].moves = moves
                if !asked.isEmpty { now[key]?.tabs[i].asked = asked }
                if was.moving == 0, was.state?.isLoading == true, !loaded { now[key]?.tabs[i].said = nil }   // the page went on by itself
                if moves?.wouldResend == true, was.moves?.wouldResend != true { resent = true }
            }
        }
        if now != pages { pages = now }
        holder.waits()   // #3391: a page taken and given back between two refreshes changes no tab
        refreshAsks()
        if resent { RecorderView.announce(Self.resends) }
        if took { RecorderView.announce(AgentWebPane.takenSpoken) }
        if let news { RecorderView.announce(AgentWebPane.text(of: news)) }
        if let asked { RecorderView.announce(AgentWebQuestions.sentence(asked)) }
        if let ofWindow { RecorderView.announce(ofWindow) }
    }

    /// #2954: the ring around it is on screen: said once, also when the person comes back to its tab.
    func saysPoint(_ told: WebPointing, on id: String) {
        guard let key = key(of: id), pages[key]?.tabs.first(where: { $0.id == id })?.saidPoint != told.number else { return }
        change(id) { $0.saidPoint = told.number }
        RecorderView.announce("\(AgentWebPane.pointsText): \(told.note)")
    }

    func key(of id: String) -> AgentSessionKey? { pages.first { $0.value.tabs.contains { $0.id == id } }?.key }

    /// #3516: the blocks of `key` for a device of the person, as the engine has them now and not as the last refresh found them.
    func deviceBlocks(of key: AgentSessionKey) -> [DchWeb.Block] {
        (pages[key]?.tabs ?? []).map { tab in
            var now = tab
            (now.state, now.moves, now.sharing) = (engine?.state(of: tab.id), engine?.moves(of: tab.id), engine?.sharing(of: tab.id))
            let state: DchWeb.Block.State = switch now.phase {
            case .loading: .loading
            case .page: .page
            case .failed: .failed
            case .crashed: .crashed
            case .unloaded: .unloaded
            }
            return DchWeb.Block(id: tab.id, title: now.title, address: now.address, state: state, isStrict: now.isStrict || now.unloaded?.strict == true,
                                isPersons: now.field != nil, isUnshared: now.isUnshared || now.sharing == .unshared, isTaken: has(tab.id),
                                page: state == .page ? engine?.devicePage(of: tab.id) : nil)
        }
    }

    /// #3519: the view of a page that can be drawn for the iPhone. While the Agents window is closed nothing is.
    func pictureView(of id: String) -> WebBlockView? {
        guard ControlSessions.model() != nil, ControlSessions.windowOpen() else { return nil }
        return engine?.view(for: id) as? WebBlockView
    }

    func picture(of id: String, until end: ContinuousClock.Instant) async -> Result<WebDeviceDrawn, WebReadFailure> {
        guard let view = pictureView(of: id) else { return .failure(.stale) }
        return await WebDeviceDrawn.taken(of: view, until: end)
    }

    /// #3520: the person acts on the page from their iPhone. A picture for a request that waits follows at once.
    func act(_ act: WebDeviceAct, on id: String, device: String, fits: @escaping @MainActor () -> Bool) async -> WebDeviceActed {
        guard let view = pictureView(of: id), let engine else { return .noPage }
        let answer = await engine.act(act, on: id, device: device, document: looks.document(of: act.number, id, device: device, in: view),
                                      saw: looks.stood(in: act.number, id, device: device, of: view), fits: fits)
        looks.acted(id)
        refresh()
        return answer
    }

    private func change(_ id: String, _ body: (inout Tab) -> Void) {
        guard let key = key(of: id), let i = pages[key]?.tabs.firstIndex(where: { $0.id == id }), var tab = pages[key]?.tabs[i] else { return }
        body(&tab)
        pages[key]?.tabs[i] = tab
    }
}

extension AgentWindowModel.BesideRefusal {
    /// #2853: for the person, who asked for a browser pane.
    var words: String {
        switch self {
        case .splitsOff, .windowClosed: "A browser pane cannot open now."
        case .formOpen: "Close the New session form first, then open the browser pane."
        case .zoomed: "A zoomed pane has no room beside it. Unzoom it first, then open the browser pane."
        case .besideNotShown: "The session is not on screen, so its browser pane has no place."
        case .paneCap: PaneRefusal.cap.notice ?? ""
        case .noRoom: PaneRefusal.noRoom.notice ?? ""
        case .layoutCap: PaneRefusal.layoutCap.notice ?? ""
        case .fieldOpen: "A field in Agent Sessions has the keyboard, and the browser pane would close it. Finish there first, then open the browser pane."
        }
    }
}

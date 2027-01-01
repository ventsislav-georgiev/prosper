import Foundation
import ProsperControl
import ProsperTerminal
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
import UniformTypeIdentifiers

/// #1809: Agent Sessions over the control channel: sessions.list/new/stop/restart/focus, layout.set and
/// layout.beside (#2789). Every command
/// takes the window's own path (the agent window is the superset): Stop and Restart the confirm strip's gate check and
/// the model's `stopSession`/`restartSession` (the island controller's methods); New the New session form; Focus a
/// sidebar pick (#1846: the keys stay put); layout.set the Layouts "+" (newLayout), a pick, Split Right and a pick. Work runs on demand only: no
/// observer, no poll. Only structured commands with arguments live here: parameterless actions are #1818's.
@MainActor
enum ControlSessions {
    /// The Agent Sessions window's model; nil while the window was never opened (or was torn down).
    static var model: @MainActor () -> AgentWindowModel? = { AgentsWindow.shared.model }
    /// The island's store, for list/stop/restart with no window open; nil while Agent Island is off.
    static var islandStore: @MainActor () -> AgentIslandStore? = { AgentIslandController.shared.store }
    /// The window shown (the menu item's `show`, AgentsWindow.swift:102) and its model; nil (nothing shown) while the
    /// island is off. sessions.focus always; sessions.new and layout.set only while the window has no model yet.
    /// #1846 n133: quietly: an inactive Prosper is not activated (DockPolicy.presentQuietly).
    static var showWindow: @MainActor () -> AgentWindowModel? = {
        guard AgentIslandController.shared.store != nil else { return nil }
        AgentsWindow.shared.show(quietly: true)
        return AgentsWindow.shared.model
    }
    /// The person's show (the menu item's `show`, not quietly: DockPolicy.present registers the window,
    /// activates Prosper and makes the window key) and its model; nil (nothing shown) while the island is off.
    static var showForPerson: @MainActor () -> AgentWindowModel? = {
        guard AgentIslandController.shared.store != nil else { return nil }
        AgentsWindow.shared.show()
        return AgentsWindow.shared.model
    }

    /// #2789: the window open for the person (a closed one keeps its model for a while, #1784). Read by layout.beside,
    /// which never opens it.
    static var windowOpen: @MainActor () -> Bool = { AgentsWindow.shared.isOpen }

    nonisolated static let agents = DCHControlSessions.agents   // #2738: sessions.new's, defined in the engine
    nonisolated static let layouts = ["side-by-side"]
    static let islandOff = "Agent Island is off: turn it on in Settings > Extensions"
    /// #2859: never what is typed. Only an agent's command is refused, not its undo (the person's click). #2861: also when a
    /// page the person opened would end, so the words fit both and tell of neither.
    static let fieldOpen = AgentWindowModel.BesideRefusal.fieldOpen.rawValue
    static let formOpen = "the New session form is open in Agent Sessions: finish or cancel it first"

    // MARK: - Lookup

    static func store() throws -> AgentIslandStore {
        guard let s = model()?.store ?? islandStore() else { throw ControlError(islandOff) }
        return s
    }

    /// A live local session by its dch name (exact), else by its shown title (case folded). Two matches: ambiguous.
    /// #2736: DCHControl.session's lookup (shared with the engine's port).
    static func session(_ name: String, in st: AgentIslandStore) throws -> AgentSession {
        try DCHControl.session(name, in: st.sessions)
    }

    /// #2047: the shown title of the one live local session named `name` (a client's DCH_SESSION), nil when none or two.
    static func sender(_ name: String) -> String? {
        guard let st = model()?.store ?? islandStore() else { return nil }
        let hits = st.sessions.filter { $0.name == name }
        return hits.count == 1 ? hits.first?.title : nil
    }

    static func string(_ args: [String: ControlJSON], _ key: String) -> String? {
        guard case .string(let s)? = args[key] else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    static func required(_ args: [String: ControlJSON], _ key: String) throws -> String {
        guard let s = string(args, key) else { throw ControlError("argument '\(key)' is empty") }
        return s
    }

    /// #1809 (b): the window's model, the window opened through the menu's show path when it has none yet.
    static func window() throws -> (AgentWindowModel, AgentIslandStore) {
        guard let m = model() ?? showWindow(), let st = m.store else { throw ControlError(islandOff) }
        return (m, st)
    }

    // MARK: - sessions.list

    /// {"sessions": [{name, title, state, agent, cwd, pane, action}]}: the store's order; `pane` the 1-based pane
    /// of the window's active layout that shows it (null: none, or no window); `agent` dch's --ls-json `agent` (#1996):
    /// "claude", "codex", or null when neither runs; from an older dch that sends none, "claude" when dch maps a Claude
    /// Code session, else dch's harness title, else null.
    /// #2736: the rows are DCHControl.listJSON's (shared with the engine's port); the pane and the action are the app's.
    static func list() throws -> ControlJSON {
        let st = try store(), layout = model()?.layout
        return DCHControl.listJSON(st.sessions, pane: { s in
            layout.flatMap { l in
                l.pane(showing: .session(dir: s.key.dir, name: s.name)).flatMap { l.order.firstIndex(of: $0) }
            }
        }, action: { st.actions[$0.key] })
    }

    // MARK: - sessions.stop / sessions.restart

    /// The confirm strip's answer without the question (AgentWindowModel.confirm): the menu's gate, then the model's
    /// seam (the island controller's restart/stop with sayBusy); no window: the controller itself, the seam's default.
    static func run(_ verb: AgentWindowVerb, _ args: [String: ControlJSON]) throws -> ControlChange {
        let launch = try Self.launch(args)   // #2786: none for a stop (its command takes no such argument)
        let st = try store(), s = try session(try required(args, "name"), in: st), m = model()
        if let why = AgentWindowControls.notRun(AgentWindowControls.menu(s, store: st), verb) { throw ControlError(why) }
        let restart = verb == .restart
        // #1996: dch's `agent` decides; a row without one (an older dch) is a Claude when dch mapped it.
        if !launch.args.isEmpty, let why = launchRefusal(s.title, codex: AgentIsland.runsCodex(s, records: []),
                                                         claude: s.agent.map { $0 == "claude" } ?? (s.claudeSessionID?.isEmpty == false), in: st) {
            throw ControlError(why)
        }
        let started = if let m { restart ? m.restartSession(s, launch) : m.stopSession(s) }
            else { restart ? AgentIslandController.shared.restart(s, sayBusy: true, launch: launch) : AgentIslandController.shared.stop(s, sayBusy: true) }
        guard started else { throw ControlError(st.actions[s.key] ?? "\(s.title) is busy: try again") }
        // Neither has an inverse: undo nil, so the notice shows no Undo.
        return ControlChange(summary: s.title, result: .string(s.name), verb: restart ? "restarted" : "stopped", object: s.title)
    }

    /// #2786: sessions.restart's and sessions.resume's model and effort, checked before anything runs: the model by the
    /// Default model setting's own rule (within dch's: one printable word of at most 128 bytes, no leading -), the effort by
    /// sessions.effort's levels. Read as sent: an empty or padded value is refused, never dropped or trimmed.
    static func launch(_ args: [String: ControlJSON]) throws -> AgentIsland.ClaudeLaunch {
        func word(_ key: String, _ refusal: (String) -> String?) throws -> String? {
            guard let v = args[key] else { return nil }
            guard case .string(let s) = v else { throw ControlError("argument '\(key)' must be a string") }
            if let why = refusal(s) { throw ControlError("argument '\(key)': \(why)") }
            return s
        }
        let levels = DCHControlSessions.effortLevels
        return AgentIsland.ClaudeLaunch(
            model: try word("model") { AgentIsland.modelRefusal($0) },
            effort: try word("effort") { levels.contains($0) ? nil : "must be one of " + levels.joined(separator: ", ") })
    }

    /// #2786: why model and effort cannot go to `title`'s relaunch, nil when they can: they are Claude Code's launch flags,
    /// and the dch Prosper calls must know them.
    static func launchRefusal(_ title: String, codex: Bool, claude: Bool, without: String = "does not run Claude Code", far: Bool = false,
                              in st: AgentIslandStore) -> String? {
        if codex { return "\(title) runs Codex: model and effort are Claude Code launch flags" }
        guard claude else { return "\(title) \(without): model and effort are Claude Code launch flags" }
        guard let why = (far ? st.launchFarGate : st.launchFlagsGate).refusal else { return nil }
        let found = st.shim == nil ? ", found \(st.controlDch.map { DchCommand.versionString($0.version) } ?? "none")" : ""
        return "Not run: model and effort (\(why)\(found))"
    }

    // MARK: - sessions.focus

    /// #1864 n181: the person's keys are in (or headed for) the focused pane's terminal, so a retarget of that pane would
    /// swap in another session's view, which takes them (AgentTerminalHostSlot.hold).
    static let keysInPane = "no pane shows that session and the keys are in the focused pane: pick it yourself"

    /// The window shown and the session selected in its sidebar, as a click picks it but the keys stay where they are
    /// (#1846 n133: the person may be typing in another app; #1864: inside keepingKeys, as window.nextNeedsYou). An open
    /// New session form is refused (n135: a pick closes it), and so is a pick that would retarget the focused pane while
    /// the keys are in its terminal (n181: nothing changed). Undo selects the row selected before, skipped when that
    /// would retarget the focused pane while the keys are in it.
    static func focus(_ args: [String: ControlJSON]) throws -> ControlChange {
        let name = try required(args, "name")
        let away = model()?.visible != true   // #2861: before the window shows: nobody typed in it
        guard let m = showWindow(), let st = m.store else { throw ControlError(islandOff) }
        guard m.newSession == nil else { throw ControlError(formOpen) }
        let s = try session(name, in: st), before = m.selection
        guard !retargetsKeys(m, .live(s.key)) else { throw ControlError(keysInPane) }
        guard away || !m.pickEndsTyping(.live(s.key)) else { throw ControlError(fieldOpen) }
        m.keepingKeys { m.select(.live(s.key)) }
        return ControlChange(summary: "focus \(s.title)", result: .string(s.name), verb: "focused", object: s.title, undo: { [weak m] in focusBack(before, m) })
    }

    /// Focus's undo, of a session of this Mac or another: `before` selected again, under keepingKeys, so a session of another
    /// Mac is shown and never attached.
    static func focusBack(_ before: AgentSidebar.RowID?, _ m: AgentWindowModel?) {
        // A live row comes back only while its session is listed (the sidebar's rows may not be built yet).
        guard let before, let m, !retargetsKeys(m, before) else { return ControlChange.undoRefused() }
        if case .live(let k) = before, m.store?.sessions.contains(where: { $0.key == k }) != true { return ControlChange.undoRefused() }
        if case .remote = before, !m.remoteLists(before) { return ControlChange.undoRefused() }   // #3341
        m.keepingKeys { m.select(before) }
    }

    /// #1864: `select(id)` would put another target into the focused pane while its terminal has the keys or a focus
    /// pending (only a terminal view hands them on a swap; with no keys there a retarget moves none, so it stays allowed).
    static func retargetsKeys(_ m: AgentWindowModel, _ id: AgentSidebar.RowID) -> Bool {
        guard m.wouldRetargetFocusedPane(id) else { return false }
        return m.terminal.focusPending || m.terminal.view.map { $0.window?.firstResponder === $0 } == true
    }

    // MARK: - a person's click on a notice

    /// The person's own click on an "Agent changed" notice (ControlNotices.open), never an agent's command:
    /// the window shown, key and Prosper active (`showForPerson`), then the session's sidebar row clicked
    /// (AgentWindowModel.click, the row Button's action: the manual pick, which closes an open New session form, then
    /// the keys into its terminal). None of sessions.focus's guards (formOpen, keysInPane, keepingKeys): those keep an
    /// agent off the person's keys, and this is the person. No live session by that name or title, two of them, or the
    /// island off: nothing is shown and nothing changes.
    /// A local session resumed under a title two sessions share goes by the name it revived as.
    /// #3280: another Mac's session is that Mac's only: its sidebar row clicked, or a line when no row lists it
    /// (#3296: within 8 seconds, for the notice of a session just started comes before that Mac's list); never a
    /// local one of that name or title, and a local one's notice never opens another Mac's. Where the change did not say
    /// the Mac, "<host>:<name>" is another Mac's only when no local session has exactly that name.
    static func open(_ s: ControlNoticeSession) {
        switch s.mac {
        case .this: openHere(s.name)
        case .other(let host): AgentRemoteOpen.open(host: host, name: s.name)
        case .unsaid:
            guard let st = try? store() else { return }
            if st.sessions.contains(where: { $0.name == s.name }) { return openHere(s.name) }
            if let r = model()?.remoteSessions.first(where: { "\($0.host):\($0.name)" == s.name }) { return AgentRemoteOpen.open(host: r.host, name: r.name) }
            if s.name.contains(":") { AgentRemoteOpen.sayNotListed(s.name) } else { openHere(s.name) }
        }
    }

    private static func openHere(_ name: String) {
        guard let st = try? store(), let s = try? session(name, in: st) else { return }
        showForPerson()?.click(.live(s.key))
    }

    /// #3280: one plain line, a notice of its own (none under XCTest: ControlChanges.present); rows record it.
    static var say: @MainActor (String) -> Void = { ControlChanges.shared.present(ControlNoticeContent(symbol: "terminal", title: $0), nil, nil) }

    // MARK: - sessions.new

    /// #1863: the image files' writer, AgentPromptImages.store (off main, its result on main); rows run `write` in place.
    static var storeImages: @MainActor ([AgentPromptImages.Source], URL, @escaping @MainActor @Sendable (AgentPromptImages.Outcome) -> Void) -> Void = {
        AgentPromptImages.store($0, dir: $1, done: $2)
    }

    /// #1863: sessions.new's images: absolute paths whose extension is an image type, at most AgentPromptImages.maxImages,
    /// no control or hidden character. Checked here without touching the disk; the writer then refuses what is not a
    /// regular file, is past the paste's byte cap, is a link whose target is not named as an image (n173 a: resolved off
    /// main), is over its pixel cap or does not decode as an image (AgentPromptImages.write).
    static func imagePaths(_ args: [String: ControlJSON]) throws -> [URL] {
        guard let v = args["images"] else { return [] }
        guard case .array(let a) = v, !a.isEmpty else { throw ControlError("images is an empty list") }
        guard a.count <= AgentPromptImages.maxImages else { throw ControlError("at most \(AgentPromptImages.maxImages) images") }
        return try a.map { item in
            guard case .string(let p) = item, p.hasPrefix("/"), !ControlSessionsTalk.hasUnseen(p) else {
                throw ControlError("each image is an absolute file path with no control or hidden character")
            }
            let url = URL(fileURLWithPath: p)
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else {
                throw ControlError("\(OutsideText.shown(url.lastPathComponent, max: 80)) is not an image file (png, jpeg, heic, ...)")
            }
            return url
        }
    }

    /// The New session form, filled and started: what ⌘N, typing and Start do. A refusal closes the form (Cancel) and
    /// is the reply's error. Undo stops the new session once it is listed.
    /// #1863: `host` picks another Mac in the form's host picker (its remote start; no undo: its session is that Mac's).
    /// #3354: the prompt and its images go there by AgentRemoteStart, and only there `model` and `effort` are taken, as launch
    /// flags of its claude. How the prompt ended is that session's row to say. `images` go through the prompt's image paste path (written as PNGs, their paths
    /// after the prompt), then Start; that write runs off main, so a failure after the reply is a notice and the form
    /// is cancelled.
    /// #2852: while the person types in a page, a terminal or a field of the window the form is not shown, and the session gets a pane
    /// beside the focused one, or beside the last such pane (#2857), once it is listed.
    /// #2629 3b: `group` (an extension's sessions.start only; ctl passes none) is the form's Group pick, and a pick the
    /// form would not send as `--group` (an older dch, a name dch reads as a flag) is refused, so the session never lands
    /// in a group its caller's grant scope did not name.
    static func new(_ args: [String: ControlJSON], changes: ControlChanges = .shared, group: String? = nil) throws -> ControlChange {
        let (m, _) = try window()
        // #2852: the form covers the pane the person types in and takes the keyboard, and so does the new terminal.
        if AgentPaneLayout.splitsEnabled, m.newSession == nil, m.personTypes, !m.isUnseen {
            return try m.unseen { try new(args, changes: changes, group: group) }
        }
        guard m.newSession == nil else { throw ControlError(formOpen) }
        let agent = try required(args, "agent"), prompt = string(args, "prompt"), host = string(args, "host")
        // An agent's first message is outside text: the same cap and refusals as sessions.say, before anything opens.
        if prompt != nil { _ = try ControlSessionsTalk.text(args, key: "prompt") }
        let images = try imagePaths(args), launch = try Self.launch(args)
        guard agent == "claude" || agent == "codex" || prompt == nil else { throw ControlError("a prompt needs agent claude or codex") }
        // #1992: a Codex's first prompt is text only (the form pastes no images for it).
        guard agent == "claude" || images.isEmpty else { throw ControlError("images need agent claude") }
        if !launch.args.isEmpty {
            guard host != nil else { throw ControlError(launchThere) }
            guard agent == "claude" else { throw ControlError("model and effort are Claude Code launch flags: they need agent claude") }
        }
        // The paths follow the prompt: alone, a leading "/" would read as a slash command.
        guard images.isEmpty || prompt != nil else { throw ControlError("images need a prompt") }
        if let host, !m.newSessionHosts.contains(host) {
            throw ControlError("no host \(OutsideText.shown(host, max: 80)) to start on (remote.list lists them)")
        }
        guard host == nil || prompt == nil || m.remoteTakesPrompt else {
            throw ControlError(AgentNewSessionView.promptOff(command: "", host: host, sends: false))
        }
        // n173 (d): another Mac's folder is argv there; the form checks only C0 and DEL (remoteFolderError), an agent's gets every unseen scalar refused.
        if host != nil, let cwd = string(args, "cwd"), ControlSessionsTalk.hasUnseen(cwd) {
            throw ControlError("cwd has a control or hidden character")
        }
        guard images.isEmpty || m.promptImagesDir != nil else { throw ControlError("images are not available here") }
        m.openNewSession()
        guard let f = m.newSession else {
            throw ControlError(m.store?.verbGate("create").refusal.map { "Controls \($0)" } ?? "New session is not available")
        }
        func refuse(_ why: String?) -> ControlError {
            m.cancelNewSession()
            return ControlError(why ?? "New session refused")
        }
        if let host { m.setNewSessionHost(host) }
        if let group {
            m.setNewSessionGroup(group)
            guard m.newSessionGroupArg == group else { throw refuse("no group \(OutsideText.shown(group, max: 60)) to start in") }
        }
        if let cwd = string(args, "cwd") { m.setNewSessionFolder(cwd) }
        // claude: the form's own command when it runs a Claude (the person's saved flags), else plain claude.
        switch agent {
        case "codex": m.pickNewSessionAgent(.codex); if !m.newSessionCodex { m.setNewSessionCommand("codex") }   // #1997: the Codex command setting, else codex
        case "shell": m.pickNewSessionAgent(.shell)
        default: if !m.newSessionClaude { m.setNewSessionCommand((["claude"] + launch.args).joined(separator: " ")) }   // flags: with host only
        }
        let folder = AgentNewSession.expand(m.newSession?.folder ?? f.folder, home: m.home)
        // Another Mac's free name: from the names its list and History hold (the form's remoteTaken).
        let taken = host.map { h in Set(m.remoteSessions.filter { $0.host == h }.map(\.name)
                                        + m.remoteHistory.filter { $0.host == h }.map(\.record.name)) } ?? m.spawnTaken
        m.setNewSessionName(string(args, "name")
            ?? AgentNewSession.autoName(folder: folder, taken: taken, dir: m.island().spawnDir()))
        // #1809 (a): the form's prompt only; the person's kept draft (lastPrompt) is never touched.
        m.setNewSessionPrompt(prompt ?? "", draft: false)
        guard m.canStartNewSession else {
            let e = m.newSessionErrors
            throw refuse(e.name ?? e.folder ?? m.newSessionStatus)
        }
        let name = m.newSessionName
        func begun(_ verb: String) -> ControlChange {
            guard let host else {
                return ControlChange(summary: name, result: .string(name), verb: verb, object: name, undo: undo(name, m), target: name, body: prompt)
            }
            // No undo with images either: it would stop a session of this Mac with that name.
            return ControlChange(summary: "\(name) on \(host) (no undo on another Mac)", result: .string(name), verb: verb,
                                 object: "\(name) on \(host)", note: "No Undo on another Mac", target: "\(name) on \(host)", body: prompt, session: name, host: host)
        }
        if let dir = m.promptImagesDir, !images.isEmpty {
            m.beginNewSessionPromptPaste()   // Start waits for it, as for a paste
            let form = m.isUnseen ? m.newSession : nil   // #2852: no one sees it, so it waits here
            storeImages(images.map(AgentPromptImages.Source.file), dir) { [weak m] out in
                guard let m else { return }
                if let form { m.unseen(form) { add(out, of: images, to: name, in: m, changes) } } else { add(out, of: images, to: name, in: m, changes) }
            }
            return begun("starting")
        }
        guard m.startNewSession(persist: false) else { throw refuse(m.newSession?.status) }
        return begun("started")
    }

    static let launchThere = "model and effort go only to a new session on another Mac: give host"

    /// The images are written: their paths into the prompt, then Start.
    private static func add(_ out: AgentPromptImages.Outcome, of images: [URL], to name: String, in m: AgentWindowModel, _ changes: ControlChanges) {
        guard m.newSession != nil else { return }
        // Only into the form this call filled (its name): another one gets the paste's end and nothing else.
        guard m.newSession?.starting == nil, m.newSessionName == name, let text = m.newSession?.prompt else {
            m.endNewSessionPromptPaste()   // n173 (c): nothing of this write reaches the form, its note included
            return changes.presentFailure(command: "sessions.new", title: "\(OutsideText.shown(name, max: 60)) did not start", why: "the New session form changed", session: nil)
        }
        m.setNewSessionPrompt(text + AgentPromptImages.insertion(out.made.map(\.path), after: text.last), draft: false)
        m.addNewSessionPromptImages(out)
        let why: String? = out.made.count < images.count ? out.note ?? "Could not add the images"
            : m.startNewSession(persist: false) ? nil : m.newSession?.status ?? m.newSessionStatus ?? "New session refused"
        guard let why else { return }
        m.cancelNewSession()
        changes.presentFailure(command: "sessions.new", title: "\(OutsideText.shown(name, max: 60)) did not start", why: why, session: nil)
    }

    private static func undo(_ name: String, _ m: AgentWindowModel) -> @MainActor () -> Void {
        { [weak m] in
            // shortcut: by name in the store as listed at undo time; a session not listed yet is not stopped.
            guard let m, let s = m.store?.sessions.first(where: { $0.name == name }), m.stopSession(s) else { return ControlChange.undoRefused() }
        }
    }

    // MARK: - layout.set

    /// "side-by-side": a new layout (Layouts "+"), `left` picked into its empty pane, Split Right, `right` picked into
    /// the new empty pane (#1895: an empty focused pane takes the pick; each step saved). A refusal (the split gate off,
    /// 9 layouts, no room) deletes the layout it made and is the error. An open New session form is
    /// refused (n135: a pick closes it). Undo deletes it: the layout before comes back (the MRU's next).
    static func setLayout(_ args: [String: ControlJSON]) throws -> ControlChange {
        let (m, st) = try window()
        guard m.newSession == nil else { throw ControlError(formOpen) }
        let left = try session(try required(args, "left"), in: st), right = try session(try required(args, "right"), in: st)
        guard left.key != right.key else { throw ControlError("left and right are the same session") }
        guard AgentPaneLayout.splitsEnabled else { throw ControlError("split panes are off in this build") }
        guard !m.typesInPaneField else { throw ControlError(fieldOpen) }
        // #2849: every step, the refusal's delete too: none may give a terminal the keys a page or another terminal had.
        let made = try m.keepingTypedKeys { try putSideBySide(left, right, in: m) }
        return ControlChange(summary: "\(left.title) beside \(right.title)", result: .string(made.uuidString), verb: "side by side", object: "\(left.title) and \(right.title)", undo: { [weak m] in
            ControlLayouts.undo(made, in: m, of: "layout.set", "\(left.title) and \(right.title)")
        })
    }

    private static func putSideBySide(_ left: AgentSession, _ right: AgentSession, in m: AgentWindowModel) throws -> UUID {
        if let r = m.newLayout() { throw ControlError(r.notice ?? "no new layout: \(r)") }
        let made = m.layout.id
        m.select(.live(left.key))
        let split = m.perform(.split(.columns))
        if split, m.layout.panes.count == 2 { m.select(.live(right.key)) }
        let shown = m.layout.panes.compactMap(\.target)
        guard shown == [.session(dir: left.key.dir, name: left.name), .session(dir: right.key.dir, name: right.name)] else {
            let why = m.paneRefusal?.notice
            m.deleteLayout(made)
            throw ControlError(why ?? "the two sessions could not be put side by side")
        }
        return made
    }

    // MARK: - layout.beside

    /// #2789: `session` in a new pane beside `beside`'s, on screen as it is now: the window is never opened or fronted,
    /// and the focused pane, the selection and the keys stay (AgentWindowModel.openBeside). `result` is {"shown", "reason"}:
    /// `reason` null when shown, else a BesideRefusal code with nothing changed. `change` only when a pane was made: a call
    /// that changed nothing has no notice, no log line and no undo.
    static func beside(_ args: [String: ControlJSON], changes: ControlChanges = .shared) throws -> (result: ControlJSON, change: ControlChange?) {
        let st = try store()
        let s = try session(try required(args, "session"), in: st), other = try session(try required(args, "beside"), in: st)
        guard s.key != other.key else { throw ControlError("session and beside are the same session") }
        func answer(_ why: AgentWindowModel.BesideRefusal?) -> ControlJSON {
            .object(["shown": .bool(why == nil), "reason": why.map { .string($0.rawValue) } ?? .null])
        }
        guard let m = model(), windowOpen() else { return (answer(.windowClosed), nil) }
        // #2861: a new pane would move the X-ray drawer they type in.
        if m.secondPaneEndsTyping, m.layout.pane(showing: .session(dir: s.key.dir, name: s.name)) == nil { throw ControlError(fieldOpen) }
        switch m.openBeside(s.key, beside: other.key) {
        case let .failure(why): return (answer(why), nil)
        case .success(nil): return (answer(nil), nil)
        case let .success(pane?):
            let key = s.key, title = s.title
            return (answer(nil), ControlChange(summary: "\(title) beside \(other.title)", result: answer(nil), verb: "opened beside \(other.title)",
                                               object: title, undo: { [weak m, weak changes] in
                guard m?.closeBeside(pane, showing: key) != true else { return }
                ControlChange.undoRefused()
                changes?.presentFailure(command: "layout.beside", title: "\(OutsideText.shown(title, max: 60)): pane not closed",
                                        why: "the pane or its layout was changed or closed since", session: nil)
            }))
        }
    }

    // MARK: - sessions.history / sessions.resume (#1833)

    /// A History row's Resume: the island controller's own (the window's island when there is a window, its runner and
    /// gates); false when nothing started (busy). Tests replace it.
    static var resumeRecord: @MainActor (DchHistoryRecord, _ noMessage: Bool, _ launch: AgentIsland.ClaudeLaunch) -> Bool = {
        (ControlSessions.model()?.island() ?? AgentIslandController.shared).resume($0, noMessage: $1, launch: $2)
    }

    /// The History rows: this Mac's records (the store the window and the island read), then another Mac's records as
    /// the window's History lists them (its rows with a host; none without a window).
    static func records(_ st: AgentIslandStore) -> [DchHistoryRecord] {
        st.history + (model()?.rows.compactMap { $0.host == nil ? nil : $0.record } ?? [])
    }

    /// The id sessions.resume takes: the record's own (an aside record's file, else its name); "host:id" for another Mac's.
    static func recordID(_ r: DchHistoryRecord) -> String {
        AgentWindowModel.isRemote(r) ? "\(r.key.dir.dropFirst()):\(r.id.name)" : r.id.name
    }

    /// The History menu's answer for `verb` on `r` (AgentWindowControls.historyMenu + notRun, the confirm strip's check):
    /// nil when it runs, else its reason ("Not run: Resume (needs dch 1.23.0)"). Another Mac's record has no
    /// Resume (no message) here; its Pin and Remove are the window's (#3289), history.pin and unpin take this Mac's only.
    static func historyRefusal(_ r: DchHistoryRecord, _ verb: AgentWindowVerb, in st: AgentIslandStore) -> String? {
        if verb == .resumeNoMessage, AgentWindowModel.isRemote(r) {
            return "Not run: " + AgentIsland.label(AgentIsland.resumeNoMessageLabel, needs: "this Mac's records only")
        }
        return AgentWindowControls.notRun(AgentWindowControls.historyMenu(r, store: st), verb,
                                          absent: AgentWindowControls.historyOff(verb, r, store: st))
    }

    /// {"history": [{id, name, title, cwd, ended, status, age, pinned, host, codex, action, resume, resumeWhyNot,
    /// resumeNoMessage, resumeNoMessageWhyNot}]}: read on demand from the store the window keeps (no dch call).
    /// #1990: `codex`, the Codex thread id dch 1.173.0 resumes for the record, else null.
    static func history() throws -> ControlJSON {
        let st = try store(), m = model(), now = m?.now() ?? Date().timeIntervalSince1970
        func str(_ s: String?) -> ControlJSON { s.map { .string($0) } ?? .null }
        return .object(["history": .array(records(st).map { r -> ControlJSON in
            let remote = AgentWindowModel.isRemote(r)
            let resume = historyRefusal(r, .resume, in: st), quiet = historyRefusal(r, .resumeNoMessage, in: st)
            return .object([
                "id": .string(recordID(r)), "name": .string(r.name), "title": .string(r.title),
                "cwd": r.cwd.isEmpty ? .null : .string(r.cwd), "ended": r.ended > 0 ? .number(r.ended) : .null,
                "status": .string(AgentIsland.endLabel(r.end)), "age": .string(r.lastSeen > 0 ? AgentIsland.age(now - r.lastSeen) : ""),
                "pinned": .bool(r.pinned), "host": remote ? .string(String(r.key.dir.dropFirst())) : .null,
                "codex": str(r.codex?.threadID),
                "action": str(remote ? m?.remoteResumeText[r.id] : st.historyActions[r.id]),
                "resume": .bool(resume == nil), "resumeWhyNot": str(resume),
                "resumeNoMessage": .bool(quiet == nil), "resumeNoMessageWhyNot": str(quiet),
            ])
        })])
    }

    /// A History row's Resume, or its Resume (no message): the History menu's gate, then the controller's resume (this
    /// Mac) or the window's resumeRemote (another Mac). `message`: resumed as Resume (no message), then the New session
    /// first prompt's path (sayFirst: it waits for the revived Claude's prompt); refused for a record that is no agent's. Another Mac's: #3354 below.
    /// #1992: a Codex record too (dch 1.173.0+ revives it with `codex resume`, then types the message like Claude's).
    /// #3354: a record of another Mac takes a message too, or (#3669) a model and an effort: a host server takes those only in a resume of nothing else. `far` gets the end
    /// of that resume; the message is the caller's to send then (ControlFar.firstMessage).
    /// No undo: a resume is not reversible. #1877: `said` gets the message's outcome on main, only when one was sent:
    /// nil when delivered, else the error naming the resume (ControlSessionsTalk.resume awaits it).
    static func resume(_ args: [String: ControlJSON], far: (@MainActor @Sendable (ControlFar.Resumed) -> Void)? = nil, said: (@MainActor (_ failure: String?) -> Void)? = nil) throws -> ControlChange {
        let launch = try Self.launch(args)   // #2786: before anything runs
        let st = try store(), id = try required(args, "id")
        let hits = records(st).filter { recordID($0) == id }
        guard hits.count < 2 else { throw ControlError("\(hits.count) History records are \(id): resume it from Agent Sessions") }
        guard let r = hits.first else { throw ControlError("no History record \(id) (sessions.history lists them)") }
        let message = string(args, "message"), remote = AgentWindowModel.isRemote(r)
        if message != nil { _ = try remote ? ControlFar.message(args, key: "message") : ControlSessionsTalk.text(args, key: "message") }   // outside text, before anything resumes
        if message != nil {
            // The New session form's rule (newSessionTakesPrompt): a first message only to an interactive Claude or Codex.
            guard AgentIsland.isInteractiveClaude(r.argv) || AgentIsland.isInteractiveCodex(r.argv) else {
                throw ControlError("a message needs a Claude Code or Codex session")
            }
            // #1833 r1: the agent's message replaces dch's carry-on one: Resume (no message), on its own gate.
            guard args["noMessage"] != .bool(false) else { throw ControlError("message already resumes without dch's carry-on message") }
        }
        let noMessage = message != nil || args["noMessage"] == .bool(true)
        if let why = historyRefusal(r, noMessage && !(remote && message != nil) ? .resumeNoMessage : .resume, in: st) { throw ControlError(why) }
        if remote, message != nil {   // #3354: dch here relays --no-message, and the list tells when the session is up
            if let why = st.reviveNoMessageGate.refusal { throw ControlError("Not run: " + AgentIsland.label(AgentIsland.resumeNoMessageLabel, needs: why)) }
            guard ControlFar.remotes().remoteFollows != false else { throw ControlError(ControlFar.messageNeeds) }
        }
        if !launch.args.isEmpty {   // #2786
            guard !remote || message == nil else { throw ControlError(ControlFar.launchAlone) }   // #3669
            if let why = launchRefusal(r.title, codex: AgentIsland.recordRunsCodex(r), claude: AgentIsland.recordResumesClaude(r),
                                       without: "has no saved Claude Code conversation", far: remote, in: st) {
                throw ControlError(why)
            }
        }
        let busy = "\(r.title) is busy: try again"
        var name = r.name
        if remote {
            guard let m = model() else { throw ControlError(islandOff) }   // its record came from this model's rows
            guard m.remoteResumeText[r.id] != AgentIsland.resumingText else { throw ControlError(busy) }
            guard launch.args.isEmpty || !m.remoteNameTaken(r) else { throw ControlError(ControlFar.launchTaken(r.title, String(r.key.dir.dropFirst()))) }   // #3669
            m.resumeRemote(r, noMessage: message != nil, launch: launch, then: far)
            // resumeRemote shows its running text only when the job started (busy: nothing ran, nothing shown).
            guard m.remoteResumeText[r.id] == AgentIsland.resumingText else { throw ControlError(busy) }
        } else {
            // The name it revives as, the controller's rule (resume: a name live now revives as the next free one).
            let live = Set(st.sessions.filter { $0.key.dir == r.key.dir }.map(\.name))
            let taken = Set(st.history.filter { $0.key.dir == r.key.dir && $0.key != r.key }.map(\.name))
            name = AgentIsland.reviveAs(r, live: live, records: taken) ?? r.name
            guard resumeRecord(r, noMessage, launch) else { throw ControlError(busy) }
            if let message {
                let key = AgentSessionKey(dir: r.key.dir, name: name), title = r.title, revived = name
                let codex = !AgentIsland.isInteractiveClaude(r.argv)   // the guard above: else a Codex
                let then: @MainActor (String?) -> Void = { why in
                    said?(why.map { "\(title): resumed as \(revived), message not delivered: \(OutsideText.shown($0, max: 200))" })
                }
                if let m = model() { m.sayFirst(key, message, codex, then) }
                else { AgentIslandController.shared.sayFirst(key, message, codex: codex, then: then) }
            }
        }
        return ControlChange(summary: "\(r.title) (a resume has no undo)", result: .string(name), verb: "resumed", object: r.title, note: "A resume has no Undo", target: r.title, body: message,
                             // The name it revived as (its title can be another session's too)
                             session: name, host: remote ? String(r.key.dir.dropFirst()) : "")
    }
}

extension ControlRegistry {
    /// #1809: wired in ControlRegistry.standard(). #2736: sessions.list is DCHControl's. #2738: sessions.new, stop,
    /// restart and history are DCHControlSessions' (ProsperEngine), served through AppDCHControlPort.
    static func registerSessions(_ r: inout ControlRegistry) {
        let name = ControlArg(type: "string", required: true, summary: "the session's dch name or shown title")
        // #3341: with host another Mac's session (ControlFar.change).
        r.register(DCHControlSessions.hosted(.change(name: "sessions.focus", summary: "Show Agent Sessions with this session selected (the keys stay where they are). Refused when no pane shows it and the keys are in the focused pane (it never swaps that pane's terminal under the person's keys). With host, another Mac's session is shown and not attached (that takes the person's click or Return); an error while the window does not list it yet.",
                           args: ["name": name]) { _, a in try ControlSessions.focus(a) }) { reg, a in try await ControlFar.change("sessions.focus", a, reg.changes) })
        r.register(.change(name: "layout.set", summary: "Arrange Agent Sessions: side-by-side puts two sessions in two panes.", args: [
            "layout": ControlArg(type: "string", required: true, allowed: ControlSessions.layouts),
            "left": name, "right": name,
        ]) { _, a in try ControlSessions.setLayout(a) })
        // #2789: `.change` by hand: a call that changed nothing records nothing.
        r.register(ControlCommand(name: "layout.beside", summary: "Open a session's pane beside another session's pane in Agent Sessions, split along that pane's longer side; the focused pane, the selection and the keys stay where they are, and the window is never opened; a shell's pane closes when the shell has ended. Replies {shown, reason}: shown true (reason null) when the session is on screen, already or now; else shown false, nothing changed, and reason is window-closed, splits-off (split panes are off), form-open (the New session form is open), zoomed (a pane is zoomed), beside-not-shown (no pane on screen shows the beside session), pane-cap (the layout has 6 panes), no-room (a pane would be under the minimum size) or layout-cap (the beside session is shown on its own, outside the saved layouts, so the two would be a new layout, and there are 9 already).",
                                  args: ["session": name, "beside": name], mutates: true) { reg, a in
            let (result, change) = try ControlSessions.beside(a, changes: reg.changes)
            if let change { reg.changeLog?.record(command: "layout.beside", change: change, sender: reg.sender) }
            return result
        })
        // #1833: the History rows' Resume (#2738: sessions.history is DCHControlSessions').
        // #1877: awaited (reply(to:) calls runAsync) when it carries a message; ControlSessionsTalk.resume records the change.
        r.register(ControlCommand(name: "sessions.resume", summary: "Resume a History record, optionally without dch's message or with your own (no undo). Without a message the reply is the name it revives as; with one it waits (up to 60 s) for the message: {name, delivered: true}, an error naming the resume and why the message was not sent, or {name, delivered: \"unknown\", note}. A message for a record of another Mac goes out once that Mac lists the session as waiting; one that is not out within the 60 s is never sent later, and the error says so. \(DCHControlSessions.launchResumeNote)", args: [
            "id": ControlArg(type: "string", required: true, summary: "the record's id from sessions.history"),
            "noMessage": ControlArg(type: "boolean", summary: "Resume (no message): dch types no carry-on message"),
            "message": ControlArg(type: "string", summary: "your first message once it is up, instead of dch's (a Claude or Codex session, on this Mac or another)"),
            "model": DCHControlSessions.launchModel, "effort": DCHControlSessions.launchEffort,
        ], mutates: true, run: { _, _ in throw ControlError("sessions.resume waits for its outcome: send it through the control channel") },
           runAsync: { reg, a in try await ControlSessionsTalk.resume(a, changes: reg.changes, sender: reg.sender) }))
    }
}

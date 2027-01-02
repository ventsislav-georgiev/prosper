import AppKit
import Network
import ProsperBlockCore
import ProsperEngineKernel
import WebKit
import os

/// The proxy every block's requests go through. WebKit sends loopback requests past it (#2800). It always has a user and a
/// password: a page behind a proxy that asks for one nobody gave makes macOS itself ask the person, in a dialog.
package struct WebBlockProxy: Sendable {
    package let endpoint: NWEndpoint
    private let user: String, password: String

    package init(endpoint: NWEndpoint, user: String, password: String) {
        (self.endpoint, self.user, self.password) = (endpoint, user, password)
    }

    init(_ at: WebProxy.Endpoint) {
        self.init(endpoint: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(integerLiteral: at.port)),
                  user: at.username, password: at.password)
    }

    package var configuration: ProxyConfiguration {
        let c = Self.through(endpoint)
        c.applyCredential(username: user, password: password)
        return c
    }

    /// For a page that is over: port 0, which no program can have. Its own proxy's port may soon belong to another one.
    package static var nowhere: ProxyConfiguration { through(.hostPort(host: .ipv4(.loopback), port: .any)) }

    private static func through(_ endpoint: NWEndpoint) -> ProxyConfiguration {
        var c = ProxyConfiguration(httpCONNECTProxy: endpoint)
        c.allowFailover = false   // a proxy that is down or says no ends the request; it never goes out directly
        return c
    }
}

public enum WebOpenState: Equatable, Sendable {
    case loaded
    /// The page did not load, or a newer open or a close came first. No view is left, but for a file (#3665): the page before it stays.
    case failed(String)
    /// The address is not one a block may open. Nothing changed: a block already open under the id keeps its page.
    case refused(String)
    /// The protections could not be built or their proxy did not start, so nothing was loaded. The next open tries again.
    case unavailable
}

public struct WebBlockState: Equatable, Sendable {
    /// Scheme, host and port of the page on screen, not of one still being asked for. Empty when there is none.
    public let address: String
    /// Empty until WebKit reports it, which can be just after `open` answers.
    public let title: String
    /// The host of the last page the block refused to go to.
    public let blockedHost: String?
    public let isLoading: Bool
    /// The page's process or the proxy (#2832) ended. The page is gone; the next open builds a new view.
    public let isCrashed: Bool
    /// Opened with `strict`; also while it is crashed.
    public let isStrict: Bool
}

/// #2793 (docs/prosper-as-library.md 2.1): the web blocks of a host app, by id. A block opens a page of this Mac or of the
/// internet, signed out, with the protections of WebRules, WebPageScript, WebBlockGuard and WebProxy.
///
/// #2832: the proxy is its own. The first open that builds a block starts it; closeAll() and letting go of WebBlocks stop it.
/// When it dies every open block ends with it, because a new one has another port and password.
///
/// #2847: each view has a port of its own at that proxy, opened before its store is made and closed with it. A block that goes
/// on in its view keeps its port; a new view gets a new one, because what is left of the old page may still ask at the old one.
/// A port that ends by itself ends its block only.
@MainActor public final class WebBlocks {
    package let rules: WebRules
    let strictCheck = WebStrictCheck()
    package var loadLimit: Duration = .seconds(20)
    /// #2846: how long an open waits for a sign of life of the page already in the block, before the time of the load itself.
    package var answerLimit: Duration = .seconds(5)
    /// Every line goes through here. #2865: the first text is public, so no page's address is in it; `page` has scheme, host
    /// and port at most and is private in the log, nil for a line of no page.
    package var note: (_ line: String, _ page: String?) -> Void
    /// The tests hold a start here.
    package var startProxy: @MainActor (WebProxy) async throws -> WebProxy.Endpoint = { try await $0.start() }
    /// The tests hold a block's port here.
    package var startPort: @MainActor (WebProxy, Set<String>?, @escaping @Sendable (WebProxyPort) -> Void) async throws -> WebProxyPort = {
        try await $0.openPort(names: $1, onEnd: $2)
    }
    /// The tests make the proxy smaller here, before the first open.
    package var limits = WebProxy.Limits()
    package var openFiles = WebOpenFiles.live
    /// #2835: told of every `close`, also of an id that has no block (its load failed), and with nil of `closeAll`. For the
    /// one WebBlockCommands of these blocks, which then forgets the block. A block that ends in an open is not told.
    package var onClose: @MainActor (String?) -> Void = { _ in }
    /// #3352: the block has a new view, right before its first load.
    package var onView: @MainActor (String) -> Void = { _ in }
    /// #2836: whether an agent may not know of the block. Any program of this user can read the log, so it has no line of it.
    /// #2865: asked after the block's close too.
    package var isHidden: @MainActor (String) -> Bool = { _ in false }
    /// #2950: from the one WebBlockCommands: whether the person took the page of a block over; nil: no agent may use it.
    var taking: @MainActor (String) -> BlockTaking? = { _ in nil }
    /// #2968: from the same: where the lines of the block's page go; nil: nowhere, and the page is not listened to.
    var console: @MainActor (String) -> WebConsole? = { _ in nil }
    /// #3263: from the same: an id for the new window of a block.
    var namesWindow: @MainActor (String) -> String? = { _ in nil }
    /// #3224: to the same: what the block's page asked for and did not get; nil: a page of another site is there.
    var noted: @MainActor (String, WebNotice?) -> Void = { _, _ in }
    /// #3355: a page of the sign-in block came (false) or has loaded (true). For the one WebBlockCommands.
    var paged: @MainActor (_ id: String, _ isDone: Bool) -> Void = { _, _ in }
    /// #3516: after every change of the page on screen of a block, and when a block comes or goes. Not told which.
    package var onPages: @MainActor () -> Void = {}
    /// A test's own proxy in the place of ours.
    private let given: WebBlockProxy?
    private let parts: WebProxyParts
    /// The proxy that starts or serves.
    private var run: Run?
    private var runCount = 0
    private(set) var blocks: [String: WebBlock] = [:] { didSet { onPages() } }
    /// The open that runs for an id. An older one finds another number here and stops.
    private var opening: [String: Int] = [:]
    /// #2921: the ids of sign-ins, from their first open to `close`. Not only until the block's end: whatever is opened under the id
    /// after a crash or a failed load gets the same lists, as narrow as they were.
    private var signIns: [String: WebHostLists] = [:]
    private var openCount = 0

    /// `id` is another one for every start, so late news of an older proxy is told from that of this one.
    private struct Run: Sendable {
        let id: Int, proxy: WebProxy, start: Task<WebProxy.Endpoint?, Never>
    }

    public convenience init(host: EngineHost) { self.init(host: host, parts: .live) }
    package convenience init(host: EngineHost, parts: WebProxyParts) { self.init(host: host, given: nil, parts: parts) }
    package convenience init(host: EngineHost, proxy: WebBlockProxy) { self.init(host: host, given: proxy, parts: .live) }

    private init(host: EngineHost, given: WebBlockProxy?, parts: WebProxyParts) {
        (self.given, self.parts) = (given, parts)
        rules = WebRules(storageRoot: host.storageRoot)
        let logger = host.log.logger(category: "web-block")
        note = { line, page in
            if let page { logger.notice("\(line, privacy: .public): \(page, privacy: .private)") } else { logger.notice("\(line, privacy: .public)") }
        }
    }

    /// Somebody may still hold a view, so its page ends here too, and before the proxy: then nothing asks at its old port.
    deinit {
        let blocks = Array(self.blocks.values), proxy = run?.proxy, signIns = Array(self.signIns.values)
        guard !blocks.isEmpty || proxy != nil || !signIns.isEmpty else { return }
        Task { @MainActor [rules] in
            for block in blocks { block.close() }
            for hosts in signIns { rules.forgets(hosts) }
            proxy?.stop()
        }
    }

    /// Opens `url` in block `id` and answers after the first load or 20 s. A block that shows a page of the same kind goes
    /// on in its view, with its sign-ins; any other case builds a new view with a new store. A page that hangs would take no
    /// load (#2846): it gets `answerLimit` to answer, then its process is ended and the view goes on with a new one.
    ///
    /// `strict` (#2825) turns WebKit's lockdown on, which takes WebRTC away for good. It is fixed for the life of the view:
    /// an open with the other value closes the block and builds a new view with a new store, so its sign-ins are gone.
    /// The first strict open checks that lockdown keeps the promise here (WebStrictCheck); if not, it fails.
    /// - Plain JavaScript is about 6 times slower.
    /// - Many features are gone: IndexedDB, WebAssembly, WebGL, PDF, some sound and video.
    /// - A request that outlives its page (keepalive) still goes out.
    public func open(_ id: String, _ url: String, strict: Bool = false) async -> WebOpenState {
        await open(id, url, strict: strict, again: false) ?? .loaded
    }

    /// #2921: opens the block of a sign-in at the start address of its target, with its lists in the guard, the rule list and the port.
    /// `id` must be a new one. If it does not load, nothing is left of it. From `WebSignInSeams.open`.
    func open(_ id: String, signIn start: WebSignInStart) async -> WebOpenState {
        guard signIns[id] == nil, !ids.contains(id) else { return .refused("there is a page already") }
        let hosts = WebHostLists(start)
        signIns[id] = hosts
        let state = await open(id, start.target.start.absoluteString, strict: start.target.strict)
        if state != .loaded, signIns[id] === hosts { close(id) }
        return state
    }

    /// #2858: `again` is the person's reload of the page on screen, whose address `url` is; nothing else may be opening. A page
    /// that answers is reloaded: nil once that has started, `refused` when it would send a form again. For one that hangs this is
    /// an open like any other.
    /// #2958: with `limit`, an agent's, the reload is answered as an open is: at its end, or after that time. A load that is no
    /// reload has that time too; nil: `loadLimit`.
    /// #3629: `isAgents`: an agent opens it. Told here, as the block may not be there before.
    func open(_ id: String, _ url: String, strict: Bool, again: Bool, within limit: Duration? = nil, isAgents: Bool = false) async -> WebOpenState? {
        let target = URL(string: url), address = WebAddress(target)
        guard let target, let kind = address.kind else {
            if case .refused(let reason) = address { return .refused(reason) }
            return .refused("not an address")
        }
        // #2921: before anything of the block changes. The person's address line comes here too, and an address of this Mac would get a
        // new view without the lists. As strict as the target says, whoever asks.
        let hosts = signIns[id], strict = hosts?.target.strict ?? strict
        if let hosts, !hosts.allows(target, inMainFrame: true) { return .refused("only addresses of this sign-in open here") }
        if !again, opening[id] != nil || blocks[id]?.kind != kind || blocks[id]?.isStrict != strict || blocks[id]?.crashed == true { end(id) }
        openCount += 1
        let hidden = isHidden(id)
        func tell(_ line: String, _ page: String? = nil) { if !hidden, !isHidden(id) { note(line, page) } }
        let mine = openCount
        opening[id] = mine
        defer { if opening[id] == mine { opening[id] = nil } }

        var reloads = false
        if let shown = blocks[id] {
            var takesLoads = await shown.answers(within: answerLimit)
            reloads = again && takesLoads && opening[id] == mine && shown.hasPage
            if reloads, limit == nil { return await shown.reload(within: loadLimit) }
            if !takesLoads, opening[id] == mine { takesLoads = await shown.renews() }
            if opening[id] != mine {
                guard blocks[id] === shown else { return .failed("the block was closed, or opened again") }
                return shown.crashed ? shown.whyOver : WebBlock.stopped
            }
            // The strict can differ only for a reload: it waited for an open, and this is one.
            if !reloads, !takesLoads || shown.crashed || shown.isStrict != strict { blocks.removeValue(forKey: id)?.close() }
        }
        let block: WebBlock
        if let shown = blocks[id] {
            block = shown
        } else {
            if strict {
                let passed = await strictCheck.passes()
                if opening[id] != mine { return .failed("the block was closed, or opened again") }
                guard passed else {
                    tell("web block: lockdown did not pass its check, nothing opened")
                    return .failed("Strict does not work with this version of macOS")
                }
            }
            let list = if let hosts { await rules.list(for: hosts) } else { await rules.list(for: kind) }
            guard opening[id] == mine else { return .failed("the block was closed, or opened again") }
            guard let list else {
                tell("web block: the rule list did not compile, nothing opened")
                return .unavailable
            }
            let port = await given == nil ? newPort(hosts?.names) : nil
            if opening[id] != mine {
                port?.close()
                return .failed("the block was closed, or opened again")
            }
            // #2921: never a sign-in at a port that takes every host, or at a proxy that is not ours.
            if let hosts, port?.names.now != hosts.names {
                port?.close()
                tell("web block: the proxy did not take the lists, nothing opened")
                return .unavailable
            }
            // Over already: its end was told before there was a block, or is about to be.
            guard let proxy = given ?? port.flatMap({ $0.isOver ? nil : WebBlockProxy($0.at) }) else {
                tell("web block: the proxy did not start, nothing opened")
                return .unavailable
            }
            block = if let hosts { WebBlock(hosts: hosts, rules: list, proxy: proxy, port: port) } else {
                WebBlock(kind: kind, rules: list, proxy: proxy, port: port, strict: strict)
            }
            block.taking = { [weak self] in self?.taking(id) }
            block.console = { [weak self] in self?.console(id) }
            block.namesWindow = { [weak self] in self?.namesWindow(id) }
            block.noted = { [weak self] in self?.noted(id, $0) }
            block.paged = { [weak self] in self?.paged(id, $0) }
            block.turned = { [weak self] in self?.onPages() }
            // A page of the person that is not shared does not even hold a line.
            if console(id) != nil, !isHidden(id) { block.view.configuration.userContentController.addUserScript(WebConsoleScript.starts(true)) }
            blocks[id] = block
            onView(id)
        }
        block.visits?.opens(target, isAgents: isAgents)
        let state = reloads ? await block.reload(within: limit ?? loadLimit, toEnd: true) ?? .loaded : await block.load(target, within: limit ?? loadLimit)
        if case .refused = state { return state }   // only a reload; the page stays
        // #2836: stopped by the person, with a page to stay on or something newer in its view.
        // #3665: or a file, for the person: an agent's open and its reload leave no page.
        let stays = state == WebBlock.stopped && (block.hasPage || opening[id] != mine) || !isAgents && !reloads && block.staysOver(state)
        if !stays { if state != .loaded, blocks[id] === block { end(id) } }
        // Not even in private where a sign-in goes.
        tell("web block: a page \(state == .loaded ? "loaded" : Self.failure(state))", hosts == nil ? WebAddress.origin(target) : nil)
        return state
    }

    /// #2845: why, for the log. WebBlock's reasons hold no address but for the host a page was blocked from.
    private static func failure(_ state: WebOpenState) -> String {
        guard case .failed(let why) = state else { return "failed" }
        return "failed: \(why.hasPrefix("blocked ") ? "blocked" : WebFailure.forLog(why))"
    }

    /// #2821: the blocks and the opens that run.
    package var ids: Set<String> { Set(blocks.keys).union(opening.keys) }

    /// #3691: the block `id`, or the open window of that id.
    func block(_ id: String) -> WebBlock? { blocks[id] ?? blocks.values.lazy.compactMap(\.window).first { $0.name?.id == id } }

    public func view(for id: String) -> NSView? { block(id)?.view }
    /// #3265: the window the page of block `id` opened, for the person: its block, the host of its opener, and whether it waits for a click.
    package func window(of id: String) -> (block: WebBlock, opener: String, awaitsClick: Bool)? { blocks[id]?.window.map { ($0, $0.openersHost ?? "", $0.view.handover.awaitsClick) } }
    package func closeWindow(of id: String) { blocks[id]?.closesWindow() }

    /// #2820: clicks, text and keys for the block.
    package func input(for id: String) -> WebInput? { blocks[id]?.view.input }

    public func state(of id: String) -> WebBlockState? {
        guard let block = block(id) else { return nil }
        return WebBlockState(address: block.address, title: block.view.title ?? "",
                             blockedHost: block.blockedHost, isLoading: block.view.isLoading, isCrashed: block.crashed,
                             isStrict: block.isStrict)
    }

    /// #2847: parts of the page on screen got no place in the proxy in time, so they are missing.
    package func isIncomplete(_ id: String) -> Bool { blocks[id]?.isIncomplete == true }

    /// Ends the block's page and any open that runs for it.
    public func close(_ id: String) {
        end(id)
        if let hosts = signIns.removeValue(forKey: id) { rules.forgets(hosts) }
        onClose(id)
    }

    /// #3253: nothing of the page of block `id` gets out any more, whatever becomes of its close.
    func cut(_ id: String) {
        guard let block = blocks[id] else { return }
        block.view.configuration.websiteDataStore.proxyConfigurations = [WebBlockProxy.nowhere]
        block.closesPort()
    }

    private func end(_ id: String) {
        opening[id] = nil
        blocks.removeValue(forKey: id)?.close()
    }

    /// #2836: ends the load that runs. Before there is a view it ends the open. While the process of a page that hung is
    /// being ended (#2846) the page is lost already: the block stays, empty.
    func stop(_ id: String) {
        guard let block = blocks[id] else { return opening[id] = nil }
        if block.isBefore { opening[id] = nil }
        if !block.crashed { block.stop() }
    }

    /// #2836: the open that runs answers now, but its view stays for what the person does next. Without a view it goes on.
    /// A load that was stopped and has not started (#2856) gives way too.
    func makeWay(_ id: String) {
        if let block = blocks[id], block.isStopping { block.stop(followed: true) }
        guard opening[id] != nil, let block = blocks[id], !block.crashed else { return }
        opening[id] = nil
        block.stop(followed: true)
    }

    /// Also stops the proxy; the next open starts a new one.
    public func closeAll() {
        for id in ids { end(id) }
        for hosts in signIns.values { rules.forgets(hosts) }
        signIns = [:]
        onClose(nil)
        strictCheck.stop()
        run?.proxy.stop()
        run = nil
    }

    // MARK: the proxy (#2832)

    /// A port for a new view. Starts the proxy when there is none; opens at the same time share the start. nil: the proxy did
    /// not start, or could not open one more port.
    /// `names`: the only hosts it takes, for a sign-in; nil: every one.
    private func newPort(_ names: Set<String>?) async -> WebProxyPort? {
        let run = self.run ?? beginRun()
        if await run.start.value != nil {
            return try? await startPort(run.proxy, names) { [weak self] port in MainActor.assumeIsolated { self?.portEnded(port) } }
        }
        if self.run?.id == run.id { self.run = nil }
        return nil
    }

    /// #2847: as `proxyDied`, for the one block whose port it was.
    private func portEnded(_ port: WebProxyPort) {
        guard let (id, block) = blocks.first(where: { $0.value.port === port }) else { return }
        opening[id] = nil
        if !isHidden(id) { note("web block: the port of a block ended, and the block with it", nil) }
        block.proxyDied(WebBlock.portEnded)
    }

    private func beginRun() -> Run {
        openFiles.raise()
        runCount += 1
        let id = runCount
        let proxy = WebProxy(parts: parts, limits: limits, onDeath: { [weak self] in MainActor.assumeIsolated { self?.proxyDied(id) } })
        let new = Run(id: id, proxy: proxy, start: Task { [startProxy] in try? await startProxy(proxy) })
        run = new
        return new
    }

    /// Its port may belong to another program soon, one that asks for a password: then macOS asks the person. So every page
    /// ends now, local ones too, and every open that runs fails.
    private func proxyDied(_ id: Int) {
        guard run?.id == id else { return }
        run = nil
        // #2865: with only hidden blocks, or none, the line would tell that the person had a page open.
        let isKnown = ids.contains { !isHidden($0) }
        opening = [:]
        if isKnown { note("web block: the proxy ended, and every open block with it", nil) }
        for block in blocks.values { block.proxyDied() }
    }
}

import AppKit
import Network
import ProsperEngineKernel
import WebKit
import os

/// The proxy every block's requests go through. Required: without one there is no block. WebKit sends loopback
/// requests past it (#2800), so a local page works even while the proxy is down.
public struct WebBlockProxy: Sendable {
    public let endpoint: NWEndpoint
    private let user: String?, password: String?

    public init(endpoint: NWEndpoint, user: String? = nil, password: String? = nil) {
        (self.endpoint, self.user, self.password) = (endpoint, user, password)
    }

    package var configuration: ProxyConfiguration {
        var c = ProxyConfiguration(httpCONNECTProxy: endpoint)
        c.allowFailover = false   // a proxy that is down or says no ends the request; it never goes out directly
        if let user { c.applyCredential(username: user, password: password ?? "") }
        return c
    }
}

public enum WebOpenState: Equatable, Sendable {
    case loaded
    /// The page did not load, or a newer open or a close came first. No view is left.
    case failed(String)
    /// The address is not one a block may open. Nothing changed: a block already open under the id keeps its page.
    case refused(String)
    /// The protections could not be built, so nothing was loaded.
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
    public let isCrashed: Bool
    /// Opened with `strict`; also while it is crashed.
    public let isStrict: Bool
}

/// #2793 (docs/prosper-as-library.md 2.1): the web blocks of a host app, by id. A block opens a page of this Mac or of the
/// internet, signed out, with the protections of WebRules, WebPageScript and WebBlockGuard.
@MainActor public final class WebBlocks {
    package let rules: WebRules
    let strictCheck = WebStrictCheck()
    package var loadLimit: Duration = .seconds(20)
    /// Every line goes through here, with a host and port at most.
    package var note: (String) -> Void
    private let proxy: WebBlockProxy
    private var blocks: [String: WebBlock] = [:]
    /// The open that runs for an id. An older one finds another number here and stops.
    private var opening: [String: Int] = [:]
    private var openCount = 0

    public init(host: EngineHost, proxy: WebBlockProxy) {
        self.proxy = proxy
        rules = WebRules(storageRoot: host.storageRoot)
        let logger = host.log.logger(category: "web-block")
        note = { logger.notice("\($0, privacy: .public)") }
    }

    /// Opens `url` in block `id` and answers after the first load or 20 s. A block that shows a page of the same kind goes
    /// on in its view, with its sign-ins; any other case builds a new view with a new store.
    ///
    /// `strict` (#2825) turns WebKit's lockdown on, which takes WebRTC away for good. It is fixed for the life of the view:
    /// an open with the other value closes the block and builds a new view with a new store, so its sign-ins are gone.
    /// The first strict open checks that lockdown keeps the promise here (WebStrictCheck); if not, it fails.
    /// - Plain JavaScript is about 6 times slower.
    /// - Many features are gone: IndexedDB, WebAssembly, WebGL, PDF, some sound and video.
    /// - A request that outlives its page (keepalive) still goes out.
    public func open(_ id: String, _ url: String, strict: Bool = false) async -> WebOpenState {
        let target = URL(string: url), address = WebAddress(target)
        guard let target, let kind = address.kind else {
            if case .refused(let reason) = address { return .refused(reason) }
            return .refused("not an address")
        }
        if opening[id] != nil || blocks[id]?.kind != kind || blocks[id]?.isStrict != strict || blocks[id]?.crashed == true { close(id) }
        openCount += 1
        let mine = openCount
        opening[id] = mine
        defer { if opening[id] == mine { opening[id] = nil } }

        let block: WebBlock
        if let shown = blocks[id] {
            block = shown
        } else {
            if strict {
                let passed = await strictCheck.passes()
                if opening[id] != mine { return .failed("the block was closed, or opened again") }
                guard passed else {
                    note("web block: lockdown did not pass its check, nothing opened")
                    return .failed("Strict does not work with this version of macOS")
                }
            }
            let list = await rules.list(for: kind)
            guard opening[id] == mine else { return .failed("the block was closed, or opened again") }
            guard let list else {
                note("web block: the rule list did not compile, nothing opened")
                return .unavailable
            }
            block = WebBlock(kind: kind, rules: list, proxy: proxy, strict: strict)
            blocks[id] = block
        }
        let state = await block.load(target, within: loadLimit)
        if state != .loaded, blocks[id] === block { close(id) }
        note("web block: \(WebAddress.origin(target)) \(state == .loaded ? "loaded" : "failed")")
        return state
    }

    public func view(for id: String) -> NSView? { blocks[id]?.view }

    /// #2820: clicks, text and keys for the block.
    package func input(for id: String) -> WebInput? { blocks[id]?.view.input }

    public func state(of id: String) -> WebBlockState? {
        guard let block = blocks[id] else { return nil }
        return WebBlockState(address: block.address, title: block.view.title ?? "",
                             blockedHost: block.blockedHost, isLoading: block.view.isLoading, isCrashed: block.crashed,
                             isStrict: block.isStrict)
    }

    /// Ends the block's page and any open that runs for it.
    public func close(_ id: String) {
        opening[id] = nil
        blocks.removeValue(forKey: id)?.close()
    }

    public func closeAll() {
        for id in Set(blocks.keys).union(opening.keys) { close(id) }
        strictCheck.stop()
    }
}

import AppKit

// #2705 (docs/prosper-as-library.md section 2.2, "Terminal"; step 9c): the recent attaches a host keeps alive while
// hidden (Atrium's TerminalPool). Each kept TerminalView keeps its own client, surface and scrollback, so showing it
// again needs no new client and no replay. Prosper's own panes keep sessions inside AgentTerminalCore (one cap across a
// window's panes, dch's passive flip); this is the host-side form over whole views and shares none of that state.

/// Up to `limit` TerminalViews kept alive by key (the host's session name), the most recent kept, the oldest detached
/// past the limit. The host takes a view out of its window before it keeps it, and puts it back after `take`.
@MainActor public final class TerminalKeep {
    /// The most views kept; 0 keeps none (every keep detaches at once).
    public let limit: Int
    private var kept: [(key: String, view: TerminalView)] = []   // oldest first

    public init(limit: Int) {
        self.limit = max(0, limit)
    }

    /// The kept keys, oldest first.
    public var keys: [String] { kept.map(\.key) }

    /// Keeps `view` under `key` as the most recent. A different view kept under the same key is detached (one client per
    /// session); past the limit the oldest is detached and dropped.
    public func keep(_ view: TerminalView, for key: String) {
        if let i = kept.firstIndex(where: { $0.key == key }) {
            let old = kept.remove(at: i).view
            if old !== view { old.detach() }
        }
        kept.removeAll { $0.view === view }
        kept.append((key, view))
        while kept.count > limit { kept.removeFirst().view.detach() }
    }

    /// The view kept under `key`, out of the keep (nil: none, or it was dropped).
    public func take(_ key: String) -> TerminalView? {
        guard let i = kept.firstIndex(where: { $0.key == key }) else { return nil }
        return kept.remove(at: i).view
    }

    /// Every kept view detaches (the host is closing).
    public func removeAll() {
        while !kept.isEmpty { kept.removeFirst().view.detach() }
    }
}

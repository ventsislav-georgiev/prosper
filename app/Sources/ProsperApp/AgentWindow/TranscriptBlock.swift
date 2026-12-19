import Foundation
import ProsperDCH

// #786 Agent window: the blocks the Agents window draws and their tier counts. The decoder they come from
// (TranscriptDecoder, BlockBody, Clip and friends) is ProsperDCH's since #2726 (TranscriptReader.entries reads it too).

/// Visible-block tiers plus hidden noise, per Claude Code version. `degraded` is the
/// part of `generic` that is drift, not design: an unrecognized entry or content,
/// or a tool whose specific renderer could not read the shape. A generic card for a
/// tool that has no specific renderer is by design and not degraded.
struct TierCounts: Equatable, Sendable {
    var specific = 0, generic = 0, failed = 0, hidden = 0, degraded = 0
    var visible: Int { specific + generic + failed }
    static func + (a: TierCounts, b: TierCounts) -> TierCounts {
        TierCounts(specific: a.specific + b.specific, generic: a.generic + b.generic, failed: a.failed + b.failed,
                   hidden: a.hidden + b.hidden, degraded: a.degraded + b.degraded)
    }
}

struct TranscriptBlock: Identifiable, Equatable, Sendable {
    let id: Int
    var body: BlockBody
    var tier: TranscriptTier
    var version: String
    var source: Range<UInt64>?
    /// Sidechain (subagent) entries nest under their `.thread` block.
    var children: [TranscriptBlock] = []
    var droppedChildren = 0
    /// #821: a tool call still waiting on its result (a one-line row says "running").
    var pending = false
    /// #821: a todo/task card the chip does not stand for (refused, or an update to a task the
    /// chip never placed): Default shows it.
    var listShown = false
    var failed: Bool { if case .failed = body { true } else { false } }
    /// Tier 2 because something was not recognized (see `TierCounts.degraded`).
    var degraded: Bool {
        guard case .card(let title, _, _, let raw, _) = body else { return false }
        return raw != nil || ToolRenderer.specificNames.contains(title)
    }
}

extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
}

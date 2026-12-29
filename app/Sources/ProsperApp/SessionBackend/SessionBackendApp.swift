import ProsperExtensionsMac
import Foundation
import ProsperDCH
import ProsperEngineKernel

// #2690 (docs/prosper-as-library.md section 3 step 5, phase 5c1): the port is the kernel's and the backends are
// ProsperDCH's (DchBackends.swift). What stays here are the dch shim verbs whose types are still ProsperApp's:
// history (DchHistoryRecord, AgentIsland.parseHistory), the action results (DchActionResult) and the X-ray forms
// (DchCtl's valued flags); and the wiring of ProsperDCH's seams to ProsperApp's code, set at start.

extension DchShimBackend {
    /// `history` in one namespace: an array of records with dch's `--history --json` keys (DchHistoryRecord's parser);
    /// nil when the shim does not offer it, errs or does not answer. Live records come in it too (Q5: no record file is read).
    /// r2b: a shim record is addressed by its NAME only: its `file` is set to the name, whatever the shim sent, so no
    /// record reads as moved aside and Resume, pin, unpin and forget always send NAME.
    func history(dir: String) -> [DchHistoryRecord]? {
        guard offers("history"), case .value(let v)? = call(["history"], dir: dir), v is [Any],
              let data = try? JSONSerialization.data(withJSONObject: v) else { return nil }
        return AgentIsland.parseHistory(data, dir: dir).map { r in
            var r = r
            r.file = r.name
            return r
        }
    }

    /// #2495: a shim action's result read as dch's: an error object's line becomes its message (never the raw JSON),
    /// and a `kill` (dch's `-k`, which prints text) reads "killed: NAME" on exit 0 or "no session: NAME" for `no_session`.
    static func normalized(_ r: DchActionResult, kill name: String?) -> DchActionResult {
        var r = r, gone = false
        r.text = r.text.map { l in
            guard let e = decodeError(Data(l.utf8)) else { return l }
            if e.code == "no_session" { gone = true }
            return e.message.isEmpty ? e.code : e.message
        }
        if let name, !r.stopped {
            if r.status == 0 { r.text.append("killed: \(name)") } else if gone { r.text.append("no session: \(name)") }
        }
        return r
    }

    /// #2496 (3c): the X-ray forms' flags that take a value (DchCtl's lists) and `--answer`'s two (QID, then TEXT or "-").
    static let xrayValued: [String: Int] = Dictionary(uniqueKeysWithValues: DchCtl.xrayValued.union(DchCtl.xrayGatedValued).map { ($0, 1) })
        .merging(["--answer": 2]) { $1 }

    /// #2496 (3c): Prosper's dch X-ray argv (`--xray NAME FORM... --json`) in the `xray` verb's uniform form,
    /// `xray NAME FORM...`: `--json` goes (one JSON value is the form's output; the follow form JSON lines), every value
    /// after a valued flag is kept as it is, so a search text "--json" stays. A record target (`NAME.json`) is addressed
    /// by its NAME (3b's history rule). nil: no `--xray`, no NAME (dch's all-session `--xray --requests`), or a path as
    /// the target: nothing runs then.
    static func xrayArgs(_ argv: [String]) -> [String]? {
        // #3281: a shim has no --host: another Mac's session stays "host:name" to it
        guard let s = XrayTarget.split(argv), !s.name.hasPrefix("-"), !s.name.contains("/") else { return nil }
        let a = s.rest, name = s.name.hasSuffix(".json") ? String(s.name.dropLast(5)) : s.name
        guard !name.isEmpty else { return nil }
        var out = ["xray", name], i = 0
        while i < a.count {
            let t = a[i], n = xrayValued[t] ?? 0
            guard i + n < a.count else { return nil }
            if t != "--json" { out += a[i...(i + n)] }
            i += n + 1
        }
        return out
    }
}

/// #2690: ProsperDCH's seams that reach ProsperApp's code. AppDelegate calls `install()` first thing at launch; until
/// then each seam keeps its safe default (no `--name` added to a spawn's argv, no remote transport).
enum ProsperDCHWiring {
    static func install() {
        DchBackend.naming = { argv, name in AgentIsland.naming(argv, name: name) }
        DchCommand.transportCheck = { SystemInfo.networkReachable() && DchSessionServer.tailscaleIPv4() != nil }
        installFeed()
    }

    /// #2694 (step 5c2): the poller's seams, ProsperApp's reads (the dirs the "Show sessions" pick lists, rows mapped to
    /// sessions, a follow line's parse, the extension feeds' prune). Rows that drive a real poller call this alone: it
    /// touches no network read. Until then each keeps its safe default (no dir, no rows, a bad line, no prune).
    static func installFeed() {
        AgentIslandPoller.liveDirs = { AgentIsland.liveSocketDirs() }
        AgentIslandPoller.listSessions = { dirs, previous in AgentIsland.listed(dirs: dirs, keeping: previous) }
        AgentIslandPoller.parseFollowLine = { line, dir, previous in AgentIsland.followed(line, dir: dir, keeping: previous) }
        AgentIslandPoller.pruneFeeds = { dirs in ExtensionFeedIslandRows.shared.prune(keeping: dirs) }
    }
}

/// #2626: the extension feeds' rows: dch's own JSON per dir, as the poller's parse recorded it
/// (ExtensionFeedIslandRows), sorted by dir. Any thread. #2694: stays in ProsperApp (the feeds are ProsperApp's).
extension SessionFeed {
    nonisolated static func rowData() -> [Data] { ExtensionFeedIslandRows.shared.snapshot() }
}

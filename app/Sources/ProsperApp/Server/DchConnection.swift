import AppKit
import CryptoKit
import Darwin
import Foundation
import Network
import os.log
import ProsperCore

/// Wire protocol between DchTerm and `DchSessionServer`. Length-prefixed binary
/// frames over a raw TCP connection (both ends are ours, so no HTTP/WebSocket
/// handshake is needed — ponytail).
///
///   [type: 1 byte][len: 4 bytes big-endian][payload: len bytes]
///
/// Control payloads are JSON; DATA payloads are raw pty bytes. One connection per
/// operation: LIST/KILL are request→response; ATTACH/CREATE turn the connection
/// into a bidirectional byte pipe for the session's lifetime.
enum DchFrame {
    // client → server
    static let attach: UInt8  = 0x01  // {name, cols, rows}
    static let create: UInt8  = 0x02  // {name?, command:[..], cols, rows}
    static let list: UInt8    = 0x03  // (empty)
    static let kill: UInt8    = 0x04  // {name}
    static let resize: UInt8  = 0x05  // {cols, rows}  (on an attached conn)
    static let rename: UInt8  = 0x06  // {name, alias}  (alias "" clears)
    static let redraw: UInt8  = 0x07  // (empty) force remote repaint (on an attached conn)
    static let machineInfo: UInt8 = 0x08 // (empty) → machineInfoResp; identity handshake
    static let snapshot: UInt8 = 0x09 // (empty) → snapshotResp; authoritative screen (on an attached conn)
    static let putClipboard: UInt8 = 0x0a // raw image bytes → this Mac's clipboard, then ok
    // #591: the island's History and its controls (DchControlOps). Each gets exactly one reply.
    static let history: UInt8 = 0x0b  // (empty) → historyResp | error
    static let revive: UInt8  = 0x0c  // {name} | {all: true} → ok {names} | error
    static let restart: UInt8 = 0x0d  // {names: [..]} | {all: true} → ok {names} | error
    static let stop: UInt8    = 0x0e  // {names: [..]} → ok {names} | error
    // #616: the phone's read-only library sync (DchLibraryOps). One reply.
    static let library: UInt8 = 0x0f  // (empty) | {} | {etag} → libraryResp | error
    // #620: History's pin, X and Clear unpinned (DchControlOps). Each gets exactly one reply.
    static let pin: UInt8       = 0x24  // {name, pin: Bool} → ok {names} | error
    static let forget: UInt8    = 0x25  // {name} → ok {names} | error (a pinned record is refused)
    static let forgetAll: UInt8 = 0x26  // (empty) | {} → ok {cleared, skipped, failed} | error
    // #617: clipboard history both ways (DchClipboardOps), only while "clipboard" is in ops.
    static let clipboardList: UInt8 = 0x15        // {limit?, before?, since?} → clipboardResp | error
    static let clipboardItem: UInt8 = 0x16        // {id, offset?, max_side?} → clipboardItemResp, data…, ok | error
    static let putClipboardText: UInt8 = 0x17     // {text} → ok | error (the live pasteboard)
    static let addClipboardHistory: UInt8 = 0x22  // {items: [..]} → ok {added, skipped} | error (small text)
    static let clipboardUpload: UInt8 = 0x23      // {id, date, kind, size, sha256, …}, data… → ok {added}|{skipped} | error
    // #618: chat with this Mac's local agent model (DchChat), only while "chat" is in ops.
    static let models: UInt8 = 0x1e   // (empty) | {} → modelsResp | error
    static let chat: UInt8   = 0x1f   // {model?, messages: [{role, content}], max_tokens?} → chatDelta…, chatDone | error
    // #619: allowlisted palette commands (DchCommandOps), only while "commands" is in ops. One reply.
    static let commands: UInt8   = 0x28  // (empty) | {} → commandsResp | error
    static let runCommand: UInt8 = 0x29  // {id, argument?} → commandResult | error
    // #731: the phone's own snippets, shown here read-only (DchLibraryOps.put). One reply.
    static let putPhoneSnippets: UInt8 = 0x2c  // {device_id, device_name?, hash, snippets} → ok {count, hash} | error
    // #760: the one sidekick pattern of the Mac and the phone (DchSidekickOps). One reply.
    static let sidekickSync: UInt8 = 0x2d  // {pattern, updated} → ok {pattern, updated} (the winner) | error
    // #765: the phone's push stream instead of its list poll (5-30 s live, 15-120 s in battery saver;
    // DchWatchHub), only while "watch" is in ops.
    static let watch: UInt8 = 0x2e  // {} → listResp, ok {sidekick, groups}, then listResp | ok {sidekick, groups} | ok {} … | error
    // #1756: the session groups of the Mac (DchGroupsOps), only while "groups" is in ops (always). One reply.
    static let groupsSync: UInt8 = 0x2f  // {} | {groups: [{id, name, pattern, color?}], updated} → ok {groups, updated} (the winner) | error; color: absent/null/other = keep the Mac's pick, "" = Automatic, "#rrggbb" = a pick
    // #838: dch's control verbs run by this Mac's dch (DchCtl), only while "ctl" is in ops (always).
    static let ctl: UInt8 = 0x30  // {argv: [verb, name, …]} → ctlStdout…/ctlStderr…, then ctlExit | error
    // both directions
    static let data: UInt8    = 0x10  // raw pty bytes
    // server → client
    static let listResp: UInt8 = 0x11 // [{name, alias?, state?, agents?, cwd?, meta?, meta_epoch?}]
    static let exit: UInt8     = 0x12 // {code, why?} (#1119: why "detach" when the session lives on)
    static let error: UInt8    = 0x13 // {message}
    static let ok: UInt8       = 0x14 // (empty) ack for kill, rename, putClipboard; {names} for #591's verbs
    static let machineInfoResp: UInt8 = 0x18 // {device_id, hostname, wakeId?, ops, server, os, name, proto}
    static let snapshotResp: UInt8 = 0x19 // raw ANSI screen from dch's VT mirror (empty = unavailable)
    static let historyResp: UInt8 = 0x1b // [{name, alias?, end, last_seen, started, runtime, cwd?, command?, takes, pinned?}]
    static let libraryResp: UInt8 = 0x1c // {etag, unchanged: true} | {etag, snippets, quicklinks, errors?}
    static let clipboardItemResp: UInt8 = 0x1a // {id, date, kind, source, size, sha256, name?, mime?}, then data
    static let clipboardResp: UInt8 = 0x1d     // [{id, date, kind, source, size, text?, thumb?, name?}]
    static let chatDelta: UInt8 = 0x20  // {text} one streamed chunk of a chat's reply
    static let chatDone: UInt8 = 0x21   // {stop: "stop"} a chat's final reply after its deltas
    static let modelsResp: UInt8 = 0x27 // [{id, name, loaded}] (empty: no local model on disk)
    static let commandsResp: UInt8 = 0x2a  // [{id, title, subtitle?, ext, argument?, icon?}]
    static let commandResult: UInt8 = 0x2b // {text, detail?}
    static let ctlStdout: UInt8 = 0x31  // raw bytes: a chunk of the ctl's dch stdout
    static let ctlStderr: UInt8 = 0x32  // raw bytes: a chunk of its stderr
    static let ctlExit: UInt8 = 0x33    // {exit, why?: "cap"|"timeout"|"cancel"}: always a ran ctl's last frame
    static let ctlCancel: UInt8 = 0x34  // (empty) C→S: cut the running ctl (SIGTERM, SIGKILL 2 s or 660 s later); "ctl-cancel" in ops

    /// QA #606 F1: the requests that change the list. After one, the list frame forks until
    /// the island has caught up (DchWatchHub.changed).
    static let listChanging: Set<UInt8> = [kill, rename, create, revive, restart, stop]

    /// #617: the phone's ProsperTransport.maxFrame: what the Mac sends stays within it
    /// (list paging, item checks). The Mac's receive side is bounded by maxRequestFrame.
    static let maxFrame = 8 << 20
    /// #617 fix round 1: a garbage guard on every received frame, not a protocol limit. The
    /// shipped phone sends a pasted photo as one 0x0a putClipboard (17 MB for a 4032 px PNG)
    /// and a big paste as one 0x10 frame; a larger length prefix closes the connection.
    static let maxRequestFrame = 256 << 20
    /// #1136: dch serve's RF_CTRL_MAX (v1.99.0 rframe.h:21): the frames it holds whole (rf_control, rframe.c:134-141)
    /// close past 64 KiB with "frame too large" (rframe.c:189-190, serve.c:1933-1938). Prosper closes the same ones.
    static let maxControlFrame = 64 << 10
    static func isServeControl(_ type: UInt8) -> Bool {
        (0x01...0x09).contains(type) || type == watch || type == ctl || type == ctlCancel || type == 0x35   // 0x35: dch's RF_VIEW
    }

    /// #591: the requests beyond the original set this Mac answers, in machineInfoResp's
    /// "ops" (an older phone ignores the key; a newer one hides what an older Mac lacks).
    /// #800: "create" (0x02) and "paste_image" (0x0a) too, always: this Mac serves both
    /// unconditionally (0x0a sets the pasteboard whatever clipboard sync says), and a client
    /// gates them on these names for a server that may not (dch serve).
    /// #838: "ctl" (0x30) too, always, and "ctl-cancel" (0x34).
    static let ops = ["history", "revive", "restart", "stop", "library", "pin", "forget", "snippets_put", "sidekick",
                      "groups", "create", "paste_image", "ctl", "ctl-cancel"]

    /// The identity handshake's payload. Read-only, no secret: the wake config itself
    /// comes authenticated from the server. wakeId is nil until remote wake was set
    /// up while signed in. #617: "clipboard" joins ops only while clipboard sync is on, and
    /// #707's "clipboard_max_side" (clipboardItem's max_side) only beside it.
    /// #618: "chat" only while the agent model is on disk. #619: "commands" only while
    /// "Run commands from iPhone" is on. #669: "revive_no_message" only while the control
    /// dch passes 1.27.0 (historyResp is a bare array, so the capability lives here).
    /// #765: "watch" only while Agent Island lists Remote Terminal's dir (DchWatchHub.available).
    static func machineInfo(deviceID: String, hostname: String, wakeId: String?, clipboard: Bool = false,
                            chat: Bool = false, commands: Bool = false, reviveNoMessage: Bool = false,
                            watch: Bool = false, create: Bool = true, xray: Bool = false, ctl: Bool = true,
                            shim: DchShimBackend? = nil) -> [String: Any] {
        // #838: `create` is DchConnection.createAllowed, a seam (this Mac always allows create);
        // "xray" only while the dch ctl runs has --xray (DchCtlOps.xray).
        // #2494 (Q4): "ctl"/"ctl-cancel" only while the raw dch argv has a binary (dch, or a shim with compat_dch).
        // #2506: with a dch shim, each action op only while the shim offers its verbs (DchControlOps.shimOpVerbs), and
        // "revive_no_message" with revive (the shim's revive takes --no-message), never the dch binary's version gate.
        let shimOn: (String) -> Bool = { op in shim.map { s in DchControlOps.shimOpVerbs(op).allSatisfy(s.offers) } ?? true }
        var all = ops.filter { (create || $0 != "create") && (ctl || !$0.hasPrefix("ctl")) && shimOn($0) }
            + ((shim == nil ? reviveNoMessage : shimOn("revive_no_message")) ? ["revive_no_message"] : []) + (clipboard ? ["clipboard", "clipboard_max_side"] : [])
        all += (chat ? ["chat"] : []) + (commands ? ["commands"] : []) + (watch ? ["watch"] : []) + (xray ? ["xray"] : [])
        // #776: server, os, name and proto (docs/protocol/remote-frames.md). Added keys only, so an
        // older phone reads the same. `hostname` already carries the computer name, so `name` is it.
        var info: [String: Any] = ["device_id": deviceID, "hostname": hostname, "ops": all,
                                   "server": "prosper", "os": osName, "name": hostname, "proto": proto]
        if let wakeId { info["wakeId"] = wakeId }
        return info
    }

    /// #776: the remote-frames.md version this Mac speaks. A client refuses a newer major, so it stays 1.x.
    static let proto = "1.1"   // #838: 1.1 adds "ctl"

    /// #776: machineInfoResp's "os": "macOS 27.0", the patch only when it is not 0.
    static let osName = osLabel(ProcessInfo.processInfo.operatingSystemVersion)
    static func osLabel(_ v: OperatingSystemVersion) -> String {
        "macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
    }

    /// Encode one frame. DATA payloads can be large; control payloads are tiny.
    static func encode(_ type: UInt8, _ payload: [UInt8]) -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(type)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(contentsOf: payload)
        return out
    }
    static func encode(_ type: UInt8, json obj: Any) -> Data {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        return encode(type, [UInt8](data))
    }

    /// listResp's payload, from dch's rows (a fork) or the island's (#765). Keys sorted, so the
    /// same rows are the same bytes and the watch stream can compare payloads.
    /// #1136: the smaller of the list's two readers: a dch remote client drops the host past RF_LIST_MAX 1 MiB (v1.99.0
    /// rframe.h:26, rframe.c:189); the phone reads up to maxFrame (8 MiB).
    static let maxListFrame = 1 << 20

    /// #1136 (R1220-8): past `limit` rows lose "harness", the largest encoded one first, until the frame fits or none is
    /// left; the title itself is never cut, so the phone splits it as the Mac does.
    static func listPayload(_ rows: [DchListRow], limit: Int = maxListFrame) -> Data {
        var o = rows.map { row -> [String: Any] in
            var o: [String: Any] = ["name": row.name]
            if !row.alias.isEmpty { o["alias"] = row.alias }
            // #1220: the title on its own, for the phone's Sidekicks split, only when the alias does not already carry
            // it (an empty alias takes it in parseListJSON) and within parseListJSON's cap. An older phone ignores it.
            if !row.harness.isEmpty, row.harness != row.alias, row.harness.utf8.count <= DchListRow.maxHarnessBytes {
                o["harness"] = row.harness
            }
            if !row.state.isEmpty { o["state"] = row.state }   // working|idle|blocked|done
            // #2001: as dch serve sends it (serve.c:371-382@v1.186.0): only "claude" or "codex", else the key is left out.
            if let a = row.agent, a == "claude" || a == "codex" { o["agent"] = a }
            if row.agents > 0 { o["agents"] = row.agents }     // live subagents; absent from older dch
            if let n = row.shells?.count { o["shells"] = n }   // #2138: running shells (at most maxShells), 0 included; absent when unknown
            if let q = row.questions { o["questions"] = q }    // #2138: open questions, 0 included; absent when unknown
            if let n = row.schedules { o["schedules"] = n }    // #2159: scheduled tasks, 0 included; absent when unknown
            if let cwd = row.wireCwd { o["cwd"] = cwd }        // #877: dch 1.52+, absent when unknown
            o.merge(row.metaWire) { $1 }                       // "meta"/"meta_epoch", dch 1.22+
            // #1519: the Mac row's model and effort (only when not the Default's) and its age's epoch seconds.
            if !row.model.isEmpty, row.model.utf8.count <= DchListRow.maxModelBytes { o["model"] = row.model }
            if AgentModelEffort.levels.contains(row.effort) { o["effort"] = row.effort }
            // Whole minutes (the Mac's age slot is minute-grained), so the watch payload moves once a minute, not per tick.
            let minute = row.activityEpoch / 60 * 60
            if minute > 0 { o["activity"] = minute }
            return o
        }
        func encoded(_ v: Any) -> Data? { try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]) }
        guard let data = encoded(o) else { return Data("[]".utf8) }
        guard data.count > limit else { return data }
        // A row always has "name", so a "harness" key costs its `"harness":"…"` (an object of it, less "{}") and a comma.
        let cost = o.indices.compactMap { i in (o[i]["harness"] as? String).map { (i, (encoded(["harness": $0])?.count ?? 2) - 1) } }
        var over = data.count - limit
        for (i, c) in cost.sorted(by: { $0.1 > $1.1 }) where over > 0 {
            o[i]["harness"] = nil
            over -= c
        }
        return encoded(o) ?? data
    }

    /// #885: a request payload of a frame dch serve also reads (0x01, 0x02, 0x04, 0x05, 0x06, 0x2e, 0x30), as serve
    /// reads it: rq_json (v1.58.0 serve.c:145-163), then jstr or dch_json_strv per key. nil where rq_json refuses
    /// it: a NUL byte (QA #748 INFO-1: JSONSerialization parses UTF-16 and UTF-32), a UTF-8 BOM (json_space skips
    /// only space, tab, CR and LF, json.c:67-70; JSONSerialization skips a BOM), anything but a JSON object. Empty
    /// reads as {}. A top-level value serve could not read becomes NSNull, which every caller answers as a value
    /// of the wrong type, as serve does (jstr -1, rframe.c:301-312): a key given twice (json_field -2,
    /// json.c:366-384), and a string, or an array of strings, holding a NUL or a lone surrogate once decoded
    /// (json_decode, json.c:288-357, and utf8_ok, :48-53). JSONSerialization refuses a whole document for a lone
    /// surrogate escape, serve only the string (QA #748 INFO-2): scan writes each as \u0000 first.
    /// #951: a trailing comma before '}' or ']' is malformed too (JSONSerialization reads it). The rest of serve's
    /// whole-request refusals (invalid UTF-8, json_number's forms, nesting past 1024) JSONSerialization refuses
    /// itself (DchServeParityTests' table pins both). It refuses more: nesting past 513, a number past a double.
    static func request(_ payload: Data) -> [String: Any]? {
        if payload.isEmpty { return [:] }
        guard !payload.contains(0), !payload.starts(with: [0xef, 0xbb, 0xbf]),
              let s = scan([UInt8](payload)),
              var o = (try? JSONSerialization.jsonObject(with: Data(s.bytes))) as? [String: Any] else { return nil }
        func nul(_ v: Any) -> Bool { (v as? String)?.utf8.contains(0) == true }
        for (k, v) in o where s.keys[k, default: 0] > 1 || nul(v) || (v as? [Any])?.contains(where: nul) == true {
            o[k] = NSNull()
        }
        return o
    }

    /// One pass over a JSON text: each lone surrogate escape becomes \u0000, and the count of each top-level key
    /// (decoded, as json_key_eq compares them, json.c:359-364). #951: nil on a ',' that only space, tab, CR or LF
    /// separate from the '}' or ']' after it: json_parse_object wants a key after a ',' (json.c:185-189),
    /// json_parse_array a value (:218-221, json_parse_primitive :238-241). One pass, linear in the payload, which
    /// DchConnection bounds at maxRequestFrame.
    private static func scan(_ b: [UInt8]) -> (bytes: [UInt8], keys: [String: Int])? {
        func hex4(_ at: Int) -> Int? {
            guard at + 4 <= b.count else { return nil }
            return Int(String(decoding: b[at..<at + 4], as: UTF8.self), radix: 16)
        }
        var out: [UInt8] = [], keys: [String: Int] = [:], depth = 0, i = 0, comma = false
        out.reserveCapacity(b.count)
        while i < b.count {
            guard b[i] == 0x22 else {   // outside a string
                if b[i] == 0x7b || b[i] == 0x5b { depth += 1 } else if b[i] == 0x7d || b[i] == 0x5d {
                    if comma { return nil }
                    depth -= 1
                }
                if ![0x20, 0x09, 0x0a, 0x0d].contains(b[i]) { comma = b[i] == 0x2c }
                out.append(b[i])
                i += 1
                continue
            }
            comma = false
            let start = out.count
            out.append(b[i])
            i += 1
            while i < b.count, b[i] != 0x22 {
                guard b[i] == 0x5c, i + 1 < b.count else { out.append(b[i]); i += 1; continue }
                if b[i + 1] == 0x75, let u = hex4(i + 2), (0xd800...0xdfff).contains(u) {
                    if u <= 0xdbff, i + 12 <= b.count, b[i + 6] == 0x5c, b[i + 7] == 0x75,
                       let low = hex4(i + 8), (0xdc00...0xdfff).contains(low) {
                        out += b[i..<i + 12]   // a pair
                        i += 12
                    } else {
                        out += Array(#"\u0000"#.utf8)
                        i += 6
                    }
                    continue
                }
                out += b[i...i + 1]
                i += 2
            }
            if i < b.count { out.append(b[i]); i += 1 }   // the closing quote
            var j = i
            while j < b.count, [0x20, 0x09, 0x0a, 0x0d].contains(b[j]) { j += 1 }
            if depth == 1, j < b.count, b[j] == 0x3a,
               let key = (try? JSONSerialization.jsonObject(with: Data(out[start...]), options: .fragmentsAllowed)) as? String {
                keys[key, default: 0] += 1
            }
        }
        return (out, keys)
    }

    /// #885: cols and rows as dch serve's rq_size (v1.58.0 serve.c:168-179): a missing, unreadable or non-positive
    /// value is 80 and 24, past 1000 it is 1000. Unclamped, a phone's rows of 70000 trapped in PtyChild's UInt16(rows).
    /// #886 (QA #755 INFO-3): readable is a JSON integer only, as jint's tok_int (v1.58.0 rframe.c:282-298); `as? Int`
    /// alone also took 30.0, 1e2 and true. JSONSerialization keeps a fraction or exponent as a double ("d").
    static func size(_ o: [String: Any]) -> (cols: Int, rows: Int) {
        func one(_ key: String, _ none: Int) -> Int {
            guard let n = o[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  !"fd".utf8.contains(UInt8(bitPattern: n.objCType.pointee)), let v = n as? Int, v > 0 else { return none }
            return min(v, 1000)
        }
        return (one("cols", 80), one("rows", 24))
    }
}

/// One client connection. Parses frames off the socket and either answers a
/// control request or, once attached, bridges the pty.
final class DchConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let queue: DispatchQueue
    private let log: Logger
    private let onClose: (ObjectIdentifier) -> Void
    /// Called once this connection owns a dch client for `name`, so the server can
    /// retire any earlier connection still holding a client for the SAME session.
    private let onAttach: (ObjectIdentifier, String) -> Void
    private var closed = false
    private var buffer = Data()
    private var pty: PtyChild?
    /// dch session name of the attached session — needed to ask dch for its mirror.
    private var sessionName: String?

    /// The session this connection attached to, once it has one.
    var attachedSession: String? { sessionName }
    /// #591: the history and control verbs' dch, server-wide (DchControlOps.live).
    var ops = DchControlOps.live
    /// #616: the library request's files (DchLibraryOps.dir).
    var library = DchLibraryOps()
    /// #760: sidekickSync's merge; its adopt runs on main.
    var sidekick = DchSidekickOps()
    /// #1756: groupsSync's merge; its adopt runs on main.
    var groups = DchGroupsOps()
    /// #617: the clipboard requests' store, folders and gate.
    var clipboard = DchClipboardOps()
    /// #617: this connection's clipboardUpload, which its data frames feed. On `queue`.
    private var upload: DchClipboardUpload?
    /// #617 fix round 1: this connection ever started a clipboardUpload. Sticky: after an
    /// early reply the phone's leftover data frames would otherwise reach a later pty.
    private var uploaded = false
    /// #618: the phone's chats with the local model, server-wide (DchChat.shared).
    var chat = DchChat.shared
    /// #618: this connection's models or chat request; closing cancels it. On `queue`.
    private var chatTask: Task<Void, Never>?
    /// #618: this connection ever started a chat. Sticky, as `uploaded`.
    private var chatted = false
    /// #619: the phone's allowlisted palette commands and their gate.
    var commands = DchCommandOps()
    /// #619: this connection's commands or runCommand request; closing cancels it. On `queue`.
    private var commandTask: Task<Void, Never>?
    /// #627: the kill frame's `dch -k <name>`; tests set a recorder so no real dch runs.
    var kill: (String) -> Void = { DchCommand.kill($0) }
    /// QA #606 F1: the rename frame's `dch -m <name> <alias>`; tests set a recorder.
    /// #811: nil when dch took it, else the 0x13 message.
    var rename: (String, String) -> String? = { DchCommand.setAlias($0, alias: $1) }
    /// #765: the island's list cache and the watch streams, server-wide; nil = always fork.
    var watch: DchWatchHub?
    /// QA #625 F1: attach/create's pty (exe, args, cols, rows, onOutput, onExit); tests make it
    /// throw as a failed forkpty does.
    var spawn: (String, [String], Int, Int, @escaping ([UInt8]) -> Void, @escaping (Int32) -> Void) throws -> PtyChild = {
        try PtyChild(exe: $0, args: $1, env: DchCommand.childEnv(), cols: $2, rows: $3, onOutput: $4, onExit: $5)
    }
    /// #1119: the socket dir the spawned client's session lives in (the exit frame's detach probe); tests point it
    /// at a tempDir.
    var sessionSocketDir: () -> String = { DchCommand.socketDir }
    /// #765 J16: the list frame's dch fork when the island has no list; tests count it.
    var listSessions: () -> [DchListRow] = { DchCommand.listSessions() }
    /// #838: the ctl request's dch, its timeout and cap; tests point it at a fake.
    var ctl = DchCtlOps()
    /// #1556: the per-device `--xray --follow` count every connection shares; tests give their rigs one of their own.
    var follows = DchFollows.shared
    /// #838: the one gate 0x02 create and ctl's --spawn and --revive share, and "create" in ops. This Mac always
    /// allows create (no setting); a seam so tests can serve as a dch serve without --allow-create does.
    var createAllowed: @Sendable () -> Bool = { true }
    /// #838: this connection's running ctl; closing kills its child. On `queue`. #1013: held until its dch is
    /// reaped, past a cut's early 0x33 (DchCtlJob.reaped).
    private(set) var ctlJob: DchCtlJob?
    /// #841: a ctl ran on this connection (running or warm): it takes only ctl frames from then on. On `queue`.
    private var ctlConnection = false
    /// #838 amendment 4: a connection that ran a 0x30 closes after `ctlIdle` with no frame from the
    /// client and no ctl running (#841: it never attaches or watches). `clock` is a seam for tests. On `queue`.
    var ctlIdle: TimeInterval = 300
    var clock: @Sendable () -> Date = { Date() }
    private var lastActive = Date.distantPast
    private var idleArmed = false
    /// #765: this connection is a watch stream (not a keep-awake client). On `queue`.
    private(set) var watching = false
    /// QA #462 M3: a history/control request of this connection awaits its reply. On `queue`.
    private(set) var inFlight = false
    /// Test seam (#591): frames go here instead of the socket.
    var sendOverride: (@Sendable (Data) -> Void)?
    /// #1013 test seam: a streamed frame goes here instead of the socket; it calls back (failed or not) once the
    /// client took it, or never (untaken).
    var streamSendOverride: (@Sendable (Data, @escaping @Sendable (Bool) -> Void) -> Void)?

    init(conn: NWConnection, queue: DispatchQueue, log: Logger,
         onClose: @escaping (ObjectIdentifier) -> Void,
         onAttach: @escaping (ObjectIdentifier, String) -> Void = { _, _ in }) {
        self.conn = conn
        self.queue = queue
        self.log = log
        self.onClose = onClose
        self.onAttach = onAttach
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        conn.start(queue: queue)
        receive()
    }

    /// #776: `last`, a frame that must reach the client before the FIN (the receive guard's
    /// error, QA #625 F1 a failed spawn's): sent as the final message, and the cancel waits for its completion (5 s at
    /// most), as startSession's exit frame. Once closed nothing is read, handled or sent.
    func close(after last: Data? = nil) {
        guard !closed else { return }
        closed = true
        buffer.removeAll()
        pty?.terminate()       // kill the dch client → master daemon survives
        pty = nil
        upload?.cancel()       // #617: a dropped upload discards its partial item
        chatTask?.cancel()     // #618: a dropped chat stops its generation
        commandTask?.cancel()  // #619: its reply is dropped (a handler already running finishes)
        ctlJob?.cancel()       // #838: kills its dch's process group (a --follow ends here)
        watch?.remove(ObjectIdentifier(self))   // #765: its timers go with it
        if let last, sendOverride == nil {
            // A failed send completes too; the failsafe covers one that never does. cancel() is idempotent.
            let conn = conn
            conn.send(content: last, contentContext: .finalMessage, completion: .contentProcessed { _ in conn.cancel() })
            queue.asyncAfter(deadline: .now() + 5) { conn.cancel() }
        } else {
            if let last { sendOverride?(last) }
            conn.cancel()
        }
        onClose(ObjectIdentifier(self))
    }

    /// #852: DchSessionServer.stop's close: a running ctl gets the short grace (DchCtlJob.serverStop).
    func serverStop() {
        ctlJob?.serverStop()
        close()
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.ingest(data) }
            if isComplete || error != nil { self.close(); return }
            guard !self.closed else { return }
            // #617: an upload's unwritten backlog pauses reading until its disk catches up.
            guard let upload = self.upload else { return self.receive() }
            upload.whenDrained { [weak self] in
                guard let self else { return }
                self.queue.async { [weak self] in if self?.closed == false { self?.receive() } }
            }
        }
    }

    /// Raw socket bytes, on `queue`; a test seam too (#617 fix round 1).
    func ingest(_ data: Data) {
        guard !closed else { return }   // #776: nothing is read past a close (the receive guard's included)
        buffer.append(data)
        drain()
    }

    /// Pull complete frames out of `buffer` and dispatch them.
    private func drain() {
        while buffer.count >= 5 {
            let type = buffer[buffer.startIndex]
            let len = buffer.withUnsafeBytes { raw -> Int in
                let b = raw.baseAddress!.advanced(by: 1).assumingMemoryBound(to: UInt8.self)
                return (Int(b[0]) << 24) | (Int(b[1]) << 16) | (Int(b[2]) << 8) | Int(b[3])
            }
            // #617: a length past maxRequestFrame is garbage, whatever the frame type.
            // #776: its error goes before the FIN (an immediate cancel dropped it on the wire).
            // #1136: serve's core control frames past 64 KiB too, on the header alone, as serve.
            guard len <= (DchFrame.isServeControl(type) ? DchFrame.maxControlFrame : DchFrame.maxRequestFrame) else {
                return close(after: DchControlOps.error("frame too large"))
            }
            guard buffer.count >= 5 + len else { return }   // wait for the rest
            let payload = buffer.subdata(in: buffer.index(buffer.startIndex, offsetBy: 5)..<buffer.index(buffer.startIndex, offsetBy: 5 + len))
            buffer.removeSubrange(buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: 5 + len))
            lastActive = clock()
            handle(type: type, payload: payload)
        }
    }

    private func armIdle(after delay: TimeInterval) {
        guard !idleArmed, !closed else { return }
        idleArmed = true
        queue.asyncAfter(deadline: .now() + max(delay, 1)) { [weak self] in self?.idleTick() }
    }

    /// The warm ctl connection's idle check (amendment 4). On `queue`; re-arms itself until it closes.
    func idleTick() {
        idleArmed = false
        guard !closed else { return }
        let quiet = clock().timeIntervalSince(lastActive)
        if !inFlight, quiet >= ctlIdle { return close() }
        armIdle(after: inFlight ? ctlIdle : ctlIdle - quiet)
    }

    private func send(_ frame: Data) {
        if let sendOverride { return sendOverride(frame) }
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    /// A request's one final reply, from any thread: back on `queue`, dropped once closed.
    /// It ends an upload too: data frames after it (the phone's, sent before it read an
    /// early reply) find no upload and no pty, and are dropped.
    /// QA #606 F1: `listChanged`, the reply of a verb that changes the list.
    private func finalReply(_ frame: Data, listChanged: Bool = false) {
        queue.async {
            if listChanged { self.watch?.changed() }
            self.inFlight = false
            self.upload = nil
            self.chatTask = nil
            self.commandTask = nil
            // #1013: a cut's 0x33 (timeout, cap) comes before the reap; the slot stays taken until it (startCtl).
            if self.ctlJob?.reaped ?? true { self.ctlJob = nil }
            self.lastActive = self.clock()   // a warm connection's idle time starts at its reply
            if !self.closed { self.send(frame) }
        }
    }

    private final class SendResult: @unchecked Sendable { var failed = false }

    /// #617: a stream's non-final frame, from the stream's own thread (never `queue`):
    /// handed to the socket and waited on, as the pty pump does, so a big item never
    /// piles up in NWConnection's send queue. False once the connection is gone.
    /// #1013: untaken `stall` seconds (or `stall` past `end`, a ctl's timeout, when that is later), it closes:
    /// dch serve's #201 rule (serve.c:2262-2270@v1.73.0) for a ctl; 60 s for a 0x16 reply.
    private func sendStreamed(_ frame: Data, stall: TimeInterval = 60, end: DispatchTime? = nil) -> Bool {
        guard !queue.sync(execute: { closed }) else { return false }
        if streamSendOverride == nil, let sendOverride { sendOverride(frame); return true }
        let sem = DispatchSemaphore(value: 0), result = SendResult()
        let done: @Sendable (Bool) -> Void = { failed in
            result.failed = failed
            sem.signal()
        }
        if let streamSendOverride { streamSendOverride(frame, done) } else {
            conn.send(content: frame, completion: .contentProcessed { e in done(e != nil) })
        }
        guard sem.wait(timeout: max(end ?? .now(), .now()) + stall) == .success else {
            log.info("output not taken for \(stall, privacy: .public) s; closing")
            queue.async { self.close() }
            return false
        }
        return !result.failed
    }

    func handle(type: UInt8, payload: Data) {
        // #841, dch 1.42 serve.c on_frame: a ctl connection (running or warm) stays one. Its frames are
        // read while the ctl runs, so an attach, watch or request there would mix into the ctl's stream.
        if ctlConnection, ![DchFrame.machineInfo, DchFrame.list, DchFrame.ctl, DchFrame.ctlCancel].contains(type) {
            // QA #688 INFO-1: serve refuses only the frames it reads whole (rframe.c rf_control: 0x01-0x09,
            // 0x2e); the rest (0x10, 0x0a, any type it does not serve, Prosper's Mac-only requests too) it
            // drops unread, with no frame and no close.
            guard (0x01...0x09).contains(type) || type == DchFrame.watch else { return }
            return close(after: DchControlOps.error(DchCtl.ctlOnly))
        }
        // #1178: a watch stream reads the list, nothing else: kill and rename get serve's 0x13 and the stream stays
        // open, before anything runs or marks the list changed (on_kill_rename, v1.66.0 serve.c:1175-1179). On `queue`.
        if watching, type == DchFrame.kill || type == DchFrame.rename {
            return send(DchControlOps.error(Self.watchKillRename))
        }
        // QA #606 F1: once a list-changing request ran (for #591's verbs: was sent off, then
        // again on the reply), the list frame forks until the island has the change.
        defer { if DchFrame.listChanging.contains(type) { watch?.changed() } }
        switch type {
        case DchFrame.list:
            // #765 J16: the island's list when it has one for this dir and no change is pending, else one dch fork.
            send(DchFrame.encode(DchFrame.listResp, [UInt8](watch?.listReply() ?? DchFrame.listPayload(listSessions()))))
        case DchFrame.watch:
            startWatch(payload)
        case DchFrame.kill:
            // #885: DchFrame.request: a payload or a name serve cannot read runs no dch -k, as serve (0x14).
            if let o = DchFrame.request(payload), let n = o["name"] as? String {
                // #627: dch's -k takes no name starting with '-'; it would re-parse "--all" as a flag. QA #741 (#879):
                // the first byte, as serve (v1.57.0 serve.c:1164-1168), not a Character: "-" + U+0301 is one.
                guard n.utf8.first != 0x2d else { return send(DchControlOps.error(DchControlOps.dashNameRefusal)) }
                // #879: dch serve runs no -k for a name name_ok refuses, and still answers the empty 0x14
                // (on_kill_rename, v1.57.0 serve.c:1174-1184).
                if DchCtl.nameOK(n) { kill(n) }
            }
            send(DchFrame.encode(DchFrame.ok, []))
        case DchFrame.rename:
            let o = DchFrame.request(payload)   // #885
            // #850: dch serve refuses an id-shaped alias before running dch, whatever the name (v1.57.0
            // serve.c:1169-1172). #863: it checks a name starting with "-" first (v1.57.0 serve.c:1164-1168), so
            // such a pair gets DASH_MSG. Prosper still runs dch -m for a dash name with any other alias (remote-frames.md).
            if let a = o?["alias"] as? String, DchControlOps.idShaped(a) {
                let dash = (o?["name"] as? String)?.utf8.first == 0x2d   // QA #727 INFO-4: the byte, as serve
                return send(DchControlOps.error(dash ? DchControlOps.dashNameRefusal : DchControlOps.idShapedRefusal))
            }
            // #879: then name_ok (v1.57.0 serve.c:1174): serve runs no dch -m for a name it refuses (and answers
            // the empty 0x14); Prosper reports it, as every rename it does not do (#811). A dash name is left to
            // dch -m, as above.
            if let n = o?["name"] as? String, n.utf8.first != 0x2d, !DchCtl.nameOK(n) {
                return send(DchControlOps.error(DchCtl.invalidName))
            }
            // #885 (QA #748 INFO-3): an alias serve's jstr cannot read (no string, given twice, a NUL, 1024 bytes or
            // more: alias[1024], v1.58.0 serve.c:1167, :1174, :1187) runs no dch -m and answers the empty 0x14, as
            // there; before, Prosper ran dch -m <name> "" (clearing the alias) or passed the NUL to Process.
            if let a = o?["alias"], (a as? String).map({ $0.utf8.count > 1023 }) ?? true {
                return send(DchFrame.encode(DchFrame.ok, []))
            }
            if let o, let n = o["name"] as? String,
               let message = rename(n, o["alias"] as? String ?? "") {
                // #811 (QA #636 INFO-1): dch refused it (a just-exited session exits 1); a malformed request stays 0x14 (spec).
                return send(DchControlOps.error(message))
            }
            send(DchFrame.encode(DchFrame.ok, []))
        case DchFrame.attach, DchFrame.create:
            startSession(type: type, payload: payload)
        case DchFrame.data:
            if let upload { upload.feed(payload) } else { pty?.write([UInt8](payload)) }
        case DchFrame.resize:
            if let o = DchFrame.request(payload) {   // #885: rq_json, then rq_size (v1.58.0 serve.c:1807-1813)
                let (cols, rows) = DchFrame.size(o)
                pty?.resize(cols: cols, rows: rows)
            }
        case DchFrame.redraw:
            // #885: the jiggle, then SIGURG to this connection's own dch client, which re-arms the session's
            // modes, as dch serve 1.58.0 (serve.c:1815-1829). Runs on `queue`.
            pty?.redraw(rearm: true)
        case DchFrame.snapshot:
            sendSnapshot()
        case DchFrame.putClipboard:
            Self.setPasteboardImage(payload)
            send(DchFrame.encode(DchFrame.ok, []))
        case DchFrame.putClipboardText:
            send(clipboard.putText(payload))
        case DchFrame.clipboardUpload:
            // #617: one upload per connection; its data frames follow and feed it.
            guard !closed else { return }
            guard !inFlight, upload == nil else { return send(DchControlOps.error("busy with an earlier request")) }
            // Data frames are this connection's keystrokes once attached.
            guard pty == nil else { return send(DchControlOps.error("clipboardUpload needs its own connection")) }
            inFlight = true
            uploaded = true
            let up = DchClipboardUpload(ops: clipboard, reply: { self.finalReply($0) },
                                        closeConnection: { [weak self] in
                                            guard let self else { return }
                                            self.queue.async { [weak self] in self?.close() }
                                        })
            upload = up
            up.start(payload)
        case DchFrame.machineInfo:
            // Identity-only handshake (read-only, no side effects). Lets the paired
            // app bind this connection to a stable machine + its wake id, so it can
            // wake the right Mac later regardless of which address was dialed. The
            // wake config itself (enabled/cadence) is fetched authenticated from the
            // server; only non-secret identity goes over the tailnet.
            // #671: the revive_no_message bit probes `dch --version` (4 s per hung candidate),
            // so it runs off this queue as #591's verbs do; the rest is read here, as before.
            // The phone sends 0x08 alone on its own connection, so the reply may trail others.
            let deviceID = SupporterStore.deviceID(), hostname = SupporterStore.deviceName()
            let wakeId = LiveExtensionHostServices.currentWakeId, clip = clipboard.enabled()
            clipboard.log(.default, "machineInfo: clipboard \(clip ? "advertised" : "not advertised")")   // #701
            let chat = chat.available, commands = commands.enabled(), ops = ops, watch = watch?.available() ?? false
            let create = createAllowed(), ctl = ctl, shim = ops.shim()   // #2506
            // #704: the phone gives up after 2 s and a cold probe can take 4 s per hung
            // candidate, so the reply waits at most 0.25 s for it (a cached probe is a stat
            // per candidate). Past that it goes without the bit; the probe runs on and fills
            // probedVersion's cache, timeouts included, for the next handshake.
            let answered = OSAllocatedUnfairLock(initialState: false)
            let answer: @Sendable (Bool, Bool) -> Void = { revive, xray in
                guard answered.withLock({ done in defer { done = true }; return !done }) else { return }
                let frame = DchFrame.encode(DchFrame.machineInfoResp, json: DchFrame.machineInfo(
                    deviceID: deviceID, hostname: hostname, wakeId: wakeId, clipboard: clip, chat: chat,
                    commands: commands, reviveNoMessage: revive, watch: watch, create: create, xray: xray, ctl: ctl.offered(),
                    shim: shim))
                self.queue.async { if !self.closed { self.send(frame) } }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                answer(DchCommand.gate(ops.binary(), masters: [], minimum: AgentIsland.reviveNoMessageMinimum).isOK, ctl.xrayOffered())
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) { answer(false, false) }
        case DchFrame.models, DchFrame.chat:
            // #618: one request per connection, as clipboardUpload; a chat's deltas come
            // back in order on `queue`, then the one final reply.
            guard !closed else { return }
            guard !inFlight else { return send(DchControlOps.error("busy with an earlier request")) }
            if type == DchFrame.chat {
                // Never on an attached connection, and a chat's connection never attaches.
                guard pty == nil else { return send(DchControlOps.error("chat needs its own connection")) }
                chatted = true
            }
            inFlight = true
            let chat = chat
            let reply: DchControlOps.Reply = { self.finalReply($0) }
            let send: DchControlOps.Reply = { f in self.queue.async { if !self.closed { self.send(f) } } }
            chatTask = Task {
                if type == DchFrame.models { return await chat.models(payload, reply: reply) }
                await chat.chat(payload, send: send, reply: reply)
            }
        case DchFrame.commands, DchFrame.runCommand:
            // #619: one request per connection, as chat. A single reply and no data frames,
            // so an attached connection may run one too and nothing sticky is needed.
            guard !closed else { return }
            guard !inFlight else { return send(DchControlOps.error("busy with an earlier request")) }
            inFlight = true
            let commands = commands
            let reply: DchControlOps.Reply = { self.finalReply($0) }
            commandTask = Task { await commands.handle(type, payload, reply: reply) }
        case DchFrame.ctl:
            startCtl(payload)
        case DchFrame.ctlCancel:
            ctlJob?.cancelRequest()   // a 0x34 with no ctl running, or after its 0x33: ignored, no frame
        case DchFrame.history, DchFrame.revive, DchFrame.restart, DchFrame.stop, DchFrame.library,
             DchFrame.putPhoneSnippets, DchFrame.sidekickSync, DchFrame.groupsSync, DchFrame.pin, DchFrame.forget, DchFrame.forgetAll,
             DchFrame.clipboardList, DchFrame.clipboardItem, DchFrame.addClipboardHistory:
            // #591: off this queue, unlike kill: the reads fork dch and a restart can
            // take minutes, while every connection (and each attached pty's send
            // completions) runs on this one queue. The one reply comes back here.
            // QA #462 M3: a closed connection forks nothing, and one request is in
            // flight per connection; another meanwhile is refused at once. A verb
            // already started is not cancelled when the connection closes: a restart
            // the phone started finishes, and its reply is dropped by !closed below.
            guard !closed else { return }
            // #841 (QA #680 INFO-8): revive and restart start processes, so they follow the create gate
            // as 0x02 and ctl's --spawn and --revive do (dch serve: CTL_CREATE, and no attach that would start one).
            if [DchFrame.revive, DchFrame.restart].contains(type), !createAllowed() {
                return send(DchControlOps.error(DchCtl.createOff))
            }
            guard !inFlight else { return send(DchControlOps.error("busy with an earlier request")) }
            inFlight = true
            let ops = ops, library = library, clipboard = clipboard, sidekick = sidekick, groups = groups
            let changes = DchFrame.listChanging.contains(type)
            DispatchQueue.global(qos: .userInitiated).async {
                let reply: DchControlOps.Reply = { self.finalReply($0, listChanged: changes) }
                switch type {
                case DchFrame.library: library.handle(payload, reply: reply)
                case DchFrame.putPhoneSnippets: library.put(payload, reply: reply)
                case DchFrame.sidekickSync: sidekick.handle(payload, reply: reply)
                case DchFrame.groupsSync: groups.handle(payload, reply: reply)
                case DchFrame.clipboardList, DchFrame.clipboardItem, DchFrame.addClipboardHistory:
                    clipboard.handle(type, payload, send: { self.sendStreamed($0) }, reply: reply)
                default: ops.handle(type, payload, reply: reply)
                }
            }
        default:
            break
        }
    }

    /// #838: 0x30 → its dch's 0x31/0x32 chunks, then 0x33; or one 0x13 and nothing runs. Checked
    /// here, run off this queue. Ungated by any setting, as attach input, kill and rename.
    /// #841, as dch 1.42 serve: one ctl at a time per connection, another meanwhile gets DchCtl.busy and
    /// nothing closes; any other refusal is the last frame, 0x13 then the FIN (a warm connection too).
    private func startCtl(_ payload: Data) {
        guard !closed else { return }
        guard pty == nil, !watching, ctlJob != nil || !inFlight else { return send(DchControlOps.error(DchCtl.ownConnection)) }
        guard ctlJob == nil else { return send(DchCtl.busy) }
        let o = DchFrame.request(payload)   // #885
        // #885: serve's words for an argv or a cwd it cannot read: of a wrong type, given twice, a word or the cwd
        // holding a NUL, a cwd past PATH_MAX - 1 bytes (ctl_request, v1.58.0 serve.c:1223-1233), before any other check.
        if let o, (o["argv"].map { !($0 is [String]) } ?? false)
            || (o["cwd"].map { (($0 as? String)?.utf8.count ?? Int.max) > Int(PATH_MAX) - 1 } ?? false) {
            return close(after: DchControlOps.error(DchCtl.unreadable))
        }
        guard let argv = o?["argv"] as? [String] else {
            return close(after: DchControlOps.error("malformed ctl request: send {\"argv\": [verb, name, ...]}"))
        }
        let ctl = ctl, create = createAllowed(), cwd = o?["cwd"] as? String
        let cwdWhy = DchCtl.cwdRefusal(o?["cwd"], verb: argv.first ?? "")
        // (dch path, refusal). With xray off --xray is refused before any shape, as dch serve before 1.55.0
        // did (rframe.c:574-576@v1.54.0; 1.55.0+ runs it, ctl_xray, v1.57.0 rframe.c:682-683). The xray probe
        // may take seconds, so an --xray is vetted off this queue, every other 0x30 here.
        let vet: @Sendable () -> (String?, String?) = {
            if argv.first == "--xray", !ctl.xrayOffered() { return (nil, DchCtl.xrayOff) }
            if let why = DchCtl.refusal(argv, create: create, xrayDch: argv.first == "--xray" ? ctl.xrayDch() : nil) ?? cwdWhy { return (nil, why) }
            if argv.first == "--xray", let shim = ctl.shim() { return (shim.path, nil) }   // #2496: the shim's xray verb
            return ctl.path().map { ($0, nil) } ?? (nil, "dch is not available on this Mac")
        }
        let vetted = argv.first == "--xray" ? nil : vet()
        if let why = vetted?.1 { return close(after: DchControlOps.error(why)) }
        ctlConnection = true
        inFlight = true
        armIdle(after: ctlIdle)
        let job = DchCtlJob()
        ctlJob = job
        let follows = self.follows
        var device = ""   // #1556: serve counts follows per peer address (kids[i].ip)
        if case let .hostPort(host, _) = conn.endpoint { device = "\(host)" }
        DispatchQueue.global(qos: .userInitiated).async {
            let (path, why) = vetted ?? vet()
            guard let path else { return self.ctlFinal(DchControlOps.error(why ?? "")) }
            let follow = DchCtl.follows(argv), timeout = ctl.timeout(of: argv[0]), env = ctl.env()
            // #2172, #2173: an --answer's, --search's or --ref's text on dch's stdin, "-" in its argv (serve's ctl_secret)
            let run = DchCtl.secret(argv, xrayDch: argv.first == "--xray" ? ctl.xrayDch() : nil)
            // #2496: vet chose a dch shim's path for --xray: its `xray NAME FORM...` (no form: refused, nothing runs);
            // dch's argv unchanged
            let shimmed = argv.first == "--xray" && ctl.shim()?.path == path
            guard let runArgv = shimmed ? DchShimBackend.xrayArgs(run.argv) : run.argv else {
                return self.ctlFinal(DchControlOps.error(DchCtl.xrayOff))
            }
            // #1013: serve's ctl_end (serve.c:1512-1514@v1.73.0): none for a follow.
            let end: DispatchTime? = follow ? nil : .now() + timeout
            // #1556: only --xray --follow is counted (serve's CTL_NOCAP, serve.c:1515-1518@v1.99.0), not --follow.
            // shortcut: an older follow still between this add and its spawn is taken out uncut (cutTimeout needs a
            // pid; serve notes a follow only once forked); upgrade if two follows of one device ever start together.
            let counted = follow && argv.first == "--xray"
            if counted {
                let key = DchFollows.key(device: device, dir: DchCommand.socketDir(env: env), name: argv.dropFirst().first ?? "")
                for old in follows.add(job, key) { old.cutTimeout() }
            }
            // #1680, serve's ctl_busy (serve.c:1538-1574@v1.99.0): a counted follow busy at its start (nothing out but
            // "dch: busy", exit 1) runs once more DchCtl.retryDelay later, nothing sent, its slot kept; never a third run.
            for attempt in 1...2 {
                let busy = job.run(path: path, argv: runArgv, env: env, cwd: cwd, follow: follow, cap: ctl.cap, stdin: run.stdin,
                                   holdBusy: counted && attempt == 1, afterReap: ctl.afterReap, timeout: timeout, grace: ctl.grace(of: argv[0]),
                                   after: ctl.after, send: { self.sendStreamed($0, stall: ctl.stall, end: end) },
                                   reply: { self.ctlFinal($0) })
                guard busy else { break }
                ctl.retryWait(DchCtl.retryDelay)
            }
            if counted { follows.remove(job) }   // ended (reaped, or never ran): its slot is free
            // #1013: reaped: the slot is free. Only this job's: a 0x33 that found it reaped freed it, and a newer one may hold it.
            self.queue.async { if self.ctlJob === job { self.ctlJob = nil } }
        }
    }

    /// #841: a ctl's final frame. A 0x33 leaves the connection warm; a 0x13 (dch could not run, an
    /// --xray refused) is a refusal, so the FIN follows it, as dch serve.
    private func ctlFinal(_ frame: Data) {
        guard frame.first == DchFrame.error else { return finalReply(frame) }
        queue.async {
            self.inFlight = false
            self.ctlJob = nil
            self.close(after: frame)
        }
    }

    /// #765: 0x2e on a connection of its own: {} (or {"device_id"}) → the stream DchWatchHub
    /// runs until this connection closes. Refused while the island has no list for this dir:
    /// the phone keeps polling then.
    private func startWatch(_ payload: Data) {
        guard !closed, !watching else { return }
        guard pty == nil, !inFlight, !uploaded, !chatted else { return send(DchControlOps.error("watch needs its own connection")) }
        let o = DchFrame.request(payload)   // #885: rq_json (v1.58.0 serve.c:1689-1693)
        guard let o else { return send(DchControlOps.error("malformed watch request: send {}")) }
        // The phone sends {"device_id"} (Q8); a {} client's tailnet address stands for its device_id.
        var device = o["device_id"] as? String ?? ""
        if device.isEmpty, case let .hostPort(host, _) = conn.endpoint { device = "\(host)" }
        watching = true
        let ok = watch?.open(ObjectIdentifier(self), device: device,
                             send: { [weak self] frame, done in self?.streamSend(frame, done) ?? done() },
                             close: { [weak self] in self?.close() }) ?? false
        guard ok else {
            watching = false
            // #987: a list but no slot is the global ceiling; refused as serve's per-peer one, then closed.
            if watch?.available() == true { return close(after: DchWatchHub.busy) }
            return send(DchControlOps.error("watch needs Agent Island listing Remote Terminal's sessions"))
        }
    }

    /// #765: one stream frame, on `queue`; `done` once the socket took it (DchWatchHub's backlog).
    private func streamSend(_ frame: Data, _ done: @escaping @Sendable () -> Void) {
        guard !closed else { return done() }
        if let sendOverride { sendOverride(frame); return done() }
        conn.send(content: frame, completion: .contentProcessed { _ in done() })
    }

    /// Put an image the phone copied onto THIS Mac's clipboard. Claude Code's image
    /// paste reads the clipboard of the machine it runs on, so a phone that only
    /// sends ctrl-V pastes whatever the Mac happens to hold — Universal Clipboard
    /// syncs phone images to the Mac unreliably, which is why the phone ships the
    /// bytes itself and then sends ctrl-V.
    ///
    /// Deliberately synchronous on the connection queue: the ctrl-V arrives as the
    /// very next frame, so the clipboard has to be set before this returns.
    /// #617: also an upload's live image, on main.
    static func setPasteboardImage(_ data: Data) {
        guard !data.isEmpty, let image = NSImage(data: data) else { return }
        let png = data.starts(with: [0x89, 0x50, 0x4e, 0x47])
            ? data
            : image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
                .representation(using: .png, properties: [:])
        let pb = Pasteboard.general
        pb.clearContents()
        if let png { pb.setData(png, forType: .png) }
        if let tiff = image.tiffRepresentation { pb.setData(tiff, forType: .tiff) }
    }

    /// Answer a snapshot request with dch's own rendered screen (`--read --ansi`).
    /// The master keeps a full VT mirror of the session, so this is the authoritative
    /// picture of what the remote program has drawn — the client can repaint from it
    /// instead of waiting for the TUI to notice it should redraw. An empty payload
    /// means "no mirror" (a session whose master predates dch 1.2, or a lite build):
    /// the client then just keeps whatever it has.
    private func sendSnapshot() {
        guard let name = sessionName, !name.isEmpty else {
            send(DchFrame.encode(DchFrame.snapshotResp, []))
            return
        }
        // `--read` forks dch and round-trips the master socket; keep it off this
        // connection's queue so the pty byte pump never waits on it.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let screen = DchCommand.readScreen(name)
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                self.send(DchFrame.encode(DchFrame.snapshotResp, [UInt8](screen)))
            }
        }
    }

    /// #877: dch serve's answer to a 0x01 with no name, and to a 0x01/0x02 name it cannot read (serve.c:994@v1.54.0).
    static let needsName = "attach needs a session name"

    /// #1178: dch serve's answer to a kill or rename on a watch stream (v1.66.0 serve.c:1177).
    static let watchKillRename = "watch connections cannot kill or rename"

    /// #885: dch serve's answer to a create whose command it cannot read (v1.58.0 serve.c:1052-1053), and MAX_CMD (:101).
    static let badCommand = "malformed create request: command must be an array of strings"
    static let maxCommand = 256

    /// QA #625 F1: a failed spawn's 0x13, shown on the phone as written.
    static let spawnFailed = "Could not start the session: the Mac could not open a terminal."

    private func startSession(type: UInt8, payload: Data) {
        guard pty == nil else { return }  // one session per connection
        // #838: ctl's --spawn and --revive share this gate; always open on this Mac (dch serve's words without --allow-create).
        guard type != DchFrame.create || createAllowed() else { return send(DchControlOps.error(DchCtl.createOff)) }
        // #617 fix round 1: never on a connection that carried an upload (see `uploaded`).
        // #618: nor on one that chatted. #765: nor on a watch stream.
        guard !uploaded, !chatted, !watching else {
            return send(DchControlOps.error("\(uploaded ? "clipboardUpload" : chatted ? "chat" : "watch") connections cannot attach or create"))
        }
        // QA #741 (#879): a payload that is not a JSON object is refused before anything runs, as serve's rq_json
        // (v1.58.0 serve.c:145-163, :999-1003), a NUL byte anywhere and (#885) a UTF-8 BOM included; an empty one
        // reads as {} there too (DchFrame.request).
        guard let o = DchFrame.request(payload) else {
            return send(DchControlOps.error(type == DchFrame.create ? "malformed create request" : "malformed attach request"))
        }
        let name = o["name"] as? String
        // #877: dch serve's on_attach checks, in its order, each refused before any dch call (v1.58.0
        // serve.c:1005-1026). QA #727 INFO-3: jstr into name[NAME_CAP + 2] fails on a name that is no string or 257
        // bytes or more, and an attach needs a name at all. #879 r2, #885: a name holding a NUL or a lone surrogate
        // once decoded, or given twice, is NSNull here (DchFrame.request), so it is "no string".
        if (o["name"] != nil && name == nil) || (name?.utf8.count ?? 0) > DchCtl.nameCap + 1
            || (type == DchFrame.attach && (name ?? "").isEmpty) {
            return send(DchControlOps.error(Self.needsName))
        }
        if let name, !name.isEmpty {
            // QA #722 INFO-2, #727 INFO-1/4: a first byte "-" (listed or not), then name_ok for every name.
            guard name.utf8.first != 0x2d else { return send(DchControlOps.error(DchControlOps.dashNameRefusal)) }
            guard DchCtl.nameOK(name) else { return send(DchControlOps.error(DchCtl.invalidName)) }
            // #850: :1006, after name_ok (#727 INFO-2): a new session never takes a session_id's shape; a listed
            // one (legacy) still attaches by its exact listed name. An unavailable list ([] here, -1 there) refuses.
            if DchControlOps.idShaped(name), !listSessions().contains(where: { $0.name == name }) {
                return send(DchControlOps.error(DchControlOps.idShapedRefusal))
            }
        }
        // #885 (QA #748 INFO-3): a create's command serve cannot read (not an array of strings, a word holding a NUL,
        // given twice, more than MAX_CMD 256 words) starts nothing (v1.58.0 serve.c:1043-1056; MAX_CMD :101). Before,
        // Prosper started the default shell for one, or passed the NUL on to execve. serve's attach does not read
        // a command; Prosper's does (#879 R3), and one it cannot read (NSNull, DchFrame.request) is no command.
        if type == DchFrame.create, let c = o["command"], ((c as? [String])?.count ?? Int.max) > Self.maxCommand {
            return send(DchControlOps.error(Self.badCommand))
        }
        sessionName = name
        // #877 (QA #725 INFO-1): an interactive Claude gets `--name <session name>`, as a Mac New session
        // (#847, AgentIsland.naming); no name (dch picks one): left unnamed. dch serve passes it as sent.
        // #1228: an interactive Claude gets the Mac's Default model (withModel re-checks it; a typed --model wins),
        // create and attach alike: dch uses an attach's command only when it starts the session (dch.c do_attach:
        // a live socket goes to attach_main without argv), so an existing session is unchanged.
        let raw = AgentIsland.withModel((o["command"] as? [String]) ?? [], model: EngineSettings.current.agentIslandDefaultModel,
                                         effort: EngineSettings.current.agentIslandDefaultEffort)
        let command = name.map { $0.isEmpty ? raw : AgentIsland.naming(raw, name: $0) } ?? raw
        let (cols, rows) = DchFrame.size(o)

        // #2494: with a dch shim set, its `attach NAME [--force] --create -- ARGV` (dch's -E -n creates or attaches the
        // same way; no name: one of ours, a shim has no name picker); else dch's argv unchanged.
        let (exe, args) = DchCommand.phoneSpawn(name: name, command: command, attach: type == DchFrame.attach)
        do {
            let child = try spawn(
                exe, args, cols, rows,
                { [weak self] bytes in
                    // Blocking send = real backpressure. This runs on PtyChild's pump
                    // thread, so waiting here stalls the pty read; the pty kernel buffer
                    // then fills and the inner app's write() throttles — no unbounded
                    // growth in NWConnection's send queue on a fast stream (Claude Code).
                    guard let self else { return }
                    let sem = DispatchSemaphore(value: 0)
                    self.conn.send(content: DchFrame.encode(DchFrame.data, bytes),
                                   completion: .contentProcessed { _ in sem.signal() })
                    // Bounded, not forever: a phone that vanished mid-stream never
                    // acknowledges, and an unbounded wait parks this pump thread for
                    // good. The pty then stops being drained, the dch client blocks in
                    // write() — where it ignores SIGHUP — and detaching it becomes
                    // impossible. That is how clients leaked and narrowed the session.
                    // Well past any real stall on a tailnet; TCP keepalive kills the
                    // link at ~160s anyway, so this only fires when it is truly gone.
                    if sem.wait(timeout: .now() + 20) == .timedOut {
                        self.log.error("dch client stalled 20s — dropping the connection")
                        self.queue.async { self.close() }
                    }
                },
                { [weak self] code in
                    guard let self else { return }
                    // QA #606 F1: the session ended; the phone relists on the exit frame.
                    self.queue.async { self.watch?.changed() }
                    // Close only after the exit frame is handed to the stack, and mark
                    // it the final message so the FIN follows the data. cancel() right
                    // after send() could drop the unflushed frame — the client then
                    // saw a link drop, reattached, and resurrected the dead session.
                    // #1119: probed here, on the pump thread, so its up to 100 ms never holds the queue.
                    let detach = DchCommand.exitIsDetach(code: code, name: name, dir: self.sessionSocketDir())
                    self.conn.send(content: DchFrame.encode(DchFrame.exit, DchCommand.exitPayload(code: code, detach: detach)),
                                   contentContext: .finalMessage,
                                   completion: .contentProcessed { _ in self.close() })
                    // Failsafe: if the completion never fires (client stalled or gone
                    // mid-teardown), don't leak the connection. close() is idempotent.
                    self.queue.asyncAfter(deadline: .now() + 5) { self.close() }
                })
            pty = child
            child.run()
            // QA #606 INFO-9: dch's attach respawns a session whose master is gone (it decides by
            // connect() liveness, which a stat here cannot tell), so every attach that spawned
            // marks the list changed; create already did in handle (listChanging).
            if type == DchFrame.attach { watch?.changed() }
            // Our client is up and has already reported our window size, so retiring
            // the previous one can't leave the master on someone else's size. Order
            // matters: retire AFTER the spawn, never before — a failed spawn would
            // otherwise have killed a working client for nothing.
            if let name, !name.isEmpty { onAttach(ObjectIdentifier(self), name) }
        } catch {
            // QA #625 F1: the error goes before the FIN (an immediate cancel dropped it), and the
            // close discards whatever the client pipelined behind the attach. forkpty is the only
            // throw: the Mac is out of ptys or processes.
            log.error("dch server: spawn failed: \(String(describing: error), privacy: .public)")
            close(after: DchControlOps.error(Self.spawnFailed))
        }
    }
}

// MARK: - Phone library sync (#616)

/// The phone's "From your Mac" snippets and quicklinks, read-only. Each file is served
/// as stored (parsed and re-emitted, keys and its "version" untouched), since the phone
/// keeps its own copies in the same schema and merges nothing. Off the server queue;
/// every request gets exactly one reply.
struct DchLibraryOps: Sendable {
    /// nil: SnippetStore's and QuicklinkStore's own files. Tests point it at a tempDir()
    /// holding snippets.json and quicklinks.json, so no test reads ~/.config/prosper.
    var dir: URL?
    /// Per file. The phone refuses a frame over 8 MB (ProsperTransport.maxFrame), so
    /// two files at the cap still fit in one libraryResp.
    static let fileCap = 3 << 20
    static let maxReply = 8 << 20

    typealias Reply = DchControlOps.Reply

    struct File {
        var bytes = Data()
        var json: Any?
        var error: String?
    }

    /// #731: the phones' own sets, beside snippets.json and never inside it (so not in the etag).
    var phone: PhoneSnippetStore {
        dir.map { PhoneSnippetStore(url: $0.appendingPathComponent(PhoneSnippetStore.fileName)) } ?? .live
    }

    /// #731: 0x2c putPhoneSnippets → ok {count, hash} | error {message}.
    func put(_ payload: Data, reply: Reply) {
        switch phone.put(payload) {
        case let .ok(count, hash): reply(DchFrame.encode(DchFrame.ok, json: ["count": count, "hash": hash]))
        case let .refused(message): reply(DchControlOps.error(message))
        }
    }

    var urls: (snippets: URL, quicklinks: URL) {
        guard let dir else { return (SnippetStore.fileURL, QuicklinkStore.fileURL) }
        return (dir.appendingPathComponent("snippets.json"), dir.appendingPathComponent("quicklinks.json"))
    }

    func handle(_ payload: Data, reply: Reply) {
        let o = payload.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        guard let o, o.isEmpty || (o.count == 1 && o["etag"] is String) else {
            return reply(DchControlOps.error("malformed library request: send nothing, {} or {\"etag\": \"<hex>\"}"))
        }
        let (s, q) = (Self.read(urls.snippets), Self.read(urls.quicklinks))
        let etag = Self.etag(s.bytes, q.bytes)
        if o["etag"] as? String == etag { return reply(Self.encode(["etag": etag, "unchanged": true])) }
        var out: [String: Any] = ["etag": etag, "snippets": s.json ?? NSNull(), "quicklinks": q.json ?? NSNull()]
        var errors: [String: String] = [:]
        errors["snippets"] = s.error
        errors["quicklinks"] = q.error
        if !errors.isEmpty { out["errors"] = errors }
        reply(Self.encode(out))
    }

    /// Lowercase hex sha256 of the snippets bytes, 0x00, the quicklinks bytes.
    static func etag(_ snippets: Data, _ quicklinks: Data) -> String {
        var h = SHA256()
        h.update(data: snippets)
        h.update(data: Data([0]))
        h.update(data: quicklinks)
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Missing: empty bytes, null, no error. Over the cap: the first cap+1 bytes (for
    /// the etag), null, an error. Unreadable or not a JSON object/array: null, an error.
    /// QA #484 I1: opened O_NONBLOCK and read only as a regular file (as #608), so a
    /// FIFO there never blocks the reply; symlinks are followed (dotfile setups use them).
    static func read(_ url: URL) -> File {
        guard FileManager.default.fileExists(atPath: url.path) else { return File() }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return File(error: "unreadable") }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              let bytes = try? h.read(upToCount: fileCap + 1) ?? Data() else { return File(error: "unreadable") }
        guard bytes.count <= fileCap else { return File(bytes: bytes, error: "too large (over \(fileCap >> 20) MB)") }
        guard let json = try? JSONSerialization.jsonObject(with: bytes) else { return File(bytes: bytes, error: "malformed JSON") }
        return File(bytes: bytes, json: json)
    }

    /// libraryResp through the frame encoder; an error if the phone would refuse the frame.
    static func encode(_ o: [String: Any]) -> Data {
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]) else {
            return DchControlOps.error("library could not be encoded")
        }
        guard data.count <= maxReply else { return DchControlOps.error("library too large for one frame") }
        return DchFrame.encode(DchFrame.libraryResp, [UInt8](data))
    }
}

// MARK: - Sidekick pattern sync (#760)

extension Notification.Name {
    /// #760: a phone's sidekick pattern was adopted; the open Settings field re-reads it.
    static let sidekickPatternChangedExternally = Notification.Name("sidekickPatternChangedExternally")
}

/// #760: 0x2d sidekickSync. The phone sends its pattern and when it last edited it; the
/// newer one wins on both ends, so the pattern set on either applies to both. Exactly
/// one reply: ok {pattern, updated} carrying the winner, or error {message}.
struct DchSidekickOps: Sendable {
    /// The wire cap, in UTF-8 bytes.
    static let maxBytes = 512

    struct Value: Equatable, Sendable {
        /// Raw, as typed: only matching trims.
        var pattern: String
        /// Ms since epoch of the last edit; 0 = never edited.
        var updated: Int64
    }

    /// The newer `updated` wins and the Mac adopts a phone winner; a tie (both 0
    /// included) keeps the Mac's.
    static func merge(mac: Value, phone: Value) -> (winner: Value, adopt: Bool) {
        phone.updated > mac.updated ? (phone, true) : (mac, false)
    }

    /// {"pattern": String, "updated": integer}; nil for anything else.
    static func parse(_ payload: Data) -> Value? {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let pattern = o["pattern"] as? String,
              let n = o["updated"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let updated = n as? Int64 else { return nil }
        return Value(pattern: pattern, updated: updated)
    }

    /// After an adopt, on main: the island re-splits and an open Settings field follows.
    /// Tests swap it.
    var adopted: @MainActor @Sendable () -> Void = {
        AgentIslandController.shared.rowDetailsChanged()
        NotificationCenter.default.post(name: .sidekickPatternChangedExternally, object: nil)
    }

    /// #765: the Mac's pattern and stamp now (UserDefaults, any thread).
    static func current() -> Value {
        Value(pattern: EngineSettings.current.agentIslandSidekickPattern, updated: EngineSettings.current.agentIslandSidekickPatternUpdated)
    }

    /// #765: the watch stream's sidekick frame, ok {"sidekick": <what 0x2d answers>}; #1756: and "groups", what 0x2f answers.
    static func watchFrame(_ v: Value, groups: DchGroupsOps.Value) -> Data {
        DchFrame.encode(DchFrame.ok, json: ["sidekick": ["pattern": v.pattern, "updated": v.updated], "groups": groups.json])
    }

    func handle(_ payload: Data, reply: @escaping DchControlOps.Reply) {
        guard let phone = Self.parse(payload) else {
            return reply(DchControlOps.error("malformed sidekickSync request: send {\"pattern\": \"<text>\", \"updated\": <ms>}"))
        }
        let adopted = adopted
        // Read, merge and write on main, where Settings edits it, so no edit lands between.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let m = Self.merge(mac: Value(pattern: EngineSettings.current.agentIslandSidekickPattern,
                                              updated: EngineSettings.current.agentIslandSidekickPatternUpdated), phone: phone)
                // QA #597 F1: the cap guards the adopt only. A tie or a Mac win answers with the Mac's
                // value whatever the phone sent, so a Mac pattern over the cap echoed back never wedges sync.
                if m.adopt, phone.pattern.utf8.count > Self.maxBytes {
                    return reply(DchControlOps.error("sidekick pattern over \(Self.maxBytes) UTF-8 bytes"))
                }
                // #2069 round 2: a write that would move 0x2d to another group (or be dropped) is refused, never silent.
                if m.adopt, let why = EngineSettings.current.legacyRefusal(phone.pattern) { return reply(DchControlOps.error(why)) }
                if m.adopt {
                    Preferences.adoptSidekickPattern(m.winner.pattern, updated: m.winner.updated)
                    adopted()
                }
                reply(DchFrame.encode(DchFrame.ok, json: ["pattern": m.winner.pattern, "updated": m.winner.updated]))
            }
        }
    }
}

// MARK: - Session groups sync (#1756)

/// #1756: 0x2f groupsSync, agreed with prosper-ios 2026-11-20. {} reads the Mac's list; {groups, updated} writes it,
/// the newer `updated` winning as 0x2d (DchSidekickOps.merge; a tie keeps the Mac's). Exactly one reply: ok {groups,
/// updated} carrying the winner, or error {message}. As 0x2d's cap (QA #597 F1), the limits guard the adopt only: parse()
/// refuses what is malformed (and more than 8 groups, the Mac's own cap), and the rest are checked only when the phone's
/// write wins the merge, so an echo of the Mac's own list never wedges on them (#1777, QA n96).
struct DchGroupsOps: Sendable {
    static let maxIDBytes = 64
    static let malformed = "malformed groupsSync request: send {} to read, or {\"groups\": [...], \"updated\": <ms>}"
    static let tooMany = "more than \(SessionGroup.maxCount) groups"
    static let badName = "group name must be 1-32 UTF-8 bytes without = or control characters"
    static let duplicate = "duplicate group id or name"
    static let longPattern = "group pattern over \(DchSidekickOps.maxBytes) UTF-8 bytes"

    struct Value: Equatable, Sendable {
        /// In match order; [] = no split.
        var groups: [SessionGroup]
        /// Ms since epoch of the last save; 0 = never edited.
        var updated: Int64
        /// #2061 r3: ids the phone sent with "color": "" (set to Automatic); decode only, so a pick for them is dropped.
        var automatic: Set<String> = []

        /// #2061 r2: each group's "color" is the "#RRGGBB" the Mac shows (SessionGroup.colors over the stored Automatic
        /// colours, as Preferences.sessionGroupColors gives it, without its write: this runs off main too).
        var json: [String: Any] {
            let shown = SessionGroup.colors(groups, auto: EngineSettings.current.sessionGroupAutoColors)
            // #2069: a blank Sidekicks (isOff, "no split") is never sent; the stored list keeps it.
            return ["groups": groups.filter { !$0.isOff }.map { ["id": $0.id, "name": $0.name, "pattern": $0.pattern, "color": shown[$0.id] ?? ""] },
                    "updated": updated]
        }
    }

    enum Request: Equatable {
        case read
        case write(Value)
    }

    /// {} (no "groups" key) reads; {"groups": [{id, name, pattern, color?}], "updated": integer} writes, unknown keys ignored.
    /// #2061 r3: "color" absent, null or not a "#rrggbb" string keeps the Mac's pick (an old or buggy phone never wipes
    /// picks; ctl refuses such a value, a sync write must not fail over a decoration); "" sets Automatic.
    /// .failure carries the malformed message, or tooMany as soon as a 9th item is reached (#1777 n99: nothing past it is
    /// walked). The write's groups are as sent: `limitFailure` checks them once the write wins, then they are normalized.
    static func parse(_ payload: Data) -> Result<Request, Failure> {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return .failure(Failure(malformed)) }
        guard let raw = o["groups"] else { return .success(.read) }
        guard let items = raw as? [Any],
              let n = o["updated"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let updated = n as? Int64 else { return .failure(Failure(malformed)) }
        var list: [SessionGroup] = []
        var automatic = Set<String>()
        for item in items {
            if list.count == SessionGroup.maxCount { return .failure(Failure(tooMany)) }
            guard let g = item as? [String: Any], let id = g["id"] as? String, validID(id),
                  let name = g["name"] as? String, let pattern = g["pattern"] as? String else { return .failure(Failure(malformed)) }
            let color = g["color"] as? String
            if color == "" { automatic.insert(id) }
            list.append(SessionGroup(id: id, name: name, pattern: pattern, color: color))
        }
        return .success(.write(Value(groups: list, updated: updated, automatic: automatic)))
    }

    /// #2061 r2: a phone colour equal to the one the Mac shows for a group it keeps Automatic (`shown`, by id) is that
    /// Automatic colour sent back, not a pick: it stays nil, so the group keeps following the palette. A phone cannot
    /// tell a deliberate pick of that same colour apart; it looks the same until the palette moves.
    static func phonePicks(_ list: [SessionGroup], stored: [SessionGroup], shown: [String: String]) -> [SessionGroup] {
        list.map { g in
            var g = g
            if let c = g.color, c == shown[g.id], stored.first(where: { $0.id == g.id })?.color == nil { g.color = nil }
            return g
        }
    }

    /// The first limit a winning list breaks, nil when it keeps them all. #2069: a blank pattern is no limit: it is a
    /// manual-only group (#2062), which the editor keeps; a blank Sidekicks (isOff) is kept in the store too.
    static func limitFailure(_ list: [SessionGroup]) -> String? {
        if !list.allSatisfy({ SessionGroup.validName($0.name) }) { return badName }
        if !list.allSatisfy({ $0.pattern.utf8.count <= DchSidekickOps.maxBytes }) { return longPattern }
        if Set(list.map(\.id)).count != list.count || Set(list.map { SessionGroup.nameKey($0.name) }).count != list.count {
            return duplicate
        }
        return nil
    }

    struct Failure: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// 1-64 ASCII letters, digits, "_" or "-".
    static func validID(_ id: String) -> Bool {
        (1...maxIDBytes).contains(id.utf8.count)
            && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x5F || $0 == 0x2D }
    }

    /// The Mac's list and stamp now (UserDefaults, any thread).
    static func current() -> Value {
        Value(groups: EngineSettings.current.agentIslandSessionGroups, updated: EngineSettings.current.agentIslandSessionGroupsUpdated)
    }

    /// After an adopt, on main: the island regroups and an open Settings editor reloads. Tests swap it.
    var adopted: @MainActor @Sendable () -> Void = {
        AgentIslandController.shared.rowDetailsChanged()
        NotificationCenter.default.post(name: .sidekickPatternChangedExternally, object: nil)
    }

    func handle(_ payload: Data, reply: @escaping DchControlOps.Reply) {
        let request: Request
        switch Self.parse(payload) {
        case .failure(let f): return reply(DchControlOps.error(f.message))
        case .success(let r): request = r
        }
        let adopted = adopted
        // Read, merge and write on main, where Settings saves it, so no save lands between.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                var winner = Self.current()
                if case .write(let phone) = request, phone.updated > winner.updated {
                    if let message = Self.limitFailure(phone.groups) { return reply(DchControlOps.error(message)) }
                    let list = Self.phonePicks(SessionGroup.normalized(phone.groups), stored: winner.groups,
                                               shown: Preferences.sessionGroupColors())
                    Preferences.adoptSessionGroups(list, updated: phone.updated, automatic: phone.automatic)
                    winner = Self.current()   // #2061 r2: the stored list, its kept picks merged in
                    adopted()
                }
                reply(DchFrame.encode(DchFrame.ok, json: winner.json))
            }
        }
    }
}

// MARK: - Watch stream (#765)

/// #765: the phone's push stream (0x2e) and the island's list cache behind it. The island's
/// poller (AgentIslandController.onSessions) feeds `island`; nothing here forks dch or polls:
/// the only timers are a stream's 1 s trailing flush and its 25 s heartbeat. One stream:
///   listResp (the list snapshot), ok {"sidekick": {pattern, updated}, "groups": {groups, updated}} (#1756), then
///   listResp when the payload differs from the last one sent, at most 1 per second, the
///   trailing change always sent; the sidekick frame when the Mac's pattern changes, on
///   the same 1 s gap (a pattern typed in Settings is one frame per second, not per key);
///   ok {} after 25 s with nothing else sent (the phone calls 60 s of silence dead).
/// All on the server queue; tests drive it directly with their own clock and timers.
final class DchWatchHub: @unchecked Sendable {
    static let maxPerDevice = 4
    /// #987: live streams across every connection (dch serve has no global watch cap, only 16 per
    /// peer, serve.c:2680; 32 is two peers' worth). `streams` is the count: appended in `open`,
    /// removed only in `remove`, all on the server queue; no client value is added to anything.
    static let maxStreams = 32
    /// #987: the refusal past `maxStreams`, coded as dch serve's per-peer one (WATCH_BUSY_JSON, v1.73.0 serve.c:77).
    static let busy = DchFrame.encode(DchFrame.error, Array(#"{"code":"busy","message":"this Mac has 32 session list streams open already"}"#.utf8))
    static let minGap: TimeInterval = 1
    static let heartbeat: TimeInterval = 25
    /// Frames the socket has not taken yet: past this the phone is not reading (a
    /// suspended app whose socket stays open) and the stream closes instead of piling up.
    static let maxBacklog = 32

    /// Runs `work` after `delay` seconds; the returned closure cancels it.
    typealias Schedule = @Sendable (_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void
    typealias Send = (_ frame: Data, _ done: @escaping @Sendable () -> Void) -> Void

    /// The island's rows for one socket dir, sorted by name.
    struct Cache: Equatable, Sendable {
        let dir: String
        let rows: [DchListRow]
    }

    final class Stream: @unchecked Sendable {
        let id: ObjectIdentifier, device: String
        let send: Send, close: () -> Void
        var sent = Data(), pending: Data?, listAt: TimeInterval = 0
        var sidekick: DchSidekickOps.Value?, groups: DchGroupsOps.Value?, sidekickAt: TimeInterval = 0
        var backlog = 0
        var cancelFlush: (() -> Void)?, cancelBeat: (() -> Void)?, cancelSidekick: (() -> Void)?

        init(id: ObjectIdentifier, device: String, send: @escaping Send, close: @escaping () -> Void) {
            (self.id, self.device, self.send, self.close) = (id, device, send, close)
        }
    }

    private let now: @Sendable () -> TimeInterval
    private let schedule: Schedule
    /// Remote Terminal's dir now: a cache for another dir (isolation toggled since) is no cache.
    var remoteDir: @Sendable () -> String = { DchCommand.remoteSocketDir() }
    var sidekick: @Sendable () -> DchSidekickOps.Value = { DchSidekickOps.current() }
    /// #1756: the groups the frame carries beside the sidekick.
    var groups: @Sendable () -> DchGroupsOps.Value = { DchGroupsOps.current() }
    private var cache: Cache?
    /// QA #606 F1: when a list-changing request last ran (DchFrame.listChanging, a session's exit).
    /// dch has the change at once, the island a tick later: within ~3 s (a 1 s tick, then a
    /// fetch at most AgentPollGate.floor after its last). A publish sooner than `settle` may
    /// carry a read from before the change (a fork already running, or an activity-only tick),
    /// so only one `settle` or more after it clears this; until then the list frame forks.
    private var changedAt: TimeInterval?
    static let settle: TimeInterval = 5
    /// Open order: the first of a device is its oldest.
    private(set) var streams: [Stream] = []

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         schedule: @escaping Schedule) {
        self.now = now
        self.schedule = schedule
    }

    static func schedule(on queue: DispatchQueue) -> Schedule {
        { delay, work in
            let item = DispatchWorkItem(block: work)
            queue.asyncAfter(deadline: .now() + delay, execute: item)
            return { item.cancel() }
        }
    }

    /// The island's published sessions as Remote Terminal's rows: nil while the island is
    /// off or does not list `remote` (then a request forks, as before). Sorted by name, so
    /// an activity reorder of the island is no change; `published` already reads a session
    /// the island is auto-answering as working, as Live status does.
    /// #1519: `defaultModel`/`defaultEffort` are Preferences' Default model and effort ("" = none): a row carries the
    /// model and effort only when the Mac's badges would show them.
    static func cache(island sessions: [AgentSession]?, dirs: [String], remote: String,
                      defaultModel: String = "", defaultEffort: String = "") -> Cache? {
        guard let sessions, dirs.contains(remote) else { return nil }
        let rule = AgentIslandRowDetails(defaultModel: defaultModel, defaultEffort: defaultEffort)
        let rows = sessions.filter { $0.key.dir == remote }.sorted { $0.name < $1.name }.map { s in
            let label = AgentSidebar.modelLabel(s)
            let me = rule.modelEffort(model: label, effort: label == nil ? nil : s.effort)
            return DchListRow(name: s.name, alias: s.alias, activityEpoch: Int(s.activity), state: s.wireState ?? wireState(s.state),
                       agents: s.agents, meta: s.meta, metaEpoch: s.metaEpoch, version: s.version, cwd: s.cwd, harness: s.harness,
                       model: me.model ?? "", effort: me.effort ?? "",
                       // shortcut: AgentSession.shells is [] for dch's [] and for no key alike, so the cached list sends no "shells"
                       // for either (as a fork does for no key); upgrade when AgentSession keeps the nil.
                       shells: s.shells.isEmpty ? nil : s.shells, agent: s.agent,
                       questions: s.questions, schedules: s.schedules)
        }
        return Cache(dir: remote, rows: rows)
    }

    static func wireState(_ s: AgentState) -> String {
        switch s {
        case .blocked: "blocked"
        case .working: "working"
        case .done: "done"
        case .idle: "idle"
        }
    }

    /// listResp's payload from the cache, nil when there is none for Remote Terminal's dir.
    func cachedList() -> Data? {
        guard let cache, cache.dir == remoteDir() else { return nil }
        return DchFrame.listPayload(cache.rows)
    }

    func available() -> Bool { cache.map { $0.dir == remoteDir() } ?? false }

    /// QA #606 F1: a request changed the list; the list frame forks until the island has it.
    func changed() { changedAt = now() }

    /// The list frame's payload from the cache; nil (one dch fork) with no cache or a change
    /// the island may not have yet.
    func listReply() -> Data? { changedAt == nil ? cachedList() : nil }

    /// Every island publish (nil: it stopped). No list any more closes the streams, so the
    /// phone reconnects and, refused, polls.
    /// ponytail: with no publish after `settle` (every session idle, nothing changes) the list
    /// keeps forking, as before #765, until the next one; add a time cap if that ever costs.
    func island(_ new: Cache?) {
        if let t = changedAt, now() - t >= Self.settle { changedAt = nil }
        cache = new
        guard !streams.isEmpty else { return }
        guard let payload = cachedList() else { return streams.forEach(drop) }
        for s in streams { offer(s, payload) }
    }

    /// A 5th stream of a device closes its oldest first. False (nothing sent): no list, or (#987)
    /// `maxStreams` live already (`available()` tells the two apart).
    func open(_ id: ObjectIdentifier, device: String, send: @escaping Send, close: @escaping () -> Void) -> Bool {
        guard let payload = cachedList() else { return false }
        while streams.filter({ $0.device == device }).count >= Self.maxPerDevice,
              let oldest = streams.first(where: { $0.device == device }) {
            drop(oldest)
        }
        guard streams.count < Self.maxStreams else { return false }
        let s = Stream(id: id, device: device, send: send, close: close)
        streams.append(s)
        (s.sent, s.listAt) = (payload, now())
        emit(s, DchFrame.encode(DchFrame.listResp, [UInt8](payload)))
        let v = sidekick(), g = groups()
        (s.sidekick, s.groups, s.sidekickAt) = (v, g, now())
        emit(s, DchSidekickOps.watchFrame(v, groups: g))
        return true
    }

    /// The connection closed: forget the stream and cancel its timers. Idempotent.
    func remove(_ id: ObjectIdentifier) {
        guard let i = streams.firstIndex(where: { $0.id == id }) else { return }
        let s = streams.remove(at: i)
        s.cancelFlush?(); s.cancelBeat?(); s.cancelSidekick?()
        s.cancelFlush = nil; s.cancelBeat = nil; s.cancelSidekick = nil
    }

    /// The Mac's pattern or (#1756) groups may have changed (AgentIslandController.rowDetailsChanged).
    func sidekickChanged() {
        streams.forEach(offerSidekick)
    }

    /// A pattern or (#1756) groups that differ from the phone's go at once, or `minGap` after the last
    /// sidekick frame; the timer re-reads them then, so the trailing edit is the one sent.
    private func offerSidekick(_ s: Stream) {
        guard s.cancelSidekick == nil else { return }
        let v = sidekick(), g = groups()
        guard v != s.sidekick || g != s.groups else { return }
        let wait = s.sidekickAt + Self.minGap - now()
        guard wait <= 0 else {
            s.cancelSidekick = schedule(wait) { [weak self, weak s] in
                guard let self, let s, self.streams.contains(where: { $0 === s }) else { return }
                s.cancelSidekick = nil
                self.offerSidekick(s)
            }
            return
        }
        (s.sidekick, s.groups, s.sidekickAt) = (v, g, now())
        emit(s, DchSidekickOps.watchFrame(v, groups: g))
    }

    private func drop(_ s: Stream) {
        remove(s.id)
        s.close()
    }

    private func offer(_ s: Stream, _ payload: Data) {
        guard payload != s.sent else {
            // Back to what the phone has: nothing to send.
            s.pending = nil
            s.cancelFlush?(); s.cancelFlush = nil
            return
        }
        s.pending = payload
        let wait = s.listAt + Self.minGap - now()
        if wait <= 0 { return flush(s) }
        guard s.cancelFlush == nil else { return }
        s.cancelFlush = schedule(wait) { [weak self, weak s] in
            guard let self, let s else { return }
            s.cancelFlush = nil
            self.flush(s)
        }
    }

    private func flush(_ s: Stream) {
        guard let p = s.pending, streams.contains(where: { $0 === s }) else { return }
        s.pending = nil
        (s.sent, s.listAt) = (p, now())
        emit(s, DchFrame.encode(DchFrame.listResp, [UInt8](p)))
    }

    /// Every frame re-arms the heartbeat, so it goes only after 25 s of silence.
    private func emit(_ s: Stream, _ frame: Data) {
        s.backlog += 1
        guard s.backlog <= Self.maxBacklog else { return drop(s) }
        s.send(frame) { [weak s] in s?.backlog -= 1 }
        s.cancelBeat?()
        s.cancelBeat = schedule(Self.heartbeat) { [weak self, weak s] in
            guard let self, let s, self.streams.contains(where: { $0 === s }) else { return }
            self.emit(s, DchFrame.encode(DchFrame.ok, json: [String: Any]()))
        }
    }
}

// MARK: - Phone history and session controls (#591)

/// The phone's History tab and its Resume, Restart and Stop: the same binary,
/// gates, env, runner and argv helpers as Agent Island's own buttons, in Remote
/// Terminal's one socket dir. A wire name reaches argv only after it matched exactly
/// one live session (restart, stop) or history record (revive, pin, forget); argv comes only from
/// AgentIsland's *Args helpers, run without a shell. Every request gets exactly one
/// reply. Seamed: no test runs dch.
struct DchControlOps: Sendable {
    /// QA #462 H2: Remote Terminal's one dir, the one the phone's list, kill and
    /// rename use, so a wire name is a session the phone can see.
    var dirs: @Sendable () -> [String] = { [DchCommand.remoteSocketDir()] }
    /// The island's control binary; none under XCTest, so an unstubbed test is refused.
    var binary: @Sendable () -> DchCommand.Binary? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.controlDch() : nil
    }
    /// One bounded read: --ls-json/-lj with the island's dch (path nil), --history with the control binary.
    var read: @Sendable (_ args: [String], _ env: [String: String], _ path: String?) -> Data? = {
        DchCommand.runIsland(args: $0, env: $1, path: $2)
    }
    /// A verb's env for one dir, as the island's controlEnv (the user's PATH).
    var env: @Sendable (_ dir: String) -> [String: String] = { dir in
        AgentIsland.controlEnv(dir: dir, login: NSClassFromString("XCTestCase") == nil ? LoginPath.read() : nil)
    }
    /// The island's own runner (QA #462 M2), bounded like its jobs (one SIGTERM on
    /// expiry): a phone job and an island job on one row or dir exclude each other.
    var runner = DchActionRunner.shared
    /// #2031: a Codex restart's --codex-drop-provider and pool words (AgentIsland.withCodexRestartFlags); read on main.
    var codexFlags: CodexReviveFlags = { argvs in
        let read: @MainActor () -> [String] = { AgentIslandController.poolCodexFlags()(argvs) }
        return Thread.isMainThread ? MainActor.assumeIsolated(read) : DispatchQueue.main.sync { MainActor.assumeIsolated(read) }
    }
    var now: @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    /// #719: the live sessions' dch records (their Claude ids); none under XCTest.
    var liveRecords: @Sendable ([AgentSession]) -> [DchHistoryRecord] = {
        NSClassFromString("XCTestCase") == nil ? AgentIsland.liveRecords($0) : []
    }
    /// #720: the socket dirs whose live sessions seed those ids (`dirs` and the rest); none under XCTest.
    var seedDirs: @Sendable () -> [String] = {
        NSClassFromString("XCTestCase") == nil ? AgentIsland.seedSocketDirs() : []
    }
    /// #2495: the dch shim the phone's history and actions go through (nil: dch and its control binary).
    var shim: @Sendable () -> DchShimBackend? = { SessionBackends.shim }
    /// After a verb: the island re-reads its history, as after its own Resume and Stop
    /// (its live rows follow on the next poll tick).
    var refresh: @Sendable () -> Void = {
        DispatchQueue.main.async { MainActor.assumeIsolated { AgentIslandController.shared.refreshHistory() } }
    }

    /// Server-wide: every connection's default.
    static let live = DchControlOps()

    /// QA #462 M4: a "names" array longer than this is refused before anything else.
    static let maxNames = 256

    typealias Reply = @Sendable (Data) -> Void

    enum Request: Equatable {
        case names([String])
        case all
    }

    /// `type`'s work, off the server queue. `reply` gets one frame.
    func handle(_ type: UInt8, _ payload: Data, reply: @escaping Reply) {
        let o = payload.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        guard let o else { return reply(Self.error("malformed request: not a JSON object")) }
        if let a = o["names"] as? [Any], a.count > Self.maxNames {
            return reply(Self.error("too many names (max \(Self.maxNames))"))
        }
        switch type {
        case DchFrame.history:
            guard o.isEmpty else { return reply(Self.error("malformed history request: send nothing or {}")) }
            history(reply)
        case DchFrame.revive: revive(o, reply)
        case DchFrame.restart: restart(o, reply)
        case DchFrame.stop: stop(o, reply)
        case DchFrame.pin: pin(o, reply)
        case DchFrame.forget: forget(o, reply)
        case DchFrame.forgetAll:
            guard o.isEmpty else { return reply(Self.error("malformed forgetAll request: send nothing or {}")) }
            forgetAll(reply)
        default: reply(Self.error("unknown request"))
        }
    }

    static func error(_ message: String) -> Data { DchFrame.encode(DchFrame.error, json: ["message": message]) }

    /// `{"<key>": …}` or `{"all": true}`, one key and nothing else (QA #462 L2). "name"
    /// is one non-empty string, "names" a non-empty array of them, deduplicated in
    /// request order. nil for anything else.
    static func request(_ o: [String: Any], key: String, allowAll: Bool) -> Request? {
        guard o.count == 1 else { return nil }
        switch (o[key], o["all"]) {
        case (nil, let all?):
            // JSON true only: JSONSerialization hands 1 over as true too.
            guard allowAll, let n = all as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID(), n.boolValue else { return nil }
            return .all
        case (let v?, nil):
            let raw: [Any] = key == "name" ? [v] : (v as? [Any] ?? [])
            var names: [String] = [], seen = Set<String>()
            for e in raw {
                guard let s = e as? String, !s.isEmpty else { return nil }
                if seen.insert(s).inserted { names.append(s) }
            }
            return names.isEmpty ? nil : .names(names)
        default:
            return nil
        }
    }

    /// historyResp's object for one record. Seconds are whole; a value no Int holds reads 0.
    /// #719: `taken`, AgentIsland.reviveAllTaken's ids (nil: reviveAllTakes alone).
    static func historyWire(_ r: DchHistoryRecord, now: TimeInterval, taken: Set<AgentSessionKey>? = nil) -> [String: Any] {
        func secs(_ t: TimeInterval) -> Int { t.isFinite && abs(t) < 1e15 ? Int(t) : 0 }
        var o: [String: Any] = ["name": r.name, "end": r.end, "last_seen": secs(r.lastSeen), "started": secs(r.started),
                                "runtime": max(0, secs(r.lastSeen - r.started)),
                                "takes": taken?.contains(r.id) ?? AgentIsland.reviveAllTakes(r, now: now)]
        if !r.alias.isEmpty { o["alias"] = r.alias }
        if !r.cwd.isEmpty { o["cwd"] = r.cwd }
        if !r.argv.isEmpty { o["command"] = r.argv }
        if let a = r.agent?.name, !a.isEmpty { o["agent_name"] = a }   // #592: the phone's title fallback
        if r.pinned { o["pinned"] = true }   // #620: only when pinned, so an older phone sees no new key
        // #839: the phone matches "signal N" exactly; the sender's program rides in end_from, never its pid.
        if let s = AgentIsland.signalSender(r.end) {
            o["end"] = s.end
            if let from = s.from { o["end_from"] = from }
            if let c = s.command { o["end_command"] = c }   // #937: additive, the whole cleaned command (at most 120 Unicode scalars)
        }
        return o
    }

    private func sessions() -> [AgentSession] {
        let read = read
        return AgentIsland.list(dirs: dirs()) { read($0, $1, nil) }
    }

    /// The island's gate: the control binary against `minimum` and every live
    /// master. No binary refuses before any listing, so an unstubbed test forks nothing.
    private func gated(_ verb: String, minimum: [Int], _ reply: Reply) -> (path: String, live: [AgentSession])? {
        // #2495: with a dch shim the gate is its `info` verbs (the request's), never a dch version.
        if let shim = self.shim() {
            let need = Self.shimVerbs[verb] ?? [verb]
            guard need.allSatisfy(shim.offers) else {
                reply(Self.error("\(verb) \(AgentIsland.shimRefusal)"))
                return nil
            }
            return (shim.path, sessions())
        }
        guard let bin = binary() else {
            reply(Self.error("\(verb) needs dch \(DchCommand.versionString(minimum))"))
            return nil
        }
        let live = sessions(), gate = DchCommand.gate(bin, masters: live.map(\.version), minimum: minimum)
        guard case .ok(let path) = gate else {
            reply(Self.error("\(verb) \(gate.refusal ?? "refused")"))
            return nil
        }
        return (path, live)
    }

    /// #2506: the shim verbs behind each handshake op that is an island action (none listed: not gated), from shimVerbs.
    static func shimOpVerbs(_ op: String) -> [String] {
        let label = ["history": "History", "revive": "Resume", "revive_no_message": AgentIsland.resumeNoMessageLabel, "restart": "Restart",
                     "stop": "Stop", "pin": "Pin", "forget": "Forget"][op]
        if let label { return shimVerbs[label] ?? [] }
        return []   // "groups" (0x2f) is Prosper's own group list, kept under a shim (QA q1404)
    }

    /// #2495: the shim verbs each phone request needs.
    static let shimVerbs: [String: [String]] = [
        "Resume": ["revive"], AgentIsland.resumeNoMessageLabel: ["revive"], "Restart": ["restart"], "Stop": ["stop"],
        "Pin": ["pin", "unpin"], "Forget": ["forget"], "Clear unpinned": ["forget"], "History": ["history"],
    ]

    private func records(_ path: String) -> [DchHistoryRecord] {
        if let shim = self.shim() { return AgentIsland.newestFirst(dirs().flatMap { shim.history(dir: $0) ?? [] }) }   // #2495
        let read = read
        return AgentIsland.history(dirs: dirs()) { read($0, $1, path) }
    }

    /// The History tab's rows: pinned first and never capped, then the newest unpinned
    /// up to the cap (#605), with the binary the island reads them with.
    /// ponytail: no size guard. Pinned rows are uncapped, so ~2000 pinned records with
    /// 4 KB argv each (8.4 MB) pass DchFrame.maxFrame and the phone refuses the frame
    /// (QA #489 I6). Fix if pins ever get that many: past DchLibraryOps.maxReply drop the argv, then
    /// the oldest unpinned rows.
    private func history(_ reply: Reply) {
        // #2495: a dch shim's `history` (no record file read, so no held ids: every interrupted record counts).
        if self.shim() != nil {
            guard case let (path, live)? = gated("History", minimum: [], reply) else { return }
            let t = now(), all = records(path)
            let taken = AgentIsland.reviveAllTaken(all, now: t, held: nil, endedHolds: false, live: Set(live.map(\.key)))
            return reply(DchFrame.encode(DchFrame.historyResp,
                                         json: AgentIsland.cappedHistory(all, live: Set(live.map(\.key))).map { Self.historyWire($0, now: t, taken: taken) }))
        }
        let bin = binary(), gate = DchCommand.gate(bin, masters: [], minimum: AgentIsland.controlMinimum)
        guard case .ok(let path) = gate else { return reply(Self.error("History \(gate.refusal ?? "")")) }
        let t = now(), all = records(path)
        // #719 (QA #533 F1): "takes" as dch 1.28.2's --revive --all, which skips a Claude id
        // a live session or a newer record holds; the island's reviveFileGate.
        var held: Set<String>?
        // #992 R950-1: a live name sends --all to <name>-N (reviveAllTaken's `live`); listed only when it can matter.
        let reviveFile = bin.map { DchCommand.isAtLeast($0.version, AgentIsland.reviveFileMinimum) } ?? false
        // #1364: cappedHistory hides a live name's record. shortcut: below 1.28.2 (no id-shaped record) nothing is
        // listed, so the phone still shows it there; list always if such a dch must be served.
        let live = reviveFile || all.contains { AgentIsland.refusedName($0.name) == .idShaped } ? sessions() : []
        if let bin, reviveFile {
            if Self.reviveExact(bin, live) {
                // #720 (QA #535 M-1): and the sessions of the other socket dir, as dch holds a Claude from any dir.
                let listed = dirs(), read = read
                let other = AgentIsland.list(dirs: seedDirs().filter { !listed.contains($0) }) { read($0, $1, nil) }
                held = Set(liveRecords(live + other).compactMap { $0.agent?.sessionID }.filter { !$0.isEmpty })
            }
        }
        let ended = bin.map { DchCommand.isAtLeast($0.version, AgentIsland.reviveEndedHoldMinimum) } ?? false
        let taken = AgentIsland.reviveAllTaken(all, now: t, held: held, endedHolds: ended, live: Set(live.map(\.key)))
        // cappedHistory's live-key exclusion is case-sensitive: a mixed-case record of a live name stays listed while it runs, and reviveAllTaken (case-insensitive) still counts it.
        reply(DchFrame.encode(DchFrame.historyResp,
                              json: AgentIsland.cappedHistory(all, live: Set(live.map(\.key))).map { Self.historyWire($0, now: t, taken: taken) }))
    }

    /// #746: the newest record of `name` (`history` is newest first): the phone's row, as
    /// newestPerName folds a by-hand start's aside records into it. Refused when the name
    /// is in two socket dirs (two sessions, the phone cannot say which), or in none.
    static func record(_ name: String, in history: [DchHistoryRecord]) -> Result<DchHistoryRecord, Refusal> {
        let matches = history.filter { $0.name == name }, dirs = Set(matches.map(\.key.dir))
        guard dirs.count == 1, let r = matches.first else {
            return .failure(Refusal(message: matches.isEmpty ? "\(name): no history record of that name"
                                                             : "\(name): history records of that name in \(dirs.count) socket dirs; use the Mac's Agent Island"))
        }
        return .success(r)
    }

    /// #746: a folded row's pin, unpin or forget, every target in one dch call. dch names a
    /// pin's line after its argument (a forget's after the record's name): all read under
    /// `name`. A failed line is the result even when an ok one follows it (answer(named:)
    /// reads the last), so a partial run never reads as done; an unpin's not_found is no failure.
    static func edited(_ r: DchActionResult, _ targets: [String], to name: String, _ verb: AgentIsland.Verb) -> DchActionResult {
        var r = targets.reduce(r) { renamed($0, $1, to: name) }
        if let f = r.json.first(where: { $0.name == name && $0.isFinal && $0.failed && !AgentIsland.unpinGone($0, verb) }) {
            r.json = [f]
        }
        return r
    }

    /// QA #573 INFO-1: a forget by the bare name (below 1.28.1) removes every unpinned record
    /// of it and answers "pinned" for each pinned older one (exit 1): done, once one went.
    /// Ok with a note, as the Mac drops those lines; a "pinned" with nothing gone still fails.
    static let keptPinnedText = "removed the unpinned runs, kept the pinned ones"
    static func forgotten(_ r: DchActionResult, _ targets: [String], to name: String) -> Data {
        var r = targets.reduce(r) { renamed($0, $1, to: name) }
        let kept = { (o: DchJSONLine) in o.name == name && o.isFinal && o.failed && o.reason == "pinned" }
        if !r.stopped, r.json.contains(where: { $0.name == name && $0.isFinal && $0.result == "ok" }), r.json.contains(where: kept) {
            r.json.removeAll(where: kept)   // another failure beside them is the answer
            if !r.json.contains(where: { $0.name == name && $0.isFinal && $0.failed }) {
                return DchFrame.encode(DchFrame.ok, json: ["names": [name], "message": "\(name): \(keptPinnedText)"])
            }
        }
        return answer(named: [(name, edited(r, targets, to: name, .remove))], .remove)
    }

    /// The island's Resume (a record by name, `--as` a free name when it is live
    /// again) or Resume interrupted (`--revive --all` in each dir with history).
    /// #669: an optional JSON-bool "no_message" beside either (false is a plain revive);
    /// true is gated on 1.27.0 and refused there, never run as a plain revive (that types the message).
    private func revive(_ o: [String: Any], _ reply: @escaping Reply) {
        var o = o
        let flag = o.removeValue(forKey: "no_message")
        let bool = flag as? NSNumber
        guard flag == nil || bool.map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true,
              let req = Self.request(o, key: "name", allowAll: true) else {
            return reply(Self.error("malformed revive request: send {\"name\": \"…\"} or {\"all\": true}"))
        }
        let noMessage = bool?.boolValue == true
        guard case let (path, live)? = noMessage
            ? gated(AgentIsland.resumeNoMessageLabel, minimum: AgentIsland.reviveNoMessageMinimum, reply)
            : gated("Resume", minimum: AgentIsland.controlMinimum, reply) else { return }
        let history = records(path)
        switch req {
        case .all:
            let args = noMessage ? AgentIsland.reviveAllNoMessageArgs : AgentIsland.reviveAllArgs
            let jobs: [(AgentSessionKey, [String]?)] = Set(history.map(\.key.dir)).sorted().map { (AgentSessionKey(dir: $0, name: ""), args) }
            run(jobs, path: path, bound: nil, reply) { Self.answer(all: $0, .resume) }
        case .names(let names):
            let name = names[0], r: DchHistoryRecord
            switch Self.record(name, in: history) {
            case .failure(let why): return reply(Self.error(why.message))
            case .success(let one): r = one
            }
            let liveNames = Set(live.filter { $0.key.dir == r.key.dir }.map(\.name))
            let others = Set(history.filter { $0.key.dir == r.key.dir && $0.key != r.key }.map(\.name))
            // #719: `<file>.json` from dch 1.28.2; the by-hand hint under the record's config dir.
            let exact = Self.reviveExact(binary(), live), arg = r.recordArg(exact: exact, taken: liveNames.union(others))   // #1340: reviveArgs's
            // #1311: the --as name's row is busy too while the job runs.
            let alias = AgentIsland.reviveAs(r, live: liveNames, records: others).map { AgentSessionKey(dir: r.key.dir, name: $0) }
            run([(r.id, AgentIsland.reviveArgs(r, live: liveNames, records: others, noMessage: noMessage, exact: exact))],
                path: path, bound: nil, alias: alias, reply) {
                Self.answer(named: [(name, Self.renamed($0[0], arg, to: name))], .resume, record: r)   // #716 L-3
            }
        }
    }

    /// The island's Restart agent per name (`-f`), or Restart all per dir with a live session.
    private func restart(_ o: [String: Any], _ reply: @escaping Reply) {
        guard let req = Self.request(o, key: "names", allowAll: true) else {
            return reply(Self.error("malformed restart request: send {\"names\": [\"…\"]} or {\"all\": true}"))
        }
        guard case let (path, live)? = gated("Restart", minimum: AgentIsland.restartMinimum, reply) else { return }
        switch req {
        case .all:
            let version = binary()?.version, flags = codexFlags
            let jobs: [(AgentSessionKey, [String]?)] = Set(live.map(\.key.dir)).sorted().map { dir in   // #2031
                let rows = live.filter { $0.key.dir == dir }
                return (AgentSessionKey(dir: dir, name: ""),
                        AgentIsland.withCodexRestartFlags(AgentIsland.restartAllArgs, rows: rows, records: liveRecords(rows), dch: version, flags: flags))
            }
            run(jobs, path: path, bound: DchActionRunner.restartBound, yields: true, rows: Dictionary(grouping: live.map(\.key), by: \.dir).mapValues { $0.map(\.name) },
                reply) { Self.answer(all: $0, .restart) }
        case .names(let names):
            switch Self.resolve(names, live: live) {
            case .failure(let why): reply(Self.error(why.message))
            case .success(let rows):
                let version = binary()?.version, flags = codexFlags
                run(rows.map { row in   // #2031
                    (row.key, AgentIsland.restartArgs(row.name).map { AgentIsland.withCodexRestartFlags($0, rows: [row], records: liveRecords([row]), dch: version, flags: flags) })
                }, path: path, bound: DchActionRunner.restartBound,
                    yields: true, reply) { Self.answer(named: Array(zip(rows.map(\.name), $0)), .restart) }
            }
        }
    }

    /// The island's Stop, by name only (never `--all`): one `--stop` per dir, on
    /// masters that can stop, under the dir's key (it excludes more than a row's, never less).
    private func stop(_ o: [String: Any], _ reply: @escaping Reply) {
        guard let req = Self.request(o, key: "names", allowAll: false), case .names(let names) = req else {
            return reply(Self.error("malformed stop request: send {\"names\": [\"…\"]}"))
        }
        guard case let (path, live)? = gated("Stop", minimum: AgentIsland.restartMinimum, reply) else { return }
        switch Self.resolve(names, live: live) {
        case .failure(let why): reply(Self.error(why.message))
        case .success(let rows):
            if let old = rows.first(where: { self.shim() == nil && !AgentIsland.canStop($0) }) {   // #2495: a shim's rows carry no master version
                return reply(Self.error("\(old.name): restart this session first, its dch cannot stop"))
            }
            let groups = Dictionary(grouping: rows, by: \.key.dir).sorted { $0.key < $1.key }
            run(groups.map { (AgentSessionKey(dir: $0.key, name: ""), AgentIsland.stopArgs($0.value.map(\.name))) },
                path: path, bound: DchActionRunner.restartBound, yields: true, rows: groups.reduce(into: [:]) { $0[$1.key] = $1.value.map(\.name) }, reply) { rs in
                let byDir = Dictionary(uniqueKeysWithValues: zip(groups.map(\.key), rs))
                return Self.answer(named: rows.map { ($0.name, byDir[$0.key.dir] ?? DchActionResult(status: -1)) }, .stop)
            }
        }
    }

    /// #620: the island's History pin toggle, `--pin` or `--unpin` on one row in its dir (#746: every record it folds).
    private func pin(_ o: [String: Any], _ reply: @escaping Reply) {
        guard o.count == 2, let name = o["name"] as? String, !name.isEmpty,
              let p = o["pin"] as? NSNumber, CFGetTypeID(p) == CFBooleanGetTypeID() else {
            return reply(Self.error("malformed pin request: send {\"name\": \"…\", \"pin\": true|false}"))
        }
        guard case let (path, live)? = gated("Pin", minimum: AgentIsland.historyEditMinimum, reply) else { return }
        let verb: AgentIsland.Verb = p.boolValue ? .pin : .unpin, history = records(path)
        switch Self.record(name, in: history) {
        case .failure(let why): reply(Self.error(why.message))
        case .success(let r):
            // #714: these records alone where dch can (1.28.1 `<file>.json`, an aside file).
            // #746: every record the row folds, as the Mac row's pin.
            let targets = AgentIsland.editTargets(r, older: AgentIsland.older(r, in: history),
                                                  exact: Self.exact(binary(), live), forget: false, taken: Self.taken(r, live, history))
            run([(r.id, AgentIsland.pinArgs(targets, pin: verb == .pin))], path: path, bound: nil, reply) {
                Self.answer(named: [(name, Self.edited($0[0], targets, to: name, verb))], verb)
            }
        }
    }

    /// #620: the island's History X, `--forget` on one row in its dir (#746: its unpinned records), never -f:
    /// a pinned record is refused before dch runs, as the island shows it no X.
    private func forget(_ o: [String: Any], _ reply: @escaping Reply) {
        guard let req = Self.request(o, key: "name", allowAll: false), case .names(let names) = req else {
            return reply(Self.error("malformed forget request: send {\"name\": \"…\"}"))
        }
        guard case let (path, live)? = gated("Forget", minimum: AgentIsland.historyEditMinimum, reply) else { return }
        let name = names[0], history = records(path)
        switch Self.record(name, in: history) {
        case .failure(let why): reply(Self.error(why.message))
        case .success(let r) where r.pinned: reply(Self.error("\(name): \(AgentIsland.pinnedRefusal)"))
        case .success(let r):
            // #746: the row's unpinned records, as the Mac row's X.
            let targets = AgentIsland.editTargets(r, older: AgentIsland.older(r, in: history),
                                                  exact: Self.exact(binary(), live), forget: true, taken: Self.taken(r, live, history))
            run([(r.id, AgentIsland.forgetArgs(targets))], path: path, bound: nil, reply) {
                Self.forgotten($0[0], targets, to: name)
            }
        }
    }

    /// #1340: the record's dir's live and recorded names (editTargets' `taken`).
    static func taken(_ r: DchHistoryRecord, _ live: [AgentSession], _ history: [DchHistoryRecord]) -> Set<String> {
        Set((live.map(\.key) + history.map(\.key)).filter { $0.dir == r.key.dir }.map(\.name))
    }

    /// #714: the island's recordFileGate: `<file>.json` pins and forgets one record (1.28.1).
    static func exact(_ bin: DchCommand.Binary?, _ live: [AgentSession]) -> Bool {
        DchCommand.gate(bin, masters: live.map(\.version), minimum: AgentIsland.recordFileMinimum).isOK
    }

    /// #719: the island's reviveFileGate: `--revive <file>.json` and --all's held ids (1.28.2).
    static func reviveExact(_ bin: DchCommand.Binary?, _ live: [AgentSession]) -> Bool {
        DchCommand.gate(bin, masters: live.map(\.version), minimum: AgentIsland.reviveFileMinimum).isOK
    }

    /// #714: dch names a pin's result line, and a not_found, after its argument (a file
    /// here); the reply reads them under the requested name. #716: a revive's
    /// no_history too, on the phone and the island.
    static func renamed(_ r: DchActionResult, _ arg: String, to name: String) -> DchActionResult {
        var r = r
        r.json = r.json.map { o in
            var o = o
            if o.name == arg { o.name = name }
            return o
        }
        return r
    }

    /// #620: the island's Clear unpinned, `--forget --all` once per History dir.
    private func forgetAll(_ reply: @escaping Reply) {
        guard case let (path, _)? = gated("Clear unpinned", minimum: AgentIsland.historyEditMinimum, reply) else { return }
        let jobs: [(AgentSessionKey, [String]?)] = Set(records(path).map(\.key.dir)).sorted().map { (AgentSessionKey(dir: $0, name: ""), AgentIsland.forgetAllArgs) }
        run(jobs, path: path, bound: nil, reply) { Self.answer(cleared: $0) }
    }

    /// Clear unpinned's one reply: ok {cleared, skipped, failed} summed over the dirs
    /// (the island's counts; a non-zero exit its failed records explain is still ok),
    /// else one error with the island's tally line for the first dir that did not finish.
    static func answer(cleared rs: [DchActionResult]) -> Data {
        if let bad = rs.first(where: { $0.stopped || ($0.status != 0 && AgentIsland.counts($0).failed == 0) }) {
            return error(AgentIsland.tally(bad, .clear, title: "Clear unpinned", empty: "nothing to clear"))
        }
        let c = rs.map(AgentIsland.counts)
        return DchFrame.encode(DchFrame.ok, json: ["cleared": c.map(\.ok).reduce(0, +), "skipped": c.map(\.skipped).reduce(0, +),
                                                   "failed": c.map(\.failed).reduce(0, +)])
    }

    struct Refusal: Error { let message: String }

    static let dashNameRefusal = "a session name starting with - can't be passed to dch"

    /// #850: dch 1.46.1 serve's refusal of a session_id-shaped new name or alias (v1.57.0 serve.c:1011, :1171).
    static let idShapedRefusal = "name looks like a session_id"

    /// #850: dch 1.46.1's xr_label_id_shaped (xray.c:222-223@v1.46.1, v1.57.0 xray.c:1122-1123): trimmed of ' ' and \t...\r, then "m" and
    /// 16 hex digits, any case (a case-insensitive file system answers the id to such a name).
    static func idShaped(_ s: String) -> Bool {
        let space: (UInt8) -> Bool = { $0 == 0x20 || (0x09...0x0d).contains($0) }
        var b = Array(s.utf8)[...]
        while let c = b.first, space(c) { b = b.dropFirst() }
        while let c = b.last, space(c) { b = b.dropLast() }
        return b.count == 17 && (b.first == UInt8(ascii: "m") || b.first == UInt8(ascii: "M"))
            && b.dropFirst().allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || (0x61...0x66).contains($0 | 0x20) }
    }

    /// Each name's one live session, in request order; refused whole when any name
    /// is not exactly one live session.
    static func resolve(_ names: [String], live: [AgentSession]) -> Result<[AgentSession], Refusal> {
        var rows: [AgentSession] = []
        for n in names {
            let m = live.filter { $0.name == n }
            guard m.count == 1 else {
                return .failure(Refusal(message: m.isEmpty ? "\(n): no live session of that name" : "\(n): \(m.count) live sessions of that name"))
            }
            rows.append(m[0])
        }
        return .success(rows)
    }

    private final class Results: @unchecked Sendable {
        let lock = NSLock()
        var all: [DchActionResult?]
        init(_ n: Int) { all = Array(repeating: nil, count: n) }
    }

    /// Runs the jobs at once on the runner (a busy key reads as a failed job), then
    /// pokes the island and replies once with `answer` over the results in job order.
    /// #627: any job with nil args (a name dch would read as a flag) refuses the whole request.
    /// #749 (QA #572 INFO-R1): `yields` for a Stop or Restart, as the island's: an island Kill may cut through it.
    /// #1311: `alias` (a one-job request: the revive by name) is held busy beside the job's key.
    /// #1314: `rows`, per dir, the session names a dir-wide job acts on: one a window action holds refuses it (busy).
    private func run(_ jobs: [(AgentSessionKey, [String]?)], path: String, bound: TimeInterval?, yields: Bool = false,
                     alias: AgentSessionKey? = nil, rows: [String: [String]] = [:], _ reply: @escaping Reply,
                     answer: @escaping @Sendable ([DchActionResult]) -> Data) {
        var ready = jobs.compactMap { key, args in args.map { (key, $0) } }
        guard ready.count == jobs.count else { return reply(Self.error(Self.dashNameRefusal)) }
        // #2495: a dch shim gets each job in its uniform form; one it has no form for (`--all`) refuses the request.
        let shim = self.shim()
        if let shim {
            ready = ready.compactMap { key, args in shim.actArgs(args).map { (key, $0) } }
            guard ready.count == jobs.count else { return reply(Self.error(AgentIsland.shimRefusal)) }
        }
        let group = DispatchGroup(), results = Results(jobs.count), env = env
        for (i, (key, args)) in ready.enumerated() {
            group.enter()
            let started = runner.start(key, alias: alias, rows: rows[key.dir] ?? [], path: path, args: args, bound: bound, yields: yields, env: { env(key.dir) }) { r in
                results.lock.withLock { results.all[i] = shim == nil ? r : DchShimBackend.normalized(r, kill: nil) }
                group.leave()
            }
            if !started {
                results.lock.withLock { results.all[i] = DchActionResult(status: -1, text: ["dch: busy with an earlier request"]) }
                group.leave()
            }
        }
        let refresh = refresh, ran = !jobs.isEmpty
        group.notify(queue: .global(qos: .utility)) {
            let rs = results.lock.withLock { results.all.map { $0 ?? DchActionResult(status: -1) } }
            if ran { refresh() }
            reply(answer(rs))
        }
    }

    /// Every job's output as one: the first non-zero exit, lines in job order.
    /// #750 (QA #576 INFO-3): the sessions a Kill ended in any of them.
    /// ponytail: by name, so a killed name also failing in another dir reads killed there; key by dir if that matters.
    static func merged(_ rs: [DchActionResult]) -> DchActionResult {
        DchActionResult(status: rs.first { $0.status != 0 }?.status ?? 0, json: rs.flatMap(\.json),
                        text: rs.flatMap(\.text), stopped: rs.contains { $0.stopped }, killed: Set(rs.flatMap(\.killed)))
    }

    /// QA #462 H1: a result that leaves the session done: ok, or a skip with no
    /// agent to act on (not_claude, current: the master moved; restartAllSummary's no-skip).
    static func isOK(_ o: DchJSONLine) -> Bool {
        o.result == "ok" || (o.result == "skipped" && ["not_claude", "current"].contains(o.reason ?? ""))
    }

    /// A named request (QA #462 H1, M1): each name by its job's LAST result for it, as
    /// AgentIsland.rowText reads it; no result is ok only on exit 0. All ok: ok
    /// {"names"} in request order (a revive's under its `as` name). Else one error,
    /// "<name>: <rowText>" per failed name joined by "; " (a cancelled job's names
    /// carry rowText's cancelled text).
    /// #719: an unpin dch finds nothing for (1.28.2's not_found) is ok: the record went.
    /// `record`: a revive's, for the by-hand hint's CLAUDE_CONFIG_DIR.
    /// #861: a revive that came back withdrawn or draft_left is ok under its `as` name, its
    /// "<name>: <rowText>" in the ok's "message" (forget's partial success; remote-frames.md 0x0c).
    /// #886: which lines those are is AgentIsland.resumedUnsent's (dch 1.58.0's "running" when the line has it).
    /// #991 (QA #579 INFO-3): a session a Kill ended while the job ran is no failure: ok, "<name>: Killed" in "message".
    static func answer(named: [(String, DchActionResult)], _ verb: AgentIsland.Verb, record: DchHistoryRecord? = nil) -> Data {
        var ok: [String] = [], lines: [String] = [], failed = false
        for (n, r) in named {
            let last = r.json.last { $0.name == n && ($0.isFinal || $0.isMaster) }
            let unsent = !r.stopped && last.map { AgentIsland.resumedUnsent($0, verb) } == true
            let killed = AgentIsland.killedHere(r, n)
            if killed || unsent || !r.stopped && last.map({ isOK($0) || AgentIsland.unpinGone($0, verb) }) ?? (r.status == 0) {
                ok.append(last?.revivedAs.flatMap { $0.isEmpty ? nil : $0 } ?? n)
                if !unsent && !killed { continue }
            } else {
                failed = true
            }
            lines.append("\(n): \(AgentIsland.byHand(AgentIsland.rowText(r, name: n, verb), record))")
        }
        if failed { return error(lines.joined(separator: "; ")) }
        var reply: [String: Any] = ["names": ok]
        if !lines.isEmpty { reply["message"] = lines.joined(separator: "; ") }
        return DchFrame.encode(DchFrame.ok, json: reply)
    }

    /// An all-request (QA #462 M1): ok {"names"} (each session with an ok result, a
    /// revive's under its `as` name, in dch's order) only when every job exited 0
    /// and no result failed; else one error with the island's own summary line.
    /// #861: a revive whose message was not sent (exit 1) is ok too, its line in "message" as answer(named:)'s.
    /// #886: AgentIsland.resumedUnsent decides it, so the phone and the island tally count one way.
    /// #886 r2: a name refusal (AgentIsland.nameRefusal, #950: dash or id-shaped) is no failure either, but only beside a session that
    /// resumed: with no names an ok would leave the phone's button doing nothing. Its "message" is then the tally.
    /// #951: beside an unsent line the per-session lines stay and the dash sentence follows them.
    static func answer(all r: DchActionResult, _ verb: AgentIsland.Verb) -> Data {
        let results = r.json.filter { $0.isFinal || $0.isMaster }
        let unsent = results.filter { AgentIsland.resumedUnsent($0, verb) }
        var names: [String] = [], seen = Set<String>()
        for o in results where o.result == "ok" || AgentIsland.resumedUnsent(o, verb) {
            let n = o.revivedAs.flatMap { $0.isEmpty ? nil : $0 } ?? o.name
            if seen.insert(n).inserted { names.append(n) }
        }
        let dashed = names.isEmpty ? [] : results.filter { AgentIsland.nameRefusal($0, verb) != nil }
        guard !r.stopped, r.status == 0 || !unsent.isEmpty || !dashed.isEmpty,
              !results.contains(where: { $0.failed && !AgentIsland.resumedUnsent($0, verb) && !(!names.isEmpty && AgentIsland.nameRefusal($0, verb) != nil) }) else {
            return error(verb == .resume ? AgentIsland.tally(r, .resume, title: "Resume", empty: "nothing to resume")
                                         : AgentIsland.restartAllSummary(r))
        }
        // The dash sentence alone is tally's words for the dash lines alone.
        let dash = dashed.isEmpty ? [] : [AgentIsland.tally(unsent.isEmpty ? r : DchActionResult(status: 0, json: dashed), .resume,
                                                            title: "Resume", empty: "nothing to resume")]
        let message = (unsent.map { "\($0.name): \(AgentIsland.finalText($0, verb))" } + dash).joined(separator: "; ")
        var reply: [String: Any] = ["names": names]
        if !message.isEmpty { reply["message"] = message }
        return DchFrame.encode(DchFrame.ok, json: reply)
    }

    /// #951: an all-request's per-dir results. A dir that exited non-zero with no failed result line, beside a failed
    /// line in another dir (one answer(all:) may read as ok: unsent, or a dash refusal), makes the answer the error:
    /// the summary over every dir, then that dir's failedText (tally's `other`, which the merged exit hides there).
    /// With no failed line anywhere the merged exit already names it. The island tallies each dir alone.
    static func answer(all rs: [DchActionResult], _ verb: AgentIsland.Verb) -> Data {
        let r = merged(rs)
        let failed = { (d: DchActionResult) in d.json.contains { ($0.isFinal || $0.isMaster) && $0.failed } }
        let silent = r.stopped || !failed(r) ? [] : rs.filter { $0.status != 0 && !failed($0) }
        guard !silent.isEmpty else { return answer(all: r, verb) }
        let summary = verb == .resume ? AgentIsland.tally(r, .resume, title: "Resume", empty: "nothing to resume")
                                      : AgentIsland.restartAllSummary(r)
        return error(([summary] + silent.map(AgentIsland.failedText)).joined(separator: ", "))
    }
}

// MARK: - Session list rows

/// #792: `--ls-json`'s per-row "auto_allowed" {at, title}: when (epoch seconds) and which
/// dialog the master's auto-allow answered last. nil for null, absent or malformed.
struct DchAutoAllowed: Equatable, Sendable {
    let at: Int
    let title: String

    init(at: Int, title: String) { (self.at, self.title) = (at, title) }

    init?(json: Any?) {
        guard let o = json as? [String: Any], let at = o["at"] as? Int, let title = o["title"] as? String else { return nil }
        (self.at, self.title) = (at, title)
    }
}

/// One `dch --ls-json` (or `-lj`) row: the one decode Agent Island and Remote
/// Terminal share. `meta`/`metaEpoch` are dch 1.22+; older dch omits them (nil, 0).
struct DchListRow: Equatable, Sendable {
    let name: String
    let alias: String
    let activityEpoch: Int
    let state: String
    let agents: Int
    var meta: DchSessionMeta? = nil
    /// When the meta's content last changed (not liveness); 0 = unknown.
    var metaEpoch: Int = 0
    /// #578: the dch version of the master serving it; "" from a master too old to say.
    var version: String = ""
    /// #792: the prompt the master's own auto-allow answered last (dch 1.29.2+), nil when none.
    var autoAllowed: DchAutoAllowed? = nil
    /// #877: dch 1.52's `cwd` (dch #115), the session's start dir from its live history record; "" when
    /// dch has none (no record, an ended one, an older dch: `null` or no key).
    var cwd: String = ""
    /// #1210: `harness`, the Claude Code or Codex session title dch prints (1.9+), "" when none. Matched
    /// by the Sidekicks split as dch's picker does (1.32+), never shown in place of a set alias.
    var harness: String = ""
    /// #1519: the Mac row's model label and effort when they differ from the Default's (AgentIslandRowDetails.modelEffort); "" = none.
    var model: String = ""
    var effort: String = ""
    /// The label is AgentModelEffort's id (at most maxModelLength bytes) shortened; outside text still, so capped on the wire.
    static let maxModelBytes = AgentModelEffort.maxModelLength
    /// dch reads a title from a record under 8192 bytes, and json_quote may turn each byte into U+FFFD
    /// (3 bytes): a longer one is not dch's, so it is dropped, never matched.
    static let maxHarnessBytes = 3 * 8191
    /// #1467 m1: the sub-agent count kept from dch's unbounded `agents`, so a sum over every session cannot overflow.
    static let maxAgents = 9_999
    /// #2087: dch 1.195's `subagents` (files-based, so it holds while Claude Code's agent panel is hidden or covered,
    /// unlike the panel-scraped `agents`): the entries whose state is "running" or, #2130 (dch 1.218.0), "background" (the turn ended but a background shell still runs); nil when the key is not an array (an
    /// older dch, a non-Claude or --remote row), so the caller falls back to `agents`. A non-object entry or a
    /// non-string state, or any other state, is not live.
    static func runningSubagents(_ v: Any?) -> Int? {
        (v as? [Any]).map { $0.lazy.filter { let s = ($0 as? [String: Any])?["state"] as? String; return s == "running" || s == "background" }.count }
    }
    /// #2146: dch 1.195's `subagents` (DchSubagent.list), every state, in dch's order; nil when the key is not an array (an
    /// older dch, a non-Claude or --remote row): the X-ray Agents tab says it does not know. runningSubagents counts the same array.
    var subagents: [DchSubagent]? = nil
    /// #2222: dch 1.232.0's `viewing` (DchListRow.viewing(_:)): the agentId Claude Code's main view shows, "main" for the
    /// main conversation; nil when the key is left out (unknown, an older dch) or not a clean short string.
    var viewing: String? = nil
    /// #1558: dch 1.101's `shells` (DchShell.list), newest first; nil when the key is left out (an older dch, no Claude,
    /// a --remote row): the row stays as before.
    var shells: [DchShell]? = nil
    /// #1996: dch 1.182's `agent` (DchListRow.agent(_:)): "claude", "codex", "" when dch says neither runs, nil when
    /// the key is left out (an older dch, a --remote row from a host before 1.182).
    var agent: String? = nil
    /// #2062: dch 1.196's `group` (effective: its manual group while that config group exists, else the first pattern match)
    /// and `group_manual` (the stored one), as `groupName(_:)` reads them; nil when the key is left out (an older dch).
    var group: String? = nil
    var groupManual: String? = nil
    /// #2138: dch 1.217's `questions` (dch #755): the session's open (pending) questions_command rows; nil when the key is
    /// left out (no questions_command, before dch's first background run, an older dch) or not a whole number >= 0.
    var questions: Int? = nil
    /// #2138: the cap on `questions`, as maxAgents caps `agents`.
    static let maxQuestions = 9_999
    /// #2159: dch 1.223's `schedules` (dch #766): the session's scheduled-task count, same contract as `questions`; nil when
    /// the key is left out or not a whole number >= 0. Only the phone's wire carries it (the Mac reads its own --schedules).
    var schedules: Int? = nil
    /// #2159: the cap on `schedules`, as maxQuestions.
    static let maxSchedules = 9_999

    /// #2222: the cap on `viewing` (an agentId or "main"; dch's ids are far shorter).
    static let maxViewing = 64
    /// #2222: a non-empty string of at most maxViewing characters that OutsideText.shown leaves whole (no control, format
    /// or other unseen scalar); anything else is nil, so the drawer falls back to Prosper's own last switch.
    static func viewing(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty, s.count <= maxViewing, OutsideText.shown(s, max: maxViewing) == s else { return nil }
        return s
    }

    /// #2138: a JSON whole number >= 0, capped at maxQuestions; a bool, a float, a string, a negative number or no key is nil.
    static func questionsCount(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !CFNumberIsFloatType(n),
              let i = v as? Int, i >= 0 else { return nil }
        return min(i, maxQuestions)
    }

    /// #2159: as questionsCount, capped at maxSchedules.
    static func schedulesCount(_ v: Any?) -> Int? { questionsCount(v).map { min($0, maxSchedules) } }

    /// #2062: a group name; `null` (no group) or a name dch would not keep (outside text: SessionGroup.validName) is "";
    /// a key left out or of another JSON type is nil (dch did not say: the pattern places the row).
    static func groupName(_ v: Any?) -> String? {
        if v is NSNull { return "" }
        guard let s = v as? String else { return nil }
        return SessionGroup.validName(s) ? s : ""
    }

    /// #1996: `null` or a word other than claude/codex is "" (dch looked: neither of the two runs); a key left out or
    /// of another JSON type is nil (dch did not say), so runsCodex falls back to the record.
    static func agent(_ v: Any?) -> String? {
        if v is NSNull { return "" }
        guard let w = v as? String else { return nil }
        return w == "claude" || w == "codex" ? w : ""
    }

    /// #877: listResp's "cwd" as dch serve writes it (serve.c:340, :358-359, :374-378@v1.54.0): the
    /// string as dch gave it, unchecked (no absolute or trailing-slash rule), nil when empty or when its
    /// UTF-8 does not fit serve's cwd[512] with its NUL (512 bytes or more), so the key is left out.
    var wireCwd: String? { cwd.isEmpty || cwd.utf8.count >= Self.maxCwdBytes ? nil : cwd }
    /// dch serve's `char cwd[512]` (serve.c:340@v1.54.0): bytes, the NUL included.
    static let maxCwdBytes = 512

    /// The phone's `meta`/`meta_epoch` row keys, re-encoded from the decoded fields
    /// (never dch's raw JSON); empty when there is no meta or it holds no PR fact.
    /// The phone is a second untrusted-text consumer: only allowlisted PR URLs
    /// go out, repo/title truncated.
    var metaWire: [String: Any] {
        guard let meta else { return [:] }
        var m: [String: Any] = [:]
        var prs: [String: Any] = [:]
        let open = meta.openPRs.compactMap { pr -> [String: Any]? in
            // repo/num come from the URL, not dch's fields, so the chip names what opens.
            guard let u = pr.pullURL else { return nil }
            let p = u.path.split(separator: "/")   // owner, repo, "pull", digits
            var o: [String: Any] = ["url": u.absoluteString, "repo": String("\(p[0])/\(p[1])".prefix(Self.maxRepoChars)),
                                    "title": String(String.UnicodeScalarView(pr.title.unicodeScalars.prefix(Self.maxTitleChars)))]
            if let n = Int(p[3]) { o["num"] = n }
            // #2266: the kit 0.4.5 counts, for the phone (#2269), each only when known.
            if let n = pr.approvals { o["approvals"] = n }
            if let n = pr.comments { o["comments"] = n }
            if let n = pr.threadsTotal { o["threads_total"] = n }
            // #2300: the status keys under dch's own names (readStatus); false draft/autoMerge/conflict stay out (= unknown).
            if let v = pr.ci { o["ci"] = v.rawValue }
            if let v = pr.review { o["review"] = v.rawValue }
            if let n = pr.threads { o["threads"] = n }
            if pr.draft { o["draft"] = true }
            if pr.conflict { o["mergeable"] = "conflict" }
            if pr.autoMerge { o["autoMerge"] = true }
            if !pr.approvers.isEmpty { o["approvers"] = pr.approvers }
            return o
        }
        // #2209: dch sent a prs object with no open PR at all: known empty, goes out as open [] so the phone can tell
        // "none" from "not reported". Judged on the list BEFORE the allowlist: a list the filter emptied is not "none".
        let knownEmpty = meta.hasPRs && meta.openPRs.isEmpty
        // No PR fact at all: no meta key, as with no meta. #2212: judged on dch's list, so PRs the allowlist all
        // dropped still go out as their count.
        guard !meta.openPRs.isEmpty || knownEmpty || meta.merged != nil || meta.openTotal != nil else { return [:] }
        // #2212: a list the allowlist emptied never goes out as open [] ("none"): the key stays out, and open_total
        // below carries the count, which the phone shows as "+N more open" with no rows.
        if !open.isEmpty || knownEmpty { prs["open"] = open }
        // #2212: rows dropped by the allowlist still count: open_total is never below dch's own list, so the phone's
        // count is not short. dch's open_total wins below (DchSessionMeta already raised it to the list).
        if open.count < meta.openPRs.count { prs["open_total"] = meta.openPRs.count }
        if let v = meta.openTotal { prs["open_total"] = v }
        if let v = meta.merged { prs["merged"] = v }
        if let v = meta.checked { prs["checked"] = v }   // #2300: epoch seconds
        m["prs"] = prs
        var w: [String: Any] = ["meta": m]
        if metaEpoch > 0 { w["meta_epoch"] = metaEpoch }
        return w
    }

    static let maxRepoChars = 100
    /// Unicode scalars, not Characters: combining marks cannot grow a "200" title.
    static let maxTitleChars = 200
}

/// #1558: one of dch 1.101's `--ls-json` `shells` (README.md:473@v1.101.0): a live Bash tool shell of the session's
/// Claude. Outside text: shown only through OutsideText.shown. pid and started together name one shell.
/// #2089: dch 1.203's Claude Code Monitor tasks are listed in the same array, marked `"monitor":true`.
struct DchShell: Equatable, Sendable {
    /// #2089: nil for a monitor dch could not pair with its Monitor call (`"id":null`): counted and listed, never named
    /// to `dch --stop-shell`.
    let id: String?
    let pid: Int
    /// The process start, epoch seconds, from the kernel.
    let started: Int
    /// At most 200 bytes from dch, controls already spaces.
    let command: String
    /// Who started it, only when dch found the call in a transcript: .some(nil) the main conversation, .some(id) that
    /// subagent; nil: unknown (dch left the key out).
    var agent: String?? = nil
    var agentDescription: String? = nil
    /// The Bash call's own description; nil when dch left it out.
    var description: String? = nil
    /// `"background":true`; false when dch left it out (unknown).
    var background = false
    /// #2089: `"monitor":true` (a Claude Code Monitor task); a Bash shell never has the key.
    var monitor = false
    /// #2052: the shell's `.output` file, read locally for its tail; nil unless an absolute path with no NUL, at most
    /// PATH_MAX bytes.
    var output: String? = nil
    /// #2052: the process group, when dch gives it (the pid is not its leader); 1...Int32.max, else nil.
    var pgid: Int? = nil

    /// dch cuts every text to 200 bytes between UTF-8 characters; three bytes each covers a U+FFFD per byte, as
    /// maxHarnessBytes does. A longer text is not dch's.
    static let maxTextBytes = 3 * 200
    /// The shells kept per row (a bound on what one --ls-json row can make Prosper hold).
    static let maxShells = 99

    /// nil when `json` is not an array (the key left out, or a wrong type: the row stays as with an older dch);
    /// an element that is not a whole shell is dropped, the rest kept in dch's order (newest first).
    static func list(_ json: Any?) -> [DchShell]? {
        guard let a = json as? [Any] else { return nil }
        return Array(a.lazy.compactMap { DchShell(json: $0) }.prefix(maxShells))
    }

    init(id: String?, pid: Int, started: Int, command: String, agent: String?? = nil, agentDescription: String? = nil,
         description: String? = nil, background: Bool = false, monitor: Bool = false, output: String? = nil, pgid: Int? = nil) {
        self.id = id; self.pid = pid; self.started = started; self.command = command
        self.agent = agent; self.agentDescription = agentDescription; self.description = description; self.background = background
        self.monitor = monitor; self.output = output; self.pgid = pgid
    }

    /// #2052: `v` when it is an absolute path dch could have written: a String starting "/", no NUL, at most PATH_MAX bytes.
    static func outputPath(_ v: Any?) -> String? {
        guard let p = v as? String, p.hasPrefix("/"), p.utf8.count <= Int(PATH_MAX), !p.utf8.contains(0) else { return nil }
        return p
    }

    /// nil unless an object with a non-empty `id` (#2089: or a JSON null, read as nil) and `command` (each within maxTextBytes), a `pid` of 1...Int32.max and
    /// a `started` from 0 (plain JSON integers, never a bool). The optional keys each drop alone when malformed.
    init?(json: Any?) {
        func text(_ v: Any?) -> String? {
            (v as? String).flatMap { !$0.isEmpty && $0.utf8.count <= Self.maxTextBytes ? $0 : nil }
        }
        func int(_ v: Any?) -> Int? {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return n as? Int   // nil for a fraction or a value outside Int
        }
        func flag(_ v: Any?) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false }
        guard let o = json as? [String: Any] else { return nil }
        // #2089: .some(nil) for a JSON null id, nil (drop) for any other non-text id
        let id: String?? = o["id"] is NSNull ? .some(nil) : text(o["id"]).map { .some($0) }
        guard let id, let command = text(o["command"]),
              let pid = int(o["pid"]), (1...Int(Int32.max)).contains(pid), let started = int(o["started"]), started >= 0
        else { return nil }
        self.init(id: id, pid: pid, started: started, command: command)
        if o["agent"] is NSNull { agent = .some(nil) } else if let a = text(o["agent"]) { agent = .some(a) }
        agentDescription = text(o["agent_description"])
        description = text(o["description"])
        background = flag(o["background"])
        monitor = flag(o["monitor"])
        output = Self.outputPath(o["output"])
        pgid = int(o["pgid"]).flatMap { (1...Int(Int32.max)).contains($0) ? $0 : nil }
    }
}

/// #2146: one of dch 1.195's `--ls-json` `subagents` (#2087; dch 1.218.0 adds "background", #2130): a Claude Code
/// subagent of the session. Outside text: shown only through OutsideText.shown.
struct DchSubagent: Equatable, Sendable {
    /// "running", "background" (ended its turn, owns a live background shell), "done", "failed", or a later dch's word.
    let state: String
    /// Each text "" when dch left it out, it is not a string, or it is longer than DchShell.maxTextBytes (not dch's).
    var id = ""
    /// The agent type, e.g. "worker-opus-medium".
    var type = ""
    var description = ""
    /// Epoch seconds; nil when left out or not a whole number >= 0.
    var started: Int? = nil
    /// #2221: dch 1.232.0's `run_in_background`: true when the Agent call was backgrounded, false exactly when
    /// `--view-agent` refuses it ("runs in the foreground (not in /tasks)"), nil when dch left it out (unknown, an older dch)
    /// or it is not a JSON bool.
    var runInBackground: Bool? = nil

    /// The rule DchListRow.runningSubagents counts by: "running" or "background".
    var live: Bool { state == "running" || state == "background" }

    /// nil when `json` is not an array (as DchShell.list); an entry is dropped only when it is not an object with a string
    /// `state`, the entries runningSubagents never counts either, so the live ones here are its count (up to maxAgents).
    /// shortcut: the first maxAgents entries of every state are kept; a row with more could list fewer live than it counts.
    static func list(_ json: Any?) -> [DchSubagent]? {
        guard let a = json as? [Any] else { return nil }
        return Array(a.lazy.compactMap { DchSubagent(json: $0) }.prefix(DchListRow.maxAgents))
    }

    init(state: String, id: String = "", type: String = "", description: String = "", started: Int? = nil,
         runInBackground: Bool? = nil) {
        (self.state, self.id, self.type, self.description, self.started) = (state, id, type, description, started)
        self.runInBackground = runInBackground
    }

    /// #2221: a JSON true or false only (JSONSerialization hands 1 and true over as the same NSNumber type, so the
    /// CFBoolean check, as DchSessionMeta.PR.isTrue); any other type is nil.
    static func jsonBool(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    init?(json: Any?) {
        func text(_ v: Any?) -> String { (v as? String).flatMap { $0.utf8.count <= DchShell.maxTextBytes ? $0 : nil } ?? "" }
        guard let o = json as? [String: Any], let state = o["state"] as? String else { return nil }
        // a plain JSON integer (never a bool or a fraction), >= 0
        let n = o["started"] as? NSNumber
        let started = n.flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0 as? Int }.flatMap { $0 >= 0 ? $0 : nil }
        self.init(state: state, id: text(o["id"]), type: text(o["type"]), description: text(o["description"]), started: started,
                  runInBackground: Self.jsonBool(o["run_in_background"]))
    }
}

/// dch 1.22's per-session `meta`, written by `dch --meta` from ANY program in the
/// session, so untrusted: every key is optional and decoded on its own, a wrong
/// type drops that key only, counts clamp to >= 0, unknown keys are ignored.
struct DchSessionMeta: Equatable, Sendable {
    struct PR: Equatable, Sendable {
        let url: String
        let repo: String
        let num: Int?
        /// Plain text for a tooltip or accessibility label, never markup or a link.
        let title: String

        /// #2051: the kit dch-bridge's per-PR status (prosper-agentkit 0.4.1+). Each is set only when the writer sent it
        /// with the right type and a known value; nil or false is unknown or absent, never "passing" or "no threads".
        enum CI: String, Equatable, Sendable { case pass, fail, pending }
        enum Review: String, Equatable, Sendable { case approved, changesRequested = "changes_requested", required }
        var ci: CI? = nil
        var review: Review? = nil
        /// Unresolved review threads, 0...maxThreads.
        var threads: Int? = nil
        /// #2266 (kit 0.4.5+): approving reviewers (informative; `review` stays the merge gate), conversation plus inline
        /// review comments, and every review thread resolved or not; each 0...maxThreads, nil when absent or not a
        /// non-negative whole number.
        var approvals: Int? = nil
        /// #2289: the approvers' GitHub logins (outside text, re-checked here), at most maxApprovers; empty when absent or malformed.
        var approvers: [String] = []
        var comments: Int? = nil
        var threadsTotal: Int? = nil
        var draft = false
        /// `mergeable: "conflict"`.
        var conflict = false
        var autoMerge = false

        static let maxThreads = 9999
        static let maxApprovers = 20

        /// #2051: the status keys of one `prs.open` item, each on its own: a wrong type or an unknown string drops that key only.
        mutating func readStatus(_ e: [String: Any]) {
            ci = (e["ci"] as? String).flatMap(CI.init(rawValue:))
            review = (e["review"] as? String).flatMap(Review.init(rawValue:))
            threads = DchSessionMeta.count(e["threads"]).map { min($0, Self.maxThreads) }
            approvals = Self.tally(e["approvals"])   // #2266
            approvers = Self.logins(e["approvers"])
            comments = Self.tally(e["comments"])
            threadsTotal = Self.tally(e["threads_total"])
            draft = Self.isTrue(e["draft"])
            conflict = (e["mergeable"] as? String) == "conflict"
            autoMerge = Self.isTrue(e["autoMerge"])
        }

        /// #2266: a JSON whole number >= 0 (a negative drops, unlike `threads`' clamp: a newer key, no older writer to
        /// forgive), capped at maxThreads; nil for anything else.
        static func tally(_ v: Any?) -> Int? {
            guard let n = DchSessionMeta.count(v), (v as? Int).map({ $0 >= 0 }) == true else { return nil }
            return min(n, maxThreads)
        }

        /// #2289: the valid GitHub logins of a JSON array, invalid entries dropped, capped at maxApprovers; [] for anything
        /// that is not an array. A login is 1-39 letters or digits with single inner hyphens (none leading, trailing or
        /// doubled), plus an optional "[bot]" suffix for a GitHub App.
        static func logins(_ v: Any?) -> [String] {
            guard let a = v as? [Any] else { return [] }
            let ok = a.compactMap { $0 as? String }.filter {
                let b = Array(($0.hasSuffix("[bot]") ? String($0.dropLast(5)) : $0).utf8)
                return (1...39).contains(b.count) && b.first != 45 && b.last != 45
                    && !zip(b, b.dropFirst()).contains { $0 == 45 && $1 == 45 }
                    && b.allSatisfy { $0 == 45 || ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }
            }
            return Array(ok.prefix(maxApprovers))
        }

        /// A JSON `true` only: JSONSerialization hands 1 and true over as the same NSNumber type, so the CFBoolean check.
        static func isTrue(_ v: Any?) -> Bool {
            guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
            return n.boolValue
        }

        /// #2051: what "Copy repo#N" puts on the pasteboard, e.g. "prosper#2051" ("owner/repo#N" only when `repo` holds the
        /// owner). From the URL when it is clickable, so it names what opens; else `repo` when it is a GitHub name (a pasted
        /// newline would run in a terminal). nil with no `num`: the row gets no copy item.
        var copyText: String? {
            guard num != nil else { return nil }
            let owner = repo.contains("/")
            if let u = pullURL {
                let p = u.path.split(separator: "/")
                return owner ? "\(p[0])/\(p[1])#\(p[3])" : "\(p[1])#\(p[3])"
            }
            let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
            guard let num, let name = parts.last, (1...2).contains(parts.count), parts.allSatisfy(Self.isName), name.count <= 100,
                  parts.count == 1 || parts[0].count <= 39 else { return nil }
            return "\(repo)#\(num)"
        }

        /// A GitHub owner or repo name: ASCII letters, digits and "-_.", never empty, "." or "..".
        static func isName(_ s: Substring) -> Bool {
            !s.isEmpty && s != "." && s != ".."
                && s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) }
        }

        /// `url` only when it is exactly `https://github.com/<owner>/<repo>/pull/<digits>`:
        /// no userinfo, port, query or fragment, owner/repo in GitHub's name charset
        /// and within GitHub's lengths (owner 39, repo 100), so the forwarded url is bounded.
        /// Anything else is a label, never opened.
        var pullURL: URL? {
            guard let c = URLComponents(string: url), c.scheme == "https", c.host == "github.com",
                  c.user == nil, c.password == nil, c.port == nil, c.query == nil, c.fragment == nil
            else { return nil }
            let p = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            func name(_ s: Substring) -> Bool { Self.isName(s) }
            guard p.count == 5, p[0].isEmpty, name(p[1]), name(p[2]), p[1].count <= 39, p[2].count <= 100, p[3] == "pull",
                  (1...9).contains(p[4].count), p[4].allSatisfy({ $0.isASCII && $0.isNumber })
            else { return nil }
            return c.url
        }

        /// "prosper#12": the repo's name part and the number. From the URL when it
        /// is clickable, so the label names what opens; else from `repo`/`num`.
        var label: String? {
            if let u = pullURL {
                let p = u.path.split(separator: "/")
                return "\(p[1])#\(p[3])"
            }
            guard let num, let repoName = repo.split(separator: "/").last else { return nil }
            return "\(repoName)#\(num)"
        }
    }

    /// #772: dch's `tasks` key is ignored (iOS #763 stopped reading it), so it never reaches the phone.
    var openPRs: [PR] = []
    var merged: Int?
    /// Every open PR, uncapped (kit 0.4.2's `prs.open_total`; `open` holds at most 50). Never below
    /// `openPRs.count`; nil when dch did not send a whole number.
    var openTotal: Int?
    /// #2229: kit 0.4.4's `prs.checked`: when the kit last read every listed PR's status from gh (epoch seconds). nil
    /// before a good read, from an older kit, or for anything but a whole number in 0...now + maxCheckedAhead.
    var checked: Int?
    /// #2200: dch sent a `prs` object (an empty `open` included): the PR list is known. False when the key is missing or
    /// not an object (the kit's dch-bridge off, an older writer): unknown, never "no pull requests".
    var hasPRs = false

    /// dch caps `prs.open` at 50; so does the decode, whatever the writer sent.
    static let maxOpenPRs = 50

    /// A JSON integer clamped to >= 0; nil for anything else (bools included:
    /// JSONSerialization hands them over as NSNumber, and `true as? Int` is 1).
    static func count(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let i = v as? Int else { return nil }
        return max(0, i)
    }

    /// #2229: how far past this Mac's clock a `checked` stamp may be (the kit runs on this Mac: a little skew only).
    static let maxCheckedAhead: TimeInterval = 3600

    /// #2229: a JSON integer in 0...now + maxCheckedAhead (never a bool, fraction, string or a negative); else nil.
    static func checked(_ v: Any?, now: TimeInterval) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let i = v as? Int, i >= 0,
              TimeInterval(i) <= now + maxCheckedAhead else { return nil }
        return i
    }

    /// nil when `json` is not an object (dch's null, a missing key). `now`: this Mac's clock, for `checked`'s bound.
    init?(json: Any?, now: TimeInterval = Date().timeIntervalSince1970) {
        guard let o = json as? [String: Any] else { return nil }
        if let p = o["prs"] as? [String: Any] {
            hasPRs = true
            merged = Self.count(p["merged"])
            checked = Self.checked(p["checked"], now: now)   // #2229
            openPRs = ((p["open"] as? [Any]) ?? []).prefix(Self.maxOpenPRs).compactMap { e in
                guard let e = e as? [String: Any] else { return nil }
                var pr = PR(url: e["url"] as? String ?? "", repo: e["repo"] as? String ?? "",
                            num: Self.count(e["num"]), title: e["title"] as? String ?? "")
                pr.readStatus(e)   // #2051
                return pr
            }
            openTotal = Self.count(p["open_total"]).map { max($0, openPRs.count) }
        }
    }

    init(openPRs: [PR] = [], merged: Int? = nil, checked: Int? = nil, openTotal: Int? = nil, hasPRs: Bool = true) {
        (self.openPRs, self.merged, self.hasPRs, self.checked) = (openPRs, merged, hasPRs, checked)
        self.openTotal = openTotal.map { max($0, openPRs.count) }
    }
}

// MARK: - dch CLI

/// Resolves the `dch` binary and builds its argument vectors. Centralized so the
/// attach/create/list/kill call sites stay declarative.
enum DchCommand {
    /// Bundled copy first (the "user installs nothing" goal), then a brew install,
    /// then the dev clone, then PATH. ponytail: bundling into Resources is a
    /// build.sh step (TODO) — until then the dev clone path keeps it working.
    /// #2494: the bundled-first resolution now lives in SessionBackends.bundledPath (DchBackend's path). Always dch:
    /// a dch shim speaks interface 1.0's own verbs, never this argv, so it is reached only through SessionBackends.current.
    static var dchPath: String {
        if let dchPathOverride { return dchPathOverride }
        return SessionBackends.bundledPath
    }

    /// Test seam (#486): the executable every dch call runs. Tests point it at
    /// /bin/sh or a sleeping script, never at dch.
    nonisolated(unsafe) static var dchPathOverride: String?

    // MARK: Control verbs (#578)

    /// The binaries a control verb (--history, --revive; later --restart, --spawn)
    /// may run with. Never ~/personal/dch/dch: that is dch's working tree, built
    /// from uncommitted code, so its version string proves nothing. The bundled dch first, so it wins a
    /// version tie (operator ruling 2026-12-05: dch comes from Prosper only; #2378 moves live masters onto
    /// a newer bundled dch itself, so the old "Homebrew first, a path that survives the app moving" is gone).
    /// Then /opt/homebrew/bin, /usr/local/bin:
    /// #1460: then dch's README install (~/.local/bin/dch) and a dch on the login PATH,
    /// read only from LoginPath's cache (never a shell spawn here), so an installed dch
    /// newer than the bundled one is found. Absolute dirs only, deduplicated.
    static var controlCandidates: [String] {
        controlCandidates(bundled: EngineHost.current.tools.dch?.path, home: NSHomeDirectory(),   // #2639
                          loginPath: LoginPath.shared.lock.withLock { LoginPath.shared.path })
    }

    static func controlCandidates(bundled: String?, home: String, loginPath: String?) -> [String] {
        let tree = home + "/personal/dch/dch"
        let path = (loginPath ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/dch" }
        var seen = Set<String>()
        return ([bundled, "/opt/homebrew/bin/dch", "/usr/local/bin/dch", home + "/.local/bin/dch"].compactMap { $0 } + path)
            .filter { $0 != tree && seen.insert($0).inserted }
    }

    /// `dch --version` is exactly "dch X.Y.Z" (one trailing newline allowed).
    static func parseVersion(_ s: String) -> [Int]? {
        let t = s.hasSuffix("\n") ? String(s.dropLast()) : s
        guard t.hasPrefix("dch ") else { return nil }
        let parts = t.dropFirst(4).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        return parts.compactMap { Int($0) }
    }

    /// A master's `--ls-json` "version" ("1.23.0"; "" from a master too old to
    /// say, which is []). Each component's leading digits, so "1.24.0-rc1" is 1.24.0.
    static func masterVersion(_ s: String) -> [Int] {
        s.isEmpty ? [] : s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0.prefix { $0.isASCII && $0.isNumber }) ?? 0 }
    }

    /// Numeric per component (1.10.0 > 1.9.0), never as strings; missing components are 0.
    static func isAtLeast(_ a: [Int], _ b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return true
    }

    static func versionString(_ v: [Int]) -> String { v.map(String.init).joined(separator: ".") }

    struct Binary: Equatable, Sendable {
        let path: String
        let version: [Int]
    }

    /// The newest candidate that answers `--version`; on a tie the earlier one.
    static func newest(_ candidates: [String], version: (String) -> [Int]?) -> Binary? {
        var best: Binary?
        for path in candidates {
            guard let v = version(path) else { continue }
            if best.map({ !isAtLeast($0.version, v) }) ?? true { best = Binary(path: path, version: v) }
        }
        return best
    }

    /// The binary control verbs run with; probes are cached, so this forks only
    /// for a binary not seen at its current mtime. Off main: a probe is bounded
    /// at `islandTimeout`.
    /// #2494 (Q1): with a dch shim in use there is no control binary and no candidate search (SessionBackends.controlBinary).
    static func controlDch() -> Binary? {
        if case .some(let set) = SessionBackends.controlBinary() { return set }
        return newest(trusted(controlCandidates, home: NSHomeDirectory()), version: probedVersion)
    }

    /// #1460 b: the candidates that may be probed, judged on the resolved binary, never the path string:
    /// not dch's working tree (a link or a "dir/" PATH entry into it included), and a regular executable
    /// whose file and directory are owned by you or root and not group- or world-writable, so a dch in
    /// a shared PATH dir claiming a high version never drives Restart, Stop or End. Order kept.
    static func trusted(_ candidates: [String], home: String) -> [String] {
        func resolve(_ p: String) -> String { ((p as NSString).resolvingSymlinksInPath as NSString).standardizingPath }
        func closed(_ p: String, type: mode_t) -> Bool {
            var st = stat()
            return stat(p, &st) == 0 && st.st_mode & S_IFMT == type && (st.st_uid == getuid() || st.st_uid == 0)
                && st.st_mode & 0o022 == 0
        }
        let tree = resolve(home + "/personal/dch/dch")
        return candidates.filter {
            let real = resolve($0)
            return real != tree && closed(real, type: S_IFREG) && FileManager.default.isExecutableFile(atPath: real)
                && closed((real as NSString).deletingLastPathComponent, type: S_IFDIR)
        }
    }

    private final class VersionCache: @unchecked Sendable {
        let lock = NSLock()
        /// `until`: a timed-out probe's expiry; nil for an answer, kept for the mtime.
        var map: [String: (mtime: TimeInterval, version: [Int]?, until: Date?)] = [:]
    }
    private static let versionCache = VersionCache()

    /// #704: how long a timed-out probe stays nil before it is run again. A var only
    /// so tests can shorten it. ponytail: no in-flight dedupe, so calls during a hung
    /// candidate's first 4 s each probe it; add one if a hung dch is ever seen.
    nonisolated(unsafe) static var probeTimeoutTTL: TimeInterval = 60

    /// `path --version`, cached per resolved path and mtime (a brew upgrade
    /// retargets the symlink, a rebuild moves the mtime), never per call. A
    /// missing or non-executable path is nil; a timed-out probe is nil for
    /// `probeTimeoutTTL` (#704), or until the mtime moves.
    static func probedVersion(_ path: String) -> [Int]? {
        let real = (path as NSString).resolvingSymlinksInPath
        guard FileManager.default.isExecutableFile(atPath: real), let m = AgentDirScanner.mtime(real) else { return nil }
        if let hit = versionCache.lock.withLock({ versionCache.map[real] }), hit.mtime == m,
           hit.until.map({ Date() < $0 }) ?? true { return hit.version }
        guard let out = bounded(islandTimeout, { onPid, onExit in
            runCapturingBoth(args: ["--version"], env: AgentIsland.listEnv(dir: defaultSocketDir), path: real, onPid: onPid,
                             onExit: onExit).out
        }) else {
            versionCache.lock.withLock {   // never over an overlapping call's answer (QA #518 LOW-1)
                if let e = versionCache.map[real], e.mtime == m, e.until == nil { return }
                versionCache.map[real] = (m, nil, Date().addingTimeInterval(probeTimeoutTTL))
            }
            return nil
        }
        let v = parseVersion(String(decoding: out, as: UTF8.self))
        versionCache.lock.withLock { versionCache.map[real] = (m, v, nil) }
        return v
    }

    /// #2170: probedVersion's cached answer for `path`, never a child: nil when it was not probed at this mtime (or it
    /// timed out, or answered no version). A moved mtime (an upgrade or a downgrade) is a miss, so an older dch is probed.
    static func cachedVersion(_ path: String) -> [Int]? {
        let real = (path as NSString).resolvingSymlinksInPath
        guard FileManager.default.isExecutableFile(atPath: real), let m = AgentDirScanner.mtime(real),
              let hit = versionCache.lock.withLock({ versionCache.map[real] }), hit.mtime == m, hit.until == nil else { return nil }
        return hit.version
    }

    /// Whether a control may run: the binary is at least the verb's minimum and
    /// every live master's version ("" = an old master, which passes), so it never
    /// downgrades a newer master. `.refused` carries the one-line reason.
    enum Gate: Equatable {
        case ok(String)
        case refused(String)

        var isOK: Bool { if case .ok = self { true } else { false } }
        /// The reason, nil when it may run.
        var refusal: String? { if case .refused(let why) = self { why } else { nil } }
    }

    static func gate(_ dch: Binary?, masters: [String], minimum: [Int]) -> Gate {
        let need = masters.map(masterVersion).reduce(minimum) { isAtLeast($0, $1) ? $0 : $1 }
        guard let dch, isAtLeast(dch.version, need) else { return .refused("needs dch \(versionString(need))") }
        return .ok(dch.path)
    }

    /// `-E` disables dch's in-band detach escape (Ctrl-\) so it passes through to the
    /// inner app (Claude Code); the app detaches by closing the TCP connection.
    /// `-f` force-attaches so an app client can mirror a session already attached in
    /// a standalone terminal. dch's `-n name [cmd]` is attach-or-create.
    /// SIGHUP dch clients that outlived the Prosper that spawned them.
    ///
    /// A client killed by `-9`, a crash, or a force quit is reparented to launchd and
    /// keeps its pty — and its window size. dch keeps ONE size per session and the last
    /// client to report wins, so a leftover client at 49 columns silently narrows the
    /// session for the phone that is actually looking at it. SIGHUP is dch's own detach
    /// signal (`attach.c` installs `signal(SIGHUP, die)`): the client leaves, the master
    /// daemon and everything running inside it are untouched.
    static func sweepOrphanedClients() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,ppid=,tty=,command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let pids = orphanedClientPIDs(ps: String(decoding: out, as: UTF8.self))
        // DchCommand.kill(_:) shadows the global, hence Darwin.kill.
        for pid in pids { Darwin.kill(pid, SIGHUP) }
        guard !pids.isEmpty else { return }
        // A client stuck writing to an undrained pty ignores SIGHUP (and SIGTERM) —
        // observed on 39 leaked clients that only died to SIGKILL. They are leaves: the
        // master daemon and the program inside the session don't notice.
        Thread.sleep(forTimeInterval: 0.3)
        for pid in pids where Darwin.kill(pid, 0) == 0 { Darwin.kill(pid, SIGKILL) }
    }

    /// Parse `ps -axo pid=,ppid=,tty=,command=` for our orphans. Three conditions, all
    /// needed: `ppid == 1` (its Prosper is gone — a live one still owns its children),
    /// a real tty (the `--master-of` daemons are ppid 1 too, but have none, and killing
    /// one would kill the session), and `-E` in the argv, which only Prosper passes.
    static func orphanedClientPIDs(ps: String) -> [pid_t] {
        ps.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 4, let pid = pid_t(f[0]), f[1] == "1", f[2] != "??" else { return nil }
            let command = f[3...].joined(separator: " ")
            guard command.contains("dch"), !command.contains("--master-of"),
                  f[3...].contains("-E") else { return nil }
            return pid
        }
    }

    /// #2494: the phone's attach/create program and argv: dch's (`spawnArgs`) or, with a dch shim set, the shim's
    /// `attach` with `--create` (the session is made when missing, as dch's `-E -n` does).
    static func phoneSpawn(name: String?, command: [String], attach: Bool,
                           shim: DchShimBackend? = SessionBackends.shim) -> (exe: String, args: [String]) {
        guard let shim else { return (dchPath, spawnArgs(name: name, command: command, attach: attach)) }
        let n = name.flatMap { $0.isEmpty ? nil : $0 } ?? "phone-" + UUID().uuidString.prefix(6).lowercased()
        let s = shim.attach(AgentSessionKey(dir: socketDir, name: n), create: command, force: attach, scrollback: nil)
        return (s.path, s.args)
    }

    static func spawnArgs(name: String?, command: [String], attach: Bool) -> [String] {
        var args = ["-E"]
        if attach { args.append("-f") }
        if let name, !name.isEmpty { args += ["-n", name] }
        // #803: "--" ends dch's flags, so a create's command ["-kl"] runs as a command instead
        // of killing every session. Only with a command: dch reads "-E -n x --" exactly as
        // "-E -n x" (dch.c main: "--" breaks the flag loop, inner_argc 0 either way), and the
        // bare form keeps an attach's argv as it always was.
        if !command.isEmpty { args += ["--"] + command }
        return args
    }

    /// #1266: the terminal draws 24-bit colour, so a program is told so (a Dock-launched app has no
    /// COLORTERM and Claude Code then sends the nearest of 256 colours). A value already there is kept.
    static func withColour(_ env: [String: String]) -> [String: String] {
        var env = env
        if (env["COLORTERM"] ?? "").isEmpty { env["COLORTERM"] = "truecolor" }
        return env
    }

    static func childEnv() -> [String: String] {
        var env = withColour(ProcessInfo.processInfo.environment)
        env["TERM"] = "xterm-256color"
        // If Prosper was itself launched from inside a dch session, its env carries
        // DCH_SESSION and dch would refuse to spawn ("nesting disabled"). Strip it.
        env.removeValue(forKey: "DCH_SESSION")
        if isolateRemote {
            // Private socket dir so app sessions don't intermix with standalone dch.
            env["DCH_SOCKET_DIR"] = isolatedSocketDir
        }
        return env
    }

    /// Sessions with dch's own agent state (`working`/`idle`/`blocked`/`done`),
    /// which it resolves from the session's rendered screen — that's why we ask dch
    /// instead of guessing from output timestamps. `--ls-json` arrived in dch 1.4;
    /// against an older binary it prints nothing and we fall back to `-lj`'s
    /// `name\talias\tactivityEpoch` lines (state empty).
    static func listSessions() -> [DchListRow] {
        if let shim = SessionBackends.shim { return shim.list(dir: remoteSocketDir()) ?? [] }   // #2494: the shim's `list`
        let end = ProcessInfo.processInfo.systemUptime + remoteTimeout   // R988e-b: one bound for both calls
        guard let json = runCapturingData(args: ["--ls-json"]) else { return [] }   // #988: timed out, no -lj wait
        let rows = parseListJSON(json)
        if !rows.isEmpty { return rows }
        return parseListTSV(runCapturing(args: ["-lj"], until: end) ?? "")
    }

    /// `[{"name","alias","harness","activity_epoch","state","agents"}]` — dch 1.4+
    /// `--ls-json`; the live subagent count is the running entries of `subagents` (dch 1.195+, #2087), else
    /// `agents` (the panel-scraped count, only from newer dch), else 0.
    ///
    /// `harness` is the Claude Code session name running inside the session (dch
    /// 1.9+). `dch -l` shows it whenever no explicit alias exists, so the phone
    /// does the same: an empty alias falls back to it, and the raw socket name is
    /// the last resort. Folding it into `alias` keeps the wire format unchanged.
    /// #1210: it is also kept on its own (`harness`), for the Sidekicks split when an alias is set.
    static func parseListJSON(_ data: Data) -> [DchListRow] {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return rows.compactMap { o in
            guard let name = o["name"] as? String, !name.isEmpty else { return nil }
            var alias = o["alias"] as? String ?? ""
            let harness = (o["harness"] as? String).flatMap { $0.utf8.count <= DchListRow.maxHarnessBytes ? $0 : nil } ?? ""
            if alias.isEmpty { alias = harness }
            return DchListRow(name: name, alias: alias,
                              activityEpoch: o["activity_epoch"] as? Int ?? 0, state: o["state"] as? String ?? "",
                              agents: min(DchListRow.runningSubagents(o["subagents"]) ?? DchSessionMeta.count(o["agents"]) ?? 0,
                                          DchListRow.maxAgents),
                              meta: DchSessionMeta(json: o["meta"]),
                              metaEpoch: DchSessionMeta.count(o["meta_epoch"]) ?? 0,
                              version: o["version"] as? String ?? "",
                              autoAllowed: DchAutoAllowed(json: o["auto_allowed"]),
                              cwd: o["cwd"] as? String ?? "", harness: harness, subagents: DchSubagent.list(o["subagents"]),
                              viewing: DchListRow.viewing(o["viewing"]), shells: DchShell.list(o["shells"]),
                              agent: DchListRow.agent(o["agent"]),
                              group: DchListRow.groupName(o["group"]), groupManual: DchListRow.groupName(o["group_manual"]),
                              questions: DchListRow.questionsCount(o["questions"]),
                              schedules: DchListRow.schedulesCount(o["schedules"]))
        }
    }

    /// `name\talias\tactivityEpoch` lines — every dch's `-lj`, state unknown.
    static func parseListTSV(_ text: String) -> [DchListRow] {
        text
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard let name = parts.first, !name.isEmpty else { return nil }
                let alias = parts.count > 1 ? String(parts[1]) : ""
                let epoch = parts.count > 2 ? Int(parts[2]) ?? 0 : 0
                return DchListRow(name: String(name), alias: alias, activityEpoch: epoch, state: "", agents: 0)
            }
    }

    /// dch's rendered screen for `name`, colors included, with the caret appended as a
    /// CUP when dch can tell us where it is. Empty when the master has no VT mirror
    /// (dch < 1.2 / lite build — it exits 3 and prints nothing).
    ///
    /// The mirror is cell contents only, so a client painting it has to guess the
    /// caret — which drew the phone's input row a line off its box. `--read --cursor`
    /// (dch ≥ 1.5) reports `cursor <row> <col> <visible> <wrap>` on stderr; turning
    /// that into `ESC[row;colH` needs no protocol change, because it's just more
    /// screen bytes. Older dch rejects the flag and older masters report nothing —
    /// both fall back to the screen alone.
    static func readScreen(_ name: String) -> Data {
        if let shim = SessionBackends.shim {   // #2494: `read NAME --ansi`, its cursor as the same CUP
            guard let r = shim.read(AgentSessionKey(dir: remoteSocketDir(), name: name), ansi: true, cursor: true) else { return Data() }
            return r.screen + Data((r.cursor ?? "").utf8)
        }
        let end = ProcessInfo.processInfo.systemUptime + remoteTimeout   // R988e-b: one bound for both reads
        guard let r = runCapturingBoth(args: ["--read", name, "--ansi", "--cursor"]) else { return Data() }   // #988: timed out
        guard !r.out.isEmpty else { return runCapturingData(args: ["--read", name, "--ansi"], until: end) ?? Data() }
        guard let cup = cursorCUP(r.err) else { return r.out }
        return r.out + Data(cup.utf8)
    }

    /// `cursor 7 12 1 0` (1-based, on stderr) → `ESC[7;12H`.
    static func cursorCUP(_ stderrText: String) -> String? {
        for line in stderrText.split(separator: "\n") where line.hasPrefix("cursor ") {
            let f = line.split(separator: " ")
            guard f.count >= 3, let row = Int(f[1]), let col = Int(f[2]),
                  row > 0, col > 0 else { continue }
            return "\u{1b}[\(row);\(col)H"
        }
        return nil
    }

    /// The dch socket directory the spawned client/master use, resolved exactly as
    /// dch's `compute_sock_dir` does from the SAME env we hand it: `$DCH_SOCKET_DIR`,
    /// else `$XDG_RUNTIME_DIR/dch-$UID`, else `/tmp/dch-$UID`. Authoritative in every
    /// isolation mode (no guessing, no subprocess).
    static var socketDir: String { socketDir(env: childEnv()) }

    /// #474: the dir a terminal-started `dch` uses — Prosper's own env, no isolation
    /// override. Agent Island lists it whatever Remote Terminal does.
    static var defaultSocketDir: String { socketDir(env: ProcessInfo.processInfo.environment) }

    /// Remote Terminal's private dir while `isolateRemoteSessions` is on.
    static var isolatedSocketDir: String { "\(NSHomeDirectory())/.config/prosper/dch-isolated" }

    /// Test seam (#591 r2): stands in for `EngineSettings.current.isolateRemoteSessions`; nil reads it.
    nonisolated(unsafe) static var isolateOverride: Bool?

    /// #594: the one isolation input childEnv and remoteSocketDir both read.
    static var isolateRemote: Bool { isolateOverride ?? EngineSettings.current.isolateRemoteSessions }

    /// #591 r2 (QA #462 H2): Remote Terminal's one dir, isolated while
    /// `isolateRemoteSessions` is on, else the default. The phone's list, kill and
    /// rename, and its history and control verbs (DchControlOps.dirs), all read it.
    static func remoteSocketDir(isolate: Bool = DchCommand.isolateRemote) -> String {
        isolate ? isolatedSocketDir : defaultSocketDir
    }

    static func socketDir(env: [String: String]) -> String {
        if let d = env["DCH_SOCKET_DIR"], !d.isEmpty { return d }
        if let x = env["XDG_RUNTIME_DIR"], !x.isEmpty { return "\(x)/dch-\(getuid())" }
        return "/tmp/dch-\(getuid())"
    }

    /// True while the transport a remote session needs is up: the default route is
    /// alive AND a Tailscale address is assigned. Nothing here is "remote" without
    /// both: on a network drop the local pty of a detached session keeps stamping
    /// activity and stale NWConnections linger for ~160s of TCP keepalive, so the
    /// keep-awake hold used to be renewed forever for a session no client could
    /// possibly reach — the Mac never slept. The address check alone is NOT enough:
    /// Tailscale's utun keeps its 100.x address when the physical network drops, so
    /// only the route check catches the actual "Mac lost network" case (the address
    /// check catches Tailscale being stopped). No transport → zero remote sessions,
    /// everywhere this is read.
    static var transportUp: Bool {
        SystemInfo.networkReachable() && DchSessionServer.tailscaleIPv4() != nil
    }

    /// True if any detached session produced pty output within `seconds`. Lets the
    /// keep-awake hold survive a client disconnect while a session is still working:
    /// the master stamps `<name>.sock.act`'s mtime on each output, so we just scan
    /// those sidecars directly — no `dch` fork on the (possibly hours-long) poll
    /// loop. A long-running command that prints nothing reads as idle — an accepted
    /// limitation (per the design).
    static func anySessionActive(within seconds: Int) -> Bool {
        guard transportUp else { return false }
        let backend = SessionBackends.current
        guard backend.sideChannels else {   // #2494 (Q5): a non-dch backend's activity_epoch from list
            let cutoff = Date().timeIntervalSince1970 - Double(seconds)
            return backend.activity(dirs: [socketDir]).values.contains { $0 >= cutoff }
        }
        let dir = socketDir
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return false }
        let cutoff = Date().addingTimeInterval(-Double(seconds))
        for n in names where n.hasSuffix(".sock.act") {
            if let m = (try? fm.attributesOfItem(atPath: "\(dir)/\(n)"))?[.modificationDate] as? Date,
               m >= cutoff {
                return true
            }
        }
        return false
    }

    /// True if ANY detached session exists at all (its socket is present),
    /// regardless of activity. Drives the keep-awake watch mode: with no sessions
    /// there is nothing whose resumed output could re-acquire the hold, so the
    /// watcher tick can stop. Same no-fork sidecar-scan approach as
    /// `anySessionActive` (a `.sock.act` sidecar ends in ".act", so the suffix
    /// filter below sees only the live sockets).
    static func anySessionExists() -> Bool {
        let backend = SessionBackends.current
        guard backend.sideChannels else { return !backend.activity(dirs: [socketDir]).isEmpty }   // #2494 (Q5)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: socketDir)
        else { return false }
        return names.contains { $0.hasSuffix(".sock") }
    }

    /// Per-session keep-awake view for the OpenLid Status UI: every live session
    /// plus whether it stamped pty output within `seconds` — the exact per-session
    /// signal `anySessionActive` OR's into the keep-awake hold. (A session running a
    /// silent long command reads inactive, same documented limitation.)
    static func sessionsStatus(within seconds: Int) -> [(name: String, alias: String, active: Bool)] {
        let dir = socketDir
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Double(seconds))
        let up = transportUp
        let listOnly = !SessionBackends.current.sideChannels   // #2494 (Q5): activity_epoch, no .sock.act
        return listSessions().map { s in
            let m = listOnly ? Date(timeIntervalSince1970: TimeInterval(max(0, s.activityEpoch)))
                : (try? fm.attributesOfItem(atPath: "\(dir)/\(s.name).sock.act"))?[.modificationDate] as? Date
            return (s.name, s.alias, up && (m.map { $0 >= cutoff } ?? false))
        }
    }

    /// #1119: dch serve's 0x12 payload (v1.99.0 serve.c:2242-2254), its keys in that order: `"why":"detach"` only
    /// when the client exited 0 (a signal is 128+n, never 0) for a named session that is still there.
    static func exitIsDetach(code: Int32, name: String?, dir: String) -> Bool {
        guard code == 0, let name, !name.isEmpty else { return false }
        return SessionBackends.current.isLive(AgentSessionKey(dir: dir, name: name))   // #2494: dch: sessionLive of its .sock
    }

    static func exitPayload(code: Int32, detach: Bool) -> [UInt8] {
        Array("{\"code\":\(code)\(detach ? ",\"why\":\"detach\"" : "")}".utf8)
    }

    /// #1119: dch serve's sock_live (v1.99.0 serve.c:1962-1981, dch #230/#271): a live master takes the connect and
    /// then sends nothing for 100 ms. A killed master's socket file refuses the connect, so the file alone never
    /// counts; a dying one's accepted connection is reset or closed (an event) within the 100 ms.
    /// shortcut: dch on macOS also counts a refused connect to a stuck master (full backlog, stuck_master) as live;
    /// here that reads as an exit. Upgrade if a stuck master is ever seen behind a detach.
    static func sessionLive(_ path: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let p = Array(path.utf8CString)
        guard p.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in p.withUnsafeBytes { raw.copyMemory(from: $0) } }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { return false }
        var pf = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&pf, 1, 100) <= 0   // an EINTR: as connected, as serve
    }

    static func kill(_ name: String) {
        if let shim = SessionBackends.shim { _ = shim.kill(AgentSessionKey(dir: remoteSocketDir(), name: name)); return }   // #2494
        _ = runCapturing(args: ["-k", name])
    }

    /// Set (or clear, when empty) a session's display alias. #811: nil on exit 0, else one
    /// line for the phone (renameFailure).
    static func setAlias(_ name: String, alias: String) -> String? {
        if let shim = SessionBackends.shim { return shim.rename(AgentSessionKey(dir: remoteSocketDir(), name: name), alias: alias) }   // #2494
        guard let r = runCapturingBoth(args: ["-m", name, alias]) else { return renameTimedOut(name) }
        guard r.status != 0 else { return nil }
        return renameFailure(name, err: r.err, status: r.status)
    }

    private static let log = EngineHost.current.log.logger(category: "DchServer")

    /// #988: the phone's text for a refused `dch -m`: a sentence of ours for each of dch -m's own refusal lines
    /// (dch.c A_SETALIAS at v1.69.0), else its exit status; never dch's line itself (a remote route or another
    /// binary could print a path or a host). The name is the phone's own, echoed cut as before. dch's line goes to the log.
    /// R988b-1: "no session" is compared on the whole first line (the 120 cut is the log's only); a Substring, no
    /// copy, and == stops within the phone's own name's length. R988b-2: a remote dch prints the name after the
    /// first ":" (dch_remote_ctl strips "host:", remote.c v1.69.0), compared exactly too.
    static func renameFailure(_ name: String, err: String, status: Int32) -> String {
        let first = err.split(whereSeparator: \.isNewline).first
        let line = first.map { String($0.prefix(120)) }
        let shown = renameShown(name)
        if let line { log.error("dch server: dch -m refused: \(line, privacy: .private)") }
        let remote = name.unicodeScalars.firstIndex(of: ":").map { String(name.unicodeScalars[name.unicodeScalars.index(after: $0)...]) }
        if let first, first == "no session: \(name)" || remote.map({ first == "no session: \($0)" }) == true {
            return "Couldn't rename \(shown): no session: \(shown)"
        }
        switch line {
        case "dch: name looks like a session_id"?: return "Couldn't rename \(shown): the new name looks like a session id"
        default: return "Couldn't rename \(shown): \(status < 0 ? "dch could not be run" : "dch exited \(status)")"
        }
    }

    /// The phone's own name as a rename answer shows it: cut at 64 characters.
    static func renameShown(_ name: String) -> String { name.count > 64 ? String(name.prefix(64)) + "\u{2026}" : name }

    /// #988: the phone's text when dch -m gave no answer within `remoteTimeout`: our words only.
    static func renameTimedOut(_ name: String) -> String { "Couldn't rename \(renameShown(name)): dch didn't answer in time" }

    /// nil when the call timed out (#988).
    private static func runCapturing(args: [String], until end: TimeInterval? = nil) -> String? {
        runCapturingData(args: args, until: end).map { String(data: $0, encoding: .utf8) ?? "" }
    }

    /// Run dch for a short control command and capture stdout. Not used for attach
    /// (that needs a pty) — only for `--ls-json` / `-k` / `--read`, whose output is
    /// raw bytes (escape sequences), hence Data rather than String. nil when it timed out.
    private static func runCapturingData(args: [String], until end: TimeInterval? = nil) -> Data? {
        runCapturingBoth(args: args, until: end)?.out
    }

    /// Same as `runCapturingData`, plus stderr as text — `--read --cursor` reports the
    /// caret there so it can't corrupt the screen on stdout.
    /// #988: bounded at `remoteTimeout`; on expiry the child is killed by its recorded pid and nil comes back.
    /// path, args and env are read on the caller's thread (#486 r2).
    /// R988e-b: `end` (systemUptime) is set for a fallback call: it gets only what is left of its request's bound.
    private static func runCapturingBoth(args: [String], until end: TimeInterval? = nil) -> (out: Data, err: String, status: Int32)? {
        let left: TimeInterval? = if let end { remoteLeft(until: end) } else { remoteTimeout }
        guard let left else { return nil }   // nothing left: the fallback is not started; the request's failure answer
        let standIn = remoteStandIn, fallback = end == nil ? nil : remoteFallbackStandIn
        let path = fallback?.path ?? standIn?.path ?? dchPath, argv = fallback?.args ?? standIn?.args ?? args, env = remoteEnv()
        return bounded(left, terminate: standIn?.terminate ?? sigkill) { onPid, onExit in
            runCapturingBoth(args: argv, env: env, path: path, onPid: onPid, onExit: onExit)
        }
    }

    /// #988: Remote Terminal's own dch calls for the phone (list, read, rename, kill) give up after this, so a
    /// dch or a relayed host that never closes its output no longer holds the server queue every phone shares.
    /// 10 s, not the island's 4: a "host:name" call is relayed by dch to another machine over the network, and a
    /// slow first connection must still answer; 15 s at most. A var only so tests can shorten it; a test pins the 10.
    nonisolated(unsafe) static var remoteTimeout: TimeInterval = 10

    /// Test seam (#988): stands in for the program, its arguments and the kill of every Remote Terminal call
    /// above (rows: /bin/sleep or /bin/sh, and a recorder); nil runs dch with the call's own arguments.
    nonisolated(unsafe) static var remoteStandIn: (path: String, args: [String], terminate: @Sendable (pid_t) -> Void)?

    /// Test seam (R988e-b): a fallback call (list's -lj, read's plain --read) runs this instead of `remoteStandIn`'s
    /// program and arguments (the kill stays remoteStandIn's); nil is the call it is today.
    nonisolated(unsafe) static var remoteFallbackStandIn: (path: String, args: [String])?

    /// R988e-b: the seconds left until `end` (systemUptime, monotonic); nil when none are left.
    static func remoteLeft(until end: TimeInterval) -> TimeInterval? {
        let left = end - ProcessInfo.processInfo.systemUptime
        return left > 0 ? left : nil
    }

    /// Remote Terminal's one-shot dch env (list, kill, rename, --read; #838's ctl): its one dir, no DCH_SESSION.
    static func remoteEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "DCH_SESSION")
        env["DCH_SOCKET_DIR"] = remoteSocketDir()
        return env
    }

    /// Run dch with exactly `env` — #474 lists each socket dir with its own
    /// DCH_SOCKET_DIR, whatever the isolation preference says.
    /// `path` defaults to dchPath read here; a bounded caller resolves it on its own
    /// thread instead (#486 r2), so a late-starting body never reads a reset override.
    /// #578: `merge` sends stderr into `out` (a control verb prints results on
    /// stdout and refusals on stderr; its last line is whichever came last), and
    /// `status` is the exit code (-1 when it never started).
    /// #579: `cwd` is the child's working dir (--spawn has no --cwd); `onOutput`
    /// gets each stdout chunk as it comes (a restart reports per session).
    /// #1405: `outputLimit` (nil: none, every caller but X-ray's reads) stops the read at max + 1 bytes of stdout,
    /// ends the child through its `terminate` (its own pid, not once it exited) and returns (no data, stderr, XrayPanels.overCap); the status of every other path is unchanged.
    /// #1410: `stdin` (nil: none, the child inherits ours as before) is the child's whole stdin, a pipe written and closed
    /// before the spawn; over PIPE_BUF bytes (the write could block) nothing runs (-1).
    static func runCapturingBoth(args: [String], env: [String: String], path: String = dchPath, merge: Bool = false,
                                 cwd: String? = nil, onPid: (pid_t) -> Void = { _ in },
                                 onOutput: (Data) -> Void = { _ in },
                                 onExit: @escaping @Sendable () -> Void = {},
                                 outputLimit: (max: Int, terminate: @Sendable (pid_t) -> Void)? = nil,
                                 stdin: Data? = nil) -> (out: Data, err: String, status: Int32) {
        let p = Process()
        if let stdin {
            guard stdin.count <= Int(PIPE_BUF) else { return (Data(), "", -1) }
            let input = Pipe()
            let w = input.fileHandleForWriting
            do { try w.write(contentsOf: stdin); try w.close() } catch { return (Data(), "", -1) }
            p.standardInput = input
        }
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = env
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true) }
        let pipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = pipe
        p.standardError = merge ? pipe : errPipe
        // #1380: `onExit` runs from the termination handler (Foundation's own reap comes first there), and this call
        // returns only after it ran, so a caller marks its pid done before anyone can act on it after the return.
        // shortcut: the pid is reaped just before the handler runs, a window only the OS could close; upgrade if a
        // pre-reap exit event is ever needed.
        let exited = DispatchSemaphore(value: 0)
        final class Reaped: @unchecked Sendable { let lock = NSLock(); var done = false }
        let reaped = Reaped()
        p.terminationHandler = { _ in reaped.lock.withLock { reaped.done = true }; onExit(); exited.signal() }
        do { try p.run() } catch { return (Data(), "", -1) }
        onPid(p.processIdentifier)
        // R988c-1: stderr is read to its end on another thread while this one drains stdout (the screen), so
        // a child writing more than a pipe holds to stderr never blocks; only its first 4096 bytes are kept.
        // Written by the reader only, read only after group.wait(): the group orders the two.
        final class Err: @unchecked Sendable { var kept = Data(), cut = false }
        let err = Err(), group = DispatchGroup(), errRead = errPipe.fileHandleForReading
        if !merge {
            DispatchQueue.global().async(group: group) {
                while case let chunk = errRead.availableData, !chunk.isEmpty {
                    let room = 4096 - err.kept.count
                    err.kept.append(chunk.prefix(room))
                    err.cut = err.cut || chunk.count > room
                }
            }
        }
        var data = Data(), over = false
        while case var chunk = pipe.fileHandleForReading.availableData, !chunk.isEmpty {
            if let outputLimit, data.count + chunk.count > outputLimit.max {
                chunk = chunk.prefix(outputLimit.max + 1 - data.count)   // exactly max + 1 bytes were read
                over = true
            }
            data.append(chunk)
            onOutput(chunk)
            if over {
                if !reaped.lock.withLock({ reaped.done }) { outputLimit?.terminate(p.processIdentifier) }
                break
            }
        }
        group.wait()
        p.waitUntilExit()
        exited.wait()
        // A cut can end inside a UTF-8 sequence: decode what is valid (U+FFFD for the cut end), never "" for all of it.
        let text = String(data: err.kept, encoding: .utf8) ?? (err.cut ? String(decoding: err.kept, as: UTF8.self) : "")
        return over ? (Data(), text, XrayPanels.overCap) : (data, text, p.terminationStatus)
    }

    /// #477: every Agent Island dch call (--ls-json, -lj, --read, --status, --send)
    /// gives up after this, so a wedged dch never parks the island queue, which
    /// also carries the poll. Remote Terminal's calls have their own, `remoteTimeout` (#988). A var only
    /// so tests can shorten it (#486); a test pins the 4.
    nonisolated(unsafe) static var islandTimeout: TimeInterval = 4

    /// stdout of one island call; nil when it timed out (#486: list keeps the last sessions).
    /// #578: `path` is the control binary for --history.
    /// #2052: `timeout` defaults to `islandTimeout`; only a call that waits on dch's own work passes a longer one.
    static func runIsland(args: [String], env: [String: String], path: String? = nil, timeout: TimeInterval? = nil) -> Data? {
        let path = path ?? dchPath   // on the caller's thread, not the body's
        return bounded(timeout ?? islandTimeout) { onPid, onExit in runCapturingBoth(args: args, env: env, path: path, onPid: onPid, onExit: onExit).out }
    }

    private final class BoundedCall<T>: @unchecked Sendable {
        let lock = NSLock(), done = DispatchSemaphore(value: 0)
        var pid: pid_t?, out: T?, exited = false   // R1380-s1: the child was reaped; its pid may be reused
    }

    /// `bounded`'s kill: SIGKILL to the one pid the body recorded.
    static let sigkill: @Sendable (pid_t) -> Void = { _ = Darwin.kill($0, SIGKILL) }

    /// Runs `body` on its own thread and waits at most `timeout`. On expiry the
    /// child `body` reported through `onPid` is killed by that pid and nil
    /// comes back at once; a body that still never returns strands only its own
    /// thread, never the caller. #988: generic, so a Remote Terminal call keeps stderr and the status.
    static func bounded<T>(_ timeout: TimeInterval,
                           terminate: @escaping @Sendable (pid_t) -> Void = DchCommand.sigkill,
                           _ body: @escaping @Sendable (_ onPid: (pid_t) -> Void, _ onExit: @escaping @Sendable () -> Void) -> T) -> T? {
        let call = BoundedCall<T>()
        DispatchQueue.global(qos: .utility).async {
            let out = body({ pid in call.lock.withLock { call.pid = pid } }, { call.lock.withLock { call.exited = true } })
            call.lock.withLock { call.out = out }
            call.done.signal()
        }
        if call.done.wait(timeout: .now() + timeout) == .success { return call.lock.withLock { call.out } }
        // A body that has returned, or whose child reported its exit (a grandchild may still hold the pipe), has
        // reaped that child: never signal a pid that may be reused.
        if let pid = call.lock.withLock({ call.out == nil && !call.exited ? call.pid : nil }) { terminate(pid) }
        return nil
    }
}

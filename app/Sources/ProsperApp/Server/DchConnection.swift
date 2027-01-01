import ProsperSnippets
import ProsperClipboard
import ProsperLauncher
import AppKit
import ProsperDCH
import CryptoKit
import Darwin
import Foundation
import ProsperEngineKernel
import Network
import os.log
import ProsperCore
import ProsperWebBlock
import ProsperTerminal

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
    static let ctl: UInt8 = 0x30  // {argv: [verb, name, …], stdin?: N} → ctlStdout…/ctlStderr…, then ctlExit | error
    // both directions
    static let data: UInt8    = 0x10  // raw pty bytes
    // server → client
    static let listResp: UInt8 = 0x11 // [{name, alias?, state?, agents?, cwd?, meta?, meta_epoch?}]
    static let exit: UInt8     = 0x12 // {code, why?} (#1119: why "detach" when the session lives on)
    static let error: UInt8    = 0x13 // {message}
    static let ok: UInt8       = 0x14 // (empty) ack for kill, rename, putClipboard; {names} for #591's verbs
    static let machineInfoResp: UInt8 = 0x18 // {device_id, hostname, wakeId?, ops, server, os, name, proto, tls?}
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
    static let ctlExit: UInt8 = 0x33    // {exit, why?: "cap"|"timeout"|"cancel"|"input"}: always a ran ctl's last frame
    static let ctlCancel: UInt8 = 0x34  // (empty) C→S: cut the running ctl (SIGTERM, SIGKILL 2 s or 660 s later); "ctl-cancel" in ops
    // #3516: a browser block of this Mac on a device (DchWeb), while DchWeb.ops are in ops.
    static let web: UInt8 = 0x39       // {v, do: list | open | carry | look | act, …} → ok {v, …} | error {message, code}; after carry only data and webEnd
    static let webEnd: UInt8 = 0x3a    // (empty), both directions: no more data from this side
    static let webPicture: UInt8 = 0x3b   // #3519: the answer to a look: WebDevicePicture.payload; "web_look" in ops
    static let ctlStdin: UInt8 = 0x38   // raw bytes C→S: of the N the last 0x30 said with "stdin" (#3320); "ctl-stdin", "ctl-say-stdin", "ctl-put", "ctl-tell" in ops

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
        (0x01...0x09).contains(type) || type == watch || type == ctl || type == ctlCancel || type == ctlStdin || type == 0x35   // 0x35: dch's RF_VIEW
    }

    /// #3274 (sec-1, C1): the frames answered on the TLS listener only; on the plain one each is a type nobody knows.
    /// 0x36 carries a sign-in question (#2946) and is answered by DchSignIn, while `signInOp` is in ops. 0x14 or 0x13 with a "code".
    static let signIn: UInt8 = 0x36
    static let signInOp = "signin_passkey"
    static let tlsOnly: Set<UInt8> = [signIn]
    static func answered(_ type: UInt8, on listener: DchListenerKind) -> Bool { listener == .tls || !tlsOnly.contains(type) }

    /// #591: the requests beyond the original set this Mac answers, in machineInfoResp's
    /// "ops" (an older phone ignores the key; a newer one hides what an older Mac lacks).
    /// #800: "create" (0x02) and "paste_image" (0x0a) too, always: this Mac serves both
    /// unconditionally (0x0a sets the pasteboard whatever clipboard sync says), and a client
    /// gates them on these names for a server that may not (dch serve).
    /// #838: "ctl" (0x30) too, always, and "ctl-cancel" (0x34).
    static let ops = ["history", "revive", "restart", "stop", "library", "pin", "forget", "snippets_put", "sidekick",
                      "groups", "create", "paste_image", "ctl", "ctl-cancel", DchGroupEdit.op]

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
                            watch: Bool = false, create: Bool = true, xray: Bool = false, ctl: Bool = true, served: [String] = [],
                            shim: DchShimBackend? = nil, tls: String? = nil, signIn: Bool = false, web: Bool = false, look: Bool = false) -> [String: Any] {
        // #838: `create` is DchConnection.createAllowed, a seam (this Mac always allows create);
        // "xray" only while the dch ctl runs has --xray (DchCtlOps.xray).
        // #2494 (Q4): "ctl"/"ctl-cancel" only while the raw dch argv has a binary (dch, or a shim with compat_dch).
        // #2506: with a dch shim, each action op only while the shim offers its verbs (DchControlOps.shimOpVerbs), and
        // "revive_no_message" with revive (the shim's revive takes --no-message), never the dch binary's version gate.
        let shimOn: (String) -> Bool = { op in shim.map { s in DchControlOps.shimOpVerbs(op).allSatisfy(s.offers) } ?? true }
        // #3311: "ctl-groups" beside "ctl" only for a peer that may start sessions here; Prosper does it, so no dch version counts.
        var all = ops.filter { (create || $0 != "create" && $0 != DchGroupEdit.op) && (ctl || !$0.hasPrefix("ctl")) && shimOn($0) }
            + ((shim == nil ? reviveNoMessage : shimOn("revive_no_message")) ? ["revive_no_message"] : []) + (clipboard ? ["clipboard", "clipboard_max_side"] : [])
        all += (chat ? ["chat"] : []) + (commands ? ["commands"] : []) + (watch ? ["watch"] : []) + (xray ? ["xray"] : [])
        // #3319: DchCtlOps.servedOps, by the version of the dch ctl runs. #3669: a --revive starts a process, so its op goes with create
        all += ctl ? served.filter { create || $0 != DchCtl.reviveModelOp } : []
        all += signIn ? [signInOp] : []   // #3254: on the TLS listener only
        all += web ? DchWeb.ops : []   // #3516: only for a device the owner check named
        all += look ? [DchWeb.lookOp] : []   // #3519: only for the iPhone that may look
        // #776: server, os, name and proto (docs/protocol/remote-frames.md). Added keys only, so an
        // older phone reads the same. `hostname` already carries the computer name, so `name` is it.
        var info: [String: Any] = ["device_id": deviceID, "hostname": hostname, "ops": all,
                                   "server": "prosper", "os": osName, "name": hostname, "proto": proto]
        if let wakeId { info["wakeId"] = wakeId }
        if let tls { info["tls"] = tls }   // #3274: the hash of the Mac's key, only while the TLS listener is ready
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

    /// #1136 (R1220-8): past `limit` rows lose "state_reason" (#3342), then "harness", of each the largest encoded one first,
    /// until the frame fits or none is left; the title itself is never cut, so the phone splits it as the Mac does.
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
            // #3176: as dch serve sends them (serve.c:529-537@f815d43): the name as dch gave it, null in none, no key when
            // dch did not say. A Text Viewer editor session is in no group, whoever names one (split, #1109 R9).
            let edit = TerminalEditor.isEditSession(row.name)
            if let g = row.group { o["group"] = edit || g.isEmpty ? NSNull() as Any : g }
            if let g = row.groupManual { o["group_manual"] = edit || g.isEmpty ? NSNull() as Any : g }
            // #3188: a session a program spawned with --block, all three texts as they are ("" too), the form of dch's own list.
            // None: no key, as DchListRow reads null and no key alike and cannot say which it was. An editor session is no block.
            if let b = row.block, !edit { o["block"] = ["type": b.type, "title": b.title, "beside": b.beside] }
            // #3342: as dch serve sends them (serve.c:526-567): a bool only when dch gave one, the reason as one clean line. No key
            // when unknown or empty; an editor session shows an untrusted file, so it has neither.
            if let f = row.claudeForeground, !edit { o["claude_foreground"] = f }
            if !edit, let reason = DchListRow.line(row.stateReason) { o["state_reason"] = reason }
            // Whole minutes (the Mac's age slot is minute-grained), so the watch payload moves once a minute, not per tick.
            let minute = row.activityEpoch / 60 * 60
            if minute > 0 { o["activity"] = minute }
            return o
        }
        func encoded(_ v: Any) -> Data? { try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]) }
        guard let data = encoded(o) else { return Data("[]".utf8) }
        guard data.count > limit else { return data }
        var over = data.count - limit
        for key in ["state_reason", "harness"] where over > 0 {
            // A row always has "name", so a key costs its `"key":"…"` (an object of it, less "{}") and a comma.
            let cost = o.indices.compactMap { i in (o[i][key] as? String).map { (i, (encoded([key: $0])?.count ?? 2) - 1) } }
            for (i, c) in cost.sorted(by: { $0.1 > $1.1 }) where over > 0 {
                o[i][key] = nil
                over -= c
            }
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
    /// itself (DchServeParityTests' table pins both). Refused too, where serve reads on: nesting past 64 (JSONDepth, #3606), a
    /// number past a double.
    static func request(_ payload: Data) -> [String: Any]? {
        if payload.isEmpty { return [:] }
        guard !payload.contains(0), !payload.starts(with: [0xef, 0xbb, 0xbf]),
              let s = scan([UInt8](payload)),
              var o = JSONDepth.object(Data(s.bytes)) as? [String: Any] else { return nil }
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
               let key = JSONDepth.object(Data(out[start...]), options: .fragmentsAllowed) as? String {
                keys[key, default: 0] += 1
            }
        }
        return (out, keys)
    }

    /// #3320: a 0x30's "stdin" as serve's jint (rframe.c:286-323@v1.310.0): nil unless it is a whole JSON number of an Int's size;
    /// a bool, a fraction, an exponent, a text and null are none.
    static func whole(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFNumberGetTypeID(), !(n is NSDecimalNumber),
              !"fd".utf8.contains(UInt8(bitPattern: n.objCType.pointee)) else { return nil }
        return n as? Int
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
    /// #3320: the one --put-file per device every connection shares; tests give their rigs one of their own.
    var puts = DchPuts.shared
    /// #838: the one gate 0x02 create and ctl's --spawn and --revive share, and "create" in ops. This Mac always
    /// allows create (no setting); a seam so tests can serve as a dch serve without --allow-create does.
    /// #3311 (sec-1): it decides "ctl-groups" too. If this ever becomes a real switch, a WRITE of the groups by frame 0x2f must
    /// follow it as well (reading them stays open); today 0x2f does not ask it.
    var createAllowed: @Sendable () -> Bool = { true }
    /// #3311: this Mac's list of groups and its save, for another Mac's edits; tests give their own.
    var groupHost = DchGroupEdit.Host()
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
    /// #3533: whether it keeps the Mac awake. A watch and a carried page stay open while the phone app is suspended, so a watch never does,
    /// and a carried page or one that is looked at (#3519) only while the device itself sends: what its server pushes says nothing of it. On `queue`.
    var keepsAwake: Bool {
        guard carry != nil || looked else { return !watching }
        let quiet = clock().timeIntervalSince(lastActive)
        return quiet >= 0 && quiet < TimeInterval(KeepAwakePolicy.tickActivityWindowSeconds)
    }
    /// QA #462 M3: a history/control request of this connection awaits its reply. On `queue`.
    private(set) var inFlight = false
    /// Test seam (#591): frames go here instead of the socket.
    var sendOverride: (@Sendable (Data) -> Void)?
    /// #1013 test seam: a streamed frame goes here instead of the socket; it calls back (failed or not) once the
    /// client took it, or never (untaken).
    var streamSendOverride: (@Sendable (Data, @escaping @Sendable (Bool) -> Void) -> Void)?

    /// #3274 (sec-1, C1): the listener that took this connection. No default: whoever makes one says it.
    let listener: DchListenerKind
    /// #3274: the hash of the Mac's key for the 0x18 reply; nil: the TLS listener is not ready, or there is none.
    var tlsHash: () -> String? = { nil }
    /// #3254: the peer's node when the owner check said `owner`; nil: let in without that.
    var node: TailscaleNode?
    /// #3254: who answers 0x36; nil: this build has no such frame, so it is a type nobody knows.
    var signIn: DchSignIn? = WebSignIns.hasPhoneFrames ? .live : nil
    /// #3254: this connection's sign-in request; closing cancels it, which ends a `wait`. On `queue`.
    private var signInTask: Task<Void, Never>?
    /// #3516: who answers 0x39, this connection's list or open, and its carried page: then it takes only data and webEnd. On `queue`.
    var web: DchWeb? = .live
    private var webTask: Task<Void, Never>?
    private var carry: DchWebCarry?
    /// The port has not taken the last piece, so nothing is read until `carryFreed`.
    private var carryPaused = false
    /// This connection ever had a sign-in request. Sticky, as `uploaded`: it never carries a page.
    private var signedIn = false
    /// #3519: this connection asked for a picture. Sticky: from then on it takes only 0x39, and no carry.
    private var looked = false
    /// #3520: an `act` runs, beside the `look` that waits.
    private var acting = false
    private var actTask: Task<Void, Never>?
    private var takesSignIn: Bool { signIn != nil && DchFrame.answered(DchFrame.signIn, on: listener) }

    init(conn: NWConnection, listener: DchListenerKind, queue: DispatchQueue, log: Logger,
         onClose: @escaping (ObjectIdentifier) -> Void,
         onAttach: @escaping (ObjectIdentifier, String) -> Void = { _, _ in }) {
        self.conn = conn
        self.listener = listener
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
        signInTask?.cancel()   // #3254: a wait ends; the sign-in goes on
        webTask?.cancel()
        actTask?.cancel()      // #3520: what was not sent to the page yet is not sent
        carry?.linkClosed()    // #3516: the page's server gets a reset, unless both sides had ended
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
        conn.receive(minimumIncompleteLength: 1, maximumLength: carry == nil ? 1 << 16 : restOfFrame) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.ingest(data) }
            if isComplete || error != nil { self.close(); return }
            guard !self.closed else { return }
            // #617: an upload's unwritten backlog pauses reading until its disk catches up. #3320: so does more than
            // DchCtlInput.room of a ctl's stdin its dch has not taken; the 30 s rule, a close or its end resumes it.
            let resume: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.queue.async { [weak self] in if self?.closed == false { self?.receive() } }
            }
            if let upload = self.upload { return upload.whenDrained(resume) }
            if self.carry?.isFull == true { return self.carryPaused = true }   // #3516
            if let input = self.ctlJob?.input, input.waiting > DchCtlInput.room { return input.whenRoom(resume) }
            self.receive()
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
            // #3516: a carried page's frames have rules of their own, and wait while the port has not taken the last piece.
            if let carry {
                if carry.isFull { return }
                guard DchWebCarry.takes(type, len) else {
                    return close(after: type == DchFrame.data || type == DchFrame.webEnd ? nil : DchControlOps.error(Self.carriesOnly))
                }
            }
            if type == DchFrame.web, web != nil, len > DchWeb.maxSize { return close(after: DchWebRefused.tooLarge.frame) }
            // #3254: a sign-in's too, before a byte of it is kept.
            if type == DchFrame.signIn, takesSignIn, len > WebSignInFrame.maxSize { return close(after: DchSignIn.error(.tooLarge)) }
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
            self.signInTask = nil
            self.webTask = nil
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
        // #3274: before anything else looks at the type. An unknown type gets no frame and no close (`default` below).
        guard DchFrame.answered(type, on: listener) else { return }
        if let carry { return type == DchFrame.webEnd ? carry.linkEnds() : carry.takes(payload) }   // #3516: `drain` let only these two through
        if looked, type != DchFrame.web { return send(DchControlOps.error(Self.webOwn)) }   // #3519
        // #841, dch 1.42 serve.c on_frame: a ctl connection (running or warm) stays one. Its frames are
        // read while the ctl runs, so an attach, watch or request there would mix into the ctl's stream.
        if ctlConnection, ![DchFrame.machineInfo, DchFrame.list, DchFrame.ctl, DchFrame.ctlCancel, DchFrame.ctlStdin].contains(type) {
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
            let tls = tlsHash()   // #3274
            let signs = takesSignIn && tls != nil   // #3254
            let shows = web != nil && DchWeb.knows(node)   // #3516
            let looker = web.flatMap { $0.pictures() ? $0.on(listener) : nil }, node = node   // #3519
            // #704: the phone gives up after 2 s and a cold probe can take 4 s per hung
            // candidate, so the reply waits at most 0.25 s for it (a cached probe is a stat
            // per candidate). Past that it goes without the bit; the probe runs on and fills
            // probedVersion's cache, timeouts included, for the next handshake.
            let answered = OSAllocatedUnfairLock(initialState: false)
            let answer: @Sendable (Bool, Bool, [String], Bool) -> Void = { revive, xray, served, look in
                guard answered.withLock({ done in defer { done = true }; return !done }) else { return }
                let frame = DchFrame.encode(DchFrame.machineInfoResp, json: DchFrame.machineInfo(
                    deviceID: deviceID, hostname: hostname, wakeId: wakeId, clipboard: clip, chat: chat,
                    commands: commands, reviveNoMessage: revive, watch: watch, create: create, xray: xray, ctl: ctl.offered(), served: served,
                    shim: shim, tls: tls, signIn: signs, web: shows, look: look))
                self.queue.async { if !self.closed { self.send(frame) } }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let look = looker.map { web in DispatchQueue.main.sync { MainActor.assumeIsolated { web.letsLook(node) } } } ?? false
                answer(DchCommand.gate(ops.binary(), masters: [], minimum: AgentIsland.reviveNoMessageMinimum).isOK, ctl.xrayOffered(), ctl.servedOps(), look)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) { answer(false, false, [], false) }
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
        case DchFrame.signIn:
            // #3254: one request per connection, as commands. A `wait` holds no thread.
            guard let signIn, !closed else { return }
            guard !inFlight else { return send(DchControlOps.error("busy with an earlier request")) }
            inFlight = true
            signedIn = true
            let node = node
            signInTask = Task { await signIn.handle(payload, from: node) { self.finalReply($0) } }
        case DchFrame.web:
            startWeb(payload)
        case DchFrame.ctl:
            startCtl(payload)
        case DchFrame.ctlCancel:
            ctlJob?.cancelRequest()   // a 0x34 with no ctl running, or after its 0x33: ignored, no frame
        case DchFrame.ctlStdin:
            ctlJob?.take(payload)   // #3320: with no ctl running, or after its cut: dropped, no frame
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

    static let webOwn = "a browser page needs its own connection"
    static let carriesOnly = "a connection that carries a page takes only its data and its end"

    /// #3516: 0x39. Any refusal is the last frame, but for a connection that does something else: that goes on.
    private func startWeb(_ payload: Data) {
        guard let web = web?.on(listener), !closed else { return }
        // #3520: an `act` comes while a `look` of this connection waits for its picture.
        guard !inFlight || looked && DchWeb.isAct(DchFrame.request(payload)) else { return send(DchWebRefused.busy.frame) }
        guard pty == nil, !watching, !uploaded, !chatted, !signedIn else { return send(DchControlOps.error(Self.webOwn)) }
        // That the browser pane is off is said first, whoever asks and whatever it sent.
        func refuses(_ why: DchWebRefused) {
            inFlight = true
            webTask = Task { @MainActor in
                let last = (web.isOn() ? why : .off).frame
                self.queue.async { self.close(after: last) }
            }
        }
        // Nothing of the request is read before this.
        guard let node, DchWeb.knows(node) else { return refuses(.notYou) }
        // #3519: who may look is decided before anything but that word is read.
        let word = DchFrame.request(payload)
        if DchWeb.isAct(word) {
            guard !acting else { return send(DchWebRefused.busy.frame) }
            (acting, looked) = (true, true)
            actTask = Task { @MainActor in
                do throws(DchWebRefused) {
                    let reply = try await web.act(payload, from: node)
                    self.queue.async {
                        (self.acting, self.actTask, self.lastActive) = (false, nil, self.clock())
                        if !self.closed { self.send(reply) }
                    }
                } catch {
                    let last = error.frame
                    self.queue.async { self.close(after: last) }
                }
            }
            return
        }
        if DchWeb.isLook(word) {
            (inFlight, looked) = (true, true)
            webTask = Task { @MainActor in
                do throws(DchWebRefused) {
                    let reply = try await web.look(payload, from: node)
                    self.finalReply(reply)
                } catch {
                    let last = error.frame
                    self.queue.async { self.close(after: last) }
                }
            }
            return
        }
        let request: DchWeb.Request
        do { request = try DchWeb.read(DchFrame.request(payload)) } catch { return refuses(error) }
        guard case .carry(let session, let block, let port) = request else {
            inFlight = true
            webTask = Task { @MainActor in
                do throws(DchWebRefused) {
                    let reply = try web.answer(request, from: node)
                    self.finalReply(reply)
                } catch {
                    let last = error.frame
                    self.queue.async { self.close(after: last) }
                }
            }
            return
        }
        guard !looked else { return send(DchControlOps.error(Self.webOwn)) }
        // Before the check, so that it catches what comes right behind the request.
        let carry = DchWebCarry(queue: queue, link: DchWebCarry.Link(
            send: { [weak self] in self?.carrySend($0, $1) ?? $1(true) },
            close: { [weak self] in self?.close(after: $0) },
            unsent: { [weak self] in self?.unsent() ?? 0 },
            isFree: { [weak self] in self?.carryFreed() }), time: web.time)
        self.carry = carry
        Task { @MainActor in await web.carry(session, block, port, from: node, by: carry) }
    }

    private func carrySend(_ frame: Data, _ done: @escaping @Sendable (Bool) -> Void) {
        if let streamSendOverride { return streamSendOverride(frame, done) }
        if let sendOverride { sendOverride(frame); return done(false) }
        conn.send(content: frame, completion: .contentProcessed { done($0 != nil) })
    }

    /// What the system holds for the client and the client has not acknowledged.
    func unsent() -> Int {
        (conn.metadata(definition: NWProtocolTCP.definition) as? NWProtocolTCP.Metadata).map { Int($0.availableSendBuffer) } ?? 0
    }

    /// The port took the piece: what was read with it comes first.
    private func carryFreed() {
        drain()
        guard carryPaused, !closed, carry?.isFull != true else { return }
        carryPaused = false
        receive()
    }

    /// For a carried page: never more than the frame that is due, so one piece is held and no second one. `drain` judged its length.
    private var restOfFrame: Int {
        guard buffer.count >= 5 else { return 5 - buffer.count }
        let length = buffer.dropFirst().prefix(4).reduce(0) { $0 << 8 | Int($1) }
        return max(1, min(5 + length - buffer.count, 1 << 16))
    }

    /// #838: 0x30 → its dch's 0x31/0x32 chunks, then 0x33; or one 0x13 and nothing runs. Checked
    /// here, run off this queue. Ungated by any setting, as attach input, kill and rename.
    /// #841, as dch 1.42 serve: one ctl at a time per connection, another meanwhile gets DchCtl.busy and
    /// nothing closes; any other refusal is the last frame, 0x13 then the FIN (a warm connection too).
    private func startCtl(_ payload: Data) {
        guard !closed else { return }
        guard pty == nil, !watching, ctlJob != nil || !inFlight else { return send(DchControlOps.error(DchCtl.ownConnection)) }
        let o = DchFrame.request(payload)   // #885
        if let ctlJob {
            // #3320: its own bytes, if any, are dropped (serve's busy_in: 0 for none and for more than any verb takes)
            let own = DchFrame.whole(o?["stdin"]) ?? 0
            send(DchCtl.busy)
            return ctlJob.busy((0...DchCtl.putMax).contains(own) ? own : 0)
        }
        // #885: serve's words for an argv or a cwd it cannot read: of a wrong type, given twice, a word or the cwd
        // holding a NUL, a cwd past PATH_MAX - 1 bytes (ctl_request, v1.58.0 serve.c:1223-1233), before any other check.
        if let o, (o["argv"].map { !($0 is [String]) } ?? false)
            || (o["cwd"].map { (($0 as? String)?.utf8.count ?? Int.max) > Int(PATH_MAX) - 1 } ?? false)
            || (o["stdin"].map { DchFrame.whole($0) == nil } ?? false) {   // #3320
            return close(after: DchControlOps.error(DchCtl.unreadable))
        }
        guard let argv = o?["argv"] as? [String] else {
            return close(after: DchControlOps.error("malformed ctl request: send {\"argv\": [verb, name, ...]}"))
        }
        let ctl = ctl, create = createAllowed(), cwd = o?["cwd"] as? String, count = DchFrame.whole(o?["stdin"])
        let cwdWhy = DchCtl.cwdRefusal(o?["cwd"], verb: argv.first ?? "")
        if let verb = argv.first, DchGroupEdit.verbs.contains(verb) {   // #3311: no dch, so none is looked for
            let why = DchCtl.refusal(argv, create: create, stdin: count) ?? cwdWhy
            guard why == nil, let edit = DchGroupEdit(argv) else { return close(after: DchControlOps.error(why ?? DchGroupEdit.shape(verb))) }
            return startGroupEdit(edit)
        }
        // (dch path, refusal). With xray off --xray is refused before any shape, as dch serve before 1.55.0
        // did (rframe.c:574-576@v1.54.0; 1.55.0+ runs it, ctl_xray, v1.57.0 rframe.c:682-683). The xray probe
        // may take seconds, so an --xray is vetted off this queue, and so is a verb of DchCtl.served (#3319: the same
        // probe, of the very path it then runs), a --spawn or --say with --say-stdin (#3320, #3669) or a --revive with a model or an effort; every other 0x30 here.
        let byVersion = DchCtl.saysStdin(argv) || DchCtl.revivesOn(argv) || argv.first.map { DchCtl.served[$0] != nil } ?? false
        let probes = byVersion || argv.first == "--xray"
        let vet: @Sendable () -> (String?, String?) = {
            if byVersion {
                let path = ctl.path()
                if let why = DchCtl.refusal(argv, create: create, dch: path.flatMap { ctl.dch($0) }, stdin: count) ?? cwdWhy { return (nil, why) }
                return (path, nil)   // never nil here: with no path there is no version, and refusal() refuses that
            }
            if argv.first == "--xray", !ctl.xrayOffered() { return (nil, DchCtl.xrayOff) }
            if let why = DchCtl.refusal(argv, create: create, xrayDch: argv.first == "--xray" ? ctl.xrayDch() : nil, stdin: count) ?? cwdWhy { return (nil, why) }
            if DchCtl.saysRecent(argv), !ctl.xrayRecent() { return (nil, DchCtl.recentUnlisted) }   // #3334: a dch shim
            if argv.first == "--xray", let shim = ctl.shim() { return (shim.path, nil) }   // #2496: the shim's xray verb
            return ctl.path().map { ($0, nil) } ?? (nil, "dch is not available on this Mac")
        }
        let vetted = probes ? nil : vet()
        if let why = vetted?.1 { return close(after: DchControlOps.error(why)) }
        var device = ""   // #1556: serve counts follows per peer address (kids[i].ip)
        if case let .hostPort(host, _) = conn.endpoint { device = "\(host)" }
        // #3320: one --put-file per device; the next is told busy, its bytes find no ctl and are dropped, nothing closes.
        var leave: @Sendable () -> Void = {}
        if argv.first == "--put-file" {
            guard let slot = puts.enter(device) else { return send(DchPuts.busy) }
            leave = { [puts, device] in puts.leave(device, slot) }
        }
        ctlConnection = true
        inFlight = true
        armIdle(after: ctlIdle)
        // #3320: here before its dch runs, so bytes that come right behind the 0x30 find it. An N over the limit never holds
        // any: vet refuses it.
        let input = count.flatMap { n in DchCtl.stdinMax(argv).flatMap { (1...$0).contains(n) ? n : nil } }
            .map { DchCtlInput(count: $0, stall: ctl.inputStall, now: ctl.uptime, after: ctl.after) }
        let job = DchCtlJob(input: input)
        ctlJob = job
        let follows = self.follows, log = self.log, byHand = groupHost.byHand
        DispatchQueue.global(qos: .userInitiated).async { [device, leave] in
            defer { leave() }   // reaped, or never ran
            let (path, why) = vetted ?? vet()
            guard let path else { leave(); return self.ctlFinal(DchControlOps.error(why ?? "")) }
            let follow = DchCtl.follows(argv), timeout = ctl.timeout(for: argv)
            // #3334: no DCH_SESSION, nor any name that starts so: a Prosper started inside a session is no caller inside one
            // (dch refuses --tell and --interrupt there)
            var env = ctl.env().filter { !$0.key.hasPrefix("DCH_SESSION") }
            env["DCH_STDIN_LEN"] = count.map(String.init)   // #3320: this child's N, never one this app was started with
            if let count { log.info("ctl \(argv[0], privacy: .public): \(count, privacy: .public) bytes of stdin") }   // never a name or a byte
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
            if DchGroupEdit.placesByHand(argv) { byHand() }   // #3384
            for attempt in 1...2 {
                let busy = job.run(path: path, argv: runArgv, env: env, cwd: cwd, follow: follow, cap: ctl.cap, stdin: run.stdin,
                                   holdBusy: counted && attempt == 1, afterReap: ctl.afterReap, timeout: timeout, grace: ctl.grace(for: argv),
                                   finish: DchCtl.finishing.contains(argv[0]),
                                   after: ctl.after, send: { self.sendStreamed($0, stall: ctl.stall, end: end) },
                                   // the slot is free before the client reads the end, but not while a cut dch still runs
                                   reply: { if job.reaped { leave() }; self.ctlFinal($0) })
                guard busy else { break }
                ctl.retryWait(DchCtl.retryDelay)
            }
            if counted { follows.remove(job) }   // ended (reaped, or never ran): its slot is free
            // #1013: reaped: the slot is free. Only this job's: a 0x33 that found it reaped freed it, and a newer one may hold it.
            self.queue.async { if self.ctlJob === job { self.ctlJob = nil } }
        }
    }

    /// #3311: a checked --group-rename or --group-edit: Prosper's own edit on main, answered as a ctl is (0x31, then 0x33). Its
    /// job has no child: it keeps the connection's one ctl slot, and a 0x34 or a close ends it. Ended before main came to it,
    /// nothing is edited; after, the edit stays and only the answer is cut.
    private func startGroupEdit(_ edit: DchGroupEdit) {
        ctlConnection = true
        inFlight = true
        armIdle(after: ctlIdle)
        let job = DchCtlJob(), host = groupHost, wait = ctl.timeout, after = ctl.after, log = log
        ctlJob = job
        job.onCut { [weak self, weak job] in
            if let why = job?.endOwn() { self?.finalReply(DchCtl.exitFrame(2, why: why)) }
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard job.open else { return }
                edit.run(host, wait: wait, after: after) { [weak self] a in
                    guard let why = job.endOwn(), let self else { return }
                    guard why.isEmpty else { return self.finalReply(DchCtl.exitFrame(2, why: why)) }
                    log.info("group \(edit.kind, privacy: .public) from another device: \(a.ok ? "done" : "refused", privacy: .public)")
                    self.queue.async { if !self.closed { self.send(DchFrame.encode(DchFrame.ctlStdout, Array(a.line.utf8))) } }
                    self.finalReply(DchCtl.exitFrame(a.ok ? 0 : 1))
                }
            }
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
            // #3304: nor a ":" (create and attach may both start a session); a listed one still attaches.
            if let why = SessionActions.nameRefusal(name), !listSessions().contains(where: { $0.name == name }) {
                return send(DchControlOps.error(why))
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
        let o = payload.isEmpty ? [:] : JSONDepth.object(payload) as? [String: Any]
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
        guard let json = JSONDepth.object(bytes) else { return File(bytes: bytes, error: "malformed JSON") }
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
        guard let o = JSONDepth.object(payload) as? [String: Any],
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
        guard let o = JSONDepth.object(payload) as? [String: Any] else { return .failure(Failure(malformed)) }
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
                       shells: s.shells.isEmpty ? nil : s.shells, agent: s.agent, block: s.block,   // #3188
                       stateReason: s.stateReason, claudeForeground: s.claudeForeground,   // #3342
                       group: s.group, groupManual: s.groupManual,   // #3176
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
        let o = payload.isEmpty ? [:] : JSONDepth.object(payload) as? [String: Any]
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
    /// #2813: a cancelled job that did not answer for every target reads cancelled, whatever it did answer.
    static func edited(_ r: DchActionResult, _ targets: [String], to name: String, _ verb: AgentIsland.Verb) -> DchActionResult {
        var r = targets.reduce(r) { renamed($0, $1, to: name) }
        if r.stopped, r.json.filter({ $0.name == name && $0.isFinal }).count < targets.count { r.json = [] }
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
    /// #750 (QA #576 INFO-3): the sessions a Kill ended in any of them. #2813: the first cancelled job's cause.
    /// ponytail: by name, so a killed name also failing in another dir reads killed there; key by dir if that matters.
    static func merged(_ rs: [DchActionResult]) -> DchActionResult {
        DchActionResult(status: rs.first { $0.status != 0 }?.status ?? 0, json: rs.flatMap(\.json),
                        text: rs.flatMap(\.text), stopped: rs.contains { $0.stopped },
                        cancelledBy: rs.first { $0.stopped }?.cancelledBy, killed: Set(rs.flatMap(\.killed)))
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
    /// carry rowText's cancelled text; #2813: but those dch gave a result for before its exit read it).
    /// #719: an unpin dch finds nothing for (1.28.2's not_found) is ok: the record went.
    /// `record`: a revive's, for the by-hand hint's CLAUDE_CONFIG_DIR.
    /// #861: a revive that came back withdrawn or draft_left is ok under its `as` name, its
    /// "<name>: <rowText>" in the ok's "message" (forget's partial success; remote-frames.md 0x0c).
    /// #886: which lines those are is AgentIsland.resumedUnsent's (dch 1.58.0's "running" when the line has it).
    /// #991 (QA #579 INFO-3): a session a Kill ended while the job ran is no failure: ok, "<name>: Killed" in "message".
    static func answer(named: [(String, DchActionResult)], _ verb: AgentIsland.Verb, record: DchHistoryRecord? = nil) -> Data {
        var ok: [String] = [], lines: [String] = [], failed = false
        for (n, r) in named {
            let last = AgentIsland.lastResult(r, n, verb)
            let unsent = last.map { AgentIsland.resumedUnsent($0, verb) } == true
            let killed = AgentIsland.killedHere(r, n)
            if killed || unsent || last.map({ isOK($0) || AgentIsland.unpinGone($0, verb) }) ?? (!r.stopped && r.status == 0) {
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

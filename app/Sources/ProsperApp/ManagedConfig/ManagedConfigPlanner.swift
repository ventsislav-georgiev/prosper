import ProsperExtensions
import Darwin
import Foundation
import ProsperEngineKernel

/// #870 (spec 2.3-2.5): the pure half of plan -> apply. Reads files, writes nothing. Works on a
/// copy of the state so later pieces see earlier pieces' claims (the `union` refcount).
/// Plain value type, no isolation.
struct ManagedConfigPlanner {
    struct Work {
        var url: URL
        var target: String
        var backupRel: String
        var kitDir: URL?
        var json: Bool
        var kind: ManagedConfigPiece.Kind
        var base: [UInt8]?
        var text: [UInt8]
        var existed: Bool
        var initial: String?
        var mode: mode_t
        var created: [[String]]
        var steps: [(old: [UInt8], new: [UInt8])] = []
        /// step index -> the side that is the user's own value (QA #724 INFO-11), shown as one line
        var hidden: [Int: ManagedConfigChangeSet.Line.Sign] = [:]
        var upserts: [String: ManagedConfigRecord] = [:]
        var deletes: Set<String> = []
        var notes: [String] = []
        var deleteFile = false
        /// The path the records named before the target resolved here (a dotfiles symlink added or dropped).
        var movedFrom: String? = nil
        /// #1244: a block here is forgotten over broken markers (the sheet says the file stays as it is)
        var leftAsItIs = false
    }

    let roots: ManagedConfigRoots
    let owner: ManagedConfigOwner
    let now: Date
    var state: ManagedConfigState
    var works: [String: Work] = [:]
    var order: [String] = []
    var refusals: [ManagedConfigRefusal] = []
    var actions: [ManagedConfigPieceAction] = []
    /// piece id -> the file its action belongs to, so a part-way failure reports only what landed.
    var pieceFiles: [String: String] = [:]
    /// #1244: set only by the uninstall's Remove: a block with broken markers is forgotten instead of refused.
    var forgetBroken = false

    static func key(_ owner: String, _ id: String) -> String { owner + "\u{1F}" + id }
    static func skeleton(_ nl: String) -> [UInt8] { Array(("{}" + nl).utf8) }

    // MARK: JSON allowlist (spec 2.3, errata A12; OQ-193 opens env.<key> for the keys below only)

    static let refusedTopKeys: Set<String> = ["env", "apiKeyHelper", "model", "disableAllHooks", "disableBypassPermissionsMode"]

    /// OQ-193 (operator ruling 2026-11-20): the only env keys a piece may `set`, each to a string. A fixed list in code:
    /// no credential, endpoint or model key is ever on it. Every other env key stays refused.
    static let envKeys: [String] = [
        "CLAUDE_AUTO_BACKGROUND_TASKS", "CLAUDE_CODE_AUTO_COMPACT_WINDOW", "CLAUDE_CODE_DISABLE_AGENT_VIEW", "CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY",
        "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS", "CLAUDE_CODE_ENABLE_AUTO_MODE", "CLAUDE_CODE_ENABLE_TELEMETRY", "CLAUDE_CODE_SIMPLE_SYSTEM_PROMPT",
        "DISABLE_ERROR_REPORTING", "DISABLE_NON_ESSENTIAL_MODEL_CALLS", "DISABLE_TELEMETRY_OFF", "ENABLE_CLAUDEAI_MCP_SERVERS", "ENABLE_TOOL_SEARCH",
    ]
    /// n52: one plain line on the sheet for the two keys that change how Claude Code behaves.
    static let envWarnings: [String: String] = [
        "CLAUDE_CODE_ENABLE_AUTO_MODE": "Claude Code sessions act without asking you.",
        "ENABLE_CLAUDEAI_MCP_SERVERS": "Your claude.ai connectors load in every session.",
    ]
    /// #1737, #1742: an env key's warning line unless the value is clearly off (fail safe). The sheet and ctl kits (#1866) read it.
    static func envWarning(_ key: String, _ value: String) -> String? {
        let off = ["", "0", "false", "no", "off"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        return off ? nil : envWarnings[key]
    }
    /// OQ-193: a permissions piece's disable_bypass sets this slot to "disable"; Remove restores what was there.
    static let bypassPath = ["permissions", "disableBypassPermissionsMode"]

    /// n51 (OQ-193 for kits): the env slot and the bypass slot are a kit's; an extension's host.config asking for them is refused.
    static func isEnvSlot(_ path: [String]) -> Bool { path.count == 2 && path[0] == "env" && envKeys.contains(path[1]) }

    /// errata A5: the hook events Claude Code documents, from the table on code.claude.com/docs/en/hooks
    /// as fetched 2026-11-11 (33 events). The one list: `jsonRule` reads it, and so does #872's kit
    /// validator. Claude Code only warns on an unknown name; Prosper refuses it.
    static let hookEvents: [String] = [
        "SessionStart", "Setup", "UserPromptSubmit", "UserPromptExpansion", "PreToolUse", "PermissionRequest",
        "PermissionDenied", "PostToolUse", "PostToolUseFailure", "PostToolBatch", "Notification",
        "MessageDisplay", "SubagentStart", "SubagentStop", "TaskCreated", "TaskCompleted", "Stop", "StopFailure",
        "TeammateIdle", "InstructionsLoaded", "ConfigChange", "CwdChanged", "DirectoryAdded", "FileChanged",
        "WorktreeCreate", "WorktreeRemove", "PreCompact", "PostCompact", "PreModelSwitch", "PostModelSwitch",
        "Elicitation", "ElicitationResult", "SessionEnd",
    ]

    static func jsonRule(_ path: [String], _ op: ManagedConfigPiece.Op, kit: Bool = false) -> ManagedConfigRefusalReason? {
        let name = path.joined(separator: ".")
        guard let first = path.first, !refusedTopKeys.contains(first) || (kit && isEnvSlot(path)), !(path.count >= 2 && path[0] == "permissions" && path[1] == "defaultMode") else {
            return .refusedJSONPath(name)
        }
        switch op {
        case .append:
            if path.count == 2, first == "hooks", hookEvents.contains(path[1]) { return nil }
        case .union:
            if path.count == 2, first == "permissions", ManagedConfigDiff.allowedPermissionKeys.contains(path[1]) { return nil }
        case .set:
            if path == ["statusLine"] || (kit && (path == bypassPath || isEnvSlot(path))) { return nil }
        }
        return .refusedJSONPath(name)
    }

    /// #1312: the one shape of a command hook entry; anything else is refused at plan time. shortcut: Claude Code
    /// also has prompt/agent/http handlers and more handler keys; they are refused until a decision adds them.
    private static func members(_ v: OrderedJSON.Value) -> [String: OrderedJSON.Value]? {
        guard case .object(let m) = v else { return nil }
        let d = Dictionary(m.map { ($0.key, $0.value.value) }, uniquingKeysWith: { a, _ in a })
        return d.count == m.count ? d : nil // a repeated key is odd data too
    }

    private static func commandShape(_ v: OrderedJSON.Value, extra: String) -> Bool {
        guard let m = members(v), Set(m.keys).isSubset(of: ["type", "command", extra]),
              case .string("command")? = m["type"], case .string? = m["command"] else { return false }
        if let e = m[extra] { guard case .number = e else { return false } }
        return true
    }

    static func isCommandStatusLine(_ v: OrderedJSON.Value) -> Bool { commandShape(v, extra: "padding") }

    static func isCommandHookGroup(_ v: OrderedJSON.Value) -> Bool {
        guard let m = members(v), Set(m.keys).isSubset(of: ["matcher", "hooks"]), case .array(let list)? = m["hooks"] else { return false }
        if let matcher = m["matcher"] { guard case .string = matcher else { return false } }
        return list.allSatisfy { commandShape($0.value, extra: "timeout") }
    }

    // MARK: work files

    private mutating func work(_ url: URL, target: String, backupRel: String, kitDir: URL?,
                               kind: ManagedConfigPiece.Kind) throws(ManagedConfigRefusalReason) -> Work {
        if let w = works[url.path] { return w }
        let json = kind == .json
        let base = FileManager.default.contents(atPath: url.path).map { Array($0) }
        // #1240: nil is also an existing file that cannot be read; never plan it as a new file (no backup, replaced).
        if base == nil, !ManagedConfig.absent(url) { throw .unreadable }
        let record = state.files.first { $0.path == url.path }
        let blank = base.map { $0.allSatisfy { [0x20, 0x09, 0x0A, 0x0D].contains($0) } } ?? true
        var st = stat()
        let mode: mode_t = stat(url.path, &st) == 0 ? st.st_mode & 0o7777 : (json ? 0o600 : 0o644)
        var w = Work(url: url, target: target, backupRel: backupRel, kitDir: kitDir, json: json, kind: kind, base: base, text: base ?? [],
                     existed: record?.existed ?? (base != nil), initial: record?.initial, mode: mode, created: record?.created ?? [])
        if json, blank {
            if record == nil, let base { w.initial = String(decoding: base, as: UTF8.self) }
            w.text = ManagedConfigPlanner.skeleton(OrderedJSON.newline(of: base ?? []))
        }
        if !order.contains(url.path) { order.append(url.path) }
        return w
    }

    /// Reports whether it appended, so a caller marks `hidden` only on a step of its own (r3).
    @discardableResult
    private func step(_ w: inout Work, _ new: [UInt8]) -> Bool {
        guard new != w.text else { return false }
        w.steps.append((w.text, new))
        w.text = new
        return true
    }

    private mutating func upsert(_ w: inout Work, _ r: ManagedConfigRecord) {
        let k = ManagedConfigPlanner.key(r.owner, r.piece.id)
        state.records.removeAll { ManagedConfigPlanner.key($0.owner, $0.piece.id) == k }
        state.records.append(r)
        w.upserts[k] = r
        w.deletes.remove(k)
    }

    private mutating func drop(_ w: inout Work, _ r: ManagedConfigRecord) {
        let k = ManagedConfigPlanner.key(r.owner, r.piece.id)
        state.records.removeAll { ManagedConfigPlanner.key($0.owner, $0.piece.id) == k }
        w.upserts[k] = nil
        w.deletes.insert(k)
    }

    /// The record's target now resolves to another file than the one it was written to: a user
    /// file moved into a dotfiles repo and symlinked back, or a link replaced by a regular file.
    /// Every record and the file record of the old path follow the target, so Remove and Repair
    /// act on the live file (and write through a link, never over it). Returns the old path.
    private mutating func relocate(from old: String, to url: URL) -> String? {
        guard old != url.path else { return nil }
        for i in state.records.indices where state.records[i].path == old { state.records[i].path = url.path }
        if state.files.contains(where: { $0.path == url.path }) {
            state.files.removeAll { $0.path == old }
        } else {
            for i in state.files.indices where state.files[i].path == old { state.files[i].path = url.path }
        }
        return old
    }

    private func record(_ id: String) -> ManagedConfigRecord? {
        state.records.first { $0.owner == owner.id && $0.piece.id == id }
    }

    private func newRecord(_ piece: ManagedConfigPiece, _ w: Work, written: String, hash: String) -> ManagedConfigRecord {
        ManagedConfigRecord(owner: owner.id, piece: piece, target: w.target, path: w.url.path, written: written, hash: hash,
                            version: owner.version, appliedAt: now, sourceDir: owner.extensionDir?.path)
    }

    // MARK: apply / repair

    mutating func apply(_ piece: ManagedConfigPiece, repair: Bool) {
        do throws(ManagedConfigRefusalReason) {
            guard ManagedConfigPaths.isValidID(piece.id) else { throw ManagedConfigRefusalReason.invalidPiece("id must be [A-Za-z0-9._-]") }
            let resolved = try ManagedConfigPaths.resolve(piece.target, kind: piece.kind, owner: owner, roots: roots).get()
            // #1918: the piece's target changed (a kit's shell-path block, zsh -> fish): the old one leaves its file in this
            // same plan, then the piece is written fresh. relocate below is for the same target behind a new symlink only.
            // On a move the actions hold this id twice (remove, then write) and pieceFiles names only the new file: harmless, a replan recomputes both.
            if let r = record(piece.id), r.target != piece.target {
                remove(r)
                guard record(piece.id) == nil else { return } // the old one could not be removed: remove() refused it
            }
            var movedFrom: String?
            if let r = record(piece.id) { movedFrom = relocate(from: r.path, to: resolved.url) }
            let existing = record(piece.id)
            var w = try work(resolved.url, target: resolved.display, backupRel: resolved.backupRel, kitDir: resolved.kitDir, kind: piece.kind)
            if let movedFrom { w.movedFrom = movedFrom }
            let action: ManagedConfigPieceAction.Kind
            switch piece.kind {
            case .block: action = try applyBlock(piece, existing, repair, &w)
            case .json: action = try applyJSON(piece, existing, repair, &w)
            case .seed: action = try applySeed(piece, existing, repair, &w)
            }
            works[w.url.path] = w
            pieceFiles[piece.id] = w.url.path
            actions.append(.init(id: piece.id, action: action))
        } catch {
            refusals.append(.init(pieceID: piece.id, target: piece.target, reason: error))
        }
    }

    private mutating func applyBlock(_ piece: ManagedConfigPiece, _ existing: ManagedConfigRecord?, _ repair: Bool, _ w: inout Work) throws(ManagedConfigRefusalReason) -> ManagedConfigPieceAction.Kind {
        guard let body = piece.text, ManagedTextBlock.bodyIsValid(body) else { throw .invalidPiece("a block needs text without prosper markers") }
        guard let syntax = ManagedTextBlock.syntax(for: w.url) else {
            throw .wrongKind("blocks go in .md, .markdown, .sh, .bash, .zsh, .fish, .conf, .toml, .yaml or .yml files, or .zshrc, .bashrc, .bash_profile, .bash_login or .profile")
        }
        let block = ManagedTextBlock.render(owner: owner.id, piece: piece.id, version: owner.version, body: body, syntax: syntax)
        let record = newRecord(piece, w, written: block, hash: OrderedJSON.sha256(Array(block.utf8)))
        switch ManagedTextBlock.find(owner: owner.id, piece: piece.id, in: w.text) {
        case .corrupt(let lines):
            throw .brokenMarkers(lines: lines)
        case .present(let b, let e):
            let onDisk = ManagedTextBlock.bytes(of: w.text, begin: b, end: e)
            if onDisk.elementsEqual(block.utf8) { // A-INFO-3, #1226: the file's bytes, not a String
                if existing == nil { upsert(&w, record); return .adopt }
                return .noop
            }
            // F1 (QA #723): with no record, only the byte-equal block is ours; anything else is an edit.
            let edited = !(existing?.written ?? block).utf8.elementsEqual(onDisk)
            if edited, !repair { throw .drifted }
            if edited { driftNote(&w, piece.id, "Repair replaces") }
            step(&w, ManagedTextBlock.replacing(begin: b, end: e, with: block, in: w.text))
            upsert(&w, record)
            notes(&w)
            return .update
        case .absent:
            if existing != nil, !repair { throw .missing }
            step(&w, ManagedTextBlock.inserting(block, position: piece.position, into: w.text))
            upsert(&w, record)
            notes(&w)
            return existing == nil ? .insert : .update
        }
    }

    private mutating func applySeed(_ piece: ManagedConfigPiece, _ existing: ManagedConfigRecord?, _ repair: Bool, _ w: inout Work) throws(ManagedConfigRefusalReason) -> ManagedConfigPieceAction.Kind {
        let content: String
        if let text = piece.text { content = text } else {
            switch ManagedConfigPaths.readSource(piece.source ?? "", owner: owner) {
            case .failure(let r): throw r
            case .success(let s): content = s
            }
        }
        // Create-if-missing, never overwrite: a file already there is the user's, and is not recorded.
        if w.base != nil { return .noop }
        if existing != nil, !repair { throw .missing }
        step(&w, Array(content.utf8))
        upsert(&w, newRecord(piece, w, written: content, hash: OrderedJSON.sha256(Array(content.utf8))))
        return existing == nil ? .insert : .update
    }

    /// Lost state (spec 2.5 step 4 for JSON, which has no markers): with no record, an `append`
    /// element or a `set` slot deep-equal to the piece's value is ADOPTED: recorded, nothing written.
    /// This covers a crash between the rename and the state save, a wiped Application Support while
    /// ~/.claude came back from dotfiles, and a hand-deleted state.json. Known cost: a user who typed
    /// the byte-identical value by hand loses it on Remove.
    private mutating func applyJSON(_ piece: ManagedConfigPiece, _ existing: ManagedConfigRecord?, _ repair: Bool, _ w: inout Work) throws(ManagedConfigRefusalReason) -> ManagedConfigPieceAction.Kind {
        guard let path = piece.path, let op = piece.op, let valueText = piece.value else {
            throw .invalidPiece("a json piece needs path, op and value")
        }
        if let r = ManagedConfigPlanner.jsonRule(path, op, kit: owner.isKit) { throw r }
        guard let value = try? OrderedJSON(valueText).root.value else { throw .invalidPiece("value is not JSON") }
        let doc: OrderedJSON
        do { doc = try OrderedJSON(bytes: w.text) } catch { throw .corrupt("\(w.target) does not parse: \(error)") }
        let name = path.joined(separator: ".")
        let hash = OrderedJSON.hash(value)
        let node = doc.node(at: path)
        switch op {
        case .append:
            if !ManagedConfigPlanner.isCommandHookGroup(value) {
                throw .invalidPiece("\(name) takes only {matcher?: string, hooks: [{type: \"command\", command: string, timeout?: number}]}, no other key")
            }
            var elements: [OrderedJSON.Node] = []
            if let node {
                guard case .array(let els) = node.value else { throw .corrupt("\(name) is not an array") }
                elements = els
            }
            let old = existing.flatMap { r in elements.lastIndex { OrderedJSON.hash($0.value) == r.hash } }
            // deep-equal elements other records already hold are theirs, not adoptable
            let held = state.records.filter { $0.path == w.url.path && $0.piece.path == path && $0.piece.op == .append && $0.hash == hash }.count
            if let existing {
                if old != nil, existing.hash == hash { return .noop }
                if old == nil, !repair { throw .missing }
            } else if elements.filter({ OrderedJSON.hash($0.value) == hash }).count > held {
                adoptContainers(path, sole: elements.allSatisfy { OrderedJSON.hash($0.value) == hash }, doc, &w)
                upsert(&w, newRecord(piece, w, written: OrderedJSON.canonical(value), hash: hash))
                return .adopt
            }
            var current = doc
            if let old {
                step(&w, doc.removingElement(old, fromArrayAt: path))
                current = (try? OrderedJSON(bytes: w.text)) ?? doc
            }
            if current.node(at: path) != nil {
                step(&w, current.appendingElement(value, toArrayAt: path))
            } else {
                try insert(.array([.init(value: value, range: 0..<0)]), at: path, leafIsContainer: true, &w)
            }
            upsert(&w, newRecord(piece, w, written: OrderedJSON.canonical(value), hash: hash))
            hookNotes(&w, event: path[1], value)
            return existing == nil ? .insert : .update

        case .union:
            var strings: [String] = []
            switch value {
            case .string(let s): strings = [s]
            case .array(let els):
                for e in els {
                    guard case .string(let s) = e.value else { throw .invalidPiece("union values are strings") }
                    if !strings.containsBytes(s) { strings.append(s) }
                }
            default: throw .invalidPiece("union values are strings")
            }
            var present: [String] = []
            if let node {
                guard case .array(let els) = node.value else { throw .corrupt("\(name) is not an array") }
                present = els.compactMap { if case .string(let s) = $0.value { return s } else { return nil } }
            }
            // union adopts nothing, lost state included: a string already present is the user's and is
            // never claimed, so Remove leaves it. A-INFO-3: "present" is by bytes (containsBytes).
            let others = claims(on: w.url.path, path: path, except: existing)
            if let existing, !repair, existing.claimed.contains(where: { !present.containsBytes($0) }) { throw .missing }
            let toAdd = strings.filter { !present.containsBytes($0) }
            let toDrop = (existing?.claimed ?? []).filter { !strings.containsBytes($0) && !others.containsBytes($0) && present.containsBytes($0) }
            let claimed = strings.filter { toAdd.containsBytes($0) || others.containsBytes($0) || (existing?.claimed.containsBytes($0) ?? false) }
            for s in toDrop { removeLastString(s, at: path, &w) }
            if !toAdd.isEmpty {
                if let doc = try? OrderedJSON(bytes: w.text), doc.node(at: path) != nil {
                    for s in toAdd { step(&w, ((try? OrderedJSON(bytes: w.text)) ?? doc).appendingElement(.string(s), toArrayAt: path)) }
                } else {
                    try insert(.array(toAdd.map { .init(value: .string($0), range: 0..<0) }), at: path, leafIsContainer: true, &w)
                }
            }
            let record = newRecord(piece, w, written: OrderedJSON.canonical(value), hash: hash)
            var withClaims = record
            withClaims.claimed = claimed
            if toAdd.isEmpty, toDrop.isEmpty {
                if existing?.claimed != claimed || existing?.hash != hash { upsert(&w, withClaims) }
                return .noop
            }
            upsert(&w, withClaims)
            return existing == nil ? .insert : .update

        case .set:
            // #1312: only a command status line plans, so the sheet's note (and its count) never misses one.
            if path == ["statusLine"], !ManagedConfigPlanner.isCommandStatusLine(value) {
                throw .invalidPiece("\(name) takes only {type: \"command\", command: string, padding?: number}, no other key")
            }
            // jsonRule let only statusLine, bypassPath and an allowlisted env slot through
            var text: String?
            if case .string(let s) = value { text = s }
            if path == ManagedConfigPlanner.bypassPath, text != "disable" { throw .invalidPiece("\(name) takes only the string \"disable\"") }
            if path.first == "env", text == nil { throw .invalidPiece("\(name) takes only a string") }
            if let other = state.records.first(where: { $0.path == w.url.path && $0.piece.path == path && $0.piece.op == .set && $0.owner != owner.id }) {
                throw .conflict(owner: other.owner)
            }
            // A-INFO-11: one slot, one piece; a second `set` would record the first as its "previous".
            if let twin = state.records.first(where: { $0.path == w.url.path && $0.piece.path == path && $0.piece.op == .set && $0.piece.id != piece.id }) {
                throw .invalidPiece("pieces \(twin.piece.id) and \(piece.id) both set \(name)")
            }
            let currentIsOurs = existing.map { r in node.map { OrderedJSON.hash($0.value) == r.hash } ?? false } ?? false
            var record = newRecord(piece, w, written: OrderedJSON.canonical(value), hash: hash)
            if existing == nil, let node, OrderedJSON.hash(node.value) == hash {
                upsert(&w, record) // adopted: hadPrevious stays false, so Remove deletes the member
                return .adopt
            }
            if let existing {
                if currentIsOurs, existing.hash == hash { return .noop }
                if !currentIsOurs, !repair { throw node == nil ? .missing : .replaced }
                record.hadPrevious = existing.hadPrevious
                record.previous = existing.previous
            } else {
                record.hadPrevious = node != nil
                record.previous = node.map { doc.raw($0) }
            }
            if let node {
                if OrderedJSON.hash(node.value) != hash {
                    if step(&w, doc.replacingValue(at: path, with: value)), !currentIsOurs {
                        w.hidden[w.steps.count - 1] = .removed // the user's value goes to the backup
                    }
                }
            } else {
                try insert(value, at: path, leafIsContainer: false, &w)
            }
            upsert(&w, record)
            setNote(&w, path, value)
            return existing == nil ? .insert : .update
        }
    }

    /// Creates `path` (and any missing parent objects) holding `leaf`. Records every container it
    /// made, so a removal drops them only when Prosper made them and they are empty again.
    private func insert(_ leaf: OrderedJSON.Value, at path: [String], leafIsContainer: Bool, _ w: inout Work) throws(ManagedConfigRefusalReason) {
        guard let doc = try? OrderedJSON(bytes: w.text) else { throw .corrupt("\(w.target) does not parse") }
        var depth = 0
        while depth < path.count - 1, let n = doc.node(at: Array(path[...depth])) {
            guard case .object = n.value else { throw .corrupt("\(path[...depth].joined(separator: ".")) is not an object") }
            depth += 1
        }
        guard case .object = doc.node(at: Array(path[..<depth]))?.value else { throw .corrupt("\(w.target) is not a JSON object") }
        var value = leaf
        for key in path[(depth + 1)...].reversed() {
            value = .object([.init(key: key, start: 0, value: .init(value: value, range: 0..<0))])
        }
        step(&w, doc.insertingMember(path[depth], value: value, intoObjectAt: Array(path[..<depth])))
        let lastContainer = leafIsContainer ? path.count : path.count - 1
        if depth < lastContainer {
            for k in (depth + 1)...lastContainer where !w.created.contains(Array(path[..<k])) { w.created.append(Array(path[..<k])) }
        }
    }

    /// Adoption after lost state: a container holding nothing but copies of the adopted element is treated as
    /// Prosper's (a fresh apply would have made it), and so is a parent whose members all are.
    private func adoptContainers(_ path: [String], sole: Bool, _ doc: OrderedJSON, _ w: inout Work) {
        guard sole else { return }
        var c = path
        while !c.isEmpty {
            if !w.created.contains(c) { w.created.append(c) }
            c.removeLast()
            guard !c.isEmpty, case .object(let m)? = doc.node(at: c)?.value, m.allSatisfy({ w.created.contains(c + [$0.key]) }) else { return }
        }
    }

    /// An array, not a Set: a Set<String> merges NFC and NFD forms (A-INFO-3).
    private func claims(on file: String, path: [String], except: ManagedConfigRecord?) -> [String] {
        state.records.filter { $0.path == file && $0.piece.path == path && $0.piece.op == .union && $0 != except }.flatMap(\.claimed)
    }

    private func removeLastString(_ s: String, at path: [String], _ w: inout Work) {
        guard let doc = try? OrderedJSON(bytes: w.text), case .array(let els)? = doc.node(at: path)?.value,
              let i = els.lastIndex(where: { if case .string(let x) = $0.value { return x.utf8.elementsEqual(s.utf8) } else { return false } }) else { return }
        step(&w, doc.removingElement(i, fromArrayAt: path))
    }

    /// Drops containers Prosper created that are empty again, deepest first.
    private func prune(_ w: inout Work) {
        for c in w.created.sorted(by: { $0.count > $1.count }) {
            guard let doc = try? OrderedJSON(bytes: w.text) else { return }
            guard let n = doc.node(at: c) else { w.created.removeAll { $0 == c }; continue }
            let empty: Bool
            switch n.value {
            case .object(let m): empty = m.isEmpty
            case .array(let a): empty = a.isEmpty
            default: empty = false
            }
            if empty {
                step(&w, doc.removingMember(at: c))
                w.created.removeAll { $0 == c }
            }
        }
    }

    // MARK: remove

    mutating func remove(_ r: ManagedConfigRecord) {
        func refuse(_ reason: ManagedConfigRefusalReason) { refusals.append(.init(pieceID: r.piece.id, target: r.target, reason: reason)) }
        // The file the target resolves to now, by the same checks as apply; never the recorded path blindly.
        let resolved: ManagedConfigResolvedTarget
        switch ManagedConfigPaths.resolve(r.target, kind: r.piece.kind, owner: owner, roots: roots) {
        case .failure(let reason): return refuse(reason)
        case .success(let t): resolved = t
        }
        let url = resolved.url // live target
        let movedFrom = relocate(from: r.path, to: url)
        var dir = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.path), dir.path != "/" { dir = dir.deletingLastPathComponent() }
        if access(dir.path, W_OK) != 0 || (FileManager.default.fileExists(atPath: url.path) && access(url.path, W_OK) != 0) {
            return refuse(.unwritable("read-only file or directory"))
        }
        var w: Work
        do throws(ManagedConfigRefusalReason) {
            w = try work(url, target: r.target, backupRel: resolved.backupRel, kitDir: nil, kind: r.piece.kind)
        } catch { return refuse(error) }
        if let movedFrom { w.movedFrom = movedFrom }
        var action: ManagedConfigPieceAction.Kind = .forget
        switch r.piece.kind {
        case .block:
            switch ManagedTextBlock.find(owner: r.owner, piece: r.piece.id, in: w.text) {
            case .corrupt(let lines):
                let reason = ManagedConfigRefusalReason.brokenMarkers(lines: lines)
                guard forgetBroken else { return refuse(reason) }
                // #1244: no step: the file keeps every byte; drop() below takes the record (action stays .forget)
                w.leftAsItIs = true
                forgetNote(&w, r.piece.id, reason)
            case .present(let b, let e):
                // A-INFO-10: an edited block is drift here too; Remove asks (spec 2.5) and the sheet names it
                if !ManagedTextBlock.bytes(of: w.text, begin: b, end: e).elementsEqual(r.written.utf8) {
                    driftNote(&w, r.piece.id, "removing it deletes")
                }
                step(&w, ManagedTextBlock.removing(begin: b, end: e, from: w.text))
                action = .remove
            case .absent:
                break
            }
        case .seed:
            if let base = w.base {
                if base == Array(r.written.utf8) { step(&w, []); action = .remove } else { action = .keep }
            }
        case .json:
            guard let doc = try? OrderedJSON(bytes: w.text) else { return refuse(.corrupt("\(r.target) does not parse")) }
            let path = r.piece.path ?? []
            switch r.piece.op {
            case .append?:
                if case .array(let els)? = doc.node(at: path)?.value,
                   let i = els.lastIndex(where: { OrderedJSON.hash($0.value) == r.hash }) {
                    step(&w, doc.removingElement(i, fromArrayAt: path))
                    action = .remove
                }
            case .union?:
                let others = claims(on: w.url.path, path: path, except: state.records.first { $0.owner == r.owner && $0.piece.id == r.piece.id })
                let before = w.text
                for s in r.claimed where !others.containsBytes(s) { removeLastString(s, at: path, &w) }
                if w.text != before { action = .remove }
            case .set?:
                if let n = doc.node(at: path) {
                    if OrderedJSON.hash(n.value) == r.hash {
                        let restored = r.hadPrevious ? doc.replacingValue(at: path, withRaw: r.previous ?? "null") : doc.removingMember(at: path)
                        if step(&w, restored), r.hadPrevious { w.hidden[w.steps.count - 1] = .added }
                        action = .remove
                    } else {
                        action = .keep // replaced by hand: left as it is
                    }
                }
            case nil:
                break
            }
            prune(&w)
        }
        drop(&w, r)
        works[w.url.path] = w
        pieceFiles[r.piece.id] = w.url.path
        actions.append(.init(id: r.piece.id, action: action))
    }

    // MARK: finish

    /// When the last piece leaves a file, a file Prosper created goes away and a whitespace-only
    /// original comes back, so the result is byte-identical to the pre-apply file.
    mutating func finish() {
        for path in order {
            guard var w = works[path], !state.records.contains(where: { $0.path == path }) else { continue }
            let skeleton = ManagedConfigPlanner.skeleton(OrderedJSON.newline(of: w.text))
            let empty = w.json ? w.text == skeleton : w.text.isEmpty
            if empty, !w.existed { w.deleteFile = true }
            if w.json, empty, let initial = w.initial { w.text = Array(initial.utf8) }
            works[path] = w
        }
    }

    // MARK: consent notes

    private func notes(_ w: inout Work) {
        guard w.target.hasPrefix("claude:") else { return }
        let note = "Read by new Claude Code sessions and after /compact."
        if !w.notes.contains(note) { w.notes.append(note) }
    }

    /// A-INFO-10 / A-INFO-1: the sheet says when a block it deletes or replaces holds hand edits.
    /// Piece id only, never the text (errata C11). Every write of an existing file backs it up first.
    private func driftNote(_ w: inout Work, _ id: String, _ verb: String) {
        let note = "The \(id) block was edited by hand: \(verb) those edits too. A copy of the file as it is now goes to the backups, "
            + "which keep the copies from Prosper's last \(ManagedConfig.preWriteBackupsKept) writes to this file."
        if !w.notes.contains(note) { w.notes.append(note) }
    }

    /// #1244: what an uninstall over broken markers does, said before it happens. Piece id and line numbers only (C11).
    private func forgetNote(_ w: inout Work, _ id: String, _ reason: ManagedConfigRefusalReason) {
        guard case .brokenMarkers(let lines) = reason else { return }
        let note = "The \(id) block's prosper marker lines are broken (line(s) \(lines.map(String.init).joined(separator: ", "))), so Prosper "
            + "cannot tell where it ends: its text stays in this file exactly as it is, and Prosper forgets the block. "
            + "Delete that text yourself if you no longer want it."
        if !w.notes.contains(note) { w.notes.append(note) }
    }

    private func liveNote(_ w: inout Work) {
        let note = "Applies to open Claude Code sessions immediately."
        if !w.notes.contains(note) { w.notes.append(note) }
    }

    private func string(_ v: OrderedJSON.Value?, _ key: String) -> String? {
        guard case .object(let m)? = v, let n = m.first(where: { $0.key == key }), case .string(let s) = n.value.value else { return nil }
        return s
    }

    private func hookNotes(_ w: inout Work, event: String, _ group: OrderedJSON.Value) {
        liveNote(&w)
        let matcher = string(group, "matcher").map { "`\($0)`" } ?? "every match"
        guard case .object(let m) = group, let hooks = m.first(where: { $0.key == "hooks" }), case .array(let list) = hooks.value.value else { return }
        for h in list {
            if let command = string(h.value, "command") {
                w.notes.append("Claude Code will run `\(command)` on `\(event)` (\(matcher)) in every session.")
            }
        }
    }

    /// OQ-193: an env key and its value, and the bypass switch, are named on the sheet as well as in the diff.
    private func setNote(_ w: inout Work, _ path: [String], _ value: OrderedJSON.Value) {
        liveNote(&w)
        if let command = string(value, "command") { w.notes.append("Claude Code will run `\(command)` as the status line in every session.") }
        guard case .string(let s) = value, let key = path.last else { return }
        if path.first == "env" {
            w.notes.append("Claude Code sessions get the environment variable \(key) = \(OrderedJSON.quote(s)).")
            // n52: the two keys that change behaviour
            if let line = ManagedConfigPlanner.envWarning(key, s) { w.notes.append(line) }
        }
        if path == ManagedConfigPlanner.bypassPath { w.notes.append("Claude Code's bypass permissions mode is switched off.") }
    }
}

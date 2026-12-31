import ProsperExtensions
import AppKit
import ProsperControl
import ProsperEngineKernel
import Foundation
import ProsperExtensionKit

/// #1811: extensions.list / enable / disable and themes.list / set. Enable and disable call the same
/// `ExtensionRegistry.setEnabled` the Extensions pane toggle does, and refuse an untrusted extension as the pane's
/// greyed toggle does (Trust stays a person's click). themes.set is settings.set's "theme" write
/// (`ControlSettings.apply`), so both commands share one ThemeStore path and one undo. Built per call: no observers.
@MainActor
enum ControlExtensions {
    /// Seam: the running app's registry; rows put a fake one here.
    static var registry: () -> ExtensionRegistry? = { (NSApp?.delegate as? AppDelegate)?.extensionRegistry }

    static func loaded() throws -> ExtensionRegistry {
        guard let r = registry() else { throw ControlError("extensions are not loaded yet") }
        return r
    }

    static func row(_ r: ExtensionRecord) -> ControlJSON {
        let meta = r.manifest.extension
        return .object([
            "id": .string(r.id), "title": .string(ExtensionRowText.title(meta.title, id: r.id)),
            "version": .string(OutsideText.shown(meta.version, max: ExtensionRowText.versionMax)),
            "enabled": .bool(r.enabled), "trusted": .bool(r.trusted), "builtIn": .bool(r.isSystem),
            "commands": .number(Double(r.manifest.contributes?.commands?.count ?? 0)),
        ])
    }

    /// #3210: neither listed here nor turned on or off from here: they give Prosper what no agent may ask for.
    static let personOnly: Set<String> = [ProcessLabGate.id]

    static func setEnabled(_ on: Bool, args: [String: ControlJSON]) throws -> ControlChange {
        guard case .string(let id)? = args["id"] else { throw ControlError("missing argument 'id'") }
        let reg = try loaded()
        guard !personOnly.contains(id) else { throw ControlError("only a person can turn this extension on or off, in Settings > Extensions") }
        guard let record = reg.record(id: id) else { throw ControlError("unknown extension '\(OutsideText.shown(id, max: 80))' (extensions.list lists them)") }
        guard record.trusted else {
            throw ControlError("\(OutsideText.shown(id, max: 80)) needs a trust approval: a person reviews it and clicks Trust in Settings > Extensions")
        }
        let title = ExtensionRowText.title(record.manifest.extension.title, id: id)
        // setEnabled is not a no-op (it drops the async runtime and rebuilds routes), and the pane never calls it
        // with the current value; .change always logs, so a same-state call is refused instead.
        guard record.enabled != on else { throw ControlError("\(title) is already \(on ? "on" : "off")") }
        let was = record.enabled
        try reg.setEnabled(on, id: id)
        return ControlChange(summary: "\(title) \(on ? "on" : "off")", result: row(record), verb: on ? "turned on" : "turned off", object: title) {
            // The extension may be gone by the time Undo is clicked: nothing left to flip back.
            do { try reg.setEnabled(was, id: id) } catch { ControlChange.undoRefused() }
        }
    }

    /// #1869: extensions.update's deadline, as kits.install's (ControlCLI gives up at 70 s).
    static var updateDeadline: Double = 60
    static let updateLate = "extensions.update ran past its deadline and stopped before the next extension; an update already "
        + "installing finished (each swaps its folder whole). extensions.list shows the versions now"

    /// One reply row. Every text is outside data (the manifest's and the listing's versions, an error's text): cleaned.
    static func updateRow(_ r: ExtensionRegistry.UpdateResult, _ reg: ExtensionRegistry) -> ControlJSON {
        var o: [String: ControlJSON] = [
            "id": .string(OutsideText.shown(r.id, max: 80)), "outcome": .string(r.outcome.rawValue),
            "from": .string(OutsideText.shown(r.from, max: ExtensionRowText.versionMax)),
        ]
        if let to = r.to { o["to"] = .string(OutsideText.shown(to, max: ExtensionRowText.versionMax)) }
        if let why = r.reason { o["reason"] = .string(OutsideText.shown(why, max: 400)) }
        if r.outcome == .updated, reg.record(id: r.id)?.manifest.contributes?.kit != nil {
            o["note"] = .string("an agent kit: its applied files stay at the old version until kits.apply (kits.list shows updateAvailable)")
        }
        return .object(o)
    }

    /// #1869: the Check for Updates button's check (force: no 24 h wait), quiet: an update that adds a permission is held
    /// as the daily check holds it, never asked. `id`: that extension only (a user one with an update source).
    static func update(_ args: [String: ControlJSON]) async throws -> ControlChange {
        let reg = try loaded()
        let only: String? = try args["id"].map { v in
            guard case .string(let id) = v else { throw ControlError("argument 'id' must be a string") }
            let name = OutsideText.shown(id, max: 80)
            guard let rec = reg.record(id: id) else { throw ControlError("unknown extension '\(name)' (extensions.list lists them)") }
            guard !rec.isSystem else { throw ControlError("\(name) is built in: it updates with Prosper, not here") }
            guard rec.manifest.extension.updateURL != nil else { throw ControlError("\(name) has no update source (no update_url)") }
            return id
        }
        let got = try await ControlSessionsRead.within(updateDeadline, "extensions.update", late: updateLate) { @MainActor in
            let results = await reg.checkForUpdates(force: true, quiet: true, only: only)
            return .success(.array(results.map { updateRow($0, reg) }))
        }
        guard case .array(let rows) = got else { throw ControlError("extensions.update: no reply") }
        let outcomes = rows.compactMap { row -> ControlJSON? in if case .object(let r) = row { return r["outcome"] } else { return nil } }
        let count = { (o: String) in outcomes.filter { $0 == .string(o) }.count }
        let summary = "checked \(rows.count): \(count("updated")) updated, \(count("held")) held, \(count("failed")) failed (no Undo: an update is a reinstall)"
        return ControlChange(summary: summary, result: .object(["results": got]), verb: "checked for updates", object: "Extensions",
                             note: "\(count("updated")) updated, \(count("held")) held, \(count("failed")) failed, no Undo")
    }

    /// #1903 seams for extensions.publish (rows: fakes; never the network, never the stored session).
    static let liveVersion: @Sendable (String) async -> String? = { await MarketClient.publishedVersion(id: $0) }
    static var fetchVersion = liveVersion
    static let marketUpload: @Sendable (MarketClient.PublishManifest, String, String, MarketClient.Preview?) async throws -> Void
        = { try await MarketClient.publish(manifest: $0, blobBase64: $1, kind: $2, preview: $3) }
    static var publishCall = marketUpload
    /// What MarketClient.publish needs before it sends: the person's stored session.
    static let storedSession: () -> Bool = { SupporterStore.load()?.session != nil }
    static var signedIn = storedSession
    /// Where a kit's packed blob is unpacked for its listing (the row's workRoot); rows pass a tempDir.
    static var publishWorkRoot: URL = FileManager.default.temporaryDirectory

    /// #1903: the row's Publish (ExtensionRow.offers, publishPlan, then the confirmation's ExtensionRow.upload) for a trusted
    /// user extension or kit whose local version is not live yet, as the person's own signed-in account. No undo.
    static func publish(_ args: [String: ControlJSON]) async throws -> ControlChange {
        let id = try ControlSessions.required(args, "id")
        let reg = try loaded(), name = OutsideText.shown(id, max: 80)
        guard let rec = reg.record(id: id), let dir = reg.directory(id: id) else {
            throw ControlError("unknown extension '\(name)' (extensions.list lists them)")
        }
        // ExtensionRow.offers, one refusal per reason
        guard !rec.isSystem else { throw ControlError("\(name) is built in: it ships with Prosper and is not published") }
        guard rec.trusted else {
            throw ControlError("\(name) needs a trust approval: a person reviews it and clicks Trust in Settings > Extensions")
        }
        guard signedIn() else { throw ControlError(MarketClient.MarketError.notSignedIn.errorDescription ?? "not signed in") }
        let version = rec.manifest.extension.version, shownVersion = OutsideText.shown(version, max: ExtensionRowText.versionMax)
        let live = await fetchVersion(id)
        guard PublishActions.ahead(live, version) != false else {
            throw ControlError("\(name) \(shownVersion) is not newer than the live Marketplace version "
                               + OutsideText.shown(live ?? "", max: ExtensionRowText.versionMax) + ": raise its version to publish")
        }
        let plan = await Task.detached { RemoteInstaller.publishPlan(dir) }.value
        if let why = plan.refusal ?? plan.uploadRefusal(rec.manifest) { throw ControlError(OutsideText.shown(why, max: 600)) }
        // the switch again after the awaits, before the upload (checked first in ControlRegistry.reply)
        guard EngineSettings.current.agentControlEnabled else { throw ControlError(ControlChanges.offError) }
        do {
            try await ExtensionRow.upload(rec.manifest, dir: dir, plan: plan, workRoot: publishWorkRoot, publishCall: publishCall)
        } catch {
            throw ControlError("not published: " + OutsideText.shown((error as? LocalizedError)?.errorDescription ?? String(describing: error), max: 600))
        }
        let title = ExtensionRowText.title(rec.manifest.extension.title, id: id)
        let members = plan.members.map { ControlJSON.string(OutsideText.shown(String($0.dropFirst(2)), max: 400)) }
        return ControlChange(summary: "\(title) \(shownVersion), \(members.count) file\(members.count == 1 ? "" : "s") (no Undo: a published version stays live)",
                             result: .object(["id": .string(id), "version": .string(shownVersion), "members": .array(members)]),
                             verb: "published to the Marketplace", object: "\(title) \(shownVersion)",
                             note: "No Undo: a published version stays live")
    }

    // MARK: - #2624 grants and audit

    /// Seams: the app's grant store and audit log; rows put their own here.
    static var grantStore: () -> ExtensionGrantStore = { .shared }
    static var auditLog: () -> ExtensionAuditLog = { .shared }
    static let auditDefaultLimit = 100

    /// #2658: what extensions.grants and extensions.revoke act on: an installed record, whose grant set is the union with
    /// its added app's manifest (ExtensionRegistry.grantHolder(for:)), or a native-only record (an added app with no Lua
    /// part, ExtensionRegistry.nativeOnlyRecords).
    struct GrantSubject {
        let id: String
        let title: String
        let trusted: Bool
        let isSystem: Bool
        let holder: GrantHolder
    }

    static func subject(_ args: [String: ControlJSON]) throws -> GrantSubject {
        let id = try ControlSessions.required(args, "id"), reg = try loaded()
        if let rec = reg.record(id: id) {
            return GrantSubject(id: rec.id, title: ExtensionRowText.title(rec.manifest.extension.title, id: rec.id),
                                trusted: rec.trusted, isSystem: rec.isSystem, holder: reg.grantHolder(for: rec))
        }
        if let n = reg.nativeOnlyRecords().first(where: { $0.id == id }) {
            return GrantSubject(id: n.id, title: ExtensionRowText.title(n.native.title, id: n.id), trusted: n.native.trusted,
                                isSystem: false, holder: n.holder)
        }
        throw ControlError("unknown extension '\(OutsideText.shown(id, max: 80))' (extensions.list lists them)")
    }

    /// #2658: an Undo restores only while the record (installed or native-only) is still there and trusted.
    static func subjectTrusted(_ reg: ExtensionRegistry, _ id: String) -> Bool {
        if let rec = reg.record(id: id) { return rec.trusted }
        return reg.nativeOnlyRecords().first { $0.id == id }?.native.trusted ?? false
    }

    /// extensions.list: every installed record, then (#2658) every native-only record with `native: true`.
    static func rows(_ reg: ExtensionRegistry) -> [ControlJSON] {
        reg.records.filter { !personOnly.contains($0.id) }.map { row($0) } + reg.nativeOnlyRecords().map { n in
            .object([
                "id": .string(n.id), "title": .string(ExtensionRowText.title(n.native.title, id: n.id)),
                "version": .string(""), "enabled": .bool(n.native.trusted), "trusted": .bool(n.native.trusted),
                "builtIn": .bool(false), "commands": .number(0), "native": .bool(true),
            ])
        }
    }

    private static func scopeJSON(_ s: GrantScope) -> ControlJSON {
        .object(["kind": .string(s.kindName), "values": .array(s.values.map { .string(OutsideText.shown($0, max: 80)) })])
    }

    /// extensions.grants{id}: the record's trust, what it requests, and one row per requested or stored grant:
    /// {grant, kind, requested, granted (what the record holds now, every session), scope, answer (action grants)}.
    static func grants(_ args: [String: ControlJSON]) throws -> ControlJSON {
        let rec = try subject(args), store = grantStore(), holder = rec.holder
        let stored = store.storedGrants(rec.id).compactMap { Grant(rawValue: $0) }
        let shown = Grant.allCases.filter { holder.requested.contains($0) || stored.contains($0) }
        return .object([
            "id": .string(rec.id), "trusted": .bool(rec.trusted), "builtIn": .bool(rec.isSystem),
            "requested": .array(holder.requested.map { .string($0.rawValue) }),
            "grants": .array(shown.map { g in
                let e = store.entry(rec.id, g)
                var o: [String: ControlJSON] = [
                    "grant": .string(g.rawValue), "kind": .string(g.kind.rawValue),
                    "requested": .bool(holder.requested.contains(g)),
                    "granted": .bool(store.isGranted(holder, g)),
                    "scope": scopeJSON(rec.isSystem ? .all : store.scope(rec.id, g)),
                ]
                if g.isAction { o["answer"] = e?.answer.map { .string($0 ? "allowed" : "refused") } ?? .null }
                return .object(o)
            }),
            // #2632: the resident helper's state (null: Prosper has not run or tried one for it since launch)
            "helper": helperState(rec.id).map { helperJSON($0.state, now: $0.now) } ?? .null,
        ])
    }

    /// #2632 seam: the app's helper supervisor's state of `id` and its clock; rows put a fake here.
    static var helperState: (String) -> (state: ExtensionHelperSupervisor.State, now: TimeInterval)? = { id in
        guard ExtensionHelperSupervisor.sharedStarted, let s = ExtensionHelperSupervisor.shared.state(id) else { return nil }
        return (s, ExtensionHelperSupervisor.shared.now)
    }

    /// #2632: {state: running, pid, path} | {state: backingOff, attempt, nextAttemptIn (seconds)} | {state: stopped,
    /// reason (exit N, signal N, revoke, disable, untrust, uninstall, quit, restart, refused: why)}.
    static func helperJSON(_ s: ExtensionHelperSupervisor.State, now: TimeInterval) -> ControlJSON {
        switch s {
        case let .running(pid, path):
            return .object(["state": .string("running"), "pid": .number(Double(pid)),
                            "path": .string(OutsideText.shown(path, max: 400))])
        case let .backingOff(attempt, at):
            let left = max(0, ((at - now) * 10).rounded() / 10)
            return .object(["state": .string("backingOff"), "attempt": .number(Double(attempt)),
                            "nextAttemptIn": .number(left)])
        case .stopped(let reason):
            return .object(["state": .string("stopped"), "reason": .string(OutsideText.shown(reason.text, max: 200))])
        }
    }

    /// extensions.revoke{id, grant}: takes one held grant away, as the Grants section's switch will. A built-in holds
    /// every grant by being built in (nothing to revoke); a grant not held is refused so the log never shows a no-op.
    /// Undo (a person's click) puts the entry back as it was, only while the extension is still installed and trusted
    /// and its grants were not dropped since (#2649, QA n3: an uninstall, untrust, forget, or an update that dropped
    /// entries); otherwise it restores nothing and says so in a notice.
    static func revoke(_ args: [String: ControlJSON], changes: ControlChanges) throws -> ControlChange {
        let rec = try subject(args), reg = try loaded()
        let name = try ControlSessions.required(args, "grant")
        guard let grant = Grant(rawValue: name) else {
            throw ControlError("unknown grant '\(OutsideText.shown(name, max: 64))' (one of: "
                               + Grant.allCases.map(\.rawValue).joined(separator: ", ") + ")")
        }
        let title = rec.title
        guard !rec.isSystem else { throw ControlError("\(title) is built in: it holds every grant and none can be revoked") }
        let store = grantStore()
        guard store.isGranted(rec.holder, grant) else { throw ControlError("\(title) does not hold \(grant.rawValue)") }
        let before = store.entry(rec.id, grant)
        store.revoke(rec.id, grant)
        let log = auditLog(), id = rec.id, generation = store.generation(rec.id)
        log.append(ext: id, grant: grant.rawValue, op: "revoke", outcome: "ok", detail: .reason("by an agent (ctl)"))
        return ControlChange(summary: "\(title): \(grant.rawValue) revoked", result: try grants(["id": .string(id)]),
                             verb: "revoked \(grant.rawValue)", object: title) {
            // #2649 (QA n3): the record may be gone, untrusted, or untrusted and trusted again since: a re-trust or
            // reinstall starts with no grant, so nothing is put back then.
            guard Self.subjectTrusted(reg, id),
                  store.restore(id, grant, before, ifGeneration: generation) else {
                ControlChange.undoRefused()
                changes.presentFailure(command: "extensions.revoke", title: "\(title): \(grant.rawValue) not restored",
                                       why: "it was uninstalled, untrusted or updated since the revoke", session: nil)
                return
            }
            log.append(ext: id, grant: grant.rawValue, op: "restore", outcome: "ok", detail: .reason("Undo of a ctl revoke"))
        }
    }

    /// extensions.audit{id?, limit?}: the audit log's last `limit` lines (default 100, 1...10,000), oldest first. A
    /// field the line does not carry (session, detail, dropped) is absent.
    static func audit(_ args: [String: ControlJSON]) throws -> ControlJSON {
        // The registry's validate has checked the types (id a string, limit a number) before this runs.
        var id: String?
        if case .string(let s)? = args["id"] { id = s }
        var limit = auditDefaultLimit
        if case .number(let n)? = args["limit"] {
            guard n.isFinite, n == n.rounded(), n >= 1, n <= Double(ExtensionAuditLog.defaultMaxLines) else {
                throw ControlError("argument 'limit' must be a whole number from 1 to \(ExtensionAuditLog.defaultMaxLines)")
            }
            limit = Int(n)
        }
        let lines = auditLog().read(ext: id, limit: limit).map { e -> ControlJSON in
            // The file is outside data once written (another process may edit it): every field is cleaned again.
            let c = ExtensionAuditLog.cut
            var o: [String: ControlJSON] = ["ts": .string(c(e.ts)), "ext": .string(c(e.ext)), "grant": .string(c(e.grant)),
                                            "op": .string(c(e.op)), "outcome": .string(c(e.outcome))]
            if let s = e.session { o["session"] = .string(c(s)) }
            if let d = e.detail { o["detail"] = .string(c(d)) }
            // #2661 (QA q1677 r3): a coalesced refused line's count. The log writes only counts of 1 or more, so an
            // edited line's 0 or less is left out like any other field it should not carry.
            if let n = e.dropped, n > 0 { o["dropped"] = .number(Double(n)) }
            return .object(o)
        }
        return .object(["entries": .array(lines)])
    }

    static func themes() -> ControlJSON {
        let store = ThemeStore.shared
        let reg = registry()
        return .object(["themes": .array(store.available.map { d -> ControlJSON in
            let builtIn = d.extensionID.map { reg?.record(id: $0)?.isSystem == true } ?? true
            return .object([
                "id": .string(d.id), "title": .string(d.title), "appearance": .string(d.appearance.rawValue),
                "builtIn": .bool(builtIn), "extension": d.extensionID.map { .string($0) } ?? .null,
                "current": .bool(d.id == store.activeID),
            ])
        })])
    }
}

extension ControlRegistry {
    /// #1811: the supervisor adds `ControlRegistry.registerExtensions(&r)` to `standard()` on landing.
    static func registerExtensions(_ r: inout ControlRegistry) {
        let id = ["id": ControlArg(type: "string", required: true, summary: "an id from extensions.list")]
        r.register(ControlCommand(name: "extensions.list",
                                  summary: "Every installed extension: id, title, version, enabled, trusted, builtIn, commands (count); an added app with no Lua part also carries native: true.",
                                  args: [:], mutates: false) { _, _ in
            .object(["extensions": .array(ControlExtensions.rows(try ControlExtensions.loaded()))])
        })
        r.register(.change(name: "extensions.enable", summary: "Turn an extension on, as its Settings toggle does. Untrusted ones are refused; Undo turns it back.",
                           args: id) { _, args in try ControlExtensions.setEnabled(true, args: args) })
        r.register(.change(name: "extensions.disable", summary: "Turn an extension off, as its Settings toggle does. Untrusted ones are refused; Undo turns it back.",
                           args: id) { _, args in try ControlExtensions.setEnabled(false, args: args) })
        r.register(ControlKits.change("extensions.update",
                                      "Check extensions for updates now, as Settings > Extensions > Check for Updates (no daily wait), and install them. An update that asks for a new permission is held for a person's review, never asked here. Reply: results [{id, from, to, outcome (updated, upToDate, held, failed), reason}]. An updated agent kit stays applied at its old version until kits.apply (kits.list shows updateAvailable). No Undo: an update is a reinstall.",
                                      ["id": ControlArg(type: "string", summary: "only this extension (an id from extensions.list); all updatable ones when absent")]) {
            try await ControlExtensions.update($0)
        })
        r.register(ControlKits.change("extensions.publish",
                                      "Publish an installed, trusted user extension or agent kit to the Marketplace at its local version, as its Publish button does, with the person's signed-in account. Refused when not signed in, when that version is already live, or when the folder can't be published. Reply: id, version, members (the packed files). No Undo: a published version stays live.",
                                      id) { try await ControlExtensions.publish($0) })
        // #2624: the grants model (docs/extension-api-v2.md section 6).
        r.register(ControlCommand(name: "extensions.grants",
                                  summary: "One extension's grants: id, trusted, builtIn, requested (the names its manifest asks for), and grants [{grant, kind (feed, action, passive, system), requested, granted (held now, every session; an untrusted extension holds none, a built-in holds all), scope {kind (all, groups, names), values}, answer (action grants: allowed, refused or null until the first use is answered)}], and helper (its resident helper: {state: running, pid, path} | {state: backingOff, attempt, nextAttemptIn} | {state: stopped, reason}; null when none was run since launch).",
                                  args: id, mutates: false) { _, args in try ControlExtensions.grants(args) })
        r.register(.change(name: "extensions.revoke",
                           summary: "Take one grant away from an extension, effective at once: it is turned off and an action grant's first-use answer is cleared. Refused for a built-in (it holds every grant) and for a grant the extension does not hold. Logged in the audit log; Undo puts it back as it was while the extension stays installed and trusted (after an uninstall, untrust or update in between it restores nothing). Reply: the extension's grants, as extensions.grants.",
                           args: ["id": ControlArg(type: "string", required: true, summary: "an id from extensions.list"),
                                  "grant": ControlArg(type: "string", required: true, summary: "a grant name, e.g. feed.sessions or act.answer (extensions.grants lists them)")]) { reg, args in
            try ControlExtensions.revoke(args, changes: reg.changes)
        })
        r.register(ControlCommand(name: "extensions.audit",
                                  summary: "The extensions' audit log, oldest first: entries [{ts, ext, grant, op, session, outcome, detail, dropped}] (dropped: on a refused line, how many like it were left out since the last one; absent when none). Message text is never logged, only its length.",
                                  args: ["id": ControlArg(type: "string", summary: "only this extension's lines (an id from extensions.list); every extension's when absent"),
                                         "limit": ControlArg(type: "number", summary: "the last this many lines, 1 to 10000 (default 100)")],
                                  mutates: false) { _, args in try ControlExtensions.audit(args) })
        r.register(ControlCommand(name: "themes.list",
                                  summary: "Every theme: id, title, appearance (dark/light), builtIn, extension, current.",
                                  args: [:], mutates: false) { _, _ in ControlExtensions.themes() })
        r.register(.change(name: "themes.set", summary: "Switch the theme (same as settings.set theme); Undo restores the previous one.",
                           args: ["id": ControlArg(type: "string", required: true, summary: "an id from themes.list")]) { _, args in
            guard case .string(let id)? = args["id"] else { throw ControlError("missing argument 'id' for themes.set") }
            return try ControlSettings.apply(["theme": .string(id)])
        })
    }
}

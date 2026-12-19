import ProsperExtensions
import Combine
import ProsperEngineKernel
import Foundation
import ProsperExtensionKit

/// #2635: one row of a record's Grants section in Settings > Extensions, built from the same data as ctl
/// extensions.grants (ControlExtensions.grants): every grant the manifest requests or the store holds an entry for.
struct ExtensionGrantRow: Equatable, Identifiable {
    let grant: Grant
    var id: String { grant.rawValue }
    var kind: Grant.Kind { grant.kind }
    /// The manifest asks for it (a stored entry of a grant it no longer asks for is shown, never switchable).
    let requested: Bool
    /// What the record holds now, every session (store.isGranted: untrusted holds none, a built-in holds all).
    let granted: Bool
    /// The stored scope (.all for a built-in, as ctl shows it).
    let scope: GrantScope
    /// An action grant's first-use answer: true allowed, false refused, nil not answered yet. nil for any other kind.
    let answer: Bool?
    /// The switch is shown: a trusted user extension that requests the grant.
    let switchable: Bool
    /// #2663 (QA q1692 n1): the scope editor is shown: a switchable feed grant that a session scope can narrow (not
    /// feed.ledger or feed.ccpool, which carry no session).
    var editsScope: Bool { switchable && kind == .feed && grant.hasSessionScope }

    /// The plain-language line of section 6's enable sheet.
    var line: String { ExtensionGrantText.line(grant) }
}

/// #2635: the texts of the Grants section. One line of plain language per grant (section 6, the user's view); the
/// write grants read as what they let the extension do to your sessions.
enum ExtensionGrantText {
    static func line(_ g: Grant) -> String {
        switch g {
        case .feedSessions: return "see your sessions"
        case .feedQuestions: return "see your sessions' questions"
        case .feedPRs: return "see your sessions' pull requests"
        case .feedFiles: return "read the files your sessions mention"
        case .feedLedger: return "read the ledger's questions"
        case .feedCCPool: return "see the ccpool status"
        case .actAnswer: return "can answer questions in your sessions"
        case .actSessionsStart: return "can start sessions"
        case .actSessionsStop: return "can stop sessions (no undo)"   // doc section 4: sessions.stop has no undo
        case .terminalRead: return "watch your session terminals"
        case .terminalWrite: return "can type into your sessions"
        // QA q1711 n2: macOS counts the helper as Prosper's (its responsible process), so it acts with Prosper's grants
        case .systemHelper: return ExtensionGrantText.systemHelperLine
        }
    }

    /// QA q1711 n2: the System Access line the enable sheet and the Grants section show.
    static let systemHelperLine = "can run its helper, which acts with Prosper's own macOS permissions "
        + "(Accessibility, Screen Recording, automation and more)"

    static let builtIn = "Built in: holds every grant"
    static let untrusted = "Untrusted: holds no grant until you trust it"
    static let noGrant = "Holds no grant"

    /// A scope as one short phrase: "every session", "groups: web, api", "sessions: api".
    static func scope(_ s: GrantScope) -> String {
        switch s {
        case .all: return "every session"
        case .groups(let v): return "groups: " + v.map { OutsideText.shown($0, max: 40) }.joined(separator: ", ")
        case .names(let v): return "sessions: " + v.map { OutsideText.shown($0, max: 40) }.joined(separator: ", ")
        }
    }

    static func answer(_ a: Bool?) -> String {
        switch a {
        case true?: return "First use: allowed"
        case false?: return "First use: refused"
        case nil: return "First use: not asked yet"
        }
    }
}

/// #2653 (QA q1648 n1): what a feed grant's scope editor shows: the picker's kind and the list text. The picker moves
/// before Apply, so the draft can show Groups or Names while the store holds All; a refused Apply (an empty list, or a
/// store refusal) and leaving the editor without applying put it back on the stored scope.
struct GrantScopeDraft: Equatable {
    var kind: ExtensionGrantsModel.ScopeKind
    var text: String

    init(_ scope: GrantScope) {
        switch scope {
        case .all: kind = .all
        case .groups: kind = .groups
        case .names: kind = .names
        }
        text = scope.values.joined(separator: ", ")
    }

    /// The picker: the kind is shown at once; All applies at once.
    @MainActor
    mutating func choose(_ new: ExtensionGrantsModel.ScopeKind, _ model: ExtensionGrantsModel, _ grant: Grant) {
        kind = new
        if new == .all { apply(model, grant) }
    }

    /// Apply (or Return): a refusal puts the draft back on the stored scope.
    @MainActor
    mutating func apply(_ model: ExtensionGrantsModel, _ grant: Grant) {
        guard !model.setScope(grant, kind, text) else { return }
        self = GrantScopeDraft(model.store.scope(model.holder.id, grant))
    }

    /// The editor goes away without an Apply: back on the stored scope.
    mutating func leave(stored: GrantScope) { self = GrantScopeDraft(stored) }
}

/// #2635: one line of the record's audit list, as shown. Lengths only: a message's text never reaches it.
struct ExtensionAuditRow: Equatable, Identifiable {
    let id: Int
    let text: String
}

/// #2635: the Grants section of one record (docs/extension-api-v2.md section 6, the user's view): a switch per grant, a
/// scope per feed grant, the first-use answer of an action grant with its reset, Revoke all, what the record can reach,
/// and the record's last audit lines. Every change goes through the grant store and writes the audit line ctl writes
/// (op, outcome "ok", a reason naming Settings). Rows pass a scratch store, a tempDir() log and their own center.
@MainActor
final class ExtensionGrantsModel: ObservableObject {
    enum ScopeKind: String, CaseIterable, Identifiable {
        case all, groups, names
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "All"
            case .groups: return "Groups"
            case .names: return "Names"
            }
        }
    }

    static let auditLimit = 20
    /// The most groups or names one scope keeps, and the longest one.
    nonisolated static let scopeMaxValues = 50
    nonisolated static let scopeValueMax = 80
    static let switchReason = "in Settings"
    static let revokeAllReason = "Revoke all in Settings"
    static let resetReason = "first-use answer reset in Settings"

    let store: ExtensionGrantStore
    /// nil: changes are not logged and the list is empty (a registry with its own store, as ExtensionRegistry.grantAudit).
    let log: ExtensionAuditLog?
    private(set) var holder: GrantHolder
    private let timeZone: TimeZone

    @Published private(set) var rows: [ExtensionGrantRow] = []
    @Published private(set) var audit: [ExtensionAuditRow] = []
    /// The last action's outcome, for the footer status line; nil: no line at all (no blank row is reserved).
    @Published private(set) var status: String?

    private var bag: Set<AnyCancellable> = []

    /// #2663: where the record's ledger file is set (feed.ledger's "Ledger file…" row), and the file set now.
    let ledgerPaths: ExtensionLedgerPaths
    @Published private(set) var ledgerPath: String?
    /// #2663 seam: the file chooser. The app's is FolderPicker.chooseFile (no panel under XCTest); rows set their own.
    var chooseLedgerFile: @MainActor (@escaping @MainActor (URL?) -> Void) -> Void = { done in
        FolderPicker.chooseFile(message: ExtensionGrantsModel.ledgerPickerMessage, done)
    }

    init(holder: GrantHolder, store: ExtensionGrantStore, log: ExtensionAuditLog?,
         center: NotificationCenter = .default, timeZone: TimeZone = .current, ledgerPaths: ExtensionLedgerPaths = .shared) {
        self.holder = holder
        self.store = store
        self.log = log
        self.timeZone = timeZone
        self.ledgerPaths = ledgerPaths
        // A revoke or scope change made elsewhere (ctl, the registry's untrust or uninstall, an update) shows at once.
        // Moved to main before any closure of this (main-actor) type runs: the store posts on the caller's thread, and
        // later phases revoke off main (a main-isolated closure called off main traps under Swift 6).
        center.publisher(for: ExtensionGrantStore.didRevoke)
            .merge(with: center.publisher(for: ExtensionGrantStore.didChangeScope))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] n in
                MainActor.assumeIsolated {
                    guard let self, (n.object as AnyObject?) === self.store,
                          n.userInfo?["id"] as? String == self.holder.id else { return }
                    self.reload()
                }
            }
            .store(in: &bag)
        reload()
    }

    /// The record changed (trust, update): rebuild from it.
    func update(holder new: GrantHolder) {
        guard new != holder else { return }
        holder = new
        status = nil
        reload()
    }

    /// The section shows: something to list, or a built-in that asks for grants.
    var shown: Bool { !rows.isEmpty }

    /// The footer's "what it can reach" line.
    var reach: String {
        if holder.isSystem { return ExtensionGrantText.builtIn }
        if !holder.trusted { return ExtensionGrantText.untrusted }
        let held = rows.filter(\.granted)
        guard !held.isEmpty else { return ExtensionGrantText.noGrant }
        return "Can " + held.map { r in
            let what = r.line.hasPrefix("can ") ? String(r.line.dropFirst(4)) : r.line
            return r.scope == .all ? what : "\(what) (\(ExtensionGrantText.scope(r.scope)))"
        }.joined(separator: "; ")
    }

    /// Revoke all is offered: a user extension holding at least one grant (an untrusted one holds none: isGranted).
    var canRevokeAll: Bool { !holder.isSystem && rows.contains(where: \.granted) }

    // MARK: System Access, the resident helper (#2632)

    static let helperFooter = "System Access granted: Prosper runs this extension's helper as you. Revoke if unsure."
    static let helperRevokeTitle = "Revoke System Access"
    static let helperRevokeReason = "Revoke System Access in Settings"

    /// The row footer's System Access line shows: a user extension that holds system.helper now (a built-in has no
    /// helper; an untrusted record holds nothing).
    var holdsHelper: Bool {
        !holder.isSystem && rows.contains { $0.grant == .systemHelper && $0.granted }
    }

    /// The footer's Revoke System Access: system.helper only (no other grant is touched), one "revoke" line; the
    /// store's didRevoke stops the helper.
    func revokeHelper() {
        guard holdsHelper else {
            status = refusal(.systemHelper)
            return
        }
        if store.revoke(holder.id, .systemHelper) {
            log?.append(ext: holder.id, grant: Grant.systemHelper.rawValue, op: "revoke", outcome: "ok",
                        detail: .reason(Self.helperRevokeReason))
            status = "\(Grant.systemHelper.rawValue) revoked"
        }
        reload()
    }

    func reload() {
        let stored = store.storedGrants(holder.id).compactMap { Grant(rawValue: $0) }
        let switchable = holder.trusted && !holder.isSystem
        rows = Grant.allCases.filter { holder.requested.contains($0) || stored.contains($0) }.map { g in
            let e = store.entry(holder.id, g), requested = holder.requested.contains(g)
            return ExtensionGrantRow(grant: g, requested: requested, granted: store.isGranted(holder, g),
                                     scope: holder.isSystem ? .all : store.scope(holder.id, g),
                                     answer: g.isAction && !holder.isSystem ? e?.answer : nil,
                                     switchable: switchable && requested)
        }
        audit = auditRows()
        ledgerPath = ledgerPaths.path(holder.id)
    }

    // MARK: actions

    /// The switch. On: granted (an action grant's answer becomes "allowed"); off: refused, logged as a revoke when held.
    func setOn(_ grant: Grant, _ on: Bool) {
        let was = store.isGranted(holder, grant)
        guard store.setGrant(holder, grant, on) else {
            status = refusal(grant)
            return
        }
        if on, !was {
            log?.append(ext: holder.id, grant: grant.rawValue, op: "grant", outcome: "ok", detail: .reason(Self.switchReason))
            status = "\(grant.rawValue) granted"
        } else if !on, was {
            log?.append(ext: holder.id, grant: grant.rawValue, op: "revoke", outcome: "ok", detail: .reason(Self.switchReason))
            status = "\(grant.rawValue) revoked"
        }
        reload()
    }

    /// The scope picker of a feed grant. Groups or names come as one comma-separated text; an empty list is refused
    /// (the store refuses it too: it would read as "no session" with the grant still on).
    /// #2653 (QA q1648 n1): true when the scope now stored is the one asked for; false on a refusal, so the editor puts
    /// its picker back on the stored scope.
    @discardableResult
    func setScope(_ grant: Grant, _ kind: ScopeKind, _ text: String = "") -> Bool {
        // #2663 (QA q1692 n1): feed.ledger and feed.ccpool carry no session (the store refuses them too)
        guard grant.hasSessionScope else {
            status = "\(grant.rawValue) covers no session, so it takes no scope"
            return false
        }
        let values = Self.values(text)
        let scope: GrantScope
        switch kind {
        case .all: scope = .all
        case .groups: scope = .groups(values)
        case .names: scope = .names(values)
        }
        if kind != .all, values.isEmpty {
            status = kind == .groups ? "Give at least one group name" : "Give at least one session name"
            return false
        }
        let before = store.scope(holder.id, grant)
        guard store.setScope(holder, grant, scope) else {
            status = refusal(grant)
            return false
        }
        if before != scope {
            log?.append(ext: holder.id, grant: grant.rawValue, op: "scope", outcome: "ok", detail: .reason(scope.kindName))
            status = "\(grant.rawValue): \(ExtensionGrantText.scope(scope))"
        }
        reload()
        return true
    }

    /// An action grant's reset: the first-use answer is cleared (asked again at the next use); a held grant is turned
    /// off by it, logged as a revoke.
    func resetAnswer(_ grant: Grant) {
        // Only setGrant on an action grant writes an answer (ExtensionGrants.swift setGrant), so a stored answer is the test.
        guard store.entry(holder.id, grant)?.answer != nil else {
            status = "\(grant.rawValue) has no answer to reset"
            return
        }
        if store.revoke(holder.id, grant) {
            log?.append(ext: holder.id, grant: grant.rawValue, op: "revoke", outcome: "ok", detail: .reason(Self.resetReason))
        } else {
            log?.append(ext: holder.id, grant: grant.rawValue, op: "reset", outcome: "ok", detail: .reason(Self.resetReason))
        }
        status = "\(grant.rawValue) asks again at its next use"
        reload()
    }

    /// Revoke all: the store drops every entry of the record; one "revoke" line per grant that was held.
    func revokeAll() {
        guard holder.trusted, !holder.isSystem else {
            status = holder.isSystem ? ExtensionGrantText.builtIn : ExtensionGrantText.untrusted
            return
        }
        let held = store.revokeAll(holder.id)
        for g in held {
            log?.append(ext: holder.id, grant: g, op: "revoke", outcome: "ok", detail: .reason(Self.revokeAllReason))
        }
        status = held.isEmpty ? "Nothing was held" : "Revoked \(held.count) grant\(held.count == 1 ? "" : "s")"
        reload()
    }

    // MARK: the ledger file (#2663)

    static let ledgerPickerMessage = "Choose the agent kit's ledger file (SQLite). Prosper opens it read-only."
    static let ledgerRefused = "That file cannot be given to extensions: it is a secret path or inside ~/.claude"
    static let ledgerSetReason = "ledger file set in Settings"
    static let ledgerClearedReason = "ledger file cleared in Settings"

    /// The "Ledger file…" row shows: a trusted user extension that requests feed.ledger and holds it now (#2664: a stored
    /// path never outlives its grant, so a file cannot be picked while the grant is off).
    var showsLedgerFile: Bool {
        holder.trusted && !holder.isSystem && holder.requested.contains(.feedLedger) && store.isGranted(holder, .feedLedger)
    }

    /// "Ledger file…": the chooser, then `setLedgerFile` with what was picked (nil: cancelled).
    func pickLedgerFile() {
        chooseLedgerFile { [weak self] url in self?.setLedgerFile(url) }
    }

    /// The picked file becomes the record's ledger file; a secret path or one inside ~/.claude is refused, and a
    /// cancel (nil) changes nothing. The audit line carries no path.
    func setLedgerFile(_ url: URL?) {
        guard let url else { return }
        guard showsLedgerFile else {
            status = refusal(.feedLedger)
            return
        }
        guard ledgerPaths.set(holder.id, url.path) else {
            status = Self.ledgerRefused
            return
        }
        log?.append(ext: holder.id, grant: Grant.feedLedger.rawValue, op: "ledger", outcome: "ok",
                    detail: .reason(Self.ledgerSetReason))
        status = "Ledger file: \(url.lastPathComponent)"
        reload()
    }

    /// "Clear": the record has no ledger file; ledger.questions answers failed until one is set.
    func clearLedgerFile() {
        guard ledgerPath != nil, ledgerPaths.set(holder.id, nil) else { return }
        log?.append(ext: holder.id, grant: Grant.feedLedger.rawValue, op: "ledger", outcome: "ok",
                    detail: .reason(Self.ledgerClearedReason))
        status = "Ledger file cleared"
        reload()
    }

    // MARK: helpers

    private func refusal(_ grant: Grant) -> String {
        if holder.isSystem { return ExtensionGrantText.builtIn }
        if !holder.trusted { return ExtensionGrantText.untrusted }
        if holder.requested.contains(grant) { return "\(grant.rawValue) is off: switch it on first" }
        return "\(grant.rawValue) is not requested by this extension"
    }

    /// The comma-separated groups or names: trimmed, empties dropped, duplicates dropped (first kept), each cut to
    /// `scopeValueMax`, at most `scopeMaxValues`.
    nonisolated static func values(_ text: String) -> [String] {
        var out: [String] = []
        for part in text.split(separator: ",") {
            let v = OutsideText.shown(part.trimmingCharacters(in: .whitespacesAndNewlines), max: scopeValueMax)
                .trimmingCharacters(in: .whitespaces)
            guard !v.isEmpty, !out.contains(v) else { continue }
            out.append(v)
            if out.count == scopeMaxValues { break }
        }
        return out
    }

    /// Ops whose detail is a host-made reason; any other op's detail is shown only when it is a length.
    nonisolated static let reasonOps: Set<String> = ["grant", "revoke", "restore", "scope", "reset", "ledger",
                                                          "helper.start", "helper.stop", "helper.line"]   // #2632

    /// One audit entry as shown: time, op, grant, session, outcome, and a detail that is a length ("length N") or,
    /// for a grant change, its reason. Every field is outside data once on disk, so each is cleaned and cut again.
    nonisolated static func line(_ e: ExtensionAuditLog.Entry, timeZone: TimeZone) -> String {
        let c = { (s: String) in OutsideText.shown(s, max: 60) }
        var parts = [time(e.ts, timeZone), c(e.op), c(e.grant)]
        if let s = e.session { parts.append(c(s)) }
        parts.append(c(e.outcome))
        if let d = e.detail {
            if isLength(d) { parts.append(d) } else if reasonOps.contains(e.op) { parts.append(c(d)) }
        }
        return parts.joined(separator: "  ")
    }

    /// "length N", N a run of digits (what ExtensionAuditLog.Detail.text writes).
    nonisolated static func isLength(_ d: String) -> Bool {
        guard d.hasPrefix("length ") else { return false }
        let n = d.dropFirst(7)
        return !n.isEmpty && n.count <= 12 && n.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// "2026-12-15 14:03" in `zone`; a timestamp that does not parse is shown cleaned and cut.
    nonisolated static func time(_ ts: String, _ zone: TimeZone) -> String {
        let parse = ISO8601DateFormatter()
        parse.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parse.date(from: ts) else { return OutsideText.shown(ts, max: 32) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    private func auditRows() -> [ExtensionAuditRow] {
        guard let log else { return [] }
        let entries = log.read(ext: holder.id, limit: Self.auditLimit)
        // newest first
        return entries.reversed().enumerated().map { ExtensionAuditRow(id: $0.offset, text: Self.line($0.element, timeZone: timeZone)) }
    }
}

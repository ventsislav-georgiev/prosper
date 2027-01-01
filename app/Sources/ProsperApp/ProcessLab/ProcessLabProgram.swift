import Foundation
import ProtectedPrograms
import StatsCore

// #3372: the picker of Process Lab, its values: what is known of a running program, why macOS or Prosper does not open it,
// and in which order they stand. Pure.

/// What the picker hands over. The texts are the program's own and not cleaned. Nothing is opened yet, and who opens it
/// decides by itself whether it may.
struct ProcessLabChoice: Equatable, Sendable {
    /// The pid and the start time: a pid alone is given out again.
    let id: ProcessIdentity
    let path: String, bundleID: String?, name: String
}

/// A program as the list of processes has it.
struct ProcessLabSeen: Equatable, Sendable {
    let id: ProcessIdentity, user: UInt32, name: String, path: String?
    var isTranslated = false
}

/// Why a program is not opened, as far as it is known before anybody asks for it.
enum ProcessLabRefusal: Equatable, Sendable, CaseIterable {
    case ended, system, prosper, otherUser, unreadable, apple, hardened, protected
    /// Not known yet: its signature is still looked at.
    case looking

    /// The grey line, the tooltip of Open and what VoiceOver says.
    var words: String {
        switch self {
        case .ended: "Ended"
        case .system, .apple: "Part of macOS: macOS does not allow it for this program"
        case .prosper: "Part of Prosper, which does not open itself"
        case .otherUser: "Another person\u{2019}s: only your own programs can be opened"
        case .unreadable: "Prosper could not find out what this program is"
        case .hardened: "Hardened: macOS does not allow it for this program"
        case .protected: "Protected: Prosper never opens the memory of this program"
        case .looking: "Prosper is still looking at this program"
        }
    }

    /// By the list and by what the kernel says of the RUNNING program. `signing` is asked only for a program of `user`.
    /// nil: nothing against it so far, and its signature has the next word.
    static func of(_ seen: ProcessLabSeen, me: Int32, user: UInt32, home: String?, signing: () -> Signing) -> ProcessLabRefusal? {
        if seen.id.pid <= 1 { return .system }
        if seen.id.pid == me { return .prosper }
        if let home, seen.path?.hasPrefix(home) == true { return .prosper }
        if seen.user != user { return .otherUser }
        switch signing() {
        case .ended: return .ended
        case .unknown: return .unreadable
        case .known(let signing):
            if signing.isPlatform { return .apple }
            // A build that lets itself be debugged is given by macOS, hardened or not.
            if signing.isHardened, !signing.allowsDebugging { return .hardened }
            return seen.path == nil ? .unreadable : nil
        }
    }

    enum Signing: Equatable, Sendable {
        case known(ProcessSigning), unknown
        /// The pid is another program's by now, or nobody's.
        case ended
    }

    /// The early word of the one verdict there is, from the signature alone. Without a look at the parts it cannot be sure
    /// of more than who the program is, so everything else is left to the one who opens it. nil as `verdict`: not found out.
    static func of(_ verdict: ProgramVerdict?) -> ProcessLabRefusal? {
        switch verdict {
        case nil: .unreadable
        case .never(.listed(.prosper)): .prosper
        case .never(.listed(.system)): .apple
        case .never(.listed): .protected
        case .never(.otherUser): .otherUser
        case .never, .ask: nil
        }
    }
}

struct ProcessLabFound: Equatable, Sendable {
    let seen: ProcessLabSeen, bundleID: String?, refusal: ProcessLabRefusal?
}

/// One row, with its texts cleaned.
struct ProcessLabRow: Identifiable, Equatable, Sendable {
    let found: ProcessLabFound
    /// It is in the Dock.
    let isApp: Bool
    /// Started while the picker is open.
    let isNew: Bool
    var hasEnded = false
    let name: String, path: String?, bundleID: String?
    /// For the search, folded; and what it is sorted by.
    private let words: [String], key: String

    var id: ProcessIdentity { found.seen.id }
    var isIntel: Bool { found.seen.isTranslated }
    /// nil: it can be opened.
    var refusal: ProcessLabRefusal? { hasEnded ? .ended : found.refusal }

    /// `appName`: as the Dock has it; nil: it is not there.
    init(_ found: ProcessLabFound, appName: String?, isNew: Bool) {
        (self.found, self.isNew, isApp) = (found, isNew, appName != nil)
        let cleaned = ProcessText.shown(appName ?? ""), own = ProcessText.shown(found.seen.name)
        name = !cleaned.isEmpty ? cleaned : !own.isEmpty ? own : "Without a name"
        path = found.seen.path.map(ProcessText.shown)
        bundleID = found.bundleID.map(ProcessText.shown)
        key = RowMatcher.Form.folded.of(name)
        // The program's own name too: an app can have another one in the Dock.
        words = [key, RowMatcher.Form.folded.of(own)] + [path, bundleID].compactMap { $0.map(RowMatcher.Form.folded.of) }
    }

    /// The grey line.
    var line: String {
        let pid = "pid \(id.pid)"
        return refusal.map { "\($0.words) \u{B7} \(pid)" } ?? path.map { "\(pid) \u{B7} \($0)" } ?? pid
    }
    /// The tooltip: everything, also what the line has no room for.
    var hint: String {
        ([name, refusal?.words, "pid \(id.pid)", isIntel ? Self.intelHint : nil, bundleID, path] as [String?]).compactMap { $0 }.joined(separator: "\n")
    }
    static let intelHint = "Built for Intel: runs translated on this Mac"
    var marks: [String] { (isNew ? ["New"] : []) + (isIntel ? ["Intel"] : []) }
    var spoken: String { ([name] + marks + [line]).joined(separator: ", ") }
    /// What Command-C takes.
    var copied: [String] { [name, String(id.pid), bundleID ?? "", path ?? "", refusal?.words ?? ""] }

    var choice: ProcessLabChoice? {
        guard refusal == nil, let path = found.seen.path else { return nil }
        return ProcessLabChoice(id: id, path: path, bundleID: found.bundleID, name: found.seen.name)
    }

    func fits(_ search: ProcessLabSearch) -> Bool {
        search.text.isEmpty || words.contains { $0.range(of: search.text, options: .literal) != nil }
            || search.digits.map { String(id.pid).hasPrefix($0) } == true
    }

    /// Those that fit: opened here last, then the apps in the Dock, then the others, each by name; what cannot be opened is
    /// after all of them. One that has ended keeps its place until it goes.
    static func arranged(_ rows: [ProcessLabRow], search: ProcessLabSearch, recents: [ProcessLabRecent]) -> [ProcessLabRow] {
        func place(_ row: ProcessLabRow) -> Int {
            if let refusal = row.found.refusal, refusal != .looking { return recents.count + 2 }
            return recents.firstIndex { $0.isOf(row.found) } ?? recents.count + (row.isApp ? 0 : 1)
        }
        return rows.filter { $0.fits(search) }.map { (place: place($0), row: $0) }.sorted {
            ($0.place, $0.row.key, $0.row.id.pid) < ($1.place, $1.row.key, $1.row.id.pid)
        }.map(\.row)
    }
}

/// What is typed: a part of the name, the bundle id or the path; digits are also the beginning of a pid.
struct ProcessLabSearch: Equatable, Sendable {
    let text: String, digits: String?
    init(_ typed: String) {
        text = RowMatcher.Form.folded.of(typed.trimmingCharacters(in: .whitespacesAndNewlines))
        digits = !text.isEmpty && text.allSatisfy { ("0"..."9").contains($0) } ? text : nil
    }
}

/// A program that was opened here.
struct ProcessLabRecent: Equatable, Sendable {
    static let most = 10
    let path: String, bundleID: String?
    /// #3511: the person wants to be asked about it whenever it starts.
    var isOffered = false

    /// By the path alone: `isOf` can still say no.
    func mayBe(_ other: String?) -> Bool {
        guard let other else { return false }
        return path == other || bundleID != nil && (path as NSString).lastPathComponent == (other as NSString).lastPathComponent
    }

    /// The same file, or the same program of the same app at another place.
    func isOf(_ found: ProcessLabFound) -> Bool {
        guard let other = found.seen.path else { return false }
        return path == other || bundleID != nil && bundleID == found.bundleID && (path as NSString).lastPathComponent == (other as NSString).lastPathComponent
    }

    static func adding(_ choice: ProcessLabChoice, to all: [ProcessLabRecent]) -> [ProcessLabRecent] {
        var new = ProcessLabRecent(path: choice.path, bundleID: choice.bundleID)
        let found = ProcessLabFound(seen: ProcessLabSeen(id: choice.id, user: 0, name: choice.name, path: choice.path), bundleID: choice.bundleID, refusal: nil)
        new.isOffered = all.contains { $0.isOffered && $0.isOf(found) }
        var kept = [new] + all.filter { !$0.isOf(found) }
        // #3511: one with the tick goes after all without it.
        if kept.count > most, let last = kept.lastIndex(where: { !$0.isOffered }) { kept.remove(at: last) }
        return Array(kept.prefix(most))
    }
}

/// Where they are kept is the caller's to say.
struct ProcessLabRecents {
    var load: () -> [ProcessLabRecent], save: ([ProcessLabRecent]) -> Void

    init(load: @escaping () -> [ProcessLabRecent], save: @escaping ([ProcessLabRecent]) -> Void) { (self.load, self.save) = (load, save) }

    /// What is damaged there is passed over.
    init(in defaults: UserDefaults, key: String) {
        self.init(load: {
            (defaults.array(forKey: key) ?? []).lazy.compactMap { $0 as? [String: Any] }.compactMap { one -> ProcessLabRecent? in
                guard let path = one["path"] as? String, !path.isEmpty else { return nil }
                return ProcessLabRecent(path: path, bundleID: one["bundleID"] as? String, isOffered: one["isOffered"] as? Bool ?? false)
            }.prefix(ProcessLabRecent.most).map { $0 }
        }, save: { all in
            defaults.set(all.map { one in
                var kept: [String: Any] = ["path": one.path]
                if let bundleID = one.bundleID { kept["bundleID"] = bundleID }
                if one.isOffered { kept["isOffered"] = true }
                return kept
            }, forKey: key)
        })
    }
}

import Foundation

// The pure half of hiding the macOS 27.3 protection notice (#3337): it reads and edits bytes that were handed to it.
// No system call, no timer, nothing async. App ids and list bytes never leave in a text: every type here that holds one is
// `ProtectionNoticeQuiet`, and the faults carry nothing.

/// Prints counts only, also under `dump`, `String(reflecting:)` and in a failed assertion.
protocol ProtectionNoticeQuiet: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var quietText: String { get }
}

extension ProtectionNoticeQuiet {
    var description: String { quietText }
    var debugDescription: String { quietText }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// One read of a foreign setting. "Missing" and "unreadable" are never the same: unreadable can mean "no access".
enum ProtectionNoticeRead: ProtectionNoticeQuiet {
    case value(Any), missing, unreadable

    var quietText: String {
        switch self {
        case .value: "value"
        case .missing: "missing"
        case .unreadable: "unreadable"
        }
    }
}

enum ProtectionNoticeFault: Error, Equatable {
    /// The setting is there in a form this version does not know (or is missing where it must be there).
    case form
    case unreadable
    /// The edit does not fit this list (an entry to insert is there already, one to remove is not there once).
    case edit
}

// MARK: - The pill's two lists

enum ProtectionNoticeLists {
    /// The apps that use the access now, from `DisplayInUseState`: `clients[].client.identityKey`, "bundle:<id>" or "path:<path>".
    static func clients(_ read: ProtectionNoticeRead) throws -> [String] {
        switch read {
        case .missing: return []
        case .unreadable: throw ProtectionNoticeFault.unreadable
        case .value(let raw):
            guard let data = raw as? Data,
                  let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let clients = root["clients"] as? [Any] else { throw ProtectionNoticeFault.form }
            var ids: [String] = []
            for entry in clients {
                guard let client = (entry as? [String: Any])?["client"] as? [String: Any],
                      let identity = client["identityKey"] as? String,
                      let prefix = ["bundle:", "path:"].first(where: identity.hasPrefix) else { throw ProtectionNoticeFault.form }
                let id = String(identity.dropFirst(prefix.count))
                guard !id.isEmpty else { throw ProtectionNoticeFault.form }
                if !ids.contains(id) { ids.append(id) }
            }
            return ids
        }
    }

    /// `APIUsageLiveActivityHiddenClients`. Apple's setter treats another form as empty and would destroy it, so
    /// this check stands before each call. Only here is a missing key an empty list.
    static func hidden(_ read: ProtectionNoticeRead) throws -> Set<String> {
        switch read {
        case .missing: return []
        case .unreadable: throw ProtectionNoticeFault.unreadable
        case .value(let raw):
            guard let members = raw as? [Any] else { throw ProtectionNoticeFault.form }
            let ids = members.compactMap { $0 as? String }.filter { !$0.isEmpty }
            guard ids.count == members.count else { throw ProtectionNoticeFault.form }
            return Set(ids)
        }
    }
}

// MARK: - trackedApplications

/// `trackedApplications`: one value that holds the menu bar permission of every app, as a flat array key, value, key,
/// value. Only the notice agent's own entry can be edited: its id is a constant here and no function takes another.
struct ProtectionNoticeTracked: ProtectionNoticeQuiet {
    private static var agentKey: [String: Any] { ["bundle": ["_0": "com.apple.accessibility.AXVisualSupportAgent"]] }

    private struct Pair {
        var key: [String: Any]
        var value: Any
        var isOurs: Bool { same(key, agentKey) }
        var allowed: Bool? { (value as? [String: Any])?["isAllowed"].flatMap(strictBool) }
        /// The form of an entry inserted here: location = own key, menuItemLocations = only that key.
        var isSimple: Bool {
            guard let v = value as? [String: Any], let location = v["location"], let items = v["menuItemLocations"] as? [Any]
            else { return false }
            return same(location, key) && items.count == 1 && same(items[0], key)
        }
    }

    let bytes: Data
    private let pairs: [Pair]

    var quietText: String { "tracked(\(pairs.count), ours \(ours.count))" }

    init(_ read: ProtectionNoticeRead) throws {
        switch read {
        case .missing: throw ProtectionNoticeFault.form   // not an empty list: it can mean "no access"
        case .unreadable: throw ProtectionNoticeFault.unreadable
        case .value(let raw):
            guard let data = raw as? Data else { throw ProtectionNoticeFault.form }
            try self.init(bytes: data)
        }
    }

    init(bytes: Data) throws {
        guard let flat = (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [Any],
              flat.count.isMultiple(of: 2) else { throw ProtectionNoticeFault.form }
        self.bytes = bytes
        pairs = try stride(from: 0, to: flat.count, by: 2).map { i in
            guard let key = flat[i] as? [String: Any], key.count == 1 else { throw ProtectionNoticeFault.form }
            if let bundle = key["bundle"] { try Self.check(bundle: bundle, value: flat[i + 1]) }
            return Pair(key: key, value: flat[i + 1])   // another kind of key: allowed, never touched
        }
    }

    /// I1: exactly the three known fields with their known types. Any further field: no write.
    private static func check(bundle: Any, value: Any) throws {
        guard let id = bundle as? [String: Any], id.count == 1, let name = id["_0"] as? String, !name.isEmpty,
              let v = value as? [String: Any], v.count == 3,
              v["isAllowed"].flatMap(strictBool) != nil,
              let location = v["location"] as? [String: Any], location.count == 1,
              let items = v["menuItemLocations"] as? [Any],
              items.allSatisfy({ ($0 as? [String: Any])?.count == 1 })
        else { throw ProtectionNoticeFault.form }
    }

    /// `isAllowed` of each entry of the agent, in order: it can be missing or there twice.
    var ours: [Bool] { pairs.filter(\.isOurs).compactMap(\.allowed) }

    /// One entry, still in the form it was inserted in.
    var oursIsAsInserted: Bool {
        let mine = pairs.filter(\.isOurs)
        return mine.count == 1 && mine.allSatisfy(\.isSimple)
    }

    // MARK: Edits. Each gives new bytes after it read them again: all other pairs are there, equal and in order.

    func setting(_ values: [Bool]) throws -> Data {
        guard !values.isEmpty, values.count == ours.count else { throw ProtectionNoticeFault.edit }
        var left = values[...]
        return try encode(pairs.map { pair in
            guard pair.isOurs, var v = pair.value as? [String: Any], let allowed = left.popFirst() else { return pair }
            v["isAllowed"] = allowed
            return Pair(key: pair.key, value: v)
        }, ours: values)
    }

    /// I2: at the end, allowed. I1: two simple entries must be there as the pattern.
    func inserting() throws -> Data {
        guard ours.isEmpty else { throw ProtectionNoticeFault.edit }
        guard pairs.filter({ $0.key["bundle"] != nil && $0.isSimple }).count >= 2 else { throw ProtectionNoticeFault.form }
        let key = Self.agentKey
        let value: [String: Any] = ["isAllowed": true, "location": key, "menuItemLocations": [key]]
        return try encode(pairs + [Pair(key: key, value: value)], ours: [true])
    }

    func removing() throws -> Data {
        guard oursIsAsInserted else { throw ProtectionNoticeFault.edit }
        return try encode(pairs.filter { !$0.isOurs }, ours: [])
    }

    /// P1: this list as it is written back after a loss: without the entry we inserted, or with the values the person had.
    func puttingBack(_ icon: ProtectionNoticeJournal.Icon?) throws -> Data {
        if case .present(let values)? = icon { return try setting(values) }
        return try encode(pairs.filter { !$0.isOurs }, ours: [])
    }

    private func encode(_ new: [Pair], ours: [Bool]) throws -> Data {
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: new.flatMap { [$0.key, $0.value] as [Any] }, format: .binary, options: 0) else { throw ProtectionNoticeFault.edit }
        let back = try ProtectionNoticeTracked(bytes: data)
        let before = pairs.filter { !$0.isOurs }, after = back.pairs.filter { !$0.isOurs }
        guard back.ours == ours, before.count == after.count,
              zip(before, after).allSatisfy({ same($0.key, $1.key) && same($0.value, $1.value) })
        else { throw ProtectionNoticeFault.edit }
        return data
    }

    // MARK: Compare

    enum Verdict: Equatable {
        case same
        /// macOS filled the list again: the same apps, and the only difference is "not allowed" before, allowed now.
        case reset
        case different
    }

    /// All entries but ours, matched by key: macOS may write them in another order. Further entries alone are `.same`: an
    /// app came. Not with a reset, and not when one key would then stand there twice: which value macOS takes is not known.
    func others(now: ProtectionNoticeTracked) -> Verdict {
        var left = now.pairs.filter { !$0.isOurs }
        var verdict = Verdict.same
        for old in pairs where !old.isOurs {
            if let i = left.firstIndex(where: { same($0.key, old.key) && same($0.value, old.value) }) {
                left.remove(at: i)
            } else if let i = left.firstIndex(where: { same($0.key, old.key) && Self.onlyAllowed(old, $0) }) {
                left.remove(at: i)
                verdict = .reset
            } else {
                return .different
            }
        }
        guard !left.isEmpty else { return verdict }
        guard verdict == .same else { return .different }
        var known = pairs.map(\.key)
        for new in left {
            if known.contains(where: { same($0, new.key) }) { return .different }
            known.append(new.key)
        }
        return .same
    }

    private static func onlyAllowed(_ old: Pair, _ now: Pair) -> Bool {
        guard old.allowed == false, now.allowed == true, var v = old.value as? [String: Any] else { return false }
        v["isAllowed"] = true
        return same(v, now.value)
    }
}

/// A plist Bool, never the number 1 or 0.
private func strictBool(_ v: Any) -> Bool? {
    CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() ? v as? Bool : nil
}

/// Equal in type and value: `NSNumber(true) == 1` is true, here it is not.
private func same(_ a: Any, _ b: Any) -> Bool {
    if let a = a as? [String: Any], let b = b as? [String: Any] {
        return a.count == b.count && a.allSatisfy { key, value in b[key].map { same(value, $0) } ?? false }
    }
    if let a = a as? [Any], let b = b as? [Any] { return a.count == b.count && zip(a, b).allSatisfy { same($0, $1) } }
    let x = a as CFTypeRef, y = b as CFTypeRef
    return CFGetTypeID(x) == CFGetTypeID(y) && CFEqual(x, y)
}

// MARK: - Journal

/// What was there before Prosper wrote. Saved before each foreign write; `added` and `icon` keep their first record.
struct ProtectionNoticeJournal: Codable, Equatable, ProtectionNoticeQuiet {
    static let newest = 1

    enum Icon: Codable, Equatable {
        case inserted
        /// `isAllowed` of each entry that was there.
        case present([Bool])
    }

    var version = Self.newest
    /// Ids that were not in the hidden list when Prosper added them.
    var added: Set<String> = []
    /// Of these, the ones a fresh read has seen in the list: gone from it later = the person shows the app again.
    var confirmed: Set<String> = []
    /// Shown again by the person: left alone until the switch goes off and on.
    var shownAgain: Set<String> = []
    /// nil: nothing of ours stands in the list, also after our inserted entry is known to be out again.
    var icon: Icon?
    /// Between "allowed" and "not allowed": an allowed entry is ours then, not the person's.
    var flipping = false
    /// The login of the newest insert, and how many it had. Both are saved before the write.
    var insertLogin: String?
    var insertCount = 0
    /// The icon was seen gone after our flip of the newest insert. False (the default) = this login is used up.
    var insertWorked = false
    /// We took our entry out ourselves: that it is missing then says nothing about macOS.
    var removed = false
    /// The list from right before the newest write (at the insert: right before it), until that write is checked.
    var copy: Data?
    /// The copy was written back once. Never twice.
    var putBack = false
    /// The list was not as expected after a write: no more icon writes until the switch goes off and on.
    var stopped = false

    var quietText: String { "journal(v\(version), added \(added.count), shown \(shownAgain.count))" }

    /// Something of ours may still stand in a foreign setting.
    var needsRestore: Bool { icon != nil || !added.isEmpty }

    enum Stored: Equatable { case none, journal(ProtectionNoticeJournal), foreign }

    /// `.foreign`: from a newer Prosper, or not readable. It is kept and nothing is touched.
    static func read(_ data: Data?) -> Stored {
        struct Head: Decodable { var version: Int }
        guard let data else { return .none }
        guard let head = try? JSONDecoder().decode(Head.self, from: data), head.version == newest,
              let journal = try? JSONDecoder().decode(Self.self, from: data) else { return .foreign }
        return .journal(journal)
    }

    enum IconPlan: Equatable { case nothing, set([Bool]), allowThenRemove, allowAndLeave, mismatch }

    func iconPlan(_ list: ProtectionNoticeTracked) -> IconPlan {
        let now = list.ours
        switch icon {
        case nil: return .nothing
        case .inserted:
            guard let allowed = now.first else { return .nothing }
            guard now.count == 1 else { return .mismatch }
            if list.oursIsAsInserted { return .allowThenRemove }
            return allowed ? .nothing : .allowAndLeave   // I5: macOS changed its other fields
        case .present(let before):
            guard now.count == before.count else { return .mismatch }
            // Allowed outside a flip is not our value: the person changed it, it stays.
            let want = zip(before, now).map { was, allowed in allowed && !flipping ? true : was }
            return want == now ? .nothing : .set(want)
        }
    }

    func pillPlan(_ hidden: Set<String>) -> Set<String> { added.intersection(hidden).subtracting(shownAgain) }
}

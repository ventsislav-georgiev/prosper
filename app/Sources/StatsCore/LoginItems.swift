// #3651: the login items and background items of all apps, from macOS' own list. Only looking: macOS has no way to switch those
// of another app.
//
// The list is a file that everybody may read, written by NSKeyedArchiver. It is read as a property list and by the numbers of
// its objects; no class that it names is ever made. It has two forms:
// - macOS 27 (v18), a file for each: BackgroundItems-v18-<UUID>.btm for each person, one more for the whole Mac under the UUID of
//   the user -2, and BackgroundItems-v18.btm, which holds no items. $top > "userStore" > "records".
// - Before it (seen: v16), one file for everybody, BackgroundItems-v16.btm: $top > "store" > "itemsByUserIdentifier", a dictionary
//   from the UUID of each person to a list of records (#3664). The records have no date of last use. Only the lists of this
//   person and of the whole Mac are followed: what other people of this Mac have is never taken out.
// A record also has the arguments of its program, a bookmark and a requirement: none of them is taken out of the file.

import Darwin.membership
import Foundation

public struct LoginItem: Sendable, Equatable, Identifiable {
    /// `other`: a kind that is not known.
    public enum Kind: Sendable, Equatable { case app, loginItem, agent, daemon, other }
    public enum State: Sendable, Equatable { case on, off, notAllowed, notKnown }

    /// As macOS has it: "8.com.example.sync".
    public let id: String
    public internal(set) var kind = Kind.other, state = State.notKnown
    /// Written as a property list in one of launchd's folders, by no call of macOS.
    public internal(set) var isLegacy = false
    public internal(set) var name: String?, maker: String?, bundle: String?
    /// The app, or the property list of an agent or a daemon.
    public internal(set) var file: String?
    public internal(set) var lastUsed: Date?
    /// How many other items belong to it.
    public internal(set) var parts = 0

    init(id: String) { self.id = id }

    /// For lists and windows of jobs, where it has no job: nothing but an id, which no job has: theirs is a path, or begins with
    /// the name of a domain.
    public var standIn: LaunchJob {
        LaunchJob(id: "login item \(id)", label: "login item \(id)", domain: .user, plist: nil, loaded: nil, state: .notLoaded, isDisabled: nil)
    }

    /// Without the number before it: the label of an agent or a daemon, and the bundle of an app.
    public var label: String {
        guard let dot = id.firstIndex(of: "."), dot != id.startIndex, id[..<dot].allSatisfy({ $0.isASCII && $0.isNumber }) else { return id }
        return String(id[id.index(after: dot)...])
    }

    /// 0x2 app, 0x4 login item, 0x8 agent, 0x10 daemon, 0x20 only the maker of others; 0x10000 beside them: legacy.
    static let maker = 0x20, legacy = 0x1_0000
    static func kind(_ bits: Int?) -> Kind {
        switch bits.map({ $0 & ~legacy }) {
        case 0x2: .app
        case 0x4: .loginItem
        case 0x8: .agent
        case 0x10: .daemon
        default: .other
        }
    }

    /// 1 enabled, 2 allowed by the person, 4 hidden, 8 the person was told. With any other bit nobody knows what it means.
    static func state(_ bits: Int?) -> State {
        guard let bits, bits & ~0xF == 0 else { return .notKnown }
        return bits & 1 == 0 ? .off : bits & 2 == 0 ? .notAllowed : .on
    }
}

public struct LoginItemReading: Sendable, Equatable {
    public enum Problem: Sendable, Equatable { case noList, unreadable, tooLarge, unknownForm, tooMany, late }
    public internal(set) var items: [LoginItem] = []
    /// What is in `items` all the same is right.
    public internal(set) var problem: Problem?
    public init() {}

    /// Those that are a job of launchd which is in the list already, by the job, and all others.
    public func joined(_ jobs: [LaunchJob]) -> (ofJobs: [String: LoginItem], others: [LoginItem]) {
        struct Key: Hashable { let domain: LaunchDomain, label: String }
        var files: [String: String] = [:], labels: [Key: String] = [:], found: [String: LoginItem] = [:], rest: [LoginItem] = [], others: [LoginItem] = []
        for job in jobs {
            if let path = job.plist?.path { files[path] = job.id }
            let key = Key(domain: job.domain, label: job.label)
            if labels[key] == nil { labels[key] = job.id }
        }
        // The file says it for sure, so it goes first.
        for item in items {
            if let id = item.file.flatMap({ files[$0] }) { if found[id] == nil { found[id] = item } } else { rest.append(item) }
        }
        for item in rest {
            // The bundle of an app can be the label of its agent, which is something else.
            let isJob = item.kind == .agent || item.kind == .daemon || item.kind == .loginItem
            if isJob, let id = labels[Key(domain: item.kind == .daemon ? .system : .user, label: item.label)] {
                if found[id] == nil { found[id] = item }
            } else {
                others.append(item)
            }
        }
        return (found, others)
    }
}

/// The objects of one file, by their numbers.
struct LoginItemFile {
    static let largest = 8 << 20, mostRecords = 5_000, longest = 4_096
    private let objects: [Any], store: [String: Any]
    /// The form before macOS 27: one file with the lists of all persons.
    private let isOfAll: Bool

    /// nil: it is no such list.
    init?(_ data: Data) {
        guard data.count <= Self.largest, data.starts(with: Data("bplist00".utf8)),
              let all = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              all["$archiver"] as? String == "NSKeyedArchiver", let objects = all["$objects"] as? [Any], let top = all["$top"] as? [String: Any],
              let place = (top["userStore"] ?? top["store"]).flatMap({ Self.numbers([$0])[0] }), objects.indices.contains(place), let store = objects[place] as? [String: Any] else { return nil }
        (self.objects, self.store, isOfAll) = (objects, store, top["userStore"] == nil)
    }

    /// The numbers of references. Foundation has no call for it; as XML each is <dict><key>CF$UID</key><integer>5</integer></dict>.
    /// What is no reference has nil, and is never written out: it could be large.
    static func numbers(_ values: [Any]) -> [Int?] {
        let places = values.indices.filter { n in
            let value = values[n]
            return !(value is String || value is NSNumber || value is Data || value is Date || value is [Any] || value is [AnyHashable: Any])
        }
        var all = [Int?](repeating: nil, count: values.count)
        guard !places.isEmpty, let data = try? PropertyListSerialization.data(fromPropertyList: places.map { values[$0] }, format: .xml, options: 0) else { return all }
        let found = String(decoding: data, as: UTF8.self).components(separatedBy: "<integer>").dropFirst().map { Int($0.prefix { $0 != "<" }) }
        guard found.count == places.count else { return all }
        for (place, number) in zip(places, found) { all[place] = number }
        return all
    }

    /// What these values are, one step further and no more: so no ring can hold it up. Number 0 stands for nothing.
    private func resolved(_ values: [Any]) -> [Any?] {
        zip(values, Self.numbers(values)).map { value, number in
            guard let number else { return value }
            return number > 0 && objects.indices.contains(number) ? objects[number] : nil
        }
    }

    private func fields(_ object: [String: Any], _ names: [String]) -> [String: Any] {
        let given = names.compactMap { name in object[name].map { (name, $0) } }
        var all: [String: Any] = [:]
        for ((name, _), value) in zip(given, resolved(given.map(\.1))) { if let value { all[name] = value } }
        return all
    }

    private func text(_ value: Any?) -> String? {
        guard let text = value as? String ?? (value as? [String: Any])?["NS.string"] as? String, !text.isEmpty, text.utf8.count <= Self.longest else { return nil }
        return text
    }

    /// A true or a broken number is no set of bits.
    private func bits(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(), !CFNumberIsFloatType(number) else { return nil }
        return number.intValue
    }

    /// As it is written: "file:///Applications/Example.app/", or a part inside the app that the item belongs to.
    private func address(_ value: Any?) -> String? { (value as? [String: Any]).flatMap { text(fields($0, ["NS.relative"])["NS.relative"]) } }

    private static func path(_ address: String) -> String? {
        guard let url = URL(string: address), url.isFileURL, url.host(percentEncoded: false)?.isEmpty ?? true else { return nil }
        return whole(url.standardizedFileURL.path(percentEncoded: false))
    }

    /// Without the line at the end of a folder.
    private static func whole(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func path(_ part: String, in app: String) -> String? {
        guard let part = part.removingPercentEncoding, !part.hasPrefix("/"), !part.contains(":"), !part.split(separator: "/").contains("..") else { return nil }
        return whole(app + "/" + part)
    }

    /// The references to the records: in the form for all this person's, then everybody's. nil: there is no such list.
    /// `isBroken`: one of the two is there and cannot be followed.
    private func references(of user: String?) -> (all: [Any], isBroken: Bool)? {
        func records(_ list: Any?) -> [Any]? { (list as? [String: Any])?["NS.objects"] as? [Any] }
        guard isOfAll else { return records(fields(store, ["records"])["records"]).map { ($0, false) } }
        // Of different length, nobody knows whose list is whose: another person's could be taken for this one's.
        guard let persons = fields(store, ["itemsByUserIdentifier"])["itemsByUserIdentifier"] as? [String: Any],
              let keys = persons["NS.keys"] as? [Any], let lists = persons["NS.objects"] as? [Any],
              keys.count == lists.count, keys.count <= Self.mostRecords else { return nil }
        let names = resolved(keys).map { text($0)?.uppercased() }
        let places = [user?.uppercased(), LoginItemSource.everybody].compactMap { person in person.flatMap { names.firstIndex(of: $0) } }
        let found = resolved(places.map { lists[$0] }).map(records)
        return (found.compactMap { $0 }.flatMap { $0 }, found.contains { $0 == nil })
    }

    /// nil: it has no records. `isCut`: there are more. `user`: whose, in the form for all; nil: only everybody's.
    func items(of user: String? = nil) -> (items: [LoginItem], isCut: Bool, isBroken: Bool)? {
        guard let (references, isBroken) = references(of: user) else { return nil }
        var all: [LoginItem] = [], seen = Set<Int>(), ids = Set<String>(), parts: [String: Int] = [:]
        var files: [String: String] = [:], inside: [(place: Int, part: String, owner: String)] = []
        for case let number? in Self.numbers(Array(references.prefix(Self.mostRecords))) where objects.indices.contains(number) && seen.insert(number).inserted {
            guard let record = objects[number] as? [String: Any] else { continue }
            let found = fields(record, ["identifier", "type", "disposition", "name", "developerName", "bundleIdentifier", "url", "lastUseDate", "container"])
            guard let id = text(found["identifier"]), ids.insert(id).inserted else { continue }
            let type = bits(found["type"]), owner = text(found["container"])
            if let owner { parts[owner, default: 0] += 1 }
            guard type != LoginItem.maker else { continue }
            var item = LoginItem(id: id)
            (item.kind, item.state) = (LoginItem.kind(type), LoginItem.state(bits(found["disposition"])))
            item.isLegacy = type.map { $0 & LoginItem.legacy != 0 } ?? false
            (item.name, item.maker, item.bundle) = (text(found["name"]), text(found["developerName"]), text(found["bundleIdentifier"]))
            if let address = address(found["url"]) {
                if address.contains(":") { item.file = Self.path(address) } else if let owner { inside.append((all.count, address, owner)) }
            }
            files[id] = item.file
            if let time = (found["lastUseDate"] as? [String: Any])?["NS.time"] as? Double, time > 0, time < 1e10 { item.lastUsed = Date(timeIntervalSinceReferenceDate: time) }
            all.append(item)
        }
        for (place, part, owner) in inside { all[place].file = files[owner].flatMap { Self.path(part, in: $0) } }
        for place in all.indices { all[place].parts = parts[all[place].id] ?? 0 }
        return (all, references.count > Self.mostRecords, isBroken)
    }
}

/// Where the list is. A test gives its own folder and person.
public struct LoginItemSource: Sendable {
    let folder: String
    /// The UUID of the person; nil: not told.
    let user: @Sendable () -> String?
    init(folder: String, user: @escaping @Sendable () -> String?) { (self.folder, self.user) = (folder, user) }

    /// What macOS makes of the user -2: the items for the whole Mac.
    static let everybody = "FFFFEEEE-DDDD-CCCC-BBBB-AAAAFFFFFFFE"

    public static let live = LoginItemSource(folder: "/private/var/db/com.apple.backgroundtaskmanagement") {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard mbr_uid_to_uuid(getuid(), &bytes) == 0 else { return nil }
        return NSUUID(uuidBytes: bytes).uuidString
    }

    /// Of the newest version only, whatever its number: this person's, then everybody's. Where neither is there, the one that
    /// older versions of macOS had for all.
    static func wanted(_ names: [String], user: String?) -> [String] {
        let start = "BackgroundItems-v", end = ".btm"
        var all: [Int: [String: String]] = [:]
        for name in names where name.hasPrefix(start) && name.hasSuffix(end) && name.count > start.count + end.count {
            let parts = name.dropFirst(start.count).dropLast(end.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = parts.first, (1...6).contains(first.count), first.allSatisfy({ $0.isASCII && $0.isNumber }), let version = Int(first) else { continue }
            all[version, default: [:]][parts.count > 1 ? parts[1].uppercased() : ""] = name
        }
        guard let newest = all.keys.max().flatMap({ all[$0] }) else { return [] }
        let found = [user?.uppercased(), everybody].compactMap { $0.flatMap { newest[$0] } }
        return found.isEmpty ? [newest[""]].compactMap { $0 } : found
    }
}

/// Reads the list when a file of it has changed. Off the main thread, and given up after a limit.
public actor LoginItemReader {
    private struct Files: Sendable { let reading: LoginItemReading, stamps: [String] }

    private let source: LoginItemSource, limit: Duration
    private let call = LaunchCall<Files?>("items")
    private var known: Files?, asking: Task<LoginItemReading, Never>?
    /// For the tests: how often files were read.
    private(set) var filesRead = 0

    public init(_ source: LoginItemSource, limit: Duration = .seconds(5)) { (self.source, self.limit) = (source, limit) }

    /// Who asks while it is read gets the same answer: two windows can ask at once.
    public func read() async -> LoginItemReading {
        if let asking { return await asking.value }
        let new = Task { await look() }
        asking = new
        return await new.value
    }

    /// A disk that does not answer: what was known stays.
    private func look() async -> LoginItemReading {
        defer { asking = nil }
        let source = source, old = known?.stamps
        guard let answer = await call.ask(limit, { Self.files(source, unless: old) }) else {
            if let known { return known.reading }
            var late = LoginItemReading()
            late.problem = .late
            return late
        }
        if let answer { (known, filesRead) = (answer, filesRead + 1) }
        return known?.reading ?? LoginItemReading()
    }

    /// nil: they are as they were.
    private static func files(_ source: LoginItemSource, unless old: [String]?) -> Files? {
        var reading = LoginItemReading()
        var about = stat()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: source.folder) else {
            reading.problem = stat(source.folder, &about) != 0 && errno == ENOENT ? .noList : .unreadable
            return Files(reading: reading, stamps: [])
        }
        let user = source.user(), wanted = LoginItemSource.wanted(names, user: user)
        // Before they are read: what is written meanwhile is read the next time.
        let stamps = wanted.map { name in
            lstat(source.folder + "/" + name, &about) == 0 ? "\(name) \(about.st_ino) \(about.st_size) \(about.st_mtimespec.tv_sec) \(about.st_mtimespec.tv_nsec)" : name
        }
        if stamps == old, !stamps.isEmpty { return nil }
        if wanted.isEmpty { reading.problem = .noList } else if user == nil { reading.problem = .unreadable }
        var seen = Set<String>()
        for name in wanted {
            autoreleasepool {
                switch data(source.folder + "/" + name) {
                case .failure(let why): reading.problem = reading.problem ?? why.problem
                case .success(let data):
                    guard let found = LoginItemFile(data)?.items(of: user) else { return reading.problem = reading.problem ?? .unknownForm }
                    if found.isBroken { reading.problem = reading.problem ?? .unknownForm }
                    if found.isCut { reading.problem = reading.problem ?? .tooMany }
                    // An app can be in both: what it is for this person counts.
                    reading.items += found.items.filter { seen.insert($0.id).inserted }
                }
            }
        }
        return Files(reading: reading, stamps: stamps)
    }

    private struct Refusal: Error { let problem: LoginItemReading.Problem }

    private static func data(_ path: String) -> Result<Data, Refusal> {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return .failure(Refusal(problem: .unreadable)) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var about = stat()
        guard fstat(fd, &about) == 0, about.st_mode & S_IFMT == S_IFREG else { return .failure(Refusal(problem: .unreadable)) }
        guard about.st_size <= off_t(LoginItemFile.largest) else { return .failure(Refusal(problem: .tooLarge)) }
        guard let data = try? file.read(upToCount: LoginItemFile.largest + 1) ?? Data() else { return .failure(Refusal(problem: .unreadable)) }
        return data.count <= LoginItemFile.largest ? .success(data) : .failure(Refusal(problem: .tooLarge))      // it grew meanwhile
    }
}

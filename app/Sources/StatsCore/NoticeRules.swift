// #3442: which programs and services a notice is sent for: a list of rules that is read from the top, and the first one that
// fits decides. And the files of the launchd folders: their names and labels, nothing else of them.

import Darwin
import Foundation

/// "*" is any run of characters, also none, "?" exactly one; case is ignored and the pattern covers the whole text.
/// Every place of the pattern that the text can stand at is one bit, and each character moves all of them at once: a text costs
/// its length times the pattern's length / 64, whatever the two look like.
package struct NoticePattern: Sendable {
    /// For each character of the pattern the places that it leads on from; `any`: for every other character.
    private let steps: [UInt64: [UInt64]], any: [UInt64]
    /// The places with a "*": they stay.
    private let stays: [UInt64], last: Int

    package init(_ pattern: String) {
        var codes: [UInt64?] = [], stars: [Int] = []
        for character in pattern.lowercased() {
            if character == "*" { stars.append(codes.count) } else { codes.append(character == "?" ? nil : Self.code(character)) }
        }
        let none = [UInt64](repeating: 0, count: codes.count / 64 + 1)
        var any = none, stays = none
        for (place, code) in codes.enumerated() where code == nil { any[place / 64] |= 1 << UInt64(place % 64) }
        for place in stars { stays[place / 64] |= 1 << UInt64(place % 64) }
        var steps: [UInt64: [UInt64]] = [:]
        for (place, code) in codes.enumerated() {
            if let code { steps[code, default: any][place / 64] |= 1 << UInt64(place % 64) }
        }
        (self.steps, self.any, self.stays, last) = (steps, any, stays, codes.count)
    }

    /// One number for each character as a person sees it. Those outside ASCII by their hash, which is the same for both ways to
    /// write an accent.
    private static func code(_ character: Character) -> UInt64 {
        character.asciiValue.map(UInt64.init) ?? UInt64(bitPattern: Int64(character.hashValue)) | 1 << 63
    }
    /// Made once for all rules.
    package static func codes(_ text: String) -> [UInt64] { text.lowercased().map(code) }

    package func fits(_ text: String) -> Bool { fits(Self.codes(text)) }
    package func fits(_ codes: [UInt64]) -> Bool {
        var places = [UInt64](repeating: 0, count: stays.count)
        places[0] = 1
        for code in codes {
            let step = steps[code] ?? any
            var carried: UInt64 = 0, left: UInt64 = 0
            for word in places.indices {
                let hit = places[word] & step[word]
                places[word] = hit << 1 | carried | places[word] & stays[word]
                carried = hit >> 63
                left |= places[word]
            }
            if left == 0 { return false }
        }
        return places[last / 64] & 1 << UInt64(last % 64) != 0
    }
}

package struct NoticeRule: Sendable, Equatable {
    package var isIncluded: Bool, pattern: String
    package init(_ isIncluded: Bool, _ pattern: String) { (self.isIncluded, self.pattern) = (isIncluded, pattern) }
    /// With a "/" it is compared with the whole path, else with the name.
    package var isOfPath: Bool { pattern.contains("/") }
}

package struct NoticeRules: Sendable, Equatable {
    /// `longest`: bytes of one pattern.
    package static let most = 200, longest = 1_024
    package static let usual = NoticeRules([NoticeRule(true, "*")])
    package enum Refusal: Sendable, Equatable { case empty, tooLong, tooMany }

    package private(set) var rules: [NoticeRule] = []
    private var patterns: [NoticePattern] = []

    package static func == (one: NoticeRules, other: NoticeRules) -> Bool { one.rules == other.rules }

    /// What could not have been typed is left out.
    package init(_ rules: [NoticeRule]) {
        for rule in rules where self.rules.count < Self.most {
            guard case .success(let rule) = Self.checked(rule) else { continue }
            self.rules.append(rule)
            patterns.append(NoticePattern(rule.pattern))
        }
    }

    private static func checked(_ rule: NoticeRule) -> Result<NoticeRule, Why> {
        let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if pattern.isEmpty { return .failure(Why(refusal: .empty)) }
        if pattern.utf8.count > longest { return .failure(Why(refusal: .tooLong)) }
        return .success(NoticeRule(rule.isIncluded, pattern))
    }
    private struct Why: Error { let refusal: Refusal }

    // MARK: kept

    /// "+" or "-" before each pattern.
    package var stored: [String] { rules.map { ($0.isIncluded ? "+" : "-") + $0.pattern } }
    /// nil, or something else than a list: as at first. An empty list is a list.
    package init(stored: Any?) {
        guard let all = stored as? [Any] else { self = .usual; return }
        self.init(all.lazy.compactMap { $0 as? String }.compactMap { text in
            switch text.first {
            case "+": NoticeRule(true, String(text.dropFirst()))
            case "-": NoticeRule(false, String(text.dropFirst()))
            default: nil
            }
        })
    }

    // MARK: changed

    /// At the top, as the first one that fits decides and "*" fits everything. One with the same pattern is changed where it is.
    @discardableResult
    package mutating func add(_ rule: NoticeRule) -> Refusal? {
        let new: NoticeRule
        switch Self.checked(rule) {
        case .failure(let why): return why.refusal
        case .success(let rule): new = rule
        }
        if let place = rules.firstIndex(where: { $0.pattern.lowercased() == new.pattern.lowercased() }) { return change(place, to: new) }
        guard rules.count < Self.most else { return .tooMany }
        rules.insert(new, at: 0)
        patterns.insert(NoticePattern(new.pattern), at: 0)
        return nil
    }

    @discardableResult
    package mutating func change(_ place: Int, to rule: NoticeRule) -> Refusal? {
        guard rules.indices.contains(place) else { return nil }
        switch Self.checked(rule) {
        case .failure(let why): return why.refusal
        case .success(let rule): (rules[place], patterns[place]) = (rule, NoticePattern(rule.pattern))
        }
        return nil
    }

    package mutating func remove(_ place: Int) {
        guard rules.indices.contains(place) else { return }
        rules.remove(at: place)
        patterns.remove(at: place)
    }

    /// `to`: where it stands afterwards.
    package mutating func move(_ from: Int, to: Int) {
        guard from != to, rules.indices.contains(from), rules.indices.contains(to) else { return }
        rules.insert(rules.remove(at: from), at: to)
        patterns.insert(patterns.remove(at: from), at: to)
    }

    // MARK: asked

    /// The place of the rule that decides. nil: none fits, and there is no notice.
    package func deciding(name: String?, path: String?) -> Int? {
        let name = name.map(NoticePattern.codes), path = path.map(NoticePattern.codes)
        return rules.indices.first { place in
            guard let text = rules[place].isOfPath ? path : name else { return false }
            return patterns[place].fits(text)
        }
    }
    package func allows(name: String?, path: String?) -> Bool { deciding(name: name, path: path).map { rules[$0].isIncluded } ?? false }
}

/// The property lists that lie in the launchd folders: the label by the path of the file.
package struct LaunchFolderFiles: Sendable, Equatable {
    package var files: [String: String] = [:]
    /// The program of each file that was not known before. Only for the name of its maker; nobody keeps it.
    package var programs: [String: String] = [:]
    package init(files: [String: String] = [:], programs: [String: String] = [:]) { (self.files, self.programs) = (files, programs) }

    static let longest = 256

    /// Apple's own folders change only with macOS itself.
    package static func folders(home: String) -> [LaunchFolder] { LaunchFolder.usual(home: home).filter { !$0.place.isApple } }

    /// Only files that are not in `known` are opened. A folder that is there and cannot be read keeps what is known of it.
    @Sendable package static func read(_ folders: [LaunchFolder], known: [String: String]) -> LaunchFolderFiles {
        var found = LaunchFolderFiles()
        for folder in folders {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
                var about = stat()
                if stat(folder.path, &about) == 0 || errno != ENOENT {
                    found.files.merge(known.filter { ($0.key as NSString).deletingLastPathComponent == folder.path }) { old, _ in old }
                }
                continue
            }
            for name in names.filter({ $0.hasSuffix(".plist") && !$0.hasPrefix(".") }).sorted().prefix(LaunchJobReader.mostFiles) {
                let path = folder.path + "/" + name
                if let label = known[path] {
                    found.files[path] = label
                    continue
                }
                let list = autoreleasepool { LaunchPlist.read(path, folder.place) }
                found.files[path] = String((list.label ?? list.file).prefix(longest))
                if let program = list.program, program.hasPrefix("/") { found.programs[path] = program }
            }
        }
        return found
    }

    /// What has to be watched: each folder, or the one above it as long as it is not there.
    @Sendable package static func places(_ folders: [LaunchFolder]) -> [String] {
        folders.map { folder in
            var about = stat()
            return stat(folder.path, &about) == 0 ? folder.path : (folder.path as NSString).deletingLastPathComponent
        }
    }
}

extension LaunchJob {
    /// Only to find this file's row in the tab Services.
    package static func asked(path: String, label: String, isOfMac: Bool) -> LaunchJob {
        LaunchJob(id: path, label: label, domain: isOfMac ? .system : .user, plist: nil, loaded: nil, state: .notTold, isDisabled: nil)
    }
}

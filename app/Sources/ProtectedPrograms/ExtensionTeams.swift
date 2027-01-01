import Foundation

/// #3638: who made the protecting extensions of this Mac. A program of the same team is never acted on, also when the table
/// does not know that team. Nothing is kept: read once for each request, not for each of its programs.
package struct ExtensionTeams: Sendable {
    /// macOS keeps each installed extension here, in a folder of its own.
    package static let place = URL(fileURLWithPath: "/Library/SystemExtensions", isDirectory: true)

    /// For tests: another folder, whose list has another owner, and made-up facts in place of a maker's signature.
    var folder: URL
    var owner: uid_t = 0
    var facts: @Sendable (URL) async -> ProgramFacts

    /// - Parameter limit: for each extension's signature.
    package init(folder: URL = ExtensionTeams.place, limit: TimeInterval = 3) {
        let reader = ProgramReader(ourTeam: nil, person: getuid(), limit: limit, looksFurther: false, installed: { _ in [] })
        self.folder = folder
        facts = { await reader.facts(file: $0, session: .none) }
    }

    /// nil: not known, and then ActionVerdict refuses everything: whose programs must be left alone is anyone's guess. So it is when
    /// the folder or one in it cannot be read. Drivers, cameras and VPNs are extensions too; only one that watches programs or
    /// filters the network gives its team. #3648: where the signature does not tell, macOS' own list does, and then the team
    /// counts whatever the extension is; nil only when that list, its entry or its team is missing too.
    package func read() async -> Set<String>? {
        guard let extensions else { return nil }
        var teams: Set<String> = []
        var listed: [String: String]??   // read once, and only when it is needed
        for file in extensions {
            let facts = await self.facts(file)
            let holds = facts.signature == .valid || facts.signature == .development
            if holds, facts.entitlements.isEmpty || facts.isPlatform { continue }
            if holds, let team = facts.team, !team.isEmpty {
                teams.insert(team)
                continue
            }
            let list = listed ?? installed
            listed = .some(list)
            guard let team = list?[file.deletingLastPathComponent().lastPathComponent] else { return nil }
            teams.insert(team)
        }
        return teams
    }

    /// macOS' list of what it installed, root's alone to change: the team by the name of the extension's folder. nil: the file is not
    /// there, not as macOS makes it, or could have been made by somebody else.
    private var installed: [String: String]? {
        guard let data = Self.list(folder.appendingPathComponent("db.plist").path, owner),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entries = plist["extensions"] as? [[String: Any]] else { return nil }
        var teams: [String: String] = [:], unclear: Set<String> = []
        for entry in entries {
            guard let id = entry["uniqueID"] as? String else { continue }
            guard let team = entry["teamID"] as? String, Self.isTeam(team), teams[id] ?? team == team else { unclear.insert(id); continue }
            teams[id] = team
        }
        return teams.filter { !unclear.contains($0.key) }
    }

    /// As Apple gives them: ten capital letters and numbers.
    private static func isTeam(_ text: String) -> Bool {
        text.utf8.count == 10 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) }
    }

    /// A regular file of its owner's, 1 MB at most (macOS' own has about 2 KB for each extension), with no link in its path.
    private static func list(_ path: String, _ owner: uid_t) -> Data? {
        let most = 1 << 20, file = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var facts = stat()
        guard fstat(file, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG, facts.st_uid == owner, facts.st_mode & (S_IWGRP | S_IWOTH) == 0,
              facts.st_size <= most else { return nil }
        return try? FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: most)
    }

    /// Found by the ending macOS asks of them. What is hidden is not installed yet.
    private var extensions: [URL]? {
        guard let folders = Self.items(in: folder) else { return nil }
        var found: [URL] = []
        for folder in folders {
            guard let isFolder = try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else { return nil }
            guard isFolder else { continue }
            guard let items = Self.items(in: folder) else { return nil }
            found += items.filter { ["systemextension", "dext"].contains($0.pathExtension.lowercased()) }
        }
        return found
    }

    private static func items(in folder: URL) -> [URL]? {
        try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
    }
}

import Foundation

/// #3638: who made the protecting extensions of this Mac. A program of the same team is never acted on, also when the table
/// does not know that team. Nothing is kept: read once for each request, not for each of its programs.
package struct ExtensionTeams: Sendable {
    /// macOS keeps each installed extension here, in a folder of its own.
    package static let place = URL(fileURLWithPath: "/Library/SystemExtensions", isDirectory: true)

    /// Both are for tests: another folder, and made-up facts in place of a maker's signature.
    var folder: URL
    var facts: @Sendable (URL) async -> ProgramFacts

    /// - Parameter limit: for each extension's signature.
    package init(folder: URL = ExtensionTeams.place, limit: TimeInterval = 3) {
        let reader = ProgramReader(ourTeam: nil, person: getuid(), limit: limit, looksFurther: false, installed: { _ in [] })
        self.folder = folder
        facts = { await reader.facts(file: $0, session: .none) }
    }

    /// nil: not known, and then ActionVerdict refuses everything. So it is when the folder or one in it cannot be read, or one
    /// extension's signature cannot, does not hold or is missing: whose programs must be left alone is then anyone's guess.
    /// Drivers, cameras and VPNs are extensions too; only one that watches programs or filters the network gives its team.
    package func read() async -> Set<String>? {
        guard let extensions else { return nil }
        var teams: Set<String> = []
        for file in extensions {
            let facts = await self.facts(file)
            guard facts.signature == .valid || facts.signature == .development else { return nil }
            if facts.entitlements.isEmpty || facts.isPlatform { continue }
            guard let team = facts.team, !team.isEmpty else { return nil }
            teams.insert(team)
        }
        return teams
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

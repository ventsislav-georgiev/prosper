import Foundation
import StatsCore

/// #3124: which programs the View menu keeps out of the list. A rule hides rows and nothing else: the totals, the graphs, the
/// groups and the leaders are still of the whole Mac. The raw value is what is stored.
enum ProcessHideRule: String, CaseIterable, Sendable {
    case others, macOS

    var title: String {
        switch self {
        case .others: "Hide Other Users' Processes"
        case .macOS: "Hide Apple's System Processes"
        }
    }

    var tip: String {
        switch self {
        case .others: "Show only the programs that run as you"
        case .macOS: "Leave out the programs that are part of macOS, whoever runs them"
        }
    }

    /// The kernel tells the user's number for every row, so one whose user has no name is another user's.
    func hides(_ row: ProcessRow, ownUser: uid_t = ProcessCellContent.ownUser) -> Bool {
        switch self {
        case .others: row.userID != ownUser
        case .macOS: ProcessRowTraits.isOfMacOS(row)
        }
    }

    /// As they were kept. What has another shape, or a name of a newer version, is passed over.
    static func on(stored: Any?) -> Set<ProcessHideRule> {
        Set((stored as? [Any] ?? []).compactMap { ($0 as? String).flatMap(ProcessHideRule.init(rawValue:)) })
    }

    /// In the menu's order: "Hide Other Users' Processes and Hide Apple's System Processes".
    static func names(_ on: Set<ProcessHideRule>) -> String { allCases.filter(on.contains).map(\.title).joined(separator: " and ") }
}

extension Set<ProcessHideRule> {
    /// The programs of a reading that at least one of the rules hides.
    func hidden(in rows: [ProcessRow]) -> Set<ProcessIdentity> {
        isEmpty ? [] : Set<ProcessIdentity>(rows.lazy.filter { row in contains { $0.hides(row) } }.map(\.id))
    }
}

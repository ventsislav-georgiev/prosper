// #2689 (docs/prosper-as-library.md section 3 step 5, phase 5b): the dch limits DchListRow decodes by, split out of
// AgentModelEffort.swift and SessionGroup (AgentIslandModel.swift), which stay in ProsperApp and forward to these.

import Foundation

/// The model label's cap: AgentModelEffort.maxModelLength forwards here, DchListRow.maxModelBytes reads it.
package enum DchModelLimits {
    package static let maxModelLength = 128
}

/// A dch group name, as dch keeps it (#1755 contract). SessionGroup's statics of the same names forward here.
package enum DchGroupName {
    /// dch's cap: a name is 1-32 bytes.
    package static let maxNameBytes = 32
    /// #1801: dch 1.132.0 skips a group named like one of its own tabs (trimmed, any case).
    package static let reservedKeys: Set<String> = ["sessions", "history"]
    package static func isReserved(_ name: String) -> Bool { reservedKeys.contains(nameKey(name)) }

    /// A name as dch and the editor compare it: trimmed, ignoring case.
    package static func nameKey(_ name: String) -> String { name.trimmingCharacters(in: .whitespaces).lowercased() }

    /// A name dch keeps: 1-32 bytes once trimmed, no "=" (dch splits the line at the first one), no control character,
    /// not one of its own tab names.
    package static func validName(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return (1...maxNameBytes).contains(n.utf8.count) && !isReserved(n) && !n.unicodeScalars.contains { $0 == "=" || $0.value < 0x20 || $0.value == 0x7F }
    }
}

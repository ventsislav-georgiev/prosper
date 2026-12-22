// #2689 (docs/prosper-as-library.md section 3 step 5, phase 5b): the dch limits DchListRow decodes by, split out of
// AgentModelEffort.swift and SessionGroup (AgentIslandModel.swift), which stay in ProsperApp and forward to these.

import Foundation

/// The model label's cap: AgentModelEffort.maxModelLength forwards here, DchListRow.maxModelBytes reads it.
package enum DchModelLimits {
    package static let maxModelLength = 128
    /// #2799: moved down from DCHControlSessions.effortLevels, which forwards here (the decode of `meta.claude` needs it).
    package static let effortLevels = ["low", "medium", "high", "xhigh", "max"]
    private static let allowedModelScalars: Set<UInt32> = Set(
        Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:@/-".unicodeScalars).map { $0.value })

    /// #1216 (moved down by #2799): a model id reaches row text, so only ASCII letters, digits and . _ : @ / - are kept
    /// (checked per scalar), 1...maxModelLength bytes; any other id reads as no model, never as a cleaned or cut one.
    package static func isModelID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= maxModelLength
            && id.unicodeScalars.allSatisfy { allowedModelScalars.contains($0.value) }
    }

    /// #2466 (moved down by #2799): `id` without ONE trailing "[...]" (letters and digits only, e.g. "[1m]"), which is not
    /// part of the id; any other text as given (`isModelID` then refuses its brackets).
    package static func unsuffixed(_ id: String) -> String {
        guard id.hasSuffix("]"), let lb = id.lastIndex(of: "["), lb > id.startIndex else { return id }
        let inner = id[id.index(after: lb)..<id.index(before: id.endIndex)]
        guard !inner.isEmpty, inner.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)) })
        else { return id }
        return String(id[..<lb])
    }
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

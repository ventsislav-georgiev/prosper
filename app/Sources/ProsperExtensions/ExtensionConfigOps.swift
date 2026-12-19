import Foundation

/// #2731 (#2687 phase 4): the host.config op table ExtensionHost checks before it calls
/// `ExtensionHostServices.managedConfigCall`: which ops exist and which wait for the consent sheet, plus the inert
/// answer Lua gets when a call is refused. Moved from the app's ManagedConfigLua, which forwards here.
/// A host's services return `.standard` by default (the protocol extension), so no host restates the table.
/// #2760: public as a type with `standard` (ExtensionHostServices.configOps names it); the rest stays `package`.
public struct ExtensionConfigOps: Sendable {
    package var operations: Set<String>
    package var writes: @Sendable (String) -> Bool

    package init(operations: Set<String>, writes: @escaping @Sendable (String) -> Bool) {
        self.operations = operations
        self.writes = writes
    }

    /// Prosper's table (spec 2.7).
    public static let standard = ExtensionConfigOps(
        operations: ["plan", "apply", "status", "remove", "repair"],
        // apply / remove / repair wait for the consent sheet.
        writes: { op in op == "apply" || op == "remove" || op == "repair" })

    /// What an untrusted extension (and a host without the service) gets: the shape of a real
    /// answer, with nothing done.
    package static func inert(_ op: String, message: String = "not permitted") -> String {
        switch op {
        case "plan": return encode(["ok": false, "files": [Any](), "pieces": [Any](), "refused": [Any](), "message": message])
        case "status": return "[]"
        default: return encode(["ok": false, "status": "refused", "applied": [Any](), "removed": [Any](), "refused": [Any](),
                                "pieces": [Any](), "message": message])
        }
    }

    package static func encode(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

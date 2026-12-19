import Foundation

// #2731 (#2687 phase 4): moved from ManagedConfigModel.swift; ExtensionHost hands it to managedConfigCall.

/// Who owns a set of pieces. The owner id is the extension id, never a caller argument (spec 2.7).
package struct ManagedConfigOwner: Sendable, Equatable {
    package var id: String
    package var version: String
    /// `kitconfig:` resolves to `<configHome>/<kitSlug>/`; `[a-z0-9-]+`.
    package var kitSlug: String? = nil
    /// The extension's own dir: the `ext:` root, read-only.
    package var extensionDir: URL? = nil
    /// #1235 (B-INFO-6): the manifest's display name for the consent sheet's title (outside data, sanitized
    /// where shown). nil: the sheet shows the id. Shown only; never part of a path or a record.
    package var displayName: String? = nil
    /// n51: true only for a kit's owner; the env and bypass slots of the JSON allowlist are open to it alone.
    package var isKit = false

    /// The memberwise init a `package` struct no longer gets implicitly outside its module.
    package init(id: String, version: String, kitSlug: String? = nil, extensionDir: URL? = nil,
                 displayName: String? = nil, isKit: Bool = false) {
        self.id = id
        self.version = version
        self.kitSlug = kitSlug
        self.extensionDir = extensionDir
        self.displayName = displayName
        self.isKit = isKit
    }

    /// #1245: one owner is one id; a version, slug, dir or display name never splits it in two.
    package static func == (l: Self, r: Self) -> Bool { l.id == r.id }
}

import Foundation

// #2731 (#2687 phase 4): moved from ManagedConfigModel.swift; ExtensionHost hands it to managedConfigCall.

/// Who owns a set of pieces. The owner id is the extension id, never a caller argument (spec 2.7).
/// #2760: public as a type (ExtensionHostServices.managedConfigCall names it); its members stay `package`.
public struct ManagedConfigOwner: Sendable, Equatable {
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
    public static func == (l: Self, r: Self) -> Bool { l.id == r.id }   // #2760: public, the type is
}

// #2733: moved from the app's managed-config Lua file; the registry core builds it.
extension LoadedExtension {
    /// The owner every managed piece of this extension carries (spec 2.7): its id, manifest version,
    /// its `name` as the `kitconfig:` slug, its dir as the `ext:` root, its `title` as the consent sheet's display name
    /// (#1235: outside data, cleaned where the sheet shows it, the id always under it).
    package var managedConfigOwner: ManagedConfigOwner {
        ManagedConfigOwner(id: id, version: manifest.extension.version, kitSlug: manifest.extension.name, extensionDir: directory,
                           displayName: manifest.extension.title)
    }
}

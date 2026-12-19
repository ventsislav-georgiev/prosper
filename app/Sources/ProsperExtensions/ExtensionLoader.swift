import Foundation
import ProsperEngineKernel
import TOMLDecoder

/// A manifest parsed + validated against the host, paired with its on-disk
/// location. Produced by `ExtensionLoader`; the Lua entry point is not yet run.
package struct LoadedExtension: Sendable, Equatable {
    package let manifest: ExtensionManifest
    package let directory: URL
    package let isSystem: Bool

    /// #2687: the memberwise init, `package` (the synthesized one is internal; the registry builds one).
    package init(manifest: ExtensionManifest, directory: URL, isSystem: Bool) {
        self.manifest = manifest
        self.directory = directory
        self.isSystem = isSystem
    }

    package var id: String { manifest.extension.id }
    /// Absolute path to the Lua entry file (loaded lazily on first activation).
    package var entryURL: URL { directory.appendingPathComponent(manifest.extension.entry.main) }
}

package enum ExtensionLoadError: Error, Equatable {
    case manifestMissing(URL)
    /// Opening or reading the file failed (local, can be transient: not remembered as a refusal of a package).
    case unreadable(String)
    /// The bytes are not valid UTF-8 (a property of the package itself).
    case invalidUTF8(String)
    case parse(String)
    /// Extension requires a newer host than we are.
    case incompatibleHost(need: String, have: String)
    /// Extension targets an API level this host does not implement.
    case unsupportedAPILevel(need: Int, max: Int)
    case entryMissing(String)
    /// #1548: the id is one of the app's own pref words (ExtensionLoader.reservedIDs).
    case reservedID(String)
}

/// #984 (QA #160): what the Settings list and the marketplace show for a refused manifest: fixed sentences. A parse
/// failure shows the guard's own reason (#883, #1082) when it is one, else one sentence: the parser's text never.
extension ExtensionLoadError: LocalizedError {
    package static let unreadableManifest = "The extension's manifest could not be read."
    /// The reasons the guard and the bounded read give; nothing else in `.parse` is shown.
    package static let guardReasons: Set<String> = [
        String(describing: TOMLGuard.Rejected(limit: .size)),
        String(describing: TOMLGuard.Rejected(limit: .depth)),
        String(describing: TOMLGuard.Rejected(limit: .unterminatedString)),
        BoundedFileRead.Failure.tooLarge(ExtensionLoader.manifestFileName, limit: TOMLGuard.maxBytes).description,
    ]

    package var errorDescription: String? {
        switch self {
        case .manifestMissing: "The extension's folder has no extension.toml."
        case .unreadable: Self.unreadableManifest
        case .invalidUTF8: "The extension's manifest is not valid UTF-8."
        case .parse(let why): Self.guardReasons.contains(why) ? why : Self.unreadableManifest
        case let .incompatibleHost(need, have):
            "The extension needs Prosper \(OutsideText.shown(need, max: 24)) or newer; this is \(have)."
        case let .unsupportedAPILevel(need, max):
            "The extension needs extension API level \(need); this Prosper supports up to \(max)."
        case .entryMissing(let main): "The extension's entry file \(OutsideText.shown(main, max: 80)) is missing."
        case .reservedID(let id): "The extension's id \(OutsideText.shown(id, max: 80)) is reserved for Prosper's own settings."
        }
    }
}

/// Reads + validates `extension.toml` from a directory. Static-first: this runs
/// at discovery time, before any Lua executes (see docs/ADR-002-extensibility.md).
package enum ExtensionLoader {

    /// Highest extension API level this host implements.
    package static let supportedAPILevel = 1
    /// #2658: highest API level a native half (a mode (b) app's ProsperExtension dict) may name: the v2 host data API
    /// over XPC (docs/extension-api-v2.md section 2). The Lua tier stays at `supportedAPILevel` until v2 Lua lands.
    package static let supportedNativeAPILevel = 2

    package static let manifestFileName = "extension.toml"

    /// #1548: the words after "ext." in the app's own pref keys ("ext.timers.v1", "ext.collapse.user"...). An extension
    /// whose id is one of them would read and write those keys (the key is "ext.<id>.<key>", #1542). A test keeps this
    /// equal to what the sources hold. Compared ignoring case, like the folder names.
    package static let reservedIDs: Set<String> = ["collapse", "timers"]

    package static func load(
        directory: URL,
        isSystem: Bool,
        hostVersion: String
    ) throws -> LoadedExtension {
        let manifestURL = directory.appendingPathComponent(manifestFileName)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw ExtensionLoadError.manifestMissing(manifestURL)
        }
        let text = try readManifest(manifestURL)
        let manifest: ExtensionManifest
        do {
            manifest = try TOMLDecoder().decodeGuarded(ExtensionManifest.self, from: text)
        } catch {
            throw ExtensionLoadError.parse(String(describing: error))
        }
        try validate(manifest, hostVersion: hostVersion)
        // #1548: every entry point (install, market, hand-placed folder at discovery) loads through here.
        if reservedIDs.contains(manifest.extension.id.lowercased()) { throw ExtensionLoadError.reservedID(manifest.extension.id) }

        let loaded = LoadedExtension(manifest: manifest, directory: directory, isSystem: isSystem)
        guard FileManager.default.fileExists(atPath: loaded.entryURL.path) else {
            throw ExtensionLoadError.entryMissing(manifest.extension.entry.main)
        }
        return loaded
    }

    /// #883: the one way an extension.toml is read. At most `TOMLGuard.maxBytes + 1` bytes are
    /// read, so a larger file (a 4 MiB market tarball can inflate to any size) is refused with a
    /// reason naming the size limit without being held whole; the nesting cap is `decodeGuarded`.
    /// #1082: through `BoundedFileRead`, so a pipe, socket, device or folder is refused without blocking.
    package static func readManifest(_ url: URL) throws -> String {
        let bytes: Data
        do {
            bytes = try BoundedFileRead.data(url, maxBytes: TOMLGuard.maxBytes)
        } catch let failure as BoundedFileRead.Failure {
            if case .tooLarge = failure { throw ExtensionLoadError.parse(failure.description) }
            throw ExtensionLoadError.unreadable(failure.description)
        }
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw ExtensionLoadError.invalidUTF8("extension.toml is not valid UTF-8")
        }
        return text
    }

    package static func validate(_ manifest: ExtensionManifest, hostVersion: String) throws {
        let host = manifest.extension.host
        if !hostMeets(host.min_version, hostVersion: hostVersion) {
            throw ExtensionLoadError.incompatibleHost(need: host.min_version, have: hostVersion)
        }
        if host.api_level > supportedAPILevel {
            throw ExtensionLoadError.unsupportedAPILevel(need: host.api_level, max: supportedAPILevel)
        }
    }

    /// Whether this Prosper (`hostVersion`) meets a `min_version` floor. Development / unstamped bundles report 0.0.0
    /// (the scripts/Info.plist placeholder used when PROSPER_VERSION is unset, e.g. a local bundle.sh run). Treat that
    /// as a dev host that satisfies any floor so local bundles load every extension; released builds carry a real
    /// version and still enforce each extension's min_version. #2658: a mode (b) app's min_prosper uses it too.
    package static func hostMeets(_ minVersion: String, hostVersion: String) -> Bool {
        let hostVer = SemanticVersion(hostVersion)
        return hostVer == SemanticVersion("0.0.0") || !(hostVer < SemanticVersion(minVersion))
    }
}

/// Minimal semver (major.minor.patch) for host-compatibility checks. Ignores
/// pre-release/build metadata — sufficient for a min-version floor.
package struct SemanticVersion: Comparable, Equatable {
    package let major: Int, minor: Int, patch: Int

    package init(_ string: String) {
        // Strip any pre-release/build suffix, then split numeric components.
        let core = string.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? string
        let parts = core.split(separator: ".").map { Int($0) ?? 0 }
        major = parts.count > 0 ? parts[0] : 0
        minor = parts.count > 1 ? parts[1] : 0
        patch = parts.count > 2 ? parts[2] : 0
    }

    package static func < (l: SemanticVersion, r: SemanticVersion) -> Bool {
        (l.major, l.minor, l.patch) < (r.major, r.minor, r.patch)
    }
}

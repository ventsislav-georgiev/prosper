import Darwin
import Foundation
import UniformTypeIdentifiers

/// #3474: whether opening a file from Finder runs something. A program that Finder opens runs outside of the agent's limits, and
/// no question about an app comes before it. The type of the file decides, never the name that is shown.
package struct AppOpens: Sendable {
    package enum Kind: Equatable, Sendable { case program, harmless, unknown }
    /// Asked with the real path, only when something is about to be opened.
    package var kind: @Sendable (_ path: String) -> Kind
    package init(kind: @escaping @Sendable (String) -> Kind) { self.kind = kind }
    package static let live = AppOpens(kind: { look($0) })

    private static func look(_ path: String) -> Kind {
        var info = Darwin.stat()
        guard stat(path, &info) == 0 else { return .unknown }
        let isFolder = info.st_mode & S_IFMT == S_IFDIR
        guard isFolder || info.st_mode & S_IFMT == S_IFREG else { return .unknown }
        // This one file is opened by an app of its own choice.
        if getxattr(path, "com.apple.LaunchServices.OpenWith", nil, 0, 0, 0) >= 0 { return .unknown }
        guard let found = try? URL(fileURLWithPath: path, isDirectory: isFolder).resourceValues(forKeys: [.contentTypeKey, .isPackageKey]), let type = found.contentType,
              let isPackage = found.isPackage else { return .unknown }
        return kind(of: type, isFolder: isFolder, isPackage: isPackage, mayRun: info.st_mode & 0o111 != 0)
    }

    /// `mayRun`: its execute bit is set. #3483: on a USB or network disk every file can have it, so alone it says only that this may be
    /// a program. A file without an ending gets its type from that bit.
    static func kind(of type: UTType, isFolder: Bool, isPackage: Bool, mayRun: Bool = false) -> Kind {
        if !isFolder, mayRun, type == .unixExecutable { return .unknown }
        if programs.contains(where: type.conforms(to:)) { return .program }
        if isFolder, !isPackage { return .harmless }
        if !isFolder, mayRun { return .unknown }
        return type.isDynamic || nothing.contains(type) || elsewhere.contains(where: type.conforms(to:)) ? .unknown : .harmless
    }

    /// An .app is a bundle, and so are most plug-ins and installers. The names are those of macOS for what has no name in UTType.
    private static let programs: [UTType] = [.application, .executable, .script, .bundle, .diskImage] + named.compactMap { UTType($0) }
    /// One that macOS does not know falls out of `programs` in silence: a row looks at each.
    static let named = [
        "com.apple.installer-package-archive", "com.apple.installer-distribution-package", "com.apple.automator-workflow", "com.apple.terminal.settings", "com.apple.terminal.session",
        "com.apple.shortcut", "com.apple.shortcuts.workflow-file", "com.apple.mobileconfig", "com.apple.safari.extension",
    ]
    /// They say nothing about the file.
    private static let nothing: Set<UTType> = [.item, .content, .data, .directory, .folder, .package]
    /// They open something else.
    private static let elsewhere: [UTType] = [.aliasFile, .symbolicLink, .internetLocation]
}

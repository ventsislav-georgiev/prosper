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
        if !isFolder, info.st_mode & 0o111 != 0 { return .program }
        // This one file is opened by an app of its own choice.
        if getxattr(path, "com.apple.LaunchServices.OpenWith", nil, 0, 0, 0) >= 0 { return .unknown }
        guard let found = try? URL(fileURLWithPath: path, isDirectory: isFolder).resourceValues(forKeys: [.contentTypeKey, .isPackageKey]), let type = found.contentType,
              let isPackage = found.isPackage else { return .unknown }
        return kind(of: type, isFolder: isFolder, isPackage: isPackage)
    }

    static func kind(of type: UTType, isFolder: Bool, isPackage: Bool) -> Kind {
        if programs.contains(where: type.conforms(to:)) { return .program }
        if isFolder, !isPackage { return .harmless }
        return type.isDynamic || nothing.contains(type) || elsewhere.contains(where: type.conforms(to:)) ? .unknown : .harmless
    }

    /// An .app is a bundle, and so are most plug-ins and installers. The names are those of macOS for what has no name in UTType.
    private static let programs: [UTType] = [.application, .executable, .script, .bundle, .diskImage] + [
        "com.apple.installer-package-archive", "com.apple.installer-distribution-package", "com.apple.automator-workflow", "com.apple.terminal.settings", "com.apple.terminal.session",
        "com.apple.shortcut", "com.apple.shortcuts.workflow-file", "com.apple.mobileconfig", "com.apple.safari.extension",
    ].compactMap { UTType($0) }
    /// They say nothing about the file.
    private static let nothing: Set<UTType> = [.item, .content, .data, .directory, .folder, .package]
    /// They open something else.
    private static let elsewhere: [UTType] = [.aliasFile, .symbolicLink, .internetLocation]
}

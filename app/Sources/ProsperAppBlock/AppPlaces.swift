import Darwin
import Foundation

/// #3460: whether a file lies in the session's folder, after every link on the way to it is followed.
package struct AppPlaces: Sendable {
    /// The real path of something that is there, or of a new file in a folder that is; nil: it cannot be told.
    package var real: @Sendable (_ path: String) -> String?
    package init(real: @escaping @Sendable (String) -> String?) { self.real = real }
    package static let live = AppPlaces(real: { follow($0) })

    enum Answer: Equatable { case inside, outside(real: String), unknown }

    func found(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0"), let file = real(path), file.hasPrefix("/") else { return nil }
        return file
    }

    func judge(_ path: String, in folder: String?) -> Answer {
        guard let file = found(path) else { return .unknown }
        // The whole disk is nobody's work folder.
        guard let folder, folder.hasPrefix("/"), let home = real(folder), home != "/" else { return .outside(real: file) }
        let parts = file.split(separator: "/"), root = home.split(separator: "/")
        return !root.isEmpty && parts.starts(with: root) ? .inside : .outside(real: file)
    }

    private static func follow(_ path: String) -> String? {
        if let found = resolved(path) { return found }
        guard errno == ENOENT else { return nil }
        // A link that leads nowhere is there, and a file saved through it would land at its other end.
        var info = Darwin.stat()
        if lstat(path, &info) == 0 { return nil }
        let name = (path as NSString).lastPathComponent, parent = (path as NSString).deletingLastPathComponent
        guard !path.hasSuffix("/"), !name.isEmpty, name != ".", name != "..", let folder = resolved(parent) else { return nil }
        return folder == "/" ? "/" + name : folder + "/" + name
    }

    private static func resolved(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(validatingCString: real)
    }
}

import Foundation

// #2687 (docs/prosper-as-library.md section 3 step 14, phase 1): moved from ExtensionLoader.swift to the kernel, so the
// extensions component and every app reader share one bounded read (and the FS watcher can use it from the kernel).

/// #1082: the one bounded read of a file an extension ships or names. The path is resolved and must be a
/// regular file (a pipe, socket, device or folder is refused without blocking: the open is O_NONBLOCK and the
/// type is checked again on the open descriptor); at most `maxBytes + 1` bytes are read, so a larger file is
/// refused with a reason naming it and the limit, never held whole. One cap per kind:
package enum BoundedFileRead {
    /// An extension's entry Lua (ExtensionRegistry's two VM spawns). The largest built-in is 54 KB.
    package static let entryLuaMaxBytes = 4 << 20
    /// A contributed theme.json (the marketplace preview). The largest built-in is 1.1 KB.
    package static let themeJSONMaxBytes = 1 << 20
    /// host.fs.read (FSReads.read), the cap it already had.
    package static let fsReadMaxBytes = 1 << 20
    /// A snippets JSON the user picks to import.
    package static let snippetImportMaxBytes = 16 << 20
    /// An Agent Kit seed source (the kit seed reader, ext: root): hand-written markdown or config a kit author ships and
    /// Prosper copies once. No seed ships in the repo and a few KB is usual; 1 MiB is 100x that and as large as host.fs.read.
    package static let kitSeedMaxBytes = 1 << 20
    /// The `.prosper-kit` owner marker: the owner id and a newline (tens of bytes); 1 KiB leaves room for any slug.
    package static let kitMarkerMaxBytes = 1 << 10

    package enum Failure: Error, Equatable, CustomStringConvertible {
        case unreadable(String)
        case notRegularFile(String)
        case tooLarge(String, limit: Int)
        case invalidUTF8(String)

        package var description: String {
            switch self {
            case .unreadable(let why): why
            case .notRegularFile(let name): "\(name) is not a regular file"
            case .tooLarge(let name, let limit): "\(name) is over the \(limit)-byte size limit"
            case .invalidUTF8(let name): "\(name) is not valid UTF-8"
            }
        }
    }

    package static func data(_ url: URL, maxBytes: Int) throws -> Data {
        precondition(maxBytes >= 0 && maxBytes < Int.max, "cap out of range")
        let name = url.lastPathComponent, path = url.path
        func unreadable() -> Failure { .unreadable("\(name) can't be read: \(String(cString: strerror(errno)))") }
        var st = stat()
        // stat follows links, so a link to a pipe is refused here too and a device is never opened.
        guard stat(path, &st) == 0 else { throw unreadable() }
        guard st.st_mode & S_IFMT == S_IFREG else { throw Failure.notRegularFile(name) }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw unreadable() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        // Swapped for a pipe between stat and open: the non-blocking open returned at once, refuse it here.
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw Failure.notRegularFile(name) }
        let bytes: Data
        do { bytes = try handle.read(upToCount: maxBytes + 1) ?? Data() } catch {
            throw Failure.unreadable("\(name) can't be read: \(error.localizedDescription)")
        }
        guard bytes.count <= maxBytes else { throw Failure.tooLarge(name, limit: maxBytes) }
        return bytes
    }

    package static func text(_ url: URL, maxBytes: Int) throws -> String {
        guard let text = String(data: try data(url, maxBytes: maxBytes), encoding: .utf8) else {
            throw Failure.invalidUTF8(url.lastPathComponent)
        }
        return text
    }
}

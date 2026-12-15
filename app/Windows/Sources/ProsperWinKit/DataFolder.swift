// The Prosper data folder on Windows (#2568, docs/windows-app-design.md section 4 "Data folder"):
// `%LOCALAPPDATA%\Prosper`, resolved with SHGetKnownFolderPath(FOLDERID_LocalAppData), holding
//
//   clipboard\      the ClipboardStore's dir
//   logs\
//   settings.json   (W10)
//   snippets.json   (W9; the Mac's ~/.config/prosper/snippets.json)
//   device.key      the DPAPI-sealed device key (WindowsDeviceKey.swift)
//
// The parent is a seam: tests and `Prosper.exe --selftest` pass a temp folder, never the real %LOCALAPPDATA%\Prosper. The
// paths are plain Foundation, so the type builds on the Mac too; only `localAppData()` and `standard()` are Win32.
import Foundation

#if os(Windows)
import WinSDK
#endif

public struct DataFolder: Sendable {
    public enum FolderError: Error, Equatable {
        /// SHGetKnownFolderPath failed with this HRESULT.
        case knownFolder(Int32)
    }

    /// `<parent>\Prosper`.
    public let root: URL

    /// The data folder `Prosper` under `parent` (on Windows, %LOCALAPPDATA%; in tests, a temp folder).
    public init(parent: URL) {
        root = parent.appendingPathComponent("Prosper", isDirectory: true)
    }

    public var clipboardDir: URL { root.appendingPathComponent("clipboard", isDirectory: true) }
    public var logsDir: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var settingsFile: URL { root.appendingPathComponent("settings.json", isDirectory: false) }
    public var snippetsFile: URL { root.appendingPathComponent("snippets.json", isDirectory: false) }
    public var deviceKeyFile: URL { root.appendingPathComponent("device.key", isDirectory: false) }

    /// Creates the root, clipboard\ and logs\ when missing (first use); an existing folder is left as it is. Throws
    /// what FileManager throws (for example a file where a folder should be).
    @discardableResult
    public func create() throws -> DataFolder {
        for dir in [root, clipboardDir, logsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return self
    }

    #if os(Windows)
    /// %LOCALAPPDATA% from SHGetKnownFolderPath(FOLDERID_LocalAppData, KF_FLAG_DEFAULT): the shell's answer, not the
    /// environment variable (which a parent process can change). The PWSTR the shell allocates is freed with
    /// CoTaskMemFree on every path, failure included (the documented contract).
    public static func localAppData() throws -> URL {
        var folderId = Win32.folderIdLocalAppData
        var path: PWSTR?
        let result = SHGetKnownFolderPath(&folderId, Win32.kfFlagDefault, nil, &path)
        defer { CoTaskMemFree(path) }
        guard result >= 0, let path else { throw FolderError.knownFolder(result) }
        return URL(fileURLWithPath: String(decodingCString: path, as: UTF16.self), isDirectory: true)
    }

    /// The app's data folder, `%LOCALAPPDATA%\Prosper`. Not created: call `create()`.
    public static func standard() throws -> DataFolder {
        DataFolder(parent: try localAppData())
    }
    #endif
}

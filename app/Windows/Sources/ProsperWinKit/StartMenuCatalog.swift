// The Start-menu app index (#2575, W6; docs/windows-app-design.md section 4 "App index" and section 6 row W6).
//
//   StartMenuCatalog        the walk, roots in and entries out: every .lnk, .url and .appref-ms under the roots,
//                           named by the file name without its extension, "Uninstall *" skipped, deduped by name
//                           with the first root winning. Plain Foundation, so the tests run it over a temp folder of
//                           empty fake shortcut files on the Mac and on the Windows runner.
//   StartMenuCatalogSource  the AppCatalogSource ProsperCore's AppCatalog is built over, as the Mac AppIndex builds
//                           its AppCatalog over MacAppCatalogSource. `live` reads the two Programs folders with
//                           SHGetKnownFolderPath on Windows (per-user first); on the Mac it has no roots.
//   StartMenuLaunch         Enter's open: ShellExecuteW(nil, "open", <the shortcut>, nil, nil, SW_SHOWNORMAL) on the
//                           shortcut itself, no target resolution, and the reading of its return (<= 32 a failure).
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

public enum StartMenuCatalog {
    /// The shortcut kinds listed, lowercased, without the dot.
    public static let extensions = ["lnk", "url", "appref-ms"]
    /// Folder depth walked below a root (a root's own files are depth 0). The Start menu nests two or three deep; the
    /// cap stops a junction loop.
    public static let maxDepth = 8
    /// Directory items looked at over all roots in one scan, so a huge or looping tree cannot stall the popup's show.
    public static let maxItems = 20_000

    /// The name the launcher shows for `fileName`, or nil when the file is not listed: not a .lnk, .url or
    /// .appref-ms (desktop.ini among them), an empty name, or an uninstaller ("Uninstall *", any case).
    public static func displayName(forFileName fileName: String) -> String? {
        let lower = fileName.lowercased()
        guard let ext = extensions.first(where: { lower.hasSuffix("." + $0) }) else { return nil }
        let name = String(fileName.dropLast(ext.count + 1)).trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return nil }
        if name.lowercased().hasPrefix("uninstall ") { return nil }
        return name
    }

    /// The roots in dedupe order: per-user first, so a user's own shortcut wins over an all-users one of the same
    /// name (the design's precedence; Explorer's Start menu shows the two merged). Nil roots are left out.
    public static func orderedRoots(perUser: URL?, allUsers: URL?) -> [URL] {
        [perUser, allUsers].compactMap { $0 }
    }

    /// Every listed shortcut under `roots`, walked recursively (sub-folders sorted by name, so the result does not
    /// depend on the file system's order), deduped by lowercased display name with the earlier root winning, sorted by
    /// name. A root or folder that cannot be read is skipped; a symbolic link to a folder is not followed. Folders
    /// deeper than `maxDepth` and items past `maxItems` are not looked at (the caps are parameters for the tests).
    public static func scan(roots: [URL], maxDepth: Int = StartMenuCatalog.maxDepth,
                            maxItems: Int = StartMenuCatalog.maxItems) -> [AppEntry] {
        let fileManager = FileManager.default
        var byName: [String: AppEntry] = [:]
        var visited = 0

        func walk(_ dir: URL, depth: Int) {
            guard depth <= maxDepth else { return }
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
            guard let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else {
                return
            }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard visited < maxItems else { return }
                visited += 1
                let values = try? item.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    if values?.isSymbolicLink != true { walk(item, depth: depth + 1) }
                    continue
                }
                guard let name = displayName(forFileName: item.lastPathComponent) else { continue }
                let key = name.lowercased()
                if byName[key] == nil { byName[key] = AppEntry(name: name, url: item, bundleId: nil) }
            }
        }

        for root in roots { walk(root, depth: 0) }
        return byName.values.sorted {
            let left = $0.name.lowercased(), right = $1.name.lowercased()
            return left != right ? left < right : $0.name < $1.name
        }
    }

    #if os(Windows)
    /// A known folder's path from SHGetKnownFolderPath(KF_FLAG_DEFAULT), the PWSTR freed with CoTaskMemFree on every
    /// path (as DataFolder.localAppData does). Nil when the shell has no such folder for this user.
    static func knownFolder(_ id: GUID) -> URL? {
        var folderId = id
        var path: PWSTR?
        let result = SHGetKnownFolderPath(&folderId, Win32.kfFlagDefault, nil, &path)
        defer { CoTaskMemFree(path) }
        guard result >= 0, let path else { return nil }
        return URL(fileURLWithPath: String(decodingCString: path, as: UTF16.self), isDirectory: true)
    }

    /// The two Start-menu Programs folders, per-user (FOLDERID_Programs) first, all-users (FOLDERID_CommonPrograms)
    /// second.
    public static func liveRoots() -> [URL] {
        orderedRoots(perUser: knownFolder(Win32.folderIdPrograms), allUsers: knownFolder(Win32.folderIdCommonPrograms))
    }
    #endif
}

/// #2575: the Start menu as ProsperCore's `AppCatalogSource`.
public struct StartMenuCatalogSource: AppCatalogSource {
    private let roots: @Sendable () -> [URL]

    /// `roots` is asked on every scan (tests: a temp folder; the app: the known folders).
    public init(roots: @escaping @Sendable () -> [URL]) {
        self.roots = roots
    }

    public func scan() -> [AppEntry] { StartMenuCatalog.scan(roots: roots()) }

    /// The real Start menu on Windows; no roots (no apps) on the Mac.
    public static var live: StartMenuCatalogSource {
        #if os(Windows)
        return StartMenuCatalogSource(roots: { StartMenuCatalog.liveRoots() })
        #else
        return StartMenuCatalogSource(roots: { [] })
        #endif
    }
}

/// #2575: Enter's open on an app row.
public enum StartMenuLaunch {
    /// ShellExecuteW's return is an HINSTANCE kept for 16-bit compatibility: greater than 32 is success, 32 or less an
    /// error code.
    public static let maxErrorCode = 32

    /// Nil when `code` (ShellExecuteW's return as an integer) is a success, else the line the popup shows.
    public static func failure(code: Int, shortcut: URL) -> String? {
        guard code <= maxErrorCode else { return nil }
        let name = StartMenuCatalog.displayName(forFileName: shortcut.lastPathComponent) ?? shortcut.lastPathComponent
        return "Could not open \(name): \(reason(code: code)) (ShellExecuteW returned \(code))"
    }

    /// The documented ShellExecute error codes in words (shellapi.h SE_ERR_*, winerror.h).
    static func reason(code: Int) -> String {
        switch code {
        case 0, 8: return "out of memory or resources"
        case 2: return "the shortcut was not found"
        case 3: return "its folder was not found"
        case 5: return "access was denied"
        case 11: return "the target is not a valid program"
        case 26: return "a sharing violation"
        case 27: return "the file association is incomplete"
        case 28, 29, 30: return "the DDE request failed"
        case 31: return "no application is associated with it"
        case 32: return "a DLL was not found"
        default: return "error \(code)"
        }
    }

    /// The Windows form of a file URL's path: a leading "/" before a drive letter dropped ("/C:/x" to "C:\x"), every
    /// "/" a "\". Foundation on Windows may spell `URL.path` either way; ShellExecuteW gets the native form.
    public static func windowsPath(_ url: URL) -> String {
        var path = url.path
        let scalars = Array(path.unicodeScalars.prefix(3))
        if scalars.count == 3, scalars[0] == "/", scalars[2] == ":", scalars[1].properties.isAlphabetic {
            path.removeFirst()
        }
        return path.replacingOccurrences(of: "/", with: "\\")
    }

    #if os(Windows)
    /// ShellExecuteW(nil, "open", <the shortcut>, nil, nil, SW_SHOWNORMAL), its return as an integer. The shortcut is
    /// opened as Explorer opens it; its target is never resolved here.
    public static func open(_ shortcut: URL) -> Int {
        let path = windowsPath(shortcut)
        let result = path.withCString(encodedAs: UTF16.self) { file in
            "open".withCString(encodedAs: UTF16.self) { verb in
                ShellExecuteW(nil, verb, file, nil, nil, Win32.swShowNormal)
            }
        }
        return Int(bitPattern: result)
    }
    #else
    /// The Mac stub: nothing is opened; 0 reads as a failure.
    public static func open(_ shortcut: URL) -> Int { 0 }
    #endif
}

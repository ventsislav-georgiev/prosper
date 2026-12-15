// The Start-menu app index (#2575, W6; docs/windows-app-design.md section 4 "App index" and section 6 row W6).
//
//   StartMenuCatalog        the walk, roots in and entries out: every .lnk, .url and .appref-ms under the roots,
//                           named by the file name without its extension, "Uninstall *" skipped, deduped by name
//                           with the first root winning. Plain Foundation, so the tests run it over a temp folder of
//                           empty fake shortcut files on the Mac and on the Windows runner.
//   StartMenuCatalogSource  the AppCatalogSource ProsperCore's AppCatalog is built over, as the Mac AppIndex builds
//                           its AppCatalog over MacAppCatalogSource. `live` reads the two Programs folders with
//                           SHGetKnownFolderPath on Windows (per-user first); on the Mac it has no roots.
//   StartMenuLaunch         Enter's open: (#2598) ShellExecuteExW on the shortcut itself ("open", SW_SHOWNORMAL,
//                           SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC) on a thread of its own with its own COM, never the
//                           loop thread; no target resolution; the reading of its result (<= 32 a failure).
//
// #2598 (QA q1585 n1): the scan is plain Foundation and runs off the loop thread (LauncherModel.willShow; #2600, QA
// q1593 n1: on a Thread of its own, not a cooperative-pool thread); the popup shows at once with the last scan's rows.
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
        // shortcut (QA q1585 n3): the "Uninstall " prefix is English only; a localized Start menu's uninstallers
        // ("Deinstallieren ...", "Désinstaller ...") are listed. A later pass may skip by the shortcut's target.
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
    /// name. A root or folder that cannot be read is skipped; a symbolic link to a folder, and (#2598, QA q1585 n2) on
    /// Windows any folder that is a reparse point (a junction: FILE_ATTRIBUTE_REPARSE_POINT, whatever Foundation's
    /// isSymbolicLink says of it), is not followed. Folders deeper than `maxDepth` and items past `maxItems` are not
    /// looked at (the caps are parameters for the tests). #2600: `fileSystem` is the tests' seam (the real disk by
    /// default): a fake one can list an endless folder tree, so a test proves the depth and item caps bound a loop on
    /// every platform without a real link (the old `followLinks` seam walked a symbolic link on the Mac only, and
    /// found nothing through it there).
    /// shortcut (QA q1585 n5): bare .exe files in a Programs folder are not listed (Explorer's Start menu shows them);
    /// installers put shortcuts there, so a bare exe is rare.
    public static func scan(roots: [URL], maxDepth: Int = StartMenuCatalog.maxDepth,
                            maxItems: Int = StartMenuCatalog.maxItems,
                            fileSystem: StartMenuFileSystem = .live) -> [AppEntry] {
        var byName: [String: AppEntry] = [:]
        var visited = 0

        func walk(_ dir: URL, depth: Int) {
            guard depth <= maxDepth else { return }
            guard let items = fileSystem.list(dir) else { return }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard visited < maxItems else { return }
                visited += 1
                let kind = fileSystem.kind(item)
                if kind.directory {
                    if !kind.link { walk(item, depth: depth + 1) }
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
    /// #2598 (QA q1585 n2): whether `url` carries FILE_ATTRIBUTE_REPARSE_POINT (a junction, a symbolic link, a mount
    /// point). Attributes that cannot be read count as a reparse point: such a folder is not walked.
    static func isReparsePoint(_ url: URL) -> Bool {
        let attributes = StartMenuLaunch.windowsPath(url).withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        return attributes == Win32.invalidFileAttributes || attributes & Win32.fileAttributeReparsePoint != 0
    }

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

    /// The items the self-test's scan looks at, at most.
    public static let selfTestMaxItems = 2_000

    /// #2598 (QA q1585 n4), the self-test's apps part: `liveRoots()` (SHGetKnownFolderPath for both Programs folders)
    /// must give both roots, then a scan capped at `selfTestMaxItems` runs over them; the counts are logged, the
    /// shortcuts found are not judged (a runner's Start menu is whatever its image holds). Nil when it passed.
    public static func selfTest(log: (String) -> Void) -> String? {
        let roots = liveRoots()
        guard roots.count == 2 else {
            return "apps: SHGetKnownFolderPath gave \(roots.count) of the 2 Start-menu Programs folders"
        }
        let started = Date()
        let entries = scan(roots: roots, maxItems: selfTestMaxItems)
        let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
        log("apps: \(entries.count) shortcuts under \(roots.count) roots in \(milliseconds) ms (at most "
            + "\(selfTestMaxItems) items looked at)")
        return nil
    }
    #else
    /// The Mac: no reparse points; symbolic links are told by isSymbolicLink.
    static func isReparsePoint(_ url: URL) -> Bool { false }
    #endif
}

/// #2600: what the Start-menu walk asks of the file system. `list` gives a folder's items (nil when it cannot be
/// read); `kind` tells one item: a folder (a link's target asked when the link's own values do not say), and a link
/// (a symbolic link, or on Windows any reparse point). `kind` is asked only for items inside the item cap, so the cap
/// bounds the per-item work too.
public struct StartMenuFileSystem: Sendable {
    public var list: @Sendable (URL) -> [URL]?
    public var kind: @Sendable (URL) -> (directory: Bool, link: Bool)

    public init(list: @escaping @Sendable (URL) -> [URL]?,
                kind: @escaping @Sendable (URL) -> (directory: Bool, link: Bool)) {
        self.list = list
        self.kind = kind
    }

    /// The real disk through FileManager (as the walk read it before #2600).
    public static let live = StartMenuFileSystem(
        list: { dir in
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
            return try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)
        },
        kind: { item in
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let link = values?.isSymbolicLink == true || StartMenuCatalog.isReparsePoint(item)
            var isDirectory = values?.isDirectory == true
            if link, !isDirectory {
                // A link's own resource values may not say "directory" for a folder target; ask the target.
                var flag: ObjCBool = false
                isDirectory = FileManager.default.fileExists(atPath: item.path, isDirectory: &flag) && flag.boolValue
            }
            return (directory: isDirectory, link: link)
        })
}

/// #2575: the Start menu as ProsperCore's `AppCatalogSource`. #2598: Sendable, as the launcher scans it off the loop
/// thread.
public struct StartMenuCatalogSource: AppCatalogSource, Sendable {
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

    /// Nil when `code` (the open's result: above 32 a success, 0 to 32 ShellExecuteExW's SE_ERR_* hInstApp, negative a
    /// Win32 error from GetLastError when hInstApp held none) is a success, else the line the popup shows.
    public static func failure(code: Int, shortcut: URL) -> String? {
        guard code <= maxErrorCode else { return nil }
        let name = StartMenuCatalog.displayName(forFileName: shortcut.lastPathComponent) ?? shortcut.lastPathComponent
        return "Could not open \(name): \(reason(code: code)) (ShellExecuteExW returned \(code))"
    }

    /// The documented ShellExecute error codes in words (shellapi.h SE_ERR_*, winerror.h); a negative code is a Win32
    /// error number.
    static func reason(code: Int) -> String {
        if code < 0 { return "Windows error \(code.magnitude)" }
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

    /// #2598 (W6 decision b, QA q1585 n1): opens `shortcut` OFF the loop thread and returns `open`'s result. A thread
    /// of its own is started for the one call (ShellExecuteEx can block on DDE, a slow shell handler or a network
    /// target, which the loop thread must never do while the snippet hook waits on it); the caller suspends, the loop
    /// keeps running. Chosen over SEE_MASK_ASYNCOK because ASYNCOK is ignored in some cases (ShellExecuteEx then waits
    /// anyway) and a failure on its background thread is not reported back, while the popup must show it.
    public static func openOffLoop(_ shortcut: URL) async -> Int {
        let path = windowsPath(shortcut)
        return await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: open(windowsPath: path)) }.start()
        }
    }

    #if os(Windows)
    /// On the calling (non-loop) thread: CoInitializeEx(COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE), as the
    /// ShellExecuteEx documentation asks, then ShellExecuteExW("open", <the shortcut>, SW_SHOWNORMAL) with
    /// SEE_MASK_FLAG_NO_UI (a failure shows no shell error box, which would take the focus and hide the popup; the
    /// popup shows the failure instead) and SEE_MASK_NOASYNC (the thread ends right after the call, so the call waits
    /// for a DDE conversation to finish), then CoUninitialize. The shortcut is opened as Explorer opens it; its target
    /// is never resolved here. Returns `maxErrorCode + 1` on success; on failure hInstApp's SE_ERR_* code when it holds
    /// one (1...32), else GetLastError negated.
    static func open(windowsPath path: String) -> Int {
        let com = CoInitializeEx(nil, Win32.coinitApartmentThreaded | Win32.coinitDisableOle1Dde)
        defer { if com >= 0 { CoUninitialize() } }
        var info = SHELLEXECUTEINFOW()
        info.cbSize = DWORD(MemoryLayout<SHELLEXECUTEINFOW>.stride)
        info.fMask = Win32.seeMaskFlagNoUI | Win32.seeMaskNoAsync
        info.nShow = Win32.swShowNormal
        // #2601 (QA q1592 n4): GetLastError is read right after ShellExecuteExW, inside the closures, before the
        // path and verb buffers are freed (freeing them may call into the heap, which can set the thread's last error).
        var lastError: DWORD = 0
        let opened = path.withCString(encodedAs: UTF16.self) { file in
            "open".withCString(encodedAs: UTF16.self) { verb -> Bool in
                info.lpFile = file
                info.lpVerb = verb
                let succeeded = ShellExecuteExW(&info)
                if !succeeded { lastError = GetLastError() }
                return succeeded
            }
        }
        if opened { return maxErrorCode + 1 }
        let instance = Int(bitPattern: info.hInstApp)
        if (1...maxErrorCode).contains(instance) { return instance }
        return lastError == 0 ? 0 : -Int(lastError)
    }

    /// #2598 (W6 decision a): COM for the loop thread, called once at the start of runShell: CoInitializeEx(nil,
    /// COINIT_APARTMENTTHREADED). True when it must be balanced with `uninitializeLoopCOM()` at exit (S_OK or S_FALSE);
    /// a failure is reported and the shell runs on (the launch thread has its own COM). The FocusWatchThread
    /// initializes its own.
    public static func initializeLoopCOM(report: (String) -> Void) -> Bool {
        let result = CoInitializeEx(nil, Win32.coinitApartmentThreaded)
        if result < 0 { report("CoInitializeEx on the loop thread failed, 0x" + String(UInt32(bitPattern: result), radix: 16)) }
        return result >= 0
    }

    /// CoUninitialize on the loop thread, at exit.
    public static func uninitializeLoopCOM() {
        CoUninitialize()
    }
    #else
    /// The Mac stub: nothing is opened; 0 reads as a failure.
    static func open(windowsPath path: String) -> Int { 0 }
    #endif
}

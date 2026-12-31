import AppKit
import ProsperEngineKernel
import ProsperShortcuts

/// #3234: one window of the window server's list, of any program and at any level. A title is the person's text: it is in a
/// list on screen and nowhere else, so nothing that prints this value has it.
struct MacWindow: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let id: UInt32, pid: Int32
    let app: String
    /// nil: macOS did not give one. Without the permission to record the screen it gives none.
    let title: String?
    /// macOS's global coordinates, from the upper left corner of the first screen. nil: not told, or no numbers.
    let bounds: CGRect?
    let isOnScreen: Bool
    /// #3369: 0: an ordinary window; menus, panels and the desktop have others. nil: not told.
    let level: Int?
    var area: CGFloat { bounds.map { $0.width * $0.height } ?? 0 }

    var description: String { "window \(id) of \(pid)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["id": id, "pid": pid]) }

    static let longestTitle = 500

    /// nil: no window that can be told from the others.
    init?(_ info: [String: Any]) {
        guard let id = info[kCGWindowNumber as String] as? UInt32, let pid = info[kCGWindowOwnerPID as String] as? Int32 else { return nil }
        (self.id, self.pid) = (id, pid)
        // Cut first: a title can be of any length.
        func text(_ key: CFString) -> String? {
            (info[key as String] as? String).map { ProcessText.shown(String($0.prefix(Self.longestTitle))).trimmingCharacters(in: .whitespaces) }
        }
        app = text(kCGWindowOwnerName) ?? ""
        title = text(kCGWindowName)
        let told = (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        bounds = told.flatMap { [$0.minX, $0.minY, $0.width, $0.height].allSatisfy(\.isFinite) ? $0 : nil }
        isOnScreen = info[kCGWindowIsOnscreen as String] as? Bool ?? false
        level = info[kCGWindowLayer as String] as? Int
    }
}

struct MacScreen: Sendable, Equatable {
    let name: String
    /// As `MacWindow.bounds`.
    let frame: CGRect

    /// The one that has most of the window; nil: it lies outside all of them, or has no size.
    static func of(_ window: CGRect, in all: [MacScreen]) -> MacScreen? {
        var best: (screen: MacScreen, area: CGFloat)?
        for screen in all {
            let part = window.intersection(screen.frame), area = part.isNull ? 0 : part.width * part.height
            if area > best?.area ?? 0 { best = (screen, area) }
        }
        return best?.screen
    }
}

struct MacWindowReading: Sendable {
    /// nil: macOS gave no list.
    var windows: [MacWindow]?
    var mayHaveTitles = false
    /// The files of the programs, for their icons.
    var programs: [Int32: String] = [:]
    /// #3369: the windows on screen, the front one first; the programs that take no events, set by the book.
    var front: [UInt32] = [], hung: Set<Int32> = []
}

/// What the list of windows reads. As it stands, nothing. #3234
struct MacWindowReader {
    /// Not called on the main thread.
    var read: @Sendable () -> MacWindowReading = { MacWindowReading() }
    var screens: @MainActor () -> [MacScreen] = { [] }
    /// #3369: whether macOS would give the titles, before anything was read.
    var mayHaveTitles: () -> Bool = { true }

    /// The check of the permission only looks; it never asks for it.
    static func live() -> Self {
        Self(read: {
            let infos = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
            let windows = infos.map { $0.compactMap(MacWindow.init) }
            let pids = Set((windows ?? []).map(\.pid))
            return MacWindowReading(windows: windows, mayHaveTitles: VisionContext.hasScreenRecordingPermission(),
                                    programs: Dictionary(uniqueKeysWithValues: pids.compactMap { pid in path(pid).map { (pid, $0) } }), front: front())
        }, screens: {
            let all = NSScreen.screens
            guard let height = all.first?.frame.height else { return [] }
            return all.map { MacScreen(name: ProcessText.shown($0.localizedName), frame: WindowManager.toAX($0.frame, primaryHeight: height)) }
        }, mayHaveTitles: { VisionContext.hasScreenRecordingPermission() })
    }

    /// CGWindow.h promises the order from front to back only for this list, not for that of all windows.
    private static func front() -> [UInt32] {
        let shown = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return shown.compactMap { $0[kCGWindowNumber as String] as? UInt32 }
    }

    private static func path(_ pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return count > 0 ? String(decoding: buffer.prefix(Int(count)), as: UTF8.self) : nil
    }
}

// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Darwin
import StatsCore

/// Maps helper processes to the app responsible for them and gives processes
/// a human name. Shared by the resource breakdown and the volume mixer, so
/// helper processes roll up into their app with its proper icon.
enum ResponsibleProcess {
    /// Default icon size for a mixer row.
    static let defaultIconPointSize: CGFloat = 32

    /// Rough bitmap footprint of one cached icon at @2x, used as the cache cost.
    private static func estimatedBitmapCost(pointSize: CGFloat) -> Int {
        Int(pointSize * 2) * Int(pointSize * 2) * 4
    }

    /// A copy sized to `pointSize`. NSImage picks the closest representation
    /// when it draws, so this is enough to keep app icons crisp without
    /// rasterizing them ourselves.
    private static func resized(_ image: NSImage, pointSize: CGFloat) -> NSImage {
        let copy = image.copy() as? NSImage ?? image
        copy.size = NSSize(width: pointSize, height: pointSize)
        return copy
    }

    // NSCache is documented as thread-safe, so the shared instance needs no
    // actor of its own.
    nonisolated(unsafe) private static let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 80
        cache.totalCostLimit = estimatedBitmapCost(pointSize: 32) * 80
        return cache
    }()

    /// The system's own grouping. Where the call is missing or refused it is
    /// the process itself, so rows are per process instead of broken.
    static func owner(of pid: pid_t) -> pid_t {
        LiveProcessFacts.responsiblePID(of: pid) ?? pid
    }

    /// The regular app to bill the process to, following the parent chain
    /// when the responsibility API dead-ends on a helper that answers for
    /// itself (browser audio helpers, issue #256). Nil when no ancestor is
    /// a regular app — daemons and login items stay unlisted.
    static func regularAppOwner(of pid: pid_t) -> NSRunningApplication? {
        MixerRoutingSupport.owningRegularAppPid(
            responsiblePid: owner(of: pid),
            isRegularApp: { NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular },
            parentPid: parent(of:)
        ).flatMap(NSRunningApplication.init(processIdentifier:))
    }

    private static func parent(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return 0 }
        return pid_t(info.pbi_ppid)
    }

    /// Prefers the app's localized name; system processes fall back to their
    /// kernel-reported name (e.g. "WindowServer"), then to the caller's hint.
    static func displayName(pid: pid_t, fallback: String) -> String {
        if let app = NSRunningApplication(processIdentifier: pid),
           let name = app.localizedName, !name.isEmpty {
            return name
        }
        var buffer = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &buffer, UInt32(buffer.count)) > 0 {
            let name = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
                              as: UTF8.self)
            if !name.isEmpty { return name }
        }
        return fallback.trimmingCharacters(in: .whitespaces)
    }

    static func path(of app: NSRunningApplication) -> String? { (app.bundleURL ?? app.executableURL)?.path }

    /// The app that has the pid now.
    static func running(_ pid: pid_t) -> (path: String?, icon: NSImage?)? {
        NSRunningApplication(processIdentifier: pid).map { (path(of: $0), $0.icon) }
    }

    /// The icon is cached per requested point size, so callers that draw it
    /// larger (the mixer rows) must ask for that size or the upscale looks
    /// blurry.
    ///
    /// #3239: it is kept under the path of the app, never under the pid. When the pid has gone to an app at another path
    /// since, that one's icon is not taken either.
    static func icon(for pid: pid_t, path: String?,
                     pointSize: CGFloat = defaultIconPointSize,
                     cache iconCache: NSCache<NSString, NSImage> = ResponsibleProcess.iconCache,
                     running: (pid_t) -> (path: String?, icon: NSImage?)? = ResponsibleProcess.running) -> NSImage {
        let key = path.map { "\(Int(pointSize))@\($0)" as NSString }
        let cost = estimatedBitmapCost(pointSize: pointSize)
        if let key, let cached = iconCache.object(forKey: key) { return cached }
        guard let app = running(pid), app.path == path, let source = app.icon else {
            // A process the workspace cannot resolve yet (a row that just
            // appeared) gets the generic icon, but it is not cached: the real
            // one has to be able to replace it on the next redraw.
            return resized(NSWorkspace.shared.icon(for: .unixExecutable), pointSize: pointSize)
        }
        let image = resized(source, pointSize: pointSize)
        if let key { iconCache.setObject(image, forKey: key, cost: cost) }
        return image
    }

    static func clearIconCache() {
        iconCache.removeAllObjects()
    }
}

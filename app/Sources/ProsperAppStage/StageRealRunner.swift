import AppKit
import ApplicationServices
import Darwin
import Foundation
import ProsperAppStageCore

/// #3062: programs and windows through macOS: NSWorkspace starts, the window list tells, Accessibility moves,
/// NSRunningApplication asks to quit. No test and no worker runs it; `--try-app` does, by hand.
///
/// Called on the main queue, whose run loop NSWorkspace and the observers need. A call into a program can take as long as
/// that program hangs, so each has a queue of its own for them.
final class StageRealRunner: StageRunning, @unchecked Sendable {
    /// What belongs to one program. `observer` is touched on its queue only.
    private final class Reach: @unchecked Sendable {
        let app: StageAppID, queue: DispatchQueue, element: AXUIElement, moves: StageMoves
        var observer: AXObserver?
        let changed: @Sendable () -> Void
        init(_ app: StageAppID, _ changed: @escaping @Sendable () -> Void) {
            (self.app, self.changed) = (app, changed)
            queue = DispatchQueue(label: "eu.illegible.prosper.stage-app")
            moves = StageMoves(on: queue)
            element = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(element, 0.3)
        }
    }
    private var reaches: [StageAppID: Reach] = [:]   // main queue
    /// All of them, for good: a notice may still be on its way to one that is over. A few hundred bytes for each program.
    private var kept: [Reach] = []

    func mayMove() -> Bool { AXIsProcessTrusted() && Self.windowNumber != nil }

    func isRunning(bundle: String) -> Bool {
        let url = URL(fileURLWithPath: bundle).resolvingSymlinksInPath(), id = Bundle(url: url)?.bundleIdentifier
        return NSWorkspace.shared.runningApplications.contains {
            !$0.isTerminated && ($0.bundleURL?.resolvingSymlinksInPath() == url || (id != nil && $0.bundleIdentifier == id))
        }
    }

    func pids() -> Set<Int32> { Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier)) }

    func start(bundle: String, file: String?, _ done: @escaping @Sendable (Int32?) -> Void) {
        let how = NSWorkspace.OpenConfiguration()
        how.activates = false
        how.addsToRecentItems = false
        how.promptsUserIfNeeded = false
        how.allowsRunningApplicationSubstitution = false
        how.createsNewApplicationInstance = true   // else macOS may hand us the copy a person has started in this moment
        let url = URL(fileURLWithPath: bundle), answer: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { app, _ in
            done(app.flatMap { $0.processIdentifier > 1 ? $0.processIdentifier : nil })
        }
        if let file {
            NSWorkspace.shared.open([URL(fileURLWithPath: file)], withApplicationAt: url, configuration: how, completionHandler: answer)
        } else {
            NSWorkspace.shared.openApplication(at: url, configuration: how, completionHandler: answer)
        }
    }

    func started(_ pid: Int32) -> UInt64? { Self.startTime(pid) }

    private static func startTime(_ pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    /// Numbers only: the names in the list are never read.
    func windows() -> [StageListed] {
        ((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []).compactMap {
            guard let id = $0[kCGWindowNumber as String] as? UInt32, let pid = $0[kCGWindowOwnerPID as String] as? Int32,
                  let layer = $0[kCGWindowLayer as String] as? Int, let bounds = $0[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds) else { return nil }
            func whole(_ n: CGFloat) -> Int { Int(exactly: n.rounded()) ?? .max }   // .max is refused by StageRect
            return StageRect(x: whole(r.minX), y: whole(r.minY), width: whole(r.width), height: whole(r.height)).map { StageListed(id: id, pid: pid, layer: layer, rect: $0) }
        }
    }

    /// Only windows in the program's own list are moved; a sheet is not in it, for it belongs to its window.
    func move(_ window: UInt32, of app: StageAppID, to rect: StageRect, resized: Bool) {
        guard let reach = reaches[app] else { return }
        reach.moves.add(window) {   // `isOver` anew before each call, for the one before it can take 0.3 s
            guard !reach.moves.isOver, Self.startTime(app.pid) == app.started else { return }
            var list: CFTypeRef?
            guard AXUIElementCopyAttributeValue(reach.element, kAXWindowsAttribute as CFString, &list) == .success,
                  let element = (list as? [AXUIElement])?.first(where: { Self.number(of: $0) == window }) else { return }
            AXUIElementSetMessagingTimeout(element, 0.3)
            var place = CGPoint(x: rect.x, y: rect.y), size = CGSize(width: rect.width, height: rect.height)
            guard !reach.moves.isOver else { return }
            if let value = AXValueCreate(.cgPoint, &place) { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) }
            if resized, !reach.moves.isOver, let value = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) }
        }
    }

    // MARK: Notices

    func watch(_ app: StageAppID, _ changed: @escaping @Sendable () -> Void) {
        let reach = Reach(app, changed)
        reaches[app] = reach
        kept.append(reach)
        reach.queue.async { Self.observe(reach, tries: 40) }
    }

    func unwatch(_ app: StageAppID) {
        guard let reach = reaches.removeValue(forKey: app) else { return }
        reach.moves.end()   // at once: the queue can wait for a program that hangs
        reach.queue.async {
            if let observer = reach.observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
            reach.observer = nil
        }
    }

    /// A program that has just started does not answer yet, so for 10 s it is asked again. Without notices the slow look is left.
    private static func observe(_ reach: Reach, tries: Int) {
        guard !reach.moves.isOver, reach.observer == nil else { return }
        var made: AXObserver?
        let me = Unmanaged.passUnretained(reach).toOpaque()   // `kept` holds it
        guard AXObserverCreate(reach.app.pid, { _, _, _, reach in
            guard let reach else { return }
            Unmanaged<Reach>.fromOpaque(reach).takeUnretainedValue().changed()
        }, &made) == .success, let observer = made else { return }
        let first = AXObserverAddNotification(observer, reach.element, kAXWindowCreatedNotification as CFString, me)
        guard first == .success else {
            if tries > 1 { reach.queue.asyncAfter(deadline: .now() + 0.25) { observe(reach, tries: tries - 1) } }
            return
        }
        for name in [kAXWindowMovedNotification, kAXWindowResizedNotification, kAXFocusedWindowChangedNotification] {
            AXObserverAddNotification(observer, reach.element, name as CFString, me)
        }
        reach.observer = observer
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    // MARK: Quit and front

    func quit(_ app: StageAppID) {
        guard let running = NSRunningApplication(processIdentifier: app.pid), Self.startTime(app.pid) == app.started else { return }
        running.terminate()
    }

    func front() -> Int32? { Self.frontNow() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier }

    /// The public call of the trial, which brought the front back 5 of 5 times.
    func giveFront(to app: StageAppID) {
        guard let running = NSRunningApplication(processIdentifier: app.pid), Self.startTime(app.pid) == app.started else { return }
        running.activate(options: [])
    }

    // MARK: The number of a window

    /// Private, and the only way from an Accessibility window to its number in the window list (WindowManager in
    /// ProsperShortcuts uses it too). Looked up by name; without it `mayMove` is false.
    nonisolated(unsafe) private static let windowNumber: (@convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError)? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError).self) }

    private static func number(of element: AXUIElement) -> UInt32? {
        var number: UInt32 = 0
        return windowNumber?(element, &number) == .success ? number : nil
    }
}

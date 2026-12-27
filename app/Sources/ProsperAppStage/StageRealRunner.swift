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
    /// What belongs to one program. `observer`, `known` and `count` are touched on its queue only.
    private final class Reach: @unchecked Sendable {
        let app: StageAppID, queue: DispatchQueue, element: AXUIElement, moves: StageMoves
        var observer: AXObserver?
        /// #3121: the elements that had the focus in this request, each with its number, and how many numbers were given.
        var known: [(element: AXUIElement, number: Int)] = [], count = 0
        let changed: @Sendable () -> Void
        init(_ app: StageAppID, _ changed: @escaping @Sendable () -> Void) {
            (self.app, self.changed) = (app, changed)
            queue = DispatchQueue(label: "eu.illegible.prosper.stage-app")
            moves = StageMoves(on: queue)
            element = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(element, 0.3)
        }
        func number(for element: AXUIElement) -> Int {
            if let old = known.first(where: { CFEqual($0.element, element) }) { return old.number }
            count += 1   // one for each question at most
            known.append((element, count))
            return count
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

    // MARK: #3114: where the cursor is

    /// On the queue of the program. Nobody waits longer than this for one answer, so it asks no longer either.
    private static let patience = StageAppLimits().focus

    func focus(of app: StageAppID, _ done: @escaping @Sendable (StageSeen) -> Void) {
        guard let reach = reaches[app] else { return done(StageSeen(.unknown)) }
        let end = DispatchTime.now().uptimeNanoseconds + UInt64(Self.patience * 1e9)
        reach.queue.async { done(Self.focus(in: reach, until: end)) }
    }

    /// Behind a question that is still out, on the same queue.
    func forgetFocus(of app: StageAppID) {
        guard let reach = reaches[app] else { return }
        reach.queue.async { reach.known = [] }
    }

    /// Two questions, for the element and for its kind and window, and nothing that a person has typed is asked. Without the
    /// right to use Accessibility macOS answers with an error.
    ///
    /// `.silent` (#3121) only when a call ran into its limit (`cannotComplete`) or no time is left for the next one.
    private static func focus(in reach: Reach, until end: UInt64) -> StageSeen {
        /// Gives the next call the rest of the time. Not nil: none is left (zero would mean the default of macOS), or it cannot be set.
        func obstacle(_ element: AXUIElement) -> StageSeen? {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < end else { return StageSeen(.silent) }
            return AXUIElementSetMessagingTimeout(element, max(0.001, Float(end - now) / 1e9)) == .success ? nil : StageSeen(.unknown)
        }
        func seen(_ error: AXError) -> StageSeen { StageSeen(error == .cannotComplete ? .silent : .unknown) }
        guard !reach.moves.isOver, startTime(reach.app.pid) == reach.app.started else { return StageSeen(.unknown) }
        if let no = obstacle(reach.element) { return no }
        defer { AXUIElementSetMessagingTimeout(reach.element, 0.3) }   // as the moves and the notices have it
        var found: CFTypeRef?, answers: CFArray?
        let first = AXUIElementCopyAttributeValue(reach.element, kAXFocusedUIElementAttribute as CFString, &found)
        guard first == .success, let found, CFGetTypeID(found) == AXUIElementGetTypeID() else { return seen(first) }
        let element = found as! AXUIElement
        guard !reach.moves.isOver else { return StageSeen(.unknown) }
        if let no = obstacle(element) { return no }
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute] as CFArray
        let second = AXUIElementCopyMultipleAttributeValues(element, names, AXCopyMultipleAttributeOptions(), &answers)
        guard second == .success, let values = answers as? [AnyObject], values.count == 3 else { return seen(second) }
        if values.contains(where: { error(of: $0) == .cannotComplete }) { return StageSeen(.silent) }
        var window: UInt32?
        if CFGetTypeID(values[2]) == AXUIElementGetTypeID() {
            let holder = values[2] as! AXUIElement
            if obstacle(holder) == nil { window = number(of: holder) }
        }
        let role = values[0] as? String
        let focus = StageFocus(role: role, subrole: values[1] as? String, isSubroleKnown: values[1] is String || isNone(values[1]), window: window)
        return StageSeen(focus, element: reach.number(for: element), isArea: role == kAXTextAreaRole)
    }

    /// In a list of answers the error of one stands in its place. True: the element has no such thing.
    private static func isNone(_ answer: AnyObject) -> Bool {
        answer is NSNull || error(of: answer).map { [.noValue, .attributeUnsupported, .notImplemented].contains($0) } ?? false
    }

    /// nil: it is a value.
    private static func error(of answer: AnyObject) -> AXError? {
        guard CFGetTypeID(answer) == AXValueGetTypeID() else { return nil }
        let value = answer as! AXValue
        var error = AXError.success
        return AXValueGetType(value) == .axError && AXValueGetValue(value, .axError, &error) ? error : nil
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
            reach.known = []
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

import AppKit
import ApplicationServices
import ProsperShortcuts
import StatsCore

/// #3150: the menu "Window" of a process. A title is the person's text: it is in the menu and nowhere else.
struct ProcessWindowLine: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let id: UInt32, title: String, isMinimized: Bool
    /// #3543
    var zoom = ProcessZoomButton()

    var description: String { "window \(id)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["id": id, "isMinimized": isMinimized]) }
}

enum ProcessWindowLook: Sendable {
    /// The first ones, and how many there are.
    case windows([ProcessWindowLine], count: Int)
    case silent
}

enum ProcessWindowAct: Sendable, Equatable {
    case front, minimize, restore, zoom, close

    var title: String {
        switch self {
        case .front: "Bring to Front"
        case .minimize: "Minimize"
        case .restore: "Restore"
        case .zoom: "Zoom"
        case .close: "Close"
        }
    }
}

/// #3543: the green button of a window, as its app describes it. Where the window can fill the screen macOS has one button for
/// both, and a press of it does that; its subrole says so. Zoom is then an action of the button beside the press.
struct ProcessZoomButton: Sendable, Equatable {
    enum Way: Equatable { case press, action(String), no(String) }
    var isThere = false, isEnabled = false
    var subrole: String?, actions: [String] = []

    /// Never into full screen: a button that is not known to be for zoom alone is not pressed.
    var way: Way {
        guard isThere else { return .no("the window has no zoom button") }
        guard isEnabled else { return .no("its zoom button is switched off") }
        if subrole == kAXZoomButtonSubrole as String { return .press }
        if let action = actions.first(where: { $0 == Self.action }) { return .action(action) }
        return .no("macOS offers only full screen for this window")
    }
    static let action = "AXZoomWindow"
    var whyNot: String? { if case .no(let why) = way { why } else { nil } }
}

enum ProcessWindowOutcome: Sendable { case done, gone, silent, refused }

/// What reaches the windows of other apps. As it stands, nothing does.
struct ProcessWindowAccess {
    var ownPID: Int32 = getpid()
    /// Prosper may use the accessibility calls. It never asks for it here.
    var isTrusted: () -> Bool = { false }
    /// false: macOS knows no app with this number, so there is no window.
    var isApp: (Int32) -> Bool = { _ in false }
    var read: @Sendable (Int32) async -> ProcessWindowLook = { _ in .silent }
    var act: @Sendable (ProcessWindowAct, _ pid: Int32, _ window: UInt32) async -> ProcessWindowOutcome = { _, _, _ in .refused }
    /// The menu waits so long for the titles.
    var wait: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(1)) }
}

extension ProcessActions {
    nonisolated static let mostWindows = 10, longestTitle = 60
    static let whyNoAccess = "Prosper has no Accessibility permission. Allow Prosper in System Settings, Privacy & Security, Accessibility"

    /// nil: windows are nothing of this list. The windows are read now, off the main thread, and the entry fills when they
    /// are there: the window server has no titles without another permission and does not tell a minimised window from one that
    /// an app hides, so the app itself is asked, and one that does not answer costs a line that says so, not the menu.
    func windowItem(_ ids: [ProcessIdentity]) -> NSMenuItem? {
        guard let windows else { return nil }
        let item = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        guard ids.count == 1 else { return Self.grey(item, "select one program") }
        guard let row = known(ids).first else { return Self.grey(item, "it has ended") }
        let target = EndTarget(id: row.id, name: row.shownName), pid = row.id.pid
        if pid == windows.ownPID { return Self.grey(item, "these are Prosper's own windows") }
        if !windows.isApp(pid) { return Self.grey(item, "it has no window") }
        if !windows.isTrusted() { return Self.grey(item, Self.whyNoAccess) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(Self.plain("Reading\u{2026}"))
        item.submenu = menu
        let once = Once()
        let fill = { @MainActor [weak self, weak item] (look: ProcessWindowLook) in
            guard !once.isFilled, let self, let item, !isStopped else { return }
            once.isFilled = true
            show(look, of: target, in: item)
        }
        let read = windows.read, wait = windows.wait
        let timer = Task {
            await wait()
            fill(.silent)
        }
        Task {
            fill(await read(pid))
            timer.cancel()
        }
        return item
    }

    /// The titles or the end of the wait, whichever comes first.
    @MainActor private final class Once { var isFilled = false }

    private static func grey(_ item: NSMenuItem, _ why: String) -> NSMenuItem {
        item.isEnabled = false
        item.toolTip = "Window is not possible: \(why)"
        return item
    }
    private static func plain(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func show(_ look: ProcessWindowLook, of target: EndTarget, in item: NSMenuItem) {
        guard let menu = item.submenu else { return }
        menu.removeAllItems()
        guard case .windows(let lines, let count) = look else { return menu.addItem(Self.plain("\(target.name) does not answer")) }
        guard let first = lines.first else {
            menu.addItem(Self.plain("No window"))
            _ = Self.grey(item, "it has no window")
            return
        }
        if count == 1 { return acts(on: first, of: target).forEach(menu.addItem) }
        for (n, line) in lines.prefix(Self.mostWindows).enumerated() {
            let entry = NSMenuItem(title: Self.title(line.title, n + 1), action: nil, keyEquivalent: ""), below = NSMenu()
            below.autoenablesItems = false
            acts(on: line, of: target).forEach(below.addItem)
            entry.submenu = below
            menu.addItem(entry)
        }
        let more = count - min(lines.count, Self.mostWindows)
        if more > 0 { menu.addItem(Self.plain("and \(more) more")) }
    }

    static func title(_ text: String, _ place: Int) -> String {
        // Cut before the look for line breaks: a title can be of any length.
        let shown = ProcessText.shown(String(text.prefix(4 * longestTitle))).trimmingCharacters(in: .whitespaces)
        guard !shown.isEmpty else { return "Window \(place)" }
        return shown.count <= longestTitle ? shown : shown.prefix(longestTitle - 1) + "\u{2026}"
    }

    private func acts(on line: ProcessWindowLine, of target: EndTarget) -> [NSMenuItem] {
        let id = line.id
        return [.front, line.isMinimized ? .restore : .minimize, .zoom, .close].map { (act: ProcessWindowAct) -> NSMenuItem in
            let item = ProcessMenuItem(title: act.title) { [weak self] in self?.run(act, on: id, of: target) }
            if act == .zoom, let why = line.isMinimized ? "restore the window first" : line.zoom.whyNot {
                item.isEnabled = false
                item.toolTip = "Zoom is not possible: \(why)"
            }
            if act == .close, let why = refusal([target.id]) {
                item.isEnabled = false
                item.toolTip = "Close is not possible: \(why)"
            }
            return item
        }
    }

    /// The program is the one whose menu it was, or nothing is done; a window's number is never given twice.
    private func run(_ act: ProcessWindowAct, on window: UInt32, of target: EndTarget) {
        guard let windows, !isStopped else { return }
        guard isThere(target) else { return tell(target.id, "\(target.label) has ended") }
        if act == .close, let why = refusal([target.id]) { return say([.refused(target, why)]) }
        let work = windows.act
        Task { [weak self] in
            let outcome = await work(act, target.id.pid, window)
            guard let self, !isStopped else { return }
            switch outcome {
            case .done: break
            case .gone: tell(target.id, "\(target.label): the window is gone")
            case .silent: tell(target.id, "\(target.label) does not answer")
            case .refused: tell(target.id, "\(target.label): \(act.title) is not possible for this window")
            }
        }
    }
}

// MARK: - The accessibility calls

extension ProcessWindowAccess {
    static func live() -> Self {
        Self(isTrusted: { AXIsProcessTrusted() },
             isApp: { NSRunningApplication(processIdentifier: $0).map { $0.activationPolicy != .prohibited } ?? false },
             read: { pid in await away { look(pid) } },
             act: { act, pid, window in await away { run(act, pid, window) } })
    }

    /// Not on a thread of Swift's own few: the calls stand still until the app answers.
    private static func away<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) }
        }
    }

    /// One answer may take so long; and all of them together, where many are slow.
    private static let patience: Float = 0.25, all = Duration.milliseconds(900)

    private static func look(_ pid: Int32) -> ProcessWindowLook {
        let app = AXUIElementCreateApplication(pid), end = ContinuousClock.now + all
        AXUIElementSetMessagingTimeout(app, patience)
        var found: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &found) {
        case .success: break
        case .cannotComplete: return .silent
        default: return .windows([], count: 0)
        }
        var lines: [ProcessWindowLine] = [], count = 0
        for window in found as? [AXUIElement] ?? [] {
            guard ContinuousClock.now < end else { return .silent }
            AXUIElementSetMessagingTimeout(window, patience)
            guard let id = WindowManager.windowID(window) else { continue }
            count += 1
            guard lines.count < ProcessActions.mostWindows else { continue }
            var title: CFTypeRef?, minimized: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) == .cannotComplete { return .silent }
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .cannotComplete { return .silent }
            guard let button = zoomButton(of: window) else { return .silent }
            lines.append(ProcessWindowLine(id: id, title: title as? String ?? "", isMinimized: minimized as? Bool ?? false, zoom: button.look))
        }
        return .windows(lines, count: count)
    }

    /// #3543: nil: the app does not answer.
    private static func zoomButton(of window: AXUIElement) -> (look: ProcessZoomButton, element: AXUIElement?)? {
        var found: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(window, kAXZoomButtonAttribute as CFString, &found)
        if read == .cannotComplete { return nil }
        guard read == .success, let found, CFGetTypeID(found) == AXUIElementGetTypeID() else { return (ProcessZoomButton(), nil) }
        let button = found as! AXUIElement
        AXUIElementSetMessagingTimeout(button, patience)
        var enabled: CFTypeRef?, subrole: CFTypeRef?, actions: CFArray?
        if AXUIElementCopyAttributeValue(button, kAXEnabledAttribute as CFString, &enabled) == .cannotComplete { return nil }
        if AXUIElementCopyAttributeValue(button, kAXSubroleAttribute as CFString, &subrole) == .cannotComplete { return nil }
        if AXUIElementCopyActionNames(button, &actions) == .cannotComplete { return nil }
        return (ProcessZoomButton(isThere: true, isEnabled: enabled as? Bool ?? false, subrole: subrole as? String, actions: actions as? [String] ?? []), button)
    }

    private static func run(_ act: ProcessWindowAct, _ pid: Int32, _ number: UInt32) -> ProcessWindowOutcome {
        // `axWindow` answers with an app's only window where the number fits none: that one is not meant.
        guard let window = WindowManager.axWindow(pid: pid, windowID: number), WindowManager.windowID(window) == number else {
            return WindowManager.serverFrame(of: number) == nil ? .gone : .silent
        }
        func set(_ minimized: Bool) -> ProcessWindowOutcome {
            outcome(AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, minimized as NSNumber))
        }
        switch act {
        case .minimize: return set(true)
        case .restore: return set(false)
        case .front:
            var minimized: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success, minimized as? Bool == true { _ = set(false) }
            let raised = outcome(AXUIElementPerformAction(window, kAXRaiseAction as CFString)), app = AXUIElementCreateApplication(pid)
            guard raised == .done else { return raised }
            AXUIElementSetMessagingTimeout(app, patience)
            return outcome(AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue))
        case .zoom:
            // Asked again: the window may have changed since the menu was open.
            guard let now = zoomButton(of: window) else { return .silent }
            guard let button = now.element else { return .refused }
            return switch now.look.way {
            case .press: outcome(AXUIElementPerformAction(button, kAXPressAction as CFString))
            case .action(let name): outcome(AXUIElementPerformAction(button, name as CFString))
            case .no: .refused
            }
        case .close:
            var button: CFTypeRef?
            let read = AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &button)
            guard read == .success, let button, CFGetTypeID(button) == AXUIElementGetTypeID() else { return read == .cannotComplete ? .silent : .refused }
            AXUIElementSetMessagingTimeout(button as! AXUIElement, patience)
            let pressed = AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
            return pressed == .cannotComplete ? .done : outcome(pressed)        // it asks about unsaved text, and answers after that
        }
    }

    private static func outcome(_ error: AXError) -> ProcessWindowOutcome {
        switch error {
        case .success: .done
        case .cannotComplete: .silent
        case .invalidUIElement: .gone
        default: .refused
        }
    }
}

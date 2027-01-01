import AppKit
import PracticeValues
import SwiftUI

/// #3556: the one window of the practice program and its menus. What it does is in the menus too, so that all of it can be reached by
/// keyboard. It writes nothing down: no place, no size, no step.
@MainActor
final class PracticeWindow: NSObject, NSWindowDelegate, NSMenuDelegate {
    let model: PracticeModel, window: NSWindow
    /// Not wholly covered, not in the Dock, not hidden.
    var isSeen: @MainActor (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }

    init(model: PracticeModel) {
        self.model = model
        window = NSWindow(contentRect: NSRect(origin: .zero, size: model.size.usualWindow), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: true)
        super.init()
        window.title = PracticeWords.program
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        let page = NSHostingView(rootView: PracticeView(model: model))
        page.sizingOptions = []   // the sizes of the window are set here
        window.contentView = page
        window.contentMinSize = model.size.smallestWindow
        window.setContentSize(model.size.usualWindow)
        window.delegate = self
        model.say = { [weak window] text in
            guard let window else { return }
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    /// At the right edge: the lab, which it is used with, usually stands in the middle.
    func place(in room: NSRect) {
        let size = NSSize(width: min(window.frame.width, room.width), height: min(window.frame.height, room.height))
        window.setFrame(NSRect(x: room.maxX - size.width, y: room.midY - size.height / 2, width: size.width, height: size.height), display: false)
    }

    func windowDidChangeOcclusionState(_: Notification) { model.isSeen = isSeen(window) }
    func windowWillClose(_: Notification) { model.isSeen = false }

    /// The window grows with its text when it has to; its upper edge stays.
    func set(_ size: PracticeSize) {
        model.set(size)
        window.contentMinSize = size.smallestWindow
        let now = window.contentRect(forFrameRect: window.frame).size
        let new = NSSize(width: max(now.width, size.smallestWindow.width), height: max(now.height, size.smallestWindow.height))
        guard new != now else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: new))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
    }

    // MARK: menus

    private let steps = NSMenu(title: "Step"), sizes = NSMenu(title: "View")

    func menus() -> NSMenu {
        let bar = NSMenu(), app = NSMenu(title: PracticeWords.program), own = NSMenu(title: "Window")
        app.addItem(withTitle: "Hide \(PracticeWords.program)", action: #selector(NSApplication.hide), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit \(PracticeWords.program)", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        own.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize), keyEquivalent: "m")
        own.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        for menu in [app, steps, sizes, own] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            bar.addItem(item)
        }
        for menu in [steps, sizes] {
            menu.delegate = self
            menuNeedsUpdate(menu)
        }
        return bar
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, _ key: String, _ tag: Int = 0, isOn: Bool = false, _ keys: NSEvent.ModifierFlags = .command) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            (item.target, item.tag, item.state, item.keyEquivalentModifierMask) = (self, tag, isOn ? .on : .off, keys)
            menu.addItem(item)
        }
        if menu === steps {
            for (at, button) in PracticeWords.buttons(model.step).enumerated() {
                add(PracticeWords.name(button), #selector(pressItem), "\(at + 1)", Int(button.rawValue), [.command, .option])
            }
            if !PracticeWords.buttons(model.step).isEmpty { menu.addItem(.separator()) }
            add(model.isHintOpen ? PracticeWords.hideHint : PracticeWords.showHint, #selector(hintItem), "i")
            add(PracticeWords.again, #selector(againItem), "r")
            menu.addItem(.separator())
            for step in PracticeModel.steps {
                add("\(step). \(PracticeWords.title(step))" + (model.done.contains(step) ? " (\(PracticeWords.done))" : ""), #selector(stepItem), "\(step)", step, isOn: step == model.step)
            }
        } else {
            add("Larger Text", #selector(largerItem), "+")
            add("Larger Text", #selector(largerItem), "=")   // the same key without Shift
            menu.items.last?.isHidden = true
            menu.items.last?.allowsKeyEquivalentWhenHidden = true
            add("Smaller Text", #selector(smallerItem), "-")
            menu.addItem(.separator())
            for size in PracticeSize.allCases { add("\(size.title) Text Size", #selector(sizeItem), "", size.rawValue, isOn: size == model.size) }
        }
    }

    @objc private func pressItem(_ item: NSMenuItem) { if let button = PracticeWords.buttons(model.step).first(where: { Int($0.rawValue) == item.tag }) { model.press(button) } }
    @objc private func hintItem() { model.switchHint() }
    @objc private func againItem() { model.startAgain() }
    @objc private func stepItem(_ item: NSMenuItem) { model.open(item.tag) }
    @objc private func largerItem() { set(model.size.bigger) }
    @objc private func smallerItem() { set(model.size.smaller) }
    @objc private func sizeItem(_ item: NSMenuItem) { if let size = PracticeSize(rawValue: item.tag) { set(size) } }
}

/// #3556: the program. It takes no argument and no input.
@MainActor
package final class PracticeProgram: NSObject, NSApplicationDelegate {
    package nonisolated static let identifier = "eu.illegible.processlab-practice"

    /// Only the copy that Prosper made has this name. A program that lies beside Prosper's own one counts for macOS as part of Prosper.app,
    /// so "has a bundle" is not enough.
    nonisolated static func mayRun(_ bundle: String?) -> Bool { bundle == identifier }

    private(set) var window: PracticeWindow?
    /// Without taking the front or the keyboard: Prosper has both.
    var show: @MainActor (NSWindow) -> Void = { $0.orderFront(nil) }

    package static func run() {
        guard mayRun(Bundle.main.bundleIdentifier) else { return }
        let app = NSApplication.shared, program = PracticeProgram()
        app.delegate = program
        app.setActivationPolicy(.regular)   // it has a menu bar
        app.disableRelaunchOnLogin()
        withExtendedLifetime(program) { app.run() }
    }

    package func applicationDidFinishLaunching(_: Notification) {
        let window = open()
        NSApplication.shared.mainMenu = window.menus()
    }

    @discardableResult func open() -> PracticeWindow {
        let window = PracticeWindow(model: PracticeModel())
        self.window = window
        if let room = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame { window.place(in: room) }
        show(window.window)
        return window
    }

    package func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }
    package func applicationSupportsSecureRestorableState(_: NSApplication) -> Bool { true }
}

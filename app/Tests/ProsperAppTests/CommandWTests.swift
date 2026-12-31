import AppKit
import ProsperExtensionsMac
import SwiftUI
import XCTest
@testable import ProsperApp

/// #3163: Command-W goes by the letter in every window that closes with it. Red at base: the key 13 alone closed them, which
/// is a comma on Dvorak and a Z on AZERTY. The windows are built and never shown, the events are handed to them and never
/// posted, and the layout's answer is given: no row reads the layout of the machine. The characters are the ones that
/// UCKeyTranslate gives for the layouts named.
@MainActor
final class CommandWTests: XCTestCase {
    @MainActor private final class Closes: NSObject {
        var times = 0
        @objc func count() { times += 1 }
    }

    private func key(_ code: UInt16, _ text: String, _ plain: String? = nil, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: plain ?? text, isARepeat: false, keyCode: code))
    }

    /// `any`: Command with more modifiers closes it too, as it always did; the window of one program takes only Command.
    private func check(_ name: String, any: Bool = true, _ make: () throws -> NSWindow?, line: UInt = #line) throws {
        // The event, the key that types w under Command (nil: none), whether it closes.
        let rows: [(String, NSEvent, UInt16?, Bool)] = [
            ("w on its key", try key(13, "w"), 13, true),
            ("Dvorak, w on the key of the comma", try key(43, "w"), 43, true),
            ("Dvorak, Command-Option-W", try key(43, "∑", "w", [.command, .option]), 43, any),
            ("a Latin w in characters alone, on another key", try key(43, "w", "в"), 43, true),
            ("Dvorak, Command-comma", try key(13, ","), 43, false),
            ("Dvorak - QWERTY Command, Command-comma", try key(43, ",", "w"), 13, false),
            ("Dvorak - QWERTY Command, Command-W", try key(13, "w", ","), 13, true),
            ("AZERTY, Command-Z", try key(13, "z"), 6, false),
            ("Azeri has no w", try key(13, "ü"), nil, true),
            ("Azeri, another key", try key(12, "q"), nil, false),
            ("Bulgarian, the Latin letter in characters", try key(13, "w", "в"), 13, true),
            ("Bulgarian, an event with the Cyrillic letter alone", try key(13, "в"), 13, true),
            ("w without Command", try key(13, "w", nil, []), 13, false),
            ("Command-Shift-W", try key(13, "W", "W", [.command, .shift]), 13, any),
            ("Command-Option-W", try key(13, "∑", "w", [.command, .option]), 13, any),
            ("Bulgarian, Command-Option-W", try key(13, "“", "в", [.command, .option]), 13, any),
            ("Dvorak, Command-Option-comma", try key(13, "≤", ",", [.command, .option]), 43, false),
            ("Option types a w on another key", try key(24, "w", "č", [.command, .option]), nil, false),
        ]
        for (what, event, place, shall) in rows {
            let win = try XCTUnwrap(try make() as? MinimumKeepingWindow, name, line: line)
            let closes = Closes()
            NotificationCenter.default.addObserver(closes, selector: #selector(Closes.count), name: NSWindow.willCloseNotification, object: win)
            win.keyOfW = { place }
            let taken = win.performKeyEquivalent(with: event)
            XCTAssertEqual(closes.times, shall ? 1 : 0, "\(name): \(what)", line: line)
            if shall { XCTAssertTrue(taken, "\(name): \(what)", line: line) }
            XCTAssertFalse(win.isVisible, name, line: line)
            NotificationCenter.default.removeObserver(closes)
            if closes.times == 0 { win.close() }
        }
    }

    func testSettingsMarketplaceAndChat() throws {
        try check("Settings") { SettingsWindow.makeWindow(autosave: nil) }
        try check("Marketplace") { MarketplaceWindow.makeWindow(Color.clear, autosave: nil) }
        try check("Chat") { ChatWindow.makeWindow(autosave: nil) }
    }

    func testTheExtensionsWindows() throws {
        try check("an extension's window") {
            let panel = ExtensionViewPanel()
            panel.onScreen = { _ in }
            panel.onScreenQuietly = { _ in }
            panel.present(node: .spinner("View"), onAction: { _, _, _ in nil })
            return panel.window
        }
        try check("an extension's panel") {
            let win = ExtensionPanelWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .closable, .resizable],
                                           backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            return win
        }
    }

    func testTheProcessInspectorsWindows() throws {
        let r = ProcessKeepOnTopTests.Rig()
        addTeardownBlock { @MainActor in r.done() }
        try check("Process Inspector") { r.main.show(); return r.main.window }
        try check("System Information") { r.main.system.open(); return r.main.system.window }
        try check("Comments and Highlights", any: false) { r.main.notes.open(); return r.main.notes.window }
        try check("Windows", any: false) { r.main.windowList.open(); return r.main.windowList.window }
        try check("Find Open Files", any: false) { r.main.fileFinder.open(); return r.main.fileFinder.window }
        try check("one program's window", any: false) { r.main.details.open(r.row); return r.main.details.window(r.row.id) }
        try check("Ping", any: false) { r.main.pings.open(r.pinged); return r.main.pings.window(r.pinged.used) }
        try check("Traceroute", any: false) { r.main.traces.open(r.pinged); return r.main.traces.window(r.pinged.used) }
        try check("Whois", any: false) { r.main.whois.open(r.asked); return r.main.whois.window(r.asked) }
        try check("Process Log", any: false) { r.main.log.open(); return r.main.log.window }
        try check("an ended program", any: false) { r.main.ended.open(r.gone); return r.main.ended.window(r.gone.id) }
        try check("Why Is It Stuck", any: false) { r.main.details.stuck.open(r.row); return r.main.details.stuck.window(r.row.id) }
    }

    /// The layout is asked only for the key W under Command without a w.
    func testTheLayoutIsAskedOnlyWhenItMatters() throws {
        let win = MinimumKeepingWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        var asked = 0
        win.keyOfW = { asked += 1; return 13 }
        for event in [try key(13, "w"), try key(13, "w", "в"), try key(43, ","), try key(13, "ü", nil, [])] { _ = win.isCommandW(event) }
        XCTAssertEqual(asked, 0)
        XCTAssertTrue(win.isCommandW(try key(13, "в")))
        XCTAssertEqual(asked, 1)
    }

    func testTheKeyOfALetter() {
        let dvorak: [UInt16: String] = [13: ",", 43: "W", 6: ";"]
        XCTAssertEqual(KeyboardSource.key(of: "w") { dvorak[$0] }, 43)
        XCTAssertTrue(KeyboardSource.key(of: "w") { [13: "ü"][$0] } == nil)
        var last: UInt16 = 0
        _ = KeyboardSource.key(of: "w") { last = $0; return nil }
        XCTAssertEqual(last, 127)
    }
}

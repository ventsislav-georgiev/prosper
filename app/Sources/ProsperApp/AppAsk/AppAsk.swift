import AppKit

/// #3449: one question whether an agent may use an app, with the words the rule for app blocks gives. Nothing here decides.
/// The rule is not linked into Prosper yet; #3064 hands its questions over.
struct AppAsk: Equatable, Identifiable {
    let id: Int
    /// Its name, and where it is, for the icon.
    let app: String, place: String
    /// The team, or "Apple"; nil: nobody vouches.
    let maker: String?
    let title: String, sentences: [String]
    /// Those of `sentences` that warn of what this app can do.
    var warnings: Set<String> = []
    /// The text of a box that must be ticked before either Allow; nil: there is none.
    var ownBuildBox: String?
    var mayKeep = false

    enum Answer: Equatable { case no, thisSession, always }

    /// What became of an answer.
    enum Reply: Equatable {
        /// The question is over; the text is what the person has to know of it.
        case over(String? = nil)
        /// It was no answer: the question is still open.
        case open
    }
}

enum AppAskWords {
    static let no = "Don't Allow", session = "Allow for This Session", always = "Always Allow"
    static let covered = "Something lies over this window. Move it away to allow."
    static func maker(_ maker: String?) -> String { maker.map { "Maker: \($0)" } ?? "Maker: nobody vouches for it" }
}

/// What the question's window asks the Mac. Rows answer all of it: they show no window and read none.
@MainActor struct AppAskMac {
    /// Stands still while the Mac sleeps.
    var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var show: (NSPanel) -> Void = { $0.orderFrontRegardless() }
    var takeKeyboard: (NSPanel) -> Void = { $0.makeKey() }
    /// Not wholly hidden: by a window, a locked screen, another space.
    var isSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }
    var isCovered: @MainActor (NSWindow) -> Bool = AppAskMac.covered
    var place: @MainActor () -> NSRect? = AppAskMac.screen
    /// For VoiceOver; it wants such words from the program, which is what stands above a window.
    var say: (NSPanel, String) -> Void = { panel, text in
        NSAccessibility.post(element: panel.accessibilityParent() ?? panel, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    var icon: (_ path: String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) }
    /// What a yes came to, when it is not what was pressed.
    var tell: @MainActor (_ app: String, _ why: String) -> Void = { app, why in
        ControlChanges.shared.present(ControlNoticeContent(symbol: "macwindow", title: app, detail: why), nil, nil)
    }

    /// Whether a window in front of it lies over any part of it. Needs no permission of the person; not told counts as covered.
    static func covered(_ window: NSWindow) -> Bool {
        guard window.windowNumber > 0, let top = NSScreen.screens.first?.frame.maxY,
              let list = CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, CGWindowID(window.windowNumber)) as? [[String: Any]] else { return true }
        return list.contains { lies($0, over: window.frame, top: top) }
    }

    /// `top`: the upper edge of the first screen. The list counts down from there, windows count up. The pointer's own window and
    /// what is wholly see-through cover nothing.
    static func lies(_ told: [String: Any], over frame: NSRect, top: CGFloat) -> Bool {
        if told[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.cursorWindow)) { return false }
        if let alpha = told[kCGWindowAlpha as String] as? Double, alpha <= 0 { return false }
        guard let place = told[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: place) else { return true }
        return NSRect(x: bounds.minX, y: top - bounds.maxY, width: bounds.width, height: bounds.height).intersects(frame)
    }

    /// What the invisible display of app blocks says it is.
    static let invisible: (vendor: UInt32, product: UInt32) = (0x4253, 0x0B30)

    /// The screen the person works on.
    static func screen() -> NSRect? {
        let screens = NSScreen.screens.filter {
            guard let id = ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return true }
            return !(CGDisplayVendorNumber(id) == invisible.vendor && CGDisplayModelNumber(id) == invisible.product)
        }
        return choose(pointer: NSEvent.mouseLocation, frames: screens.map(\.frame), key: NSApp?.keyWindow?.screen?.frame).map { screens[$0].visibleFrame }
    }

    /// The one with the pointer, else the one with the key window, else the first. `frames` holds no invisible display.
    static func choose(pointer: NSPoint, frames: [NSRect], key: NSRect?) -> Int? {
        PanelGeometry.screenIndex(for: pointer, frames: frames) ?? key.flatMap { frames.firstIndex(of: $0) } ?? frames.indices.first
    }
}

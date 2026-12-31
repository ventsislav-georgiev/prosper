import AppKit
import notify
import ProcessMemoryToolCore

/// #3475: programs that get the person's events before the question does and can hand them on changed. Such an event still looks
/// like one from the hand (LabYesButton). Looked at when the question opens, ten times a second while it stands, and at the press;
/// what was seen once counts until the question is gone.
@MainActor
final class LabTaps {
    struct Reach: OptionSet {
        let rawValue: Int
        static let mouse = Reach(rawValue: 1), keys = Reach(rawValue: 2), all: Reach = [.mouse, .keys]
    }

    typealias List = @MainActor () -> [CGEventTapInformation]?
    /// Whether the list has changed since it was last asked.
    typealias Notice = @MainActor () -> Bool

    private let list: List, notice: Notice, isOurs: @MainActor (pid_t) -> Bool
    /// The numbers macOS gave the taps that were there at first.
    private var first: Set<UInt32>?
    /// What may have been changed since the question opened.
    private(set) var touched: Reach = []

    /// `notice` is there before the first look: no change falls between them.
    init(list: @escaping List, notice: @escaping @MainActor () -> Notice, isOurs: @escaping @MainActor (pid_t) -> Bool) {
        (self.list, self.notice, self.isOurs) = (list, notice(), isOurs)
        look()
    }

    func look() {
        guard touched != .all else { return }
        // One that came and has gone is in no list; whose it was, nobody says.
        guard !notice(), let taps = list() else { return touched = .all }
        let now = Set(taps.map(\.eventTapID))
        guard now == first ?? now else { return touched = .all }
        first = now
        // #3483: one that is switched off counts too. Nobody tells when it is switched on, and that can be between two looks.
        for tap in taps where tap.options != .listenOnly {
            let reach = Self.reach(tap.eventsOfInterest)
            if !touched.isSuperset(of: reach), !isOurs(tap.tappingProcess) { touched.formUnion(reach) }
        }
    }

    static func reach(_ mask: CGEventMask) -> Reach {
        func has(_ types: [CGEventType]) -> Bool { types.contains { mask & (1 << CGEventMask($0.rawValue)) != 0 } }
        var reach: Reach = []
        if has([.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
                .mouseMoved, .scrollWheel, .tabletPointer, .tabletProximity]) { reach.insert(.mouse) }
        if has([.keyDown, .keyUp, .flagsChanged]) { reach.insert(.keys) }
        return reach
    }

    /// Prosper, whose signature LabServer proved before any question, or a program of macOS. By the kernel's word alone: its mark
    /// for Apple's own programs, and one of the folders nobody can write to. Not all of Apple's: some run any script.
    static func isOurs(_ pid: pid_t, prosper: pid_t, whose: (pid_t) -> LabFacts?, real: (String) -> String?) -> Bool {
        if pid > 1, pid == prosper { return true }
        guard let facts = whose(pid), facts.isApples, let path = facts.path else { return false }
        return LabWindowOwner.isInFolders(path) && real(path) == path && !runners.contains(where: path.hasPrefix)
    }

    /// #3483: programs in those folders that run scripts or workflows of the person. What such a one does is not the word of macOS.
    /// Found by what each links to and names; the launcher is one of older systems.
    static let runners = ["Automator Application Stub.app/", "Automator Launcher.app/", "Automator Installer.app/", "FolderActionsDispatcher.app/", "Script Menu.app/",
                          "ShortcutDroplet.app/", "Shortcuts Events.app/", "System Events.app/",
                          "SystemUIServer.app/Contents/XPCServices/com.apple.systemuiserver.scriptrunner.xpc/"].map { "/System/Library/CoreServices/" + $0 }
        + ["/System/Library/Input Methods/Assistive Control.app/"]

    // MARK: the real calls

    static func system() -> [CGEventTapInformation]? { listed(underXCTest: NSClassFromString("XCTestCase") != nil, CGGetEventTapList) }

    /// As ProcessLabFront.listed in Prosper: the whole list or nil. One that fills its room may have been cut. Under a test nothing is read.
    static func listed(underXCTest: Bool, _ read: (UInt32, UnsafeMutablePointer<CGEventTapInformation>?, UnsafeMutablePointer<UInt32>?) -> CGError) -> [CGEventTapInformation]? {
        guard !underXCTest else { return nil }
        for room in [64, 512, 4096] {
            var all = [CGEventTapInformation](repeating: CGEventTapInformation(), count: room), count: UInt32 = 0
            guard read(UInt32(room), &all, &count) == .success else { return nil }
            if count < room { return Array(all.prefix(Int(count))) }
        }
        return nil
    }

    /// macOS tells of each tap that is added or removed (CGEventTypes.h).
    static func systemNotice() -> Notice {
        let notices = Notices([kCGNotifyEventTapAdded, kCGNotifyEventTapRemoved])
        return { notices.came() }
    }

    /// Notices of macOS that are asked for, not waited for. They end with this object.
    final class Notices {
        /// nil: macOS does not tell.
        private let tokens: [Int32?]
        init(_ names: [String]) {
            tokens = names.map { name in
                var token: Int32 = 0
                return notify_register_check(name, &token) == UInt32(NOTIFY_STATUS_OK) ? token : nil
            }
            // The first answer of each is always yes.
            _ = came()
        }
        deinit { for token in tokens { if let token { notify_cancel(token) } } }

        func came() -> Bool {
            var isNew = false
            for token in tokens {
                var check: Int32 = 1
                if let token, notify_check(token, &check) == UInt32(NOTIFY_STATUS_OK), check == 0 { continue }
                isNew = true
            }
            return isNew
        }
    }
}

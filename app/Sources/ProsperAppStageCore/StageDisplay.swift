import Foundation

/// #3061: one display as macOS lists it.
package struct StageDisplay: Equatable, Sendable {
    package var id: UInt32, vendor: UInt32, product: UInt32, serial: UInt32
    package var isMain: Bool, isMirrored: Bool, isAsleep: Bool
    package var x: Int, y: Int, width: Int, height: Int

    package init(id: UInt32, vendor: UInt32, product: UInt32, serial: UInt32, isMain: Bool = false, isMirrored: Bool = false,
                 isAsleep: Bool = false, x: Int = 0, y: Int = 0, width: Int, height: Int) {
        (self.id, self.vendor, self.product, self.serial) = (id, vendor, product, serial)
        (self.isMain, self.isMirrored, self.isAsleep) = (isMain, isMirrored, isAsleep)
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
    }

    /// Why this display cannot be the stage, or nil.
    var wrong: String? {
        if isMain { return "macOS made the invisible display the main one, so Prosper took it away again." }
        if isMirrored { return "macOS mirrored the invisible display, so Prosper took it away again." }
        return nil
    }

    /// #3108: nobody can be looking: the Mac is locked, or no real display is listed that is awake. `ours` is none, and
    /// neither is the invisible display of another Prosper (a beta, another user).
    static func isAway(_ list: [StageDisplay], ours: UInt32?, isLocked: Bool) -> Bool {
        isLocked || !list.contains { $0.id != ours && !$0.isAsleep && !($0.vendor == StageOrder.vendor && $0.product == StageOrder.product) }
    }
}

/// #3108: what the server knows of its ready display and of the person. The one place that says away.
enum StageSight: Equatable {
    case clear
    /// Main or mirrored since then, and nothing says away yet: macOS changes the displays just before it marks the lock.
    case wrong(since: Double)
    case away
    /// No longer away since then; `right`: since when the display is as it must be, without a break.
    case back(since: Double, right: Double?)

    /// Requests are refused, and Prosper was told.
    var isAway: Bool {
        switch self {
        case .away, .back: true
        case .clear, .wrong: false
        }
    }
    /// No window is moved, the front is not guarded and the limits stand still.
    var rests: Bool { self != .clear }
}

/// The display Prosper asks for.
package struct StageOrder: Equatable, Sendable {
    package static let vendor: UInt32 = 0x4253, product: UInt32 = 0x0B30
    package static let width: UInt32 = 1440, height: UInt32 = 900
    package let serial: UInt32
    package init(serial: UInt32) { self.serial = serial }

    func names(_ d: StageDisplay) -> Bool { d.vendor == Self.vendor && d.product == Self.product && d.serial == serial }

    /// One number for each user, each place Prosper lies in and beta or not, the same at every start: macOS remembers a
    /// display by it, and two Prospers that run at once never take the other's display for their own. FNV-1a, never 0.
    package static func serial(user: UInt32, app: String, version: String) -> UInt32 {
        let text = "\(user)|\(app)|\(version.contains("-beta") ? "beta" : "release")"
        let hash = text.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return hash == 0 ? 1 : hash
    }
}

/// Makes and holds at most one display. Every call comes on the server's queue. Tests use StageFakeDisplay: a real one
/// can move the windows of the person at this Mac.
package protocol StageDisplayMaking: AnyObject, Sendable {
    /// What this macOS lacks for a display, or nil. Makes nothing.
    func missing() -> String?
    func displays() -> [StageDisplay]
    /// #3108: the lock screen is there.
    func isLocked() -> Bool
    /// The new display's id; nil when macOS made none (then nothing is held).
    func make(_ order: StageOrder) -> UInt32?
    /// Lets go of the held display; nothing when none is held.
    func letGo()
    /// Calls `changed` after every change of the display list, from now on.
    func watch(_ changed: @escaping @Sendable () -> Void)
}

#if DEBUG
/// The stand-in for tests and for `ProsperAppStage --fake-display`. A release build does not have it.
package final class StageFakeDisplay: StageDisplayMaking, @unchecked Sendable {
    package struct Ways: Sendable {
        package var missing: String?
        package var makesNone = false
        /// Looks at the list until the new display is in it; nil: never.
        package var appearsAfter: Int? = 0
        package var isMain = false, isMirrored = false
        /// The display stays listed after it was let go.
        package var stays = false
        package init() {}
    }
    package static let id: UInt32 = 77
    private let lock = NSLock()
    private var ways: Ways, others: [StageDisplay], held: StageDisplay?, looks = 0, calls: [String] = [], locked = false
    private var changed: (@Sendable () -> Void)?

    package init(_ ways: Ways = Ways(), others: [StageDisplay] = [StageDisplay(id: 1, vendor: 1, product: 1, serial: 1, isMain: true, width: 1728, height: 1117)]) {
        (self.ways, self.others) = (ways, others)
    }

    /// "make <serial>" and "let go", in order.
    package var log: [String] { lock.withLock { calls } }
    package var isHeld: Bool { lock.withLock { held != nil } }

    /// Change the list as macOS would and tell the server; `tells` false: its word comes later than the look.
    package func change(tells: Bool = true, _ body: @Sendable (_ held: inout StageDisplay?, _ others: inout [StageDisplay]) -> Void) {
        let tell = lock.withLock { body(&held, &others); return changed }
        if tells { tell?() }
    }

    /// #3108: the lock mark and the list change as one; `tells` false: nobody says so.
    package func mark(locked: Bool, tells: Bool = true, _ body: @Sendable (_ held: inout StageDisplay?, _ others: inout [StageDisplay]) -> Void = { _, _ in }) {
        let tell = lock.withLock { self.locked = locked; body(&held, &others); return changed }
        if tells { tell?() }
    }
    package func isLocked() -> Bool { lock.withLock { locked } }

    package func missing() -> String? { lock.withLock { ways.missing } }
    package func displays() -> [StageDisplay] {
        lock.withLock {
            guard let held else { return others }
            guard let after = ways.appearsAfter, looks >= after else { looks += 1; return others }
            return others + [held]
        }
    }
    package func make(_ order: StageOrder) -> UInt32? {
        lock.withLock {
            calls.append("make \(order.serial)")
            guard !ways.makesNone else { return nil }
            held = StageDisplay(id: Self.id, vendor: StageOrder.vendor, product: StageOrder.product, serial: order.serial,
                                isMain: ways.isMain, isMirrored: ways.isMirrored, x: 1728, width: 1440, height: 900)
            return Self.id
        }
    }
    package func letGo() {
        lock.withLock {
            guard held != nil else { return }
            calls.append("let go")
            if !ways.stays { held = nil }
        }
    }
    package func watch(_ changed: @escaping @Sendable () -> Void) { lock.withLock { self.changed = changed } }
}
#endif

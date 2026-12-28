// #3143: macOS tells when the Mac is plugged in or unplugged.

import Foundation
import notify

enum PowerSourceWatch {
    private static let queue = DispatchQueue(label: "prosper.power-source", qos: .utility)

    /// `told` comes on a queue of its own. What comes back ends it, from any thread.
    ///
    /// Not IOPSNotificationCreateRunLoopSource: that comes seconds after the plug, and each one leaves a Mach port behind when
    /// it ends, and the window starts and ends one each time it is covered.
    static func start(_ told: @escaping @Sendable () -> Void) -> () -> Void {
        var token = NOTIFY_TOKEN_INVALID
        guard notify_register_dispatch("com.apple.system.powersources.source", &token, queue, { _ in told() }) == NOTIFY_STATUS_OK else { return {} }
        return { [token] in _ = notify_cancel(token) }
    }
}

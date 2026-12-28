// #3143: macOS tells when the Mac is plugged in or unplugged, and at each step of the charge.

import Foundation
import IOKit.ps

enum PowerSourceWatch {
    private final class Box {
        let told: @Sendable () -> Void
        init(_ told: @escaping @Sendable () -> Void) { self.told = told }
    }
    /// `@unchecked Sendable`: only handed to the main queue to be let go there.
    private struct Held: @unchecked Sendable { let box: Unmanaged<Box> }

    /// `told` comes on the main thread. What comes back ends it, from any thread.
    static func start(_ told: @escaping @Sendable () -> Void) -> () -> Void {
        let held = Held(box: .passRetained(Box(told)))
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            if let context { Unmanaged<Box>.fromOpaque(context).takeUnretainedValue().told() }
        }, held.box.toOpaque())?.takeRetainedValue() else {
            held.box.release()
            return {}
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        return {
            CFRunLoopSourceInvalidate(source)
            // A call that has begun on the main thread still has its box.
            DispatchQueue.main.async { held.box.release() }
        }
    }
}

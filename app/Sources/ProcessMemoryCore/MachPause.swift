import Foundation

/// #3451: a program stands still as long as this is there. What holds it is a right of this process (`MachCalls.hold`): when that goes,
/// also because this process ended or was killed, the kernel lets the program go on.
package final class MachPause: Sendable {
    private let hold: mach_port_t, calls: MachCalls
    init(_ hold: mach_port_t, _ calls: MachCalls) { (self.hold, self.calls) = (hold, calls) }
    deinit { calls.letGo(hold) }
}

package enum PauseAnswer: Sendable {
    case paused(MachPause)
    /// The kernel's own answer.
    case refused(kern_return_t)
    case gone
}

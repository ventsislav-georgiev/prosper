import Darwin
import Foundation

/// #3560: rings once, unless it is dropped before. It counts on the clock of LabSystem.clock, which goes on while the Mac sleeps: one
/// whose time ends in sleep rings after waking. Dispatch has no timer on that clock: `deadline` stands still in sleep, and
/// `wallDeadline` moves when somebody sets the time. So it is a timer of the kernel, heard through its kqueue.
package final class LabAlarm: @unchecked Sendable {   // the source is only cancelled
    private let source: DispatchSourceRead?
    package init(_ source: DispatchSourceRead?) { self.source = source }
    deinit { source?.cancel() }

    @Sendable package static func system(_ nanoseconds: UInt64, _ queue: DispatchQueue, _ body: @escaping @Sendable () -> Void) -> LabAlarm? {
        let timer = kqueue()
        guard timer >= 0 else { return nil }
        var wish = kevent(ident: 1, filter: Int16(EVFILT_TIMER), flags: UInt16(EV_ADD | EV_ONESHOT),
                          fflags: UInt32(NOTE_NSECONDS | NOTE_MACH_CONTINUOUS_TIME), data: Int(clamping: nanoseconds), udata: nil)
        guard kevent(timer, &wish, 1, nil, 0, nil) == 0 else {
            close(timer)
            return nil
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: timer, queue: queue)
        source.setEventHandler { [weak source] in
            source?.cancel()   // nobody takes the event, so it would come again
            body()
        }
        source.setCancelHandler { close(timer) }
        source.resume()
        return LabAlarm(source)
    }
}

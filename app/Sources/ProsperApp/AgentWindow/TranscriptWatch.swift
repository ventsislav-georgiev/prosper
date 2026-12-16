import Foundation

// #786: the transcript file's change watch. The tail it wakes (TranscriptTail, LineBuffer) is ProsperDCH's (#2685).

/// A kqueue (DispatchSource) watch on one file; fires on the main queue. Cancelled
/// on deinit, so dropping it stops all work (nothing runs while the view is closed).
final class TranscriptWatch {
    private let source: DispatchSourceFileSystemObject

    init?(path: String, onChange: @escaping @MainActor () -> Void) {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { onChange() } }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }
}

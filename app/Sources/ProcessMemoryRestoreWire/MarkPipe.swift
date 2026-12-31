import Darwin
import Foundation
import ProcessMemoryRestore
import ProsperAppStageCore

/// One end of the socket pair. No call here waits longer than it is told, and none ends this process: SIGPIPE is off by the
/// option of the socket itself (SO_NOSIGPIPE in StagePipe.prepare), so it does not hang on what the program does with signals.
package final class MarkPipe {
    package enum Failure: Equatable, Sendable {
        /// The other end is closed.
        case closed
        /// It is open, and nobody made room in time.
        case stuck
    }

    package let fd: Int32
    /// Of a write. A part of a frame may be out, so nothing more is written.
    package private(set) var failure: Failure?
    private var isOpen = true

    /// Takes ownership of `fd`.
    package init(owning fd: Int32) {
        self.fd = fd
        StagePipe.prepare(fd)   // also close-on-exec
    }
    deinit { close() }

    package func close() {
        guard isOpen else { return }
        isOpen = false
        _ = Darwin.close(fd)
    }

    /// Milliseconds awake.
    package static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 }

    /// All of it within so many milliseconds, or false for good.
    package func write(_ bytes: [UInt8], within time: UInt64) -> Bool {
        guard isOpen, failure == nil else { return false }
        let start = Self.now()
        var rest = bytes[...]
        while !rest.isEmpty {
            let (count, why) = rest.withUnsafeBytes { (Darwin.send(fd, $0.baseAddress, $0.count, 0), errno) }
            if count > 0 {
                rest = rest.dropFirst(count)
                continue
            }
            guard count < 0, why == EAGAIN || why == EINTR else {
                failure = .closed
                return false
            }
            let gone = Self.now() - start
            guard gone < time else {
                failure = .stuck
                return false
            }
            _ = wait(for: POLLOUT, time - gone)
        }
        return true
    }

    /// Something can be read, or the other end is closed.
    package func hasNews(within time: UInt64) -> Bool { isOpen && wait(for: POLLIN, time) }

    /// Never waits, and takes no more than `most` bytes.
    package func receive(most: Int = 4096) -> StagePipe.Got {
        guard isOpen, most > 0 else { return .end }
        var chunk = [UInt8](repeating: 0, count: most)
        let count = recv(fd, &chunk, most, MSG_DONTWAIT), why = errno
        if count > 0 { return .bytes(Array(chunk.prefix(count))) }
        return count < 0 && (why == EAGAIN || why == EINTR) ? .nothing : .end
    }

    /// Only time passes. Never news.
    static func pause(_ time: UInt64) -> Bool {
        _ = poll(nil, 0, Int32(clamping: time))
        return false
    }

    private func wait(for what: Int32, _ time: UInt64) -> Bool {
        var one = pollfd(fd: fd, events: Int16(what), revents: 0)
        return poll(&one, 1, Int32(clamping: time)) > 0
    }
}

/// How Prosper hears what became of the target when its memory tool is dead (S6): one byte over a pipe of its own, which goes
/// one way only. It chooses a text and nothing else.
package enum MarkFate: Equatable, Sendable {
    case told(MarkReport.Code)
    /// Another byte, or none.
    case unknown

    init(_ byte: UInt8?) { self = byte.flatMap(MarkReport.Code.init(rawValue:)).map(MarkFate.told) ?? .unknown }

    /// A pipe(2), whose reading end cannot be written to. Neither end goes to a child by itself.
    package static func pipe() -> (prosper: Int32, cleaner: Int32)? {
        var ends: [Int32] = [-1, -1]
        guard Darwin.pipe(&ends) == 0 else { return nil }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        return (ends[0], ends[1])
    }
}

/// The clean-up process's end of it.
package final class MarkFateWriter {
    private let fd: Int32
    private var isOpen = true

    /// Takes ownership of `fd`. nil: it can be read from as well, or is no pipe; it is closed then.
    package init?(owning fd: Int32) {
        self.fd = fd
        var about = stat()
        let how = fcntl(fd, F_GETFL)
        guard how >= 0, how & O_ACCMODE == O_WRONLY, fstat(fd, &about) == 0, about.st_mode & S_IFMT == S_IFIFO,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, how | O_NONBLOCK) == 0,
              // A pipe has no option as a socket has. This is the same for a file number: an error, never a signal.
              fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else {
            close()
            return nil
        }
    }
    deinit { close() }

    package func close() {
        guard isOpen else { return }
        isOpen = false
        _ = Darwin.close(fd)
    }

    /// false: Prosper is gone.
    package func tell(_ code: MarkReport.Code) -> Bool {
        var byte = code.rawValue
        return isOpen && Darwin.write(fd, &byte, 1) == 1
    }
}

/// Prosper's end.
package final class MarkFateReader {
    private let fd: Int32
    private var last: UInt8?
    /// The clean-up process has ended: `fate` is final.
    package private(set) var isEnded = false

    /// Takes ownership of `fd`.
    package init(owning fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    }
    deinit { _ = Darwin.close(fd) }

    /// By the last byte so far.
    package var fate: MarkFate { MarkFate(last) }

    /// When something is there. Never waits; keeps one byte, however many come.
    package func read() {
        guard !isEnded else { return }
        var chunk = [UInt8](repeating: 0, count: 256)
        let count = Darwin.read(fd, &chunk, chunk.count), why = errno
        if count > 0 { last = chunk.prefix(count).last } else if count == 0 || (why != EAGAIN && why != EINTR) { isEnded = true }
    }
}

import Darwin
import Foundation

/// #3614 (sec-1, H2 and H3): one open file that came over a pipe or is to go over one, closed when nobody has it any more. In Prosper this
/// is the one thing that holds the file of a saved start: it can look at what the file is, send it and close it. The number stays in here,
/// and nothing here reads the file or maps it.
package final class StageFile: Sendable {
    private let descriptor: Int32

    /// It belongs to this object from here on.
    private init(taking descriptor: Int32) { self.descriptor = descriptor }

    /// The same open file under a number of its own; `descriptor` stays the caller's. nil: macOS has no number left, or it is not open.
    package convenience init?(copying descriptor: Int32) {
        let own = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard own >= 0 else { return nil }
        self.init(taking: own)
    }

    deinit { close(descriptor) }

    /// #3615: in the memory tool only, which makes a clone of its own of it (LabStarts): another number for the same open file, which belongs to
    /// the caller. nil: macOS has no number left.
    package func copyForTheTool() -> Int32? {
        let own = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        return own >= 0 ? own : nil
    }

    /// Open for reading only, a regular file of this user without a name, as long as was said and not over the limit, and no child gets it.
    package func isAsTold(size: UInt64, limit: UInt64, user: uid_t = geteuid()) -> Bool {
        var info = stat()
        let mode = fcntl(descriptor, F_GETFL), passing = fcntl(descriptor, F_GETFD)
        guard mode >= 0, passing >= 0, fstat(descriptor, &info) == 0 else { return false }
        return mode & O_ACCMODE == O_RDONLY && passing & FD_CLOEXEC != 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == user
            && info.st_nlink == 0 && UInt64(exactly: info.st_size) == size && size <= limit
    }

    /// Sends these bytes, and the file with the first of them: how many went out, and errno. With none the file did not go either.
    package func send(_ bytes: UnsafeRawBufferPointer, to pipe: Int32) -> (count: Int, error: Int32) {
        withUnsafeTemporaryAllocation(byteCount: StagePipe.controlHead + 4, alignment: 4) { control in
            let length = socklen_t(control.count)
            control.storeBytes(of: cmsghdr(cmsg_len: length, cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
            control.storeBytes(of: descriptor, toByteOffset: StagePipe.controlHead, as: Int32.self)
            var part = iovec(iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress), iov_len: bytes.count)
            return withUnsafeMutablePointer(to: &part) { part in
                var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: part, msg_iovlen: 1, msg_control: control.baseAddress, msg_controllen: length, msg_flags: 0)
                let count = sendmsg(pipe, &message, 0)
                return (count, errno)
            }
        }
    }

    /// The files of one read, each with close-on-exec before anything else is done. `length`: of what macOS wrote there.
    fileprivate static func all(in control: UnsafeMutableRawBufferPointer, _ length: Int) -> [StageFile] {
        var files: [StageFile] = [], at = 0
        let end = min(length, control.count)
        while at + StagePipe.controlHead <= end {
            let head = control.loadUnaligned(fromByteOffset: at, as: cmsghdr.self), size = Int(head.cmsg_len)
            guard size >= StagePipe.controlHead else { break }
            // One that was cut says its whole length: only the numbers that are there.
            let stop = min(size, end - at)
            if head.cmsg_level == SOL_SOCKET, head.cmsg_type == SCM_RIGHTS {
                for number in 0..<(stop - StagePipe.controlHead) / 4 {
                    let descriptor = control.loadUnaligned(fromByteOffset: at + StagePipe.controlHead + number * 4, as: Int32.self)
                    _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
                    files.append(StageFile(taking: descriptor))
                }
            }
            at += (stop + 3) & ~3
        }
        return files
    }
}

/// What came along with the bytes of one read, with the first of them.
package enum StageCargo: Sendable {
    case none, one(StageFile)
    /// More than one file, or more than there was room for. All that can be closed is closed.
    case tooMuch
}

/// #3614: one read of a pipe on which files travel.
package struct StageLoad: Sendable {
    package let bytes: [UInt8], cargo: StageCargo
    package init(bytes: [UInt8], cargo: StageCargo) { (self.bytes, self.cargo) = (bytes, cargo) }
}

/// What the StageProven.hand for such a pipe gives proven bytes to.
package protocol StageTakingFiles: StageTaking {
    mutating func push(_ load: StageLoad)
}

extension StagePipe {
    /// Of a control message, before its files.
    static let controlHead = MemoryLayout<cmsghdr>.size
    /// Room for the files of one read. Measured on macOS 27.3 with a socket pair: 254 files go in one message, 255 are refused with EINVAL, and
    /// one read never brings the files of two messages. Room for four times as many, should that change: a file without room is open in here
    /// (measured too), and nobody hears its number.
    package static let mostFiles = 1024

    package enum GotLoad: Sendable { case load(StageLoad), nothing, end }

    /// #3614: as `receive`, for the pipe of the memory tool, which is read by nothing else: a plain read leaves a file that came along open in
    /// here. Measured: a read ends before the first byte that has a file, so a file always came with the first byte of its read.
    package static func receiveLoad(_ fd: Int32, room files: Int = mostFiles) -> GotLoad {
        var chunk = [UInt8](repeating: 0, count: 2048)
        let (n, error, cargo) = withUnsafeTemporaryAllocation(byteCount: controlHead + 4 * files, alignment: 4) { control in
            chunk.withUnsafeMutableBytes { bytes in
                var part = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                return withUnsafeMutablePointer(to: &part) { part -> (Int, Int32, StageCargo) in
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: part, msg_iovlen: 1, msg_control: control.baseAddress,
                                         msg_controllen: socklen_t(control.count), msg_flags: 0)
                    let n = recvmsg(fd, &message, MSG_DONTWAIT), error = errno
                    guard n >= 0 else { return (n, error, .none) }
                    let all = StageFile.all(in: control, Int(message.msg_controllen))
                    if message.msg_flags & MSG_CTRUNC != 0 || all.count > 1 { return (n, error, .tooMuch) }
                    return (n, error, all.first.map(StageCargo.one) ?? .none)
                }
            }
        }
        if n > 0 { return .load(StageLoad(bytes: Array(chunk.prefix(n)), cargo: cargo)) }
        return n < 0 && (error == EAGAIN || error == EINTR) ? .nothing : .end
    }

    /// `rest` for such a pipe, read by read, so that each file stays with its bytes.
    static func restOfLoads(_ fd: Int32, within milliseconds: Int32 = 200) -> [StageLoad]? {
        let end = ContinuousClock.now + .milliseconds(milliseconds)
        var rest: [StageLoad] = [], count = 0, wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        repeat {
            let left = ContinuousClock.now.duration(to: end) / .milliseconds(1)
            _ = poll(&wait, 1, Int32(max(0, left.rounded(.up))))
            switch receiveLoad(fd) {
            case .load(let more):
                rest.append(more)
                count += more.bytes.count
                if count > Int(StageWire.room) { return nil }
            case .nothing: break
            case .end: return rest
            }
        } while ContinuousClock.now < end
        return nil
    }
}

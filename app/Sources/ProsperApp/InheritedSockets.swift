import Darwin
import os

/// #3082: at its start Prosper lets go of the unix sockets somebody else handed it. macOS names as the peer of a socket the
/// process that LAST USED the other end (StagePeer): one line written to a foreign standard error would make Prosper that
/// process. macOS itself has opened no unix socket this early, so all of them are foreign.
///
/// Only Darwin and os: InheritedSocketsTests compiles this file into a small program of its own.
enum InheritedSockets {
    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "startup")

    /// A unix socket at 0, 1 or 2 becomes /dev/null (closed when that cannot be opened), one above is closed. A pipe, a
    /// file, a terminal, a network socket and a closed number stay as they are. `note` hears how many, if there were any.
    static func letGo(
        list: () -> [Int32]? = openNumbers,
        note: (_ standard: Int, _ above: Int) -> Void = { standard, above in
            log.notice("inherited unix sockets let go: \(standard) of 0-2, \(above) above")
        }
    ) {
        var standard = 0, above = 0
        for fd in list() ?? Array(0..<getdtablesize()) where isUnixSocket(fd) {
            guard fd <= 2 else { close(fd); above += 1; continue }
            standard += 1
            // `null` can itself be 0 or 1, when that number was closed: closed again after the copy.
            let null = open("/dev/null", O_RDWR)
            if null < 0 || dup2(null, fd) < 0 { close(fd) }
            if null >= 0 { close(null) }
        }
        if standard + above > 0 { note(standard, above) }
    }

    /// Every open file number of this process, also above a limit that was lowered later. nil: macOS did not say.
    static func openNumbers() -> [Int32]? {
        let need = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard need > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(need) / stride + 16)
        let got = files.withUnsafeMutableBytes { proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return nil }
        return files.prefix(Int(got) / stride).map(\.proc_fd)
    }

    private static func isUnixSocket(_ fd: Int32) -> Bool {
        var address = sockaddr_storage()
        var size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let got = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        return got == 0 && address.ss_family == sa_family_t(AF_UNIX)
    }
}

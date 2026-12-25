import Darwin
import Foundation

/// #2910 (#2901, piece C4): the ONE thing the cleanup lets git change: it takes a work copy away, for good (the person ruled
/// so on 24 December). `CleanupRead` stays the closed list of what is only read. The branch and its commits stay.
/// Git's own refusal is no safety net (#2907: it says nothing of ignored files, of files it was told not to look at, of
/// commits on no branch), so only `CleanupRemover` runs this, right after everything was asked anew.
struct CleanupWrite: Sendable, Equatable {
    private let path: String
    /// Where git runs: the repository's common folder, also for a bare one. Never the folder that goes.
    private let folder: String

    /// nil: not a work copy, or a name that must not be handed on. Process passes an argument on in decomposed form, so
    /// only an ASCII path reaches git as it was read; every other work copy stays.
    init?(_ item: CleanupItem) {
        guard item.kind == .workCopy, item.path.hasPrefix("/"), item.repository.hasPrefix("/"),
              item.path.utf8.allSatisfy({ (1..<0x80).contains($0) }),
              !CleanupFinder.isIn(item.repository, item.path) else { return nil }
        path = item.path
        folder = item.repository
    }

    var arguments: [String] { ["worktree", "remove", "--", path] }

    /// The git that read, with this copy's filters blanked as the look had them. git asks its own `status` once more
    /// before it starts, and that child gets the same environment: with untracked files told to be shown it refuses on
    /// one, whatever the repository says (measured, git 2.54.0). nil: the filters could not be read.
    func git(_ reader: CleanupGit) async -> CleanupGit? {
        let quiet: CleanupGit? = switch await reader.ask(.filters, in: path) {
        case .ok(let names): reader.withoutFilters(names)
        case .no: reader
        case .failed: nil
        }
        guard var quiet else { return nil }
        quiet.settings.append(("status.showUntrackedFiles", "all"))
        return quiet
    }

    /// nil: git ended with 0. Else what it said. Believe neither: look at the disk.
    ///
    /// No limit, and nothing here ends it: half done is worse than slow. So it is not in ProcessGroups.livePGIDs, whose
    /// groups Prosper ends when it quits; git goes on alone then. (Should it have something to say after that, nobody
    /// reads it and the system ends git there. It speaks when it refuses, or when a file would not go.)
    func run(_ git: CleanupGit) async -> String? {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: execute(git)) }
        }
    }

    private func execute(_ git: CleanupGit) -> String? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: git.tool)
        p.arguments = arguments
        p.environment = git.environment
        p.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return "git did not start" }
        var said = Data(), buf = [UInt8](repeating: 0, count: 4096)
        var end = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while true {
            let exited = !p.isRunning   // before the poll: an empty pipe after it is final
            let ready = poll(&end, 1, exited ? 0 : 50)
            if ready < 0, errno == EINTR { continue }
            if ready < 0 || ready == 0 && exited { break }
            guard ready > 0 else { continue }
            let n = Darwin.read(end.fd, &buf, buf.count)
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            guard n > 0 else { break }
            said.append(contentsOf: buf[0..<min(n, max(0, Self.mostSaid - said.count))])   // the rest is read and dropped
        }
        // isRunning alone is asked, as in CleanupGit: a thread that waits for the exit is not always woken.
        while p.isRunning { usleep(5_000) }
        try? pipe.fileHandleForReading.close()
        let words = String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.terminationReason == .exit else { return "git was ended by signal \(p.terminationStatus)" }
        if p.terminationStatus == 0 { return nil }
        return "git ended with \(p.terminationStatus)" + (words.isEmpty ? "" : ": " + words)
    }

    static let mostSaid = 1000
}

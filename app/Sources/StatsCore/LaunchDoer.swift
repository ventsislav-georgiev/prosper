// #3149: starts, stops, restarts, enables and disables one of the person's own jobs, by launchctl. The only place that asks
// launchd to change something. A label and a path come from a file that somebody else wrote: both are checked here, right
// before, whatever the menu thought. How it went is what is read afterwards; launchctl's exit code alone says nothing.

import Darwin
import Foundation

public enum LaunchAction: Sendable, Hashable, CaseIterable { case start, stop, restart, enable, disable }

/// How launchctl ended.
public struct LaunchAnswer: Sendable, Equatable {
    /// nil: it did not start, or did not end in time.
    public var status: Int32?
    public var text: String
    public var isLate: Bool
    public init(status: Int32?, text: String = "", isLate: Bool = false) { (self.status, self.text, self.isLate) = (status, text, isLate) }
}

/// What came of asking; not yet what came of the job.
public enum LaunchSent: Sendable, Equatable {
    /// No program was started.
    case refused(String)
    case accepted
    /// macOS protects it.
    case forbidden
    case failed(String)
    case late
}

extension LaunchJob {
    public var pid: Int32? { if case .running(let pid) = state { pid } else { nil } }
    /// launchd starts it again when it ends, always or under some conditions.
    public var isKept: Bool { loaded?.isOnDemand == false || (plist.map { $0.keepAlive != .no } ?? false) }
}

public actor LaunchDoer {
    public static let tool = "/bin/launchctl"
    static let longestLabel = 255, longestLine = 400
    public static let changed = "changed meanwhile", untold = "macOS did not tell whether it runs"

    private let reader: LaunchJobReader, uid: uid_t, limit: Duration
    private let run: @Sendable ([String]) async -> LaunchAnswer
    private let refusal: @Sendable (LaunchAction, LaunchJob) -> String?
    private let pause: @Sendable (Duration) async throws -> Void
    /// One action at a time; and a call that never came back lets no other one start.
    private var isBusy = false, isOut = false

    /// `run`: starts a program, given its path and arguments, with no shell. `refusal`: Prosper's own rules for the job.
    public init(reader: LaunchJobReader, uid: uid_t = getuid(), limit: Duration = .seconds(12),
                pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                refusal: @escaping @Sendable (LaunchAction, LaunchJob) -> String?, run: @escaping @Sendable ([String]) async -> LaunchAnswer) {
        (self.reader, self.uid, self.limit, self.pause, self.refusal, self.run) = (reader, uid, limit, pause, refusal, run)
    }

    // MARK: what can be done

    /// Letters, digits, ".", "-" and "_": nothing that launchctl could take for another target or for a switch.
    public static func isPlain(_ label: String) -> Bool {
        let bytes = label.utf8
        guard bytes.count <= longestLabel, bytes.first != UInt8(ascii: "-") else { return false }
        func isWord(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) }
        return bytes.contains(where: isWord) && bytes.allSatisfy { isWord($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }
    }

    /// Why nothing at all is done with it, whatever its state is.
    public static func outside(_ job: LaunchJob) -> String? {
        guard job.domain == .user, job.plist.map({ $0.place.domain == .user }) ?? true else { return "it is a job of the whole Mac, which only an administrator may change" }
        return isPlain(job.label) ? nil : "its label has signs that Prosper does not pass on"
    }

    /// Why the action makes no sense for it now.
    public static func obstacle(_ action: LaunchAction, _ job: LaunchJob) -> String? {
        outside(job) ?? inTheWay(action, job)
    }

    /// #3679: the same, whoever's job it is.
    public static func inTheWay(_ action: LaunchAction, _ job: LaunchJob) -> String? {
        switch action {
        case .enable: return job.isDisabled == false ? "it is enabled already" : nil
        case .disable: return job.isDisabled == true ? "it is disabled already" : nil
        case .start, .stop, .restart: break
        }
        switch job.state {
        case .notTold: return untold
        case .running: return action == .start ? "it runs already" : nil
        case .stopped, .notLoaded: if action != .start { return "it does not run" }
        }
        if job.isDisabled == true { return "it is disabled. Enable it first" }
        guard job.state == .notLoaded else { return nil }
        guard let plist = job.plist else { return "macOS has not loaded it, and it has no property list" }
        return plist.problem == nil ? nil : "its property list cannot be used"
    }

    /// The path goes to launchctl only as it was found: directly in one of the person's folders, a plain file and no link.
    static func isUsable(_ plist: LaunchPlist, in folders: [LaunchFolder]) -> Bool {
        let name = (plist.path as NSString).lastPathComponent
        guard name.hasSuffix(".plist"), folders.contains(where: { $0.place == plist.place && $0.place.domain == .user && $0.path.hasPrefix("/") && $0.path + "/" + name == plist.path }) else { return false }
        var about = stat()
        return lstat(plist.path, &about) == 0 && about.st_mode & S_IFMT == S_IFREG
    }

    // MARK: doing it

    /// `asked`: the job as the person saw it. Call it from a task that nobody cancels: launchctl would end halfway.
    public func send(_ action: LaunchAction, _ asked: LaunchJob) async -> LaunchSent {
        if let why = Self.outside(asked) { return .refused(why) }
        guard !isBusy, !isOut else { return .refused("macOS is still at work on the action before it") }
        isBusy = true
        defer { isBusy = false }
        guard let now = await reader.now(asked, withDisabled: false), now.state != .notTold else { return .refused(Self.untold) }
        guard now.label == asked.label, now.plist == asked.plist, asked.pid == nil || now.pid == asked.pid else { return .refused(Self.changed) }
        if let why = refusal(action, now) ?? Self.obstacle(action, now) { return .refused(why) }

        let domain = "gui/\(uid)", target = domain + "/" + now.label
        switch action {
        case .enable: return await call("enable", target)
        case .disable: return await call("disable", target)
        case .restart: return await call("kickstart", "-k", target)
        case .stop: return now.isKept ? await call("bootout", target) : await call("kill", "SIGTERM", target)
        case .start:
            guard now.state == .notLoaded else { return await call("kickstart", target) }
            guard let plist = now.plist, Self.isUsable(plist, in: reader.folders) else { return .refused("its property list is not a plain file in a folder of yours") }
            let sent = await call("bootstrap", domain, plist.path)
            guard sent == .accepted else { return sent }
            // One that starts by itself has a moment for it, or a short job would run twice.
            for _ in 0..<(now.start == .always || now.start == .atStart ? 4 : 1) {
                try? await pause(.milliseconds(500))
                if await reader.now(asked, withDisabled: false)?.pid != nil { return .accepted }
            }
            return await call("kickstart", target)
        }
    }

    private func call(_ arguments: String...) async -> LaunchSent {
        guard !isOut else { return .refused("macOS is still at work on the action before it") }
        isOut = true
        let (answers, giving) = AsyncStream.makeStream(of: LaunchAnswer.self, bufferingPolicy: .bufferingOldest(1))
        let run = run, limit = limit
        Task {
            let answer = await run([Self.tool] + arguments)
            isOut = false
            giving.yield(answer)
            giving.finish()
        }
        let watch = Task {
            try? await Task.sleep(for: limit)
            giving.finish()
        }
        defer { watch.cancel() }
        for await answer in answers { return Self.sent(answer) }
        return .late
    }

    static func sent(_ answer: LaunchAnswer) -> LaunchSent {
        if answer.isLate { return .late }
        let start = answer.text.prefix(1 << 16)
        switch answer.status {
        case 0, 36: return .accepted            // 36, EINPROGRESS: it has begun
        case 150: return .forbidden
        default:
            if start.contains("System Integrity Protection") { return .forbidden }
            let line = start.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) }.map { String($0.prefix(longestLine)) }
            return .failed(line ?? answer.status.map { "error \($0)" } ?? "launchctl did not start")
        }
    }

    // MARK: how it went

    /// The job as it is now, read for this; nil: not told.
    public func look(_ action: LaunchAction, _ asked: LaunchJob) async -> LaunchJob? {
        await reader.now(asked, withDisabled: action == .enable || action == .disable)
    }

    public static func isReached(_ action: LaunchAction, _ asked: LaunchJob, _ now: LaunchJob) -> Bool {
        switch action {
        case .start: now.pid != nil
        case .stop: now.state == .stopped || now.state == .notLoaded
        case .restart: now.pid != nil && now.pid != asked.pid
        case .enable: now.isDisabled == false
        case .disable: now.isDisabled == true
        }
    }
}

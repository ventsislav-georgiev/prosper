import Darwin
import Foundation
import ProcessHelperCore

// #3679: does to one job of the whole Mac what an administrator said yes to. HelperJobs decides which job, whether at all, and the words;
// here Apple's tool is started with them, and launchd's list is read until it shows what came of it. How the tool ended says nothing.

/// What an act on a job needs of the Mac. A test gives its own.
struct HelperJobOutside: Sendable {
    /// What it has may take seconds.
    var eyes: @Sendable (_ person: uid_t) -> HelperJobEyes
    /// The full path first. No child: the errno.
    var spawn: @Sendable (_ words: [String]) -> (child: DiskTraceChild?, errno: Int32)
    /// By force. Only ever for a child that was not waited for yet, so its number is no other program's.
    var end: @Sendable (_ pid: Int32) -> Void
    /// Milliseconds.
    var pause: @Sendable (UInt32) -> Void

    static let live = HelperJobOutside(eyes: { HelperJobRun.eyes(person: $0) }, spawn: { words in
        guard let path = words.first else { return (nil, EINVAL) }
        return DiskTraceOutside.start(path, Array(words.dropFirst()))
    }, end: { _ = kill($0, SIGKILL) }, pause: { usleep($0 * 1_000) })
    /// Knows no job and starts nothing.
    static let none = HelperJobOutside(eyes: { _ in
        HelperJobEyes(programs: HelperEyes(ours: getpid(), look: { _ in .unreadable }, facts: { _ in nil }, teams: { nil }), file: { _ in nil },
                      loaded: { nil }, files: { nil }, isOff: { _ in nil }, path: { _ in nil })
    }, spawn: { _ in (nil, ENOENT) }, end: { _ in }, pause: { _ in })
}

enum HelperJobRun {
    /// Nanoseconds the tool has; after it was ended by force, so long again is waited for it.
    static let limit: UInt64 = 15_000_000_000, grace: UInt64 = 5_000_000_000
    /// Milliseconds between two looks at the list.
    static let turn: UInt32 = 500

    struct Done: Sendable, Equatable {
        var result: HelperResult, outcome: HelperJobOutcome? = nil, errno: Int32 = 0
    }

    /// On the queue of the acts, so one at a time. It comes back when the list shows what came of it, or after HelperJobAsk.patience.
    /// - Parameter stop: why nothing is done any more: the caller or the person at the screen is gone.
    static func run(_ ask: HelperJobAsk, _ outside: HelperJobOutside, _ person: uid_t, now: () -> UInt64, stop: () -> HelperResult?) -> Done {
        let eyes = outside.eyes(person), words = ask.words(eyes, digest: HelperJobKey.init(label:))
        if let why = stop() { return Done(result: why) }        // after the looking, which may take seconds
        guard let words else { return Done(result: .gone) }
        let since = now(), (child, errno) = outside.spawn(words)
        guard let child else { return Done(result: .unreadable, errno: errno) }

        var said: HelperJobOutcome?, isOver = false, isCut = false
        while true {
            let time = now()
            if !isOver {
                _ = read(child, 0)      // nobody needs its words, but it must not stand still in a full pipe
                isOver = child.hasEnded()
                if !isOver, !isCut, passed(since, time) >= limit {
                    isCut = true
                    outside.end(child.pid)
                }
            }
            // It was started: from here on nothing is called back. When nobody waits for the answer, nobody looks.
            if said == nil { said = stop() == nil ? ask.outcome(eyes, since: since, now: time, hasEnded: isOver && !isCut) : .notKnownYet }
            if let said {
                if isOver { break }
                if isCut, passed(since, time) >= limit + grace {
                    wait(child, outside)
                    return Done(result: .done, outcome: said)
                }
            }
            outside.pause(turn)
        }
        child.close()
        return Done(result: .done, outcome: said)
    }

    private static func passed(_ from: UInt64, _ to: UInt64) -> UInt64 { to > from ? to - from : 0 }

    /// The kernel holds it although it was ended by force: a thread of its own waits for it, and the acts go on.
    private static func wait(_ child: DiskTraceChild, _ outside: HelperJobOutside) {
        Thread.detachNewThread {
            while !child.hasEnded() { outside.pause(1_000) }
            child.close()
        }
    }

    /// What is there now. nil: nothing more will come.
    private static func read(_ child: DiskTraceChild, _ wait: Int32) -> [UInt8]? {
        var room = [UInt8](repeating: 0, count: 64 << 10)
        let count = room.withUnsafeMutableBytes { child.read($0, wait) }
        return count < 0 ? nil : Array(room.prefix(count))
    }

    // MARK: what is switched off

    /// The tool's own list of what was switched on and off by hand. nil: not told in time, or too much of it.
    static func overrides(_ outside: HelperJobOutside, now: () -> UInt64) -> String? {
        let since = now()
        guard let child = outside.spawn([HelperJobAsk.tool, "print-disabled", "system"]).child else { return nil }
        var text: [UInt8] = [], isWhole = false
        while text.count <= most, passed(since, now()) < patience {
            guard let more = read(child, 50) else { isWhole = true; break }
            text += more
        }
        if !child.hasEnded() {
            if !isWhole { outside.end(child.pid) }
            wait(child, outside)
        } else { child.close() }
        return isWhole ? String(decoding: text, as: UTF8.self) : nil
    }
    private static let most = 1 << 20, patience: UInt64 = 5_000_000_000

    /// Whole lines only, so no label can stand for another one. nil: it is no such list, or this label is not in it.
    static func isOff(_ label: String, in text: String) -> Bool? {
        guard text.contains("disabled services") else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            switch line.drop(while: { $0 == " " || $0 == "\t" }) {
            case "\"\(label)\" => disabled", "\"\(label)\" => true": return true
            case "\"\(label)\" => enabled", "\"\(label)\" => false": return false
            default: continue
            }
        }
        return nil
    }

    // MARK: this Mac

    static func eyes(person: uid_t) -> HelperJobEyes {
        HelperJobEyes(programs: ProcessHelperEyes.live(person: person), file: { path in
            let reader = ProcessHelperReads.reader(person), file = URL(fileURLWithPath: path)
            return ProcessHelperReads.waited { await reader.facts(file: file, session: .none) }
        }, loaded: HelperJobsLive.loaded, files: { HelperJobsLive.files() }, isOff: { label in
            guard let text = overrides(.live, now: { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }), text.contains("disabled services") else { return nil }
            return isOff(label, in: text) ?? HelperJobsLive.files()?.first { $0.label == label }?.isOff ?? false
        }, path: HelperJobsLive.facts)
    }
}

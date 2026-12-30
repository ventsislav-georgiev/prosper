import Darwin
import Foundation
import ProsperDCH

/// #2904: what each session used of all the use the pool saw in the last 24 hours. A share, never money and never a
/// token count: the weights (AgentPoolCapacity's own table) stay inside this file.
package struct AgentPoolSessionUseReading: Equatable, Sendable {
    /// Session id -> its part (over 0, up to 1) of all use in the window, subagents counted in. No entry: no use.
    package var use: [String: Double] = [:]
    /// #3227: how much all of that weighs, on the scale of `weight(_:)`: `use` times this is a session's own weight.
    package var all = 1.0
    /// Every session with a row in the files read (yesterday's and today's), so known to go through the pool.
    package var seen: Set<String> = []
    /// The `now` of the read that made this answer.
    package var at: Double
    /// A later read failed: this is the last answer, not a new one.
    package var isOld = false
    /// Lines that were not usable rows, in the files read.
    package var skipped = 0

    /// #3227: of a pool that is off: it saw nothing.
    package static let nothing = AgentPoolSessionUseReading(at: 0)

    /// #3227: what dch counted for one session, as one weight on the scale of the pool's own rows; 0 for nothing used, nil
    /// when it cannot be weighed (not known).
    package static func weight(_ usage: DchListRow.Usage) -> Double? {
        let table = switch usage.source {
        case .claude: ClaudeHarness.prices
        case .codex: AgentPoolCodexHarness.prices
        }
        var sum = 0.0
        for m in usage.models {
            guard let one = AgentPoolCapacity.dollars(model: m.name, usage: AgentPoolTokenUsage(
                input: Double(m.input), output: Double(m.output), cacheRead: Double(m.cacheRead),
                cacheWrite5m: Double(m.cacheWrite5m), cacheWrite1h: Double(m.cacheWrite1h)), table: table) else { return nil }
            sum += one
        }
        return sum
    }

    /// Each id's share among `ids` (the tiles on show); an id without use has none. An id given twice counts once.
    /// #3227: `outside` holds the weights of the other tiles, which the pool does not know (no id is in both).
    package func shares(among ids: [String], outside: [String: Double] = [:]) -> [String: Double] {
        let use = outside.filter { $0.value > 0 }.mapValues { $0 / all }.merging(self.use) { _, own in own }
        let ids = ids + outside.keys
        // Sorted: the sum, and so every share, is the same to the last bit whatever order the tiles come in.
        let known = Set(ids).sorted().compactMap { id in use[id].map { (id, $0) } }
        let base = known.reduce(0) { $0 + $1.1 }
        guard base > 0 else { return [:] }
        return Dictionary(uniqueKeysWithValues: known.map { ($0.0, $0.1 / base) })
    }
}

/// #2904: the reader behind it, over the pool's day files (AgentPoolUsageRecord). The first read takes the two files the
/// last 24 hours touch, whole; each later one takes only the bytes added. It reads when asked and never by itself: no
/// timer, no watcher. `close()`, or letting go of the object, stops a read under way and drops everything held.
///
/// The files are outside data:
/// - missing: no rows, the same as a day without replies (the pool makes the file with its first row);
/// - cut, replaced (another file under the name) or written anew (the bytes before our place changed): read whole again;
/// - half a line at the end: left where it is until its newline comes;
/// - a line that does not decode, or is too long: skipped and counted;
/// - not a plain file, not readable, or far over the writer's own cap: the read failed, the last answer stays, `isOld`.
package final class AgentPoolSessionUse: @unchecked Sendable {
    package static let window = AgentPoolUsageRange.day.seconds
    static let chunkSize = 64 << 10
    /// The writer stops a day at `dayMax`; two writers on one folder can pass it by a little, never by this much.
    static let fileMax = 2 * AgentPoolUsageRecord.dayMax

    /// Seen by a read under way, which holds this and never the reader itself.
    final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var _isOn = false
        var isOn: Bool { lock.withLock { _isOn } }
        func set() { lock.withLock { _isOn = true } }
    }

    private let stop = Stop()
    private let lock = NSLock()
    private var _core: Core?
    /// nil once closed.
    var core: Core? { lock.withLock { _core } }

    /// `onChunk` is a test seam: called off main before each piece of a file is read.
    package init(directory: URL, onChunk: (@Sendable () -> Void)? = nil) {
        _core = Core(directory: directory, stop: stop, onChunk: onChunk)
    }

    deinit { close() }

    /// One read, off main; reads asked for together run one after the other. The task does not hold this object: its owner keeps it until the answer is there.
    /// nil: closed, or no read has worked yet.
    package func read(now: Double) -> Task<AgentPoolSessionUseReading?, Never> {
        let core = self.core
        return Task.detached(priority: .utility) { await core?.read(now: now) }
    }

    /// For good: a new map makes a new one.
    package func close() {
        stop.set()
        lock.withLock { _core = nil }
    }

    actor Core {
        private struct Row {
            var t: Double
            var session: Int
            var weight: Double
        }

        /// One day file: how far it was read and what it held up to there.
        private struct Day {
            var device: dev_t = 0
            var inode: ino_t = 0
            /// Just after the last whole line taken (or inside a too long one, `skipping`).
            var offset = 0
            /// The bytes just before `offset`, to see that the file is still the one that was read.
            var mark: [UInt8] = []
            var skipping = false
            var skipped = 0
            var ids: [String] = []
            var index: [String: Int] = [:]
            var rows: [Row] = []
        }

        private enum Outcome { case done, failed, stopped }

        private let directory: URL
        private let stop: Stop
        private let onChunk: (@Sendable () -> Void)?
        private var days: [String: Day] = [:]
        private var last: AgentPoolSessionUseReading?

        init(directory: URL, stop: Stop, onChunk: (@Sendable () -> Void)?) {
            self.directory = directory
            self.stop = stop
            self.onChunk = onChunk
        }

        private var isStopped: Bool { stop.isOn }

        func read(now: Double) -> AgentPoolSessionUseReading? {
            guard !isStopped else { return nil }
            guard now.isFinite, now >= window, now < AgentPoolUsageReader.epochMax else { return old() }
            let names = [now - window, now].map { "usage-\(AgentPoolUsageReader.dayString($0)).jsonl" }
            days = days.filter { names.contains($0.key) }
            var failed = false
            for name in names {
                switch advance(name) {
                case .done: break
                case .failed: failed = true
                case .stopped: return nil
                }
            }
            if failed { return old() }
            let made = sum(names, now: now)
            last = made
            return made
        }

        private func old() -> AgentPoolSessionUseReading? {
            last?.isOld = true
            return last
        }

        private func sum(_ names: [String], now: Double) -> AgentPoolSessionUseReading {
            var out = AgentPoolSessionUseReading(at: now)
            var total = 0.0
            for day in names.compactMap({ days[$0] }) {
                var sums = [Double](repeating: 0, count: day.ids.count)
                for row in day.rows where row.t <= now && row.t >= now - window {
                    sums[row.session] += row.weight
                    total += row.weight
                }
                for (id, use) in zip(day.ids, sums) where use > 0 { out.use[id, default: 0] += use }
                out.seen.formUnion(day.ids)
                out.skipped += day.skipped
            }
            if total > 0 {
                out.use = out.use.mapValues { $0 / total }
                out.all = total
            }
            return out
        }

        /// Takes what was added to one file. Whatever ends it early, the day keeps only whole lines up to its offset.
        private func advance(_ name: String) -> Outcome {
            // O_NOFOLLOW, O_NONBLOCK: as AgentPoolUsageReader.readNow.
            let fd = open(directory.appendingPathComponent(name).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                guard errno == ENOENT else { return .failed }
                days[name] = nil
                return .done
            }
            defer { Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= off_t(fileMax) else { return .failed }
            let size = Int(info.st_size)
            // Out of the dictionary while it changes, so its rows are not copied.
            var day = days.removeValue(forKey: name) ?? Day()
            if day.device != info.st_dev || day.inode != info.st_ino || size < day.offset
                || Self.bytes(fd, before: day.offset) != day.mark {
                day = Day(device: info.st_dev, inode: info.st_ino)
            }
            let outcome = take(fd, to: size, into: &day)
            // Cut or written anew while it was read: whole again next time.
            guard Self.bytes(fd, before: day.offset) == day.mark else { return .failed }
            days[name] = day
            return outcome
        }

        private static let markSize = 512

        /// Up to `markSize` bytes (more than a usual row, so two rows that end alike differ) that end at `offset`; nil when they are not all there.
        private static func bytes(_ fd: Int32, before offset: Int) -> [UInt8]? {
            var out = [UInt8](repeating: 0, count: min(markSize, offset))
            guard !out.isEmpty else { return out }
            let n = out.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset - $0.count)) }
            return n == out.count ? out : nil
        }

        private func take(_ fd: Int32, to size: Int, into day: inout Day) -> Outcome {
            var chunk = [UInt8](repeating: 0, count: chunkSize)
            var held = Data()   // the start of a line whose newline is not read yet
            var at = day.offset
            var tail = day.mark   // the bytes read just before `at`, as `mark` holds those before `offset`
            while at < size {
                onChunk?()
                if isStopped { return .stopped }
                let n = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, min($0.count, size - at), off_t(at)) }
                if n < 0 && errno == EINTR { continue }
                if n < 0 { return .failed }
                if n == 0 { break }
                // Not the bytes read before this piece: the file was written anew meanwhile, and the pieces are of two files.
                guard Self.bytes(fd, before: at) == tail else { return .failed }
                func last(_ count: Int) -> [UInt8] { Array((count < Self.markSize ? tail + chunk[..<count] : chunk[..<count]).suffix(Self.markSize)) }
                let before = day.offset
                autoreleasepool {
                    var rest = chunk[0..<n]
                    while let newline = rest.firstIndex(of: 10) {
                        held.append(contentsOf: rest[..<newline])
                        rest = rest[(newline + 1)...]
                        line(held, into: &day)
                        held.removeAll(keepingCapacity: true)
                        day.offset = at + newline + 1
                    }
                    held.append(contentsOf: rest)
                }
                if day.skipping || held.count > AgentPoolUsageReader.lineMax {
                    day.skipping = true
                    day.offset = at + n
                    held.removeAll(keepingCapacity: true)
                }
                // From what was read, never from the file again: it can be another one by now.
                if day.offset != before { day.mark = last(day.offset - at) }
                tail = last(n)
                at += n
            }
            return .done
        }

        private func line(_ bytes: Data, into day: inout Day) {
            if day.skipping || bytes.count > AgentPoolUsageReader.lineMax {
                day.skipping = false
                day.skipped += 1
                return
            }
            guard !bytes.isEmpty else { return }
            guard case .success(let row) = AgentPoolUsageReader.decode(bytes) else { day.skipped += 1; return }
            // A Codex row has no session id by design; one that carries one anyway gives no number either.
            guard row.harness == ClaudeHarness.id, !row.qc, let id = row.sess else { return }
            let session = day.index[id] ?? day.ids.count
            if session == day.ids.count {
                day.ids.append(id)
                day.index[id] = session
            }
            guard let k = row.tokens,
                  let weight = AgentPoolCapacity.dollars(model: row.model, usage: AgentPoolTokenUsage(
                      input: Double(k.input), output: Double(k.output), cacheRead: Double(k.cacheRead),
                      cacheWrite5m: Double(k.cacheWrite5m), cacheWrite1h: Double(k.cacheWrite1h))) else { return }
            day.rows.append(Row(t: row.t, session: session, weight: weight))
        }
    }
}

import Darwin
import Foundation
import ProcessMemoryCore

/// What writes to the opened program. A seam: MachWriter, or a test's own that counts.
package protocol LabWriting: AnyObject, Sendable {
    func write(_ bytes: [UInt8], at address: UInt64, expecting old: [UInt8]?) -> WriteAnswer
    func keep(at address: UInt64, count: Int, _ wanted: ([UInt8]) -> [UInt8]?) -> WriteAnswer?
    func pause() -> PauseAnswer
}
extension MachWriter: LabWriting {}

/// #3411: the hand that changes and holds values of the opened program, through one writer, one write after the other, on a
/// queue of its own: neither a search nor the question for the port waits for it or lets it wait. The control port is asked
/// for when the first change comes, and given back at the end and once it was not needed for `idle`.
final class LabHand: @unchecked Sendable, SizesOnly {   // all but `isOver` on `queue` only
    typealias Reply = @Sendable (LabReply) -> Void
    /// Gets the writer; when that is nil, `no` says why.
    private typealias Work = (_ writer: (any LabWriting)?, _ no: LabNo) -> Void

    private let target: TargetIdentity, system: LabSystem, limits: LabServerLimits
    private let onNews: @Sendable (LabNews) -> Void
    /// The program ended, or the port is another program's.
    private let onFailure: @Sendable (LabFailure) -> Void
    private let queue = DispatchQueue(label: "eu.illegible.prosper.memory-tool.hand", qos: .userInitiated)
    private let lock = NSLock()
    private var ended = false
    /// #3418: goes up with each stop. What came under an earlier number is not begun any more.
    private var stops = 0

    private var writer: (any LabWriting)?
    /// macOS is asked for the port now, and these wait for it, in their order.
    private var isAsking = false, waiting: [(stop: Int, work: Work)] = []
    /// What macOS is asked now was for a yes that was taken back since: its port is given back, whatever is wanted by then.
    private var isForOldYes = false
    /// Of the last call that wanted the writer.
    private var yes: LabYes?
    /// #3425: each with the stop number it came under.
    private var rows: [UInt32: (stop: Int, hold: MemoryHold)] = [:]
    /// #3451: the program stands still while this is there, also without the writer. Only one at a time.
    private var paused: MachPause?
    private var timer: (any DispatchSourceTimer)?
    /// Goes up with each use of the writer.
    private var uses = 0

    init(_ target: TargetIdentity, system: LabSystem, limits: LabServerLimits, onNews: @escaping @Sendable (LabNews) -> Void,
         onFailure: @escaping @Sendable (LabFailure) -> Void) {
        (self.target, self.system, self.limits, self.onNews, self.onFailure) = (target, system, limits, onNews, onFailure)
    }
    deinit { timer?.cancel() }

    var sizes: String { "" }
    var isOver: Bool { lock.withLock { ended } }
    private var lastStop: Int { lock.withLock { stops } }

    /// One after the other. An answer for each, unless the end comes in between: then nobody waits for it.
    func change(_ list: [MemoryChange], _ yes: LabYes, _ reply: @escaping Reply) {
        let stop = lastStop
        queue.async {
            self.withWriter(yes, stop) { [weak self] writer, no in
                guard let self else { return }
                guard let writer else { return reply(.refused(no)) }
                var answers: [MemoryChanged] = []
                for change in list {
                    if isOver { return }
                    if stop != lastStop {   // those before it are written, and the answer says which
                        answers.append(.notWritable(.stopped))
                        continue
                    }
                    guard let answer = MemoryChanged(writer.write(change.new, at: change.address, expecting: change.expected)) else { return fail(.targetEnded) }
                    answers.append(answer)
                }
                rest()
                reply(.changed(answers))
            }
        }
    }

    /// Adds these rows, or takes them in the place of those with the same number. All or none.
    func hold(_ new: [MemoryHold], _ yes: LabYes, _ reply: @escaping Reply) {
        let stop = lastStop
        queue.async {
            self.withWriter(yes, stop) { [weak self] writer, no in
                guard let self else { return }
                guard writer != nil else { return reply(.refused(no)) }
                let all = rows.merging(new.map { ($0.id, (stop, $0)) }) { _, new in new }
                if all.count <= MemoryHold.most { rows = all }
                run()
                reply(all.count <= MemoryHold.most ? .holding(UInt32(clamping: rows.count)) : .refused(.tooManyHolds))
            }
        }
    }

    /// Behind the calls before it, also behind those that wait for macOS. A row that is not held any more is no fault.
    func letGo(_ ids: [UInt32], _ reply: @escaping Reply) {
        queue.async {
            let work: Work = { [weak self] _, _ in
                guard let self else { return }
                ids.forEach { self.rows[$0] = nil }
                run()
                reply(.holding(UInt32(clamping: rows.count)))
            }
            // It wants no writer, only its turn.
            if self.waiting.isEmpty { work(nil, .onlyReading) } else { self.waiting.append((self.lastStop, work)) }
        }
    }

    /// #3451: a second one is the same one, and asks macOS for nothing.
    func pause(_ yes: LabYes, _ reply: @escaping Reply) {
        let stop = lastStop
        queue.async {
            if self.paused != nil, stop == self.lastStop, !self.isOver { return reply(.paused(true)) }
            self.withWriter(yes, stop) { [weak self] writer, no in
                guard let self else { return }
                guard let writer else { return reply(.refused(no)) }
                if paused == nil {
                    switch writer.pause() {
                    case .paused(let hold): paused = hold
                    case .refused:
                        rest()
                        return reply(.refused(.changeNotAllowed))
                    case .gone: return fail(.targetEnded)
                    }
                }
                rest()
                reply(.paused(true))
            }
        }
    }

    /// At once while the program is paused, also when macOS asks for the port of a change: nobody has to answer that first. Else behind
    /// the calls that wait, one of which may be a pause.
    func goOn(_ reply: @escaping Reply) {
        queue.async {
            let work: Work = { [weak self] _, _ in
                self?.paused = nil
                reply(.paused(false))
            }
            if self.paused != nil || self.waiting.isEmpty { work(nil, .onlyReading) } else { self.waiting.append((self.lastStop, work)) }
        }
    }

    /// #3418: the yes was taken back. Nothing that was asked for before it is written or held once `done` comes, and each call that
    /// waited has its answer before that; the write under way is finished. The port is given back, also one that macOS still gives.
    /// Changing can go on after it, with a new yes and a new question to macOS: while the old one is open, behind that.
    func stop(_ done: @escaping @Sendable () -> Void) {
        lock.withLock { stops += 1 }
        queue.async {
            self.isForOldYes = self.isAsking
            let all = self.waiting
            self.letAllGo()
            self.writer = nil
            for one in all where !self.isOver { one.work(nil, .onlyReading) }
            done()
        }
    }

    /// Nothing is written once `done` comes, and no write begins from now on: the one under way is finished, the rows are let go
    /// and the port is given back. One that macOS still gives is given back when it comes.
    func end(_ done: @escaping @Sendable () -> Void) {
        lock.withLock { ended = true }
        queue.async {
            self.letAllGo()
            self.writer = nil
            done()
        }
    }

    // MARK: on the queue

    private func letAllGo() {
        (rows, waiting) = ([:], [])
        paused = nil
        run()
    }

    /// What waits behind it is not begun, and macOS is not asked again.
    private func fail(_ why: LabFailure) {
        lock.withLock { ended = true }
        letAllGo()
        writer = nil
        onFailure(why)
    }

    private func withWriter(_ yes: LabYes, _ stop: Int, _ work: @escaping Work) {
        guard !isOver else { return }
        guard stop == lastStop else { return work(nil, .onlyReading) }
        if let writer { return work(writer, .changeNotAllowed) }
        waiting.append((stop, work))
        self.yes = yes
        if !isAsking { ask(yes) }
    }

    private func ask(_ yes: LabYes) {
        isAsking = true
        // A thread of its own: macOS may ask the person now, and the call waits for that.
        Thread.detachNewThread { [weak self, system, queue] in
            // The port is asked for by the pid alone, perhaps hours after the yes: it may be another program's by now.
            if let no = system.refusal(yes.about.target) { return queue.async { self?.refused(no) } }
            let (answer, port) = system.controlPort(yes)
            queue.async {
                guard let self else { return LabPort.giveBack(port) }
                self.got(answer, port)
            }
        }
    }

    private func refused(_ why: LabFailure) {
        isAsking = false
        if !isOver { fail(why) }
    }

    private func got(_ answer: kern_return_t, _ port: mach_port_t) {
        isAsking = false
        guard !isOver else { return LabPort.giveBack(port) }
        if isForOldYes {
            isForOldYes = false
            LabPort.giveBack(port)
            if !waiting.isEmpty, let yes { ask(yes) }
            return
        }
        if answer == KERN_SUCCESS, port != MACH_PORT_NULL {
            // Asks the port in hand whose it is, and gives it back when it is another's.
            do throws(TargetRefusal) { writer = try system.writer(port, target) } catch { return fail(error == .gone ? .targetEnded : .anotherProgram) }
        } else {
            LabPort.giveBack(port)
        }
        let all = waiting
        waiting = []
        for one in all where !isOver {
            if one.stop == lastStop { one.work(writer, .changeNotAllowed) } else { one.work(nil, .onlyReading) }
        }
    }

    /// The timer runs while there are rows. It counts the time the Mac is awake, and turns that were missed are not made up for.
    private func run() {
        if rows.isEmpty {
            timer?.cancel()
            timer = nil
            return rest()
        }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: limits.hold, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.turn() }
        timer.resume()
        self.timer = timer
    }

    private func turn() {
        for id in rows.keys.sorted() {
            // A stop lets all rows go, behind this pass: none of them is begun any more.
            guard !isOver, let writer, let (stop, hold) = rows[id], stop == lastStop else { return }
            var row = hold
            let answer = writer.keep(at: row.address, count: row.bytes.count) { row.wanted(over: $0) }
            rows[id] = (stop, row)
            switch answer {
            case nil, .written: continue
            case .gone: return fail(.targetEnded)
            case .notWritable(let why): lost(id, MemoryObstacle(why))
            case .changed, .notConfirmed: lost(id, .notConfirmed)
            }
        }
    }

    private func lost(_ id: UInt32, _ why: MemoryObstacle) {
        rows[id] = nil
        onNews(.letGo(id: id, why))
        run()
    }

    /// Gives the port back unless something needs it before.
    private func rest() {
        uses += 1
        guard writer != nil, rows.isEmpty else { return }
        queue.asyncAfter(deadline: .now() + limits.idle) { [weak self, uses] in
            guard let self, self.uses == uses, rows.isEmpty else { return }
            writer = nil
        }
    }
}

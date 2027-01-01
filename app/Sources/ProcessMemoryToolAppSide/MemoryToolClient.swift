import Darwin
import Foundation
import ProcessMemoryCore
import ProcessMemoryToolCore
import ProsperAppBlock
import ProsperAppStageCore

package struct MemoryToolLimits: Sendable {
    /// From the start to the tool's first word. After that nothing here has a limit: the person and macOS may take their time.
    package var ask = 5.0
    /// From the end of the talk to ending the tool hard.
    package var leave = 2.0
    package init() {}
}

/// Why it is over. Nothing the tool said before counts any longer (sec-1, G1).
package enum MemoryToolEnd: Equatable, Sendable {
    /// The tool's own last words.
    case failed(LabFailure), stopped
    /// It went without one.
    case lost
    case notStarted
    /// What answered is not our tool.
    case foreign
    /// Said something that was not agreed.
    case broken
    /// Before macOS 15.4 the tool cannot prove who started it.
    case oldMacOS
}

package enum MemoryToolEvent: Equatable, Sendable {
    case opened(pageSize: Int)
    case news(LabNews)
    /// Once, and the last one.
    case ended(MemoryToolEnd)
}

package enum MemoryToolTrouble: Error, Equatable, Sendable {
    /// Over a limit of LabWire; not sent.
    case tooMuch
    /// The parts of the rule contradict each other (LabRule.makesSense); not sent.
    case badRule
    case tooManyCalls
    case notOpen
    case ended(MemoryToolEnd)
}

/// #3053: Prosper's side of ProsperMemoryTool: one client for one start of the tool, for one program. Nothing in Prosper uses
/// it yet (ProcessMemoryToolTargetTests). Everything runs on a queue of its own, `onEvent` and the replies too. Dropping it
/// closes the pipe, and the tool ends by itself.
package final class MemoryToolClient: @unchecked Sendable {
    package typealias Reply = Result<LabReply, MemoryToolTrouble>

    private enum Phase { case new, starting, opening, open, over }
    private let queue = DispatchQueue(label: "eu.illegible.prosper.memory-tool-client")
    private let open: LabOpen
    private let spawner: StageSpawner
    private let proof: @Sendable (pid_t) -> StagePeer
    private let limits: MemoryToolLimits
    private let pair: @Sendable () -> (prosper: Int32, helper: Int32)?
    private let onEvent: @Sendable (MemoryToolEvent) -> Void
    /// Its end came before the spawner was asked, which would tell of the process.
    private let neverStarted: @Sendable () -> Void
    private var asksSpawner = false

    private var phase = Phase.new
    private var end: MemoryToolEnd?
    private var child: StageChild?
    private var proven: StageProven?
    private var pipe: Int32 = -1
    private var source: DispatchSourceRead?
    private var decoder = LabDecoder(longest: LabWire.longestReply)
    private let out = LabOutbox()
    private var isPushing = false
    /// Each call beside who waits for its answer.
    private var calls: [UInt32: (call: LabCall, reply: @Sendable (Reply) -> Void)] = [:]
    /// #3600: sets to drop that wait for a place. No other call can sneak in before them.
    private var drops: [(call: LabCall, reply: @Sendable (Reply) -> Void)] = []
    private var lastNumber: UInt32 = 0
    private var exitCode: Int32?

    /// codesign names a bare program after its file.
    package static let identifier = "ProsperMemoryTool"

    package init(_ open: LabOpen, spawner: @escaping StageSpawner, limits: MemoryToolLimits = MemoryToolLimits(),
                 proof: @escaping @Sendable (pid_t) -> StagePeer = { StagePeer.child($0, identifier: MemoryToolClient.identifier) },
                 pair: @escaping @Sendable () -> (prosper: Int32, helper: Int32)? = StagePipe.pair,
                 neverStarted: @escaping @Sendable () -> Void = {}, onEvent: @escaping @Sendable (MemoryToolEvent) -> Void) {
        (self.open, self.spawner, self.limits, self.proof, self.onEvent) = (open, spawner, limits, proof, onEvent)
        (self.pair, self.neverStarted) = (pair, neverStarted)
    }

    deinit { source?.cancel() }

    /// Starts the tool, which then asks the person. Once; `onEvent` says how it went.
    package func start() { queue.async { self.launch() } }
    /// nil: ends the opening, or whatever runs. #3600: else the search of this set; an opening has none.
    package func cancel(set: Int?) {
        queue.async {
            if let set {
                guard self.phase == .open, let number = UInt32(exactly: set), number != 0 else { return }
                return self.say(.cancel(set: number))
            }
            if self.phase == .starting { return self.finish(.failed(.cancelled)) }   // it has heard of no program yet
            self.say(.cancel())
        }
    }
    /// Ends the tool; `.ended` follows, at the latest after `leave`.
    package func stop() {
        queue.async {
            guard self.phase == .opening || self.phase == .open else { return self.finish(.stopped) }
            self.say(.stop)
            self.after(self.limits.leave) { $0.finish(.stopped) }
        }
    }
    package func call(_ call: LabCall, _ reply: @escaping @Sendable (Reply) -> Void) { queue.async { self.ask(call, reply) } }

    // MARK: On the queue

    private func after(_ seconds: Double, _ body: @escaping @Sendable (MemoryToolClient) -> Void) {
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in if let self { body(self) } }
    }

    private func launch() {
        guard phase == .new else { return }
        phase = .starting
        guard let ends = pair() else { return finish(.notStarted) }
        asksSpawner = true
        child = spawner(ends.helper) { [weak self] code in
            guard let self else { return }
            queue.async { self.exited(code) }
        }
        close(ends.helper)
        let fd = ends.prosper
        guard child != nil else {
            close(fd)
            return finish(.notStarted)
        }
        pipe = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
        after(limits.ask) { if $0.phase == .starting { $0.finish($0.source == nil ? .lost : .notStarted) } }
    }

    private func ask(_ call: LabCall, _ reply: @escaping @Sendable (Reply) -> Void) {
        if let end { return reply(.failure(.ended(end))) }
        guard phase == .open else { return reply(.failure(.notOpen)) }
        guard call.fits else { return reply(.failure(.tooMuch)) }
        guard call.makesSense else { return reply(.failure(.badRule)) }
        // #3615 (sec-1, H3): this end looks at the file too. The tool would say the same.
        switch call {
        case .takeStart(_, _, let handed), .takePaths(let handed): if !handed.isRight { return reply(.success(.refused(.cannotTake))) }
        default: break   // no other brings a file (LabOutbox.send)
        }
        guard calls.count < LabWire.mostOpen else {
            // #3600: nobody would ask for it again, and the set would stay for good. `take` sends it with the next answer.
            guard case .dropSet = call else { return reply(.failure(.tooManyCalls)) }
            return drops.append((call, reply))
        }
        send(call, reply)
    }

    private func send(_ call: LabCall, _ reply: @escaping @Sendable (Reply) -> Void) {
        lastNumber &+= 1
        calls[lastNumber] = (call, reply)
        say(.call(lastNumber, call))
    }

    /// A tool that is gone already shows as the pipe's end.
    private func say(_ message: LabMessage) {
        guard proven != nil, source != nil else { return }
        _ = out.send(message, to: pipe)
        pushLater()
    }

    private func pushLater() {
        guard !isPushing, !out.isEmpty else { return }
        isPushing = true
        after(0.002) {
            $0.isPushing = false
            guard $0.source != nil, $0.out.push(to: $0.pipe) != nil else { return }
            $0.pushLater()
        }
    }

    private func read() {
        guard source != nil else { return }
        switch StagePipe.receiveLoad(pipe) {
        case .nothing: return
        case .end: return pipeEnded()
        case .load(let load):
            if let proven {
                guard proven.hand(load, from: pipe, to: &decoder) else { return finish(.foreign) }
            } else {
                decoder.push(load)
            }
        }
        do {
            while phase != .over, let message = try decoder.next() { take(message) }
        } catch { finish(proven == nil ? .foreign : .broken) }
    }

    private func take(_ message: LabMessage) {
        if message == .ask { return asked() }
        guard proven != nil else { return finish(.foreign) }
        switch message {
        case .opened(let size):
            guard phase == .opening else { return finish(.broken) }
            phase = .open
            onEvent(.opened(pageSize: Int(size)))
        case .reply(let number, let reply):
            // One that does not fit leaves its call in `calls`, which hears of the end with the others.
            guard let waiting = calls[number], Self.fits(reply, waiting.call) else { return finish(.broken) }
            calls[number] = nil
            if !drops.isEmpty {
                let next = drops.removeFirst()   // one answer, one place
                send(next.call, next.reply)
            }
            waiting.reply(.success(reply))
        case .news(let news):
            guard phase == .open else { return finish(.broken) }
            onEvent(.news(news))
        case .failed(let why): finish(.failed(why))
        case .stopped: finish(.stopped)
        case .ask, .open, .cancel, .call, .stop: finish(.broken)
        }
    }

    /// sec-1, K2: whether it can be the answer to this call at all. A refusal always can.
    private static func fits(_ reply: LabReply, _ call: LabCall) -> Bool {
        switch (call, reply) {
        case (_, .refused), (.regions, .regions), (.scanStart, .started), (.scanNext, .started), (.mapStart, .started), (.pathsStart, .started), (.pathsGoOn, .started), (.pathsAnswer, .heard), (.textsStart, .started), (.textsStop, .heard), (.scanUndo, .undone), (.forget, .forgotten), (.dropSet, .forgotten): true
        case (.readMany(let asked), .pieces(let got)):
            got.count == asked.count && zip(asked, got).allSatisfy { piece, bytes in bytes.map { $0.count == Int(piece.count) } ?? true }
        case (.results(_, let count, _, _), .results(let rows)):
            rows.count <= Int(count) && rows.allSatisfy { row in row.now.map { $0.count == row.old.count } ?? true }
        case (.askToChange, .asking), (.takeBack, .takenBack): true
        case (.change(let asked), .changed(let got)): got.count == asked.count && zip(got, asked).allSatisfy { $0.fits($1) }
        case (.hold(let rows), .holding(let count)): (rows.count...MemoryHold.most).contains(Int(count))
        case (.letGo, .holding(let count)): count <= MemoryHold.most
        case (.modulesStamp, .modulesStamp), (.modules, .changing): true
        case (.pause, .paused(let isPaused)): isPaused
        case (.goOn, .paused(let isPaused)): !isPaused
        case (.modules(let from), .modules(let page)): page.fits(from: Int(from))
        case (.paths(let from, let count, let bytes), .paths(let page)): page.fits(from: Int(clamping: from), count: Int(count), bytes: Int(bytes))
        case (.texts(let number, let from, let count), .texts(let page)): page.fits(number: number, from: Int(clamping: from), count: Int(count))
        case (.takeStart, .startTaken), (.takePaths, .pathsTaken), (.checkPaths, .started), (.letGoStarts, .forgotten): true
        case (.handMap, .handed(let got)), (.handPaths, .handed(let got)): got.isRight   // #3614: else its file is closed with the end
        default: false   // the compiler cannot go through all pairs any more; one that is missing above ends the tool
        }
    }

    /// The tool has proven Prosper. It hears of no program before it is proven itself.
    private func asked() {
        guard phase == .starting, proven == nil else { return finish(.broken) }
        guard let child, decoder.isEmpty, let tool = proof(child.pid).prove(pipe) else {
            return StagePipe.isAtEnd(pipe) ? pipeEnded() : finish(.foreign)
        }
        proven = tool
        phase = .opening
        say(.open(open))
    }

    /// Without a last word. Before the proof the exit code says why; it may come a moment later (`exited`).
    private func pipeEnded() {
        source?.cancel()
        source = nil
        if proven != nil { return finish(.lost) }
        if let exitCode { finish(Self.end(exitCode)) }
    }

    private func exited(_ code: Int32) {
        exitCode = code
        if source == nil, phase == .starting { finish(Self.end(code)) }
    }

    /// Only from a tool that never got as far as to ask.
    private static func end(_ code: Int32) -> MemoryToolEnd { code == StageExit.oldMacOS.rawValue ? .oldMacOS : .lost }

    private func finish(_ why: MemoryToolEnd) {
        guard phase != .over else { return }
        phase = .over
        end = why
        source?.cancel()
        source = nil
        out.close()
        decoder.close()
        if let child { queue.asyncAfter(deadline: .now() + limits.leave) { child.end() } }   // nothing, when it has ended
        let waiting = calls.values.map(\.reply) + drops.map(\.reply)
        (calls, drops) = ([:], [])
        waiting.forEach { $0(.failure(.ended(why))) }
        onEvent(.ended(why))
        if !asksSpawner { neverStarted() }
    }
}

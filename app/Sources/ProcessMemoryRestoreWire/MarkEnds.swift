import Foundation
import ProcessMemoryRestore
import ProsperAppStageCore

/// Why the other end is not believed.
package enum MarkUnproven: Equatable, Sendable {
    /// Another process, user or signature, or something lay in the pipe already.
    case foreign
    /// It was the right one, and was not any more when that had been looked at.
    case changed
    /// Before 15.4 macOS does not keep who started us.
    case oldMacOS
}

/// Why nothing is read or written any more.
package enum MarkWireEnd: Equatable, Sendable {
    case unproven(MarkUnproven)
    /// It said what no process of ours says, a stranger spoke, or the port came in another order.
    case broken
    /// Its first word did not come.
    case late
    /// It does not read.
    case stuck
    case closed
}

/// A pipe, who is at its other end, and the words from there.
final class MarkStream<Word: MarkSpoken> {
    enum Got { case words([Word]), ended([Word]), broken }

    let pipe: MarkPipe
    private let peer: StagePeer, now: () -> UInt64
    private(set) var proven: StageProven?
    private var decoder = MarkDecoder<Word>(), partSince: UInt64?
    /// More than the pipe holds. A turn ends also when the other side writes without a pause.
    private static var mostReads: Int { 32 }

    init(pipe: MarkPipe, peer: StagePeer, now: @escaping () -> UInt64) { (self.pipe, self.peer, self.now) = (pipe, peer, now) }

    /// `StagePeer.check`, and once more afterwards what can change meanwhile: which process it is, and for the clean-up process
    /// that it is still its parent.
    func prove() -> MarkUnproven? {
        guard proven == nil else { return .foreign }
        let pid = peer.pid()
        switch peer.check(pipe.fd) {
        case .foreign: return .foreign
        case .oldMacOS: return .oldMacOS
        case .proven(let who):
            guard peer.pid() == pid, let token = peer.token(pipe.fd), who.isToken(token) else { return .changed }
            proven = who
            return nil
        }
    }

    /// All that lies there, and never waits. The sender is looked at again after each read, before a byte is decoded.
    func read() -> Got {
        guard let proven else { return .broken }
        var isEnded = false
        reading: for _ in 0..<Self.mostReads {
            switch pipe.receive() {
            case .nothing: break reading
            case .end:
                isEnded = true
                break reading
            case .bytes(let bytes): guard proven.hand(bytes, from: pipe.fd, to: &decoder) else { return .broken }
            }
        }
        var words: [Word] = []
        do { while let word = try decoder.next() { words.append(word) } } catch { return .broken }
        if isEnded { return .ended(words) }
        if decoder.isEmpty { partSince = nil } else if partSince == nil || !words.isEmpty { partSince = now() }
        return .words(words)
    }

    /// When the rest of a frame must be there.
    var partEnds: UInt64? { partSince.map { $0 + MarkWire.frameTime } }
}

/// The clean-up process's side: between the pipe, the port and `MarkCleaner`. Not on several threads at once; nothing here
/// waits but `turn`, and a write for room.
package final class MarkCleanerEnd: MarkToolLink {
    /// nil: it goes on. Without a `cleaner` the process has nothing to put back and ends.
    package private(set) var end: MarkWireEnd?
    /// From the right port on. The two hold each other: they last as long as the process.
    package private(set) var cleaner: MarkCleaner?

    private let stream: MarkStream<MarkToolWord>, taker: MarkPortTaker, prosper: MarkFateWriter?
    private let now: () -> UInt64, toolEnder: () -> Bool, make: (UInt32, any MarkToolLink) -> MarkCleaner?
    private var takeUntil: UInt64?

    /// `make`: the journal's side for the port that came, which is its own then. nil: the target has ended meanwhile.
    /// `endTool`: by the token of the pipe (D3), never by a pid alone.
    package init(pipe: MarkPipe, peer: StagePeer, ports: any MarkAskedPorts, prosper: MarkFateWriter?, now: @escaping () -> UInt64 = MarkPipe.now,
                 endTool: @escaping () -> Bool, make: @escaping (UInt32, any MarkToolLink) -> MarkCleaner?) {
        stream = MarkStream(pipe: pipe, peer: peer, now: now)
        taker = MarkPortTaker(ports: ports)
        (self.prosper, self.now, toolEnder, self.make) = (prosper, now, endTool, make)
    }

    /// The first thing the process does. The question for the port lies there before the tool hears of us.
    package func begin() {
        guard end == nil, stream.proven == nil else { return }
        if let why = stream.prove() { return finish(.unproven(why)) }
        guard taker.ask() else { return finish(.broken) }
        takeUntil = now() + MarkWire.startTime
        if !stream.pipe.write(MarkWire.ask, within: MarkWire.cleanerWrites) { settle() }
    }

    package func read() {
        guard end == nil, stream.proven != nil else { return }
        switch stream.read() {
        case .broken: finish(.broken)
        case .words(let words): take(words)
        case .ended: finish(.closed)   // nothing of a tool that is gone counts
        }
        settle()
    }

    private func take(_ words: [MarkToolWord]) {
        // None of these has an answer yet, and a tool of ours has never more of them open.
        var open = 0
        for word in words {
            guard end == nil else { return }
            switch word {
            case .note(let number, _), .reopen(let number):
                open += 1
                guard open <= MarkLimits.mostOpen else {
                    send(.refused(number, .tooManyOpen))
                    continue
                }
            default: break
            }
            take(word)
        }
    }

    private func take(_ word: MarkToolWord) {
        if case .take(let identity) = word {
            // Also a second one.
            switch taker.take(identity) {
            case .right(let port):
                takeUntil = nil
                cleaner = make(port, self)
                if cleaner == nil {
                    send(.refused(0, .failed(.gone)))
                    return
                }
            case .wrongTarget:
                takeUntil = nil
                send(.refused(0, .wrongTarget))
                return
            case .broken: return finish(.broken)
            }
            takeUntil = nil
        }
        if let cleaner { return cleaner.receive(word) }
        // Before `take`: what `MarkCleaner` would answer, which there is not yet.
        if case .note(let number, _) = word { send(.refused(number, .notReady)) } else { finish(.broken) }
    }

    private func finish(_ why: MarkWireEnd) {
        guard end == nil else { return }
        (end, takeUntil) = (why, nil)
        switch why {
        case .broken, .late: cleaner?.toolIsBroken()
        case .stuck, .closed: cleaner?.pipeClosed()
        case .unproven: return
        }
        // Nothing was noted, so nothing was changed. Else Prosper would have to say that it does not know.
        if cleaner == nil { tell(.nothingToDo) }
    }

    /// A write that failed is told only after the journal's own step is through.
    private func settle() {
        if let failure = stream.pipe.failure { finish(failure == .stuck ? .stuck : .closed) }
    }

    /// Whether a token that was read before the proof is the one that was proven.
    package func isTool(_ token: Data) -> Bool { stream.proven?.isToken(token) ?? false }

    // MARK: MarkToolLink

    @discardableResult package func send(_ word: MarkCleanerWord) -> Bool {
        guard end == nil, stream.proven != nil, let frame = word.frame else { return false }
        return stream.pipe.write(frame, within: MarkWire.cleanerWrites)
    }
    @discardableResult package func endTool() -> Bool { toolEnder() }
    @discardableResult package func tell(_ code: MarkReport.Code) -> Bool { prosper?.tell(code) ?? false }

    // MARK: time

    /// nil: only the pipe or a trap wakes it.
    package var nextTick: UInt64? {
        if end == nil, stream.pipe.failure != nil { return now() }
        return [cleaner?.nextTick, takeUntil, end == nil ? stream.partEnds : nil].compactMap(\.self).min()
    }

    package func tick() {
        let time = now()
        if end == nil {
            if let until = stream.partEnds, time >= until { finish(.broken) }
            if let until = takeUntil, time >= until { finish(.late) }
        }
        if let due = cleaner?.nextTick, time >= due { cleaner?.tick() }
        settle()
    }

    /// Waits for news of the pipe, at most so many milliseconds and never past the next tick. Also when the pipe is over: the
    /// journal may have work left. `waiting`: another way to wait, which knows of more than the pipe; true for news of the pipe.
    package func turn(within most: UInt64, waiting: ((UInt64) -> Bool)? = nil) {
        let time = now(), wait = min(most, nextTick.map { $0 > time ? $0 - time : 0 } ?? most)
        let hasNews = waiting?(wait) ?? (end == nil ? stream.pipe.hasNews(within: wait) : MarkPipe.pause(wait))
        if end == nil, hasNews { read() }
        tick()
    }
}

/// The tool's side: between the pipe, the port and `MarkTool`.
package final class MarkToolEnd: MarkCleanerLink {
    package private(set) var end: MarkWireEnd?
    /// Belongs to whoever made both.
    package weak var tool: MarkTool?

    private let stream: MarkStream<MarkCleanerWord>, giver: MarkPortGiver, now: () -> UInt64, cleanerEnder: () -> Bool
    private var asked: [UInt8] = [], askUntil: UInt64?, isEnding = false
    /// Our own no to what does not fit into a frame.
    private var refused: [UInt32] = []

    /// `peer`: `StagePeer.child` with the pid and the identifier. `giver`: it has seen the start (`started`).
    package init(pipe: MarkPipe, peer: StagePeer, giver: MarkPortGiver, now: @escaping () -> UInt64 = MarkPipe.now, endCleaner: @escaping () -> Bool) {
        stream = MarkStream(pipe: pipe, peer: peer, now: now)
        (self.giver, self.now, cleanerEnder) = (giver, now, endCleaner)
        askUntil = now() + MarkWire.startTime
    }

    package var isProven: Bool { stream.proven != nil }

    package func read() {
        guard end == nil else { return }
        guard isProven else { return readAsk() }
        switch stream.read() {
        case .broken: finish(.broken)
        case .words(let words): take(words)
        case .ended(let words):
            take(words)
            finish(.closed)
        }
        settle()
    }

    private func take(_ words: [MarkCleanerWord]) {
        for word in words where end == nil { tool?.receive(word) }
    }

    /// macOS names who used the other end last, and until the clean-up process has said something that is ourselves. So these
    /// few bytes are read before the proof: no more than they are, and compared, not decoded.
    private func readAsk() {
        switch stream.pipe.receive(most: MarkWire.ask.count - asked.count) {
        case .nothing: return
        case .end: return finish(.closed)
        case .bytes(let bytes): asked += bytes
        }
        guard MarkWire.ask.starts(with: asked) else { return finish(.unproven(.foreign)) }
        guard asked.count == MarkWire.ask.count else { return }
        askUntil = nil
        if let why = stream.prove() {
            // A process that is ending has no token any more.
            return finish(why != .oldMacOS && StagePipe.isAtEnd(stream.pipe.fd) ? .closed : .unproven(why))
        }
        guard let cleaner = stream.proven, giver.give(to: cleaner) else { return finish(.broken) }
        do { try tool?.begin() } catch { return finish(.broken) }   // the target is gone
        settle()
    }

    private func finish(_ why: MarkWireEnd) {
        guard end == nil else { return }
        (end, askUntil, refused) = (why, nil, [])
        giver.stop()
        // One that closed its pipe is about to end by itself.
        if why != .closed { endOnce() }
        tool?.cleanerEnded()
    }

    private func endOnce() {
        guard !isEnding else { return }
        isEnding = true
        _ = cleanerEnder()
    }

    private func settle() {
        if let failure = stream.pipe.failure { finish(failure == .stuck ? .stuck : .closed) }
    }

    // MARK: MarkCleanerLink

    @discardableResult package func send(_ word: MarkToolWord) -> Bool {
        guard end == nil, isProven else { return false }
        guard let frame = word.frame else {
            if case .note(let number, _) = word { refused.append(number) }
            return false
        }
        return stream.pipe.write(frame, within: MarkWire.toolWrites)
    }

    /// `MarkTool` found it broken, and knows.
    @discardableResult package func endCleaner() -> Bool {
        if end == nil { (end, askUntil, refused) = (.broken, nil, []) }
        giver.stop()
        endOnce()
        return true
    }

    // MARK: time

    package var nextTick: UInt64? {
        if end == nil, stream.pipe.failure != nil || !refused.isEmpty { return now() }
        return [tool?.nextTick, askUntil, end == nil ? stream.partEnds : nil].compactMap(\.self).min()
    }

    package func tick() {
        let time = now()
        if end == nil {
            for number in refused { tool?.receive(.refused(number, .tooLong)) }
            refused = []
            if let until = stream.partEnds, time >= until { finish(.broken) }
            if let until = askUntil, time >= until { finish(.late) }
        }
        if let due = tool?.nextTick, time >= due { tool?.tick() }
        settle()
    }

    /// As `MarkCleanerEnd.turn`.
    package func turn(within most: UInt64) {
        let time = now(), wait = min(most, nextTick.map { $0 > time ? $0 - time : 0 } ?? most)
        if end == nil ? stream.pipe.hasNews(within: wait) : MarkPipe.pause(wait) { read() }
        tick()
    }
}

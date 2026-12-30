import CCPoolKeeperCore
import Darwin
import Foundation
import ProsperAppStageCore
import ProsperEngineKernel

/// Who wants the display. Only a person gets past the pause after a failure.
package enum StageAsker: Sendable { case agent, person }

package enum StageTrouble: Error, Equatable, Sendable {
    /// This Prosper carries no team signature, so the helper would trust nobody.
    case notSigned
    /// Before 15.4 the helper cannot prove its parent (StageExit.oldMacOS).
    case oldMacOS
    case notStarted
    /// What was started cannot prove that it is Prosper's own helper.
    case foreignHelper
    /// Less than 10 s after a failure.
    case tooSoon
    /// Three failures in a row: off until a person asks.
    case off
    case noDisplay
    /// The helper ended before it was ready.
    case ended
    case failed(String)
    case stopped
    /// The helper before this one does not end.
    case stuck
    /// No display is there: nothing was opened, or it has gone.
    case notOpen
    /// Eight requests wait for their answers already.
    case tooManyRequests
    /// The helper is all right and says no.
    case refused(StageRefusal)

    package var words: String {
        switch self {
        case .notSigned: "App blocks need a signed Prosper. This one was built without a team signature."
        case .oldMacOS: "App blocks need macOS 15.4 or later."
        case .notStarted: "Prosper could not start its helper for app blocks."
        case .foreignHelper: "The helper for app blocks could not prove that it belongs to Prosper, so Prosper ended it. Install Prosper again if this stays."
        case .tooSoon: "App blocks failed a moment ago. Try again in 10 seconds."
        case .off: "App blocks failed three times in a row, so they are off until you open one yourself."
        case .noDisplay: "The invisible display for app blocks did not appear within 5 seconds."
        case .ended: "The helper for app blocks ended before it was ready."
        case .failed(let reason): reason
        case .stopped: "App blocks were stopped."
        case .stuck: "The last helper for app blocks does not end. Restart the Mac if this stays."
        case .notOpen: "No app block is open."
        case .tooManyRequests: "Prosper is still busy with other requests for app blocks."
        case .refused(let why): why.words
        }
    }
}

package struct StageClientLimits: Sendable {
    /// From the start of the helper to its ask. Apart from `start`, so that a slow start takes nothing from the display's time.
    package var ask = 5.0
    /// From hello to the display. The helper's own limit (4 s, from the same hello) ends first, so its reason arrives.
    package var start = 5.0
    /// From stop to the helper's end by itself; after that it is ended hard.
    package var leave = 4.0
    /// From there to giving up on it.
    package var hard = 2.0
    /// No own second try this long after a failure.
    package var pause = 10.0
    /// So many failures in a row switch the thing off.
    package var tries = 3
    /// From a request to its answer. Above the longest of the helper (StageAppLimits: 20 s for a start, 7 s to quit and
    /// go home); after it the helper counts as hung. While the Mac is locked or its screen is off it stands still.
    package var answer = 30.0
    /// A display that was there this long makes the next failure the first one again.
    package var steady = 60.0
    /// #3108: a helper that is not proven and ends this soon has ended; one that stays is foreign.
    package var doubt = 1.0
    package init() {}
}

/// #3061: Prosper's side of ProsperAppStage: starts it, waits for its display, watches it and ends it. One helper at a
/// time, and a new one only after the last has ended. Nothing in Prosper uses it yet (AppBlockTargetTests).
/// Everything runs on `queue`. Dropping the client closes the pipe, and the helper ends by itself.
package final class StageClient: @unchecked Sendable {
    private enum Phase: Equatable { case off, starting, ready(StageReady), leaving }
    private typealias Answer = @Sendable (Result<StageReady, StageTrouble>) -> Void
    package typealias Reply = Result<StageAnswer, StageTrouble>
    private static let log = EngineHost.current.log.logger(category: "app-block")

    private let queue = DispatchQueue(label: "eu.illegible.prosper.app-block")
    private let serial: UInt32
    private let team: @Sendable () -> String?
    private let proof: @Sendable (pid_t) -> StagePeer
    private let spawner: StageSpawner
    private let limits: StageClientLimits
    private let now: @Sendable () -> Double
    private let onGone: @Sendable (String) -> Void
    private let onNews: @Sendable (StageNews) -> Void
    private let onLate: @Sendable (String) -> Void

    private var phase = Phase.off
    /// The number of the helper; what an older one still says or a limit set for it counts no more.
    private var run = 0
    private var child: StageChild?
    /// The helper, proven after its ask; nil before.
    private var proven: StageProven?
    private var pipe: Int32 = -1
    private var source: DispatchSourceRead?
    private var decoder = StageDecoder()
    private var waiting: [Answer] = []
    private var afterLeaving: [(asker: StageAsker, answer: Answer)] = []
    private var stopping: [@Sendable () -> Void] = []
    private var requests: [UInt32: (request: StageRequest, reply: @Sendable (Reply) -> Void)] = [:]
    private var lastNumber: UInt32 = 0
    /// #3112: apps this helper was asked to open and that may still open without it, by the number of the request: not
    /// answered, or answered with "macOS did not start the app".
    private var opens: [UInt32: (bundle: String, isAnswered: Bool)] = [:]
    /// #3108: goes up with each news that the Mac is locked or back. A limit for an answer set before that is void.
    private var aways = 0
    /// #3108: the proof failed, and whether the helper ends by itself is awaited. `source` is suspended, so nothing is read.
    private var isDoubted = false
    private var isStuck = false
    /// This macOS is too old, or a helper said so. It stays so while this Prosper runs.
    private var isOldMacOS: Bool
    private var failures = 0
    private var lastFailure: Double?
    private var readySince = 0.0

    /// `onGone`: the display was there and went without a stop; the reason in words, on the client's queue. So is `onNews`:
    /// what the helper says about its programs unasked, also while it leaves.
    ///
    /// `onLate`, there too: the app at this path opened after all, or may still; it is on the main display and Prosper does
    /// not hold it. Once for each open: when the helper saw it after its "macOS did not start the app", or at the end of a
    /// helper that never answered. Not told: an app that opens after its refusal and after the helper has gone.
    package init(serial: UInt32, spawner: @escaping StageSpawner, limits: StageClientLimits = StageClientLimits(),
                 team: @escaping @Sendable () -> String? = { PortKeeper.systemOwnTeam },
                 proof: @escaping @Sendable (pid_t) -> StagePeer = { StagePeer.child($0) },
                 macOS: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                 now: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 },
                 onNews: @escaping @Sendable (StageNews) -> Void = { _ in }, onLate: @escaping @Sendable (String) -> Void = { _ in },
                 onGone: @escaping @Sendable (String) -> Void) {
        (self.serial, self.spawner, self.limits, self.team, self.proof, self.now) = (serial, spawner, limits, team, proof, now)
        (self.onNews, self.onLate, self.onGone) = (onNews, onLate, onGone)
        isOldMacOS = (macOS.majorVersion, macOS.minorVersion) < (15, 4)   // StageTrouble.oldMacOS
    }

    deinit { closePipe() }

    /// The display, made now or there already. A second start during the first waits for the same helper.
    package func start(by asker: StageAsker) async throws -> StageReady {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<StageReady, any Error>) in
            queue.async { self.begin(asker) { c.resume(with: $0.mapError { $0 as any Error }) } }
        }
    }

    /// Returns once the helper has ended (at the latest after `leave` and `hard`).
    package func stop() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { self.halt { c.resume() } }
        }
    }

    /// Opens a program on the invisible display, which is made first when it is not there: for that the rules of `start` hold.
    ///
    /// The caller must have checked the list of programs that are never allowed, and the person must have said yes. Nothing
    /// asks here or in the helper.
    package func open(_ bundle: String, file: String? = nil, by asker: StageAsker) async -> Reply {
        let request = StageRequest.open(bundle: bundle, file: file)
        if let no = request.refusal { return .failure(.refused(no)) }
        return await withCheckedContinuation { (c: CheckedContinuation<Reply, Never>) in
            queue.async {
                self.begin(asker) { [weak self] in
                    switch $0 {
                    case .success: if let self { self.ask(request) { c.resume(returning: $0) } } else { c.resume(returning: .failure(.stopped)) }
                    case .failure(let trouble): c.resume(returning: .failure(trouble))
                    }
                }
            }
        }
    }

    package func windows() async -> Reply { await send(.windows) }
    package func bringHome(_ app: StageAppID) async -> Reply { await send(.bringHome(app)) }
    package func quit(_ app: StageAppID) async -> Reply { await send(.quit(app)) }

    /// #3107: events for one window of an open app. `hand` is the window as the caller saw it; when it is not exactly
    /// there any more, or its app is in front, the answer says so. `.partly`: it ended in the middle. A drag of a title bar
    /// ends so, for the window moves.
    package func click(_ hand: StageHand, at point: StagePoint, clicks: UInt8 = 1, by asker: StageAsker = .agent) async -> Reply {
        await send(hand, .click(point, clicks: clicks), asker)
    }
    package func drag(_ hand: StageHand, from: StagePoint, to: StagePoint, by asker: StageAsker = .agent) async -> Reply {
        await send(hand, .drag(from: from, to: to), asker)
    }
    package func scroll(_ hand: StageHand, at point: StagePoint, down: Int8, right: Int8 = 0, by asker: StageAsker = .agent) async -> Reply {
        await send(hand, .scroll(point, down: down, right: right), asker)
    }
    package func key(_ hand: StageHand, code: UInt8, _ modifiers: StageModifiers = [], by asker: StageAsker = .agent) async -> Reply {
        await send(hand, .key(code, modifiers), asker)
    }
    package func type(_ hand: StageHand, _ text: String, by asker: StageAsker = .agent) async -> Reply { await send(hand, .text(StageText(text)), asker) }
    private func send(_ hand: StageHand, _ input: StageInput, _ asker: StageAsker) async -> Reply {
        await send(asker == .person ? .personInput(hand, input) : .input(hand, input))
    }

    /// #3243: the person takes the app, or gives it back. Only for a person's press, never for an agent, and so is `by: .person`
    /// above. What an agent is sending ends where it is: its call answers `.partly` with so many whole ones, or `.refused`, both
    /// with `.takenOver`. From then on an agent's input is refused and not kept for later, and the person's goes in; before,
    /// the person's is refused with `.notTaken`. While the Mac is locked both work.
    package func takeOver(_ app: StageAppID) async -> Reply { await send(.takeOver(app)) }
    package func giveBack(_ app: StageAppID) async -> Reply { await send(.giveBack(app)) }

    /// #3110: Prosper may work in the app again after it came to the front twice (StageNews.tookFront). Only for a person's
    /// press, never for an agent.
    package func resume(_ app: StageAppID) async -> Reply { await send(.resume(app)) }

    /// #3109: a picture of one window of an open app, whatever it shows, with `covers` painted over. `hand` is the window as the
    /// caller saw it; it may have moved since, but not changed its size. The caller must know every place that may not be seen:
    /// here and in the helper nobody looks for password fields. The bytes are in memory only, and in no log.
    ///
    /// Thrown away on its way when the app comes to the front (`.tookFront`), quits or ends (`.notOurs`), goes home
    /// (`.notInside`), when the Mac is locked (`.away`), and at a stop.
    package func picture(_ hand: StageHand, covers: StageCovers) async -> Result<StagePicture, StageTrouble> {
        switch await send(.picture(hand, covers)) {
        case .success(.picture(let picture)): .success(picture)
        case .success: .failure(.refused(.noPicture))   // never: `answered` takes no other answer
        case .failure(let trouble): .failure(trouble)
        }
    }

    private func send(_ request: StageRequest) async -> Reply {
        if let no = request.refusal { return .failure(.refused(no)) }
        return await withCheckedContinuation { (c: CheckedContinuation<Reply, Never>) in
            queue.async { self.ask(request) { c.resume(returning: $0) } }
        }
    }

    // MARK: On the queue

    private func ask(_ request: StageRequest, _ reply: @escaping @Sendable (Reply) -> Void) {
        guard case .ready = phase else { return reply(.failure(.notOpen)) }
        // #3243: eight waiting requests of an agent keep no person from the app. It is a short frame, and so is its answer.
        let isTaking = if case .takeOver = request { true } else { false }
        guard requests.count < StageWire.mostOpen || isTaking else { return reply(.failure(.tooManyRequests)) }
        lastNumber &+= 1
        let number = lastNumber
        requests[number] = (request, reply)
        if case .open(let bundle, _) = request { opens[number] = (bundle, false) }
        if case .picture = request { decoder.awaitPicture(number) }   // also after a stop: then `answered` drops it
        _ = StagePipe.send(.request(number, request), to: pipe)   // a helper that is gone already shows as the pipe's end
        awaitAnswer(number)
    }

    private func awaitAnswer(_ number: UInt32) {
        let mine = aways
        after(limits.answer) {
            guard $0.requests[number] != nil, $0.aways == mine else { return }
            $0.closePipe()   // the helper then brings the windows home by itself, if it can
            $0.lost("The helper for app blocks does not answer.")
        }
    }

    private func answered(_ number: UInt32, _ answer: StageAnswer) {
        guard case .ready = phase else {   // a late one; its caller has heard of the end
            if case .opened = answer { return }   // so it does not know of this app, nor of one that may still open
            if answer != .refused(.notStarted) { opens[number] = nil }
            return
        }
        guard let open = requests[number], open.request.accepts(answer) else {
            closePipe()   // not ended hard: it has programs, whose windows it brings home when the pipe ends
            return lost(Self.nonsense)
        }
        requests[number] = nil
        if answer == .refused(.notStarted) { opens[number]?.isAnswered = true } else { opens[number] = nil }
        if case .refused(let why) = answer { open.reply(.failure(.refused(why))) } else { open.reply(.success(answer)) }
    }

    /// The helper says no more about them.
    private func tellUnanswered() {
        let late = opens.filter { !$0.value.isAnswered }.sorted { $0.key < $1.key }
        late.forEach { opens[$0.key] = nil }
        late.forEach { onLate($0.value.bundle) }
    }

    /// Every request that waits gets one answer.
    private func giveUpRequests(_ trouble: StageTrouble) {
        let open = requests.values
        requests = [:]
        open.forEach { $0.reply(.failure(trouble)) }
    }

    private func after(_ seconds: Double, _ body: @escaping @Sendable (StageClient) -> Void) {
        let mine = run
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, run == mine else { return }
            body(self)
        }
    }

    private func begin(_ asker: StageAsker, _ answer: @escaping Answer) {
        switch phase {
        case .ready(let ready): answer(.success(ready))
        case .starting: waiting.append(answer)
        case .leaving: if isStuck { answer(.failure(.stuck)) } else { afterLeaving.append((asker, answer)) }
        case .off:
            if let no = refusal(asker) { answer(.failure(no)) } else { launch(answer) }
        }
    }

    private func refusal(_ asker: StageAsker) -> StageTrouble? {
        if team() == nil { return .notSigned }
        if isOldMacOS { return .oldMacOS }
        if asker == .person { return nil }
        if failures >= limits.tries { return .off }
        if let lastFailure, now() - lastFailure < limits.pause { return .tooSoon }
        return nil
    }

    private func launch(_ answer: @escaping Answer) {
        run += 1
        let mine = run
        phase = .starting
        waiting = [answer]
        decoder = StageDecoder()
        proven = nil
        aways = 0
        opens = [:]
        guard let ends = StagePipe.pair() else { phase = .off; return fail(.notStarted) }
        child = spawner(ends.helper) { [weak self] code in
            guard let self else { return }
            queue.async { self.ended(mine, code) }
        }
        close(ends.helper)
        guard child != nil else {
            close(ends.prosper)
            phase = .off
            return fail(.notStarted)
        }
        let fd = ends.prosper
        pipe = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, run == mine else { return }
            _ = read()
        }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
        after(limits.ask) {
            guard $0.phase == .starting, $0.proven == nil, $0.source != nil, !$0.isDoubted else { return }   // no source: waitForItsExit
            $0.fail(.notStarted)
            $0.leave(hardAfter: 0)
        }
    }

    /// The helper has proven Prosper and asks. Nothing is said to it before it is proven itself (StagePeer).
    private func asked() {
        guard phase == .starting else { return }   // stopped before it asked
        guard proven == nil else { return lost(Self.nonsense, hardAfter: 0) }
        guard let child, decoder.isEmpty, let helper = proof(child.pid).prove(pipe) else {
            if !StagePipe.isAtEnd(pipe) { doubt() }   // else it has ended, and the pipe's end says so next
            return
        }
        proven = helper
        _ = StagePipe.send(.hello(serial: serial), to: pipe)   // a helper that is gone already shows as the pipe's end
        after(limits.start) {
            guard $0.phase == .starting else { return }
            $0.fail(.noDisplay)
            $0.leave(hardAfter: 0)
        }
    }

    /// #3108: a process that is ending cannot be proven, and its files may close only later. So its end is awaited a moment
    /// (`ended` then takes its exit code). It hears nothing meanwhile, and nothing it says is read. The pipe stays open: a
    /// helper that lives would end by itself without it, and would not be told from one that ended.
    private func doubt() {
        decoder = StageDecoder()
        source?.suspend()
        isDoubted = true
        after(limits.doubt) { if $0.phase == .starting { $0.refuse() } }
    }

    private func refuse() {
        closePipe()
        lost(StageTrouble.foreignHelper.words, as: .foreignHelper, hardAfter: 0)
    }

    /// It ended without an ask; why is in its exit code, which follows (`ended`).
    private func waitForItsExit() {
        after(limits.leave) {
            guard $0.phase == .starting else { return }
            $0.lost(Self.over, hardAfter: 0)
        }
    }

    private static let over = "The helper for app blocks ended."
    private static let nonsense = "The helper for app blocks said something Prosper does not understand."

    /// Whether more may come.
    private func read() -> Bool {
        switch StagePipe.receive(pipe) {
        case .nothing: return false
        case .end:
            closePipe()
            if phase == .starting, proven == nil { waitForItsExit() } else { lost(Self.over) }
            return false
        case .bytes(let bytes):
            if let proven {
                guard proven.hand(bytes, from: pipe, to: &decoder) else {
                    refuse()
                    return false
                }
            } else {
                decoder.push(bytes)
            }
        }
        do {
            while let message = try decoder.next() { take(message) }
            return true
        } catch {
            closePipe()
            lost(Self.nonsense, hardAfter: 0)
            return false
        }
    }

    private func take(_ message: StageMessage) {
        if message == .ask { return asked() }
        guard proven != nil else { return refuse() }
        switch message {
        case .ready(let ready):
            guard phase == .starting else { return }   // a late one, after a stop
            phase = .ready(ready)
            readySince = now()
            let answers = waiting
            waiting = []
            answers.forEach { $0(.success(ready)) }
        case .failed(let reason): lost(reason, as: .failed(reason))
        case .stopped: break   // its end follows
        case .answer(let number, let answer): answered(number, answer)
        case .news(.away(true)) where phase == .starting:   // #3108: no failure, so there is no pause and no count
            answerAll(.refused(.away))
            leave(hardAfter: limits.leave)
        case .news(let news):
            if phase == .starting { return lost(Self.nonsense, hardAfter: 0) }
            if case .away(let isAway) = news {
                aways += 1
                if !isAway { requests.keys.forEach(awaitAnswer) }
            }
            guard case .openedLate(let number) = news else { return onNews(news) }
            guard let open = opens[number], open.isAnswered else { return }   // told already, or told at the end
            opens[number] = nil
            onLate(open.bundle)
        case .ask, .hello, .stop, .request: lost(Self.nonsense, hardAfter: 0)
        }
    }

    /// The helper is of no more use: one error to who waits for it, or one word that the display is gone.
    private func lost(_ reason: String, as trouble: StageTrouble = .ended, hardAfter: Double? = nil) {
        switch phase {
        case .off, .leaving: return
        case .starting: fail(trouble)
        case .ready:
            if now() - readySince >= limits.steady { failures = 0 }
            countFailure(reason)
            giveUpRequests(.failed(reason))
            onGone(reason)
        }
        leave(hardAfter: hardAfter ?? limits.leave)
    }

    private func fail(_ trouble: StageTrouble) {
        countFailure(trouble.words)
        answerAll(trouble)
    }

    private func answerAll(_ trouble: StageTrouble) {
        let answers = waiting
        waiting = []
        answers.forEach { $0(.failure(trouble)) }
    }

    private func countFailure(_ reason: String) {
        failures += 1
        lastFailure = now()
        Self.log.error("failure \(self.failures) in a row: \(reason, privacy: .public)")
    }

    private func halt(_ done: @escaping @Sendable () -> Void) {
        let answers = waiting + afterLeaving.map(\.answer)
        waiting = []
        afterLeaving = []
        switch phase {
        case .off: return done()
        case .leaving: if isStuck { done() } else { stopping.append(done) }
        case .starting, .ready:
            if phase != .starting { failures = 0 }
            giveUpRequests(.stopped)
            stopping.append(done)
            // Before its proof nothing is said to the helper, and it has no display yet: it is ended hard.
            leave(hardAfter: proven != nil && StagePipe.send(.stop, to: pipe) ? limits.leave : 0)
        }
        answers.forEach { $0(.failure(.stopped)) }
    }

    /// Wait for the helper's end, then end it hard, then give up waiting. No new one starts before it has ended.
    private func leave(hardAfter: Double) {
        phase = .leaving
        after(hardAfter) {
            guard $0.phase == .leaving else { return }
            $0.child?.end()
            $0.after($0.limits.hard) { $0.giveUp() }
        }
    }

    private func giveUp() {
        guard phase == .leaving else { return }
        Self.log.error("the helper does not end")
        isStuck = true
        tellUnanswered()
        let answers = afterLeaving.map(\.answer), stops = stopping
        afterLeaving = []
        stopping = []
        answers.forEach { $0(.failure(.stuck)) }
        stops.forEach { $0() }
    }

    private func ended(_ mine: Int, _ code: Int32) {
        guard run == mine, phase != .off else { return }
        Self.log.notice("helper ended with \(code)")
        while source != nil, !isDoubted, read() {}   // its last words may still lie in the pipe
        closePipe()
        if proven == nil, code == StageExit.oldMacOS.rawValue {   // counts as no failure: `refusal` makes no second try
            isOldMacOS = true
            answerAll(.oldMacOS)
        } else {
            lost(Self.over)
        }
        phase = .off
        child = nil
        isStuck = false
        tellUnanswered()
        let stops = stopping, starts = afterLeaving
        stopping = []
        afterLeaving = []
        stops.forEach { $0() }
        starts.forEach { begin($0.asker, $0.answer) }
    }

    private func closePipe() {
        source?.cancel()   // closes the file
        if isDoubted { source?.resume() }   // a suspended one never would, and may not be let go of
        isDoubted = false
        source = nil
        pipe = -1
    }
}

import Darwin
import Foundation
import ProcessMemoryCore
import ProsperAppStageCore
import ProtectedPrograms

package struct LabServerLimits: Sendable {
    /// From ask to open.
    package var open = 5.0
    /// Between two words on how far a scan is.
    package var progress = 0.25
    /// Nothing went out for so long: Prosper reads no more.
    package var stuck = 10.0
    /// The same for the last word.
    package var leave = 1.0
    package var piece = 0.002
    /// Between two looks at the values that are held.
    package var hold = 0.1
    /// The control port goes back once nothing was changed or held for so long.
    package var idle = 60.0
    /// #3560: nanoseconds. Started as only reading, the tool ends once no call came for so long.
    package var unused: UInt64 = 600_000_000_000
    package init() {}
}

/// #3053: the memory tool's side. It opens one program for one Prosper, once, and ends with it: after the other end is
/// proven, was asked and has named a program (#3068: StagePeer says why in this order), the program passed every refusal,
/// the person said yes and macOS gave the port. Everything runs on `queue` but the port call and the reads; `onEnd` comes
/// once, on it, and then the process must end: that frees whatever still waits.
/// #3411: it changes the program only after a yes that says so, by LabHand. Every end stops that first.
/// #3559: started as only reading it has no LabHand, takes no yes for changing and answers only LabCall.isOnlyReading.
/// #3560: and it ends by itself after ten minutes without a call.
package final class LabServer: @unchecked Sendable {
    private enum State { case new, waiting, judging, asking, opening, open, leaving, ended }

    private let pipe: Int32
    private let queue: DispatchQueue
    private let reads = DispatchQueue(label: "eu.illegible.prosper.memory-tool.reads", qos: .userInitiated)
    private let peer: StagePeer
    private let system: LabSystem
    /// nil: nobody can be asked, which is a no.
    private let asker: (any LabAsking)?
    private let settings: ScanSettings
    private let limits: LabServerLimits
    private let onEnd: @Sendable (StageExit) -> Void

    private var state = State.new
    private var prosper: StageProven?
    private var decoder = LabDecoder(longest: LabWire.longestCall)
    private var source: DispatchSourceRead?
    private var target: LabTarget?
    /// #3559: as the opening says; nil before it.
    private var reach: LabReach?
    private var watch: LabWatch?
    private var work: LabWork?
    private(set) var hand: LabHand?
    /// What the person was asked at the opening, to ask it again with another wish.
    private var question: LabQuestion?
    /// The yes that says the program may be changed.
    private var mayChange: LabYes?
    /// #3418: the yes was taken back, and the hand is not done with what came before that.
    private var isStopping = false
    /// #3425: questions taken back meanwhile, before anybody saw them. Their answers wait too: "taken back" is said when nothing is written.
    private var takenBackMeanwhile: [UInt32] = []
    /// Whether the question for that stands, and which it is: an answer to one before it does not count.
    private var isAsking = false, asked = 0
    /// Numbers of calls without an answer.
    private var calls: Set<UInt32> = []
    /// Scans and maps that were started and whose end was not told yet. Two for a moment, when a call is done between the two.
    private var running = 0
    /// The next word on how far a scan is stands already, perhaps since the scan before.
    private var isTelling = false
    private let out = LabOutbox()
    private var isPushing = false
    private var lastPush = 0.0
    /// #3560: when the last call came, or the last look for texts ended, by `system.clock`. Only kept when started as only reading.
    private var used: UInt64 = 0
    /// The one that stands. It may be for an earlier call: then it is set anew when it rings.
    private var alarm: LabAlarm?

    /// Takes ownership of `pipe`.
    package init(pipe: Int32, queue: DispatchQueue, peer: StagePeer, system: LabSystem, asker: (any LabAsking)?, settings: ScanSettings,
                 limits: LabServerLimits = LabServerLimits(), onEnd: @escaping @Sendable (StageExit) -> Void) {
        (self.pipe, self.queue, self.peer, self.system, self.asker, self.settings, self.limits, self.onEnd) = (pipe, queue, peer, system, asker, settings, limits, onEnd)
    }

    package func start() { queue.async { self.begin() } }

    /// Stands still while the Mac sleeps.
    private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    private func after(_ seconds: Double, _ body: @escaping @Sendable (LabServer) -> Void) {
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in if let self { body(self) } }
    }

    /// From any other thread. What was under way when the ten minutes ended, perhaps in sleep, finds the tool leaving.
    private func later(_ body: @escaping @Sendable (LabServer) -> Void) {
        queue.async {
            self.endsUnused()
            body(self)
        }
    }

    private func begin() {
        guard state == .new else { return }
        switch peer.check(pipe) {
        case .proven(let who): prosper = who
        case .foreign: return finish(.foreign)
        case .oldMacOS: return finish(.oldMacOS)
        }
        reads.async { [settings, system] in
            LabMap.room(settings).sweep(now: system.date())
            LabPaths.room(settings).sweep(now: system.date())
        }
        StagePipe.prepare(pipe)
        state = .waiting
        let source = DispatchSource.makeReadSource(fileDescriptor: pipe, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { [pipe] in close(pipe) }
        self.source = source
        source.resume()
        guard say(.ask) else { return }
        after(limits.open) { if $0.state == .waiting { $0.finish(.broken) } }
    }

    private func read() {
        // Before anything is taken: the alarm may come behind it, above all after sleep.
        if endsUnused() { return }
        switch StagePipe.receiveLoad(pipe) {
        case .nothing: return
        case .end: return finish(.done)
        case .load(let load):
            // Of a Prosper that is gone nothing is a last word to us, so nothing of it is taken.
            guard let prosper, prosper.hand(load, from: pipe, to: &decoder) else { return finish(.foreign) }
        }
        do {
            while state != .ended, let message = try decoder.next() { take(message) }
        } catch { finish(.broken) }
    }

    private func take(_ message: LabMessage) {
        if state == .leaving { return }   // sent before Prosper heard of it
        switch message {
        case .open(let open):
            guard state == .waiting else { return finish(.broken) }
            judge(open)
        case .cancel(let set):
            switch state {
            case .judging, .asking, .opening: if set == 0 { leave(.failed(.cancelled)) }
            case .open:
                // Now for a scan that runs, and once more behind the calls before this one, which may just start one.
                work?.cancel(set: set)
                reads.async { [work] in work?.cancel(set: set, isAgain: true) }
            case .new, .waiting, .leaving, .ended: break
            }
        case .call(let number, let call):
            guard state == .open, let work, calls.count < LabWire.mostOpen, calls.insert(number).inserted else { return finish(.broken) }
            useBegins()
            let cancels = work.cancels      // #3617: one that comes while this call waits for its turn counts too
            let reply: @Sendable (LabReply?) -> Void = { [weak self] reply in self?.later { $0.answered(number, reply) } }
            // #3559: before anything else is looked at, so that no call for changing comes further.
            guard reach == .lab || call.isOnlyReading else { return answered(number, .refused(.onlyReading)) }
            guard let hand else {
                guard reach == .onlyReading else { return finish(.broken) }
                return reads.async { reply(try? work.answer(call, since: cancels)) }   // nil: the target is gone
            }
            switch call {
            case .askToChange: askToChange(number)
            case .takeBack: takeBack(number)
            case .change(let list):
                guard let mayChange else { return answered(number, .refused(.onlyReading)) }
                hand.change(list, mayChange, reply)
            case .hold(let rows):
                guard let mayChange else { return answered(number, .refused(.onlyReading)) }
                hand.hold(rows, mayChange, reply)
            case .letGo(let ids): hand.letGo(ids, reply)
            case .pause:
                guard let mayChange else { return answered(number, .refused(.onlyReading)) }
                guard let target, !LabBrakes.hold(target.path) else { return answered(number, .refused(.neverPaused)) }
                hand.pause(mayChange, reply)
            case .goOn: hand.goOn(reply)
            case .regions, .readMany, .scanStart, .scanNext, .scanUndo, .forget, .dropSet, .results, .modulesStamp, .modules, .mapStart, .pathsStart, .pathsGoOn, .pathsAnswer, .paths, .textsStart, .textsStop, .texts, .handMap, .handPaths, .takeStart, .takePaths, .checkPaths, .letGoStarts:
                reads.async { reply(try? work.answer(call, since: cancels)) }   // nil: the target is gone
            }
        case .stop: leave(.stopped)
        case .ask, .opened, .reply, .news, .stopped, .failed: finish(.broken)
        }
    }

    // MARK: opening

    private func judge(_ open: LabOpen) {
        if let no = system.refusal(open.target) { return leave(.failed(no)) }
        guard let facts = system.look(open.target.pid), facts.isStill(open.target) else { return leave(.failed(.anotherProgram)) }
        state = .judging
        target = open.target
        reach = open.reach
        useBegins()
        guard state == .judging else { return }
        // From here on an exec or an end is the end of all of it, also of a yes. One before this line shows in `again`.
        watch = system.watch(open.target.pid) { [weak self] in self?.later { $0.targetEnded() } }
        Task { [weak self, system] in
            let verdict = await system.judge(facts, open.session)
            self?.later { $0.judged(verdict, open) }
        }
    }

    private func judged(_ verdict: LabVerdict, _ open: LabOpen) {
        guard state == .judging else { return }
        guard case .ask(let maker, let lines, let box) = verdict else {
            if case .never(let why) = verdict { leave(.failed(why)) }
            return
        }
        let about = LabAbout(target: open.target, session: open.session)
        guard let asker else { return leave(.failed(.no)) }
        state = .asking
        let path = LabText.clean(open.target.path, most: StageWire.longestPath)
        let name = LabText.clean((open.target.path as NSString).lastPathComponent, most: 64)
        let question = LabQuestion(asker: LabText.clean(open.asker, most: 64), program: name, path: path, maker: maker.map { LabText.clean($0, most: 64) }, lines: lines, ownBuildBox: box, about: about, reach: open.reach)
        self.question = question
        asker.ask(question) { [weak self] answer in self?.later { $0.allowed(answer, about) } }
    }

    /// The person's answer. A second one, or one after the end, does not count, and a yes to another question is a no.
    private func allowed(_ answer: LabAnswer, _ about: LabAbout) {
        guard state == .asking, let target else { return }
        guard case .yes(let yes) = answer, yes.about == about else { return leave(.failed(.no)) }
        // #3559: that question has no such yes. Before any port is asked for.
        guard reach == .lab || yes.right == .read else { return leave(.failed(.no)) }
        if let no = system.refusal(target) { return leave(.failed(no)) }
        state = .opening
        if yes.right == .change { mayChange = yes }
        // A thread of its own: macOS may ask the person now, and the call waits for that.
        Thread.detachNewThread { [weak self, system] in
            let (answer, port) = system.readPort(yes)
            guard let self else { return LabPort.giveBack(port) }
            later { $0.got(answer, port, target) }
        }
    }

    private func got(_ answer: kern_return_t, _ port: mach_port_t, _ target: LabTarget) {
        guard state == .opening else { return LabPort.giveBack(port) }
        guard answer == KERN_SUCCESS, port != MACH_PORT_NULL else {
            LabPort.giveBack(port)
            return leave(.failed(system.look(target.pid)?.isStill(target) == true ? .notAllowed : .targetEnded))
        }
        let reader: MachReader
        do {
            // Asks the port in hand whose it is, and gives it back when it is another's.
            reader = try MachReader(port: port, expecting: TargetIdentity(pid: target.pid, version: target.version))
        } catch { return leave(.failed(error == .gone ? .targetEnded : .anotherProgram)) }
        state = .open
        work = LabWork(reader, settings: settings, mapSource: system.mapSource(reader), textSource: system.textSource(reader)) { [weak self] news in
            // Behind the call that started it, so that its answer goes first.
            guard let self else { return }
            reads.async { self.later { $0.scanEnded(news) } }
        }
        // #3559: only it asks for the port that can change the program.
        if reach == .lab {
            hand = LabHand(TargetIdentity(pid: target.pid, version: target.version), system: system, limits: limits,
                           onNews: { [weak self] news in self?.later { if $0.state == .open { $0.say(.news(news)) } } },
                           onFailure: { [weak self] why in self?.later { $0.leave(.failed(why)) } })
        }
        say(.opened(pageSize: UInt32(clamping: reader.pageSize)))
        if mayChange != nil { say(.news(.mayChange(.yes))) }
    }

    private func targetEnded() { if state != .leaving { leave(.failed(.targetEnded)) } }

    // MARK: asking later

    /// The same question about the same start of the program, while it is read.
    private func askToChange(_ number: UInt32) {
        guard mayChange == nil else { return answered(number, .refused(.mayChangeAlready)) }
        guard !isAsking, asker != nil, question != nil else { return answered(number, .refused(.alreadyAsking)) }
        isAsking = true
        asked += 1
        answered(number, .asking)
        if !isStopping { putToThePerson() }   // else `stopped` does
    }

    private func putToThePerson() {
        guard let asker, var question else { return }
        question.wish = .change
        asker.ask(question) { [weak self, asked] answer in self?.later { $0.allowedToChange(answer, asked) } }
    }

    /// The question that stands goes, or (#3418) the yes that was given: no change is taken from here on, and the answer comes when the
    /// hand writes and holds nothing any more. Reading goes on.
    private func takeBack(_ number: UInt32) {
        if isAsking, isStopping {
            isAsking = false
            takenBackMeanwhile.append(number)
        } else if isAsking, let asker {
            isAsking = false
            asker.withdraw()
            takenBack(number)
        } else if mayChange != nil, let hand {
            mayChange = nil
            isStopping = true
            hand.stop { [weak self] in self?.later { $0.stopped(number) } }
        } else {
            answered(number, .refused(.noQuestion))
        }
    }

    private func stopped(_ number: UInt32) {
        guard state == .open else { return }
        isStopping = false
        let meanwhile = takenBackMeanwhile
        takenBackMeanwhile = []
        for one in [number] + meanwhile { takenBack(one) }
        if isAsking { putToThePerson() }   // asked for meanwhile
    }

    private func takenBack(_ number: UInt32) {
        answered(number, .takenBack)
        say(.news(.mayChange(.takenBack)))
    }

    /// Anything but a yes to just this is a no, which leaves the program open for reading.
    private func allowedToChange(_ answer: LabAnswer, _ number: Int) {
        guard state == .open, isAsking, number == asked, let question else { return }
        isAsking = false
        guard case .yes(let yes) = answer, yes.about == question.about, yes.right == .change else { say(.news(.mayChange(.no))); return }
        if let no = system.refusal(question.about.target) { return leave(.failed(no)) }
        mayChange = yes
        say(.news(.mayChange(.yes)))
    }

    // MARK: open

    private func answered(_ number: UInt32, _ reply: LabReply?) {
        guard state == .open, calls.remove(number) != nil else { return }
        guard let reply else { return targetEnded() }
        say(.reply(number, reply))
        if reply == .started { running += 1 }
        if reply == .started || reply == .heard { tellProgress() }
    }

    private func scanEnded(_ news: LabNews?) {
        guard state == .open else { return }
        if news?.isEnd ?? true {
            running -= 1
            if running == 0 { useBegins() }
        }
        guard let news else { return targetEnded() }
        say(.news(news))
    }

    /// One at a time, however many scans end and start in between. Of a map at most as often as LabMap says, and so of the search for
    /// paths and of the one for texts. While the one for paths waits for an answer nothing asks how far it is: `answered` begins again.
    private func tellProgress() {
        guard !isTelling else { return }
        isTelling = true
        after(work?.map.isRunning == true || work?.paths.isRunning == true || work?.texts.isRunning == true ? max(limits.progress, LabMap.pace) : limits.progress) {
            $0.isTelling = false
            guard $0.state == .open, $0.running > 0, $0.work?.paths.isWaiting != true else { return }
            if let news = $0.work?.telling, $0.out.isEmpty { $0.say(.news(news)) }
            $0.tellProgress()
        }
    }

    // MARK: ten minutes without a call

    /// What is left of them; nil: they do not run. The lab has none, and while texts are looked for a person waits. They run while
    /// the question stands, and while macOS asks.
    private var left: UInt64? {
        guard reach == .onlyReading, running == 0 else { return nil }
        switch state {
        case .judging, .asking, .opening, .open: break
        case .new, .waiting, .leaving, .ended: return nil
        }
        let now = system.clock(), gone = now > used ? now - used : 0
        return gone < limits.unused ? limits.unused - gone : 0
    }

    /// From here on they count anew.
    private func useBegins() {
        guard reach == .onlyReading else { return }
        used = system.clock()
        setAlarm()
    }

    /// One at a time, and none while they do not run.
    private func setAlarm() {
        guard alarm == nil, let left else { return }
        alarm = system.alarm(left, queue) { [weak self] in self?.rang() }
        if alarm == nil { finish(.broken) }   // without one the access could stay for good
    }

    private func rang() {
        alarm = nil
        if !endsUnused() { setAlarm() }
    }

    @discardableResult
    private func endsUnused() -> Bool {
        guard left == 0 else { return false }
        leave(.failed(.unused))
        return true
    }

    // MARK: words and the end

    /// false: Prosper is gone, and so is all of this.
    @discardableResult
    private func say(_ message: LabMessage) -> Bool {
        if out.isEmpty { lastPush = now() }
        guard out.send(message, to: pipe) else { finish(.done); return false }
        pushLater()
        return true
    }

    private func pushLater() {
        guard !isPushing, !out.isEmpty else { return }
        isPushing = true
        after(limits.piece) {
            $0.isPushing = false
            guard $0.state != .ended else { return }
            guard let count = $0.out.push(to: $0.pipe) else { return $0.finish(.done) }
            if count > 0 { $0.lastPush = $0.now() }
            if $0.out.isEmpty { if $0.state == .leaving { $0.finish(.done) } }
            else if $0.now() - $0.lastPush > $0.limits.stuck { $0.finish(.done) }
            else { $0.pushLater() }
        }
    }

    /// No change from here on; `then` comes when the one under way is finished, or at the latest after `leave`.
    private func endChanges(_ then: @escaping @Sendable () -> Void) {
        guard let hand else { return then() }
        // On `queue` only.
        final class Once: @unchecked Sendable { var isDone = false }
        let once = Once()
        let end: @Sendable () -> Void = {
            guard !once.isDone else { return }
            once.isDone = true
            then()
        }
        hand.end { [queue] in queue.async(execute: end) }
        queue.asyncAfter(deadline: .now() + limits.leave, execute: end)
    }

    /// The last word; the end comes when it is out.
    private func leave(_ last: LabMessage) {
        guard state != .leaving, state != .ended else { return }
        state = .leaving
        alarm = nil
        asker?.withdraw()
        endChanges { [self] in
            guard state == .leaving else { return }
            watch = nil
            work?.clear()
            guard say(last) else { return }
            if out.isEmpty { return finish(.done) }
            after(limits.leave) { $0.finish(.done) }
        }
    }

    private func finish(_ exit: StageExit) {
        guard state != .ended else { return }
        state = .ended
        alarm = nil
        watch = nil
        work?.clear()
        let map = work?.map, paths = work?.paths
        work = nil
        if let source { source.cancel() } else { close(pipe) }
        out.close()
        decoder.close()
        source = nil
        endChanges { [onEnd, queue, limits] in
            guard let map, let paths else { return onEnd(exit) }
            // One of them runs at most.
            map.whenOver(within: limits.leave, on: queue) { paths.whenOver(within: limits.leave, on: queue) { onEnd(exit) } }
        }
        hand = nil
    }
}

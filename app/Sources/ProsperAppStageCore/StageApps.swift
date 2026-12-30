import Foundation

package struct StageAppLimits: Sendable {
    /// The look while a program starts, quits or goes home. The trial saw a first window up to 50 ms on a real display.
    package var fast = 0.01
    /// The look otherwise, beside the notices of macOS, which not every program sends.
    package var slow = 1.0
    /// From the request to the first window. Then the start is over, with a window or without.
    package var start = 20.0
    /// #3195: a window that has kept its place and size this long is at rest. macOS lets a new one grow for about 0.2 s, with
    /// pauses of up to 0.07 s, and what is sent to it meanwhile is refused as moved.
    package var still = 0.25
    /// From the first window to the answer to `open`, also when one never comes to rest.
    package var restless = 1.5
    /// The fast look goes on this long after the first window came to rest: some programs lay a second one over it.
    package var settle = 1.0
    /// From one request to move a window to the next, and what an attached one waits after its owner has moved.
    package var again = 0.1
    /// A window that has not come in this time stays where it is.
    package var refuses = 3.0
    /// So often a window that went away is brought back; after that it stays.
    package var jumps = 5
    /// From the request to quit to "still open". The trial measured 0.1 to 0.4 s.
    package var quit = 5.0
    /// #3107: a click or a text that is not all out by then ends there. Below StageClientLimits.answer (30 s), after which
    /// Prosper takes the helper for hung.
    package var input = 20.0
    /// #3114: so long one answer where the cursor is may take. Then the program is asked again.
    package var focus = 0.3
    /// #3121: so long all questions before one key may take. A program that is still silent then gets no key.
    package var silence = 2.0
    /// From one answer to the next question.
    package var pair = 0.02
    /// So long after a key that can move the cursor the element before it counts again (StageWait).
    ///
    /// The limit: a Chromium program whose page is busy goes on answering at once, with the old field. When the page is busy for
    /// longer than this after a Tab, the letters go out and can land in a password field. Longer would slow every Tab that stays.
    package var stays = 0.3
    /// The same in a text of many lines, and before the first key of a request.
    package var moves = 0.05
    /// So long the activation records of a window count.
    package var active = 10.0
    /// The pauses between events are multiplied by it.
    package var pace = 1.0
    /// For the way home while the display stays.
    package var home = 2.0
    /// Between two pieces of news about the windows of one program.
    package var news = 0.1
    /// #3109: from the question for a picture to its first byte on the way to Prosper.
    package var picture = 5.0
    /// The most bytes a picture may have.
    package var pictureBytes = StageWire.mostPicture
    /// #3110: from one look at the front to the next while a program is guarded.
    package var guarding = 0.015
    /// So long after the end of a request its program is still guarded.
    package var after = 1.0
    /// A program that takes the front again within this time is paused.
    package var twice = 10.0
    package init() {}
}

/// #3062: the programs of the helper: starts them, keeps their windows on the invisible display and lets them go. Everything
/// runs on the server's queue.
///
/// Whoever sends `open` must have asked before: the list of programs that are never allowed and the question to the person
/// belong to Prosper's commands. Here nothing asks, so a request that comes over the pipe counts as allowed.
///
/// Only programs it started are ever moved, asked to quit or told of, each by pid and start time. No path ends one by force.
final class StageApps: @unchecked Sendable {
    static let most = 4

    struct Places {
        /// nil: macOS does not list our display.
        var stage: StageRect?
        var others: [StageRect]
        /// The main display, or any other when ours is the only one macOS calls so.
        var home: StageRect?
    }

    private enum Goal { case stage, home }
    private enum Job {
        case none
        /// The request to open is not answered yet.
        case opening(UInt32)
        case quitting(UInt32, until: Double)
        /// Its windows go home; `leaves`: it did not quit and is no longer ours after that.
        case homing(UInt32, until: Double, leaves: Bool)
        /// #3107: events go out.
        case working(StageWork)
    }
    private struct Window {
        var rect: StageRect
        /// #3195: since when it has this rectangle.
        var still: Double
        /// Since when it is where it should be; nil: it is not.
        var there: Double?
        /// Since when it is not, and when it was asked last.
        var away: Double?, asked: Double?
        /// The bigger window of the program it lay in when it was first seen away.
        var owner: UInt32?
        var jumps = 0, stays = false
    }
    private final class App: @unchecked Sendable {   // on the queue only
        let bundle: String
        var since: Double
        /// nil until macOS has started it.
        var id: StageAppID?
        var job: Job, goal = Goal.stage
        var windows: [UInt32: Window] = [:]
        /// #3195: when its first window was seen, and whether one has come to its place or stays. For the answer to `open`.
        var firstAt: Double?, hasCome = false
        /// The end of the fast look.
        var calm: Double
        /// The last programs in front, each once and the newest last, and whether the front was given back.
        var fronts: [StageAppID] = [], gaveBack = false
        /// #3112: its open was answered with "macOS did not start the app" because the time was over.
        var isGivenUp = false
        /// #3107: the window that got the activation records last, and when.
        var active: (window: UInt32, at: Double)?
        /// #3114: a question for its focus is out, maybe one whose answer nobody awaits any more.
        var isAsked = false
        /// #3110: the end of the guard after the last request.
        var guardedUntil = -Double.infinity
        /// It was in front at the last look of the guard. Only a change counts.
        var isInFront = false
        /// When it last came to the front by itself, and whether nothing is sent to it until `.resume`.
        var tookAt: Double?, isPaused = false
        /// #3243: the person has it, from `.takeOver` to `.giveBack`. It ends with the program.
        var isTaken = false
        /// What Prosper heard last.
        var told: [UInt32: Bool] = [:], rects: [UInt32: StageRect] = [:], toldAt = -Double.infinity, isUntold = false
        init(bundle: String, number: UInt32, now: Double, calm: Double) { (self.bundle, since, job, self.calm) = (bundle, now, .opening(number), calm) }

        var number: UInt32? {
            switch job {
            case .none: nil
            case .opening(let n), .quitting(let n, _), .homing(let n, _, _): n
            case .working(let work): work.number
            }
        }
    }

    private let runner: any StageRunning, limits: StageAppLimits, queue: DispatchQueue
    private let places: () -> Places, sight: () -> StageSight, say: (StageMessage) -> Void
    private var apps: [App] = []
    /// The number of the look that is awaited, and when it comes. Another one makes it void.
    private var turn = 0, next = Double.infinity
    private var letting: (until: Double, done: (UInt32) -> Void)?
    /// #3110: the next look at the front is on its way.
    private var isGuarding = false
    /// #3109: the picture that is asked for, and the capture that has not come back yet with the end of its time.
    private var shot: StageShot?, capturing: (shot: StageShot, until: Double)?
    private let out: StageOutbox
    private let painting = DispatchQueue(label: "eu.illegible.prosper.stage-picture", qos: .userInitiated)
    /// #3108: when the rest began (`rest`).
    private var restedAt = 0.0

    /// `sight` asks macOS each time. What it finds may call `rest`, `goAway`, `goOn` or `letGo` before it answers.
    init(runner: any StageRunning, limits: StageAppLimits, queue: DispatchQueue, places: @escaping () -> Places, sight: @escaping () -> StageSight,
         out: StageOutbox, say: @escaping (StageMessage) -> Void) {
        self.out = out
        (self.runner, self.limits, self.queue, self.places, self.sight, self.say) = (runner, limits, queue, places, sight, say)
    }

    private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    // MARK: Requests

    /// A request with this number is not answered yet. At most five can be: one for each program (`busy`) and one
    /// picture, the rest is answered at once, so there is no count to keep here.
    func isOpen(_ number: UInt32) -> Bool { apps.contains { $0.number == number } || shot?.number == number || out.picture == number }

    func take(_ number: UInt32, _ request: StageRequest) {
        if let no = request.refusal { return say(.answer(number, .refused(no))) }
        switch request {
        case .open(let bundle, let file): open(number, bundle, file)
        case .windows: say(.answer(number, list()))
        case .bringHome(let id):
            change(number, id) { discard(.notInside, of: id); $0.job = .homing(number, until: now() + limits.home, leaves: false); sendHome($0) }
        case .quit(let id):
            change(number, id) { discard(.notOurs, of: id); $0.job = .quitting(number, until: now() + limits.quit); runner.quit(id) }
        case .input(let hand, let input): send(number, hand, input, isPersons: false)
        case .personInput(let hand, let input): send(number, hand, input, isPersons: true)
        case .picture(let hand, let covers): shoot(number, hand, covers)
        case .resume(let id):   // beside a running request too, for it sends and moves nothing
            guard let app = ours(number, id) else { return }
            if app.isPaused { (app.isPaused, app.tookAt) = (false, nil) }
            say(.answer(number, .done(0)))
        case .takeOver(let id): takeOver(number, id)
        case .giveBack(let id):
            guard let app = ours(number, id) else { return }
            app.isTaken = false   // nothing of an agent has waited for this: it was all refused
            say(.answer(number, .done(0)))
        }
    }

    private func send(_ number: UInt32, _ hand: StageHand, _ input: StageInput, isPersons: Bool) {
        guard runner.canSend(input.need) else { return say(.answer(number, .refused(.missingCall))) }
        guard let app = ours(number, hand.app) else { return }
        guard app.isTaken == isPersons else { return say(.answer(number, .refused(isPersons ? .notTaken : .takenOver))) }
        change(number, hand.app) {
            if $0.isPaused { return say(.answer(number, .refused(.paused))) }
            work(on: $0, StageWork(number, hand, input.steps, until: now() + limits.input, isPersons: isPersons), input.need)
        }
    }

    /// #3243: beside a running request too. The agent hears first how far it came, and what is down has come up by then
    /// (`stop`); the requests of one pipe are taken in their order, so an input of the person comes after both. When nothing
    /// runs no event goes out and no window is looked at.
    ///
    /// A button that is down comes up where it is, which can be a drop. Going back to the start first would send more of the
    /// drag after the person has taken the program, over places nobody has looked at.
    private func takeOver(_ number: UInt32, _ id: StageAppID) {
        guard let app = ours(number, id) else { return }
        app.isTaken = true
        if case .working(let work) = app.job, !work.isPersons { stop(app, .takenOver) }
        say(.answer(number, .done(0)))
    }

    private func open(_ number: UInt32, _ bundle: String, _ file: String?) {
        let bundle = StageBundle.resolved(bundle)   // from here on, for a link can lead elsewhere a moment later
        func refuse(_ why: StageRefusal) { say(.answer(number, .refused(why))) }
        guard runner.mayMove() else { return refuse(.noRight) }
        guard !apps.contains(where: { $0.bundle == bundle }), !runner.isRunning(bundle: bundle) else { return say(.answer(number, .alreadyOpen)) }
        guard apps.count < Self.most else { return refuse(.tooMany) }
        let app = App(bundle: bundle, number: number, now: now(), calm: now() + limits.start), before = runner.pids()
        apps.append(app)
        noteFront(app, runner.front())
        runner.start(bundle: bundle, file: file) { [weak self] pid in
            guard let self else { return }
            queue.async { self.started(app, pid, before) }
        }
        look()
    }

    /// Late, after the start was given up or the display goes: the program is not ours and is left alone. Of the first
    /// Prosper hears; of the second it tells itself (StageClient), for this helper may be gone by then.
    private func started(_ app: App, _ pid: Int32?, _ before: Set<Int32>) {
        guard apps.contains(where: { $0 === app }) else {
            guard app.isGivenUp, let number = app.number, let pid, !before.contains(pid), runner.started(pid) != nil else { return }
            return say(.news(.openedLate(number)))
        }
        guard let pid, !before.contains(pid) else { return drop(app, .refused(.notStarted)) }   // a pid that was there is the person's
        guard let time = runner.started(pid) else { return drop(app, .refused(.endedEarly)) }
        let id = StageAppID(pid: pid, started: time)
        app.id = id
        runner.watch(id) { [weak self] in
            guard let self else { return }
            queue.async { self.lookSoon() }
        }
        look()
    }

    /// `body` for the program itself and only with no other request for it open.
    private func change(_ number: UInt32, _ id: StageAppID, _ body: (App) -> Void) {
        guard let app = ours(number, id) else { return }
        guard app.number == nil else { return say(.answer(number, .refused(.busy))) }
        body(app)
        look()
    }

    /// nil: it is not, and that was answered.
    private func ours(_ number: UInt32, _ id: StageAppID) -> App? {
        guard let app = apps.first(where: { $0.id == id }), runner.started(id.pid) == id.started else {
            say(.answer(number, .refused(.notOurs)))
            return nil
        }
        return app
    }

    private func list() -> StageAnswer {
        let places = places(), all = runner.windows().filter(\.counts)
        var ours: [StageWindow] = [], foreign: UInt32 = 0
        for w in all {
            if let app = holder(of: w), let id = app.id {
                ours.append(StageWindow(id: w.id, app: id, rect: w.rect, isInside: places.stage?.holds(w.rect) ?? false, stays: app.windows[w.id]?.stays ?? false))
            } else if places.stage?.touches(w.rect) ?? false {
                foreign += 1
            }
        }
        return .windows(Array(ours.prefix(StageWire.mostWindows)), foreign: foreign, more: UInt32(ours.dropFirst(StageWire.mostWindows).count))
    }

    private func holder(of w: StageListed) -> App? { apps.first { $0.id?.pid == w.pid && $0.id?.started == runner.started(w.pid) } }

    // MARK: #3107: clicks and keys

    /// Records: a program that was never told it is active takes no click in some of its views (#3044: 0 of 5 in TextEdit).
    /// They cost 0.3 s, so they count for a while, but not after another window of the program was used.
    private func work(on app: App, _ work: StageWork, _ need: StageInput.Need) {
        if app.active?.window != work.hand.window || now() - (app.active?.at ?? 0) >= limits.active { app.active = nil }
        if need == .button, app.active == nil { work.steps = StageStep.records + work.steps }
        app.job = .working(work)
        let front = runner.front()
        if isGuarded(app) {
            see(app, front)   // it may have come to the front since the last look
        } else {
            noteFront(app, front)
            app.isInFront = front == work.hand.app.pid   // then the person uses it, and `hindrance` refuses
        }
        go(app, work)
    }

    /// The next event of `work`. The pause after it is scheduled, so a stop and other requests come in between.
    /// `focus`: the answer for this one event; a key is not pressed without (`ask`).
    private func go(_ app: App, _ work: StageWork, _ focus: StageFocus? = nil) {
        guard case .working(let current) = app.job, current === work, let id = app.id else { return }   // it was ended meanwhile
        guard let step = work.steps.first else { return stop(app, nil) }
        if step.event.isPress, focus == nil { return ask(app, work) }
        work.steps.removeFirst()
        if step.event.isRelease {
            if let why = release(app, work) { return stop(app, why) }
        } else {
            if let why = hindrance(app, id, work, step.event, focus) { return stop(app, why) }
            guard runner.post(step.event, to: id, window: work.hand.window, at: work.hand.rect) else { return stop(app, .notSent) }
            work.isSent = true
            work.held = step.event.release
            if case .press(let key) = step.event { work.isMoving = key.text == nil }
            if step.event == .focus { app.active = (work.hand.window, now()) }
            guardFront()
        }
        if step.event.isWhole { work.count += 1 }
        queue.asyncAfter(deadline: .now() + step.pause * limits.pace) { [weak self] in self?.go(app, work) }
    }

    // MARK: #3114: where the cursor is

    /// Asks the program itself, before every key: a Tab in the text can lead into a password field, and macOS does not say
    /// reliably who holds secure input. Everything else goes on meanwhile. `go` comes with the answer that counts
    /// (StageWait), or with `.silent` when the time is over.
    private func ask(_ app: App, _ work: StageWork) {
        let start = now()
        work.waits += 1
        work.turn = .due
        work.wait = StageWait(isMoving: work.isMoving, before: work.element, start: start, limits: limits)
        let mine = work.waits, seconds = max(0, min(limits.silence, work.until - start))
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, work.wait != nil, work.waits == mine else { return }
            work.wait = nil
            go(app, work, .silent)
        }
        askFocus(app)
    }

    /// One question is out for each program at most: behind one that hangs the next waits here, and the time of its key runs.
    private func askFocus(_ app: App) {
        guard !app.isAsked, case .working(let work) = app.job, work.wait != nil, work.turn == .due, let id = app.id else { return }
        app.isAsked = true
        work.question += 1
        work.turn = .out
        let mine = work.question
        queue.asyncAfter(deadline: .now() + limits.focus) { [weak self] in self?.answered(app, work, mine, StageSeen(.silent)) }
        runner.focus(of: id) { [weak self] seen in
            guard let self else { return }
            queue.async {
                app.isAsked = false
                self.answered(app, work, mine, seen)
                self.askFocus(app)   // the question that has waited for this answer
            }
        }
    }

    /// Only the first answer to the last question counts, and only in its time; `go` and `askFocus` see whether `work` still runs.
    private func answered(_ app: App, _ work: StageWork, _ question: Int, _ seen: StageSeen) {
        guard work.turn == .out, work.question == question, var wait = work.wait else { return }
        if let focus = wait.take(seen, now()) {
            (work.wait, work.element) = (nil, seen.element)
            return go(app, work, focus)
        }
        (work.wait, work.turn) = (wait, .resting)
        queue.asyncAfter(deadline: .now() + limits.pair) { [weak self] in
            guard let self, work.turn == .resting, work.question == question else { return }
            work.turn = .due
            askFocus(app)
        }
    }

    /// Not nil: this key is not pressed there. Secure input alone says little, for any program can hold it, so it counts only
    /// when the program does not name the field.
    private func refusal(_ focus: StageFocus, _ hand: StageHand, _ key: StageKey) -> StageRefusal? {
        switch focus {
        case .silent: .notAnswering
        case .password: key.writesNothing ? nil : .secureInput
        case .other(let window): window == nil || window == hand.window ? nil : .otherWindow
        case .unknown: !key.writesNothing && isSecure(for: hand.app) ? .focusUnknown : nil
        }
    }

    /// #3121: secure input is on, and macOS names this program, one that works for it, one that has ended, or nobody. So
    /// Terminal, which can hold it all day, stops nobody.
    ///
    /// The limit: false proves nothing. macOS names one process, and not always one that holds secure input (sec-1 saw it name
    /// Chrome, which held nothing). A password field in this program that the program does not name can be missed.
    private func isSecure(for id: StageAppID) -> Bool {
        guard runner.isSecure() else { return false }
        guard let holder = runner.secureHolder(), runner.started(holder) != nil, let owner = runner.responsible(for: holder) else { return true }
        return holder == id.pid || owner == id.pid
    }

    /// Everything that must hold right before one event, asked anew each time; the front last, for a person changes it.
    private func hindrance(_ app: App, _ id: StageAppID, _ work: StageWork, _ event: StageEvent, _ focus: StageFocus?) -> StageRefusal? {
        let hand = work.hand
        if sight().isAway { return .away }   // it has ended `work` then
        guard now() < work.until else { return .tooSlow }
        guard runner.started(id.pid) == id.started else { return .notOurs }
        guard let stage = places().stage else { return .noDisplay }
        guard let window = runner.windows().first(where: { $0.id == hand.window && $0.pid == id.pid && $0.counts }) else { return .noWindow }
        guard window.rect == hand.rect else { return .moved }
        guard stage.holds(window.rect), app.goal == .stage else { return .notInside }
        if event.isRecord, runner.owner(of: hand.window) != id.pid { return .notOurs }
        if case .press(let key) = event, let why = refusal(focus ?? .silent, hand, key) { return why }
        let front = runner.front()
        if work.isSent { see(app, front) }   // #3110: when it has just come there, this ends `work` with .tookFront
        guard let front, front != id.pid else { return .inFront }   // unknown counts as in front
        return nil
    }

    /// Lets go of the button or key that is down, once. Also when the window has moved, is in front or has closed, for a
    /// program that never hears of it goes on dragging; only not to another process. Not nil: it did not go out.
    private func release(_ app: App, _ work: StageWork) -> StageRefusal? {
        guard let up = work.held else { return nil }
        work.held = nil
        guard let id = app.id, runner.started(id.pid) == id.started else { return .notOurs }
        return runner.post(up, to: id, window: work.hand.window, at: work.hand.rect) ? nil : .notSent
    }

    /// Ends what is being sent, if anything, and answers. `why` nil: all of it went out.
    private func stop(_ app: App, _ why: StageRefusal?) {
        guard case .working(let work) = app.job else { return }
        // The key or click that was down has now gone out whole; a drag has not.
        let up = work.held
        if release(app, work) == nil, let up, !up.isDrag { work.count += 1 }
        app.job = .none
        if let id = app.id { runner.forgetFocus(of: id) }
        if work.isSent { app.guardedUntil = now() + limits.after }
        if why == .inFront { app.active = nil }   // the person made another window or program the active one
        say(.answer(work.number, why.map { work.isSent ? .partly(work.count, $0) : .refused($0) } ?? .done(work.count)))
    }

    // MARK: #3109: a picture of one window

    /// Beside a running input: it changes nothing. One at a time, and one that macOS never gives back is waited for no longer
    /// than its limit.
    private func shoot(_ number: UInt32, _ hand: StageHand, _ covers: StageCovers) {
        func refuse(_ why: StageRefusal) { say(.answer(number, .refused(why))) }
        guard runner.mayCapture() else { return refuse(.cannotSee) }
        guard let app = ours(number, hand.app) else { return }
        if app.isPaused { return refuse(.paused) }
        if case .quitting = app.job { return refuse(.busy) }
        if self.shot?.isWriting == true, out.picture == nil { self.shot = nil }   // the last one is out
        guard self.shot == nil, out.picture == nil, capturing.map({ now() >= $0.until }) ?? true else { return refuse(.busy) }
        if let why = obstacle(hand) { return refuse(why) }
        let new = StageShot(number, hand, covers)
        self.shot = new
        capturing = (new, now() + limits.picture)
        queue.asyncAfter(deadline: .now() + limits.picture) { [weak self] in self?.answer(new, .refused(.tooSlow)) }
        runner.capture(hand.window, of: hand.app) { [weak self] taken in
            guard let self else { return }
            queue.async { self.captured(new, taken) }
        }
    }

    /// The capture came back, maybe too late or for a picture that was thrown away: `answer` drops it then.
    private func captured(_ shot: StageShot, _ taken: StageTaken?) {
        if capturing?.shot === shot { capturing = nil }
        if let why = obstacle(shot.hand) { return answer(shot, .refused(why)) }
        guard let taken else { return answer(shot, .refused(.noPicture)) }
        let most = limits.pictureBytes
        painting.async { [weak self] in
            let made = StagePainter.answer(taken, of: shot.hand.rect, shot.covers, most: most)
            guard let self else { return }
            queue.async { self.answer(shot, made) }
        }
    }

    /// Everything that must hold right before the capture and right after it. The window may have moved, but not off our
    /// display, and its size is the one the covers were counted in.
    private func obstacle(_ hand: StageHand) -> StageRefusal? {
        let id = hand.app
        if sight().isAway { return .away }
        guard runner.started(id.pid) == id.started, let app = apps.first(where: { $0.id == id }) else { return .notOurs }
        guard let stage = places().stage else { return .noDisplay }
        guard let window = runner.windows().first(where: { $0.id == hand.window && $0.counts }) else { return .noWindow }
        guard window.pid == id.pid, runner.owner(of: hand.window) == id.pid else { return .notOurs }
        guard stage.holds(window.rect), app.goal == .stage else { return .notInside }
        guard (window.rect.width, window.rect.height) == (hand.rect.width, hand.rect.height) else { return .moved }
        return nil
    }

    /// Once for each picture. From here on only the outbox knows how far it is; its mark waits for the last look at the program.
    private func answer(_ shot: StageShot, _ answer: StageAnswer) {
        guard self.shot === shot, !shot.isWriting else { return }
        if case .picture = answer {
            shot.isWriting = true
            out.verdict = { [runner] in runner.started(shot.hand.app.pid) == shot.hand.app.started ? nil : .notOurs }
        } else {
            self.shot = nil
        }
        say(.answer(shot.number, answer))
    }

    /// Throws away the picture of this program, or of any: Prosper gets the refusal instead, also when a part of the picture is
    /// out already.
    private func discard(_ why: StageRefusal, of id: StageAppID? = nil) {
        guard let shot, id == nil || shot.hand.app == id else { return }
        if !shot.isWriting { return answer(shot, .refused(why)) }
        if out.picture == shot.number { out.withdraw(why) }
        self.shot = nil
    }

    // MARK: #3108: the Mac is locked or its screen is off

    /// From here to `goOn` no window is moved and no front is given or guarded, and no limit of a start, a quit or a way
    /// home runs out. What happens by itself is still told: a start that fails, a program that ends.
    func rest() { restedAt = now() }

    /// Nothing more is sent, and what is held down comes up. The guard after a request is over too: the lock screen takes
    /// the front, and so does what macOS shows after it.
    func goAway() {
        discard(.away)
        for app in apps {
            stop(app, .away)
            (app.guardedUntil, app.active) = (-.infinity, nil)
        }
    }

    /// The display is right again, maybe at another place. Every window is looked at as if for the first time.
    func goOn() {
        let rested = now() - restedAt
        for app in apps {
            app.since += rested
            app.calm += rested
            switch app.job {
            case .none, .opening, .working: break
            case .quitting(let number, let until): app.job = .quitting(number, until: until + rested)
            case .homing(let number, let until, let leaves): app.job = .homing(number, until: until + rested, leaves: leaves)
            }
            app.windows = [:]
            (app.firstAt, app.hasCome) = (nil, false)
        }
        look()
    }

    // MARK: Letting go of all

    /// Brings home what is still held, until `until` at the latest, then says how many windows could not be. Requests that
    /// are open get no answer any more. No program is asked to quit.
    func letGo(until: Double, _ done: @escaping (UInt32) -> Void) {
        if shot?.isWriting == true { discard(.notOurs) }
        shot = nil
        apps.removeAll { $0.id == nil }
        for app in apps {
            if case .working(let work) = app.job { _ = release(app, work) }   // before its windows go home
            app.job = .none
            if let id = app.id { runner.forgetFocus(of: id) }
            sendHome(app)
        }
        letting = (until, done)
        look()
    }

    func hurry(until: Double) {
        guard let letting else { return }
        self.letting = (min(letting.until, until), letting.done)
        look()
    }

    private func sendHome(_ app: App) {
        app.windows = [:]   // what was tried before, on the way here or home, does not count for this time
        app.goal = .home
    }

    // MARK: The look

    private func lookSoon() { if next > now() + limits.fast { schedule(limits.fast) } }

    private func schedule(_ seconds: Double) {
        turn += 1
        let mine = turn
        next = now() + seconds
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, turn == mine else { return }
            look()
        }
    }

    /// While the sight rests the server calls it (#3108); it then only sees whether a program has ended.
    func look() {
        var rests = false
        let mine = turn
        if letting == nil {
            rests = sight().rests
            guard turn == mine else { return }   // what it found has led to a look of its own (`goOn`, `letGo`)
        }
        let all = apps.isEmpty || rests ? [] : runner.windows().filter(\.counts), places = places()
        if letting == nil, !rests, !apps.isEmpty {   // a lock since then: the windows and displays may be those of after it
            rests = sight().rests
            guard turn == mine else { return }
        }
        turn += 1
        next = .infinity
        let now = now()
        for app in apps { step(app, all, places, now, rests) }
        if rests { return }
        if let letting {
            let left = apps.reduce(0) { $0 + away($1, places) }
            guard left > 0, now < letting.until else {
                self.letting = nil
                apps.forEach(forget)
                apps = []
                return letting.done(UInt32(left))
            }
        }
        guard !apps.isEmpty else { return }
        let isFast = letting != nil || apps.contains { app in
            switch app.job {
            case .none, .working: now < app.calm   // events look for themselves (hindrance)
            case .opening, .quitting, .homing: true
            }
        }
        schedule(isFast ? limits.fast : apps.contains(where: \.isUntold) ? limits.news : limits.slow)
    }

    private func step(_ app: App, _ all: [StageListed], _ places: Places, _ now: Double, _ rests: Bool) {
        guard let id = app.id else {
            if rests { return }
            noteFront(app, runner.front())
            guard now - app.since >= limits.start else { return }
            app.isGivenUp = true
            return drop(app, .refused(.notStarted))
        }
        guard runner.started(id.pid) == id.started else {   // gone, or its pid is another program's
            if case .opening = app.job { return drop(app, .refused(.endedEarly)) }
            stop(app, .notOurs)
            if app.number == nil { say(.news(.ended(id))) }
            return drop(app, .ended)
        }
        if rests { return }
        if now < app.calm, case .stage = app.goal, !isGuarded(app) { giveFrontBack(app, id) }   // a guarded one: `took`
        drive(app, id, all.filter { $0.pid == id.pid }, places, now)
        finish(app, id, places, now)
        tell(app, id, now)
    }

    /// What a request waited for has come, or its time is over.
    private func finish(_ app: App, _ id: StageAppID, _ places: Places, _ now: Double) {
        switch app.job {
        case .none, .working: break
        case .opening(let number):
            if app.firstAt == nil, !app.windows.isEmpty { app.firstAt = now }
            if app.windows.values.contains(where: { $0.there != nil || $0.stays }) { app.hasCome = true }
            guard app.hasCome || now - app.since >= limits.start else { return }
            // #3195: also when the start is over meanwhile, or the window has closed again: another one may come.
            if app.hasCome, !isAtRest(app, now), now - (app.firstAt ?? now) < limits.restless { return }
            app.job = .none
            app.calm = now + limits.settle
            say(.answer(number, .opened(id, windows: UInt32(app.windows.count))))
        case .quitting(let number, let until):
            guard now >= until else { return }
            app.job = .homing(number, until: now + limits.home, leaves: true)
            sendHome(app)
        case .homing(let number, let until, let leaves):
            let left = away(app, places)
            guard left == 0 || now >= until else { return }
            app.job = .none
            if leaves { return drop(app, .stillOpen(left: UInt32(left)), number) }
            say(.answer(number, .home(left: UInt32(left))))
        }
    }

    /// #3195: it has windows, and each is in its place, or stays, and keeps its rectangle.
    private func isAtRest(_ app: App, _ now: Double) -> Bool {
        !app.windows.isEmpty && app.windows.values.allSatisfy { ($0.there != nil || $0.stays) && now - $0.still >= limits.still }
    }

    private func drop(_ app: App, _ answer: StageAnswer, _ number: UInt32? = nil) {
        let number = number ?? app.number
        if let id = app.id { discard(.notOurs, of: id) }
        forget(app)
        apps.removeAll { $0 === app }
        for other in apps { other.fronts.removeAll { $0 == app.id } }   // nobody knows any more that it was ours
        if let number { say(.answer(number, answer)) }
    }

    private func forget(_ app: App) { if let id = app.id { runner.unwatch(id) } }

    /// Windows that are not at home.
    private func away(_ app: App, _ places: Places) -> Int { app.windows.values.count { !isHome($0.rect, places) } }
    private func isHome(_ rect: StageRect, _ places: Places) -> Bool { places.others.contains { $0.holdsMiddle(of: rect) } }

    /// Every window of the program, never one alone: some lay a second one over their first.
    ///
    /// Sheets and small panels: the window list does not say what is attached to what. So a window whose middle lies in a
    /// bigger one of the same program that has to move as well waits until that one has moved. A sheet has then come along;
    /// what has not is moved for itself. When the bigger one does not move, the smaller one is left with it.
    private func drive(_ app: App, _ id: StageAppID, _ mine: [StageListed], _ places: Places, _ now: Double) {
        app.windows = app.windows.filter { old in mine.contains { $0.id == old.key } }
        let target = if case .home = app.goal { places.home } else { places.stage }
        func isThere(_ rect: StageRect) -> Bool { if case .home = app.goal { isHome(rect, places) } else { places.stage?.holds(rect) ?? false } }
        let bySize = mine.sorted { $0.rect.area > $1.rect.area }
        for w in bySize {
            var s = app.windows[w.id] ?? Window(rect: w.rect, still: now)
            if s.rect != w.rect { (s.rect, s.still) = (w.rect, now) }
            defer { app.windows[w.id] = s }
            if isThere(w.rect) {
                (s.there, s.away, s.asked, s.owner, s.stays) = (s.there ?? now, nil, nil, nil, false)
                continue
            }
            if s.there != nil {
                s.there = nil
                s.jumps += 1
            }
            if s.away == nil {
                s.away = now
                s.owner = bySize.first { $0.rect.area > w.rect.area && $0.rect.holdsMiddle(of: w.rect) && !isThere($0.rect) }?.id
            }
            if s.jumps > limits.jumps { s.stays = true }
            if let owner = s.owner.flatMap({ app.windows[$0] }), !s.stays {
                if owner.stays { s.stays = true }
                if owner.there.map({ now - $0 < limits.again }) ?? true { s.away = now; continue }   // its own time starts later
            }
            if now - (s.away ?? now) >= limits.refuses { s.stays = true }
            guard !s.stays, now - (s.asked ?? -.infinity) >= limits.again, let target else { continue }
            s.asked = now
            let (rect, resized) = Self.fitted(w.rect, in: target, middle: app.goal == .home)
            runner.move(w.id, of: id, to: rect, resized: resized)
        }
    }

    /// Below the menu bar, which macOS lets no window cover. The size changes only when it does not fit.
    static func fitted(_ rect: StageRect, in display: StageRect, middle: Bool) -> (StageRect, resized: Bool) {
        let bar = min(40, display.height), room = display.height - bar
        let width = min(rect.width, display.width), height = min(rect.height, room)
        let dx = middle ? (display.width - width) / 2 : min(60, display.width - width)
        let dy = middle ? (room - height) / 2 : min(10, room - height)
        let fitted = StageRect(x: display.x + dx, y: display.y + bar + dy, width: width, height: height) ?? display
        return (fitted, width != rect.width || height != rect.height)
    }

    /// Prosper hears of windows that came, went or stay, not more often than `news`, and only of a program it knows. Of one
    /// that moved or grew it hears when that one is at rest again (#3195), not at each step.
    private func tell(_ app: App, _ id: StageAppID, _ now: Double) {
        guard apps.contains(where: { $0 === app }), letting == nil else { return }
        if case .opening = app.job { return }
        let isOther = app.windows.mapValues(\.stays) != app.told, moved = app.windows.filter { $0.value.rect != app.rects[$0.key] }
        app.isUntold = isOther || !moved.isEmpty
        guard isOther || moved.values.contains(where: { now - $0.still >= limits.still }), now - app.toldAt >= limits.news else { return }
        (app.told, app.rects, app.toldAt, app.isUntold) = (app.windows.mapValues(\.stays), app.windows.mapValues(\.rect), now, false)
        say(.news(.windows(id, count: UInt32(app.windows.count), staying: UInt32(app.windows.values.count { $0.stays }))))
    }

    // MARK: The front

    private func noteFront(_ app: App, _ front: Int32?) {
        guard let pid = front, app.fronts.last?.pid != pid, let time = runner.started(pid) else { return }
        let new = StageAppID(pid: pid, started: time)
        app.fronts = (app.fronts.filter { $0 != new } + [new]).suffix(Self.most + 1)   // at most four are ours, so one is not
    }

    /// Who gets the front when `id` has taken it: the last program before it that is none of ours. Two of ours can take it
    /// one right after the other. One the person uses counts like any other: it is paused or was brought home. nil: that
    /// one has ended, and nobody gets it instead.
    private func frontBefore(_ app: App, _ id: StageAppID) -> StageAppID? {
        let ours = apps.filter { $0.goal == .stage && !$0.isPaused }
        guard let last = app.fronts.last(where: { front in front != id && !ours.contains { $0.id == front } }) else { return nil }
        return runner.started(last.pid) == last.started ? last : nil
    }

    /// Once for each start. The program in front may be ours before macOS has said its pid.
    private func giveFrontBack(_ app: App, _ id: StageAppID) {
        noteFront(app, runner.front())
        guard !app.gaveBack, runner.front() == id.pid, let before = frontBefore(app, id) else { return }
        app.gaveBack = true
        runner.giveFront(to: before)
    }

    // MARK: #3110: the guard of the front

    /// From the first event of a request until `after` its end. Not once its windows go home: the person asked for it.
    private func isGuarded(_ app: App) -> Bool {
        guard case .stage = app.goal else { return false }
        if case .working(let work) = app.job, work.isSent { return true }
        return now() < app.guardedUntil
    }

    /// A light timer of its own, for the window list can take 100 ms. It ends by itself when nothing is guarded.
    private func guardFront() {
        guard !isGuarding, apps.contains(where: isGuarded) else { return }
        isGuarding = true
        queue.asyncAfter(deadline: .now() + limits.guarding) { [weak self] in
            guard let self else { return }
            isGuarding = false
            let guarded = apps.filter(isGuarded)
            guard !guarded.isEmpty else { return }
            let front = runner.front()
            for app in guarded { see(app, front) }
            guardFront()
        }
    }

    /// One look at the front for a guarded program. An unknown front says nothing. A program that stays there after the
    /// front was given back is not counted again until another one was seen in front.
    private func see(_ app: App, _ front: Int32?) {
        guard let front, let id = app.id else { return }
        noteFront(app, front)
        let was = app.isInFront
        app.isInFront = front == id.pid && runner.started(id.pid) == id.started
        if app.isInFront, !was, !sight().rests { took(app, id) }   // the lock screen may have come (#3108)
    }

    /// It came to the front while Prosper worked in it, so the person's keys would go there. The first time the program
    /// that was there before gets the front back (`frontBefore`). The second time within `twice` the front stays: the
    /// helper cannot tell a click in the Dock from the program's own doing, and who asks for it twice means it. The program
    /// is paused then. It is never ended or hidden for this.
    private func took(_ app: App, _ id: StageAppID) {
        let now = now(), isTwice = app.tookAt.map { now - $0 < limits.twice } ?? false
        (app.tookAt, app.isPaused) = (now, isTwice)
        (app.gaveBack, app.active) = (true, nil)   // the one time of its start (giveFrontBack) is used up too
        discard(.tookFront, of: id)
        if case .working(let work) = app.job { stop(app, work.isSent ? .tookFront : .inFront) }   // not sent: found at its beginning
        if isTwice {
            app.guardedUntil = -.infinity   // from here on the person uses it
        } else if let before = frontBefore(app, id) {
            runner.giveFront(to: before)
        }
        say(.news(.tookFront(id, isPaused: isTwice)))
    }
}

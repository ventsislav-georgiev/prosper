import Darwin
import Foundation

/// #3061: what the program ProsperAppStage was asked to do. Prosper starts it without a word; the rest is for tests and
/// for one try by hand, and only a debug build knows it.
package enum StageProgram: Equatable, Sendable {
    case serve
    #if DEBUG
    /// The made-up display. `anyParent`: without the parent's signature, which a test cannot give.
    case fake(anyParent: Bool)
    /// A REAL display for some seconds, without Prosper.
    case tryDisplay(seconds: Int)
    /// #3062: the same with a REAL app, which is opened, kept for some seconds and asked to quit.
    /// #3107: `types`: it also gets a click, three characters, three keys and some scrolling.
    case tryApp(bundle: String, seconds: Int, types: Bool)
    #endif

    /// nil: refused.
    package static func from(_ arguments: [String]) -> StageProgram? {
        if arguments.isEmpty { return .serve }
        #if DEBUG
        if arguments == ["--fake-display"] { return .fake(anyParent: false) }
        if arguments == ["--fake-display", "--any-parent"] { return .fake(anyParent: true) }
        // scripts/nested-entitlements.sh finds a debug build by this long word. Never shorten or drop it: the compiler puts
        // a short one into the code, where no search finds it as text.
        if arguments.count == 3, arguments[0] == "--try-display", arguments[2] == "--make-a-real-display",
           let seconds = Int(arguments[1]), (1...8).contains(seconds) { return .tryDisplay(seconds: seconds) }
        let types = arguments.count == 5 && arguments[4] == "--type-and-click"
        if arguments.count == 4 || types, arguments[0] == "--try-app", arguments[3] == "--make-a-real-display", StageWire.isPath(arguments[1]),
           let seconds = Int(arguments[2]), (1...20).contains(seconds) { return .tryApp(bundle: arguments[1], seconds: seconds, types: types) }
        #endif
        return nil
    }
}

#if DEBUG
/// The try by hand: the server as Prosper would use it, spoken to from this same process. Prints the display list before
/// and after, and of an app times, counts and the rectangles of its windows. For the main queue; ends the process.
package enum StageTry {
    package static func run(seconds: Int, maker: any StageDisplayMaking, runner: (any StageRunning)? = nil, bundle: String? = nil, types: Bool = false) -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        // Then the kernel ends us, and with us the display, even if a call into macOS never returns. With an app: 20 s for
        // its start, 7 to quit, 3 to leave and the seconds asked for.
        signal(SIGALRM, SIG_DFL)
        alarm(bundle == nil ? 10 : UInt32(seconds) + 35)
        let before = list(maker, "before")
        guard let ends = StagePipe.pair() else { print("no socket pair"); exit(1) }
        var me = StagePeer(identifier: "") { getpid() }   // both ends are this process, which is no child of itself
        me.skipsSignature = true
        let watch = runner.map { StageTryRunner($0, maker: maker) }
        let server = StageServer(pipe: ends.helper, queue: .main, maker: maker, runner: watch, peer: me, onEnd: { end in
            watch?.report.forEach { print($0) }
            let after = list(maker, "after")
            print("end: \(end), the displays are \(after == before ? "as before" : "NOT as before")")
            exit(end.rawValue)
        })
        let source = DispatchSource.makeReadSource(fileDescriptor: ends.prosper, queue: .main)
        let box = Box(StageTryTurn(types: types))
        source.setEventHandler {
            guard case .bytes(let bytes) = StagePipe.receive(ends.prosper) else { return }
            box.decoder.push(bytes)
            while let message = try? box.decoder.next() {
                print("helper: \(words(message))")
                @Sendable func say(_ message: StageMessage) { _ = StagePipe.send(message, to: ends.prosper) }
                func later(_ message: StageMessage) { DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { say(message) } }
                switch message {
                case .ask: say(.hello(serial: 0x3061))
                case .ready:
                    _ = list(maker, "while it is there")
                    if let bundle { say(.request(1, .open(bundle: bundle, file: nil))) } else { later(.stop) }
                case .answer(1, .opened(let app, _)):
                    box.app = app
                    say(.request(2, .windows))
                case .answer(let number, let answer) where (2...9).contains(number) && number != 3:
                    if number > 2 { print("after \(Int((now() - box.asked) * 1000)) ms") }
                    if let next = box.turn.after(number, answer) {
                        box.asked = now()
                        say(next)
                    } else if let app = box.app {
                        later(.request(3, .quit(app)))
                    }
                case .answer: say(.stop)   // the quit, or no start
                default: break
                }
            }
        }
        source.resume()
        server.start()
        kept = (server, source)
        StageLoop.run()
    }

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// #3107: after the list of windows a click in the middle, "abc", Return, the left arrow, Delete and three lines, one after the other.
    static func next(_ answered: UInt32, _ hand: StageHand?) -> StageMessage? {
        guard let hand else { return nil }
        let middle = StagePoint(x: hand.rect.width / 2, y: hand.rect.height / 2)
        return switch answered {
        case 2: .request(4, .input(hand, .click(middle, clicks: 1)))
        case 4: .request(5, .input(hand, .text(StageText("abc"))))
        case 5: .request(6, .input(hand, .key(36, [])))
        case 6: .request(7, .input(hand, .key(123, [])))
        case 7: .request(8, .input(hand, .key(51, [])))
        case 8: .request(9, .input(hand, .scroll(middle, down: 3, right: 0)))
        default: nil
        }
    }

    /// No pid, no place: only what came, and how much of it.
    private static func words(_ message: StageMessage) -> String {
        switch message {
        case .answer(_, .opened(_, let n)): "opened, \(n) windows"
        case .answer(_, .windows(let ours, let foreign, let more)):
            "\(ours.count) windows, \(ours.count { $0.isInside }) inside, \(ours.count { $0.stays }) staying, \(more) more, \(foreign) of other apps"
        case .answer(_, let answer): "\(answer)"
        case .news(.windows(_, let count, let staying)): "news: \(count) windows, \(staying) staying"
        case .news(.ended): "news: the app has ended"
        case .news(.openedLate): "news: the app opened after all"
        case .news(.tookFront(_, let isPaused)): "news: the app came to the front" + (isPaused ? " again and is paused" : "")
        case .news(.away(let isAway)): "news: " + (isAway ? "the Mac is locked or its screen is off" : "the Mac is back")
        default: "\(message)"
        }
    }

    nonisolated(unsafe) private static var kept: Any?   // main queue only
    private final class Box: @unchecked Sendable {   // main queue only
        var decoder = StageDecoder(), app: StageAppID?, turn: StageTryTurn, asked = 0.0
        init(_ turn: StageTryTurn) { self.turn = turn }
    }

    private static func list(_ maker: any StageDisplayMaking, _ when: String) -> [StageDisplay] {
        let all = maker.displays().sorted { $0.id < $1.id }
        for d in all {
            print("\(when): id=\(d.id) at \(d.x),\(d.y) size \(d.width)x\(d.height) main=\(d.isMain) mirrored=\(d.isMirrored) vendor=\(d.vendor) product=\(d.product)")
        }
        return all
    }
}
#endif

#if DEBUG
/// #3195: which request of a try comes next. One that is refused because the window has moved is sent again, three times at
/// most, each time after a new list of windows. One of which a part went out is not, for that part would come twice.
struct StageTryTurn {
    let types: Bool
    private(set) var hand: StageHand?
    private var again: UInt32?, tries = 0

    init(types: Bool) { self.types = types }

    /// nil: that was all.
    mutating func after(_ number: UInt32, _ answer: StageAnswer) -> StageMessage? {
        guard types else { return nil }
        if number == 2, case .windows(let windows, _, _) = answer {
            let before = hand?.window
            hand = windows.first { $0.isInside && (before == nil || $0.id == before) }.map { StageHand(app: $0.app, window: $0.id, rect: $0.rect) }
            defer { again = nil }
            return StageTry.next(again.map { $0 == 4 ? 2 : $0 - 1 } ?? 2, hand)   // the one before leads to it
        }
        if answer == .refused(.moved), tries < 3 {
            (again, tries) = (number, tries + 1)
            return .request(2, .windows)
        }
        tries = 0
        return StageTry.next(number, hand)
    }
}

/// Stands between the server and the real runner in a try and measures. Times are from the request to open. `say` gets the
/// rectangles of the program's windows each time they have changed.
package final class StageTryRunner: StageRunning, @unchecked Sendable {
    private let real: any StageRunning, maker: any StageDisplayMaking, now: @Sendable () -> Double
    private let lock = NSLock()
    private var asked = 0.0, pid: Int32?, answered: Double?, first: Double?, isOnReal = false, last = 0.0, onReal = 0.0
    private var moves = 0, taken: Double?, given: Double?, back: Double?, quitAt: Double?, ended: Double?
    private var seen: [StageListed] = []
    private let say: @Sendable (String) -> Void

    package init(_ real: any StageRunning, maker: any StageDisplayMaking,
                 now: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 },
                 say: @escaping @Sendable (String) -> Void = { print($0) }) {
        (self.real, self.maker, self.say, self.now) = (real, maker, say, now)
    }

    package var report: [String] {
        lock.withLock {
            func ms(_ time: Double?, from: Double? = nil) -> String { time.map { "\(Int((($0 - (from ?? asked)) * 1000).rounded())) ms" } ?? "never" }
            return ["macOS answered: \(ms(answered))", "first window: \(ms(first))", "on a real display: \(Int((onReal * 1000).rounded())) ms", "moves: \(moves)",
                    "took the front: \(ms(taken))", "given back: \(given == nil ? "never" : ms(given, from: taken)), seen back: \(back == nil ? "never" : ms(back, from: taken))",
                    "ended after the request to quit: \(quitAt == nil ? "not asked" : ms(ended, from: quitAt))"]
        }
    }

    package func mayMove() -> Bool { real.mayMove() }
    package func isRunning(bundle: String) -> Bool { real.isRunning(bundle: bundle) }
    package func pids() -> Set<Int32> { real.pids() }
    package func start(bundle: String, file: String?, _ done: @escaping @Sendable (Int32?) -> Void) {
        lock.withLock { asked = now() }
        real.start(bundle: bundle, file: file) { [self] pid in
            lock.withLock { (self.pid, answered) = (pid, now()) }
            done(pid)
        }
    }
    package func started(_ pid: Int32) -> UInt64? {
        let time = real.started(pid)
        lock.withLock { if time == nil, pid == self.pid, quitAt != nil, ended == nil { ended = now() } }
        return time
    }
    package func windows() -> [StageListed] {
        let all = real.windows(), stage = maker.displays().first { $0.vendor == StageOrder.vendor && $0.product == StageOrder.product }
            .flatMap { StageRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        let news = lock.withLock { () -> String? in
            let mine = all.filter { $0.pid == pid && $0.counts }, time = now()
            if first == nil, !mine.isEmpty { first = time }
            if isOnReal { onReal += time - last }
            (isOnReal, last) = (mine.contains { w in !(stage?.holds(w.rect) ?? false) }, time)
            let byID = mine.sorted { $0.id < $1.id }   // not front to back: a change of the order alone is no news
            guard byID != seen else { return nil }
            seen = byID
            let rects = byID.map { "#\($0.id) \($0.rect.x),\($0.rect.y) \($0.rect.width)x\($0.rect.height)" }
            return "windows at \(Int(((time - asked) * 1000).rounded())) ms: \(rects.isEmpty ? "none" : rects.joined(separator: "; "))"
        }
        if let news { say(news) }
        return all
    }
    package func move(_ window: UInt32, of app: StageAppID, to rect: StageRect, resized: Bool) {
        lock.withLock { moves += 1 }
        real.move(window, of: app, to: rect, resized: resized)
    }
    package func watch(_ app: StageAppID, _ changed: @escaping @Sendable () -> Void) { real.watch(app, changed) }
    package func unwatch(_ app: StageAppID) { real.unwatch(app) }
    package func quit(_ app: StageAppID) {
        lock.withLock { quitAt = now() }
        real.quit(app)
    }
    package func front() -> Int32? {
        let front = real.front()
        lock.withLock {
            if front == pid, front != nil, taken == nil { taken = now() }
            if given != nil, front != pid, back == nil { back = now() }
        }
        return front
    }
    package func canSend(_ need: StageInput.Need) -> Bool { real.canSend(need) }
    package func isSecure() -> Bool { real.isSecure() }
    package func secureHolder() -> Int32? { real.secureHolder() }
    package func responsible(for pid: Int32) -> Int32? { real.responsible(for: pid) }
    package func focus(of app: StageAppID, _ done: @escaping @Sendable (StageSeen) -> Void) { real.focus(of: app, done) }
    package func forgetFocus(of app: StageAppID) { real.forgetFocus(of: app) }
    package func owner(of window: UInt32) -> Int32? { real.owner(of: window) }
    package func post(_ event: StageEvent, to app: StageAppID, window: UInt32, at rect: StageRect) -> Bool { real.post(event, to: app, window: window, at: rect) }
    package func mayCapture() -> Bool { real.mayCapture() }
    package func capture(_ window: UInt32, of app: StageAppID, _ done: @escaping @Sendable (StageTaken?) -> Void) { real.capture(window, of: app, done) }
    package func giveFront(to app: StageAppID) {
        lock.withLock { if given == nil { given = now() } }
        real.giveFront(to: app)
    }
}
#endif

package enum StageLoop {
    /// The main run loop, for good: macOS tells about displays there, and a program that never turns it keeps an old list.
    package static func run() -> Never {
        RunLoop.main.add(Timer(timeInterval: 86_400, repeats: true) { _ in }, forMode: .default)
        while true { CFRunLoopRun() }
    }
}

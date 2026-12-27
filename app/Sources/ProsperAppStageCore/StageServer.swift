import Darwin
import Foundation

/// How the helper ends.
package enum StageExit: Int32, Sendable {
    /// Stopped, or Prosper is gone.
    case done = 0
    case usage = 2
    /// The other end of the pipe is not proven to be Prosper.
    case foreign = 3
    /// Something other than the agreed messages came, or nothing at all.
    case broken = 4
    /// No display, or one that cannot be used.
    case failed = 5
    /// macOS still lists the display after it was let go; it goes with this process.
    case held = 6
    /// This macOS does not say whether Prosper changed since it started us (before 15.4). An exit code, for the helper does
    /// not ask here, and Prosper takes no other word before `ask`.
    case oldMacOS = 7
}

package struct StageServerLimits: Sendable {
    /// From ask to hello. Prosper answers at once, so this only ends a helper whose Prosper hangs.
    package var hello = 5.0
    /// From hello to the display. Below Prosper's own 5 s, which also start at hello, so that the helper's reason arrives first.
    package var display = 4.0
    /// How long the display must be right without a break before it counts.
    package var settle = 0.5
    /// From letting go to the display being off the list.
    package var leave = 3.0
    /// The same once Prosper is gone.
    package var leaveAlone = 1.0
    package var look = 0.02
    /// The part of `leave` and `leaveAlone` in which the windows go home first; the rest is for the display. So with 3 s
    /// they have 1.8, and with 1 s they have 0.6: both ends stay below the lifeline (1.5) and below Prosper's own 4 s.
    package var homeShare = 0.6
    package var apps = StageAppLimits()
    package init() {}
}

/// #3061: the helper's side. It holds one display for one Prosper, and makes none before the other end is proven, was asked
/// and has said hello (#3068: StagePeer says why in this order). Everything runs on `queue`; `onEnd` comes once, on it, after the display was let go.
package final class StageServer: @unchecked Sendable {
    private enum State: Equatable { case new, waiting, coming, ready, leaving, ended }

    /// -1 once it is let go.
    private var pipe: Int32
    private let queue: DispatchQueue
    private let maker: any StageDisplayMaking
    private let runner: (any StageRunning)?
    private var apps: StageApps?
    private let peer: StagePeer
    private let limits: StageServerLimits
    private let onEnd: @Sendable (StageExit) -> Void

    private var state = State.new
    private var prosper: StageProven?
    private var decoder = StageDecoder()
    private var source: DispatchSourceRead?
    private var order: StageOrder?
    private var display: UInt32?
    private var goodSince: Double?
    private var deadline = 0.0
    private var end = StageExit.done
    private var last: StageMessage?

    /// Takes ownership of `pipe`. Without a `runner` it holds a display and opens no program.
    package init(pipe: Int32, queue: DispatchQueue, maker: any StageDisplayMaking, runner: (any StageRunning)? = nil,
                 limits: StageServerLimits = StageServerLimits(), peer: StagePeer, onEnd: @escaping @Sendable (StageExit) -> Void) {
        (self.pipe, self.queue, self.maker, self.runner, self.limits, self.peer, self.onEnd) = (pipe, queue, maker, runner, limits, peer, onEnd)
    }

    package func start() { queue.async { self.begin() } }

    /// Time that stands still while the Mac sleeps, so that no limit runs out in sleep.
    private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    private func after(_ seconds: Double, _ body: @escaping @Sendable (StageServer) -> Void) {
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in if let self { body(self) } }
    }

    private func begin() {
        guard state == .new else { return }
        switch peer.check(pipe) {
        case .proven(let who): prosper = who
        case .foreign: return finish(.foreign)
        case .oldMacOS: return finish(.oldMacOS)
        }
        StagePipe.prepare(pipe)
        guard StagePipe.send(.ask, to: pipe) else { return finish(.done) }   // gone since the proof; nothing was made
        state = .waiting
        let source = DispatchSource.makeReadSource(fileDescriptor: pipe, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { [pipe] in close(pipe) }   // not before the source has ended its watch
        self.source = source
        source.resume()
        after(limits.hello) { if $0.state == .waiting { $0.leave(.broken) } }
    }

    private func read() {
        switch StagePipe.receive(pipe) {
        case .nothing: return
        case .end: return prosperIsGone()
        case .bytes(let bytes):
            guard prosper?.look(pipe) == .same else { return leave(.foreign) }   // nothing of it is decoded
            decoder.push(bytes)
        }
        do {
            while state != .ended, let message = try decoder.next() { take(message) }
        } catch {
            leave(.broken, first: .failed("Prosper and its helper for app blocks do not understand each other. Quit Prosper and open it again."))
        }
    }

    private func take(_ message: StageMessage) {
        switch message {
        case .hello(let serial):
            guard state == .waiting else { return leave(.broken) }
            if let part = maker.missing() {
                return leave(.failed, first: .failed("This version of macOS cannot make the invisible display app blocks need (\(part))."))
            }
            order = StageOrder(serial: serial)
            state = .coming
            deadline = now() + limits.display
            maker.watch { [weak self] in
                guard let self else { return }
                queue.async { self.changed() }
            }
            look()
        case .stop: leave(.done, last: .stopped)
        case .request(let number, let request):
            guard state != .leaving else { return }   // sent before Prosper heard of it
            guard state != .waiting, apps?.isOpen(number) != true else { return leave(.broken) }
            guard state == .ready, let apps else { return say(.answer(number, .refused(.noDisplay))) }
            apps.take(number, request)
        case .ask, .ready, .stopped, .failed, .answer, .news: leave(.broken)
        }
    }

    /// For the programs. What does not go out means that Prosper is gone or reads no more; the end comes after the look that runs now.
    private func say(_ message: StageMessage) {
        if !StagePipe.send(message, to: pipe) { queue.async { self.leave(.done) } }
    }

    private func places() -> StageApps.Places {
        func rect(_ d: StageDisplay) -> StageRect? { StageRect(x: d.x, y: d.y, width: d.width, height: d.height) }
        let all = maker.displays(), others = all.filter { $0.id != display }
        return StageApps.Places(stage: all.first { $0.id == display }.flatMap(rect), others: others.compactMap(rect),
                                home: (others.first(where: \.isMain) ?? others.first).flatMap(rect))
    }

    /// Before `ready`: make the display, then wait until macOS lists it as it must be.
    private func look() {
        guard state == .coming, let order else { return }
        let list = maker.displays()
        if let display {
            if let d = list.first(where: { $0.id == display }), d.width > 0, d.height > 0 {
                if let wrong = d.wrong { return leave(.failed, first: .failed(wrong)) }
                let since = goodSince ?? now()
                goodSince = since
                if now() - since >= limits.settle { return isReady(d) }
            } else {
                goodSince = nil
            }
        } else if !list.contains(where: order.names) {   // the display of a helper that has just ended may still be listed
            guard let made = maker.make(order) else {
                return leave(.failed, first: .failed("macOS did not make the invisible display."))
            }
            display = made
        }
        guard now() < deadline else { return leave(.failed, first: .failed("The invisible display did not appear.")) }
        after(limits.look) { $0.look() }
    }

    private func isReady(_ d: StageDisplay) {
        state = .ready
        if let runner {
            apps = StageApps(runner: runner, limits: limits.apps, queue: queue, places: { [weak self] in self?.places() ?? .init(others: []) },
                             say: { [weak self] in self?.say($0) })
        }
        let ready = StageReady(display: d.id, width: UInt32(clamping: d.width), height: UInt32(clamping: d.height))
        if !StagePipe.send(.ready(ready), to: pipe) { leave(.done) }
    }

    /// macOS changed the display list while the display was in use.
    private func changed() {
        guard state == .ready else { return }
        guard let d = maker.displays().first(where: { $0.id == display }) else {
            return leave(.failed, first: .failed("macOS took the invisible display away."))
        }
        if let wrong = d.wrong { leave(.failed, first: .failed(wrong)) }
    }

    private func prosperIsGone() {
        closePipe()   // its end would be reported again and again
        guard state == .leaving else { return leave(.done, within: limits.leaveAlone) }
        deadline = min(deadline, now() + limits.leaveAlone)
        apps?.hurry(until: now() + limits.leaveAlone * limits.homeShare)
    }

    /// Say `first`, bring the windows home, let go of the display, wait until it is gone, say `last`, end.
    private func leave(_ end: StageExit, first: StageMessage? = nil, last: StageMessage? = nil, within: Double? = nil) {
        guard state != .leaving, state != .ended else { return }
        state = .leaving
        if let first { _ = StagePipe.send(first, to: pipe) }
        (self.end, self.last) = (end, last)
        let time = within ?? limits.leave
        deadline = now() + time
        guard let apps else { return letGo() }
        apps.letGo(until: now() + time * limits.homeShare) { [weak self] left in
            guard let self else { return }
            if left > 0 { _ = StagePipe.send(.news(.left(windows: left)), to: pipe) }
            letGo()
        }
    }

    private func letGo() {
        maker.letGo()
        waitUntilGone()
    }

    private func waitUntilGone() {
        guard state == .leaving else { return }
        guard let display, maker.displays().contains(where: { $0.id == display }) else {
            if let last { _ = StagePipe.send(last, to: pipe) }
            return finish(end)
        }
        guard now() < deadline else { return finish(.held) }
        after(limits.look) { $0.waitUntilGone() }
    }

    private func finish(_ end: StageExit) {
        guard state != .ended else { return }
        state = .ended
        closePipe()
        onEnd(end)
    }

    /// With a source the file closes in its cancel handler, so after the block that runs now, and after `onEnd`. When
    /// `onEnd` ends the process at once, as the helper's does, that handler never runs and the kernel closes the file:
    /// Prosper sees the same end of the pipe.
    private func closePipe() {
        if let source { source.cancel() } else { close(pipe) }   // a second time it is -1, which closes nothing
        (source, pipe) = (nil, -1)
    }
}

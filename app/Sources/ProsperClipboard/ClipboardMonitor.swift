import AppKit
import ProsperEngineKernel
import ProsperCore
import os

/// Watches the general pasteboard and feeds new entries into `ClipboardStore`.
///
/// macOS has no pasteboard-change notification, so we poll `changeCount` on a
/// timer (only while enabled). Entries marked concealed/transient by the source
/// (password managers set `org.nspasteboard.ConcealedType` /
/// `org.nspasteboard.TransientType`) are never stored — privacy first.
@MainActor
package final class ClipboardMonitor {
    /// #2363: the live monitor seals and encodes captures off main, on its own serial queue. Under XCTest
    /// the shared one keeps the inline path (rows that drive `shared` read history right after a poll,
    /// as `ClipboardStore.defaultDir` keeps tests off the real store); ClipboardOffMainCaptureTests
    /// builds monitors with a queue of their own.
    package static let shared = ClipboardMonitor(captureQueue: NSClassFromString("XCTestCase") != nil ? nil
        : DispatchQueue(label: "prosper.clipboard.capture", qos: .userInitiated))

    /// Read by the wiring tests (#1292); only `applyPause` writes it.
    package private(set) var timer: Timer?
    private var lastChangeCount: Int = Pasteboard.general.changeCount
    private let pollInterval: TimeInterval = 1.0

    /// #1020 F1: while macOS denies Prosper the clipboard, every read is wasted (and its result
    /// undocumented), so the monitor reads nothing and ticks this slowly, only to notice access is back.
    package static let deniedPollInterval: TimeInterval = 30

    /// The macOS paste setting, read only when the change count moved; tests inject theirs.
    package var access: () -> ClipboardAccess = { Pasteboard.access() }

    /// True while the last access read was `.denied`; the timer then runs at `deniedPollInterval`.
    package private(set) var accessDenied = false

    /// Access reads made by `poll` (one per change-count delta, none on an idle tick).
    package private(set) var accessReads = 0

    /// #194: display asleep or screen locked → nothing can copy, so the timer is
    /// torn down until both clear (same pattern as `StatsController`, #186).
    /// The monitor is a process-lifetime singleton, so the observers are never removed.
    private var sleepObservers: [NSObjectProtocol] = []
    package private(set) var screen = ScreenGate()

    package private(set) var isRunning = false

    /// #2566 (C2): the capture policy (the privacy markers, the size caps, suppress-next, skip-history and the
    /// `clipboard.changed` payload) is ProsperCore's `ClipboardCapture`; this monitor reads the pasteboard into a
    /// `ClipboardSnapshot` and applies the decision.
    private var policy = ClipboardCapture()

    /// Whether a captured item is written to the history store. False when the
    /// monitor runs ONLY to feed the `clipboard.changed` extension event (history
    /// off, but an extension subscribes) — then a poll makes zero `ClipboardStore`
    /// writes and nothing is persisted.
    package var captureHistory: Bool {
        get { policy.captureHistory }
        set { policy.captureHistory = newValue }
    }

    /// The history store a capture writes; tests point it at a ClipboardStore(dir:) of their own.
    package var store: () -> ClipboardStore = { ClipboardStore.shared }

    /// #617: a change Prosper itself made with an entry already in history (an upload's
    /// live:true), so the next poll records no second copy of it.
    package func ignoreHistory(changeCount: Int) { policy.skipHistoryChange = changeCount }

    /// Live gate consulted before the `clipboard.changed` payload is built, so a
    /// copy costs nothing extra when no enabled extension subscribes.
    /// nil = always emit (tests / unset), matching `SystemEventWatchers`.
    package var shouldEmitChange: (() -> Bool)?

    /// Emits the `clipboard.changed` payload JSON for the registry to broadcast.
    /// Set by `AppDelegate`; nil in headless runs.
    package var emitChange: ((String) -> Void)?

    // #2566: the markers, the size caps and the event's byte cap are ClipboardCapture's (ProsperCore). These two
    // names stay for the app's other readers (DchClipboard's memory limits).
    package nonisolated static let maxTextBytes = ClipboardCapture.maxTextBytes        // >100 MB text → metadata only
    package nonisolated static let maxImagePixels = ClipboardCapture.maxImagePixels    // >50 MP → metadata only (no decode)

    /// #2363: nil = a recorded copy is encoded, sealed and stored inside `poll` (the parent's path,
    /// kept for monitors tests build directly); set = `poll` only reads the pasteboard and hands the
    /// PNG encode, sha256, encryption and blob write to this serial queue; the row joins history on
    /// main afterwards, in copy order.
    private let captureQueue: DispatchQueue?
    /// #2363: queued captures not yet in history; `flushCaptures` waits on it.
    nonisolated private let inFlight = DispatchGroup()
    /// #2363: sealed captures in queue order, waiting for main. A nil item = the seal failed.
    nonisolated private let sealed = OSAllocatedUnfairLock(initialState: [(store: ClipboardStore, item: ClipboardItem?)]())

    /// #1292: the two centers are the seam; a test passes private ones and posts on them.
    /// #2363: `terminateCenter` likewise, for the quit flush of a monitor with a `captureQueue`.
    /// #2808: `screenNow` is the screen once the observers are on, so a launch behind the lock screen starts paused.
    package init(workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
         captureQueue: DispatchQueue? = nil, terminateCenter: NotificationCenter = .default,
         screenNow: @MainActor () -> ScreenGate = { ScreenGate.atStart() }) {
        self.captureQueue = captureQueue
        for (name, event) in ScreenGate.notifications {
            let center = ScreenGate.center(for: event) == .distributed ? distributedCenter : workspaceCenter
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screen.apply(event); self?.applyPause() }
            })
        }
        screen = screenNow()   // #2808: after the observers, before start() asks applyPause
        // #2363: a copy still being sealed at quit reaches history and index.json before the app exits.
        if captureQueue != nil {
            sleepObservers.append(terminateCenter.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushCaptures() }
            })
        }
    }

    /// #2363 quit path: waits (bounded) for the queued captures, puts them in history and has each
    /// store write its index now. Main is blocked meanwhile, so the queue's own main hops wait.
    package func flushCaptures(timeout: TimeInterval = 2) {
        _ = inFlight.wait(timeout: .now() + timeout)
        var stores = drainSealed()
        stores.append(store())
        for s in stores { s.flush() }
    }

    /// #2363: moves every sealed capture into its store, in queue order; the stores touched.
    @discardableResult
    private func drainSealed() -> [ClipboardStore] {
        let batch = sealed.withLock { b in defer { b.removeAll() }; return b }
        for entry in batch { entry.store.insertCaptured(entry.item) }
        return batch.map(\.store)
    }

    /// #2363: `work` runs on `captureQueue`; its row then joins history on main.
    private func submit(_ queue: DispatchQueue, _ store: ClipboardStore, _ work: @escaping @Sendable () -> ClipboardItem?) {
        inFlight.enter()
        queue.async { [weak self, sealed, inFlight] in
            let item = work()
            sealed.withLock { $0.append((store: store, item: item)) }
            inFlight.leave()
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { _ = self?.drainSealed() } }
        }
    }

    package func start() {
        guard !isRunning else { return }
        lastChangeCount = Pasteboard.general.changeCount
        isRunning = true
        applyPause()
    }

    package func stop() {
        timer?.invalidate()
        timer = nil
        isRunning = false
    }

    /// Timer runs only while started and the screen is visible. Resuming polls at
    /// once so a copy made while hidden is picked up without waiting a tick.
    package enum PauseAction: Equatable { case none, pause, resume }

    /// #228: pure pause decision. `.resume` = poll once now, then schedule the timer;
    /// a live timer is never doubled.
    package static func pauseAction(isRunning: Bool, hidden: Bool, timerActive: Bool) -> PauseAction {
        if !isRunning || hidden { return .pause }
        return timerActive ? .none : .resume
    }

    package func applyPause() {
        switch Self.pauseAction(isRunning: isRunning, hidden: screen.hidden, timerActive: timer != nil) {
        case .none: return
        case .pause:
            timer?.invalidate()
            timer = nil
            return
        case .resume: break
        }
        poll()
        scheduleTimer()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: accessDenied ? Self.deniedPollInterval : pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // Capture latency is not precision-sensitive; tolerance lets macOS
        // coalesce the wakeup with other timers and cuts idle power.
        timer.tolerance = 0.2
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Drops the `clipboard.changed` event for the next observed change. Called by
    /// the host before every extension-originated write so a handler that writes
    /// the clipboard cannot re-trigger itself forever. History capture is
    /// unaffected — a host write is still a real clip worth remembering.
    package func suppressNextChange() { policy.suppressNext = true }

    /// Internal, and takes the pasteboard, so a test can drive one poll against its
    /// own named pasteboard instead of the user's.
    package func poll(_ pb: NSPasteboard = Pasteboard.general) {
        guard pb.changeCount != lastChangeCount else { return }
        accessReads += 1
        // #1702 (OQ-202 B): under Ask every read raises a macOS alert, so Ask holds reads like Deny;
        // `.systemDefault` still reads once, which raises the first alert and moves the app to Ask.
        let state = access()
        let denied = state == .denied || state == .asks
        if denied != accessDenied {
            // A suppress armed while denied was never consumed; it must not eat the user's next copy.
            if !denied { policy.suppressNext = false }
            accessDenied = denied
            // Re-arm at the new cadence; applyPause arms it itself after its first poll.
            if timer != nil { scheduleTimer() }
        }
        // The change count is left unseen, so the clip on the pasteboard when access returns is captured.
        guard !denied else { return }
        lastChangeCount = pb.changeCount
        let perfOp = Perf.begin("clip.capture")   // #2359: measurement only
        let decision = capture(pb)
        Perf.end("clip.capture", perfOp)
        // Concealed clips decide no kind here, so the event honours the same privacy
        // guard as history — a password copy never reaches an extension.
        guard let kind = decision.kind else { return }
        guard decision.emit, shouldEmitChange?() ?? true, let emitChange else { return }
        emitChange(Self.changePayload(kind: kind.rawValue, text: decision.text))
    }

    /// #2566: reads the pasteboard into a snapshot, has the policy decide (which consumes a pending suppress)
    /// and applies the decision: the history rows inline, or (#2363) sealed on `captureQueue` and joined to
    /// history on main afterwards, in copy order, dated at this poll.
    private func capture(_ pb: NSPasteboard) -> CaptureDecision {
        let date = Date()
        let (snapshot, image) = read(pb, record: policy.records(changeCount: pb.changeCount))
        let decision = policy.decide(snapshot)
        guard let record = decision.record else { return decision }
        let store = store()
        switch record {
        case .payloads(let payloads):
            for payload in payloads {
                if let captureQueue { submit(captureQueue, store) { store.sealCapture(payload, date: date) } }
                else { store.insertCaptured(store.sealCapture(payload, date: Date())) }
            }
        case .encodeImage(let width, let height, let fallback):
            // Decided only for a snapshot `read` built with a queue, which also hands over the image.
            guard let captureQueue, let image else { break }
            // shortcut: NSImage is not Sendable; main hands it over and never touches it again, and
            // tiffRepresentation off main is what NSImage supports for an image no one else draws.
            nonisolated(unsafe) let handed = image
            submit(captureQueue, store) {
                ClipboardCapture.imagePayload(png: Self.pngData(from: handed), width: width, height: height,
                                              fallbackText: fallback).flatMap { store.sealCapture($0, date: date) }
            }
        }
        return decision
    }

    /// #2566: the pasteboard as a `ClipboardSnapshot`, read only as far as the decision reaches (files, then an
    /// image, then text), so a concealed clip is never read and an oversize image never encoded. Without a
    /// `captureQueue` the PNG is encoded here (a failed encode falls through to the text). With one (#2363) it
    /// is encoded on the queue, and the text beside an image is read only for a recorded copy (its fallback row);
    /// an unrecorded or oversize image answers "image" without reading the string. Also returns the image, for
    /// the queue's encode.
    private func read(_ pb: NSPasteboard, record: Bool) -> (ClipboardSnapshot, NSImage?) {
        var snap = ClipboardSnapshot(changeCount: pb.changeCount, markers: Set((pb.types ?? []).map(\.rawValue)))
        // Respect concealed/transient markers (passwords, OTP, etc.).
        if ClipboardCapture.isConcealed(snap.markers) { return (snap, nil) }
        // 1. Files (one or many) — reference by path, don't copy bytes.
        snap.fileURLs = (pb.readObjects(forClasses: [NSURL.self],
                                        options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !snap.fileURLs.isEmpty { return (snap, nil) }
        // 2. Image. #2501: with a queue the image and text steps are the pasteboard reads that must stay on
        // main; each is timed on its own (floored ops clip.capture.image / .text) so a slow tick names the read.
        // Everything after a read (the byte count, the 140-character preview, the thresholds) is computed later.
        let found = timed("clip.capture.image") { () -> (image: NSImage, w: Int, h: Int)? in
            guard let image = (pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage])?.first else { return nil }
            let (w, h) = Self.pixelSize(of: image)
            return (image, w, h)
        }
        if let found {
            let image = found.image, w = found.w, h = found.h, size = image.size
            var shot = ClipboardSnapshot.Image(pixelWidth: w, pixelHeight: h,
                                               width: Int(size.width), height: Int(size.height))
            if ClipboardCapture.isOversizeImage(width: w, height: h) {
                snap.image = shot
                return (snap, nil)
            }
            if captureQueue != nil {
                shot.encodeLater = true
                snap.image = shot
                if record { snap.text = readText(pb) }
                return (snap, image)
            }
            shot.png = Self.pngData(from: image)
            snap.image = shot
            if shot.png != nil { return (snap, nil) }
        }
        // 3. Text.
        snap.text = readText(pb)
        return (snap, nil)
    }

    /// The pasteboard string, as read; ClipboardCapture treats a blank one as none (#2501: its whitespace test
    /// stops at the first other scalar instead of copying the whole string, up to 100 MB, on main).
    private func readText(_ pb: NSPasteboard) -> String? {
        timed("clip.capture.text") { pb.string(forType: .string) }
    }

    /// #2501: a read timed as its own Perf op when captures go through a queue (the inline path is not split).
    private func timed<T>(_ name: StaticString, _ read: () -> T) -> T {
        guard captureQueue != nil else { return read() }
        let op = Perf.begin(name)
        defer { Perf.end(name, op) }
        return read()
    }

    /// `clipboard.changed` payload (#2566: ClipboardCapture's). `text` is carried only for `kind == "text"`,
    /// and only up to `ClipboardCapture.maxEventTextBytes`.
    package static func changePayload(kind: String, text: String?) -> String {
        ClipboardCapture.changePayload(kind: kind, text: text)
    }

    /// Largest pixel dimensions across the image's representations (falls back to
    /// the point size if no bitmap rep reports pixels). Cheap — reads rep
    /// metadata without decoding pixel data.
    private static func pixelSize(of image: NSImage) -> (Int, Int) {
        var w = 0, h = 0
        for rep in image.representations {
            w = max(w, rep.pixelsWide)
            h = max(h, rep.pixelsHigh)
        }
        if w == 0 || h == 0 { return (Int(image.size.width), Int(image.size.height)) }
        return (w, h)
    }

    nonisolated private static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

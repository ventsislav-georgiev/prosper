import AppKit
import ProcessMemoryCore
import ProsperExtensionsMac
import SwiftUI

/// #3451: which program is in front. A seam: a row asks macOS for nothing.
@MainActor
struct ProcessLabFront {
    var pid: @MainActor () -> pid_t?
    /// Tells of each change until what it gave back is dropped.
    var watch: @MainActor (_ changed: @escaping @MainActor () -> Void) -> AnyObject
    /// Seconds. Stands still while the Mac sleeps.
    var now: @MainActor () -> Double
    /// #3469: who gets keys and clicks before other programs, or only hears them. nil: macOS does not say.
    var taps: @MainActor () -> [CGEventTapInformation]?

    static let live = ProcessLabFront(pid: { NSWorkspace.shared.frontmostApplication?.processIdentifier }, watch: { Watch($0) },
                                      now: { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 },
                                      taps: { listed(underXCTest: MacExtensionHostServices.underXCTest, CGGetEventTapList) })

    typealias TapReader = (UInt32, UnsafeMutablePointer<CGEventTapInformation>?, UnsafeMutablePointer<UInt32>?) -> CGError
    /// The whole list or nil. A list that fills its room may have been cut: read again with more. Under a test nothing is read.
    static func listed(underXCTest: Bool, _ read: TapReader) -> [CGEventTapInformation]? {
        guard !underXCTest else { return nil }
        for room in [64, 512, 4096] {
            var all = [CGEventTapInformation](repeating: CGEventTapInformation(), count: room), count: UInt32 = 0
            guard read(UInt32(room), &all, &count) == .success else { return nil }
            if count < room { return Array(all.prefix(Int(count))) }
        }
        return nil
    }

    @MainActor private final class Watch: NSObject {
        private let changed: @MainActor () -> Void
        init(_ changed: @escaping @MainActor () -> Void) {
            self.changed = changed
            super.init()
            // By selector: macOS forgets it with this object.
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(tell), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        }
        @objc private func tell() { changed() }
    }
}

/// #3451: whether the opened program stands still, and for whom: the person, a search, or both. The tool alone knows whether it does;
/// this asks for one thing at a time until the tool says what is wanted. Nothing of it is kept: `forget` with each program.
@MainActor
final class ProcessLabPause {
    typealias Answer = @MainActor (Result<MemoryAnswer, MemoryNo>) -> Void
    /// What a search does when the program stands still, or will not.
    private struct Search { let begin: @MainActor () -> Void, refuse: @MainActor (MemoryNo) -> Void }

    /// Seconds that a paused program is in front until it is asked whether that is still wanted.
    static let long = 600.0
    static let needsRight = "Allow changing first: a program is paused only with your yes to change it."

    /// As the tool last said.
    private(set) var isPaused = false { willSet { if newValue != isPaused { onChange() } } didSet { if isPaused != oldValue { onStill() } } }
    /// The tick. It counts only with the yes for changing.
    var whileSearching = false { willSet { if newValue != whileSearching { onChange() } } didSet { if whileSearching != oldValue { onStill() } } }
    /// Paused, and in front for more than `long`.
    private(set) var isLong = false { willSet { if newValue != isLong { onChange() } } }
    /// The tool has not answered yet: macOS may be asking the person.
    private(set) var isAsking = false { willSet { if newValue != isAsking { onChange() } } }
    /// Something of it is on screen. Hidden, no timer runs.
    var isVisible = false { didSet { if isVisible != oldValue { look() } } }

    private var byPerson = false, bySearch = false, search: Search?
    private var isWanted: Bool { byPerson || bySearch }

    // Set by the session.
    var onChange: @MainActor () -> Void = {}
    /// #3458: after either of the two has changed.
    var onStill: @MainActor () -> Void = {}
    var ask: @MainActor (MemoryAsk, @escaping Answer) -> Void = { _, _ in }
    var say: @MainActor (String?) -> Void = { _ in }
    var disagree: @MainActor () -> Void = {}
    var mayPause: @MainActor () -> Bool = { false }
    var pid: @MainActor () -> pid_t? = { nil }

    private let clock: ProcessLabClock, front: ProcessLabFront
    private var watch: AnyObject?, alarm: AnyObject?, since: Double?

    init(clock: ProcessLabClock, front: ProcessLabFront) { (self.clock, self.front) = (clock, front) }

    /// The button, Option-Command-P and the hotkey (#3450): pauses, or lets go on whoever wanted the pause.
    func press() {
        guard !isAsking else { return }
        if isPaused { (byPerson, bySearch) = (false, false) } else {
            guard mayPause() else { return say(Self.needsRight) }
            byPerson = true
        }
        say(nil)
        settle()
    }

    /// Begins now, or when the program stands still.
    func search(begin: @escaping @MainActor () -> Void, refuse: @escaping @MainActor (MemoryNo) -> Void) {
        guard whileSearching, mayPause() else { return begin() }
        (bySearch, search) = (true, Search(begin: begin, refuse: refuse))
        settle()
    }

    /// However it ended. A pause of the person stays.
    func searchEnded() {
        (bySearch, search) = (false, nil)
        settle()
    }

    /// true: the search had not begun, and will not.
    func cancelWaiting() -> Bool {
        guard search != nil else { return false }
        searchEnded()
        return true
    }

    /// The yes for changing is gone, and the tool has let the program go on with it.
    func rightEnded() {
        (byPerson, bySearch) = (false, false)
        let left = search
        search = nil
        if isPaused { isPaused = false }
        look()
        left?.refuse(.onlyReading)
    }

    /// With the program: the tool ends, and the kernel lets go what it held.
    func forget() {
        (byPerson, bySearch, search) = (false, false, nil)
        isAsking = false
        whileSearching = false
        isPaused = false
        look()
    }

    private func settle() {
        guard !isAsking else { return }
        guard isWanted != isPaused else {
            if isPaused, let ready = search {
                search = nil
                ready.begin()
            }
            return
        }
        let want = isWanted
        if want, let no = holdsUpInput() { return heard(.failure(no), want) }
        isAsking = true
        ask(want ? .pause : .goOn) { [weak self] in self?.heard($0, want) }
    }

    /// #3469: paused, a program that gets each key and click first would hold them up until macOS turns that off. Also when it gets
    /// those of one other program only. nil: it may be paused.
    private func holdsUpInput() -> MemoryNo? {
        guard let taps = front.taps(), let pid = pid() else { return .inputUnknown }
        return taps.contains { $0.tappingProcess == pid && $0.enabled && $0.options != .listenOnly } ? .getsInputFirst : nil
    }

    private func heard(_ answer: Result<MemoryAnswer, MemoryNo>, _ want: Bool) {
        isAsking = false
        switch answer {
        case .success(.paused(let now)) where now == want:
            isPaused = now
            look()
            settle()
        case .failure(.over): break         // the news of it come next
        case .failure(let no):
            guard want else {
                byPerson = true             // it still stands still, and the button says so
                return say(no.words)
            }
            guard isWanted else { return }  // nobody waits for it any more
            let left = search
            (byPerson, bySearch, search) = (false, false, nil)
            if let left { left.refuse(no) } else { say(no.words) }
        case .success: disagree()
        }
    }

    // MARK: in front for long

    /// The answer to the question.
    func keep() {
        guard isLong else { return }
        (isLong, since) = (false, nil)
        look()
    }

    /// Counts from the moment the paused program came to the front. An alarm runs only while the window can be seen.
    private func look() {
        alarm = nil
        guard isPaused else {
            (watch, since) = (nil, nil)
            if isLong { isLong = false }
            return
        }
        if watch == nil { watch = front.watch { [weak self] in self?.look() } }
        guard !isLong else { return }
        let now = front.now(), left = Self.long - (now - (since ?? now))
        if since != nil, left <= 0 { return isLong = true }        // also when it has just gone to the back
        guard let pid = pid(), front.pid() == pid else { return since = nil }
        if since == nil { since = now }
        if isVisible { alarm = clock.once(left) { [weak self] in self?.look() } }
    }
}

extension ProcessLabSession {
    /// #3451: what the hotkey of #3450 calls. Nothing without an open program.
    func pressPause() { if state == .open { pause.press() } }
}

// MARK: - drawn

/// How the button stands. nil: no program is open.
struct ProcessLabPauseLook: Equatable {
    static let pause = "Pause", goOn = "Go On", paused = "Paused", tick = "Pause while searching", keep = "Keep Paused"
    static let line = "This program does not answer until it goes on. Nothing else is wrong with it."
    static let long = "It has been paused in front for more than 10 minutes. Do you still want that?"
    static let key = " (\u{2325}\u{2318}P)"
    let title: String, hint: String, isOn: Bool

    @MainActor init?(_ session: ProcessLabSession) {
        guard session.state == .open else { return nil }
        let pause = session.pause
        title = pause.isPaused ? Self.goOn : Self.pause
        isOn = !pause.isAsking && (pause.isPaused || session.changing == .yes)
        hint = if pause.isAsking { "Waiting for the answer. macOS may ask you first." }
            else if pause.isPaused { "Lets this program go on" + Self.key }
            else if session.changing == .yes { "This program stands still until you let it go on. You can search and read meanwhile" + Self.key }
            else { ProcessLabPause.needsRight }
    }
}

struct ProcessLabPauseButton: View {
    @ObservedObject var session: ProcessLabSession
    var body: some View {
        if let look = ProcessLabPauseLook(session) {
            ProcessButton(title: look.title, isOn: look.isOn) { [weak session] in session?.pressPause() }.help(look.hint).accessibilityHint(look.hint)
        }
    }
}

/// Beside the name.
struct ProcessLabPausedWord: View {
    @ObservedObject var session: ProcessLabSession
    var body: some View {
        if session.pause.isPaused {
            HStack(spacing: sz(3)) {
                Image(systemName: "pause.fill").accessibilityHidden(true)
                Text(ProcessLabPauseLook.paused).lineLimit(1).fixedSize()
            }
            .font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary)
        }
    }
}

/// Below the bar, while it is paused.
struct ProcessLabPauseLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var session: ProcessLabSession
    var body: some View {
        if session.pause.isPaused {
            HStack(spacing: sz(8)) {
                Text(session.pause.isLong ? ProcessLabPauseLook.long : ProcessLabPauseLook.line).font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if session.pause.isLong { ProcessButton(title: ProcessLabPauseLook.keep) { [weak session] in session?.pause.keep() }.help("Asks again in 10 minutes") }
            }
            .padding(.horizontal, sz(10)).padding(.bottom, sz(6)).background(Neon.card)
        }
    }
}

/// In the search panel.
struct ProcessLabPauseTick: View {
    @ObservedObject var session: ProcessLabSession
    var may: Bool { session.changing == .yes }
    var isTicked: Bool { may && session.pause.whileSearching }
    var hint: String { may ? "The program stands still while Prosper searches, and goes on afterwards" : ProcessLabPause.needsRight }

    var body: some View {
        Toggle(isOn: Binding(get: { isTicked }, set: { [weak session] in session?.pause.whileSearching = $0 })) {
            Text(ProcessLabPauseLook.tick).font(Neon.font(12)).foregroundStyle(may ? Neon.textPrimary : Neon.textSecondary).lineLimit(1).fixedSize()
        }
        .toggleStyle(.checkbox).disabled(!may).help(hint).accessibilityHint(may ? "" : hint)
        .padding(.leading, sz(ProcessLabPanelView.labels) + sz(8))
    }
}

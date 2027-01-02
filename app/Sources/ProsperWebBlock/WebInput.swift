import AppKit
import WebKit

package enum WebInputResult: Equatable, Sendable {
    /// Every event was handed to the page. What the page made of it is the caller's to read.
    case done
    /// The person used the page within the last 3 s or still does, or another action runs. Nothing was sent.
    case busy
    /// The person began to use the page, or the caller was cancelled. `sent`: whole clicks, keys or characters.
    case interrupted(sent: Int)
    /// The block closed, its page crashed or another document came; nothing more was sent.
    case gone
    /// The page did not take a key, or the end of a click (`sent` is 0), within 2 s: it hangs. The guards stay until it did.
    case unanswered(sent: Int)
    /// The caller's question before a key said that the key could open a menu or a panel, or got no answer (the failure).
    /// The key was not sent.
    case withheld(WebReadFailure?, sent: Int)
    case refused(String)
}

/// No Command, Control or Option key: the app's own menu would act on it.
package enum WebKey: CaseIterable, Sendable {
    case enter, tab, escape, backspace, left, right, up, down

    var stroke: WebStroke {
        switch self {
        case .enter: .key(36, "\r", [])
        case .tab: .key(48, "\t", [])
        case .escape: .key(53, "\u{1b}", [])
        case .backspace: .key(51, "\u{7f}", [])
        case .left: .key(123, "\u{F702}", [.function, .numericPad])
        case .right: .key(124, "\u{F703}", [.function, .numericPad])
        case .up: .key(126, "\u{F700}", [.function, .numericPad])
        case .down: .key(125, "\u{F701}", [.function, .numericPad])
        }
    }
}

enum WebStroke {
    case key(UInt16, String, NSEvent.ModifierFlags)
    case text(String)

    /// US key codes: the index is the code, NUL stands for a key without a character here.
    private static let plain = Array("asdfhgzxcv\0bqweryt123465=97-80]ou[ip\0lj'k;\\,/nm.\0 `")
    private static let shifted = Array("ASDFHGZXCV\0BQWERYT!@#$^%+(&_*)}OU{IP\0LJ\"K:|<?NM>\0\0~")

    /// A character no plain or shifted US key makes goes in as text, the way the character palette sends it.
    init(_ c: Character) {
        if c.isNewline { self = WebKey.enter.stroke }
        else if c == "\t" { self = WebKey.tab.stroke }
        else if c != "\0", let code = Self.plain.firstIndex(of: c) { self = .key(UInt16(code), String(c), []) }
        else if c != "\0", let code = Self.shifted.firstIndex(of: c) { self = .key(UInt16(code), String(c), .shift) }
        else { self = .text(String(c)) }
    }

    /// Tab and Escape open nothing, whatever has the focus.
    var mayOpenPanel: Bool {
        switch self {
        case .key(48, _, _), .key(53, _, _): false
        case .key, .text: true
        }
    }
}

/// #2820: clicks, text and keys for one web view, which the person's keyboard never notices. The events go straight to
/// the view, never through the window or the app, and WebInputGuards stops what WebKit sends back. One action at a time.
///
/// Known limits: text from Writing Tools or the suggestions bar is not noted as the person's. Keys, not `insert`, go through
/// the person's input method: with a Japanese one on they compose, and they may disturb a composition that is open in
/// another view.
@MainActor package final class WebInput {
    /// Asked before every key but Tab and Escape: could it open a menu or a panel on the person's screen?
    package typealias Question = @MainActor () async -> Result<Bool, WebReadFailure>

    static let limit = 16 * 1024, piece = 200, quiet: Duration = .seconds(3)

    let guards = WebInputGuards()
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// Every wait of an action.
    var pause: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Before WebKit cuts or pastes, which uses the clipboard of the Mac. The tests answer false here.
    var usesClipboard: (Selector) -> Bool = { _ in true }
    /// The mouse buttons that are down: a menu can swallow the button's way up.
    var buttons: () -> Int = { NSEvent.pressedMouseButtons }

    private weak var view: WebBlockView?
    private(set) var running = false
    private var crashed = false, sent = 0
    /// Closing a block, or dropping it, takes it from the guardian.
    private var ended: Bool { crashed || view?.guardian.block == nil }
    private(set) var pressed = false
    /// The page answered the question of `upArrived`.
    private var lives = false
    /// #2955: the present or last `change`, and whether the page told that it was begun.
    private var changeMark = 0
    private(set) var hasChanged = false
    private(set) var documents = 0
    private var startDocuments = 0
    /// The person's own events in this view.
    private var events = 0, startEvents = 0, last: ContinuousClock.Instant?, held: Set<Int> = [], composing = false
    /// #2950: the left presses this document got, the agent's too, and how many of them its script told of.
    private var presses = 0, seenPresses = 0
    /// The newest press is the person's, and only it took the page over: given up again when it ends as a selection.
    private var pressTakes = false
    /// #2975: during `knowingly`.
    private var knows = false
    /// #2966: the newest press of a mouse button or a key, until a window of the page used it.
    /// `phones`: the person's on their iPhone (#3520). A window of the page loads here as after one at the Mac (#3672); a file panel never opens.
    enum Press { case persons, agents, phones }
    private var unusedPress: Press?
    /// #3708: the person's newest press was a key.
    private(set) var pressIsKey = false
    /// #3223: when the person's newest press, or the way up of its button, came; nil once they gave the page back.
    private var personPressed: ContinuousClock.Instant?
    /// #3622: the person pressed, typed or edited here, and neither gave the page back nor has an agent acted since.
    private(set) var personIsIn = false
    /// #3691: the person pressed, typed or edited here at any time; Give Back does not change it.
    private(set) var personWasHere = false
    /// #3691: an agent acted here since the person last did.
    private(set) var isAgents = false

    /// #3672: what agents did that can change this page, counted when it begins: every event and choice (`begin`), every look for an element,
    /// which may scroll (`locate`), and every address. Reading is none of it, and neither is what is refused while the person has the page.
    private(set) var agentActs = 0
    private var agentsRunning = 0
    /// For a picture that is made now; nil: an agent acts right now.
    var agentsMark: Int? { agentsRunning == 0 ? agentActs : nil }

    init(_ view: WebBlockView) { self.view = view }

    func agentActed() { agentActs += 1 }
    func agentBegins() {
        agentActed()
        agentsRunning += 1
    }
    func agentEnds() { agentsRunning -= 1 }

    /// #3681: how long a scroll may be on its way. WebKit carries a wheel event out later than it gets it and tells nobody when it has: the
    /// page hears `wheel` before the scroll, and `scroll` only when something moved.
    static let scrollTime: Duration = .milliseconds(500)
    /// The wheel events of this view, by the person at the Mac and from their iPhone. A box of the page may have moved with each.
    private(set) var scrolls = 0
    private var lastScroll: ContinuousClock.Instant?
    /// For a picture that is made now; nil: the newest scroll may not be in it yet.
    var scrollsMark: Int? { lastScroll.map { now() - $0 < Self.scrollTime } == true ? nil : scrolls }
    private func scrolled() { (scrolls, lastScroll) = (scrolls + 1, now()) }

    /// For the `makeFirstResponder` of a window that shows a block: false when WebKit asks for the keyboard on its own.
    /// A web view must not refuse it itself: then the window becomes first responder and the person's keys go nowhere.
    /// Also false for every view of the window while an agent's Tab is out, or a Tab past the page's last field would move
    /// the keyboard. No view can refuse that alone: the window may ask one of WebKit's own subviews for the next one. A
    /// change of the app's own in those milliseconds is refused too, unless it says that the person asked.
    package static func mayTakeKeyboard(_ responder: NSResponder?, personAsked: Bool) -> Bool {
        var view = responder as? NSView
        if personAsked {
            while let v = view, !(v is WebBlockView) { view = v.superview }
            // AppKit gives the keyboard only to a view that names this window.
            (view as? WebBlockView)?.input.dropNet()
            return true
        }
        if let window = (view as? WebBlockView)?.realWindow ?? view?.window, WebInputGuards.tabIsOut(in: window) { return false }
        while let v = view, !(v is WebBlockView) { view = v.superview }
        return view == nil
    }

    // MARK: actions

    /// `point` is in the view's own coordinates: from the top left, y down.
    package func click(at point: NSPoint) async -> WebInputResult {
        if let view, !(point.x.isFinite && point.y.isFinite && view.bounds.contains(point)) { return .refused("outside the page") }
        return await act {
            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                if let stop = self.stopped() {
                    if stop != .gone || !self.ended && self.documents == self.startDocuments { self.release() }
                    return stop
                }
                self.mouse(type, at: point)
                self.pressed = type == .leftMouseDown
                if type != .leftMouseUp { await self.pause(.milliseconds(20)) }
            }
            return await self.upArrived()
        }
    }

    /// Until the page has the end of the click, as `send` waits for a key. Its script (WebPageNews) tells of it before any
    /// code of the page gets it, and in the same turn as the click, so what is read after this is from after the click.
    /// No script of ours hears it where the page wrote its document anew (document.open) and hides its events from us, or in
    /// a frame without scripts. So near the end the page is asked for nothing: one that answers does not hang.
    private func upArrived() async -> WebInputResult {
        let start = ContinuousClock.now
        var asked = false
        lives = false
        while netAwaits == "mouseup" {
            if ended { return .gone }
            let time = ContinuousClock.now - start
            if Task.isCancelled { return .unanswered(sent: sent) }
            if time >= .seconds(2) { return lives ? .done : .unanswered(sent: sent) }
            if !asked, time >= .milliseconds(1500) {
                asked = true
                view?.evaluateJavaScript("0", in: nil, in: WebPageNews.world) { [weak self] in if case .success = $0 { self?.lives = true } }
            }
            await pause(.milliseconds(5))
        }
        return ended ? .gone : .done   // closing can end the wait
    }

    /// Text without key events. The caller checks first that the page has a focused element: otherwise the text is lost.
    /// `replacing`: over all that is in the focused field; an empty text then empties it.
    package func insert(_ text: String, replacing: Bool = false) async -> WebInputResult {
        if text.utf8.count > Self.limit { return .refused("more than 16 KB") }
        let all = Array(text)
        return await act {
            if replacing {
                if let stop = self.stopped() { return stop }
                self.selectField(emptying: all.isEmpty)
            }
            for start in stride(from: 0, to: all.count, by: Self.piece) {
                if let stop = self.stopped() { return stop }
                let part = all[start..<min(start + Self.piece, all.count)]
                self.insertNow(String(part))
                self.sent += part.count
                await self.pause(.milliseconds(5))
            }
            return .done
        }
    }

    package func press(_ key: WebKey, opensPanel: Question? = nil) async -> WebInputResult {
        await act { await self.send([key.stroke], opensPanel: opensPanel) }
    }

    /// `asKeys`: a key down and up per letter, for a page that listens to keys.
    package func type(_ text: String, asKeys: Bool, replacing: Bool = false, opensPanel: Question? = nil) async -> WebInputResult {
        guard asKeys, !text.isEmpty else { return await insert(text, replacing: replacing) }
        if text.utf8.count > Self.limit { return .refused("more than 16 KB") }
        return await act { await self.send(text.map(WebStroke.init), replacing: replacing, opensPanel: opensPanel) }
    }

    /// WebKit selects the content of the focused field only. The first letter follows in the same turn, so nothing of the
    /// person comes in between.
    private func selectField(emptying: Bool) {
        view?.selectAll(nil)
        if emptying { knowingly { view?.deleteBackward(nil) } }
    }

    /// Only on a page that has or had such a frame.
    private var asksForFrames: Question? {
        guard let view, view.guardian.block?.hasNeverFrame == true else { return nil }
        return { await WebFocus.isInFrame(of: view) }
    }

    private func send(_ strokes: [WebStroke], replacing: Bool = false, opensPanel: Question?) async -> WebInputResult {
        for stroke in strokes {
            if let stop = stopped() { return stop }
            // Every time: the key before, or the page, may have moved the focus.
            // #3621: Tab and Escape open nothing, but must not go into a frame that is never for agents either.
            if let opensPanel = stroke.mayOpenPanel ? opensPanel : asksForFrames {
                let answer = await opensPanel()
                if let stop = stopped() { return stop }
                switch answer {
                case .success(false): break
                case .success(true): return .withheld(nil, sent: sent)
                case .failure(let failure): return .withheld(failure, sent: sent)
                }
            }
            if replacing, sent == 0 { selectField(emptying: false) }
            switch stroke {
            case .text(let text): insertNow(text)
            case .key(let code, let characters, let flags): key(code, characters, flags)
            }
            sent += 1
            // One key at a time: what WebKit still queues could not be stopped any more.
            // By the clock: on a busy Mac 400 waits of 5 ms took more than 5 s.
            let end = ContinuousClock.now + .seconds(2)
            while !guards.answered {
                if ended { return .gone }
                if ContinuousClock.now >= end || Task.isCancelled { return .unanswered(sent: sent) }
                await pause(.milliseconds(5))
            }
            if ended { return .gone }   // closing can end the wait
        }
        return .done
    }

    /// #2955: `script` changes a field of the page and gets a number for it, which the page's side sends right before the
    /// change (`changeBegan`). No event of macOS goes out, but the page's own code for the change runs, and it can open a picker as
    /// it can for a click: so the net is up.
    func change(_ script: @MainActor (_ mark: Int) async -> Void) async -> WebInputResult {
        if let no = begin() { return no }
        defer {
            running = false
            agentEnds()
            guards.end()
        }
        changeMark += 1
        hasChanged = false
        raiseNet(until: "choice")
        await script(changeMark)
        answered("choice")   // it was refused
        return .done
    }

    /// Of an earlier one nobody waits for any more.
    func changeBegan(_ mark: Int?) {
        guard mark == changeMark else { return }
        hasChanged = true
        answered("choice")
    }

    // MARK: one action

    private func act(_ steps: @MainActor () async -> WebInputResult) async -> WebInputResult {
        if let no = begin() { return no }
        defer {
            running = false
            agentEnds()
            guards.end()
        }
        if view?.tell() == true {
            await pause(.milliseconds(80))   // WebKit reads the answer in a later turn; the measured time (#2793a)
            view?.told()
        }
        return await steps()
    }

    /// The person has the page (#2950), used it within the last 3 s or still does, or an action runs: one that began now would
    /// answer `busy`.
    package var isBusy: Bool {
        guard let view else { return false }
        if view.guardian.block?.taking()?.isOn == true { return true }
        dropLetGo()
        let recent = last.map { now() - $0 < Self.quiet } ?? false
        if running || recent || !held.isEmpty || (composing && view.hasKeyboard) { return true }
        return phoneUsed.map { now() - $0 < Self.quiet } ?? false   // #3520
    }

    /// A menu can swallow a button's way up.
    private func dropLetGo() { held = held.filter { buttons() & (1 << $0) != 0 } }

    private func begin() -> WebInputResult? {
        guard !ended, let view else { return .gone }
        if view.realWindow == nil { return .refused("the page is in no window") }
        if view.guardian.block?.refusesAgent == true { return .gone }   // #3621
        if isBusy { return .busy }
        (running, sent, startDocuments, startEvents) = (true, 0, documents, events)
        (personIsIn, isAgents) = (false, true)
        agentBegins()
        view.guardian.block?.foundHere.goesOn()   // #3622
        view.guardian.block?.visits?.agentActs()   // #3704
        guards.begin(view)
        raiseNet()
        return nil
    }

    /// nil: the next step may go.
    private func stopped() -> WebInputResult? {
        if ended || view?.realWindow == nil || documents != startDocuments || view?.guardian.block?.refusesAgent == true { return .gone }
        return events != startEvents || Task.isCancelled ? .interrupted(sent: sent) : nil
    }

    // MARK: events

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint) {
        guard let view, let window = view.realWindow,
              let e = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0)
        else { return }
        raiseNet(until: type == .leftMouseUp ? "mouseup" : nil)
        guards.arm(view)
        if type == .leftMouseDown { (presses, unusedPress) = (presses + 1, phoneActs ? .phones : .agents) }
        guards.sending = e
        switch type {
        case .leftMouseDown: view.mouseDown(with: e)
        case .leftMouseUp: view.mouseUp(with: e)
        default: view.mouseMoved(with: e)
        }
        guards.sending = nil
    }

    /// Lets the button go beside the page, so what was pressed is not clicked.
    private func release() {
        guard pressed else { return }
        pressed = false
        mouse(.leftMouseUp, at: NSPoint(x: -10, y: -10))
    }

    private func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags) {
        guard let view, let number = view.realWindow?.windowNumber else { return }
        guards.arm(view)
        autoreleasepool {
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: number, context: nil, characters: characters,
                                 charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
            }
            guard let down = event(.keyDown), let up = event(.keyUp) else { return }
            raiseNet(until: "keyup")
            guards.sent.append(.init(down: down, up: up))
            unusedPress = phoneActs ? .phones : .agents
            view.keyDown(with: down)
            view.keyUp(with: up)
        }
    }

    private func insertNow(_ text: String) {
        guard let view else { return }
        guards.arm(view)
        knowingly { (view as? any NSTextInputClient)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }

    // MARK: no picker on the person's screen (#2844)

    /// How long a page may use a click or key that it got. A timer or a wait of its own has about 5 s; an answer to a fetch
    /// that the page began with the click counts as the click for 10 s (WebKit's
    /// `maximumIntervalForUserGestureForwardingForFetch`; on macOS 27.2 a picker opened at 9.7 s and none at 10.5 s).
    static let netTime: Duration = .seconds(11)
    /// The wait for that time; the tests hold or end it here.
    var netWait: @MainActor () async -> Void = { try? await Task.sleep(for: WebInput.netTime) }
    /// Asks the page for nothing, after that time: a script that is still busy with the click has no limit, and WebKit answers
    /// only after it. Also called back when the call fails. WebKit does not hold the view for it. The tests hold it here.
    var netAsk: @MainActor (WebBlockView, @escaping @MainActor () -> Void) -> Void = { view, answered in
        view.evaluateJavaScript("0", in: nil, in: WebPageNews.world) { _ in answered() }
    }
    /// "window" (a date, a time or suggestions) or "color", for each picker the net took. For the tests.
    private(set) var caught: [String] = []
    /// The event of the agent whose arrival in the page starts the time: a page that hangs gets it when it goes on.
    private var netAwaits: String?
    private var netClock: Task<Void, Never>?
    /// One for each start of the time: the answer to a question of an earlier one drops nothing.
    private var netRound = 0

    /// WebKit still counts a window it could not show as open, and only updates it at the person's next click on that field.
    /// The start of a live resize is the one public call that makes it end its pickers at once.
    var endPicker: @MainActor (WebBlockView) -> Void = { $0.viewWillStartLiveResize(); $0.viewDidEndLiveResize() }

    func took(_ kind: String) {
        caught.append(kind)
        guard kind == "window" else { return }   // the well hears of its end itself
        Task { [weak self] in   // WebKit is in the middle of its own call
            if let self, let view { endPicker(view) }
        }
    }

    /// Up before every event of the agent, so that nothing the page opens with it gets on the screen.
    private func raiseNet(until event: String? = nil) {
        view?.raiseNet { [weak self] kind in self?.took(kind) }
        netAwaits = event
        startNetClock()
    }

    private func startNetClock() {
        netClock?.cancel()
        netRound += 1
        let wait = netWait, round = netRound
        netClock = Task { [weak self] in
            await wait()
            if Task.isCancelled { return }
            guard let self, let view, netAwaits == nil else { return }
            netAsk(view) { [weak self] in
                if let self, netRound == round { dropNet() }
            }
        }
    }

    /// The page got this event, or another document came. Until then the net stays, however long that takes; an event that
    /// ends where no script of ours runs leaves it up until the person's first click or key.
    func answered(_ event: String) {
        guard view?.hasNet == true, event == "document" || event == netAwaits else { return }
        netAwaits = nil
        startNetClock()
    }

    /// Before WebKit gets a click or key of the person, whose own click opens every picker; and at the end of the page.
    func dropNet() {
        netClock?.cancel()
        (netClock, netAwaits) = (nil, nil)
        view?.dropNet()
    }

    // MARK: the person on their iPhone (#3520)

    /// What must hold for an act from there: the document whose picture they saw is still the one, and the caller's own check.
    /// `saw`: how the page stood in that picture, for a tap.
    struct Phone { let document: Int, saw: WebDeviceStood?, fits: @MainActor () -> Bool }
    /// One of them runs. `phoneHas`: and no action of an agent any more.
    private(set) var phoneActs = false
    private var phoneHas = false
    /// When the iPhone last used the page: for an agent the same as `last`, but no use at the Mac.
    private var phoneUsed: ContinuousClock.Instant?
    /// The number of the taking by the newest act from there. What the person at the Mac takes while that act still runs has a higher one.
    private(set) var phoneTook: Int?

    /// The person used the page at this Mac within the last 3 s, or still does.
    var isUsedHere: Bool {
        dropLetGo()
        return !held.isEmpty || composing && view?.hasKeyboard == true || last.map { now() - $0 < Self.quiet } == true
    }

    /// nil: the next event may go.
    private func phoneStops(_ phone: Phone) -> WebDeviceActed? {
        if Task.isCancelled { return .ended }
        if ended || view?.realWindow == nil { return .noPage }
        if documents != phone.document { return .stale }
        if isUsedHere || phoneHas && events != startEvents { return .inUse }
        return phone.fits() ? nil : .ended
    }

    /// The one entrance of the iPhone. `begin` stays shut for everybody while the person has the page; this one takes it for them, as a
    /// click at the Mac does. `asks` has the say before the page is taken, and the steps ask it again right before their event.
    private func act(as phone: Phone, asks: @MainActor () async -> WebDeviceActed?, _ steps: @MainActor () async -> WebDeviceActed) async -> WebDeviceActed {
        if phoneActs { return .busy }
        if let no = phoneStops(phone) { return no }
        phoneActs = true
        defer { phoneActs = false }
        if let no = await asks() { return no }
        if let no = phoneStops(phone) { return no }
        takesOver()
        phoneTook = view?.guardian.block?.taking()?.count
        (events, phoneUsed) = (events + 1, now())
        // What an agent does right now ends at its next step.
        let end = ContinuousClock.now + .seconds(3)
        while running {
            if ContinuousClock.now >= end { return .busy }
            await pause(.milliseconds(5))
            if let no = phoneStops(phone) { return no }
        }
        guard let view else { return .noPage }
        // No press yet, and a text is none: an older one opens nothing for it.
        (running, phoneHas, sent, startDocuments, startEvents, unusedPress) = (true, true, 0, documents, events, nil)
        guards.begin(view)
        raiseNet()
        defer {
            (running, phoneHas, phoneUsed) = (false, false, now())
            guards.end()
        }
        if view.tell() {
            await pause(.milliseconds(80))   // as in `act`
            view.told()
        }
        return await steps()
    }

    func phoneTaps(at point: NSPoint, _ phone: Phone) async -> WebDeviceActed {
        guard let view else { return .noPage }
        guard let saw = phone.saw else { return .stale }
        guard point.x.isFinite, point.y.isFinite, view.bounds.contains(point) else { return view.bounds.size == saw.view ? .outside : .stale }
        /// #3672: an agent acted since the picture or while it was made. That goes before where the page is now: one that scrolls all the time
        /// would keep the person out for ever.
        func isOlder() -> Bool { saw.acts != agentActs }
        func asks() async -> WebDeviceActed? {
            switch await WebDeviceScript.opensMenu(at: point, in: view) {
            case .success(let now):
                if !isOlder(), let scroll = now.scroll, !saw.isPlace(of: view.bounds.size, zoom: view.pageZoom, scroll: scroll) { return .stale }
                // #3681: a box of the page may have moved while the page itself stands where it stood.
                if !isOlder(), saw.scrolls != scrolls { return .stale }
                return now.opensMenu ? .later : nil
            case .failure(.unresponsive): return .noAnswer
            case .failure: return .stale
            }
        }
        return await act(as: phone, asks: asks) {
            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                // The page can have put something else under the pointer.
                if type == .leftMouseDown, let no = await asks() { return no }
                if let stop = self.phoneStops(phone) {
                    if !self.ended, self.documents == phone.document { self.release() }
                    // #3681: the button went down and the page left with it: that was the press, and the page it led to is the person's.
                    if type == .leftMouseUp, stop == .stale { return .done(field: WebDeviceField.none, taken: false) }
                    return stop
                }
                if type != .leftMouseUp, isOlder() { return .older(taken: true) }
                self.mouse(type, at: point)
                self.pressed = type == .leftMouseDown
                if type != .leftMouseUp { await self.pause(.milliseconds(20)) }
            }
            if case .unanswered = await self.upArrived() { return .noAnswer }
            return .done(field: await self.fieldNow(phone), taken: false)
        }
    }

    func phoneTypes(_ text: String, mark: Int, _ phone: Phone) async -> WebDeviceActed {
        guard let view else { return .noPage }
        return await act(as: phone, asks: { await self.holds(mark) }) {
            if let stop = self.phoneStops(phone) { return stop }
            // By script and not by `insert`: only so nothing comes between the look at the focus and the text.
            let answer = await WebDeviceScript.type(text, mark: mark, in: view)
            self.raiseNet()   // its time begins when the page had the text
            return switch answer {
            case .success(.typed): .done(field: nil, taken: false)
            case .failure(.unresponsive): .noAnswer
            case .success(.stale), .failure: .stale
            }
        }
    }

    func phonePresses(_ key: WebKey, mark: Int, _ phone: Phone) async -> WebDeviceActed {
        guard case .key(let code, let characters, let flags) = key.stroke else { return .stale }
        return await act(as: phone, asks: { await self.holds(mark) }) {
            if let no = await self.holds(mark) { return no }
            if let stop = self.phoneStops(phone) { return stop }
            self.key(code, characters, flags)
            let end = ContinuousClock.now + .seconds(2)
            while !self.guards.answered, !self.ended {
                if ContinuousClock.now >= end || Task.isCancelled { return .noAnswer }
                await self.pause(.milliseconds(5))
            }
            return .done(field: await self.fieldNow(phone), taken: false)   // Tab went to the next one
        }
    }

    /// Where the click or the key led, with a new mark. Another document, or an iPhone that may not act any more, gets none.
    private func fieldNow(_ phone: Phone) async -> WebDeviceField {
        guard let view, !ended, documents == phone.document, phone.fits() else { return .none }
        return await WebDeviceScript.field(in: view)
    }

    /// Not nil: the field of this mark has not the focus.
    private func holds(_ mark: Int) async -> WebDeviceActed? {
        guard let view else { return .noPage }
        return switch await WebDeviceScript.holds(mark, in: view) {
        case .success(true): nil
        case .failure(.unresponsive): .noAnswer
        case .success(false), .failure: .stale
        }
    }

    /// #3692: at most so long a swipe waits for the page to be drawn. A row sets more.
    var drawTime = Duration.seconds(1)
    /// The last scroll from there, and in which document.
    private var phoneScrolled: (document: Int, at: ContinuousClock.Instant)?

    /// A made wheel event straight to the view; it is never posted. As at the Mac it does not take the page, and an agent waits 3 s after it.
    /// #3692: WebKit finds what a wheel event scrolls in what it drew last. One that comes before a new page or a new box was drawn is
    /// lost for good and the page never hears of it. So the first of a swipe waits for that; a page that does not draw gets it all the same.
    func phoneScrolls(at point: NSPoint, right: Double, down: Double, _ phone: Phone) async -> WebDeviceActed {
        guard let view else { return .noPage }
        let most = WebDeviceAct.scrollLimit
        guard point.x.isFinite, point.y.isFinite, view.bounds.contains(point), abs(right) <= most, abs(down) <= most else { return .outside }
        if phoneActs { return .busy }
        let size = view.bounds.size
        if let no = phoneStops(phone) { return no }
        if phoneScrolled.map({ $0.document == documents && now() - $0.at < Self.scrollTime }) != true {
            phoneActs = true
            await WebDeviceScript.drawn(in: view, within: drawTime)
            phoneActs = false
            if let no = phoneStops(phone) { return no }
            if view.bounds.size != size { return .stale }
        }
        // An event without a window tells its place on the screen, from the bottom left; WebKit takes it as one in the window.
        guard let made = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -Int32(down.rounded()), wheel2: -Int32(right.rounded()), wheel3: 0)
        else { return .noPage }
        made.location = .zero
        made.flags = []
        guard let corner = NSEvent(cgEvent: made)?.locationInWindow else { return .noPage }
        let place = view.convert(point, to: nil)
        made.location = CGPoint(x: place.x - corner.x, y: corner.y - place.y)
        guard let event = NSEvent(cgEvent: made) else { return .noPage }
        (events, phoneUsed, phoneScrolled) = (events + 1, now(), (documents, now()))
        scrolled()
        guards.sending = event
        view.scrollWheel(with: event)
        guards.sending = nil
        return .done(field: nil, taken: false)
    }

    // MARK: from the view and the block

    /// Before WebKit gets an event of this view. The agent's own do not count. A Command key takes nothing here, also
    /// when AppKit sends one that nobody used on to keyDown: it can be the app's (zoom, find, copy). What the page makes of
    /// one its script tells (WebPageNews); when it tells nothing, WebConsole takes the page.
    func noted(_ event: NSEvent) {
        if guards.isMine(event) { return }
        // A scroll opens no picker, and the page may still answer the agent's click.
        let scrolls = event.type == .scrollWheel
        if scrolls { scrolled() }
        personDid(dropsNet: !scrolls)
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            held.insert(max(0, min(event.buttonNumber, 31)))
            (unusedPress, personPressed) = (.persons, now())
            pressIsKey = false
            let isFirst = takesOver()
            if event.type == .leftMouseDown { (presses, pressTakes) = (presses + 1, isFirst) }
        case .keyDown:
            if !event.isARepeat { (unusedPress, personPressed) = (.persons, now()) }
            if !event.isARepeat { pressIsKey = true }
            if !event.modifierFlags.contains(.command) { takesOver() } else { view?.guardian.block?.console()?.commandSent(at: event.timestamp) }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            held.remove(max(0, min(event.buttonNumber, 31)))
            if personPressed != nil { personPressed = now() }
        default: break
        }
        release()   // first, or it would end the person's own press
        if !scrolls { dropNet() }   // the release put it up again
    }

    /// #2975: before WebKit gets a text or an edit that no event of the view brought (WebEdits). While a key of the agent is
    /// out, an input method may still answer it, so nobody can tell whose a text is: it counts as the agent's.
    func edited() {
        if knows || guards.keyIsOut { return }
        personDid()
        takesOver()
        view?.handover.typed()   // #3262
    }

    /// #3262: nobody can say that the text that comes now is the person's.
    var isAgentsText: Bool { knows || guards.keyIsOut }

    /// #2976: an edit that no key or text of the agent can be: paste, cut, a drop, Undo, a Command key the page used.
    func surelyEdited() {
        personDid()
        takesOver()
        view?.handover.typed()
    }

    /// The edits in `body` are the agent's, or those of a key that `noted` had before. WebKit makes these calls within `body`.
    func knowingly<T>(_ body: () -> T) -> T {
        let before = knows
        knows = true
        defer { knows = before }
        return body()
    }

    /// #2966: one press, one window.
    func usesPress() -> Press? {
        defer { unusedPress = nil }
        return unusedPress
    }

    /// #3223: the same question for a file panel, which only the person opens. A script the app runs in the page counts as a
    /// press for WebKit, so an old press of the person must not stand for what an agent does: after `quiet` one may act again.
    func usesPersonsPress() -> Bool {
        let at = personPressed
        guard usesPress() == .persons, let at else { return false }
        return now() - at < Self.quiet
    }

    func composition(_ on: Bool) {
        composing = on
        personDid()
    }

    func personDid(dropsNet: Bool = true) {
        events += 1
        last = now()
        if dropsNet { dropNet() }
    }

    // MARK: the person takes the page over (#2950)

    /// On a page that is there, in a block an agent may use. True: the page was free.
    @discardableResult func takesOver() -> Bool {
        pressTakes = false
        (personWasHere, isAgents) = (true, false)
        guard let block = view?.guardian.block, block.hasPage else { return false }
        personIsIn = true
        block.personUsed()   // #3621: also on a page no agent may use yet
        return block.taking()?.take() ?? false
    }

    /// The page's script tells of each left press, in the order of the presses.
    func pressSeen() { seenPresses = min(seenPresses + 1, presses) }

    /// The press the script told of last ended as a selection. An older one lets go of nothing: a newer press is on its way.
    func pressSelected() {
        guard pressTakes, seenPresses == presses else { return }
        pressTakes = false
        view?.guardian.block?.taking()?.letGo()
    }

    /// The button of a press that may still become a selection is down: the page is taken, but nobody needs to read of it yet.
    var mayStillSelect: Bool {
        dropLetGo()
        return pressTakes && !held.isEmpty
    }

    /// The agent need not wait for the 3 s after what the person did before.
    func handedBack() { (last, pressTakes, personPressed, personIsIn, phoneUsed) = (nil, false, nil, false, nil) }

    /// A composition whose frame the page removed reports no end.
    func keyboardLeft() { composing = false }

    /// Another document is shown.
    func documentChanged() {
        documents += 1
        composing = false
        (presses, seenPresses, pressTakes) = (0, 0, false)
        (unusedPress, personPressed) = (nil, nil)   // #3686: it was meant for the page it was made on
        answered("document")
    }

    /// WebKit forgets its queue with the page process, so no event comes back.
    func processEnded() {
        crashed = true
        guards.lift()
        dropNet()
    }
}

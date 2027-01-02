import AppKit
import Network
import ProsperBlockCore
import WebKit

/// The web view of one block. It holds its delegate itself and keeps it until it is freed, also after the block is closed:
/// a WKWebView without one asks macOS to open what it cannot load in another app (WebKit, NavigationState.mm).
@MainActor package final class WebBlockView: WKWebView {
    package let guardian: WebBlockGuard
    /// #2820: the agent's hands.
    package private(set) lazy var input = WebInput(self)
    /// #3262: what of the person's hand is dropped after a window came, went or changed.
    let handover = WebHandover()
    private var standIn: WebStandInWindow?, knowsFocus = false
    /// #2981: WebKit asks `window` for the next first responder then, and AppKit raises when that is not the window which
    /// takes the keyboard away. The net stays up: the page may still answer the agent's click.
    private var isResigning = false

    /// #3260: adds no script and no handler. Those are in the controller of the configuration, which two views can share: WebBlock.init.
    init(guardian: WebBlockGuard, configuration: WKWebViewConfiguration) {
        self.guardian = guardian
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        navigationDelegate = guardian
        uiDelegate = guardian
        allowsLinkPreview = false   // a preview loads the link in a view of its own
        isInspectable = false
        _ = WebEdits.watch
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: the keyboard (#2820)

    /// The person uses the web view.
    var hasKeyboard: Bool { (super.window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

    package override var window: NSWindow? {
        guard let real = super.window else { return nil }
        return isResigning ? real : standIn ?? net ?? real
    }

    /// The window the view is in. `window` is what WebKit is told.
    package var realWindow: NSWindow? { super.window }

    // MARK: no picker for an agent (#2844)

    private var net: WebPickerNet?
    var hasNet: Bool { net != nil }

    func raiseNet(_ caught: @escaping @MainActor (String) -> Void) {
        guard let real = super.window else { return }
        if net == nil { net = WebPickerNet(over: real, caught: caught) }
    }

    func dropNet() { net = nil }

    package override func viewWillMove(toWindow new: NSWindow?) {
        if let new { net?.follow(new) }
        if let new { standIn?.follow(new) }   // #3352
        guardian.block?.files.follow(new)
        super.viewWillMove(toWindow: new)
    }

    /// Tells WebKit that it has focus while the first responder stays where it is, so the page gets focus and blur. Once,
    /// until the person used the view and left it. True: call `told()` a little later.
    func tell() -> Bool {
        guard !knowsFocus, !hasKeyboard, let real = super.window else { return false }
        let window = WebStandInWindow(for: self, in: real) { [weak self] in self?.input.took($0) }
        (standIn, knowsFocus) = (window, true)
        _ = super.becomeFirstResponder()
        window.saysKey = true
        return true
    }

    func told() { standIn = nil }

    /// #3352: the view went to another window in the middle of an action, and AppKit took the keyboard from it on the way: the
    /// page gets the focus back, or the letters that are left would go nowhere.
    package func staysFocused() {
        guard input.running, tell() else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            self?.told()
        }
    }

    /// #2846: the page's process ended and the view goes on with a new one, which knows nothing of the old one's focus.
    /// An action on the old page answers `gone`. WebKit may start its Screen Time observer again with the next page.
    func processRenewed() {
        input.processEnded()
        input = WebInput(self)
        (standIn, knowsFocus) = (nil, false)
        (observedSince, hasCommitted, isObserved) = (nil, false, false)
    }

    package override func becomeFirstResponder() -> Bool {
        standIn = nil
        return super.becomeFirstResponder()
    }

    package override func resignFirstResponder() -> Bool {
        knowsFocus = false
        input.keyboardLeft()
        isResigning = true
        defer { isResigning = false }
        return super.resignFirstResponder()
    }

    /// Set while an action ran once; not `input`, which must not be made while the view is built or freed.
    weak var guards: WebInputGuards?

    /// AppKit sets it when the view moves to another superview.
    package override var nextResponder: NSResponder? { didSet { guards?.viewMoved() } }

    /// Every load of the app carries its mark, see WebBlockGuard. #2921: and comes through here, so in the block of a sign-in one to
    /// an address outside its lists does not reach WebKit, which would open a connection before the rule list says no. nil then.
    @discardableResult package override func load(_ request: URLRequest) -> WKNavigation? {
        if let block = guardian.block, !block.allows(request.url, inMainFrame: true) {
            block.blocked(request.url)
            return nil
        }
        var marked = request
        marked.timeoutInterval = WebBlockGuard.appsTimeout
        return super.load(marked)
    }

    /// #3640: WebKit says that it loads until the load it forgot is followed by another one. This one the guard turns down, so the page stays.
    func loadsNothing() {
        guard let blank = URL(string: "about:blank") else { return }
        var marked = URLRequest(url: blank)
        marked.timeoutInterval = WebBlockGuard.appsTimeout
        super.load(marked)   // past the lists of a sign-in: nothing is connected to
    }

    // MARK: Screen Time (#2843)

    private var wasInWindow = false, hasCommitted = false, isObserved = false
    /// The latest moment at which WebKit may have started its one Screen Time observer of this view; nil: it did not.
    private var observedSince: ContinuousClock.Instant?

    /// The answer about Screen Time may still be on its way, so the view must not be let go of now. False for a view that
    /// was never in a window, which gets no observer.
    var awaitsScreenTime: Bool {
        guard wasInWindow else { return false }
        guard let observedSince else { return !hasCommitted }   // a load that runs may commit at any moment
        return WebEndedViews.now() - observedSince < WebEndedViews.time
    }

    /// WebKit starts the observer once, in a window: when it draws the first page there, which a page that hangs from its
    /// commit on puts off for as long as it hangs, or when a view with a page enters one. `surely`: this was that moment.
    private func observerStarts(surely: Bool) {
        guard hasCommitted, !isObserved, super.window != nil else { return }
        (observedSince, isObserved) = (WebEndedViews.now(), surely)
    }

    /// From the guard. A block loads http and https only.
    func pageCommitted() {
        guard !hasCommitted else { return }
        hasCommitted = true
        observerStarts(surely: false)
    }

    /// From the guard. The first drawing comes right after the load's end when the page hung until then, and not every page
    /// reports it by its color.
    func pageFinished() { observerStarts(surely: false) }

    /// #3223: another page is in front.
    package override func viewDidHide() {
        super.viewDidHide()
        guardian.block?.files.end()
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard super.window != nil else { return }
        if !wasInWindow, guardian.block?.opener != nil { handover.changes() }   // #3262: it can be seen only now
        wasInWindow = true
        observerStarts(surely: true)
    }

    /// The one public sign of the first drawing: WebKit reports this color in the same call that starts the observer, but only
    /// when the color changes, and sometimes just before the commit instead. So a page that is drawn more than 2 s after its
    /// commit and is closed at that drawing while it goes on loading may not be held. Holding every page that loads would
    /// let one that hangs go on sending.
    package override nonisolated func didChangeValue(forKey key: String) {
        super.didChangeValue(forKey: key)
        if key == "loading" || key == "URL" { MainActor.assumeIsolated { guardian.block?.viewChanged() } }
        if key == "underPageBackgroundColor" { MainActor.assumeIsolated { observerStarts(surely: true); handover.pictured() } }
    }

    package override func mouseDown(with event: NSEvent) { if drops(event) { return }; input.noted(event); super.mouseDown(with: event) }
    package override func mouseUp(with event: NSEvent) { if drops(event) { return }; input.noted(event); super.mouseUp(with: event) }
    package override func rightMouseDown(with event: NSEvent) { if drops(event) { return }; input.noted(event); super.rightMouseDown(with: event) }
    package override func rightMouseUp(with event: NSEvent) { if drops(event) { return }; input.noted(event); super.rightMouseUp(with: event) }
    package override func otherMouseDown(with event: NSEvent) { if drops(event) { return }; input.noted(event); super.otherMouseDown(with: event) }
    package override func otherMouseUp(with event: NSEvent) { if drops(event) { return }; input.noted(event); super.otherMouseUp(with: event) }
    package override func scrollWheel(with event: NSEvent) { input.noted(event); super.scrollWheel(with: event) }
    package override func mouseDragged(with event: NSEvent) { if !drops(event) { super.mouseDragged(with: event) } }
    package override func rightMouseDragged(with event: NSEvent) { if !drops(event) { super.rightMouseDragged(with: event) } }
    package override func otherMouseDragged(with event: NSEvent) { if !drops(event) { super.otherMouseDragged(with: event) } }
    package override func pressureChange(with event: NSEvent) { if !drops(event) { super.pressureChange(with: event) } }
    package override func keyDown(with event: NSEvent) { if drops(event) { return }; input.noted(event); input.knowingly { super.keyDown(with: event) } }
    package override func keyUp(with event: NSEvent) { if !drops(event) { super.keyUp(with: event) } }
    /// AppKit offers a Command key to every view of the window, so only the one with the keyboard counts it.
    package override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if hasKeyboard {
            if drops(event) { return false }   // the app's menu may still use it
            input.noted(event)
        }
        return input.knowingly { super.performKeyEquivalent(with: event) }
    }

    // MARK: a drop, Undo and Redo (#2976)

    package override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if handover.dropsDrag { return false }   // #3262
        input.surelyEdited()
        return super.performDragOperation(sender)
    }

    /// The Edit menu asks the first responder before the window, which does the work. A page that undoes something itself
    /// goes to the undo manager and never comes here.
    @objc package func undo(_ sender: Any?) { undoes(Self.undoing, sender) }
    @objc package func redo(_ sender: Any?) { undoes(Self.redoing, sender) }
    private static let undoing = #selector(undo(_:)), redoing = #selector(redo(_:))

    private func undoes(_ action: Selector, _ sender: Any?) {
        input.surelyEdited()
        _ = nextResponder?.tryToPerform(action, with: sender)
    }

    /// Whoever does it also says whether there is anything to undo, and names it in the menu.
    package override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action, action == Self.undoing || action == Self.redoing else { return super.validateUserInterfaceItem(item) }
        var next = nextResponder
        while let n = next, !n.responds(to: action) { next = n.nextResponder }
        return (next as? any NSUserInterfaceValidations)?.validateUserInterfaceItem(item) ?? false
    }
}

/// #2843: holds a view for a while after its end, so that its last release does not meet the Mac's answer about Screen Time.
///
/// WebKit gives a view in a window Screen Time observers for its first http or https page, once, whatever the public
/// configuration says (WebBlockView.awaitsScreenTime). The answer comes milliseconds later on a queue of WebKit's; the
/// view's dealloc, not its way out of the window, removes the observers on the main thread. An answer that comes after that
/// dealloc began and before the removal makes Apple's code raise an NSInternalInconsistencyException, which ends the app
/// when the release runs in a main-queue block (measured on macOS 27.2.1). A change of the Screen Time settings in the very
/// moment of a later release could still do that: no public API prevents it.
///
/// Only a view that may still wait for its answer is held. Its page's process is ended before (#2846). Where macOS lacks
/// the call for that, a page that hangs in a script goes on until its view goes, and nothing stops its requests to this Mac:
/// closed within `time` of its start, it can send for up to `time` more.
///
/// Nothing bounds the number but the time: each one was an open view until `time` ago. When the app quits they go with it.
@MainActor enum WebEndedViews {
    /// The answers took 1 to 30 ms. A page that commits just as it is ended gets its observers a little after the end.
    /// Both the age from which a view need not wait and the wait.
    static let time: Duration = .seconds(2)
    private(set) static var all: [WKWebView] = []
    /// The tests make a view older here.
    static var now: @MainActor () -> ContinuousClock.Instant = { .now }
    /// The tests hold a view longer, or let it go, here.
    static var wait: @MainActor () async -> Void = { try? await Task.sleep(for: time) }

    /// The caller ended the page before.
    static func hold(_ view: WKWebView) {
        if has(view) { return }
        all.append(view)
        let id = ObjectIdentifier(view)   // the task must not hold the view: it could let go of it on another thread
        Task {
            await wait()
            all.removeAll { ObjectIdentifier($0) == id }
        }
    }

    static func has(_ view: WKWebView) -> Bool { all.contains { $0 === view } }

    /// WebKit's own, not public. The shorter `_killWebContentProcess` ends nothing on macOS 27.2.1 and even keeps the process
    /// of a calm page. The tests name one that is missing here.
    static var endCall = "_killWebContentProcessAndResetState"

    /// Ends the web content process of this view, and of no other: every block has a store of its own, so WebKit never puts
    /// two of them in one process. A page that hangs otherwise runs on, up to a whole core, until the app quits, also when
    /// its view is gone, and no public call ends it (#2846). The view stays and can load again: WebKit tells its delegate of the end.
    /// False: this macOS lacks the call.
    ///
    /// Today every frame is in the page's process, also one of another site; if a later macOS gives frames their own, measure
    /// again (#2855).
    ///
    /// Not reached: a page that hangs while it is left (in `pagehide`) when the next page got a process of its own. The old one
    /// uses up to a core until WebKit's own limit ends it, 10 to 11 s after the move (32 of 32 on macOS 27.2.1), or at once
    /// when the view goes. This call cannot end it sooner: before the commit it ends the new load too, in `didCommit` it
    /// crashes the app, and after that it ends the page on screen. Dropping all kept pages of the store ends it (public,
    /// 4 of 4), but nothing public tells a page that hangs from an honest one, which would lose its kept state for Back.
    static func endProcess(of view: WKWebView) -> Bool {
        let call = NSSelectorFromString(endCall)
        guard view.responds(to: call) else { return false }
        _ = view.perform(call)
        return true
    }

    /// A view somebody still holds runs no page. Without the call the empty page takes its place, which a page that hangs
    /// never lets in; with it nothing is loaded, because a load starts a new process.
    static func endPage(_ view: WKWebView) {
        if !endProcess(of: view) { view.loadHTMLString("", baseURL: nil) }
    }
}

/// #2793: one open block: a view, its store and the state the pane shows. Its kind and `isStrict` never change.
@MainActor package final class WebBlock {
    package let kind: WebBlockKind
    package let isStrict: Bool
    package let view: WebBlockView
    package private(set) var crashed = false {
        // #3253: in a turn of its own, as the block may be closed then.
        didSet {
            if crashed, let passkeys { Task { passkeys.pageCrashed() } }
            turned()
        }
    }
    /// #2847: what its requests go through; nil with a proxy of a test. `refusedBefore`: its count at the last start of a load.
    let port: WebProxyPort?
    private var refusedBefore = 0
    var isIncomplete: Bool { (port?.refused ?? 0) > refusedBefore }
    package private(set) var blockedHost: String?
    /// #3223: the question of an upload field.
    let files = WebFilePanel()
    /// #2966: why the newest window the page wanted was not opened, for the answer of the agent's click; every command empties it.
    var refusedWindow: String?
    /// The page on screen, as of its commit. view.url will not do: during a load it is the address being asked for, and a
    /// server that never answers leaves the old page up under it.
    private var committed: URL? {
        didSet {
            foundHere.moved(to: committed.flatMap(WebAgentHosts.host(of:)))
            turned()
        }
    }
    /// #3622: the sign-in hosts that are on no list.
    let found = WebFoundSignIns()
    /// #3516: told when the page on screen came, went or crashed. From WebBlocks.
    var turned: @MainActor () -> Void = {}
    /// #2836: the page that was on screen when the process or the proxy ended.
    private(set) var last: URL?

    /// #3252: only in a block made for a sign-in.
    let passkeys: WebPasskeys?

    /// Told nil only with `answersAtStart`: what was asked for has started, or the page crashed.
    private var pending: (@MainActor (WebOpenState?) -> Void)?
    /// #2858: the person's reload is answered at its start, everything else at its end.
    private var answersAtStart = false
    private var timeout: Task<Void, Never>?
    /// The tests let the limit of a load or a reload pass here.
    var sleeps: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// What `load` or `reload` asked for, and the newest one that started since: a page may move on before its first load ends.
    private(set) var asked: WKNavigation?
    private var newest: WKNavigation?
    /// From `load` or `reload` until that starts, fails or is refused, also after a stop. view.url is already its address then, also when another
    /// page commits.
    private(set) var isAsking = false
    /// #2854: set when a fragment of the page on screen is asked for: that page. `partMayStart`: the guard let a move to a
    /// fragment go on, the app's or the page's own, so the next start is that of its load (`loadsPartsAnew`).
    private var asksPart: Substring?, partMayStart = false
    /// #3356: what the app asks for (nil: the page on screen again, #3371), and whether the guard was asked about it. A move of the page to a fragment that comes to
    /// the guard after that, while no start has come, took the place of the load in WebKit, which says no word of it: `isLost`.
    private var request: URLRequest?, wasPassed = false, isLost = false
    /// The page on screen when `load` asked for another one, until that one commits. A load that ends with this page on screen is
    /// one of the page itself, whatever WebKit said of it before, so it does not answer the open (`isStillOld`).
    private var leaves: Substring?
    /// The request was sent a second time; there is no third.
    private(set) var isRepeat = false
    /// The load of the page that came after its move and before the repeat (`loadsPartsAnew`): its end lets the repeat go, or the
    /// end of the wait for it (`waits(for:)`).
    private var ahead: WKNavigation?
    /// When the limit of the load that runs is over.
    private var limitAt = ContinuousClock.now
    /// A lost load was stopped: a start that comes until then all the same is stopped too.
    private var stopsUntil: ContinuousClock.Instant?
    /// #3624: the load the person stopped (or the app gave up). It may start long after `stopsUntil`, and it is stopped whenever that is.
    /// Known by itself, because the same address may be asked for again at once. Until the next ask or step, or the end of the page.
    private(set) var halted: WKNavigation?
    /// #2856: the load is stopped as soon as it starts.
    private(set) var isStopping = false
    /// #2858: the person's reload or an agent's (#2958), until it starts, is refused or is given up, also after a stop.
    private(set) var reloading: WKNavigation?
    /// #2858: the person's step back or forward, from the call until any start of the main frame. A step within the page has no
    /// start, so it stays here until the next one; every load has its start before a redirect or a step of its page.
    private var step: WKNavigation?
    /// #3653: that step was made a second time; there is no third.
    private var stepIsRepeat = false
    /// #3665: the page of a step that the page on screen ended twice, until the guard turns the step to it down (`turnsBack`).
    private var given: URL?
    /// #2858: the guard let `step` go on and it has not started: the moment in which WebKit loses a stop. A redirect of the step
    /// asks the guard too, after the start, and a step of the page itself does; neither is waited for.
    private(set) var isStepping = false
    /// #2858: a step back or forward was refused, because it would have sent a form again. Until the next load.
    private(set) var stepWouldResend = false
    /// A page committed while `isAsking`: its address is known once that load has failed.
    private var isUnnamed = false
    /// #2950: whether the person took the page over; nil: no agent may use the block. From WebBlocks.
    var taking: @MainActor () -> BlockTaking? = { nil }
    /// #2968: where the lines of its page go. From WebBlocks.
    var console: @MainActor () -> WebConsole? = { nil }
    /// #3224: what its page asked for and did not get; nil: a page of another site is there. From WebBlocks.
    var noted: @MainActor (WebNotice?) -> Void = { _ in }
    /// #3224: the newest load of the main frame was a file.
    private var wasDownload = false
    /// Nothing of the load `load` asked for is on screen yet.
    private var awaitsCommit = false
    /// #2950: an open runs that will take the page on screen away.
    var isLeaving: Bool { hasPage && (question != nil || pending != nil && awaitsCommit) }
    /// #2966: a load, reload or step of the person or of an agent is on its way: no window of the page takes its place.
    var isMoving: Bool { isLeaving || isStopping || reloading != nil || isStepping }

    /// #2921: the hosts of a sign-in; nil: any other block, which goes everywhere on the internet, or everywhere on this Mac. They are
    /// here, not in the commands, so they hold for the person's own ways too: the address line, Back and the page's links.
    let hosts: WebHostLists?

    /// #3355: told of each page of a sign-in that came (false) and that has loaded (true). From WebBlocks.
    var paged: @MainActor (_ isDone: Bool) -> Void = { _ in }
    /// #3355: the page on screen may hold a living frame of a host the landing shuts. Such a frame would stay, so no landing begins there.
    private var hasOutsideFrame = false
    /// #3621: the person signed in here, set by `personSignsIn` alone; and a frame of a host that is never for agents came in this view. Both stay
    /// until the block goes, as its store does and as a page from the history can bring such a frame again.
    var personSignedIn = false, hasNeverFrame = false
    /// #3267: the sign-ins of its page at other sites; nil in the block of a sign-in, which has its own clean-up.
    let visits: WebVisits?
    /// #3261: the window its page opened, at most one. Ended by `closesWindow` alone. In the block of a window: the opener, and its host then.
    var window: WebBlock?
    private(set) weak var opener: WebBlock?
    /// #3263: of a window, for agents; nil: no command knows it. `namesWindow` gives the id, from WebBlocks.
    var name: WebWindowName?
    var namesWindow: @MainActor () -> String? = { nil }
    let openersHost: String?
    /// #3708: of a window: who wanted it. Set by `opensWindow` alone.
    package internal(set) var wanted: WebWindowWish?
    /// The main frame goes back or forward: a page WebKit kept comes with its frames, and the guard is not asked about these.
    private var comesBack = false
    /// #3355: the landing is through, or this view was made after it.
    private var isThrough: Bool
    /// #3355: removes what the sign-in hosts left and reads it back. The tests hold it, or make it fail, here.
    var empties: @MainActor (WebHostLists, WKWebsiteDataStore) async -> Bool = { await $0.empties($1) }

    convenience init(hosts: WebHostLists, rules: WKContentRuleList, proxy: WebBlockProxy, port: WebProxyPort?) {
        self.init(kind: .internet, rules: rules, proxy: proxy, port: port, strict: hosts.target.strict, signIn: hosts.start.signIn, hosts: hosts)
    }

    package init(kind: WebBlockKind, rules: WKContentRuleList, proxy: WebBlockProxy, port: WebProxyPort? = nil, strict: Bool = false,
                 signIn: WebSignIn? = nil, hosts: WebHostLists? = nil) {
        (self.kind, self.port, isStrict, self.hosts, openersHost) = (kind, port, strict, hosts, nil)
        isThrough = hosts?.hasLanded == true
        let guardian = WebBlockGuard(kind: kind)
        // Everything a page runs or tells is added here, once for the controller (#3260): WebKit runs a script that is in it twice two
        // times, and ends the app at a second handler of the same name. The order counts: WebMissingNews uses what WebPageNews.script has.
        let configuration = Self.configuration(rules: rules, proxy: proxy, strict: strict)
        let news = WebPageNews.hears(configuration.userContentController)
        view = WebBlockView(guardian: guardian, configuration: configuration)
        visits = hosts == nil ? WebVisits(configuration.websiteDataStore) : nil
        passkeys = signIn.map { [view] in WebPasskeys($0, in: view) }
        if signIn == nil { view.configuration.userContentController.addUserScript(WebNoPasskeyScript.userScript()) }   // #3350
        if let hosts {   // #3591
            WebMissingNews.hears(view.configuration.userContentController, for: hosts)
            port?.onMissing { [weak hosts] name in Task { @MainActor in hosts?.misses(name, .connection) } }
        }
        guardian.block = self
        news.block = self
        WebSecretNews.hears(view.configuration.userContentController, for: self)   // #3622
    }

    /// #3261: the block of a window (WebWindow). WebKit ends the app when its view has another configuration than the one handed in, and everything
    /// the opener added is in that one: nothing is added again. Store, process and port are the opener's.
    init(windowOf opener: WebBlock, _ configuration: WKWebViewConfiguration) {
        (kind, port, isStrict, hosts, passkeys, isThrough) = (opener.kind, nil, opener.isStrict, nil, nil, false)
        (self.opener, openersHost) = (opener, opener.committed.flatMap(WebAddress.host(of:)))
        visits = opener.visits.map { WebVisits(windowOf: $0, from: opener.committed) }
        let guardian = WebBlockGuard(kind: opener.kind, isWindows: true), lines = WebConsole()
        view = WebBlockView(guardian: guardian, configuration: configuration)
        (lines.view, lines.isFree) = ({ [weak view] in view }, { [weak self] in self?.isAgentsNow == true })
        console = { lines }
        taking = { [weak opener] in opener?.taking() }   // who has the page has its window
        guardian.block = self
        view.handover.changes()   // #3262
    }

    package static func configuration(rules: WKContentRuleList, proxy: WebBlockProxy, strict: Bool) -> WKWebViewConfiguration {
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [proxy.configuration]
        let c = WKWebViewConfiguration()
        c.websiteDataStore = store
        c.userContentController.add(rules)
        c.userContentController.addUserScript(WebPageScript.userScript())
        // Only ever turned on: it is on already when the person has Lockdown Mode on for the whole Mac.
        if strict { c.defaultWebpagePreferences.isLockdownModeEnabled = true }
        c.allowsAirPlayForMediaPlayback = false
        c.mediaTypesRequiringUserActionForPlayback = .audio
        c.preferences.isElementFullscreenEnabled = false
        // On by default on macOS: a frame could then click its own _blank or _top link, unasked, and move the whole block.
        // A frame can still move the whole block with `top.location = …`, as in every browser: refusing that would break
        // sign-in frames, and the policy call does not say whether there was a click (measured by QA).
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        // The first load runs before a pane shows the view; the default would stop a page that is in no window.
        c.preferences.inactiveSchedulingPolicy = .throttle
        return c
    }

    /// Loads `url` and answers after that load, or after `limit`.
    package func load(_ url: URL, within limit: Duration) async -> WebOpenState {
        let old = shown.map(Self.page), before = url.fragment == nil ? nil : old
        return await ends(within: limit) {
            isAsking = true
            asks(URLRequest(url: url))
            asked = view.load(URLRequest(url: url))
            // WebKit's spelling of the address, not the caller's: a slash after the host, small letters, no port 80.
            asksPart = view.url.map(Self.page) == before ? before : nil
            leaves = view.url.map(Self.page) == old ? nil : old
            if asked == nil { isAsking = false; settle(.failed(blockedHost.map { "blocked \($0)" } ?? "the page could not be loaded")) }
        } ?? .loaded
    }

    // MARK: the hosts of a sign-in (#2921)

    func allows(_ url: URL?, inMainFrame: Bool) -> Bool { hosts?.allows(url, inMainFrame: inMainFrame) ?? true }

    /// #3355: the host of the page on screen when the sign-in may land there: a site, and nothing of a sign-in host lives in the page.
    var landingHost: String? { isOnSite && !hasOutsideFrame ? committed.flatMap(WebAddress.host(of:)) : nil }
    private var isOnSite: Bool { committed.flatMap(WebAddress.host(of:)).map { hosts?.target.sites.contains($0) == true } == true }

    /// The first step of the landing, in the turn that finds the page on a site, so that no frame of a sign-in host comes in any more: the
    /// guard and the rule list. False with nothing changed: the page is not on a site, or the block is gone.
    func shuts() -> Bool {
        guard let hosts, let rules = hosts.rules, !crashed, view.guardian.block != nil, hosts.hasLanded || isOnSite else { return false }
        if hosts.hasLanded { return true }
        hosts.lands()
        view.configuration.userContentController.add(rules.after)
        view.configuration.userContentController.remove(rules.until)
        return true
    }

    /// THE LANDING: from now on the sign-in hosts are shut, and what they left in the block is removed. Before the state turns
    /// (WebSignIns.arrived). False, and the sign-in must end: the block is gone, another page came, or something was still there.
    ///
    /// In this order, or a request on its way could leave a cookie after they were removed: `shuts`, then the port, which cuts the
    /// tunnels, and only when that is done the cookies and the storage.
    func lands() async -> Bool {
        guard let hosts, shuts() else { return false }
        await port?.narrow(to: hosts.names)
        let isEmpty = await empties(hosts, view.configuration.websiteDataStore)
        // G2 of #2921: the answer of another page may have been let in just before.
        guard isEmpty, !crashed, view.guardian.block != nil, isOnSite else { return false }
        isThrough = true
        return true
    }

    /// #3464: only a living frame of a sign-in host, or one the page may have brought from the history, keeps the landing away.
    var staysFramed: Bool { isOnSite && hasOutsideFrame }
    private static let anewTime: Duration = .seconds(30)
    /// #3464: loads that page anew behind the narrow walls, where the frame does not come again; the landing begins when it commits (`paged`).
    /// By its plain address and not by `reload`: that is always a GET, so a page that is the answer to a form sends nothing again. Without
    /// the fragment, or it would only be a move within the page.
    func loadsAnew() async {
        guard staysFramed, let url = shown.flatMap({ URL(string: String(Self.page($0))) }), shuts() else { return }
        _ = await load(url, within: Self.anewTime)
    }

    static let outsideCame = WebOpenState.failed("a page outside this sign-in came")
    /// G2 of #2921: such a page is on screen after the landing. Shut at once and ended in the next turn: WebKit takes no end of the process
    /// within its own news of a page.
    private func endsOutside() -> Bool {
        guard isThrough, let hosts else { return false }
        let pages = [committed, view.backForwardList.currentItem?.url].compactMap { $0 }
        if pages.allSatisfy({ hosts.allows($0, inMainFrame: true) }) { return false }
        (committed, crashed) = (nil, true)
        closesPort()
        Task { if view.guardian.block != nil { proxyDied(Self.outsideCame) } }
        return true
    }

    /// The guard let a move go on (#3355). False: it must not, for the login of a sign-in that is on its way (#3675).
    /// `isMove`: nothing the guard can tell by now keeps the page from going there.
    func passes(_ url: URL?, inMainFrame: Bool, _ type: WKNavigationType, isPost: Bool, isMove: Bool) -> Bool {
        if inMainFrame { comesBack = type == .backForward } else if hosts?.shutsLater(url) == true { hasOutsideFrame = true }
        if !inMainFrame, WebAgentHosts.kind(of: url) == .never { hasNeverFrame = true }
        // #3261: the window ends before the page is asked for, so that the page waits for the removal. #3689: not for a move that stays out.
        return !inMainFrame || visits?.goes(from: committed, to: url, inHistory: type == .backForward, isPost: isPost, isThere: view.url == url,
                                             byOpener: type != .backForward && view.handover.isOpeners,
                                             isAllowed: foundHere.isAllowed(shownHost ?? opener?.shownHost), leaves: {
            if isMove, visits?.isBarred(url) != true { moves(to: url, isThere: false) }
        }) != false
    }

    /// The guard refused a move of the main frame by the lists. Of a reload and a step WebKit tells no start and no failure.
    func neverMoves(_ type: WKNavigationType) {
        if type == .backForward { (step, isStepping) = (nil, false) }
        guard type == .reload, reloading != nil else { return }
        (isAsking, isStopping, reloading) = (false, false, nil)
        settle(.refused("blocked \(WebHostLists.outside)"))
    }

    /// #3629: what the host keeps of the person could not be removed, so the guard refused the move. `mine`: the load of the app it was, if one.
    func staysOut(of url: URL?, _ type: WKNavigationType, asked mine: WKNavigation?) {
        blocked(url)
        if type == .backForward { (step, isStepping) = (nil, false) }
        guard let mine, mine === asked else { return }
        (isAsking, isStopping, reloading) = (false, false, nil)
        settle(.failed("blocked \(blockedHost ?? "")"))
    }

    /// The nearest step of the history with this address; nil: a redirect of one. While the guard is asked about a step, WebKit's list already
    /// stands on it.
    func item(at url: URL) -> WKBackForwardListItem? {
        let list = view.backForwardList
        if let now = list.currentItem, now.url == url { return now }
        return list.backList.last { $0.url == url } ?? list.forwardList.first { $0.url == url }
    }

    /// #3629: a step to a page while something is removed, or before it is. The pages WebKit keeps go with it, and the step may have begun from
    /// one of these. So the guard ended that step, and the same one is made once all is removed.
    func stepsAnew(to item: WKBackForwardListItem, _ url: URL) {
        (step, isStepping) = (nil, false)
        visits?.lets(url, refused: { [weak self] in self?.staysOut(of: url, .backForward, asked: nil) }) { [weak self] in
            // Not when anything else moved the page in that time.
            guard let self, view.guardian.block != nil, !crashed, visits?.trail == url else { return }
            let again = view.go(to: item)
            takes(step: again)
            if again != nil { visits?.made = url }
        }
    }

    /// The way out of a block. A sign-in's tunnels go with it.
    func closesPort() { if hosts == nil { port?.close() } else { port?.cut() } }

    /// What `load`, `reload`, `replaced` or the repeat asks for; nothing is known of its way yet.
    private func asks(_ new: URLRequest?, again: Bool = false) {
        (request, isRepeat, wasPassed, isLost, ahead) = (new, again, false, false, nil)
        halted = nil
        (asksPart, partMayStart) = (nil, false)
        if !again { leaves = nil }
        if let new { visits?.loads(new.url, from: committed) }   // #3267
    }

    /// #3356: the page took the place of the load the app asked for. Where the page may be loaded anew after its move, that start
    /// is waited for; elsewhere none comes, and the short wait lets a page that moves a few times in a row come to rest.
    private func loses() {
        if isStopping { return endsLost() }
        guard !isLost else { return }
        isLost = true
        let mine = asked, wait = kind != .local && committed?.scheme == "http" ? Self.startTime : .milliseconds(100)
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            if let self, isAsking, isLost, asked === mine { asksAgain() }
        }
    }

    static let keptMoving = WebOpenState.failed("the page kept moving within itself, so the address was not loaded")
    /// Once: a page that moves without end would take every load.
    private func asksAgain() {
        guard view.guardian.block != nil, !crashed else { return }
        guard !isRepeat else {
            endsLost()
            return settle(Self.keptMoving)
        }
        guard let request else { return asksReload(again: true) }
        blockedHost = nil   // #3383: of the old page
        asks(request, again: true)
        goes(view.load(request))
    }

    /// #3383: the longest wait for the end of `ahead`, whose page goes away with the repeat anyway.
    private static let aheadTime: Duration = .seconds(3)
    /// At least half of the time that is left stays for the repeat.
    private func waits(for navigation: WKNavigation?) {
        ahead = navigation
        guard navigation != nil, pending != nil else { return }
        let wait = min(Self.aheadTime, (limitAt - ContinuousClock.now) / 2)
        Task { [weak self, sleeps] in
            await sleeps(wait)
            self?.endsAhead(navigation)
        }
    }

    /// `ahead` came to its end, failed (#3383) or took too long, and somebody still waits for what was asked for: the repeat goes.
    @discardableResult private func endsAhead(_ navigation: WKNavigation?) -> Bool {
        guard let ahead, navigation === ahead, newest === ahead, pending != nil else { return false }
        asksAgain()
        return true
    }

    private func goes(_ navigation: WKNavigation?) {
        asked = navigation
        isAsking = asked != nil
        if newest != nil { newest = asked }
        if asked == nil { settle(.failed("the page could not be loaded")) }
    }

    /// Nothing is on its way any more, so nothing is waited for.
    private func endsLost() {
        (isAsking, isStopping, isLost, wasPassed, reloading) = (false, false, false, false, nil)
        stopsUntil = ContinuousClock.now + Self.startTime
        halted = asked
        view.stopLoading()
    }

    /// #3640: something else takes the place of the load that is stopped at its start. The stop is for that load alone, whenever it starts.
    private func leavesStop() {
        guard isStopping else { return }
        halted = isAsking || reloading != nil ? asked : step
        (isAsking, isStopping, isStepping, reloading, step) = (false, false, false, nil, nil)
    }

    /// #3640: the guard turned down a move of the page (a download, another kind of address). WebKit forgets a load that had not started for it.
    func pageStays(isDownload: Bool) {
        guard isStopping || halted != nil && (newest == nil || newest === halted) else { return isDownload ? goesAgain() : () }
        leavesStop()
        if view.isLoading { view.loadsNothing() }
    }

    /// #3653: a download, and nobody pressed Stop. WebKit forgets a load, reload or step the guard had let go on and that had not started,
    /// tells nothing of it and says for good that it loads. So it is asked for once more; when the page ends that one too, nothing loads.
    /// Not for an address that is refused: that is the answer to the open it ends (`limitIsOver`).
    private func goesAgain() {
        if isAsking, wasPassed {
            let part = asksPart
            asksAgain()
            if isAsking { asksPart = part }   // a move within the page has no start the second time either
        } else if isStepping {
            // WebKit's list stands at the page of the step by now, so the same step once more would go one page too far.
            let page = view.backForwardList.currentItem, isOver = stepIsRepeat, again = page.flatMap { view.go(to: $0) }
            (step, isStepping, stepIsRepeat) = (isOver ? nil : again, false, !isOver && page != nil)
            if isOver, again != nil { return given = page?.url }
        } else { return }
        if !isAsking, step == nil, view.isLoading { view.loadsNothing() }
    }

    /// #3665: WebKit's list stands at the page of a step it forgot, and only the guard's no to a step sets it back to the page on screen. So that
    /// step is asked for a last time and turned down: nothing is loaded.
    func turnsBack(_ url: URL?) -> Bool {
        defer { given = nil }
        return given != nil && given == url
    }

    private func isHalted(_ navigation: WKNavigation?) -> Bool { navigation != nil && navigation === halted }
    /// An answer of a server now is one to the halted load: it started, and nothing has since.
    var repliesToHalted: Bool { isHalted(newest) }

    /// Begins a load of the app and answers after its end, or after `limit`. `atStart`: after its start, with nil.
    private func ends(within limit: Duration, atStart: Bool = false, _ begin: () -> Void) async -> WebOpenState? {
        settle(.failed("the block was closed, or opened again"))   // #3371: an older one that still waits
        return await withCheckedContinuation { answer in
            pending = { answer.resume(returning: $0) }
            limitAt = ContinuousClock.now + limit
            timeout = Task { [weak self, sleeps] in
                await sleeps(limit)
                if !Task.isCancelled { self?.limitIsOver() }
            }
            (answersAtStart, reloading) = (atStart, nil)
            (newest, blockedHost) = (nil, nil)
            (step, isStepping, stepWouldResend) = (nil, false, false)
            (isStopping, awaitsCommit) = (false, true)
            stopsUntil = nil
            port?.forgets()   // #3224
            begin()
        }
    }

    /// #2854, measured in a plain web view too: on an http page that is not on this Mac a move to a fragment can be made within the
    /// page and then the page is loaded anew. Until macOS 27.2 after every such move, by the app, a link, a script or the history;
    /// on 27.3.1 (#3356) after one of the app, and after one of the page that took the place of a load of the app the guard had let go
    /// on, else the page stays. That load has a WKNavigation of its own and the guard is not asked again. An https page and one of this Mac stay. Between the move and the load WebKit
    /// says nothing of what comes, so only the address tells whether to wait for a start. Whether it comes, WebKit says.
    private var loadsPartsAnew: Bool { kind != .local && view.url?.scheme == "http" }
    /// The longest wait for that start (it came up to 0.4 s after the move on macOS 27.3.1). A move that is not followed by a load
    /// costs an open this much.
    private static let startTime: Duration = .seconds(1)

    /// From the view, when its address or `isLoading` changed. After a move within the page `isLoading` is false without a start.
    func viewChanged() {
        guard isAsking, let asksPart, !view.isLoading, view.url.map(Self.page) == asksPart else { return }
        guard loadsPartsAnew else { return stayed() }
        let mine = asked
        Task { [weak self] in
            try? await Task.sleep(for: Self.startTime)
            if let self, isAsking, asked === mine, !view.isLoading { stayed() }
        }
    }

    /// The guard let the app's load go on.
    func takesPart() { (partMayStart, wasPassed) = (asksPart != nil, true) }

    private func stayed() {
        neverStarts()
        settle(.loaded)
    }

    /// A page that never ends its own load still says it loads after a move within it, and it may stay. One that hangs never
    /// asked the guard for the move. When a refused move of the page ended the app's load, WebKit tells of neither.
    private func limitIsOver() {
        if reloading != nil { endsLost() }   // #3371: the person's page stays, and nothing loads it later
        if isAsking, asksPart != nil, partMayStart { return stayed() }
        if isAsking, let blockedHost { return settle(.failed("blocked \(blockedHost)")) }
        settle(.failed("the page did not load in time"))
    }

    /// #2858: loads the page on screen again. For the person nil once that, or what took its place, has started; `toEnd`, for an
    /// agent (#2958): the answer waits as for `load`. `refused` when it would send a form again. #3371: a lost one is asked for
    /// once more, as a load is, and `limit` holds for both.
    func reload(within limit: Duration = .seconds(20), toEnd: Bool = false) async -> WebOpenState? {
        await ends(within: limit, atStart: !toEnd) { asksReload() }
    }

    private func asksReload(again: Bool = false) {
        asks(nil, again: again)
        reloading = view.reload()
        goes(reloading)
    }

    /// #2858: the person steps back or forward.
    func takes(step navigation: WKNavigation?) {
        (step, stepIsRepeat, given) = (navigation, false, nil)
        if navigation != nil { halted = nil }
    }

    /// #2858: the guard lets a step back or forward go on, or a redirect of one.
    func steps() { (isStepping, stepWouldResend) = (step != nil, false) }

    static let resends = "this page is the answer to a form, and loading it again would send the form again"
    /// #2858: the guard refused to send a form again; WebKit tells of no start.
    func wouldResend() {
        let isReload = reloading != nil
        (isStopping, step, isStepping, stepWouldResend) = (false, nil, false, !isReload)
        if isReload { (isAsking, reloading) = (false, nil) }
        if isReload { settle(.refused(Self.resends)) }   // #2958
    }

    /// Scheme, host and port of the page on screen; empty before the first commit and after a crash or a close.
    package var address: String { WebAddress.origin(committed) }
    var hasPage: Bool { committed != nil || isUnnamed }

    static let file = WebOpenState.failed("blocked a download")
    /// #3665: the address that ended with `state` is a file, and a page is on screen: it stays, as after a download the page asked for.
    func staysOver(_ state: WebOpenState) -> Bool { state == Self.file && hasPage }

    /// A fragment or pushState move commits nothing and only changes view.url, within the origin. With no load running
    /// view.url is the page on screen, so it is taken from there.
    var shown: URL? {
        guard committed != nil, !view.isLoading, let now = view.url, WebAddress.origin(now) == address else { return committed }
        return now
    }

    private static func page(_ url: URL) -> Substring { url.absoluteString.prefix { $0 != "#" } }

    /// Answers the running load; a second answer has nobody to go to.
    private func settle(_ state: WebOpenState?) {
        timeout?.cancel()
        timeout = nil
        let answer = pending
        pending = nil
        answer?(state)
    }

    /// #2836: the person ends the load; the page on screen stays.
    static let stopped = WebOpenState.failed("the person stopped it")
    /// #2856: WebKit loses a stopLoading between the guard's yes and the start of an internet load: that load then neither
    /// starts nor fails, and isLoading stays true until another load. So a load that has not started is stopped at its start;
    /// its request may still go out. `followed`: another load comes at once, which clears that state, and nothing may be
    /// left to stop it.
    func stop(followed: Bool = false) {
        passkeys?.end(.stopped)
        visits?.moveEnds()
        answer(false)
        settle(Self.stopped)
        let own = reloading
        reloading = nil
        if isAsking, isLost, !followed { return endsLost() }
        if isAsking || own != nil || isStepping, !followed {
            reloading = own
            isStopping = true
            // A move within a page that still loads: no start comes, the stop ends the page's own load (`viewChanged`).
            if isAsking, asksPart != nil { view.stopLoading() }
            return
        }
        (isAsking, isStopping, isStepping) = (false, false, false)
        (isLost, wasPassed) = (false, false)
        if awaitsCommit, !followed { halted = newest }   // it started, and WebKit may lose this stop too
        view.stopLoading()
    }

    package func close() {
        end(.failed("the block was closed, or opened again"))
        view.removeFromSuperview()
        if view.awaitsScreenTime { WebEndedViews.hold(view) }
    }

    static let proxyEnded = WebOpenState.failed("the proxy ended")
    /// #2847: only the port of this block.
    static let portEnded = WebOpenState.failed("the page's port at the proxy ended")
    /// Once `crashed`: why.
    private(set) var whyOver = WebBlock.proxyEnded
    /// #2832: ends the page and its process, but the block stays as a crashed one, in its view.
    func proxyDied(_ why: WebOpenState = WebBlock.proxyEnded) {
        view.input.processEnded()
        whyOver = why
        end(why)
        crashed = true
    }

    /// An open that has loaded nothing yet: it asks the page, or waits for the end of its process.
    var isBefore: Bool { question != nil || renewal != nil }

    /// Set while `answers` waits; one open at a time asks.
    private(set) var question: CheckedContinuation<Bool, Never>?

    private func answer(_ yes: Bool) {
        question?.resume(returning: yes)
        question = nil
    }

    /// Whether the page takes a question of the app within `limit`; one that hangs does not, and would not take a load (#2846).
    /// The end of the block answers too.
    func answers(within limit: Duration) async -> Bool {
        let clock = Task { [weak self] in
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { self?.answer(false) }
        }
        defer { clock.cancel() }
        return await withCheckedContinuation {
            question = $0
            // An error is an answer: a page that may run no script gives one.
            view.evaluateJavaScript("0", in: nil, in: WebPageNews.world) { [weak self] _ in self?.answer(true) }
        }
    }

    /// Set while `renews` waits.
    private(set) var renewal: CheckedContinuation<Bool, Never>?

    private func renewed(_ yes: Bool) {
        let waiting = renewal
        renewal = nil
        waiting?.resume(returning: yes)
    }

    /// Ends the process of a page that hangs, so that the view takes a load again (#2846). The sign-ins stay: they are in the
    /// store. False: this macOS lacks the call, or WebKit did not tell the end within `limit`.
    func renews(within limit: Duration = .seconds(5)) async -> Bool {
        closesWindow(.lost)   // #3261: it is in that process too
        let clock = Task { [weak self] in
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { self?.renewed(false) }
        }
        defer { clock.cancel() }
        renewed(false)   // an older open that gave way
        return await withCheckedContinuation {
            renewal = $0
            if !WebEndedViews.endProcess(of: view) { renewed(false) }
        }
    }

    /// Ends the page and its process. The rule list and the guard, closed from here on, stay on the view: messages of the
    /// page may be on their way, without the call to end the process the page runs on, and something may still hold the view.
    /// For what WebKit sends without the page the store has no way out to the internet: the proxy's port may belong to
    /// another program soon.
    private func end(_ state: WebOpenState) {
        closesWindow(.withOpener)
        files.end()
        passkeys?.end(.left)
        view.guardian.block = nil
        console()?.ended()
        view.input.dropNet()
        halted = nil
        (step, isStepping) = (nil, false)
        last = shown ?? last
        committed = nil
        view.configuration.websiteDataStore.proxyConfigurations = [WebBlockProxy.nowhere]
        settle(state)
        reloading = nil
        answer(true)
        renewed(false)
        view.stopLoading()
        WebEndedViews.endPage(view)
        closesPort()   // last: nothing of the page asks there any more
        // #3261: WebKit keeps a controller for as long as it has a handler, and that what the handlers hold. A window's view uses it too, but that is over.
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    /// #3261: as `end`, without all that is the opener's. From `closesWindow` alone.
    func endsAsWindow() {
        files.end()
        view.guardian.block = nil
        console()?.ended()
        view.input.dropNet()
        committed = nil
    }

    // MARK: from the guard

    /// #3224: a page or an answer wanted a file. `how`: the answer to a move of the main frame ends that move.
    func downloads(_ url: URL?, _ how: WebConsole.Download) {
        if how == .answer { wasDownload = true }
        noted(.download)
        console()?.downloads(url, how)
    }

    /// #3674: the loads whose start was told, and the newest one whose start was taken from its commit.
    private let told = NSHashTable<WKNavigation>.weakObjects()
    private var unsaid: WKNavigation?

    /// #3674: on a busy Mac WebKit now and then shows a page whose start it never told, so a failure may come without one too. What the app asked
    /// for, or the step, has started all the same: else its page would count as an older one, and nothing would end the asking. An older page
    /// stays one, and an older load ends no step on its way.
    private func startsUnsaid(_ navigation: WKNavigation?) {
        guard let navigation, navigation === asked || !isAsking && navigation === step, !isStepping || navigation === step, !told.contains(navigation) else { return }
        started(navigation)
        unsaid = navigation
    }

    func started(_ navigation: WKNavigation?) {
        if let navigation {
            guard navigation !== unsaid else { return }   // told after its page came
            told.add(navigation)
        }
        view.handover.started(navigation)   // #3262
        wasDownload = false
        console()?.moveStarts()
        visits?.starts()
        refusedBefore = port?.refused ?? 0
        let isPart = isAsking && partMayStart
        partMayStart = false
        // Once the guard let the reload go on, any start is its own or that of what took its place.
        let isReload = reloading != nil && (wasPassed || navigation === reloading)
        // Not asking any more: the page's own move took the place of the app's load, and its end answers (`pageMoves`).
        if newest != nil || navigation === asked || isReload || isPart || !isAsking { newest = navigation }
        if let end = stopsUntil {
            stopsUntil = nil
            if ContinuousClock.now < end { view.stopLoading() }
        }
        if isHalted(navigation) { view.stopLoading() }
        if isPart, isLost, request != nil { waits(for: navigation) }   // the page loaded anew is all a reload wants
        (step, stepWouldResend, given) = (nil, false, nil)
        guard navigation === asked || isReload || isStepping || isPart else { return }
        (isAsking, isStepping) = (false, false)
        reloading = nil
        if answersAtStart { settle(nil) }
        if isStopping {
            isStopping = false
            wasPassed = false
            halted = navigation
            view.stopLoading()
        }
    }

    /// Neither what the app asked for nor a third page is there: the page it was to leave is, perhaps loaded anew.
    private var isStillOld: Bool { leaves != nil && committed.map(Self.page) == leaves }

    func didCommit(_ navigation: WKNavigation? = nil) {
        startsUnsaid(navigation)
        // From here on the page may lead anywhere, also back to the one before.
        if navigation === asked { leaves = nil }
        files.end()
        passkeys?.end(.left)
        console()?.committed()
        if address != WebAddress.origin(view.url) { noted(nil) }
        isUnnamed = isAsking && reloading == nil   // a reload asks for no other address
        committed = isUnnamed ? nil : view.url
        // #3383: the old page anew is not what was asked for: the open that will take it away still runs.
        if !isAsking { (awaitsCommit, wasPassed, isLost) = (ahead != nil && newest === ahead || isStillOld, false, false) }
        (hasOutsideFrame, comesBack) = (comesBack, false)
        if isHalted(navigation) { view.stopLoading() }   // too late for the page, not for what it still loads
        if hosts != nil, !endsOutside() { paged(false) }
        let here = isUnnamed ? view.backForwardList.currentItem?.url : view.url
        moves(to: here, isThere: true)   // #3261
        windowCommits(navigation)   // #3262
        visits?.comes(here, isEarly: isAsking)
    }

    func finished(_ navigation: WKNavigation?) {
        guard let newest, navigation === newest else { return }
        if endsAhead(navigation) { return }
        if isStillOld, pending != nil { return asksAgain() }
        settle(.loaded)
    }

    func failed(_ navigation: WKNavigation?, _ error: any Error) {
        let e = error as NSError
        // Its start came before, also when a rule blocks it, so nothing waits for that any more (#2858).
        if navigation === asked, isUnnamed { (committed, isUnnamed) = (view.url, false) }
        let isCancelled = e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled
        // #3674: a cancelled one may never have started: the page took its place, and what follows tells these by `isAsking`. And when
        // the page asked for a move of its own since, this failure is not that one's.
        if !isCancelled, isAsking || navigation === step { startsUnsaid(navigation) }
        if !isCancelled, !isAsking { visits?.moveFails() }
        if isCancelled, isLost, navigation === asked {   // #3356: started, and then the page took its place
            if isAsking { return }
            guard newest === navigation else { return waits(for: request == nil ? nil : newest) }
            (isAsking, isLost, partMayStart, newest) = (true, false, true, nil)
            return loses()
        }
        if newest == nil, navigation === asked { newest = navigation }
        // Cancelled: the page itself moved on and the next load answers.
        guard let newest, navigation === newest, !isCancelled else { return }
        if endsAhead(navigation) { return }
        // Our words, the domain and the number: an error's text can hold the whole address.
        let refused = e.domain == "WebKitErrorDomain" && e.code == 102   // the guard cancelled it
        let host = (e.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? view.url).flatMap(WebAddress.host(of:))
        settle(.failed(refused ? "blocked \(wasDownload ? "a download" : blockedHost ?? "a download")" : WebFailure.words(e, port?.trouble(with: host))))
    }

    /// The app loads what the page asked for; the page's cancelled navigation answers nothing. Until that load starts
    /// view.url is its address, not that of what the old page commits.
    func replaced(by navigation: WKNavigation?, for request: URLRequest) {
        leavesStop()
        asks(request)
        (asked, reloading) = (navigation, nil)
        isAsking = navigation != nil
        stopsUntil = nil
        if newest != nil { newest = navigation }
    }

    /// The page's own move, allowed after the app's load, takes that load's place. Only a move to a fragment of the same page
    /// leaves the asking on: most start and commit nothing, but see `loadsPartsAnew`. When the guard was asked about the app's load
    /// before, that load is lost (macOS 27.3.1, on every kind of page, #3356); when it is asked after the move, the load goes on. `loadsAnew`: a reload or a POST, which load the page whatever the fragment.
    func pageMoves(to url: URL, loadsAnew: Bool = false) {
        stopsUntil = nil
        if loadsAnew || url.fragment == nil || view.backForwardList.currentItem.map({ Self.page($0.url) != Self.page(url) }) ?? true {
            leavesStop()
            isAsking = false
        } else {
            partMayStart = isAsking
            guard wasPassed, asksPart == nil else { return }
            if isAsking { loses() } else { isLost = true }
        }
    }

    /// The guard refused the app's load: when it had not started, WebKit tells of no start and no failure.
    func neverStarts() { (isAsking, isStopping) = (false, false) }

    func blocked(_ url: URL?) {
        blockedHost = hosts != nil ? WebHostLists.outside : url.flatMap { WebAddress.host(of: $0) ?? $0.scheme } ?? ""
    }

    /// The end `renews` asked for is no crash. Any page before it is gone, and so is its file question.
    func processEnded() {
        if let opener { return opener.closesWindow(.lost) }   // #3261: the opener hears of its own end
        closesWindow(.lost)
        files.end()
        passkeys?.end(.left)
        last = shown ?? last
        console()?.ended()
        halted = nil
        (step, isStepping, given) = (nil, false, nil)
        if renewal != nil {
            (committed, isUnnamed) = (nil, false)
            view.processRenewed()
            return renewed(true)
        }
        crashed = true
        committed = nil
        reloading = nil
        view.input.processEnded()
        settle(answersAtStart ? nil : .failed("the page crashed"))
    }
}

/// Answers everything a page can ask of the app. All of it is refused without showing anything, except the question for a
/// file that a press of the person led to (WebFilePanel, #3223) and a load of the
/// block's own kind. Closed once the block is gone: then every load but the empty page is cancelled.
@MainActor package final class WebBlockGuard: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let kind: WebBlockKind
    weak var block: WebBlock?
    /// #3261: of a window, whose process is that of its opener too: nothing here ends it. `closed`: told once its page closed.
    private let isWindows: Bool
    var closed: @MainActor () -> Void = {}
    /// Told each answer given while closed; for the tests.
    package var onClosedAnswer: (@MainActor (_ url: URL?, _ allowed: Bool) -> Void)?

    init(kind: WebBlockKind, isWindows: Bool = false) { (self.kind, self.isWindows) = (kind, isWindows) }

    // MARK: loads

    private func closedAllows(_ url: URL?, inMainFrame: Bool) -> Bool {
        let blank = inMainFrame && url?.absoluteString == "about:blank"
        onClosedAnswer?(url, blank)
        return blank
    }

    /// Links, forms, scripts, redirects and frames. A page never moves the block to the other kind, and the target is
    /// never handed to another view.
    ///
    /// #2820: `.allow` lets macOS open an installed app that claims the host a page moves to, instead of the page
    /// (WebKit's NavigationState.mm tryInterceptNavigation; the public policies have no "but not in an app"). It asks when
    /// the page moves to another host or wants a new window, never for a load the app starts nor for back and forward.
    /// So every GET of the page to another host (link, script, form, a redirect of these) is cancelled and the same request
    /// loaded by the app, and so is a link or a form that wants a new window (`opensHere`). A location.replace
    /// to another host thus leaves one more back entry. Known limit: a POST to another host is allowed and may reach an
    /// installed app. WebKit does not hand us its body, and refusing it would break sign-in and payment forms.
    package func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        guard block != nil else {
            let inMainFrame = action.targetFrame?.isMainFrame == true, allowed = closedAllows(url, inMainFrame: inMainFrame)
            decisionHandler(allowed ? .allow : .cancel)
            // Without the call to end its process the page's own move ended the empty load that was on its way: load it again.
            if inMainFrame, !allowed, !isWindows { WebEndedViews.endPage(webView) }
            return
        }
        let isMade = action.targetFrame?.isMainFrame == true && block?.visits?.isMade(url) == true   // #3629: before every return below
        if isAppsLoad(action), url?.absoluteString == "about:blank" { return decisionHandler(.cancel) }   // #3640: `loadsNothing`
        if action.targetFrame?.isMainFrame == true, action.navigationType == .backForward, block?.turnsBack(url) == true { return decisionHandler(.cancel) }   // #3665
        // #2921: before every branch below, so also for a step back, which WebKit may answer from its page cache without a request, a
        // reload, a POST and each redirect. What wants a new window would become this page.
        if let block, !block.allows(url, inMainFrame: action.targetFrame?.isMainFrame != false) {
            block.blocked(url)
            // #3591: an address an agent or the person gave is refused before it gets here (WebBlocks.open), so a page or a server asks.
            block.hosts?.misses(url, inMainFrame: action.targetFrame?.isMainFrame != false)
            decisionHandler(.cancel)
            if isAppsLoad(action) { block.neverStarts() }
            if action.targetFrame?.isMainFrame == true { block.neverMoves(action.navigationType) }
            pageStays(action)
            if action.targetFrame == nil { opensHere(action, in: webView) }
            return
        }
        if action.targetFrame?.isMainFrame == true, block?.lets(action, to: url) == false {   // #3262: before `passes`, which takes it for a move of the page
            decisionHandler(.cancel)
            return pageStays(action)
        }
        // #3689: what is turned down further below moves nothing, and what wants a new window asks again once it is loaded here.
        let isMove = action.targetFrame?.isMainFrame == true && !action.shouldPerformDownload && action.navigationType != .formResubmitted && WebAddress(url).kind == kind
        if let block, !block.passes(url, inMainFrame: action.targetFrame?.isMainFrame != false, action.navigationType, isPost: (action.request.httpMethod ?? "GET") != "GET", isMove: isMove) {   // #3675
            decisionHandler(.cancel)
            block.staysOut(of: url, action.navigationType, asked: isAppsLoad(action) ? block.asked : nil)
            pageStays(action, isDownload: block.visits?.isAside == true)   // #3685: what the person typed goes on, as after a download
            return (block.opener ?? block).noted(.signIn)   // #3694: a window has no line of its own
        }
        if action.shouldPerformDownload {
            decisionHandler(.cancel)
            block?.downloads(url, .link)
            pageStays(action, isDownload: true)
            return
        }
        if action.targetFrame?.isMainFrame != false, !isWithinPage(url, in: webView) { block?.console()?.moves() }   // #3224
        // #2858: only a reload of the person and a step in the history are this, never what a page sends itself (measured).
        if action.navigationType == .formResubmitted {
            decisionHandler(.cancel)
            if action.targetFrame?.isMainFrame == true { block?.wouldResend() }
            return
        }
        if let url, action.targetFrame?.isMainFrame == false, WebAddress.isPageMade(url) { return decisionHandler(.allow) }
        guard WebAddress(url).kind == kind else {
            block?.blocked(url)
            decisionHandler(.cancel)
            if isAppsLoad(action) { block?.neverStarts() }
            pageStays(action)
            if action.targetFrame == nil { opensHere(action, in: webView) }
            return
        }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            return opensHere(action, in: webView)
        }
        guard action.request.httpMethod == "GET", isPagesOwnMove(action, in: webView) else {
            if let url, action.targetFrame?.isMainFrame == true, !isAppsLoad(action) {
                block?.pageMoves(to: url, loadsAnew: action.navigationType == .reload || action.request.httpMethod != "GET")
                if action.navigationType == .backForward { block?.steps() }
            } else if isAppsLoad(action) {
                block?.takesPart()
            }
            guard action.targetFrame?.isMainFrame == true, let visits = block?.visits else { return decisionHandler(.allow) }
            // #3267: mostly at once. The block can be gone when it is later.
            if let url, action.navigationType == .backForward, isMade ? visits.clearing != nil : visits.holds(url), let item = block?.item(at: url) {   // #3629
                decisionHandler(.cancel)
                block?.stepsAnew(to: item, url)
                return
            }
            let asked = isAppsLoad(action) ? block?.asked : nil, type = action.navigationType
            return visits.lets(isMade ? nil : url, refused: { [weak self] in
                decisionHandler(.cancel)
                self?.block?.staysOut(of: url, type, asked: asked)
            }) { [weak self] in decisionHandler(self?.block == nil ? .cancel : .allow) }
        }
        decisionHandler(.cancel)
        let load = webView.load(action.request)
        block?.replaced(by: load, for: action.request)
    }

    /// #2966: a window the page wants, by a link, a form or window.open: its page is loaded in this view, by the app. There is
    /// never a second view, so window.open gives the page null.
    ///
    /// A form and a script need a press, and the first of them uses it up: ten windows of one press are one load. That there
    /// was a press at all, and not too long ago, is WebKit's check (`javaScriptCanOpenWindowsAutomatically`), which counts a
    /// script the app runs in the page as one too. A link uses a press up and needs none: VoiceOver's is no event.
    private func opensHere(_ action: WKNavigationAction, in webView: WKWebView) {
        guard let block, let view = webView as? WebBlockView else { return }
        // #3672: a press on the iPhone is the person's here.
        let press = view.input.usesPress().map { $0 == .phones ? .persons : $0 }, isLink = action.navigationType == .linkActivated
        guard isLink || press == .persons || press == .agents && block.taking()?.isOn != true else { return }
        func refuses(_ why: String) { block.refusedWindow = "the page wanted a new window, and nothing was opened: \(why)" }
        guard let url = action.request.url, !url.absoluteString.isEmpty, !WebAddress.isPageMade(url), url.scheme?.lowercased() != "javascript" else {
            return refuses("it has no address of its own")
        }
        guard kind == WebAddress(url).kind, block.allows(url, inMainFrame: true) else {
            block.blocked(url)
            return refuses("blocked \(block.blockedHost ?? "")")
        }
        guard (action.request.httpMethod ?? "GET") == "GET" else { return refuses("it would send a form (POST)") }
        // #3653: what the person stopped is on its way no more, also before its start; `replaced` lets go of it. An open of an agent may ask the page by then.
        let isStopped = press == .persons && block.isStopping && !block.isLeaving
        if !isLink, block.isMoving, !isStopped { return }
        if isWindows { return goesOn(to: url, in: webView) }   // #3261
        block.replaced(by: webView.load(action.request), for: action.request)
    }

    /// The timeout of the app's own loads, and their mark: WebKit keeps it on the request through every redirect, and a
    /// page cannot set one. Remembering that a load of the app runs would not do: a page that is still there can move to
    /// another host in that time, and that looks like a redirect of the load. The pane's reload repeats the app's request
    /// with the mark, also in its redirect, so the mark counts only for a plain load. A page's own moves and its own reload
    /// have 0 (macOS 27.2.1). Not 60, the default of a URLRequest.
    static let appsTimeout: TimeInterval = 60.25

    /// #3371: the pane's reload until it starts, whoever loaded the page before.
    private func isAppsLoad(_ action: WKNavigationAction) -> Bool {
        if action.navigationType == .reload { return action.targetFrame?.isMainFrame == true && block?.reloading != nil }
        return action.navigationType == .other && action.request.timeoutInterval == Self.appsTimeout
    }

    /// #3640: a move of the page in the main frame was turned down.
    private func pageStays(_ action: WKNavigationAction, isDownload: Bool = false) {
        if action.targetFrame?.isMainFrame == true, !isAppsLoad(action) { block?.pageStays(isDownload: isDownload) }
    }

    /// A move to a fragment of the page on screen, which mostly has no start.
    private func isWithinPage(_ url: URL?, in webView: WKWebView) -> Bool {
        guard let url, url.fragment != nil, let now = webView.url else { return false }
        return url.absoluteString.prefix { $0 != "#" } == now.absoluteString.prefix { $0 != "#" }
    }

    /// The page moves to another host. Not in a window (#3261): loaded by the app, its page would lose its opener, which then reads that the window is
    /// closed. So there an installed app that claims the host may open.
    private func isPagesOwnMove(_ action: WKNavigationAction, in webView: WKWebView) -> Bool {
        guard let target = action.targetFrame, !isWindows else { return false }
        if !target.isMainFrame || action.navigationType == .backForward || isAppsLoad(action) { return false }
        return action.request.url.flatMap(WebAddress.host(of:)) != webView.backForwardList.currentItem.flatMap { WebAddress.host(of: $0.url) }
    }

    package func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                         decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        guard block != nil else {
            return decisionHandler(closedAllows(response.response.url, inMainFrame: response.isForMainFrame) ? .allow : .cancel)
        }
        // #2921: asked for before the landing, answered after it.
        if let block, !block.allows(response.response.url, inMainFrame: response.isForMainFrame) {
            block.blocked(response.response.url)
            return decisionHandler(.cancel)
        }
        // #3624: its page would take the place of the one the person kept with Stop.
        if response.isForMainFrame, block?.repliesToHalted == true { return decisionHandler(.cancel) }
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let attached = disposition.lowercased().hasPrefix("attachment")
        let isAllowed = response.canShowMIMEType && !attached
        if isAllowed, response.isForMainFrame { block?.console()?.replyComes() }
        decisionHandler(isAllowed ? .allow : .cancel)
        if !isAllowed { block?.downloads(response.response.url, response.isForMainFrame ? .answer : .frameAnswer) }   // #3224
    }

    package func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { block?.started(navigation) }
    package func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        (webView as? WebBlockView)?.pageCommitted()   // also when the block is gone
        block?.didCommit(navigation)
    }
    package func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        (webView as? WebBlockView)?.pageFinished()
        block?.finished(navigation)
        if block?.hosts != nil { block?.paged(true) }
    }
    package func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { block?.failed(navigation, error) }
    package func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { block?.failed(navigation, error) }
    package func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { block?.processEnded() }

    /// A server's certificate gets the system's own check, never an override. A sign-in, the proxy's included, and a
    /// request for a client certificate are turned down, so neither a password nor a Keychain question appears.
    package func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                         completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let isServer = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        #if DEBUG
        if isServer, let trust = challenge.protectionSpace.serverTrust, Self.isTestServer(challenge.protectionSpace.host, trust) {
            return completionHandler(.useCredential, URLCredential(trust: trust))
        }
        #endif
        completionHandler(isServer ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }

    #if DEBUG
    /// #2917: the one certificate (DER) a row of the tests takes from its own https server. Not in a release build. Nothing in
    /// the app sets it, and it is internal, so no other module can.
    static var testCertificate: Data?

    /// Only a server on this Mac, only with these very bytes, only while the certificate is valid.
    static func isTestServer(_ host: String, _ trust: SecTrust) -> Bool {
        guard let testCertificate, ["localhost", "127.0.0.1"].contains(host),
              let shown = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              SecCertificateCopyData(shown) as Data == testCertificate else { return false }
        var dates: SecTrust?
        guard SecTrustCreateWithCertificates(shown, SecPolicyCreateBasicX509(), &dates) == errSecSuccess, let dates,
              SecTrustSetAnchorCertificates(dates, [shown] as CFArray) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(dates, false) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(dates, nil)
    }
    #endif

    // MARK: windows, questions, files, devices

    package func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                         windowFeatures: WKWindowFeatures) -> WKWebView? {
        // #3261: a sign-in from the phone shows one page there, so its windows take the page's place, as before.
        if WebWindow.isOn, block?.hosts == nil { return opensWindow(action, with: configuration, in: webView) }
        opensHere(action, in: webView)
        return nil
    }

    /// #3261: the page called close(), or was asked to. Of a window alone: any other page stays.
    package func webViewDidClose(_ webView: WKWebView) {
        closed()
        if let block, webView === block.view { block.opener?.closesWindow(.closed) }
    }

    /// #3224: each has its answer before anything else happens, and no panel. The person is told that the page asked, an agent also what.
    package func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                         completionHandler: @escaping @MainActor () -> Void) {
        completionHandler()
        asked(.alert, message, by: frame, .message)
    }

    package func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                         completionHandler: @escaping @MainActor (Bool) -> Void) {
        completionHandler(false)
        asked(.confirm, message, by: frame, .question)
    }

    package func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                         initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        completionHandler(nil)
        asked(.prompt, prompt, by: frame, .question)
    }

    private func asked(_ level: WebConsoleLine.Level, _ text: String, by frame: WKFrameInfo, _ notice: WebNotice) {
        block?.noted(notice)
        block?.console()?.asked(level, text, from: frame)
    }

    package func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                         completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        guard let block, let view = webView as? WebBlockView else { return completionHandler(nil) }
        let page = view.url.flatMap(WebAddress.host(of:)) ?? ""
        block.files.ask(WebFileQuestion(parameters, from: frame, on: page), isPersons: view.input.usesPersonsPress(), over: view, completionHandler)
    }

    package func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                         type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
}

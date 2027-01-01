import Foundation
import ProsperControl
import ProsperEngineKernel

/// #3253: how a sign-in stands. The words are those of the agent's reply and of the phone's frames.
package enum WebSignInState: String, Sendable, CaseIterable {
    /// For the phone's "Open", or in line behind another one.
    case waiting
    /// The block opens or is open, and the agent goes on in it.
    case page
    /// The page asks for a passkey, and the phone has the question.
    case question
    /// The page has the answer and has not landed on the target yet.
    case sent
    /// Landed: from now on a login.
    case signedIn = "signed_in"
    case refused
    case timedOut = "timed_out"
    /// The phone has no passkey for the site that asked.
    case noPasskey = "no_passkey"
    /// The site that asked is not one of the target the phone holds.
    case notASite = "not_a_site"
    case failed
    /// The session ended, the login ended, or the switch was turned off.
    case gone

    /// Nothing comes after it.
    package var isOver: Bool {
        switch self {
        case .waiting, .page, .question, .sent, .signedIn: false
        case .refused, .timedOut, .noPasskey, .notASite, .failed, .gone: true
        }
    }
}

/// #3253: what the requests need of the world.
@MainActor package struct WebSignInSeams {
    /// The phone rings, once for each request, when its turn comes (#3254: ChannelClient.ringSignIn).
    package var ring: @MainActor (_ id: String) -> Void = { _ in }
    /// Makes the block of a sign-in and answers with its id; nil: there is none, and nothing is left of it. WebBlockCommands makes
    /// it with its host lists: one without them could go on from the sign-in to anywhere.
    package var open: @MainActor (WebSignInStart) async -> String? = { _ in nil }
    /// #3464: whether the page is one of a site of the target, and only a living frame of a sign-in host keeps the landing away.
    package var stays: @MainActor (_ block: String) -> Bool = { _ in false }
    /// #3464: shuts as `shut` does and loads the plain address of that page anew: the page that comes lands like any other. Answers when the load is over.
    package var anew: @MainActor (_ block: String) async -> Void = { _ in }
    /// Cuts the block's way out, then closes it. False: it is still there.
    package var close: @MainActor (_ block: String) -> Bool = { _ in true }
    /// #3355: the host of the block's page when the sign-in may land there now: a site of the target.
    package var site: @MainActor (_ block: String) -> String? = { _ in nil }
    /// The guard and the rule list, at once. False: nothing changed, and there is no landing.
    package var shut: @MainActor (_ block: String) -> Bool = { _ in false }
    /// The rest: the port, and then the cookies and the storage of the sign-in hosts, removed and read back. True only when nothing is left.
    package var land: @MainActor (_ block: String) async -> Bool = { _ in false }
    /// `sight(of:)` turned.
    package var sight: @MainActor (_ block: String) -> Void = { _ in }
    /// A page of the sign-in waits for the person: their Mac shows it.
    package var show: @MainActor (_ block: String) -> Void = { _ in }
    /// Holds the Mac awake until what it gives back is called. The setting "keep awake" is the person's and stays as it is.
    package var awake: @MainActor () -> @MainActor () -> Void = {
        let hold = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "a sign-in from the phone")
        return { ProcessInfo.processInfo.endActivity(hold) }
    }
}

/// What a block of a sign-in is made of.
@MainActor package struct WebSignInStart: PasskeyPrivate {
    package let session: String, target: WebSignInTarget
    /// The passkey hook of the block (WebBlock.init).
    package let signIn: WebSignIn
    /// Told the id of the block before its page loads: the page may ask before `WebSignInSeams.open` has answered.
    package var began: @MainActor (_ block: String) -> Void = { _ in }
    /// #3591: of the entry, which alone holds it.
    weak var missing: WebSignInMissing?
    package nonisolated var sizes: KeyValuePairs<String, Int> { target.sizes }
}

/// #3253: one request for a sign-in, and the login it became. Only WebSignIns changes it.
@MainActor package final class WebSignInRequest: PasskeyPrivate {
    package let id: String, session: String, name: String, asked: Date
    /// The folder of the session: another one can have the same name.
    let folder: String?
    package fileprivate(set) var state = WebSignInState.waiting
    /// Goes up with every change.
    package fileprivate(set) var changes = 1
    package fileprivate(set) var block: String?
    package fileprivate(set) var target: WebSignInTarget?
    package fileprivate(set) var question: WebPasskeyQuestion?
    /// #3254: the device that opened it, the only one that may go on with it.
    package fileprivate(set) var device: String?
    /// Of a login: what the phone names it by, and since when.
    package fileprivate(set) var login: String?, since: Date?
    /// When the present state ends by itself. nil: in line, or a login.
    package fileprivate(set) var until: ContinuousClock.Instant?
    /// #3355: after the passkey a page of a sign-in host is there and waits, for a consent or the like. No agent sees or clicks it; the person
    /// at the Mac may, and the phone can show it later (#3254).
    package fileprivate(set) var needsPerson = false
    /// Why it failed after the passkey: one plain sentence.
    package fileprivate(set) var why: String?
    /// What a reply says beside the state.
    package var reason: String? { why ?? (needsPerson ? WebSignIns.personsPage : nil) }
    /// #3591: what its page was refused. For Settings alone: no reply, frame or log asks for it.
    fileprivate(set) var missed: WebSignInMissing?
    /// The last state a reply told the agent.
    var told: WebSignInState?, toldPerson = false

    fileprivate var hasRung = false
    /// 5 minutes after "Open", and 3 more.
    fileprivate var soft: ContinuousClock.Instant?, hard: ContinuousClock.Instant?
    fileprivate var answered: UUID?, answers = 0
    /// #3254: every question that has its answer. The phone may not have heard so and sends it again, also when the page asked once more.
    fileprivate var taken: Set<UUID> = []
    /// The block that is being opened; `block` once its page is there.
    fileprivate var opening: String?
    /// From the first step of the landing to its end.
    fileprivate var isLanding = false
    /// #3464: the last moment for the landing, counted from the first signature. Nothing moves it.
    fileprivate var last: ContinuousClock.Instant?
    /// #3464: when the page there is loaded anew, if it is one of a site then and has not gone on; and whether that was done.
    fileprivate var anewAt: ContinuousClock.Instant?, isAnew = false
    /// What a "no" to the open question means.
    fileprivate var no = WebSignInState.refused, quiet = WebSignIns.Quiet.short
    fileprivate var sleeps: (@MainActor () -> Void)?
    fileprivate var used: ContinuousClock.Instant
    fileprivate var missing: ContinuousClock.Instant?
    fileprivate var over: ContinuousClock.Instant?

    fileprivate init(id: String, session: String, folder: String?, name: String, asked: Date, now: ContinuousClock.Instant) {
        (self.id, self.session, self.folder, self.name, self.asked, used) = (id, session, folder, name, asked, now)
    }

    package nonisolated var sizes: KeyValuePairs<String, Int> { ["requests": 1] }
}

/// #3255: what Settings shows of a request or a login: nothing of the target but its name, and nothing of the question.
package struct WebSignInRow: Equatable, Identifiable, Sendable {
    package let id: String, target: String, session: String, state: WebSignInState
    /// Of a login: since when, and when it ends unless a command uses it.
    package let since: Date?, ends: Date?

    /// #3591: it ended, and is only here for the hosts it was refused (`missing(row:)`).
    package var isDone = false

    package var isLogin: Bool { since != nil && !isDone }
}

/// #3253: the sign-ins agents asked for: one after the other, with their states and limits, and the logins they became.
///
/// The agent only names a target. Its hosts come from the phone, with `open`. #3254 (the phone) and #3255 (Settings) use
/// the part marked for them; no command leads there. The log gets a state or the name of a limit, and nothing else.
@MainActor package final class WebSignIns {
    package enum Quiet: Sendable {
        case short, day
    }
    package enum Opened: Equatable, Sendable {
        case state(WebSignInState)
        /// Over, unknown, or not its turn.
        case gone
        /// The request goes on waiting.
        case bad(WebSignInTarget.Refusal)
    }

    static let mostLogins = 3
    static let untilOpen: Duration = .seconds(30 * 60), untilQuestion: Duration = .seconds(5 * 60), forQuestion: Duration = .seconds(3 * 60)
    /// From the answer to the landing (section 4 of the plan).
    static let untilLanding: Duration = .seconds(2 * 60)
    /// #3464: the same while a page of the sign-in waits for the person, and the most in all, however often a page comes, asks or goes on.
    static let untilPerson: Duration = .seconds(10 * 60)
    /// #3464: how long a page of a site may stay before it is loaded anew: it may still be checking the signature. From the answer when it
    /// asked itself, and from its arrival when it came after that (#3476).
    static let untilAnew: Duration = .seconds(20)
    static let unused: Duration = .seconds(8 * 3600)
    /// How long a session may be missing before its requests end. It is missing for a moment while it restarts.
    static let missingFor: Duration = .seconds(60)
    /// An ended request answers this long.
    static let kept: Duration = .seconds(3600), mostKept = 32

    /// #3255: the longest a request can last once the phone has rung.
    package static let longest = untilOpen + untilQuestion + forQuestion + untilPerson
    /// #3255: whether the frames to the phone (#3254) are in this build. Without them nobody can answer, so Settings shows nothing
    /// of sign-ins.
    package nonisolated static let hasPhoneFrames = false

    package var seams = WebSignInSeams()
    /// #3486: whether the iPhone a person let in counts now. Asked each time; the app answers (AgentSignIns), and without it: no.
    package var isConfirmed: @MainActor () -> Bool = { false }
    lazy var isOn: @MainActor () -> Bool = { [unowned self] in isConfirmed() }
    /// #3255: a request or a login came, went or changed.
    package var changed: @MainActor () -> Void = {}
    var hasEnded: @MainActor (_ session: String) -> Bool = { _ in false }
    var isLive: @MainActor (_ session: String) -> Bool = { _ in true }
    var note: @MainActor (String) -> Void = { _ in }
    var load: @MainActor () -> Data? = { EngineHost.current.defaults.data(forKey: EngineSettings.Key.phoneSignInLimits) }
    var save: @MainActor (Data) -> Void = { EngineHost.current.defaults.set($0, forKey: EngineSettings.Key.phoneSignInLimits) }
    var clock: @MainActor () -> ContinuousClock.Instant = { .now }
    var date: @MainActor () -> Date = { Date() }
    var calendar = Calendar.current
    var nap: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0, tolerance: .seconds(1), clock: .continuous) }
    /// 26 of 36 letters and digits are 134 random bits. The server takes exactly this form (#2939).
    var newID: @MainActor (_ kind: String) -> String = { kind in
        kind + String((0..<26).compactMap { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement() })
    }

    /// In the order they were asked for.
    private var requests: [WebSignInRequest] = []
    private var limits: WebSignInLimits?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var timer: Task<Void, Never>?

    /// How many calls stand in `wait`.
    var waiting: Int { waiters.count }

    init() {}
    deinit { timer?.cancel() }

    // MARK: the agent's side

    static let off = "sign-ins from the phone are off: only a person can turn them on"

    /// The request of this session for this target: the one it has, a login too, or a new one.
    func ask(for name: String, session: String, folder: String?) throws(ControlError) -> WebSignInRequest {
        guard isOn() else {
            endAll()
            throw ControlError(Self.off, code: "unavailable")
        }
        tick()   // what should be over by now takes no place
        if let mine = requests.last(where: { !$0.state.isOver && $0.name == name && $0.session == session && $0.folder == folder }) { return mine }
        guard logins.count < Self.mostLogins else {
            note("limit: 3 logins")
            throw ControlError("\(Self.mostLogins) pages are signed in from the phone, the most at once: try again when one was closed", code: "busy")
        }
        let now = date().timeIntervalSince1970
        switch limited({ $0.hit(at: now) }) {
        case .quiet?:
            note("limit: \(WebSignInLimits.Hit.quiet.rawValue)")
            throw ControlError("the person said no to a sign-in a while ago, so the phone stays quiet for now: go on without it", code: "refused")
        case .hour?:
            note("limit: \(WebSignInLimits.Hit.hour.rawValue)")
            throw ControlError("\(WebSignInLimits.most) sign-ins were asked for within an hour, the most: try again later", code: "busy")
        case nil: break
        }
        limited { $0.counts(at: now) }
        let new = WebSignInRequest(id: newID("si-"), session: session, folder: folder, name: name, asked: date(), now: clock())
        requests.append(new)
        note(new.state.rawValue)
        advance()
        arm()
        return new
    }

    /// nil for one of another session too.
    func request(_ id: String, session: String, folder: String?) -> WebSignInRequest? {
        tick()
        return requests.first { $0.id == id && $0.session == session && $0.folder == folder }
    }

    /// Until `isNews`, `end`, or the end of the caller, which changes nothing about the request.
    package func wait(until end: ContinuousClock.Instant, _ isNews: @MainActor () -> Bool) async {
        while !isNews(), clock() < end, !Task.isCancelled {
            let key = UUID(), left = end - clock()
            let bell = Task { [nap] in
                await nap(left)
                if !Task.isCancelled { self.wake(key) }
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { if Task.isCancelled { $0.resume() } else { waiters[key] = $0 } }
            } onCancel: {
                Task { @MainActor in self.wake(key) }
            }
            bell.cancel()
        }
    }

    // MARK: the block's side

    /// A command names the block: its login is in use.
    func uses(_ block: String) {
        if let login = holder(of: block), login.state == .signedIn {
            login.used = clock()
            changed()
        }
    }

    /// It could not be closed when its sign-in ended. It has no way out, and no command reads it any more.
    func isStuck(_ block: String) -> Bool { requests.contains { $0.block == block && $0.state.isOver } }

    /// Whether a command may load `url` in this block. For one of a sign-in: an address of the target's sites, and as strict as
    /// it is; anything else would build a new page without the sign-in's hook and lists. A page of a sign-in host is only loaded
    /// `again`, or the agent could choose what the person's signature completes there. Between the answer and the landing nothing
    /// loads: the block may be signed in at that host already.
    func allows(_ block: String, _ url: URL?, strict: Bool, again: Bool) -> Bool {
        guard let request = holder(of: block), let target = request.target else { return true }
        guard let url, WebSignInTarget.isHTTPS(url), let host = WebAddress.host(of: url), strict == target.strict else { return false }
        if request.state == .signedIn { return target.sites.contains(host) }
        return request.answered == nil && (again ? target.asking : target.sites).contains(host)
    }

    static let personsPage = "a page of the sign-in waits for the person: it is beside your session on the Mac, and only they can go on in it"
    static let broken = "the sign-in was not completed after the passkey, so its page was closed and nothing of it is kept"

    static let notAnew = "the page kept a part of another sign-in open after the passkey and could not be loaded again without it, so it was closed and nothing of it is kept"

    /// #3355, M3.6: whether no command may see `block` or act on it: while it is being opened, and from the signature to the landing. It asks for
    /// the signature and not for the state, which is `question` again when the page asks once more. `answers` goes up with each signature.
    func sight(of block: String) -> (isShut: Bool, answers: Int) {
        guard let request = holder(of: block) else { return (false, 0) }
        return (request.state != .signedIn && (request.answered != nil || request.block == nil), request.answers)
    }

    /// Whether the block is one of a sign-in or a login.
    func holds(_ block: String) -> Bool { holder(of: block) != nil }

    /// A page came in `block`, or the one there got the signature: when it is a site, the landing begins in this turn.
    func arrived(_ block: String) {
        guard let request = holder(of: block), request.answered != nil, request.state != .signedIn, !request.isLanding else { return }
        needsPerson(request, false)
        guard request.state == .sent else { return }
        guard let host = seams.site(block), request.target?.sites.contains(host) == true else {
            // #3476: each page has its own time, whoever asked. Whether it is one to load anew is looked at when that is over (`loadsAnew`).
            if !request.isAnew {
                request.anewAt = clock() + Self.untilAnew
                arm()
            }
            return
        }
        (request.isLanding, request.anewAt) = (true, nil)
        let isShut = seams.shut(block)
        // In a later turn also when that failed: this one may be in the news of the page, where WebKit lets no block close.
        Task {
            let isEmpty = isShut ? await seams.land(block) : false
            guard !request.state.isOver else { return }
            if isEmpty { landed(block, on: host) } else { finish(request, .failed) }
        }
    }

    /// #3355, M3.7: the page of `block` has loaded, at `address` (scheme and host). After the signature one of a sign-in host is the person's.
    func waits(_ block: String, on address: String) {
        guard let request = holder(of: block), request.answered != nil, request.state == .sent, !request.isLanding, let target = request.target,
              target.signIn.subtracting(target.sites).contains(where: { address == "https://" + $0 }) else { return }
        needsPerson(request, true)
    }

    private func needsPerson(_ request: WebSignInRequest, _ yes: Bool) {
        guard request.needsPerson != yes else { return }
        (request.needsPerson, request.toldPerson) = (yes, false)
        limits(request)
        request.changes += 1
        wakeAll()
        arm()
        if yes, let block = request.block ?? request.opening { seams.show(block) }
    }

    /// #3464: how long a request with a signature may still take to land. `last` stands, whatever the page does.
    private func limits(_ request: WebSignInRequest) {
        guard let last = request.last else { return }
        request.until = request.needsPerson ? last : min(last, clock() + Self.untilLanding)
    }

    /// #3464: a page of a site stays with a living frame of a sign-in host: it is loaded anew, once, with the walls narrow already, so that no
    /// such frame comes again. From here on the request lands or fails. A page of a sign-in host is never loaded anew: the person may be at it.
    private func loadsAnew(_ request: WebSignInRequest) {
        guard let block = request.block, seams.stays(block) else {
            request.anewAt = clock() + Self.untilAnew   // it still opens, or another page is there
            return
        }
        (request.anewAt, request.isAnew) = (nil, true)
        Task {
            await seams.anew(block)
            guard request.state == .sent, !request.isLanding else { return }   // the landing began when the page came
            request.why = Self.notAnew
            finish(request, .failed)
        }
    }

    /// The end of the landing, in the turn in which `seams.land` said that nothing is left. The one place where a sign-in becomes a login.
    func landed(_ block: String, on host: String) {
        guard let request = holder(of: block), request.state == .sent, request.target?.sites.contains(host) == true else { return }
        (request.login, request.since, request.used, request.until) = (newID("lo-"), date(), clock(), nil)
        (request.block, request.opening, request.isLanding) = (block, nil, false)
        letSleep(request)
        turn(request, .signedIn)
        seams.sight(block)
        advance()
        arm()
    }

    /// The block is closed already, by a command, the person or the app.
    func closed(_ block: String) {
        let request = holder(of: block)
        for one in requests where one.block == block { one.block = nil }
        for one in requests where one.opening == block { one.opening = nil }
        guard let request else { return changed() }
        finish(request, request.state == .signedIn ? .gone : .failed)
    }

    /// Its page crashed or did not load, so its login is gone.
    func lost(_ block: String) {
        if let request = holder(of: block) { finish(request, request.state == .signedIn ? .gone : .failed) }
    }

    private func holder(of block: String) -> WebSignInRequest? { requests.first { ($0.block == block || $0.opening == block) && !$0.state.isOver } }

    // MARK: the phone's side (#3254), and that of Settings (#3255)

    /// The one the phone may open or answer.
    package var current: WebSignInRequest? { requests.first { !$0.state.isOver && $0.state != .signedIn } }
    package var logins: [WebSignInRequest] { requests.filter { $0.state == .signedIn } }

    /// The person tapped "Open". Sent again it answers with the state and opens nothing more.
    package func open(_ id: String, _ raw: WebSignInTarget.Raw, by device: String?) -> Opened {
        guard isOn() else {
            endAll()
            return .gone
        }
        tick()
        guard let request = requests.first(where: { $0.id == id }), !request.state.isOver else { return .gone }
        guard request.state == .waiting else { return .state(request.state) }
        guard request === current else { return .gone }
        let target: WebSignInTarget
        do throws(WebSignInTarget.Refusal) { target = try WebSignInTarget(raw, for: request.name) } catch { return .bad(error) }
        let soft = clock() + Self.untilQuestion, hard = soft + Self.forQuestion
        (request.target, request.soft, request.hard, request.until) = (target, soft, hard, soft)
        request.device = device
        let missing = WebSignInMissing(target)
        missing.changed = { [weak self] in self?.changed() }
        request.missed = missing
        request.sleeps = seams.awake()
        let signIn = WebSignIn(hosts: target.asking, ends: hard, asks: { [weak self, weak request] question in
            guard let self, let request else { return question.refuse() }
            asks(request, question)
        }, ended: { [weak self, weak request] id, why in
            if let self, let request { ended(request, id, why) }
        }, crashed: { [weak self, weak request] in
            if let self, let request { finish(request, request.state == .signedIn ? .gone : .failed) }
        })
        turn(request, .page)
        arm()
        let start = WebSignInStart(session: request.session, target: target, signIn: signIn, began: { [weak request] in request?.opening = $0 }, missing: missing)
        Task {
            let block = await seams.open(start)
            opened(request, block)
        }
        return .state(.page)
    }

    /// #3254: what the phone lists: what is open, in its order, and the logins, with one whose block could not be closed.
    package func phoneList() -> (open: [WebSignInRequest], logins: [WebSignInRequest]) {
        tick()
        return (requests.filter { !$0.state.isOver && $0.state != .signedIn },
                requests.filter { $0.login != nil && ($0.state == .signedIn || $0.block != nil) })
    }
    /// An ended one too, as long as it is kept.
    package func phoneRequest(_ id: String) -> WebSignInRequest? {
        tick()
        return requests.first { $0.id == id }
    }
    /// When its state ends by itself. nil: it is in line, or over.
    package func ends(_ request: WebSignInRequest) -> Date? {
        let end = request.state == .signedIn ? request.used + Self.unused : request.until
        return end.map { date().addingTimeInterval(($0 - clock()) / .seconds(1)) }
    }
    /// The phone has not opened it and may still: only then it rings.
    package func rings(_ id: String) -> Bool {
        tick()
        return current.map { $0.id == id && $0.state == .waiting } ?? false
    }

    /// Sent again it gives the same answer, until the request itself ends.
    package func answer(_ id: String, _ question: UUID, _ raw: PasskeyAnswer.Raw) -> WebPasskeyQuestion.Taken {
        guard let request = requests.first(where: { $0.id == id }), !request.state.isOver else { return .gone }
        if request.taken.contains(question) { return .taken }
        guard let open = request.question, open.id == question else { return .gone }
        return open.answer(raw)
    }

    /// "Refuse", on either card.
    package func refuse(_ id: String, quiet: Quiet) {
        guard let request = pending(id) else { return }
        request.quiet = quiet
        end(request, .refused)
    }
    /// No passkey for the site that asked.
    package func hasNoPasskey(_ id: String, _ question: UUID) { says(.noPasskey, id, question) }
    /// The site that asked is none of the target the phone holds.
    package func isNoSite(_ id: String, _ question: UUID) { says(.notASite, id, question) }

    private func says(_ no: WebSignInState, _ id: String, _ question: UUID) {
        if let request = pending(id), request.question?.id == question { end(request, no) }
    }

    /// Of the one that is open, before its landing.
    private func pending(_ id: String) -> WebSignInRequest? { current.flatMap { $0.id == id ? $0 : nil } }

    private func end(_ request: WebSignInRequest, _ no: WebSignInState) {
        request.no = no
        request.question?.refuse()   // the page hears a "no", and `ended` comes back
        finish(request, no)
    }

    /// "End". False: its block could not be closed; it has no way out, the state is `failed`, and End tries again.
    package func end(login: String) -> Bool {
        guard let request = requests.first(where: { $0.login == login }) else { return true }
        if request.state.isOver {
            defer { changed() }
            return closes(request)
        }
        finish(request, .gone)
        return request.block == nil
    }

    // #3255: Settings.

    /// What is open and what is signed in, and a login whose block could not be closed: End tries again.
    package var rows: [WebSignInRow] {
        requests.compactMap { request in
            let isDone = request.state.isOver && (request.login == nil || request.block == nil)
            guard !isDone || request.missed?.isEmpty == false else { return nil }
            let left = request.state == .signedIn ? (Self.unused - (clock() - request.used)) / .seconds(1) : nil
            return WebSignInRow(id: request.id, target: request.name, session: request.session, state: request.state, since: request.since,
                                ends: left.map { date().addingTimeInterval($0) }, isDone: isDone)
        }
    }
    /// #3591: the hosts the page of this row was refused; nil: none.
    package func missing(row id: String) -> WebSignInMissing? { requests.first { $0.id == id }?.missed.flatMap { $0.isEmpty ? nil : $0 } }
    /// "Clear" on the row of an ended one.
    package func clears(row id: String) {
        guard let request = requests.first(where: { $0.id == id }), request.state.isOver else { return }
        request.missed = nil
        arm()
    }
    /// A request is open, from the asking to the landing.
    package var hasOpen: Bool { current != nil }
    /// The id of the row whose login has `block`.
    package func login(of block: String) -> String? { logins.first { $0.block == block }?.id }

    /// "End" on a row. False: as end(login:).
    @discardableResult package func end(row id: String) -> Bool {
        guard let login = requests.first(where: { $0.id == id })?.login else { return true }
        return end(login: login)
    }

    /// "Refuse" on a row, in line or open. One that has become a login meanwhile stays: its row says End now.
    package func refuse(row id: String) {
        guard let request = requests.first(where: { $0.id == id }), !request.state.isOver, request.state != .signedIn else { return }
        request.quiet = .short
        end(request, .refused)
    }

    /// The switch goes off, or every page is closed: requests and logins.
    package func endAll() {
        // #3591: the names of ended ones too: `tick` does no more than this while the switch is off.
        let hadNames = requests.contains { $0.missed != nil }
        for request in requests { request.missed = nil }
        defer { if hadNames { arm() } }
        // The line first, so that none of it has its turn.
        for request in requests.reversed() where !request.state.isOver { finish(request, .gone) }
    }

    // MARK: from one state to the next

    private func advance() {
        while let next = current, !next.hasRung {
            next.hasRung = true
            if logins.count < Self.mostLogins {
                next.until = clock() + Self.untilOpen
                return seams.ring(next.id)
            }
            note("limit: 3 logins")
            finish(next, .failed)
        }
    }

    private func opened(_ request: WebSignInRequest, _ block: String?) {
        guard let block else { return finish(request, .failed) }   // also when it is over: then nothing happens
        (request.block, request.opening) = (block, nil)
        if request.state.isOver {
            if !closes(request) { turn(request, .failed) }
            return
        }
        request.changes += 1
        wakeAll()
        changed()
    }

    private func asks(_ request: WebSignInRequest, _ question: WebPasskeyQuestion) {
        // Not from the landing on: the hook is still in the page then.
        guard request.state == .page || request.state == .sent, !request.isLanding, !request.isAnew, let soft = request.soft, let hard = request.hard else { return question.refuse() }
        request.question = question
        request.until = min(hard, max(soft, clock() + Self.forQuestion))
        turn(request, .question)
        arm()
    }

    private func ended(_ request: WebSignInRequest, _ id: UUID, _ why: WebPasskeyEnd) {
        guard let question = request.question, question.id == id else { return }
        request.question = nil
        guard !request.state.isOver else { return }
        switch why {
        case .answered:
            let now = clock()
            // #3464: of the first signature. If each one counted anew, a page that asks again and again would never end.
            (request.answered, request.last) = (id, request.last ?? now + Self.untilPerson)
            limits(request)
            request.answers += 1
            request.taken.insert(id)
            turn(request, .sent)
            if let block = request.block ?? request.opening {
                seams.sight(block)
                arrived(block)   // a site that asks itself may stay on its page
            }
            arm()
        case .refused: finish(request, request.no)
        case .stopped, .left:   // the page may ask anew
            if request.answered == nil {
                turn(request, .page)
                return changed()
            }
            // It has a signature already: for the agent this is not the page before the answer.
            limits(request)
            if request.anewAt != nil { request.anewAt = clock() + Self.untilAnew }
            turn(request, .sent)
            arm()
        case .timeOver: finish(request, .timedOut)
        }
    }

    /// The only way out of a request. Its state turns first, so whatever comes back from the steps below finds it over.
    private func finish(_ request: WebSignInRequest, _ state: WebSignInState) {
        guard !request.state.isOver else { return }
        if state == .refused { quiets(request) }
        (request.over, request.until, request.needsPerson) = (clock(), nil, false)
        request.missed?.ends()
        if state == .failed, request.answered != nil, request.state != .signedIn { request.why = request.why ?? Self.broken }
        turn(request, state)
        letSleep(request)
        if !closes(request) {   // never told as ended
            request.why = nil
            turn(request, .failed)
        }
        request.question = nil
        advance()
        arm()
    }

    /// The person said no: the phone rings for nobody, so the line is refused too.
    private func quiets(_ request: WebSignInRequest) {
        let now = date()
        let seconds = switch request.quiet {
        case .short: WebSignInLimits.quiet
        case .day: calendar.dateInterval(of: .day, for: now)?.end.timeIntervalSince(now) ?? WebSignInLimits.longest
        }
        limited { $0.refused(at: now.timeIntervalSince1970, for: seconds) }
        for other in requests where other !== request && other.state == .waiting {
            other.over = clock()
            turn(other, .refused)
        }
    }

    /// True when no block is left.
    private func closes(_ request: WebSignInRequest) -> Bool {
        (request.block, request.opening) = (request.block ?? request.opening, nil)   // one that still loads too
        guard let block = request.block else { return true }
        guard seams.close(block) else { return false }
        request.block = nil
        return true
    }

    private func letSleep(_ request: WebSignInRequest) {
        let sleeps = request.sleeps
        request.sleeps = nil
        sleeps?()
    }

    private func turn(_ request: WebSignInRequest, _ state: WebSignInState) {
        request.state = state
        request.changes += 1
        note(state.rawValue)
        wakeAll()
    }

    private func wake(_ key: UUID) { waiters.removeValue(forKey: key)?.resume() }
    private func wakeAll() { for key in Array(waiters.keys) { wake(key) } }

    /// Read once from the store, written after each change.
    @discardableResult private func limited<T>(_ change: (inout WebSignInLimits) -> T) -> T {
        let before = limits
        var now = before ?? WebSignInLimits(stored: load(), now: date().timeIntervalSince1970)
        let result = change(&now)
        limits = now
        if now != before, let data = try? JSONEncoder().encode(now) { save(data) }
        return result
    }

    // MARK: the time

    /// Ends what is over by now. The timer calls it, and so does every question about a request.
    func tick() {
        if !isOn() { return endAll() }
        let now = clock()
        for request in requests.reversed() where !request.state.isOver {   // the line first, as in endAll
            request.missing = isLive(request.session) ? nil : request.missing ?? now
            if hasEnded(request.session) || request.missing.map({ now - $0 >= Self.missingFor }) == true {
                finish(request, .gone)
            } else if request.state == .signedIn {
                if now - request.used >= Self.unused { finish(request, .gone) }
            } else if let until = request.until, now >= until {
                finish(request, request.state == .sent ? .failed : .timedOut)
            } else if request.state == .sent, let at = request.anewAt, now >= at {
                loadsAnew(request)
            }
        }
        // #3591: also of one that stays below.
        for request in requests where request.over.map({ now - $0 >= Self.kept }) == true { request.missed = nil }
        // One whose block is still there stays, for `isStuck` and for End.
        let ended = requests.filter { $0.state.isOver && $0.block == nil }
        let old = ended.filter { $0.over.map { now - $0 >= Self.kept } ?? true } + ended.dropLast(Self.mostKept)
        requests.removeAll { request in old.contains { $0 === request } }
        arm()
    }

    /// Nothing runs while there is no request and no login, but for the end of the names of an ended one (#3591): one wait of at most an hour.
    private func arm() {
        defer { changed() }   // each step from one state to the next ends here
        timer?.cancel()
        timer = nil
        let now = clock(), open = requests.filter { !$0.state.isOver }
        let named = requests.compactMap { $0.missed?.isEmpty == false ? $0.over : nil }
        guard !open.isEmpty || !named.isEmpty else { return }
        // Nobody tells of a session that ended before it had a block.
        var next: Duration = open.isEmpty ? Self.kept : open.contains { $0.state != .signedIn } ? .seconds(10) : .seconds(60)
        for over in named { next = min(next, max(over + Self.kept - now, .zero)) }
        for case let until? in open.map({ $0.until }) + open.map({ $0.state == .sent ? $0.anewAt : nil }) { next = min(next, max(until - now, .zero)) }
        timer = Task { [weak self, nap, next] in
            await nap(next)
            if !Task.isCancelled { self?.tick() }
        }
    }
}

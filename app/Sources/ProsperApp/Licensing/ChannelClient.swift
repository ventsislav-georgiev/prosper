// #2776 (phase B1 of the #2774 design): the Mac side of the Prosper Remote emergency channel, client half.
// Enrols this Mac with the relay (POST /channel/enroll with the Mac's Bearer), pulls its down messages
// (POST /channel/pull) every 5 minutes while idle, every 5 s for 2 minutes after channel traffic either way (design 14, the
// Cloudflare free-tier budget), and at once on wake (a remote-wake flag arrives as a full wake) and on a new
// network path; verifies each envelope (relay_sig under the embedded server key, the account's email, this Mac's id,
// seq above the cursor, id and client_id not seen, origin_ts at most 5 minutes ahead); hands each verified message to
// a delivery seam (ChannelDelivering, P3b); and posts up messages (receipt, reply, prompt, sessions) from an outbox in
// order, each with its own client_id so a resend is one row on the relay.
//
// Operator rulings 2026-12-22 (design section 12): no phone key, no pairing, no origin_sig; no MAX_DOWN_AGE window.
// The switch defaults off. Every network call goes through `transport`, which is not live under XCTest.

import AppKit
import CryptoKit
import Foundation
import Network

/// A verified down message, as the delivery seam gets it.
struct ChannelMessage: Equatable, Sendable {
    let id: String
    let seq: Int
    let kind: String
    let clientID: String
    let createdAt: Int
    /// The body object's fields (body_json parsed once); `originTS` is its origin_ts.
    let text: String?
    let session: String?
    let setDefault: Bool
    let originTS: Double
}

/// P3b (#2779) implements this. It owns the message from here on: it posts the receipt through `client.post` and
/// calls `client.finished(id:)` when the message is settled. A message never finished is answered at the next launch
/// with `not_delivered {reason: "prosper_restarted"}` and never handed again.
@MainActor
protocol ChannelDelivering: AnyObject {
    func deliver(_ message: ChannelMessage, client: ChannelClient)
    /// #2780: the client stopped (switch off, sign-out, a halt): every pending remote.wait ends.
    func channelStopped()
}

extension ChannelDelivering {
    func channelStopped() {}
}

/// #2780: how an up post the caller waits on ended (remote.reply's answer).
enum ChannelSendOutcome: Equatable, Sendable {
    /// The relay took it (2xx).
    case sent
    /// Still in the outbox: the client is not running, or the relay was unreachable; it goes later, in order.
    case queued
    /// The relay refused it for good (a final 4xx): the outbox dropped it.
    case refused(Int)
}

/// The down envelope (design 4.1). `email` is the account the relay stored it for (design 2.1 rule 6).
struct ChannelEnvelope: Codable, Equatable, Sendable {
    let id: String
    let seq: Int
    let kind: String
    let mac_id: String
    let email: String?
    let client_id: String
    let created_at: Int
    let body_json: String
    let relay_sig: String?
}

/// One up post waiting in the outbox (design 6.3): its client_id is made once, so a resend is idempotent.
struct ChannelOutboxItem: Codable, Equatable, Sendable {
    let clientID: String
    let kind: String
    let bodyJSON: String
}

/// ~/.config/prosper/channel/state.json, sealed like supporter.dat.
struct ChannelState: Codable, Equatable, Sendable {
    /// The account this state belongs to (normalised); another account's state is never reused.
    var email: String = ""
    var cursor: Int = 0
    /// The last `ChannelClient.ringSize` ids and client_ids, oldest first.
    var seen: [String] = []
    /// Ids handed to the delivery seam and not yet finished.
    var inFlight: [String] = []
    var outbox: [ChannelOutboxItem] = []
}

struct ChannelRequest: Equatable, Sendable {
    let path: String
    let bearer: String
    let body: Data
}

@MainActor
final class ChannelClient: ObservableObject {
    static let shared = ChannelClient()

    // MARK: - Tunables (design 6.1, 2.1 rule 8, failure row 2)

    static let idleInterval: TimeInterval = 300
    static let busyInterval: TimeInterval = 5
    static let busyWindow: TimeInterval = 120
    static let maxBackoff: TimeInterval = 60
    static let futureSkew: TimeInterval = 300
    static let ringSize = 1000
    static let signedOutLine = "Signed out on the server: sign in again to use Prosper Remote messages."
    static let unsavedLine = "Couldn't save the Prosper Remote state on this Mac, so messages stay off."
    /// A 4xx the relay will answer again (not 401/403/408/429): the loop stops until the switch is turned on again.
    static func refusedLine(_ status: Int) -> String {
        "The Prosper server refused Prosper Remote messages for this Mac (HTTP \(status)). Turn the switch off and on to try again."
    }

    /// #2776 n1: the Settings section stayed hidden until P3b (#2779) added delivery (ChannelDelivery); now shown. The
    /// switch still defaults off, so no pull loop runs until it is turned on.
    static let settingsVisible = true

    // MARK: - Settings keys (Preferences.defaults; the switch defaults off)

    static let enabledKey = "prosper.channel.enabled"
    static let defaultSessionKey = "prosper.channel.defaultSession"
    /// A rollback disable that the relay has not accepted yet; retried at every launch (failure row 13).
    static let pendingDisableKey = "prosper.channel.pendingDisable"

    // MARK: - Seams (tests swap every one; nothing here is live under XCTest)

    typealias Transport = @MainActor (ChannelRequest) async -> (status: Int, body: Data)?
    /// The POST; nil on a network error. Never a real request under XCTest.
    var transport: Transport = { await ChannelClient.liveTransport($0) }
    var now: @MainActor () -> Date = { Date() }
    /// Runs `fire` on main after `delay`; returns its cancel (Sendable, so deinit can call it).
    var after: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> @Sendable () -> Void = { ChannelClient.liveAfter($0, $1) }
    var credentials: @MainActor () -> StoredCredentials? = { SupporterStore.load() }
    var deviceID: @MainActor () -> String = { SupporterStore.deviceID() }
    var wakeID: @MainActor () -> String? = { ChannelClient.wakeID(fromMeta: Preferences.defaults.string(forKey: LiveExtensionHostServices.wakeMetaURLKey)) }
    /// relay_sig's check: the embedded server key (F4).
    var verifyRelay: @MainActor (_ signature: String, _ message: String) -> Bool = { SupporterToken.verifyDetached(signatureB64URL: $0, message: $1) }
    /// Writes the sealed state; false when nothing was written.
    var writeState: @MainActor (ChannelState, URL) -> Bool = { ChannelClient.seal($0, to: $1) }
    /// Calls `fire` on every new satisfied network path; returns its cancel. No monitor under XCTest.
    var watchPath: @MainActor (@escaping @MainActor () -> Void) -> @Sendable () -> Void = { ChannelClient.livePathWatch($0) }
    weak var delivery: ChannelDelivering?

    let dir: URL
    let defaults: UserDefaults
    let center: NotificationCenter
    var stateURL: URL { dir.appending(path: "state.json") }
    /// #2780: every message delivered to a session (via say or wait), sealed beside state.json (delivered.json).
    let delivered: ChannelDeliveredLog
    /// #2780: callers of `send` waiting on their item, by client_id.
    private var sendWaiters: [String: CheckedContinuation<ChannelSendOutcome, Never>] = [:]

    // MARK: - State

    @Published private(set) var enabled: Bool
    /// One line for Settings (401/403 halt, a state that can't be saved); nil when all is well.
    @Published private(set) var statusLine: String?
    private(set) var state = ChannelState()
    private(set) var running = false
    /// Bumped by every start and stop: an answer to a call made under an older generation is ignored (#532's rule).
    private(set) var generation = 0
    private(set) var enrolled = false
    private var pulling = false
    private var posting = false
    private var pullFailures = 0
    private var postFailures = 0
    private var lastTraffic: Date?
    /// A launch enroll answered 404 (the relay has no /channel routes yet): no launch enroll again in this app run.
    private(set) var relayAbsent = false
    /// Ids an unverified receipt went back for, where the relay did not sign the envelope for this Mac (relay_sig,
    /// mac_id). They never enter the seen ring (n2): a genuine message may carry the same id. In memory only.
    private(set) var answeredUnverified = Set<String>()
    nonisolated(unsafe) private var pullCancel: (@Sendable () -> Void)?
    nonisolated(unsafe) private var postCancel: (@Sendable () -> Void)?
    nonisolated(unsafe) private var pathCancel: (@Sendable () -> Void)?
    nonisolated(unsafe) private var wakeToken: NSObjectProtocol?
    nonisolated(unsafe) private var wakeCenter: NotificationCenter?

    init(dir: URL = ChannelClient.defaultDir, defaults: UserDefaults = Preferences.defaults,
         center: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.dir = dir
        self.defaults = defaults
        self.center = center
        self.enabled = defaults.bool(forKey: Self.enabledKey)
        self.delivered = ChannelDeliveredLog(url: dir.appending(path: "delivered.json"))
        delivered.now = { [weak self] in self?.now() ?? Date() }
    }

    deinit {
        // Dropped owner: no timer, observer or path monitor outlives the client.
        pullCancel?()
        postCancel?()
        pathCancel?()
        if let wakeToken { wakeCenter?.removeObserver(wakeToken) }
    }

    static let defaultDir: URL = {
        if NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory.appending(path: "prosper-channel-\(UUID().uuidString)")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/prosper/channel")
    }()

    var defaultSession: String {
        get { defaults.string(forKey: Self.defaultSessionKey) ?? "" }
        set {
            let name = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { defaults.removeObject(forKey: Self.defaultSessionKey) } else { defaults.set(name, forKey: Self.defaultSessionKey) }
        }
    }

    static func normalise(_ email: String) -> String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// `<base>/wake/<wake_id>/meta` (LiveExtensionHostServices.swift:520) -> wake_id; nil for anything else.
    nonisolated static func wakeID(fromMeta meta: String?) -> String? {
        guard let meta, let url = URL(string: meta) else { return nil }
        let parts = url.pathComponents
        guard parts.count >= 3, parts[parts.count - 1] == "meta", parts[parts.count - 3] == "wake" else { return nil }
        let id = parts[parts.count - 2]
        return id.isEmpty ? nil : id
    }

    // MARK: - Lifecycle

    /// Launch (SupporterClient.startup): retry a disable the relay never accepted, then start when switched on.
    /// Returns the task that settles the first step (the owed disable, or the start's enrolment); tests await it.
    @discardableResult
    func launch(stored: StoredCredentials? = nil) -> Task<Void, Never>? {
        if enabled { return start(stored: stored) }
        // Switch off but signed in: one enroll per launch with enabled:false, so the relay records this Mac's Bearer
        // (it can then never send as the account) and any owed disable settles. No pull loop follows.
        // A 404 earlier in this run means the relay has no channel routes yet: not one more request until relaunch.
        guard !relayAbsent, let creds = stored ?? credentials() else { return nil }
        let gen = generation
        return Task { [weak self] in
            await self?.launchEnroll(bearer: creds.session, email: creds.email, generation: gen, failures: 0)
        }
    }

    /// Enroll answers that are worth another try (design 14, the free-tier budget): a network error, 5xx, 408 and 429.
    /// Every other answer is final for that enrolment: 2xx taken, 401/403 signed out, any other 4xx answers the same again.
    nonisolated static func enrollRetries(_ status: Int?) -> Bool {
        guard let status else { return true }
        return (500..<600).contains(status) || status == 408 || status == 429
    }

    /// The switch-off launch enroll; a retryable failure retries with the enroll backoff while the app runs and nothing
    /// restarted. A 2xx rebases a saved cursor the relay is behind (a device delete restarted its seq).
    private func launchEnroll(bearer: String, email: String, generation gen: Int, failures: Int) async {
        guard gen == generation, !enabled else { return }
        let answer = await postEnroll(enabled: false, bearer: bearer, generation: nil)
        guard gen == generation, !enabled else { return }
        guard Self.enrollRetries(answer?.status) else {
            if answer?.status == 404 { relayAbsent = true }
            if let a = answer, (200..<300).contains(a.status) { rebaseSaved(email: email, downSeq: a.downSeq) }
            return
        }
        let next = min(failures + 1, 6)
        pullCancel?()
        pullCancel = after(backoff(Self.idleInterval, failures: next)) { [weak self] in
            guard let self, gen == self.generation else { return }
            Task { await self.launchEnroll(bearer: bearer, email: email, generation: gen, failures: next) }
        }
    }

    /// Enroll's down_seq is the relay's highest down seq for this Mac. A saved cursor above it counts rows the relay no
    /// longer has (a device delete drops channel_messages and channel_macs, so seq restarts at 1): the cursor goes back to
    /// down_seq and the seen ring, ids of the old sequence, is cleared. True when `s` changed.
    @discardableResult
    nonisolated static func rebase(_ s: inout ChannelState, downSeq: Int?) -> Bool {
        guard let downSeq, downSeq < s.cursor else { return false }
        s.cursor = downSeq
        s.seen = []
        return true
    }

    /// The saved state, rebased and written (switch off: no loop holds it). A failed write is retried by the next
    /// switch-on enroll, which rebases again before its first pull.
    private func rebaseSaved(email: String, downSeq: Int?) {
        var saved = loadState(email: email)
        guard Self.rebase(&saved, downSeq: downSeq) else { return }
        if writeState(saved, stateURL) { state = saved }
    }

    /// The Settings switch. Returns the task that settles the enrolment or the disable; tests await it.
    @discardableResult
    func setEnabled(_ on: Bool) -> Task<Void, Never>? {
        enabled = on
        defaults.set(on, forKey: Self.enabledKey)
        if on {
            statusLine = nil
            return start()
        }
        let wasEnrolled = enrolled
        stop()
        guard wasEnrolled, let creds = credentials() else { return nil }
        return Task { [weak self] in _ = await self?.postEnroll(enabled: false, bearer: creds.session, generation: nil) }
    }

    /// Enrol, load the state, then pull. The returned task ends when the first enrolment settles (tests await it).
    @discardableResult
    func start(stored: StoredCredentials? = nil) -> Task<Void, Never>? {
        guard enabled, !running, let creds = stored ?? credentials() else { return nil }
        running = true
        generation += 1
        let gen = generation
        observe()
        return Task { [weak self] in await self?.enroll(bearer: creds.session, email: creds.email, generation: gen) }
    }

    /// Ends the loop: every timer, the wake observer and the path monitor go; a late answer is ignored.
    func stop() {
        generation += 1
        running = false
        enrolled = false
        pulling = false
        posting = false
        pullFailures = 0
        postFailures = 0
        pullCancel?(); pullCancel = nil
        postCancel?(); postCancel = nil
        pathCancel?(); pathCancel = nil
        if let wakeToken { wakeCenter?.removeObserver(wakeToken) }
        wakeToken = nil
        wakeCenter = nil
        // #2780: a reply waiting on its post stays in the outbox (sent at the next start); its caller hears queued.
        answerSends(.queued)
        delivery?.channelStopped()
    }

    private func observe() {
        if wakeToken == nil {
            wakeCenter = center
            wakeToken = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pullNow() }
            }
        }
        if pathCancel == nil { pathCancel = watchPath { [weak self] in self?.pullNow() } }
    }

    private func enroll(bearer: String, email: String, generation gen: Int) async {
        let answer = await postEnroll(enabled: true, bearer: bearer, generation: gen)
        guard gen == generation else {
            // Stopped while the enrolment was in flight: the late answer starts nothing, and a relay that did enable
            // this Mac is told to disable it again, since the switch is off now.
            if !enabled, let a = answer, (200..<300).contains(a.status) { await postEnroll(enabled: false, bearer: bearer, generation: nil) }
            return
        }
        guard let status = answer?.status, !Self.enrollRetries(status) else {
            return retryEnroll(bearer: bearer, email: email, generation: gen)
        }
        if status == 401 || status == 403 { return halt() }
        // Any other non-2xx (400, 404, 409...) answers the same on a retry: stop, no timer (design 14 budget).
        guard (200..<300).contains(status) else { return refuse(status) }
        // Enabled on the relay: from here a failure must roll the relay back (failure row 13).
        var loaded = loadState(email: email)
        // f2: a relay behind the saved cursor restarted its seq; rebased here, so it is written before the first pull.
        Self.rebase(&loaded, downSeq: answer?.downSeq)
        let restarted = loaded.inFlight
        loaded.inFlight = []
        for id in restarted { loaded.outbox.append(Self.item("receipt", body: Self.receipt(for: id, status: "not_delivered", reason: "prosper_restarted"), now: now())) }
        guard writeState(loaded, stateURL) else {
            stop()
            enabled = false
            defaults.set(false, forKey: Self.enabledKey)
            statusLine = Self.unsavedLine
            await postEnroll(enabled: false, bearer: bearer, generation: nil)
            return
        }
        state = loaded
        enrolled = true
        pullFailures = 0
        schedulePull(after: 0)
        flush()
    }

    private func retryEnroll(bearer: String, email: String, generation gen: Int) {
        pullFailures = min(pullFailures + 1, 6)
        pullCancel?()
        pullCancel = after(backoff(Self.idleInterval, failures: pullFailures)) { [weak self] in
            guard let self, gen == self.generation else { return }
            Task { await self.enroll(bearer: bearer, email: email, generation: gen) }
        }
    }

    /// POST /channel/enroll. A disable (`generation` nil) clears the pending-disable flag once the relay takes it.
    /// The status and the body's down_seq (read by callers on a 2xx only); down_seq is nil when absent or not a whole number 0 or above.
    /// Every caller that wants nothing but the side effect discards it.
    @discardableResult
    func postEnroll(enabled on: Bool, bearer: String, generation gen: Int?) async -> (status: Int, downSeq: Int?)? {
        var body: [String: Any] = ["mac_id": deviceID(), "enabled": on]
        if on, let wake = wakeID() { body["wake_id"] = wake }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        let answer = await transport(ChannelRequest(path: "/channel/enroll", bearer: bearer, body: data))
        let status = answer?.status
        // Any accepted enrolment settles an owed disable; a disable the relay did not take stays owed until it does.
        if let status, (200..<300).contains(status) { defaults.removeObject(forKey: Self.pendingDisableKey) }
        else if !on { defaults.set(true, forKey: Self.pendingDisableKey) }
        guard let answer else { return nil }
        return (answer.status, Self.downSeq(answer.body))
    }

    /// `{ok, enabled, down_seq}` -> down_seq, checked before the conversion: a JSON integer, 0 or above, below 2^53.
    nonisolated static func downSeq(_ body: Data) -> Int? {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let n = obj["down_seq"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        // NaN and infinities fail the comparisons; Int(exactly:) refuses a fraction and never traps.
        guard d >= 0, d < 9_007_199_254_740_992, let i = Int(exactly: d) else { return nil }
        return i
    }

    /// 401/403: the server no longer knows this Bearer. Stop with a Settings line, no retry (failure row 12).
    private func halt() {
        stop()
        statusLine = Self.signedOutLine
    }

    /// A switch-on enroll answered a final 4xx (f1): stop with a Settings line and no retry timer.
    private func refuse(_ status: Int) {
        stop()
        statusLine = Self.refusedLine(status)
    }

    // MARK: - Sign-out (SupporterClient.signOut, failure row 10)

    /// Stops the loop and turns the switch off at once; true when the relay should be told (it was on or a disable is owed).
    func prepareSignOut() -> Bool {
        let owed = enabled || enrolled || defaults.bool(forKey: Self.pendingDisableKey)
        stop()
        enabled = false
        defaults.set(false, forKey: Self.enabledKey)
        return owed
    }

    /// After logout: the channel's state files go, and with them the cursor, ring and outbox of that account.
    func clearState() {
        // A sign-in and switch-on that came while sign-out's calls ran owns the state now (its email is checked on load).
        guard !running else { return }
        try? FileManager.default.removeItem(at: stateURL)
        state = ChannelState()
        delivered.clear()
        defaults.removeObject(forKey: Self.pendingDisableKey)
        statusLine = nil
    }

    // MARK: - Pull loop (design 6.1)

    func pullNow() {
        guard running, enrolled, !pulling else { return }
        schedulePull(after: 0)
    }

    private func schedulePull(after delay: TimeInterval) {
        pullCancel?()
        let gen = generation
        pullCancel = after(delay) { [weak self] in
            guard let self, gen == self.generation else { return }
            Task { await self.pullOnce() }
        }
    }

    /// The interval to the next pull: 5 s within 2 minutes of traffic, else 5 minutes (design 14). Never below 5 s.
    var interval: TimeInterval {
        if let lastTraffic, now().timeIntervalSince(lastTraffic) < Self.busyWindow { return Self.busyInterval }
        return Self.idleInterval
    }

    func backoff(_ base: TimeInterval, failures: Int) -> TimeInterval {
        // Doubling to 60 s from the fast interval; from the idle one, never sooner than idle (design 14 budget).
        min(max(Self.maxBackoff, base), base * pow(2, Double(min(max(failures, 0), 6))))
    }

    /// One POST /channel/pull. Tests await it directly.
    func pullOnce() async {
        guard running, enrolled, !pulling, let creds = credentials() else { return }
        let gen = generation
        pulling = true
        let body = (try? JSONSerialization.data(withJSONObject: ["mac_id": deviceID(), "after": state.cursor], options: [.sortedKeys])) ?? Data()
        let answer = await transport(ChannelRequest(path: "/channel/pull", bearer: creds.session, body: body))
        guard gen == generation else { return }  // stopped or restarted meanwhile: the answer is not ours
        pulling = false
        guard let answer else { return pullFailed() }
        if answer.status == 401 || answer.status == 403 { return halt() }
        guard (200..<300).contains(answer.status),
              let page = try? JSONDecoder().decode(PullPage.self, from: answer.body) else { return pullFailed() }
        guard process(page.messages, email: creds.email) else { return pullFailed() }
        pullFailures = 0
        schedulePull(after: interval)
    }

    private func pullFailed() {
        pullFailures = min(pullFailures + 1, 6)
        schedulePull(after: backoff(interval, failures: pullFailures))
    }

    private struct PullPage: Decodable { let messages: [ChannelEnvelope] }

    // MARK: - Verify (design 2.1 rules 5, 6, 8; failure rows 4 and 15)

    enum Verdict: Equatable {
        case accept(ChannelMessage)
        /// Another account's, or a seq at or below the cursor: dropped with nothing posted.
        case dropSilently
        /// A relay-signed seq whose id or client_id was seen: dropped with nothing posted; the cursor moves past it.
        case duplicate
        /// Dropped, and a `not_delivered {reason: "unverified"}` receipt goes back.
        case unverified(String)
    }

    /// `prosper-channel-relay-v1\n<email>\n<mac_id>\n<id>\n<seq>\n<created_at>\n<kind>\n<client_id>\n<sha256hex(body_json)>`
    /// (the relay's relayCanonical, settled with #2775: there is no expires_at field, not even an empty one).
    nonisolated static func relayCanonical(_ e: ChannelEnvelope) -> String {
        let hash = SHA256.hash(data: Data(e.body_json.utf8)).map { String(format: "%02x", $0) }.joined()
        return ["prosper-channel-relay-v1", e.email ?? "", e.mac_id, e.id, String(e.seq), String(e.created_at),
                e.kind, e.client_id, hash].joined(separator: "\n")
    }

    func verify(_ e: ChannelEnvelope, email: String, seen: Set<String>, cursor: Int) -> Verdict {
        // Another account's message gets nothing back on this account's channel.
        guard let theirs = e.email, Self.normalise(theirs) == Self.normalise(email) else { return .dropSilently }
        guard let sig = e.relay_sig, verifyRelay(sig, Self.relayCanonical(e)) else { return .unverified("relay_sig") }
        guard e.mac_id == deviceID() else { return .unverified("mac_id") }
        guard e.seq > cursor else { return .dropSilently }
        guard !seen.contains(e.id), !seen.contains(e.client_id) else { return .duplicate }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(e.body_json.utf8))) as? [String: Any],
              let ts = (obj["origin_ts"] as? NSNumber)?.doubleValue, ts.isFinite else { return .unverified("body") }
        guard ts <= now().timeIntervalSince1970 + Self.futureSkew else { return .unverified("origin_ts") }
        return .accept(ChannelMessage(id: e.id, seq: e.seq, kind: e.kind, clientID: e.client_id, createdAt: e.created_at,
                                      text: obj["text"] as? String, session: obj["session"] as? String,
                                      setDefault: (obj["set_default"] as? Bool) ?? false, originTS: ts))
    }

    /// Runs one page: the new state (cursor, ring, in-flight ids, queued receipts) is written before any hand-off,
    /// so a crash after it answers prosper_restarted and never hands twice. False: the write failed, nothing handed.
    private func process(_ envelopes: [ChannelEnvelope], email: String) -> Bool {
        guard !envelopes.isEmpty else { return true }
        lastTraffic = now()
        var next = state
        var seen = Set(next.seen)
        var accepted: [ChannelMessage] = []
        var answeredNow: [String] = []
        for e in envelopes.sorted(by: { $0.seq < $1.seq }) {
            switch verify(e, email: email, seen: seen, cursor: next.cursor) {
            case .accept(let m):
                next.cursor = m.seq
                remember([m.id, m.clientID], in: &next, seen: &seen)
                next.inFlight.append(m.id)
                accepted.append(m)
            case .dropSilently:
                continue
            case .duplicate:
                next.cursor = e.seq
            case .unverified(let why):
                // A good relay_sig makes the seq the relay's own, so the cursor moves past it; a forged one never moves it.
                if why != "relay_sig", e.seq > next.cursor { next.cursor = e.seq }
                if why == "relay_sig" || why == "mac_id" {
                    // n2: not signed for this Mac, so its id and client_id are not ours to burn: the ring never takes
                    // them and a genuine message with the same id is still delivered. One receipt per id per app run.
                    guard !answeredUnverified.contains(e.id), !answeredNow.contains(e.id) else { continue }
                    answeredNow.append(e.id)
                } else {
                    guard !seen.contains(e.id) else { continue }
                    remember([e.id], in: &next, seen: &seen)
                }
                next.outbox.append(Self.item("receipt", body: Self.receipt(for: e.id, status: "not_delivered", reason: "unverified", detail: why), now: now()))
            }
        }
        guard next != state else { return true }
        guard writeState(next, stateURL) else { return false }
        state = next
        // Marked only once their receipts are saved; bounded like the ring (past it, this page's newest are kept).
        answeredUnverified.formUnion(answeredNow)
        if answeredUnverified.count > Self.ringSize { answeredUnverified = Set(answeredNow.suffix(Self.ringSize)) }
        for m in accepted {
            if let delivery { delivery.deliver(m, client: self) } else {
                post("receipt", body: Self.receipt(for: m.id, status: "not_delivered", reason: "delivery_unavailable"))
                finished(id: m.id)
            }
        }
        flush()
        return true
    }

    private func remember(_ ids: [String], in s: inout ChannelState, seen: inout Set<String>) {
        for id in ids where seen.insert(id).inserted { s.seen.append(id) }
        if s.seen.count > Self.ringSize {
            let drop = s.seen.count - Self.ringSize
            for id in s.seen.prefix(drop) { seen.remove(id) }
            s.seen.removeFirst(drop)
        }
    }

    /// The delivery seam settles a message: its id leaves the in-flight list.
    func finished(id: String) {
        guard let i = state.inFlight.firstIndex(of: id) else { return }
        var next = state
        next.inFlight.remove(at: i)
        if writeState(next, stateURL) { state = next }
    }

    // MARK: - Outbox (design 6.3, failure row 2)

    nonisolated static func receipt(for id: String, status: String, reason: String? = nil, detail: String? = nil) -> [String: Any] {
        var body: [String: Any] = ["for": id, "status": status]
        if let reason { body["reason"] = reason }
        if let detail { body["detail"] = detail }
        return body
    }

    static func item(_ kind: String, body: [String: Any], now: Date) -> ChannelOutboxItem {
        var b = body
        b["origin_ts"] = Int(now.timeIntervalSince1970)
        let json = (try? JSONSerialization.data(withJSONObject: b, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return ChannelOutboxItem(clientID: UUID().uuidString.lowercased(), kind: kind, bodyJSON: json)
    }

    static let upKinds: Set<String> = ["receipt", "reply", "prompt", "sessions"]

    /// Queues an up post (receipt, reply, prompt, sessions) and sends the outbox in order. False: an unknown kind,
    /// or the outbox could not be written.
    @discardableResult
    func post(_ kind: String, body: [String: Any]) -> Bool {
        guard Self.upKinds.contains(kind) else { return false }
        var next = state
        next.outbox.append(Self.item(kind, body: body, now: now()))
        guard writeState(next, stateURL) else { return false }
        state = next
        flush()
        return true
    }

    /// #2780 (remote.reply): `post`, then waits for that item's own end: sent (2xx), refused (a final 4xx, dropped),
    /// or queued (the client is not running, a post failed, or the client stopped). nil: an unknown kind, or the outbox
    /// could not be written. The id is the item's client_id (the relay's id is not known while it is queued).
    func send(_ kind: String, body: [String: Any]) async -> (id: String, outcome: ChannelSendOutcome)? {
        guard Self.upKinds.contains(kind) else { return nil }
        let item = Self.item(kind, body: body, now: now())
        var next = state
        next.outbox.append(item)
        guard writeState(next, stateURL) else { return nil }
        state = next
        guard running, enrolled, credentials() != nil else { return (item.clientID, .queued) }
        let outcome = await withCheckedContinuation { c in
            sendWaiters[item.clientID] = c
            flush()
        }
        return (item.clientID, outcome)
    }

    // MARK: - #3254: a sign-in rings on the phone

    /// Once for each request, when its turn comes. Never through the outbox: that keeps things while offline, and this would ring hours late.
    /// Without an enrolment nothing is sent, and the request stands in the phone's list all the same. Rows await the first try.
    @discardableResult
    func ringSignIn(_ id: String, while stillWaits: @escaping @MainActor () -> Bool) -> Task<Void, Never>? {
        guard running, enrolled, let creds = credentials() else { return nil }
        let item = Self.item("signin", body: ["for": id], now: now()), gen = generation
        return Task { [weak self] in await self?.postSignIn(item, bearer: creds.session, generation: gen, isLast: false, while: stillWaits) }
    }

    /// Any answer ends it: a 409 (enough for this hour) and a 400 would come again. Only a try that reached nobody is made once more.
    private func postSignIn(_ item: ChannelOutboxItem, bearer: String, generation gen: Int, isLast: Bool,
                            while stillWaits: @escaping @MainActor () -> Bool) async {
        guard gen == generation, stillWaits() else { return }
        let answer = await transport(ChannelRequest(path: "/channel/post", bearer: bearer, body: postBody(item)))
        guard gen == generation else { return }
        if let status = answer?.status {
            if status == 401 || status == 403 { halt() }
            return
        }
        guard !isLast else { return }
        _ = after(Self.busyInterval) { [weak self] in
            Task { await self?.postSignIn(item, bearer: bearer, generation: gen, isLast: true, while: stillWaits) }
        }
    }

    private func postBody(_ item: ChannelOutboxItem) -> Data {
        let body: [String: Any] = ["mac_id": deviceID(), "kind": item.kind, "client_id": item.clientID, "body_json": item.bodyJSON]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    private func answerSend(_ clientID: String, _ outcome: ChannelSendOutcome) {
        sendWaiters.removeValue(forKey: clientID)?.resume(returning: outcome)
    }

    private func answerSends(_ outcome: ChannelSendOutcome) {
        let all = sendWaiters
        sendWaiters = [:]
        for c in all.values { c.resume(returning: outcome) }
    }

    /// Sends the outbox head; one post in flight at a time, so the relay sees them in order.
    func flush() {
        guard running, enrolled, !posting, let head = state.outbox.first, let creds = credentials() else { return }
        posting = true
        let gen = generation
        let data = postBody(head)
        Task { [weak self] in
            guard let transport = self?.transport else { return }
            let answer = await transport(ChannelRequest(path: "/channel/post", bearer: creds.session, body: data))
            self?.posted(head, answer: answer, generation: gen)
        }
    }

    private func posted(_ head: ChannelOutboxItem, answer: (status: Int, body: Data)?, generation gen: Int) {
        guard gen == generation else { return }
        posting = false
        guard let status = answer?.status else { return postFailed() }
        if status == 401 || status == 403 { return halt() }
        if status == 429 || status >= 500 || !(200..<500).contains(status) { return postFailed() }
        // 2xx: sent (a repeat client_id answers 200 with the stored row). Any other 4xx can never succeed: drop it.
        var next = state
        if next.outbox.first == head { next.outbox.removeFirst() }
        if writeState(next, stateURL) { state = next } else { return postFailed() }
        answerSend(head.clientID, (200..<300).contains(status) ? .sent : .refused(status))
        postFailures = 0
        // Up traffic opens the fast window too: the answer to a reply comes sooner than the idle pull.
        lastTraffic = now()
        if enrolled, !pulling { schedulePull(after: interval) }
        flush()
    }

    private func postFailed() {
        // #2780: unreachable (or the write failed): every waiting reply stays in the outbox and its caller hears queued.
        answerSends(.queued)
        postFailures = min(postFailures + 1, 6)
        postCancel?()
        let gen = generation
        postCancel = after(backoff(Self.busyInterval, failures: postFailures)) { [weak self] in
            guard let self, gen == self.generation else { return }
            self.flush()
        }
    }

    // MARK: - State file (sealed like supporter.dat: SyncCrypto, dir 0700, file 0600)

    func loadState(email: String) -> ChannelState {
        let me = Self.normalise(email)
        guard let blob = try? Data(contentsOf: stateURL), let plain = SyncCrypto.decrypt(blob),
              let s = try? JSONDecoder().decode(ChannelState.self, from: plain), s.email == me else {
            return ChannelState(email: me)
        }
        return s
    }

    static func seal(_ state: ChannelState, to url: URL) -> Bool {
        guard let plain = try? JSONEncoder().encode(state) else { return false }
        return sealData(plain, to: url)
    }

    /// #2780: `plain` sealed (SyncCrypto) to `url`, dir 0700, file 0600; state.json and delivered.json both go here.
    static func sealData(_ plain: Data, to url: URL) -> Bool {
        guard let blob = SyncCrypto.encrypt(plain) else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard (try? blob.write(to: url, options: [.atomic])) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    // MARK: - Live seams

    static func liveTransport(_ req: ChannelRequest) async -> (status: Int, body: Data)? {
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        guard let r = try? await SupporterClient.send("POST", req.path, session: req.bearer, body: req.body) else { return nil }
        return (r.1, r.0)
    }

    static func liveAfter(_ delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> @Sendable () -> Void {
        let task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            if !Task.isCancelled { fire() }
        }
        return { task.cancel() }
    }

    static func livePathWatch(_ fire: @escaping @MainActor () -> Void) -> @Sendable () -> Void {
        guard NSClassFromString("XCTestCase") == nil else { return {} }
        final class Box: @unchecked Sendable { let monitor = NWPathMonitor() }
        let box = Box(), monitor = box.monitor
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in fire() }
        }
        monitor.start(queue: .main)
        return { box.monitor.cancel() }
    }
}

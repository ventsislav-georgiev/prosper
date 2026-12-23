import Foundation
import ProsperHelperProtocol

/// Drives auth + supporter status against the Prosper backend (`server/`).
///
/// Networking mirrors `AnalyticsService`: plain `URLSession` async, short
/// timeouts, and fail-open behaviour — any network failure leaves the cached
/// entitlement untouched and the app on whatever status it last verified (free if
/// none). The login flow is browser-verify + app-poll: the app emails a one-time
/// link, the user clicks it in their browser, and the app polls until the
/// session + supporter token are ready.
@MainActor
final class SupporterClient: ObservableObject {
    static let shared = SupporterClient()

    enum LoginState: Equatable {
        case idle
        case sending          // emailing the link
        case awaitingClick    // link sent, polling
        case success
        case failed(String)
    }

    @Published private(set) var loginState: LoginState = .idle
    @Published private(set) var devices: [DeviceInfo] = []

    private var pollTask: Task<Void, Never>?

    private init() {}

    // MARK: - Lifecycle

    /// Apply any cached supporter token at launch, then (best-effort, online) refresh it.
    func startup() {
        // #2816: one read of the stored account (file and Keychain) serves the three below.
        let creds = SupporterStore.load()
        Entitlements.shared.refreshFromCache(creds)
        guard let creds else { return }
        Self.handToLiveStatus(creds, .shared)
        // #2776: Prosper Remote messages (off by default); a disable the relay never took is retried first.
        ChannelClient.shared.launch(stored: creds)
        // loadDevices: #523 learns whether this Mac is still activated.
        Task { await refreshStatus(); await loadDevices() }
    }

    /// #2815: the stored session token goes to Live status, which reads it once per launch.
    static func handToLiveStatus(_ creds: StoredCredentials, _ live: LiveStatusPublisher) {
        live.adopt(session: creds.session)
    }

    var isSignedIn: Bool { SupporterStore.load() != nil }

    // MARK: - Login (magic link + poll)

    func login(email rawEmail: String) {
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        pollTask?.cancel()
        loginState = .sending
        pollTask = Task { await runLogin(email: email) }
    }

    func cancelLogin() {
        pollTask?.cancel()
        loginState = .idle
    }

    private func runLogin(email: String) async {
        guard let pickup = await startLogin(email: email) else {
            loginState = .failed("Couldn't send the sign-in email. Check your address and try again.")
            return
        }
        loginState = .awaitingClick

        let deadline = Date().addingTimeInterval(15 * 60)
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            switch await poll(pickup: pickup) {
            case .pending:
                continue
            case .expired:
                loginState = .failed("The sign-in link expired. Please try again.")
                return
            case .ready(let creds):
                await finishLogin(creds)
                return
            case .error:
                continue // transient — keep polling
            }
        }
        if !Task.isCancelled { loginState = .failed("Timed out waiting for the email link.") }
    }

    /// #1293: a skipped save is not plain success. AccountPane shows `.failed` text in the signed-out
    /// view, which is where the user is (isSignedIn reads the store).
    static let unsavedMessage = "Signed in for this session; the sign-in can't be saved on this Mac."
    static func loginOutcome(saved: Bool) -> LoginState { saved ? .success : .failed(unsavedMessage) }

    private func finishLogin(_ creds: StoredCredentials) async {
        let saved = SupporterStore.save(creds)
        Entitlements.shared.email = creds.email
        Entitlements.shared.apply(SupporterToken.verify(creds.token))
        loginState = Self.loginOutcome(saved: saved)
        await activateDevice()
        await refreshStatus()
    }

    // MARK: - Authenticated calls

    /// Mint a fresh supporter token for the current entitlement and cache it.
    func refreshStatus() async {
        guard var creds = SupporterStore.load() else { return }
        guard let data = try? await get("/supporter", session: creds.session) else { return }
        guard let resp = try? JSONDecoder().decode(SupporterResponse.self, from: data) else { return }
        creds.token = resp.token
        SupporterStore.save(creds)
        Entitlements.shared.apply(SupporterToken.verify(resp.token))
    }

    func activateDevice() async {
        guard let creds = SupporterStore.load() else { return }
        let body: [String: Any] = ["device_id": SupporterStore.deviceID(), "name": SupporterStore.deviceName()]
        guard (try? await post("/activate", session: creds.session, json: body)) != nil else { return }
        Preferences.liveStatusActivated = true
        LiveStatusPublisher.shared.deviceActivated()
    }

    func loadDevices() async {
        guard let creds = SupporterStore.load(),
              let data = try? await get("/devices", session: creds.session),
              let resp = try? JSONDecoder().decode(DevicesResponse.self, from: data) else { return }
        devices = resp.devices
        let me = SupporterStore.deviceID()
        Preferences.liveStatusActivated = resp.devices.contains { $0.device_id == me }
        LiveStatusPublisher.shared.refresh()
    }

    func deactivate(deviceID: String) async {
        guard let creds = SupporterStore.load() else { return }
        _ = try? await request("DELETE", "/devices/\(deviceID)", session: creds.session, body: nil)
        await loadDevices()
    }

    func deleteAccount() async {
        if let creds = SupporterStore.load() {
            _ = try? await post("/account/delete", session: creds.session, json: [:])
        }
        signOut()
    }

    func signOut() {
        pollTask?.cancel()
        // #523: the phone's card goes offline first, while the session still works.
        let offline = LiveStatusPublisher.shared.signOut()
        // #2776: the channel loop stops and its switch goes off now; the relay is told before the logout (below).
        let disableChannel = ChannelClient.shared.prepareSignOut()
        // Clear the server-side wake ETA before dropping creds: we're disarming the
        // daemon below, so the machine must stop advertising a wake time, or a paired
        // device shows a wakeable ETA for a Mac that won't wake. Snapshot the session
        // NOW — it stays valid server-side until expiry, so the detached DELETE works
        // even after SupporterStore.clear() wipes it locally.
        if let session = SupporterStore.load()?.session {
            let metaURL = Preferences.defaults.string(forKey: LiveExtensionHostServices.wakeMetaURLKey)
                .flatMap(URL.init(string:))
            let logoutURL = URL(string: ProsperServer.baseURL.appending(path: "/auth/logout").absoluteString)
            // Best-effort, detached: the session stays valid server-side until expiry,
            // so these run fine after the local clear below. Revoke the session server-side
            // (a leaked 365-day token must die at sign-out, not live to TTL) and clear the
            // wake ETA (paired device shouldn't show a wakeable Mac that just disarmed).
            Task.detached {
                await SupporterClient.runSignOutCalls(disableChannel: disableChannel, offline: offline != nil,
                                                      logout: logoutURL != nil, wakeMeta: metaURL != nil, perform: { call in
                    switch call {
                    case .channelDisable:
                        _ = await ChannelClient.shared.postEnroll(enabled: false, bearer: session, generation: nil)
                    case .offline:
                        if let offline { _ = await SupporterClient.postSessions(offline, bearer: session) }
                    case .logout:
                        if let logoutURL { await SupporterClient.signOutRequest("POST", logoutURL, bearer: session) }
                    case .wakeMeta:
                        if let metaURL { await SupporterClient.signOutRequest("DELETE", metaURL, bearer: session) }
                    }
                }, clear: { ChannelClient.shared.clearState() })
            }
        } else {
            ChannelClient.shared.clearState()
        }
        Preferences.defaults.removeObject(forKey: LiveExtensionHostServices.wakeMetaURLKey)
        SupporterStore.clear()
        Preferences.liveStatusActivated = false
        Entitlements.shared.reset()
        devices = []
        loginState = .idle
        // Remote-wake is account-scoped: its persisted poll URL embeds this account's
        // acctTag. Signed out, the daemon would poll a dead URL forever (battery) and
        // couldn't be woken anyway (no session can POST a matching acctTag). Always
        // disarm — the daemon survives app restarts (RunAtLoad), so a fresh process
        // can't tell from in-memory state whether it's still armed on the old account.
        // ponytail: user re-enables after signing in, which re-derives the URL for the
        // new account. Login can't swap accounts without signOut (AccountPane gates it).
        //
        // Route through enqueueApply, NOT a bare Task: setRemoteWake/setDisabled are
        // @MainActor with await points, so a bare disarm could run between an in-flight
        // setDisabled(true)'s awaits and invalidate the shared connection (holdsLidOverride
        // isn't set until after that op's await) — tearing down a lid override mid-apply.
        // The serial chain orders it after any in-flight daemon op.
        LidSleepHelper.enqueueApply { _ = await LidSleepHelper.setRemoteWake(.disabled) }
    }

    /// #2776: sign-out's server calls, in this order: the channel disable while the Bearer still works (failure row 10),
    /// the #523 offline post, the logout, the wake meta DELETE; then the channel's state files are cleared on main.
    enum SignOutCall: Equatable, Sendable { case channelDisable, offline, logout, wakeMeta }

    nonisolated static func runSignOutCalls(disableChannel: Bool, offline: Bool, logout: Bool, wakeMeta: Bool,
                                            perform: @Sendable (SignOutCall) async -> Void,
                                            clear: @MainActor @Sendable () -> Void) async {
        if disableChannel { await perform(.channelDisable) }
        if offline { await perform(.offline) }
        if logout { await perform(.logout) }
        if wakeMeta { await perform(.wakeMeta) }
        await clear()
    }

    /// The logout and wake meta requests, unchanged: 10 s, the Bearer, the answer ignored.
    nonisolated static func signOutRequest(_ method: String, _ url: URL, bearer: String) async {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 10
        req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        _ = try? await URLSession.shared.data(for: req)
    }

    // MARK: - Unauthenticated auth endpoints

    private func startLogin(email: String) async -> String? {
        guard let data = try? await post("/auth/start", session: nil, json: ["email": email]),
              let resp = try? JSONDecoder().decode(StartResponse.self, from: data) else { return nil }
        return resp.pickup
    }

    private enum PollResult { case pending, expired, ready(StoredCredentials), error }

    private func poll(pickup: String) async -> PollResult {
        guard let (data, code) = try? await requestRaw("POST", "/auth/poll", session: nil,
                                                        body: jsonBody(["pickup": pickup])) else {
            return .error
        }
        if code == 410 { return .expired }
        guard code < 300, let resp = try? JSONDecoder().decode(PollResponse.self, from: data) else {
            return .error
        }
        switch resp.status {
        case "ready":
            guard let session = resp.session, let token = resp.token, let email = resp.email else {
                return .error
            }
            return .ready(StoredCredentials(email: email, session: session, token: token))
        case "expired":
            return .expired
        default:
            return .pending
        }
    }

    // MARK: - HTTP helpers

    private func get(_ path: String, session: String?) async throws -> Data {
        let (data, code) = try await requestRaw("GET", path, session: session, body: nil)
        guard code < 300 else { throw URLError(.badServerResponse) }
        return data
    }

    @discardableResult
    private func post(_ path: String, session: String?, json: [String: Any]) async throws -> Data {
        let (data, code) = try await requestRaw("POST", path, session: session, body: jsonBody(json))
        guard code < 300 else { throw URLError(.badServerResponse) }
        return data
    }

    @discardableResult
    private func request(_ method: String, _ path: String, session: String?, body: Data?) async throws -> Data {
        let (data, code) = try await requestRaw(method, path, session: session, body: body)
        guard code < 300 else { throw URLError(.badServerResponse) }
        return data
    }

    private func requestRaw(_ method: String, _ path: String, session: String?, body: Data?) async throws -> (Data, Int) {
        try await Self.send(method, path, session: session, body: body)
    }

    /// The one request helper; nonisolated so #523's quit/sleep post runs off a blocked main.
    nonisolated static func send(_ method: String, _ path: String, session: String?, body: Data?) async throws -> (Data, Int) {
        var req = URLRequest(url: ProsperServer.baseURL.appending(path: path))
        req.httpMethod = method
        req.timeoutInterval = 30
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let session { req.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    // MARK: - Live status (#523)

    /// POST /push/sessions: the HTTP status, nil on a network error.
    nonisolated static func postSessions(_ body: Data, bearer: String) async -> Int? {
        try? await send("POST", "/push/sessions", session: bearer, body: body).1
    }

    /// Sleep and quit: the same POST, waited on up to 1.5 s, since the Mac or the
    /// process stops right after. Off main, so a blocked main thread is no deadlock.
    nonisolated static func postSessionsAndWait(_ body: Data, bearer: String) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            _ = await postSessions(body, bearer: bearer)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1.5)
    }

    private func jsonBody(_ json: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: json)
    }
}

// MARK: - Wire types

struct DeviceInfo: Codable, Identifiable, Sendable {
    let device_id: String
    let name: String?
    let activated_at: Int
    let last_seen: Int
    var id: String { device_id }
}

private struct StartResponse: Codable { let pickup: String }
private struct PollResponse: Codable {
    let status: String
    let session: String?
    let token: String?
    let email: String?
}
private struct SupporterResponse: Codable {
    let token: String
    let status: String
    let exp: Int
}
private struct DevicesResponse: Codable { let devices: [DeviceInfo] }

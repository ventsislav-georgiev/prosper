import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #3345: a Model or Effort switch in a session of another Mac: AgentWindowDriver.switchTo, whose status, read and say go
/// through `dch --host H`. The screen is all there is to read there: no transcript. Used once, on one thread that is never
/// the main one.
final class AgentRemoteSwitch: @unchecked Sendable {   // `run` alone touches the variables, on its one thread
    /// How it ended; `old`: Prosper or dch there does not know the call.
    struct End: Equatable, Sendable { let outcome: AgentWindowOutcome, old: Bool }

    /// The whole action. The status and the screen take at most 20 s of it, so the command always has its own full time.
    static let limit: TimeInterval = 120
    /// The most of a screen that is read, as the island's.
    static let readMax = 1 << 20

    private let call: AgentWindowModel.FarCall, mac: String, dch: XrayFarMacs.Run
    private let clock: @Sendable () -> TimeInterval, sleep: @Sendable (TimeInterval) -> Void
    private var end: TimeInterval = 0
    /// The exit status of the call that said nothing, before the command went out.
    private var failed: Int32?
    /// That of the command's own call; nil: it was never made.
    private var said: Int32?
    /// dch exits 3: no terminal mirror there.
    private var bare = false

    init(_ call: AgentWindowModel.FarCall, mac: String, dch: @escaping XrayFarMacs.Run,
         clock: @escaping @Sendable () -> TimeInterval, sleep: @escaping @Sendable (TimeInterval) -> Void) {
        (self.call, self.mac, self.dch, self.clock, self.sleep) = (call, mac, dch, clock, sleep)
    }

    /// One call, within its own limit and what is left of the whole; nil: no time is left and nothing ran.
    private func ask(_ args: [String], _ limit: TimeInterval, max: Int = 64 << 10) -> (status: Int32, out: String)? {
        let left = end - clock()
        guard left > 0 else { return nil }
        let r = dch(XrayChild(), call.dch, ["--host", call.host] + args, min(limit, left), max)
        return (r.status, String(decoding: r.out, as: UTF8.self))
    }

    private func look(_ args: [String], max: Int) -> String {
        guard let r = ask(args, DchCommand.remoteTimeout, max: max) else { failed = failed ?? -1; return "" }
        guard r.status == 0 else {
            if said == nil { (failed, bare) = (r.status, r.status == 3) }
            return ""
        }
        return r.out
    }

    /// The driver's ends; every key it gives is this one session's.
    private var io: AgentPromptIO {
        AgentPromptIO(read: { _ in self.look(["--read", self.call.name], max: Self.readMax) },
                      status: { _ in self.look(["--status", self.call.name], max: 64 << 10) },
                      send: { _, _ in },
                      say: { _, text in
                          guard let r = self.ask(["--say", self.call.name, "--json", "--", text], DchCommand.sayTimeout) else {
                              self.failed = -1
                              return ""
                          }
                          self.said = r.status
                          return r.out
                      },
                      noMirror: { _ in self.bare })
    }

    func run(_ c: AgentModelSwitch.Command, key: AgentSessionKey) -> End {
        end = clock() + Self.limit
        let pause: @Sendable (TimeInterval) -> Void = { if self.clock() < self.end { self.sleep($0) } }
        let out = AgentWindowDriver(key: key, io: io, pause: pause).switchTo(c, transcript: nil, files: .live)
        guard case .failed(let why) = out else { return End(outcome: out, old: false) }
        // Nothing was typed: no answer before the command, or its own call refused whole (dch README "Control verbs": 4, 6).
        switch said == nil ? failed : said.flatMap({ [4, 6].contains($0) ? $0 : nil }) {
        case 6?: return End(outcome: .failed("Not switched: Prosper or dch on \(mac) is too old"), old: true)
        case 4?: return End(outcome: .failed("Not switched: \(mac) refused it"), old: false)
        case let s? where XrayFarWire.unreached(s): return End(outcome: .failed("Not switched: \(mac) does not answer"), old: false)
        default: return End(outcome: .failed(Self.named(why, mac)), old: false)
        }
    }

    /// The local words, the Mac named where they mean this one.
    static func named(_ why: String, _ mac: String) -> String {
        switch why {
        case AgentModelSwitch.noScreen: "The dch on \(mac) can't confirm a switch. Open in terminal"
        case AgentWindowText.notClaude: "No Claude or Codex is running in this session on \(mac). Open in terminal"
        default: why
        }
    }
}

extension AgentRemoteActions {
    /// Its row while a switch runs.
    nonisolated static let switchingText = "Switching\u{2026}"

    /// Types `c` into `r`. False: another action runs there and nothing ran. `done`: how it ended, once, unless the window
    /// closed before.
    func runSwitch(_ c: AgentModelSwitch.Command, _ r: Remote, _ call: AgentWindowModel.FarCall, mac: String,
                   done: @escaping @MainActor (AgentRemoteSwitch.End) -> Void) -> Bool {
        let key = AgentSidebar.key(r), runner = runner
        guard let mine = began(.switchTo, key, says: Self.switchingText) else { return false }
        runner.hold(key)   // a Message or Stop spoken to it (SessionTalkRunner) waits its turn too
        let one = AgentRemoteSwitch(call, mac: mac, dch: macs.run, clock: switchClock, sleep: switchSleep)
        offMain { [weak self] in
            let end = one.run(c, key: key)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    runner.release(key)
                    if self?.finished(.switchTo, key, mine) == true { done(end) }
                }
            }
        }
        return true
    }

    /// The local Model and Effort menus for a session of another Mac: none where a local one has none, off with the reason
    /// where dch cannot type there.
    static func switches(_ r: Remote, store: AgentIslandStore?, mac: String, requested: String? = nil) -> [AgentModelSwitch.Submenu] {
        guard let store, !r.ended, AgentIsland.passable(r.name) else { return [] }
        var s = standIn(r)
        (s.model, s.effort) = (r.model, r.effort)
        return AgentModelSwitch.menus(s, requested: requested, mac: mac, off: switchOff(r, store: store))
    }

    static func switchOff(_ r: Remote, store: AgentIslandStore) -> String? {
        if case .failure(let why) = store.farCall(r) { return why.words }
        return store.farAnswers.old.contains(AgentSidebar.key(r)) ? AgentWindowModel.farOld : nil
    }
}

extension AgentWindowModel {
    /// Its Mac as it is drawn.
    func macName(_ r: AgentSidebar.Remote) -> String {
        row(.remote(host: r.host, name: r.name))?.hostName ?? AgentSidebar.shortHost(r.host)
    }

    /// `switchSession` for a session of another Mac, by its Mac's list now: the same checks in the same words.
    func switchFar(_ c: AgentModelSwitch.Command, _ r: AgentSidebar.Remote) {
        let key = AgentSidebar.key(r), mac = macName(r)
        func say(_ text: String) { refusal = AgentWindowRefusal(id: Self.liveRow(key), text: text) }
        guard let store else { return say("Not run: " + AgentWindowControls.unavailable) }
        if let why = AgentRemoteActions.switchOff(r, store: store) {
            return say("Not run: " + AgentIsland.label(c.isModel ? AgentModelSwitch.modelLabel : AgentModelSwitch.effortLabel, needs: why))
        }
        guard case .success(let call) = store.farCall(r) else { return }   // switchOff just said it can
        switch r.state {
        case .idle?, .done?: break
        case .blocked?: return say(AgentWindowText.blocked)
        case nil: return say(AgentWindowText.noStatus)
        default: return say(AgentModelSwitch.working)
        }
        guard let front = r.claudeForeground else { return say("Not switched: that Mac does not say that Claude is in front") }
        guard front else { return say(AgentWindowText.notForeground) }
        let started = farActions.runSwitch(c, r, call, mac: mac) { [weak self] end in
            guard let self else { return }
            if end.old { self.store?.farAnswers.old.insert(key) }
            guard self.remoteSessions.contains(where: { AgentSidebar.key($0) == key }) else { return }   // it went meanwhile
            switch end.outcome {
            case .failed(let why): say(why)
            case .answered(let text):
                if !c.isModel { self.interaction.requestedThere(c, key) }
                say(text)
            case .done: break
            }
        }
        if !started { say(AgentWindowText.busy) }
    }
}

import Darwin
import Foundation
import ProsperDCH
import ProsperEngineKernel

// #2682 (docs/prosper-as-library.md section 3 step 6, phase 6a): the Agent Sessions terminal's Foundation-only parts, moved
// whole out of ProsperApp's AgentWindow/AgentTerminal.swift: the child seam (a PtyChild in the app), the attach argv, the
// child's callbacks, the pump-to-main inbox and the serial pty writer. The renderer (libghostty) and the controller stay
// in ProsperApp until phases 6b and 6c.

// MARK: - Seams

/// What the controller runs: a PtyChild in the app; tests hand in /bin/cat or a fake.
package protocol AgentTerminalChild: AnyObject, Sendable {
    func run()
    func write(_ bytes: [UInt8])
    func resize(cols: Int, rows: Int)
    func redraw()
    func terminate()
    /// #1793: the spawned client's pid; nil for a fake that has none (then no `--passive` runs).
    var clientPid: pid_t? { get }
}

extension AgentTerminalChild {
    package var clientPid: pid_t? { nil }
}

extension PtyChild: AgentTerminalChild {}

/// One attach's command line.
package struct AgentTerminalSpawn: Equatable {
    package let exe: String
    package let args: [String]
    package let env: [String: String]
    package let cols: Int
    package let rows: Int

    /// The memberwise init, spelled out for `package` access.
    package init(exe: String, args: [String], env: [String: String], cols: Int, rows: Int) {
        (self.exe, self.args, self.env, self.cols, self.rows) = (exe, args, env, cols, rows)
    }

    /// `-E -a <name>`: attach only (never create or resurrect), no detach key. The key's dir always
    /// goes in DCH_SOCKET_DIR, so an isolated session is never confused with a same-named default one.
    package static func local(_ key: AgentSessionKey, cols: Int, rows: Int, dch: String = DchCommand.dchPath,
                      env: [String: String] = DchCommand.childEnv()) -> AgentTerminalSpawn {
        var env = env
        env["DCH_SOCKET_DIR"] = key.dir
        let args = ["-E", "-a", key.name]
        return AgentTerminalSpawn(exe: dch, args: args, env: DchHere.env(env, dir: key.dir, args: args), cols: cols, rows: rows)   // #3304
    }

    /// #836: a remote session's terminal key: its host behind "@" in the dir slot (AgentPaneLayout.resolve's own form),
    /// never an absolute path, so no local socket dir can be one.
    package static func remoteKey(host: String, name: String) -> AgentSessionKey { AgentSessionKey(dir: "@" + host, name: name) }

    /// The host of a remote key; nil for a local one.
    /// #2755: AgentSessionKey.remoteHost (ProsperDCH), the one rule X-ray's target reads too.
    package static func remoteHost(_ key: AgentSessionKey) -> String? { key.remoteHost }

    /// #836 (b): `-E --host <host> -a <name>`: attach only, no detach key, on that host (dch's README "Remote hosts" at
    /// v1.74.0: `--host` is the unambiguous form; `-a host:name` would attach a local session of that exact name).
    /// No DCH_SOCKET_DIR: no local socket is involved.
    package static func remote(host: String, name: String, cols: Int, rows: Int, dch: String = DchCommand.dchPath,
                       env: [String: String] = DchCommand.childEnv()) -> AgentTerminalSpawn {
        AgentTerminalSpawn(exe: dch, args: ["-E", "--host", host, "-a", name], env: env, cols: cols, rows: rows)
    }

    /// The attach for `key`: remote for a remote key, else local.
    package static func attach(_ key: AgentSessionKey, cols: Int, rows: Int, dch: String = DchCommand.dchPath,
                       env: [String: String] = DchCommand.childEnv()) -> AgentTerminalSpawn {
        if let h = remoteHost(key) { return remote(host: h, name: key.name, cols: cols, rows: rows, dch: dch, env: env) }
        return local(key, cols: cols, rows: rows, dch: dch, env: env)
    }

    /// #2494: the window's attach through the session backend: a local key with a dch shim set is the shim's
    /// `attach NAME` (attach only, on this pty, DCH_SOCKET_DIR = the key's dir); else `attach` above, dch's argv.
    /// A remote key is dch's own feature (`--host`), so it always runs dch.
    package static func backendAttach(_ key: AgentSessionKey, cols: Int, rows: Int, shim: DchShimBackend? = SessionBackends.shim) -> AgentTerminalSpawn {
        guard remoteHost(key) == nil, let shim else { return attach(key, cols: cols, rows: rows) }
        let s = shim.attach(key, create: nil, force: false, scrollback: nil)
        return AgentTerminalSpawn(exe: s.path, args: s.args, env: s.env, cols: cols, rows: rows)
    }

    /// `--scrollback n` after the attach arguments (nil: unchanged). dch >= 1.40.0 then sends up to n rows
    /// of history before the screen; an older master ignores it without a word, an older client would not know it.
    /// #2494: a dch shim's `attach` (interface 1.0 has no scrollback) is never given it; dch's argv starts with "-E".
    package func scrollback(_ n: Int?) -> AgentTerminalSpawn {
        guard let n, args.first != "attach" else { return self }
        return AgentTerminalSpawn(exe: exe, args: args + ["--scrollback", String(n)], env: env, cols: cols, rows: rows)
    }
}

/// The child's callbacks; both run on its pump thread.
package struct AgentTerminalIO: Sendable {
    package let output: @Sendable ([UInt8]) -> Void
    package let exit: @Sendable (Int32) -> Void

    /// The memberwise init, spelled out for `package` access.
    package init(output: @escaping @Sendable ([UInt8]) -> Void, exit: @escaping @Sendable (Int32) -> Void) {
        self.output = output
        self.exit = exit
    }
}

// MARK: - Output and input plumbing

/// The pump-to-main hand-off: the pump appends, main drains everything at once with at most one
/// drain block in flight. Past `cap` unfed bytes the pump waits, so the pty stops being read, the
/// dch client blocks and the master (OUT_CAP) is the bound. `close` wakes a waiting pump for good.
/// #2362 (stalls R3): at most one drain per `frame` while output streams. A burst after a quiet frame drains at
/// once; one inside the frame of the last take waits out the rest of it (`delay`), and what arrives meanwhile joins it.
package final class AgentTerminalInbox: @unchecked Sendable {
    package static let cap = 1 << 20
    /// One display frame at 60 Hz.
    package static let displayFrame: TimeInterval = 1.0 / 60
    private let cond = NSCondition()
    private var buffer: [UInt8] = []
    private var scheduled = false
    private var closed = false
    private let frameNs: UInt64
    private let now: @Sendable () -> UInt64
    /// When a take last handed bytes to main (`now` ns); nil: never.
    private var lastTake: UInt64?

    package init(frame: TimeInterval = AgentTerminalInbox.displayFrame, now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        frameNs = frame > 0 && frame.isFinite ? UInt64((min(frame, 60) * 1e9).rounded()) : 0
        self.now = now
    }

    /// How long the drain a put just scheduled waits: 0 unless the last take is under a frame old.
    package func delay() -> TimeInterval {
        cond.lock()
        defer { cond.unlock() }
        guard let last = lastTake else { return 0 }
        let t = now()
        let elapsed = t >= last ? t - last : 0
        return elapsed >= frameNs ? 0 : Double(frameNs - elapsed) / 1e9
    }

    /// True when the caller must schedule a drain (none in flight).
    package func put(_ bytes: [UInt8]) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        while !closed, buffer.count >= Self.cap { cond.wait() }
        guard !closed else { return false }
        buffer += bytes
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    package func take() -> [UInt8] {
        cond.lock()
        defer { cond.unlock() }
        let out = buffer
        buffer = []
        scheduled = false
        if !out.isEmpty { lastTake = now() }
        cond.broadcast()
        return out
    }

    /// The drain left the bytes (the renderer is backlogged); the next put or the backlog's end drains.
    package func unschedule() { cond.withLock { scheduled = false } }

    package func close() {
        cond.lock()
        closed = true
        buffer = []
        cond.broadcast()
        cond.unlock()
    }

    package var count: Int { cond.withLock { buffer.count } }
}

/// The pty write path. libghostty's write callback arrives off main and paste arrives on main, so
/// every write goes through one serial queue (PtyChild.write itself is unlocked).
package final class AgentTerminalWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: AgentTerminalChild?
    private let queue = DispatchQueue(label: "eu.illegible.prosper.agent-terminal.write")

    package init() {}

    package var child: AgentTerminalChild? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// #2058: keys typed into a starting session's pane before its client exists; nil: not holding. Queue-only.
    private var held: [UInt8]?
    /// shortcut: a start that takes longer than 64 KiB of typing drops the rest; upgrade if a start ever waits that long.
    package static let heldCap = 64 * 1024

    package func send(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        queue.async {
            guard var h = self.held else { self.child?.write(bytes); return }
            h += bytes.prefix(max(0, Self.heldCap - h.count))
            self.held = h
        }
    }

    /// #2058: from now every send waits (in order) until `release()`.
    package func hold() { queue.async { if self.held == nil { self.held = [] } } }

    /// #2058: the held keys to the child, in order, before any later send.
    package func release() {
        queue.async {
            guard let h = self.held else { return }
            self.held = nil
            if !h.isEmpty { self.child?.write(h) }
        }
    }

    /// Waits for every queued write (tests).
    package func flush() { queue.sync {} }
}

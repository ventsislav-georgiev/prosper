// engine-host (#2704): the smallest host of ProsperEngine. It builds an EngineHost, starts an Engine with DCH, waits
// for the session feed's first landed list (at most 10 s), prints it (one "title<TAB>state" line per session) and stops.
// #2708: the feed lists the sessions of the dch this host names, mapped by the library (no transcript path or session
// id, no model or effort: those stay Prosper.app's).
// #2709: then, per session, its open X-ray question count, X-ray ref count and open PR labels, read-only.
// #2714: and the account pool's status line when the engine has a pool (never here: DCH only), read-only.
//
// #2705: with `--terminal <session>` (and only then) it also opens that session's terminal in a TerminalView, in a
// window it never shows, prints the screen after 3 s and detaches. Without the flag the run stays read-only.
//
// #2740: it builds a ctl registry with the engine's commands (Engine.registerControlCommands) plus one of its own,
// `sample.hello`, and `describe`. With `--ctl <socket path>` (and only then) it serves that registry on the socket for
// 60 s before it stops; without the flag no socket is opened.
//
// #2761: with `--extensions <folder>` (and only then) it builds the extension host over that folder (ExtensionRegistry
// with MacExtensionHostServices over the engine), starts it, prints one "extension<TAB>id<TAB>title<TAB>enabled|disabled"
// line per extension and stops it. It trusts nothing and runs nothing: an untrusted extension never loads.
//
// With `--web <address>` (and only then) it opens that page in one web block (WebBlocks over this host), its view in a
// window it never shows, prints "page<TAB>state<TAB>address<TAB>title" and closes the block.
//
// Usage: engine-host [path to dch] [--terminal <session name>] [--ctl <socket path>] [--extensions <folder>] [--web <address>]
//        (default dch: /usr/local/bin/dch)

import AppKit
import Foundation
import os
import ProsperAgentPool
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
import ProsperExtensions
import ProsperExtensionsMac
import ProsperTerminal
import ProsperWebBlock

/// The host's own log subsystem (EngineLog: the engine names a category, the host picks the subsystem).
struct HostLog: EngineLog {
    func logger(category: String) -> Logger {
        Logger(subsystem: "com.example.engine-host", category: category)
    }
}

/// #2705: one session's terminal: the attach SessionActions builds for it, run by a TerminalView in a window that is
/// never shown (the client starts once the view is in a window). Prints the screen after 3 s, then detaches.
@MainActor func openTerminal(_ row: SessionRow, actions: SessionActions) {
    _ = NSApplication.shared
    let view = TerminalView(look: TerminalLook(fontFamily: "Menlo", cursorStyle: "block"))
    view.onExit = { reason in print("terminal: \(reason ?? "the session ended")") }
    view.onTitle = { title in print("terminal title: \(title)") }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 480), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    view.attach(actions.attach(session: row))
    RunLoop.main.run(until: Date().addingTimeInterval(3))
    print(view.screenText())
    view.detach()
    window.contentView = nil
}

/// One page in one web block, its view in a window that is never shown. A refused address has no block, so its line
/// ends in two empty fields.
@MainActor func openPage(_ address: String, host: EngineHost) async {
    _ = NSApplication.shared
    let blocks = WebBlocks(host: host)
    let answer = await blocks.open("sample", address)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 480), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = blocks.view(for: "sample")
    let state = blocks.state(of: "sample")
    print(["page", "\(answer)", state?.address ?? "", state?.title ?? ""].joined(separator: "\t"))
    window.contentView = nil
    blocks.closeAll()
}

var args = Array(CommandLine.arguments.dropFirst())
var terminalSession: String?
if let i = args.firstIndex(of: "--terminal"), i + 1 < args.count {
    terminalSession = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
var ctlSocket: String?
if let i = args.firstIndex(of: "--ctl"), i + 1 < args.count {
    ctlSocket = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
var extensionsFolder: URL?
if let i = args.firstIndex(of: "--extensions"), i + 1 < args.count {
    extensionsFolder = URL(fileURLWithPath: args[i + 1], isDirectory: true)
    args.removeSubrange(i...(i + 1))
}
var webAddress: String?
if let i = args.firstIndex(of: "--web"), i + 1 < args.count {
    webAddress = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
let dch = args.first.map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: "/usr/local/bin/dch")
let support = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ?? URL(fileURLWithPath: NSTemporaryDirectory()))
    .appendingPathComponent("EngineHost", isDirectory: true)
let host = EngineHost(
    storageRoot: support,
    // DCH only: no pool keeper (`.agentPool` would refuse to start without one).
    tools: ToolLocator(dch: dch),
    defaults: UserDefaults(suiteName: "com.example.engine-host") ?? .standard,
    log: HostLog()
)

let engine = Engine(host: host, components: [.dch])

// #2740: the ctl registry this host serves: `describe`, Prosper's commands for the components the engine lists (here
// DCH's sessions.* and xray.*, which read the engine once it started) and one command of the host's own. No change
// log: a state-changing command still runs and replies, and nothing is recorded or undoable. The off switch is the
// host store's agentControlEnabled (absent: on); its refusal is the registry's neutral offMessage.
var registry = ControlRegistry()
ControlRegistry.registerDescribe(&registry)
engine.registerControlCommands(into: &registry)
registry.register(ControlCommand(name: "sample.hello", summary: "Say hello from the engine-host sample.",
                                 args: ["name": ControlArg(type: "string", summary: "who to greet")],
                                 mutates: false) { _, args in
    if case .string(let name)? = args["name"] { return .string("hello, \(name)") }
    return .string("hello")
})

do {
    try await engine.start()
} catch {
    FileHandle.standardError.write(Data("engine-host: \(error)\n".utf8))
    exit(1)
}
if let feed = await engine.sessionFeed {
    // `rows` gives `current` at once (empty before the first list lands), then every landed list.
    let stream = feed.rows
    let reader = Task { () -> [SessionRow] in
        var initial: [SessionRow]?
        for await rows in stream {
            if initial == nil, rows.isEmpty { initial = rows; continue }
            return rows   // the first landed list (or `current`, when one had landed already)
        }
        return initial ?? []   // the deadline cancelled the wait: no list landed
    }
    let deadline = Task {
        try? await Task.sleep(for: .seconds(10))
        reader.cancel()
    }
    let rows = await reader.value
    deadline.cancel()
    for row in rows {
        print("\(row.title)\t\(row.state)")
    }
    // #2707: read-only: the prompt each session is waiting on, if any ("  ? question<TAB>1. label<TAB>2. label").
    // A host answers with `reader.answer(prompt, option:)` and starts or stops sessions with `engine.sessionActions`;
    // this sample never does. Answering by itself (no person choosing) is the session owner's only (role == .owner).
    if let reader = await engine.promptReader {
        for row in rows {
            guard let prompt = reader.pending(session: row) else { continue }
            let options = prompt.options.enumerated().map { "\($0.offset + 1). \($0.element)" }
            print((["  ? \(prompt.question)"] + options).joined(separator: "\t"))
        }
    }
    // #2709: read-only: each session's open X-ray questions (the count its row carries), its X-ray refs and its open
    // pull requests ("  x-ray<TAB>N questions<TAB>N refs<TAB>repo#12 ..."). A host answers a question with
    // `engine.sessionActions?.answer(session:qid:text:)`; this sample never does.
    let xray = await engine.xrayReader, prs = await engine.transcriptReader
    for row in rows {
        let refs = xray?.refs(session: row)?.count
        let open = prs?.prs(session: row)?.map(\.label) ?? []
        print(["  x-ray", "\(row.questions.map(String.init) ?? "?") questions", "\(refs.map(String.init) ?? "?") refs",
               open.joined(separator: " ")].joined(separator: "\t"))
    }
    // #2705: only with --terminal <session>: that session's terminal (a dch client, which joins the session).
    if let name = terminalSession, let row = rows.first(where: { $0.name == name }),
       let actions = await engine.sessionActions {
        openTerminal(row, actions: actions)
    }
}
// #2714: read-only: the account pool's status line when the engine started one ("pool<TAB>running|stopped<TAB>port N
// <TAB>label:state ..."), labels and states only. This host lists DCH alone, so it has none; a host that runs a pool
// lists `.agentPool`, names a poolKeeper and passes its own PoolConfig (Engine(host:components:pool:)).
if let pool = await engine.agentPool {
    let status = await pool.status
    let accounts = status.accounts.map { "\($0.label):\($0.state.rawValue)" }.joined(separator: " ")
    print(["pool", status.running ? "running" : "stopped", "port \(status.port)", accounts].joined(separator: "\t"))
}
// #2761: only with --extensions <folder>: the extension host over the folder this host names (never Prosper's own
// ~/.config/prosper/extensions). MacExtensionHostServices answers every requirement from the engine and the Mac; the
// host writes none. `start()` wires timers and file watches, discovers the folder and sends system.launch to the live
// extensions; with nothing trusted there are none, so nothing runs. A host trusts an extension (`trust(id:)`) only
// after its own review UI, then runs a command with `invokeAsync(commandID:query:)`; this sample never does.
if let folder = extensionsFolder {
    let extensions = ExtensionRegistry(userDir: folder, services: MacExtensionHostServices(engine: engine))
    do {
        try extensions.start()
        for record in extensions.records {
            print(["extension", record.id, record.title, record.enabled ? "enabled" : "disabled"].joined(separator: "\t"))
        }
        extensions.stop()
    } catch {
        FileHandle.standardError.write(Data("engine-host: extensions: \(error)\n".utf8))
    }
}
// Only with --web <address>: one page with ProsperWebBlock.
if let address = webAddress {
    await openPage(address, host: host)
}
// #2740: only with --ctl <socket path>: serve the registry there for 60 s (one JSON line per request, for example
// `echo '{"cmd":"describe"}' | nc -U <socket path>`), then stop the server before the engine.
if let path = ctlSocket {
    let server = ControlServer(path: path, registry: registry)
    if server.start() {
        print("ctl: serving on \(path) for 60 s")
        try? await Task.sleep(for: .seconds(60))
        server.stop()
    } else {
        FileHandle.standardError.write(Data("engine-host: could not serve ctl on \(path)\n".utf8))
    }
}
await engine.stop()

// engine-host (#2704): the smallest host of ProsperEngine. It builds an EngineHost, starts an Engine with DCH, prints
// the session feed's current list once (one "name<TAB>state" line per session) and stops.
//
// Usage: engine-host [path to dch]   (default: /usr/local/bin/dch)

import Foundation
import os
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// The host's own log subsystem (EngineLog: the engine names a category, the host picks the subsystem).
struct HostLog: EngineLog {
    func logger(category: String) -> Logger {
        Logger(subsystem: "com.example.engine-host", category: category)
    }
}

let dch = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
    ?? URL(fileURLWithPath: "/usr/local/bin/dch")
let support = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ?? URL(fileURLWithPath: NSTemporaryDirectory()))
    .appendingPathComponent("EngineHost", isDirectory: true)
let host = EngineHost(
    storageRoot: support,
    // Only `.agentPool` runs the keeper; this host does not list it.
    tools: ToolLocator(dch: dch, poolKeeper: support.appendingPathComponent("CCPoolKeeper")),
    defaults: UserDefaults(suiteName: "com.example.engine-host") ?? .standard,
    log: HostLog()
)

let engine = Engine(host: host, components: [.dch])
do {
    try await engine.start()
} catch {
    FileHandle.standardError.write(Data("engine-host: \(error)\n".utf8))
    exit(1)
}
if let feed = await engine.sessionFeed {
    let rows: [SessionRow] = feed.current
    for row in rows {
        print("\(row.title)\t\(row.state)")
    }
}
await engine.stop()

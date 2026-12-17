// engine-host (#2704): the smallest host of ProsperEngine. It builds an EngineHost, starts an Engine with DCH, waits
// for the session feed's first landed list (at most 10 s), prints it (one "title<TAB>state" line per session) and stops.
// #2708: the feed lists the sessions of the dch this host names, mapped by the library (no transcript path or session
// id, no model or effort: those stay Prosper.app's).
// #2709: then, per session, its open X-ray question count, X-ray ref count and open PR labels, read-only.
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
    // DCH only: no pool keeper (`.agentPool` would refuse to start without one).
    tools: ToolLocator(dch: dch),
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
}
await engine.stop()

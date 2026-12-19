import CoreFoundation
import Foundation

// #2726: moved here from ProsperApp/AgentWindow/AgentWindowModel.swift (package visibility, text unchanged) so the
// engine's TranscriptReader.entries maps a row to its transcript the way Agent Island does.


/// dch 1.30's per-row `claude_session_id` and `transcript_path` (design rule 6),
/// parsed from the same `--ls-json` bytes Agent Island already read.
package enum AgentTranscriptMapping {
    package struct Entry: Equatable {
        package let sessionID: String
        package let path: String
    }

    /// #1135/#1291: dch 1.63's `claude_foreground` by row name, read outside `parse` because dch writes it for a
    /// row whose `transcript_path` is null. Only a real JSON boolean counts (a 1/0 number bridges to Bool through
    /// NSNumber); anything else, or the key left out, has no entry.
    package static func foregrounds(_ data: Data) -> [String: Bool] {
        guard !data.isEmpty, let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [:] }
        var out: [String: Bool] = [:]
        for o in rows {
            guard let name = o["name"] as? String, !name.isEmpty, let n = o["claude_foreground"] as? NSNumber,
                  CFGetTypeID(n) == CFBooleanGetTypeID() else { continue }
            out[name] = n.boolValue
        }
        return out
    }

    /// #896 (dch ask 1): `cols`, `rows` and `clients` by row name (dch.c:17267-17270 at v1.99.0; left out for a master
    /// too old to say). Outside values: only plain JSON integers, a size that fits a winsize (1...65535) and a client
    /// count from 0; anything else has no entry.
    package static func ptySizes(_ data: Data) -> [String: AgentSessionPty] {
        guard !data.isEmpty, let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [:] }
        func int(_ v: Any?) -> Int? {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return n as? Int   // nil for a fraction or a value outside Int
        }
        var out: [String: AgentSessionPty] = [:]
        for o in rows {
            guard let name = o["name"] as? String, !name.isEmpty, let cols = int(o["cols"]), let rows = int(o["rows"]),
                  let clients = int(o["clients"]), (1...65535).contains(cols), (1...65535).contains(rows), clients >= 0
            else { continue }
            out[name] = AgentSessionPty(cols: cols, rows: rows, clients: clients)
        }
        return out
    }

    /// name → mapping. Tolerant (rule 2): a row without both, a non-UUID-shaped id or
    /// a path that is not an absolute `.jsonl` maps to nothing, so the session opens
    /// terminal-first (fail closed, never a guessed file).
    package static func parse(_ data: Data) -> [String: Entry] {
        guard !data.isEmpty, let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [:] }
        var out: [String: Entry] = [:]
        for o in rows {
            guard let name = o["name"] as? String, !name.isEmpty,
                  let sid = (o["claude_session_id"] ?? o["claudeSessionId"]) as? String,
                  let path = (o["transcript_path"] ?? o["transcriptPath"]) as? String,
                  !sid.isEmpty, sid.count <= 64, sid.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "-") }),
                  path.hasPrefix("/"), path.hasSuffix(".jsonl"), path.utf8.count <= 4096,
                  !path.contains("\0"), !path.split(separator: "/").contains(".."),
                  // QA #626 INFO-5: dch names `<config>/projects/<dir>/<sessionId>.jsonl`, so the file is that id's.
                  (path as NSString).lastPathComponent == "\(sid).jsonl"
            else { continue }
            out[name] = Entry(sessionID: sid, path: path)
        }
        return out
    }
}

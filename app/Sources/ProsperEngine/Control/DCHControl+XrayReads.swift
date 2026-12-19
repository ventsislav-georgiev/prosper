import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngineKernel

// #2756 (X-ray phase 3): xray.chapters, xray.tasks, xray.memory and xray.recap's texts, reply shapers, parses and exit
// reading, moved from ProsperApp's ControlXrayReads (which forwards), so both ports answer the same bytes.

extension DCHControl {
    package static let badSince = "since must be epoch seconds from 0 to 10000000000"
    package static let defaultAway: TimeInterval = 24 * 60 * 60
    package static let noTasks = "dch sent no task list"
    package static let noMemory = "dch sent no memory list"
    package static let noChapters = "dch sent no chapters (the session has no X-ray corpus, or dch does not know the form)"
    package static let noRecap = "dch sent no recap"
    package static let recapNeeds = "xray.recap needs dch \(DchCommand.versionString(XrayRecap.minimumDch))"
    package static let cannotRead = "dch cannot read this session's X-ray"
    package static let refused = "the host refused the read"
    package static let tooLarge = "the answer was too large to read"

    /// #2756: one read's answer (ControlXrayReads.read's mapping): `json` is exit 0's parse (nil: it did not read,
    /// `failed`). Other exits are takeChapters' and takeSearch's.
    package static func readAnswer(_ status: Int32, _ json: ControlJSON?, failed: String, unreached: Bool) -> Result<ControlJSON, ControlError> {
        if unreached { return .failure(ControlError("host unreachable")) }
        switch status {
        case 0: return json.map { .success($0) } ?? .failure(ControlError(failed))
        case 6: return .failure(ControlError(refused))
        case DchCommand.overCap: return .failure(ControlError(tooLarge))
        default: return .failure(ControlError(cannotRead))
        }
    }

    /// #2756: the engine port's form of read `command` (one of xrayReads) on `t`: its argv (the app's ControlXrayReads
    /// argv), its no-answer text and its parse. Nil for any other command. `since`: recap's.
    package typealias XrayForm = (argv: [String], failed: String, parse: @Sendable (Data) -> ControlJSON?)
    package static func xrayForm(_ command: String, _ t: XrayTarget, since: Date) -> XrayForm? {
        switch command {
        case "xray.chapters": (t.chaptersArgs, noChapters, { chaptersParse($0) })
        case "xray.tasks": (t.args("tasks"), noTasks, { tasksParse($0) })
        case "xray.memory": (t.args("memory"), noMemory, { memoryParse($0) })
        case "xray.recap": (t.sinceArgs(since), noRecap, { recapParse($0) })
        default: nil
        }
    }

    package static func at(_ d: Date?) -> ControlJSON { d.map { .number($0.timeIntervalSince1970) } ?? .null }
    package static func str(_ s: String?, _ max: Int = snippetCap) -> ControlJSON {
        s.map { .string(OutsideText.shown($0, max: max)) } ?? .null
    }

    // MARK: xray.chapters

    /// #2756: exit 0's bytes as the reply (nil: they did not read).
    package static func chaptersParse(_ data: Data) -> ControlJSON? {
        XrayChapters.parse(data).map(chaptersJSON)
    }

    /// The newest maxRows chapters, oldest first as dch lists them; `total` is how many dch sent.
    package static func chaptersJSON(_ list: [TranscriptOutline.Chapter]) -> ControlJSON {
        let rows = list.suffix(maxRows).map { c -> ControlJSON in
            .object(["n": .number(Double(c.ordinal)), "title": str(c.title, 120), "kind": .string(c.kind == .compaction ? "compact" : "prompt"),
                     "auto": .bool(c.auto), "peer": str(c.peer, 120), "error": .bool(c.hasError),
                     "response": str(c.response), "tools": str(c.tools)])
        }
        return .object(["chapters": .array(rows), "total": .number(Double(list.count)), "more": .bool(list.count > maxRows)])
    }

    // MARK: xray.tasks

    /// #2756: exit 0's bytes as the reply; a schema other than 1 is no answer.
    package static func tasksParse(_ data: Data) -> ControlJSON? {
        let t = XrayTasks.parse(data)
        return t.schema == 1 ? tasksJSON(t) : nil
    }

    /// In progress, Pending, Done, Dropped (the drawer's order), at most maxRows.
    package static func tasksJSON(_ t: XrayTasks) -> ControlJSON {
        let all = t.groups.flatMap(\.tasks)
        let rows = all.prefix(maxRows).map { k -> ControlJSON in
            .object(["id": str(k.id, 32), "title": str(k.title, 120), "status": .string(k.status.rawValue), "label": str(k.label, 40),
                     "active": str(k.active, 120), "note": str(k.note, 120), "group": str(k.group, 120),
                     "blocked_by": .array(k.blockedBy.prefix(maxRows).map { str($0, 32) }),
                     "created": at(k.created), "updated": at(k.updated)])
        }
        return .object(["tasks": .array(rows), "open": .number(Double(t.open)), "total": .number(Double(all.count)),
                        "dropped": .number(Double(t.droppedCount)), "more": .bool(all.count > maxRows),
                        "partial": .bool(t.partial)])
    }

    // MARK: xray.memory

    /// #2756: exit 0's bytes as the reply.
    package static func memoryParse(_ data: Data) -> ControlJSON? {
        // XrayMemory has no schema; a read with no row and no done line is no answer
        let m = XrayMemory.parse(data)
        return m.items.isEmpty && m.partial ? nil : memoryJSON(m)
    }

    /// This session, Memories, Instructions (the drawer's order), at most maxRows; a body is its first snippetCap scalars.
    package static func memoryJSON(_ m: XrayMemory) -> ControlJSON {
        let all = m.groups.flatMap(\.items)
        let rows = all.prefix(maxRows).map { i -> ControlJSON in
            let body = i.body.map { String($0.unicodeScalars.prefix(snippetCap)) }
            return .object(["id": str(i.id, 64), "title": str(i.title, 120), "note": str(i.note, 120), "kind": str(i.kindWord, 40),
                            "scope": str(i.scopeWord, 40), "session": str(i.sessionWord, 40), "updated": at(i.updated),
                            "body": body.map { .string($0) } ?? .null,
                            "cut": .bool(i.cut || (i.body?.unicodeScalars.count ?? 0) > snippetCap)])
        }
        return .object(["items": .array(rows), "total": .number(Double(all.count)), "dropped": .number(Double(m.droppedCount)),
                        "more": .bool(all.count > maxRows), "partial": .bool(m.partial)])
    }

    // MARK: xray.recap

    /// `since` (epoch seconds, default 24 h before `now`); dch 1.113.0+ only (XrayRecap.supported), as the drawer's strip.
    package static func sinceDate(_ args: [String: ControlJSON], now: () -> Date) throws -> Date {
        guard case .number(let s)? = args["since"] else { return now().addingTimeInterval(-defaultAway) }
        guard s.isFinite, s >= 0, s <= 1e10 else { throw ControlError(badSince) }
        return Date(timeIntervalSince1970: s)
    }

    /// #2756: exit 0's bytes as the reply (nil: they did not read).
    package static func recapParse(_ data: Data) -> ControlJSON? {
        XrayRecap.parse(data).map(recapJSON)
    }

    package static func recapJSON(_ r: XrayRecap) -> ControlJSON {
        let chapters = r.chapters.prefix(maxRows).map { c -> ControlJSON in
            .object(["anchor": str(c.anchor, XrayRecap.anchorCap), "title": str(c.title), "at": at(c.at)])
        }
        let refs = r.refs.prefix(maxRows).map { f -> ControlJSON in
            .object(["key": str(f.key), "shape": str(f.shape, XrayRecap.shapeCap), "text": str(f.text),
                     "count": .number(Double(f.count)), "last_at": at(f.lastAt)])
        }
        return .object(["since": at(r.since), "chapters": .array(chapters), "refs": .array(refs),
                        "more": .bool(r.more || r.chapters.count > maxRows || r.refs.count > maxRows),
                        "partial": .bool(r.partial)])
    }
}

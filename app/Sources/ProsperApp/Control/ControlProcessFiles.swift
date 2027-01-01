import Darwin
import Foundation
import ProsperControl
import ProsperEngineKernel
import StatsCore

// #3633, #3659: files.users, procs.files and procs.sample. Nobody is asked: they only read, and an agent can read the same in its
// own shell as the same user (sec-1, C1). The last two find their program and refuse as the commands of ControlProcessReads do; a
// sample also leaves Prosper and what holds sessions alone, for it makes a program stand still.
// Never in an answer: memory, arguments, variables and the working folder; of sockets and pipes only how many.

@MainActor
enum ControlProcessFiles {
    /// Rows give their own.
    static var search = ProcessFileSearchSource.live
    static var sampler: () -> ProcessStuckSampler = { .live() }
    static var home: () -> String = { NSHomeDirectory() }
    nonisolated static let mostRows = 500, mostText = 64 << 10

    // MARK: files.users

    struct Users: Sendable { var rows: [ProcessRow] = [], notRead = 0, isCut = false }

    static func users(_ args: [String: ControlJSON], folders: @escaping @Sendable () -> [String]) async throws -> ControlJSON {
        guard case .string(let path)? = args["path"], path.hasPrefix("/"), path.utf8.count < Int(MAXPATHLEN), !path.utf8.contains(0) else {
            throw ControlError("'path' must be an absolute path")
        }
        let reader = ControlProcesses.reader, search = search
        let read = try await ControlProcesses.one { () -> (own: [ProcessRow], sessions: ProcessSessions.Found)? in
            var table = reader.table()
            guard let rows = table.read() else { return nil }
            let own = rows.filter { $0.userID == reader.sessions.user && $0.state != .zombie }.sorted { $0.id.pid < $1.id.pid }
            return (own, reader.sessions.find(rows, folders: folders(), known: []))
        }
        guard let read else { throw ControlError(ControlProcesses.noList) }
        // Before the limit of the disk, so that what was found until then is told.
        let end = ContinuousClock.now + ControlProcesses.fileTime * 0.8
        let work = await ControlProcesses.disk { () -> Users? in
            guard let real = CleanupFinder.realPath(path) else { return nil }
            return look(for: real, in: read.own, search) { ContinuousClock.now < end }
        }
        guard ControlProcesses.isOn() else { throw ControlError(ControlProcesses.off) }
        switch work {
        case .late: throw ControlError(ControlProcesses.notInTime, code: "busy")
        case .busy: throw ControlError(ControlProcesses.diskIsBusy + ": try again later", code: "busy")
        case .given(nil): throw ControlError("there is no such file or folder, or Prosper cannot reach it")
        case .given(let found?):
            let rows = found.rows.prefix(mostRows).map { row -> ControlJSON in
                var one: [String: ControlJSON] = ["pid": .number(Double(row.id.pid)), "started": .string(ProcessTarget.text(row.id)), "name": .string(OutsideText.shown(row.name, max: 255))]
                one["session"] = read.sessions.masterOf[row.id].flatMap { read.sessions.masters[$0].name }.map { .string($0) }
                return .object(one)
            }
            // As it was asked for: where a link leads is another path.
            return .object(["path": .string(OutsideText.shown(path, max: 4 * Int(MAXPATHLEN))), "rows": .array(rows), "count": .number(Double(found.rows.count)),
                            "truncated": .bool(found.isCut || rows.count < found.rows.count), "notRead": .number(Double(found.notRead))])
        }
    }

    /// As the window "Find Open Files" looks, but for the working folder: that one is never told.
    nonisolated static func look(for real: String, in rows: [ProcessRow], _ search: ProcessFileSearchSource, isWanted: () -> Bool) -> Users {
        var users = Users()
        let query = ProcessFileQuery(places: [real], real: { $0 })
        let source = ProcessFileSearchSource(programs: { nil }, files: search.files, libraries: search.libraries)
        for row in rows {
            let found = ProcessFileSearch.look(.init(id: row.id, name: row.name), query, source, isWanted: isWanted)
            if !found.rows.isEmpty { users.rows.append(row) } else if found.end == .refused || found.end == .partly { users.notRead += 1 }
            if !isWanted() { users.isCut = true; break }
        }
        return users
    }

    // MARK: procs.files

    static func files(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let (id, _) = try await ControlProcesses.own(ProcessTarget(args)) { _, _ in }
        let read = search.files, work = await ControlProcesses.disk { read(id) }
        guard ControlProcesses.isOn() else { throw ControlError(ControlProcesses.off) }
        let reading: ProcessFileReading
        switch work {
        case .late: throw ControlError(ControlProcesses.notInTime, code: "busy")
        case .busy: throw ControlError(ControlProcesses.diskIsBusy + ": try again later", code: "busy")
        case .given(let answer): reading = try answer.given(id.pid)
        }
        func count(_ kinds: Set<ProcessOpenFile.Kind>) -> ControlJSON { .number(Double(reading.files.count { kinds.contains($0.kind) })) }
        let all = reading.files.filter { [.file, .folder, .device].contains($0.kind) }
        var answer = ProcessAnswerObject(id)
        answer.list("rows", all.prefix(mostRows).map { file in
            var one: [String: ControlJSON] = ["kind": .string(file.kind == .folder ? "folder" : file.kind == .device ? "device" : "file")]
            one["path"] = file.name.isEmpty ? .null : .string(OutsideText.shown(file.name, max: 4 * Int(MAXPATHLEN)))
            one["readable"] = file.canRead.map { .bool($0) }
            one["writable"] = file.canWrite.map { .bool($0) }
            return .object(one)
        }, of: all.count)
        answer.put("sockets", count([.socket]))
        answer.put("pipes", count([.pipe]))
        answer.put("others", count([.sharedMemory, .queue, .other]))
        if reading.isCut || reading.total > reading.files.count { answer.miss("the rest of the files", "the program has more than Prosper reads at once") }
        return answer.json
    }

    // MARK: procs.sample

    /// One at a time: a program stands still for moments in each.
    private static var isSampling = false
    private static func ended(_ id: ProcessIdentity) -> String { "the program with the number \(id.pid) ended while it was read" }

    static func sample(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let target = try ProcessTarget(args), seconds = try ProcessQuery.whole(args, "seconds", 1...5) ?? 1
        guard !isSampling else { throw ControlError("another sample is still being taken: try again in a few seconds", code: "busy") }
        isSampling = true
        defer { isSampling = false }
        let reader = ControlProcesses.reader
        let (id, rows) = try await ControlProcesses.own(target) { _, _ in
            var table = reader.table()
            return table.read()
        }
        guard let rows else { throw ControlError(ControlProcesses.noList) }
        guard let row = rows.first(where: { $0.id == id }) else { throw ControlError(ended(id)) }
        if let why = ControlProcessActs.mustRun(row, rows) { throw ControlError("no sample of the program with the number \(id.pid), for it would stand still: \(why)") }
        // Its folder is gone when it returns, also after a cancel; what it holds is given to nobody else.
        let took = await sampler().take(id, seconds: seconds)
        guard ControlProcesses.isOn() else { throw ControlError(ControlProcesses.off) }
        switch took {
        case .found(let result):
            let (text, isCut) = Self.text(result.bytes, home: home())
            var answer = ProcessAnswerObject(id)
            answer.put("text", .string(text))
            answer.put("truncated", .bool(isCut))
            return answer.json
        case .ended: throw ControlError(ended(id))
        case .stopped: throw ControlError("the caller has gone: the sample was thrown away")
        case .refused(let words): throw ControlError(ProcessTarget.refused + (words.isEmpty ? "" : ": \(withoutHome(words, home()))"))
        case .late(let most): throw ControlError("the sample was not done after \(most) seconds and was thrown away")
        case .unsure: throw ControlError("macOS did not say whether it is still the same program, so its sample was thrown away")
        case .notStarted: throw ControlError("the sample could not be started")
        case .noReport: throw ControlError("the sample came without a report")
        }
    }

    /// Whole lines of at most `most` bytes, each cleaned as in the window.
    nonisolated static func text(_ bytes: Data, home: String, most: Int = mostText) -> (text: String, isCut: Bool) {
        // A path in the home folder gets shorter, so more is read than is told; the last line of a part may be half a one.
        var rest = bytes.prefix(4 * most)[...], out = "", isCut = rest.count < bytes.count
        while !rest.isEmpty {
            let end = rest.firstIndex(of: 10)
            if end == nil, isCut { break }
            let line = withoutHome(ProcessText.shown(String(decoding: rest[..<(end ?? rest.endIndex)], as: UTF8.self)), home) + "\n"
            guard out.utf8.count + line.utf8.count <= most else { isCut = true; break }
            out += line
            rest = end.map { rest[rest.index(after: $0)...] } ?? rest[rest.endIndex...]
        }
        return (out, isCut)
    }

    /// "/Users/example/api" is "~/api"; "/Users/example2" is somebody else's.
    nonisolated static func withoutHome(_ text: String, _ home: String) -> String {
        guard home.count > 1 else { return text }
        var out = "", rest = text[...]
        while let hit = rest.range(of: home) {
            let isWhole = rest[hit.upperBound...].first.map { !($0.isLetter || $0.isNumber || "._-".contains($0)) } ?? true
            out += rest[..<hit.lowerBound] + (isWhole ? "~" : home)
            rest = rest[hit.upperBound...]
        }
        return out + rest
    }
}

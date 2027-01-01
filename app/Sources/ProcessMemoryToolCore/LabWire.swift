import Darwin
import Foundation
import ProcessMemoryCore
import ProsperAppStageCore

/// #3053: what Prosper and its memory tool say to each other, in the frames of StageFrame over one socket pair.
package enum LabMessage: Equatable, Sendable {
    /// The tool's first word, once it has proven Prosper (StagePeer). Whatever Prosper says before it is refused.
    case ask
    /// Prosper's first word, once it has proven the tool. Once only.
    case open(LabOpen)
    case opened(pageSize: UInt32)
    /// `set` 0: ends the opening, or whatever runs. #3600: else the search of this set, and nothing else.
    case cancel(set: UInt32 = 0)
    case call(UInt32, LabCall)
    case reply(UInt32, LabReply)
    case news(LabNews)
    case stop
    case stopped
    case failed(LabFailure)

    /// #3068, G1: all that still counts from a tool that is gone.
    var isLastWord: Bool {
        switch self {
        case .failed, .stopped: true
        case .ask, .open, .opened, .cancel, .call, .reply, .news, .stop: false
        }
    }
}

package enum LabWire {
    /// No tool has shipped. From the first signed one on (#3363) every change of what goes over the wire raises
    /// it: a new call or answer, another field, another limit.
    /// #3435 raised it before that: three new kinds of a rule, and what their hits say.
    /// #3451: pausing. #3467: the map of pointers.
    /// #3458: the search to compare with, repeating, and what made room; #3457: a held value that is only some bits of its bytes;
    /// #3478: the paths in the map.
    /// #3496: a formula as a rule, and a word of its own for a repeated search whose base is gone.
    /// #3514: the texts in the memory, and one more open call for them.
    /// #3559: what the tool may do (LabReach), in the opening.
    /// #3560: a word of its own for the end after ten minutes without a call.
    /// 14, #3570: a search, a list of regions and the texts can keep to changed pages, one byte more in the kinds of pages.
    /// 15, #3564: a look for texts says which forms it keeps and whose memory it goes through, a byte each.
    /// 16, #3600: several sets of results, each call and news of a search says which.
    /// 17, #3614: the open file of a map or of a list of paths, which goes along with the first byte of its frame.
    /// 18, #3615: a saved start that goes to the tool with its open file, the starts a search for paths compares with, and what its end says of them.
    /// 19, #3616: a list of paths that goes back to a tool with its open file, and the check of the list that is there.
    /// 20, #3617: all of saved starts that is there goes: letGoStarts.
    package static let version: UInt8 = 21
    /// #3615: saved starts at a time, and the highest number of one.
    package static let mostStarts = PointerComparison.mostMaps
    /// Of one search: no more are kept at a time (ScanShelf).
    package static let mostForgotten = 1000
    /// #3600: sets of results at a time. A fence against a fault of ours, no number a person meets.
    package static let mostSets = 20
    package static let mostPieces = 1000, mostBytes = 1 << 20, mostRows = 1000, mostRegions = 1000
    /// Calls without an answer yet.
    /// Four for the hits, their list and what the person presses, and one that the names of the program use (ProgramToolSource).
    /// #3451: and one that pauses the program or lets it go on, which may wait for macOS.
    /// #3514: and one for the list of texts.
    package static let mostOpen = 7
    /// A number and a locale.
    package static let longestTyped = 64
    /// A text of 256 characters with four bytes each, or 256 bytes in hex with a space between them, which are 767. And the
    /// longest hit, which is such a text in either form (ScanPattern.mostBytes), or several values (ScanTogether.mostStretch).
    package static let longestPattern = 1024, longestHit = 1024
    package static let longestAsker = 512
    /// Of the texts in the memory: characters of four bytes at most.
    package static let longestFilter = 4 * MemoryTextsWish.longestTyped
    /// The longest frame to the tool: changes of 256 KB in all with as many expected bytes, 12 bytes before each of the 256,
    /// and what is around them.
    package static let longestCall = 2 * MemoryChange.mostBytes + 8192
    /// The longest from it: 1 MB in 1,000 pieces, each with 5 bytes before it, and what is around them. Or 1 MB of rows
    /// (LabWork.answer). Or a page of loaded files, each with 13 bytes and its path.
    package static let longestReply = mostBytes + 8192

    /// Bytes. A formula is counted in characters, of four bytes at most.
    static func longestFirst(_ kind: RuleKind, _ subject: LabSubject) -> Int {
        if kind == .formula { return 4 * ScanFormula.lengthLimit }
        return switch subject {
        case .number, .allNumbers: longestTyped
        case .text, .bytes, .bits, .together: longestPattern
        }
    }

    /// What a row takes in the frame.
    static func size(_ row: LabRow) -> Int { 8 + says(row).count + 1 + 4 + row.old.count + 1 + (row.now.map { 4 + $0.count } ?? 0) }

    /// Without the file of `handed`: LabOutbox sends that along.
    package static func frame(_ message: LabMessage) -> [UInt8] {
        let (kind, rest): (UInt8, [UInt8]) = switch message {
        case .ask: (1, [])
        case .open(let o): (2, self.open(o))
        case .opened(let size): (3, bytes(size))
        case .cancel(let set): (4, bytes(set))
        case .call(let number, let call): (5, bytes(number) + self.call(call))
        case .reply(let number, let reply): (6, bytes(number) + self.reply(reply))
        case .news(let news): (7, self.news(news))
        case .stop: (8, [])
        case .stopped: (9, [])
        case .failed(let why): (10, [why.rawValue])
        }
        return StageFrame.wrap([version, kind] + rest)
    }

    private static func open(_ open: LabOpen) -> [UInt8] {
        var out = bytes(UInt32(bitPattern: open.target.pid))
        out += bytes(open.target.unique)
        out += bytes(open.target.version)
        out.append(open.session.rawValue)
        out.append(open.reach.rawValue)
        out += text(open.target.path)
        out += text(open.asker)
        return out
    }

    private static func pieces(_ pieces: [LabPiece]) -> [UInt8] {
        var out = bytes(UInt32(clamping: pieces.count))
        for piece in pieces {
            out += bytes(piece.address)
            out += bytes(piece.count)
        }
        return out
    }

    private static func call(_ call: LabCall) -> [UInt8] {
        switch call {
        case .regions(let filter, let from): [1] + flags(filter) + bytes(from)
        case .readMany(let pieces): [2] + self.pieces(pieces)
        case .scanStart(let rule, let step, let filter, let range, let ending, let set, let isSmall):
            [3] + bytes(set) + [isSmall ? 1 : 0] + flags(filter) + bytes(UInt32(step)) + bytes(range.start) + bytes(range.end) + self.ending(ending) + self.rule(rule)
        case .scanNext(let rule, let base, let repeats, let set): [4] + bytes(set) + bytes(base) + [repeats ? 1 : 0] + self.rule(rule)
        case .scanUndo(let set): [5] + bytes(set)
        case .results(let from, let count, let base, let set): [6] + bytes(set) + bytes(from) + bytes(UInt32(count)) + bytes(base)
        case .forget(let set): [7] + bytes(set)
        case .askToChange: [8]
        case .takeBack: [9]
        case .change(let list): [10] + changes(list)
        case .hold(let rows): [11] + holds(rows)
        case .letGo(let ids): [12] + bytes(UInt32(clamping: ids.count)) + ids.flatMap { bytes($0) }
        case .modulesStamp: [13]
        case .modules(let from): [14] + bytes(from)
        case .pause: [15]
        case .goOn: [16]
        case .mapStart(let wish): [17, UInt8(clamping: wish.step), (wish.readOnlyToo ? 1 : 0) | (wish.mappedFiles ? 2 : 0) | (wish.systemLibraries ? 4 : 0)]
        case .pathsStart(let wish, let starts): [18] + bytes(wish.target) + settings(wish.settings) + [UInt8(clamping: starts.count)] + starts.flatMap { bytes($0) }
        case .pathsAnswer(let number, let goOn): [19] + bytes(number) + [goOn ? 1 : 0]
        case .paths(let from, let count, let size): [20] + bytes(from) + bytes(count) + [size]
        case .textsStart(let wish): [21] + bytes(wish.number) + [wish.forms.rawValue, wish.memory.rawValue] + flags(wish.filter) + [UInt8(clamping: wish.least)] + text(wish.typed)
        case .textsStop(let keeps): [22, keeps ? 1 : 0]
        case .texts(let number, let from, let count): [23] + bytes(number) + bytes(from) + bytes(count)
        case .dropSet(let set): [24] + bytes(set)
        case .handMap(let address): [25] + bytes(address)
        case .handPaths: [26]
        case .takeStart(let number, let address, let handed): [27] + bytes(number) + bytes(address) + bytes(handed.size)
        case .takePaths(let handed): [28] + bytes(handed.size)
        case .checkPaths(let address): [29] + bytes(address)
        case .letGoStarts(let restToo): [30, restToo ? 1 : 0]
        case .pathsGoOn(let starts): [31, UInt8(clamping: starts.count)] + starts.flatMap { bytes($0) }
        }
    }

    /// #3478: a number a search cannot have goes over as another one it cannot have.
    private static func settings(_ s: PointerSearchSettings) -> [UInt8] {
        func whole(_ number: Int) -> [UInt8] { bytes(UInt64(clamping: number)) }
        let marks: [Bool] = [s.stopsAtStart, s.startsInProgram, s.startsInOwnLibraries, s.startsInAppleLibraries, s.negativeOffsets, s.offsetsPerStep != nil]
        var out: [UInt8] = [marks.enumerated().reduce(0) { $0 | ($1.element ? 1 << UInt8($1.offset) : 0) }]
        out += [UInt8(clamping: s.depth), UInt8(clamping: s.step)] + bytes(s.largestOffset)
        if let most = s.offsetsPerStep { out += whole(most) }
        out += [UInt8(clamping: s.lastOffsets.count)] + s.lastOffsets.flatMap { bytes($0) }
        out += bytes(s.lastOffsetDifference) + bytes(s.lowestStart) + bytes(s.highestStart)
        return out + whole(s.mostPaths)
    }

    private static func paths(_ page: MemoryPathsPage) -> [UInt8] {
        var out = bytes(UInt32(clamping: page.count)) + bytes(UInt32(clamping: page.libraries.count))
        for library in page.libraries { out += text(library.name) + [library.isProgram ? 1 : 0] }
        out += bytes(UInt32(clamping: page.rows.count))
        for row in page.rows {
            out += bytes(UInt32(clamping: row.library)) + bytes(row.distance)
            out += [UInt8(clamping: row.offsets.count)] + row.offsets.flatMap { bytes($0) }
            switch row.now {
            case .at(let address, let read): out += [1] + bytes(address) + part(read)
            case .broken(let step): out += [2, UInt8(clamping: step)]
            }
        }
        return out
    }

    /// #3514: each takes 18 bytes and its text (MemoryTextsHeld.page).
    private static func texts(_ page: MemoryTextsPage) -> [UInt8] {
        var out = bytes(page.number) + bytes(UInt32(clamping: page.count)) + bytes(UInt32(clamping: page.rows.count))
        for row in page.rows {
            out += bytes(row.address) + bytes(row.length) + [row.form == .utf8 ? 1 : 2]
            switch row.now {
            case .text(let shown): out += [1] + bytes(UInt32(clamping: shown.count)) + shown
            case .noText: out.append(2)
            case .unreadable: out.append(3)
            }
        }
        return out
    }

    /// One length for the new bytes and the expected ones; LabCall.fits says they have the same.
    private static func changes(_ list: [MemoryChange]) -> [UInt8] {
        var out = bytes(UInt32(clamping: list.count))
        for change in list {
            out += bytes(change.address)
            out += bytes(UInt32(clamping: change.new.count))
            out += change.new
            out += change.expected
        }
        return out
    }

    /// The way, then the type of a number, an empty one beside the other ways; then the mask of bits, with its length.
    private static func holds(_ rows: [MemoryHold]) -> [UInt8] {
        var out = bytes(UInt32(clamping: rows.count))
        for row in rows {
            let (way, type, mask): (UInt8, String, [UInt8]?) = switch row.way {
            case .exactly: (1, "", nil)
            case .onlyGrows(let type): (2, type.rawValue, nil)
            case .onlyFalls(let type): (3, type.rawValue, nil)
            case .onlyBits(let mask): (4, "", mask)
            }
            out += bytes(row.id)
            out += bytes(row.address)
            out.append(way)
            out += text(type)
            if let mask { out += bytes(UInt32(clamping: mask.count)) + mask }
            out += bytes(UInt32(clamping: row.bytes.count))
            out += row.bytes
        }
        return out
    }

    private static func changed(_ list: [MemoryChanged]) -> [UInt8] {
        var out = bytes(UInt32(clamping: list.count))
        for one in list {
            switch one {
            case .written(let old): out += [1] + part(old)
            case .otherBytes(let now): out += [2] + part(now)
            case .notWritable(let why): out += [3, why.rawValue]
            case .notConfirmed(let now): out += [4] + part(now)
            }
        }
        return out
    }

    private static func reply(_ reply: LabReply) -> [UInt8] {
        var out: [UInt8]
        switch reply {
        case .regions(let r):
            out = [1] + bytes(r.count) + bytes(r.bytes)
            out.append(r.isWhole ? 1 : 0)
            out += bytes(UInt32(clamping: r.regions.count))
            for region in r.regions {
                out += bytes(region.memory.start)
                out += bytes(region.memory.size)
                out += bytes(UInt32(bitPattern: region.protection))
                out += bytes(region.tag)
            }
        case .pieces(let pieces):
            out = [2] + bytes(UInt32(clamping: pieces.count))
            for piece in pieces { out += part(piece) }
        case .started: out = [3]
        case .undone(let hits): out = [4] + self.hits(hits)
        case .results(let rows):
            out = [5] + bytes(UInt32(clamping: rows.count))
            for row in rows {
                out += bytes(row.address)
                out += says(row)
                out += part(row.old)
                out += part(row.now)
            }
        case .refused(let why): out = [6, why.rawValue]
        case .forgotten: out = [7]
        case .asking: out = [8]
        case .takenBack: out = [9]
        case .changed(let list): out = [10] + changed(list)
        case .holding(let count): out = [11] + bytes(count)
        case .modulesStamp(let stamp): out = [12] + bytes(stamp)
        case .modules(let page): out = [13] + modules(page)
        case .changing: out = [14]
        case .paused(let isPaused): out = [15, isPaused ? 1 : 0]
        case .heard: out = [16]
        case .paths(let page): out = [17] + paths(page)
        case .texts(let page): out = [18] + texts(page)
        case .handed(let handed): out = [19] + bytes(handed.size)
        case .startTaken(let isOtherBuild): out = [20, isOtherBuild ? 1 : 0]
        case .pathsTaken(let count, let depth, let isOtherBuild): out = [21] + bytes(count) + [depth, isOtherBuild ? 1 : 0]
        }
        return out
    }

    /// Its moment and size, which shared cache, then the files.
    private static func modules(_ page: ProgramModulePage) -> [UInt8] {
        var out = bytes(page.stamp) + bytes(UInt32(clamping: page.count))
        out.append(page.cache == nil ? 0 : 1)
        if let cache = page.cache { out += withUnsafeBytes(of: cache.id.uuid) { Array($0) } + bytes(cache.slide) }
        out += bytes(UInt32(clamping: page.files.count))
        for file in page.files {
            out += bytes(file.header)
            out.append(file.isMain ? 1 : 0)
            out += text(file.path)
        }
        return out
    }

    private static func news(_ news: LabNews) -> [UInt8] {
        switch news {
        case .progress(let done, let all, let set): [1] + bytes(set) + bytes(done) + bytes(all)
        case .scanDone(let hits, let set): [2] + bytes(set) + self.hits(hits)
        case .scanStopped(let why, let limit, let set): [3] + bytes(set) + [why.rawValue] + bytes(limit)
        case .mayChange(let how): [4, how.rawValue]
        case .letGo(let id, let why): [5] + bytes(id) + [why.rawValue]
        case .mapProgress(let p): [6] + bytes(p.done) + bytes(p.all) + bytes(p.pointers)
        case .mapMade(let made): [7] + bytes(made.pointers) + bytes(made.size) + [made.hasGaps ? 1 : 0, made.hasLoaded ? 1 : 0]
        case .mapStopped(let why, let limit): [8, why.rawValue] + bytes(limit)
        case .repeated(let hits, let set): [9] + bytes(set) + self.hits(hits)
        case .forgot(let numbers, let set): [10] + bytes(set) + bytes(UInt32(clamping: numbers.count)) + numbers.flatMap { bytes($0) }
        case .pathsProgress(let p): [11] + bytes(p.addresses) + bytes(p.paths) + bytes(p.share)
        case .pathsAsk(let ask): [12] + bytes(ask.number) + [ask.why.rawValue] + bytes(ask.limit) + bytes(ask.paths)
        case .pathsFound(let found): [13] + bytes(found.count) + [found.end.rawValue] + bytes(found.missing) + bytes(found.changed) + [found.restAt == nil ? 0 : 1] + (found.restAt.map { bytes($0) } ?? [])
        case .pathsStopped(let why, let limit): [14, why.rawValue] + bytes(limit)
        case .textsProgress(let p): [15] + bytes(p.number) + bytes(p.done) + bytes(p.all) + bytes(p.texts)
        case .textsFound(let found): [16] + bytes(found.number) + bytes(found.count) + [found.end.rawValue] + bytes(found.notRead)
        case .textsStopped(let number, let why): [17] + bytes(number) + [why.rawValue]
        case .checkProgress(let p): [18] + bytes(p.done) + bytes(p.all) + bytes(p.kept)
        case .pathsChecked(let c): [19] + bytes(c.before) + bytes(c.kept) + bytes(c.missing) + bytes(c.changed)
        case .checkStopped(let why, let limit): [20, why.rawValue] + bytes(limit)
        }
    }

    private static func hits(_ h: LabHits) -> [UInt8] { bytes(h.count) + bytes(h.notReadBytes) + bytes(h.dropped) }
    private static func rule(_ r: LabRule) -> [UInt8] {
        var out: [UInt8] = [r.subject.rawValue, (r.ignoresCase ? 1 : 0) | (r.isNot ? 2 : 0) | (r.isPercent ? 4 : 0), r.rounding.rawValue]
        for part in [r.kind.rawValue, r.type.rawValue, r.first, r.second, r.locale] { out += text(part) }
        return out
    }
    /// The form of a text, or a detail: one byte says which, and what it needs follows.
    private static func says(_ row: LabRow) -> [UInt8] {
        switch (row.form, row.detail) {
        case (.utf8, _): [1]
        case (.utf16, _): [2]
        case (nil, nil): [0]
        case (nil, .bit(let bit)): [3, UInt8(clamping: bit)]
        case (nil, .types(let types)): [4] + bytes(types.bits)
        case (nil, .parts(let parts)):
            [5] + bytes(UInt32(clamping: parts.count)) + parts.flatMap { bytes(UInt16(clamping: $0.distance)) + bytes(UInt16(clamping: $0.count)) }
        }
    }
    /// Two bits for each kind of page, then two marks; #3570: in a byte of its own, whether only changed pages count.
    private static func flags(_ f: RegionFilter) -> [UInt8] {
        [f.writable.rawValue | f.executable.rawValue << 2 | f.copied.rawValue << 4 | (f.privateOnly ? 64 : 0) | (f.sharedCache ? 128 : 0), f.changedOnly ? 1 : 0]
    }
    /// The number of digits and what they say; two zeros for none.
    private static func ending(_ e: ScanEnding?) -> [UInt8] { [UInt8(e?.digits ?? 0)] + bytes(e?.value ?? 0) }
    /// A mark, then with 1 the length and the bytes.
    private static func part(_ part: [UInt8]?) -> [UInt8] { part.map { [1] + bytes(UInt32(clamping: $0.count)) + $0 } ?? [0] }
    private static func text(_ text: String) -> [UInt8] { bytes(UInt32(clamping: text.utf8.count)) + Array(text.utf8) }
    private static func bytes<N: FixedWidthInteger>(_ n: N) -> [UInt8] { withUnsafeBytes(of: n.bigEndian) { Array($0) } }
}

/// Takes any bytes in any pieces. After the first problem it stays broken, as StageDecoder.
///
/// #3614: a file belongs to the frame whose first byte it came with. A problem are: a file anywhere else, a second one in a read, one with a
/// message that has none, and a message that needs one without it. Then every file here is let go, which closes it.
package struct LabDecoder: StageTakingFiles, Sendable, SizesOnly {
    /// Each with its place in `kept`.
    private var files: [(at: Int, file: StageFile)] = []
    private var kept: [UInt8] = []
    private var problem: StageDecoder.Problem?
    private let longest: Int
    package var onlyLastWords = false

    /// `longest`: LabWire.longestCall in the tool, LabWire.longestReply in Prosper.
    package init(longest: Int) { self.longest = longest }

    package var isEmpty: Bool { kept.isEmpty }
    package var sizes: String { "\(kept.count) bytes" }
    package mutating func push(_ bytes: [UInt8]) { if problem == nil { kept += bytes } }
    package mutating func push(_ load: StageLoad) {
        guard problem == nil else { return }
        switch load.cargo {
        case .none: break
        case .one(let file): files.append((kept.count, file))
        case .tooMuch: return (problem, kept, files) = (.payload, [], [])
        }
        kept += load.bytes
    }
    /// The pipe has ended: no file is held for a message that will not come.
    package mutating func close() { (kept, files) = ([], []) }

    package mutating func next() throws(StageDecoder.Problem) -> LabMessage? {
        if let problem { throw problem }
        do throws(StageDecoder.Problem) {
            while let message = try read() {
                if !onlyLastWords || message.isLastWord { return message }   // else its file goes here too
            }
            // The frame at the front is not whole, so all that came behind its first byte is a part of it.
            guard files.allSatisfy({ $0.at == 0 }) else { throw .payload }
            return nil
        } catch {
            (problem, kept, files) = (error, [], [])
            throw error
        }
    }

    /// The one that came with the frame of so many bytes that was just taken from the front.
    private mutating func file(of count: Int) throws(StageDecoder.Problem) -> StageFile? {
        var mine: StageFile?
        while let first = files.first, first.at < count {
            guard first.at == 0, mine == nil else { throw .payload }
            mine = first.file
            files.removeFirst()
        }
        for index in files.indices { files[index].at -= count }
        return mine
    }

    private mutating func read() throws(StageDecoder.Problem) -> LabMessage? {
        guard let length = try StageFrame.length(kept, longest: longest),
              let body = try StageFrame.cut(&kept, length: length, version: LabWire.version) else { return nil }
        var parts = LabParts(bytes: body, at: 2, gift: try file(of: 4 + length))
        let message: LabMessage
        switch body[1] {
        case 1: message = .ask
        case 2:
            let pid = pid_t(bitPattern: try parts.number(UInt32.self)), unique = try parts.number(UInt64.self), version = try parts.number(UInt32.self)
            guard let session = LabSession(rawValue: try parts.byte()) else { throw .payload }
            guard let reach = LabReach(rawValue: try parts.byte()) else { throw .payload }
            let path = try parts.text(StageWire.longestPath)
            guard StageWire.isPath(path) else { throw .payload }
            message = .open(LabOpen(target: LabTarget(pid: pid, unique: unique, version: version, path: path), asker: try parts.text(LabWire.longestAsker), session: session, reach: reach))
        case 3: message = .opened(pageSize: try parts.number(UInt32.self))
        case 4: message = .cancel(set: try parts.number(UInt32.self))
        case 5:
            let number = try parts.number(UInt32.self), call = try parts.call()
            guard call.fits else { throw .payload }
            message = .call(number, call)
        case 6: message = .reply(try parts.number(UInt32.self), try parts.reply())
        case 7: message = .news(try parts.news())
        case 8: message = .stop
        case 9: message = .stopped
        case 10: message = .failed(try parts.named(LabFailure.self))
        default: throw .kind
        }
        guard parts.isEmpty else { throw .payload }
        return message
    }
}

/// The fields of one frame, from the front, and the file that came with it. Never reads past its end.
private struct LabParts: SizesOnly {
    typealias Problem = StageDecoder.Problem
    let bytes: [UInt8]
    var at: Int
    /// nil also once the message that needs it has it.
    var gift: StageFile?
    var isEmpty: Bool { at == bytes.count && gift == nil }
    var sizes: String { "\(bytes.count) bytes" }

    mutating func take(_ count: Int) throws(Problem) -> ArraySlice<UInt8> {
        guard count >= 0, count <= bytes.count - at else { throw .payload }
        defer { at += count }
        return bytes[at..<at + count]
    }
    mutating func number<N: FixedWidthInteger & UnsignedInteger>(_: N.Type) throws(Problem) -> N {
        try take(N.bitWidth / 8).reduce(N(0)) { $0 << 8 | N($1) }
    }
    mutating func byte() throws(Problem) -> UInt8 { try number(UInt8.self) }
    mutating func flag() throws(Problem) -> Bool {
        switch try byte() {
        case 0: false
        case 1: true
        default: throw .payload
        }
    }
    /// A number of things, or of bytes.
    mutating func count(_ most: Int) throws(Problem) -> Int {
        let said = try number(UInt32.self)
        guard said <= UInt32(clamping: most) else { throw .payload }
        return Int(said)
    }
    /// Exactly what was sent, or nothing: a scan looks for these very bytes.
    mutating func text(_ most: Int) throws(Problem) -> String {
        let bytes = try take(try count(most)), text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.elementsEqual(bytes) else { throw .payload }
        return text
    }
    mutating func named<T: RawRepresentable>(_: T.Type) throws(Problem) -> T where T.RawValue == UInt8 {
        guard let value = T(rawValue: try byte()) else { throw .payload }
        return value
    }
    mutating func part(_ most: Int) throws(Problem) -> [UInt8]? { try flag() ? Array(try take(try count(most))) : nil }
    mutating func filter() throws(Problem) -> RegionFilter {
        let bits = try byte()
        guard let writable = PageNeed(rawValue: bits & 3), let executable = PageNeed(rawValue: bits >> 2 & 3),
              let copied = PageNeed(rawValue: bits >> 4 & 3) else { throw .payload }
        var filter = RegionFilter()
        (filter.writable, filter.executable, filter.copied) = (writable, executable, copied)
        (filter.privateOnly, filter.sharedCache) = (bits & 64 != 0, bits & 128 != 0)
        filter.changedOnly = try flag()
        return filter
    }
    mutating func ending() throws(Problem) -> ScanEnding? {
        let digits = try byte(), value = try number(UInt16.self)
        if digits == 0, value == 0 { return nil }
        guard let ending = ScanEnding(value, digits: Int(digits)) else { throw .payload }
        return ending
    }
    /// Known values only. Whether they go together is for LabWork to say (LabRule.makesSense).
    mutating func rule() throws(Problem) -> LabRule {
        let most = LabWire.longestTyped, subject = try named(LabSubject.self), marks = try byte(), rounding = try named(DecimalRounding.self)
        guard marks < 8, let kind = RuleKind(rawValue: try text(most)), let type = ValueType(rawValue: try text(most)) else { throw .payload }
        return LabRule(kind, type, subject: subject, first: try text(LabWire.longestFirst(kind, subject)), second: try text(most),
                       ignoresCase: marks & 1 != 0, isNot: marks & 2 != 0, isPercent: marks & 4 != 0, rounding: rounding, locale: try text(most))
    }
    /// What a row says beside its bytes. Values only that a scan can give.
    mutating func says() throws(Problem) -> (form: TextForm?, detail: ScanDetail?) {
        switch try byte() {
        case 0: return (nil, nil)
        case 1: return (.utf8, nil)
        case 2: return (.utf16, nil)
        case 3:
            let bit = try byte()
            guard bit < 8 else { throw .payload }
            return (nil, .bit(Int(bit)))
        case 4:
            guard let types = ScanTypes(bits: try number(UInt16.self)) else { throw .payload }
            return (nil, .types(types))
        case 5:
            var parts: [ScanPart] = []
            for _ in 0..<(try count(ScanTogether.mostValues)) {
                let part = ScanPart(distance: Int(try number(UInt16.self)), count: Int(try number(UInt16.self)))
                guard part.distance + part.count <= ScanTogether.mostStretch else { throw .payload }
                parts.append(part)
            }
            return (nil, .parts(parts))
        default: throw .payload
        }
    }
    mutating func hits() throws(Problem) -> LabHits {
        LabHits(count: try number(UInt64.self), notReadBytes: try number(UInt64.self), dropped: try number(UInt64.self))
    }

    mutating func way() throws(Problem) -> MemoryHold.Way {
        let way = try byte(), name = try text(LabWire.longestTyped)
        if way == 1, name.isEmpty { return .exactly }
        // Whether it is as long as the bytes, and not empty, `MemoryHold.fits` says at both ends.
        if way == 4, name.isEmpty { return .onlyBits(Array(try take(try count(MemoryHold.longest)))) }
        guard way == 2 || way == 3, let type = ValueType(rawValue: name) else { throw .payload }
        return way == 2 ? .onlyGrows(type) : .onlyFalls(type)
    }
    /// What became of one change.
    mutating func changed() throws(Problem) -> MemoryChanged {
        let kind = try byte()
        if kind == 3 { return .notWritable(try named(MemoryObstacle.self)) }
        let bytes = try part(MemoryChange.longest)
        switch (kind, bytes) {
        case (1, let old?): return .written(old: old)
        case (2, let now?): return .otherBytes(now)
        case (4, let now): return .notConfirmed(now: now)
        default: throw .payload
        }
    }

    mutating func call() throws(Problem) -> LabCall {
        switch try byte() {
        case 1: return .regions(try filter(), from: try number(UInt32.self))
        case 2:
            var pieces: [LabPiece] = []
            for _ in 0..<(try count(LabWire.mostPieces)) { pieces.append(LabPiece(address: try number(UInt64.self), count: try number(UInt32.self))) }
            return .readMany(pieces)
        case 3:
            let set = try number(UInt32.self), isSmall = try flag(), filter = try filter()
            guard let step = UInt16(exactly: try number(UInt32.self)) else { throw .payload }
            let range = ScanRange(start: try number(UInt64.self), end: try number(UInt64.self)), ending = try ending()
            return .scanStart(try rule(), step: step, filter, range: range, ending: ending, set: set, isSmall: isSmall)
        case 4:
            let set = try number(UInt32.self), base = try number(UInt32.self), repeats = try flag()
            return .scanNext(try rule(), base: base, repeats: repeats, set: set)
        case 5: return .scanUndo(set: try number(UInt32.self))
        case 6:
            let set = try number(UInt32.self), from = try number(UInt64.self)
            guard let count = UInt16(exactly: try number(UInt32.self)) else { throw .payload }
            return .results(from: from, count: count, base: try number(UInt32.self), set: set)
        case 7: return .forget(set: try number(UInt32.self))
        case 8: return .askToChange
        case 9: return .takeBack
        case 10:
            var list: [MemoryChange] = []
            for _ in 0..<(try count(MemoryChange.most)) {
                let address = try number(UInt64.self), length = try count(MemoryChange.longest)
                let new = Array(try take(length)), expected = Array(try take(length))
                list.append(MemoryChange(address: address, new: new, expected: expected))
            }
            return .change(list)
        case 11:
            var rows: [MemoryHold] = []
            for _ in 0..<(try count(MemoryHold.most)) {
                let id = try number(UInt32.self), address = try number(UInt64.self), way = try way()
                rows.append(MemoryHold(id: id, address: address, bytes: Array(try take(try count(MemoryHold.longest))), way: way))
            }
            return .hold(rows)
        case 12:
            var ids: [UInt32] = []
            for _ in 0..<(try count(MemoryHold.most)) { ids.append(try number(UInt32.self)) }
            return .letGo(ids)
        case 13: return .modulesStamp
        case 14: return .modules(from: try number(UInt32.self))
        case 15: return .pause
        case 16: return .goOn
        case 17:
            // Which steps there are is for LabWork to say (makesSense).
            let step = Int(try byte()), marks = try byte()
            guard marks < 8 else { throw .payload }
            return .mapStart(MemoryMapWish(step: step, readOnlyToo: marks & 1 != 0, mappedFiles: marks & 2 != 0, systemLibraries: marks & 4 != 0))
        case 18:
            let wish = MemoryPathsWish(target: try number(UInt64.self), settings: try settings())
            return .pathsStart(wish, starts: try starts())
        case 19: return .pathsAnswer(try number(UInt32.self), goOn: try flag())
        case 20: return .paths(from: try number(UInt64.self), count: try number(UInt16.self), bytes: try byte())
        case 21:
            // Which lengths there are, and that there is a form and a kind of memory, is for LabWork to say (makesSense).
            let number = try self.number(UInt32.self), forms = TextForms(rawValue: try byte()), memory = MemoryKinds(rawValue: try byte())
            guard forms.isSubset(of: .all), memory.isSubset(of: .all) else { throw .payload }
            let filter = try self.filter(), least = Int(try byte())
            return .textsStart(MemoryTextsWish(number: number, forms: forms, memory: memory, filter: filter, least: least, typed: try text(LabWire.longestFilter)))
        case 22: return .textsStop(keeps: try flag())
        case 23: return .texts(number: try number(UInt32.self), from: try number(UInt64.self), count: try number(UInt16.self))
        case 24: return .dropSet(try number(UInt32.self))
        case 25: return .handMap(try number(UInt64.self))
        case 26: return .handPaths
        case 27: return .takeStart(try number(UInt32.self), address: try number(UInt64.self), try handed())
        case 28: return .takePaths(try handed())
        case 29: return .checkPaths(try number(UInt64.self))
        case 30: return .letGoStarts(restToo: try flag())
        case 31: return .pathsGoOn(starts: try starts())
        default: throw .payload
        }
    }
    /// How many there may be is for `fits` to say.
    mutating func starts() throws(Problem) -> [UInt32] {
        var starts: [UInt32] = []
        for _ in 0..<(try byte()) { starts.append(try number(UInt32.self)) }
        return starts
    }

    mutating func wholeNumber() throws(Problem) -> Int {
        guard let number = Int(exactly: try number(UInt64.self)) else { throw .payload }
        return number
    }
    /// #3478: whether a search can have them is for LabWork to say (makesSense); no more known offsets than any has.
    mutating func settings() throws(Problem) -> PointerSearchSettings {
        var settings = PointerSearchSettings()
        let marks = try byte()
        guard marks < 64 else { throw .payload }
        (settings.stopsAtStart, settings.startsInProgram, settings.startsInOwnLibraries) = (marks & 1 != 0, marks & 2 != 0, marks & 4 != 0)
        (settings.startsInAppleLibraries, settings.negativeOffsets) = (marks & 8 != 0, marks & 16 != 0)
        settings.depth = Int(try byte())
        settings.step = Int(try byte())
        settings.largestOffset = try number(UInt64.self)
        settings.offsetsPerStep = marks & 32 != 0 ? try wholeNumber() : nil
        settings.lastOffsets = try offsets()
        settings.lastOffsetDifference = try number(UInt64.self)
        settings.lowestStart = try number(UInt64.self)
        settings.highestStart = try number(UInt64.self)
        settings.mostPaths = try wholeNumber()
        return settings
    }
    mutating func offsets() throws(Problem) -> [Int64] {
        let count = Int(try byte())
        guard count <= PointerSearchSettings.depths.upperBound else { throw .payload }
        var offsets: [Int64] = []
        for _ in 0..<count { offsets.append(Int64(bitPattern: try number(UInt64.self))) }
        return offsets
    }
    /// Each row names a library that is there and has as many steps as a path can have.
    mutating func paths() throws(Problem) -> MemoryPathsPage {
        let all = try count(MemoryPathsWish.mostPaths)
        var libraries: [MemoryPathsLibrary] = [], rows: [MemoryPath] = []
        for _ in 0..<(try count(MemoryPathsPage.most)) {
            libraries.append(MemoryPathsLibrary(name: try text(MemoryPathsPage.longestName), isProgram: try flag()))
        }
        for _ in 0..<(try count(MemoryPathsPage.most)) {
            let library = Int(try number(UInt32.self)), distance = try number(UInt64.self), offsets = try offsets(), now: MemoryPath.Now
            switch try byte() {
            case 1: now = .at(try number(UInt64.self), try part(MemoryPathsPage.mostBytes))
            case 2: now = .broken(step: Int(try byte()))
            default: throw .payload
            }
            let row = MemoryPath(library: library, distance: distance, offsets: offsets, now: now)
            guard row.fits(libraries.count) else { throw .payload }
            rows.append(row)
        }
        return MemoryPathsPage(count: all, libraries: libraries, rows: rows)
    }

    /// #3514: each row is one that a program can have, and there are no more than were found.
    mutating func texts() throws(Problem) -> MemoryTextsPage {
        let number = try self.number(UInt32.self), all = try count(MemoryTextsLimits.mostTexts)
        var rows: [MemoryText] = []
        for _ in 0..<(try count(min(all, MemoryTextsPage.most))) {
            let address = try self.number(UInt64.self), length = try self.number(UInt32.self), form: TextForm, now: MemoryText.Now
            switch try byte() {
            case 1: form = .utf8
            case 2: form = .utf16
            default: throw .payload
            }
            switch try byte() {
            case 1: now = .text(Array(try take(try count(MemoryText.mostShown))))
            case 2: now = .noText
            case 3: now = .unreadable
            default: throw .payload
            }
            let row = MemoryText(address: address, length: length, form: form, now: now)
            guard row.fits else { throw .payload }
            rows.append(row)
        }
        return MemoryTextsPage(number: number, count: all, rows: rows)
    }

    mutating func reply() throws(Problem) -> LabReply {
        switch try byte() {
        case 1:
            let all = try number(UInt32.self), bytes = try number(UInt64.self), isWhole = try flag()
            var regions: [MachRegion] = []
            for _ in 0..<(try count(LabWire.mostRegions)) {
                let memory = MemoryRegion(start: try number(UInt64.self), size: try number(UInt64.self))
                regions.append(MachRegion(memory: memory, protection: vm_prot_t(bitPattern: try number(UInt32.self)), tag: try number(UInt32.self)))
            }
            return .regions(LabRegions(count: all, bytes: bytes, isWhole: isWhole, regions: regions))
        case 2:
            var pieces: [[UInt8]?] = []
            for _ in 0..<(try count(LabWire.mostPieces)) { pieces.append(try part(LabWire.mostBytes)) }
            return .pieces(pieces)
        case 3: return .started
        case 4: return .undone(try hits())
        case 5:
            var rows: [LabRow] = []
            for _ in 0..<(try count(LabWire.mostRows)) {
                let address = try number(UInt64.self), (form, detail) = try says()
                guard let old = try part(LabWire.longestHit) else { throw .payload }
                rows.append(LabRow(address: address, old: old, now: try part(LabWire.longestHit), form: form, detail: detail))
            }
            return .results(rows)
        case 6: return .refused(try named(LabNo.self))
        case 7: return .forgotten
        case 8: return .asking
        case 9: return .takenBack
        case 10:
            var list: [MemoryChanged] = []
            for _ in 0..<(try count(MemoryChange.most)) { list.append(try changed()) }
            return .changed(list)
        case 11: return .holding(try number(UInt32.self))
        case 12: return .modulesStamp(try number(UInt64.self))
        case 13: return .modules(try modules())
        case 14: return .changing
        case 15: return .paused(try flag())
        case 16: return .heard
        case 17: return .paths(try paths())
        case 18: return .texts(try texts())
        case 19: return .handed(try handed())
        case 20: return .startTaken(isOtherBuild: try flag())
        case 21:
            let count = try number(UInt64.self), depth = try byte()
            guard count <= UInt64(MemoryPathsWish.mostPaths), PointerSearchSettings.depths.contains(Int(depth)) else { throw .payload }
            return .pathsTaken(count: count, depth: depth, isOtherBuild: try flag())
        default: throw .payload
        }
    }

    /// The file that came with this frame, for the one message that takes it.
    mutating func handed() throws(Problem) -> LabHanded {
        let size = try number(UInt64.self)
        guard let file = gift else { throw .payload }
        gift = nil
        return LabHanded(size: size, file: file)
    }

    mutating func modules() throws(Problem) -> ProgramModulePage {
        let stamp = try number(UInt64.self), all = try count(ProgramModulePage.mostFiles)
        var cache: ProgramSharedCache?
        if try flag() {
            let id = try take(16).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            cache = ProgramSharedCache(id: id, slide: try number(UInt64.self))
        }
        var files: [ProgramModuleFound] = []
        for _ in 0..<(try count(ProgramModulePage.most)) {
            let header = try number(UInt64.self), isMain = try flag()
            files.append(ProgramModuleFound(path: try text(ProgramModulePage.longestPath), header: header, isMain: isMain))
        }
        return ProgramModulePage(stamp: stamp, count: all, cache: cache, files: files)
    }

    /// #3600: 0 is no set.
    mutating func set() throws(Problem) -> UInt32 {
        let set = try number(UInt32.self)
        guard set != 0 else { throw .payload }
        return set
    }

    mutating func news() throws(Problem) -> LabNews {
        switch try byte() {
        case 1:
            let set = try self.set()
            return .progress(done: try number(UInt64.self), all: try number(UInt64.self), set: set)
        case 2:
            let set = try self.set()
            return .scanDone(try hits(), set: set)
        case 3:
            let set = try self.set()
            return .scanStopped(try named(LabStop.self), limit: try number(UInt64.self), set: set)
        case 4: return .mayChange(try named(MemoryMayChange.self))
        case 5: return .letGo(id: try number(UInt32.self), try named(MemoryObstacle.self))
        case 6: return .mapProgress(try mapProgress())
        case 7: return .mapMade(try mapMade())
        case 8: return .mapStopped(try named(MemoryMapStop.self), limit: try number(UInt64.self))
        case 9:
            let set = try self.set()
            return .repeated(try hits(), set: set)
        case 10:
            let set = try self.set()
            var numbers: [UInt32] = []
            for _ in 0..<(try count(LabWire.mostForgotten)) { numbers.append(try number(UInt32.self)) }
            return .forgot(numbers, set: set)
        case 11: return .pathsProgress(try pathsProgress())
        case 12: return .pathsAsk(try pathsAsk())
        case 13: return .pathsFound(try pathsFound())
        case 14: return .pathsStopped(try named(MemoryPathsStop.self), limit: try number(UInt64.self))
        case 15:
            let now = MemoryTextsProgress(number: try number(UInt32.self), done: try number(UInt64.self), all: try number(UInt64.self), texts: try number(UInt64.self))
            guard now.fits else { throw .payload }
            return .textsProgress(now)
        case 16:
            let number = try self.number(UInt32.self), count = try self.number(UInt64.self), end = try named(MemoryTextsFound.End.self)
            let found = MemoryTextsFound(number: number, count: count, end: end, notRead: try self.number(UInt64.self))
            guard found.fits else { throw .payload }
            return .textsFound(found)
        case 17: return .textsStopped(number: try number(UInt32.self), try named(MemoryTextsStop.self))
        case 18:
            let now = MemoryPathsCheckProgress(done: try number(UInt64.self), all: try number(UInt64.self), kept: try number(UInt64.self))
            guard now.fits else { throw .payload }
            return .checkProgress(now)
        case 19:
            let checked = MemoryPathsChecked(before: try number(UInt64.self), kept: try number(UInt64.self), missing: try number(UInt32.self), changed: try number(UInt32.self))
            guard checked.fits else { throw .payload }
            return .pathsChecked(checked)
        case 20: return .checkStopped(try named(MemoryPathsCheckStop.self), limit: try number(UInt64.self))
        default: throw .payload
        }
    }

    /// #3467: numbers that contradict each other are refused.
    mutating func mapProgress() throws(Problem) -> MemoryMapProgress {
        let now = MemoryMapProgress(done: try number(UInt64.self), all: try number(UInt64.self), pointers: try number(UInt64.self))
        guard now.fits else { throw .payload }
        return now
    }
    mutating func mapMade() throws(Problem) -> MemoryMapMade {
        let made = MemoryMapMade(pointers: try number(UInt64.self), size: try number(UInt64.self), hasGaps: try flag(), hasLoaded: try flag())
        guard made.fits else { throw .payload }
        return made
    }
    /// #3478
    mutating func pathsProgress() throws(Problem) -> MemoryPathsProgress {
        let now = MemoryPathsProgress(addresses: try number(UInt64.self), paths: try number(UInt64.self), share: try number(UInt16.self))
        guard now.fits else { throw .payload }
        return now
    }
    mutating func pathsAsk() throws(Problem) -> MemoryPathsAsk {
        let ask = MemoryPathsAsk(number: try number(UInt32.self), why: try named(MemoryPathsAsk.Why.self), limit: try number(UInt64.self), paths: try number(UInt64.self))
        guard ask.fits else { throw .payload }
        return ask
    }
    mutating func pathsFound() throws(Problem) -> MemoryPathsFound {
        let found = MemoryPathsFound(count: try number(UInt64.self), end: try named(MemoryPathsFound.End.self), missing: try number(UInt32.self), changed: try number(UInt32.self), restAt: try flag() ? try number(UInt16.self) : nil)
        guard found.fits else { throw .payload }
        return found
    }
}

/// What waits to go out, in order. Nobody waits in here: `push` sends what fits and comes back. On one queue only.
/// #3614: the file of a message is held here until the first byte of its frame went, and it with that, or until `close`.
package final class LabOutbox: SizesOnly {
    /// Each with the place of its frame in `bytes`.
    private var files: [(at: Int, file: StageFile)] = []
    private var bytes: [UInt8] = []
    private var sent = 0

    package init() {}
    package var isEmpty: Bool { bytes.isEmpty }
    /// The pipe has ended: nothing more goes out, and no file is held for it.
    package func close() { (bytes, files, sent) = ([], [], 0) }
    package var sizes: String { "\(bytes.count) bytes" }

    /// false: the pipe is broken.
    package func send(_ message: LabMessage, to pipe: Int32) -> Bool {
        switch message {
        case .reply(_, .handed(let handed)), .call(_, .takeStart(_, _, let handed)), .call(_, .takePaths(let handed)): files.append((bytes.count, handed.file))
        default: break
        }
        bytes += LabWire.frame(message)
        return push(to: pipe) != nil
    }

    /// How many bytes went out; nil: the pipe is broken. At most what the pipe holds at a time.
    package func push(to pipe: Int32) -> Int? {
        let from = sent
        while sent < bytes.count, sent - from < Int(StageWire.room) {
            let start = sent, file = files.first.flatMap { $0.at == start ? $0.file : nil }
            // Not past the first byte of the next frame that has a file.
            let end = min(files.first { $0.at > start }?.at ?? bytes.count, start + Int(StageWire.room))
            let (n, error) = bytes.withUnsafeBytes { all in
                if let file { return file.send(UnsafeRawBufferPointer(rebasing: all[start..<end]), to: pipe) }
                let n = Darwin.send(pipe, all.baseAddress.map { $0 + start }, end - start, 0)
                return (n, errno)
            }
            guard n > 0 else {
                guard n < 0, [EAGAIN, EINTR, ENOBUFS].contains(error) else {
                    close()
                    return nil
                }
                break
            }
            if file != nil { files.removeFirst() }
            sent += n
        }
        let out = sent - from
        if sent == bytes.count { (bytes, sent) = ([], 0) }
        return out
    }
}

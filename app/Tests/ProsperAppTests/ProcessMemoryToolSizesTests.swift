import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3401: whatever writes out a value that carries a searched text or bytes of another program sees kinds and sizes.
final class ProcessMemoryToolSizesTests: XCTestCase {
    private static let text = "otter-9317-kelp", bytes = Array(text.utf8), number: UInt64 = 0x0123_4567_89AB_CDEF

    /// All four ways a value is written out. The third is what a debugger shows, the last walks the mirrors.
    private func ways(_ value: Any) -> [(String, String)] {
        var dumped = ""
        dump(value, to: &dumped)
        return [("in a text", "\(value)"), ("describing", String(describing: value)), ("reflecting", String(reflecting: value)), ("dump", dumped)]
    }

    /// What of the secrets stands in it: the text or a part of it, its bytes one after the other, the number.
    private func found(_ text: String) -> [String] {
        let words = text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }.split(separator: " ").map { String($0) }.joined(separator: " ")
        return ["otter", "9317", "kelp", Self.bytes.prefix(4).map { "\($0)" }.joined(separator: " "), "\(Self.number)".dropLast() + "", String(Self.number, radix: 16)].filter(words.contains)
    }

    private func search(_ events: [ScanEvent]) -> MemorySearch? {
        var panel = ScanPanel(locale: Locale(identifier: "en_US")), order: ScanOrder?
        for event in [.program(.opened)] + events + [.search] { order = panel.handle(event) }
        guard case .first(_, let rule, let step, let area)? = order else { return nil }
        return MemorySearch(rule, step: step, area: area, fields: panel.fields, locale: panel.locale)
    }

    /// Each type with a secret in every field that can hold one.
    private func samples() throws -> [String: [Any]] {
        let text = Self.text, bytes = Self.bytes, number = Self.number, hex = String(number, radix: 16)
        let target = LabTarget(pid: 7, unique: number, version: 1, path: "/" + text), open = LabOpen(target: target, asker: text, session: .agent, reach: .lab)
        let rules = [LabRule(.between, .int64, first: "\(number)", second: "\(number)", locale: text), LabRule(.exact, searchText: text), LabRule(.exact, searchBytes: text)]
        let change = MemoryChange(address: number, new: bytes, expected: bytes), changed: [MemoryChanged] = [.written(old: bytes), .otherBytes(bytes), .notWritable(.protected), .notConfirmed(now: bytes), .notConfirmed(now: nil)]
        let holds = [MemoryHold(id: 1, address: number, bytes: bytes), MemoryHold(id: 2, address: number, bytes: littleEndian(number), way: .onlyGrows(.uint64)),
                     MemoryHold(id: 3, address: number, bytes: bytes, way: .onlyBits([UInt8](repeating: 1, count: bytes.count)))]
        let area = ScanRange(start: number, end: number + 1), piece = LabPiece(address: number, count: 4)
        var secret = PointerSearchSettings()
        (secret.lowestStart, secret.lastOffsets) = (number, [Int64(bitPattern: number)])
        let paths = MemoryPathsPage(count: 1, libraries: [MemoryPathsLibrary(name: text, isProgram: true)], rows: [MemoryPath(library: 0, distance: number, offsets: [Int64(bitPattern: number)], now: .at(number, bytes))])
        let look = MemoryTextsWish(number: 1, typed: text), memoryTexts = [MemoryText.Now.text(bytes), .noText, .unreadable].map { MemoryText(address: number, length: 400, form: .utf8, now: $0) }
        let texts = MemoryTextsPage(number: 1, count: 3, rows: memoryTexts)
        let null = Darwin.open("/dev/null", O_RDONLY)
        defer { close(null) }
        let handed = LabHanded(size: 5, file: try XCTUnwrap(StageFile(copying: null)))
        let calls = rules.flatMap { [LabCall.scanStart($0, step: 0, .usual, range: area), .scanNext($0)] } + [.readMany([piece]), .regions(.usual, from: 1), .scanUndo(), .forget(), .results(from: 1, count: 2),
            .askToChange, .takeBack, .change([change]), .hold(holds), .letGo([1]), .modulesStamp, .modules(from: 1), .pause, .goOn, .mapStart(MemoryMapWish()),
            .pathsStart(MemoryPathsWish(target: number, settings: secret)), .pathsAnswer(1, goOn: true), .paths(from: 1, count: 2, bytes: 4),
            .textsStart(look), .textsStop(keeps: true), .texts(number: 1, from: 1, count: 2), .handMap(number), .handPaths,
            .pathsStart(MemoryPathsWish(target: number, settings: secret), starts: [1, 2]), .takeStart(1, address: number, handed), .takePaths(handed), .checkPaths(number), .letGoStarts(restToo: true), .pathsGoOn(starts: [1])]
        let page = ProgramModulePage(stamp: number, count: 2, cache: ProgramSharedCache(id: UUID(), slide: number), files: [ProgramModuleFound(path: "/" + text, header: number, isMain: true)])
        let system = LabSystem(readPort: { _ in (KERN_FAILURE, 0) }, controlPort: { _ in (KERN_FAILURE, 0) })
        let hand = LabHand(TargetIdentity(pid: 7, version: 1), system: system, limits: LabServerLimits(), onNews: { _ in }, onFailure: { _ in })
        let row = LabRow(address: number, old: bytes, now: bytes, form: .utf8), gone = LabRow(address: number, old: bytes, now: nil)
        let regions = LabRegions(count: 1, bytes: 9, isWhole: true, regions: [MachRegion(memory: MemoryRegion(start: number, size: number), protection: 1, tag: 1)])
        let hits = LabHits(count: 1, notReadBytes: 2, dropped: 3)
        let replies: [LabReply] = [.pieces([bytes, nil]), .results([row, gone]), .regions(regions), .undone(hits), .started, .forgotten, .refused(.badRule), .asking, .takenBack, .changed(changed), .holding(2), .modulesStamp(number), .modules(page), .changing, .paused(true), .heard, .paths(paths), .texts(texts), .handed(handed), .startTaken(isOtherBuild: true), .pathsTaken(count: 5, depth: 4)]
        let searches = try [XCTUnwrap(search([.shape(.text), .value(text), .start(hex)])),
                            XCTUnwrap(search([.shape(.whole8), .rule(.between), .value("\(number)"), .secondValue("\(number + 1)"), .start(hex)]))]
        let spot = MemorySpot(address: number, count: 4), hit = MemoryRow(address: number, old: bytes, now: bytes, form: .utf16)
        var decoder = LabDecoder(longest: 100)
        decoder.push(bytes)
        // A pipe that takes nothing more keeps the rest here.
        let out = LabOutbox()
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
        defer { ends.forEach { close($0) } }
        XCTAssertEqual(fcntl(ends[0], F_SETFL, O_NONBLOCK), 0)
        XCTAssertTrue(out.send(.reply(1, .pieces(Array(repeating: bytes, count: 100_000))), to: ends[0]))
        XCTAssertFalse(out.isEmpty)
        let client = MemoryToolClient(open, spawner: { _, _ in nil }, onEvent: { _ in })
        let ofSets: [MemoryAsk] = [.undo(), .forget(), .drop(set: 2), .rows(from: 1, count: 2)]
        return [
            "LabTarget": [target], "LabOpen": [open], "LabRule": rules, "LabPiece": [piece], "LabCall": calls, "LabRow": [row, gone], "LabRegions": [regions], "LabReply": replies,
            "LabMessage": [LabMessage.open(open)] + calls.map { LabMessage.call(1, $0) } + replies.map { LabMessage.reply(1, $0) },
            "LabDecoder": [decoder], "LabOutbox": [out], "MemoryToolClient": [client],
            "MemoryChange": [change], "MemoryChanged": changed, "MemoryHold": holds, "LabHand": [hand],
            "MemorySearch": searches, "MemorySpot": [spot], "MemoryRow": [hit], "MemoryAsk": searches.flatMap { [MemoryAsk.first($0), .next($0)] } + [.values([spot]), .askToChange, .takeBack, .pause, .goOn, .change([change]), .hold(holds), .letGo([1]), .modulesStamp, .modules(from: 1), .regions(.all, from: 1), .makeMap(MemoryMapWish()),
                .findPaths(MemoryPathsWish(target: number, settings: secret)), .answerPaths(number: 1, goOn: false), .checkPaths(number), .goOnPaths(starts: [1]), .paths(from: 1, count: 2, bytes: 4),
                .findTexts(look), .stopTexts(keeps: false), .texts(number: 1, from: 1, count: 2)] + ofSets,
            "MemoryTextsWish": [look], "MemoryText": memoryTexts, "Now": memoryTexts.map(\.now), "MemoryTextsPage": [texts],
            "MemoryAnswer": [.rows([hit]), .values([bytes, nil]), .started, .undone(found: 1), .forgotten, .asking, .takenBack, .changed(changed), .holding(2), .modulesStamp(number), .modules(page), .changing, .paused(true), .heard, .paths(paths), .texts(texts), .regions(MachMap(regions: regions.regions, isWhole: true), bytes: 9, count: 1), .startTaken(isOtherBuild: true), .pathsTaken(count: 5, depth: 4)] as [MemoryAnswer],
            "ProgramModulePage": [page], "List": [ProgramModuleReader.List(stamp: number, cache: page.cache, files: page.files)],
            "ProgramModuleReader": [ProgramModuleReader(FakeTarget([(number, bytes)])) { number }], "ProgramToolSource": [ProgramToolSource(client)],
        ]
    }

    /// Numbers, kinds and words of our own: nothing typed and nothing read can be in them.
    private static let nothingToHide: Set<String> = [
        "LabSession", "LabReach", "LabFailure", "LabSubject", "LabHits", "LabNo", "LabStop", "LabNews", "LabWire", "MemoryToolLimits", "MemoryToolEnd", "MemoryToolEvent", "MemoryToolTrouble", "Phase",
        "MemoryNo", "MemoryNews", "MemoryOver", "Kind", "MemoryObstacle", "MemoryMayChange", "Way", "ProgramModuleFault",
        "MemoryTextsProgress", "MemoryTextsLimits", "MemoryTextsFound", "End", "MemoryTextsStop",
    ]

    func testNoWayToWriteOneOutShowsWhatItHolds() throws {
        for (name, values) in try samples() {
            XCTAssertFalse(values.isEmpty, name)
            for value in values {
                XCTAssertEqual(String(describing: type(of: value)), name)
                for (way, text) in ways(value) {
                    XCTAssertEqual(found(text), [], "\(name), \(way)")
                    XCTAssertFalse(text.isEmpty, "\(name), \(way)")
                }
            }
        }
    }

    /// The row above would see each secret: a type without sizes shows them all, in all four ways.
    func testATypeWithoutSizesWouldBeSeen() {
        struct Bare { let text = ProcessMemoryToolSizesTests.text, bytes = ProcessMemoryToolSizesTests.bytes, number = ProcessMemoryToolSizesTests.number }
        for (way, text) in ways(Bare()) { XCTAssertEqual(found(text).count, 5, way) }
        XCTAssertEqual(found("at 0x" + String(Self.number, radix: 16, uppercase: true)).count, 1)
    }

    func testTheyStillSayWhichTheyAre() throws {
        XCTAssertEqual("\(LabRule(.exact, .int32, first: "12345", locale: "en_US"))", "LabRule(exact, int32, 5 characters)")
        XCTAssertEqual("\(LabCall.scanNext(LabRule(.between, .double, first: "1", second: "22", locale: "")))", "LabCall(scanNext, between, double, 1 characters and 2)")
        XCTAssertEqual("\(LabRow(address: 1, old: [1, 2], now: nil, form: .utf8))", "LabRow(2 bytes, gone, utf8)")
        XCTAssertEqual("\(MemoryAsk.first(try XCTUnwrap(search([.shape(.text), .value("abc")]))))", "MemoryAsk(first, exact, text, 3 characters)")
        XCTAssertEqual("\(MemoryHold(id: 1, address: 2, bytes: [3], way: .onlyFalls(.int8)))", "MemoryHold(1 bytes, onlyFalls(ProcessMemoryCore.ValueType.int8))")
        XCTAssertEqual("\(MemoryAnswer.values([[1, 2], nil]))", "MemoryAnswer(values, 2 pieces, 2 bytes)")
    }

    /// A type that is added to these files later is red here until it is in one of the two lists.
    func testEachTypeOfTheseFilesIsInAList() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var types: Set<String> = []
        for file in ["ProcessMemoryToolCore/LabCalls.swift", "ProcessMemoryToolCore/LabWire.swift", "ProcessMemoryToolCore/LabHand.swift", "ProcessMemoryCore/MemoryTool.swift", "ProcessMemoryCore/MemoryTexts.swift", "ProcessMemoryCore/MemoryChange.swift", "ProcessMemoryToolAppSide/MemoryToolClient.swift",
                     "ProcessMemoryToolAppSide/MemoryToolClient+Session.swift", "ProcessMemoryCore/ProgramModuleReader.swift", "ProcessMemoryCore/ProgramToolSource.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            types.formUnion(text.matches(of: /(?m)^\s*(?:@\w+ +)*(?:(?:package|public|internal|fileprivate|private|final|indirect) +)*(?:struct|enum|class|actor) +(\w+)/).map { String($0.1) })
            if file.hasSuffix("LabWire.swift") { XCTAssertTrue(text.contains("private struct LabParts: SizesOnly {"), "no test can make one") }
        }
        let shown = Set(try samples().keys)
        XCTAssertEqual(shown.intersection(Self.nothingToHide), [])
        XCTAssertEqual(types, shown.union(Self.nothingToHide).union(["LabParts", "Info"]), "no test can make the last two, and neither leaves its file")
    }
}

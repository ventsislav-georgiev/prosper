import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import XCTest

/// #3396: the words of the session as calls of the wire, and the tool's answers and ends back.
final class ProcessMemoryToolSessionTests: XCTestCase {
    /// What the panel orders after these events, as the session asks it.
    private func question(_ events: [ScanEvent], locale: String = "en_US") -> MemoryAsk? {
        var panel = ScanPanel(locale: Locale(identifier: locale)), order: ScanOrder?
        for event in [.program(.opened)] + events { order = panel.handle(event) }
        switch order {
        case .first(_, let rule, let step, let area): return .first(MemorySearch(rule, step: step, area: area, fields: panel.fields, locale: panel.locale))
        case .next(_, let rule, let step, let area, let base, let repeats):
            var search = MemorySearch(rule, step: step, area: area, fields: panel.fields, locale: panel.locale)
            (search.base, search.repeats) = (base, repeats)
            return .next(search)
        default: return nil
        }
    }
    private func call(_ question: MemoryAsk?) -> LabCall? { question.flatMap { try? LabCall.of($0) } }
    private func no(_ question: MemoryAsk?) -> MemoryNo? {
        guard let question else { return nil }
        do throws(MemoryNo) { _ = try LabCall.of(question); return nil } catch { return error }
    }
    private let point = MemorySearch.locale

    func testEachSearchBecomesTheCallThatWasTyped() {
        let done: [ScanEvent] = [.search, .finished(1, .done(found: 3))]
        let rows: [(String, String, [ScanEvent], LabCall)] = [
            ("a number", "en_US", [.value("5"), .search], .scanStart(LabRule(.exact, .int32, first: "5", locale: point), step: 4, RegionFilter())),
            ("a sum in hex", "en_US", [.hex(true), .value("FF + 1"), .everyByte(true), .search],
             .scanStart(LabRule(.exact, .int32, first: "256", locale: point), step: 1, RegionFilter())),
            ("a decimal with a comma", "bg_BG", [.shape(.double), .rule(.between), .value("1,5"), .secondValue("2,5"), .search],
             .scanStart(LabRule(.between, .double, first: "1.5", second: "2.5", locale: point), step: 8, RegionFilter())),
            ("a text", "en_US", [.shape(.text), .ignoreCase(true), .value("a,b FF"), .search], .scanStart(LabRule(.exact, searchText: "a,b FF", ignoresCase: true), step: 1, RegionFilter())),
            ("bytes", "en_US", [.shape(.bytes), .value("48 ?? 05"), .search], .scanStart(LabRule(.exact, searchBytes: "48 ?? 05"), step: 1, RegionFilter())),
            ("not", "en_US", [.value("5")] + done + [.not(true), .next], .scanNext(LabRule(.exact, .int32, first: "5", isNot: true, locale: point))),
            ("percent", "bg_BG", [.value("5")] + done + [.rule(.upBy), .percent(true), .value("2,5"), .next],
             .scanNext(LabRule(.upBy, .int32, first: "2.5", isPercent: true, locale: point))),
            ("nothing typed", "en_US", [.value("5")] + done + [.rule(.changed), .next], .scanNext(LabRule(.changed, .int32, locale: point))),
            // #3458
            ("again and again, as before the first", "en_US", [.value("5")] + done + [.next, .finished(2, .done(found: 2)), .rule(.up), .base(.first), .repeats(true), .next],
             .scanNext(LabRule(.up, .int32, locale: point), base: 1, repeats: true)),
            ("a rule that needs no old value", "en_US", [.value("5")] + done + [.next, .finished(2, .done(found: 2)), .base(.first), .next], .scanNext(LabRule(.exact, .int32, first: "5", locale: point))),
            // #3496: its point and its comma stay, whatever the mark of the person is.
            ("a formula", "bg_BG", [.value("7"), .rule(.formula), .value("min(value, 3) > 1.5"), .search], .scanStart(LabRule(.formula, .int32, first: "min(value, 3) > 1.5", locale: point), step: 4, RegionFilter())),
            ("a formula with the first search", "en_US", [.value("5")] + done + [.next, .finished(2, .done(found: 2)), .rule(.formula), .value("value > before"), .base(.first), .repeats(true), .next],
             .scanNext(LabRule(.formula, .int32, first: "value > before", locale: point), base: 1, repeats: true)),
            ("a text again", "en_US", [.shape(.text), .ignoreCase(true), .value("a")] + done + [.rule(.changed), .next], .scanNext(LabRule(.changed, searchText: ""))),
        ]
        for (what, locale, events, want) in rows {
            let got = call(question(events, locale: locale))
            XCTAssertEqual(got, want, what)
            XCTAssertEqual(got?.makesSense, true, what)
            XCTAssertEqual(got?.fits, true, what)
        }
        XCTAssertEqual(try? LabCall.of(.undo()), .scanUndo())
        XCTAssertEqual(try? LabCall.of(.forget()), .forget())
        XCTAssertEqual(MemoryAnswer.of(.success(.forgotten)), .success(.forgotten))
        XCTAssertEqual(try? LabCall.of(.rows(from: 7, count: 1000)), .results(from: 7, count: 1000))
        XCTAssertEqual(try? LabCall.of(.rows(from: 7, count: 1, base: 3)), .results(from: 7, count: 1, base: 3))
        XCTAssertEqual(no(.rows(from: 7, count: 1, base: -1)), .scan(.baseGone))
        XCTAssertEqual(MemoryNo(.baseGone), .scan(.baseGone))
        XCTAssertEqual(try? LabCall.of(.values([MemorySpot(address: 9, count: 4)])), .readMany([LabPiece(address: 9, count: 4)]))
        // #3411: what changes goes through as it is.
        let change = [MemoryChange(address: 9, new: [1], expected: [2])], hold = [MemoryHold(id: 3, address: 9, bytes: [1])]
        XCTAssertEqual([MemoryAsk.askToChange, .takeBack, .change(change), .hold(hold), .letGo([3])].map { call($0) }, [.askToChange, .takeBack, .change(change), .hold(hold), .letGo([3])])
        XCTAssertEqual([LabReply.asking, .takenBack, .changed([.written(old: [2])]), .holding(1)].map { MemoryAnswer.of(.success($0)) },
                       [.success(.asking), .success(.takenBack), .success(.changed([.written(old: [2])])), .success(.holding(1))])
        XCTAssertEqual(MemoryNews(.news(.mayChange(.takenBack))), .mayChange(.takenBack))
        // #3451
        XCTAssertEqual([MemoryAsk.pause, .goOn].map { call($0) }, [.pause, .goOn])
        XCTAssertEqual([true, false].map { MemoryAnswer.of(.success(.paused($0))) }, [.success(.paused(true)), .success(.paused(false))])
        XCTAssertEqual(MemoryNews(.news(.letGo(id: 3, .protected))), .letGo(id: 3, .protected))
        // #3467: the map of pointers.
        let wish = MemoryMapWish(step: 4, readOnlyToo: true), made = MemoryMapMade(pointers: 1, size: 1 << 20, hasGaps: false, hasLoaded: true), far = MemoryMapProgress(done: 1, all: 2, pointers: 3)
        XCTAssertEqual(call(.makeMap(wish)), .mapStart(wish))
        for step in [0, 1, 5, 16, 300, -8] { XCTAssertEqual(no(.makeMap(MemoryMapWish(step: step))), .scan(.badStep), "\(step)") }
        XCTAssertEqual([LabNews.mapProgress(far), .mapMade(made)].map { MemoryNews(.news($0)) }, [.mapProgress(far), .mapMade(made)])
        for why in MemoryMapStop.allCases {
            guard case .mapStopped(let words, _) = MemoryNews(.news(.mapStopped(why, limit: .max))) else { return XCTFail("\(why)") }
            XCTAssertEqual(words?.hasSuffix("."), why == .cancelled ? nil : true, "\(why)")
        }
        // #3478: the paths in it.
        let ways = MemoryPathsWish(target: 9), some = MemoryPathsPage(count: 0, libraries: [], rows: []), ask = MemoryPathsAsk(number: 1, why: .size, limit: 2, paths: 3), found = MemoryPathsFound(count: 1, end: .done)
        XCTAssertEqual([MemoryAsk.findPaths(ways), .answerPaths(number: 3, goOn: true), .paths(from: 4, count: 5, bytes: 6)].map { call($0) }, [.pathsStart(ways), .pathsAnswer(3, goOn: true), .paths(from: 4, count: 5, bytes: 6)])
        XCTAssertEqual(no(.findPaths(MemoryPathsWish(target: 9, settings: SearchRig.settings { $0.depth = 0 }))), .badPaths)
        for (from, count, bytes) in [(-1, 1, 1), (0, 70_000, 1), (0, 1, 256), (0, -1, 1)] { XCTAssertEqual(no(.paths(from: from, count: count, bytes: bytes)), .tooLong) }
        XCTAssertEqual([LabReply.heard, .paths(some)].map { MemoryAnswer.of(.success($0)) }, [.success(.heard), .success(.paths(some))])
        XCTAssertEqual([LabNews.pathsProgress(MemoryPathsProgress(addresses: 1, paths: 2, share: 3)), .pathsAsk(ask), .pathsFound(found), .pathsStopped(.file, limit: 0)].map { MemoryNews(.news($0)) },
                       [.pathsProgress(MemoryPathsProgress(addresses: 1, paths: 2, share: 3)), .pathsAsk(ask), .pathsFound(found), .pathsStopped(words: MemoryPathsStop.file.words(limit: 0))])
        XCTAssertEqual([LabNo.pathsRun, .noMap, .noLimit, .badPaths].map { MemoryNo($0) }, [.pathsRun, .noMap, .noLimit, .badPaths])
        // #3514: the texts in the memory.
        let look = MemoryTextsWish(number: 3, least: 4, typed: "ab"), list = MemoryTextsPage(number: 3, count: 0, rows: [])
        XCTAssertEqual([MemoryAsk.findTexts(look), .stopTexts(keeps: true), .texts(number: 3, from: 4, count: 5)].map { call($0) }, [.textsStart(look), .textsStop(keeps: true), .texts(number: 3, from: 4, count: 5)])
        XCTAssertEqual(no(.findTexts(MemoryTextsWish(number: 3, least: 2))), .badTexts)
        // #3564: nothing is chosen, or something there is not.
        for (forms, memory) in [([], .all), (.all, []), (TextForms(rawValue: 5), .all), (.all, MemoryKinds(rawValue: 9))] as [(TextForms, MemoryKinds)] {
            XCTAssertEqual(no(.findTexts(MemoryTextsWish(number: 3, forms: forms, memory: memory, filter: .usual, least: 4, typed: ""))), .badTexts)
        }
        for (from, count) in [(-1, 1), (0, 70_000), (0, -1)] { XCTAssertEqual(no(.texts(number: 3, from: from, count: count)), .tooLong) }
        XCTAssertEqual(MemoryAnswer.of(.success(.texts(list))), .success(.texts(list)))
        let isAt = MemoryTextsProgress(number: 3, done: 1, all: 2, texts: 0), isThere = MemoryTextsFound(number: 3, count: 1, end: .done)
        XCTAssertEqual([LabNews.textsProgress(isAt), .textsFound(isThere), .textsStopped(number: 3, .unreadable)].map { MemoryNews(.news($0)) }, [.textsProgress(isAt), .textsFound(isThere), .textsStopped(number: 3, .unreadable)])
        XCTAssertEqual([LabNo.textsRun, .textsGone, .badTexts].map { MemoryNo($0) }, [.textsRun, .textsGone, .badTexts])
        // #3422: the loaded files.
        let page = ProgramModulePage(stamp: 1, count: 1, cache: nil, files: [ProgramModuleFound(path: "/a", header: 2)])
        XCTAssertEqual([MemoryAsk.modulesStamp, .modules(from: 7)].map { call($0) }, [.modulesStamp, .modules(from: 7)])
        XCTAssertEqual([LabReply.modulesStamp(3), .modules(page), .changing].map { MemoryAnswer.of(.success($0)) }, [.success(.modulesStamp(3)), .success(.modules(page)), .success(.changing)])
        // #3446: the regions.
        let region = MachRegion(memory: MemoryRegion(start: 0x1000, size: 0x2000), protection: 3, tag: 1)
        XCTAssertEqual(call(.regions(.all, from: 1_000)), .regions(.all, from: 1_000))
        XCTAssertEqual(MemoryAnswer.of(.success(.regions(LabRegions(count: 9, bytes: 0x2000, isWhole: false, regions: [region])))),
                       .success(.regions(MachMap(regions: [region], isWhole: false), bytes: 0x2000, count: 9)))
        XCTAssertEqual(no(.regions(.all, from: -1)), .tooLong)
        XCTAssertEqual(no(.modules(from: -1)), .tooLong)
        XCTAssertEqual(no(.rows(from: -1, count: 1)), .tooLong)
        XCTAssertEqual(no(.rows(from: 0, count: 70_000)), .tooLong)
        XCTAssertEqual(no(.values([MemorySpot(address: 9, count: -1)])), .tooLong)
    }

    /// sec-1, R1: the wire has defaults for all of these, so one left out would search all memory without a word.
    func testWhereToLookGoesWithTheFirstSearch() throws {
        var pages = RegionFilter.usual
        pages.executable = .must
        let decimal = LabRule(.exact, .double, first: "1.5", rounding: .cut, locale: point), range = ScanRange(start: 0x1000, end: 0x2000)
        let all: [ScanEvent] = [.shape(.double), .value("1.5"), .rounding(.cut), .start("1000"), .end("2000"), .ending("4A0"), .executable(.must), .search]
        XCTAssertEqual(call(question(all)), .scanStart(decimal, step: 0, pages, range: range, ending: try ScanEnding("4A0")))
        XCTAssertEqual(call(question(all))?.makesSense, true)
        XCTAssertEqual(call(question([.value("5"), .start("1000"), .end("2000"), .search])),
                       .scanStart(LabRule(.exact, .int32, first: "5", locale: point), step: 4, .usual, range: range))
        XCTAssertEqual(call(question(all + [.finished(1, .done(found: 3)), .next])), .scanNext(decimal), "it looks at what is held")
    }

    func testTheLimitsAreThoseOfTheWire() {
        XCTAssertEqual(MemorySearch.most, LabWire.mostRows)
        XCTAssertEqual(MemorySearch.most, LabWire.mostPieces)
        XCTAssertEqual(MemorySearch.mostBytes, LabWire.mostBytes)
    }

    func testEveryEndHasItsWords() {
        let rows: [(MemoryToolEnd, MemoryOver.Kind)] = LabFailure.allCases.map { why in
            (.failed(why), why == .targetEnded || why == .gone ? .ended : why == .cancelled ? .cancelled : why == .unused ? .stopped : .refused)
        } + [(.stopped, .stopped), (.lost, .lost), (.notStarted, .refused), (.foreign, .broken), (.broken, .broken), (.oldMacOS, .refused)]
        for (end, kind) in rows {
            XCTAssertEqual(end.over.kind, kind, "\(end)")
            XCTAssertTrue(end.over.words.hasSuffix("."), "\(end)")
            if case .failed(let why) = end { XCTAssertEqual(end.over.words, why.words) }
            XCTAssertEqual(MemoryNews(.ended(end)), .over(end.over))
        }
        XCTAssertEqual(Set(rows.dropFirst(LabFailure.allCases.count).map(\.0.over.words)).count, 6, "each its own")
    }

    /// #3426: what the person can do when Prosper does not know the session. A program that cannot be opened for another reason has
    /// that one's words.
    func testAnUnknownSessionIsSaidWithWhatToDo() throws {
        for session in LabSession.allCases {
            for why in LabFailure.allCases {
                let end = MemoryToolEnd.failed(why), isIt = session == .unknown && why == .unreadable
                XCTAssertEqual(MemoryToolStart.said(.ended(end), session), .over(isIt ? MemoryOver(.refused, MemoryToolStart.sessionUnknown) : end.over), "\(session), \(why)")
            }
            XCTAssertEqual(MemoryToolStart.said(.opened(pageSize: 16_384), session), .opened)
        }
        for word in ["cannot tell", "started from an agent session", "Choose it again", "quit it", "Dock, Finder or Launchpad"] { XCTAssertTrue(MemoryToolStart.sessionUnknown.contains(word), word) }
        // The window has two lines for it; at its smallest (760) each has about 550 beside the picture and the button.
        let wide = (MemoryToolStart.sessionUnknown as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
        XCTAssertLessThan(wide, 2 * 480)
    }

    /// #3496: from the end of the search in the tool to the line in the window.
    func testAStopForAnEarlierSearchThatIsGoneIsSaidAsThat() throws {
        let news = try XCTUnwrap(LabWork.news(.stopped(.baseGone), nil, set: 1))
        XCTAssertEqual(news, .scanStopped(.baseGone, limit: 0))
        var decoder = LabDecoder(longest: LabWire.longestReply)
        decoder.push(LabWire.frame(.news(news)))
        guard case .news(let came)? = try decoder.next(), case .stopped(let why, nil, _) = MemoryNews(.news(came)) else { return XCTFail("other news") }
        var panel = ScanPanel(locale: Locale(identifier: "en_US"))
        for event in [.program(.opened), .value("5"), .search, .finished(1, .done(found: 9)), .rule(.changed), .repeats(true), .next, .repeated(2, found: 4), .finished(2, .stopped(why))] as [ScanEvent] { _ = panel.handle(event) }
        XCTAssertEqual(panel.status, "The repeat stopped: the search it compares with is not kept any more. Your 4 results are still here.")
        XCTAssertEqual(LabWork.news(.stopped(.file(OldValueFault(step: .read, code: 5))), nil, set: 1), .scanStopped(.file, limit: 0), "a file is still a file")
    }

    func testEveryRefusalAndEveryStopIsSaid() {
        for no in LabNo.allCases {
            let got = MemoryNo(no)
            if case .scan = got { continue }
            XCTAssertEqual(got.words?.hasSuffix("."), true, "\(no)")
        }
        XCTAssertEqual(MemoryAnswer.of(.success(.refused(.badStep))), .failure(.scan(.badStep)))
        let ends: [(MemoryToolTrouble, MemoryNo)] = [(.tooMuch, .tooLong), (.badRule, .scan(.badRule)), (.tooManyCalls, .busy), (.notOpen, .notOpen), (.ended(.lost), .over)]
        for (trouble, want) in ends { XCTAssertEqual(MemoryAnswer.of(.failure(trouble)), .failure(want)) }
        let stops: [ScanStop] = LabStop.allCases.compactMap { if case .stopped(let why, _, _) = MemoryNews(.news(.scanStopped($0, limit: 5))) { why } else { nil } }
        XCTAssertEqual(stops, [.cancelled, .noRegions, .results(limit: 5), .memory(limit: 5), .disk(limit: 5), .freeSpace(mustStay: 5), .someFile, .baseGone])
        XCTAssertEqual(MemoryNews(.news(.scanStopped(.results, limit: .max))), .stopped(.results(limit: .max)), "no number of the tool traps")
        XCTAssertEqual(MemoryNews(.news(.scanDone(LabHits(count: .max, notReadBytes: 0, dropped: 0)))), .done(found: .max))
    }
}

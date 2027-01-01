import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// The windows and the apps of a Mac, made up. Nothing here asks the window server or an app.
private final class MadeUpMac: @unchecked Sendable {
    private let lock = NSLock()
    private var _windows: [MacWindow]? = [], _front: [UInt32] = [], _may = true, _reads = 0, _onMain = 0, _held = false
    private var _hung: Set<Int32> = [], _starts: [Int32: Int] = [:], _looks = 0
    var windows: [MacWindow]? { get { lock.withLock { _windows } } set { lock.withLock { _windows = newValue } } }
    var front: [UInt32] { get { lock.withLock { _front } } set { lock.withLock { _front = newValue } } }
    var may: Bool { get { lock.withLock { _may } } set { lock.withLock { _may = newValue } } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var hung: Set<Int32> { get { lock.withLock { _hung } } set { lock.withLock { _hung = newValue } } }
    /// When the program with this number began; 10 if nothing is said, as `fakeProcess` has it.
    var starts: [Int32: Int] { get { lock.withLock { _starts } } set { lock.withLock { _starts = newValue } } }
    /// How often the windows were read, and how often it was looked which apps hang.
    var reads: Int { lock.withLock { _reads } }
    var looks: Int { lock.withLock { _looks } }
    var onMain: Int { lock.withLock { _onMain } }
    @MainActor var apps: [Int32] = [7, 8]
    /// The clock of the book. It stands still until a row moves it.
    @MainActor var time = ContinuousClock.now

    static func window(_ id: UInt32, _ pid: Int32, _ title: String?, _ size: (Double, Double) = (800, 600), on: Bool = true, level: Int? = 0, app: String = "Shop") -> MacWindow? {
        var all: [String: Any] = [kCGWindowNumber as String: NSNumber(value: id), kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowOwnerName as String: app,
                                  kCGWindowIsOnscreen as String: on, kCGWindowBounds as String: ["X": 0.0, "Y": 0.0, "Width": size.0, "Height": size.1]]
        all[kCGWindowName as String] = title
        all[kCGWindowLayer as String] = level.map { NSNumber(value: $0) }
        return MacWindow(all)
    }

    /// #3491: the readings, by number, that hang, and say in the end what they saw at first; `isOver`: their time is up.
    private var _hangs: Set<Int> = [], _isOver = false, _limits = 0
    var hangs: Set<Int> { get { lock.withLock { _hangs } } set { lock.withLock { _hangs = newValue } } }
    var isOver: Bool { get { lock.withLock { _isOver } } set { lock.withLock { _isOver = newValue } } }
    @Sendable func limit(_: Duration) async throws {
        let number = lock.withLock { _limits += 1; return _limits }
        // Not before the reading itself has begun.
        while !isOver || reads < number { try await Task.sleep(for: .milliseconds(1)) }
    }

    @MainActor func book(tellsHangs: Bool = true) -> ProcessWindowBook {
        let isHung: @Sendable (Int32) -> Bool = { [self] pid in lock.withLock { _onMain += Thread.isMainThread ? 1 : 0; return _hung.contains(pid) } }
        return ProcessWindowBook(reader: MacWindowReader(read: { [self] in
            lock.withLock { (_reads, _onMain) = (_reads + 1, _onMain + (Thread.isMainThread ? 1 : 0)) }
            let (number, seen) = lock.withLock { (_reads, MacWindowReading(windows: _windows, mayHaveTitles: _may, front: _front)) }
            if hangs.contains(number) {
                while hangs.contains(number) { usleep(1_000) }
                return seen
            }
            while held { usleep(1_000) }
            return lock.withLock { MacWindowReading(windows: _windows, mayHaveTitles: _may, front: _front) }
        }, mayHaveTitles: { [self] in may }), hangs: ProcessHangReader(apps: { [self] in
            lock.withLock { _looks += 1 }
            return apps
        }, isHung: tellsHangs ? isHung : nil, identity: { [self] pid in
            ProcessIdentity(pid: pid, startSeconds: lock.withLock { _starts[pid] ?? 10 }, startMicroseconds: 0)
        }), now: { [self] in time }, pause: limit)
    }
}

private extension ProcessWindowBook {
    func read(titles: Bool) async { await read { titles } }
}

/// #3369: the column "Window Title", and "Not Responding" of an app.
@MainActor
final class ProcessWindowTitleTests: XCTestCase {
    private func title(_ windows: [MacWindow?], front: [UInt32] = [], of pid: Int32 = 7) -> ProcessRowWindow? {
        MacWindowReading(windows: windows.compactMap { $0 }, mayHaveTitles: true, front: front).titles()[pid]
    }
    private func content(_ row: ProcessRow, _ column: ProcessColumn) -> ProcessCellContent {
        ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), column, ownUser: 501)
    }
    private func hung(_ row: ProcessRow) -> ProcessRow {
        var row = row
        row.isNotResponding = true
        return row
    }

    // MARK: the title

    func testTheFrontRealWindowGivesTheTitle() {
        typealias Mac = MadeUpMac
        let small = Mac.window(1, 7, "Palette", (100, 100)), large = Mac.window(2, 7, "Orders"), away = Mac.window(3, 7, "Minimized", (3_000, 2_000), on: false)
        XCTAssertEqual(title([away, large, small], front: [1, 2]), .title("Palette", more: 2), "the front one, not the largest")
        XCTAssertEqual(title([away, small, large], front: [2, 1]), .title("Orders", more: 2))
        XCTAssertEqual(title([away, small, large]), .title("Orders", more: 2), "no order told: on screen, then the largest")
        XCTAssertEqual(title([Mac.window(5, 7, "Small", (10, 10), on: false), away]), .title("Minimized", more: 1), "none on screen: the largest")
        XCTAssertEqual(title([Mac.window(4, 7, "Menu", level: 25), Mac.window(6, 7, "Desktop", level: -2_147_483_603), Mac.window(8, 7, "?", level: nil), large], front: [4, 2]),
                       .title("Orders", more: 0), "only ordinary windows")
        XCTAssertEqual(title([Mac.window(4, 7, ""), Mac.window(6, 7, nil), large], front: [4, 6, 2]), .title("Orders", more: 0), "one without a title is not counted")
        XCTAssertEqual(title([large, large]), .title("Orders", more: 0), "told twice")
        XCTAssertEqual(title([Mac.window(4, 7, "Nothing", (0, 600))]), nil)
        XCTAssertEqual(title([Mac.window(4, 7, "")]), .noTitle)
        XCTAssertTrue(title([large], of: 8) == nil && MacWindowReading().titles().isEmpty)
    }

    func testAThousandWindowsAndTitlesOfAnyKind() {
        let many = (1...1_000).map { MadeUpMac.window(UInt32($0), 7, "w\($0)", on: $0 > 500) }
        XCTAssertEqual(title(many, front: (501...1_000).reversed().map { UInt32($0) }), .title("w1000", more: 999))
        XCTAssertEqual(title([MadeUpMac.window(1, 7, " a\nb\u{202E}c ")])?.title, "a b c")
        XCTAssertEqual(title([MadeUpMac.window(1, 7, String(repeating: "x", count: 90_000))])?.title?.count, MacWindow.longestTitle)
        XCTAssertEqual(title([MadeUpMac.window(1, 7, "\n\u{202E} ")]), .noTitle, "nothing that can be seen")
    }

    func testTheCellTheOrderAndWhatIsPrinted() {
        func row(_ pid: Int32, _ window: ProcessRowWindow?) -> ProcessRow {
            var row = fakeProcess(pid)
            row.window = window
            return row
        }
        let rows = [row(1, .title("zebra", more: 0)), row(2, .noTitle), row(3, .title("\u{C4}pfel", more: 2)), row(4, nil)]
        XCTAssertEqual(rows.map { content($0, .windowTitle).text }, ["zebra", "", "\u{C4}pfel +2", ""])
        XCTAssertEqual(ProcessColumn.windowTitle.spec.sorted(rows, true).map(\.id.pid), [3, 1, 2, 4])
        XCTAssertFalse(ProcessColumn.windowTitle.spec.isUsual)
        XCTAssertEqual(ProcessColumn.windowTitle.group, .process)
        let secret = row(5, .title("hunter2", more: 0))
        var dumped = ""
        dump(secret, to: &dumped)
        for text in ["\(secret)", String(reflecting: secret), "\([secret])", dumped] { XCTAssertFalse(text.contains("hunter2"), "a title is printed") }
    }

    // MARK: the book

    func testTwoReadingsInARowSayItAndOneTakesItAway() async {
        let mac = MadeUpMac(), book = mac.book()
        func said() -> [Int32] { book.hung.map(\.pid).sorted() }
        func next(_ hung: Set<Int32>) async {
            mac.time = mac.time.advanced(by: .seconds(2))
            mac.hung = hung
            await book.read(titles: false)
        }
        await book.read(titles: true)
        XCTAssertEqual([mac.reads, mac.looks], [0, 0], "nobody wants it")
        book.follow(self, wantsTitles: false)
        await next([7])
        XCTAssertEqual(said(), [], "once is not enough")
        await next([7, 8])
        XCTAssertEqual(said(), [7])
        await next([8])
        XCTAssertEqual(said(), [8], "one that says otherwise takes it away")
        await next([])
        XCTAssertEqual(said(), [])
        // The program ends, and its number comes again: another one, that has hung once.
        await next([7])
        mac.starts = [7: 50]
        await next([7])
        XCTAssertEqual(said(), [])
        await next([7])
        XCTAssertEqual(book.hung, [ProcessIdentity(pid: 7, startSeconds: 50, startMicroseconds: 0)])
        var rows = [fakeProcess(7, start: 50), fakeProcess(7, start: 10), fakeProcess(8)]
        ProcessWindowNews.fill(book.look(titles: false), &rows)
        XCTAssertEqual(rows.map(\.isNotResponding), [true, false, false])
        ProcessWindowNews.fill(nil, &rows)
        XCTAssertFalse(rows.contains(where: \.isNotResponding))
        // Within the two seconds nothing is read again, and one that is no app is never asked about.
        let looks = mac.looks
        mac.hung = [9]
        await book.read(titles: false)
        XCTAssertEqual(mac.looks, looks)
        await next([9])
        await next([9])
        XCTAssertEqual(said(), [])
        XCTAssertEqual([mac.reads, mac.onMain], [0, 0], "no title is read for it, and nothing on the main thread")
        await next([7])
        await next([7])
        book.leave(self)
        XCTAssertEqual(said(), [], "nothing is kept for nobody")
    }

    func testOneReadingServesAllAndNoneIsKeptForNobody() async {
        let mac = MadeUpMac(), book = mac.book(), other = NSObject()
        mac.windows = [MadeUpMac.window(1, 7, "Orders")].compactMap { $0 }
        book.follow(self, wantsTitles: true)
        book.follow(other, wantsTitles: true)
        async let a: Void = book.read(titles: true)
        async let b: Void = book.read(titles: true)
        _ = await (a, b)
        XCTAssertEqual([mac.reads, mac.looks], [1, 1])
        _ = await book.windows(isAsked: false)
        XCTAssertEqual(mac.reads, 1, "of the last two seconds")
        let asked = await book.windows(isAsked: true)
        XCTAssertEqual([asked.windows?.count, mac.reads, mac.looks], [1, 2, 1], "by hand: the windows, not another reading of what hangs")
        XCTAssertEqual(book.look(titles: true)?.titles?[7], .title("Orders", more: 0))
        XCTAssertTrue(book.look(titles: false)?.titles == nil)
        XCTAssertNotEqual(book.look(titles: true)?.edition, book.look(titles: false)?.edition)
        // A program that began after the reading has another's number.
        var rows = [fakeProcess(7), fakeProcess(7, start: Int(Date().timeIntervalSince1970) + 100), fakeProcess(8)]
        ProcessWindowNews.fill(book.look(titles: true), &rows)
        XCTAssertEqual(rows.map(\.window), [.title("Orders", more: 0), nil, .noTitle])
        book.leave(other)
        XCTAssertTrue(book.look(titles: true)?.titles != nil)
        book.follow(self, wantsTitles: false)
        XCTAssertTrue(book.look(titles: true)?.titles == nil, "the last one who wanted them")
        // The last one goes while a reading is held: what comes late is dropped.
        book.follow(self, wantsTitles: true)
        mac.held = true
        let late = Task { await book.read(titles: true) }
        await eventually("held") { mac.reads == 3 }
        book.leave(self)
        mac.held = false
        await late.value
        XCTAssertTrue(book.look(titles: true)?.titles == nil)
        // macOS gives no list: nothing is known, and it is not said that there is no window.
        book.follow(self, wantsTitles: true)
        mac.windows = nil
        await book.read(titles: true)
        ProcessWindowNews.fill(book.look(titles: true), &rows)
        XCTAssertEqual(rows.map(\.window), [nil, nil, nil])
    }

    /// #3491: macOS never answers. That reading is given up, the next one goes on, and what is shown is not old.
    func testAReadingThatHangsIsGivenUp() async {
        let mac = MadeUpMac(), book = mac.book()
        defer { mac.hangs = [] }
        func title() -> ProcessRowWindow? { book.look(titles: true)?.titles?[7] }
        func at(_ seconds: Int, _ title: String) {
            mac.time = mac.time.advanced(by: .seconds(seconds))
            mac.windows = [MadeUpMac.window(1, 7, title)].compactMap { $0 }
        }
        var heard = 0
        book.follow(self, wantsTitles: true) { heard += 1 }
        mac.hung = [7]
        at(0, "Orders")
        await book.read(titles: true)
        at(2, "Orders")
        await book.read(titles: true)
        XCTAssertEqual([title(), book.hung.isEmpty ? nil : .noTitle], [.title("Orders", more: 0), .noTitle])
        XCTAssertEqual([mac.reads, book.unanswered], [2, 0])

        mac.hangs = [3]
        at(2, "Letters")
        for _ in 0..<50 { book.ask(self) { true } }
        await eventually("it hangs") { mac.reads == 3 }
        for _ in 0..<50 { book.ask(self) { true } }
        XCTAssertEqual(book.asking, 2, "the one that reads, and one that waits")
        XCTAssertEqual(title(), .title("Orders", more: 0), "it still has time")
        heard = 0
        mac.isOver = true
        await eventually("given up") { heard == 1 && book.asking == 0 }
        XCTAssertTrue(title() == nil && book.hung.isEmpty, "rather nothing than what is old")
        XCTAssertEqual([mac.reads, book.unanswered], [3, 1])
        mac.may = false
        XCTAssertFalse(book.lacksTitles, "it said nothing about the permission")
        mac.may = true
        mac.isOver = false

        // Not at once again; then it goes on beside the one that hangs.
        at(3, "Invoices")
        await book.read(titles: true)
        XCTAssertEqual(mac.reads, 3, "too soon")
        at(1, "Invoices")
        await book.read(titles: true)
        XCTAssertEqual([mac.reads, book.unanswered], [4, 1])
        XCTAssertEqual(title(), .title("Invoices", more: 0))
        heard = 0
        mac.hangs = []
        await eventually("the late answer") { book.unanswered == 0 }
        XCTAssertEqual(title(), .title("Invoices", more: 0), "it changes nothing")
        XCTAssertEqual(heard, 0)
        // Two ask before the next one begins: it reads what either of them wants.
        at(2, "Offers")
        let others = [NSObject(), NSObject()]
        book.ask(self) { true }
        book.ask(others[0]) { false }
        book.ask(others[1]) { nil }
        await eventually("one reading for all") { book.asking == 0 }
        XCTAssertEqual(title(), .title("Offers", more: 0))
    }

    /// #3668: the list of windows waits for the reading of another one and is covered meanwhile.
    func testAListThatIsCoveredWhileItWaitsReadsNoWindows() async {
        let mac = MadeUpMac(), book = mac.book()
        defer { (mac.held, mac.hangs) = (false, []) }
        mac.windows = [MadeUpMac.window(1, 7, "Orders")].compactMap { $0 }
        let list = ProcessWindowList(book: book, pause: { try await Task.sleep(for: .seconds(3_600)) })
        defer { list.stop() }
        mac.held = true
        let first = Task { await book.read(titles: true) }
        await eventually("held") { mac.reads == 1 }
        list.isSeen = true
        await eventually("the list waits") { list.isReading }
        mac.time = mac.time.advanced(by: .seconds(2))
        list.isSeen = false
        mac.held = false
        await eventually("its turn is over") { !list.isReading }
        await first.value
        XCTAssertEqual(mac.reads, 1, "covered, it reads no titles")
        list.isSeen = true
        await eventually("seen again") { mac.reads == 2 && !list.isReading }
        list.isSeen = false

        // The one it waits for is given up: this list asked macOS nothing, and says nothing of it.
        let said = list.status
        mac.hangs = [3]
        mac.time = mac.time.advanced(by: .seconds(2))
        let second = Task { await book.read(titles: true) }
        await eventually("it hangs") { mac.reads == 3 }
        list.isSeen = true
        await eventually("the list waits again") { list.isReading }
        list.isSeen = false
        mac.isOver = true
        await eventually("given up") { !list.isReading }
        await second.value
        XCTAssertEqual(list.status, said)
        XCTAssertEqual(mac.reads, 3)
    }

    func testASystemThatHangsForGoodGathersNoThreads() async {
        let mac = MadeUpMac(), book = mac.book()
        defer { mac.hangs = [] }
        mac.hangs = Set(1...100)
        mac.isOver = true
        book.follow(self, wantsTitles: true)
        for _ in 0..<40 {
            mac.time = mac.time.advanced(by: .seconds(60))
            await book.read(titles: true)
            _ = await book.windows(isAsked: true)
        }
        XCTAssertEqual([mac.reads, book.unanswered], [2, 2], "one that was given up, and one beside it")
        // One of them comes back: there is room for another try, each later than the one before.
        var tries: [Int] = [], waited = 0
        for number in 3...7 {
            mac.hangs.remove(number - 1)
            await eventually("room") { book.unanswered == 1 }
            while mac.reads < number, waited < 1_000 {
                mac.time = mac.time.advanced(by: .seconds(1))
                waited += 1
                await book.read(titles: true)
            }
            tries.append(waited)
            waited = 0
        }
        XCTAssertEqual(tries.dropFirst(), [16, 32, 60, 60])
        // Closed and opened, it is asked at once.
        mac.hangs = []
        mac.isOver = false
        await eventually("all came back") { book.unanswered == 0 }
        book.leave(self)
        book.follow(self, wantsTitles: true)
        mac.windows = [MadeUpMac.window(1, 7, "Orders")].compactMap { $0 }
        await book.read(titles: true)
        XCTAssertEqual(book.look(titles: true)?.titles?[7], .title("Orders", more: 0))
    }

    func testWithNobodyWhoTellsNothingIsSaid() async throws {
        let all = ["GetProcessForPID", "SLSMainConnectionID", "SLSEventIsAppUnresponsive", "CGSMainConnectionID", "CGSEventIsAppUnresponsive"]
        func has(_ names: [String]) -> Bool { ProcessHangReader.call { names.contains($0) ? UnsafeMutableRawPointer(bitPattern: 8) : nil } != nil }       // never called
        XCTAssertTrue(has(all) && has(Array(all.prefix(3))) && has([all[0]] + all.suffix(2)))
        XCTAssertFalse(has([]) || has(Array(all.dropFirst())) || has(Array(all.prefix(2))) || has([all[0], all[1], all[4]]), "one of the three is missing")
        // This Mac's own, about a program of this row that is no app.
        if let isHung = ProcessHangReader.call({ dlsym(UnsafeMutableRawPointer(bitPattern: -2), $0) }) {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["60"]
            try child.run()
            XCTAssertFalse(isHung(child.processIdentifier))
            kill(child.processIdentifier, SIGTERM)
        }
        let mac = MadeUpMac(), book = mac.book(tellsHangs: false), model = ProcessFeed().model()
        model.windowBook = book
        mac.hung = [7]
        book.follow(self, wantsTitles: false)
        for _ in 0..<3 {
            mac.time = mac.time.advanced(by: .seconds(2))
            await book.read(titles: false)
        }
        XCTAssertTrue(book.hung.isEmpty && mac.looks == 0 && !book.tellsHangs)
        XCTAssertFalse(model.kinds.contains(.notResponding), "no empty promise in the legend")
        model.windowBook = mac.book()
        XCTAssertEqual(model.kinds, ProcessRowKind.allCases)
        model.stop()
    }

    // MARK: the words

    func testTheNameSaysItInEveryPlace() {
        let well = fakeProcess(7, name: "Shop"), row = hung(well), item = FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false)
        XCTAssertEqual(content(row, .name).text, "Shop (Not Responding)")
        XCTAssertEqual(content(well, .name).text, "Shop")
        XCTAssertEqual(row.shownName, "Shop", "questions and actions name the app alone")
        XCTAssertTrue(ProcessCellContent.spoken(item, .notResponding).hasPrefix("Shop (Not Responding), PID 7, "))
        XCTAssertFalse(ProcessCellContent.spoken(item, .notResponding).contains("not responding"), "once is enough")
        let line = "Not responding: Takes no clicks or keys now: busy, or it hangs"
        XCTAssertEqual(ProcessNameTip.text(row, .notResponding), "User: example\n\(line)")
        XCTAssertEqual(ProcessNameTip.text(row, .highlightRed), "User: example\nRed: Highlighted by you\n\(line)", "another colour won")
        XCTAssertEqual(ProcessNameTip.text(row, nil), "User: example\n\(line)", "the colour is off")
        XCTAssertEqual(ProcessNameTip.text(well, nil), "User: example")
        // The colour, behind what explains it.
        XCTAssertEqual(ProcessRowKind.first(ProcessRowTraits(row, ownUser: 501), off: []), .notResponding)
        XCTAssertEqual(ProcessRowKind.first(ProcessRowTraits(row, ownUser: 501), off: [.notResponding]), .own)
        var stopped = ProcessRow(id: row.id, parentPID: 1, userID: 501, user: nil, state: .stopped, nice: 0, name: "Shop", path: nil, numbers: nil, rates: nil)
        stopped.isNotResponding = true
        XCTAssertEqual(ProcessRowKind.first(ProcessRowTraits(stopped, ownUser: 501), off: []), .suspended)
        // Sorted as the name.
        let rows = [fakeProcess(1, name: "Shop"), hung(fakeProcess(2, name: "Shop")), fakeProcess(3, name: "Shop (A)"), hung(fakeProcess(4, name: "Able"))]
        XCTAssertEqual(ProcessColumn.name.spec.sorted(rows, true).map(\.id.pid), [4, 1, 2, 3])
    }

    func testTheSearchFindsItAndFollows() {
        var finder = RowFinder()
        let well = fakeProcess(7, name: "Shop"), other = fakeProcess(8, name: "Writer")
        func find(_ text: String, _ rows: [ProcessRow]) -> [Int32] { (finder.find(RowSearch(text: text), in: rows).fitting ?? []).map(\.pid).sorted() }
        XCTAssertEqual(find("not resp", [well, other]), [])
        XCTAssertEqual(find("not resp", [hung(well), other]), [7], "the same search, and the app hangs since")
        XCTAssertEqual(find("not resp", [well, other]), [])
        XCTAssertEqual(find("shop", [hung(well), other]), [7])
    }

    func testTheLegendHasRoomForItInBothThemes() {
        let palette = ThemeRuntime.palette, scale = ThemeRuntime.scale
        _ = ThemeStore.shared
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (palette, scale) }
        for size in [1.0, 1.5] {
            ThemeRuntime.scale = size
            let kind = ProcessRowKind.notResponding, row = ProcessColourRow(kind) {}
            row.frame = NSRect(x: 0, y: 0, width: sz(480), height: sz(21))
            row.show(isOn: true, ProcessRowPaint.all()[kind])
            row.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(ceil(row.meaning.intrinsicContentSize.width) + 1, row.meaning.frame.width, "\(size)")
            let name = ceil((kind.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: sz(12))]).width)
            XCTAssertLessThanOrEqual(name + 1, sz(104) - 2 * sz(6), "\(size)")
            let nine = ProcessColourListView(Array(ProcessRowKind.allCases.prefix(9))), ten = ProcessColourListView(ProcessRowKind.allCases)
            XCTAssertEqual(nine.wantedHeight, sz(24) * 9, accuracy: 0.01)
            XCTAssertLessThanOrEqual(ten.wantedHeight, nine.wantedHeight, "the panel fits the smallest window as before")
        }
    }
}

/// #3369: in the windows, built and never shown.
@MainActor
final class ProcessWindowTitleWindowTests: XCTestCase {
    @MainActor private final class Rig {
        let mac = MadeUpMac(), feed: ProcessFeed, main: ProcessInspectorWindow, detail = DetailFake()
        var isCovered = false, isDetailCovered = false
        var book: ProcessWindowBook { main.windowBook }
        init(_ columns: [ProcessColumn], _ rows: [ProcessRow]) {
            feed = ProcessFeed(rows)
            main = ProcessInspectorWindow(details: ProcessDetailWindows(windowBook: mac.book()))
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { [unowned self] _ in isCovered }
            main.makeModel = { [unowned self] in feed.model(columns: columns, coloursOff: []) }
            main.windowList.present = { _ in }
            main.windowList.rememberFrame = { _ in }
            main.windowList.isOnTop = { false }
            main.windowList.isCovered = { _ in false }
            main.windowList.makeModel = { [unowned self] in ProcessWindowList(book: main.windowBook, pause: { try await Task.sleep(for: .seconds(3_600)) }) }
            let details = main.details
            details.present = { _ in }
            (details.rememberFrame, details.keepFrame, details.isCovered) = ({ _, _ in }, { _ in }, { [unowned self] _ in isDetailCovered })
            let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { pid in rows.first { $0.id.pid == pid }?.id.startedMicroseconds })
            details.makeModel = { [detail] row, reading in
                detail.look = .there(row, parent: nil)
                return ProcessDetailModel(row: row, reading: reading, source: detail.source, icon: { _, _ in nil }, signals: signals, isFed: { true }, pause: { _ in try await detail.wait() })
            }
            main.extLive = true
        }
        /// The next reading of the programs, two seconds later.
        func next() async {
            let waits = feed.waits.count
            mac.time = mac.time.advanced(by: .seconds(2))
            feed.go()
            await eventually("the next reading") { feed.waits.count > waits }
        }
        func cover(_ isCovered: Bool) {
            self.isCovered = isCovered
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: main.window)
        }
    }
    private let rows = [fakeProcess(7, name: "Shop"), fakeProcess(8, name: "Writer"), fakeProcess(9, name: "agent")]
    private func rig(_ columns: [ProcessColumn] = [.name, .pid]) async throws -> (Rig, ProcessInspectorModel) {
        let r = Rig(columns, rows)
        addTeardownBlock { @MainActor in
            (r.mac.held, r.detail.held) = (false, false)
            r.main.extLive = false
        }
        r.mac.windows = [MadeUpMac.window(1, 7, "Orders"), MadeUpMac.window(2, 7, "Customers"), MadeUpMac.window(3, 8, "Letter", app: "Writer")].compactMap { $0 }
        r.mac.front = [3, 2, 1]
        XCTAssertTrue(r.main.show())
        let model = try XCTUnwrap(r.main.model)
        await eventually("the first reading") { r.feed.waits.count == 1 && r.mac.looks == 1 }
        return (r, model)
    }
    private func text(_ model: ProcessInspectorModel, _ column: ProcessColumn) -> [String] {
        model.rows.sorted { $0.id.pid < $1.id.pid }.map { $0.text(column) ?? column.spec.none }
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    func testTheTitlesAreReadOnlyWhileTheColumnIsThere() async throws {
        let (r, model) = try await rig()
        await r.next()
        await eventually("looked again") { r.mac.looks == 2 }
        XCTAssertEqual(r.mac.reads, 0, "the column is off")
        model.setShown(.windowTitle, true)
        await eventually("the titles, at once") { self.text(model, .windowTitle) == ["Customers +1", "Letter", ""] }
        XCTAssertEqual(r.mac.reads, 1)
        // The person looks at the titles only through the column.
        XCTAssertEqual(model.shot().warning, ProcessWindowList.privateTitles)
        XCTAssertTrue(model.shot().table(false).rows.contains { $0.cells.contains("Customers +1") })
        XCTAssertFalse(model.about(.windowTitle)?.contains(ProcessWindowList.noTitles) ?? true)
        r.mac.front = [1, 2]
        await r.next()
        await eventually("another window came to the front") { self.text(model, .windowTitle).first == "Orders +1" }
        XCTAssertEqual(r.mac.reads, 2)

        // Paused, nothing is read.
        model.togglePause()
        let looks = r.mac.looks
        r.mac.time = r.mac.time.advanced(by: .seconds(60))
        r.feed.go()
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual([r.mac.reads, r.mac.looks], [2, looks])
        model.togglePause()
        await eventually("goes on") { r.mac.reads == 3 }

        // Covered, the programs are read now and then, and the windows never.
        await eventually("it waits") { r.feed.running == 0 && r.mac.looks == looks + 1 }
        r.cover(true)
        let reads = r.feed.reads, waits = r.feed.waits.count
        r.mac.time = r.mac.time.advanced(by: .seconds(60))
        r.feed.go()
        await eventually("a reading of the programs, and its turn at the windows is over") {
            r.feed.reads > reads && r.feed.waits.count > waits && r.feed.running == 0 && r.book.asking == 0
        }
        XCTAssertEqual([r.mac.reads, r.mac.looks], [3, looks + 1])
        r.cover(false)
        await eventually("seen again") { r.mac.reads == 4 }

        // Another tab is open: nobody sees the names.
        let before = r.mac.looks
        model.frame.turnTab(back: false)
        XCTAssertTrue(model.frame.otherList != nil)
        await r.next()
        await eventually("its turn is over") { r.book.asking == 0 }
        XCTAssertEqual([r.mac.reads, r.mac.looks], [4, before])
        model.frame.turnTab(back: true)

        // The column goes, and the titles with it.
        model.setShown(.windowTitle, false)
        XCTAssertEqual(text(model, .windowTitle), ["", "", ""])
        XCTAssertTrue(r.book.look(titles: true)?.titles == nil && model.shot().warning == nil)
        await r.next()
        XCTAssertEqual(r.mac.reads, 4)
        XCTAssertEqual(r.mac.onMain, 0)
    }

    /// #3668: a reading of the windows was asked for and waits for the one before it. Until it begins, the person covers the
    /// window, opens another tab, or takes the column away.
    func testAReadingThatWaitsIsNotBegunForAWindowThatNobodySees() async throws {
        let changes: [(name: String, looks: Int, make: (Rig, ProcessInspectorModel) -> Void)] = [
            ("covered", 0, { r, _ in r.cover(true) }),
            ("another tab", 0, { _, model in model.frame.turnTab(back: false) }),
            ("without the column", 1, { _, model in model.setShown(.windowTitle, false) }),
        ]
        for change in changes {
            let (r, model) = try await rig([.name, .windowTitle])
            await eventually("the titles") { r.mac.reads == 1 && r.book.asking == 0 }
            r.mac.held = true
            await r.next()
            await eventually("one is held") { r.mac.reads == 2 }
            await r.next()
            XCTAssertEqual(r.book.asking, 2, "the one that reads, and one that waits")
            let looks = r.mac.looks
            change.make(r, model)
            r.mac.held = false
            await eventually("both are over") { r.book.asking == 0 }
            XCTAssertEqual([r.mac.reads, r.mac.looks], [2, looks + change.looks], change.name)
            if r.isCovered {
                r.cover(false)
                await eventually("seen again") { r.mac.reads == 3 }
            }
            r.main.window?.close()
        }
    }

    /// #3668: and the window of one program, which asks only who takes no events.
    func testAGeneralPageThatIsCoveredWhileItWaitsAsksNothing() async throws {
        let (r, _) = try await rig([.name, .windowTitle])
        await eventually("the titles") { r.mac.reads == 1 && r.book.asking == 0 }
        r.mac.held = true
        await r.next()
        await eventually("one is held") { r.mac.reads == 2 }
        XCTAssertTrue(r.main.details.open(rows[0]) == nil)
        await eventually("the page waits") { r.book.asking == 2 }
        r.mac.time = r.mac.time.advanced(by: .seconds(2))
        let looks = r.mac.looks, window = try XCTUnwrap(r.main.details.window(rows[0].id))
        func cover(_ isCovered: Bool) {
            r.isDetailCovered = isCovered
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        cover(true)
        r.mac.held = false
        await eventually("both are over") { r.book.asking == 0 }
        XCTAssertEqual([r.mac.reads, r.mac.looks], [2, looks])
        cover(false)
        await eventually("seen again") { r.mac.looks == looks + 1 }
        window.close()
    }

    func testTheListOfWindowsAndTheColumnShareOneReading() async throws {
        let (r, model) = try await rig([.name, .windowTitle])
        await eventually("the titles") { self.text(model, .windowTitle).first == "Customers +1" }
        XCTAssertEqual(r.mac.reads, 1)
        r.main.windowList.open()
        let list = try XCTUnwrap(r.main.windowList.model)
        await eventually("the list") { list.list.rows.count == 3 }
        XCTAssertEqual(r.mac.reads, 1, "it takes the one of the last two seconds")
        list.refresh()
        await eventually("by hand it reads") { r.mac.reads == 2 }
        r.main.window?.close()
        XCTAssertTrue(r.book.look(titles: true)?.titles != nil, "the list is still open")
        r.main.windowList.window?.close()
        XCTAssertTrue(r.book.look(titles: true)?.titles == nil && r.book.hung.isEmpty, "nothing is kept")
    }

    func testWithoutThePermissionTheCellsAreEmptyAndTheColumnSaysWhy() async throws {
        let (r, model) = try await rig()
        r.mac.may = false
        r.mac.windows = [MadeUpMac.window(1, 7, nil)].compactMap { $0 }
        let about = ProcessColumn.windowTitle.spec.about ?? "?"
        XCTAssertEqual(model.about(.windowTitle), "\(about)\n\(ProcessWindowList.noTitles)", "before anything was read")
        XCTAssertEqual(model.about(.cpu), ProcessColumn.cpu.spec.about)
        model.setShown(.windowTitle, true)
        await eventually("read") { r.mac.reads == 1 && model.rows.first { $0.id.pid == 7 }?.row.window == .noTitle }
        XCTAssertEqual(text(model, .windowTitle), ["", "", ""])
        let window = r.main.window, table = try XCTUnwrap(views(ProcessNSTableView.self, in: window?.contentView).first)
        await eventually("the tip of the header") { table.tableColumn(withIdentifier: .init("windowTitle"))?.headerToolTip?.hasSuffix(ProcessWindowList.noTitles) == true }
        let row = try XCTUnwrap(ProcessPickRow.all(model.columns, filter: "", about: { model.choice.whyEmpty($0) }).first { $0.id == "windowTitle" })
        XCTAssertEqual(row.hint, ProcessWindowList.noTitles)
        XCTAssertTrue(row.spoken.hasSuffix(ProcessWindowList.noTitles))
        XCTAssertEqual(ProcessPickRow.all(model.columns, filter: "", about: { model.choice.whyEmpty($0) }).filter { $0.hint != nil }.map(\.id), ["windowTitle", "arguments"])        // #3233
        // Given meanwhile.
        r.mac.may = true
        await r.next()
        await eventually("read with it") { r.mac.reads == 2 && model.about(.windowTitle) == about }
    }

    func testNotRespondingInTheMainListTheLegendAndTheListOfWindows() async throws {
        let (r, model) = try await rig()
        await r.book.read(titles: false)       // a look is counted before it asks who hangs: one under way would see it already
        let looks = r.mac.looks
        r.mac.hung = [7]
        let table = try XCTUnwrap(views(ProcessNSTableView.self, in: r.main.window?.contentView).first)
        await r.next()
        await eventually("the first look") { r.mac.looks == looks + 1 }
        XCTAssertEqual(text(model, .name), ["Shop", "Writer", "agent"], "once is not enough")
        await r.next()
        await eventually("the second") { self.text(model, .name) == ["Shop (Not Responding)", "Writer", "agent"] }
        XCTAssertEqual(model.kind(of: rows[0].id), .notResponding)
        XCTAssertNotEqual(model.kind(of: rows[1].id), .notResponding)
        await eventually("the cell") { self.views(ProcessCell.self, in: table).contains { $0.label.stringValue == "Shop (Not Responding)" } }
        XCTAssertTrue(views(ProcessRowView.self, in: table).contains { $0.kind == .notResponding && $0.accessibilityLabel()?.hasPrefix("Shop (Not Responding)") == true })
        XCTAssertTrue(model.kinds.contains(.notResponding))
        model.type("not responding")
        await eventually("found") { model.rows.map(\.id.pid) == [7] }
        model.type("")
        await eventually("all again") { model.rows.count == 3 }

        r.main.windowList.open()
        let list = try XCTUnwrap(r.main.windowList.model)
        await eventually("the list") { list.list.rows.count == 3 }
        XCTAssertEqual(Set(list.list.rows.compactMap { $0.cell(0)?.text }), ["Shop (Not Responding)", "Writer"])
        XCTAssertTrue(list.list.rows.contains { $0.spoken.hasPrefix("Shop (Not Responding), Orders") })

        r.mac.hung = []
        await r.next()
        await eventually("it answers again") { self.text(model, .name) == ["Shop", "Writer", "agent"] }
        XCTAssertNotEqual(model.kind(of: rows[0].id), .notResponding)
        XCTAssertEqual(r.mac.onMain, 0)
    }

    func testTheGeneralPageSaysItAlsoWithoutTheMainWindow() async throws {
        let (r, _) = try await rig()
        await r.book.read(titles: false)       // the look of the main list is over: one under way would count for the pages
        r.main.window?.close()
        XCTAssertTrue(r.book.hung.isEmpty)
        r.mac.hung = [7]
        let looks = r.mac.looks
        XCTAssertTrue(r.main.details.open(rows[0]) == nil && r.main.details.open(rows[1]) == nil)
        let shop = try XCTUnwrap(r.main.details.model(rows[0].id)), writer = try XCTUnwrap(r.main.details.model(rows[1].id))
        await eventually("looked once for both") { r.mac.looks == looks + 1 && r.detail.waits >= 2 }
        XCTAssertTrue(shop.general.responding == nil)
        r.mac.time = r.mac.time.advanced(by: .seconds(2))
        shop.refreshNow()
        await eventually("twice") { shop.general.responding == "Not responding: it takes no clicks or keys now" }
        XCTAssertTrue(writer.general.responding == nil)
        // Another page asks for nothing.
        shop.turn(to: .threads)
        writer.turn(to: .threads)
        let asked = r.mac.looks
        r.mac.time = r.mac.time.advanced(by: .seconds(2))
        r.detail.go()
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(r.mac.looks, asked)
        r.mac.hung = []
        shop.turn(to: .general)
        await eventually("it answers again") { shop.general.responding == nil }
        XCTAssertEqual(r.mac.reads, 0, "no title was read")
        r.main.details.window(rows[0].id)?.close()
        r.main.details.window(rows[1].id)?.close()
        XCTAssertTrue(r.book.hung.isEmpty)
    }
}

import AppKit
import Combine
import ProcessMemoryCore
import ProsperCore
import ProsperEngineKernel
import StatsCore

/// #3446: the map of all regions of the opened program, read again each second while its window can be seen. Addresses and paths go to
/// the window and the clipboard only.
@MainActor
final class ProcessLabRegions: ObservableObject {
    enum Stand: Equatable { case none, open, ended, closed, refused }
    /// What the kernel tells everybody of a program; nil: nothing. Never on the main thread.
    typealias Map = @Sendable (ProcessLabChoice, _ isWanted: () -> Bool) -> MemoryMapReading?

    static let beat = 1.0
    /// The kernel takes about 27 microseconds for each region of `Map`, the tool two. So a map of many regions is asked for again only
    /// after so many times the time it took; between two of them the list of the tool is joined with the last one.
    static let mapRest = 10.0
    /// Rows that one copy takes, and regions that are listed.
    static let mostCopied = 10_000, most = 200_000

    let locale: Locale
    @Published private(set) var stand = Stand.none
    /// Cleaned. Empty: no program was opened.
    @Published private(set) var program = ""
    /// Why nothing could be read.
    @Published private(set) var trouble: String?
    @Published private(set) var shown: ProcessLabRegionsShown?
    /// In the kinds, and in the names and paths of the files.
    @Published var filter = "" { didSet { if filter != oldValue { arrange() } } }
    /// Shows the region that holds it.
    @Published var address = "" { didSet { if address != oldValue { arrange() } } }
    @Published private(set) var only: Set<ProcessLabRegionQuery.Switch> = []
    @Published private(set) var sort = ProcessLabRegionsShown.Sort()
    /// What became of the last press.
    @Published private(set) var note: String?

    /// Puts first and last address into the search panel. It says what stands in the way.
    var search: ((ProcessLabRegion) -> String?)?, whyNotSearch: () -> String? = { nil }
    /// #3445 sets it: the bytes at an address. nil: the item is not there.
    var showBytes: ((UInt64) -> Void)?
    /// #3481: the code at an address. nil: the item is not there.
    var showCode: ((UInt64) -> Void)?
    /// #3502: the picture from an address on. nil: the item is not there.
    var showPicture: ((UInt64) -> Void)?
    /// #3530: the window of the texts in the memory. nil: the button is not there.
    var showTexts: (() -> Void)?
    /// #3531: the sheet that saves these regions. nil: the item is not there.
    var saveMemory: (([ClosedRange<UInt64>]) -> Void)?
    /// #3532: the sheets that write into the program. nil: the items are not there.
    var loadMemory: (() -> Void)?, fillMemory: ((ClosedRange<UInt64>) -> Void)?
    var whyNotWrite: String? { ProcessLabLargeWrite.whyNot(session) }
    /// For an address like "Game+10".
    var libraries: () -> PlaceLibraries? = { nil }
    // Seams: no row asks for a real file or starts Finder.
    var isOnDisk: (String) -> Bool = { _ in false }, reveal: (URL) -> Void = { _ in }
    var filterField: ProcessLabModel.Field?, focusRows: (() -> Void)?

    private let session: ProcessLabSession, clock: ProcessLabClock, now: () -> Double, run: ProcessLabFiles.Run, map: Map
    private var watches: Set<AnyCancellable> = []
    /// Goes up with each program: what is still under way for the one before does not count.
    private var turn = 0
    private var ticker: AnyObject?, lastRead = -Double.infinity, wanted: ProcessLabFiles.Wanted?
    private var isReading = false, isArranging = false, isDue = false, arranged = 0
    private var list: ProcessLabRegionList?, known: (map: MemoryMapReading, at: Double)?
    private var copying: Task<Void, Never>?

    var words: ProcessLabRegionWords { ProcessLabRegionWords(locale: locale) }

    init(session: ProcessLabSession, clock: ProcessLabClock = .live, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         run: @escaping ProcessLabFiles.Run = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) }, map: @escaping Map) {
        (self.session, locale, self.clock, self.now, self.run, self.map) = (session, session.panel.locale, clock, now, run, map)
        // Told a moment before it stands there.
        session.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }.store(in: &watches)
    }

    static func liveMap() -> Map {
        let source = ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }
        return { source.memory($0.id, $1).value }
    }

    // MARK: the program

    private func follow(_ state: ProcessLabSession.State) {
        switch state {
        case .opening: forget(.none)
        case .open: DispatchQueue.main.async { [weak self] in self?.begin() }
        case .over: forget(stand == .open ? .ended : .refused)
        case .none: if stand != .none { forget(.closed) }
        }
    }

    private func begin() {
        guard session.state == .open, stand != .open else { return }
        forget(.open)
        let name = ProcessText.shown(session.program?.name ?? "")
        program = name.isEmpty ? "Without a name" : name
        wake()
    }

    /// Nothing of a program stays when it is gone: where it had its memory says nothing any more.
    private func forget(_ new: Stand) {
        turn += 1
        wanted?.end()
        copying?.cancel()
        (ticker, wanted, list, known, lastRead) = (nil, nil, nil, nil, -.infinity)
        (isReading, isArranging, isDue) = (false, false, false)
        (shown, trouble, note) = (nil, nil, nil)
        stand = new
        if new == .none { program = "" }
        if new == .none || new == .open { (filter, address, only) = ("", "", []) }
    }

    /// The window is closed.
    func close() {
        isVisible = false
        watches = []
        forget(.none)
    }

    // MARK: when it reads

    /// Something of the window can be seen. Covered, nothing is read and no timer runs.
    var isVisible = false { didSet { if isVisible != oldValue { wake() } } }

    private func wake() {
        guard isVisible, stand == .open else {
            ticker = nil
            wanted?.end()
            return
        }
        guard ticker == nil else { return }
        ticker = clock.every(Self.beat) { [weak self] in self?.read() }
        if now() - lastRead >= Self.beat { read() }
    }

    /// One at a time: a beat that comes while the last read is under way is left out.
    private func read() {
        guard isVisible, stand == .open, !isReading, let program = session.program else { return }
        let wanted = ProcessLabFiles.Wanted(), mine = turn
        (isReading, self.wanted, lastRead) = (true, wanted, now())
        Task { [weak self] in await self?.read(program, mine, wanted) }
    }

    private func read(_ program: ProcessLabChoice, _ mine: Int, _ wanted: ProcessLabFiles.Wanted) async {
        var walk = RegionWalk(most: Self.most)
        while !walk.isOver {
            let answer = await session.regions(.all, from: walk.from)
            guard turn == mine else { return }
            guard wanted.isOn, let answer else { return isReading = false }
            switch answer {
            case .failure(let no):
                isReading = false
                return refuse(no)
            case .success(let page): walk.take(page.map, bytes: page.bytes, count: page.count)
            }
        }
        let map = map, all = walk.regions, isAll = walk.isWhole
        let kept = known.flatMap { now() - $0.at < Self.mapRest * $0.map.cost ? $0.map : nil }
        run { [weak self] in
            let new = kept == nil && wanted.isOn ? map(program) { wanted.isOn } : nil
            let list = wanted.isOn ? ProcessLabRegionList.of(all, isWhole: isAll, kept ?? new) : nil
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.come(list, new, mine) } }
        }
    }

    private func come(_ new: ProcessLabRegionList?, _ map: MemoryMapReading?, _ mine: Int) {
        guard turn == mine else { return }
        isReading = false
        if let map { known = (map, now()) }
        guard let new else { return }
        list = new
        if trouble != nil { trouble = nil }
        arrange()
    }

    private func refuse(_ no: MemoryNo) {
        // Too many questions wait: the next beat asks again. An end is told by the session.
        guard no != .busy, no != .over else { return }
        (list, shown) = (nil, nil)
        trouble = no.words ?? MemoryNo.unreadable.words
    }

    // MARK: the filter and the order

    func turn(_ one: ProcessLabRegionQuery.Switch) {
        only.formSymmetricDifference([one])
        arrange()
    }

    func click(_ column: ProcessLabRegionColumn) {
        sort = ProcessLabRegionsShown.Sort(column: column, isDescending: sort.column == column && !sort.isDescending)
        arrange()
    }

    func emptyFilters() { (filter, address, only) = ("", "", []); arrange() }

    /// What was typed as an address; nil: nothing. One that cannot be read hides nothing and says why.
    var typedAddress: Result<UInt64, ProcessLabRegionAddressFault>? {
        guard !address.allSatisfy(\.isWhitespace) else { return nil }
        do throws(PlaceRefusal) {
            let libraries = libraries()
            switch try PlaceReader(libraries: libraries, hasParent: false).read(address).place.workedOut(in: libraries, parent: nil) {
            case .at(let address): return .success(address)
            case .nowhere(let fault): return .failure(.init(words: PlaceWords.fault(fault)))
            }
        } catch { return .failure(.init(words: PlaceWords.refusal(error.reason, locale: locale))) }
    }

    private var query: ProcessLabRegionQuery {
        ProcessLabRegionQuery(words: filter.split(whereSeparator: \.isWhitespace).map { RowMatcher.Form.folded.of(String($0)) }, address: try? typedAddress?.get(), only: only)
    }

    /// Beside the main thread, one after the other: what comes meanwhile is done once at the end.
    private func arrange() {
        guard let list else { return }
        guard !isArranging else { return isDue = true }
        isArranging = true
        arranged += 1
        let mine = turn, number = arranged, query = query, sort = sort, old = shown
        run { [weak self] in
            let new = ProcessLabRegionsShown.of(list, query, sort, turn: number, old: old)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }
                    self.isArranging = false
                    if let new, self.list != nil { self.shown = new }
                    if self.isDue {
                        self.isDue = false
                        self.arrange()
                    }
                }
            }
        }
    }

    // MARK: words

    var status: String {
        switch stand {
        case .none: ""
        case .open: trouble ?? note ?? ""
        case .ended: "The program has ended."
        case .closed: "The program was closed."
        case .refused: "The program was not opened."
        }
    }
    /// In place of rows.
    var instead: String? {
        switch stand {
        case .none: return "No program is open."
        case .ended, .closed, .refused: return status
        case .open: break
        }
        guard let shown else { return trouble ?? "Reading\u{2026}" }
        guard shown.rows.isEmpty else { return nil }
        if shown.all == 0 { return "This program has no regions that macOS tells of." }
        return shown.query.address != nil && shown.query.words.isEmpty && shown.query.only.isEmpty ? "No region holds this address." : "No region fits this filter."
    }

    // MARK: what one can do

    @discardableResult
    func copy(_ regions: [ProcessLabRegion], of all: Int) -> Task<Void, Never>? {
        let rows = Array(regions.prefix(Self.mostCopied)), before = Pasteboard.general.changeCount, words = words
        guard !rows.isEmpty else { return nil }
        copying?.cancel()       // the later copy of two is the one wanted
        note = nil
        let task = Task {
            let lines = await Task.detached(priority: .userInitiated) { rows.map(words.line) }.value
            // Something else was copied meanwhile: that stays.
            guard !Task.isCancelled, Pasteboard.general.changeCount == before else { return }
            PlainListController.put(lines, isSecret: true)
            if rows.count < all { note = "Copied \(words.number(rows.count)) of \(words.number(all))." }
        }
        copying = task
        return task
    }

    func searchOnly(_ region: ProcessLabRegion) { note = search?(region) }
}

struct ProcessLabRegionAddressFault: Error, Equatable { let words: String }

extension ProcessLabModel {
    /// #3446: why the search panel takes no addresses now; nil: it does.
    var whyNotSearchOnly: String? {
        session.state == .open && session.panel.look(.start).isOn && session.panel.look(.end).isOn ? nil : "The addresses belong to the search that stands there. Start a new search first."
    }

    /// From and To of the search panel become this region. To is where the search stops: the address after the last byte. What
    /// comes back stands in the way of finding something there.
    func searchOnly(_ region: ProcessLabRegion) -> String? {
        if let whyNotSearchOnly { return whyNotSearchOnly }
        let (end, isOver) = region.start.addingReportingOverflow(region.size)
        libraryText = ""
        session.send(.start(PlaceText.hex(region.start)))
        session.send(.end(PlaceText.hex(isOver ? .max : end)))
        guard region.protection & 1 != 0 else { return "The program itself cannot read this region, and a search finds nothing in it." }
        return session.panel.fields.pages.writable == .must && !region.canWrite ? "The search looks only at pages that can be written. Choose All there to look into this region." : nil
    }
}

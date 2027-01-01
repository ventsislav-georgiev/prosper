import Foundation
import StatsCore
import SwiftUI

/// #3140: the columns of the Memory page, in their usual order. The raw value is what is stored.
enum ProcessMemoryColumn: String, CaseIterable, Sendable {
    case address, type, size, protection, use, resident, own, shared, dirty, swapped, mostProtection

    static let all: [PlainListColumn] = allCases.map(\.column)
    static let usual = PlainListLayout.Sort(column: address.rawValue, ascending: true)

    private var column: PlainListColumn {
        switch self {
        case .address: PlainListColumn(id: rawValue, title: "Base address", hint: "Where the region begins.", width: 104, isRight: true)
        case .type: PlainListColumn(id: rawValue, title: "Type", hint: "What kind of memory it is, in Apple's words. The part of macOS that asked for it gives it its name.", width: 108)
        case .size: PlainListColumn(id: rawValue, title: "Size", hint: "How many addresses it takes. Not all of them need to have memory.", width: 74, isRight: true)
        case .protection: PlainListColumn(id: rawValue, title: "Protection", hint: "What the program may do with it: read (r), write (w), run code from it (x).", width: 84)
        case .use: PlainListColumn(id: rawValue, title: "Use", hint: "The file it comes from, or what else is known of it.", width: 70, isWide: true, isCutInMiddle: true)
        case .resident: PlainListColumn(id: rawValue, title: "Resident", hint: "How much of it is in memory now.", width: 76, isRight: true)
        case .own: PlainListColumn(id: rawValue, title: "Private", hint: "In memory, and no other program uses it.", width: 74, isRight: true)
        case .shared: PlainListColumn(id: rawValue, title: "Shared", hint: "In memory, and other programs use it too, or can.", width: 74, isRight: true)
        case .dirty: PlainListColumn(id: rawValue, title: "Dirty", hint: "In memory and written to: it cannot be read again from a file.", width: 74, isRight: true, isUsual: false)
        case .swapped: PlainListColumn(id: rawValue, title: "Swapped", hint: "Moved out of the memory by macOS: compressed or on the disk.", width: 78, isRight: true, isUsual: false)
        case .mostProtection: PlainListColumn(id: rawValue, title: "Greatest protection", hint: "The most that the program can ever be allowed to do with it.", width: 138, isUsual: false)
        }
    }
}

/// The raw value is what is stored.
enum ProcessMemoryOption: String, CaseIterable, Sendable {
    case hideFree, hideReserved, hideGuard, highlightPrivate, highlightExecutable, highlightChanged

    static let all: [PlainListOption] = allCases.map { one in
        switch one {
        case .hideFree: PlainListOption(id: one.rawValue, title: "Hide Free Ranges", hint: "Leaves out the gaps between two regions.", isUsual: true)
        case .hideReserved: PlainListOption(id: one.rawValue, title: "Hide Reserved Ranges", hint: "Leaves out addresses that are only set aside: no memory is behind them yet.", isUsual: true)
        case .hideGuard: PlainListOption(id: one.rawValue, title: "Hide Guard Pages", hint: "Leaves out the pages beside stacks and heaps that stop a program which runs over their end.")
        case .highlightPrivate: PlainListOption(id: one.rawValue, title: "Highlight Private", hint: "Colours regions with pages in memory that no other program uses.")
        case .highlightExecutable: PlainListOption(id: one.rawValue, title: "Highlight Executable", hint: "Colours regions that the program can run code from. This colour comes before the other two.")
        case .highlightChanged: PlainListOption(id: one.rawValue, title: "Highlight Changed", hint: "Colours regions of which the program has changed its own copy. This colour comes before Private.")
        }
    }
}

/// One region as the page shows it.
struct ProcessMemoryLine {
    let region: MemoryRegion
    /// Of the kernel, in bytes.
    let page: UInt64

    private static let columns = ProcessMemoryColumn.allCases
    static func hex(_ address: UInt64) -> String { "0x" + String(address, radix: 16) }

    /// "rw-"
    static func short(_ protection: UInt32) -> String {
        (protection & 1 != 0 ? "r" : "-") + (protection & 2 != 0 ? "w" : "-") + (protection & 4 != 0 ? "x" : "-")
    }
    static func words(_ protection: UInt32) -> String {
        let all = [(UInt32(1), "readable"), (2, "writable"), (4, "executable")].filter { protection & $0.0 != 0 }.map(\.1)
        guard let last = all.last else { return "no access" }
        return all.count == 1 ? last : all.dropLast().joined(separator: ", ") + " and " + last
    }

    func bytes(_ pages: UInt32) -> UInt64 {
        let (count, isOver) = UInt64(pages).multipliedReportingOverflow(by: page)
        return isOver ? .max : count
    }

    private var useText: String {
        switch region.use {
        case .file, .other: ""
        case .guardPage: "Guard page"
        case .reserved: "Reserved"
        case .sharedCache: "Apple's libraries"
        case .heap: "Heap"
        case .stack: "Stack"
        }
    }

    /// None is an empty place that is sorted as 0.
    private func amount(_ pages: UInt32?) -> PlainListCell {
        guard let pages else { return PlainListCell(unknown: "macOS does not tell who else uses it.") }
        let count = bytes(pages)
        return PlainListCell(count == 0 ? "" : ProcessLibraryLine.bytes(count), Double(count))
    }

    func cell(_ column: ProcessMemoryColumn) -> PlainListCell {
        switch column {
        case .address: return PlainListCell(Self.hex(region.address), Double(region.address))
        case .type: return PlainListCell(region.kind)
        case .size: return PlainListCell(ProcessLibraryLine.bytes(region.size), Double(region.size))
        case .protection: return PlainListCell(Self.short(region.protection), hint: Self.words(region.protection))
        case .use:
            guard let file = region.file else {
                let hint: String? = switch region.use {
                case .sharedCache: "The shared cache of Apple's libraries: the same for all programs."
                case .reserved: "Only the addresses are taken; there is no memory yet."
                default: nil
                }
                return PlainListCell(useText, hint: hint)
            }
            return file.path.isEmpty ? PlainListCell(unknown: "macOS does not tell its path.") : PlainListCell(ProcessText.shown(file.path), hint: ProcessText.shown(file.path))
        case .resident: return amount(region.resident)
        case .own: return amount(region.privatePages)
        case .shared: return amount(region.sharedPages)
        case .dirty: return amount(region.dirtied)
        case .swapped: return amount(region.swapped)
        case .mostProtection: return PlainListCell(Self.short(region.mostProtection), hint: Self.words(region.mostProtection))
        }
    }

    /// The order of the original: executable, changed, private.
    func colour(_ on: Set<ProcessMemoryOption>) -> ProcessRowKind? {
        if on.contains(.highlightExecutable), region.canRun { return .executable }
        if on.contains(.highlightChanged), region.isChanged { return .changed }
        if on.contains(.highlightPrivate), let pages = region.privatePages, pages > 0 { return .privatePages }
        return nil
    }

    /// "Private", "Heap"
    var kindAndName: [String] {
        [region.kind, region.file.map { ProcessText.shown(($0.path as NSString).lastPathComponent) } ?? (useText == region.kind ? "" : useText)].filter { !$0.isEmpty }
    }
    var spoken: String {
        (kindAndName + [StatsFormat.bytes(Double(region.size)), Self.words(region.protection), "at \(Self.hex(region.address))"]).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    func row(_ on: Set<ProcessMemoryOption>) -> PlainListRow {
        let kind = colour(on)
        var row = PlainListRow(id: Self.hex(region.address), count: Self.columns.count, spoken: kind.map { "\(spoken), \($0.word)" } ?? spoken, kind: kind) { cell(Self.columns[$0]) }
        row.span = Self.span(region.address, region.size)
        switch region.use {
        case .guardPage: row.option = ProcessMemoryOption.hideGuard.rawValue
        case .reserved: row.option = ProcessMemoryOption.hideReserved.rawValue
        default: break
        }
        if let file = region.file, file.isPath { (row.path, row.canOpen) = (file.path, true) }
        return row
    }

    private static func span(_ from: UInt64, _ size: UInt64) -> Range<UInt64> {
        let (end, isOver) = from.addingReportingOverflow(size)
        return from..<(isOver ? .max : end)
    }

    /// A gap. It has the address of what was there before, so a chosen row stays chosen.
    static func free(_ gap: Range<UInt64>) -> PlainListRow {
        let size = gap.upperBound - gap.lowerBound
        let cells = ProcessMemoryColumn.allCases.map { column -> PlainListCell in
            switch column {
            case .address: PlainListCell(hex(gap.lowerBound), Double(gap.lowerBound))
            case .type: PlainListCell("Free")
            case .size: PlainListCell(ProcessLibraryLine.bytes(size), Double(size))
            case .protection, .use, .mostProtection: PlainListCell(none: "Nothing is here.")
            case .resident, .own, .shared, .dirty, .swapped: PlainListCell("", 0)
            }
        }
        var row = PlainListRow(id: hex(gap.lowerBound), cells: cells, spoken: "Free, \(StatsFormat.bytes(Double(size))), at \(hex(gap.lowerBound))")
        row.option = ProcessMemoryOption.hideFree.rawValue
        row.span = gap
        return row
    }
}

/// What the page shows beside the rows.
enum ProcessMemoryState: Equatable, Sendable {
    case late, given(status: String, hint: String, isEmpty: Bool), not(String)

    init(_ reading: MemoryMapReading, page: UInt64) {
        func add(_ sum: UInt64, _ more: UInt64) -> UInt64 {
            let (all, isOver) = sum.addingReportingOverflow(more)
            return isOver ? .max : all
        }
        var size: UInt64 = 0, resident: UInt64 = 0
        for region in reading.regions {
            switch region.use {
            case .guardPage, .reserved, .sharedCache: continue
            case .file, .heap, .stack, .other: break
            }
            size = add(size, region.size)
            resident = add(resident, ProcessMemoryLine(region: region, page: page).bytes(region.resident))
        }
        let count = reading.regions.count, isFull = !reading.isWhole && count >= MemoryMapReading.most
        let all = (isFull ? "The first " : "") + count.formatted() + (count == 1 ? " region" : " regions")
        let cut = reading.isWhole ? "" : isFull ? "There are more; the list ends here." : "The reading broke off: there may be more."
        self = .given(status: "\(all), \(StatsFormat.bytes(Double(size))); \(StatsFormat.bytes(Double(resident))) in memory" + (cut.isEmpty ? "" : ". " + cut),
                      hint: "The two sums leave out guard pages, reserved ranges and the shared cache of Apple's libraries, which all programs have. The list is read once; Refresh (\u{2318}R) reads it again."
                          + (cut.isEmpty ? "" : " " + cut),
                      isEmpty: count == 0)
    }

    var status: String { if case .given(let status, _, false) = self { status } else { "" } }
    var hint: String { if case .given(_, let hint, false) = self { hint } else { "" } }
    /// In place of the rows.
    var instead: String? {
        switch self {
        case .late: "Reading the memory map\u{2026}"
        case .given(_, _, let isEmpty): isEmpty ? "There are no memory regions to display." : nil
        case .not(let why): why
        }
    }
}

/// One reading as rows; made off the main thread.
struct ProcessMemoryRows: Equatable, Sendable {
    let rows: [PlainListRow], state: ProcessMemoryState

    init(_ reading: MemoryMapReading, page: UInt64 = MemoryMapReading.kernelPage, _ on: Set<ProcessMemoryOption>) {
        var all: [PlainListRow] = [], last: MemoryRegion?
        all.reserveCapacity(reading.regions.count)
        for region in reading.regions {
            if !on.contains(.hideFree), let last, let gap = MemoryMapReading.gap(after: last, before: region) { all.append(ProcessMemoryLine.free(gap)) }
            all.append(ProcessMemoryLine(region: region, page: page).row(on))
            last = region
        }
        rows = all
        state = ProcessMemoryState(reading, page: page)
    }
}

/// Reads for the Memory page: once when the page is opened or seen again, and then only when it is asked to.
@MainActor
final class ProcessMemoryReader {
    typealias Answer = ProcessDetailAnswer<MemoryMapReading>
    /// #3303: what the root helper tells when macOS refused. `isShown`: there is a list on the page. nil: nobody wants it any more.
    typealias Further = @Sendable (_ own: Answer, _ isShown: Bool, _ isWanted: @Sendable () -> Bool) async -> Answer?
    private let id: ProcessIdentity, read: @Sendable (ProcessIdentity, () -> Bool) -> Answer, further: Further
    private let list: PlainList, live: ProcessDetailLive
    /// The page is on screen, also after the program ended; the program is still read.
    var isOnPage: () -> Bool = { false }, isLive: () -> Bool = { false }

    private(set) var reading: MemoryMapReading?
    /// #3562: the map of now, for a window that shows one of its regions.
    var map: @Sendable () async -> MemoryMapReading? {
        let id = id, read = read
        return { await ProcessDetailWork.files { read(id) { true } }.value }
    }
    private var visit = ProcessWanted(), isDue = true
    private(set) var isAsking = false
    private var isShowing = false, isShowWanted = false
    /// For tests: nothing is on its way.
    var isIdle: Bool { !isAsking && !isShowing && !list.isArranging }

    init(id: ProcessIdentity, read: @escaping @Sendable (ProcessIdentity, () -> Bool) -> Answer, further: @escaping Further,
         list: PlainList, live: ProcessDetailLive) {
        (self.id, self.read, self.further, self.list, self.live) = (id, read, further, list, live)
        nameHidden()
        list.onOption = { [weak self] in
            self?.nameHidden()
            self?.show()
        }
    }

    private var on: Set<ProcessMemoryOption> { Set(ProcessMemoryOption.allCases.filter { list.isOn($0.rawValue) }) }
    private func nameHidden() {
        let on = on
        list.hiddenWords = !on.contains(.hideGuard) ? "reserved" : on.contains(.hideReserved) ? "reserved or guard pages" : "guard pages"
    }

    /// The page is left, covered or closed, or the program ended.
    func rest() {
        visit.stop()
        visit = ProcessWanted()
        isDue = true
    }

    /// The next `ask` reads. One that is under way is as good; after `rest` it is due already.
    func want() { if !isAsking { isDue = true } }

    func refresh() {
        want()
        ask()
    }

    /// Comes with each look at the program.
    func ask() {
        guard isDue, !isAsking, isLive(), isOnPage() else { return }
        (isDue, isAsking) = (false, true)
        live.isReadingMemory = true
        let id = id, read = read, visit = visit, further = further, isShown = reading != nil
        Task { [weak self] in
            var found = await ProcessDetailWork.openFiles(of: id, for: .memory, visit) { read(id) { visit.isOn } }
            if let own = found { found = await further(own, isShown) { visit.isOn } }
            guard let self else { return }
            isAsking = false
            // With new regions the button says so until their rows are there.
            defer { if !isShowing, !isAsking { live.isReadingMemory = false } }
            // Left meanwhile, and perhaps back already: then at once.
            guard visit.isOn, isLive(), isOnPage() else { return ask() }
            switch found {
            case .given(let new):
                reading = new
                show()
            // The next look at the program says that it ended; late: the root helper's answer was missed; nil: the call of an earlier window is still out.
            case .not(.ended), .late, nil: isDue = true
            case .not(let why):
                reading = nil
                list.empty()
                live.memory = .not(ProcessGeneralContent.text(why))
            }
        }
    }

    /// The rows of the last reading, with the options of now. One at a time, so that an older one never comes last.
    private func show() {
        guard reading != nil, isOnPage() else { return }
        guard !isShowing else { return isShowWanted = true }
        guard let reading else { return }
        isShowing = true
        let on = on, past = list.past(), visit = visit
        Task { [weak self] in
            let (made, state) = await ProcessDetailWork.kernel { () -> (PlainListMade, ProcessMemoryState) in
                let new = ProcessMemoryRows(reading, on)
                return (past.made(new.rows, at: reading.time, longest: 0, off: []), new.state)
            }
            guard let self else { return }
            isShowing = false
            live.isReadingMemory = isAsking
            let isMore = isShowWanted
            isShowWanted = false
            // Refused meanwhile: there are no rows any more.
            if self.reading != nil, visit.isOn, isOnPage() {
                list.take(made)
                if live.memory != state { live.memory = state }
            }
            if isMore || !visit.isOn && !isLive() { show() }
        }
    }
}

struct ProcessMemoryPage: View {
    @ObservedObject var live: ProcessDetailLive
    let list: PlainList
    /// The program ended: there is nothing to read again.
    let isOver: Bool
    let refresh: () -> Void

    var body: some View {
        PlainListView(list: list, instead: live.memory.instead, status: live.memory.status, statusHint: live.memory.hint,
                      refresh: PlainListRefresh(isReading: live.isReadingMemory, isOn: !isOver, hint: "Reads the memory map again (\u{2318}R)", run: refresh))
    }
}

import Darwin
import Foundation
import ProcessMemoryCore
import StatsCore

/// #3446: one region of the opened program. Where it lies and which file lies there are the other program's: they are printed nowhere.
struct ProcessLabRegion: Equatable, Sendable, PointerMapPrivate {
    /// The file that lies there. `name` and `path` are cleaned; `raw` is what Finder gets, nil when macOS did not tell all of it.
    struct File: Hashable, Sendable, PointerMapPrivate { let name: String, path: String, raw: String? }

    let start: UInt64, size: UInt64
    /// VM_PROT_ now, and the most it can become; nil: macOS did not tell.
    let protection: UInt32, most: UInt32?
    /// In the words of the Inspector's Memory page (StatsCore.MemoryRegion.kind).
    let kind: String
    let file: File?

    /// The address of its last byte.
    var last: UInt64 { Self.last(start, size) }
    var canWrite: Bool { protection & UInt32(VM_PROT_WRITE) != 0 }
    var canRun: Bool { protection & UInt32(VM_PROT_EXECUTE) != 0 }
    func holds(_ address: UInt64) -> Bool { start <= address && address <= last }

    static func last(_ start: UInt64, _ size: UInt64) -> UInt64 {
        let (sum, isOver) = start.addingReportingOverflow(max(size, 1) - 1)
        return isOver ? .max : sum
    }
}

/// All regions of one moment, by address, without the free gaps between them.
struct ProcessLabRegionList: Sendable, PointerMapPrivate {
    let rows: [ProcessLabRegion]
    /// false: the walk ended early, or there are more than Prosper lists.
    let isWhole: Bool
    /// false: macOS told neither files nor the most that a region may become.
    let hasFiles: Bool

    /// The memory tool names all that can be read, also inside the shared cache of macOS' libraries. What the kernel tells everybody of
    /// the program (`map`, as on the Inspector's page) adds the files, the greatest rights, and the regions that nobody can read.
    static func of(_ regions: [MachRegion], isWhole: Bool, _ map: MemoryMapReading?) -> ProcessLabRegionList {
        let tool = regions.filter { $0.memory.size > 0 }.sorted { $0.memory.start < $1.memory.start }
        let known = (map?.regions ?? []).filter { $0.size > 0 }.sorted { $0.address < $1.address }
        var files: [String: ProcessLabRegion.File] = [:], rows: [ProcessLabRegion] = []
        rows.reserveCapacity(tool.count + known.count / 4)
        func file(_ one: StatsCore.MemoryRegion.File?) -> ProcessLabRegion.File? {
            guard let one else { return nil }
            let key = (one.isPath ? "1" : "0") + one.path
            if let file = files[key] { return file }
            let path = ProcessLabFiles.cut(ProcessText.shown(one.path)), name = ProcessLabFiles.cut(ProcessText.shown((one.path as NSString).lastPathComponent))
            let new = ProcessLabRegion.File(name: name.isEmpty ? "Not known" : name, path: path.isEmpty ? "macOS does not tell its path." : path, raw: one.isPath ? one.path : nil)
            files[key] = new
            return new
        }
        var at = 0
        for region in tool {
            let start = region.memory.start
            while at < known.count, ProcessLabRegion.last(known[at].address, known[at].size) < start { at += 1 }
            let around = at < known.count && known[at].address <= start ? known[at] : nil
            let protection = UInt32(bitPattern: region.protection)
            var one = StatsCore.MemoryRegion(address: start, size: region.memory.size, protection: protection, file: around?.file)
            (one.tag, one.share, one.resident) = (region.tag, around?.share ?? .none, 1)
            // The kernel tells one line for the whole cache: its greatest rights are not those of each part.
            let isPart = one.use == .sharedCache && around?.size != region.memory.size
            rows.append(ProcessLabRegion(start: start, size: region.memory.size, protection: protection, most: isPart ? nil : around?.mostProtection, kind: one.kind, file: file(one.file)))
        }
        // Those without the right to read, where the tool named nothing.
        let count = rows.count
        var next = 0
        for one in known where one.protection & UInt32(VM_PROT_READ) == 0 {
            while next < count, rows[next].last < one.address { next += 1 }
            if next < count, rows[next].start <= ProcessLabRegion.last(one.address, one.size) { continue }
            rows.append(ProcessLabRegion(start: one.address, size: one.size, protection: one.protection, most: one.mostProtection, kind: one.kind, file: file(one.file)))
        }
        rows.sort { $0.start < $1.start }
        return ProcessLabRegionList(rows: rows, isWhole: isWhole && map?.isWhole ?? true, hasFiles: map != nil)
    }
}

/// What a person asks of the list.
struct ProcessLabRegionQuery: Equatable, Sendable, PointerMapPrivate {
    enum Switch: String, CaseIterable, Sendable {
        case writable = "Writable", executable = "Executable", file = "Of a file"
        var hint: String {
            switch self {
            case .writable: "Only regions that the program may write to now"
            case .executable: "Only regions that the program may run code from now"
            case .file: "Only regions in which a file lies"
            }
        }
        func takes(_ region: ProcessLabRegion) -> Bool {
            switch self {
            case .writable: region.canWrite
            case .executable: region.canRun
            case .file: region.file != nil
            }
        }
    }
    /// Folded. Each must be in the kind, or in the name or path of the file.
    var words: [String] = []
    var address: UInt64?
    var only: Set<Switch> = []
    var isEmpty: Bool { words.isEmpty && address == nil && only.isEmpty }
}

enum ProcessLabRegionColumn: String, CaseIterable, Sendable {
    case start = "First Address", last = "Last Address", size = "Size", rights = "Rights", most = "At Most", kind = "Kind", file = "File"
    var width: (least: CGFloat, usual: CGFloat) {
        switch self {
        case .start, .last: (124, 134)
        case .size: (84, 92)
        case .rights: (68, 70)
        case .most: (78, 80)
        case .kind: (96, 160)
        case .file: (120, 300)
        }
    }
    var hint: String {
        switch self {
        case .start: "Where the region begins."
        case .last: "The address of its last byte."
        case .size: "How many addresses it takes. Not all of them need to have memory."
        case .rights: "What the program may do with it now: read (r), write (w), run code from it (x)."
        case .most: "The most that the program can ever be allowed to do with it."
        case .kind: "What kind of memory it is, in the words of macOS."
        case .file: "The file that lies there."
        }
    }
}

/// The rows as they stand in the window. Made beside the main thread; it never changes.
struct ProcessLabRegionsShown: Sendable, PointerMapPrivate {
    struct Sort: Equatable, Sendable { var column = ProcessLabRegionColumn.start, isDescending = false }
    let turn: Int
    let rows: [ProcessLabRegion]
    /// Of a region's first address.
    let places: [UInt64: Int]
    let bytes: UInt64
    /// Of all regions, also of those that are hidden.
    let all: Int, allBytes: UInt64
    let isWhole: Bool, hasFiles: Bool
    let query: ProcessLabRegionQuery, sort: Sort
    var hidden: Int { all - rows.count }

    /// nil: it would say the same as `old`.
    static func of(_ list: ProcessLabRegionList, _ query: ProcessLabRegionQuery, _ sort: Sort, turn: Int, old: ProcessLabRegionsShown?) -> ProcessLabRegionsShown? {
        struct Text: Hashable { let kind: String, file: ProcessLabRegion.File? }
        var fits: [Text: Bool] = [:]
        func hasWords(_ region: ProcessLabRegion) -> Bool {
            guard !query.words.isEmpty else { return true }
            let key = Text(kind: region.kind, file: region.file)
            if let known = fits[key] { return known }
            let text = RowMatcher.Form.folded.of([region.kind, region.file?.name ?? "", region.file?.path ?? ""].joined(separator: "\n"))
            let new = query.words.allSatisfy { text.range(of: $0, options: .literal) != nil }
            fits[key] = new
            return new
        }
        let some = query.isEmpty ? list.rows : list.rows.filter { region in
            query.address.map(region.holds) ?? true && query.only.allSatisfy { $0.takes(region) } && hasWords(region)
        }
        let rows = sorted(some, sort), allBytes = sum(list.rows)
        if let old, old.query == query, old.sort == sort, old.all == list.rows.count, old.allBytes == allBytes, old.isWhole == list.isWhole, old.hasFiles == list.hasFiles, old.rows == rows { return nil }
        return ProcessLabRegionsShown(turn: turn, rows: rows, places: Dictionary(rows.enumerated().map { ($1.start, $0) }, uniquingKeysWith: { first, _ in first }),
                                      bytes: sum(rows), all: list.rows.count, allBytes: allBytes, isWhole: list.isWhole, hasFiles: list.hasFiles, query: query, sort: sort)
    }

    private static func sum(_ rows: [ProcessLabRegion]) -> UInt64 {
        rows.reduce(0) { all, one in
            let (sum, isOver) = all.addingReportingOverflow(one.size)
            return isOver ? .max : sum
        }
    }

    /// Those that stand by address already. What is not known comes last, whichever way; the same by address.
    private static func sorted(_ rows: [ProcessLabRegion], _ sort: Sort) -> [ProcessLabRegion] {
        /// Each text is compared once, not once for each row.
        func ranks(_ text: (ProcessLabRegion) -> String?) -> [UInt64?] {
            let texts = rows.map(text), all = Set(texts.compactMap { $0 }).sorted { a, b in
                let order = a.localizedStandardCompare(b)
                return order == .orderedSame ? a < b : order == .orderedAscending
            }
            let places = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1, UInt64($0)) })
            return texts.map { $0.flatMap { places[$0] } }
        }
        let keys: [UInt64?]
        switch sort.column {
        case .start, .last: return sort.isDescending ? rows.reversed() : rows      // none overlap
        case .size: keys = rows.map(\.size)
        case .rights: keys = rows.map { UInt64($0.protection & 7) }
        case .most: keys = rows.map { $0.most.map { UInt64($0 & 7) } }
        case .kind: keys = ranks(\.kind)
        case .file: keys = ranks { $0.file?.name }
        }
        return rows.indices.sorted { a, b in
            switch (keys[a], keys[b]) {
            case (let x?, let y?): x == y ? a < b : sort.isDescending ? x > y : x < y
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a < b
            }
        }.map { rows[$0] }
    }
}

/// What a row says.
struct ProcessLabRegionWords {
    static let unknown = "\u{2013}"
    let locale: Locale

    func number(_ number: Int) -> String { number.formatted(.number.locale(locale)) }
    func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale)) }

    func text(_ region: ProcessLabRegion, _ column: ProcessLabRegionColumn) -> String {
        switch column {
        case .start: ProcessLabFiles.hex(region.start)
        case .last: ProcessLabFiles.hex(region.last)
        case .size: size(region.size)
        case .rights: ProcessMemoryLine.short(region.protection)
        case .most: region.most.map(ProcessMemoryLine.short) ?? Self.unknown
        case .kind: region.kind
        case .file: region.file?.name ?? Self.unknown
        }
    }
    func tip(_ region: ProcessLabRegion, _ column: ProcessLabRegionColumn) -> String {
        switch column {
        case .start, .last, .kind: text(region, column)
        case .size: "\(region.size.formatted(.number.locale(locale))) bytes"
        case .rights: ProcessMemoryLine.words(region.protection)
        case .most: region.most.map(ProcessMemoryLine.words) ?? "macOS did not tell this."
        case .file: region.file?.path ?? "No file lies here."
        }
    }
    func spoken(_ region: ProcessLabRegion) -> String {
        [region.kind, region.file?.name ?? "", size(region.size), ProcessMemoryLine.words(region.protection), "at \(ProcessLabFiles.hex(region.start))"].filter { !$0.isEmpty }.joined(separator: ", ")
    }
    /// One line of a copy: the size in bytes, the whole path.
    func line(_ region: ProcessLabRegion) -> String {
        [text(region, .start), text(region, .last), String(region.size), text(region, .rights), region.most.map(ProcessMemoryLine.short) ?? "", region.kind, region.file.map { $0.raw == nil ? $0.name : $0.path } ?? ""].joined(separator: "\t")
    }

    /// At the bottom: what is shown, what there is, and what is hidden.
    func sum(_ shown: ProcessLabRegionsShown) -> String {
        let all = "\(number(shown.all)) \(shown.all == 1 ? "region" : "regions")"
        var parts = [shown.query.isEmpty ? "\(all), \(size(shown.allBytes))" : "\(number(shown.rows.count)) of \(all), \(size(shown.bytes)) of \(size(shown.allBytes)). \(number(shown.hidden)) hidden by the filter"]
        if !shown.isWhole { parts.append("There may be more: the list is not whole") }
        if !shown.hasFiles { parts.append("macOS did not tell files and greatest rights") }
        return parts.joined(separator: ". ") + (parts.count > 1 || !shown.query.isEmpty ? "." : "")
    }
}

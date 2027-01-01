import AppKit
import Darwin
import Foundation
import ProsperEngineKernel
import StatsCore

// #3103: one look at a program with Apple's `sample`, as the person and never as root, and what the window shows of it. The
// names in a report are other people's words: they are cleaned once, here, and go to no log or setting; an agent gets them when it asks for a sample (#3659).

/// A report as rows; made off the main thread.
struct ProcessStuckResult: Sendable {
    let report: SampleReport, found: StuckExplanation
    /// Of `sample` itself, for Save.
    let bytes: Data
    let seconds: Int, at: Date
    /// Of the thread at each place of the report. Its number; a second one with the same number has its place too.
    let keys: [String]
    /// The main thread first, then by the share of those that are busy or wait for a lock.
    let order: [Int]

    init?(_ bytes: Data, state: ProcessState, seconds: Int, at: Date, locale: Locale = .current) {
        guard let read = SampleReport.read(bytes) else { return nil }
        let report = Self.cleaned(read)
        (self.report, self.bytes, self.seconds, self.at) = (report, bytes, seconds, at)
        let found = StuckExplanation(report, state: state, locale: locale)
        self.found = found
        var seen = Set<String>()
        keys = report.threads.enumerated().map { place, thread in
            let key = String(thread.number)
            return seen.insert(key).inserted ? key : "\(key)#\(place)"
        }
        let weights = found.threads.map { thread -> Double in
            let all = thread.shares.reduce(0) { $0 + $1.samples }, held = thread.shares.filter { $0.reason == .busy || $0.reason == .lock }.reduce(0) { $0 + $1.samples }
            return all > 0 ? Double(held) / Double(all) : 0
        }
        order = report.threads.indices.sorted { a, b in
            let (first, second) = (report.threads[a], report.threads[b])
            if first.isMain != second.isMain { return first.isMain }
            return weights[a] == weights[b] ? a < b : weights[a] > weights[b]
        }
    }

    /// Line breaks and marks that turn the reading direction go from every name that is shown or copied.
    static func cleaned(_ report: SampleReport) -> SampleReport {
        var report = report
        report.name = report.name.map(ProcessText.shown)
        report.path = report.path.map(ProcessText.shown)
        for thread in report.threads.indices {
            report.threads[thread].name = ProcessText.shown(report.threads[thread].name)
            if let queue = report.threads[thread].queue { report.threads[thread].queue?.name = ProcessText.shown(queue.name) }
            for call in report.threads[thread].calls.indices {
                let old = report.threads[thread].calls[call]
                report.threads[thread].calls[call].function = ProcessText.shown(old.function)
                report.threads[thread].calls[call].library = old.library.map(ProcessText.shown)
                report.threads[thread].calls[call].file = old.file.map(ProcessText.shown)
            }
        }
        return report
    }

    func place(of key: String) -> Int? { keys.firstIndex(of: key) }

    func title(_ place: Int) -> String {
        let thread = report.threads[place]
        if thread.isMain { return "Main Thread" }
        return thread.name.isEmpty ? thread.queue?.name ?? "" : thread.name
    }

    func threadRows(locale: Locale = .current) -> [PlainListRow] {
        func percent(_ part: Double) -> String { part.formatted(.percent.precision(.fractionLength(0)).locale(locale)) }
        return order.map { place in
            let thread = report.threads[place], found = found.threads[place], title = self.title(place)
            let all = max(found.shares.reduce(0) { $0 + $1.samples }, 1)
            let shares = found.shares.map { "\($0.reason.title) (\(percent(Double($0.samples) / Double(all))))" }.joined(separator: ", ")
            var name = title.isEmpty ? PlainListCell(unknown: "The program gave this thread no name, and it works on no queue.") : PlainListCell(title)
            name.isBold = thread.isMain
            if let queue = thread.queue, !queue.name.isEmpty { name.hint = "Queue: \(queue.name)" }
            let cells = [
                PlainListCell(String(thread.number), Double(thread.number)), name,
                PlainListCell(found.reason.title, hint: shares.isEmpty ? nil : shares),
                found.shares.isEmpty ? PlainListCell(unknown: "The report has no calls of this thread.") : PlainListCell(percent(found.part), found.part, hint: shares),
            ]
            return PlainListRow(id: keys[place], cells: cells, spoken: "\(title.isEmpty ? "Thread \(thread.number)" : title), \(found.reason.title)")
        }
    }

    /// The heaviest path of a thread. Row 0 is the last function.
    /// `highlights`: those of macOS have its row colour. `program`: the path of the program itself, for Show Library in Finder.
    func callRows(_ place: Int, highlights: Bool = false, program: String? = nil) -> [PlainListRow] {
        let calls = report.threads[place].calls, owner = report.owner
        return found.threads[place].path.enumerated().map { row, at in
            let call = calls[at], isOwn = owner.isOwn(call), isOfMacOS = !isOwn && call.library != nil, isDim = isOfMacOS && !highlights
            func quiet(_ text: String?, _ none: String, _ number: Double? = nil, hint: String? = nil) -> PlainListCell {
                text.map { PlainListCell($0, number, hint: hint, isDim: isDim) } ?? PlainListCell(none: none)
            }
            var function = PlainListCell(call.function, isDim: isDim)
            function.isBold = isOwn
            let several = call.addresses.count > 1 || call.hasMorePlaces ? "The first of several places in this function" : nil
            let offset: PlainListCell = if let first = call.offsets.first {
                quiet("+ \(first)", "", Double(first), hint: several)
            } else {
                quiet(call.libraryOffset.map { "+ 0x" + String($0, radix: 16) }, "The report does not say it.", call.libraryOffset.map(Double.init), hint: "From the beginning of the library: macOS has no name for the function")
            }
            let source = call.file.map { file in file + (call.line.map { ":\($0)" } ?? "") }
            var new = PlainListRow(id: String(row), cells: [
                quiet(String(row), "", Double(row)), function, quiet(call.library, "This code belongs to no file."), offset,
                quiet(call.addresses.first.map { "0x" + String($0, radix: 16) }, "The report does not say it.", call.addresses.first.map(Double.init), hint: several),
                quiet(source, "The report does not say it."),
            ], spoken: "\(row), \(call.function), \(call.library ?? "no library")" + (highlights && isOfMacOS ? ", \(ProcessRowKind.system.word)" : ""),
               kind: highlights && isOfMacOS ? .system : nil)
            if isOfMacOS { new.option = ProcessStuckList.hideMacOS }
            if isOwn { new.option = ProcessStuckList.hideOwn }
            new.path = ProcessStackLibrary.path(of: call, in: report, program: program)
            return new
        }
    }
}

/// The two lists of the window.
enum ProcessStuckList {
    static let hideMacOS = "hideMacOS", hideOwn = "hideOwn", highlight = "highlightMacOS"
    static let options = [
        PlainListOption(id: hideMacOS, title: "Hide macOS", hint: "Shows only the functions of the program itself and of what it brought along"),
        PlainListOption(id: hideOwn, title: "Hide Own Frames", hint: "Leaves out the functions of the program itself and of what it brought along"),
        PlainListOption(id: highlight, title: "Highlight System Frames", hint: "Gives the functions of macOS the colour that programs of macOS have in the list of processes"),
    ]
    /// #3235: for the View menu of a window with these options.
    @MainActor static func items(_ list: PlainList) -> [NSMenuItem] {
        options.map { option in
            let item = ProcessMenuItem(title: option.title) { [weak list] in list?.turn(option.id) }
            (item.state, item.toolTip) = (list.isOn(option.id) ? .on : .off, option.hint)
            return item
        }
    }
    /// What the hidden functions are called.
    @MainActor static func hidden(_ list: PlainList) -> String {
        switch (list.isOn(hideMacOS), list.isOn(hideOwn)) {
        case (true, true): "of macOS and of the program"
        case (_, true): "of the program"
        default: "of macOS"
        }
    }
    static let threads = [
        PlainListColumn(id: "number", title: "Thread", hint: "The number of the thread, as on the page Threads.", width: 88, isRight: true),
        PlainListColumn(id: "name", title: "Name or queue", hint: "The name the program gave this thread, else the queue it works on.", width: 112, isWide: true),
        PlainListColumn(id: "waits", title: "Waits for", hint: "What the thread did most of the time.", width: 160),
        PlainListColumn(id: "share", title: "Share", hint: "How much of the time it did that.", width: 64, isRight: true),
    ]
    static let calls = [
        PlainListColumn(id: "row", title: "#", hint: "0 is the last function; each one was called by the one below it.", width: 38, isRight: true),
        PlainListColumn(id: "function", title: "Function", hint: "Those of the program itself stand out.", width: 176, isWide: true),
        PlainListColumn(id: "library", title: "Library", hint: "The file that the function belongs to.", width: 136),
        PlainListColumn(id: "offset", title: "Offset", hint: "How far into the function.", width: 72, isRight: true),
        PlainListColumn(id: "address", title: "Address", hint: "Where it stands in the memory of the program.", width: 98, isRight: true),
        PlainListColumn(id: "source", title: "Source", hint: "The file and the line, where the program tells them.", width: 100),
    ]
}

/// How one look ended.
enum ProcessStuckAnswer: Sendable {
    case found(ProcessStuckResult)
    /// Also when another program has its pid now.
    case ended
    /// With the seconds it was given.
    case late(Int)
    /// macOS did not say whether it is still the same program.
    case unsure
    /// With the last words of `sample`.
    case refused(String)
    case notStarted, noReport, stopped
}

/// Runs `sample`. The seams are what a row replaces: no row looks at a program of the person.
struct ProcessStuckSampler: Sendable {
    static let tool = "/usr/bin/sample"
    /// For the whole run: a large program needs a while for its names after the look itself.
    static func longest(_ seconds: Int) -> Int { seconds + 20 }
    static let mostBytes = 64 << 20, mostWords = 300

    var look: @Sendable (ProcessIdentity) -> ProcessLook
    var run: @Sendable (_ argv: [String], _ longest: TimeInterval) async -> ProcessRun.Result = { argv, longest in
        await ProcessRun.run(argv: argv, cwd: URL(fileURLWithPath: "/"), timeout: longest, maxBytes: 1 << 16, longest: longest, isCounted: false)
    }
    /// The app's temporary folder.
    var parent: @Sendable () -> String = { NSTemporaryDirectory() }
    var now: @Sendable () -> Date = { Date() }

    static func live() -> ProcessStuckSampler {
        ProcessStuckSampler(look: ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }.look)
    }

    /// The folder of this look is gone when it returns, however it ends.
    func take(_ id: ProcessIdentity, seconds: Int) async -> ProcessStuckAnswer {
        let look = look
        guard !Task.isCancelled, let folder = Self.folder(in: parent()) else { return Task.isCancelled ? .stopped : .notStarted }
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let file = folder + "/report.txt"
        let before: ProcessState
        switch await ProcessDetailWork.kernel({ look(id) }) {
        case .there(let row, _) where row.id == id && row.state != .zombie: before = row.state ?? .unknown
        case .there, .ended: return .ended
        case .failed: return .unsure
        }
        let ran = await run([Self.tool, String(id.pid), String(seconds), "-file", file], TimeInterval(Self.longest(seconds)))
        if Task.isCancelled { return .stopped }
        let after: ProcessState
        switch await ProcessDetailWork.kernel({ look(id) }) {
        case .there(let row, _) where row.id == id && row.state != .zombie: after = row.state ?? .unknown
        case .there, .ended: return .ended
        case .failed: return .unsure
        }
        if ran.timedOut { return .late(Self.longest(seconds)) }
        if ran.error != nil { return .notStarted }
        // Paused all the time, not only at one end of it.
        let state = before == .stopped && after != .stopped ? after : before == after ? after : .unknown
        let now = now()
        return await ProcessDetailWork.kernel {
            let bytes = Self.bytes(file)
            if let bytes, let result = ProcessStuckResult(bytes, state: state, seconds: seconds, at: now) { return .found(result) }
            return ran.status == 0 && bytes != nil ? .noReport : .refused(Self.words(ran.stderr.isEmpty ? ran.stdout : ran.stderr))
        }
    }

    /// Of its own, mode 0700. nil: it could not be made.
    static func folder(in parent: String) -> String? {
        var name = Array((parent + "/prosper-sample.XXXXXX").utf8CString)
        return name.withUnsafeMutableBufferPointer { text in text.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) } }
    }

    private static func bytes(_ file: String) -> Data? {
        guard let open = FileHandle(forReadingAtPath: file) else { return nil }
        defer { try? open.close() }
        guard let bytes = try? open.read(upToCount: mostBytes), !bytes.isEmpty else { return nil }
        return bytes
    }

    /// The last line, cut. `sample` advises to try again as root: that is left out, Prosper never does it.
    static func words(_ text: String) -> String {
        guard let last = text.split(whereSeparator: \.isNewline).last(where: { !$0.allSatisfy(\.isWhitespace) }) else { return "" }
        var line = ProcessText.shown(String(last))
        if let root = line.range(of: "sudo", options: .caseInsensitive) {
            line = line[..<root.lowerBound].lastIndex(of: ";").map { String(line[..<$0]) + "." } ?? ""
        }
        return line.count > mostWords ? line.prefix(mostWords) + "\u{2026}" : line
    }
}

/// At most two looks at once in the app; the others wait in the order they came.
@MainActor
final class ProcessStuckLine {
    static let most = 2
    private(set) var inside: Set<UUID> = []
    private var waiting: [(id: UUID, begin: () -> Void)] = []

    func enter(_ id: UUID, _ begin: @escaping () -> Void) {
        guard inside.count < Self.most else { return waiting.append((id, begin)) }
        inside.insert(id)
        begin()
    }

    /// Its program is gone, or it did not want to begin when its turn came.
    func leave(_ id: UUID) {
        guard inside.remove(id) != nil, !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        inside.insert(next.id)
        next.begin()
    }
}

/// #3235: the file of the library that a function belongs to, for the Finder.
enum ProcessStackLibrary {
    static let title = "Show Library in Finder", unknown = "The report does not tell where this file is"

    /// nil: not known. `sample` writes a path in somebody's own folder as "/Users/*/api": then only the program's own file is
    /// known, from the list of processes.
    static func path(of call: SampleReport.Call, in report: SampleReport, program: String?) -> String? {
        if let path = report.image(of: call)?.path, path.hasPrefix("/"), !path.contains("/*/") { return path }
        guard let library = call.library, let program, (program as NSString).lastPathComponent == library else { return nil }
        return program
    }

    /// Most libraries of macOS are no files: one cache holds them all. The folder around such a one is there in most cases.
    static func find(_ path: String) -> URL? {
        func isThere(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) == 0
        }
        if isThere(path) { return URL(fileURLWithPath: path) }
        guard path.hasPrefix("/System/") else { return nil }
        var folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1, !["framework", "bundle", "app", "xpc"].contains((folder as NSString).pathExtension) { folder = (folder as NSString).deletingLastPathComponent }
        return folder.count > 1 && isThere(folder) ? URL(fileURLWithPath: folder, isDirectory: true) : nil
    }

    static func gone(_ path: String) -> String {
        let name = ProcessText.shown((path as NSString).lastPathComponent)
        return ["/System/", "/usr/lib/"].contains { path.hasPrefix($0) } ? "\(name) is no file of its own: macOS keeps it in the one cache of its libraries" : "\(name) is no longer there"
    }

    /// The entry in the menu of a row.
    @MainActor static func entry(_ rows: [PlainListRow], _ show: @escaping (String) -> Void) -> PlainList.Main.Entry {
        let path = rows.count == 1 ? rows.first?.path : nil
        return .init(title: title, hint: path != nil ? "Selects the file that this function belongs to" : rows.count == 1 ? unknown : "\(title): choose one function first",
                     isEnabled: path != nil) { if let path { show(path) } }
    }
}

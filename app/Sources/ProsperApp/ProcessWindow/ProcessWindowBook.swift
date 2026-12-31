import AppKit
import StatsCore

// #3369: the titles of the windows for the main list, and which apps take no events.

extension MacWindowReading {
    /// What the column "Window Title" says of each program that has a real window: one at the level of ordinary windows, with a
    /// size and a title. The front one of those on screen comes first; with none on screen, the largest.
    func titles() -> [Int32: ProcessRowWindow] {
        let places = Dictionary(front.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UInt32>(), all: [Int32: [MacWindow]] = [:]
        for window in windows ?? [] where window.level == 0 && window.area > 0 && seen.insert(window.id).inserted { all[window.pid, default: []].append(window) }
        return all.mapValues { windows in
            let named = windows.filter { $0.title?.isEmpty == false }
            func isBefore(_ a: MacWindow, _ b: MacWindow) -> Bool {
                if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
                let (x, y) = (places[a.id] ?? .max, places[b.id] ?? .max)
                if a.isOnScreen, x != y { return x < y }
                return a.area != b.area ? a.area > b.area : a.id < b.id
            }
            guard let first = named.min(by: isBefore), let title = first.title else { return .noTitle }
            return .title(title, more: named.count - 1)
        }
    }
}

/// Which apps take no events, by what the window server itself says. No app is asked anything: one that hangs would not answer.
struct ProcessHangReader: Sendable {
    /// The apps that have a place in the window server.
    var apps: @MainActor @Sendable () -> [Int32] = { [] }
    /// nil: this version of macOS does not tell, and then nothing is said anywhere. Not called on the main thread.
    var isHung: (@Sendable (Int32) -> Bool)?
    /// The program that has this number now.
    var identity: @Sendable (Int32) -> ProcessIdentity? = { _ in nil }

    func hung(_ apps: [Int32]) -> Set<ProcessIdentity> {
        guard let isHung else { return [] }
        // Who it is comes first: a number that is given out again right after it is another program's.
        return Set(apps.compactMap { pid in identity(pid).flatMap { isHung(pid) ? $0 : nil } })
    }

    static func live() -> Self {
        Self(apps: { NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited && !$0.isTerminated }.map(\.processIdentifier) },
             isHung: call { dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, $0) }, identity: ProcessIdentity.now)
    }

    /// Declared in no public header, used by the word of the operator (OQ-2850) and only here: bool …EventIsAppUnresponsive(int connection, const ProcessSerialNumber *app). Looked up by name;
    /// with one of the three missing there is no answer at all.
    static func call(_ find: (String) -> UnsafeMutableRawPointer?) -> (@Sendable (Int32) -> Bool)? {
        typealias Connection = @convention(c) () -> Int32
        typealias Serial = @convention(c) (Int32, UnsafeMutableRawPointer) -> Int32
        typealias Ask = @convention(c) (Int32, UnsafeRawPointer) -> Bool
        guard let serial = find("GetProcessForPID"),
              let (connection, ask) = ["SLS", "CGS"].compactMap({ kind in
                  find(kind + "MainConnectionID").flatMap { main in find(kind + "EventIsAppUnresponsive").map { (main, $0) } }
              }).first else { return nil }
        let toSerial = unsafeBitCast(serial, to: Serial.self), main = unsafeBitCast(connection, to: Connection.self), isStuck = unsafeBitCast(ask, to: Ask.self)
        return { pid in
            var number: (UInt32, UInt32) = (0, 0)       // a ProcessSerialNumber
            // Not an app, or gone: the window server has nothing to say about it.
            guard toSerial(pid, &number) == 0, number != (0, 0) else { return false }
            return isStuck(main(), &number)
        }
    }
}

/// What the rows of the main list get from the book.
struct ProcessWindowNews: Sendable {
    /// Another one for each reading, and for each choice of what is wanted of it.
    let edition: Int
    /// nil: not wanted, or not read yet.
    let titles: [Int32: ProcessRowWindow]?
    /// Before macOS was asked: a program that started later is none of these, whatever its number is.
    let began: Date
    let hung: Set<ProcessIdentity>

    /// Without a look nothing is known, and what a row had goes.
    static func fill(_ look: Self?, _ rows: inout [ProcessRow]) {
        for place in rows.indices {
            let row = rows[place]
            rows[place].window = look.flatMap { look in look.titles.flatMap { row.id.started <= look.began ? $0[row.id.pid] ?? .noTitle : nil } }
            rows[place].isNotResponding = look?.hung.contains(row.id) ?? false
        }
    }
}

/// The last reading of the windows and of the apps that take no events: one for all windows of the Process Inspector. It has no
/// timer; it reads when a list or a window that shows it asks, and no more often than `least`.
@MainActor
final class ProcessWindowBook {
    nonisolated static let every = Duration.seconds(2)
    private(set) var reader: MacWindowReader
    private var hangs: ProcessHangReader
    private let least: Duration, now: () -> ContinuousClock.Instant

    private var last: (reading: MacWindowReading, titles: [Int32: ProcessRowWindow], began: Date, at: ContinuousClock.Instant)?
    /// The apps of the last reading that took no events, and those of them that took none in the one before either.
    private var once: Set<ProcessIdentity> = [], hungAt: ContinuousClock.Instant?
    private(set) var hung: Set<ProcessIdentity> = []
    private var edition = 0
    private var going: Task<Void, Never>?
    private struct Follower { var wantsTitles: Bool, hear: () -> Void }
    private var followers: [ObjectIdentifier: Follower] = [:]

    /// As it stands it reads nothing.
    init(reader: MacWindowReader = MacWindowReader(), hangs: ProcessHangReader = ProcessHangReader(), least: Duration = ProcessWindowBook.every,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        (self.reader, self.hangs, self.least, self.now) = (reader, hangs, least, now)
    }

    /// The app's own: this Mac.
    func goLive() { (reader, hangs) = (.live(), .live()) }

    /// Whether this macOS says which apps take no events.
    var tellsHangs: Bool { hangs.isHung != nil }
    /// macOS keeps the titles back. Before the first reading it is looked up; nobody is asked for the permission.
    var lacksTitles: Bool { !(last?.reading.mayHaveTitles ?? reader.mayHaveTitles()) }

    /// What is kept is kept for them. The titles go with the last one who wants them, and with the last of all everything.
    func follow(_ owner: AnyObject, wantsTitles: Bool, _ hear: @escaping () -> Void = {}) {
        followers[ObjectIdentifier(owner)] = Follower(wantsTitles: wantsTitles, hear: hear)
        drop()
    }
    func leave(_ owner: AnyObject) {
        followers[ObjectIdentifier(owner)] = nil
        drop()
    }
    private func drop() {
        if !followers.values.contains(where: \.wantsTitles) { last = nil }
        if followers.isEmpty { (once, hung, hungAt) = ([], [], nil) }
    }

    /// nil: nothing was read yet.
    func look(titles wanted: Bool) -> ProcessWindowNews? {
        guard edition > 0 else { return nil }
        return ProcessWindowNews(edition: edition * 2 + (wanted ? 1 : 0), titles: wanted && last?.reading.windows != nil ? last?.titles : nil, began: last?.began ?? .distantPast, hung: hung)
    }

    /// Reads what is wanted and is not of the last two seconds. `isAsked`: by hand, so the windows are read in any case.
    func read(titles: Bool, isAsked: Bool = false) async {
        while let going { await going.value }           // what it brings can be enough
        guard !followers.isEmpty else { return }        // closed while it waited
        let time = now()
        func isOld(_ at: ContinuousClock.Instant?) -> Bool { at.map { $0.duration(to: time) >= least } ?? true }
        let readsWindows = titles && (isAsked || isOld(last?.at)), readsHangs = tellsHangs && isOld(hungAt)
        guard readsWindows || readsHangs else { return }
        let task = Task { await take(windows: readsWindows, hangs: readsHangs, time) }
        going = task
        await task.value
    }

    private func take(windows readsWindows: Bool, hangs readsHangs: Bool, _ time: ContinuousClock.Instant) async {
        let read = reader.read, hangs = hangs, apps = readsHangs ? hangs.apps() : [], began = Date()
        let (reading, titles, stuck) = await ProcessDetailWork.kernel { () -> (MacWindowReading?, [Int32: ProcessRowWindow], Set<ProcessIdentity>) in
            let reading = readsWindows ? read() : nil
            return (reading, reading?.titles() ?? [:], readsHangs ? hangs.hung(apps) : [])
        }
        going = nil
        guard !followers.isEmpty else { return }        // the last one went meanwhile
        if readsHangs { (hung, once, hungAt) = (stuck.intersection(once), stuck, time) }
        if let reading, followers.values.contains(where: \.wantsTitles) { last = (reading, titles, began, time) }
        edition += 1
        for follower in followers.values { follower.hear() }
    }

    /// For the list of windows: every window, with the apps that take no events.
    func windows(isAsked: Bool) async -> MacWindowReading {
        await read(titles: true, isAsked: isAsked)
        var reading = last?.reading ?? MacWindowReading()
        reading.hung = Set(hung.map(\.pid))
        return reading
    }

    /// After each reading of the main list, which never waits for this. Not for a list that nobody sees.
    func serve(_ model: ProcessInspectorModel) {
        follow(model, wantsTitles: model.wantsTitles) { [weak model] in model?.windowsChanged() }
        guard !model.isCovered, model.frame.otherList == nil else { return }
        let wantsTitles = model.wantsTitles
        Task { await read(titles: wantsTitles) }
    }
}

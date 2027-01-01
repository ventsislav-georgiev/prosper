import AppKit
import StatsCore

// #3442: notices of new and ended programs, and of new and removed services. Everything is off until the person turns it on, and
// off nothing is read, watched or timed for it. What a notice says goes to macOS and nowhere else.

enum ProcessNoticeKind: String, CaseIterable, Sendable {
    case started, ended, added, removed
    var isOfServices: Bool { self == .added || self == .removed }
}

/// What the person chose.
struct ProcessNoticeChoice: Equatable {
    var on: Set<ProcessNoticeKind> = [], hasSound = false
    var programs = NoticeRules.usual, services = NoticeRules.usual

    init() {}
    init(stored: Any?) {
        guard let all = stored as? [String: Any] else { return }
        on = Set((all["on"] as? [Any] ?? []).compactMap { ($0 as? String).flatMap(ProcessNoticeKind.init) })
        hasSound = all["sound"] as? Bool ?? false
        (programs, services) = (NoticeRules(stored: all["programs"]), NoticeRules(stored: all["services"]))
    }
    var stored: [String: Any] { ["on": on.map(\.rawValue).sorted(), "sound": hasSound, "programs": programs.stored, "services": services.stored] }

    var isForPrograms: Bool { on.contains { !$0.isOfServices } }
    var isForServices: Bool { on.contains(where: \.isOfServices) }
}

/// Where a click leads. The notice itself carries it, so each one leads to its own, also after a new start of Prosper.
enum ProcessNoticeTarget: Equatable, Sendable {
    case program(ProcessIdentity, name: String), ended(ProcessIdentity, name: String)
    case service(path: String, label: String)
    case log, services

    var info: [String: String] {
        func of(_ kind: String, _ id: ProcessIdentity, _ name: String) -> [String: String] {
            ["kind": kind, "pid": "\(id.pid)", "seconds": "\(id.startSeconds)", "rest": "\(id.startMicroseconds)", "name": name]
        }
        return switch self {
        case .program(let id, let name): of("program", id, name)
        case .ended(let id, let name): of("ended", id, name)
        case .service(let path, let label): ["kind": "service", "path": path, "name": label]
        case .log: ["kind": "log"]
        case .services: ["kind": "services"]
        }
    }
    init?(_ info: [String: String]) {
        let name = info["name"] ?? ""
        var id: ProcessIdentity? {
            guard let pid = info["pid"].flatMap({ Int32($0) }), let seconds = info["seconds"].flatMap({ Int($0) }),
                  let rest = info["rest"].flatMap({ Int32($0) }) else { return nil }
            return ProcessIdentity(pid: pid, startSeconds: seconds, startMicroseconds: rest)
        }
        switch info["kind"] {
        case "program": if let id { self = .program(id, name: name) } else { return nil }
        case "ended": if let id { self = .ended(id, name: name) } else { return nil }
        case "service": if let path = info["path"] { self = .service(path: path, label: name) } else { return nil }
        case "log": self = .log
        case "services": self = .services
        default: return nil
        }
    }
}

/// One program or service that something is told of.
struct ProcessNoticeSubject: Equatable, Sendable {
    /// Clean already. `line`: for a notice of it alone.
    let name: String, line: String, target: ProcessNoticeTarget
    /// It came while Prosper was not looking, at some time after this.
    var since: Date?
    var id: ProcessIdentity? {
        switch target {
        case .program(let id, _), .ended(let id, _): id
        default: nil
        }
    }
}

struct ProcessNotice: Equatable, Sendable {
    static let mark = "prosper.process-notice."
    let kind: ProcessNoticeKind, title: String, body: String, hasSound: Bool, target: ProcessNoticeTarget
    /// One for each kind: a new one takes the place of the older one.
    var id: String { Self.mark + kind.rawValue }
}

enum ProcessNoticeWords {
    static let longest = 100

    /// A name is a stranger's: no line breaks or marks that turn the text around, and no more than fits.
    static func clean(_ text: String) -> String {
        let text = ProcessText.shown(text)
        return text.count > longest ? text.prefix(longest) + "\u{2026}" : text
    }

    static func started(_ entry: ProcessLogEntry) -> String {
        entry.parent.map { parent in "by " + (parent.name.map { "\(clean($0)) (\(parent.pid))" } ?? "a program that is not known (\(parent.pid))") }
            ?? "It is not known what started it"
    }
    static func ended(_ entry: ProcessLogEntry) -> String {
        let lived = ProcessLogWords.whyNoLife(entry) == nil ? entry.lived.map { "after " + ProcessLogWords.lived($0) } : nil
        let how = entry.ending.map(ProcessLogWords.whole)
        return switch (lived, how) {
        case (let lived?, let how?): lived + ". " + how
        case (let one?, nil), (nil, let one?): one
        case (nil, nil): "It is not known how"
        }
    }
    static func folder(_ path: String) -> String { clean(((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath) }
    static func maker(_ signer: LaunchSigner) -> String? {
        switch signer {
        case .signed(.apple): "Apple"
        case .signed(.developer(let name?, let team)): ProcessFormat.maker(name, team: team ?? "")
        default: nil
        }
    }

    static func since(_ then: Date, now: Date, calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: then), to: calendar.startOfDay(for: now)).day ?? 0
        let stamp = ProcessLogWords.stamp(then)
        return days == 0 ? "since \(stamp.suffix(8).prefix(5))" : days == 1 ? "since yesterday" : "since \(stamp.prefix(10))"
    }

    static func notice(_ kind: ProcessNoticeKind, _ all: [ProcessNoticeSubject], hasSound: Bool, now: Date) -> ProcessNotice? {
        guard let first = all.first else { return nil }
        // Only when it is true of all of them.
        let then = all.allSatisfy { $0.since != nil } ? all.compactMap(\.since).min().map { since($0, now: now) } : nil
        guard all.count > 1 else {
            let title = switch kind {
            case .started: "Started: "
            case .ended: "Ended: "
            case .added: "New service: "
            case .removed: "Service removed: "
            }
            let late = then.map { ". It was \(kind == .added ? "added" : "removed") \($0)" } ?? ""
            return ProcessNotice(kind: kind, title: title + first.name, body: first.line + late, hasSound: hasSound, target: first.target)
        }
        let what = switch kind {
        case .started: "programs started"
        case .ended: "programs ended"
        case .added: "services were added"
        case .removed: "services were removed"
        }
        let names = all.prefix(3).map(\.name).joined(separator: ", "), more = all.count - 3
        return ProcessNotice(kind: kind, title: "\(all.count) \(what)" + (then.map { " " + $0 } ?? ""), body: names + (more > 0 ? " and \(more) more" : ""),
                             hasSound: hasSound, target: kind.isOfServices ? .services : .log)
    }
}

/// What waits for its turn: one notice in `gap` seconds at most, of whatever kind, and the kind that waits longest is next.
struct ProcessNoticeFlood {
    static let gap = 5.0
    private var piles: [(kind: ProcessNoticeKind, all: [ProcessNoticeSubject])] = []
    private var last: Double?

    mutating func add(_ kind: ProcessNoticeKind, _ subject: ProcessNoticeSubject) {
        if let place = piles.firstIndex(where: { $0.kind == kind }) { piles[place].all.append(subject) } else { piles.append((kind, [subject])) }
    }
    mutating func drop(_ kind: ProcessNoticeKind, _ id: ProcessIdentity? = nil) {
        guard let place = piles.firstIndex(where: { $0.kind == kind }) else { return }
        piles[place].all.removeAll { id == nil || $0.id == id }
        if piles[place].all.isEmpty { piles.remove(at: place) }
    }
    mutating func dropAll() { piles = [] }

    /// Seconds until the next one may be sent. nil: nothing waits.
    func wait(at now: Double) -> Double? { piles.isEmpty ? nil : max(0, last.map { $0 + Self.gap - now } ?? 0) }
    mutating func next(at now: Double) -> (kind: ProcessNoticeKind, all: [ProcessNoticeSubject])? {
        guard wait(at: now) == 0 else { return nil }
        last = now
        return piles.removeFirst()
    }
}

/// The switches, the rules, and what is sent. One per app, in ProcessInspectorWindow. Without `use` it does nothing.
@MainActor
final class ProcessNotices: ObservableObject {
    /// All that it asks of macOS and of the kept settings.
    struct Tools {
        /// Asks the person the first time, and tells later what they said.
        var ask: () async -> Bool
        var isAllowed: () async -> Bool
        /// false: macOS does not let Prosper send any more.
        var send: (ProcessNotice) async -> Bool
        /// A click on a notice comes to `open`.
        var listen: () -> Void = {}
        var openSettings: () -> Void = {}
        /// Where macOS says that Prosper is in front again.
        var centre = NotificationCenter.default
        var load: () -> ProcessNoticeChoice, keep: (ProcessNoticeChoice) -> Void
        var uptime: () -> Double = { ProcessInfo.processInfo.systemUptime }
        var now: () -> Date = { Date() }
        /// Once, after so many seconds. The answer takes it back.
        var after: (Double, @escaping @MainActor () -> Void) -> () -> Void
        var maker: @Sendable (_ program: String) -> String? = { _ in nil }
        var services: ProcessNoticeServices.Tools
    }
    private var tools: Tools?
    private let log: ProcessLogBook, services = ProcessNoticeServices()

    @Published private(set) var choice = ProcessNoticeChoice()
    /// Whether macOS lets Prosper send notices. nil: it has not said yet.
    @Published private(set) var isAllowed: Bool?
    /// Shows what a notice is of. Set by the main window.
    var open: (ProcessNoticeTarget) -> Void = { _ in }

    init(_ log: ProcessLogBook) { self.log = log }

    func use(_ tools: Tools) {
        (self.tools, choice) = (tools, tools.load())
        services.tools = tools.services
        services.onNews = { [weak self] in self?.hear($0) }
        log.onNews = { [weak self] in self?.hear($0) }
    }

    // MARK: on and off

    var extLive = false {
        didSet {
            guard extLive != oldValue else { return }
            if extLive, !choice.on.isEmpty { ask() }
            turn()
        }
    }
    /// Something is read or watched for it.
    private var isOn: Bool { extLive && isAllowed == true && !choice.on.isEmpty }
    var isIdle: Bool { !isOn && !log.isNoticed && !services.isOn && stopTimer == nil }

    private func turn() {
        log.isNoticed = isOn && choice.isForPrograms
        services.isOn = isOn && choice.isForServices
        hearFront(extLive && isAllowed == false && !choice.on.isEmpty)
        guard !isOn else { return }
        flood.dropAll()
        stopTimer?()
        stopTimer = nil
    }

    private var front: NSObjectProtocol?
    /// While macOS refuses what the person wants, Prosper looks again each time it comes to the front (#3492), and at no other time by itself.
    private func hearFront(_ isWanted: Bool) {
        guard let centre = tools?.centre, isWanted != (front != nil) else { return }
        if let front { centre.removeObserver(front) }
        front = !isWanted ? nil : centre.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }           // AppKit says it on the main thread
        }
    }

    private var asked = 0, isAsking = false, isLooking = false
    private func ask() {
        guard let tools else { return }
        tools.listen()
        asked += 1
        isAsking = true
        let mine = asked
        Task { [weak self] in
            let isAllowed = await tools.ask()
            guard let self, asked == mine else { return }
            isAsking = false
            allow(isAllowed)
        }
    }
    private func allow(_ new: Bool) {
        let isNew = isAllowed != new
        if isNew { isAllowed = new }
        turn()
        // What comes from here on is not told later, when it is allowed again.
        if isNew, !new { services.forget() }
    }
    /// The settings page is there, or Prosper is in front again (that page, or `hearFront`): the person may have changed it in System Settings.
    func look() {
        // The page and `hearFront` may ask at the same moment: one question.
        guard let tools, extLive, !choice.on.isEmpty, !isLooking else { return }
        isLooking = true
        Task { [weak self] in
            let isAllowed = await tools.isAllowed()
            self?.isLooking = false
            // While the question stands on the screen macOS says no.
            guard let self, isAllowed || !isAsking else { return }
            allow(isAllowed)
        }
    }
    func openSettings() { tools?.openSettings() }

    // MARK: what the person changes

    private func change(_ change: (inout ProcessNoticeChoice) -> Void) {
        var new = choice
        change(&new)
        guard new != choice else { return }
        choice = new
        tools?.keep(new)
    }

    func set(_ kind: ProcessNoticeKind, _ isOn: Bool) {
        guard isOn != choice.on.contains(kind) else { return }
        change { if isOn { $0.on.insert(kind) } else { $0.on.remove(kind) } }
        if !isOn { flood.drop(kind) }
        if isOn, extLive, isAllowed != true, !isAsking || choice.on.count == 1 { ask() }       // one question for all that are turned on meanwhile
        turn()
        if !choice.isForServices { services.forget() }
    }
    func set(hasSound: Bool) { change { $0.hasSound = hasSound } }
    func rules(_ isOfServices: Bool) -> NoticeRules { isOfServices ? choice.services : choice.programs }
    /// What waits already was let through by the rules of then.
    func set(_ rules: NoticeRules, _ isOfServices: Bool) { change { if isOfServices { $0.services = rules } else { $0.programs = rules } } }

    // MARK: what happened

    private var flood = ProcessNoticeFlood(), stopTimer: (() -> Void)?

    private func hear(_ entries: [ProcessLogEntry]) {
        guard log.isNoticed else { return }
        for entry in entries {
            // One that ended before anybody asked who it was has no name to say.
            guard let id = entry.id, let name = entry.name else { continue }
            let kind: ProcessNoticeKind = entry.kind == .ended ? .ended : .started, shown = ProcessNoticeWords.clean(name)
            guard choice.on.contains(kind) else { continue }
            // A shell that became the tool it was asked for: one start, and the tool's.
            if entry.kind == .replaced { flood.drop(.started, id) }
            guard choice.programs.allows(name: name, path: entry.path) else { continue }
            flood.add(kind, kind == .ended ? .init(name: shown, line: ProcessNoticeWords.ended(entry), target: .ended(id, name: shown))
                : .init(name: shown, line: ProcessNoticeWords.started(entry), target: .program(id, name: shown)))
        }
        pump()
    }

    private func hear(_ news: ProcessNoticeServices.News) {
        func subjects(_ kind: ProcessNoticeKind, _ files: [(path: String, label: String)], maker: String? = nil) {
            guard choice.on.contains(kind) else { return }
            for file in files {
                let label = ProcessNoticeWords.clean(file.label), folder = ProcessNoticeWords.folder(file.path)
                flood.add(kind, .init(name: label, line: kind == .added ? "In \(folder)" + (maker.map { ", by \(ProcessNoticeWords.clean($0))" } ?? "") : "It was in \(folder)",
                                      target: kind == .added ? .service(path: file.path, label: label) : .services, since: news.since))
            }
            pump()
        }
        func allowed(_ files: [(path: String, label: String)]) -> [(path: String, label: String)] { files.filter { choice.services.allows(name: $0.label, path: $0.path) } }
        subjects(.removed, allowed(news.removed))
        let added = allowed(news.added)
        // The maker stands only in a notice of one. Reading a signature reads the whole program.
        guard choice.on.contains(.added), added.count == 1, let one = added.first, let program = news.programs[one.path], let find = tools?.maker else { return subjects(.added, added) }
        Task { [weak self] in
            let maker = await Task.detached(priority: .utility) { find(program) }.value
            guard let self, services.isOn else { return }
            subjects(.added, added, maker: maker)
        }
    }

    private func pump() {
        guard let tools, isOn, stopTimer == nil else { return }
        if let (kind, all) = flood.next(at: tools.uptime()), let notice = ProcessNoticeWords.notice(kind, all, hasSound: choice.hasSound, now: tools.now()) {
            Task { [weak self] in if await !tools.send(notice) { self?.allow(false) } }
        }
        guard let wait = flood.wait(at: tools.uptime()) else { return }
        stopTimer = tools.after(wait) { [weak self] in
            self?.stopTimer = nil
            self?.pump()
        }
    }

    /// A click on a notice. What it leads to is in the notice.
    func clicked(_ info: [String: String]) {
        guard extLive, let target = ProcessNoticeTarget(info) else { return }
        open(target)
    }
}

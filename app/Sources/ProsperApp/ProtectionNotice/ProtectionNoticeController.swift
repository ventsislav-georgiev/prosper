import Combine
import Foundation

/// What the bar shows of the notice.
enum ProtectionNoticeBarState: Equatable {
    case none, pill, icon
    /// Not a statement about the notice. Never "gone".
    case unknown

    /// B2: without the menu bar program, without the notice agent or without one other readable item, nothing is known.
    static func judge(menuBarFound: Bool, agentFound: Bool, otherItems: Int, pill: Bool, icon: Bool) -> Self {
        guard menuBarFound, agentFound, otherItems > 0 else { return .unknown }
        return pill ? .pill : icon ? .icon : .none
    }
}

enum ProtectionNoticeAccess { case none, pillOnly, all }

/// Everything outside: the real one is `live()` (#3338), this default does nothing. Same closure style as `MenuBarManager`'s seams.
@MainActor
struct ProtectionNoticeSystem {
    enum Key { case hidden, tracked }

    /// Version gate and symbols. A restore does not ask it.
    var supported: () -> Bool = { false }
    var access: () -> ProtectionNoticeAccess = { .none }
    /// A person pressed Allow (`allow`). Before that nothing outside is read.
    var allowed: () -> Bool = { false }
    var allow: () -> Void = {}
    /// The first look at the two settings, in a new process: macOS may ask the person meanwhile. `access` is `.none`
    /// until it ended; the answer never comes inside the call. Dropped = no answer.
    var prepare: (@escaping @MainActor () -> Void) -> any Cancellable = { _ in AnyCancellable {} }
    /// System Settings is open: no write at all.
    var settingsOpen: () -> Bool = { true }
    /// The same text for one login of this person, another one after the next; nil = not known, then nothing is inserted.
    var login: () -> String? = { nil }
    var readClients: () -> ProtectionNoticeRead = { .unreadable }
    var readHidden: () -> ProtectionNoticeRead = { .unreadable }
    /// Apple's setter. Its "true" does not prove that the value was saved.
    var setHidden: (String, Bool) -> Bool = { _, _ in false }
    /// Touches the Control Center container: called only with `.all`.
    var readTracked: () -> ProtectionNoticeRead = { .unreadable }
    var writeTracked: (Data) -> Bool = { _ in false }
    /// One read in a new process; the answer comes on the main actor, never inside the call.
    var freshRead: (Key, @escaping @MainActor (ProtectionNoticeRead) -> Void) -> any Cancellable = { _, _ in AnyCancellable {} }
    var barItem: () -> ProtectionNoticeBarState = { .unknown }
    var loadJournal: () -> Data? = { nil }
    var saveJournal: (Data?) -> Bool = { _ in false }
    var after: (TimeInterval, @escaping @MainActor () -> Void) -> any Cancellable = { _, _ in AnyCancellable {} }
}

/// For the person: #3339 has the words. Counts at most, never an id.
enum ProtectionNoticeStatus: Equatable {
    case off, working
    /// Waits until System Settings is closed.
    case paused
    case nothingToHide
    case hidden(apps: Int)
    /// The notice is there for apps the person shows again.
    case shownAgain(apps: Int)
    case accessMissing, containerRefused, worksDifferently, iconStays
    /// The menu bar list was not as expected after a write. `putBack`: the old one stands again.
    case listChanged(putBack: Bool)
    case restoreFailed
}

/// Hides the notice while the switch is on: first the pill (one setter call per app), then the icon macOS shows in its
/// place (its own entry "allowed", a wait, "not allowed"). `ProtectionNotice` starts it. Each wait goes through
/// `system.after` and dies with `cut()`, so nothing comes late after the switch goes off.
@MainActor
final class ProtectionNoticeController {
    enum Event {
        case appLaunched, eventTapAdded
        case wake, screensWake, unlock, agentLaunched, hiddenListChanged, settingsClosed
        case locked, screensSleep

        fileprivate var isAboutApps: Bool { self == .appLaunched || self == .eventTapAdded }
    }

    enum Timing {
        static let join: TimeInterval = 1
        static let barChecks: [TimeInterval] = [1, 3, 8]
        /// `DisplayInUseState` can lag about 10 s.
        static let appChecks: [TimeInterval] = [2, 12]
        static let safety: TimeInterval = 60
        /// Between "allowed" and "not allowed": two quick writes are merged and missed.
        static let flip: TimeInterval = 1.5
        /// Between two reads that must agree before a write, at most `settleTries` times.
        static let settle: TimeInterval = 1
        static let settleTries = 10
        static let lateCheck: TimeInterval = 10
        static let gone: TimeInterval = 1
        static let freshLimit: TimeInterval = 5
        static let backOff: [TimeInterval] = [10, 20]
        static let tries = 3
        /// In one login, the first one included.
        static let inserts = 3
    }

    private enum End: Equatable {
        case done
        case paused, form, unreadable, refused, changing, mismatch, stopped, iconStays, notSaved
    }

    private struct Tries {
        var failed = 0
        var waiting = false
        var spent: Bool { failed >= Timing.tries }
        var ready: Bool { !waiting && !spent }
    }

    private struct Pill {
        var fault: ProtectionNoticeStatus?
        var clients = 0
        var shown = 0
        var wrote = false
    }

    private let system: ProtectionNoticeSystem
    private(set) var status = ProtectionNoticeStatus.off {
        didSet { if status != oldValue { onStatus?(status) } }
    }
    var onStatus: ((ProtectionNoticeStatus) -> Void)?

    private var on = false
    private var ended = false
    private var loaded = false
    /// A journal of a newer Prosper: kept, and nothing is touched.
    private var foreign = false
    private var journal = ProtectionNoticeJournal()
    /// `journal.copy` is from a write of this run: only then a lost list is written back.
    private var copyIsFromThisRun = false
    /// The person turned the switch on, and no insert was written since. Only this allows a further one in a login.
    private var mayInsertAgain = false
    /// The newest `write` came as far as the write itself.
    private var wrote = false

    private var busy = false
    private var again = false
    private var restoreWaits = false
    private var asleep: Set<Event> = []
    private var icon = Tries()
    private var pill = Tries()
    private var pillStopped = false

    private var nextWait = 0
    private var waits: [Int: any Cancellable] = [:]
    private var joining: Int?
    private var checks: [Bool: [Int]] = [:]   // key: about apps
    private var due: Set<Bool> = []
    private var safety: Int?

    init(system: ProtectionNoticeSystem = ProtectionNoticeSystem()) { self.system = system }

    // MARK: - From outside

    /// At launch. With a journal and the switch off it puts back what a crash left; without one it does nothing.
    func start(on: Bool) {
        load()
        if on { begin() } else if journal.needsRestore { restore() }
    }

    func setOn(_ value: Bool) {
        guard value != on, !ended else { return }
        load()
        if value {
            if !foreign, journal != ProtectionNoticeJournal() {
                var fresh = journal
                fresh.confirmed = []; fresh.shownAgain = []; fresh.stopped = false
                _ = save(fresh)   // not saved: the old marks stay, less is hidden
            }
            mayInsertAgain = true
            begin()
        } else {
            on = false
            cut()
            if foreign || !journal.needsRestore { status = .off } else { restore() }
        }
    }

    /// The person quits. The pill goes first: it needs no wait. `done` comes when all is back or could not be; the
    /// caller has its own limit, and what is not done by then stays in the journal for the next start.
    func quit(done: @escaping @MainActor () -> Void) {
        guard !ended else { return done() }
        load()
        cut()
        ended = true
        guard !foreign, journal.needsRestore else { return done() }
        restore(quitting: done)
    }

    /// "Try again" after `.restoreFailed`.
    func retryRestore() {
        guard !on, !ended, !busy, loaded, !foreign, journal.needsRestore else { return }
        restore()
    }

    func event(_ event: Event) {
        guard !ended, !foreign else { return }
        guard on else {
            if event == .settingsClosed, restoreWaits, !busy { restore() }
            return
        }
        switch event {
        case .locked, .screensSleep:
            asleep.insert(event)
            cancel(&safety)
            return
        case .unlock: asleep.remove(.locked)
        case .wake, .screensWake: asleep.remove(.screensSleep)
        default: break
        }
        armSafety()
        if !event.isAboutApps, icon.spent { icon = Tries() }
        if pill.spent { pill = Tries() }
        due.insert(event.isAboutApps)
        guard joining == nil else { return }
        joining = wait(Timing.join) { [self] in
            joining = nil
            for kind in due { arm(aboutApps: kind) }
            due = []
        }
    }

    // MARK: - Time

    /// The only way to wait. A wait that was cut never fires, also when the system calls it late.
    @discardableResult
    private func wait(_ seconds: TimeInterval, _ then: @escaping @MainActor () -> Void) -> Int {
        nextWait += 1
        let id = nextWait
        waits[id] = system.after(seconds) { [weak self] in
            guard let self, waits.removeValue(forKey: id) != nil else { return }
            then()
        }
        return id
    }

    private func cancel(_ id: inout Int?) {
        if let old = id { waits.removeValue(forKey: old)?.cancel() }
        id = nil
    }

    private func cut() {
        for w in waits.values { w.cancel() }
        waits = [:]
        joining = nil; safety = nil; checks = [:]; due = []
        busy = false; again = false; restoreWaits = false
    }

    private func arm(aboutApps: Bool) {
        disarm(aboutApps: aboutApps)
        checks[aboutApps] = (aboutApps ? Timing.appChecks : Timing.barChecks).map { wait($0) { [self] in pass() } }
    }

    private func disarm(aboutApps: Bool) {
        for id in checks.removeValue(forKey: aboutApps) ?? [] { waits.removeValue(forKey: id)?.cancel() }
    }

    /// Reads the bar only; a pass follows when the notice is there.
    private func armSafety() {
        guard on, asleep.isEmpty, safety == nil else { return }
        safety = wait(Timing.safety) { [self] in
            safety = nil
            armSafety()
            let bar = system.barItem()
            if bar == .pill || bar == .icon { pass() }
        }
    }

    /// One read in a new process. No answer in time counts as unreadable.
    private func fresh(_ key: ProtectionNoticeSystem.Key, _ then: @escaping @MainActor (ProtectionNoticeRead) -> Void) {
        nextWait += 1
        let id = nextWait
        let limit = wait(Timing.freshLimit) { [self] in
            waits.removeValue(forKey: id)?.cancel()
            then(.unreadable)
        }
        waits[id] = system.freshRead(key) { [weak self] read in
            guard let self, waits.removeValue(forKey: id) != nil else { return }
            waits.removeValue(forKey: limit)?.cancel()
            then(read)
        }
    }

    // MARK: - Journal

    private func load() {
        guard !loaded else { return }
        loaded = true
        switch ProtectionNoticeJournal.read(system.loadJournal()) {
        case .none: break
        case .journal(let j): journal = j
        case .foreign: foreign = true
        }
    }

    /// False: not saved, and the caller writes nothing.
    private func save(_ new: ProtectionNoticeJournal) -> Bool {
        if new == journal { return true }
        guard !foreign, let data = try? JSONEncoder().encode(new), system.saveJournal(data) else { return false }
        journal = new
        return true
    }

    // MARK: - Hiding

    private func begin() {
        on = true
        cut()
        icon = Tries(); pill = Tries(); pillStopped = false
        guard !foreign else { status = .worksDifferently; return }
        status = .working
        arm(aboutApps: false)
        armSafety()
        pass()
    }

    private func pass() {
        guard on, !foreign else { return }
        guard !busy else { again = true; return }
        guard system.supported() else { status = .worksDifferently; return }
        guard !system.settingsOpen() else { status = .paused; return }
        let access = system.access()
        guard access != .none else { status = .accessMissing; return }
        busy = true
        hidePill { [self] pill in lookAtIcon(access, pill) }
    }

    private func finish(_ new: ProtectionNoticeStatus) {
        busy = false
        status = new
        guard again else { return }
        again = false
        wait(Timing.join) { [self] in pass() }
    }

    private func hidePill(_ then: @escaping @MainActor (Pill) -> Void) {
        var result = Pill()
        let clients: [String], before: Set<String>
        do {
            clients = try ProtectionNoticeLists.clients(system.readClients())
            before = try ProtectionNoticeLists.hidden(system.readHidden())
        } catch {
            result.fault = error as? ProtectionNoticeFault == .unreadable ? .accessMissing : .worksDifferently
            return then(result)
        }
        result.clients = clients.count

        var marked = journal
        marked.shownAgain.formUnion(clients.filter { journal.confirmed.contains($0) && !before.contains($0) })
        guard save(marked) else { return then(result) }   // without the mark the next pass could hide it again
        result.shown = clients.filter(journal.shownAgain.contains).count

        let todo = clients.filter { !before.contains($0) && !journal.shownAgain.contains($0) }
        guard !todo.isEmpty else { return then(result) }
        guard !pillStopped else { result.fault = .listChanged(putBack: false); return then(result) }
        guard pill.ready else { result.fault = .accessMissing; return then(result) }

        var expected = before
        var ours: Set<String> = []
        for id in todo {
            // The raw form again right before each call: Apple's setter writes the whole list.
            guard !system.settingsOpen() else { result.fault = .paused; break }
            guard let now = try? ProtectionNoticeLists.hidden(system.readHidden()), now.isSuperset(of: expected) else {
                result.fault = .worksDifferently; break
            }
            expected = now
            if now.contains(id) { continue }   // someone else hid it meanwhile: not ours
            var grown = journal
            grown.added.insert(id)
            guard save(grown) else { result.fault = .accessMissing; break }
            guard system.setHidden(id, true) else { result.fault = .accessMissing; break }
            expected.insert(id)
            ours.insert(id)
        }
        result.wrote = !ours.isEmpty
        if result.fault == .accessMissing { failed(\.pill) }
        guard !ours.isEmpty else { return then(result) }

        // The setter reads back in its own process, so its "true" proves nothing.
        fresh(.hidden) { [self, result, expected, ours] read in
            var result = result
            if let now = try? ProtectionNoticeLists.hidden(read) {
                if !now.isSuperset(of: expected.subtracting(ours)) {
                    pillStopped = true
                    result.fault = .listChanged(putBack: false)
                } else if now.isSuperset(of: ours) {
                    var seen = journal
                    seen.confirmed.formUnion(ours)
                    _ = save(seen)
                    if result.fault == nil { pill = Tries() }
                    return then(result)
                }
            }
            if result.fault != .listChanged(putBack: false), result.fault != .accessMissing {   // else counted above
                result.fault = .accessMissing
                failed(\.pill)
            }
            then(result)
        }
    }

    private func lookAtIcon(_ access: ProtectionNoticeAccess, _ pill: Pill) {
        if pill.wrote { arm(aboutApps: false) }   // the icon comes in the pill's place a moment later
        bar { [self] state in
            switch state {
            case .none where !pill.wrote:
                disarm(aboutApps: false)
                finish(pill.fault ?? (pill.clients == 0 ? .nothingToHide : .hidden(apps: pill.clients - pill.shown)))
            case .none:
                finish(pill.fault ?? .working)
            case .unknown:
                finish(pill.fault ?? (pill.clients == 0 ? .nothingToHide : .working))
            case .pill:
                finish(pill.fault ?? (pill.shown > 0 ? .shownAgain(apps: pill.shown) : .working))
            case .icon:
                guard access == .all else { return finish(pill.fault ?? .containerRefused) }
                guard !journal.stopped else { return finish(.listChanged(putBack: journal.copy == nil)) }
                guard icon.ready else { return finish(pill.fault ?? (icon.spent ? .iconStays : .working)) }
                flip { [self] end in
                    if let trouble = iconStatus(end) { return finish(trouble) }
                    finish(pill.fault ?? .hidden(apps: pill.clients - pill.shown))
                }
            }
        }
    }

    /// `.none` only when two reads in a row say so.
    private func bar(_ then: @escaping @MainActor (ProtectionNoticeBarState) -> Void) {
        let first = system.barItem()
        guard first == .none else { return then(first) }
        wait(Timing.gone) { [self] in then(system.barItem()) }
    }

    /// nil = hidden.
    private func iconStatus(_ end: End) -> ProtectionNoticeStatus? {
        switch end {
        case .done:
            icon = Tries()
            disarm(aboutApps: false)
            return nil
        case .paused: return .paused
        case .form: return .worksDifferently
        case .stopped: return .listChanged(putBack: journal.copy == nil)
        case .mismatch: return .listChanged(putBack: false)
        case .unreadable: return .containerRefused
        case .iconStays: return .iconStays   // no further insert until the switch goes off and on: another try has nothing to do
        case .refused, .changing, .notSaved:
            failed(\.icon)
            return icon.spent ? .iconStays : .working
        }
    }

    private func failed(_ half: ReferenceWritableKeyPath<ProtectionNoticeController, Tries>) {
        self[keyPath: half].failed += 1
        let n = self[keyPath: half].failed
        guard n < Timing.tries, Timing.backOff.indices.contains(n - 1) else { return }
        self[keyPath: half].waiting = true
        wait(Timing.backOff[n - 1]) { [self] in
            self[keyPath: half].waiting = false
            pass()
        }
    }

    // MARK: - The flip

    private func flip(_ done: @escaping @MainActor (End) -> Void) {
        settleCopy(restoring: false) { [self] end in
            guard end == .done else { return done(end) }
            let list: ProtectionNoticeTracked
            do { list = try ProtectionNoticeTracked(system.readTracked()) } catch { return done(Self.end(error)) }
            lookForOurs(list)
            guard forgetOurs(list.ours) else { return done(.notSaved) }
            if list.ours.isEmpty {
                // The person's entry is gone: ours in its place could not be put back later.
                if case .present? = journal.icon { return done(.mismatch) }
                guard let login = system.login(), mayInsert(in: login) else { return done(.iconStays) }
                write(late: true, record: { j, _ in
                    j.icon = .inserted
                    j.insertCount = j.insertLogin == login ? j.insertCount + 1 : 1   // below `Timing.inserts`: mayInsert
                    j.insertLogin = login
                    j.insertWorked = false
                    j.flipping = true
                }, edit: { list in
                    guard list.ours.isEmpty else { return nil }
                    return (try list.inserting(), [true])
                }) { [self] end in
                    if wrote { mayInsertAgain = false }
                    end == .done ? disallow(done) : done(end)
                }
            } else if list.ours.contains(false) {
                write(late: false, record: Self.recordFlip, edit: Self.all(true)) { [self] end in
                    guard end == .done else { return done(end) }
                    wait(Timing.flip) { [self] in disallow(done) }
                }
            } else {
                disallow(done)
            }
        }
    }

    /// The first insert of a login may come from anywhere. A further one only when the person turned the switch on again
    /// and the one before it worked.
    private func mayInsert(in login: String) -> Bool {
        if login != journal.insertLogin { return true }
        return mayInsertAgain && journal.insertWorked && (1..<Timing.inserts).contains(journal.insertCount)
    }

    /// Our entry is gone, the switch is on and we did not take it out: macOS dropped it.
    private func lookForOurs(_ list: ProtectionNoticeTracked) {
        guard list.ours.isEmpty else { return }
        if on, journal.icon == .inserted, !journal.removed { withdrawInsert() }
        _ = forgetOurs(list.ours)   // not saved: the next look does it
    }

    /// Our inserted entry is known to be out: whatever stands there from now on is somebody else's. Not while a write
    /// is unchecked (`copy`): it could still come. We only ever take out an allowed entry, so one that is not allowed
    /// after that is not ours either. The counts of the inserts stay. False: not saved, so the record stays too.
    private func forgetOurs(_ now: [Bool]) -> Bool {
        guard journal.icon == .inserted, journal.copy == nil, now.isEmpty || (journal.removed && now == [false]) else {
            return true
        }
        var j = journal
        j.icon = nil
        j.flipping = false
        j.removed = false
        return save(j)
    }

    private func withdrawInsert() {
        var j = journal
        j.insertWorked = false
        if !save(j) { journal.insertWorked = false }   // holds for this run at least
    }

    private func disallow(_ done: @escaping @MainActor (End) -> Void) {
        let inserted = journal.icon == .inserted   // the write forgets it when the entry is gone by then
        write(late: true, record: Self.recordFlip, edit: Self.all(false)) { [self] end in
            guard end == .done else { return done(end) }
            var j = journal
            j.flipping = false
            guard save(j) else { return done(.notSaved) }
            let flipped = wrote
            bar { [self] state in
                if state == .icon { withdrawInsert() }
                switch state {
                case .none:
                    if flipped, journal.icon == .inserted {
                        var j = journal
                        j.insertWorked = true
                        _ = save(j)   // not saved: this login stays used up
                    }
                    done(.done)
                case .icon where inserted:
                    // I4: macOS did not read the list with our entry. It goes out now, and no further one comes.
                    restoreIcon { end in done(end == .done ? .iconStays : end) }
                case .icon: done(.refused)
                case .pill, .unknown: finish(.working)   // no statement: the next check looks again
                }
            }
        }
    }

    private nonisolated static func recordFlip(_ j: inout ProtectionNoticeJournal, _ list: ProtectionNoticeTracked) {
        if j.icon == nil { j.icon = .present(list.ours) }
        j.flipping = true
        j.removed = false
    }

    private nonisolated static func all(_ value: Bool) -> (ProtectionNoticeTracked) throws -> (Data, [Bool])? {
        { list in
            guard list.ours.contains(!value) else { return nil }
            let new = list.ours.map { _ in value }
            return (try list.setting(new), new)
        }
    }

    private static func end(_ error: any Error) -> End {
        switch error as? ProtectionNoticeFault {
        case .unreadable: .unreadable
        case .edit: .mismatch
        case .form, nil: .form
        }
    }

    // MARK: - One write of the list

    /// Its own read, twice the same; the journal; the same bytes once more; the write; a check from a new process.
    /// `edit` gives nil when nothing is to be done.
    private func write(late: Bool, record: @escaping (inout ProtectionNoticeJournal, ProtectionNoticeTracked) -> Void,
                       edit: @escaping (ProtectionNoticeTracked) throws -> (Data, [Bool])?,
                       _ done: @escaping @MainActor (End) -> Void) {
        wrote = false
        settle { [self] read in
            guard let read else { return done(.changing) }
            let list: ProtectionNoticeTracked, new: (Data, [Bool])?
            do {
                list = try ProtectionNoticeTracked(read)
                lookForOurs(list)
                new = try edit(list)
            } catch { return done(Self.end(error)) }
            guard let (bytes, ours) = new else { return done(.done) }
            guard !system.settingsOpen() else { return done(.paused) }
            let old = journal
            var j = journal
            record(&j, list)
            j.copy = list.bytes
            j.putBack = false
            guard save(j) else { return done(.notSaved) }
            guard Self.equal(system.readTracked(), read) else {
                copyIsFromThisRun = false   // nothing was written: this copy must never go back
                _ = save(old)
                return done(.changing)
            }
            copyIsFromThisRun = true
            wrote = true
            _ = system.writeTracked(bytes)   // the check says whether it stands
            check(late: late, ours: ours, done)
        }
    }

    /// P2: two reads in a row that agree. nil = still changing after the last try.
    private func settle(last: ProtectionNoticeRead? = nil, left: Int = Timing.settleTries,
                        _ then: @escaping @MainActor (ProtectionNoticeRead?) -> Void) {
        let now = system.readTracked()
        if case .unreadable = now { return then(now) }
        if let last, Self.equal(now, last) { return then(now) }
        guard left > 0 else { return then(nil) }
        wait(Timing.settle) { [self] in settle(last: now, left: left - 1, then) }
    }

    private static func equal(_ a: ProtectionNoticeRead, _ b: ProtectionNoticeRead) -> Bool {
        switch (a, b) {
        case (.missing, .missing): return true
        case (.value(let a), .value(let b)):
            guard let a = a as? Data, let b = b as? Data else { return false }
            return a == b
        default: return false
        }
    }

    private func check(late: Bool, ours: [Bool], _ done: @escaping @MainActor (End) -> Void) {
        judge { [self] verdict, now in
            switch verdict {
            case .same:
                guard now == ours else { return done(forgetCopy() ? .refused : .notSaved) }
                guard late else { return done(forgetCopy() ? .done : .notSaved) }
                wait(Timing.lateCheck) { [self] in check(late: false, ours: ours, done) }
            case .reset: putBack(done)
            case .different: stop(done)
            case nil: done(.unreadable)
            }
        }
    }

    private func forgetCopy() -> Bool {
        var j = journal
        j.copy = nil
        return save(j)
    }

    private func stop(_ done: @escaping @MainActor (End) -> Void) {
        var j = journal
        j.stopped = true
        if !save(j) { journal.stopped = true }   // holds for this run at least
        done(.stopped)
    }

    /// The list now against the copy, from a new process; nil = unreadable, which is never a loss. A missing key is a
    /// loss (`.reset`) only when a second new process says so too.
    private func judge(second: Bool = false, _ then: @escaping @MainActor (ProtectionNoticeTracked.Verdict?, [Bool]) -> Void) {
        fresh(.tracked) { [self] read in
            switch read {
            case .unreadable: then(nil, [])
            case .missing where second:
                withdrawInsert()
                then(.reset, [])
            case .missing: wait(Timing.settle) { [self] in judge(second: true, then) }
            case .value:
                guard let copy = journal.copy.flatMap({ try? ProtectionNoticeTracked(bytes: $0) }),
                      let now = try? ProtectionNoticeTracked(read) else {
                    withdrawInsert()
                    return then(.different, [])
                }
                let verdict = copy.others(now: now)
                if verdict != .same { withdrawInsert() }
                lookForOurs(now)
                then(verdict, now.ours)
            }
        }
    }

    /// I3: macOS lost the list. The copy goes back once, checked at once and later; after that no more icon writes.
    private func putBack(_ done: @escaping @MainActor (End) -> Void) {
        guard copyIsFromThisRun, !journal.putBack,
              let copy = journal.copy.flatMap({ try? ProtectionNoticeTracked(bytes: $0) }),
              let bytes = try? copy.puttingBack(journal.icon) else { return stop(done) }
        settle { [self] read in
            guard let read else { return stop(done) }
            switch read {
            case .unreadable: return done(.unreadable)
            case .missing: break
            case .value:
                guard let now = try? ProtectionNoticeTracked(read), copy.others(now: now) == .reset else { return stop(done) }
            }
            guard !system.settingsOpen() else { return done(.paused) }
            var j = journal
            j.putBack = true
            guard save(j), Self.equal(system.readTracked(), read) else { return stop(done) }
            _ = system.writeTracked(bytes)
            judge { [self] verdict, _ in
                guard verdict == .same else { return stop(done) }
                wait(Timing.lateCheck) { [self] in
                    judge { [self] verdict, now in
                        if verdict == .same, forgetCopy() { _ = forgetOurs(now) }   // the copy went back without ours
                        stop(done)
                    }
                }
            }
        }
    }

    /// A copy that is still there belongs to a write nobody checked: a cut one, or one of an earlier run.
    private func settleCopy(restoring: Bool, _ done: @escaping @MainActor (End) -> Void) {
        guard journal.copy != nil else { return done(.done) }
        judge { [self] verdict, _ in
            switch verdict {
            case nil: done(.unreadable)
            case .same: done(forgetCopy() ? .done : .notSaved)
            case .different where restoring || !copyIsFromThisRun: done(forgetCopy() ? .done : .notSaved)
            case .different: stop(done)
            case .reset:
                putBack { [self] end in
                    done(restoring && end == .stopped && journal.copy == nil ? .done : end)
                }
            }
        }
    }

    // MARK: - Restore

    private func restore(quitting: (@MainActor () -> Void)? = nil) {
        busy = true
        restoreWaits = false
        status = .working
        let end: @MainActor (End, End) -> Void = { [self] a, b in
            restored(a, b, quitting: quitting != nil)
            quitting?()
        }
        if quitting != nil {
            restorePill { [self] a in restoreIcon { b in end(a, b) } }
        } else {
            restoreIcon { [self] a in restorePill { b in end(a, b) } }
        }
    }

    private func restored(_ a: End, _ b: End, quitting: Bool) {
        busy = false
        guard a == .done, b == .done else {
            restoreWaits = a == .paused || b == .paused
            status = restoreWaits ? .paused : .restoreFailed
            return
        }
        // Two things outlive a restore: the inserts of this login, and at a quit the apps shown again.
        var rest = ProtectionNoticeJournal()
        if let login = journal.insertLogin, login == system.login() ?? login {   // not known: kept, not begun anew
            rest.insertLogin = login
            rest.insertCount = journal.insertCount
            rest.insertWorked = journal.insertWorked
        }
        if quitting { rest.shownAgain = journal.shownAgain }
        if rest == ProtectionNoticeJournal() {
            guard system.saveJournal(nil) else { status = .restoreFailed; return }
            journal = rest
        } else {
            guard save(rest) else { status = .restoreFailed; return }
        }
        status = .off
    }

    /// The journal says what was there. No version gate here, only the form checks.
    private func restoreIcon(_ done: @escaping @MainActor (End) -> Void) {
        guard journal.icon != nil else { return done(.done) }
        guard system.access() == .all else { return done(.unreadable) }
        settleCopy(restoring: true) { [self] end in
            guard end == .done else { return done(end) }
            let list: ProtectionNoticeTracked
            do { list = try ProtectionNoticeTracked(system.readTracked()) } catch { return done(Self.end(error)) }
            guard forgetOurs(list.ours) else { return done(.notSaved) }
            switch journal.iconPlan(list) {
            case .nothing: done(.done)
            case .mismatch: done(.mismatch)
            case .set:
                let j = journal
                write(late: true, record: { _, _ in }, edit: { list in
                    switch j.iconPlan(list) {
                    case .set(let old): return (try list.setting(old), old)
                    case .nothing: return nil
                    default: throw ProtectionNoticeFault.edit
                    }
                }, done)
            case .allowAndLeave:
                write(late: true, record: Self.recordFlip, edit: Self.all(true), done)
            case .allowThenRemove:
                write(late: false, record: Self.recordFlip, edit: Self.all(true)) { [self] end in
                    guard end == .done else { return done(end) }
                    wait(Timing.flip) { [self] in
                        write(late: true, record: { j, list in
                            Self.recordFlip(&j, list)
                            j.removed = true
                        }, edit: { list in
                            guard !list.ours.isEmpty else { return nil }
                            return (try list.removing(), [])
                        }) { [self] end in
                            guard end == .done else { return done(end) }
                            done(forgetOurs([]) ? .done : .notSaved)
                        }
                    }
                }
            }
        }
    }

    private func restorePill(_ done: @escaping @MainActor (End) -> Void) {
        guard !journal.added.isEmpty else { return done(.done) }
        guard system.access() != .none else { return done(.unreadable) }
        let before: Set<String>
        do { before = try ProtectionNoticeLists.hidden(system.readHidden()) } catch { return done(Self.end(error)) }
        let ids = journal.pillPlan(before)
        guard !ids.isEmpty else { return done(.done) }
        // Else the next start takes an app we showed for one the person shows.
        var j = journal
        j.confirmed.subtract(ids)
        guard save(j) else { return done(.notSaved) }
        var others = before.subtracting(ids)
        for id in ids.sorted() {
            guard !system.settingsOpen() else { return done(.paused) }
            guard let now = try? ProtectionNoticeLists.hidden(system.readHidden()) else { return done(.form) }
            others = now.subtracting(ids)
            guard now.contains(id) else { continue }
            guard system.setHidden(id, false) else { return done(.refused) }
        }
        fresh(.hidden) { [others] read in
            guard let now = try? ProtectionNoticeLists.hidden(read) else { return done(.unreadable) }
            done(now.isDisjoint(with: ids) && now.isSuperset(of: others) ? .done : .refused)
        }
    }
}

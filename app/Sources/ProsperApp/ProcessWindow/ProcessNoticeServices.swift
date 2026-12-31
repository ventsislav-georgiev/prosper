import AppKit
import StatsCore

/// #3442: which property lists lie in the launchd folders, by a watch of the folders and without a timer. What was there last is
/// kept, so that what came while Prosper did not run is told once.
@MainActor
final class ProcessNoticeServices {
    /// Names of files and labels, nothing else.
    struct Known: Equatable {
        var at: Date, files: [String: String]
        init(at: Date, files: [String: String]) { (self.at, self.files) = (at, files) }
        init?(stored: Any?) {
            guard let all = stored as? [String: Any], let at = all["at"] as? Date, let files = all["files"] as? [String: String] else { return nil }
            (self.at, self.files) = (at, files)
        }
        var stored: [String: Any] { ["at": at, "files": files] }
    }
    struct News {
        var added: [(path: String, label: String)], removed: [(path: String, label: String)]
        var programs: [String: String]
        /// Not nil: they came or went while Prosper was not looking.
        var since: Date?
    }
    struct Tools {
        var folders: [LaunchFolder]
        var places: @Sendable ([LaunchFolder]) -> [String] = LaunchFolderFiles.places
        var read: @Sendable (_ folders: [LaunchFolder], _ known: [String: String]) -> LaunchFolderFiles = LaunchFolderFiles.read
        /// The answer ends the watch.
        var watch: @MainActor (_ places: [String], _ changed: @escaping @Sendable @MainActor () -> Void) -> () -> Void = { ProcessNoticeServices.watch($0, $1) }
        var load: () -> Known?, keep: (Known?) -> Void
        var now: () -> Date = { Date() }
    }
    var tools: Tools?
    var onNews: (News) -> Void = { _ in }

    /// `remote`: a folder that goes away is looked for a few times only. It is then the folder above that is watched.
    static func watch(_ places: [String], _ changed: @escaping @Sendable @MainActor () -> Void) -> () -> Void {
        let watchers = Set(places).map { place in
            FileWatcher(url: URL(fileURLWithPath: place), remote: true) { MainActor.assumeIsolated { changed() } }
        }
        return { for watcher in watchers { watcher.stop() } }
    }

    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            if isOn { begin() } else { end() }
        }
    }
    private var run = 0, isReading = false, isWanted = false, isFirst = false
    private var known: Known?, watched: [String] = [], stopWatch: (() -> Void)?, quitting: Quitting?
    /// Hears that Prosper quits, for as long as it is held.
    private final class Quitting {
        private let token: any NSObjectProtocol
        init(_ run: @escaping @MainActor @Sendable () -> Void) {
            token = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { run() }
            }
        }
        deinit { NotificationCenter.default.removeObserver(token) }
    }

    private func begin() {
        guard let tools else { return }
        run += 1
        (isReading, isWanted, isFirst, known) = (false, false, true, tools.load())
        quitting = Quitting { [weak self] in self?.stamp() }
        look()
    }

    private func end() {
        stamp()
        run += 1
        stopWatch?()
        (stopWatch, watched, known, quitting) = (nil, [], nil, nil)
    }

    /// For rows.
    var isWatching: Bool { stopWatch != nil && !isReading }

    /// Until now nothing else came.
    func stamp() {
        guard isFirst == false, let tools, var known else { return }
        known.at = tools.now()
        tools.keep(known)
    }

    /// The person wants no notices of services any more: from the next time on it begins anew.
    func forget() { tools?.keep(nil) }

    /// The watch comes before the reading, so nothing falls between the two.
    private func look() {
        guard let tools else { return }
        guard !isReading else { return isWanted = true }
        isReading = true
        let run = run, files = known?.files ?? [:], folders = tools.folders, find = tools.places, read = tools.read
        Task { [weak self] in
            let places = await Task.detached(priority: .utility) { find(folders) }.value
            guard let self, self.run == run else { return }
            if places != watched {
                stopWatch?()
                watched = places
                stopWatch = tools.watch(places) { [weak self] in if self?.run == run { self?.look() } }
            }
            let found = await Task.detached(priority: .utility) { read(folders, files) }.value
            guard self.run == run else { return }
            isReading = false
            take(found, tools)
            if isWanted {
                isWanted = false
                look()
            }
        }
    }

    private func take(_ found: LaunchFolderFiles, _ tools: Tools) {
        let old = known, wasFirst = isFirst
        isFirst = false
        guard old?.files != found.files else { return }
        let new = Known(at: tools.now(), files: found.files)
        known = new
        tools.keep(new)         // before anything is told: it is told once
        guard let old else { return }           // the first time ever there is nothing to compare with
        func only(_ one: [String: String], _ other: [String: String]) -> [(path: String, label: String)] {
            one.filter { other[$0.key] == nil }.sorted { $0.key < $1.key }.map { (path: $0.key, label: $0.value) }
        }
        onNews(News(added: only(new.files, old.files), removed: only(old.files, new.files), programs: found.programs, since: wasFirst ? old.at : nil))
    }
}

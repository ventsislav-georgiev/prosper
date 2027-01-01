import AppKit
import StatsCore
import SwiftUI

/// #3511: the starts that the person does not want to be asked about again. Gone with Prosper, as the programs opened before.
@MainActor
final class ProcessLabDeclined {
    /// The pid and the start time: the next start is another one.
    var starts = Set<ProcessIdentity>()
}

/// #3511: a program that was opened here before and has the tick is offered once it runs. It is never opened by itself: `onOpen`
/// gets it at the press. Watched only while `isSeen` and while one has the tick. What it knows of a program is what the picker
/// knows, by the same reader.
@MainActor
final class ProcessLabOffers: ObservableObject {
    /// The one to be offered now.
    @Published private(set) var offer: ProcessLabRow?

    var onOpen: (ProcessLabChoice) -> Void = { _ in }
    var speak: (String) -> Void = {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    private let calls: () -> ProcessLabCalls, apps: ProcessLabApps, declined: ProcessLabDeclined
    private var reader: ProcessLabReader?, appWatch: AnyObject?, ends: [ProcessIdentity: AnyObject] = [:]
    /// Goes up with each reader: what an older one still says does not count.
    private var generation = 0
    private var found: [ProcessLabFound] = [], gone = Set<ProcessIdentity>(), spoken = Set<ProcessIdentity>()

    init(calls: @escaping () -> ProcessLabCalls, apps: ProcessLabApps, declined: ProcessLabDeclined) {
        (self.calls, self.apps, self.declined) = (calls, apps, declined)
    }

    /// Those with the tick, the one opened last first.
    var ticked: [ProcessLabRecent] = [] { didSet { if ticked != oldValue, isSeen { end(); begin() } } }
    /// Found by the open list of programs: one without a Dock icon is offered only if it is among them.
    var listed = Set<ProcessIdentity>() { didSet { if listed != oldValue { reader?.read(turn: 0) } } }

    /// The window can be seen and has no program open.
    var isSeen = false { didSet { if isSeen != oldValue { if isSeen { begin() } else { end() } } } }

    private func begin() {
        guard !ticked.isEmpty else { return }
        generation += 1
        gone = []
        let mine = generation, ticked = ticked
        var calls = calls()
        let all = calls.list
        // Nothing is asked about the others.
        calls.list = { @Sendable in all()?.filter { one in ticked.contains { $0.mayBe(one.path) } } }
        let reader = ProcessLabReader(calls, all: false) { [weak self] reading in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.take(reading, mine) } }
        }
        self.reader = reader
        appWatch = apps.watch { [weak self] in self?.reader?.read(turn: 0) }
        reader.read(turn: 0)        // not `start`: that would watch every program
    }

    private func end() {
        generation += 1
        reader?.stop()
        (reader, appWatch, ends, found) = (nil, nil, [:], [])
        if offer != nil { offer = nil }
    }

    private func take(_ reading: ProcessLabReading, _ from: Int) {
        guard from == generation, let new = reading.programs else { return }
        found = new
        arrange()
    }

    private func arrange() {
        let names = apps.names()
        let fit = found.filter { $0.refusal == nil && !gone.contains($0.seen.id) && !declined.starts.contains($0.seen.id) && (names[$0.seen.id.pid] != nil || listed.contains($0.seen.id)) }
            .compactMap { one in ticked.firstIndex { $0.isOf(one) }.map { (place: $0, one: one) } }
        let old = ends
        ends = [:]
        for (_, one) in fit {
            let id = one.seen.id
            ends[id] = old[id] ?? apps.ends(id.pid) { [weak self] in self?.ended(id) }
        }
        // Of one program that runs twice, the one started last.
        let first = fit.min { ($0.place, $1.one.seen.id.started) < ($1.place, $0.one.seen.id.started) }
        let new = first.map { ProcessLabRow($0.one, appName: names[$0.one.seen.id.pid], isNew: false) }
        if new != offer { offer = new }
        if let new, spoken.insert(new.id).inserted { speak(Self.words(new)) }
    }

    private func ended(_ id: ProcessIdentity) {
        gone.insert(id)
        arrange()
    }

    static func words(_ row: ProcessLabRow) -> String { "\u{201C}\(row.name)\u{201D} is running." }

    // MARK: the two buttons

    func open() { if let choice = offer?.choice { onOpen(choice) } }

    func decline() {
        guard let offer else { return }
        declined.starts.insert(offer.id)
        arrange()
    }
}

/// The line in the bar of the window.
struct ProcessLabOfferLine: View {
    let offers: ProcessLabOffers, row: ProcessLabRow, icon: NSImage
    static let open = "Open\u{2026}", notNow = "Not Now"

    var body: some View {
        let words = ProcessLabOffers.words(row)
        HStack(spacing: sz(8)) {
            Image(nsImage: icon).resizable().scaledToFit().frame(width: sz(20), height: sz(20)).foregroundStyle(Neon.textPrimary).accessibilityHidden(true)
            Text(verbatim: words).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).help(words)
            ProcessButton(title: Self.open) { [weak offers] in offers?.open() }
                .help("Opens this program in Process Lab. You are asked first.").accessibilityLabel(Self.openVoice(row))
            ProcessButton(title: Self.notNow) { [weak offers] in offers?.decline() }
                .help("Does not offer this program again until its next start").accessibilityLabel(Self.notNowVoice(row))
        }
    }
    static func openVoice(_ row: ProcessLabRow) -> String { "Open \u{201C}\(row.name)\u{201D} in Process Lab" }
    static func notNowVoice(_ row: ProcessLabRow) -> String { "Do not open \u{201C}\(row.name)\u{201D} now" }
}

import Combine
import Foundation
import ProcessMemoryCore

/// #3468: what the small panel shows: the rows of the kept list that are ticked for it, in the order of the list. It reads nothing and
/// writes nothing itself: the kept list reads the rows that can be seen here, and all changes go through ProcessLabHand.
@MainActor
final class ProcessLabSmallPanelModel: ObservableObject {
    /// A row, or the names of the groups above the row that comes next.
    struct Line: Equatable, Identifiable {
        struct ID: Hashable { let row: KeptID, isHeading: Bool }
        let id: ID
        /// Of a heading.
        var heading = ""
        /// It lies in a group.
        var isInside = false
        /// In points of the usual text size.
        var height: Double { id.isHeading ? 22 : 34 }
    }

    struct Row: Equatable {
        var name: String, value: String, hint: String, keys: String, keysHint: String
        /// #3527: where a typed value goes too, in words; "": only here.
        var also = ""
        var hold: KeptHoldContent
        var canHold: Bool, canSet: Bool, isRead: Bool
        /// Beside the switch; never by a colour alone.
        var mark: String? { hold.isLost ? "!" : hold.way?.mark }
    }

    static let noTicks = "No row is ticked. In the list of Process Lab, right-click a row and choose \u{201C}\(ProcessLabSmallPanel.tick)\u{201D}."
    static let notAllowed = "Prosper may not change this program yet.", notOpened = "The program was not opened.", opening = "The program is being opened."

    let session: ProcessLabSession
    private let kept: KeptTableModel
    @Published private(set) var lines: [Line] = []
    /// Of the rows that can be seen.
    @Published private(set) var rows: [KeptID: Row] = [:]
    /// What is typed and was not taken yet.
    @Published private(set) var drafts: [KeptID: String] = [:]
    /// Why the last text was not taken, or what the list says.
    @Published private(set) var fault: String?
    @Published private(set) var problem: String?
    @Published private(set) var state = ProcessLabSession.State.none
    @Published private(set) var changing = ProcessLabSession.Changing.no

    /// Set by the panel: the program is closed or another one; the keys leave the field.
    var onGone: () -> Void = {}, onLeaveField: () -> Void = {}

    private var keys: [ProcessLabHotkeys.Place: [ProcessLabKeyLine]] = [:]
    private var watches: Set<AnyCancellable> = []
    private var path: String?
    /// The part of the lines on screen, in points of the usual text size; nil: not drawn yet.
    private var span: Range<Double>?

    init(_ session: ProcessLabSession, _ kept: KeptTableModel, _ hotkeys: ProcessLabHotkeys) {
        (self.session, self.kept) = (session, kept)
        // Each is told a moment before it stands there, so it is kept here.
        session.$changing.sink { [weak self] in
            self?.changing = $0
            self?.refresh(isRows: false)
        }.store(in: &watches)
        hotkeys.$lines.sink { [weak self] in
            self?.keys = $0
            self?.refresh(isRows: false)
        }.store(in: &watches)
        session.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }.store(in: &watches)
        kept.onPanel = { [weak self] in self?.refresh(isRows: $0) }
    }

    /// The panel is closed.
    func stop() {
        watches = []
        kept.onPanel = nil
        isVisible = false
    }

    /// The panel can be seen. Hidden, nothing is read for it and nothing is worked out.
    var isVisible = false {
        didSet {
            guard isVisible != oldValue else { return }
            if isVisible { refresh(isRows: true) } else { look() }
        }
    }

    // MARK: the program

    /// An ended program can be opened again, so the panel stays and says so. A closed one, or another one, takes it away.
    private func follow(_ new: ProcessLabSession.State) {
        let before = state
        state = new
        switch new {
        case .none: if before == .open { return onGone() }
        case .opening, .open:
            guard let now = session.program?.path else { break }
            if let path, path != now { return onGone() }
            path = now
        case .over: break
        }
        refresh(isRows: false)
    }

    /// The person said yes to changing this program.
    var canChange: Bool { state == .open && changing == .yes && kept.choiceObstacle == nil }

    /// One line on why nothing can be changed; nil: it can.
    var missing: String? {
        switch state {
        case .none: ProcessLabView.none + "."
        case .opening: Self.opening
        case .over: kept.isGone ? KeptTableWords.gone : Self.notOpened
        case .open: canChange ? nil : Self.notAllowed
        }
    }

    // MARK: what is shown

    private func refresh(isRows: Bool) {
        guard isVisible else { return }
        if isRows {
            let new = made()
            if new != lines { lines = new }
            let gone = drafts.keys.filter { kept.list[$0]?.isInPanel != true }
            for id in gone { drafts[id] = nil }
        }
        if kept.problem != problem { problem = kept.problem }
        look()
    }

    private func made() -> [Line] {
        var lines: [Line] = [], last: KeptID?
        func add(below parent: KeptID?, _ group: KeptID?, _ names: [String]) {
            for id in kept.list.children(of: parent) {
                guard let row = kept.list[id] else { continue }
                if row.isGroup {
                    add(below: id, id, names + [KeptTableWords.clean(KeptWords.name(row))])
                    continue
                }
                if row.isInPanel {
                    if let group, group != last { lines.append(Line(id: .init(row: id, isHeading: true), heading: names.joined(separator: " \u{203A} "))) }
                    last = group
                    lines.append(Line(id: .init(row: id, isHeading: false), isInside: group != nil))
                }
                add(below: id, group, names)
            }
        }
        add(below: nil, nil, [])
        return lines
    }

    /// The view says what part of the lines is on screen.
    func show(_ span: Range<Double>) {
        guard span != self.span else { return }
        self.span = span
        look()
    }

    private func look() {
        var seen: [KeptID] = []
        if isVisible, let span {
            var top = 0.0
            for line in lines {
                if top >= span.upperBound { break }
                if top + line.height > span.lowerBound, !line.id.isHeading { seen.append(line.id.row) }
                top += line.height
            }
        }
        kept.setPanel(seen)
        guard isVisible else { return }
        let new = Dictionary(uniqueKeysWithValues: seen.compactMap { id in row(id).map { (id, $0) } })
        if new != rows { rows = new }
    }

    func row(_ id: KeptID) -> Row? {
        guard let row = kept.list[id], let hold = kept.holdContent(id) else { return nil }
        let content = kept.content(id, .value), keys = (keys[.row(id)] ?? []).filter { $0.isOn && $0.keys != nil }
        let isRead = if case .bytes? = kept.list.state(of: id) { !kept.isGone } else { false }
        let below = kept.reach(id, .changes)
        return Row(name: KeptTableWords.clean(KeptWords.name(row)), value: content.text, hint: content.hint,
                   keys: keys.compactMap { $0.keys?.display }.joined(separator: "  "),
                   keysHint: keys.map { "\($0.keys?.display ?? ""): \($0.act.title)" + ($0.act.takesValue ? " \(ProcessText.shown($0.value))" : "") }.joined(separator: "\n"),
                   also: below == 0 ? "" : " and \(KeptTableWords.rowsBelow(below, locale: kept.locale))",
                   // What is held can be let go, also when it cannot be read any more.
                   hold: hold, canHold: canChange && !hold.isOnItsWay && (isRead || hold.way != nil), canSet: canChange && isRead, isRead: isRead)
    }

    // MARK: acts, all of them the hand's

    func switchHold(_ id: KeptID) {
        guard canChange, row(id)?.canHold == true else { return }
        fault = nil
        kept.switchHold([id], from: .smallPanel)
    }

    func type(_ id: KeptID, _ text: String) {
        drafts[id] = text.isEmpty ? nil : text
        if fault != nil { fault = nil }
        // #3590: an empty field says nothing.
        if let kind = kept.list[id]?.data?.kind, kind.hasRoom { kept.say(KeptWords.room(text, kind, locale: kept.locale)) }
    }

    /// false: the text stays in the field, and the panel says why.
    @discardableResult
    func set(_ id: KeptID) -> Bool {
        guard canChange, row(id)?.canSet == true, let text = drafts[id], !text.allSatisfy(\.isWhitespace), let data = kept.list[id]?.data else { return false }
        do throws(KeptMiss) { _ = try KeptList.tries(text, for: data, locale: kept.locale) } catch {
            fault = KeptWords.miss(error)
            return false
        }
        (fault, drafts[id]) = (nil, nil)
        if data.kind.hasRoom { kept.say(nil) }
        kept.change([id], to: text, from: .smallPanel)
        return true
    }

    func leave(_ id: KeptID) {
        type(id, "")
        onLeaveField()
    }
}

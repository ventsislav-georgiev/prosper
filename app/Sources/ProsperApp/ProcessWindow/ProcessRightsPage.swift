import Foundation
import StatsCore
import SwiftUI

/// #3145: the columns of the page What It May Do. The raw value is what is stored.
enum ProcessRightsColumn: String, CaseIterable, Sendable {
    case name, meaning, value, kind

    static let all = allCases.map(\.column)
    /// Protection, entitlements, groups; each by name.
    static let usual = PlainListLayout.Sort(column: kind.rawValue, ascending: true)
    static let then = PlainListLayout.Sort(column: name.rawValue, ascending: true)

    private var column: PlainListColumn {
        switch self {
        case .name: PlainListColumn(id: rawValue, title: "Name", hint: "The entitlement, the group or the protection, as macOS calls it.", width: 290)
        case .meaning: PlainListColumn(id: rawValue, title: "Meaning", hint: "What it lets the program do, or keeps from it.", width: 220, isWide: true)
        case .value: PlainListColumn(id: rawValue, title: "Value", hint: "On, Off, or what it is limited to. Of a group: its number.", width: 130)
        case .kind: PlainListColumn(id: rawValue, title: "Kind", hint: "Protection: how macOS guards the program. Entitlement: what its signature asks for. Group: a group of users whose rights it has.", width: 90, isUsual: false)
        }
    }
}

/// The raw value is what is stored.
enum ProcessRightsOption: String, CaseIterable, Sendable {
    case hideGroups, hideSystem, highlightReach, highlightGuards

    static let all = allCases.map { one in
        switch one {
        case .hideGroups: PlainListOption(id: one.rawValue, title: "Hide Groups", hint: "Leaves out the groups that the program belongs to.")
        case .hideSystem: PlainListOption(id: one.rawValue, title: "Hide Entitlements of the System", hint: "Leaves out com.apple.private and com.apple.rootless: Apple keeps these for macOS and does not describe them.")
        case .highlightReach: PlainListOption(id: one.rawValue, title: "Highlight What Widens Its Reach", hint: "Colours what lets the program, or others through it, do more than usual: debugging, foreign libraries, code in any memory, and what is only for macOS.")
        case .highlightGuards: PlainListOption(id: one.rawValue, title: "Highlight Protections", hint: "Colours the protections that are on: sandbox, hardened runtime, library validation.")
        }
    }
}

enum ProcessRightsKind: Int, Sendable {
    case protection, entitlement, group
    var title: String { self == .protection ? "Protection" : self == .entitlement ? "Entitlement" : "Group" }
}

/// One line of the page.
struct ProcessRightsLine {
    enum Light: Sendable { case reach, guarding
        /// Colours that are there already.
        var colour: ProcessRowKind { self == .reach ? .unsigned : .job }
        var word: String { self == .reach ? "widens its reach" : "protects it" }
    }
    /// A tooltip shows the whole of a value, up to this.
    static let mostInHint = 10_000
    let id: String, kind: ProcessRightsKind, name: String
    /// nil: not known, and `why` says so.
    var meaning: String?, why = ""
    /// nil: not told, and `fault` says why.
    var value: String?, fault = "", valueHint: String?
    var light: Light?, option: ProcessRightsOption?

    private static func cell(_ text: String, hint: String?) -> PlainListCell {
        let short = ProcessEnvironmentLine.cut(text, ProcessEnvironmentLine.mostInCell)
        var cell = PlainListCell(short, hint: hint ?? ProcessEnvironmentLine.cut(text, mostInHint))
        if short != text { cell.whole = text }
        return cell
    }

    func row(_ on: Set<ProcessRightsOption>) -> PlainListRow {
        let name = ProcessText.shown(name), value = value.map(ProcessText.shown)
        let cells = [Self.cell(name, hint: nil), meaning.map { PlainListCell($0, hint: $0) } ?? PlainListCell(none: why),
                     value.map { Self.cell($0, hint: valueHint) } ?? PlainListCell(unknown: fault), PlainListCell(kind.title, sortedBy: String(kind.rawValue))]
        let isLit = light.map { on.contains($0 == .reach ? .highlightReach : .highlightGuards) } ?? false
        func short(_ text: String) -> String { ProcessEnvironmentLine.cut(text, ProcessEnvironmentLine.mostSpoken) }
        let spoken = [short(name), meaning ?? "meaning not known", value.map { $0.isEmpty ? "empty" : short($0) } ?? "not told"] + (isLit ? [light?.word ?? ""] : [])
        var row = PlainListRow(id: id, cells: cells, spoken: spoken.joined(separator: ", "), kind: isLit ? light?.colour : nil)
        row.option = option?.rawValue
        return row
    }

    // MARK: what is known, as lines

    static func protection(_ reading: ProcessRightsReading) -> [ProcessRightsLine] {
        func line(_ id: String, _ name: String, _ meaning: String, _ answer: ProcessAnswer<Bool>, _ light: Light?) -> ProcessRightsLine {
            let isOn = answer.value
            return ProcessRightsLine(id: "p \(id)", kind: .protection, name: name, meaning: meaning, value: isOn.map { $0 ? "On" : "Off" },
                                     fault: ProcessGeneralContent.text(answer) { _ in "" }, light: isOn == true ? light : nil)
        }
        func flag(_ one: KeyPath<ProcessSigning, Bool>) -> ProcessAnswer<Bool> {
            switch reading.signing {
            case .given(let signing): .given(signing[keyPath: one])
            case .missing: .missing
            case .refused: .refused
            case .late: .late
            case .notAsked: .notAsked
            }
        }
        return [line("sandbox", "Sandbox", "Keeps it to what its entitlements allow", reading.isSandboxed, .guarding),
                line("hardened", "Hardened runtime", "Keeps foreign code out of it while it runs", flag(\.isHardened), .guarding),
                line("libraries", "Library validation", "Loads only libraries of Apple or of its own developer", flag(\.checksLibraries), .guarding),
                line("debugging", "Debugging allowed", "Other programs of this user may look into it and change it", flag(\.allowsDebugging), .reach),
                line("restricted", "Restricted by the system", "Variables at its start cannot load libraries into it", flag(\.isRestricted), nil),
                line("system", "Part of macOS", "Signed by Apple as a part of macOS", flag(\.isPlatform), nil)]
    }

    init(_ one: ProcessEntitlement) {
        (id, kind, name) = ("e \(one.key)", .entitlement, one.key)
        let isPrivate = ProcessRightsWords.isOnlyForMacOS(one.key)
        meaning = ProcessRightsWords.meanings[one.key]
        why = isPrivate ? "Apple does not describe it" : "Not known to Prosper"
        switch one.value {
        case .flag(let isOn): value = isOn ? "On" : "Off"
        case .text(let text): (value, valueHint) = (text, text.isEmpty ? "The value is empty." : nil)
        case .list(let all): (value, valueHint) = (all.joined(separator: ", "), all.isEmpty ? "The list is empty." : nil)
        }
        if one.value != .flag(false), ProcessRightsWords.widens(one.key) { light = .reach }
        if isPrivate { option = .hideSystem }
    }

    init(_ group: ProcessAccount, isFirst: Bool) {
        (id, kind) = ("g \(group.id)", .group)
        name = group.name ?? "Group \(group.id)"
        meaning = isFirst ? "It runs with this group's rights" : "It may use what this group may"
        value = String(group.id)
        if group.name == nil { valueHint = "This Mac has no name for this group." }
        option = .hideGroups
    }

    private init(id: String, kind: ProcessRightsKind, name: String, meaning: String, value: String?, fault: String, light: Light?) {
        (self.id, self.kind, self.name, self.meaning, self.value, self.fault, self.light) = (id, kind, name, meaning, value, fault, light)
    }
}

/// The lines over the list. None is ever empty.
struct ProcessRightsHead: Equatable, Sendable {
    let user: String, sandbox: String, protection: String
    /// Only when it is not who started it.
    var runsAs: String?

    /// The same words everywhere: it is being read, or it is not known.
    init(all text: String) { (user, sandbox, protection) = (text, text, text) }

    init(_ reading: ProcessRightsReading) {
        func said(_ one: ProcessAccount) -> String { one.name.map { "\(ProcessText.shown($0)) (\(one.id))" } ?? "\(one.id)" }
        if let who = reading.who {
            user = "\(said(who.realUser)), group \(said(who.realGroup))"
            let group = who.groups.first.flatMap { $0.id == who.realGroup.id ? nil : "the group \(said($0))" }
            let rights = [who.user.id == who.realUser.id ? nil : said(who.user), group].compactMap { $0 }
            if !rights.isEmpty { runsAs = "Runs with the rights of " + rights.joined(separator: " and ") }
        } else {
            user = ProcessGeneralContent.text(.refused)
        }
        sandbox = ProcessGeneralContent.text(reading.isSandboxed) { $0 ? "Yes" : "No" }
        protection = ProcessGeneralContent.text(reading.signing) { signing in
            let all = [(signing.isPlatform, "part of macOS"), (signing.isHardened, "hardened runtime"), (signing.checksLibraries, "library validation"),
                       (signing.isRestricted, "restricted by the system"), (signing.allowsDebugging, "debugging allowed")].filter(\.0).map(\.1).joined(separator: ", ")
            return all.isEmpty ? "None" : all.prefix(1).uppercased() + all.dropFirst()
        }
    }
}

/// What the page shows beside the rows.
enum ProcessRightsState: Equatable, Sendable {
    case late, given(ProcessRightsHead, status: String), not(String)

    var head: ProcessRightsHead {
        switch self {
        case .late: ProcessRightsHead(all: ProcessGeneralContent.reading)
        case .given(let head, _): head
        case .not(let why): ProcessRightsHead(all: why)
        }
    }
    var status: String { if case .given(_, let status) = self { status } else { "" } }
    var hint: String { status.isEmpty ? "" : "What macOS says of the running program; no file is opened. It is read once; Refresh (\u{2318}R) reads it again." }
    /// In place of the rows.
    var instead: String? {
        switch self {
        case .late: "Reading what it may do\u{2026}"
        case .given: nil
        case .not(let why): why
        }
    }
}

/// One reading as rows; made off the main thread.
struct ProcessRightsRows: Sendable {
    let rows: [PlainListRow], state: ProcessRightsState

    init(_ reading: ProcessRightsReading, _ on: Set<ProcessRightsOption>) {
        let entitlements = reading.entitlements.list ?? [], groups = reading.who?.groups ?? []
        let lines = ProcessRightsLine.protection(reading) + entitlements.map(ProcessRightsLine.init) + groups.enumerated().map { ProcessRightsLine($1, isFirst: $0 == 0) }
        rows = lines.map { $0.row(on) }
        state = .given(ProcessRightsHead(reading), status: Self.status(reading))
    }

    private static func status(_ reading: ProcessRightsReading) -> String {
        var status: String
        switch reading.entitlements {
        case .given(let all):
            let own = all.filter { ProcessRightsWords.isOnlyForMacOS($0.key) }.count
            status = all.isEmpty ? "No entitlements" : all.count.formatted() + (all.count == 1 ? " entitlement" : " entitlements")
            if own > 0 { status += ", \(own.formatted()) of them only for macOS" }
        case .not(let why):
            let said = switch why {
            case .missing: "this macOS has no call for it"
            case .refused: "macOS refuses"
            case .unreadable: "the answer cannot be read"
            case .packed: "they are in a form that Prosper does not read"
            }
            status = "Entitlements not told: " + said
        }
        guard let who = reading.who else { return status + "; groups not told" }
        status += "; " + (who.groups.isEmpty ? "no groups" : who.groups.count == 1 ? "1 group" : "\(who.groups.count) groups")
        return status + (who.mayHaveMore ? ". There may be more groups: macOS tells \(ProcessWho.mostGroups) at most" : "")
    }
}

/// Reads for the page: once when the page is opened or seen again, and then only when it is asked to.
@MainActor
final class ProcessRightsReader {
    private let id: ProcessIdentity, read: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessRightsReading>
    private let list: PlainList, live: ProcessDetailLive
    /// The page is on screen, also after the program ended; the program is still read.
    var isOnPage: () -> Bool = { false }, isLive: () -> Bool = { false }

    private var reading: ProcessRightsReading?
    private var visit = ProcessWanted(), isDue = true
    /// Goes up when another program runs in this place, or the window closes.
    private var era = 0
    private var isAsking = false, isShowing = false, isShowWanted = false
    /// For tests: nothing is on its way.
    var isIdle: Bool { !isAsking && !isShowing && !list.isArranging }

    init(id: ProcessIdentity, read: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessRightsReading>, list: PlainList, live: ProcessDetailLive) {
        (self.id, self.read, self.list, self.live) = (id, read, list, live)
        list.hiddenWords = "of the rows"
        func text(_ column: ProcessRightsColumn) -> (PlainListRow) -> String? {
            { [weak list] row in
                guard let place = list?.places[column.rawValue], row.cells.indices.contains(place), row.cells[place].order != .unknown else { return nil }
                return row.cells[place].whole ?? row.cells[place].text
            }
        }
        list.copying = [("Copy Name", "Copy Names", text(.name)), ("Copy Value", "Copy Values", text(.value))]
        list.onOption = { [weak self] in self?.show() }
    }

    /// Another page, covered, or the program ended. What was read stays until the next reading.
    func rest() {
        visit.stop()
        visit = ProcessWanted()
        isDue = true
    }

    /// The window is closed, or another program runs in this place.
    func forget() {
        rest()
        era += 1
        reading = nil
        list.empty()
        if live.rights != .late { live.rights = .late }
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
        live.isReadingRights = true
        let id = id, read = read, visit = visit
        Task { [weak self] in
            let found = await ProcessDetailWork.openFiles(of: id, for: .rights, visit) { read(id) }
            guard let self else { return }
            isAsking = false
            defer { if !isAsking { live.isReadingRights = false } }
            // Left meanwhile, and perhaps back already: then at once.
            guard visit.isOn, isLive(), isOnPage() else { return ask() }
            switch found {
            case .given(let new):
                reading = new
                show()
            // The next look at the program says that it ended; nil: the call of an earlier window is still out.
            case .not(.ended), .late, nil: isDue = true
            case .not(let why):
                reading = nil
                list.empty()
                live.rights = .not(ProcessGeneralContent.text(why))
            }
        }
    }

    /// The rows of the last reading, with the options of now. One at a time, so that an older one never comes last.
    private func show() {
        guard let reading else { return }
        guard !isShowing else { return isShowWanted = true }
        isShowing = true
        let on = Set(ProcessRightsOption.allCases.filter { list.isOn($0.rawValue) }), past = list.past(), era = era
        Task { [weak self] in
            let (made, state) = await ProcessDetailWork.kernel { () -> (PlainListMade, ProcessRightsState) in
                let new = ProcessRightsRows(reading, on)
                return (past.made(new.rows, at: 0, longest: 0, off: []), new.state)
            }
            guard let self else { return }
            isShowing = false
            let isMore = isShowWanted
            isShowWanted = false
            if self.era == era, self.reading != nil {
                list.take(made)
                if live.rights != state { live.rights = state }
            }
            if isMore { show() }
        }
    }
}

struct ProcessRightsPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var live: ProcessDetailLive
    let list: PlainList
    /// The program ended: there is nothing to read again.
    let isOver: Bool
    let refresh: () -> Void

    var body: some View {
        let head = live.rights.head
        VStack(spacing: 0) {
            VStack(spacing: sz(4)) {
                line("User", head.user, "Who started the program, and that user's group.")
                if let runsAs = head.runsAs { line("Runs as", runsAs, "Not who started it: it may do what this user or group may.") }
                line("Sandbox", head.sandbox, "In a sandbox a program reaches only what its entitlements allow.")
                line("Protection", head.protection, "How macOS guards the running program. The list says what each of them means.")
            }
            .padding(.horizontal, sz(10)).padding(.top, sz(8)).padding(.bottom, sz(4))
            PlainListView(list: list, instead: live.rights.instead, status: live.rights.status, statusHint: live.rights.hint,
                          refresh: PlainListRefresh(isReading: live.isReadingRights, isOn: !isOver, hint: "Reads what it may do again (\u{2318}R)", run: refresh))
        }
    }

    private func line(_ title: String, _ text: String, _ hint: String) -> some View {
        ProcessTitledLine(title: title) { ProcessValue(title: title, text: text, hint: hint) }
    }
}

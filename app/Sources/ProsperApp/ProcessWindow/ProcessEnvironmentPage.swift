import Foundation
import StatsCore
import SwiftUI

/// #3132: the columns of the Environment page. The raw value is what is stored.
enum ProcessEnvironmentColumn: String, CaseIterable, Sendable {
    case name, value, group

    /// Without the login's variables to compare with there are no groups.
    static func all(hasGroups: Bool) -> [PlainListColumn] { allCases.filter { hasGroups || $0 != .group }.map(\.column) }
    static let usual = PlainListLayout.Sort(column: name.rawValue, ascending: true)

    private var column: PlainListColumn {
        switch self {
        case .name: PlainListColumn(id: rawValue, title: "Name", hint: "The variable's name.", width: 230)
        case .value: PlainListColumn(id: rawValue, title: "Value", hint: "What the program was given when it started. What it changed itself since then is not told.", width: 300, isWide: true)
        case .group: PlainListColumn(id: rawValue, title: "Group", hint: "Login: macOS gives the same variable with the same value to each program you open. This program: all others.", width: 110, isUsual: false)
        }
    }
}

/// The raw value is what is stored.
enum ProcessEnvironmentOption: String, CaseIterable, Sendable {
    case hideLogin, highlightProgram, highlightLogin, hideSecrets

    static func all(hasGroups: Bool) -> [PlainListOption] {
        allCases.filter { hasGroups || $0 == .hideSecrets }.map { one in
            switch one {
            case .hideLogin: PlainListOption(id: one.rawValue, title: "Hide Login Variables", hint: "Leaves out what macOS gives to each program you open.")
            case .highlightProgram: PlainListOption(id: one.rawValue, title: "Highlight This Program's", hint: "Colours what is special to this program.")
            case .highlightLogin: PlainListOption(id: one.rawValue, title: "Highlight Login", hint: "Colours what macOS gives to each program you open.")
            case .hideSecrets: PlainListOption(id: one.rawValue, title: "Hide Values That May Be Secret", hint: "Shows \"Hidden\" for passwords, keys and tokens, as far as the name says so, or an address with a password or a long token before the \"@\".", isUsual: true)
            }
        }
    }
}

enum ProcessEnvironmentGroup: Sendable {
    case program, login
    var title: String { self == .program ? "This program" : "Login" }
    /// The original's two hues are there already; what the login gives everyone is the quiet one.
    var colour: ProcessRowKind { self == .program ? .job : .system }
}

/// Why a value may be a secret. It hides rather too much: a wrong one costs a click.
enum ProcessSecret: Sendable {
    case name, address

    /// Also inside a longer word: PGPASSWORD.
    static let anywhere = ["TOKEN", "SECRET", "PASSWORD", "PASSWD", "PASSPHRASE", "PASSCODE", "CREDENTIAL"]
    static let words: Set<String> = ["PASS", "KEY", "KEYS", "APIKEY", "AUTH", "COOKIE", "COOKIES", "SESSION", "PRIVATE",
                                    "ACCESSKEY", "SSHKEY", "PAT", "JWT", "OTP", "HMAC", "DSN", "BEARER"]

    /// #3145: sockets, numbers of sessions and a switch, whose names only sound like it.
    static let harmless: Set<String> = ["SSH_AUTH_SOCK", "TERM_SESSION_ID", "XDG_SESSION_TYPE", "XDG_SESSION_ID", "SECURITYSESSIONID", "TOKENIZERS_PARALLELISM"]
    /// A name before "@" that is this long is taken for a token.
    static let leastToken = 20

    init?(_ name: String, _ value: String) {
        guard !value.isEmpty else { return nil }
        let name = name.uppercased(), parts = name.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        // PWD alone is a folder, MYSQL_PWD a password.
        if !Self.harmless.contains(name), Self.anywhere.contains(where: name.contains) || parts.contains(where: Self.words.contains) || parts.count > 1 && parts.last == "PWD" {
            self = .name
        } else if Self.hasPassword(value) {
            self = .address
        } else {
            return nil
        }
    }

    /// #3149: `value` stands after the switch `before` on a command line: "--token abc", "--pwd abc", and "-u name:password", where a
    /// plain "-u name" is none. What starts with one "-" can be a password; with two it is taken for the next switch.
    static func isValue(_ value: String, after before: String) -> Bool {
        guard before.hasPrefix("-"), !before.contains("="), !value.isEmpty, !value.hasPrefix("--") else { return false }
        let name = before.drop { $0 == "-" }.lowercased()
        // "-su name:password" too: short switches written together.
        if isLogin(name) || !before.hasPrefix("--") && name.hasSuffix("u") { return value.contains(":") }
        return name == "pwd" || ProcessSecret(before, value) != nil
    }
    private static func isLogin(_ name: some StringProtocol) -> Bool { ["u", "user", "proxy-user"].contains(name) }

    /// #3149: the same inside one argument: "--user=name:password", or a whole line for a shell.
    static func hasSwitch(_ argument: String) -> Bool {
        if argument.hasPrefix("--"), let sign = argument.firstIndex(of: "=") {
            let name = argument[..<sign].drop { $0 == "-" }.lowercased(), value = argument[sign...].dropFirst()
            if isLogin(name) && value.contains(":") || name == "pwd" && !value.isEmpty { return true }
        }
        // "-uname:password", the login right behind the letter.
        if argument.hasPrefix("-u"), !argument.contains(where: \.isWhitespace), argument.contains(":") { return true }
        guard argument.contains(where: \.isWhitespace) else { return false }
        let words = argument.split(whereSeparator: \.isWhitespace).map(String.init)
        return zip(words, words.dropFirst()).contains { isValue($1, after: $0) } || words.contains { hasSwitch($0) }
    }

    /// scheme://name:password@host, anywhere in it; the name can be empty. #3145: scheme://token@host too, where nothing but the
    /// token stands between. One pass, however long the text is.
    static func hasPassword(_ value: String) -> Bool {
        var before: (UInt8, UInt8) = (0, 0), isInside = false, colon: Int?, token: Int?, at = 0
        for byte in value.utf8 {
            defer { (before, at) = ((before.1, byte), at + 1) }
            if byte <= 0x20 { (isInside, colon, token) = (false, nil, nil) }
            if byte == UInt8(ascii: "/"), before == (UInt8(ascii: ":"), UInt8(ascii: "/")) {
                (isInside, colon, token) = (true, nil, 0)
            } else if isInside, byte == UInt8(ascii: ":"), colon == nil {
                (colon, token) = (at, nil)
            } else if byte == UInt8(ascii: "@"), let colon, at > colon + 1 {
                return true
            } else if let long = token {
                if byte == UInt8(ascii: "@"), long >= leastToken { return true }
                switch byte {
                case UInt8(ascii: "@"), UInt8(ascii: "/"), UInt8(ascii: "?"), UInt8(ascii: "#"): token = nil
                case 0x80..<0xC0: break                 // characters are counted, not bytes
                default: token = long + 1
                }
            }
        }
        return false
    }

    var hint: String {
        (self == .name ? "Hidden: the name says that it may be a secret." : "Hidden: it is an address with a password or a token in it.")
            + " Show Value in the row's menu, a double click or Return shows it; Options over the list shows all of them."
    }
}

/// One variable as the page shows it.
struct ProcessEnvironmentLine {
    /// A label with more would hold the window; the tooltip has more, Copy has all.
    static let mostInCell = 1_000, mostInHint = 2_000, mostSpoken = 200
    let id: String, variable: ProcessVariable
    /// nil: groups are not known.
    let group: ProcessEnvironmentGroup?
    /// nil: it is shown.
    let secret: ProcessSecret?
    /// #3145: it may be one, shown or not.
    var maySecret = false

    static func cut(_ text: String, _ most: Int) -> String {
        guard let end = text.index(text.startIndex, offsetBy: most, limitedBy: text.endIndex), end < text.endIndex else { return text }
        return text[..<end] + "\u{2026}"
    }

    private var value: PlainListCell {
        if let secret { return PlainListCell("Hidden", unknown: secret.hint) }
        guard let value = variable.value else { return PlainListCell(none: "It was given without \"=\", so it has no value.") }
        let text = ProcessText.shown(value), short = Self.cut(text, Self.mostInCell)
        var cell = PlainListCell(short, hint: text.isEmpty ? "The value is empty." : Self.cut(text, Self.mostInHint))
        if short != text { cell.whole = text }
        return cell
    }

    func row(_ on: Set<ProcessEnvironmentOption>) -> PlainListRow {
        let name = ProcessText.shown(variable.name), short = Self.cut(name, Self.mostInCell), value = value
        var first = PlainListCell(short, hint: Self.cut(name, Self.mostInHint))
        if short != name { first.whole = name }
        let isLit = group == .program ? on.contains(.highlightProgram) : group == .login && on.contains(.highlightLogin)
        let said = secret != nil ? "value hidden" : variable.value == nil ? "no value" : value.text.isEmpty ? "empty" : Self.cut(value.text, Self.mostSpoken)
        let spoken = [Self.cut(name, Self.mostSpoken), said] + (isLit ? [group?.title ?? ""] : [])
        var row = PlainListRow(id: id, cells: [first, value, PlainListCell(group?.title ?? "")], spoken: spoken.joined(separator: ", "), kind: isLit ? group?.colour : nil)
        if group == .login { row.option = ProcessEnvironmentOption.hideLogin.rawValue }
        row.canOpen = secret != nil
        row.holdsSecret = maySecret
        if maySecret, secret == nil { row.secretColumn = ProcessEnvironmentColumn.value.rawValue }
        return row
    }
}

/// What the page shows beside the rows.
enum ProcessEnvironmentState: Equatable, Sendable {
    case late, given(status: String, isEmpty: Bool), not(String)

    var status: String { if case .given(let status, false) = self { status } else { "" } }
    var hint: String { status.isEmpty ? "" : "What the program was given when it started. The list is read once; Refresh (\u{2318}R) reads it again." }
    /// In place of the rows.
    var instead: String? {
        switch self {
        case .late: "Reading the environment\u{2026}"
        case .given(_, let isEmpty): isEmpty ? "macOS does not tell the environment of this program, or it has none." : nil
        case .not(let why): why
        }
    }
}

/// One reading as rows; made off the main thread. `shown`: the hidden values that the person asked for.
struct ProcessEnvironmentRows: Sendable {
    let rows: [PlainListRow], state: ProcessEnvironmentState
    /// The variable of each row.
    let places: [String: Int]

    init(_ reading: ProcessEnvironmentReading, login: [String: String]?, _ on: Set<ProcessEnvironmentOption>, shown: Set<String> = []) {
        var rows: [PlainListRow] = [], places: [String: Int] = [:], times: [String: Int] = [:], special = 0, hidden = 0
        rows.reserveCapacity(reading.variables.count)
        for (place, variable) in reading.variables.enumerated() {
            let time = times[variable.name, default: 0], id = "\(time) \(variable.name)"
            times[variable.name] = time + 1
            let group = login.map { login -> ProcessEnvironmentGroup in variable.value != nil && login[variable.name] == variable.value ? .login : .program }
            let found = variable.value.flatMap { ProcessSecret(variable.name, $0) }, secret = on.contains(.hideSecrets) && !shown.contains(id) ? found : nil
            if group == .program { special += 1 }
            if secret != nil { hidden += 1 }
            places[id] = place
            rows.append(ProcessEnvironmentLine(id: id, variable: variable, group: group, secret: secret, maySecret: found != nil).row(on))
        }
        (self.rows, self.places) = (rows, places)
        let count = rows.count
        var status = count.formatted() + (count == 1 ? " variable" : " variables")
        if login != nil { status += "; \(special.formatted()) special to this program" }
        if hidden > 0 { status += ". \(hidden.formatted()) \(hidden == 1 ? "value is" : "values are") hidden" }
        if reading.isCut { status += ". The answer broke off: there may be more." }
        state = .given(status: status, isEmpty: count == 0)
    }
}

/// Reads for the Environment page: once when the page is opened or seen again, and then only when it is asked to. The values
/// are here and in the list, while the window is open, and nowhere else.
@MainActor
final class ProcessEnvironmentReader {
    private let id: ProcessIdentity, read: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessEnvironmentReading>
    private let login: [String: String]?, list: PlainList, live: ProcessDetailLive
    /// The page is on screen, also after the program ended; the program is still read.
    var isOnPage: () -> Bool = { false }, isLive: () -> Bool = { false }

    private var reading: ProcessEnvironmentReading?
    private var places: [String: Int] = [:]
    /// The hidden values that are shown, until the page is left.
    private(set) var shown = Set<String>()
    private var visit = ProcessWanted(), isDue = true
    private(set) var isAsking = false
    private var isShowing = false, isShowWanted = false
    /// For tests: nothing is on its way.
    var isIdle: Bool { !isAsking && !isShowing && !list.isArranging }

    init(id: ProcessIdentity, read: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessEnvironmentReading>, login: [String: String]?, list: PlainList, live: ProcessDetailLive) {
        (self.id, self.read, self.login, self.list, self.live) = (id, read, login, list, live)
        list.hiddenWords = "of the login"
        list.isOpeningOnlyWhereItCan = true
        list.opening = ("Show Value", "Shows this value until you leave the page (Return)", { [weak self] in self?.show($0) })
        list.copying = [("Copy Name", "Copy Names", { [weak self] in self?.variable($0)?.name }),
                        ("Copy Value", "Copy Values", { [weak self] in self?.variable($0)?.value })]
        list.secretCopies = ["Copy Value"]
        list.warning = (ProcessEnvironmentColumn.value.rawValue, "This file will hold the values of the variables, which can contain passwords.")
        list.onOption = { [weak self] in self?.show() }
    }

    private func variable(_ row: PlainListRow) -> ProcessVariable? {
        guard let reading, let place = places[row.id], reading.variables.indices.contains(place) else { return nil }
        return reading.variables[place]
    }

    /// The page is covered, or the program ended.
    func rest() {
        visit.stop()
        visit = ProcessWanted()
        isDue = true
    }

    /// Another page, or none: a value that was shown is hidden again before anybody comes back.
    func leave() {
        rest()
        shown = []
        guard reading != nil else { return }
        (places, isShowWanted) = ([:], false)
        list.empty()
        live.environment = .late
    }

    /// The window is closed, or another program runs in this place: nothing is kept.
    func forget() {
        leave()
        reading = nil
        if live.environment != .late { live.environment = .late }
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
        live.isReadingEnvironment = true
        let id = id, read = read, visit = visit
        Task { [weak self] in
            let found = await ProcessDetailWork.openFiles(of: id, for: .environment, visit) { read(id) }
            guard let self else { return }
            isAsking = false
            defer { if !isShowing, !isAsking { live.isReadingEnvironment = false } }
            // Left meanwhile, and perhaps back already: then at once. Ended meanwhile: the last list.
            guard visit.isOn, isLive(), isOnPage() else {
                ask()
                if !isAsking { showLast() }
                return
            }
            switch found {
            case .given(let new):
                reading = new
                show()
            // The next look at the program says that it ended; nil: the call of an earlier window is still out.
            case .not(.ended), .late, nil:
                isDue = true
                showLast()
            case .not(let why):
                (reading, places) = (nil, [:])
                list.empty()
                live.environment = .not(ProcessGeneralContent.text(why))
            }
        }
    }

    /// Back on the page and nothing new can be read: what was read last.
    func showLast() { if list.rows.isEmpty { show() } }

    private func show(_ row: PlainListRow) {
        guard row.canOpen, isOnPage(), variable(row) != nil else { return }
        shown.insert(row.id)
        show()
    }

    /// The rows of the last reading, with the options of now. One at a time, so that an older one never comes last.
    private func show() {
        guard let reading, isOnPage() else { return }
        guard !isShowing else { return isShowWanted = true }
        isShowing = true
        let on = Set(ProcessEnvironmentOption.allCases.filter { list.isOn($0.rawValue) }), past = list.past(), login = login, shown = shown, visit = visit
        Task { [weak self] in
            let (made, new) = await ProcessDetailWork.kernel { () -> (PlainListMade, ProcessEnvironmentRows) in
                let new = ProcessEnvironmentRows(reading, login: login, on, shown: shown)
                return (past.made(new.rows, at: 0, longest: 0, off: []), new)
            }
            guard let self else { return }
            isShowing = false
            live.isReadingEnvironment = isAsking
            let isMore = isShowWanted
            isShowWanted = false
            // Left meanwhile: a value could be in these rows that is to be hidden now.
            if self.reading != nil, visit.isOn, isOnPage() {
                places = new.places
                list.take(made)
                if live.environment != new.state { live.environment = new.state }
            }
            if isMore || !visit.isOn && !isLive() { show() }
        }
    }
}

struct ProcessEnvironmentPage: View {
    @ObservedObject var live: ProcessDetailLive
    let list: PlainList
    /// The program ended: there is nothing to read again.
    let isOver: Bool
    let refresh: () -> Void

    var body: some View {
        PlainListView(list: list, instead: live.environment.instead, status: live.environment.status, statusHint: live.environment.hint,
                      refresh: PlainListRefresh(isReading: live.isReadingEnvironment, isOn: !isOver, hint: "Reads the environment again (\u{2318}R)", run: refresh))
    }
}

import Foundation
import StatsCore

// #3651: what the tab Services says of login items and background items. They are only shown: macOS lets nobody but the person
// switch those of another app, in System Settings.

enum LoginItemWords {
    static let settings = "Open Login Items Settings\u{2026}", settingsHint = "Opens System Settings, where you can switch it on or off. macOS lets no app do that for another"
}

extension LoginItemReading.Problem {
    var line: String {
        switch self {
        case .noList: "macOS has no list of login items where Prosper looks for it."
        case .unreadable: "macOS' list of login items cannot be read."
        case .tooLarge: "macOS' list of login items is larger than 8 MB, so it was not read."
        case .unknownForm: "macOS' list of login items is written in a way that Prosper does not know."
        case .tooMany: "macOS' list of login items is very long, so only its beginning is shown."
        case .late: "macOS' list of login items was not read in time."
        }
    }
}

extension LoginItem {
    /// The id of its row.
    var rowID: String { standIn.id }
    var shownName: String { ProcessEnvironmentLine.cut(ProcessText.shown(name ?? bundle ?? label), ProcessEnvironmentLine.mostInCell) }
    /// Its file is where nobody but Apple can write.
    var isApple: Bool { file?.hasPrefix("/System/") == true }
    /// The name of the app that it is or is in; nil: its file does not tell.
    var appName: String? { file.flatMap { ProcessBundle.app(around: $0 + "/") }.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } }
    private var isPlist: Bool { kind == .agent || kind == .daemon }
    var plist: String? { isPlist ? file : nil }
    var program: String? { isPlist ? file.flatMap(ProcessBundle.app(around:)) : file }

    var kindCell: PlainListCell {
        switch kind {
        case .loginItem: PlainListCell("Login item", hint: "A part of an app that macOS opens when you log in.")
        case .app: PlainListCell("App in the background", hint: "An app that may open at login or work in the background.")
        case .agent: PlainListCell("Agent", hint: "An agent in macOS' list of login items, which launchd does not have now.")
        case .daemon: PlainListCell("Daemon", hint: "A daemon in macOS' list of login items, which launchd does not have now.")
        case .other: PlainListCell("Not known", unknown: "macOS gives it a kind that Prosper does not know.")
        }
    }

    var stateCell: PlainListCell {
        switch state {
        case .on: PlainListCell("On", 5, hint: "macOS may start it.")
        case .notAllowed: PlainListCell("Not allowed", 6, hint: "It wants to start by itself, and is not allowed to in System Settings.")
        case .off: PlainListCell("Off", 7, hint: "macOS does not start it by itself." + (parts > 0 ? " What belongs to it is switched apart from it." : ""))
        case .notKnown: PlainListCell("Not known", unknown: "macOS says something of it that Prosper does not know, so it is not told whether it is on.")
        }
    }

    private var lastUsedWords: String? { lastUsed.map { "Last used: \($0.formatted(date: .abbreviated, time: .shortened))" } }

    func cell(_ column: ServiceColumn) -> PlainListCell {
        func long(_ text: String, hint: String? = nil) -> PlainListCell {
            let text = ProcessText.shown(text), short = ProcessEnvironmentLine.cut(text, ProcessEnvironmentLine.mostInCell)
            var cell = PlainListCell(short, hint: hint ?? ProcessEnvironmentLine.cut(text, ProcessEnvironmentLine.mostInHint))
            if short != text { cell.whole = text }
            return cell
        }
        let noJob = "It is no service of launchd."
        switch column {
        case .name:
            let all = [ProcessEnvironmentLine.cut(ProcessText.shown(name ?? bundle ?? label), ProcessEnvironmentLine.mostInHint), lastUsedWords]
            return long(name ?? bundle ?? label, hint: all.compactMap { $0 }.joined(separator: "\n"))
        case .display:
            return appName.map { long($0) } ?? PlainListCell(unknown: "Its app is not told.")
        case .type: return kindCell
        case .start: return stateCell
        case .status, .pid: return PlainListCell(none: "Whether an app runs is in the tab Processes.")
        case .program: return program.map { long($0) } ?? PlainListCell(unknown: "Its file is not told.")
        case .plist: return plist.map { long($0) } ?? PlainListCell(none: noJob)
        case .command: return PlainListCell(none: "Prosper does not read the arguments of a login item: they can hold passwords.")
        case .signer: return maker.map { long($0, hint: "The maker, as macOS' list names it. Prosper has not checked the signature.") } ?? PlainListCell(unknown: "Its maker is not told.")
        case .exit, .user, .date, .wakes: return PlainListCell(none: noJob)
        }
    }

    var row: PlainListRow {
        var cells = ServiceColumn.allCases.map(cell)
        if state == .off { for n in cells.indices { cells[n].isDim = true } }
        let words = (cells.filter { $0.order != .unknown }.map { $0.whole ?? $0.text } + [label]).joined(separator: "\n")
        let spoken = [shownName, kind == .other ? "kind not known" : kindCell.text, state == .notKnown ? "state not known" : stateCell.text]
        var row = PlainListRow(id: rowID, cells: cells, spoken: spoken.joined(separator: ", "), kind: nil, words: words)
        row.option = ServiceOption.hideItems.rawValue
        if isApple { row.otherOptions = [ServiceOption.hideApple.rawValue] }
        row.canOpen = true
        row.program = program
        return row
    }
}

extension LoginItemReading {
    /// For the properties of a job: it is none, and that is known. nil: there is nothing to say.
    /// A list in a form that is not known is the same for every service: the status bar says it once.
    func line(_ item: LoginItem?) -> ServiceContent.Line? {
        if let item { return ServiceContent.Line(title: "Login item", text: item.stateCell.text, hint: item.stateCell.hint) }
        guard problem != .unknownForm else { return nil }
        return problem.map { ServiceContent.Line(title: "Login item", text: "Not told: \($0.line)") }
    }
}

extension ServiceContent {
    /// Properties of a login item that is no job of launchd.
    init(_ item: LoginItem, gone: Date? = nil) {
        func shown(_ text: String) -> String { ProcessEnvironmentLine.cut(ProcessText.shown(text), ProcessEnvironmentLine.mostInHint) }
        let kind = item.kindCell, state = item.stateCell
        var lines = [Line(title: "Kind", text: kind.text, hint: kind.hint), Line(title: "Login item", text: state.text, hint: state.hint)]
        if let maker = item.maker { lines.append(Line(title: "Maker", text: shown(maker), hint: "As macOS' list names it. Prosper has not checked the signature.")) }
        lines.append(Line(title: "Known as", text: shown(item.label)))
        if let file = item.file { lines.append(Line(title: "File", text: shown(file), act: .file)) } else { lines.append(Line(title: "File", text: "Not told")) }
        if let time = item.lastUsed { lines.append(Line(title: "Last used", text: time.formatted(date: .abbreviated, time: .shortened))) }
        self.init(name: item.shownName, sentence: gone.map(Self.goneWords) ?? state.hint ?? "", groups: [Group(title: "Login Item", lines: lines)], arguments: [], program: nil, file: item.file)
    }
}

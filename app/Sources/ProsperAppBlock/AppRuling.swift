import Foundation
import ProsperControl

/// #3460: what the rule (AppRule) says of one act. Every word an agent or the person reads of it stands here.
package enum AppRuling: Equatable, Sendable {
    case go
    /// The person is asked, each time (AppPasses).
    case ask(AppActAsk)
    case refused(AppRefused)

    private var weight: Int {
        switch self {
        case .go: 0
        case .ask: 1
        case .refused(let why): why.isPersons ? 2 : 3
        }
    }
    /// Of two answers to one act the stricter one counts. Two questions become one that says both, so that a yes to the first
    /// never hides the second.
    func and(_ other: AppRuling) -> AppRuling {
        if case .ask(let one) = self, case .ask(let two) = other { return .ask(one.with(two)) }
        return other.weight > weight ? other : self
    }
}

package enum AppRefused: Equatable, Sendable, CaseIterable {
    case quit, hide, leaves, appleMenu, services, secret
    case window, element, key, menu, clipboard
    case breaks, notAField
    case finderDialog, foreignWindow, path, manyPaths, panel

    /// The person does it, in the app itself.
    var isPersons: Bool { [.finderDialog, .foreignWindow, .path, .manyPaths, .panel].contains(self) }
    package var code: String { isPersons ? "needs_person" : "refused" }

    package var words: String {
        switch self {
        case .quit: "this quits the app; use app.close when you no longer need it"
        case .hide: "this hides or minimizes an app, and nobody could watch it any more; use app.close when you no longer need it"
        case .leaves: "macOS takes this key for itself, and it leads out of the app"
        case .appleMenu: "the Apple menu belongs to the Mac and not to the app"
        case .services: "this is Services, or another menu inside the app's own menu: Services hand things to other apps"
        case .secret: AppReadFailure.secret.words
        case .window: "Prosper could not read what this window is; nothing was sent, take a new snapshot"
        case .element: "Prosper could not read what this would act on; nothing was sent, take a new snapshot"
        case .key: "Prosper cannot tell what this key does in the app; nothing was sent"
        case .menu: "Prosper could not read what this menu item does; nothing was sent"
        case .clipboard: "Prosper could not read what is on the clipboard; nothing was sent"
        case .breaks: "in a dialog a Return or a Tab goes on its own, after the text: send the text first, look, then the key"
        case .notAField: "the cursor is in no text field; nothing was sent"
        case .finderDialog: "this is a question of Finder, and the person answers it"
        case .foreignWindow: "this window belongs to another program, and the person finishes here"
        case .path: "Prosper cannot tell which file this is about, so the person finishes here"
        case .manyPaths: "these are more than \(AppActAsk.mostNames) files outside the folder of your session: choose fewer, or the person finishes here"
        case .panel: "in a panel for files the person does this"
        }
    }
    package var error: ControlError { ControlError(words, code: code) }
}

/// What the person is asked. Two are equal when they are about the very same act, also where names look alike on the screen
/// (#3474). What could not be read is said, and it is equal only to what could not be read either.
package struct AppActAsk: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case trash, deleteNow, emptyTrash, paste, moveHere, drag, eject
        /// Finder opens something that is or may be a program.
        case program
        /// Something in Finder that Prosper does not know as harmless, with its name there.
        case finder(String)
        case print, share
        /// Files outside the session's folder.
        case files
    }
    package static let mostNames = 8

    package let kind: Kind, app: AppWho
    package let title: String, sentences: [String]
    /// As the program wrote them, never shown.
    private let asked: [Asked]

    /// One act, whole: all that was read for it, so nothing of it can be another and still count as the same.
    private struct Asked: Equatable {
        let kind: Kind, paths: [String], act: AppAct, scene: AppScene
        /// Where the paths of `scene` lead now, in one order; nil: that cannot be told.
        let real: [String?]
    }

    /// `by`: what is pressed or chosen, as a sentence. `paths`: what the question is about, when `scene` alone does not say it.
    /// `unsure`: those of them of which nobody knows whether they are programs.
    init(_ kind: Kind, _ act: AppAct, _ scene: AppScene, _ places: AppPlaces, by: String? = nil, paths: [String] = [], unsure: [String] = []) {
        (self.kind, app) = (kind, scene.app)
        let app = Self.name(scene.appName), window = scene.window.value?.facts.title, files = Self.selected(scene.selection, places)
        let named = window.flatMap { $0.isEmpty ? nil : "The window is \(Self.name($0))." }
        var lines: [String] = [by].compactMap(\.self), takesClipboard = false
        if case .press(let action) = act, action != "AXPress", kind != .program { lines.append("The action is \(Self.name(action)).") }
        switch kind {
        case .print, .share:
            title = kind == .print ? "Let the agent print from \(app)?" : "Let the agent share something from \(app)?"
            lines.append(named ?? "The window has no title that Prosper can read.")
            let whom = kind == .print ? "printer" : "receiver"
            lines.append(scene.target.value.map { "The \(whom) is \(Self.name($0))." } ?? "Prosper cannot tell which \(whom) it is.")
        case .files:
            title = paths.count == 1 ? "Let the agent use a file outside its folder in \(app)?" : "Let the agent use \(paths.count) files outside its folder in \(app)?"
            lines += paths.map(Self.path)
            lines.append(scene.folder.map { "The folder of its session is “\(AppWords.quoted($0, most: .max))”." } ?? "Prosper does not know the folder of its session.")
        case .program:
            title = paths.isEmpty || !unsure.isEmpty ? "Let the agent open something in \(app) that may be a program?"
                : paths.count == 1 ? "Let the agent open a program from \(app)?" : "Let the agent open \(paths.count) programs from \(app)?"
            lines += paths.prefix(Self.mostNames).map { Self.path($0) + (unsure.contains($0) ? " may be a program." : " is a program.") }
            if paths.count > Self.mostNames { lines.append("And \(paths.count - Self.mostNames) more.") }
            if paths.isEmpty { lines += ["Prosper cannot tell what would open."] + (scene.selection == .unread ? [] : files) }
            lines.append("A program runs outside the limits of the agent.")
            if let named { lines.append(named) }
        default:
            title = switch kind {
            case .trash: "Let the agent move to the Trash in \(app)?"
            case .deleteNow: "Let the agent delete at once in \(app), without the Trash?"
            case .emptyTrash: "Let the agent empty the Trash?"
            case .paste: "Let the agent paste files in \(app)?"
            case .moveHere: "Let the agent move files here in \(app)?"
            case .drag: "Let the agent drag in \(app)? That can move files."
            case .eject: "Let the agent eject in \(app)?"
            case .finder(let what): "Let the agent use \(Self.name(what)) in \(app)? It may change, move or delete files."
            case .print, .share, .files, .program: ""
            }
            // An item of any language can be Paste.
            if case .finder = kind { takesClipboard = act == .menu || scene.menu.value != nil } else { takesClipboard = kind == .paste || kind == .moveHere }
            if takesClipboard { lines += [Self.held(scene.clipboard), scene.window.value?.folder.value.map { "The window shows \(Self.path($0))." } ?? "Prosper cannot tell which folder the window shows."] }
            if kind == .drag {
                lines.append(Self.what(scene.element).map { "It drags \($0)." } ?? "Prosper cannot tell the name of what is dragged.")
                lines.append(Self.what(scene.goal.value?.element ?? .unread).map { "It goes to \($0)." } ?? "Prosper cannot tell the name of the place it goes to.")
            } else if case .finder = kind, let file = scene.element.value?.file.value {
                lines.append("It is about \(Self.path(file)).")
            }
            if kind != .emptyTrash { lines += files }
            if let named { lines.append(named) }
        }
        var still = scene.still
        // It changes while the person reads, and to every other act it means nothing.
        if !takesClipboard { still.clipboard = .unread }
        let all = (scene.selection.value?.paths ?? []) + [scene.element.value?.file.value, scene.goal.value?.element.value?.file.value, scene.window.value?.folder.value].map { $0 ?? "" }
        (sentences, asked) = (lines, [Asked(kind: kind, paths: paths, act: act, scene: still, real: all.map(places.found))])
    }

    private init(_ one: AppActAsk, _ two: AppActAsk) {
        (kind, app, title) = (one.kind, one.app, one.title)
        (sentences, asked) = (one.sentences + [two.title] + two.sentences, one.asked + two.asked)
    }
    fileprivate func with(_ other: AppActAsk) -> AppActAsk { other.asked.allSatisfy(asked.contains) ? self : AppActAsk(self, other) }

    static func name(_ text: String) -> String { "“\(AppWords.quoted(text))”" }

    private static func path(_ path: String) -> String {
        let shown = AppWords.quoted(path, most: .max)
        return shown == path ? "“\(shown)”" : "“\(shown)” (its real name holds signs that are not shown here as they are)"
    }

    /// nil: it has no name that could be read.
    static func what(_ element: AppFact<AppElementFacts>) -> String? {
        if let file = element.value?.file.value { return path(file) }
        return element.value?.facts.title.flatMap { $0.isEmpty ? nil : name($0) }
    }

    private static func held(_ clipboard: AppFact<AppClipboard>) -> String {
        guard let held = clipboard.value else { return clipboard == .none ? "The clipboard is empty." : "Prosper cannot tell what is on the clipboard." }
        return list(held.names, held.total).map { "On the clipboard: \($0)" } ?? (held.total > 0 ? "Prosper cannot tell the names of the \(held.total) files on the clipboard." : "No file is on the clipboard.")
    }

    private static func list(_ names: [String], _ total: Int) -> String? {
        let shown = names.prefix(mostNames).map(name), more = total - shown.count
        return shown.isEmpty ? nil : shown.joined(separator: ", ") + (more > 0 ? " and \(more) more." : ".")
    }

    /// The names, and then the folders: another folder can have files of the same names.
    private static func selected(_ selection: AppFact<AppSelection>, _ places: AppPlaces) -> [String] {
        guard let all = selection.value else { return [selection == .none ? "Nothing is selected." : "Prosper cannot tell what is selected."] }
        guard all.total > 0 else { return ["Nothing is selected."] }
        let first = list(all.names, all.total).map { "Selected: \($0)" } ?? "Prosper cannot tell the names of the \(all.total) selected."
        var folders: [String] = []
        for path in all.paths ?? [] {
            guard places.found(path) != nil, let folder = places.found((path as NSString).deletingLastPathComponent) else { return [first, "Prosper cannot tell which folder that is in."] }
            if !folders.contains(folder) { folders.append(folder) }
        }
        guard !folders.isEmpty, all.paths?.count == all.total else { return [first, "Prosper cannot tell which folder that is in."] }
        let more = folders.count - mostNames
        return [first, (folders.count == 1 ? "The folder is " : "The folders are ") + folders.prefix(mostNames).map(path).joined(separator: ", ") + (more > 0 ? " and \(more) more." : ".")]
    }
}

/// A yes of the person is for one act: it is used up by the first act that asks the same, and any other question ends it.
@MainActor package final class AppPasses {
    /// So long the agent has to come back. Looked at when it does; nothing waits for it.
    static let time: Duration = .seconds(60)
    private var pass: (ask: AppActAsk, until: ContinuousClock.Instant)?
    private let now: () -> ContinuousClock.Instant

    package init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    /// The person said yes. Only from their press.
    package func give(_ ask: AppActAsk) { pass = (ask, now() + Self.time) }
    /// The block closes, or the person takes it.
    package func end() { pass = nil }

    /// Right before the act.
    package func settle(_ ruling: AppRuling) -> AppRuling {
        guard case .ask(let ask) = ruling, let held = pass else { return ruling }
        pass = nil
        return held.ask == ask && now() < held.until ? .go : ruling
    }
}

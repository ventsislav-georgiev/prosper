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
    case window, element, key, menu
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

/// What the person is asked. Two are equal when they are about the same thing, also where names look alike on the screen.
package struct AppActAsk: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case trash, deleteNow, emptyTrash, paste, moveHere, drag, eject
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
    private let about: [String]

    init(_ kind: Kind, _ scene: AppScene, paths: [String] = []) {
        (self.kind, app) = (kind, scene.app)
        let app = Self.name(scene.appName), window = scene.window.value?.facts.title
        var lines: [String] = [], about = [scene.appName]
        switch kind {
        case .print, .share:
            title = kind == .print ? "Let the agent print from \(app)?" : "Let the agent share something from \(app)?"
            lines.append(window.flatMap { $0.isEmpty ? nil : "The window is \(Self.name($0))." } ?? "The window has no title that Prosper can read.")
            let whom = kind == .print ? "printer" : "receiver"
            lines.append(scene.target.value.map { "The \(whom) is \(Self.name($0))." } ?? "Prosper cannot tell which \(whom) it is.")
            about += [window ?? "", scene.target.value ?? ""]
        case .files:
            title = paths.count == 1 ? "Let the agent use a file outside its folder in \(app)?" : "Let the agent use \(paths.count) files outside its folder in \(app)?"
            for path in paths {
                let shown = AppWords.quoted(path, most: .max)
                lines.append(shown == path ? "“\(shown)”" : "“\(shown)” (its real name holds signs that are not shown here as they are)")
            }
            lines.append(scene.folder.map { "The folder of its session is “\(AppWords.quoted($0, most: .max))”." } ?? "Prosper does not know the folder of its session.")
            about += paths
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
            case .print, .share, .files: ""
            }
            if case .finder(let what) = kind { about.append(what) }
            if kind != .emptyTrash { lines.append(Self.selected(scene.selection)) }
            if let window, !window.isEmpty { lines.append("The window is \(Self.name(window)).") }
            about += [window ?? "", String(scene.selection.value?.total ?? -1)] + (scene.selection.value?.names ?? [])
        }
        (sentences, self.about) = (lines, about)
    }

    private init(_ one: AppActAsk, _ two: AppActAsk) {
        (kind, app, title) = (one.kind, one.app, one.title)
        (sentences, about) = (one.sentences + [two.title] + two.sentences, one.about + two.about)
    }
    fileprivate func with(_ other: AppActAsk) -> AppActAsk { other.kind == kind && other.about == about ? self : AppActAsk(self, other) }

    private static func name(_ text: String) -> String { "“\(AppWords.quoted(text))”" }

    private static func selected(_ selection: AppFact<AppSelection>) -> String {
        switch selection {
        case .none: return "Nothing is selected."
        case .unread: return "Prosper cannot tell what is selected."
        case .known(let all):
            let names = all.names.prefix(mostNames).map(name), more = all.total - names.count
            if names.isEmpty { return more > 0 ? "Prosper cannot tell the names of the \(more) selected." : "Nothing is selected." }
            return "Selected: " + names.joined(separator: ", ") + (more > 0 ? " and \(more) more." : ".")
        }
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

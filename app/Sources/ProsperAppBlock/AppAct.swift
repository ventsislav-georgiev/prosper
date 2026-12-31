import Foundation
import ProsperAppStageCore

/// #3460: what the rule (AppRule) is asked with. Values only: whoever has the block reads them from the program right before
/// the act and hands them over. Nothing of them goes to a log.

/// `none`: the program says that there is none. `unread`: nobody knows, so where it matters it never counts as harmless.
package enum AppFact<Value: Equatable & Sendable>: Equatable, Sendable {
    case known(Value), none, unread
    package var value: Value? { if case .known(let value) = self { value } else { nil } }
}

package struct AppKey: Equatable, Sendable {
    /// The virtual key, as StageInput has it.
    package let code: UInt8
    /// What the keyboard layout in use makes of it while Command is down; nil: that could not be told.
    package let character: String?
    package let modifiers: StageModifiers
    package init(code: UInt8, character: String?, modifiers: StageModifiers = []) { (self.code, self.character, self.modifiers) = (code, character, modifiers) }
}

/// Return and Tab inside a text are keys: they can press a button or go to another field. Whoever types says what they mean.
package enum AppBreaks: Equatable, Sendable {
    /// A text with one of them is not typed at all.
    case refuse
    /// They are pressed.
    case keys
    /// A space takes the place of each.
    case spaces
}

package enum AppAct: Equatable, Sendable {
    case key(AppKey)
    /// `AppScene.menu` is the way to the item.
    case menu
    case click(count: Int)
    /// An action of the element, such as AXPress.
    case press(String)
    /// The text itself is not needed, so the rule never has it.
    case text(hasReturn: Bool, hasTab: Bool)
    case value
    /// From this element to another place of the same app.
    case drag
    /// `app.open`, with a file or without.
    case open(file: String?)
}

package struct AppElementFacts: Equatable, Sendable {
    package var facts: AppFacts
    package var identifier: AppFact<String>
    /// It is the window's default button, or its Cancel button.
    package var isDefault = false, isCancel = false
    package init(_ facts: AppFacts, identifier: AppFact<String> = .none, isDefault: Bool = false, isCancel: Bool = false) {
        (self.facts, self.identifier, self.isDefault, self.isCancel) = (facts, identifier, isDefault, isCancel)
    }
}

package struct AppWindowFacts: Equatable, Sendable {
    package var facts: AppFacts
    package var identifier: AppFact<String>
    /// The process that owns the window is the app itself; nil: not known.
    package var isOwn: Bool?
    /// What Return presses.
    package var defaultButton: AppFact<AppElementFacts>
    package init(_ facts: AppFacts, identifier: AppFact<String> = .none, isOwn: Bool? = true, defaultButton: AppFact<AppElementFacts> = .none) {
        (self.facts, self.identifier, self.isOwn, self.defaultButton) = (facts, identifier, isOwn, defaultButton)
    }
}

package struct AppMenuItem: Equatable, Sendable {
    package var title: String
    /// AXIdentifier: for an ordinary item the name of what it does ("terminate:").
    package var identifier: AppFact<String>
    package var key: AppFact<AppKey>
    package var isLast: Bool
    package init(_ title: String, identifier: AppFact<String> = .none, key: AppFact<AppKey> = .none, isLast: Bool = false) {
        (self.title, self.identifier, self.key, self.isLast) = (title, identifier, key, isLast)
    }
}

package struct AppMenuPath: Equatable, Sendable {
    package enum Place: Equatable, Sendable {
        /// The place in the menu bar: 0 is the Apple menu, 1 the app's own.
        case bar(Int)
        case context
        /// The list of a pop-up button.
        case popUp
    }
    package var place: Place
    /// From the first menu down to the item that is chosen; none for the menu itself.
    package var items: [AppMenuItem]
    package init(_ place: Place, _ items: [AppMenuItem]) { (self.place, self.items) = (place, items) }
}

package struct AppSelection: Equatable, Sendable {
    package var names: [String]
    /// All of them, when `names` could not hold every one.
    package var total: Int
    package init(_ names: [String], total: Int? = nil) { (self.names, self.total) = (names, max(total ?? 0, names.count)) }
}

/// The app and the place an act goes to, as they were read for this one act.
package struct AppScene: Equatable, Sendable {
    package var app: AppWho, appName: String
    /// The folder the session works in.
    package var folder: String?
    package var window: AppFact<AppWindowFacts> = .unread
    /// What is clicked, pressed or set; for a key and a text what has the focus.
    package var element: AppFact<AppElementFacts> = .unread
    /// The way to the menu item; for a key with Command the way to the item that has this key.
    package var menu: AppFact<AppMenuPath> = .unread
    /// In Finder.
    package var selection: AppFact<AppSelection> = .unread
    /// The printer, or whom something is shared with.
    package var target: AppFact<String> = .unread
    /// What an open or save panel would give the app now, read back from it.
    package var paths: AppFact<[String]> = .unread
    package init(app: AppWho, appName: String, folder: String?) { (self.app, self.appName, self.folder) = (app, appName, folder) }
}

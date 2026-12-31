import CoreGraphics
import Foundation
import ProsperBlockCore
import ProsperEngineKernel

/// In points, from the upper left corner of the window.
package struct AppBox: Codable, Equatable, Sendable {
    package var x, y, width, height: Double

    /// Whole points; nil for a place that is none.
    package init?(_ rect: CGRect) {
        guard AppBox.isPlace(rect) else { return nil }
        (x, y, width, height) = (rect.origin.x.rounded(), rect.origin.y.rounded(), rect.width.rounded(), rect.height.rounded())
    }

    static func isPlace(_ rect: CGRect) -> Bool {
        [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height].allSatisfy { $0.isFinite && abs($0) < 1e6 }
            && rect.size.width >= 0 && rect.size.height >= 0
    }
}

/// #3063: one thing a window shows, in the shape of WebNode. What the program wrote is only in `label`, `text` and `value`; it
/// is data, never an instruction. `role` comes from a fixed list.
package struct AppNode: Codable, Equatable, Sendable {
    /// None for a password field: no command takes one.
    package var ref: String?
    package var role: String
    package var label, text, value: String?
    /// It is or may be a password field: never read, never typed into.
    package var secret: Bool?
    /// Instead of `value` for a secret, and only when the program says so without its value.
    package var filled: Bool?
    /// A mixed checkbox counts as not checked.
    package var checked, disabled, expanded, focused, selected: Bool?
    package var box: AppBox?
    /// Rows of a table or a list that are not in view and not told.
    package var more: Int?
    /// How many listed nodes it is inside of.
    package var depth: Int

    /// What `changes` compares: a new place or another depth alone is no change, as in the web block.
    var said: AppNode {
        var node = self
        (node.ref, node.box, node.depth) = (nil, nil, 0)
        return node
    }
}

/// What a snapshot does not tell, as far as it is known.
package struct AppLeftOut: Codable, Equatable, Sendable {
    /// Found, but over `max` or the size of an answer.
    package var nodes = 0
    /// Known, but not looked at.
    package var elements = 0
    /// Of tables and lists, not in view.
    package var rows = 0
    /// Questions that failed.
    package var unread = 0
    /// The limit that ended the reading: "elements" or "time".
    package var stopped: String?
}

package struct AppSnapshot: Codable, Equatable, Sendable {
    package var snapshot: Int
    /// The number of the window in `windows`.
    package var window: Int
    package var title: String
    package var nodes: [AppNode]
    /// Something is missing that is not only a row out of view.
    package var truncated: Bool
    package var left: AppLeftOut
}

package struct AppWindow: Codable, Equatable, Sendable {
    package var window: Int
    /// window, dialog or sheet.
    package var role: String
    package var title: String
    package var width, height: Double?
    package var focused: Bool?
}

package struct AppWindows: Codable, Equatable, Sendable {
    package var windows: [AppWindow]
    /// Windows that are not told.
    package var more: Int
}

/// The places that a picture of the window must cover. When one is unknown or not all of the window was read, there is no picture.
/// Two looks for covers agree when these are equal (#3111): the window, its size, the places, the completeness and which sheets are open, nothing else.
package struct AppSecrets: Equatable, Sendable {
    package enum Place: Equatable, Sendable { case at(CGRect), unknown }
    /// The number of the window in `windows`.
    package var window = 0
    /// nil when it cannot be told.
    package var size: CGSize?
    /// In points, from the upper left corner of the window; not rounded, so that no edge of a field is lost. From the top to the
    /// bottom, so that the order in which the program lists them does not count.
    package var places: [Place] = []
    package var isComplete = true
    /// Another window of the program is attached to this one (AXSheet). Seen on the way, so it is only sure in a complete look.
    package var hasSheet = false
    /// Their numbers in `windows`, as far as they have one.
    package var sheets: [Int] = []
    package var isEnough: Bool { isComplete && !places.contains(.unknown) }

    mutating func sort() {
        func key(_ place: Place) -> [CGFloat] {
            guard case .at(let rect) = place else { return [.infinity] }
            return [rect.minY, rect.minX, rect.height, rect.width]
        }
        places.sort { key($0).lexicographicallyPrecedes(key($1)) }
    }
}

/// #3448: `number` is that of the ref: 12 of snapshot 7 is s7:e12.
package struct AppMarks: Equatable, Sendable {
    package struct Mark: Equatable, Sendable {
        package var number: Int
        /// In `windows`.
        package var window: Int
        /// What is in view of it, in points from the upper left corner of the window; it can reach out of the window.
        package var box: CGRect
    }
    /// As on the picture of a page.
    package static let most = 150
    package var snapshot: Int
    package var marks: [Mark]
}

package enum AppReadFailure: Error, Equatable, Sendable {
    /// The ref is not of the last snapshot.
    case stale
    /// The element is gone, has another role or is in another window.
    case replaced
    /// The program ended, or the block was closed.
    case ended
    case noWindow
    case unresponsive
    case secret
    case denied
    case cancelled

    /// The codes and, where the thing is the same, the words of the web block.
    package var code: String {
        switch self {
        case .stale, .replaced: "conflict"
        case .ended, .noWindow, .cancelled: "gone"
        case .unresponsive: "unresponsive"
        case .secret: "refused"
        case .denied: "unavailable"
        }
    }

    /// Never holds a word of the program.
    package var words: String {
        switch self {
        case .stale: "this ref is not from the last snapshot of this app; nothing was sent, take a new snapshot"
        case .replaced: "the app replaced this element; nothing was sent, take a new snapshot"
        case .ended: "the app ended or the block was closed"
        case .noWindow: "the app has no such window now"
        case .unresponsive: "the app hangs: it did not answer in time"
        case .secret: "this is or may be a password field, which is never read or typed into: ask the person"
        case .denied: "Prosper has no Accessibility right"
        case .cancelled: "the caller went away"
        }
    }
}

/// Text of a program before an agent sees it: in one line, cleaned by the shared rule, at most `limit` characters.
enum AppText {
    static let limit = 500
    /// So much of a text `find` looks through.
    static let searched = 20_000

    static func field(_ raw: String?) -> String? {
        guard let raw else { return nil }
        // Enough for a text whose blanks and marks are dropped; the rest of a long document is not walked.
        let part = raw.unicodeScalars.drop { $0.properties.isWhitespace }.prefix(4 * limit + 1), isCut = part.count > 4 * limit
        let shown = OutsideText.shown(line(String(part)), max: limit)
        return shown.isEmpty ? nil : isCut && !shown.hasSuffix("…") ? String(shown.prefix(limit - 1)) + "…" : shown
    }

    /// For comparing: any case, any accents and any spaces are the same.
    static func folded(_ raw: String) -> String {
        line(String(raw.unicodeScalars.prefix(searched))).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func line(_ raw: String) -> String {
        BlockWords.cleaned(raw).split { $0 == " " || $0 == "\n" }.joined(separator: " ")
    }
}

/// The system's roles in the words of web.snapshot, and in plain ones where a page has no such thing.
enum AppRole {
    static let words = [
        "AXButton": "button", "AXLink": "link", "AXStaticText": "text", "AXTextField": "textbox", "AXTextArea": "textbox", "AXComboBox": "combobox",
        "AXPopUpButton": "combobox", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXSlider": "slider", "AXIncrementor": "spinbutton",
        "AXHeading": "heading", "AXImage": "image", "AXDateField": "date", "AXTimeField": "date", "AXColorWell": "color", "AXMenuItem": "menuitem",
        "AXMenuButton": "menu button", "AXMenu": "menu", "AXTable": "table", "AXGrid": "table", "AXOutline": "outline", "AXList": "list",
        "AXBrowser": "column browser", "AXRow": "row", "AXTabGroup": "tabs", "AXRadioGroup": "radio group", "AXToolbar": "toolbar",
        "AXScrollArea": "scroll area", "AXDisclosureTriangle": "disclosure", "AXProgressIndicator": "progress", "AXBusyIndicator": "progress",
        "AXLevelIndicator": "level", "AXSheet": "sheet", "AXDrawer": "drawer", "AXPopover": "popover", "AXWindow": "window",
        "AXGroup": "group", "AXCell": "cell", "AXColumn": "column", "AXWebArea": "web page",
    ]
    private static let subroles = ["AXSearchField": "searchbox", "AXSwitch": "switch", "AXToggle": "switch", "AXTabButton": "tab"]
    static let password = "password field"

    static let valued: Set = ["AXTextField", "AXTextArea", "AXComboBox", "AXPopUpButton", "AXSlider", "AXIncrementor", "AXCheckBox", "AXRadioButton",
                              "AXStaticText", "AXDateField", "AXTimeField", "AXProgressIndicator", "AXLevelIndicator", "AXDisclosureTriangle"]
    /// What a person types free text into; a search field is an AXTextField. One of these can take the place of a password field.
    static let typed: Set = ["AXTextField", "AXTextArea", "AXComboBox"]
    /// Only containers and pictures: told when they have a name or can be pressed.
    static let quiet: Set = ["AXGroup", "AXCell", "AXColumn", "AXImage", "AXWebArea"]
    /// Parts of a control or of the layout: never told, but looked into.
    static let parts: Set = ["AXScrollBar", "AXValueIndicator", "AXGrowArea", "AXSplitter", "AXSplitGroup", "AXMatte", "AXRuler", "AXRulerMarker", "AXHandle",
                             "AXIncrementArrow", "AXDecrementArrow", "AXIncrementPage", "AXDecrementPage"]
    /// The buttons of a window have no words of their own.
    static let names = ["AXCloseButton": "Close", "AXMinimizeButton": "Minimize", "AXZoomButton": "Zoom", "AXFullScreenButton": "Full Screen"]
    /// #3448: what can be pressed or typed into, in the words of a node: these get a number on a picture.
    static let marked: Set = ["button", "link", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch", "slider", "spinbutton", "date", "color", "tab",
                              "menuitem", "menu button", "disclosure", "clickable"]
    static let homes: Set = ["AXWindow", "AXSheet", "AXDrawer", "AXPopover"]

    static func word(_ facts: AppFacts) -> String {
        if facts.role == AppFacts.secret || facts.subrole == AppFacts.secret { return password }
        return facts.subrole.flatMap { subroles[$0] } ?? facts.role.flatMap { words[$0] } ?? "other"
    }
}

import Foundation

/// #3107: what Prosper may do to one window of a program the helper started. Right clicks and menus are not offered: in
/// one of three programs their menu opened on the real display.
package enum StageInput: Equatable, Sendable {
    /// The left button, once or twice.
    case click(StagePoint, clicks: UInt8)
    case drag(from: StagePoint, to: StagePoint)
    /// Lines; below zero is up and left.
    case scroll(StagePoint, down: Int8, right: Int8)
    /// A virtual key code, not a character.
    case key(UInt8, StageModifiers)
    case text(StageText)

    package static let mostClicks: UInt8 = 2, mostLines: Int8 = 50, lastKey: UInt8 = 127

    /// The private calls differ, so one kind can be missing and the others work.
    package enum Need: CaseIterable, Sendable { case button, wheel, keys }
    package var need: Need {
        switch self {
        case .click, .drag: .button
        case .scroll: .wheel
        case .key, .text: .keys
        }
    }

    /// Numbers alone; where a point lies is asked in `refusal(in:)`.
    var isInRange: Bool {
        switch self {
        case .click(_, let clicks): (1...Self.mostClicks).contains(clicks)
        case .drag: true
        case .scroll(_, let down, let right): (-Self.mostLines...Self.mostLines).contains(down) && (-Self.mostLines...Self.mostLines).contains(right)
        case .key(let code, let modifiers): code <= Self.lastKey && StageModifiers.all.isSuperset(of: modifiers)
        case .text(let text): text.fits
        }
    }

    /// Not nil: nothing of it is sent.
    func refusal(in rect: StageRect) -> StageRefusal? {
        guard isInRange else { return .outOfRange }
        let points: [StagePoint] = switch self {
        case .click(let p, _), .scroll(let p, _, _): [p]
        case .drag(let from, let to): [from, to]
        case .key, .text: []
        }
        guard points.allSatisfy({ (0..<rect.width).contains($0.x) && (0..<rect.height).contains($0.y) }) else { return .outside }
        if case .text(let text) = self, !text.canBeTyped { return .badText }
        return nil
    }

    /// Order and pauses as the trial measured them (#3044).
    var steps: [StageStep] {
        switch self {
        case .click(let p, let clicks):
            [StageStep(.mouse(.move, p, clicks: 0), 0.015)] + (1...max(1, clicks)).flatMap { n in
                [StageStep(.mouse(.down, p, clicks: n), 0.02), StageStep(.mouse(.up, p, clicks: n), n < clicks ? 0.08 : 0)]
            }
        case .drag(let from, let to):
            [StageStep(.mouse(.move, from, clicks: 0), 0.015), StageStep(.mouse(.down, from, clicks: 1, isDrag: true), 0.03)]
                + (1...8).map { i in   // both points are inside the window, whose sides are at most StageRect.far
                    let p = StagePoint(x: from.x + (to.x - from.x) * i / 8, y: from.y + (to.y - from.y) * i / 8)
                    return StageStep(.mouse(.drag, p, clicks: 1, isDrag: true), i < 8 ? 0.012 : 0.042)
                } + [StageStep(.mouse(.up, to, clicks: 1, isDrag: true), 0)]
        case .scroll(let p, let down, let right):
            [StageStep(.mouse(.move, p, clicks: 0), 0.015), StageStep(.wheel(p, down: down, right: right), 0)]
        case .key(let code, let modifiers): Self.strike(StageKey(code: code, modifiers: modifiers))
        case .text(let text): text.string.flatMap { Self.strike(StageKey($0)) }
        }
    }
    private static func strike(_ key: StageKey) -> [StageStep] { [StageStep(.press(key), 0.004), StageStep(.lift(key), 0.004)] }
}

/// From the window's top left corner.
package struct StagePoint: Equatable, Sendable {
    package let x: Int, y: Int
    package init(x: Int, y: Int) { (self.x, self.y) = (x, y) }
}

package struct StageModifiers: OptionSet, Sendable {
    package let rawValue: UInt8
    package init(rawValue: UInt8) { self.rawValue = rawValue }
    package static let shift = Self(rawValue: 1), control = Self(rawValue: 2), option = Self(rawValue: 4), command = Self(rawValue: 8)
    static let all: Self = [.shift, .control, .option, .command]
}

/// What a person or an agent types. It may be a secret, so whoever prints it gets the count.
package struct StageText: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package static let most = 500
    /// In UTF-8, so that a request stays below StageWire.longest.
    package static let mostBytes = 4000
    package let string: String
    package init(_ string: String) { self.string = string }

    package var description: String { "\(string.count) characters" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: []) }

    var fits: Bool { !string.isEmpty && string.utf8.count <= Self.mostBytes && string.count <= Self.most }
    /// One event carries one character, and macOS is said to cut its text after 20 units of UTF-16. Of the control
    /// characters only newline and tab; F700 to F747 are the arrows and other keys without a character of their own.
    var canBeTyped: Bool {
        string.allSatisfy { character in
            character == "\n" || character == "\t" || character.utf16.count <= 20 && character.unicodeScalars.allSatisfy {
                $0.properties.generalCategory != .control && !(0xF700...0xF747).contains($0.value)
            }
        }
    }
}

package struct StageKey: Equatable, Sendable {
    package let code: UInt8, modifiers: StageModifiers
    /// What it types whatever the keyboard layout says; nil: what the layout says.
    package let text: StageText?
    /// #3121: Tab and Escape, also with Shift: allowed in a password field, so that whoever landed there can leave it.
    var writesNothing: Bool { text == nil && (code == 48 || code == 53) && modifiers.subtracting(.shift).isEmpty }
    init(code: UInt8, modifiers: StageModifiers) { (self.code, self.modifiers, text) = (code, modifiers, nil) }
    init(_ character: Character) {
        modifiers = []
        (code, text) = switch character {
        case "\n": (36, nil)   // Return
        case "\t": (48, nil)
        default: (0, StageText(String(character)))
        }
    }
}

/// The window as the caller saw it. When it is not exactly there any more, nothing is sent.
package struct StageHand: Equatable, Sendable {
    package let app: StageAppID, window: UInt32, rect: StageRect
    package init(app: StageAppID, window: UInt32, rect: StageRect) { (self.app, self.window, self.rect) = (app, window, rect) }
}

/// One thing that goes to one process.
package enum StageEvent: Equatable, Sendable {
    package enum Mouse: Sendable { case move, down, drag, up }
    /// The two activation records: "you are active" and "this is your key window". Nothing comes to the front by them.
    case active, focus
    case mouse(Mouse, StagePoint, clicks: UInt8, isDrag: Bool = false)
    case wheel(StagePoint, down: Int8, right: Int8)
    case press(StageKey), lift(StageKey)

    /// What has to follow once this went out.
    var release: StageEvent? {
        switch self {
        case .mouse(.down, let p, let clicks, let isDrag), .mouse(.drag, let p, let clicks, let isDrag): .mouse(.up, p, clicks: clicks, isDrag: isDrag)
        case .press(let key): .lift(key)
        case .active, .focus, .mouse, .wheel, .lift: nil
        }
    }
    var isRelease: Bool { switch self { case .mouse(.up, _, _, _), .lift: true; default: false } }
    /// The last event of a click, a drag, a key or a character, or the one of a scroll.
    var isWhole: Bool { if case .wheel = self { true } else { isRelease } }
    var isDrag: Bool { if case .mouse(_, _, _, let isDrag) = self { isDrag } else { false } }
    var isRecord: Bool { self == .active || self == .focus }
    package var isPress: Bool { if case .press = self { true } else { false } }
}

struct StageStep {
    let event: StageEvent, pause: Double
    init(_ event: StageEvent, _ pause: Double) { (self.event, self.pause) = (event, pause) }
    static let records = [StageStep(.active, 0.05), StageStep(.focus, 0.25)]
}

/// #3114: where the next key of a program goes.
package enum StageFocus: Equatable, Sendable {
    case password
    /// Any other element, and the window it is in; nil: that cannot be told.
    case other(window: UInt32?)
    /// The program answers, but names no element, does not say of what kind it is, or names only a window, itself or a web page
    /// (#3121), and the field may be anywhere in that. Or Prosper may not ask.
    case unknown
    /// #3121: it did not answer in time. What is sent now waits in its queue and lands wherever its cursor is later.
    case silent

    /// `role` nil: it gave none. `isSubroleKnown`: it gave a subrole or said that there is none. The kinds are those of
    /// AppFacts.isSecure (ProsperAppBlock).
    package init(role: String?, subrole: String?, isSubroleKnown: Bool, window: UInt32?) {
        let secret = "AXSecureTextField"
        if role == secret || subrole == secret {
            self = .password
        } else if let role, isSubroleKnown, !["AXWindow", "AXApplication", "AXWebArea"].contains(role) {
            self = .other(window: window)
        } else {
            self = .unknown
        }
    }
}

/// #3121: one answer of a program.
package struct StageSeen: Equatable, Sendable {
    package let focus: StageFocus
    /// Equal for the same element of this program, in one request. nil: it named none.
    package let element: Int?
    /// A text of many lines, where Tab and Return usually stay.
    package let isArea: Bool
    package init(_ focus: StageFocus, element: Int? = nil, isArea: Bool = false) { (self.focus, self.element, self.isArea) = (focus, element, isArea) }
}

/// #3121: from the first question before a key to the answer that counts for it.
///
/// A key goes out before the program has handled it, so right after a Tab the program can still name the field before. Then
/// two answers in a row must name the same element. A field that jumps on by itself after a letter is not waited for.
struct StageWait {
    /// The key before can have moved the cursor, or there is none in this request.
    let isMoving: Bool
    /// What had the focus before that key; nil: not known.
    let before: Int?
    let start: Double, limits: StageAppLimits
    private var last: StageSeen?
    /// So many answers in a row named another element than the one before them.
    private var changes = 0
    init(isMoving: Bool, before: Int?, start: Double, limits: StageAppLimits) { (self.isMoving, self.before, self.start, self.limits) = (isMoving, before, start, limits) }

    /// Where the cursor is; nil: ask again.
    mutating func take(_ seen: StageSeen, _ now: Double) -> StageFocus? {
        if seen.focus == .silent {   // what it said before that is old
            (last, changes) = (nil, 0)
            return nil
        }
        guard isMoving else { return seen.focus }
        defer { last = seen }
        guard let last else { return nil }
        guard last.element == seen.element else {
            changes += 1
            // One change at the very end gets its second answer. Never two the same: not known, but a password field stays one.
            guard changes > 1, now - start >= limits.stays else { return nil }
            return seen.focus == .password || last.focus == .password ? .password : .unknown
        }
        changes = 0
        return now - start >= least(seen) ? seen.focus : nil
    }

    /// So long after the key two equal answers count.
    private func least(_ seen: StageSeen) -> Double {
        // Between two fields, or right after a click, it may name none, or for a moment only the page or the window they are in.
        guard let element = seen.element, seen.focus != .unknown else { return limits.stays }
        guard let before else { return limits.moves }
        if element != before { return 0 }
        return seen.isArea ? limits.moves : limits.stays
    }
}

/// One request that is being sent. On the server's queue only.
final class StageWork: @unchecked Sendable {
    let number: UInt32, hand: StageHand, until: Double
    /// #3243: a take over does not end it.
    let isPersons: Bool
    var steps: ArraySlice<StageStep>
    /// The button or key that is down: the event that lets it go.
    var held: StageEvent?
    var count: UInt32 = 0, isSent = false
    /// #3114: not nil while the next key waits for where the cursor is. No key is down then.
    var wait: StageWait?
    /// The number of the last question, and of the last key that has waited.
    var question = 0, waits = 0
    /// What is with the question while `wait` is there. `due`: it goes out as soon as none is out for the program.
    enum Turn { case due, out, resting }
    var turn = Turn.due
    /// #3121: the last key can have moved the cursor, or there was none; and the element it was pressed in.
    var isMoving = true, element: Int?
    init(_ number: UInt32, _ hand: StageHand, _ steps: [StageStep], until: Double, isPersons: Bool) {
        (self.number, self.hand, self.steps, self.until, self.isPersons) = (number, hand, steps[...], until, isPersons)
    }
}

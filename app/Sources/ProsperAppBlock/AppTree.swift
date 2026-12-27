import CoreGraphics

/// #3063: why one question about an element got no answer. That an element simply has no such thing is nil, not one of these.
package enum AppAskFailure: Error, Equatable, Sendable {
    /// No answer within the limit of one question.
    case unresponsive
    /// The element is no more.
    case gone
    /// Prosper may not ask: it lacks the Accessibility right.
    case denied
    /// This one question failed at once; others may do.
    case unread
}

/// Everything about an element but its value, in one question. The texts are as the program wrote them.
package struct AppFacts: Equatable, Sendable {
    package var role, subrole: String?
    /// False: role or subrole could not be read, so nobody knows whether it is a password field.
    package var isKindKnown = true
    package var title, help, placeholder: String?
    /// On the screen, from its upper left corner; nil when it has none or it could not be read.
    package var box: CGRect?
    package var enabled, focused, selected, expanded: Bool?

    package init(role: String? = nil, subrole: String? = nil) { (self.role, self.subrole) = (role, subrole) }

    /// Its value is never asked for. What may be a password field counts as one.
    package var isSecret: Bool { !isKindKnown || role == Self.secret || subrole == Self.secret }
    /// The program itself says that it is one.
    var isSecure: Bool { role == Self.secret || subrole == Self.secret }
    package static let secret = "AXSecureTextField"
}

package enum AppValue: Equatable, Sendable { case text(String), number(Double) }

/// The lists and the single links from an element to others.
package enum AppList: Sendable { case windows, children, visibleChildren, rows, visibleRows }
package enum AppLink: Sendable { case window, parent, header, focusedWindow, mainWindow }

package struct AppElements<Element: Sendable>: Sendable {
    package var elements: [Element]
    /// How many the whole list has.
    package var total: Int
    package init(_ elements: [Element], total: Int) { (self.elements, self.total) = (elements, total) }
}

/// The Accessibility calls that the reader needs. Each waits for the program, one second at most; AXProgram asks the real one,
/// tests have a made-up one. `Element` compares as the system does, not by address.
package protocol AppTree: Sendable {
    associatedtype Element: Hashable & Sendable
    var program: Element { get }
    /// It is still the same process: the number alone can be another's by now.
    func isRunning() -> Bool
    func facts(of element: Element) throws(AppAskFailure) -> AppFacts
    /// Never asked of a password field.
    func value(of element: Element) throws(AppAskFailure) -> AppValue?
    /// How many letters are in a text, for a password field too.
    func letters(in element: Element) throws(AppAskFailure) -> Int?
    func actions(of element: Element) throws(AppAskFailure) -> [String]
    /// nil: it has no such list.
    func list(_ list: AppList, of element: Element, from: Int, limit: Int) throws(AppAskFailure) -> AppElements<Element>?
    func link(_ link: AppLink, of element: Element) throws(AppAskFailure) -> Element?
    /// The number of a window or a sheet in the window list of macOS; nil: it says none.
    func id(of window: Element) throws(AppAskFailure) -> UInt32?
    /// AXManualAccessibility of the program. False: it did not say that it took it, which some versions of Electron do though they did.
    func setManualAccessibility(_ isOn: Bool) throws(AppAskFailure) -> Bool
}

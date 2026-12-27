import ApplicationServices
import Foundation
import ProsperEngineKernel

/// #3063: a real program, asked through Accessibility. Every call can wait a second, so only AppReader's own queue makes them.
/// Nothing that a program answers is logged.
package struct AXProgram: AppTree {
    /// Two of them are equal when the system says that they are the same element.
    package struct Element: Hashable, @unchecked Sendable {
        fileprivate let raw: AXUIElement
        package static func == (a: Element, b: Element) -> Bool { CFEqual(a.raw, b.raw) }
        package func hash(into hasher: inout Hasher) { hasher.combine(CFHash(raw)) }
    }

    static let limit = 1.0
    package let program: Element
    private let pid: pid_t, start: UInt64

    /// `start` is ProcessGroups.startTime of the process that the caller means. nil under XCTest: no test asks a real program.
    package init?(pid: pid_t, start: UInt64) {
        guard pid > 0, NSClassFromString("XCTestCase") == nil else { return nil }
        (self.pid, self.start, program) = (pid, start, Element(raw: AXUIElementCreateApplication(pid)))
    }

    package func isRunning() -> Bool { ProcessGroups.startTime(pid) == start }

    /// False: the element has no such thing. The limit holds for this object only, so it is set on each.
    private func ask(_ element: Element, _ call: (AXUIElement) -> AXError) throws(AppAskFailure) -> Bool {
        AXUIElementSetMessagingTimeout(element.raw, Float(Self.limit))
        let begin = ContinuousClock.now
        switch call(element.raw) {
        case .success: return true
        case .noValue, .attributeUnsupported, .actionUnsupported, .notImplemented, .illegalArgument: return false
        // The same error comes at once when a single message fails, and that is no hanging program.
        case .cannotComplete: throw ContinuousClock.now - begin >= .seconds(Self.limit * 0.9) ? .unresponsive : .unread
        case .invalidUIElement: throw .gone
        case .apiDisabled: throw .denied
        default: throw .unread
        }
    }

    private static let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
                                kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
                                kAXSelectedAttribute, kAXExpandedAttribute]

    package func facts(of element: Element) throws(AppAskFailure) -> AppFacts {
        var raw: CFArray?
        let isThere = try ask(element) { AXUIElementCopyMultipleAttributeValues($0, Self.names as CFArray, AXCopyMultipleAttributeOptions(), &raw) }
        guard isThere, let values = raw as? [AnyObject], values.count == Self.names.count else { throw .unread }
        func text(_ name: String) -> String? { Self.names.firstIndex(of: name).flatMap { values[$0] as? String } }
        func flag(_ name: String) -> Bool? { Self.names.firstIndex(of: name).flatMap { values[$0] as? NSNumber }?.boolValue }
        var facts = AppFacts(role: text(kAXRoleAttribute), subrole: text(kAXSubroleAttribute))
        facts.isKindKnown = values.prefix(2).allSatisfy { $0 is String || Self.isNone($0) }
        let description = text(kAXDescriptionAttribute) ?? ""
        facts.title = text(kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? description
        (facts.help, facts.placeholder) = (text(kAXHelpAttribute), text(kAXPlaceholderValueAttribute))
        var origin = CGPoint.zero, size = CGSize.zero
        if Self.value(values[6], .cgPoint, &origin), Self.value(values[7], .cgSize, &size) { facts.box = CGRect(origin: origin, size: size) }
        (facts.enabled, facts.focused) = (flag(kAXEnabledAttribute), flag(kAXFocusedAttribute))
        (facts.selected, facts.expanded) = (flag(kAXSelectedAttribute), flag(kAXExpandedAttribute))
        return facts
    }

    /// In a list of answers the error of one stands in its place.
    private static func isNone(_ answer: AnyObject) -> Bool {
        var error = AXError.success
        if answer is NSNull { return true }
        return value(answer, .axError, &error) && [.noValue, .attributeUnsupported, .notImplemented].contains(error)
    }

    private static func value<T>(_ answer: AnyObject, _ type: AXValueType, _ out: inout T) -> Bool {
        guard CFGetTypeID(answer) == AXValueGetTypeID() else { return false }
        let value = answer as! AXValue
        return AXValueGetType(value) == type && withUnsafeMutablePointer(to: &out) { AXValueGetValue(value, type, $0) }
    }

    private func attribute(_ name: String, of element: Element) throws(AppAskFailure) -> AnyObject? {
        var raw: CFTypeRef?
        return try ask(element) { AXUIElementCopyAttributeValue($0, name as CFString, &raw) } ? raw : nil
    }

    package func value(of element: Element) throws(AppAskFailure) -> AppValue? {
        switch try attribute(kAXValueAttribute, of: element) {
        case let text as String: .text(text)
        case let number as NSNumber: .number(number.doubleValue)
        case let text as NSAttributedString: .text(text.string)
        case let date as Date: .text(date.ISO8601Format())
        default: nil
        }
    }

    package func letters(in element: Element) throws(AppAskFailure) -> Int? {
        (try attribute(kAXNumberOfCharactersAttribute, of: element) as? NSNumber)?.intValue
    }

    package func actions(of element: Element) throws(AppAskFailure) -> [String] {
        var raw: CFArray?
        return try ask(element) { AXUIElementCopyActionNames($0, &raw) } ? raw as? [String] ?? [] : []
    }

    package func list(_ list: AppList, of element: Element, from: Int, limit: Int) throws(AppAskFailure) -> AppElements<Element>? {
        let name = switch list {
        case .windows: kAXWindowsAttribute
        case .children: kAXChildrenAttribute
        case .visibleChildren: kAXVisibleChildrenAttribute
        case .rows: kAXRowsAttribute
        case .visibleRows: kAXVisibleRowsAttribute
        }
        var total: CFIndex = 0, raw: CFArray?
        guard try ask(element, { AXUIElementGetAttributeValueCount($0, name as CFString, &total) }) else { return nil }
        guard from >= 0, limit > 0, from < total else { return AppElements([], total: max(total, 0)) }
        guard try ask(element, { AXUIElementCopyAttributeValues($0, name as CFString, from, limit, &raw) }) else { return AppElements([], total: total) }
        let found = (raw as? [AnyObject] ?? []).filter { CFGetTypeID($0) == AXUIElementGetTypeID() }
        return AppElements(found.map { Element(raw: $0 as! AXUIElement) }, total: total)
    }

    package func link(_ link: AppLink, of element: Element) throws(AppAskFailure) -> Element? {
        let name = switch link {
        case .window: kAXWindowAttribute
        case .parent: kAXParentAttribute
        case .header: kAXHeaderAttribute
        case .focusedWindow: kAXFocusedWindowAttribute
        case .mainWindow: kAXMainWindowAttribute
        }
        guard let found = try attribute(name, of: element), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return Element(raw: found as! AXUIElement)
    }

    /// The same private call as in the helper (StageRealRunner); without it no window is known by its number.
    private static let getWindow = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
        .map { unsafeBitCast($0, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError).self) }

    package func id(of window: Element) throws(AppAskFailure) -> UInt32? {
        guard let getWindow = Self.getWindow else { return nil }
        var id: UInt32 = 0
        return try ask(window) { getWindow($0, &id) } && id != 0 ? id : nil
    }

    package func setManualAccessibility(_ isOn: Bool) throws(AppAskFailure) -> Bool {
        try ask(program) { AXUIElementSetAttributeValue($0, "AXManualAccessibility" as CFString, isOn ? kCFBooleanTrue : kCFBooleanFalse) }
    }
}

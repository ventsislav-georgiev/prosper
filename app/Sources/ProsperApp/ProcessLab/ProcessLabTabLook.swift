import Foundation
import ProcessMemoryCore

/// #3602: what a tab says of itself while it is not on screen. Nothing that was typed into its search is in it: that can be a password, and
/// this stands on the screen, and is spoken, while the person does something else.
struct ProcessLabTabLook: Equatable {
    enum Dot { case searching, done }
    let number: Int
    /// The one the person gave, or "Search 2: 4 bytes". It can always be given another.
    let name: String
    /// "Whole number, 4 bytes. Exactly. 120 results."
    let hint: String
    /// "searching", or how many results.
    let state: String
    /// nil: nothing goes on, and what there is was seen.
    let dot: Dot?
    let isShown: Bool, canClose: Bool, canCancel: Bool
}

extension ProcessLabTab {
    var name: String { given ?? "Search \(number): \(Self.kind(panel.fields, isShort: true))" }

    private static func kind(_ fields: ScanFields, isShort: Bool) -> String {
        if let own = fields.own { return ScanWords.short(.ownType(own)) }
        return isShort && fields.shape.isNumber ? ScanWords.short(.number(fields.type)) : ScanWords.name(fields.shape)
    }

    var state: String {
        if isSearching { return "searching" }
        guard count > 0 else { return "no results" }
        return (count == 1 ? "1 result" : "\(count.formatted(.number.locale(panel.locale))) results") + (isOld ? ", as last seen" : "")
    }

    /// The kind of search by its name only.
    var hint: String {
        let fields = panel.fields, rule = ScanWords.name(fields.rule, shape: fields.shape, isPercent: fields.isPercent)
        return "\(Self.kind(fields, isShort: false)). \(rule). \(state.prefix(1).uppercased() + state.dropFirst())."
    }
}

extension ProcessLabSession {
    /// In the order of the tabs.
    var looks: [ProcessLabTabLook] { tabs.map(look) }

    func look(of tab: ProcessLabTab) -> ProcessLabTabLook {
        ProcessLabTabLook(number: tab.number, name: tab.name, hint: tab.hint, state: tab.state, dot: tab.isSearching ? .searching : tab.isUnseen ? .done : nil,
                          isShown: tab === shown, canClose: tabs.count > 1, canCancel: tab.panel.look(.cancel).isOn)
    }
}

// The name can say what the person looks for.
extension ProcessLabTab: SizesOnly {
    nonisolated var sizes: String {
        guard Thread.isMainThread else { return "number \(number)" }
        return MainActor.assumeIsolated { "number \(number), name of \(name.count) characters, \(count) results" }
    }
}

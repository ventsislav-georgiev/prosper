import Foundation

/// The texts for the names of a program. Only `name` carries something of a stranger, and only as it may be drawn.
public enum ProgramNamesWords {
    public static func name(_ module: ProgramModule) -> String {
        module.name.isEmpty ? "Library without a name" : ImageReadable.shown(module.name)
    }

    public static func group(_ group: ProgramGroup) -> String {
        switch group {
        case .program: "Program"
        case .others: "Others"
        case .system: "System"
        }
    }

    /// In place of the list, or above the last one that is known. Nil when there is nothing to say.
    public static func list(_ state: ProgramListState) -> String? {
        switch state {
        case .notRead: "The libraries of this program were not looked at yet."
        case .known: nil
        case .changing: "The program is loading or unloading a library just now."
        case .unreadable: "The list of libraries cannot be read."
        case .gone: ImageWords.fault(.targetGone)
        }
    }

    /// In the row of a module.
    public static func state(_ state: ProgramNamesState, locale: Locale) -> String {
        switch state {
        case .notLoaded: "Not loaded"
        case .loading(let count): count == 0 ? "Loading\u{2026}" : "Loading\u{2026} \(names(count, locale)) so far"
        case .names(let count, let isAll, let damage):
            names(count, locale) + (isAll ? "" : " so far") + (damage.isEmpty ? "" : ". " + damage.map(ImageWords.damage).joined(separator: " "))
        case .damaged(let fault): ImageWords.fault(fault)
        case .stopped: "Stopped"
        case .letGo: "Not kept, to save memory"
        }
    }

    public static func progress(_ progress: ProgramNamesProgress, locale: Locale) -> String {
        "Loading names\(progress.isClasses ? " of methods" : ""): \(number(progress.done, locale)) of \(number(progress.of, locale))"
    }

    /// Under a field, while the answer may still change; nil when it is the last word.
    public static func looking<Value>(_ answer: ProgramAnswer<Value>, locale: Locale) -> String? {
        if answer.isChanging { return list(.changing) }
        guard answer.loading > 0 else { return nil }
        return "Looking in \(number(answer.loaded, locale)) of \(number(answer.loaded + answer.loading, locale)) libraries"
    }

    private static func names(_ count: Int, _ locale: Locale) -> String { count == 1 ? "1 name" : "\(number(count, locale)) names" }
    private static func number(_ number: Int, _ locale: Locale) -> String { number.formatted(.number.locale(locale)) }
}

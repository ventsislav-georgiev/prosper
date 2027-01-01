import Foundation
import ProcessHelperCore
import Security

/// What asking for an administrator needs of macOS. A test gives its own; the real one is in ReadsRightLive.
struct ReadsRightOutside: Sendable {
    /// Replaces the whole rule of the right.
    var set: @Sendable (_ right: HelperRight, _ rule: [String: Any]) -> OSStatus
    /// nil: there is none, or it cannot be read.
    var get: @Sendable (_ right: HelperRight) -> [String: Any]?
    /// macOS' dialog. Comes back when the person has answered, or never.
    var ask: @Sendable (_ right: HelperRight, _ form: HelperForm, _ prompt: String) -> OSStatus
    var remove: @Sendable (_ right: HelperRight) -> OSStatus
}

/// Our rights by the names macOS has. Both have the one rule. #3662: an action has its own, so that no yes to one is one to the other.
enum HelperRight: String, Sendable, CaseIterable {
    case reads = "eu.illegible.prosper.process.reads"
    case act = "eu.illegible.prosper.process.act"
}

/// #3310: our rights in macOS' authorization database and the question for it. macOS lets every program add a right that is not
/// there yet, so ours may be somebody else's with "always yes": it is set before each question and then read back.
enum ReadsRight {
    /// For the reads; an action's text is HelperPrompt's. #3666: its last sentence stands in the app's panel too, word for word.
    static let prompt = "Prosper wants to read facts of all programs on this Mac, also those of other users and of macOS. These facts include the files that are read and written by programs."

    /// An administrator, asked each time: no yes given for something else counts (shared), none is kept (timeout), and the
    /// helper being root is none (allow-root).
    static var rule: [String: Any] {
        ["class": "user", "group": "admin", "shared": false, "timeout": 0, "allow-root": false, "authenticate-user": true]
    }

    /// What macOS adds to a rule and what opens nothing.
    private static let harmless: Set<String> = ["comment", "created", "modified", "version", "tries", "identifier", "requirement"]

    /// Every other key has to be off: one that is not known here may open the right another way.
    static func isOurs(_ found: [String: Any]) -> Bool {
        guard found["class"] as? String == "user", found["group"] as? String == "admin", found["shared"] as? Bool == false,
              found["timeout"] as? Int == 0, found["allow-root"] as? Bool == false, found["authenticate-user"] as? Bool == true
        else { return false }
        return found.allSatisfy { key, value in rule[key] != nil || harmless.contains(key) || value as? Bool == false }
    }

    /// Takes as long as the person does. `isWanted`: asked last, so that no dialog appears for a question given up by then; nil
    /// is the answer to that.
    static func ask(_ right: HelperRight, _ form: HelperForm, _ prompt: String, _ macOS: ReadsRightOutside, isWanted: () -> Bool) -> HelperSaid? {
        let failure = macOS.set(right, rule)
        guard failure == errAuthorizationSuccess else { return .failed(failure) }
        guard let found = macOS.get(right), isOurs(found) else { return .notOurRule }
        guard isWanted() else { return nil }
        switch macOS.ask(right, form, prompt) {
        case errAuthorizationSuccess: return .yes
        case errAuthorizationCanceled, errAuthorizationDenied: return .no
        case let failure: return .failed(failure)
        }
    }
}

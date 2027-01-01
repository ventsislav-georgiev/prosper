import Foundation
import ProcessMemoryCore
import ProcessMemoryToolCore

/// #3407 (sec-1, L1): whose a window over the question is. The kernel says it for the number of the program; what the program
/// calls itself is never read.
package enum LabWindowOwner: Equatable, Sendable {
    /// Of another user: macOS' own window server, with the pointer and the menu bar.
    case otherUser
    /// A program that macOS keeps in one of `folders`: the Dock, notifications, VoiceOver. Nobody can put one there.
    case macOS
    /// Any other, and one the kernel says nothing about. The name is that of its app or file, cleaned; nil: not told.
    case stranger(String?)

    /// The longest name that leaves our sentence whole in two lines.
    static let longest = 20
    /// The second and third: what macOS draws for a person who needs help to see, above most other windows. The last two: the
    /// on-screen keyboard and the character viewer. Not their folder, where input methods of other makers may run. Nothing else of macOS.
    static let folders = ["/System/Library/CoreServices/", "/System/Library/PrivateFrameworks/AccessibilitySupport.framework/Versions/A/Resources/",
                          "/System/Library/PrivateFrameworks/UniversalAccess.framework/Versions/A/Resources/",
                          "/System/Library/Input Methods/Assistive Control.app/", "/System/Library/Input Methods/CharacterPalette.app/"]

    /// `real`: the path without symbolic links; nil: there is no such file.
    package static func of(_ facts: LabFacts?, me: uid_t = getuid(), real: (String) -> String? = Self.real) -> LabWindowOwner {
        guard let facts else { return .stranger(nil) }
        // All three: a program of the person that only runs with another's rights stays the person's.
        if !facts.users.isEmpty, facts.users.allSatisfy({ $0 != me }) { return .otherUser }
        guard let path = facts.path else { return .stranger(nil) }
        return isInFolders(path) && real(path) == path ? .macOS : .stranger(name(path))
    }

    static func isInFolders(_ path: String) -> Bool {
        guard let folder = folders.first(where: path.hasPrefix) else { return false }
        return path.dropFirst(folder.count).split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
    }

    package static func real(_ path: String) -> String? {
        guard let found = realpath(path, nil) else { return nil }
        defer { free(found) }
        return String(validatingCString: found)
    }

    static func name(_ path: String) -> String? {
        let file = (LabQuestionWindow.bundle(of: path) as NSString).lastPathComponent
        let name = LabText.clean(file.hasSuffix(".app") ? String(file.dropLast(4)) : file, most: longest)
        return name.isEmpty ? nil : name
    }
}

/// What lies over the question at one look.
struct LabCovers: Equatable {
    struct Stranger: Equatable { let pid: pid_t, name: String? }
    /// Where each window is, by its number.
    var places: [Int: NSRect] = [:]
    /// The programs whose windows leave no yes, each once, the one in front first.
    var strangers: [Stranger] = []
}

import Darwin
import ProcessHelperCore

/// #3200: who may talk to the helper: Prosper itself, new enough, and run by the person at the screen.
package enum ProcessHelperClientRule {
    /// The first version that carries the helper (#3322). Raised when a hole in the app is closed, not at each release. An older
    /// Prosper is refused; were this above the release's own number, that release would be refused too.
    package static let lowestVersion = "2.215.0"

    /// macOS compares the versions as numbers. A malformed text would end the helper at every start; a test compiles this one.
    package static let requirement = ProcessHelperSignature.app
        + " and " + atLeast(lowestVersion)

    static func atLeast(_ version: String) -> String { "info[CFBundleShortVersionString] >= \"\(version)\"" }

    /// `caller`: as the kernel says. User 0 is nobody at the screen.
    static func isAtScreen(_ caller: uid_t, _ userAtScreen: uid_t?) -> Bool { caller != 0 && caller == userAtScreen }
}

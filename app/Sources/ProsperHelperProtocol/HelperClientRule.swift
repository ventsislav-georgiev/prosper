import Foundation

/// Who may talk to the root daemon (#3047). In this library, not in the daemon's main.swift, so tests reach it.
public enum HelperClientRule {
    /// The code signature a client must have: Prosper's bundle id and Team, on a Developer ID anchor, so no other local
    /// process can ask root to disable sleep. A self-signed or ad hoc build does not meet it, so the feature is inert
    /// there: it is a release-only path. Foundation throws an Objective-C exception on a malformed string, which ends
    /// the daemon at every start; a test compiles this one.
    public static let requirement =
        "identifier \"eu.illegible.prosper\" and anchor apple generic and "
        + "certificate leaf[subject.OU] = \"V5XV3994L8\""

    /// Call once, before `resume`. The listener then rejects any other peer "before consulting the delegate"
    /// (NSXPCConnection.h), so it is never counted as a client and never holds off the idle exit.
    public static func guardListener(_ listener: NSXPCListener) {
        listener.setConnectionCodeSigningRequirement(requirement)
    }
}

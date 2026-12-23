import AppKit

extension WebInput {
    /// #2849: an agent sent `event` to a page. WebKit sends a key the page did not use through the app again, and local
    /// monitors run in no fixed order, so one that takes keys from any window asks here first and leaves such a key alone.
    package static func isAgents(_ event: NSEvent) -> Bool { WebInputGuards.acting.allObjects.contains { $0.isMine(event) } }
}

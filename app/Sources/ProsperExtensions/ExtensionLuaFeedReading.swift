import Foundation
import ProsperExtensionKit

/// #2731 (#2687 phase 4): what ExtensionHost and the registry ask of the v2 feeds a Lua extension reads
/// (host.feed.* and the feed events). The app's ExtensionLuaFeeds conforms; a host with no feeds returns nil from
/// `ExtensionHostServices.luaFeeds` (the default), and every host.feed call answers `ErrorCode.notGranted`.
/// #2760: public (ExtensionHostServices.luaFeeds names it), so its two requirements are too.
public protocol ExtensionLuaFeedReading: AnyObject, Sendable {
    /// One host.feed call: the JSON answer, or the wire error code Lua gets as `nil, code`.
    func call(extensionID: String, op: String, session: String?) -> (json: String?, error: String?)
    /// The live Lua extensions now (their holders and feed events); each push reaches `deliver` in the hub's order.
    func reconcile(_ entries: [ExtensionLuaFeedEntry],
                   deliver: @escaping @Sendable (_ extensionID: String, _ event: String, _ payloadJSON: String) async -> Void)
}

/// One live Lua extension: its holder and the feed events its manifest subscribes to (was ExtensionLuaFeeds.Entry).
/// #2760: public as a type (ExtensionLuaFeedReading.reconcile names it); its members stay `package`.
public struct ExtensionLuaFeedEntry: Equatable, Sendable {
    package let holder: GrantHolder
    package let events: Set<Event>

    package init(holder: GrantHolder, events: Set<Event>) {
        self.holder = holder
        self.events = events
    }
}

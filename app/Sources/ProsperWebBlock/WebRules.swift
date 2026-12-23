import Foundation
import WebKit

/// #2793: the content rule list of each kind, which stops a page's own requests before they are sent. The filters are the
/// ones #2800 measured. WebKit matches them against its own spelling of an address, so 2130706433 or 0x7f.1 meets the
/// rule as 127.0.0.1. Compiled once per kind, on the first open; a failure is not kept, so the next open tries again.
@MainActor package final class WebRules {
    package typealias Compile = @MainActor (_ folder: URL, _ name: String, _ json: String) async throws -> WKContentRuleList?

    private let folder: URL
    /// WebKit's compiler; the tests hold it or make it fail.
    package var compile: Compile = { folder, name, json in
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try await WKContentRuleListStore(url: folder)?.compileContentRuleList(forIdentifier: name, encodedContentRuleList: json)
    }
    private var lists: [WebBlockKind: WKContentRuleList] = [:]
    private var running: [WebBlockKind: Task<WKContentRuleList?, Never>] = [:]

    package init(storageRoot: URL) {
        folder = storageRoot.appendingPathComponent("web-block/rules", isDirectory: true)
    }

    /// nil when it did not compile: then no page may load.
    package func list(for kind: WebBlockKind) async -> WKContentRuleList? {
        if let list = lists[kind] { return list }
        if let task = running[kind] { return await task.value }
        let task = Task { [compile, folder] in
            try? await compile(folder, "web-block-\(kind.rawValue)", Self.json(for: kind))
        }
        running[kind] = task
        let list = await task.value
        running[kind] = nil
        lists[kind] = list
        return list
    }

    /// Every IP literal, localhost, *.localhost and *.local, with and without a trailing dot.
    private static let thisMacAndNetwork = [
        #"localhost\.?[:/]"#, #"[^/:@]*\.localhost\.?[:/]"#, #"[0-9.]+[:/]"#, #"\["#, #"[^/:@]*\.local\.?[:/]"#,
    ].map { "^[a-z]+://([^/]*@)?" + $0 }
    private static let localHosts = [#"localhost[:/]"#, #"127\.0\.0\.1[:/]"#, #"\[::1\][:/]"#].map { "^[a-z]+://" + $0 }

    package static func json(for kind: WebBlockKind) -> String {
        // No condition on the page's own address: #2800 showed that such a condition lets the page's own redirect through.
        var rules = thisMacAndNetwork.map { rule(["url-filter": $0], "block") }
        if kind == .local {
            // An internet page in a frame of a local one. Frames the page writes itself (about, data, blob) stay.
            rules.append(rule(["url-filter": "^https?://", "resource-type": ["document"], "load-context": ["child-frame"]], "block"))
            rules += localHosts.map { rule(["url-filter": $0], "ignore-previous-rules") }
        }
        // Beacons and link pings, last: nothing after it ignores it.
        rules.append(rule(["url-filter": ".*", "resource-type": ["ping"]], "block"))
        let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""   // "" does not compile: no page loads
    }

    private static func rule(_ trigger: [String: Any], _ action: String) -> [String: Any] {
        ["trigger": trigger, "action": ["type": action]]
    }
}

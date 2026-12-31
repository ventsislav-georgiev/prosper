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

    /// #2921: a folder for each sign-in, by its id. The host names lie there in plain text, so it goes with the sign-in.
    private let signIns: URL

    package init(storageRoot: URL) {
        folder = storageRoot.appendingPathComponent("web-block/rules", isDirectory: true)
        signIns = storageRoot.appendingPathComponent("web-block/sign-ins", isDirectory: true)
        try? FileManager.default.removeItem(at: signIns)   // what a crash left; a list that is in use goes on without its file
    }

    /// The rule list the block of a sign-in has now; both are compiled before the first is used. nil when one did not compile, or
    /// the sign-in ended: then no page may load.
    func list(for hosts: WebHostLists) async -> WKContentRuleList? {
        if let list = hosts.rule { return list }
        guard !hosts.isOver else { return nil }
        let place = signIns.appendingPathComponent(hosts.id, isDirectory: true)
        let until = try? await compile(place, "until-\(hosts.id)", Self.json(for: hosts.names(landed: false)))
        let after = try? await compile(place, "after-\(hosts.id)", Self.json(for: hosts.names(landed: true), cookieless: hosts.cookieless))
        guard !hosts.isOver else {   // it ended meanwhile, and the compiler wrote the file after that
            forgets(hosts)
            return nil
        }
        guard let until, let after else { return nil }
        hosts.rules = (until, after)
        return hosts.rule
    }

    /// The sign-in ended.
    func forgets(_ hosts: WebHostLists) {
        hosts.ends()
        try? FileManager.default.removeItem(at: signIns.appendingPathComponent(hosts.id, isDirectory: true))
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

    package static func json(for kind: WebBlockKind) -> String { text(rules(for: kind)) }

    /// #2921, measured in #2919: everything is blocked, then each host is let through by a rule of its own ("a|b" does not compile). The
    /// slash ends the name, so no longer one passes, and no port and no user part. "Block all" stops the page's own blob: frames
    /// and workers too. The rules of every internet block come last: no host of a list brings an address of this Mac back.
    /// `cookieless`: of `hosts`, those that get no cookie and no socket, which would carry one too.
    static func json(for hosts: Set<String>, cookieless: Set<String> = []) -> String {
        var rules = [rule(["url-filter": ".*"], "block")]
        for host in hosts.sorted() {
            let name = host.replacing(".", with: #"\."#)
            let isCookieless = cookieless.contains(host)
            rules += (isCookieless ? ["^https://\(name)/"] : ["^https://\(name)/", "^wss://\(name)/"]).map { rule(["url-filter": $0], "ignore-previous-rules") }
            if isCookieless { rules.append(rule(["url-filter": "^https://\(name)/"], "block-cookies")) }
        }
        rules.append(rule(["url-filter": "^blob:"], "ignore-previous-rules"))
        return text(rules + Self.rules(for: .internet))
    }

    private static func rules(for kind: WebBlockKind) -> [[String: Any]] {
        // No condition on the page's own address: #2800 showed that such a condition lets the page's own redirect through.
        var rules = thisMacAndNetwork.map { rule(["url-filter": $0], "block") }
        if kind == .local {
            // An internet page in a frame of a local one. Frames the page writes itself (about, data, blob) stay.
            rules.append(rule(["url-filter": "^https?://", "resource-type": ["document"], "load-context": ["child-frame"]], "block"))
            rules += localHosts.map { rule(["url-filter": $0], "ignore-previous-rules") }
        }
        // <a ping>, last: nothing after it ignores it. It does not stop navigator.sendBeacon (measured in #2919), which WebPageScript
        // turns into a plain fetch: that one meets the rules above like every other request.
        rules.append(rule(["url-filter": ".*", "resource-type": ["ping"]], "block"))
        return rules
    }

    private static func text(_ rules: [[String: Any]]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""   // "" does not compile: no page loads
    }

    private static func rule(_ trigger: [String: Any], _ action: String) -> [String: Any] {
        ["trigger": trigger, "action": ["type": action]]
    }
}

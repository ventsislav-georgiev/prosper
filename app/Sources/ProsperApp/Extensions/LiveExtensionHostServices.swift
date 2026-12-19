import ProsperExtensions
import ProsperEngineKernel
import ProsperSnippets
import ProsperClipboard
import ProsperLauncher
import AppKit
import ProsperDCH
import ApplicationServices
import CryptoKit
import Foundation
import ProsperHelperProtocol
import SystemConfiguration
import UniformTypeIdentifiers
import UserNotifications
import os
import ProsperCore

/// Production implementation of `ExtensionHostServices`, bridging the extension
/// host API to Prosper's native subsystems (system pasteboard, clipboard store,
/// MLX via CoreBridge, shell, notifications, per-extension prefs).
///
/// `@unchecked Sendable`: the only mutable shared state is `UserDefaults`
/// (thread-safe); all AppKit/MainActor access is funnelled through `mainSync`.
final class LiveExtensionHostServices: ExtensionHostServices, @unchecked Sendable {

    static let shared = LiveExtensionHostServices()
    private let defaults: UserDefaults

    /// `defaults`: rows pass a scratch suite (#1542); the app uses `Preferences.defaults`.
    init(defaults: UserDefaults = Preferences.defaults) { self.defaults = defaults }

    /// Presents a host-rendered window for `host.window.open`. Injected by
    /// `AppDelegate` once the extension registry exists (the presenter wires the
    /// window's controls back into the registry for transform/action dispatch).
    /// nil before wiring / in headless runs — `openWindow` then no-ops.
    var windowPresenter: (@MainActor (_ extensionID: String, _ node: ExtensionViewNode) -> Void)?

    /// Dismisses the open host-rendered window for `host.window.close`. Injected by
    /// `AppDelegate`; nil before wiring / in headless runs (`closeWindow` no-ops).
    var windowCloser: (@MainActor () -> Void)?

    /// #870 `host.config`. Injected by `AppDelegate`; nil before wiring and in headless runs, when
    /// every call answers "not available".
    var managedConfig: ManagedConfigProvider?

    // MARK: Clipboard (live system pasteboard + native history store)

    func clipboardRead() -> String? {
        mainSync { Pasteboard.general.string(forType: .string) }
    }

    func clipboardWrite(_ text: String) {
        mainSync {
            let pb = Pasteboard.general
            // A host-originated write must not re-fire `clipboard.changed` — that is
            // the write-back loop a handler which edits the clipboard would spin
            // forever (clean-URL, paste-as-plain-text, …).
            ClipboardMonitor.shared.suppressNextChange()
            pb.clearContents()
            // write("") is a CLEAR: `clearContents()` alone leaves the pasteboard
            // empty, while `setString("")` would leave an empty-string item on it.
            if !text.isEmpty { pb.setString(text, forType: .string) }
        }
    }

    func clipboardHistory(limit: Int) -> [String] {
        mainSync {
            ClipboardStore.shared.items
                .filter { $0.kind.isTextual }
                .prefix(max(0, limit))
                .map { $0.preview }
        }
    }

    // MARK: Local LLM (async; queued onto MLX through CoreBridge)

    func llmComplete(_ prompt: String) async -> String {
        await withCheckedContinuation { cont in
            Task { @MainActor in
                CoreBridge.generate(prompt: prompt, system: nil) { cont.resume(returning: $0 ?? "") }
            }
        }
    }

    /// Translate, returning a JSON object string the Lua `host.llm.translate`
    /// wrapper decodes into a table: `{ status, primary, detected, candidates =
    /// [{ text, label, note }] }`. Staged: the first call starts the pipeline
    /// and returns the current milestone immediately (status "loading" /
    /// "translating"); the runner re-invokes the handler on each
    /// `CoreBridge.translateProgress` notification until status is "done".
    /// Empty string on failure (the Lua wrapper maps that to nil).
    func llmTranslate(_ text: String, target: String, source: String?) async -> String {
        let snap = await MainActor.run {
            CoreBridge.translateStaged(text, target: target, source: source)
        }
        var obj: [String: Any] = [
            "status": snap.status,
            "primary": snap.result?.primary ?? "",
            "detected": snap.result?.detectedLanguage ?? "",
        ]
        obj["candidates"] = (snap.result?.candidates ?? []).map { c -> [String: String] in
            var item = ["text": c.text]
            if let l = c.label { item["label"] = l }
            if let e = c.explanation { item["note"] = e }
            return item
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return json
    }

    /// QuickChat, returning a JSON object string the Lua `host.llm.chat` wrapper
    /// decodes into `{ status, text }`. Staged like translate: the first call
    /// starts generation and returns the current milestone immediately (status
    /// "loading" / "generating"); the runner re-invokes the handler on each
    /// `CoreBridge.chatProgress` notification until status is "done".
    /// Empty string on failure (the Lua wrapper maps that to nil).
    func llmChat(_ prompt: String) async -> String {
        let snap = await MainActor.run { CoreBridge.chatStaged(prompt) }
        let obj: [String: Any] = ["status": snap.status, "text": snap.text]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return json
    }

    // MARK: Shell

    func shellRun(_ command: String) async -> String {
        await shellRunCapped(command).text
    }

    func shellRunCapped(_ command: String) async -> (text: String, truncated: Bool, exit: ShellRunner.Exit?) {
        await ShellRunner.run(command, cap: ShellRunner.hostOutputCap)
    }

    // MARK: Process control — the shared guard seam (see KillProcessSupport)

    func processKillRefusal(pid: Int32) -> String? {
        KillProcessSupport.refusal(pid: pid)
    }

    func processKill(pid: Int32, force: Bool) -> String? {
        KillProcessSupport.kill(pid: pid, force: force)
    }

    // MARK: Outbound HTTP (trusted-extension capability)

    /// Perform an http/https request. Restricted to those two schemes, time-boxed,
    /// and response-size capped (5 MB) so a sandboxed extension cannot stream
    /// unbounded data into the VM. Returns nil on bad scheme / transport error.
    func httpRequest(method: String, url: String, headers: [String: String],
                     body: String?, timeout: TimeInterval) async -> HTTPResponse? {
        guard let u = URL(string: url),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }

        var req = URLRequest(url: u)
        req.httpMethod = method.uppercased()
        req.timeoutInterval = timeout > 0 ? min(timeout, 30) : 15
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body, !body.isEmpty { req.httpBody = body.data(using: .utf8) }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = req.timeoutInterval
        config.timeoutIntervalForResource = req.timeoutInterval
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let maxBytes = 5 * 1024 * 1024
        do {
            let (data, response) = try await session.data(for: req)
            let capped = data.count > maxBytes ? data.prefix(maxBytes) : data[...]
            let http = response as? HTTPURLResponse
            var headerMap: [String: String] = [:]
            if let fields = http?.allHeaderFields {
                for (k, v) in fields { headerMap[String(describing: k)] = String(describing: v) }
            }
            return HTTPResponse(
                status: http?.statusCode ?? 0,
                body: String(data: Data(capped), encoding: .utf8) ?? "",
                headers: headerMap
            )
        } catch {
            return nil
        }
    }

    // MARK: Window management (Accessibility — same permission as autocomplete)

    func focusedWindowFrame() -> WindowFrame? {
        mainSync {
            guard let win = Self.focusedWindowElement(),
                  let pos = Self.axValue(win, kAXPositionAttribute, .cgPoint, CGPoint.self),
                  let size = Self.axValue(win, kAXSizeAttribute, .cgSize, CGSize.self)
            else { return nil }
            let winRect = CGRect(origin: pos, size: size)
            let visible = Self.visibleFrameAX(for: winRect)
            return WindowFrame(
                x: Double(winRect.origin.x), y: Double(winRect.origin.y),
                w: Double(winRect.width), h: Double(winRect.height),
                visibleX: Double(visible.origin.x), visibleY: Double(visible.origin.y),
                visibleW: Double(visible.width), visibleH: Double(visible.height))
        }
    }

    func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool {
        mainSync {
            guard let win = Self.focusedWindowElement() else { return false }
            var pos = CGPoint(x: x, y: y)
            var sz = CGSize(width: width, height: height)
            guard let posVal = AXValueCreate(.cgPoint, &pos),
                  let sizeVal = AXValueCreate(.cgSize, &sz) else { return false }
            // Size, then position, then size again: moving across displays can
            // re-clamp the size, and some apps ignore a resize until placed.
            let s1 = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
            let p1 = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
            _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
            return s1 == .success && p1 == .success
        }
    }

    /// The Accessibility element for the frontmost app's focused window, or nil.
    private static func focusedWindowElement() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let win = ref, CFGetTypeID(win) == AXUIElementGetTypeID()
        else { return nil }
        return (win as! AXUIElement)
    }

    /// Read a CGPoint / CGSize AX attribute generically.
    private static func axValue<T>(_ el: AXUIElement, _ attr: String, _ type: AXValueType, _: T.Type) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXValueGetTypeID()
        else { return nil }
        var out = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { out.deallocate() }
        return AXValueGetValue(v as! AXValue, type, &out.pointee) ? out.pointee : nil
    }

    /// Visible frame (Dock/menu-bar excluded) of the screen the window sits on,
    /// in the AX top-left global space. Picks the screen containing the window
    /// centre, else the largest overlap, else main.
    private static func visibleFrameAX(for winRectAX: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        func toAX(_ r: CGRect) -> CGRect {
            CGRect(x: r.origin.x, y: primaryHeight - r.origin.y - r.height,
                   width: r.width, height: r.height)
        }
        let center = CGPoint(x: winRectAX.midX, y: winRectAX.midY)
        var best: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let fAX = toAX(screen.frame)
            if fAX.contains(center) { best = screen; break }
            let inter = fAX.intersection(winRectAX)
            let area = inter.width * inter.height
            if area > bestArea { bestArea = area; best = screen }
        }
        guard let chosen = best ?? NSScreen.main ?? NSScreen.screens.first else { return winRectAX }
        return toAX(chosen.visibleFrame)
    }

    // MARK: Wall-clock

    func currentEpochSeconds() -> Double { Date().timeIntervalSince1970 }

    // MARK: Per-extension prefs (namespaced in UserDefaults)

    func prefGet(extensionID: String, key: String) -> String? {
        defaults.string(forKey: Self.prefKey(extensionID, key))
    }

    func prefSet(extensionID: String, key: String, value: String) {
        defaults.set(value, forKey: Self.prefKey(extensionID, key))
    }

    /// #1542: "ext.<id>.<key>" with each "." of the key written as "%2E". The key part then has no dot, so the id
    /// is everything before the last "." and no id can name another id's key, though ids hold dots (com.prosper
    /// vs com.prosper.x: before, ("com.prosper", "x.k") and ("com.prosper.x", "k") were one default). A key
    /// with no dot keeps its old name byte for byte, so the native stores that read "ext.<id>.items" etc. agree.
    // shortcut: a key holding a literal "%2E" names the same pref as its dotted form, only ever within one id.
    static func prefKey(_ id: String, _ key: String) -> String {
        "ext.\(id).\(key.replacingOccurrences(of: ".", with: "%2E"))"
    }

    /// #1542: a dotted key saved before the change ("ext.<id>.a.b") is copied to its new name for each loaded id,
    /// unless that old name is now a loaded id's own key (id "<id>.a", key "b"): then it stays that id's alone.
    /// Copies only where the new name is unset and removes nothing, so a second run changes nothing.
    /// shortcut: with ids A and A.x both loaded, an old "ext.A.x.y.k" is copied to both (it was both of theirs
    /// before the change and nothing tells the owner); A.x's later writes go to its new name, which A cannot reach.
    /// #1596: runs once per defaults domain (marker below, outside "ext."): a later run would hand a not-loaded
    /// A.x's keys (uninstalled with prefs kept, or refused), even its undotted post-update writes, to A.
    static func migrateDottedPrefKeys(ids: [String], in defaults: UserDefaults) {
        guard !defaults.bool(forKey: dottedPrefsMigratedKey) else { return }
        let known = Set(ids)
        let old = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("ext.") }
        for id in known {
            let head = "ext.\(id)."
            for (name, value) in old where name.hasPrefix(head) {
                let key = String(name.dropFirst(head.count))
                guard let dot = key.lastIndex(of: "."), !known.contains("\(id).\(key[..<dot])") else { continue }
                let new = prefKey(id, key)
                if defaults.object(forKey: new) == nil { defaults.set(value, forKey: new) }
            }
        }
        // An empty scan (no extension found) migrated nothing, so it does not use up the one run.
        if !known.isEmpty { defaults.set(true, forKey: dottedPrefsMigratedKey) }
    }

    static let dottedPrefsMigratedKey = "prosper.extPrefsDottedMigrated"

    // MARK: Privacy grants (read-only check for host.perms.has)

    func permissionGranted(_ name: String) -> Bool {
        PermissionsManager.isGranted(name)
    }

    // MARK: Filesystem (read-only directory listing)

    func listDirectories(_ path: String) -> [String] {
        let expanded = (path as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return [] }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: expanded),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { url -> String? in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { return nil }
            return url.lastPathComponent
        }.sorted()
    }

    // MARK: App launcher (ranked AppIndex search)

    /// Ranked application matches for `query`, encoded as a JSON array string
    /// `[{name, path}]`. Mirrors the native launcher's `o ` search so the `open`
    /// system extension produces the same results. `AppIndex` is MainActor-bound.
    func appsSearch(_ query: String) -> String {
        let entries = mainSync { AppIndex.shared.search(query) }
        let arr = entries.map { ["name": $0.name, "path": $0.url.path] }
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let json = String(data: data, encoding: .utf8) else { return "[]" }
        return json
    }

    // MARK: Snippets (native store + placeholder engine)

    func snippetsAll() -> String {
        Self.jsonString(Self.snippetRows(SnippetStore.all(), phone: PhoneSnippetStore.live.sets())) ?? "[]"
    }

    /// The Mac rows. #842: `arguments` = inserting it asks for {argument} values (the
    /// palette offers the fill-in); the phone rows use the same formula.
    static func snippetRows(_ all: [SnippetHit],
                            phone: [(device: String, set: PhoneSnippetStore.DeviceSet)]) -> [[String: Any]] {
        let lookup = SnippetExpander.snippetLookup(all, phone)
        return all.map { hit in
            snippetDict(hit).merging(
                ["arguments": SnippetExpander.asksForArguments(hit, snippetByKeyword: lookup)]) { $1 }
        }
    }

    func snippetGet(name: String) -> String? {
        guard let hit = SnippetStore.byName(name),
              let data = try? JSONSerialization.data(withJSONObject: Self.snippetDict(hit)),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    func snippetSave(json: String) {
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let name = (obj["name"] as? String) ?? ""
        let text = (obj["text"] as? String) ?? ""
        guard !name.isEmpty, !text.isEmpty else { return }
        SnippetStore.save(SnippetHit(
            name: name,
            keyword: (obj["keyword"] as? String) ?? "",
            text: text,
            collection: (obj["collection"] as? String) ?? "",
            description: (obj["description"] as? String) ?? "",
            autoExpand: (obj["autoExpand"] as? Bool) ?? true,
            richText: (obj["richText"] as? Bool) ?? false))
    }

    func snippetRemove(name: String) {
        SnippetStore.remove(name: name)
    }

    func snippetExpand(keyword: String, argsJSON: String?) -> String {
        // #731: a phone snippet comes by its namespaced id (host.snippets.phone()).
        guard let hit = keyword.hasPrefix(PhoneSnippetStore.idPrefix) ? PhoneSnippetStore.live.hit(id: keyword)
                : SnippetStore.all().first(where: { $0.keyword == keyword || $0.name == keyword })
        else { return "" }
        var args: [String: String] = [:]
        if let argsJSON, let data = argsJSON.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (k, v) in obj { args[k] = String(describing: v) }
        }
        let isRich = hit.richText
        // For rich snippets, resolve against the decoded plain projection (the
        // palette inserts plain text); for plain snippets, the body is the template.
        let template = isRich ? RichSnippet.plainText(rtf: hit.text) : hit.text
        return mainSync {
            let clip = Pasteboard.general.string(forType: .string)
            let history: [String] = ClipboardStore.shared.items
                .filter { $0.kind.isTextual }
                .compactMap { ClipboardStore.shared.text(for: $0) ?? $0.preview }
            let snippets = SnippetStore.all(), phone = PhoneSnippetStore.live.sets()
            var customs: [String: String] = [:]
            if let registry = CommandRouter.registry {
                for token in PlaceholderEngine.customTokens(in: template) {
                    if let value = registry.resolvePlaceholder(name: token.name, raw: token.raw) {
                        customs[token.raw] = value
                    }
                }
            }
            var ctx = PlaceholderContext()
            ctx.clipboard = { clip }
            ctx.clipboardHistory = { n in (n >= 0 && n < history.count) ? history[n] : nil }
            ctx.arguments = args
            ctx.snippetByKeyword = { key in
                snippets.first { $0.keyword == key || $0.name == key }?.text ?? PhoneSnippetStore.text(forKey: key, in: phone)
            }
            ctx.custom = { _, raw in customs[raw] }
            return PlaceholderEngine.render(template, ctx).text
        }
    }

    /// #731: the phones' read-only sets, newest first, for the palette and Settings:
    /// [{device_id, device, count, updated, snippets: [{id, name, keyword, text, group}]}].
    func snippetsPhone() -> String {
        Self.jsonString(Self.phoneRows(PhoneSnippetStore.live.sets(), mac: SnippetStore.all())) ?? "[]"
    }

    static func phoneRows(_ sets: [(device: String, set: PhoneSnippetStore.DeviceSet)],
                          mac: [SnippetHit]) -> [[String: Any]] {
        let lookup = SnippetExpander.snippetLookup(mac, sets)
        return sets.map { device, set in
            [
                "device_id": device, "device": set.label, "count": set.snippets.count,
                "updated": Date(timeIntervalSince1970: set.updated).formatted(date: .abbreviated, time: .shortened),
                "snippets": set.snippets.map {
                    ["id": PhoneSnippetStore.id(device: device, name: $0.name), "name": $0.name,
                     "keyword": $0.keyword ?? "", "text": $0.text, "group": $0.group ?? "",
                     "arguments": SnippetExpander.asksForArguments(SnippetHit(name: $0.name, text: $0.text),
                                                                   snippetByKeyword: lookup)]
                },
            ] as [String: Any]
        }
    }

    func snippetRemovePhone(deviceID: String) {
        PhoneSnippetStore.live.remove(deviceID: deviceID)
    }

    /// #732: the macOS Text Replacements, read-only, by phrase: [{id, name, keyword, text}]
    /// (name = text = the phrase, keyword = the shortcut). None while the toggle is off.
    func snippetsTextReplacements() -> String {
        Self.jsonString(TextReplacements.items().sorted { $0.value < $1.value }.map {
            ["id": TextReplacements.id($0.key), "name": $0.value, "keyword": $0.key, "text": $0.value]
        }) ?? "[]"
    }

    // MARK: Snippet settings surface (Tier-B management page)

    func snippetConfig() -> String {
        Self.jsonString([
            "enabled": Preferences.snippetsEnabled,
            "autoExpand": Preferences.snippetsAutoExpand,
            "wordBoundary": Preferences.snippetsExpandOnWordBoundary,
            "restoreClipboard": Preferences.snippetsRestoreClipboard,
            "textReplacements": Preferences.snippetsTextReplacements,
        ]) ?? "{}"
    }

    func snippetSetConfig(json: String) {
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let v = obj["enabled"] as? Bool { Preferences.snippetsEnabled = v }
        if let v = obj["autoExpand"] as? Bool { Preferences.snippetsAutoExpand = v }
        if let v = obj["wordBoundary"] as? Bool { Preferences.snippetsExpandOnWordBoundary = v }
        if let v = obj["restoreClipboard"] as? Bool { Preferences.snippetsRestoreClipboard = v }
        if let v = obj["textReplacements"] as? Bool { Preferences.snippetsTextReplacements = v }
        if let cb = snippetConfigChanged { Task { @MainActor in cb() } }
    }

    func snippetCollections() -> String {
        let arr = SnippetStore.allCollections().map {
            ["name": $0.name, "prefix": $0.prefix, "suffix": $0.suffix]
        }
        return Self.jsonString(arr) ?? "[]"
    }

    func snippetSetCollections(json: String) {
        // An empty list may arrive JSON-encoded as `{}` (Lua); treat any non-array
        // as "no collections" so deleting the last one persists.
        let arr = Self.jsonArray(json) ?? []
        SnippetStore.replaceCollections(arr.compactMap { e in
            guard let name = (e["name"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !name.isEmpty else { return nil }
            return SnippetCollection(name: name,
                                     prefix: (e["prefix"] as? String) ?? "",
                                     suffix: (e["suffix"] as? String) ?? "")
        })
    }

    func snippetIgnored() -> String {
        Self.jsonString(Preferences.snippetsIgnoredBundleIds.sorted()) ?? "[]"
    }

    func snippetSetIgnored(json: String) {
        let raw = (json.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String]) ?? []
        Preferences.snippetsIgnoredBundleIds = Set(
            raw.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    func snippetImportFile() -> String {
        mainSync {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.json]
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url,
                  let json = try? BoundedFileRead.text(url, maxBytes: BoundedFileRead.snippetImportMaxBytes) else { return "" }
            _ = SnippetStore.importJSON(json)
            return "Imported"
        }
    }

    // MARK: Quicklinks (native QuicklinkStore)

    func quicklinksAll() -> String {
        Self.jsonString(QuicklinkStore.all().map {
            ["name": $0.name, "target": $0.target, "description": $0.description]
        }) ?? "[]"
    }

    func quicklinkSave(json: String) {
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        QuicklinkStore.save(name: (obj["name"] as? String) ?? "",
                            target: (obj["target"] as? String) ?? "",
                            description: (obj["description"] as? String) ?? "")
    }

    private static func jsonString(_ obj: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    private static func jsonArray(_ json: String) -> [[String: Any]]? {
        guard let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    private static func snippetDict(_ hit: SnippetHit) -> [String: Any] {
        [
            "name": hit.name,
            "keyword": hit.keyword,
            "text": hit.text,
            "collection": hit.collection,
            "description": hit.description,
            "autoExpand": hit.autoExpand,
            "richText": hit.richText,
        ]
    }


    // MARK: File finder (Spotlight via FileSearchEngine / NSMetadataQuery)

    /// Ranked file/folder matches for the `host.files.search{…}` options object,
    /// encoded as the JSON array string the Lua wrapper decodes. The Spotlight
    /// gather runs on the main actor (run-loop driven); the extension worker awaits
    /// it off-main via the host bridge. Powers the `files` system extension.
    func filesSearch(_ optsJSON: String) async -> String {
        await FileSearchEngine.searchJSON(.decode(json: optsJSON))
    }

    /// Runs a built-in file action (`host.files.act`) on the main actor and records
    /// the engagement for frecency ranking. Unknown ids / non-engagements are
    /// no-ops at the relevant layer.
    func filesAct(id: String, path: String) {
        mainSync { FileActionDispatcher.live.run(id: id, path: path) }
    }

    // MARK: Host-rendered windows (host.window.open)

    /// Decode the declarative node and hand it to the injected presenter on the
    /// main thread. Bad JSON / no presenter → silently ignored.
    func openWindow(extensionID: String, nodeJSON: String) {
        guard let node = try? ExtensionViewNode.decode(json: nodeJSON) else { return }
        mainSync {
            self.windowPresenter?(extensionID, node)
        }
    }

    func closeWindow() {
        mainSync { self.windowCloser?() }
    }

    // MARK: Extension panels (#2619 host.panel.*)

    /// The panels host.panel.* drives. Injected by `AppDelegate`; nil before wiring / in headless runs, when open and
    /// update answer "not available" and close does nothing.
    var panels: ExtensionPanels?

    func panelOpen(extensionID: String, viewID: String, nodeJSON: String, activate: Bool) -> String? {
        mainSync { () -> String? in
            guard let panels = self.panels else { return ExtensionHost.panelsUnavailable }
            return panels.open(extensionID: extensionID, viewID: viewID, nodeJSON: nodeJSON, activate: activate)
        }
    }

    func panelUpdate(extensionID: String, viewID: String, nodeJSON: String) -> String? {
        mainSync { () -> String? in
            guard let panels = self.panels else { return ExtensionHost.panelsUnavailable }
            return panels.update(extensionID: extensionID, viewID: viewID, nodeJSON: nodeJSON)
        }
    }

    func panelClose(extensionID: String, viewID: String) {
        mainSync { self.panels?.close(extensionID: extensionID, viewID: viewID) }
    }

    /// Opens the Prosper Settings window at an extension's pane. `selection` is the
    /// sidebar id ("ext:<extID>|<sectionID>") the window restores on open. Injected
    /// by `AppDelegate`; nil before wiring / in headless runs (`openSettings` no-ops).
    var settingsOpener: (@MainActor (_ selection: String) -> Void)?

    /// Fired after snippet settings change so the app can reconcile the keystroke
    /// tap — snippet auto-expansion needs the tap up even when inline autocomplete
    /// is off (see `AppDelegate.reconcileKeyTap`).
    var snippetConfigChanged: (@MainActor () -> Void)?

    func openSettings(extensionID: String, sectionID: String?, anchor: String?) {
        mainSync {
            // nil sectionID → the extension's first sidebar section. Resolve it (an
            // "ext:<id>|" with an empty section is not a real sidebar id and would
            // just bounce the window to General). No pane for this extension → no-op
            // rather than open Settings somewhere unrelated.
            let sid = sectionID ?? SettingsHooks.shared.extensionRegistry?
                .settingsSections(placement: "sidebar")
                .first { $0.record.id == extensionID }?.section.id
            guard let sid, !sid.isEmpty else { return }
            let pane = "ext:\(extensionID)|\(sid)"
            // Post BEFORE the window opens: the router holds the request until the
            // pane mounts, so this works whether Settings is already up or not.
            if let anchor, !anchor.isEmpty {
                SettingsFocusRouter.shared.request(SettingsAnchor(pane: pane, section: anchor))
            }
            self.settingsOpener?(pane)
        }
    }

    // MARK: Durable timers (host.timer → TimerScheduler)

    func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String) {
        TimerScheduler.shared.schedule(extID: extensionID, id: id, every: every,
                                       seconds: seconds, handler: handler)
    }

    func timerCancel(extensionID: String, id: String) {
        TimerScheduler.shared.cancel(extID: extensionID, id: id)
    }

    // #1550: the take forms (see ExtensionHostServices): the owner is recorded with the take, the undo checks it.
    func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String, owner: Int) {
        TimerScheduler.shared.schedule(extID: extensionID, id: id, every: every, seconds: seconds, handler: handler, owner: owner)
    }

    func timerCancel(extensionID: String, id: String, owner: Int) {
        TimerScheduler.shared.cancel(extID: extensionID, id: id, owner: owner)
    }

    // MARK: Logging + environment

    private static let extLog = Logger(subsystem: "com.prosper.app", category: "extension")

    func log(level: String, message: String) {
        switch level {
        case "error": Self.extLog.error("\(message, privacy: .public)")
        case "warn":  Self.extLog.warning("\(message, privacy: .public)")
        default:      Self.extLog.info("\(message, privacy: .public)")
        }
    }

    func envGet(_ name: String) -> String? { ProcessInfo.processInfo.environment[name] }

    // MARK: Power / caffeinate (host.caffeinate → IOKit + privileged pmset)

    func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool) {
        ExtensionResources.shared.setAssertion(extID: extensionID, kind: kind, on: on)
    }

    func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool, owner: Int) {
        ExtensionResources.shared.setAssertion(extID: extensionID, kind: kind, on: on, owner: owner)
    }

    /// #1550: runs on LidSleepHelper's serial chain like the plain form, so the owner check and the apply are not
    /// split by another apply. An undo whose owner no longer holds the flag sends no XPC: the live take keeps it.
    func caffeinateSetDisableLidSleep(extensionID: String, on: Bool, owner: Int) async {
        if !on, !ExtensionResources.shared.ownsLidSleepDisabled(extID: extensionID, owner: owner) { return }
        let ok = await LidSleepHelper.applyExtensionOverride(on)
        if ok || !on { ExtensionResources.shared.setLidSleepDisabled(extID: extensionID, on: on && ok, owner: owner) }
    }

    /// `pmset -a disablesleep` overrides lid-close sleep, and that needs root. We
    /// route it through the privileged `ProsperHelper` daemon (installed lazily
    /// via SMAppService on first use) — NO sudoers entry, works out of the box.
    /// Tracked in ExtensionResources so it is reset on disable/quit; the daemon
    /// also resets it if the app crashes (the XPC connection drops). Only records
    /// the override as held when the helper confirms it actually applied.
    func caffeinateSetDisableLidSleep(extensionID: String, on: Bool) async {
        let ok = await LidSleepHelper.applyExtensionOverride(on)
        if ok || !on {
            // On failure to turn ON, don't claim we hold it. Turning OFF always
            // clears our bookkeeping regardless (best-effort release).
            ExtensionResources.shared.setLidSleepDisabled(extID: extensionID, on: on && ok)
        }
    }

    /// Arm/disarm the daemon's remote-wake poll. The host owns the sensitive bits:
    /// the poll URL is built here from the worker base + a wake id DERIVED from the
    /// device id (`SHA256(deviceID ‖ ":wake")`, never the raw device key/id on the
    /// wire) so the extension can't redirect the root poll. The extension supplies
    /// only the cadence + battery floor; `enabled == false` disarms.
    func caffeinateSetRemoteWake(extensionID: String, enabled: Bool, deviceID: String, intervalAC: Double, intervalBatt: Double, batteryFloor: Int) async {
        // Remote-wake REQUIRES a signed-in account: the poll URL's acctTag is derived
        // from the session email, and only an authenticated session can POST a matching
        // wake. With no account the daemon would poll a URL nothing can ever trigger —
        // pure battery waste. Force-disable here so enabling while signed out can't arm
        // it (complements the disarm-on-signOut: this also covers the steady-state
        // signed-out case and any future re-apply path, e.g. on_launch).
        // Load creds on the main actor: this runs from a detached serial executor
        // (LidSleepHelper.enqueueApply), and decrypting supporter.dat needs the
        // iCloud-synced keychain key, which the UI reads reliably on main but a
        // background context can momentarily fail to fetch → load() nil → falsely
        // "signed out" → metaURL never written → no wakeId in the handshake → no
        // badge. Main-actor hop makes the gate match what the UI already sees.
        let loaded = await MainActor.run { SupporterStore.load() }
        let signedIn = !(loaded?.email ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        os_log("remoteWake.apply enabled=%{public}d loadedNil=%{public}d emailEmpty=%{public}d signedIn=%{public}d device=%{public}@",
               log: .default, type: .info,
               enabled ? 1 : 0, loaded == nil ? 1 : 0,
               (loaded?.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) ? 1 : 0,
               signedIn ? 1 : 0, deviceID)
        // GUARD: user wants remote-wake ON but the keychain wasn't readable this
        // instant (loaded == nil — common right after launch/wake; a background context
        // can momentarily fail to fetch the iCloud-synced key). Do NOT read that as
        // "signed out" and disarm: writing enabled=false below would clobber the daemon's
        // root config (which otherwise persists dark-wake across restarts) AND clear
        // lastWakeConfig/metaURL, silently killing remote-wake while the checkbox still
        // shows on — the "woke once, then never again" bug, triggered by the on_launch
        // re-apply. Leave the daemon exactly as-is and bail. A REAL sign-out reads
        // loaded != nil with an empty email (disarmed below), and signOut() disarms
        // explicitly — so this only skips the ambiguous transient. Self-heals on the
        // next launch/wake re-apply once the keychain is readable.
        if enabled && loaded == nil {
            os_log("remoteWake.apply DEFERRED: keychain unreadable while enabling — daemon left armed, no disarm",
                   log: .default, type: .info)
            return
        }
        let cfg = RemoteWakeConfig(
            enabled: enabled && signedIn,
            pollURL: Self.wakePollURL(deviceTag: deviceID, email: loaded?.email ?? ""),
            intervalAC: intervalAC,
            intervalBatt: intervalBatt,
            batteryFloor: batteryFloor,
            trace: TraceLog.on)
        // Remember the last enabled config so the About "Verbose log" toggle can
        // re-push it (with the new trace bit) to a running daemon without the user
        // re-toggling remote-wake. Non-secret: pollURL carries only the derived tag.
        if cfg.enabled {
            Preferences.defaults.set(cfg.jsonString(), forKey: Self.lastWakeConfigKey)
        } else {
            Preferences.defaults.removeObject(forKey: Self.lastWakeConfigKey)
        }
        // Remember the meta URL whenever signed in (the device has a meta row on the
        // server whether enabled or not) so `signOut` can DELETE it even though it lacks
        // the device tag to rebuild the URL. Set synchronously, before the report task,
        // so signOut can't read a half-written key.
        //
        // ORDER MATTERS: write the meta URL + fire the server report BEFORE poking the
        // daemon. The daemon call is a privileged XPC round-trip that can stall (idle-
        // exited / relaunching daemon) — if the meta write sat behind it, a slow daemon
        // would leave `currentWakeId` nil, so the dch handshake omits the wakeId and the
        // paired phone never shows the wake badge. The phone-facing identity must not
        // depend on the daemon being reachable this instant.
        if signedIn {
            Preferences.defaults.set(cfg.pollURL + "/meta", forKey: Self.wakeMetaURLKey)
            os_log("remoteWake.apply wrote metaURL=%{public}@", log: .default, type: .info, cfg.pollURL + "/meta")
        } else {
            Preferences.defaults.removeObject(forKey: Self.wakeMetaURLKey)
            os_log("remoteWake.apply cleared metaURL (signed out)", log: .default, type: .info)
        }
        // Report state so a paired device knows whether this Mac can be woken (enabled)
        // and the ETA. Fire off the chain — never block lid/daemon ops on a network call.
        // ponytail: last-write-wins; a fast enable/disable toggle could leave a stale
        //   advertised state. Sequence server-side only if it ever matters — toggles are
        //   human-paced, the window is ~one RTT.
        // Pass the session captured above (main-actor load) — re-loading inside the
        // detached task would hit the same background-keychain flakiness and silently
        // skip the POST, leaving the server with no meta row (phone sees known:false).
        Task.detached { await Self.reportWakeMeta(cfg, session: loaded?.session) }
        // NOT tracked in ExtensionResources / reset on quit — unlike the idle/lid
        // assertions, remote-wake MUST keep running after the app quits or sleeps
        // (that is the whole point). The daemon owns its residency via its config
        // file; turning it off is an explicit user action that sends enabled=false.
        // Last, and time-bounded (ResumeOnce) so a stalled daemon can't wedge the
        // serial apply chain or block a later re-toggle.
        _ = await LidSleepHelper.setRemoteWake(cfg)
    }

    /// UserDefaults key holding the last meta URL (`<pollURL>/meta`) so
    /// `SupporterClient.signOut` can DELETE the server-side wake metadata (it lacks the
    /// device tag to rebuild the URL).
    static let wakeMetaURLKey = "prosper.remoteWake.metaURL"

    /// Last enabled `RemoteWakeConfig` JSON, so the About verbose-log toggle can
    /// re-push it with an updated trace flag. Cleared whenever remote-wake disables.
    static let lastWakeConfigKey = "prosper.remoteWake.lastConfig"

    /// Re-push the current remote-wake config with the latest `TraceLog.on` value, so
    /// flipping verbose logging takes effect on the running daemon immediately. No-op
    /// when remote-wake isn't enabled (nothing to trace, and we never spin the daemon
    /// up just for this). Routed through the order-preserving apply chain.
    static func reapplyRemoteWakeForTrace() {
        guard let json = Preferences.defaults.string(forKey: lastWakeConfigKey) else { return }
        var cfg = RemoteWakeConfig.from(json: json)
        guard cfg.enabled else { return }
        cfg.trace = TraceLog.on
        Preferences.defaults.set(cfg.jsonString(), forKey: lastWakeConfigKey)
        let frozen = cfg  // immutable capture — the async apply closure can't take a `var`
        LidSleepHelper.enqueueApply { _ = await LidSleepHelper.setRemoteWake(frozen) }
    }

    /// The wake id (`<acctTag>-<devTag>`) this Mac polls, or nil if remote-wake was
    /// never configured while signed in. Derived from the stored meta URL
    /// (`<base>/wake/<wakeId>/meta`) so it reflects exactly what the server knows —
    /// the identity handshake hands it to the paired app so it can wake this Mac.
    static var currentWakeId: String? {
        guard let meta = Preferences.defaults.string(forKey: wakeMetaURLKey),
              let url = URL(string: meta) else { return nil }
        let parts = url.pathComponents            // ["/", "wake", "<wakeId>", "meta"]
        guard let i = parts.firstIndex(of: "wake"), i + 1 < parts.count else { return nil }
        let id = parts[i + 1]
        return id.isEmpty ? nil : id
    }

    /// Best-effort, fail-open: POST this device's remote-wake state (enabled + cadence)
    /// to `<pollURL>/meta` on every toggle, so a paired device can tell whether the Mac
    /// is wakeable. Authenticated (the server's ownership gate matches the poll id); a
    /// disable posts `enabled:false` (not a delete) so "off" stays distinct from "never
    /// set up". Removal happens only on signOut.
    private static func reportWakeMeta(_ cfg: RemoteWakeConfig, session: String?) async {
        guard let session, !session.isEmpty,
              let url = URL(string: cfg.pollURL + "/meta") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "enabled": cfg.enabled, "intervalAC": cfg.intervalAC, "intervalBatt": cfg.intervalBatt,
            "batteryFloor": cfg.batteryFloor,
        ])
        _ = try? await URLSession.shared.data(for: req)
    }

    /// `<worker-base>/wake/<acctTag>-<devTag>`. Two halves, two jobs:
    ///
    /// - `acctTag = sha256(email)[:16]` — OWNERSHIP. The server re-derives it from
    ///   the authenticated session on POST and rejects a mismatch, so only the
    ///   owning account can set the flag. Not a secret; it's a namespace tag. If not
    ///   signed in the email is "", giving a tag no real session can match —
    ///   fail-safe: the device can't be woken until an account signs in.
    /// - `devTag` — the user-chosen device handle (a LAN IP, Tailscale IP/MagicDNS,
    ///   or hostname). It's the SAME string the remote app uses to wake AND to
    ///   connect to this Mac. Readable on purpose; POST-auth makes that safe. Falls
    ///   back to the hostname, then an opaque device hash, if none was set.
    ///
    /// The extension supplies only `deviceTag` (+ cadence/floor); the host owns the
    /// worker URL and the ownership tag, so an extension can't redirect the poll or
    /// forge another account.
    /// Ownership namespace tag = sha256(normalized email)[:16 hex]. MUST stay
    /// byte-identical to the server's `acctTag` (wakeId.mjs) or every wake POST 403s
    /// against this device's URL, silently. Normalizes (trim + lowercase) to mirror
    /// the server's normalizeEmail. Pinned by a golden-value test against the JS impl.
    static func wakeAcctTag(_ rawEmail: String) -> String {
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return String(SHA256.hash(data: Data(email.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// `email` is the caller's already-loaded (main-actor) credential — this must
    /// NOT re-load the keychain here: it runs on the detached apply chain, where a
    /// background keychain read can transiently return nil and would silently bake
    /// an empty acctTag into the armed poll URL (un-wakeable device, wrong wakeId
    /// to the phone) even though the caller's signed-in gate just passed.
    private static func wakePollURL(deviceTag: String, email: String) -> String {
        let acctTag = wakeAcctTag(email)
        var dev = normalizeTag(deviceTag)
        if dev.isEmpty { dev = normalizeTag(ProcessInfo.processInfo.hostName) }
        if dev.isEmpty {
            dev = String(SHA256.hash(data: Data("\(SupporterStore.deviceID()):wake".utf8))
                .map { String(format: "%02x", $0) }.joined().prefix(32))
        }
        return ProsperServer.baseURL.appending(path: "/wake/\(acctTag)-\(dev)").absoluteString
    }

    /// Lowercase, strip to URL-safe `[a-z0-9.\-_:]`, cap 63 chars. The remote app
    /// MUST normalize identically or the flag keys won't match (no fuzzy match by
    /// design — the handle is an exact key). ponytail: IPv6 colons survive here but
    /// `URL.appending(path:)` may percent-encode them; IPv4/DNS/hostname (the common
    /// case) pass through untouched. Hash the handle both sides if that ever bites.
    private static func normalizeTag(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-_:")
        let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return String(lower.filter { allowed.contains($0) }.prefix(63))
    }

    func caffeinateLockScreen() {
        // User-space lock (no entitlement): the CGSession menu-extra suspends the
        // session, then the panel is blanked. Blanking must come AFTER the lock —
        // the login window turns the display back on, so the reverse order (what
        // openlid used to do from Lua, racing two independent commands) left a lit
        // screen behind a closed lid. Executed directly, NOT through ShellRunner:
        // that one spawns `zsh -lc` and sources login profiles, hundreds of ms we
        // may not have before the system suspends us on a lid close.
        Task.detached {
            Self.runTool("/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession",
                         ["-suspend"])
            Self.runTool("/usr/bin/pmset", ["displaysleepnow"])
        }
    }

    /// Run a binary to completion, no shell, output discarded.
    private static func runTool(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        p.waitUntilExit()
    }

    func caffeinateStartScreensaver() {
        Task.detached { _ = await ShellRunner.run("/usr/bin/open -a ScreenSaverEngine") }
    }

    func caffeinateSleepNow() { SleepControl.sleepNow() }

    // MARK: Battery / network / screen (read-only)

    func batteryPowerSource() -> String { SystemInfo.powerSource() }
    func batteryPercentage() -> Int { SystemInfo.batteryPercentage() ?? -1 }

    func networkIsReachable() -> Bool { SystemInfo.networkReachable() }

    /// Candidate wake handles for this Mac, best first: Tailscale IPs (100.64/10),
    /// then private LAN IPv4, then the hostname. Tailscale + LAN IPs come free as
    /// interface addresses via `getifaddrs` — no Tailscale CLI / path guessing. JSON
    /// array of `{address, kind}`; the UI labels them and the user can also type any
    /// address by hand.
    func networkAddressesJSON() -> String {
        var ts: [String] = [], lan: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0 {
            var p = ifap
            while let cur = p {
                let f = cur.pointee
                let flags = f.ifa_flags  // UInt32 on Darwin — Int32() cast traps if high bit set
                if let sa = f.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                   (flags & UInt32(IFF_UP)) != 0, (flags & UInt32(IFF_LOOPBACK)) == 0 {
                    var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        let o = ip.split(separator: ".")
                        let isTS = o.count == 4 && o[0] == "100" && (Int(o[1]).map { $0 >= 64 && $0 <= 127 } ?? false)
                        if isTS { ts.append(ip) }
                        else if !ip.hasPrefix("169.254") { lan.append(ip) }  // skip link-local
                    }
                }
                p = f.ifa_next
            }
            freeifaddrs(ifap)
        }
        var out = ts.map { ["address": $0, "kind": "tailscale"] }
        out += lan.map { ["address": $0, "kind": "lan"] }
        let hn = ProcessInfo.processInfo.hostName
        if !hn.isEmpty { out.append(["address": hn, "kind": "hostname"]) }
        return (try? JSONSerialization.data(withJSONObject: out))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    func screenAllJSON() -> String { mainSync { SystemInfo.screensJSON() } }

    func dchSessionsJSON() -> String {
        // 10s = the same window DchSessionServer's keep-awake tick uses, so the
        // Status readout matches exactly what Prosper counts as an active session.
        let arr = DchCommand.sessionsStatus(within: 10).map {
            ["name": $0.name, "alias": $0.alias, "active": $0.active] as [String: Any]
        }
        return (try? JSONSerialization.data(withJSONObject: arr))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    func screenLidClosed() -> Int {
        switch SystemInfo.lidClosed() {
        case .some(true): return 1
        case .some(false): return 0
        case nil: return -1
        }
    }

    func resetResources(extensionID: String) {
        let hadLid = ExtensionResources.shared.releaseAll(extID: extensionID)
        // Route through the SAME serial chain as set_disable_lid_sleep so this
        // teardown release is ordered against the extension's own applies. On a
        // settings-Apply reload (teardown then re-enable) a direct release could
        // otherwise land AFTER the re-enable's set(true) and wedge sleep back on.
        // #1549: always enqueued, so an apply queued before this teardown has landed (and set
        // the flag) when it runs; it releases only if THIS extension held the flag.
        LidSleepHelper.enqueueApply {
            let held = ExtensionResources.shared.holdsLidSleepDisabled(extID: extensionID)
            ExtensionResources.shared.setLidSleepDisabled(extID: extensionID, on: false)
            if hadLid || held { _ = await LidSleepHelper.applyExtensionOverride(false) }
        }
        Task { @MainActor in
            ExtensionMenuBar.shared.removeAll(extensionID: extensionID)
            ExtensionKeyRules.shared.removeRules(extensionID: extensionID)
            // #1242: after the teardown returned (the record is off, or rebuilt by a reset), so the probe sees it.
            EventTapHost.shared.refreshIfDeclares(extensionID: extensionID)
            ExtensionFSWatch.shared.removeAll(extensionID: extensionID)
            ExtensionTakeOwners.shared.removeAll(extensionID)
        }
    }

    // MARK: Host-rendered UI (menubar / dialog / alert) — main-bridged

    func menubarSet(extensionID: String, id: String, json: String) {
        Task { @MainActor in ExtensionMenuBar.shared.set(extensionID: extensionID, id: id, json: json) }
    }

    func menubarRemove(extensionID: String, id: String) {
        Task { @MainActor in ExtensionMenuBar.shared.remove(extensionID: extensionID, id: id) }
    }

    func menubarSet(extensionID: String, id: String, json: String, owner: Int) {
        Task { @MainActor in
            ExtensionTakeOwners.shared.claim(extensionID, "menubar", id, owner: owner)
            ExtensionMenuBar.shared.set(extensionID: extensionID, id: id, json: json)
        }
    }

    func menubarRemove(extensionID: String, id: String, owner: Int) {
        Task { @MainActor in
            guard ExtensionTakeOwners.shared.release(extensionID, "menubar", id, owner: owner) else { return }
            ExtensionMenuBar.shared.remove(extensionID: extensionID, id: id)
        }
    }

    func dialogPrompt(json: String) async -> String? {
        await MainActor.run { ExtensionMenuBar.shared.prompt(json: json) }
    }

    func dialogConfirm(json: String) async -> Bool {
        await MainActor.run { ExtensionMenuBar.shared.confirm(json: json) }
    }

    func alertShow(text: String, seconds: Double) {
        Task { @MainActor in ExtensionMenuBar.shared.alert(text: text, seconds: seconds) }
    }

    /// Runs on the bridge's detached task, never main (A-INFO-13); only the consent sheet hops to main.
    func managedConfigCall(_ op: String, owner: ManagedConfigOwner, json: String) async -> String {
        guard let provider = managedConfig else { return ManagedConfigLua.inert(op, message: "managed config is not available") }
        switch provider.get() {
        case .failure(let why): return ManagedConfigLua.inert(op, message: why.description)
        case .success(let config):
            let out = await ManagedConfigLua.call(op, json: json, owner: owner, config: config)
            if ManagedConfigLua.writes(op) { Task { @MainActor in ManagedConfigRefresh.current?.rescan() } }
            return out
        }
    }

    // MARK: App control / scripting / keyboard

    func appLaunchOrFocus(_ nameOrBundleID: String) {
        Task { @MainActor in AppControl.launchOrFocus(nameOrBundleID) }
    }
    func appFrontmostJSON() -> String { mainSync { AppControl.frontmostJSON() } }
    func appWindowCount(bundleID: String) -> Int { mainSync { AppControl.windowCount(bundleID: bundleID) } }
    func appHide(bundleID: String) { Task { @MainActor in AppControl.hide(bundleID: bundleID) } }
    func runAppleScript(_ source: String) -> String { Scripting.runAppleScript(source) }
    // Menu commands (§B). Both hit the MainActor-isolated `MenuCommandIndex`; the
    // AX walk itself already ran off-main, so this is a cheap array read / index lookup.
    func menusList() -> String { mainSync { MenuCommandIndex.shared.cachedJSON() } }
    func menusPress(_ id: String) -> Bool { mainSync { MenuCommandIndex.shared.press(id: id) } }
    // Carbon TIS must be called on the main thread — these handlers fire on the
    // off-main async event lane (e.g. app.activated → per-app input switching), where
    // TISSelectInputSource silently no-ops. Funnel through mainSync like every other
    // AppKit/system call here.
    func keyboardCurrentSource() -> String { mainSync { KeyboardSource.currentSourceID() } }
    func keyboardLayoutsJSON() -> String { mainSync { KeyboardSource.layoutsJSON() } }
    func keyboardSetSource(_ id: String) -> Bool { mainSync { KeyboardSource.setSource(id) } }

    // Runs a modal NSOpenPanel on the main thread. Safe because callers (settings
    // actions) run off-main, so main isn't already blocked on this lane — calling
    // from a context where main waits on the worker lane would deadlock.
    func chooseApp() -> String {
        mainSync {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.application]
            panel.allowsMultipleSelection = false
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            guard panel.runModal() == .OK, let url = panel.url,
                  let bundle = Bundle(url: url), let id = bundle.bundleIdentifier
            else { return "" }
            // Prefer the user-facing display name; some apps set only one of the two.
            let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            let obj: [String: String] = ["bundleID": id, "name": name]
            guard let data = try? JSONSerialization.data(withJSONObject: obj),
                  let s = String(data: data, encoding: .utf8) else { return "" }
            return s
        }
    }

    func keysSetRules(extensionID: String, json: String) {
        Task { @MainActor in
            ExtensionKeyRules.shared.setRules(extensionID: extensionID, json: json)
            // A (re)install is the one signal the extension's config — and thus its
            // eventtap set — may have changed. Cheap no-op unless it opted in.
            EventTapHost.shared.refreshIfDeclares(extensionID: extensionID)
        }
    }
    func keysSetRules(extensionID: String, json: String, owner: Int) {
        Task { @MainActor in
            ExtensionTakeOwners.shared.claim(extensionID, "keys", "", owner: owner)
            ExtensionKeyRules.shared.setRules(extensionID: extensionID, json: json)
            EventTapHost.shared.refreshIfDeclares(extensionID: extensionID)
        }
    }

    func keysClearRules(extensionID: String, owner: Int) {
        Task { @MainActor in
            guard ExtensionTakeOwners.shared.release(extensionID, "keys", "", owner: owner) else { return }
            ExtensionKeyRules.shared.setRules(extensionID: extensionID, json: "[]")
            EventTapHost.shared.refreshIfDeclares(extensionID: extensionID)
        }
    }
    func keysStroke(_ spec: String) {
        guard let chord = KeyChord(spec: spec) else { return }
        Task { @MainActor in KeyInjector.stroke(chord) }
    }
    func keysSystem(_ name: String) { Task { @MainActor in KeyInjector.system(name) } }

    func urlOpen(_ url: String, bundleID: String?) -> Bool { URLServices.open(url, bundleID: bundleID) }
    func urlDefaultBrowser() -> String { URLServices.defaultBrowserBundleID() }
    func urlSetDefaultBrowser(_ bundleID: String) -> Bool { URLServices.setDefaultBrowser(bundleID) }

    // Fallback web-search providers. The store is @MainActor; funnel through mainSync
    // like the other AppKit/main-actor reads above.
    func fallbackList() -> String { mainSync { FallbackSearchStore.shared.providersJSON() } }
    func fallbackSave(_ json: String) { mainSync { FallbackSearchStore.shared.setProvidersJSON(json) } }
    func fallbackMode() -> Bool { mainSync { FallbackSearchStore.shared.appendMode } }
    func fallbackSetMode(_ on: Bool) { mainSync { FallbackSearchStore.shared.appendMode = on } }
    func fallbackImport() -> Int {
        // The browser-DB read (file copy + SQLite parse, multi-MB) is the heavy part —
        // do it OFF the main thread, then hop to the @MainActor store only for the
        // cheap dedupe-merge. settings_action already runs off-main, so `bundleID`
        // (a LaunchServices read) and the importer run on this lane; never on main.
        let bundleID = URLServices.defaultBrowserBundleID()
        let discovered = BrowserSearchImporter.providers(forDefaultBrowser: bundleID)
        return mainSync { FallbackSearchStore.shared.merge(discovered) }
    }

    func fsExists(_ path: String) -> Bool { FSReads.exists(path) }
    func fsAttributesJSON(_ path: String) -> String { FSReads.attributesJSON(path) }
    func fsRead(_ path: String) -> String? { FSReads.read(path) }
    func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool) {
        Task { @MainActor in
            ExtensionFSWatch.shared.watch(extensionID: extensionID, path: path, handler: handler, hideSecrets: hideSecrets)
        }
    }
    func fsUnwatch(extensionID: String, path: String) {
        // #983: marked on the caller's lane, so no run of the watch starts once host.fs.unwatch returns.
        let key = ExtensionFSWatch.markUnwatch(extensionID: extensionID, path: path)
        Task { @MainActor in ExtensionFSWatch.shared.finishUnwatch(key: key) }
    }

    func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool, owner: Int) {
        Task { @MainActor in
            ExtensionTakeOwners.shared.claim(extensionID, "fs", path, owner: owner)
            ExtensionFSWatch.shared.watch(extensionID: extensionID, path: path, handler: handler, hideSecrets: hideSecrets)
        }
    }

    /// The undo of a retired take: decided on main with the watch itself, so the #983 lane mark is not needed
    /// (the retired call's later runs are refused by its epoch anyway).
    func fsUnwatch(extensionID: String, path: String, owner: Int) {
        Task { @MainActor in
            guard ExtensionTakeOwners.shared.release(extensionID, "fs", path, owner: owner) else { return }
            ExtensionFSWatch.shared.unwatch(extensionID: extensionID, path: path)
        }
    }

    // MARK: Notifications

    func notify(title: String, body: String) {
        // UNUserNotificationCenter requires a real bundle; skip in dev/CLI runs.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { center.add(request) }
        }
    }

    // MARK: Main-thread bridge

    /// Run a MainActor-isolated body synchronously from any thread. Extensions
    /// run off-main, so `DispatchQueue.main.sync` cannot deadlock here.
    private func mainSync<T: Sendable>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(body)
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }
}

/// #1550: who took each (id, kind, key) of the main-actor stores (menu bar items, key rule sets, fs watches): the
/// generation of the call whose take holds it. Read and written in the same main-actor turn as the store change, so
/// a take and an undo cannot interleave. Explicit removes leave the entry: an undo then finds nothing to release.
@MainActor
final class ExtensionTakeOwners {
    static let shared = ExtensionTakeOwners()
    private var owners: [String: Int] = [:]

    private static func key(_ id: String, _ kind: String, _ key: String) -> String { "\(id)\u{1}\(kind)\u{1}\(key)" }

    func claim(_ id: String, _ kind: String, _ key: String, owner: Int) { owners[Self.key(id, kind, key)] = owner }

    /// True (and forgotten) only while `owner` still holds the key; false leaves a later generation's take alone.
    func release(_ id: String, _ kind: String, _ key: String, owner: Int) -> Bool {
        let k = Self.key(id, kind, key)
        guard owners[k] == owner else { return false }
        owners[k] = nil
        return true
    }

    /// Teardown: everything under the id, whoever took it.
    func removeAll(_ id: String) {
        for k in owners.keys where k.hasPrefix("\(id)\u{1}") { owners[k] = nil }
    }
}

/// The live `host.timer.scheduled` (#1165). #2731: moved here from TimerScheduler.swift (now in ProsperExtensions).
extension LiveExtensionHostServices {
    func timerIsScheduled(extensionID: String, id: String) -> Bool {
        TimerScheduler.shared.isScheduled(extID: extensionID, id: id)
    }
}

/// #2731 (#2687 phase 4): the app's parts of two ExtensionHostServices defaults that name app types.
extension LiveExtensionHostServices {
    /// host.feed.*: the mode (b) host's hub; nil under XCTest, so a row reaches no live source (the target's default is nil).
    var luaFeeds: (any ExtensionLuaFeedReading)? { ExtensionLuaFeeds.app }

    /// Lid-sleep and remote-wake ops share LidSleepHelper's chain with the app's other lid callers (the session
    /// server, the supporter client, power sleep control), so they stay in one order.
    func serialLidSleep(_ op: @escaping @Sendable () async -> Void) { LidSleepHelper.enqueueApply(op) }
}

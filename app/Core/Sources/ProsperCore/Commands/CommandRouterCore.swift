import Foundation

// The AppKit-free parts of the launcher router, moved from the app's
// Commands/CommandRouter.swift (#2557). The app's `CommandRouter` keeps the
// steps that need app-only types (apps, quicklinks, quickdirs, menus, extension
// views, the model) and calls these in the same order as before. The two things
// these steps read from the app, the extension registry and the emoji
// preferences, come in through `CommandExtensionHost` and `LauncherPreferences`
// (PlatformServices.swift).

/// The runner's active input mode. `universal` is the default launcher (apps,
/// calc, units, currency, emoji, extensions by prefix) and never auto-translates.
/// The other cases LOCK the runner to one capability: the whole query is fed to
/// that handler without a prefix, and the UI shows a mode chip. Entered either by
/// typing the capability's prefix (e.g. `l ` → translate) or by a bound shortcut
/// (⌥L → translate) / clicking an extension.
public enum RunnerMode: Equatable, Sendable {
    case universal
    /// A specific installed extension command, locked in. `icon` is an SF Symbol.
    /// `arg` carries an optional selector passed to the handler — used by dynamic
    /// modes (e.g. a quickdir's `p` prefix locks `quickdirs.run` with `arg` = the
    /// quickdir name, so the runner browses just that directory).
    case ext(id: String, title: String, icon: String, arg: String? = nil)

    /// Short label shown in the runner's mode chip.
    public var title: String {
        switch self {
        case .universal: return ""
        case .ext(_, let title, _, _): return title
        }
    }

    /// SF Symbol for the mode chip / search glyph.
    public var icon: String {
        switch self {
        case .universal: return "magnifyingglass"
        case .ext(_, _, let icon, _): return icon
        }
    }

    /// Per-mode placeholder for the search field.
    public var placeholder: String {
        switch self {
        case .universal: return "Search for apps and commands\u{2026}"
        case .ext(CommandRouterCore.sessionsCommandID, _, _, _):
            return "What waits on me? Tell dobby to \u{2026}"
        case .ext(_, let title, _, _): return "\(title)\u{2026}"
        }
    }
}

/// A leading prefix that switches the universal runner into a locked mode. The
/// prefix is stripped from the visible query once the mode is active.
/// `resolve` (built-ins plus the registry's manifest triggers) is the app's.
public struct ModeTrigger: Sendable {
    public let prefix: String
    public let mode: RunnerMode

    public init(prefix: String, mode: RunnerMode) {
        self.prefix = prefix
        self.mode = mode
    }

    /// Built-in triggers, longest-prefix-first so `base64 ` wins over a shorter
    /// overlap. Translation is gated here: nothing translates unless the user
    /// types `l `/`t ` or enters translate mode via the shortcut.
    /// Translate (`l `/`t `), open-app (`o `) and shell (`! `/`> `/`!`) ship as
    /// system extensions that contribute their prefixes via their manifests (see
    /// Resources/extensions/*). The coding agent (`g `) is native — it drives
    /// `AgentController` directly, so it locks in here rather than via a manifest.
    public static let builtin: [ModeTrigger] = [
        ModeTrigger(prefix: "g ", mode: .ext(id: CommandRouterCore.agentCommandID, title: "Coding Agent",
                                             icon: "sparkles", arg: nil)),
    ]

    /// #2884: `s ` speaks to the agent sessions. Not in `builtin`: those win over every extension, and this one gives
    /// way to an extension that has the prefix (the app's `resolve`), which also keeps it out of hosts without sessions.
    public static let sessions = ModeTrigger(
        prefix: "s ", mode: .ext(id: CommandRouterCore.sessionsCommandID, title: "Sessions",
                                 icon: "bubble.left.and.bubble.right", arg: nil))

    /// If `input` begins with a built-in trigger, returns the mode and the query
    /// with the prefix removed. Built-ins only (native modes); see `resolve` for
    /// the full set that also includes manifest-declared extension triggers.
    public static func match(_ input: String) -> (mode: RunnerMode, stripped: String)? {
        let lower = input.lowercased()
        for t in builtin where lower.hasPrefix(t.prefix) {
            return (t.mode, String(input.dropFirst(t.prefix.count)))
        }
        return nil
    }
}

/// The deterministic answer steps of the universal launcher: emoji, calc, units,
/// time zones and currency. Each answer extension is asked first and the native
/// engine is the fallback; a disabled one answers nothing (#1072).
public enum CommandRouterCore {

    /// Sentinel command id for the native coding-agent runner mode (`g `). Special-
    /// cased in `run` and `RunnerPanel.launchExtension` — it is NOT an extension id
    /// and must never resolve in the registry.
    public static let agentCommandID = "prosper.agent"

    /// #2884: sentinel command id of the native Sessions mode (`s `), as above: no extension id.
    public static let sessionsCommandID = "prosper.sessions"

    /// #1072: the answer extensions; their native fallbacks below answer only while they are live.
    public static let calcID = "com.prosper.calc"
    public static let unitsID = "com.prosper.units"
    public static let currencyID = "com.prosper.currency"

    /// Reads the extension host at the moment of the call. nil (tests and direct
    /// callers; the app sets a registry at launch) = every answer ungated, native only.
    public typealias HostProvider = @MainActor @Sendable () -> (any CommandExtensionHost)?

    /// Whether extension `id` is live (enabled + trusted). No host = ungated.
    @MainActor public static func extensionLive(_ id: String, host: (any CommandExtensionHost)?) -> Bool {
        guard let host else { return true }
        return host.extensionIsLive(id)
    }

    /// Emoji shortcode (`:name`) when the preference allows it, styled with the
    /// preferred gender and skin tone.
    public static func emojiResult(_ trimmed: String,
                                   prefs: any LauncherPreferences) -> (name: String, emoji: String)? {
        guard prefs.emojiSuggestionsEnabled, trimmed.hasPrefix(":"), trimmed.count > 1 else { return nil }
        let name = String(trimmed.dropFirst())
        return Emoji.best(forPrefix: name, gender: prefs.emojiGender, skinTone: prefs.emojiSkinTone)
    }

    /// Calc via the `calc.eval` system extension, falling back to native `Calc`.
    public static func calcResult(_ query: String, host: HostProvider) async -> String? {
        guard await MainActor.run(body: { extensionLive(calcID, host: host()) }) else { return nil }
        if let viaExtension = await MainActor.run(body: {
            host()?.invokeSync(commandID: "calc.eval", query: query)
        }) {
            return viaExtension
        }
        if let value = Calc.evaluate(query) { return Calc.format(value) }
        return nil
    }

    /// Unit conversion via the `unit.convert` system extension, falling back to
    /// native `UnitConvert`. The extension returns a TAB-delimited
    /// "<from>\t<to>\t<formatted>" triple; native returns the same fields.
    public static func unitResult(_ query: String, host: HostProvider)
        async -> (title: String, value: String, detail: String)? {
        guard await MainActor.run(body: { extensionLive(unitsID, host: host()) }) else { return nil }
        if let raw = await MainActor.run(body: {
            host()?.invokeSync(commandID: "unit.convert", query: query)
        }) {
            let parts = raw.components(separatedBy: "\t")
            if parts.count == 3 {
                let title = "\(parts[0]) → \(parts[1])"
                return (title, parts[2], title)
            }
        }
        if let u = UnitConvert.convert(query) {
            let title = "\(u.fromUnit) → \(u.toUnit)"
            return (title, u.formatted, title)
        }
        return nil
    }

    /// Time-zone conversion ("2:30 pm HKT in Berlin", "time in Tokyo"). Strictly
    /// shaped (needs a resolvable zone on the right), so unit and currency queries
    /// fall through untouched. Native only.
    public static func timeResult(_ query: String) -> (value: String, detail: String)? {
        guard let t = TimeConvert.convert(query) else { return nil }
        return (t.value, t.detail)
    }

    /// Currency via the `currency.convert` system extension (OFF-MAIN async lane:
    /// it calls `host.http`), falling back to native `currency`. The extension
    /// returns a TAB-delimited "<formatted>\t<detail>" pair.
    public static func currencyResult(_ query: String, host: HostProvider, currency: CurrencyService)
        async -> (value: String, detail: String)? {
        guard await MainActor.run(body: { extensionLive(currencyID, host: host()) }) else { return nil }
        if let registry = await MainActor.run(body: { host() }),
           let raw = await registry.invokeAsync(commandID: "currency.convert", query: query) {
            let parts = raw.components(separatedBy: "\t")
            if parts.count == 2 { return (parts[0], parts[1]) }
        }
        if let c = await currency.convert(query) {
            return (c.formatted, c.detail)
        }
        return nil
    }
}

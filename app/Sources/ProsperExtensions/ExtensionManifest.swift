import Foundation
import ProsperEngineKernel
import ProsperExtensionKit

/// Parsed `extension.toml` — the static contract an extension declares before any
/// of its Lua code runs. Everything the host needs to populate the palette,
/// settings UI, and keybindings lives here. See docs/ADR-002-extensibility.md.
package struct ExtensionManifest: Codable, Sendable, Equatable {
    package let `extension`: ExtensionMeta
    package let contributes: Contributes?

    package enum CodingKeys: String, CodingKey {
        case `extension`
        case contributes
    }

    /// #2624: the known grants `[extension] grants` asks for, in manifest order, each once ([] when none).
    package var requestedGrants: [Grant] { `extension`.grants?.requested ?? [] }
    /// #2624: one load-log line per ignored grants value (an unknown name, a non-string, a value that is not a list).
    package var grantWarnings: [String] { `extension`.grants?.warnings ?? [] }
}

/// #2624: `[extension] grants`, the extension API v2 grants an extension asks for (docs/extension-api-v2.md section 6),
/// an array of grant names beside `[extension] permissions` (macOS privacy names). Decoding never fails: a value that
/// is not a list, a non-string entry and an unknown name are each a warning and are ignored, and the rest loads.
package struct ManifestGrants: Codable, Sendable, Equatable {
    /// The string entries as the manifest gives them (outside data).
    package var names: [String] = []
    /// `grants` is present but not an array.
    package var notAList = false
    /// The count of entries that are not strings.
    package var unreadable = 0

    package init(names: [String]) { self.names = names }

    /// The decoder is at the `grants` value. A string or a table there is not a list (TOMLDecoder hands a string to
    /// this init on the parent table's decoder, a table on its own keyed one: neither has an unkeyed container).
    package init(from decoder: Decoder) throws {
        guard var u = try? decoder.unkeyedContainer() else { notAList = true; return }
        while !u.isAtEnd {
            // Entry's init never throws, so each decode steps past one entry whatever its type.
            guard let e = try? u.decode(Entry.self) else { break }
            if let s = e.name { names.append(s) } else { unreadable += 1 }
        }
    }

    /// One `grants` entry: its string, or nil for any other value.
    private struct Entry: Decodable {
        package let name: String?
        package init(from decoder: Decoder) throws { name = try? decoder.singleValueContainer().decode(String.self) }
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(contentsOf: names)
    }

    /// The known names in manifest order, each once.
    package var requested: [Grant] {
        var seen = Set<Grant>()
        return names.compactMap { Grant(rawValue: $0) }.filter { seen.insert($0).inserted }
    }

    package var warnings: [String] {
        if notAList { return ["[extension] grants is not a list of grant names; no grants requested"] }
        var out = names.filter { Grant(rawValue: $0) == nil }
            .map { "grant \"\(OutsideText.shown($0, max: 64))\" is unknown; ignored" }
        if unreadable > 0 { out.append("[extension] grants: \(unreadable) entr\(unreadable == 1 ? "y is" : "ies are") not a name; ignored") }
        return out
    }
}

/// `[extension]` table — identity + lifecycle.
package struct ExtensionMeta: Codable, Sendable, Equatable {
    package let id: String            // reverse-DNS unique id, e.g. "com.prosper.calc"
    package let name: String          // short slug
    package let title: String         // display name
    package let description: String
    package let version: String       // semver
    package let author: String
    package let icon: String?
    package let license: String?
    /// System extension: bundled, editable + resettable, disable-not-uninstall.
    package let system: Bool?
    /// Opt-in extension: ships disabled, the user must explicitly enable it. Unlike
    /// a normal extension (default-enabled, the disable set tracks turn-offs), an
    /// opt-in one is live ONLY if the user turned it on (the enabled set tracks
    /// turn-ons). Used by extensions whose mere activation shows menu-bar chrome or
    /// changes system behaviour, so the default install footprint stays zero.
    package let default_disabled: Bool?
    /// macOS privacy grants this extension can make use of, surfaced in
    /// Settings › Extensions so the user can grant them (see PermissionsManager).
    /// Currently only `"full-disk-access"` is recognized — required by the
    /// bookmarks extension's Safari source and optional for everything else.
    package let permissions: [String]?
    /// #2624: the extension API v2 grants it asks for (`ManifestGrants`; read through `ExtensionManifest.requestedGrants`).
    package let grants: ManifestGrants?
    /// Where auto-update polls for a newer version. An author can declare it; if
    /// absent and the extension was installed from GitHub, the host writes the
    /// origin URL here on install so update checks know where to look. A pinned
    /// ref (e.g. `/tree/v1.2.3`) never updates; a branch/root install tracks it.
    package let update_url: String?
    package let host: HostRequirement
    package let entry: EntryPoint
    package let activation: Activation?
    /// #2658: `[extension.native]`, the native half this Lua extension names (docs/extension-api-v2.md section 2).
    package let native: NativeHalf?

    package var isSystem: Bool { system ?? false }
    package var defaultDisabled: Bool { default_disabled ?? false }
    package var updateURL: String? { update_url }

    /// macOS privacy grants this extension declares it can use ([] when none).
    package var declaredPermissions: [String] { permissions ?? [] }

    /// True when this extension can make use of Full Disk Access (e.g. to read
    /// Safari's TCC-protected bookmarks). The grant stays optional — the
    /// extension degrades gracefully without it.
    package var requiresFullDiskAccess: Bool { declaredPermissions.contains("full-disk-access") }
}

/// `[extension.host]` — version gating.
package struct HostRequirement: Codable, Sendable, Equatable {
    package let min_version: String   // semver floor; host refuses to load if below
    package let api_level: Int        // integer API level the extension targets
    /// Opt-in: this extension needs a RESIDENT VM on the keystroke path to run
    /// synchronous `hs.eventtap`-style per-event callbacks (see EventTapHost).
    /// Absent/false (the default) = no resident VM, zero hot-path cost. Only the
    /// hammerspoon-compat shim sets this; the host still builds the VM lazily and
    /// only if the loaded config actually registers a running tap.
    package let event_taps: Bool?     // nil == false
}

/// #2658: `[extension.native]` (docs/extension-api-v2.md section 2, "One extension in both tiers"): the bundle ids of
/// the native half (`appex` for mode (a), `app` for a mode (b) app) and the team its signature must carry. Every field
/// is optional; Add an App… checks only the ones given (ModeBAddFlow.candidate).
/// Lenient as ManifestGrants: a value that is not a table, or a field that is not a string, reads as absent and never
/// fails the manifest.
package struct NativeHalf: Codable, Sendable, Equatable {
    package var appex: String?
    package var app: String?
    package var team_id: String?
    /// #2632: the resident helper, a path relative to the app bundle (`helper = "Contents/Helpers/BoardHelper"`). The
    /// app's own manifest wins when it names one too (ExtensionRegistry.helperSpecs); checked at every start
    /// (ExtensionHelperPath).
    package var helper: String?

    package enum CodingKeys: String, CodingKey { case appex, app, team_id, helper }

    package init(appex: String? = nil, app: String? = nil, team_id: String? = nil, helper: String? = nil) {
        self.appex = appex
        self.app = app
        self.team_id = team_id
        self.helper = helper
    }

    package init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        appex = (try? c.decodeIfPresent(String.self, forKey: .appex)) ?? nil
        app = (try? c.decodeIfPresent(String.self, forKey: .app)) ?? nil
        team_id = (try? c.decodeIfPresent(String.self, forKey: .team_id)) ?? nil
        helper = (try? c.decodeIfPresent(String.self, forKey: .helper)) ?? nil
    }

    /// The bundle ids an app may carry to be this half: `app` and `appex`, those given.
    package var bundleIDs: [String] { [app, appex].compactMap { $0 } }
}

/// `[extension.entry]` — Lua entry point, loaded lazily on first activation.
package struct EntryPoint: Codable, Sendable, Equatable {
    package let main: String          // e.g. "init.lua"
}

/// `[extension.activation]` — lazy-load triggers.
package struct Activation: Codable, Sendable, Equatable {
    /// Non-command triggers (commands/settings auto-generate implicit triggers).
    package let on_event: [String]?
    /// Eager load at startup (reserved for core; discouraged).
    package let eager: Bool?

    package var events: [String] { on_event ?? [] }
    package var isEager: Bool { eager ?? false }
}

/// `[contributes]` — declarative contribution points.
package struct Contributes: Codable, Sendable, Equatable {
    package let commands: [CommandContribution]?
    package let keybindings: [KeybindingContribution]?
    package let views: [ViewContribution]?
    /// Pluggable Settings sections (own sidebar entry or inline), rendered natively
    /// from a declarative spec — static manifest `controls` and/or a dynamic render
    /// hook. See EXTENSION_SETTINGS_SPEC.md.
    package let settings_sections: [SettingsSection]?
    /// Dynamic-placeholder names this extension supplies to the snippet engine.
    package let placeholders: [PlaceholderContribution]?
    /// Native events this extension wants delivered to a named Lua handler. The
    /// host owns the watcher; the handler is invoked (off-main, serialized) with a
    /// JSON payload string. See `EventSubscription` and the stateless event model
    /// in .omc/plans/hammerspoon-parity-host-api.md.
    package let events: [EventSubscription]?
    /// Color themes this extension contributes. Each points at a theme.json file
    /// (relative to the extension dir) with a flat color-token map. Declarative
    /// data only — selecting a theme never spawns the extension's Lua VM.
    package let themes: [ThemeContribution]?
    /// #872: `[contributes.kit]`, an Agent Kit (spec 4.2), kept as the raw TOML table. Decoding it
    /// never fails; `KitManifest.parse` and `KitValidator` refuse a bad kit with a reason.
    package let kit: KitTOML?
    /// #1564 (X7): `[[contributes.xrefs]]`, X-ray ref rules. Decoding never fails; XrayExtensionRefs.compile refuses a
    /// bad rule with one load-log line and the rest of the extension loads.
    package let xrefs: XrefList?

    package var allCommands: [CommandContribution] { commands ?? [] }
    package var allKeybindings: [KeybindingContribution] { keybindings ?? [] }
    package var allViews: [ViewContribution] { views ?? [] }
    /// #2619: the extension's panel views (the only kind wired), in manifest order.
    package var panelViews: [ViewContribution] { allViews.filter { $0.kind == .panel } }
    // #2687: `viewWarnings` stays in ProsperApp (ExtensionPanels.swift): a panel's warnings read its hotkey (KeyCombo).
    /// #1440: the id "kit" is the kit pane's own tab ("ext:<id>|kit", settingsKitTabID), compared exactly as that tab id
    /// is formed (no case folding or trimming). A section with it is dropped, the rest of the extension loads.
    package static let kitSectionID = "kit"
    package var allSettingsSections: [SettingsSection] { (settings_sections ?? []).filter { $0.id != Self.kitSectionID } }
    package var settingsSectionWarnings: [String] {
        (settings_sections ?? []).contains { $0.id == Self.kitSectionID }
            ? ["settings section \"kit\" ignored (that id is the kit pane's own tab)"] : []
    }
    package var allPlaceholders: [PlaceholderContribution] { placeholders ?? [] }
    package var allEvents: [EventSubscription] { events ?? [] }
    package var allThemes: [ThemeContribution] { themes ?? [] }

    /// #726: the commands this manifest offers to the phone, in manifest order.
    package var phoneCommands: [CommandContribution] { allCommands.filter(\.isPhoneCommand) }

    /// #726: one line per ignored phone key, for the load log. A refused command still loads
    /// for the palette; it just never reaches the phone.
    package var phoneWarnings: [String] {
        allCommands.compactMap { c in
            if c.phone == true, let why = c.phoneRefusal {
                return "command \(c.id): phone = true ignored (\(why))"
            }
            if c.phone != true, c.phone_argument != nil {
                return "command \(c.id): phone_argument ignored without phone = true"
            }
            return nil
        }
    }
}

/// #1564: the `[[contributes.xrefs]]` array as TOML gave it. A value that is not an array decodes as no rows with
/// `notAList` set, so the extension still loads.
package struct XrefList: Codable, Sendable, Equatable {
    package var rows: [XrefContribution] = []
    package var notAList = false

    package init(from decoder: Decoder) throws {
        guard var u = try? decoder.unkeyedContainer() else { notAList = true; return }
        while !u.isAtEnd { rows.append(try u.decode(XrefContribution.self)) }   // XrefContribution's init never throws
    }

    package func encode(to encoder: Encoder) throws {
        var u = encoder.unkeyedContainer()
        try u.encode(contentsOf: rows)
    }
}

/// #1564: one `[[contributes.xrefs]]` row (spec v2.1 2.6), each field kept as TOML gave it. Decoding never throws: a
/// field of a type TOMLValue does not take (an array, a table) is named in `unreadable`, a row that is not a table
/// sets `notATable`. XrayExtensionRefs.compile turns the row into a rule or a refusal.
package struct XrefContribution: Codable, Sendable, Equatable {
    package var id: TOMLValue?
    package var template: TOMLValue?
    package var label: TOMLValue?
    package var in_code: TOMLValue?
    package var handler: TOMLValue?
    package var timeout: TOMLValue?
    package var unreadable: [String] = []
    package var notATable = false

    package enum CodingKeys: String, CodingKey, CaseIterable { case id, template, label, in_code, handler, timeout }

    package init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { notATable = true; return }
        func value(_ k: CodingKeys) -> TOMLValue? { (try? c.decodeIfPresent(TOMLValue.self, forKey: k)) ?? nil }
        id = value(.id); template = value(.template); label = value(.label)
        in_code = value(.in_code); handler = value(.handler); timeout = value(.timeout)
        unreadable = CodingKeys.allCases.filter { c.contains($0) && value($0) == nil }.map(\.rawValue)
    }
}

/// One `[[contributes.themes]]` row: a selectable color theme. `path` is a theme
/// JSON file (relative to the extension directory) holding `{ appearance, colors,
/// assets }`. See Theme/Theme.swift (`ThemeSpec`) and extensions.md.
package struct ThemeContribution: Codable, Sendable, Equatable {
    package let id: String         // globally unique theme id (reverse-DNS recommended)
    package let title: String
    package let path: String       // theme.json, relative to the extension dir
    package let appearance: String? // "dark" (default) | "light" — selector hint
}

/// One `[[contributes.events]]` row: a native event name the host delivers to a
/// Lua global. The host runs the watcher and re-invokes `handler` per event with a
/// JSON payload string (decoded Lua-side via `host.json`), keeping the extension
/// stateless — no resident VM, no live Lua closure held by native code. Recognized
/// events: `system.launch` (one-shot at startup — the place to install key rules
/// or filesystem watches), `battery.changed`, `network.changed`, `system.wake`,
/// `app.activated`, `lid.changed`, `url.open`, `system.sleep`, `screen.locked`
/// (`{locked}`), `clipboard.changed` (`{kind, text}` — `text` only for
/// `kind == "text"`, capped at 8 KB), plus `timer.fired` delivered by the durable
/// scheduler.
package struct EventSubscription: Codable, Sendable, Equatable {
    package let event: String
    package let handler: String       // Lua global invoked with the event payload (JSON string)
}

/// A custom dynamic-placeholder an extension contributes to the snippet engine
/// (e.g. `{weather}`). When a snippet contains a `{name …}` token the native
/// engine doesn't recognize, the host routes it to this extension's `handler`
/// (a Lua global, invoked with the raw token spec) on the async lane; the
/// returned string replaces the token. Resolved off the keystroke hot path —
/// only when a snippet actually uses the placeholder.
package struct PlaceholderContribution: Codable, Sendable, Equatable {
    package let name: String          // token name, without braces (e.g. "weather")
    package let title: String?
    package let handler: String       // Lua global invoked with the raw token spec
}

/// How a command surfaces and what the host prepares before running it.
package enum CommandMode: String, Codable, Sendable {
    case view                       // pushes a declarative view
    case noView = "no-view"         // side effect only
    case background                 // scheduled/background job
}

package struct CommandContribution: Codable, Sendable, Equatable {
    package let id: String
    package let title: String
    package let description: String?
    package let mode: CommandMode
    package let icon: String?
    package let keywords: [String]?
    /// Cheap router pre-filter: a regex the query must match before the
    /// extension's Lua handler is invoked (keeps hot dispatch native).
    package let match: String?
    /// Optional runner-mode trigger. When the user types this leading prefix in
    /// the universal launcher (e.g. `"ql "`), the runner locks into this command
    /// as a mode — showing `title`/`icon` as the mode chip and stripping the
    /// prefix from the visible query, exactly like the built-in `l `/`o ` modes.
    /// Manifest-declared so extensions own their trigger without host code edits.
    package let prefix: String?
    /// Additional runner-mode prefixes that all lock this same command (aliases of
    /// `prefix`, e.g. Translate's `l ` primary + `t ` alias). Each produces its own
    /// mode trigger; `prefix` remains the canonical one restored before the handler.
    package let prefixes: [String]?
    /// Context expression controlling palette visibility (empty = always).
    package let when: String?
    /// Host capabilities this command needs before it can run. Currently only
    /// `"model"` is recognized: a command that declares it is excluded from the
    /// command runner until the local AI model is downloaded AND loaded — without
    /// touching the extension's enabled state. Once the model is ready the command
    /// surfaces automatically.
    package let requires: [String]?
    /// When true this command does not produce an inline result — it OPENS a window
    /// (via `host.window.open`). The runner surfaces it as a selectable launcher row
    /// and only invokes the handler on Enter, instead of auto-running it on every
    /// keystroke. Lets an extension ship a "command that launches a UI" (ADR-002).
    package let launches_window: Bool?

    /// When true a locked runner mode for this command RUNS on an empty query (so a
    /// `no-view` command that renders a listing — e.g. Bookmarks — lists everything
    /// the moment its mode opens, then filters as the user types). Without it the
    /// runner clears the result for an empty field (the right default for a scalar
    /// no-view command like Translate, which has nothing to show for empty input).
    package let list_on_empty: Bool?

    /// When true, picking this command from the launcher's discovery list (matched
    /// by extension/command name or keyword) RUNS the handler immediately rather
    /// than entering its locked input mode. Set it on parameterless actions — a
    /// toggle/status command that takes no typed argument (e.g. OpenLid's "Toggle
    /// Mac Awake"). The safe default (false) enters the mode so an input command
    /// like Translate lets the user type first. The handler runs only on an
    /// explicit Enter on the selected row — never auto-fires on a keystroke — but
    /// note the row itself can surface via a fuzzy/subsequence match, so reserve
    /// this flag for non-destructive actions (toggles, status). Window-launching
    /// commands ignore this (they always open their window on select).
    package let runs_on_select: Bool?

    /// When true, the rows this command lists for a bare prefix are STABLE,
    /// individually addressable targets — so Settings › Shortcuts expands the
    /// command into one bindable action per row (each of the 43 System Settings
    /// panes, each saved script) instead of a single "open this mode" entry.
    /// Only meaningful together with `list_on_empty`.
    ///
    /// Opt-in rather than derived from `list_on_empty`, because most listing
    /// commands have nothing worth binding: killproc's rows are processes that
    /// come and go, Bookmarks lists thousands of entries, and Snippets' row
    /// titles are the snippet bodies themselves. Binding those would either fill
    /// the picker with noise or hand the user a shortcut that no longer resolves.
    package let bindable_items: Bool?

    /// #726: offer this command on the phone's Commands screen (Remote Terminal). Only a
    /// user or marketplace extension's flag counts (system commands reach the phone through
    /// DchCommandOps.allowlist alone), and only after the user allows the extension on iPhone.
    package let phone: Bool?
    /// #726: the phone's argument hint (e.g. "2+2"); absent = tap to run with no argument.
    package let phone_argument: String?

    /// #726: why a `phone = true` command can't run on the phone, or nil. The phone shows one
    /// line of text: no window, no model load, no view tree or listing.
    package var phoneRefusal: String? {
        if launchesWindow { return "launches_window" }
        if requiresModel { return "requires model" }
        if mode != .noView { return "mode \"\(mode.rawValue)\"" }
        if listsOnEmpty { return "list_on_empty" }
        return nil
    }

    /// #726: declared for the phone and allowed there.
    package var isPhoneCommand: Bool { phone == true && phoneRefusal == nil }

    /// #726: the hint the phone shows; "" counts as none.
    package var phoneArgument: String? { phone_argument.flatMap { $0.isEmpty ? nil : $0 } }

    /// True when this command depends on the local AI model (`host.llm`).
    package var requiresModel: Bool { (requires ?? []).contains("model") }

    /// True when discovery-list selection should run the handler immediately
    /// instead of entering the locked input mode (see `runs_on_select`).
    package var runsOnSelect: Bool { runs_on_select ?? false }

    /// True when the locked mode should invoke the handler on an empty query to list
    /// all entries (see `list_on_empty`).
    package var listsOnEmpty: Bool { list_on_empty ?? false }

    /// True when invoking this command opens its own window rather than returning
    /// an inline result (see `launches_window`).
    package var launchesWindow: Bool { launches_window ?? false }

    /// True when each listed row is its own bindable shortcut target (see
    /// `bindable_items`). Requires `list_on_empty` — without it there is no bare
    /// listing to enumerate.
    package var bindableItems: Bool { (bindable_items ?? false) && listsOnEmpty }

    /// All runner-mode prefixes for this command: the canonical `prefix` plus any
    /// `prefixes` aliases. Empty when the command declares no prefix.
    package var allPrefixes: [String] { (prefix.map { [$0] } ?? []) + (prefixes ?? []) }
}

package struct KeybindingContribution: Codable, Sendable, Equatable {
    package let command: String
    package let key: String
    package let when: String?
}

/// A pluggable Settings section an extension contributes. Either a list of static
/// `controls` (host-rendered + host-persisted to `host.prefs`) and/or `dynamic`
/// to drive it from the extension's `settings_render`/`settings_action` handlers.
package struct SettingsSection: Codable, Sendable, Equatable {
    package let id: String
    package let title: String
    package let icon: String?
    package let accent: String?
    package let subtitle: String?
    package let placement: String?            // "sidebar" (default) | "inline"
    package let dynamic: Bool?
    package let controls: [SettingsControl]?

    package var isInline: Bool { (placement ?? "sidebar") == "inline" }
    package var isDynamic: Bool { dynamic ?? false }
    package var allControls: [SettingsControl] { controls ?? [] }
}

/// One control in a Tier-A (static) settings section.
package enum SettingsControlKind: String, Codable, Sendable {
    case group, toggle, text, secret, number, stepper
    case enumeration = "enum"
    case path, info, permission, button, link
    /// Deprecated and ignored since #119: the shortcut recorder moved to
    /// Settings › Shortcuts for good, so this kind renders nothing. Kept in the
    /// enum only so a manifest still declaring it (user copies of the bundled
    /// window/menubar/calendar manifests predate #119; third-party manifests may
    /// too) keeps parsing instead of throwing at decode.
    case shortcut
}

package struct SettingsControl: Codable, Sendable, Equatable {
    package let kind: SettingsControlKind
    package let key: String?                  // host.prefs key (value controls)
    package let title: String?
    package let subtitle: String?
    package let `default`: TOMLValue?
    package let values: [String]?
    package let value_labels: [String]?
    package let placeholder: String?
    package let footer: String?               // group footer
    package let id: String?                   // button action id (dispatched to Lua)
    package let action: String?               // button native verb: "reveal" | "open-url" | "lua"
    package let url: String?                  // link / open-url target
    package let file: String?                 // reveal target path
    package let name: String?                 // permission name
    package let style: String?                // "neon" | "borderless" | "destructive"
    package let min: Double?
    package let max: Double?
    package let step: Double?
    package let visible_when: String?         // pref key (truthy) gating this control's visibility

    package var controlStyle: String { style ?? "neon" }

    package enum CodingKeys: String, CodingKey {
        case kind, key, title, subtitle, `default`, values, value_labels
        case placeholder, footer, id, action, url, file, name, style
        case min, max, step, visible_when
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(SettingsControlKind.self, forKey: .kind)
        key = try c.decodeIfPresent(String.self, forKey: .key)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        `default` = try c.decodeIfPresent(TOMLValue.self, forKey: .default)
        values = try c.decodeIfPresent([String].self, forKey: .values)
        value_labels = try c.decodeIfPresent([String].self, forKey: .value_labels)
        placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
        footer = try c.decodeIfPresent(String.self, forKey: .footer)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        action = try c.decodeIfPresent(String.self, forKey: .action)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        file = try c.decodeIfPresent(String.self, forKey: .file)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        style = try c.decodeIfPresent(String.self, forKey: .style)
        // TOML has distinct int/float literals and dduan/TOMLDecoder won't coerce
        // an integer (`min = 0`) into a Double — accept either so authors can write
        // whole numbers without a trailing `.0`.
        min = Self.lenientDouble(c, .min)
        max = Self.lenientDouble(c, .max)
        step = Self.lenientDouble(c, .step)
        visible_when = try c.decodeIfPresent(String.self, forKey: .visible_when)
    }

    private static func lenientDouble(_ c: KeyedDecodingContainer<CodingKeys>,
                                      _ key: CodingKeys) -> Double? {
        if let d = try? c.decode(Double.self, forKey: key) { return d }
        if let i = try? c.decode(Int.self, forKey: key) { return Double(i) }
        return nil
    }
}

package enum ViewKind: String, Codable, Sendable {
    case sidebar, panel, overlay
    case menuBar = "menu-bar"
}

/// One `[[contributes.views]]` row. #2619: only `kind = "panel"` is wired (host.panel.*, ExtensionPanels.swift);
/// `size`, `hotkey` and `anchor` are read for a panel only. Decoding the three never fails: a value that is not a
/// string is named in `unreadable` (one load-log line each) and read as absent.
package struct ViewContribution: Codable, Sendable, Equatable {
    package let id: String
    package let title: String
    package let kind: ViewKind
    package let icon: String?
    package let when: String?
    /// #2619: "WxH" in points (minimum 320x240); see `panelSize`.
    package var size: String?
    /// #2619: a keybinding string ("ctrl+opt+b") that toggles the panel; listed and rebindable in Settings > Shortcuts.
    package var hotkey: String?
    /// #2619: "top" (a drop-down at the top centre of the active screen) or "center" (the default).
    package var anchor: String?
    /// #2619: the new fields present with a value that is not a string.
    package var unreadable: [String] = []

    package enum CodingKeys: String, CodingKey { case id, title, kind, icon, when, size, hotkey, anchor }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        kind = try c.decode(ViewKind.self, forKey: .kind)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        when = try c.decodeIfPresent(String.self, forKey: .when)
        func lenient(_ k: CodingKeys) -> String? { (try? c.decodeIfPresent(String.self, forKey: k)) ?? nil }
        size = lenient(.size)
        hotkey = lenient(.hotkey)
        anchor = lenient(.anchor)
        unreadable = [CodingKeys.size, .hotkey, .anchor].filter { c.contains($0) && lenient($0) == nil }.map(\.rawValue)
    }
}

/// A heterogeneous default value for a setting (string / number / bool).
package enum TOMLValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    package init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) { self = .double(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        throw DecodingError.dataCorruptedError(
            in: c, debugDescription: "unsupported TOML default value type")
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .bool(let b): try c.encode(b)
        }
    }

    package var stringValue: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return String(b)
        }
    }
}

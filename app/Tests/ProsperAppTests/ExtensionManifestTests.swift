@testable import ProsperExtensions
import XCTest
@testable import ProsperApp

final class ExtensionManifestTests: XCTestCase {

    // MARK: - Fixtures

    private static let sampleManifest = """
    [extension]
    id          = "com.prosper.calc"
    name        = "calc"
    title       = "Calculator"
    description = "Deterministic local arithmetic"
    version     = "1.0.0"
    author      = "prosper"
    system      = true

    [extension.host]
    min_version = "2.0.0"
    api_level   = 1

    [extension.entry]
    main = "init.lua"

    [extension.activation]
    on_event = ["app:focus"]
    eager    = false

    [[contributes.commands]]
    id       = "calc.eval"
    title    = "Calculate"
    mode     = "no-view"
    keywords = ["math"]
    match    = "^[0-9(]"

    [[contributes.keybindings]]
    command = "calc.eval"
    key     = "cmd+shift+c"

    [[contributes.settings_sections]]
    id    = "general"
    title = "General"

    [[contributes.settings_sections.controls]]
    kind    = "number"
    key     = "precision"
    title   = "Decimal places"
    default = 6

    [[contributes.settings_sections.controls]]
    kind    = "enum"
    key     = "mode"
    title   = "Mode"
    values  = ["auto", "manual"]
    default = "auto"
    """

    private func writeExtension(
        in parent: URL,
        dirName: String,
        toml: String,
        entry: String = "init.lua",
        entryBody: String = "function run() return 'ok' end"
    ) throws -> URL {
        let dir = parent.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try toml.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try entryBody.write(to: dir.appendingPathComponent(entry), atomically: true, encoding: .utf8)
        return dir
    }


    // MARK: - Parsing

    func testManifestParses() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeExtension(in: dir, dirName: "calc", toml: Self.sampleManifest)

        let loaded = try ExtensionLoader.load(
            directory: dir.appendingPathComponent("calc"),
            isSystem: true,
            hostVersion: "2.0.0")

        XCTAssertEqual(loaded.manifest.extension.id, "com.prosper.calc")
        XCTAssertTrue(loaded.manifest.extension.isSystem)
        XCTAssertEqual(loaded.manifest.extension.entry.main, "init.lua")
        XCTAssertEqual(loaded.manifest.extension.activation?.events, ["app:focus"])

        let commands = loaded.manifest.contributes?.allCommands ?? []
        XCTAssertEqual(commands.count, 1)
        XCTAssertEqual(commands.first?.mode, .noView)
        XCTAssertEqual(commands.first?.match, "^[0-9(]")

        let sections = loaded.manifest.contributes?.allSettingsSections ?? []
        XCTAssertEqual(sections.count, 1)
        let controls = sections.first?.allControls ?? []
        XCTAssertEqual(controls.count, 2)
        XCTAssertEqual(controls[0].kind, .number)
        XCTAssertEqual(controls[0].default?.stringValue, "6")
        XCTAssertEqual(controls[1].kind, .enumeration)
        XCTAssertEqual(controls[1].values, ["auto", "manual"])
    }

    /// #119 round 2: `kind = "shortcut"` used to be a real recorder row; the
    /// recorder is gone, but the enum case stays so a manifest that still
    /// declares it (user copies of the bundled window/menubar/calendar
    /// manifests predate #119, and it was a documented public control kind)
    /// keeps loading instead of a single bad control killing the WHOLE
    /// manifest — `ExtensionLoader.load` decodes it in one `TOMLDecoder` call,
    /// so one throwing control fails every command, keybinding and settings
    /// section that extension contributes, not just its own row.
    func testDeprecatedShortcutKindStillParses() throws {
        let toml = """
        [extension]
        id          = "com.prosper.legacy"
        name        = "legacy"
        title       = "Legacy"
        description = "Test fixture for a manifest predating #119"
        version     = "1.0.0"
        author      = "prosper"
        system      = true

        [extension.host]
        min_version = "2.0.0"
        api_level   = 1

        [extension.entry]
        main = "init.lua"

        [[contributes.settings_sections]]
        id    = "legacy"
        title = "Legacy"

        [[contributes.settings_sections.controls]]
        kind = "shortcut"
        name = "menuBarToggleHidden"
        """
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeExtension(in: dir, dirName: "legacy", toml: toml)

        let loaded = try ExtensionLoader.load(
            directory: dir.appendingPathComponent("legacy"),
            isSystem: true,
            hostVersion: "2.0.0")

        let section = loaded.manifest.contributes?.allSettingsSections.first
        let control = section?.allControls.first
        XCTAssertEqual(control?.kind, .shortcut)

        // The row reaches the model layer (SettingsUI.fromManifest never
        // crashes on it)...
        let ui = SettingsUI.fromManifest(section!, prefs: { _ in nil })
        let row = ui.sections.first?.rows.first
        XCTAssertEqual(row?.kind, "shortcut")
        // ...but `SettingsRowView`'s switch has an explicit
        // `case "shortcut": EmptyView()` (ExtensionSettingsPane.swift) instead
        // of falling to the `default: InfoRow(...)` branch, so it renders no
        // title, no control, nothing — there is no SwiftUI snapshot harness in
        // this target to assert that directly.
    }

    // MARK: - Semver + validation

    func testSemanticVersionOrdering() {
        XCTAssertTrue(SemanticVersion("1.9.0") < SemanticVersion("1.10.0"))
        XCTAssertTrue(SemanticVersion("2.0.0") < SemanticVersion("2.0.1"))
        XCTAssertFalse(SemanticVersion("2.1.0") < SemanticVersion("2.0.9"))
        XCTAssertEqual(SemanticVersion("2.0.0-beta"), SemanticVersion("2.0.0"))
    }

    func testIncompatibleHostRejected() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try writeExtension(in: dir, dirName: "calc", toml: Self.sampleManifest)

        XCTAssertThrowsError(try ExtensionLoader.load(
            directory: dir.appendingPathComponent("calc"),
            isSystem: true,
            hostVersion: "1.5.0")) { err in
            XCTAssertEqual(err as? ExtensionLoadError,
                           .incompatibleHost(need: "2.0.0", have: "1.5.0"))
        }
    }

    func testUnsupportedAPILevelRejected() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let future = Self.sampleManifest.replacingOccurrences(of: "api_level   = 1", with: "api_level   = 99")
        _ = try writeExtension(in: dir, dirName: "calc", toml: future)

        XCTAssertThrowsError(try ExtensionLoader.load(
            directory: dir.appendingPathComponent("calc"),
            isSystem: true,
            hostVersion: "2.0.0")) { err in
            XCTAssertEqual(err as? ExtensionLoadError,
                           .unsupportedAPILevel(need: 99, max: ExtensionLoader.supportedAPILevel))
        }
    }

    func testEntryMissingRejected() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let extDir = dir.appendingPathComponent("calc", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        try Self.sampleManifest.write(to: extDir.appendingPathComponent("extension.toml"),
                                      atomically: true, encoding: .utf8)
        // no init.lua written
        XCTAssertThrowsError(try ExtensionLoader.load(
            directory: extDir, isSystem: true, hostVersion: "2.0.0")) { err in
            XCTAssertEqual(err as? ExtensionLoadError, .entryMissing("init.lua"))
        }
    }

    // MARK: - Registry

    @MainActor
    func testRegistryDiscoversRoutesAndActivates() throws {
        let systemRoot = tempDir()
        let userRoot = tempDir()
        defer {
            try? FileManager.default.removeItem(at: systemRoot)
            try? FileManager.default.removeItem(at: userRoot)
        }
        _ = try writeExtension(in: systemRoot, dirName: "calc", toml: Self.sampleManifest,
                               entryBody: "function run() return 'calc-ok' end")

        let defaults = scratchDefaults("test")
        let registry = ExtensionRegistry(
            systemDir: systemRoot, userDir: userRoot, hostVersion: "2.0.0", defaults: defaults)
        registry.discover()

        XCTAssertEqual(registry.records.count, 1)
        XCTAssertTrue(registry.records[0].isSystem)

        // match-route on a numeric query
        let routed = registry.route(query: "12+3")
        XCTAssertEqual(routed?.command.id, "calc.eval")
        XCTAssertNil(registry.route(query: "hello"))

        // lazy activation runs the entry script
        let rt = try registry.activate(registry.records[0])
        XCTAssertEqual(try rt.callGlobal("run"), "calc-ok")
    }

    @MainActor
    func testDisableRemovesFromRoutingAndPersists() throws {
        let systemRoot = tempDir()
        let userRoot = tempDir()
        defer {
            try? FileManager.default.removeItem(at: systemRoot)
            try? FileManager.default.removeItem(at: userRoot)
        }
        _ = try writeExtension(in: systemRoot, dirName: "calc", toml: Self.sampleManifest)

        let defaults = scratchDefaults("test")
        let registry = ExtensionRegistry(
            systemDir: systemRoot, userDir: userRoot, hostVersion: "2.0.0", defaults: defaults)
        registry.discover()

        try registry.setEnabled(false, id: "com.prosper.calc")
        XCTAssertNil(registry.route(query: "12+3"), "disabled ext should not route")

        // persisted across a fresh registry
        let registry2 = ExtensionRegistry(
            systemDir: systemRoot, userDir: userRoot, hostVersion: "2.0.0", defaults: defaults)
        registry2.discover()
        XCTAssertFalse(registry2.records[0].enabled)
    }

    @MainActor
    func testSystemExtensionCannotBeUninstalled() async throws {
        let systemRoot = tempDir()
        let userRoot = tempDir()
        defer {
            try? FileManager.default.removeItem(at: systemRoot)
            try? FileManager.default.removeItem(at: userRoot)
        }
        _ = try writeExtension(in: systemRoot, dirName: "calc", toml: Self.sampleManifest)

        let defaults = scratchDefaults("test")
        let registry = ExtensionRegistry(
            systemDir: systemRoot, userDir: userRoot, hostVersion: "2.0.0", defaults: defaults)
        registry.discover()

        do {
            try await registry.uninstall(id: "com.prosper.calc")
            XCTFail("a system extension was uninstalled")
        } catch {
            XCTAssertEqual(error as? ExtensionError, .cannotUninstallSystem("com.prosper.calc"))
        }
    }

    @MainActor
    func testUserExtensionUninstallAndResetRules() async throws {
        let userRoot = tempDir()
        defer { try? FileManager.default.removeItem(at: userRoot) }
        // user extension: not system
        let userManifest = Self.sampleManifest.replacingOccurrences(of: "system      = true", with: "system      = false")
        _ = try writeExtension(in: userRoot, dirName: "calc", toml: userManifest)

        let defaults = scratchDefaults("test")
        let registry = ExtensionRegistry(
            systemDir: nil, userDir: userRoot, hostVersion: "2.0.0", defaults: defaults)
        registry.discover()
        XCTAssertEqual(registry.records.count, 1)
        XCTAssertFalse(registry.records[0].isSystem)

        // reset is invalid for a user extension
        XCTAssertThrowsError(try registry.reset(id: "com.prosper.calc")) { err in
            XCTAssertEqual(err as? ExtensionError, .cannotResetUserExtension("com.prosper.calc"))
        }

        // uninstall removes it from disk + registry
        try await registry.uninstall(id: "com.prosper.calc")
        XCTAssertTrue(registry.records.isEmpty)
    }

    @MainActor
    func testOptInExtensionDefaultsDisabledAndPersistsEnable() throws {
        let systemRoot = tempDir()
        let userRoot = tempDir()
        defer {
            try? FileManager.default.removeItem(at: systemRoot)
            try? FileManager.default.removeItem(at: userRoot)
        }
        let optIn = Self.sampleManifest.replacingOccurrences(
            of: "system      = true",
            with: "system      = true\n    default_disabled = true")
        _ = try writeExtension(in: systemRoot, dirName: "calc", toml: optIn)

        let defaults = scratchDefaults("test")
        let registry = ExtensionRegistry(
            systemDir: systemRoot, userDir: userRoot, hostVersion: "2.0.0", defaults: defaults)
        registry.discover()

        // Opt-in ext is trusted (system) but OFF until the user enables it → not live.
        XCTAssertTrue(registry.records[0].trusted)
        XCTAssertFalse(registry.records[0].enabled, "opt-in ext must default OFF")
        XCTAssertFalse(registry.records[0].isLive)
        XCTAssertNil(registry.route(query: "12+3"), "off opt-in ext must not route")

        // Turning it on persists across a fresh registry.
        try registry.setEnabled(true, id: "com.prosper.calc")
        XCTAssertTrue(registry.records[0].isLive)

        let registry2 = ExtensionRegistry(
            systemDir: systemRoot, userDir: userRoot, hostVersion: "2.0.0", defaults: defaults)
        registry2.discover()
        XCTAssertTrue(registry2.records[0].enabled, "enable must survive relaunch")

        // While ON it lives in the enabled set, not the disabled set.
        XCTAssertEqual(defaults.stringArray(forKey: "enabledExtensionIDs"), ["com.prosper.calc"])
        XCTAssertEqual(defaults.stringArray(forKey: "disabledExtensionIDs") ?? [], [])

        // And turning it back off persists too (inverse of the default).
        try registry2.setEnabled(false, id: "com.prosper.calc")
        let registry3 = ExtensionRegistry(
            systemDir: systemRoot, userDir: userRoot, hostVersion: "2.0.0", defaults: defaults)
        registry3.discover()
        XCTAssertFalse(registry3.records[0].enabled, "disable must survive relaunch")

        // Single-key invariant: a disabled opt-in ext is in NEITHER set — governed
        // solely by absence from the enabled set, never dead-weight in the disabled set.
        XCTAssertEqual(defaults.stringArray(forKey: "enabledExtensionIDs") ?? [], [])
        XCTAssertEqual(defaults.stringArray(forKey: "disabledExtensionIDs") ?? [], [])
    }

    // MARK: - #1440 settings_sections id "kit"

    private func sectionIDs(_ ids: [String]) throws -> Contributes? {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secs = ids.map { "[[contributes.settings_sections]]\nid = \"\($0)\"\ntitle = \"T\"\n" }.joined(separator: "\n")
        let toml = Self.sampleManifest.components(separatedBy: "[[contributes.settings_sections]]")[0] + secs
        _ = try writeExtension(in: dir, dirName: "ex", toml: toml)
        return try ExtensionLoader.load(directory: dir.appendingPathComponent("ex"), isSystem: false,
                                        hostVersion: "2.0.0").manifest.contributes
    }

    func testKitSectionIsDroppedAndTheRestLoads() throws {
        let c = try sectionIDs(["kit", "general"])
        XCTAssertEqual(c?.allSettingsSections.map(\.id), ["general"])
        XCTAssertEqual(c?.settingsSectionWarnings.count, 1)
        XCTAssertTrue(c?.settingsSectionWarnings.first?.contains("\"kit\"") == true)
    }

    func testKitLookalikeSectionIdsAreKept() throws {
        let c = try sectionIDs(["kit2", "Kit", " kit"])
        XCTAssertEqual(c?.allSettingsSections.map(\.id), ["kit2", "Kit", " kit"])
        XCTAssertEqual(c?.settingsSectionWarnings, [])
    }
}

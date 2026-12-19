import Foundation
import ProsperExtensions

// #2732 (engine step 14, phase 5): the themes live extensions contribute, as the app's Theme selector reads them
// (moved from ExtensionRegistry.swift unchanged).

extension ExtensionRegistry {
    /// All color themes contributed by live (enabled + trusted) extensions, as
    /// selector descriptors with their on-disk theme.json path. Pure manifest
    /// data — does not spawn any Lua VM. Feeds `ThemeStore.setAvailable`.
    func contributedThemes() -> [ThemeDescriptor] {
        var out: [ThemeDescriptor] = []
        for record in records where record.isLive {
            let dir = record.loaded.directory
            for t in record.manifest.contributes?.allThemes ?? [] {
                out.append(ThemeDescriptor(
                    id: t.id,
                    title: t.title,
                    appearance: ThemeAppearance(rawValue: t.appearance ?? "dark") ?? .dark,
                    extensionID: record.id,
                    jsonPath: dir.appending(path: t.path)))
            }
        }
        return out
    }

}

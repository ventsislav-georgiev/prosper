import Foundation

/// #2652 (docs/prosper-as-library.md section 2.4, step 1c): the engine's settings reader. The engine folders read a
/// setting here, from the host's store (`EngineHost.current.defaults`), instead of through a `Preferences.<accessor>`,
/// which reads the app's own store. Prosper's host passes Preferences.defaults, so every read returns what it did before.
///
/// One source per setting: the key name and the read rule (the value when the key is unset) live here, and the
/// Preferences accessor for the same setting reads through this type and keeps only its setter (trim, remove when
/// empty). Each engine folder's slice adds the settings it reads; EngineHostTests.testNoEngineFolderUsesAPreferencesAccessor
/// pins which folders are done (AgentPool so far) and the counts left in the others.
struct EngineSettings {
    /// The store read. Not Sendable (UserDefaults is not marked so); build one where it is read.
    let store: UserDefaults

    init(store: UserDefaults) { self.store = store }

    /// The host's store, read when asked: a host that swaps `EngineHost.current.defaults` is seen by the next read.
    static var current: EngineSettings { EngineSettings(store: EngineHost.current.defaults) }

    /// The key names, the same strings Preferences' accessors used before #2652.
    enum Key {
        static let agentIslandCodexCommand = "agentIslandCodexCommand"   // #1997
    }

    /// #1997: the Codex command words the New session form, sessions.new agent codex and the pool's Codex login run,
    /// as stored (trimmed by Preferences' setter). "" = unset: the caller runs plain `codex`.
    var agentIslandCodexCommand: String { store.string(forKey: Key.agentIslandCodexCommand) ?? "" }
}

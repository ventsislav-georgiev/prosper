import Foundation
import LuaRuntime

/// #3576: every JSON text a script hands to the app is read here. Foundation goes one call deeper for each array or object
/// inside another and has no look at the stack of its thread, and keys of one hash cost it the square of their number, with
/// no stop heard. So a text is looked at first: how long it is, and how deep, against the stack left where it is read.
/// host.json.decode takes longer texts and has its own way (`LuaRuntime.pushJSON(text:)`), with the same count of levels.
package enum ScriptJSON {
    /// The levels of a flat map: headers, a snippet, its arguments.
    package static let flat = 16
    /// Foundation reads no deeper.
    package static let deepest = 512
    /// What every thread holds wherever it stands: for a text that is read on another thread of 512 KB, where a refusal
    /// would count as an empty list and not as an error.
    package static let anyThread = 128
    package static let maxBytes = 1 << 20

    /// Why `text` is not read on this thread; nil: it is.
    package static func refusal(of text: String, deepest: Int = deepest) -> LuaRuntime.JSONRefusal? {
        guard text.utf8.count <= maxBytes else { return .tooLong }
        guard let depth = LuaRuntime.depth(ofJSON: text) else { return .malformed }
        return depth <= min(deepest, self.deepest, LuaRuntime.levelsLeftForJSON) ? nil : .tooDeep
    }

    /// The value of `text`, nil for a malformed or refused one.
    package static func object(_ text: String, deepest: Int = deepest) -> Any? {
        guard refusal(of: text, deepest: deepest) == nil else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    package static func decode<T: Decodable>(_ type: T.Type, _ text: String,
                                             userInfo: [CodingUserInfoKey: any Sendable] = [:]) throws -> T {
        if let why = refusal(of: text) {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "JSON of a script: \(why)"))
        }
        let decoder = JSONDecoder()
        decoder.userInfo = userInfo
        return try decoder.decode(type, from: Data(text.utf8))
    }

    /// #3596: the levels of a JSONValue from outside: a helper's line, the message sent to it, a session's row. One level
    /// takes two to three times the stack of CLUA_STACK_JSON_LEVEL; 512 KB hold these from any thread (LuaStackTests measures it).
    package static let outside = 64
    /// A request holds `args`, and those a message of `outside` levels: what a helper sent may go back to it.
    package static let envelope = outside + 2

    /// Bytes from outside that hold a JSONValue, looked at where they lie before anything decodes them. How long they may be
    /// is their reader's to say.
    package static func read<T: Decodable>(_ type: T.Type, _ data: Data,
                                           deepest: Int = outside) throws(LuaRuntime.JSONRefusal) -> T {
        guard let depth = LuaRuntime.depth(ofJSON: data) else { throw .malformed }
        guard depth <= deepest else { throw .tooDeep }
        do { return try JSONDecoder().decode(type, from: data) } catch { throw .malformed }
    }

    /// The host functions that take a JSON text: which argument, and how many levels. A text over the limits fails the call
    /// with an error before the function runs (`ExtensionHost.RetiredGate`); its reader looks again, on its own thread.
    package static let arguments: [String: (index: Int32, deepest: Int)] = [
        "__h_http_request": (3, flat), "__h_snippets_save": (1, flat), "__h_snippets_expand": (2, flat),
        "__h_snippets_set_config": (1, flat), "__h_quicklink_save": (1, flat),
        "__h_snippets_set_collections": (1, flat), "__h_snippets_set_ignored": (1, flat), "__h_files_search": (1, anyThread),
        "__h_window_open": (1, deepest), "__h_panel_open": (2, deepest), "__h_panel_update": (2, deepest),
        "__h_menubar_set": (2, deepest), "__h_dialog_prompt": (1, deepest), "__h_dialog_confirm": (1, deepest),
        "__h_config": (2, anyThread), "__h_keys_rules": (1, deepest), "__h_fallback_save": (1, flat),
    ]
}

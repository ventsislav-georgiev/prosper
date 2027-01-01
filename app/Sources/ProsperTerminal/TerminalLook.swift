import Darwin.crt_externs   // #3548: _NSGetEnviron
import Foundation
import GhosttyTerminal

// #2697 (docs/prosper-as-library.md section 3 step 6, phase 6c): the terminal's look, a value the host fills (Prosper
// from its theme and Settings in the app's AgentTerminalLook), and the one ghostty app's config rules every host shares:
// no key bindings inside libghostty but Ghostty's macOS text ones (the window owns Cmd keys, the view's Edit-menu actions
// own Cmd-C/V/A), OSC 52 reads denied and writes asked (the host view answers), no primary paste.

/// The colours, fonts and cursor a host hands the terminal. The default is libghostty's own look: no colour, font or
/// cursor line of the host's, so a host that fills nothing gets Ghostty's defaults.
public struct TerminalLook: Sendable {
    /// The theme's background and text colours and its 16-colour palette (index 0-15), drawn in `colourSpace`.
    public var background: String?
    public var foreground: String?
    public var palette: [String]
    /// Ghostty's window-colorspace ("display-p3", "srgb"); nil: libghostty's default.
    public var colourSpace: String?
    /// Config lines that replace the theme (Prosper: the colour lines of the user's own Ghostty config, #1456). Non-empty:
    /// no theme colours at all, so the host's colours never cover them.
    public var lines: [(key: String, value: String)]
    /// Ghostty's font-family; nil: libghostty's own font (what Ghostty draws). The size is the view's (`fontPoints`): a
    /// user's zoom changes it on the open surface.
    public var fontFamily: String?
    /// Ghostty's cursor-style ("block", "bar", "underline"); nil: libghostty's default.
    public var cursorStyle: String?

    public init(background: String? = nil, foreground: String? = nil, palette: [String] = [], colourSpace: String? = nil,
                 lines: [(key: String, value: String)] = [], fontFamily: String? = nil, cursorStyle: String? = nil) {
        self.background = background
        self.foreground = foreground
        self.palette = palette
        self.colourSpace = colourSpace
        self.lines = lines
        self.fontFamily = fontFamily
        self.cursorStyle = cursorStyle
    }

    /// The same look with no replacing lines (the theme's colours drawn).
    package var withoutLines: TerminalLook {
        var l = self
        l.lines = []
        return l
    }

    /// #2065: the backing scale of the window the terminals were last shown in. Under 2x (a non-Retina display) macOS
    /// draws no font smoothing and Ghostty's thin default strokes read faint, so the config adds font-thicken there;
    /// Retina keeps Ghostty's default (no line at all).
    /// shortcut: one value for the one ghostty app; terminals in two windows on screens of different scale share the
    /// last one's; per-window config would need a ghostty app per window.
    @MainActor package static var backing: CGFloat = 2
    package static func thicken(_ backing: CGFloat) -> Bool { backing < 2 }

    /// #1376: Ghostty's macOS default keybinds that only send text to the program (line kill, line start and end, word
    /// back and forward), kept after `keybind = clear`; its others (copy, paste, new window...) would bypass the window.
    package static let textKeybinds = [
        "super+backspace=text:\\x15", "super+arrow_left=text:\\x01", "super+arrow_right=text:\\x05",
        "alt+arrow_left=esc:b", "alt+arrow_right=esc:f",
    ]

    /// window-padding-x and -y in points: the fallback grid origin of a Cmd-click (#1682) and the marks' origin.
    package static let paddingX = 4, paddingY = 2

    /// A ghostty app on `look`, its generated config file already gone (QA #681 INFO-10).
    @MainActor package static func make(_ look: TerminalLook) -> TerminalController {
        // #2518: the first controller runs libghostty's runtime init, which sets LANG and LANGUAGE in this process
        // (every preferred language) when the host was started without LANG; every terminal, dch master and runner
        // shell spawned later inherits them. An English-first list is cut to its English entry (TerminalLanguage).
        let languageBefore = getenv("LANGUAGE").map { String(cString: $0) }
        let c = TerminalController(configuration: configuration(look.withoutLines), theme: theme(look.withoutLines))
        if let language = TerminalLanguage.fixed(before: languageBefore,
                                                 after: getenv("LANGUAGE").map { String(cString: $0) }) {
            setenv("LANGUAGE", language, 1)
        }
        _ = ownEnvironment
        dropConfigFile(c)
        refresh(c, look)
        return c
    }

    /// #3548: libghostty keeps the address and the length of this process's environment list from its first start, and
    /// reads it again for every new controller. A later `setenv` of a new name moves that list and frees the old one. So
    /// the library keeps the list as it is now, never freed, and the process goes on with a copy. Once, after the first start.
    @MainActor private static let ownEnvironment: Void = {
        guard let place = _NSGetEnviron(), let held = place.pointee else { return }
        var count = 0
        while held[count] != nil { count += 1 }
        // malloc, as setenv makes it: it may move or free this one.
        guard let room = malloc((count + 1) * MemoryLayout<UnsafeMutablePointer<CChar>?>.stride) else { return }
        let own = room.bindMemory(to: UnsafeMutablePointer<CChar>?.self, capacity: count + 1)
        for i in 0...count { own[i] = held[i].flatMap { strdup($0) } }
        place.pointee = own
    }()

    /// The config every terminal runs on: `look`'s lines, font and cursor first, so every rule below comes later and wins.
    package static func configuration(_ look: TerminalLook) -> TerminalConfiguration {
        TerminalConfiguration(startingFrom: .default) {
            // #1456: the user's colour lines first, so every line below comes later and wins.
            for c in look.lines { $0.withCustom(c.key, c.value) }
            if let font = look.fontFamily { $0.withCustom("font-family", font) }
            if let cursor = look.cursorStyle { $0.withCustom("cursor-style", cursor) }
            $0.withCustom("keybind", "clear")
            for bind in textKeybinds { $0.withCustom("keybind", bind) }
            $0.withCustom("clipboard-read", "deny")
            $0.withCustom("clipboard-write", "ask")
            // QA #681 INFO-2: the default primary-paste reads the system pasteboard straight through
            // GhosttyTerminal (its selection clipboard is the general one), past the host's pasteboard seam.
            $0.withCustom("middle-click-action", "ignore")
            $0.withCustom("copy-on-select", "false")
            $0.withCustom("macos-option-as-alt", "false")
            // Ghostty.app doubles precise (trackpad) deltas in its own view; the package passes them at 1x. Discrete wheels keep the default 3.
            $0.withCustom("mouse-scroll-multiplier", "precision:2")
            $0.withWindowPaddingX(paddingX)
            $0.withWindowPaddingY(paddingY)
        }
    }

    /// The theme: `look`'s colours, the same for light and dark (the host picks the variant by its own appearance).
    /// #1456: with replacing lines there is no theme, so the host's colours never cover them.
    package static func theme(_ look: TerminalLook) -> TerminalTheme {
        guard look.lines.isEmpty else { return TerminalTheme() }
        let colours = TerminalConfiguration {
            if let background = look.background { $0.withBackground(background) }
            if let foreground = look.foreground { $0.withForeground(foreground) }
            for (i, c) in look.palette.enumerated() { $0.withPalette(i, color: c) }
            if let space = look.colourSpace { $0.withCustom("window-colorspace", space) }
        }
        return TerminalTheme(light: colours, dark: colours)
    }

    /// A look change since the last attach: a reconfigure, no rebuild; each load's new config file is dropped before the
    /// next one is written. #1456: the base config stays; replacing lines (and a font or cursor) ride on an overlay with
    /// the rules repeated after them. A line libghostty refuses rolls the whole overlay back (TerminalController: any
    /// diagnostic fails a load), and the theme then keeps the look's colours: never a config without the rules.
    @MainActor package static func refresh(_ c: TerminalController, _ look: TerminalLook) {
        let plain = look.lines.isEmpty && look.fontFamily == nil && look.cursorStyle == nil
        let base = plain ? TerminalConfiguration() : configuration(look)
        // #2065: 1x only. #2075: faint (SGR 2) text's half-alpha thin strokes read too faint on 1x: 0.75. No minimum-contrast:
        // it snaps every cell under the ratio to white or black (borders, ANSI blue), not only the faint text (QA R2075 n1).
        let overlay = thicken(backing) ? base.fontThicken(true).custom("faint-opacity", "0.75") : base
        if c.setTerminalConfiguration(overlay) { dropConfigFile(c) }
        if c.setTheme(theme(c.terminalConfiguration == overlay ? look : look.withoutLines)) { dropConfigFile(c) }
    }

    /// QA #681 INFO-10: GhosttyTerminal writes each config it loads to $TMPDIR/<bundle id>/ghostty-config-
    /// <uuid>.conf and removes it only when the controller goes, which the host's shared one never does.
    /// ghostty_config_load_file has parsed it by now (TerminalController+Config.swift prepareConfig), and
    /// a later reconfigure writes a fresh one, so it goes at once. Only this controller's own file, found
    /// by its stored property: nil when a GhosttyTerminal bump renames it (the INFO-10 test then fails).
    @discardableResult
    @MainActor package static func dropConfigFile(_ c: TerminalController) -> URL? {
        let url = Mirror(reflecting: c).children.first { $0.label == "managedConfigURL" }?.value as? URL
        if let url { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

/// #2518: gettext's LANGUAGE for the shells under the host. libghostty-spm's TerminalLocaleEnvironment lists every
/// preferred language ("en_US.UTF-8:bg_BG.UTF-8" for en-US then bg-BG); English is the source language and ships no
/// catalog, so gettext falls through to the next one and git prints Bulgarian. An English-first list keeps only its
/// first entry; any other first language keeps the whole list.
package enum TerminalLanguage {
    /// The LANGUAGE to set after the runtime init, nil to leave it as it is. Nil when it was already set before
    /// (the user's own, or a later make()), when it is unset, when it is one entry, or when the first is not English.
    package static func fixed(before: String?, after: String?) -> String? {
        guard before == nil, let after else { return nil }
        let names = after.split(separator: ":", omittingEmptySubsequences: false)
        guard names.count > 1, let first = names.first, isEnglish(first) else { return nil }
        return String(first)
    }

    /// A gettext locale name's language part ("en" in en_US.UTF-8, en.UTF-8, en@latin) is "en".
    package static func isEnglish(_ name: Substring) -> Bool {
        name.prefix { $0 != "_" && $0 != "." && $0 != "@" } == "en"
    }
}

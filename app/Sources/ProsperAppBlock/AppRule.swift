import Foundation
import ProsperAppStageCore

/// #3460: what an agent may do in an app that is allowed (AppAllowed). It looks at nothing itself: AppScene says what is there,
/// only `places` follows links and only `opens` reads the type of a file. Asked before every act, also when the one before was allowed.
///
/// Names in the language of the person decide nothing alone. An English one can only make an answer stricter.
package struct AppRule: Sendable {
    static let finder = "com.apple.finder"
    private let places: AppPlaces, opens: AppOpens
    package init(places: AppPlaces = .live, opens: AppOpens = .live) { (self.places, self.opens) = (places, opens) }

    private enum Kind { case plain, dialog, files, print, share }

    package func judge(_ act: AppAct, _ scene: AppScene) -> AppRuling {
        let ruling = look(act, scene)
        // Two buttons without a name are told apart by their place alone, and a yes to one is none to the other.
        if case .ask = ruling, !Self.hasPlace(act, scene) { return .refused(.element) }
        return ruling
    }

    private static func hasPlace(_ act: AppAct, _ scene: AppScene) -> Bool {
        switch act {
        case .key, .menu, .text, .open: true
        case .click, .press, .value, .drag: scene.point != nil || scene.element.value?.facts.box != nil
        }
    }

    private func ask(_ kind: AppActAsk.Kind, _ at: Place, by: String? = nil, paths: [String] = [], unsure: [String] = []) -> AppRuling {
        .ask(AppActAsk(kind, at.act, at.scene, places, by: by, paths: paths, unsure: unsure))
    }

    private func look(_ act: AppAct, _ scene: AppScene) -> AppRuling {
        if case .open(let file) = act { return file.map { files([$0], Place(act: act, scene: scene, kind: .plain, isFinder: false)) } ?? .go }
        let kind: Kind
        switch scene.window {
        case .unread: return .refused(.window)
        case .none:   // an app can have a menu and no window
            guard act == .menu || Self.isKey(act) else { return .refused(.window) }
            kind = .plain
        case .known(let window):
            guard window.isOwn == true else { return .refused(window.isOwn == nil ? .window : .foreignWindow) }
            guard let found = Self.kind(window) else { return .refused(.window) }
            kind = found
        }
        let isFinder = scene.app.bundleID == Self.finder
        if isFinder, kind != .plain { return .refused(.finderDialog) }
        let at = Place(act: act, scene: scene, kind: kind, isFinder: isFinder)
        switch act {
        case .open: return .go
        case .menu: return menu(scene.menu, at)
        case .key(let key): return self.key(key, at)
        case .text(let hasReturn, let hasTab): return text(hasReturn, hasTab, at)
        case .value: return value(at)
        case .drag:
            if kind == .files { return .refused(.panel) }
            guard case .known(let goal) = scene.goal, goal.element != .unread, goal.point != nil || goal.element.value?.facts.box != nil else { return .refused(.element) }
            if isFinder { return ask(.drag, at) }
            return element(scene.element, .drag, at)
        case .click, .press: return element(scene.element, act, at)
        }
    }

    private struct Place { let act: AppAct, scene: AppScene, kind: Kind, isFinder: Bool }

    private static func isKey(_ act: AppAct) -> Bool { if case .key = act { true } else { false } }

    /// nil: it can be a panel, and nobody knows.
    private static func kind(_ window: AppWindowFacts) -> Kind? {
        guard window.facts.isKindKnown, let role = window.facts.role else { return nil }
        let isDialog = role == "AXSheet" || window.facts.subrole?.hasSuffix("Dialog") == true
        switch window.identifier {
        case .unread: return isDialog ? nil : .plain
        case .none: return isDialog ? .dialog : .plain
        case .known(let id):
            if ["open-panel", "save-panel"].contains(id) { return .files }
            let words = words(id)
            if !printing.isDisjoint(with: words) { return .print }
            if !sharing.isDisjoint(with: words) { return .share }
            return isDialog ? .dialog : .plain
        }
    }

    // MARK: keys

    /// What a key means whatever the layout is. nil: nobody knows.
    private static func sign(_ key: AppKey) -> String? {
        switch key.code {
        case 51, 117: return "delete"
        case 48: return "tab"
        case 49: return "space"
        case 53: return "escape"
        case 36, 76: return "return"
        case 123...126: return "arrow"
        default: break
        }
        guard let sign = key.character?.lowercased(), !sign.isEmpty else { return nil }
        if ["\u{8}", "\u{7F}"].contains(sign) { return "delete" }
        // With Command macOS takes the Latin letter of such a layout, which stands where it does on a US keyboard.
        return sign.allSatisfy(\.isASCII) ? sign : latin[key.code] ?? sign
    }
    private static let latin: [UInt8: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 18: "1",
        19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 31: "o", 32: "u", 34: "i", 35: "p", 37: "l", 38: "j", 40: "k", 45: "n", 46: "m",
    ]
    private static let functionKeys: Set<UInt8> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    /// Quits, hides or leaves the app, on the keyboard or as the key of a menu item.
    private static func leaving(_ key: AppKey) -> AppRefused? {
        let with = key.modifiers
        if with.contains(.control), functionKeys.contains(key.code) { return .leaves }   // Control-F2 leads into the menu bar
        guard with.contains(.command) else { return with == .control && sign(key) == "arrow" ? .leaves : nil }
        guard let sign = sign(key) else { return .key }
        switch sign {
        case "q": return .quit
        case "h", "m": return with == .command || with == [.command, .option] ? .hide : nil
        case "tab", "space": return .leaves
        case "escape", "d": return with == [.command, .option] ? .leaves : nil
        case _ where with.contains(.shift) && [20, 21, 22, 23].contains(key.code): return .leaves   // 3 to 6: pictures of the screen
        default: return nil
        }
    }

    private func key(_ key: AppKey, _ at: Place) -> AppRuling {
        if let why = Self.leaving(key) { return .refused(why) }
        let sign = Self.sign(key), with = key.modifiers, isCommand = with.contains(.command)
        if at.scene.element.value?.facts.isSecret == true, !(["tab", "escape"].contains(sign) && with.subtracting(.shift).isEmpty) { return .refused(.secret) }
        var ruling = AppRuling.go
        // The item that has this key can do more than the key says.
        switch at.scene.menu {
        case .known: ruling = menu(at.scene.menu, at, isByKey: true)
        case .unread: if isCommand || with.contains(.control) { return .refused(.menu) }
        case .none: break
        }
        if sign == "p", with == .command { ruling = ruling.and(ask(.print, at)) }
        if at.isFinder, isCommand, ruling == .go { ruling = finder(key, at) }   // else the item has asked
        switch sign {
        case "return": ruling = ruling.and(pressesDefault(at))
        case "space": ruling = ruling.and(pressesFocused(at))
        default: if at.kind == .files, isCommand, !Self.isFreeInPanel(key, sign, at) { ruling = ruling.and(.refused(.panel)) }
        }
        return ruling
    }

    /// In a list of files Command-Delete moves to the Trash also there.
    private static func isFreeInPanel(_ key: AppKey, _ sign: String?, _ at: Place) -> Bool {
        if sign == "arrow" { return true }
        guard let sign, key.modifiers == .command || key.modifiers == [.command, .shift] else { return false }
        if key.modifiers == .command, ["x", "v", "z"].contains(sign) { return isTyped(at.scene.element) }
        return (key.modifiers == .command ? ["a", "c", "f", "[", "]", "1", "2", "3", "4", "d", "."] : ["g", "h", "d", "o", "a", "u", "i", ".", ">"]).contains(sign)
    }

    private func pressesDefault(_ at: Place) -> AppRuling {
        if at.kind == .files { return files(at, by: Self.pressed(at.scene.window.value?.defaultButton.value)) }
        // In a text of many lines it is a new line.
        if at.scene.isInTextArea { return .go }
        let button: AppRuling = switch at.scene.window.value?.defaultButton {
        case nil, AppFact.none?: .go
        case let button?: element(button, .press("AXPress"), at)
        }
        return button.and(pressesFocused(at))
    }

    private func pressesFocused(_ at: Place) -> AppRuling {
        switch at.scene.element {
        case .unread: .refused(.element)
        case .none: at.kind == .print ? ask(.print, at) : at.kind == .share ? ask(.share, at) : .go
        case .known: Self.isTyped(at.scene.element) || at.isFinder ? .go : element(at.scene.element, .press("AXPress"), at)
        }
    }

    // MARK: text and values

    private static func isTyped(_ element: AppFact<AppElementFacts>) -> Bool { element.value?.facts.role.map(AppRole.typed.contains) == true }

    private func text(_ hasReturn: Bool, _ hasTab: Bool, _ at: Place) -> AppRuling {
        guard at.scene.element != .unread else { return .refused(.element) }
        if at.scene.element.value?.facts.isSecret == true { return .refused(.secret) }
        if at.kind != .plain {
            if hasReturn || hasTab { return .refused(.breaks) }
            return Self.isTyped(at.scene.element) ? .go : .refused(.notAField)
        }
        return hasReturn ? pressesDefault(at) : pressesFocused(at)   // a space presses a button too
    }

    private func value(_ at: Place) -> AppRuling {
        guard case .known(let element) = at.scene.element else { return .refused(.element) }
        if element.facts.isSecret { return .refused(.secret) }
        guard at.isFinder, !Self.isTyped(at.scene.element), !["AXSlider", "AXScrollBar"].contains(element.facts.role) else { return .go }
        return ask(.finder(element.facts.title ?? ""), at)
    }

    // MARK: elements

    /// Looking, selecting and going somewhere else in a list of files.
    private static let looks: Set = ["AXRow", "AXCell", "AXColumn", "AXStaticText", "AXImage", "AXTextField", "AXTextArea", "AXOutline", "AXList", "AXTable", "AXGrid",
                                     "AXBrowser", "AXScrollArea", "AXScrollBar", "AXValueIndicator", "AXDisclosureTriangle", "AXSplitter", "AXSplitGroup", "AXGroup",
                                     "AXTabGroup", "AXRadioButton", "AXWindow", "AXToolbar", "AXSlider"]
    private static let harmlessButtons: Set = ["AXSortButton", "AXCloseButton", "AXZoomButton", "AXFullScreenButton", "AXTabButton"]
    private static let harmlessActions: Set = ["AXPress", "AXOpen", "AXShowMenu", "AXConfirm", "AXCancel", "AXRaise", "AXIncrement", "AXDecrement", "AXScrollToVisible"]
    private static let buttons: Set = ["AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXImage", "AXGroup"]

    private func element(_ fact: AppFact<AppElementFacts>, _ act: AppAct, _ at: Place) -> AppRuling {
        let element: AppElementFacts
        switch fact {
        case .unread: return .refused(.element)
        case .none:   // a drawing without elements
            return switch at.kind {
            case .files: files(at)
            case .print: ask(.print, at)
            case .share: ask(.share, at)
            case .plain, .dialog: at.isFinder ? ask(.finder(""), at) : .go
            }
        case .known(let found): element = found
        }
        guard element.facts.isKindKnown, let role = element.facts.role else { return .refused(.element) }
        let subrole = element.facts.subrole ?? ""
        if ["AXMenuItem", "AXMenuBarItem", "AXMenuBar"].contains(role) {
            return at.scene.menu.value == nil ? .refused(.menu) : menu(at.scene.menu, at)
        }
        if subrole == "AXMinimizeButton" { return .refused(.hide) }
        let isButton = Self.buttons.contains(role) || role == "AXUnknown"
        if isButton, element.identifier == .unread { return .refused(.element) }
        if isButton, let id = element.identifier.value, let why = Self.leaving(id) { return .refused(why) }

        let by = Self.pressed(element)
        var ruling = AppRuling.go
        if isButton, !element.isCancel, let hands = Self.handsOut(element.identifier.value, element.facts.title) { ruling = ask(hands, at, by: by) }
        let isLook = Self.looks.contains(role) || Self.harmlessButtons.contains(subrole)
        let isKnownAction = if case .press(let action) = act { Self.harmlessActions.contains(action) } else { true }
        if at.isFinder, !isLook || !isKnownAction { ruling = ruling.and(ask(.finder(element.facts.title ?? ""), at)) }
        if at.isFinder, ruling == .go, act == .press("AXOpen") || Self.isDouble(act) { ruling = opening(element.file.value.map { AppSelection(paths: [$0]) }, at) }
        switch at.kind {
        case .files:
            let isPlainClick = act == .click(count: 1) || act == .press("AXPress") || act == .press("AXShowMenu") || act == .press("AXScrollToVisible")
            let isFree = element.isCancel || !element.isDefault && isPlainClick && (isLook || ["AXPopUpButton", "AXCheckBox", "AXComboBox"].contains(role))
            return isFree ? ruling : ruling.and(files(at, by: by))
        case .print, .share:
            if element.isCancel || !element.isDefault && !["AXButton", "AXMenuButton", "AXUnknown"].contains(role) { return ruling }
            return ruling.and(ask(at.kind == .print ? .print : .share, at, by: by))
        case .plain, .dialog: return ruling
        }
    }

    private static func isDouble(_ act: AppAct) -> Bool { if case .click(let count) = act { count > 1 } else { false } }

    private static func pressed(_ element: AppElementFacts?) -> String? {
        element.map { "It acts on \(AppActAsk.what(.known($0)) ?? "something without a name that Prosper can read")." }
    }

    // MARK: menus

    private func menu(_ fact: AppFact<AppMenuPath>, _ at: Place, isByKey: Bool = false) -> AppRuling {
        guard case .known(let path) = fact else { return .refused(.menu) }
        if path.place == .bar(0) { return .refused(.appleMenu) }
        // Services stands in the app's own menu under a name of any language, and Quit is the last item there.
        if path.place == .bar(1), path.items.count > 1 { return .refused(.services) }
        if path.place == .bar(1), path.items.last?.isLast == true { return .refused(.quit) }
        let by = path.items.isEmpty ? nil : "It chooses " + path.items.map { AppActAsk.name($0.title) }.joined(separator: ", ") + "."
        var ruling = AppRuling.go
        for item in path.items {
            if let key = item.key.value, let why = Self.leaving(key) { return .refused(why) }
            if let id = item.identifier.value, let why = Self.leaving(id) { return .refused(why) }
            if Self.words(item.title) == ["services"] { return .refused(.services) }
            guard item.identifier != .unread, item.key != .unread else { return .refused(.menu) }
            let isPrint = item.key.value.map { Self.sign($0) == "p" && $0.modifiers == .command } == true
            if let hands = isPrint ? .print : Self.handsOut(item.identifier.value, item.title) { ruling = ruling.and(ask(hands, at, by: by)) }
        }
        guard let item = path.items.last else { return ruling }
        if at.isFinder {
            if case .known(let key) = item.key {
                ruling = ruling.and(finder(key, title: item.title, at, isContext: path.place == .context))
            } else if ![.bar(4), .bar(5)].contains(path.place) {   // View and Go
                ruling = ruling.and(ask(.finder(item.title), at))
            }
        }
        if isByKey { return ruling }   // the key has its own list for panels
        return switch at.kind {
        case .files: path.place == .popUp ? ruling : ruling.and(.refused(.panel))
        case .print: ruling.and(ask(.print, at, by: by))   // its PDF list can send
        case .share: ruling.and(ask(.share, at, by: by))
        case .plain, .dialog: ruling
        }
    }

    private static let printing: Set = ["print", "printing", "printer"], sharing: Set = ["share", "sharing", "airdrop"]

    /// By what the program calls it inside: "terminate:", "hideOtherApplications:", "performMiniaturize:".
    private static func leaving(_ identifier: String) -> AppRefused? {
        let words = Set(words(identifier))
        if !words.isDisjoint(with: ["terminate", "quit"]) { return .quit }
        if !words.isDisjoint(with: ["miniaturize", "minimize"]) || ["hide:", "hideOtherApplications:", "unhideAllApplications:"].contains(identifier) { return .hide }
        return words.contains("services") ? .services : nil
    }

    private static func handsOut(_ identifier: String?, _ title: String?) -> AppActAsk.Kind? {
        let id = Set(words(identifier ?? "")), title = words(title ?? ""), first = title.count <= 3 ? title.first ?? "" : ""
        if !printing.isDisjoint(with: id) || printing.contains(first) { return .print }
        return !sharing.isDisjoint(with: id) || sharing.contains(first) ? .share : nil
    }

    /// "NSSharingMenu" is ns, sharing, menu.
    static func words(_ name: String) -> [String] {
        var words: [String] = [], word = "", signs = Array(name.prefix(200))[...]
        while let sign = signs.popFirst() {
            let isNew = sign.isUppercase && (word.last?.isLowercase == true || word.last?.isUppercase == true && signs.first?.isLowercase == true)
            if !sign.isLetter || isNew, !word.isEmpty {
                words.append(word.lowercased())
                word = ""
            }
            if sign.isLetter { word.append(sign) }
        }
        return word.isEmpty ? words : words + [word.lowercased()]
    }

    // MARK: Finder

    private static let freeInFinder: [(with: StageModifiers, signs: Set<String>)] = [
        (.command, ["o", "n", "t", "w", "f", "i", "j", "y", "a", "c", "r", "1", "2", "3", "4", "[", "]", "`", ".", ",", "+", "-", "=", "arrow", "p"]),
        ([.command, .shift], ["c", "d", "h", "o", "a", "u", "i", "r", "f", "g", "p", "t", "[", "]", "{", "}", ".", ">", "`", "~", "arrow"]),
        ([.command, .option], ["l", "p", "s", "t", "w", "i", "y", "f", "arrow"]),
        ([.command, .control], ["f", "arrow", "0", "1", "2", "3", "4", "5", "6"]),
    ]

    /// nil: it only looks, selects or goes somewhere. All that is not known as harmless asks.
    private static func finderAct(_ key: AppKey, title: String? = nil) -> AppActAsk.Kind? {
        let sign = sign(key) ?? "", with = key.modifiers
        if sign == "delete", with.contains(.command) { return with.contains(.shift) ? .emptyTrash : with.contains(.option) ? .deleteNow : .trash }
        if sign == "v", with.contains(.command) { return with.contains(.option) ? .moveHere : .paste }
        if sign == "e", with == .command { return .eject }
        if freeInFinder.contains(where: { $0.with == with && $0.signs.contains(sign) }) { return nil }
        let names = [(StageModifiers.control, "Control-"), (.option, "Option-"), (.shift, "Shift-"), (.command, "Command-")]
        return .finder(title ?? names.filter { with.contains($0.0) }.map(\.1).joined() + sign.capitalized)
    }

    private func finder(_ key: AppKey, title: String? = nil, _ at: Place, isContext: Bool = false) -> AppRuling {
        guard let kind = Self.finderAct(key, title: title) else {
            // Command-Down opens as Command-O does, and with Option or Control in another window.
            guard key.modifiers.contains(.command), key.code == 125 || key.modifiers == .command && Self.sign(key) == "o" else { return .go }
            // A context menu can be about a file that is not selected.
            if at.scene.selection == .none, !isContext { return .go }
            return opening(isContext ? nil : at.scene.selection.value, at)
        }
        // Where nobody knows what would be pasted, a yes could not name it.
        if [.paste, .moveHere].contains(kind), at.scene.clipboard == .unread { return .refused(.clipboard) }
        return ask(kind, at)
    }

    /// What Finder opens: a folder and a document are free, a program and what may be one are asked. nil: nobody knows what.
    private func opening(_ files: AppSelection?, _ at: Place) -> AppRuling {
        if files?.total == 0 { return .go }
        guard let files, let paths = files.paths, paths.count == files.total else { return ask(.program, at) }
        var asked: [String] = [], unsure: [String] = []
        for path in paths {
            let real = places.found(path), kind = real.map(opens.kind) ?? .unknown
            if kind == .harmless { continue }
            asked.append(real ?? path)
            if kind == .unknown { unsure.append(real ?? path) }
        }
        return asked.isEmpty ? .go : ask(.program, at, paths: asked, unsure: unsure)
    }

    // MARK: files

    private func files(_ at: Place, by: String? = nil) -> AppRuling { files(at.scene.paths.value ?? [], at, by: by) }

    private func files(_ paths: [String], _ at: Place, by: String? = nil) -> AppRuling {
        guard !paths.isEmpty else { return .refused(.path) }
        var outside: [String] = []
        for path in paths {
            switch places.judge(path, in: at.scene.folder) {
            case .inside: continue
            case .outside(let real): outside.append(real)
            case .unknown: return .refused(.path)
            }
        }
        if outside.count > AppActAsk.mostNames { return .refused(.manyPaths) }
        return outside.isEmpty ? .go : ask(.files, at, by: by, paths: outside)
    }
}

import Foundation
@testable import ProsperAppBlock
import ProsperAppStageCore
import XCTest

/// #3460: what an agent may do in an allowed app. Made-up facts only; the one real thing is a folder of the row itself.
final class AppBlockRuleTests: XCTestCase {
    private let rule = AppRule(places: AppPlaces { $0.hasPrefix("/gone") ? nil : $0.replacingOccurrences(of: "/Users/example/api/out", with: "/Users/example/other") })
    private let home = "/Users/example/api"

    private func element(_ role: String, _ title: String? = nil, subrole: String? = nil, id: AppFact<String> = .none, isDefault: Bool = false, isCancel: Bool = false) -> AppFact<AppElementFacts> {
        var facts = AppFacts(role: role, subrole: subrole)
        facts.title = title
        return .known(AppElementFacts(facts, identifier: id, isDefault: isDefault, isCancel: isCancel))
    }
    private func window(_ role: String = "AXWindow", subrole: String? = "AXStandardWindow", id: AppFact<String> = .none, isOwn: Bool? = true,
                        button: AppFact<AppElementFacts> = .none) -> AppFact<AppWindowFacts> {
        var facts = AppFacts(role: role, subrole: subrole)
        facts.title = "Notes"
        return .known(AppWindowFacts(facts, identifier: id, isOwn: isOwn, defaultButton: button))
    }
    private func scene(_ app: String = "com.example.notes", _ change: (inout AppScene) -> Void = { _ in }) -> AppScene {
        var scene = AppScene(app: .made(bundleID: app, team: AppWho.apple), appName: "Notes", folder: home)
        (scene.window, scene.element, scene.menu) = (window(), element("AXTextArea"), .none)
        change(&scene)
        return scene
    }
    private func finder(_ change: (inout AppScene) -> Void = { _ in }) -> AppScene {
        scene("com.apple.finder") {
            $0.selection = .known(AppSelection(["a.txt", "b.txt"]))
            $0.element = self.element("AXRow")
            change(&$0)
        }
    }
    private func key(_ code: UInt8, _ sign: String?, _ with: StageModifiers = .command) -> AppAct { .key(AppKey(code: code, character: sign, modifiers: with)) }
    private func item(_ title: String, id: AppFact<String> = .none, key: AppFact<AppKey> = .none, isLast: Bool = false) -> AppMenuItem {
        AppMenuItem(title, identifier: id, key: key, isLast: isLast)
    }
    private func choose(_ place: AppMenuPath.Place, _ items: AppMenuItem..., in scene: AppScene) -> AppRuling {
        var scene = scene
        scene.menu = .known(AppMenuPath(place, items))
        return rule.judge(.menu, scene)
    }
    private func kind(_ ruling: AppRuling) -> AppActAsk.Kind? { if case .ask(let ask) = ruling { ask.kind } else { nil } }

    // MARK: leaving the app

    func testTheKeysThatLeaveTheAppAreRefused() {
        let rows: [(AppAct, AppRefused)] = [
            (key(12, "q"), .quit), (key(0, "q"), .quit), (key(12, "Q", [.command, .shift]), .quit), (key(12, "й"), .quit),
            (key(4, "h"), .hide), (key(4, "h", [.command, .option]), .hide), (key(46, "m"), .hide), (key(46, "m", [.command, .option]), .hide),
            (key(48, "\t"), .leaves), (key(48, "\t", [.command, .shift]), .leaves), (key(49, " "), .leaves), (key(49, " ", [.command, .option]), .leaves),
            (key(53, nil, [.command, .option]), .leaves), (key(2, "d", [.command, .option]), .leaves), (key(20, "§", [.command, .shift]), .leaves), (key(20, "\"", [.command, .shift]), .leaves),
            (key(120, nil, .control), .leaves), (key(126, nil, .control), .leaves),
            (key(12, nil), .key),
        ]
        for (act, why) in rows { XCTAssertEqual(rule.judge(act, scene()), .refused(why), "\(act)") }
        for act in [key(12, "a"), key(1, "s"), key(4, "h", [.command, .shift]), key(12, "q", []), key(48, nil, []), key(53, nil, []), key(126, nil, [])] {
            XCTAssertEqual(rule.judge(act, scene()), .go, "\(act)")
        }
        XCTAssertTrue(AppRefused.quit.words.contains("app.close") && AppRefused.hide.words.contains("app.close"))
    }

    func testTheSameInTheMenuUnderAnyTitle() {
        let quit = AppFact.known(AppKey(code: 12, character: "q", modifiers: .command)), notes = scene()
        XCTAssertEqual(choose(.bar(3), item("Beenden", key: quit), in: notes), .refused(.quit))
        XCTAssertEqual(choose(.bar(3), item("Beenden", id: .known("terminate:")), in: notes), .refused(.quit))
        XCTAssertEqual(choose(.bar(1), item("Beenden", isLast: true), in: notes), .refused(.quit))
        XCTAssertEqual(choose(.bar(6), item("x", id: .known("performMiniaturize:")), in: notes), .refused(.hide))
        XCTAssertEqual(choose(.bar(1), item("x", id: .known("hideOtherApplications:")), in: notes), .refused(.hide))
        XCTAssertEqual(choose(.bar(0), item("x"), in: notes), .refused(.appleMenu))
        XCTAssertEqual(choose(.bar(0), in: notes), .refused(.appleMenu), "also only opening it")
        XCTAssertEqual(choose(.bar(2), item("x", id: .unread), in: notes), .refused(.menu))
        XCTAssertEqual(choose(.bar(2), item("x", key: .unread), in: notes), .refused(.menu))
        XCTAssertEqual(choose(.bar(2), item("Save", id: .known("saveDocument:")), in: notes), .go)
        XCTAssertEqual(choose(.bar(1), item("Settings…"), in: notes), .go)
        XCTAssertEqual(rule.judge(.menu, scene { $0.menu = .unread }), .refused(.menu))
        XCTAssertEqual(rule.judge(.click(count: 1), scene { $0.element = self.element("AXMenuItem"); $0.menu = .known(AppMenuPath(.bar(0), [])) }), .refused(.appleMenu))
        XCTAssertEqual(rule.judge(.click(count: 1), scene { $0.element = self.element("AXMenuItem") }), .refused(.menu))
    }

    func testAnotherKeyForQuitIsRefusedToo() {
        let moved = scene { $0.menu = .known(AppMenuPath(.bar(2), [self.item("x", id: .known("terminate:"))])) }
        XCTAssertEqual(rule.judge(key(40, "k"), moved), .refused(.quit))
        XCTAssertEqual(rule.judge(key(40, "k"), scene { $0.menu = .unread }), .refused(.menu))
    }

    func testServicesAreRefused() {
        XCTAssertEqual(choose(.bar(1), item("Dienste"), item("x"), in: scene()), .refused(.services))
        XCTAssertEqual(choose(.context, item("Services"), item("x"), in: scene()), .refused(.services))
    }

    func testTheMinimizeButtonIsRefused() {
        XCTAssertEqual(rule.judge(.click(count: 1), scene { $0.element = self.element("AXButton", subrole: "AXMinimizeButton") }), .refused(.hide))
        XCTAssertEqual(rule.judge(.press("AXPress"), scene { $0.element = self.element("AXButton", subrole: "AXCloseButton") }), .go)
    }

    // MARK: what is not known

    func testWhatCannotBeReadIsNeverFree() {
        let click = AppAct.click(count: 1)
        XCTAssertEqual(rule.judge(click, scene { $0.window = .unread }), .refused(.window))
        XCTAssertEqual(rule.judge(click, scene { $0.window = .none }), .refused(.window))
        XCTAssertEqual(rule.judge(click, scene { $0.window = self.window(isOwn: nil) }), .refused(.window))
        XCTAssertEqual(rule.judge(click, scene { $0.window = self.window(isOwn: false) }), .refused(.foreignWindow))
        XCTAssertEqual(rule.judge(click, scene { $0.window = self.window("AXSheet", id: .unread) }), .refused(.window))
        XCTAssertEqual(rule.judge(click, scene { $0.element = .unread }), .refused(.element))
        XCTAssertEqual(rule.judge(click, scene { $0.element = self.element("AXButton", id: .unread) }), .refused(.element))
        XCTAssertEqual(rule.judge(click, scene { var facts = AppFacts(role: "AXButton"); facts.isKindKnown = false; $0.element = .known(AppElementFacts(facts)) }), .refused(.element))
        XCTAssertEqual(rule.judge(.text(hasReturn: false, hasTab: false), scene { $0.element = .unread }), .refused(.element))
        XCTAssertEqual(rule.judge(.value, scene { $0.element = .none }), .refused(.element))
        XCTAssertEqual(rule.judge(click, scene { $0.element = .none }), .go, "a drawing, in a window that is no dialog")
        XCTAssertEqual(rule.judge(key(1, "s"), scene { $0.window = .none }), .go, "an app without a window has a menu")
    }

    func testAPasswordFieldIsNeverTypedInto() {
        let field = scene { $0.element = self.element("AXTextField", subrole: "AXSecureTextField") }
        for act in [AppAct.text(hasReturn: false, hasTab: false), .value, key(0, "a", []), key(9, "v")] { XCTAssertEqual(rule.judge(act, field), .refused(.secret), "\(act)") }
        for act in [key(48, nil, []), key(48, nil, .shift), key(53, nil, []), .click(count: 1)] { XCTAssertEqual(rule.judge(act, field), .go, "\(act)") }
    }

    // MARK: Finder

    func testFinderLooksSelectsOpensAndRenamesFreely() {
        for act in [key(31, "o"), key(125, nil), key(18, "1"), key(3, "f"), key(36, nil, []), key(49, nil, []), key(125, nil, []), .click(count: 1), .click(count: 2), .text(hasReturn: true, hasTab: false)] {
            XCTAssertEqual(rule.judge(act, finder()), .go, "\(act)")
        }
        XCTAssertEqual(rule.judge(.value, finder { $0.element = self.element("AXTextField") }), .go)
        XCTAssertEqual(choose(.bar(4), item("x"), in: finder()), .go)
    }

    func testFinderAsksBeforeItDeletesOrMoves() {
        let rows: [(AppAct, AppActAsk.Kind)] = [
            (key(51, nil), .trash), (key(51, nil, [.command, .option]), .deleteNow), (key(51, nil, [.command, .shift]), .emptyTrash), (key(9, "v"), .paste),
            (key(9, "v", [.command, .option]), .moveHere), (key(14, "e"), .eject), (key(6, "z"), .finder("Command-Z")), (.drag, .drag),
        ]
        for (act, what) in rows { XCTAssertEqual(kind(rule.judge(act, finder())), what, "\(act)") }
        let trash = AppKey(code: 51, character: "\u{8}", modifiers: .command)
        XCTAssertEqual(kind(choose(.bar(2), item("x", key: .known(trash)), in: finder())), .trash)
        XCTAssertEqual(kind(choose(.context, item("Move to Trash"), in: finder())), .finder("Move to Trash"))
        for role in ["AXButton", "AXPopUpButton", "AXCheckBox", "AXMenuButton"] {
            XCTAssertEqual(kind(rule.judge(.click(count: 1), finder { $0.element = self.element(role, "x") })), .finder("x"), role)
        }
        XCTAssertEqual(kind(rule.judge(.value, finder { $0.element = self.element("AXPopUpButton", "Read only") })), .finder("Read only"), "rights")
        XCTAssertEqual(kind(rule.judge(.press("AXDelete"), finder())), .finder(""))
        XCTAssertEqual(rule.judge(key(51, nil), scene()), .go, "in another app it is a line of text")
    }

    func testFindersDialogsAreThePersons() {
        for act in [AppAct.click(count: 1), key(36, nil, []), .text(hasReturn: false, hasTab: false)] {
            XCTAssertEqual(rule.judge(act, finder { $0.window = self.window(subrole: "AXDialog") }), .refused(.finderDialog))
        }
        XCTAssertEqual(AppRefused.finderDialog.code, "needs_person")
    }

    func testTheNamesOfWhatIsSelected() {
        func said(_ selection: AppFact<AppSelection>) -> String? {
            guard case .ask(let ask) = rule.judge(key(51, nil), finder { $0.selection = selection }) else { return nil }
            return ask.sentences.first
        }
        XCTAssertEqual(said(.known(AppSelection(["a”b\n", "c"]))), "Selected: “a'b”, “c”.")
        XCTAssertEqual(said(.known(AppSelection((1...11).map(String.init)))), "Selected: “1”, “2”, “3”, “4”, “5”, “6”, “7”, “8” and 3 more.")
        XCTAssertEqual(said(.known(AppSelection(["a"], total: 40))), "Selected: “a” and 39 more.")
        XCTAssertEqual(said(.unread), "Prosper cannot tell what is selected.")
        XCTAssertEqual(said(.none), "Nothing is selected.")
    }

    // MARK: print and share

    func testPrintingAndSharingAskAndNameWhatGoesWhere() {
        guard case .ask(let print) = rule.judge(key(35, "p"), scene { $0.target = .known("Office") }) else { return XCTFail("printing is free") }
        XCTAssertEqual(print.kind, .print)
        XCTAssertEqual(print.title, "Let the agent print from “Notes”?")
        XCTAssertEqual(print.sentences, ["The window is “Notes”.", "The printer is “Office”."])
        guard case .ask(let share) = choose(.bar(2), item("Teilen", id: .known("shareMenu")), item("Mail"), in: scene()) else { return XCTFail("sharing is free") }
        XCTAssertEqual(share.kind, .share)
        XCTAssertEqual(share.sentences.last, "Prosper cannot tell which receiver it is.")
        XCTAssertEqual(kind(choose(.bar(2), item("Drucken", key: .known(AppKey(code: 35, character: "p", modifiers: .command))), in: scene())), .print)
        XCTAssertEqual(kind(rule.judge(.click(count: 1), scene { $0.element = self.element("AXButton", id: .known("NSSharingButton")) })), .share)
        XCTAssertEqual(kind(rule.judge(key(36, nil, []), scene { $0.window = self.window("AXSheet", button: self.element("AXButton", "Print")); $0.element = self.element("AXTextField") })), .print)
        let panel = scene { $0.window = self.window("AXSheet", id: .known("print-panel")); $0.element = self.element("AXButton", isDefault: true) }
        XCTAssertEqual(kind(rule.judge(.press("AXPress"), panel)), .print)
        XCTAssertEqual(rule.judge(.click(count: 1), scene { $0.element = self.element("AXButton", "Fingerprint"); }), .go)
    }

    @MainActor func testAYesIsForOneActOnly() {
        var now = ContinuousClock.now
        let passes = AppPasses { now }
        let asked = rule.judge(key(35, "p"), scene()), other = rule.judge(key(51, nil), finder())
        guard case .ask(let ask) = asked else { return XCTFail("printing is free") }
        XCTAssertEqual(passes.settle(asked), asked, "nobody said yes")
        passes.give(ask)
        XCTAssertEqual(passes.settle(.refused(.quit)), .refused(.quit))
        XCTAssertEqual(passes.settle(asked), .go)
        XCTAssertEqual(passes.settle(asked), asked, "the next print asks again")
        passes.give(ask)
        XCTAssertEqual(passes.settle(other), other)
        XCTAssertEqual(passes.settle(asked), asked, "another question ended it")
        passes.give(ask)
        now += AppPasses.time
        XCTAssertEqual(passes.settle(asked), asked, "too late")
        passes.give(ask)
        passes.end()
        XCTAssertEqual(passes.settle(asked), asked)
        guard case .ask(let one) = rule.judge(key(51, nil), finder()) else { return XCTFail("the Trash is free") }
        passes.give(one)
        let more = rule.judge(key(51, nil), finder { $0.selection = .known(AppSelection(["a.txt", "c.txt"])) })
        XCTAssertEqual(passes.settle(more), more, "something else is selected now")
    }

    // MARK: files

    private func panel(_ paths: AppFact<[String]>, _ change: (inout AppScene) -> Void = { _ in }) -> AppScene {
        scene {
            ($0.window, $0.paths) = (self.window(subrole: "AXDialog", id: .known("open-panel")), paths)
            $0.element = self.element("AXButton", "Open", isDefault: true)
            change(&$0)
        }
    }

    func testTheLastClickInAPanelGoesByThePath() {
        for act in [AppAct.click(count: 1), .press("AXPress"), key(36, nil, [])] {
            XCTAssertEqual(rule.judge(act, panel(.known([home + "/a.txt"]))), .go)
            guard case .ask(let ask) = rule.judge(act, panel(.known([home + "/a.txt", "/Users/example/b.txt"]))) else { return XCTFail("\(act) is free") }
            XCTAssertEqual(ask.kind, .files)
            XCTAssertEqual(ask.sentences, ["“/Users/example/b.txt”", "The folder of its session is “\(home)”."])
            for unread in [AppFact<[String]>.unread, .none, .known([]), .known(["/gone/a"]), .known(["a.txt"])] { XCTAssertEqual(rule.judge(act, panel(unread)), .refused(.path), "\(unread)") }
        }
        let row = panel(.unread) { $0.element = self.element("AXRow") }
        XCTAssertEqual(rule.judge(.click(count: 1), row), .go, "only selected")
        XCTAssertEqual(rule.judge(.click(count: 2), row), .refused(.path))
        XCTAssertEqual(rule.judge(.click(count: 1), panel(.unread) { $0.element = self.element("AXButton", isCancel: true) }), .go)
        XCTAssertEqual(rule.judge(.click(count: 1), panel(.unread) { $0.element = self.element("AXButton", "New Folder") }), .refused(.path))
        XCTAssertEqual(rule.judge(.click(count: 1), panel(.known([home])) { $0.window = self.window(id: .known("save-panel"), isOwn: false) }), .refused(.foreignWindow))
        XCTAssertEqual(rule.judge(.click(count: 1), panel(.known((1...9).map { "/tmp/\($0)" }))), .refused(.manyPaths))
        XCTAssertEqual(AppRefused.path.code, "needs_person")
    }

    func testTwoQuestionsAreAskedAsOne() {
        let out = "/Users/example/b.txt", both = panel(.known([out])) { $0.element = self.element("AXButton", "Share", isDefault: true) }
        guard case .ask(let ask) = rule.judge(.click(count: 1), both) else { return XCTFail("it is free") }
        XCTAssertEqual(ask.kind, .share)
        XCTAssertTrue(ask.sentences.contains("“\(out)”"), "a yes to sharing alone would hide the file")
        let trash = AppKey(code: 51, character: nil, modifiers: .command), menu = AppMenuPath(.bar(2), [item("x", key: .known(trash))])
        guard case .ask(let one) = rule.judge(.key(trash), finder { $0.menu = .known(menu) }) else { return XCTFail("the Trash is free") }
        XCTAssertEqual(one.sentences, ["Selected: “a.txt”, “b.txt”.", "The window is “Notes”."], "the key and its item are one act")
    }

    func testInAPanelTheKeysOfFinderAreThePersons() {
        let list = panel(.known([home + "/a"])) { $0.element = self.element("AXOutline") }
        XCTAssertEqual(rule.judge(key(51, nil), list), .refused(.panel))
        XCTAssertEqual(rule.judge(key(9, "v"), list), .refused(.panel))
        XCTAssertEqual(rule.judge(key(9, "v"), panel(.unread) { $0.element = self.element("AXTextField") }), .go)
        XCTAssertEqual(rule.judge(key(5, "g", [.command, .shift]), list), .go)
        XCTAssertEqual(rule.judge(.drag, list), .refused(.panel))
        XCTAssertEqual(choose(.context, item("x"), in: list), .refused(.panel))
        XCTAssertEqual(rule.judge(.text(hasReturn: true, hasTab: false), panel(.known([home])) { $0.element = self.element("AXTextField") }), .refused(.breaks))
        XCTAssertEqual(rule.judge(.text(hasReturn: false, hasTab: false), list), .refused(.notAField))
    }

    func testOpeningAnAppWithAFile() {
        let fresh = AppScene(app: .made(bundleID: "com.example.notes", team: "T"), appName: "Notes", folder: home)
        XCTAssertEqual(rule.judge(.open(file: nil), fresh), .go)
        XCTAssertEqual(rule.judge(.open(file: home + "/a.txt"), fresh), .go)
        for path in ["/Users/example/b.txt", "/Users/example/api-2/b.txt", home + "/out/b.txt"] { XCTAssertEqual(kind(rule.judge(.open(file: path), fresh)), .files, path) }
        XCTAssertEqual(rule.judge(.open(file: "/gone/b.txt"), fresh), .refused(.path))
        for folder in [nil, "/", "api", "/gone"] {
            let other = AppScene(app: fresh.app, appName: "Notes", folder: folder)
            XCTAssertEqual(kind(rule.judge(.open(file: home + "/a.txt"), other)), .files, folder ?? "none")
        }
    }

    func testLinksAreFollowed() throws {
        let top = tempDir(), work = top.appendingPathComponent("work"), other = top.appendingPathComponent("other"), files = FileManager.default
        for dir in [work, other] { try files.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data().write(to: work.appendingPathComponent("in.txt"))
        try Data().write(to: other.appendingPathComponent("out.txt"))
        try files.createSymbolicLink(at: work.appendingPathComponent("link"), withDestinationURL: other)
        try files.createSymbolicLink(at: work.appendingPathComponent("link.txt"), withDestinationURL: other.appendingPathComponent("out.txt"))
        try files.createSymbolicLink(at: work.appendingPathComponent("nowhere"), withDestinationURL: other.appendingPathComponent("new.txt"))
        try files.createSymbolicLink(at: top.appendingPathComponent("same"), withDestinationURL: work)
        let places = AppPlaces.live
        func judge(_ path: String, in folder: String = work.path) -> AppPlaces.Answer { places.judge(path, in: folder) }
        for path in ["in.txt", "new.txt"] { XCTAssertEqual(judge(work.path + "/" + path), .inside, path) }
        XCTAssertEqual(judge(top.path + "/same/in.txt"), .inside)
        XCTAssertEqual(judge(work.path + "/in.txt", in: top.path + "/same"), .inside)
        for path in ["link/out.txt", "link/new.txt", "link.txt", "../other/out.txt", "link/../other/out.txt"] {
            guard case .outside(let real) = judge(work.path + "/" + path) else { XCTFail(path); continue }
            XCTAssertTrue(real.contains("/other/"), path)
        }
        for path in ["nowhere", "no/new.txt", "no/..", "new/"] { XCTAssertEqual(judge(work.path + "/" + path), .unknown, path) }
    }

    func testEveryAnswerHasItsWords() {
        XCTAssertEqual(Set(AppRefused.allCases.map(\.words)).count, AppRefused.allCases.count)
        for why in AppRefused.allCases { XCTAssertEqual(why.error.code, why.isPersons ? "needs_person" : "refused") }
    }
}

import CoreGraphics
import Foundation
import XCTest
@testable import ProsperAppBlock

/// #3063: AppReader on a made-up program (AppBlockTree). Nothing here asks the Accessibility service.
final class AppBlockReaderTests: XCTestCase {
    private func failure<T>(_ work: () async throws -> T) async -> AppReadFailure? {
        do { _ = try await work(); return nil } catch { return error as? AppReadFailure }
    }

    // MARK: the walk

    func testNodesHaveTheShapeOfWebSnapshot() async throws {
        let box = MadeUpElement("AXCheckBox", "Wrap"), off = MadeUpElement("AXButton", "Save"), field = MadeUpElement("AXTextField", "Name", value: "Ada")
        box.value = .number(1)
        off.facts.enabled = false
        field.facts.focused = true
        let press = MadeUpElement("AXGroup", "Card", [.text("inside")])
        press.actions = ["AXPress"]
        let tree = MadeUpTree([box, off, field, press, MadeUpElement("AXGroup", nil, [.text("deep")])])
        let shown = try await tree.reader().snapshot(), nodes = shown.nodes, n = shown.snapshot
        XCTAssertEqual(nodes.map(\.role), ["window", "checkbox", "button", "textbox", "clickable", "text", "text"])
        XCTAssertEqual(nodes.map(\.depth), [0, 1, 1, 1, 1, 2, 1], "a group without a name is no level")
        XCTAssertEqual(nodes.map(\.ref), (1...7).map { "s\(n):e\($0)" })
        XCTAssertEqual(nodes.first { $0.role == "checkbox" }?.checked, true)
        XCTAssertEqual(nodes.first { $0.role == "button" }?.disabled, true)
        XCTAssertEqual(nodes.first { $0.role == "textbox" }?.value, "Ada")
        XCTAssertEqual(nodes.first { $0.role == "textbox" }?.focused, true)
        XCTAssertEqual(nodes.last?.text, "deep")
        XCTAssertEqual(nodes.last?.box, AppBox(CGRect(x: 10, y: 20, width: 30, height: 10)), "in the window's points")
        XCTAssertEqual(shown.title, "Notes")
        XCTAssertFalse(shown.truncated)
        XCTAssertFalse(tree.wasOnMain)
        XCTAssertEqual(tree.queues, ["eu.illegible.prosper.app-reader"])
    }

    func testATreeThatContainsItselfIsReadOnce() async throws {
        let group = MadeUpElement("AXGroup", "Loop"), button = MadeUpElement("AXButton", "One")
        let tree = MadeUpTree([group, button])
        group.lists[.children] = [button, group, tree.window]
        let shown = try await tree.reader().snapshot()
        XCTAssertEqual(shown.nodes.compactMap(\.label), ["Notes", "Loop", "One"])
        XCTAssertFalse(shown.truncated)
        XCTAssertLessThan(tree.asked, 10)
    }

    func test5001ElementsEndAt5000AndSaySo() async throws {
        let tree = MadeUpTree((0..<5_000).map { MadeUpElement("AXButton", "b\($0)") })
        let shown = try await tree.reader().snapshot()
        XCTAssertEqual(shown.nodes.count, 500)
        XCTAssertEqual(shown.left.nodes, 4_500)
        XCTAssertEqual(shown.left.elements, 1)
        XCTAssertEqual(shown.left.stopped, "elements")
        XCTAssertTrue(shown.truncated)
        XCTAssertEqual(tree.asked, 5_001, "5,000 elements and once more the window for its place")
        let covers = try await tree.reader().secrets()
        XCTAssertTrue(covers.isEnough, "a look for covers goes further")
        tree.window.lists[.children]? += (0..<15_000).map { _ in MadeUpElement("AXButton") }
        let secrets = try await tree.reader().secrets()
        XCTAssertFalse(secrets.isEnough, "the one left out may be a password field")
    }

    func testTheTimeEndsTheWalk() async throws {
        let tree = MadeUpTree((0..<100).map { _ in MadeUpElement("AXButton", "b") })
        tree.cost = .milliseconds(200)
        let begin = tree.now, shown = try await tree.reader().snapshot()
        XCTAssertEqual(shown.left.stopped, "time")
        XCTAssertGreaterThan(shown.left.elements, 80)
        XCTAssertLessThan(tree.now - begin, .seconds(6))
    }

    func testAHangingProgramCostsOneLimit() async throws {
        for place in [0, 20] {
            let buttons = (0..<40).map { MadeUpElement("AXButton", "b\($0)") }, tree = MadeUpTree(buttons), reader = tree.reader()
            let before = try await reader.snapshot()
            for button in buttons[place...] { button.failure = .unresponsive }
            if place == 0 { tree.window.failure = .unresponsive }
            let begin = tree.now, why = await failure { try await reader.snapshot() }
            XCTAssertEqual(why, .unresponsive)
            XCTAssertEqual(why?.code, "unresponsive")
            XCTAssertEqual(tree.hung, 1)
            XCTAssertLessThan(tree.now - begin, .seconds(1.1))
            buttons.forEach { $0.failure = nil }
            tree.window.failure = nil
            let ref = try XCTUnwrap(before.nodes.last?.ref), spot = try await reader.locate(ref)
            XCTAssertEqual(spot.element, .init(try XCTUnwrap(buttons.last)), "the refs from before stay")
        }
    }

    func testTheProgramEndsDuringTheWalk() async throws {
        let tree = MadeUpTree((0..<40).map { MadeUpElement("AXButton", "b\($0)") }), reader = tree.reader()
        tree.beforeFacts = { if $0 == 10 { tree.isThere = false } }
        let why = await failure { try await reader.snapshot() }
        XCTAssertEqual(why, .ended)
        XCTAssertEqual(tree.asked, 10, "nothing is asked after its end")
        let later = await failure { try await reader.windows() }
        XCTAssertEqual(later?.code, "gone")
    }

    func testOneElementThatFailsIsCountedAndTheRestIsRead() async throws {
        let odd = MadeUpElement("AXButton", "odd"), gone = MadeUpElement("AXButton", "gone")
        (odd.failure, gone.failure) = (.unread, .gone)
        let tree = MadeUpTree([odd, gone, MadeUpElement("AXButton", "fine")])
        let shown = try await tree.reader().snapshot()
        XCTAssertEqual(shown.nodes.last?.label, "fine")
        XCTAssertEqual(shown.left.unread, 1)
        XCTAssertTrue(shown.truncated)
        let secrets = try await tree.reader().secrets()
        XCTAssertEqual(secrets.places, [.unknown], "what could not be read may be a password field")
    }

    // MARK: tables, find, under

    private func table(_ count: Int, seen: Range<Int>?) -> MadeUpElement {
        let rows = (0..<count).map { MadeUpElement("AXRow", nil, [.text("row \($0)")]) }, table = MadeUpElement("AXTable", "Files", rows)
        table.lists[.rows] = rows
        if let seen { table.lists[.visibleRows] = Array(rows[seen]) }
        table.links[.header] = MadeUpElement("AXGroup", nil, [MadeUpElement("AXButton", "Name")])
        return table
    }

    func testATableOf10000RowsTellsThe20InView() async throws {
        let tree = MadeUpTree([table(10_000, seen: 300..<320)]), shown = try await tree.reader().snapshot()
        XCTAssertEqual(shown.nodes.filter { $0.role == "row" }.count, 20)
        XCTAssertEqual(shown.nodes.compactMap(\.text).first, "row 300")
        XCTAssertEqual(shown.nodes.first { $0.role == "table" }?.more, 9_980)
        XCTAssertEqual(shown.left.rows, 9_980)
        XCTAssertFalse(shown.truncated)
        XCTAssertTrue(shown.nodes.contains { $0.label == "Name" }, "the header")
        XCTAssertLessThan(tree.asked, 60)
    }

    func testATableThatDoesNotSayWhatIsInViewGivesItsFirst100() async throws {
        let tree = MadeUpTree([table(1_000, seen: nil)]), shown = try await tree.reader().snapshot()
        XCTAssertEqual(shown.nodes.filter { $0.role == "row" }.count, 100)
        XCTAssertEqual(shown.left.rows, 900)
        let secrets = try await tree.reader().secrets()
        XCTAssertFalse(secrets.isEnough, "a row in view may not have been read")
    }

    func testFindLooksOutsideTheViewWithinTheLimit() async throws {
        let tree = MadeUpTree([table(10_000, seen: 300..<320)])
        let near = try await tree.reader().snapshot(find: "  ROW  1500 ")
        XCTAssertEqual(near.nodes.compactMap(\.text), ["row 1500"])
        let far = try await tree.reader().snapshot(find: "row 9000")
        XCTAssertEqual(far.nodes, [])
        XCTAssertEqual(far.left.stopped, "elements")
        XCTAssertGreaterThan(far.left.rows, 5_000)
        XCTAssertTrue(far.truncated)
    }

    func testUnderReadsOnePartOnly() async throws {
        let tree = MadeUpTree([MadeUpElement("AXGroup", "Left", [MadeUpElement("AXButton", "A")]), MadeUpElement("AXButton", "B")]), reader = tree.reader()
        let ref = try await reader.snapshot().nodes.first { $0.label == "Left" }?.ref
        let part = try await reader.snapshot(under: XCTUnwrap(ref))
        XCTAssertEqual(part.nodes.compactMap(\.label), ["Left", "A"])
        XCTAssertEqual(part.nodes.map(\.depth), [0, 1])
        let old = await failure { try await reader.snapshot(under: ref) }
        XCTAssertEqual(old, .stale, "the part gave new refs")
    }

    func testMaxCountsWhatIsLeft() async throws {
        let shown = try await MadeUpTree((0..<10).map { .text("t\($0)") }).reader().snapshot(max: 4)
        XCTAssertEqual(shown.nodes.count, 4)
        XCTAssertEqual(shown.left.nodes, 7)
    }

    func testTheAnswerIsValidJSONOfAtMost64KB() async throws {
        let long = String(repeating: "\"/é", count: 170), tree = MadeUpTree((0..<1_500).map { _ in .text(long) }), reader = tree.reader()
        let shown = try await reader.snapshot(max: 2_000), data = try JSONEncoder().encode(shown)
        XCTAssertLessThanOrEqual(data.count, 64 * 1024)
        XCTAssertGreaterThan(data.count, 60 * 1024)
        XCTAssertEqual(try JSONDecoder().decode(AppSnapshot.self, from: data), shown)
        XCTAssertEqual(shown.left.nodes, 1_501 - shown.nodes.count)
        XCTAssertTrue(shown.truncated)
        let cut = await failure { try await reader.locate("s\(shown.snapshot):e\(shown.nodes.count + 1)") }
        XCTAssertEqual(cut, .stale, "what was not told has no ref")
    }

    func testTextOfTheProgramIsCleanedAndCut() async throws {
        let tree = MadeUpTree([MadeUpElement("AXButton", "a\u{202E}b\u{0007}\n\tc\u{200B}"), .text(String(repeating: "x", count: 10_000))])
        tree.window.facts.title = "T\u{2066}i\u{1B}tle"
        let shown = try await tree.reader().snapshot()
        XCTAssertEqual(shown.title, "Title")
        XCTAssertEqual(shown.nodes.first { $0.role == "button" }?.label, "ab c")
        XCTAssertEqual(shown.nodes.last?.text, String(repeating: "x", count: 499) + "…")
    }

    func testOddPlacesAndNumbersDoNotTrap() async throws {
        let slider = MadeUpElement("AXSlider", "Size", box: CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1))
        slider.value = .number(.infinity)
        let shown = try await MadeUpTree([slider]).reader().snapshot()
        XCTAssertNil(shown.nodes.last?.box)
        XCTAssertEqual(shown.nodes.last?.value, "inf")
        XCTAssertNoThrow(try JSONEncoder().encode(shown))
    }

    // MARK: password fields

    func testAPasswordFieldIsNeverAskedForItsValue() async throws {
        let bySubrole = MadeUpElement("AXTextField", "Password", subrole: "AXSecureTextField", value: "hunter2", [.text("hunter2")])
        let byRole = MadeUpElement("AXSecureTextField", "PIN", value: "1234"), unsure = MadeUpElement("AXTextField", "Code", value: "9999")
        unsure.facts.isKindKnown = false
        bySubrole.letters = 7
        var deep = bySubrole
        for _ in 0..<50 { deep = MadeUpElement("AXGroup", nil, [deep]) }
        let name = MadeUpElement("AXTextField", "Name", value: "Ada", box: CGRect(x: 110, y: 300, width: 30, height: 10)), tree = MadeUpTree([deep, byRole, unsure, name]), reader = tree.reader()
        let shown = try await reader.snapshot()
        _ = try await reader.snapshot(find: "hunter2")
        let last = try await reader.snapshot()
        _ = try await reader.secrets()
        for field in [bySubrole, byRole, unsure] { XCTAssertFalse(tree.wasValueAsked(field)) }
        XCTAssertEqual(tree.valuesOf.count, 3, "the plain field, once in each snapshot")
        let secret = shown.nodes.filter { $0.secret == true }
        XCTAssertEqual(secret.map(\.role), ["password field", "password field", "textbox"])
        XCTAssertEqual(secret.map(\.filled), [true, nil, nil], "only what the program says without the value")
        XCTAssertTrue(secret.allSatisfy { $0.ref == nil && $0.value == nil && $0.text == nil })
        let text = String(decoding: try JSONEncoder().encode(shown), as: UTF8.self)
        XCTAssertFalse(text.contains("hunter2") || text.contains("1234") || text.contains("9999"))
        let i = try XCTUnwrap(last.nodes.firstIndex { $0.secret == true }), why = await failure { try await reader.locate("s\(last.snapshot):e\(i + 1)") }
        XCTAssertEqual(why, .secret)
        XCTAssertEqual(why?.code, "refused")
    }

    func testThePlacesOfPasswordFields() async throws {
        let known = MadeUpElement("AXTextField", subrole: "AXSecureTextField", box: CGRect(x: 110.5, y: 220, width: 80, height: 20))
        let tree = MadeUpTree([MadeUpElement("AXGroup", nil, [known])])
        let one = try await tree.reader().secrets()
        XCTAssertEqual(one, AppSecrets(window: 1, size: CGSize(width: 400, height: 300), places: [.at(CGRect(x: 10.5, y: 20, width: 80, height: 20))], isComplete: true))
        XCTAssertTrue(one.isEnough)
        tree.window.lists[.children]?.append(MadeUpElement("AXTextField", subrole: "AXSecureTextField", box: nil))
        let two = try await tree.reader().secrets()
        XCTAssertEqual(two.places.last, .unknown)
        XCTAssertFalse(two.isEnough)
        XCTAssertEqual(tree.valuesOf, [], "this look asks no value of anything")
    }

    func testAWindowThatMovesDuringTheLookMakesNoPlaceCertain() async throws {
        let tree = MadeUpTree([MadeUpElement("AXTextField", subrole: "AXSecureTextField")])
        tree.beforeFacts = { if $0 == 3 { tree.window.facts.box?.origin.x += 40 } }
        let secrets = try await tree.reader().secrets()
        XCTAssertFalse(secrets.isEnough)
    }

    // MARK: refs

    func testAnOldRefIsAConflict() async throws {
        let tree = MadeUpTree([MadeUpElement("AXButton", "Save")]), reader = tree.reader()
        let old = try await reader.snapshot().nodes.last?.ref, new = try await reader.snapshot().nodes.last?.ref
        let other = try await tree.reader().snapshot().nodes.last?.ref
        let spot = try await reader.locate(XCTUnwrap(new))
        XCTAssertEqual(spot.box, CGRect(x: 10, y: 20, width: 30, height: 10))
        for ref in [old, other, "s1", "s99999999999:e1", ""] {
            let why = await failure { try await reader.locate(ref ?? "") }
            XCTAssertEqual(why, .stale)
            XCTAssertEqual(why?.code, "conflict")
        }
        await reader.forget()
        let after = await failure { try await reader.locate(new ?? "") }
        XCTAssertEqual(after, .stale)
    }

    func testARefIsGoodOnlyWithTheSameRoleInTheSameWindow() async throws {
        let button = MadeUpElement("AXButton", "Save"), tree = MadeUpTree([button]), reader = tree.reader()
        let ref = try await reader.snapshot().nodes.last?.ref ?? "", other = MadeUpElement("AXWindow", "Other"), group = MadeUpElement("AXGroup")
        button.links[.window] = other
        let moved = await failure { try await reader.locate(ref) }
        XCTAssertEqual(moved, .replaced)
        button.links[.window] = nil
        button.links[.parent] = group
        let nowhere = await failure { try await reader.locate(ref) }
        XCTAssertEqual(nowhere, .replaced)
        group.links[.parent] = tree.window
        _ = try await reader.locate(ref)   // it names no window, but is inside this one
        button.facts.role = "AXLink"
        let changed = await failure { try await reader.locate(ref) }
        XCTAssertEqual(changed, .replaced)
        button.failure = .gone
        let gone = await failure { try await reader.locate(ref) }
        XCTAssertEqual(gone?.code, "conflict")
        button.failure = nil
        button.facts = AppFacts(role: "AXButton", subrole: "AXSecureTextField")
        let secret = await failure { try await reader.locate(ref) }
        XCTAssertEqual(secret, .secret)
        button.facts.subrole = nil
        let asked = tree.questions, still = await failure { try await reader.locate(ref) }
        XCTAssertEqual(still, .secret, "#3111: once it was one")
        XCTAssertEqual(tree.questions, asked)
    }

    func testAnElementInASheetMayNameEither() async throws {
        let button = MadeUpElement("AXButton", "OK"), sheet = MadeUpElement("AXSheet", "Sure?", [button]), tree = MadeUpTree([sheet]), reader = tree.reader()
        let ref = try await reader.snapshot().nodes.last?.ref ?? ""
        for home in [sheet, tree.window] {
            button.links[.window] = home
            _ = try await reader.locate(ref)
        }
        let windows = try await reader.windows()
        XCTAssertEqual(windows.windows.map(\.role), ["window", "sheet"])
        XCTAssertEqual(windows.windows.map(\.title), ["Notes", "Sure?"])
        XCTAssertEqual(windows.windows.first?.focused, true)
        let inside = try await reader.snapshot(window: windows.windows.last?.window)
        XCTAssertEqual(inside.nodes.compactMap(\.label), ["Sure?", "OK"])
        let none = await failure { try await reader.snapshot(window: 77) }
        XCTAssertEqual(none, .noWindow)
    }

    // MARK: Electron

    func testAnElectronProgramIsWokenOnceAndPutBack() async throws {
        let tree = MadeUpTree([MadeUpElement("AXGroup")]), reader = tree.reader(isElectron: true)
        tree.onManual = { isOn throws(AppAskFailure) in
            if isOn { tree.window.lists[.children] = (0..<250).map { MadeUpElement("AXButton", "b\($0)") } }
            return !isOn   // some versions say no though they do it
        }
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.nodes.count, 251)
        tree.window.lists[.children] = []
        _ = try await reader.snapshot()
        XCTAssertEqual(tree.manual, [true], "once, also when it is empty again")
        let isBack = await reader.close()
        XCTAssertTrue(isBack)
        await reader.close()
        XCTAssertEqual(tree.manual, [true, false])
        let why = await failure { try await reader.snapshot() }
        XCTAssertEqual(why, .ended)
    }

    func testOnlyANearlyEmptyElectronProgramIsWoken() async throws {
        let plain = MadeUpTree([]), full = MadeUpTree((0..<40).map { _ in MadeUpElement("AXButton", "b") })
        for (tree, isElectron) in [(plain, false), (full, true)] {
            let reader = tree.reader(isElectron: isElectron)
            _ = try await reader.snapshot()
            await reader.close()
            XCTAssertEqual(tree.manual, [])
        }
    }

    func testAnElectronProgramThatStaysEmptyCostsTheWaitOnce() async throws {
        let tree = MadeUpTree([]), reader = tree.reader(isElectron: true), begin = tree.now
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.nodes.count, 1)
        XCTAssertLessThan(tree.now - begin, .seconds(5.5))
        let second = tree.now
        _ = try await reader.snapshot()
        XCTAssertLessThan(tree.now - second, .seconds(0.1))
    }

    func testTheBundleSaysWhetherItIsElectron() throws {
        let app = tempDir().appendingPathComponent("Made Up.app"), frameworks = app.appendingPathComponent("Contents/Frameworks")
        try FileManager.default.createDirectory(at: frameworks, withIntermediateDirectories: true)
        XCTAssertFalse(AppReader<MadeUpTree>.hasElectron(app))
        try FileManager.default.createDirectory(at: frameworks.appendingPathComponent("Electron Framework.framework"), withIntermediateDirectories: true)
        XCTAssertTrue(AppReader<MadeUpTree>.hasElectron(app))
    }

    func testNoTestAsksARealProgram() {
        XCTAssertTrue(AXProgram(pid: getpid(), start: 0) == nil)
    }

    // MARK: changes

    func testChangesNameWhatIsOther() async throws {
        let name = MadeUpElement("AXTextField", "Name", value: "Ada"), old = MadeUpElement("AXButton", "Old"), still = MadeUpElement("AXButton", "Still")
        let tree = MadeUpTree([name, old, still]), reader = tree.reader()
        let first = try await reader.snapshot(), before = await reader.last
        name.value = .text("Bob")
        still.facts.box = CGRect(x: 0, y: 0, width: 5, height: 5)
        tree.window.lists[.children] = [name, still, MadeUpElement("AXButton", "New")]
        let second = try await reader.snapshot(), after = await reader.last
        let changes = try XCTUnwrap(AppChanges.between(XCTUnwrap(before), XCTUnwrap(after)))
        XCTAssertEqual(changes.added.map(\.label), ["New"])
        XCTAssertEqual(changes.changed.map(\.value), ["Bob"], "another place alone is no change")
        XCTAssertEqual(changes.gone, [first.nodes.first { $0.label == "Old" }?.ref].compactMap { $0 })
        XCTAssertEqual([changes.base, changes.snapshot], [first.snapshot, second.snapshot])
        XCTAssertFalse(changes.truncated)
        still.facts.focused = true
        _ = try await reader.snapshot()
        let last = await reader.last, focus = try XCTUnwrap(AppChanges.between(XCTUnwrap(after), XCTUnwrap(last)))
        XCTAssertEqual(focus.changed.map(\.focused), [true])
        _ = try await reader.snapshot(find: "New")
        let part = await reader.last
        XCTAssertTrue(AppChanges.between(try XCTUnwrap(last), try XCTUnwrap(part)) == nil, "another part")
    }

    func testChangesEndAtTheirLimits() async throws {
        let tree = MadeUpTree([]), reader = tree.reader()
        _ = try await reader.snapshot()
        let before = await reader.last
        for (words, most) in [("b", 60), (String(repeating: "y", count: 499), 40)] {
            tree.window.lists[.children] = (0..<100).map { _ in MadeUpElement("AXButton", words) }
            _ = try await reader.snapshot()
            let after = await reader.last, changes = try XCTUnwrap(AppChanges.between(XCTUnwrap(before), XCTUnwrap(after)))
            XCTAssertTrue(changes.truncated)
            XCTAssertLessThanOrEqual(changes.added.count, most)
            XCTAssertGreaterThan(changes.added.count, 20)
            XCTAssertLessThanOrEqual(try JSONEncoder().encode(changes).count, 16 * 1024)
        }
    }
}

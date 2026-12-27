import CoreGraphics
import Foundation
import XCTest
@testable import ProsperAppBlock

/// #3111: what was a password field once stays one, and a look for covers says when it is not complete. On the made-up program
/// (AppBlockTree) only; nothing here asks the Accessibility service.
final class AppBlockMemoryTests: XCTestCase {
    private static let word = "hunter2"
    private static let spot = CGRect(x: 110, y: 220, width: 100, height: 20)

    private func failure<T>(_ work: () async throws -> T) async -> AppReadFailure? {
        do { _ = try await work(); return nil } catch { return error as? AppReadFailure }
    }

    private func secure(_ box: CGRect? = AppBlockMemoryTests.spot) -> MadeUpElement {
        MadeUpElement("AXTextField", "Password", subrole: "AXSecureTextField", value: Self.word, box: box, [.text(Self.word)])
    }

    private func plain(_ title: String = "New", _ box: CGRect? = AppBlockMemoryTests.spot) -> MadeUpElement { MadeUpElement("AXTextField", title, value: Self.word, box: box) }

    private func at(_ dx: CGFloat, _ dy: CGFloat = 0) -> CGRect { Self.spot.offsetBy(dx: dx, dy: dy) }

    private func json(_ value: some Encodable) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }

    /// As "show password" does in a browser: the same element.
    private func reveal(_ field: MadeUpElement) { field.facts.subrole = nil }

    // MARK: the same element

    func testAFieldThatIsShownStaysSecret() async throws {
        let field = secure(), group = MadeUpElement("AXGroup", "Login", [field]), tree = MadeUpTree([group]), reader = tree.reader()
        _ = try await reader.snapshot()
        reveal(field)
        let shown = try await reader.snapshot(), i = try XCTUnwrap(shown.nodes.firstIndex { $0.secret == true }), node = shown.nodes[i]
        XCTAssertEqual(node.role, "password field")
        XCTAssertEqual(node.label, "Password")
        XCTAssertTrue(node.ref == nil && node.value == nil && node.text == nil)
        XCTAssertFalse(try json(shown).contains(Self.word), "not from the text inside the field either")
        let why = await failure { try await reader.locate("s\(shown.snapshot):e\(i + 1)") }
        XCTAssertEqual(why, .secret)
        let found = try await reader.snapshot(find: Self.word)
        XCTAssertEqual(found.nodes, [])
        let group2 = try await reader.snapshot().nodes.first { $0.role == "group" }?.ref
        let under = try await reader.snapshot(under: XCTUnwrap(group2))
        XCTAssertEqual(under.nodes.map(\.secret), [nil, true])
        let covers = try await reader.secrets()
        XCTAssertEqual(covers.places, [.at(CGRect(x: 10, y: 20, width: 100, height: 20))])
        XCTAssertTrue(covers.isEnough)
        XCTAssertEqual(tree.valuesOf, [], "its value was never asked")
    }

    func testEveryKindOfLookRemembers() async throws {
        for kind in ["secrets", "under", "locate"] {
            let field = kind == "locate" ? plain("Password") : secure(), group = MadeUpElement("AXGroup", "Login", kind == "under" ? [] : [field])
            let tree = MadeUpTree([group]), reader = tree.reader()
            if kind == "secrets" { _ = try await reader.secrets() } else {
                let first = try await reader.snapshot()
                if kind == "under" {
                    group.lists[.children] = [field]
                    _ = try await reader.snapshot(under: XCTUnwrap(first.nodes.last?.ref))
                } else {
                    field.facts.subrole = "AXSecureTextField"
                    let why = await failure { try await reader.locate(first.nodes.last?.ref ?? "") }
                    XCTAssertEqual(why, .secret)
                }
            }
            reveal(field)
            let shown = try await reader.snapshot()
            XCTAssertFalse(try json(shown).contains(Self.word), kind)
            XCTAssertEqual(shown.nodes.last?.secret, true, kind)
        }
    }

    /// The element is the program's: nobody can tell that it means another field by now.
    func testAnElementUsedForAnotherFieldStaysSecret() async throws {
        let field = secure(), tree = MadeUpTree([field]), reader = tree.reader()
        _ = try await reader.snapshot()
        field.facts = AppFacts(role: "AXTextField")
        (field.facts.title, field.facts.box) = ("City", at(0, 100))
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.nodes.last?.secret, true)
        XCTAssertFalse(tree.wasValueAsked(field))
        field.facts.role = "AXButton"
        field.facts.title = Self.word
        let button = try await reader.snapshot()
        XCTAssertFalse(try json(button).contains(Self.word), "the title of a button can be the text")
    }

    func testTheWordsOfItsParentsAreNotTold() async throws {
        let field = secure(), inner = MadeUpElement("AXGroup", "Password \(Self.word)", [field]), row = MadeUpElement("AXButton", Self.word, [inner])
        let tree = MadeUpTree([row, MadeUpElement("AXButton", "Save")]), reader = tree.reader()
        inner.facts.title = "Password"
        row.facts.title = "Login"
        _ = try await reader.snapshot()
        reveal(field)
        (inner.facts.title, row.facts.title) = ("Password \(Self.word)", Self.word)
        let shown = try await reader.snapshot()
        XCTAssertFalse(try json(shown).contains(Self.word))
        XCTAssertEqual(shown.nodes.compactMap(\.label), ["Notes", "Password", "Save"])
        for max in [500, 1] {
            let found = try await reader.snapshot(max: max, find: Self.word)
            XCTAssertEqual(found.nodes, [])
            XCTAssertEqual(found.left.nodes, 0, "a count would tell it too")
        }
        field.failure = .unread   // nobody can say what it is now
        let unread = try await reader.snapshot()
        XCTAssertFalse(try json(unread).contains(Self.word))
    }

    func testChangesNeverShowTheText() async throws {
        let field = secure(), tree = MadeUpTree([field]), reader = tree.reader()
        _ = try await reader.snapshot()
        var before = try unwrapped(await reader.last)
        reveal(field)
        for next in [field, plain()] {
            tree.window.lists[.children] = [next]
            _ = try await reader.snapshot()
            let after = try unwrapped(await reader.last), changes = try XCTUnwrap(AppChanges.between(before, after))
            XCTAssertFalse(try json(changes).contains(Self.word))
            XCTAssertFalse(changes.added.contains { $0.ref != nil } || changes.changed.contains { $0.ref != nil })
            before = after
        }
    }

    private func unwrapped<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }

    // MARK: another element in its place

    func testANewFieldAtThePlaceIsSecret() async throws {
        // Half of the smaller one is enough; beside it, or over it by less, is another field.
        for (box, isSecret) in [(at(0), true), (at(50), true), (at(51), false), (at(0, 30), false), (at(0).insetBy(dx: 40, dy: 5), true)] {
            let tree = MadeUpTree([secure()]), reader = tree.reader(), new = plain("New", box)
            _ = try await reader.snapshot()
            tree.window.lists[.children] = [new]
            let shown = try await reader.snapshot()
            XCTAssertEqual(shown.nodes.last?.secret, isSecret ? true : nil, "\(box)")
            XCTAssertEqual(tree.wasValueAsked(new), !isSecret)
            XCTAssertEqual(try json(shown).contains(Self.word), !isSecret)
            new.facts.box = at(0, 200)
            let covers = try await reader.secrets()
            XCTAssertEqual(covers.places.count, isSecret ? 1 : 0, "it is remembered itself, wherever it goes")
        }
    }

    func testAFieldThatWasThereBeforeIsNotASuccessor() async throws {
        let name = MadeUpElement("AXTextField", "Name", value: "Ada", box: at(0, 100)), tree = MadeUpTree([name, secure()]), reader = tree.reader()
        _ = try await reader.snapshot()
        name.facts.box = at(0)
        tree.window.lists[.children] = [name]
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.nodes.last?.value, "Ada")
    }

    /// The program has both, one over the other, and the plain one comes first in its list.
    func testATwinListedBeforeThePasswordFieldIsNotTold() async throws {
        let twin = plain(), tree = MadeUpTree([twin, secure()])
        let shown = try await tree.reader().snapshot()
        XCTAssertFalse(try json(shown).contains(Self.word))
        XCTAssertEqual(shown.nodes.map(\.secret), [nil, true, true])
    }

    func testAFieldWithoutAPlaceCountsAsSecretBesideARememberedOne() async throws {
        let nowhere = plain("New", nil), other = MadeUpTree([nowhere]), alone = try await other.reader().snapshot()
        XCTAssertNil(alone.nodes.last?.secret, "no password field, nothing to fear")
        let tree = MadeUpTree([secure()]), reader = tree.reader(), hidden = plain("New", CGRect.zero)
        _ = try await reader.snapshot()
        let nowhere2 = plain("New", nil)
        tree.window.lists[.children]? += [nowhere2, hidden]
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.nodes.map(\.secret), [nil, true, true, true])
        XCTAssertEqual(tree.valuesOf, [])
        let covers = try await reader.secrets()
        XCTAssertFalse(covers.isEnough)
    }

    func testAnotherWindowIsNotTouched() async throws {
        let field = secure(), tree = MadeUpTree([field]), reader = tree.reader(), new = plain("Name")
        _ = try await reader.snapshot()
        let other = MadeUpElement("AXWindow", "Other", box: CGRect(x: 100, y: 200, width: 400, height: 300), [new])
        tree.app.lists[.windows] = [tree.window, other]
        let number = try await reader.windows().windows.last?.window, shown = try await reader.snapshot(window: number)
        XCTAssertEqual(shown.nodes.last?.value, Self.word)
    }

    /// The place counts from the sheet, whichever window the look began at.
    func testASheetIsTheSameFromBothWindows() async throws {
        let sheet = MadeUpElement("AXSheet", "Sign in", box: CGRect(x: 105, y: 210, width: 200, height: 100), [secure()])
        let tree = MadeUpTree([sheet]), reader = tree.reader(), new = plain()
        _ = try await reader.snapshot()
        sheet.lists[.children] = [new]
        let number = try await reader.windows().windows.last?.window, shown = try await reader.snapshot(window: number)
        XCTAssertEqual(shown.nodes.map(\.secret), [nil, true])
        XCTAssertEqual(tree.valuesOf, [])
    }

    // MARK: forgetting

    func testACompleteLookWithoutATextFieldForgetsThePlace() async throws {
        let odd = MadeUpElement("AXButton", "odd"), tree = MadeUpTree([secure()]), reader = tree.reader()
        for (isComplete, count) in [(false, 1), (true, 0)] {
            tree.window.lists[.children] = [secure()]
            _ = try await reader.snapshot()
            odd.failure = isComplete ? nil : .unread
            tree.window.lists[.children] = [odd]
            _ = try await reader.snapshot()
            let kept = await reader.remembered
            XCTAssertEqual(kept > 0, count == 1)
            let new = plain()
            tree.window.lists[.children] = [new]
            let shown = try await reader.snapshot()
            XCTAssertEqual(shown.nodes.last?.secret, isComplete ? nil : true)
            tree.window.lists[.children] = [odd]
            odd.failure = nil
            _ = try await reader.snapshot()
        }
    }

    func testALookAtOnePartForgetsNothing() async throws {
        let group = MadeUpElement("AXGroup", "Login", [secure()]), tree = MadeUpTree([group]), reader = tree.reader()
        let ref = try await reader.snapshot().nodes.first { $0.role == "group" }?.ref
        group.lists[.children] = []
        _ = try await reader.snapshot(under: XCTUnwrap(ref))
        let kept = await reader.remembered
        XCTAssertEqual(kept, 1)
    }

    func testOnlyTheEndOfTheBlockEmptiesTheMemory() async throws {
        let tree = MadeUpTree([secure()]), reader = tree.reader(), new = plain()
        _ = try await reader.snapshot()
        await reader.forget()
        tree.window.lists[.children] = [new]
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.nodes.last?.secret, true, "the person took the block and showed it")
        await reader.close()
        let left = await reader.remembered
        XCTAssertEqual(left, 0)
        let why = await failure { try await reader.secrets() }
        XCTAssertEqual(why, .ended)
    }

    func testAFullMemorySaysSoAndLosesNothing() async throws {
        let fields = (0..<201).map { secure(CGRect(x: 100, y: 200 + 20 * CGFloat($0), width: 50, height: 10)) }
        let tree = MadeUpTree(Array(fields.prefix(199))), reader = tree.reader()
        let before = try await reader.secrets()
        XCTAssertTrue(before.isEnough)
        tree.window.lists[.children] = fields
        let full = try await reader.secrets()
        XCTAssertFalse(full.isComplete)
        XCTAssertEqual(full.places.count, 201)
        fields.forEach(reveal)
        let shown = try await reader.snapshot()
        XCTAssertFalse(try json(shown).contains(Self.word), "also the one that did not fit in")
        XCTAssertEqual(tree.valuesOf, [])
    }

    func testOneThatDoesNotFitInComesOverAKnownPlainField() async throws {
        let spot = CGRect(x: 110, y: 5_000, width: 100, height: 20), twin = plain("New", spot)
        let tree = MadeUpTree([twin] + (0..<200).map { secure(CGRect(x: 100, y: 200 + 20 * CGFloat($0), width: 50, height: 10)) }), reader = tree.reader()
        let first = try await reader.snapshot()
        XCTAssertEqual(first.nodes.dropFirst().first?.value, Self.word)
        tree.window.lists[.children]?.append(secure(spot))
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.nodes.dropFirst().first?.secret, true)
        XCTAssertFalse(try json(shown).contains(Self.word))
    }

    /// The old field is still there and tells its new place, but only after the new one was met.
    func testAWindowOfAnotherSize() async throws {
        let field = secure(), tree = MadeUpTree([field]), reader = tree.reader(), new = plain()
        _ = try await reader.snapshot()
        tree.window.facts.box?.size.width = 600
        field.facts.box = at(0, 150)
        tree.window.lists[.children] = [new, field]   // listed before the old one
        let first = try await reader.snapshot()
        XCTAssertEqual(first.nodes.map(\.secret), [nil, true, true], "the old field was not met yet")
        XCTAssertEqual(tree.valuesOf, [])
        let second = try await reader.snapshot()
        XCTAssertEqual(second.nodes.map(\.secret), [nil, nil, true], "a doubt hides in one look only")
        let kept = await reader.remembered
        XCTAssertEqual(kept, 1)
    }

    /// From 400 x 300 to 1000 x 800, with the field at 10, 20.
    func testAFieldAtAPlaceThatMovedWithTheWindowIsSecret() async throws {
        let cases: [(CGFloat, CGFloat, CGFloat, Bool)] = [
            (10, 20, 100, true), (310, 20, 100, true), (610, 20, 100, true), (10, 270, 100, true), (310, 270, 100, true), (610, 520, 100, true),
            (10, 20, 700, true), (150, 400, 100, false), (800, 20, 100, false), (10, 600, 100, false)]
        for (x, y, width, isSecret) in cases {
            for isThere in [false, true] {   // hidden by the program, but still listed
                let field = secure(), tree = MadeUpTree([field]), reader = tree.reader()
                _ = try await reader.snapshot()
                tree.window.facts.box?.size = CGSize(width: 1000, height: 800)
                field.facts.box = nil
                let new = plain("New", CGRect(x: 100 + x, y: 200 + y, width: width, height: 20))
                tree.window.lists[.children] = isThere ? [field, new] : [new]
                let shown = try await reader.snapshot()
                XCTAssertEqual(shown.nodes.last?.secret, isSecret ? true : nil, "\(x) \(y) \(width)")
                XCTAssertEqual(tree.wasValueAsked(new), !isSecret)
                new.facts.box = CGRect(x: 1000, y: 210, width: 50, height: 20)
                let again = try await reader.snapshot()
                XCTAssertEqual(again.nodes.last?.secret, isSecret ? true : nil, "it is remembered itself")
            }
        }
    }

    func testAWindowThatGrowsAfterTheLoginKeepsItsFields() async throws {
        let tree = MadeUpTree([secure()]), reader = tree.reader()
        _ = try await reader.snapshot()
        tree.window.facts.box?.size = CGSize(width: 1000, height: 800)
        tree.window.lists[.children] = [MadeUpElement("AXTextField", "Search", value: "Ada", box: CGRect(x: 850, y: 210, width: 200, height: 25)),
                                        MadeUpElement("AXTextArea", "Message", value: "Hello", box: CGRect(x: 110, y: 900, width: 800, height: 40))]
        let shown = try await reader.snapshot(), left = await reader.remembered
        XCTAssertEqual(shown.nodes.map(\.value), [nil, "Ada", "Hello"])
        XCTAssertEqual(left, 0, "no text field is at any place where it could be")
    }

    func testAFieldWithTheNameOfOneThatIsGoneIsSecretAnywhere() async throws {
        for width in [400, 700] {
            let tree = MadeUpTree([secure()]), reader = tree.reader(), new = plain("", at(0, 270)), other = plain("Name", at(180, 270))
            _ = try await reader.snapshot()
            new.facts.placeholder = " PASSWORD"
            tree.window.facts.box?.size.width = CGFloat(width)
            tree.window.lists[.children] = [new, other]
            for _ in 0..<2 {
                let shown = try await reader.snapshot()
                XCTAssertEqual(shown.nodes.map(\.secret), [nil, true, nil])
            }
            XCTAssertFalse(tree.wasValueAsked(new))
            let kept = await reader.remembered
            XCTAssertEqual(kept, 2, "the name keeps the old one, for the next swap")
        }
    }

    /// An editor or a big text area after the login is no successor; a password field can be a line under drawn boxes.
    func testAMuchHigherFieldIsNoSuccessor() async throws {
        for (old, new, isSecret) in [(20, 200, false), (20, 61, false), (2, 40, true), (2, 60, true), (2, 61, false), (25, 70, true)] as [(CGFloat, CGFloat, Bool)] {
            for width in [400, 401] as [CGFloat] {
                let tree = MadeUpTree([secure(CGRect(x: 110, y: 220, width: 100, height: old))]), reader = tree.reader()
                let field = MadeUpElement("AXTextArea", "Note", value: "Hello", box: CGRect(x: 110, y: 220, width: 100, height: new))
                _ = try await reader.snapshot()
                tree.window.facts.box?.size.width = width
                tree.window.lists[.children] = [field]
                let shown = try await reader.snapshot()
                XCTAssertEqual(shown.nodes.last?.secret, isSecret ? true : nil, "\(new) over \(old)")
            }
        }
    }

    // MARK: doubts

    private func user() -> MadeUpElement { MadeUpElement("AXTextField", "User", value: "ada", box: at(0, 100)) }

    func testAPasswordFieldWithoutAPlaceMarksNobody() async throws {
        for hasPlaceFirst in [false, true] {
            let field = secure(hasPlaceFirst ? Self.spot : nil), tree = MadeUpTree([field]), reader = tree.reader()
            _ = try await reader.snapshot()
            field.facts.box = nil
            // Over the place it had: "show password" often hides the old field and shows the twin.
            let twin = plain("Shown"), search = MadeUpElement("AXTextField", "Search", value: "all", box: at(0, 140))
            tree.window.lists[.children] = [field] + (hasPlaceFirst ? [twin] : []) + [user(), search]
            for _ in 0..<2 {
                let shown = try await reader.snapshot()
                XCTAssertEqual(shown.nodes.suffix(2).map(\.value), ["ada", "all"])
                XCTAssertFalse(try json(shown).contains(Self.word))
            }
            let kept = await reader.remembered
            XCTAssertEqual(kept, hasPlaceFirst ? 2 : 1)
        }
    }

    func testAFieldThatADoubtHidIsToldOnceTheDoubtIsOver() async throws {
        // A field without a place that is gone may have been anywhere; when it is back, it was not replaced.
        let field = secure(nil), tree = MadeUpTree([field]), reader = tree.reader(), name = user()
        field.facts.title = nil   // or its name would say that this is another one
        _ = try await reader.snapshot()
        for (children, isTold) in [([name], false), ([name], false), ([name, field], false), ([name, field], true), ([name], true)] {
            tree.window.lists[.children] = children
            let shown = try await reader.snapshot()
            XCTAssertEqual(shown.nodes.dropFirst().first?.value, isTold ? "ada" : nil)
            XCTAssertEqual(tree.wasValueAsked(name), isTold)
        }
        // One with the name of a password field that is listed after it.
        let same = MadeUpElement("AXTextField", "Password", value: "a hint", box: at(0, 100)), second = MadeUpTree([secure()]), other = second.reader()
        _ = try await other.snapshot()
        second.window.lists[.children]?.insert(same, at: 0)
        for isTold in [false, true] {
            let shown = try await other.snapshot()
            XCTAssertEqual(shown.nodes.dropFirst().first?.value, isTold ? "a hint" : nil)
        }
        let kept = await other.remembered
        XCTAssertEqual(kept, 1)
    }

    /// It cannot know whether the old field is gone.
    func testALookAtOnePartHidesButDoesNotRemember() async throws {
        let field = secure(), new = plain("Password", at(0, 100)), part = MadeUpElement("AXGroup", "Part", [new]), tree = MadeUpTree([part]), reader = tree.reader()
        part.lists[.children] = []
        tree.window.lists[.children] = [field, part]
        let ref = try await reader.snapshot().nodes.last?.ref
        part.lists[.children] = [new]
        let under = try await reader.snapshot(under: XCTUnwrap(ref))
        XCTAssertEqual(under.nodes.map(\.secret), [nil, true])
        XCTAssertFalse(tree.wasValueAsked(new))
        let whole = try await reader.snapshot()
        XCTAssertEqual(whole.nodes.last?.value, Self.word, "the password field is still there")
    }

    // MARK: names (rows of sec-1)

    private func search() -> MadeUpElement { MadeUpElement("AXTextField", "Search", value: "all", box: at(0, 200)) }

    /// The person changes the tab, a complete look finds neither the place nor the name, and the tab comes back with the password shown.
    func testATabThatComesBackWithThePasswordShown() async throws {
        for (place, isRenamed) in [(at(0), false), (at(0, 90), false), (at(0, 200), true)] {
            let tree = MadeUpTree([secure()]), reader = tree.reader(), other = search()
            _ = try await reader.snapshot()
            tree.window.lists[.children] = [other]
            let between = try await reader.snapshot(), left = await reader.remembered
            XCTAssertEqual(between.nodes.last?.value, "all")
            XCTAssertEqual(left, 0, "no place is left")
            // A page may use the field of the other tab again.
            let shown = isRenamed ? other : plain("Password", place)
            (shown.facts.title, shown.value) = ("Password", .text(Self.word))
            tree.window.lists[.children] = [shown]
            for _ in 0..<2 {
                let back = try await reader.snapshot()
                XCTAssertEqual(back.nodes.last?.secret, true)
            }
            XCTAssertEqual(tree.wasValueAsked(shown), isRenamed, "only when it was the search field")
        }
    }

    /// Nobody sees it, so nobody knows where it was; what has another name is not its successor.
    func testAPasswordFieldWithoutAPlaceThatIsGone() async throws {
        let tree = MadeUpTree([secure(CGRect(x: 110, y: 220, width: 0, height: 0)), search()]), reader = tree.reader()
        _ = try await reader.snapshot()
        for (name, y, isSecret) in [("Comment", 30, false), ("Password", 60, true), (nil, 120, true)] as [(String?, CGFloat, Bool)] {
            let new = plain("", at(0, y))
            new.facts.title = name
            tree.window.lists[.children] = [search(), new]
            let shown = try await reader.snapshot()
            XCTAssertEqual(shown.nodes.last?.secret, isSecret ? true : nil, name ?? "no name")
            XCTAssertEqual(tree.wasValueAsked(new), !isSecret)
        }
    }

    // MARK: a kind that could not be read

    func testAnElementOfUnknownKindIsLetGoOnceItIsRead() async throws {
        let city = MadeUpElement("AXTextField", "City", value: "Sofia", box: at(0)), group = MadeUpElement("AXGroup", "Address", box: at(0).insetBy(dx: -5, dy: -5), [city])
        let tree = MadeUpTree([group]), reader = tree.reader()
        group.facts.isKindKnown = false
        for isHidden in [true, true, false] {   // the look that reads it hides it once more
            let shown = try await reader.snapshot()
            XCTAssertEqual(shown.nodes.map(\.secret), isHidden ? [nil, true, true] : [nil, nil, nil])
            XCTAssertEqual(tree.wasValueAsked(city), !isHidden)
            if !group.facts.isKindKnown { group.facts.isKindKnown = true }
        }
        let left = await reader.remembered
        XCTAssertEqual(left, 0)
    }

    func testAnElementOfUnknownKindThatIsATextFieldStaysSecret() async throws {
        let field = plain(), tree = MadeUpTree([field]), reader = tree.reader()
        (field.facts.role, field.facts.isKindKnown) = (nil, false)
        _ = try await reader.snapshot()
        (field.facts.role, field.facts.isKindKnown) = ("AXTextField", true)
        for role in ["AXTextField", "AXTextField", "AXGroup", "AXTextField"] {
            field.facts.role = role
            let shown = try await reader.snapshot()
            XCTAssertEqual(shown.nodes.last?.secret, true)
        }
        XCTAssertFalse(tree.wasValueAsked(field))
    }

    /// Another element that is a label is not caught (AppMemory says so).
    func testAPasswordFieldThatTurnsIntoALabelStaysSecret() async throws {
        let field = secure(), tree = MadeUpTree([field]), reader = tree.reader()
        _ = try await reader.snapshot()
        field.facts = AppFacts(role: "AXStaticText")
        (field.facts.title, field.facts.box) = (Self.word, Self.spot)
        for _ in 0..<2 {
            let shown = try await reader.snapshot()
            XCTAssertEqual(shown.nodes.last?.secret, true)
            XCTAssertFalse(try json(shown).contains(Self.word))
        }
        XCTAssertFalse(tree.wasValueAsked(field))
    }

    // MARK: known as plain

    func testAFieldThatWasShownHiddenAndShownAgain() async throws {
        for byCovers in [false, true] {
            let twin = plain("Password"), name = user(), tree = MadeUpTree([name, twin]), reader = tree.reader()
            twin.value = .text("")
            _ = try await reader.snapshot()
            tree.window.lists[.children] = [name, secure()]
            if byCovers { _ = try await reader.secrets() } else { _ = try await reader.snapshot() }
            twin.value = .text(Self.word)
            tree.window.lists[.children] = [name, twin]
            let shown = try json(try await reader.snapshot())
            XCTAssertFalse(shown.contains(Self.word))
            XCTAssertTrue(shown.contains("ada"), "the user name is still told")
        }
    }

    func testAPasswordFieldComesOverAKnownPlainOne() async throws {
        let twin = plain(), name = user(), tree = MadeUpTree([name, twin]), reader = tree.reader()
        twin.value = .text("")
        _ = try await reader.snapshot()
        twin.value = .text(Self.word)
        tree.window.lists[.children] = [name, twin, secure()]
        let shown = try json(try await reader.snapshot())
        XCTAssertFalse(shown.contains(Self.word))
        XCTAssertTrue(shown.contains("ada"))
    }

    /// Its name tells nothing about the plain one.
    func testAPasswordFieldWithoutANameComesOverAKnownPlainOne() async throws {
        let twin = plain(), nameless = MadeUpElement("AXTextField", nil, subrole: "AXSecureTextField", value: Self.word, box: Self.spot)
        let tree = MadeUpTree([twin]), reader = tree.reader()
        twin.value = .text("")
        _ = try await reader.snapshot()
        tree.window.lists[.children] = [nameless]
        _ = try await reader.snapshot()
        twin.value = .text(Self.word)
        tree.window.lists[.children] = [twin]
        let shown = try json(try await reader.snapshot())
        XCTAssertFalse(shown.contains(Self.word))
    }

    func testTheElementOfTheStepBeforeShowsThePassword() async throws {
        let one = plain("User"), tree = MadeUpTree([one]), reader = tree.reader()
        one.value = .text("ada")
        _ = try await reader.snapshot()
        tree.window.lists[.children] = [secure()]
        _ = try await reader.snapshot()
        one.value = .text(Self.word)
        tree.window.lists[.children] = [one]
        let shown = try json(try await reader.snapshot())
        XCTAssertFalse(shown.contains(Self.word))
    }

    /// The twin was read and told as plain inside the look, but nobody got that look.
    func testALookThatEndsEarlyNotesNothing() async throws {
        for isCancelled in [false, true] {
            let twin = plain(), between = MadeUpElement("AXButton", "Show"), tree = MadeUpTree([twin, between, secure()]), reader = tree.reader()
            if isCancelled { tree.beforeFacts = { if $0 == 3 { withUnsafeCurrentTask { $0?.cancel() } } } } else { between.failure = .unresponsive }
            let look = Task { try await reader.snapshot() }
            let why = await failure { try await look.value }
            XCTAssertEqual(why, isCancelled ? .cancelled : .unresponsive)
            XCTAssertTrue(tree.wasValueAsked(twin))
            tree.beforeFacts = { _ in }
            between.failure = nil
            let shown = try await reader.snapshot()
            XCTAssertFalse(try json(shown).contains(Self.word))
            XCTAssertEqual(shown.nodes.filter { $0.secret == true }.count, 2)
        }
    }

    /// The window with all that is in it.
    private func move(_ tree: MadeUpTree) {
        for element in [tree.window] + (tree.window.lists[.children] ?? []) { element.facts.box?.origin.x += 200 }
    }

    func testAWindowThatMovesBetweenATwinAndThePasswordField() async throws {
        for isAlways in [false, true] {
            let tree = MadeUpTree([plain(), secure(), user()]), reader = tree.reader()
            tree.beforeFacts = { [unowned tree] in if isAlways || $0 == 4 { self.move(tree) } }
            if isAlways {
                let why = await failure { try await reader.snapshot() }
                XCTAssertEqual(why, .replaced)
            } else {
                let shown = try await reader.snapshot()
                XCTAssertFalse(try json(shown).contains(Self.word))
                XCTAssertEqual(shown.nodes.map(\.secret), [nil, true, true, nil])
            }
        }
    }

    /// The swapped field was read at a wrong place, and the look was not used: it is not known as a plain one then.
    func testAWindowThatMovesBeforeTheTwinIsRead() async throws {
        let tree = MadeUpTree([secure()]), reader = tree.reader()
        _ = try await reader.snapshot()
        tree.window.lists[.children] = [plain()]
        let before = tree.asked
        tree.beforeFacts = { [unowned tree] in if $0 == before + 3 { self.move(tree) } }
        let shown = try await reader.snapshot()
        XCTAssertGreaterThan(tree.asked, before + 4, "it was looked at once more")
        XCTAssertEqual(shown.nodes.last?.secret, true)
        XCTAssertFalse(try json(shown).contains(Self.word))
    }

    func testAWindowThatMovesDuringASnapshotMakesNoPlaceSure() async throws {
        let field = secure(), tree = MadeUpTree([field]), reader = tree.reader()
        tree.beforeFacts = { if $0 == 3 { tree.window.facts.box?.origin.x += 200 } }
        _ = try await reader.snapshot()
        tree.beforeFacts = { _ in }
        field.failure = .gone
        let new = plain("New", at(200))
        tree.window.lists[.children] = [new]
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.nodes.last?.secret, true)
        XCTAssertFalse(tree.wasValueAsked(new))
    }

    func testAWindowThatClosesTakesItsPlacesAlong() async throws {
        let tree = MadeUpTree([secure()]), reader = tree.reader()
        _ = try await reader.secrets()
        let other = MadeUpElement("AXWindow", "Other")
        tree.app.lists[.windows] = [other]
        tree.app.links[.focusedWindow] = other
        _ = try await reader.windows()
        let onAnotherSpace = await reader.remembered
        XCTAssertEqual(onAnotherSpace, 1, "it is not listed, but answers")
        tree.window.failure = .gone
        let covers = try await reader.secrets()
        XCTAssertEqual(covers.places, [])
        _ = try await reader.windows()
        let closed = await reader.remembered
        XCTAssertEqual(closed, 0)
    }

    // MARK: cost

    func testANormalSnapshotCostsNoQuestionMore() async throws {
        let tree = MadeUpTree((0..<499).map { MadeUpElement($0 < 10 ? "AXTextField" : "AXButton", "b\($0)", value: "v") }), reader = tree.reader()
        _ = try await reader.snapshot()
        let first = tree.questions
        // The window's number and place, then for each of 500 its facts and children, and the value of the ten text fields.
        XCTAssertEqual(first, 1 + 1 + 2 * 500 + 10)
        tree.window.lists[.children]?.append(secure(at(0, 100)))
        _ = try await reader.snapshot()
        XCTAssertEqual(tree.questions - first, first + 1 + 1, "its facts, and once more the window; it is over the 500 nodes, so no letters")
    }

    // MARK: covers of an Electron program

    func testALookForCoversWakesAnElectronProgram() async throws {
        let tree = MadeUpTree([]), reader = tree.reader(isElectron: true), field = secure()
        tree.onManual = { isOn throws(AppAskFailure) in
            if isOn { tree.window.lists[.children] = (0..<40).map { MadeUpElement("AXButton", "b\($0)") } + [field] }
            return true
        }
        let covers = try await reader.secrets()
        XCTAssertEqual(covers.places.count, 1)
        XCTAssertTrue(covers.isEnough)
        _ = try await reader.snapshot()
        _ = try await reader.secrets()
        XCTAssertEqual(tree.manual, [true], "once, by whichever look comes first")
    }

    func testAnElectronProgramThatStaysNearlyEmptyIsNotComplete() async throws {
        let tree = MadeUpTree([]), reader = tree.reader(isElectron: true)
        for _ in 0..<2 {
            let covers = try await reader.secrets()
            XCTAssertFalse(covers.isEnough)
        }
        XCTAssertEqual(tree.manual, [true])
        let other = try await tree.reader().secrets()
        XCTAssertTrue(other.isEnough, "a small window of any other program is simply small")
    }

    func testASnapshotWakesItForTheLookForCovers() async throws {
        let tree = MadeUpTree([]), reader = tree.reader(isElectron: true)
        tree.onManual = { _ throws(AppAskFailure) in
            tree.window.lists[.children] = (0..<40).map { MadeUpElement("AXButton", "b\($0)") }
            return true
        }
        _ = try await reader.snapshot()
        let covers = try await reader.secrets()
        XCTAssertTrue(covers.isEnough)
        XCTAssertEqual(tree.manual, [true])
    }

    // MARK: ends

    func testTheEndDuringTheWaitForTheWake() async throws {
        for isCancelled in [false, true] {
            let tree = MadeUpTree([]), gate = Gate()
            let reader = AppReader(tree, isElectron: true, now: { tree.now }, pause: { tree.waits($0); await gate.wait() })
            let look = Task { try await reader.secrets() }
            await gate.reached()
            if isCancelled { look.cancel() } else {
                let isBack = await reader.close()
                XCTAssertTrue(isBack)
            }
            await gate.open()
            let why = await failure { try await look.value }
            XCTAssertEqual(why, isCancelled ? .cancelled : .ended)
            XCTAssertEqual(tree.manual, isCancelled ? [true] : [true, false])
            if isCancelled {
                let later = try await reader.secrets()
                XCTAssertFalse(later.isEnough, "it still sleeps")
                XCTAssertEqual(tree.manual, [true])
            }
        }
    }

    func testTheProgramEndsDuringALookForCovers() async throws {
        let tree = MadeUpTree((0..<40).map { MadeUpElement("AXButton", "b\($0)") }), reader = tree.reader()
        tree.beforeFacts = { if $0 == 10 { tree.isThere = false } }
        let why = await failure { try await reader.secrets() }
        XCTAssertEqual(why, .ended)
        XCTAssertEqual(tree.asked, 10)
    }

    // MARK: what two looks are compared by

    func testTwoLooksForCoversAreComparedByPlacesOnly() async throws {
        let one = secure(), two = secure(at(0, 60)), label = MadeUpElement.text("10:41"), tree = MadeUpTree([one, two, label]), reader = tree.reader()
        let first = try await reader.secrets()
        label.value = .text("10:42")
        tree.window.lists[.children] = [two, label, one]
        tree.window.facts.box?.origin.x += 7
        for element in [one, two] { element.facts.box?.origin.x += 7 }
        let second = try await reader.secrets()
        XCTAssertEqual(first, second, "other words, another order and a moved window are the same")
        tree.window.facts.box?.size.height += 1
        let taller = try await reader.secrets()
        XCTAssertNotEqual(taller, first)
        two.facts.box?.origin.y += 1
        let moved = try await reader.secrets()
        XCTAssertNotEqual(moved, taller)
    }

    // MARK: looks that are not complete (QA on #3063)

    func testAnElementGoneDuringTheLookMakesItIncomplete() async throws {
        let gone = MadeUpElement("AXTextField")
        gone.failure = .gone
        let covers = try await MadeUpTree([gone]).reader().secrets()
        XCTAssertFalse(covers.isEnough, "what stands there now was never seen")
    }

    private func table(_ count: Int, seen: Range<Int>, _ others: [MadeUpElement] = [], at place: Int = 0) -> MadeUpElement {
        let rows = (0..<count).map { MadeUpElement("AXRow", nil, [.text("row \($0)")]) }, table = MadeUpElement("AXTable", "Files", rows)
        table.lists[.rows] = rows
        table.lists[.visibleRows] = Array(rows[seen])
        table.lists[.children]?.insert(contentsOf: others, at: place)
        return table
    }

    func testATableThatShowsNoneOfItsRowsIsNotComplete() async throws {
        let covers = try await MadeUpTree([table(5, seen: 0..<0)]).reader().secrets()
        XCTAssertFalse(covers.isEnough)
        let shown = try await MadeUpTree([table(5, seen: 0..<5)]).reader().secrets()
        XCTAssertTrue(shown.isEnough)
    }

    func testAFieldLaidOverATableIsFound() async throws {
        for (count, place) in [(5, 5), (10_000, 0), (10_000, 10_000)] {
            let column = MadeUpElement("AXColumn", "Size", [MadeUpElement("AXCell", "far away")])
            let tree = MadeUpTree([table(count, seen: 0..<5, [secure(), column, MadeUpElement("AXButton", "Done")], at: place)])
            let shown = try await tree.reader().snapshot()
            XCTAssertEqual(shown.nodes.filter { $0.secret == true }.count, 1, "\(count) \(place)")
            XCTAssertTrue(shown.nodes.contains { $0.label == "Done" })
            XCTAssertFalse(shown.truncated)
            XCTAssertFalse(shown.nodes.contains { $0.role == "column" || $0.label == "far away" }, "its cells are those of the rows")
            let covers = try await tree.reader().secrets()
            XCTAssertEqual(covers.places.count, 1)
            XCTAssertTrue(covers.isEnough)
        }
    }

    func testAFieldInTheMiddleOfALongTableIsMissedAndSaid() async throws {
        let plain = MadeUpTree([table(10_000, seen: 0..<5)]), tree = MadeUpTree([table(10_000, seen: 0..<5, [secure()], at: 5_000)])
        let shown = try await tree.reader().snapshot(), covers = try await tree.reader().secrets()
        XCTAssertTrue(shown.truncated)
        XCTAssertEqual(shown.left.elements, 1)
        XCTAssertFalse(covers.isEnough)
        _ = try await plain.reader().snapshot()
        XCTAssertLessThan(plain.questions, 60, "four lists however long it is")
    }

    /// The look stops before it reaches the field, whose text stands in the name of the group around it.
    func testTheWordsAroundAFieldThatWasNotReachedAreNotTold() async throws {
        let field = secure(), group = MadeUpElement("AXGroup", "Login", [field]), tree = MadeUpTree([group])
        let reader = tree.reader { $0.elements = 3 }
        _ = try await reader.snapshot()
        reveal(field)
        group.facts.title = "Password \(Self.word)"
        tree.window.lists[.children] = [MadeUpElement("AXButton", "Save"), group]
        let shown = try await reader.snapshot()
        XCTAssertEqual(shown.left.stopped, "elements")
        XCTAssertFalse(try json(shown).contains(Self.word))
    }

    func testAWindowOfAnotherSizeAfterALookForCoversIsNotComplete() async throws {
        let tree = MadeUpTree([MadeUpElement("AXButton", "a"), MadeUpElement("AXButton", "b")]), reader = tree.reader()
        tree.beforeFacts = { [unowned tree] in if $0 == 3 { tree.window.facts.box?.size.width += 50 } }
        let covers = try await reader.secrets()
        XCTAssertFalse(covers.isEnough)
    }

    func testRowsBelowAGroupAreNotAllRead() async throws {
        for (seen, isTruncated) in [(0..<5, true), (0..<100, false)] {
            let made = table(100, seen: seen), rows = made.lists[.rows] ?? []
            made.lists[.children] = [MadeUpElement("AXGroup", nil, rows)]
            let shown = try await MadeUpTree([made]).reader().snapshot(max: 2_000)
            XCTAssertEqual(shown.nodes.filter { $0.role == "row" }.count, seen.count)
            XCTAssertEqual(shown.truncated, isTruncated)
        }
    }
}

/// Holds the first pause until the test lets it go on; later ones pass.
private actor Gate {
    private var isOpen = false, isReached = false
    private var held: [CheckedContinuation<Void, Never>] = [], asking: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        isReached = true
        asking.forEach { $0.resume() }
        asking = []
        if !isOpen { await withCheckedContinuation { held.append($0) } }
    }
    func reached() async { if !isReached { await withCheckedContinuation { asking.append($0) } } }
    func open() {
        isOpen = true
        held.forEach { $0.resume() }
        held = []
    }
}

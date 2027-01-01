import AppKit
import Carbon
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProsperShortcuts

/// #3450: made-up keys, a made-up front and made-up sounds: no row takes a real key, hears a real program or makes a sound.
@MainActor
final class LabKeysRig {
    final class Handle: ShortcutHandle {
        let isRegistered: Bool, keyCode: UInt32, modifiers: UInt32, id: UInt32, down: () -> Void, up: () -> Void
        var isTaken: Bool
        init(_ keys: KeyCombo, _ id: UInt32, _ isGiven: Bool, _ down: @escaping () -> Void, _ up: @escaping () -> Void) {
            (keyCode, modifiers, self.id, isRegistered, isTaken, self.down, self.up) = (keys.keyCode, keys.carbonModifiers, id, isGiven, isGiven, down, up)
        }
        func unregister() { isTaken = false }
    }
    final class World {
        var handles: [Handle] = [], refuses: Set<KeyCombo> = [], owners: [KeyCombo: String] = [:], front: pid_t? = 1, sounds: [String] = []
        weak var watch: Watch?
        var later: (@MainActor () -> Void)?
    }
    final class Watch {
        let hear: @MainActor (pid_t, Bool) -> Void
        init(_ hear: @escaping @MainActor (pid_t, Bool) -> Void) { self.hear = hear }
    }
    let rig = LabHandRig(), world = World(), hotkeys: ProcessLabHotkeys

    static func hands(_ world: World) -> ProcessLabKeyHands {
        ProcessLabKeyHands(
            register: { keys, id, down, up in
                let handle = Handle(keys, id, !world.refuses.contains(keys), down, up)
                world.handles.append(handle)
                return handle
            },
            owner: { world.owners[$0.chord] }, front: { world.front },
            watch: { let watch = Watch($0); world.watch = watch; return watch },
            play: { world.sounds.append($0) }, later: { _, body in world.later = body; return NSObject() })
    }
    init() {
        hotkeys = ProcessLabHotkeys(rig.session, rig.kept, rig.hand, Self.hands(world))
        rig.kept.hotkeys = hotkeys
    }

    static let k = KeyCombo(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(optionKey), display: "")
    static let j = KeyCombo(keyCode: UInt32(kVK_ANSI_J), carbonModifiers: UInt32(controlKey), display: "")
    static let bare = KeyCombo(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0, display: "")
    static let shifted = KeyCombo(keyCode: UInt32(kVK_F5), carbonModifiers: UInt32(shiftKey), display: "")

    /// The program is pid 7; Prosper is pid 1.
    func open(allowed: Bool = true) async {
        await rig.open(allowed: allowed)
        hotkeys.follow(.open)
    }
    @discardableResult
    func add(_ place: ProcessLabHotkeys.Place, _ act: ProcessLabKeyAct, _ keys: KeyCombo, _ value: String = "", held: Bool = false) -> Int {
        let id = hotkeys.add(place) ?? -1
        hotkeys.change(id, in: place) { ($0.act, $0.keys, $0.value, $0.onlyWhileHeld, $0.hasSound) = (act, keys, value, held, true) }
        return id
    }
    var taken: [KeyCombo] { world.handles.filter(\.isTaken).map { KeyCombo(keyCode: $0.keyCode, carbonModifiers: $0.modifiers, display: "") } }
    private func handle(_ keys: KeyCombo) -> Handle? { world.handles.last { $0.isTaken && $0.keyCode == keys.keyCode && $0.modifiers == keys.carbonModifiers } }
    /// false: nobody has these keys now.
    @discardableResult
    func down(_ keys: KeyCombo = LabKeysRig.k) -> Bool {
        guard let handle = handle(keys) else { return false }
        handle.down()
        return true
    }
    func up(_ keys: KeyCombo = LabKeysRig.k) { handle(keys)?.up() }
    func front(_ pid: pid_t) {
        if let old = world.front { world.watch?.hear(old, false) }
        world.front = pid
        world.watch?.hear(pid, true)
    }
    func undo() async {
        rig.undo.undo()
        await rig.serve()
    }
    /// One byte without a sign at 0x2000.
    func byte(_ value: UInt8) -> KeptID? {
        rig.memory[0x2000] = [value]
        let id = rig.kept.add([KeptTableRig.row("lives", 0x2000)]).first
        rig.end()
        return id
    }
}

@MainActor
final class ProcessLabHotkeysTests: XCTestCase {
    private typealias Rig = LabKeysRig

    // MARK: when keys work

    func testABareKeyWorksOnlyWhileTheProgramIsInFront() async throws {
        let s = Rig(), id = s.rig.rows([5])[0]
        s.add(.row(id), .raise, Rig.bare, "1")
        s.add(.row(id), .raise, Rig.shifted, "1")
        s.add(.row(id), .raise, Rig.k, "1")
        XCTAssertEqual(s.taken, [], "no program is open")
        XCTAssertNil(s.world.watch, "and nobody asks who is in front")
        await s.open()
        XCTAssertEqual(s.taken, [Rig.k], "Prosper is in front")
        s.front(7)
        XCTAssertEqual(Set(s.taken), [Rig.k, Rig.bare, Rig.shifted])
        XCTAssertTrue(s.world.handles.allSatisfy { $0.id >= GlobalHotKey.labIdBase && $0.id < GlobalHotKey.hostIdBase })
        s.down(Rig.bare)
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 6)
        s.world.watch?.hear(7, false)
        XCTAssertEqual(s.taken, [Rig.k], "let go before the next one is there")
        s.front(9)
        XCTAssertEqual(s.taken, [Rig.k])
        XCTAssertFalse(s.down(Rig.bare))
        s.front(7)
        s.hotkeys.follow(.over)
        XCTAssertEqual(s.taken, [], "the program ended")
        XCTAssertNil(s.world.watch)
    }

    func testASwitchedOffLineTakesNoKeys() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        let line = s.add(.row(id), .set, Rig.k, "9")
        XCTAssertEqual(s.taken, [Rig.k])
        s.hotkeys.change(line, in: .row(id)) { $0.isOn = false }
        XCTAssertEqual(s.taken, [])
        XCTAssertFalse(s.down())
        s.hotkeys.change(line, in: .row(id)) { $0.isOn = true }
        s.hotkeys.remove(line, from: .row(id))
        XCTAssertEqual(s.taken, [], "a removed one too")
    }

    func testClosingGivesTheKeysBackAndPutsTheHeldValueBackFirst() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        s.add(.row(id), .set, Rig.k, "99", held: true)
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 99)
        var closed = 0
        s.hotkeys.close { closed += 1 }
        XCTAssertEqual(s.taken, [], "at once")
        XCTAssertEqual(closed, 0, "the tool is needed once more")
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 5)
        XCTAssertEqual(closed, 1)
        s.world.later?()
        XCTAssertEqual(closed, 1, "once")

        let other = Rig()
        await other.open()
        other.hotkeys.close { closed += 1 }
        XCTAssertEqual(closed, 2, "nothing is held: at once")

        let hanging = Rig(), row = hanging.rig.rows([5])[0]
        await hanging.open()
        hanging.add(.row(row), .hold, Rig.k, held: true)
        hanging.down()
        hanging.hotkeys.close { closed += 1 }
        XCTAssertEqual(closed, 2)
        hanging.world.later?()
        XCTAssertEqual(closed, 3, "a tool that does not answer keeps nothing open")
    }

    func testTheSheetTakesTheKeysBackWhileItStands() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        s.add(.row(id), .hold, Rig.k)
        s.hotkeys.show(true)
        XCTAssertEqual(s.taken, [])
        s.world.refuses = [Rig.j]
        let line = s.add(.row(id), .hold, Rig.j)
        XCTAssertEqual(s.taken, [], "tried and given back")
        XCTAssertTrue(s.hotkeys.faults[line]?.contains("macOS") == true)
        s.hotkeys.show(false)
        XCTAssertEqual(s.taken, [Rig.k])
        XCTAssertTrue(s.hotkeys.faults[line]?.contains("macOS") == true)
    }

    func testLinesStayWithTheirRow() async {
        let s = Rig(), ids = s.rig.rows([5, 6])
        await s.open()
        s.add(.row(ids[0]), .raise, Rig.k, "1")
        s.rig.kept.delete([ids[0]])
        s.rig.end()
        XCTAssertEqual(s.taken, [], "a deleted row has no keys")
        s.rig.undo.undo()
        XCTAssertEqual(s.taken, [Rig.k])
        XCTAssertEqual(s.hotkeys[.row(ids[0])].count, 1)
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(ids[0]), 6)
    }

    // MARK: keys that are taken

    func testATakenKeyIsSaidInItsLine() async throws {
        let s = Rig(), ids = s.rig.rows([5, 6])
        await s.open()
        s.world.owners = [Rig.j: "Open Runner (\u{2303}J)"]
        let owned = s.add(.row(ids[0]), .hold, Rig.j)
        XCTAssertEqual(s.hotkeys.faults[owned], "Prosper uses these keys already: Open Runner (\u{2303}J).")
        XCTAssertEqual(s.taken, [])
        s.world.refuses = [Rig.shifted, Rig.k]
        let refused = s.add(.search, .next, Rig.k)
        XCTAssertTrue(s.hotkeys.faults[refused]?.contains("another program") == true)
        s.world.refuses = []
        s.hotkeys.follow(.open)
        XCTAssertNil(s.hotkeys.faults[refused], "asked again")
        let second = s.add(.row(ids[1]), .hold, Rig.k)
        XCTAssertNil(s.hotkeys.faults[refused])
        XCTAssertEqual(s.hotkeys.faults[second], "Another line has these keys already: the search.")
        XCTAssertEqual(s.taken, [Rig.k], "once")
        s.hotkeys.change(refused, in: .search) { $0.isOn = false }
        XCTAssertNil(s.hotkeys.faults[second])
    }

    func testWhoHasAKey() throws {
        let menu = NSMenu(), below = NSMenu(), item = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        item.submenu = below
        menu.addItem(item)
        below.addItem(withTitle: "Quit Prosper", action: nil, keyEquivalent: "q")
        func owner(_ keys: String) throws -> String? {
            ProcessLabKeyOwners.find(try XCTUnwrap(KeyCombo.parse(keys)), taken: [Rig.k.chord: "Open Runner"], rules: [Rig.j.chord], menu: menu)
        }
        XCTAssertEqual(try owner("alt+k"), "Open Runner")
        XCTAssertEqual(try owner("ctrl+j"), "a key rule")
        XCTAssertEqual(try owner("cmd+q"), "Quit Prosper")
        XCTAssertEqual(try owner("cmd+alt+z"), "Undo in the search")
        XCTAssertNil(try owner("cmd+alt+ctrl+k"))
        XCTAssertTrue(ProcessLabKeyOwners.ofLab.allSatisfy { KeyCombo.parse($0.keys) != nil })
    }

    // MARK: values

    func testRaiseAndLowerStopAtTheLimits() async throws {
        let s = Rig(), id = try XCTUnwrap(s.byte(250))
        await s.open()
        s.add(.row(id), .raise, Rig.k, "10")
        s.add(.row(id), .lower, Rig.j, "200")
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2000], [255])
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2000], [255])
        XCTAssertEqual(s.rig.changes.count, 1, "at the limit there is nothing to write")
        XCTAssertTrue(s.rig.kept.problem?.contains("limit") == true)
        XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.done, ProcessLabHotkeys.sounds.refused])
        s.down(Rig.j)
        s.down(Rig.j)
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2000], [0])
        await s.undo()
        await s.undo()
        XCTAssertEqual(s.rig.memory[0x2000], [255], "one step for each press")
    }

    // MARK: #3631: a change that calculates goes only to the numbers below

    /// A number with a text, two bytes and a number below it, at 1000, 2000, 3000 and 4000.
    private func mixed() async throws -> (Rig, [KeptID]) {
        let s = Rig(), two = try XCTUnwrap(KeptLength(2)), six = try XCTUnwrap(KeptLength(6))
        func row(_ name: String, _ address: UInt64, _ kind: KeptKind) -> KeptContent { KeptContent(name: name, data: KeptData(place: .address(address), kind: kind)) }
        s.rig.memory = [0x1000: LabSessionRig.bytes(5), 0x2000: Array("closed".utf8), 0x3000: [1, 2], 0x4000: LabSessionRig.bytes(10)]
        await s.open()
        let ids = s.rig.kept.add([row("coins", 0x1000, .number(.int32)), row("sign", 0x2000, .text(.utf8, six, isEnded: false)), row("raw", 0x3000, .bytes(two)), row("gems", 0x4000, .number(.int32))])
        s.rig.end()
        XCTAssertEqual(ids.count, 4)
        return (s, ids)
    }
    private func below(_ s: Rig, _ ids: [KeptID]) throws -> KeptID {
        let top = try XCTUnwrap(ids.first)
        s.rig.kept.move(Set(ids.dropFirst()), to: .into(top))
        s.rig.kept.setBelow([top], .changes, true)
        s.rig.end()
        XCTAssertEqual(s.rig.kept.list.rowsBelow(top, passing: .changes), Array(ids.dropFirst()))
        return top
    }
    private func check(_ s: Rig, _ numbers: [Int32], _ line: UInt = #line) {
        XCTAssertEqual([0x1000, 0x4000].map { s.rig.memory[$0] }, numbers.map { LabSessionRig.bytes($0) }, line: line)
        XCTAssertEqual(s.rig.memory[0x2000], Array("closed".utf8), line: line)
        XCTAssertEqual(s.rig.memory[0x3000], [1, 2], line: line)
        XCTAssertEqual(Set(s.rig.changes.joined().map(\.address)), [0x1000, 0x4000], "the two others were not written at all", line: line)
    }
    private static let twoLeft = "Only numbers can be added to or taken from. 2 of 3 rows below are texts or bytes and were left as they were."

    func testRaisingANumberLeavesTextsAndBytesBelowItAlone() async throws {
        let (s, ids) = try await mixed(), top = try below(s, ids)
        s.add(.row(top), .raise, Rig.k, "5")
        s.add(.row(top), .lower, Rig.j, "2")
        s.down()
        await s.rig.serve()
        check(s, [10, 15])
        XCTAssertEqual(s.rig.kept.problem, Self.twoLeft)
        s.down(Rig.j)
        await s.rig.serve()
        check(s, [8, 13])
        XCTAssertEqual(s.rig.kept.problem, Self.twoLeft)
        XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.done, ProcessLabHotkeys.sounds.done])
        await s.undo()
        await s.undo()
        check(s, [5, 10])
    }

    func testAnAmountTypedForANumberLeavesTextsAndBytesBelowItAlone() async throws {
        let (s, ids) = try await mixed(), top = try below(s, ids)
        s.rig.kept.change([top], to: " +5")
        await s.rig.serve()
        check(s, [10, 15])
        XCTAssertEqual(s.rig.kept.problem, Self.twoLeft)
        s.rig.obstacles[0x4000] = .protected
        s.rig.kept.change([top], to: "*2")
        await s.rig.serve()
        check(s, [20, 15])
        let said = s.rig.kept.problem ?? ""
        XCTAssertTrue(said.hasPrefix("1 of 2 ") && said.hasSuffix(Self.twoLeft), said)
    }

    func testAnAmountTypedForAGroupGoesToItsNumbersOnly() async throws {
        let (s, ids) = try await mixed(), group = try XCTUnwrap(s.rig.kept.newGroup(Set(ids)))
        s.rig.kept.setBelow([group], .changes, true)
        s.rig.end()
        s.rig.kept.change([group], to: "+5")
        await s.rig.serve()
        check(s, [10, 15])
        XCTAssertEqual(s.rig.kept.problem, Self.twoLeft.replacingOccurrences(of: "of 3", with: "of 4"))
    }

    func testAValueThatIsSetGoesToEveryRowBelowAsBefore() async throws {
        let (s, ids) = try await mixed(), top = try below(s, ids)
        s.add(.row(top), .set, Rig.k, "12")
        s.down()
        await s.rig.serve()
        XCTAssertEqual([0x1000, 0x4000].map { s.rig.memory[$0] }, [LabSessionRig.bytes(12), LabSessionRig.bytes(12)])
        // The made-up tool has at an address only what was written last.
        XCTAssertEqual(s.rig.memory[0x2000], Array("12".utf8))
        XCTAssertEqual(s.rig.memory[0x3000], [0x12])
        XCTAssertNil(s.rig.kept.problem)
    }

    /// Of a text "+5" is a text, also for the texts below it.
    func testATextThatBeginsWithASignGoesToTheTextsBelow() async throws {
        let (s, ids) = try await mixed()
        let more = s.rig.kept.add([KeptContent(name: "door", data: KeptData(place: .address(0x5000), kind: .text(.utf8, try XCTUnwrap(KeptLength(6)), isEnded: false)))])
        s.rig.memory[0x5000] = Array("opened".utf8)
        s.rig.end()
        let top = try below(s, [try XCTUnwrap(ids.dropFirst().first)] + more)
        s.rig.kept.change([top], to: "+5")
        await s.rig.serve()
        XCTAssertEqual([0x2000, 0x5000].map { s.rig.memory[$0] }, [Array("+5".utf8), Array("+5".utf8)])
        XCTAssertNil(s.rig.kept.problem)
    }

    func testStoppingAtTheLimitsOfEachKind() throws {
        let en = Locale(identifier: "en_US")
        func bytes<T>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value) { Array($0) } }
        func made(_ text: String, _ own: [UInt8], _ kind: ValueType, stops: Bool = true) -> Result<[UInt8], KeptMiss> {
            Result { () throws(KeptMiss) in try KeptValue.change(text, own: own, kind: kind, hex: false, locale: en, stops: stops) }
        }
        XCTAssertEqual(made("+10", bytes(Int8(120)), .int8), .success(bytes(Int8.max)))
        XCTAssertEqual(made("+-10", bytes(Int8(-120)), .int8), .success(bytes(Int8.min)))
        XCTAssertEqual(made("+-1", bytes(Int8.min), .int8), .failure(.atLimit))
        XCTAssertEqual(made("+18446744073709551615", bytes(UInt64(5)), .uint64), .success(bytes(UInt64.max)))
        XCTAssertEqual(made("+-1", bytes(UInt64.max), .uint64), .success(bytes(UInt64.max - 1)))
        XCTAssertEqual(made("+3e38", bytes(Float(3e38)), .float), .success(bytes(Float.greatestFiniteMagnitude)))
        XCTAssertEqual(made("+-1.7e308", bytes(-1.7e308), .double), .success(bytes(-Double.greatestFiniteMagnitude)))
        XCTAssertEqual(made("+1.5", bytes(Float(1)), .float), .success(bytes(Float(2.5))))
        XCTAssertEqual(made("+1", bytes(Double.infinity), .double), .failure(.noNumberThere))
        XCTAssertEqual(made("+10", bytes(Int8(120)), .int8, stops: false), .failure(.typed(.tooLarge)), "typed in the list it is refused, as before")
        XCTAssertEqual(made("*10", bytes(Int8(120)), .int8), .failure(.typed(.tooLarge)))
    }

    func testAValueIsCheckedInItsLine() async throws {
        let s = Rig(), id = try XCTUnwrap(s.byte(250))
        await s.open()
        let line = s.add(.row(id), .raise, Rig.k, "")
        for (act, text, isGood) in [(ProcessLabKeyAct.raise, "", false), (.raise, "5", true), (.raise, "-5", false), (.raise, "0", false), (.raise, "300", true), (.lower, "5", true),
                                    (.set, "300", false), (.set, "0", true), (.set, "+5", false), (.set, "x", false), (.hold, "x", true)] {
            s.hotkeys.change(line, in: .row(id)) { ($0.act, $0.value) = (act, text) }
            XCTAssertEqual(s.hotkeys.faults[line] == nil, isGood, "\(act) \(text)")
            XCTAssertEqual(s.taken, isGood ? [Rig.k] : [], "\(act) \(text)")
        }
    }

    func testWithoutTheRightNothingIsAskedAndThePanelSaysSo() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open(allowed: false)
        s.add(.row(id), .set, Rig.k, "9")
        s.add(.row(id), .hold, Rig.j)
        s.down()
        s.down(Rig.j)
        await s.rig.serve()
        XCTAssertFalse(s.rig.lab.tool.asked.contains(.askToChange), "a press never asks")
        XCTAssertEqual(s.rig.value(id), 5)
        XCTAssertEqual(s.rig.session.status, ProcessLabHotkeys.notAllowed)
        XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.refused, ProcessLabHotkeys.sounds.refused])
        await s.rig.allow()
        XCTAssertEqual(s.rig.value(id), 5, "and nothing waits for the yes")
    }

    func testWhileTheKeysRepeatOneWriteWaits() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        s.add(.row(id), .raise, Rig.k, "1")
        for _ in 0..<6 { s.down() }
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 7, "the one under way and one more")
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 8, "then the next counts again")
    }

    // MARK: only while held

    func testLettingGoPutsTheOldValueBack() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        s.add(.row(id), .set, Rig.k, "99", held: true)
        s.down()
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 99)
        XCTAssertEqual(s.rig.changes.count, 1, "keys that repeat press once")
        XCTAssertTrue(s.rig.undo.undoActionName.contains("Value"))
        s.rig.memory[0x1000] = LabSessionRig.bytes(42)
        s.up()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 5, "whatever lies there by now")
        XCTAssertFalse(s.rig.undo.undoActionName.contains("Value"), "nothing is left to undo")
        XCTAssertNotEqual(s.rig.kept.list.undoAct?.kind, .value)
        s.down()
        s.up()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 5, "let go before it was written")
    }

    func testAValueThatWasNotPutBackSaysSoAndKeepsItsStep() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        s.add(.row(id), .set, Rig.k, "99", held: true)
        s.down()
        await s.rig.serve()
        s.rig.obstacles[0x1000] = .protected
        s.up()
        await s.rig.serve()
        XCTAssertTrue(s.rig.kept.problem?.contains("not put back") == true)
        s.rig.obstacles = [:]
        await s.undo()
        XCTAssertEqual(s.rig.value(id), 5)
    }

    // MARK: #3535: which library was there, and a list of them that takes long

    private static func library(_ build: UInt8) -> ProcessLabGround { .library(.build(UUID(uuid: (build, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))), start: 0x1000) }

    func testLettingGoLeavesTheValueAloneWhereAnotherLibraryLiesNow() async {
        let one = Self.library(1), two = Self.library(2)
        let elsewhere = KeptWords.miss(.otherLibrary), untold = KeptWords.miss(.libraryUnknown)
        // Where it is not known the bytes alone tell.
        let cases: [(ProcessLabGround, ProcessLabGround, hasChanged: Bool, String?)] = [
            (one, one, false, nil), (one, one, true, nil), (one, two, false, elsewhere), (one, two, true, elsewhere), (one, .none, false, elsewhere), (.none, one, false, elsewhere),
            (one, .unknown, false, nil), (one, .unknown, true, untold), (.unknown, one, false, nil), (.unknown, one, true, untold)]
        for (n, (then, now, hasChanged, why)) in cases.enumerated() {
            for isHeld in [false, true] {
                let s = Rig(), id = s.rig.rows([5])[0], what = "\(n) \(isHeld)"
                await s.open()
                s.rig.session.groundOf = { _ in { _ in then } }
                if isHeld { s.rig.kept.hold([id], .still); await s.rig.serve() }
                s.add(.row(id), .set, Rig.k, "99", held: true)
                s.down()
                await s.rig.serve()
                XCTAssertEqual(s.rig.value(id), 99, what)
                if hasChanged { s.rig.memory[0x1000] = LabSessionRig.bytes(42) }
                s.rig.session.groundOf = { _ in { _ in now } }
                s.up()
                await s.rig.serve()
                XCTAssertEqual(s.rig.value(id), why == nil ? 5 : hasChanged ? 42 : 99, what)
                // #3547: it is held again only where the same is known to be loaded, also when the bytes were enough to put it back.
                let lost: KeptMiss? = !isHeld ? nil : then == .unknown || now == .unknown ? .libraryUnknown : then == now ? nil : .otherLibrary
                XCTAssertEqual(s.rig.kept.problem, why.map { "The value from before the hotkey was not put back. " + $0 } ?? lost.map { "1 value is not held any more. " + KeptWords.lost($0) }, what)
                XCTAssertEqual(s.rig.held.count, isHeld && lost == nil ? 1 : 0, what + ": another library is not held")
                XCTAssertEqual(s.rig.hand.lost[id], lost, what)
            }
        }
    }

    /// A list that is not read before the row says so.
    @MainActor private final class SlowList {
        var asked = 0, ground: ProcessLabGround, isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(_ ground: ProcessLabGround) { self.ground = ground }
        func read() async -> ProcessLabGround.Map {
            asked += 1
            let ground = ground         // as it was when it was asked
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
            return { _ in ground }
        }
        func open() { isOpen = true; for one in waiting { one.resume() }; waiting = [] }
    }
    private func slow() async -> (Rig, KeptID, SlowList) {
        let s = Rig(), id = s.rig.rows([5])[0], list = SlowList(Self.library(1))
        await s.open(allowed: false)
        s.rig.session.groundOf = { _ in await list.read() }
        XCTAssertEqual(list.asked, 0, "nothing is read before the yes")
        await s.rig.allow()
        XCTAssertEqual(list.asked, 1, "the yes reads it, though nothing was written")
        s.add(.row(id), .set, Rig.k, "99", held: true)
        addTeardownBlock { @MainActor in list.open() }
        return (s, id, list)
    }

    func testAKeyPressedAndLetGoAtOnceWaitsForNoListOfLibraries() async {
        let (s, id, list) = await slow()
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 99)
        XCTAssertEqual(s.rig.session.changes.acts.count, 1, "its line is there at once")
        s.up()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 5)
        XCTAssertEqual(list.asked, 1, "the list is still being read")
        XCTAssertEqual(s.rig.session.changes.acts.flatMap(\.items).map(\.ground), [.unknown, .unknown])
        list.open()
        await s.rig.serve()
        XCTAssertEqual(s.rig.session.changes.acts.flatMap(\.items).map(\.ground), [Self.library(1), Self.library(1)], "and then known")
        XCTAssertEqual(list.asked, 1)
        s.down()
        await s.rig.serve()
        XCTAssertEqual(list.asked, 2, "one short question from now on")
    }

    /// Only the library can say whether it may go over other bytes than the press wrote, so this one waits.
    func testAKeyLetGoOverOtherBytesWaitsUntilTheLibraryIsKnown() async {
        for isSame in [true, false] {
            let (s, id, list) = await slow()
            s.down()
            await s.rig.serve()
            s.rig.memory[0x1000] = LabSessionRig.bytes(42)
            s.up()
            await s.rig.serve()
            XCTAssertEqual(s.rig.value(id), 42)
            if !isSame { list.ground = Self.library(2) }
            list.open()
            await s.rig.serve()
            XCTAssertEqual(s.rig.value(id), isSame ? 5 : 42)
        }
    }

    func testTheUndoOfAWriteBeforeTheListWasReadKnowsItsLibrary() async {
        let (s, id, list) = await slow()
        s.rig.kept.change([id], to: "70")
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 70)
        list.open()
        await s.rig.serve()
        list.ground = Self.library(2)
        await s.undo()
        XCTAssertEqual(s.rig.value(id), 70)
        XCTAssertEqual(s.rig.kept.problem, "0 of 1 put back. " + KeptWords.miss(.otherLibrary))
    }

    func testAListThatComesAfterTheProgramWentTellsTheNextOneNothing() async {
        let (s, id, list) = await slow()
        s.down()
        await s.rig.serve()
        s.rig.gone()
        s.hotkeys.follow(.over)
        await s.open(allowed: false)
        list.open()
        await s.rig.serve()
        XCTAssertTrue(s.rig.session.changes.acts.isEmpty)
        await s.rig.allow()
        XCTAssertEqual(list.asked, 2, "the next yes reads the list of its own program")
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 99)
        XCTAssertEqual(s.rig.session.changes.acts.flatMap(\.items).map(\.ground), [Self.library(1)])
    }

    // MARK: #3535: how far a line reaches

    func testEachLineSaysHowManyRowsBelowItsActReaches() async throws {
        let s = Rig(), ids = s.rig.rows([1, 2, 3, 4])
        await s.open()
        s.rig.kept.move([ids[1]], to: .into(ids[0]))
        s.rig.kept.move([ids[2]], to: .into(ids[1]))
        func all() -> [String?] { ProcessLabKeyAct.ofRow.map { s.hotkeys.below(ProcessLabKeyLine(id: 1, act: $0), .row(ids[0])) } }
        XCTAssertEqual(ProcessLabKeyAct.ofRow, [.switchHold, .hold, .letGo, .set, .raise, .lower])
        XCTAssertEqual(all(), [nil, nil, nil, nil, nil, nil], "no option hands anything on")
        func picture() throws -> Data? {
            let view = NSHostingView(rootView: ProcessLabHotkeyRow(hotkeys: s.hotkeys, place: .row(ids[0]), line: ProcessLabKeyLine(id: 1, act: .raise), leave: {}).environment(\.locale, Locale(identifier: "en_US")))
            view.frame = NSRect(x: 0, y: 0, width: 560, height: 80)
            view.layoutSubtreeIfNeeded()
            let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: picture)
            return picture.tiffRepresentation
        }
        let before = try picture()
        s.rig.kept.setBelow([ids[0]], .changes, true)
        XCTAssertEqual(all(), [nil, nil, nil, "and 1 row below", "and 1 row below", "and 1 row below"])
        XCTAssertNotEqual(try picture(), before, "and the sheet shows it")
        s.rig.kept.setBelow([ids[1]], .changes, true)
        s.rig.kept.setBelow([ids[0]], .holds, true)
        XCTAssertEqual(all(), ["and 1 row below", "and 1 row below", nil, "and 2 rows below", "and 2 rows below", "and 2 rows below"])
        s.rig.kept.hold([ids[0]], .still)
        await s.rig.serve()
        XCTAssertEqual(all().first, .some(nil), "held: the next press lets go, and that goes to none")
        s.rig.kept.setBelow([ids[0]], .letsGo, true)
        XCTAssertEqual(all().prefix(3), ["and 1 row below", "and 1 row below", "and 1 row below"])
        XCTAssertNil(s.hotkeys.below(ProcessLabKeyLine(id: 1, act: .next), .search))
    }

    func testAFrontChangeEndsWhatAKeyHolds() async {
        let s = Rig(), ids = s.rig.rows([5, 6])
        await s.open()
        s.front(7)
        s.add(.row(ids[0]), .set, Rig.k, "99", held: true)
        s.add(.row(ids[1]), .hold, Rig.j, held: true)
        s.down()
        s.down(Rig.j)
        await s.rig.serve()
        XCTAssertEqual(s.rig.held.count, 1)
        s.front(9)
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(ids[0]), 5)
        XCTAssertEqual(s.rig.held.count, 0)
        XCTAssertEqual(Set(s.taken), [Rig.k, Rig.j], "these keys still work")
        s.up()
        await s.rig.serve()
        XCTAssertEqual(s.rig.changes.count, 2, "the late key-up ends nothing twice")
    }

    func testARowDeletedWhileItsKeyIsDownGetsItsValueBack() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        s.add(.row(id), .set, Rig.k, "99", held: true)
        s.down()
        await s.rig.serve()
        s.rig.kept.delete([id])
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(5))
    }

    func testAProgramThatEndsWhileAKeyIsDownLeavesNothing() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        s.add(.row(id), .set, Rig.k, "99", held: true)
        s.down()
        s.rig.gone()
        s.hotkeys.follow(.over)
        s.up()
        await s.rig.serve()
        XCTAssertEqual(s.world.sounds, [], "what was under way does not count")
        await s.open()
        XCTAssertTrue(s.down(), "and the next program can be changed")
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 99)
    }

    func testHoldingWithKeys() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        let line = s.add(.row(id), .hold, Rig.k, held: true)
        s.add(.row(id), .letGo, Rig.j)
        s.down()
        await s.rig.serve()
        XCTAssertNotNil(s.rig.hand.holds[id])
        s.up()
        await s.rig.serve()
        XCTAssertNil(s.rig.hand.holds[id])
        s.rig.kept.hold([id], .still)
        await s.rig.serve()
        s.down()
        s.up()
        await s.rig.serve()
        XCTAssertNotNil(s.rig.hand.holds[id], "held before the press: it stays")
        s.down(Rig.j)
        await s.rig.serve()
        XCTAssertNil(s.rig.hand.holds[id])
        s.hotkeys.change(line, in: .row(id)) { ($0.act, $0.onlyWhileHeld) = (.switchHold, false) }
        s.down()
        await s.rig.serve()
        XCTAssertNotNil(s.rig.hand.holds[id])
        s.down()
        await s.rig.serve()
        XCTAssertNil(s.rig.hand.holds[id])
        XCTAssertEqual(s.rig.held.count, 0)
    }

    func testAHeldValueIsHeldAgainAsBefore() async {
        let s = Rig(), id = s.rig.rows([5])[0]
        await s.open()
        s.rig.kept.hold([id], .up)
        s.add(.row(id), .set, Rig.k, "99", held: true)
        s.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.held.values.map(\.bytes), [LabSessionRig.bytes(99)])
        s.up()
        await s.rig.serve()
        XCTAssertEqual(s.rig.held.values.map(\.bytes), [LabSessionRig.bytes(5)])
        XCTAssertEqual(s.rig.hand.holds[id]?.way, .up)
    }

    // MARK: the search

    func testKeysOfTheSearch() async {
        let s = Rig(), lab = s.rig.lab
        await s.open()
        let line = s.add(.search, .next, Rig.k)
        func press(_ act: ProcessLabKeyAct) {
            s.hotkeys.change(line, in: .search) { $0.act = act }
            s.world.sounds = []
            s.down()
        }
        for act in ProcessLabKeyAct.ofSearch where act != .pause {
            let before = s.rig.session.panel
            press(act)
            XCTAssertEqual(s.rig.session.panel, before, "\(act) is of no use yet")
            XCTAssertFalse(s.rig.session.words?.isEmpty ?? true, "\(act)")
            XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.refused])
        }
        for (act, rule) in [(ProcessLabKeyAct.increased, RuleKind.up), (.decreased, .down), (.changed, .changed), (.notChanged, .same)] {
            if s.rig.session.panel.phase == .before { await lab.search(9) }
            press(act)
            XCTAssertEqual(s.rig.session.panel.fields.rule, rule)
            guard case .next(let search, _)? = lab.tool.asked.last else { return XCTFail("\(act) asked nothing") }
            XCTAssertEqual(search.rule.kind, rule)
            XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.done])
            press(.next)
            XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.refused], "one at a time")
            press(.stop)
            XCTAssertEqual(lab.tool.said.last, "cancel")
            await lab.answer(.success(.started))
            await lab.say(.done(found: 9))
        }
        press(.undo)
        XCTAssertEqual(lab.tool.asked.last, .undo())
        await lab.answer(.success(.undone(found: 9)))
        press(.newSearch)
        XCTAssertEqual(s.rig.session.panel.phase, .before)
    }

    /// #3601: the tool does one search at a time.
    func testAKeySaysWhichSearchIsInTheWay() async {
        let s = Rig(), lab = s.rig.lab, session = lab.session
        await s.open()
        session.show(tab: session.newTab())
        await lab.search(9)
        session.show(tab: session.newTab())
        let hidden = session.tabs[1]
        s.add(.search, .next, Rig.k)
        await lab.search(4, set: 2)
        session.show(tab: hidden)
        session.send(.next)
        session.show(tab: session.tabs[2])
        let asked = lab.tool.asked.count
        s.down()
        XCTAssertEqual(lab.tool.asked.count, asked)
        XCTAssertEqual(session.words, "\u{201C}Search 2: 4 bytes\u{201D} is searching. Wait until it ends, or cancel it there.")
        XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.refused])
    }

    /// #3451
    func testAKeyPausesOnlyWithTheYesAndLetsGoOnWithoutIt() async {
        let s = Rig(), lab = s.rig.lab
        await s.open(allowed: false)
        s.add(.search, .pause, Rig.k)
        func pauses() -> [MemoryAsk] { lab.tool.asked.filter { $0 == .pause || $0 == .goOn } }
        s.down()
        XCTAssertEqual(pauses(), [])
        XCTAssertEqual(s.rig.session.words, ProcessLabPause.needsRight)
        XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.refused])
        await lab.say(.mayChange(.yes))
        s.down()
        XCTAssertEqual(pauses(), [], "the keys were not let go")
        s.up()
        s.down()
        XCTAssertEqual(pauses(), [.pause])
        s.up()
        s.down()
        XCTAssertEqual(pauses(), [.pause], "one question at a time")
        await lab.answer(.success(.paused(true)))
        s.rig.session.pressChanging()           // the yes is being taken back
        XCTAssertNotEqual(s.rig.session.changing, .yes)
        s.up()
        s.down()
        XCTAssertEqual(pauses(), [.pause, .goOn])
        XCTAssertEqual(ProcessLabKeyOwners.ofLab.first { $0.keys == "cmd+alt+p" }?.name, "Pause and Go On")
    }

    /// #3469
    func testAKeyDoesNotPauseAProgramThatGetsKeysFirstAndSoundsRefused() async {
        let s = Rig(), lab = s.rig.lab
        await s.open(allowed: true)
        s.add(.search, .pause, Rig.k)
        lab.front.taps = [LabSessionRig.tap(7)]
        s.down()
        XCTAssertFalse(lab.tool.asked.contains(.pause))
        XCTAssertEqual(s.rig.session.words, MemoryNo.getsInputFirst.words)
        XCTAssertEqual(s.world.sounds, [ProcessLabHotkeys.sounds.refused])
    }

    // MARK: the shared handler and the recorder

    func testTheSharedHandlerRunsAPressAsEverAndAKeyUpOnlyForWhoAsked() {
        var ran: [String] = []
        let handlers: [UInt32: () -> Void] = [1: { ran.append("press 1") }, 2: { ran.append("press 2") }], releases: [UInt32: () -> Void] = [2: { ran.append("up 2") }]
        func event(_ kind: Int, _ id: UInt32) -> Bool {
            let run = GlobalHotKey.action(UInt32(kind), id, handlers: handlers, releases: releases)
            run?()
            return run != nil
        }
        XCTAssertTrue(event(kEventHotKeyPressed, 1))
        XCTAssertFalse(event(kEventHotKeyReleased, 1), "goes on as if nobody had looked")
        XCTAssertTrue(event(kEventHotKeyPressed, 3), "an id nobody has: taken, and nothing runs, as before")
        XCTAssertEqual(ran, ["press 1"])
        XCTAssertTrue(event(kEventHotKeyPressed, 2))
        XCTAssertTrue(event(kEventHotKeyReleased, 2))
        XCTAssertEqual(ran, ["press 1", "press 2", "up 2"])
    }

    func testTheRecorderTakesAKeyAloneOnlyHere() throws {
        let saved = RecorderView.announce
        defer { RecorderView.announce = saved }
        var said: [String] = []
        RecorderView.announce = { said.append($0) }
        let a = try key("a", UInt16(kVK_ANSI_A))
        let view = RecorderView()
        view.takesAnyKey = true
        view.combo = .none
        XCTAssertEqual(view.accessibilityLabel(), "Unset")
        var got: [KeyCombo] = []
        view.onChange = { got.append($0) }
        view.recording = true
        XCTAssertNil(view.handle(a))
        XCTAssertEqual(got.map(\.chord), [Rig.bare.chord])
        XCTAssertEqual(view.accessibilityLabel(), "A")
        XCTAssertEqual(said, ["A"])
        XCTAssertEqual(Rig.k.anyLabel, "\u{2325}K")
    }

    // MARK: the sheet

    private func key(_ letters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: letters,
                                       charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code))
    }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    func testControlHAndTheRowMenuOpenTheSheetOfOneRow() async throws {
        _ = ThemeStore.shared
        let s = Rig(), ids = s.rig.rows([5, 6]), pane = KeptTablePane(model: s.rig.kept), controller = pane.controller
        s.rig.kept.undoManager = { [undo = s.rig.undo] in undo }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 260), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        addTeardownBlock { @MainActor in window.contentView = nil }
        var sheets: [ProcessLabHotkeysWindow] = []
        controller.present = { sheet, _ in if let sheet = sheet as? ProcessLabHotkeysWindow { sheets.append(sheet) } }
        await s.open()
        s.add(.row(ids[0]), .hold, Rig.k)
        controller.outline.selectRowIndexes([0], byExtendingSelection: false)
        controller.outline.keyDown(with: try key("h", UInt16(kVK_ANSI_H), .control))
        XCTAssertEqual(sheets.count, 1)
        XCTAssertTrue(s.hotkeys.isShown)
        XCTAssertEqual(s.taken, [])
        sheets.last?.cancelOperation(nil)
        XCTAssertFalse(s.hotkeys.isShown)
        XCTAssertEqual(s.taken, [Rig.k])
        let item = try XCTUnwrap(controller.menu(at: 0).items.first { $0.title == "Hotkeys\u{2026}" } as? ProcessMenuItem)
        XCTAssertTrue(item.isEnabled)
        item.press()
        XCTAssertEqual(sheets.count, 2)
        sheets.last?.leave()
        controller.outline.selectRowIndexes([0, 1], byExtendingSelection: false)
        XCTAssertEqual(controller.menu(at: 0).items.first { $0.title == "Hotkeys\u{2026}" }?.isEnabled, false, "of one row")
    }

    func testTheLabHandsItsKeysOnAndClosesWithThem() async throws {
        _ = ThemeStore.shared
        let lab = LabSessionRig(), world = Rig.World(), picker = LabRig([])
        let model = ProcessLabModel(session: lab.session, picker: picker.picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in PlaceLibraries([], number: 1) },
                                    keys: Rig.hands(world))
        let window = ProcessLabWindow { model }
        window.present = { _ in }
        window.rememberFrame = { _ in }
        window.isCovered = { _ in false }
        window.quitting = NotificationCenter()
        var sheets: [NSWindow] = []
        window.begin = { sheet, _ in sheets.append(sheet) }
        window.show()
        addTeardownBlock { @MainActor in window.close() }
        await lab.open()
        model.run(.hotkeys)
        let sheet = try XCTUnwrap(sheets.first as? ProcessLabHotkeysWindow)
        let id = try XCTUnwrap(model.hotkeys.add(.search))
        model.hotkeys.change(id, in: .search) { $0.keys = Rig.k }
        sheet.leave()
        XCTAssertEqual(world.handles.filter(\.isTaken).count, 1, "the model tells the hotkeys that a program is open")
        window.close()
        XCTAssertEqual(world.handles.filter(\.isTaken).count, 0)
        XCTAssertEqual(lab.session.state, .none)
    }

    private func sheet(_ s: Rig) async throws -> ProcessLabHotkeysWindow {
        let ids = s.rig.rows([5, 6])
        s.rig.kept.move([ids[1]], to: .into(ids[0]))        // #3535
        s.rig.kept.setBelow([ids[0]], .changes, true)
        s.world.owners = [Rig.j: "Open Runner (\u{2303}J)"]
        await s.open()
        let place = ProcessLabHotkeys.Place.row(ids[0])
        s.add(place, .raise, Rig.k, "10", held: true)
        s.add(place, .hold, Rig.j)
        let window = try XCTUnwrap(s.hotkeys.sheet(for: place) as? ProcessLabHotkeysWindow)
        addTeardownBlock { @MainActor in window.leave(); window.contentViewController = nil }
        for _ in 0..<8 { window.contentView?.layoutSubtreeIfNeeded(); await s.rig.lab.settle() }
        return window
    }

    func testTheSheetFitsInEachTextSize() async throws {
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for scale in [0.85, 1, 1.15] as [CGFloat] {
            ThemeRuntime.scale = scale
            let s = Rig(), window = try await sheet(s), page = try XCTUnwrap(window.contentView)
            XCTAssertEqual(page.bounds.width, ProcessLabHotkeysView.size(scale: scale).width, accuracy: 1)
            let recorders = Self.views(RecorderView.self, in: page)
            XCTAssertEqual(recorders.compactMap { $0.accessibilityLabel() }, ["Keys, Option K", "Keys, Control J"])
            let value = try XCTUnwrap(Self.views(NSTextField.self, in: page).first { $0.accessibilityLabel() == "Value" })
            XCTAssertGreaterThan(value.convert(value.bounds, to: page).width, 50 * scale, "room for a number at \(scale)")
            // A permanent scroll bar takes 17 points at most.
            let room = page.bounds.width - 24 * scale - 17
            for (place, acts) in [(ProcessLabHotkeys.Place.search, ProcessLabKeyAct.ofSearch), (.row(try XCTUnwrap(s.rig.kept.list.children(of: nil).first)), ProcessLabKeyAct.ofRow)] {
                for act in acts {
                    let row = ProcessLabHotkeyRow(hotkeys: s.hotkeys, place: place, line: ProcessLabKeyLine(id: 99, act: act, keys: Rig.k, value: "10"), leave: {})
                    XCTAssertLessThanOrEqual(NSHostingView(rootView: row).fittingSize.width, room, "\(act) at \(scale)")
                    let text = NSAttributedString(string: act.title, attributes: [.font: NSFont.systemFont(ofSize: 12 * scale)]).size().width
                    XCTAssertLessThan(text + 30, 160 * scale, "\(act) beside its arrow at \(scale)")
                }
            }
        }
    }

    /// For the eye.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            let s = Rig(), window = try await sheet(s)
            window.appearance = look
            window.contentView?.appearance = look
            for _ in 0..<8 { window.contentView?.layoutSubtreeIfNeeded(); await s.rig.lab.settle() }
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("hotkeys-\(isDark ? "dark" : "light").png"))
        }
    }
}

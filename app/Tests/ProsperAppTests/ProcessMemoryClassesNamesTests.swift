import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3424: the methods of classes as the last layer of a program's names.
final class ProcessMemoryClassesNamesTests: XCTestCase {
    private let base = ImageMaker.base
    private static let path = "/Applications/Game.app/Contents/MacOS/Game"

    /// Methods at a function without a name, at one that has one, inside of one, and one the table names too.
    private func maker(slide: UInt64 = 0, form: ClassMaker.Form = .near) -> ClassMaker {
        var maker = ClassMaker()
        maker.slide = slide
        maker.type("Shape", [("area", 0x500), ("help", 0x480), ("inside", 0x520), ("same", 0x440)], form: form)
        return maker
    }

    private func game() -> NamesRig.Module {
        var module = maker().module(Self.path, id: 1, isMain: true)
        module.maker.symbols += [.init(name: "-[Shape same]", type: 0x0E, section: 1, value: base + 0x440),
                                 .init(name: "__ZN5Shape4areaEi", type: 0x0F, section: 1, value: base + 0x5C0)]
        return module
    }

    private func start(_ rig: NamesRig, own: ProgramOwnCache? = nil, limit: Int = 256 << 20) throws -> (ProgramNames, [ProgramModule.ID]) {
        let names = rig.names(own: own, limit: limit)
        XCTAssertEqual(names.look(), .known)
        return (names, try XCTUnwrap(names.modules).all.map(\.id))
    }

    private func shown(_ names: ProgramNames, _ addresses: UInt64...) -> [String] { names.answer { $0.names(of: addresses) }.value.map(\.shown) }
    private func found(_ names: ProgramNames, _ name: String) -> [UInt64] { names.answer { $0.addresses(of: name) }.value.map { $0.address - base } }
    private func all(_ names: ProgramNames) throws -> [ImageName] {
        let hits = try XCTUnwrap(names.view.names(ProgramNameFilter())).value
        return hits.page(0..<hits.count).map(\.name)
    }

    func testTheMethodsComeLastAndFillOnlyWhatHasNoName() throws {
        let rig = NamesRig([game()]), (names, ids) = try start(rig)
        names.follow(inView: ids)
        for _ in 0..<3 { rig.step() }
        XCTAssertEqual(names.view.slots[ids[0]]?.layer, .readable)
        let places = [0x480, 0x500, 0x524, 0x440].map { base + $0 }
        XCTAssertEqual(places.flatMap { shown(names, $0) }, ["_helper", "sub_500", "sub_500+24", "_only_exported"])
        let before = try all(names)
        XCTAssertEqual(names.state(of: ids[0]), .names(before.count, isAll: true, damage: []))
        XCTAssertEqual(names.answer { $0.names(of: places) }.isFinal, true)
        XCTAssertEqual(names.answer { $0.addresses(of: "-[Shape area]") }.loading, 1, "a method can still come")
        XCTAssertEqual(names.answer { $0.addresses(of: "area") }.loading, 0)
        XCTAssertEqual(names.progress, ProgramNamesProgress(done: 0, of: 1, current: ids[0], isClasses: true))
        XCTAssertEqual(names.progress.map { ProgramNamesWords.progress($0, locale: Locale(identifier: "en_US")) }, "Loading names of methods: 0 of 1")

        XCTAssertEqual(rig.all(), 1)
        XCTAssertEqual(places.flatMap { shown(names, $0) }, ["_helper", "-[Shape area]", "-[Shape inside]+4", "_only_exported"])
        let after = try all(names)
        XCTAssertEqual(before.filter { !after.contains($0) }.map(\.name), ["sub_500"], "nothing else is thrown away")
        XCTAssertEqual(after.filter { !before.contains($0) }.map(\.name), ["-[Shape help]", "-[Shape area]", "-[Shape inside]"])
        XCTAssertEqual(after.compactMap(\.address), after.compactMap(\.address).sorted())
        XCTAssertEqual(names.state(of: ids[0]), .names(after.count, isAll: true, damage: []))
        XCTAssertEqual(found(names, "-[Shape area]"), [0x500])
        XCTAssertEqual(found(names, "-[Shape same]"), [0x440])
        XCTAssertEqual(found(names, "sub_500"), [])
        XCTAssertEqual(found(names, "Shape::area(int)"), [0x5C0], "the readable forms belong to the same rows")
        for name in before.filter({ $0.address != nil && !$0.isNameless }) {
            XCTAssertTrue(found(names, name.name).contains((name.address ?? 0) - base), name.name)
        }
        XCTAssertEqual(names.answer { $0.addresses(of: "-[Shape area]") }.loading, 0)
        XCTAssertEqual(names.answer { $0.function(at: self.base + 0x524) }.value?.start, base + 0x500, "a method is no start of a function")
        XCTAssertEqual(names.progress, ProgramNamesProgress(done: 1, of: 1, current: nil))
        let hits = try XCTUnwrap(names.view.names(ProgramNameFilter("[shape IN"))).value
        XCTAssertEqual(hits.page(0..<9).map(\.shown), ["-[Shape inside]"])
    }

    /// More methods at one place than are looked through for the best name.
    func testANameOfTheTableStaysTheFirst() throws {
        var classes = ClassMaker()
        classes.slide = 0
        classes.type("Folded", (0..<100).map { ("m\($0)", 0x480) } + (0..<100).map { ("n\($0)", 0x500) })
        let rig = NamesRig([classes.module(Self.path, id: 1, isMain: true)]), (names, ids) = try start(rig)
        names.follow(inView: ids)
        rig.all()
        XCTAssertEqual(shown(names, base + 0x484, base + 0x500), ["_helper+4", "-[Folded n0]"])
    }

    func testLeaveStopsIt() throws {
        let rig = NamesRig([game()]), (names, ids) = try start(rig)
        names.follow(inView: ids)
        for _ in 0..<3 { rig.step() }
        rig.forgetReads()
        rig.onRead = { [unowned rig, unowned names] _ in
            rig.onRead = { _ in }
            names.leave()
        }
        XCTAssertEqual(rig.all(), 1)
        XCTAssertGreaterThan(rig.reads.count, 0)
        XCTAssertEqual(names.view.slots[ids[0]]?.layer, .readable, "what came late is not taken")
        XCTAssertEqual(shown(names, base + 0x500), ["sub_500"])
        XCTAssertNil(names.progress)
        names.follow(inView: ids)
        names.stop(ids[0])
        rig.forgetReads()
        rig.all()
        XCTAssertEqual(rig.reads, [], "stopped before it began")
        names.ask(for: ids)
        XCTAssertEqual(rig.all(), 1, "only what is not there yet")
        XCTAssertEqual(shown(names, base + 0x500), ["-[Shape area]"])
    }

    func testAModuleLetGoLosesThemToo() throws {
        let other = NamesRig.Module(path: "/opt/lib/libone.dylib", slide: 0x40_0000, id: 2)
        let rig = NamesRig([game(), other]), (whole, first) = try start(rig)
        whole.ask(for: [first[0]])
        rig.all()
        let size = whole.bytes
        let (names, ids) = try start(rig, limit: size + 10)
        names.ask(for: [ids[0]])
        XCTAssertEqual(rig.all(), 4)
        XCTAssertEqual(shown(names, base + 0x500), ["-[Shape area]"])
        names.ask(for: [ids[1]])
        rig.all()
        XCTAssertEqual(names.state(of: ids[0]), .letGo)
        XCTAssertNil(names.view.slots[ids[0]]?.table)
        XCTAssertEqual(shown(names, base + 0x500), ["program+500"])

        // No room for the methods alone: the names of the tables stay.
        let (some, own) = try start(rig, limit: size - 10)
        some.ask(for: [own[0]])
        XCTAssertEqual(rig.all(), 4)
        XCTAssertEqual(shown(some, base + 0x500, base + 0x480), ["sub_500", "_helper"])
        guard case .names(_, isAll: true, damage: []) = some.state(of: own[0]) else { return XCTFail("they can be used") }
    }

    func testADamagedClassIsSaidInTheState() throws {
        var classes = maker()
        classes.type("Bad", list: 0x10)
        let rig = NamesRig([classes.module(Self.path, id: 1, isMain: true)]), (names, ids) = try start(rig)
        names.follow(inView: ids)
        rig.all()
        XCTAssertEqual(shown(names, base + 0x500), ["-[Shape area]"])
        guard case .names(_, isAll: true, let damage) = names.state(of: ids[0]) else { return XCTFail("the rest can be used") }
        XCTAssertEqual(damage, [ImageDamage(.classes, .outside)])
    }

    /// The place from which shared names count is ours, so it is right only for a library that is read in our own memory.
    func testNamesOfTheSharedCacheComeOnlyWithTheSameCache() throws {
        let id = UUID(), cache = ProgramSharedCache(id: id, slide: 0x5000), classes = maker(slide: 0x4000_0000, form: .shared)
        let library = classes.module("/usr/lib/libone.dylib", id: 2, isCached: true), here = NamesRig([library])
        for (ours, isSame) in [(cache, true), (ProgramSharedCache(id: UUID(), slide: 0x5000), false)] {
            let rig = NamesRig([library], cache: cache)
            let (names, ids) = try start(rig, own: ProgramOwnCache(cache: ours, memory: here, selectors: classes.selectors))
            names.ask(for: ids)
            XCTAssertEqual(rig.all(), 4)
            XCTAssertEqual(shown(names, base + 0x4000_0500), [isSame ? "-[Shape area]" : "sub_500"])
            guard case .names(_, isAll: true, let damage) = names.state(of: ids[0]) else { return XCTFail("the tables are there") }
            XCTAssertEqual(damage, isSame ? [] : [ImageDamage(.classes, .unknownBase)])
        }
    }
}

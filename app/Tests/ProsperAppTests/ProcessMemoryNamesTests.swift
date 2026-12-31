import Foundation
import MachO
@testable import ProcessMemoryCore
import XCTest

/// #3415: the names of a whole program, read when they are asked for.
final class ProcessMemoryNamesTests: XCTestCase {
    private typealias Module = NamesRig.Module
    private let base = ImageMaker.base
    private let app = NamesRig.Module(path: "/Applications/Game.app/Contents/MacOS/Game", slide: 0, isMain: true, id: 1)
    private let one = NamesRig.Module(path: "/opt/lib/libone.dylib", slide: 0x40_0000, id: 2)
    private let two = NamesRig.Module(path: "/opt/lib/libtwo.dylib", slide: 0x80_0000, id: 3)

    private func start(_ rig: NamesRig, own: ProgramOwnCache? = nil, limit: Int = 256 << 20) throws -> (ProgramNames, [ProgramModule.ID]) {
        let names = rig.names(own: own, limit: limit)
        XCTAssertEqual(names.look(), .known)
        return (names, try XCTUnwrap(names.modules).all.map(\.id))
    }

    private func shown(_ names: ProgramNames, _ addresses: UInt64...) -> [String] { names.answer { $0.names(of: addresses) }.value.map(\.shown) }

    private var rows: Int { get throws { try ImageRig.file(app.build()).count } }

    // MARK: Layers

    func testNamesComeInLayersAndEachCanBeUsed() throws {
        let rig = NamesRig([app, one]), (names, ids) = try start(rig)
        let exported = base + 0x40_0444, own = base + 0x40_0484
        XCTAssertEqual(shown(names, exported, own), ["libone.dylib+444", "libone.dylib+484"], "before anything was read")
        XCTAssertEqual(names.state(of: ids[1]), .notLoaded)
        XCTAssertNil(names.progress)
        XCTAssertEqual(names.answer { $0.names(of: [own]) }.missing, 1)

        names.follow(inView: [ids[1]])
        XCTAssertEqual(names.state(of: ids[1]), .loading(0))
        XCTAssertEqual(names.progress, ProgramNamesProgress(done: 0, of: 2, current: ids[1]))
        XCTAssertEqual(names.answer { $0.names(of: [own]) }.loading, 1)
        rig.forgetReads()
        rig.step()
        XCTAssertEqual(shown(names, exported, own), ["_only_exported+4", "libone.dylib+484"], "a function without a name may get one yet")
        let head = try XCTUnwrap(names.modules?.all.last?.head), table = try XCTUnwrap(head.symbols.flatMap { head.range($0.table) })
        XCTAssertFalse(rig.reads.contains { table.contains($0) }, "the whole table was not asked for")
        XCTAssertEqual(names.answer { $0.function(at: own) }.value, ImageFunction(start: base + 0x40_0480, upTo: 0x80))
        guard case .loading(let some) = names.state(of: ids[1]) else { return XCTFail("it has more to come") }
        XCTAssertGreaterThan(some, 0)

        XCTAssertEqual(names.progress?.current, ids[0], "each layer for all modules, the main file after those in view")
        rig.step()
        XCTAssertEqual(names.progress?.current, ids[1])
        rig.step()
        XCTAssertEqual(shown(names, exported, own), ["_only_exported+4", "_helper+4"])
        XCTAssertEqual(names.state(of: ids[1]), .names(try rows, isAll: true, damage: []))
        XCTAssertEqual(names.progress, ProgramNamesProgress(done: 1, of: 2, current: ids[0]))
        XCTAssertTrue(names.answer { $0.names(of: [own]) }.isFinal)
        XCTAssertEqual(rig.all(), 3, "the main file's table, and the readable forms of both")
        XCTAssertEqual(names.progress, ProgramNamesProgress(done: 2, of: 2, current: nil))
        XCTAssertEqual(rig.changeCount, 7, "the list and six pieces")
    }

    func testOnlyWhatIsAskedForIsRead() throws {
        let rig = NamesRig([app, one, two]), (names, ids) = try start(rig)
        names.follow(inView: [ids[1]])
        XCTAssertEqual(rig.waiting, 1, "one at a time")
        rig.all()
        XCTAssertEqual(names.state(of: ids[2]), .notLoaded)
        names.ask(for: [ids[2]])
        XCTAssertEqual(rig.all(), 3)
        XCTAssertEqual(names.state(of: ids[2]), .names(try rows, isAll: true, damage: []))
        names.ask(for: ids)
        names.follow(inView: ids)
        XCTAssertEqual(rig.waiting, 0, "all is there")
    }

    func testNothingRunsWhenNobodyLooks() throws {
        let rig = NamesRig([app, one]), (names, ids) = try start(rig)
        names.follow(inView: [ids[1]])
        rig.step()
        rig.forgetReads()
        names.leave()
        XCTAssertNil(names.progress)
        XCTAssertEqual(rig.all(), 1, "the one that was on its way")
        XCTAssertEqual(rig.reads, [])
        XCTAssertEqual(names.view.slots[ids[1]]?.layer, .exports)
        guard case .names(let some, isAll: false, damage: []) = names.state(of: ids[1]) else { return XCTFail("what was read stays") }
        XCTAssertGreaterThan(some, 0)
        rig.load([app])
        names.look()
        XCTAssertEqual(rig.waiting, 0)
        names.follow(inView: [])
        XCTAssertGreaterThan(rig.all(), 0, "somebody is back")

        var gone: ProgramNames? = rig.names()
        gone?.look()
        gone?.follow(inView: [])
        gone = nil
        rig.forgetReads()
        rig.all()
        XCTAssertEqual(rig.reads, [], "the names themselves were given up")
    }

    // MARK: Stop

    func testStopAndStartAgain() throws {
        let rig = NamesRig([app, one]), (names, ids) = try start(rig)
        names.follow(inView: [ids[1]])
        rig.step()
        rig.step()
        // In the middle of the whole table.
        rig.onRead = { [unowned rig, unowned names] _ in
            rig.onRead = { _ in }
            names.stop(ids[1])
        }
        rig.step()
        XCTAssertEqual(names.state(of: ids[1]), .stopped)
        XCTAssertEqual(names.view.slots[ids[1]]?.layer, .exports, "the late table is not taken")
        XCTAssertEqual(shown(names, base + 0x40_0444), ["_only_exported+4"], "what is there can be used")
        rig.all()
        XCTAssertEqual(names.state(of: ids[0]), .names(try rows, isAll: true, damage: []), "the others go on")
        names.follow(inView: [])
        names.follow(inView: [ids[1]])
        XCTAssertEqual(rig.waiting, 0, "scrolling does not start it again")
        names.ask(for: [ids[1]])
        rig.all()
        XCTAssertEqual(names.state(of: ids[1]), .names(try rows, isAll: true, damage: []))
    }

    func testStopAllAndAskWhileTheOldOneStillEnds() throws {
        let rig = NamesRig([app, one]), (names, ids) = try start(rig)
        names.follow(inView: [ids[1]])
        names.stop()
        XCTAssertEqual(ids.map { names.state(of: $0) }, [.stopped, .stopped])
        names.ask(for: [ids[1]])
        XCTAssertEqual(rig.waiting, 1, "never two at once")
        rig.forgetReads()
        rig.step()
        XCTAssertEqual(rig.reads, [], "the stopped one reads nothing")
        XCTAssertEqual(rig.all(), 3)
        XCTAssertEqual(names.state(of: ids[1]), .names(try rows, isAll: true, damage: []))
        XCTAssertEqual(names.state(of: ids[0]), .stopped)
    }

    // MARK: A list that changes

    func testTheListChangesWhileAModuleLoads() throws {
        let rig = NamesRig([app, one, two]), (names, ids) = try start(rig), app = app, two = two, one = one
        names.follow(inView: [ids[1], ids[2]])
        rig.onRead = { [unowned rig, unowned names] _ in
            rig.onRead = { _ in }
            rig.load([app, two])
            names.look()
        }
        rig.step()
        XCTAssertNil(names.view.slots[ids[1]]?.table, "it is no longer there")
        rig.all()
        XCTAssertNil(names.view.slots[ids[1]])
        XCTAssertEqual(names.state(of: ids[2]), .names(try rows, isAll: true, damage: []))

        // The module that is being read stays: its table is right for the new list too.
        names.ask(for: [ids[2]])
        let answer = names.answer { $0.names(of: [self.base]) }
        XCTAssertTrue(names.isCurrent(answer))
        rig.load([app, two, one])
        names.look()
        XCTAssertFalse(names.isCurrent(answer))
        XCTAssertEqual(names.state(of: ids[2]), .names(try rows, isAll: true, damage: []), "not read again")
        names.follow(inView: [ids[1]])
        rig.onRead = { [unowned rig, unowned names] _ in
            rig.onRead = { _ in }
            rig.load([app, one])
            names.look()
        }
        rig.step()
        XCTAssertEqual(names.view.slots[ids[1]]?.layer, .exports)
        XCTAssertNil(names.view.slots[ids[2]])
    }

    func testAnotherFileAtTheSamePlaceIsReadAnew() throws {
        var other = one
        other.id = 7
        other.maker.symbols = [.init(name: "_other", type: 0x0F, section: 1, value: base + 0x480)]
        let rig = NamesRig([app, one]), (names, ids) = try start(rig)
        names.follow(inView: [ids[1]])
        rig.all()
        XCTAssertEqual(shown(names, base + 0x40_0480), ["_helper"])
        rig.load([app, other])
        names.look()
        XCTAssertEqual(shown(names, base + 0x40_0480), ["libone.dylib+480"])
        names.follow(inView: [try XCTUnwrap(names.modules?.all.last?.id)])
        rig.all()
        XCTAssertEqual(shown(names, base + 0x40_0480), ["_other"])
        XCTAssertEqual(names.state(of: ids[0]), .names(try rows, isAll: true, damage: []))
    }

    func testTheProgramEndsWhileAModuleLoads() throws {
        let rig = NamesRig([app, one]), (names, ids) = try start(rig)
        names.follow(inView: [ids[1]])
        rig.set(fault: .targetGone)
        rig.step()
        XCTAssertEqual(names.listState, .gone)
        XCTAssertEqual(rig.waiting, 0)
        XCTAssertNil(names.progress)
    }

    // MARK: The limit

    func testTheOneNotAskedForLongestGoesFirst() throws {
        let rig = NamesRig([app, one, two]), (whole, first) = try start(rig)
        whole.ask(for: [first[0]])
        rig.all()
        let size = whole.bytes
        XCTAssertGreaterThan(size, 0)

        let (names, ids) = try start(rig, limit: size * 2 + size / 2)
        names.ask(for: [ids[0]])
        rig.all()
        names.ask(for: [ids[1]])
        rig.all()
        // A question counts as asking.
        XCTAssertEqual(shown(names, base + 0x480), ["_helper"])
        names.ask(for: [ids[2]])
        rig.all()
        XCTAssertEqual(names.state(of: ids[1]), .letGo)
        XCTAssertEqual(names.state(of: ids[0]), .names(try rows, isAll: true, damage: []))
        XCTAssertEqual(names.state(of: ids[2]), .names(try rows, isAll: true, damage: []))
        XCTAssertLessThanOrEqual(names.bytes, size * 2 + size / 2)
        XCTAssertEqual(shown(names, base + 0x40_0480), ["libone.dylib+480"])
        XCTAssertEqual(rig.waiting, 0, "it does not come back by itself")
        names.follow(inView: [ids[1]])
        rig.all()
        XCTAssertEqual(names.state(of: ids[1]), .names(try rows, isAll: true, damage: []), "now it is in view")
    }

    func testNoRoomAtAllEndsAndSaysSo() throws {
        let rig = NamesRig([app, one, two]), (names, ids) = try start(rig, limit: 10)
        names.follow(inView: [ids[1], ids[2]])
        XCTAssertLessThan(rig.all(), 10, "it does not go round")
        XCTAssertEqual(ids.map { names.state(of: $0) }, [.letGo, .letGo, .letGo])
        XCTAssertEqual(names.bytes, 0)

        // Room for one: those asked for less are not read for nothing.
        let (whole, first) = try start(rig)
        whole.ask(for: [first[0]])
        rig.all()
        let (some, _) = try start(rig, limit: whole.bytes + 10)
        some.follow(inView: [ids[1]])
        some.ask(for: [ids[1]])
        XCTAssertLessThan(rig.all(), 10)
        XCTAssertEqual(some.state(of: ids[1]), .names(try rows, isAll: true, damage: []))
        XCTAssertEqual(some.state(of: ids[0]), .letGo)
    }

    // MARK: Questions

    func testManyAddressesInOneCallReadEachModuleOnce() throws {
        let rig = NamesRig([app, one, two]), (names, ids) = try start(rig)
        names.follow(inView: [ids[1], ids[2]])
        rig.forgetReads()
        XCTAssertEqual(rig.all(), 9, "three layers of three modules")
        let heads = try XCTUnwrap(names.modules).all.compactMap(\.head)
        for head in heads {
            let table = try XCTUnwrap(head.symbols.flatMap { head.range($0.table) })
            XCTAssertEqual(rig.reads.count { $0 == table.lowerBound }, 1)
        }
        rig.forgetReads()
        let addresses = (0..<100).map { base + UInt64($0 % 3) * 0x40_0000 + 0x400 + UInt64($0) }
        let answer = names.answer { $0.names(of: addresses) }
        XCTAssertEqual(rig.reads, [])
        XCTAssertEqual(answer.value.map(\.address), addresses)
        XCTAssertEqual(answer.loaded, 3)
        XCTAssertEqual(answer.value.first?.near?.text, "_main")
        XCTAssertEqual(answer.value.last?.near?.text, "_only_exported + 0x23", "of two names at one place the one others may use")
    }

    func testTheNameOfAnAddress() throws {
        let rig = NamesRig([app]), (names, ids) = try start(rig)
        names.follow(inView: ids)
        rig.all()
        XCTAssertEqual(shown(names, base + 0x480, base + 0x4FF, base + 0x500, base + 0x504), ["_helper", "_helper+7F", "sub_500", "sub_500+4"])
        XCTAssertEqual(shown(names, base + 0x60C, base + 0x610), ["_malloc", "_malloc+4"], "a stub has the name of what it leads to")
        XCTAssertEqual(shown(names, base + 0x650), ["program+650"], "not the last name of another section")
        XCTAssertEqual(shown(names, 0x1000), ["1000"])
        XCTAssertEqual(shown(names, ImageMaker.data + 0x9), ["_value+1"])
    }

    func testTheAddressesOfAName() throws {
        var library = one
        library.maker.symbols.append(.init(name: "__ZN5Shape4areaEi", type: 0x0F, section: 1, value: base + 0x500))
        let rig = NamesRig([app, library, two]), (names, ids) = try start(rig)
        func find(_ text: String) -> [String] {
            names.answer { $0.addresses(of: text) }.value.map { "\($0.module.path.suffix(6)) \(String($0.address - $0.module.header, radix: 16))" + ($0.isStub ? " stub" : "") }
        }
        XCTAssertEqual(find("_main"), [])
        XCTAssertEqual(names.answer { $0.addresses(of: "_main") }.missing, 3)
        names.follow(inView: [ids[1]])
        XCTAssertEqual(names.answer { $0.addresses(of: "_main") }.loading, 2)
        rig.all()
        XCTAssertEqual(find("_main"), ["S/Game 400", ".dylib 400"], "of all that is loaded")
        XCTAssertEqual(find("main"), find("_main"), "without the compiler's underscore")
        XCTAssertEqual(find("libone.dylib!_main"), [".dylib 400"])
        XCTAssertEqual(find("program!_helper"), ["S/Game 480", "S/Game 5c0"])
        XCTAssertEqual(find("libtwo.dylib!_main"), [])
        XCTAssertEqual(names.answer { $0.addresses(of: "libtwo.dylib!_main") }.missing, 1)
        XCTAssertEqual(find("nothere!_main"), [], "no module of that name, and no such name")
        XCTAssertEqual(find("_mai"), [], "the whole name")
        XCTAssertEqual(find("__ZN5Shape4areaEi"), [".dylib 500"])
        XCTAssertEqual(find("Shape::area(int)"), [".dylib 500"])
        XCTAssertEqual(find("libone.dylib!Shape::area(int)"), [".dylib 500"])
        XCTAssertEqual(find("program!_malloc"), ["S/Game 60c stub"])
        XCTAssertEqual(find(""), [])
        XCTAssertTrue(names.answer { $0.addresses(of: "libone.dylib!_main") }.isFinal)
        XCTAssertEqual(shown(names, base + 0x40_0504), ["Shape::area(int)+4"])
    }

    func testNamesByAFilterInPages() throws {
        var library = one
        library.maker.symbols.append(.init(name: "__ZN5Shape4areaEi", type: 0x0F, section: 1, value: base + 0x500))
        let rig = NamesRig([app, library]), (names, ids) = try start(rig)
        func hits(_ filter: ProgramNameFilter) throws -> ProgramNameHits { try XCTUnwrap(names.view.names(filter)).value }
        names.follow(inView: [ids[1]])
        rig.step()
        XCTAssertTrue(try hits(ProgramNameFilter()).page(0..<100).allSatisfy { $0.kind != .nameless }, "they may get a name yet")
        rig.all()
        let all = try hits(ProgramNameFilter())
        XCTAssertEqual(all.count, try rows * 2, "the one name more is that of a function without one")
        let pages = stride(from: 0, to: all.count + 7, by: 7).flatMap { all.page($0..<$0 + 7) }
        XCTAssertEqual(pages, all.page(0..<all.count), "each once, over the border of two modules too")
        XCTAssertEqual(pages.count, all.count)
        XCTAssertEqual(pages.first?.module, ids[0])
        XCTAssertEqual(all.page(all.count..<all.count + 7), [])
        XCTAssertEqual(try hits(ProgramNameFilter("HELPER")).page(0..<9).map(\.name.name), ["_helper", "_helper", "_helper", "_helper"])
        XCTAssertEqual(try hits(ProgramNameFilter("helper", module: ids[1])).count, 2)
        XCTAssertEqual(try hits(ProgramNameFilter(kinds: [.imported], module: ids[0])).page(0..<9).map(\.name.name), ["_free", "_malloc"])
        XCTAssertEqual(try hits(ProgramNameFilter(kinds: [.nameless])).page(0..<9).map(\.name.name), ["sub_500"])
        XCTAssertEqual(try hits(ProgramNameFilter("moved", kinds: [.elsewhere], module: ids[0])).count, 1)
        XCTAssertEqual(try hits(ProgramNameFilter("shape::AREA")).page(0..<9).map(\.shown), ["Shape::area(int)"])
        XCTAssertEqual(try hits(ProgramNameFilter("Shape::other")).count, 0)
        XCTAssertNil(names.view.names(ProgramNameFilter("helper"), isWanted: { false }))
    }

    func testFunctionsAroundAnAddress() throws {
        let rig = NamesRig([app]), (names, ids) = try start(rig)
        XCTAssertNil(names.answer { $0.function(at: self.base + 0x410) }.value)
        XCTAssertEqual(names.answer { $0.function(at: self.base + 0x410) }.missing, 1)
        names.follow(inView: ids)
        rig.all()
        func found(_ find: (ProgramNamesView) -> ProgramAnswer<ImageFunction?>) -> UInt64? { names.answer(find).value.map { $0.start - base } }
        XCTAssertEqual(names.answer { $0.function(at: self.base + 0x4A0) }.value, ImageFunction(start: base + 0x480, upTo: 0x80))
        XCTAssertEqual(found { $0.function(after: self.base + 0x4A0) }, 0x500)
        XCTAssertEqual(found { $0.function(after: self.base + 0x480) }, 0x500)
        XCTAssertEqual(found { $0.function(before: self.base + 0x4A0) }, 0x440)
        XCTAssertEqual(found { $0.function(before: self.base + 0x480) }, 0x440)
        XCTAssertNil(found { $0.function(before: self.base + 0x410) }, "the first one")
        XCTAssertNil(found { $0.function(after: self.base + 0x5C0) }, "the last one")
        XCTAssertEqual(found { $0.function(before: self.base + 0x650) }, 0x5C0, "from a place that is in none")
        XCTAssertEqual(found { $0.function(after: self.base) }, 0x400)
    }

    func testADamagedModuleLeavesTheOthers() throws {
        var torn = one, broken = two
        torn.maker.trie = [0, 1, 95]
        broken.damage = { [0] + $0.dropFirst() }
        let rig = NamesRig([app, torn, broken]), (names, ids) = try start(rig)
        names.follow(inView: [ids[2], ids[1]])
        rig.all()
        XCTAssertEqual(names.state(of: ids[2]), .damaged(.notAnImage))
        guard case .names(let count, isAll: true, damage: let damage) = names.state(of: ids[1]) else { return XCTFail("the rest can be used") }
        XCTAssertGreaterThan(count, 0)
        XCTAssertEqual(damage.map(\.part), [.exports])
        XCTAssertEqual(names.state(of: ids[0]), .names(try rows, isAll: true, damage: []))
        XCTAssertEqual(names.progress, ProgramNamesProgress(done: 3, of: 3, current: nil))
        XCTAssertEqual(shown(names, base + 0x40_0480), ["_helper"])
    }

    // MARK: The shared cache

    func testALibraryOfTheSameCacheIsReadInOurOwnMemory() throws {
        let id = UUID(), cache = ProgramSharedCache(id: id, slide: 0x5000), cached = Module(path: "/usr/lib/libone.dylib", slide: 0x40_0000, id: 2, isCached: true)
        func readAtOurs(_ ours: ProgramSharedCache, _ mine: Module, _ theirs: Module) throws -> (ours: Int, theirs: Int) {
            let here = NamesRig([mine]), rig = NamesRig([app, theirs], cache: cache)
            let (names, ids) = try start(rig, own: ProgramOwnCache(cache: ours, memory: here))
            names.ask(for: [ids[1]])
            rig.forgetReads()
            rig.all()
            XCTAssertEqual(shown(names, base + 0x40_0480), ["_helper"])
            return (here.reads.count, rig.reads.count)
        }
        let same = try readAtOurs(cache, cached, cached)
        XCTAssertGreaterThan(same.ours, 0)
        XCTAssertEqual(same.theirs, 0)
        for other in [ProgramSharedCache(id: UUID(), slide: 0x5000), ProgramSharedCache(id: id, slide: 0x9000)] {
            let read = try readAtOurs(other, cached, cached)
            XCTAssertEqual(read.ours, 0)
            XCTAssertGreaterThan(read.theirs, 0)
        }
        var changed = cached
        changed.id = 9
        XCTAssertGreaterThan(try readAtOurs(cache, changed, cached).theirs, 0, "something else lies there")
        var file = cached
        file.isCached = false
        XCTAssertEqual(try readAtOurs(cache, file, file).ours, 0, "a library that is no part of the cache")
    }

    // MARK: Texts

    func testWhatTheRowsSay() {
        let locale = Locale(identifier: "en_US")
        func text(_ state: ProgramNamesState) -> String { ProgramNamesWords.state(state, locale: locale) }
        XCTAssertEqual(text(.notLoaded), "Not loaded")
        XCTAssertEqual(text(.loading(0)), "Loading\u{2026}")
        XCTAssertEqual(text(.loading(1_200)), "Loading\u{2026} 1,200 names so far")
        XCTAssertEqual(text(.names(1, isAll: true, damage: [])), "1 name")
        XCTAssertEqual(text(.names(20, isAll: false, damage: [])), "20 names so far")
        XCTAssertEqual(text(.names(20, isAll: true, damage: [.init(.exports, .cutOff), .init(.starts, .outside)])),
                       "20 names. The list of exported names ends too early. The list of function starts points outside of the file.")
        XCTAssertEqual(text(.damaged(.notAnImage)), "This is not a program or library.")
        XCTAssertEqual(text(.stopped), "Stopped")
        XCTAssertEqual(text(.letGo), "Not kept, to save memory")
        XCTAssertEqual(ProgramNamesWords.progress(ProgramNamesProgress(done: 3, of: 82, current: nil), locale: locale), "Loading names: 3 of 82")
        func answer(_ loading: Int, _ isChanging: Bool = false) -> ProgramAnswer<Int> {
            ProgramAnswer(number: 1, value: 0, loaded: 3, loading: loading, missing: 5, isChanging: isChanging, used: [])
        }
        XCTAssertEqual(ProgramNamesWords.looking(answer(79), locale: locale), "Looking in 3 of 82 libraries")
        XCTAssertNil(ProgramNamesWords.looking(answer(0), locale: locale))
        XCTAssertEqual(ProgramNamesWords.looking(answer(0, true), locale: locale), ProgramNamesWords.list(.changing))
        XCTAssertEqual(Set(ProgramListState.allCases.map { ProgramNamesWords.list($0) ?? "" }).count, 5)
        XCTAssertEqual(ProgramGroup.allCases.map(ProgramNamesWords.group), ["Program", "Others", "System"])
        func named(_ path: String) -> String {
            ProgramNamesWords.name(ProgramModule(ProgramModuleFound(path: path, header: 0), .failure(.unreadable), bundle: nil))
        }
        XCTAssertEqual(named("/opt/lib\u{202E}x.dylib"), "lib\\u{202E}x.dylib", "it cannot turn the line around")
        XCTAssertEqual(named("/opt/"), "Library without a name")
    }

    // MARK: The real thing

    /// Off the main thread by itself, and it comes to an end.
    func testItReadsOnAnotherThread() throws {
        let rig = NamesRig([app, one]), done = expectation(description: "all layers of both")
        done.assertForOverFulfill = false
        rig.onRead = { _ in XCTAssertFalse(Thread.isMainThread) }
        let box = ChangeBox()
        let names = ProgramNames(modules: rig, memory: rig, onChange: { if box.add() == 7 { done.fulfill() } })
        let looked = expectation(description: "the list")
        DispatchQueue.global().async { names.look(); looked.fulfill() }
        wait(for: [looked], timeout: 60)
        names.follow(inView: try XCTUnwrap(names.modules).all.map(\.id))
        wait(for: [done], timeout: 60)
        XCTAssertEqual(names.progress, ProgramNamesProgress(done: 2, of: 2, current: nil))
    }

    private final class ChangeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() -> Int { lock.withLock { count += 1; return count } }
    }

    /// Functions of the system, found over our own mapping of the shared cache, where the system itself finds them.
    func testFunctionsOfTheSystemInOurOwnProcess() throws {
        let own = try XCTUnwrap(ProgramOwnCache.ours()), told = try XCTUnwrap(Self.toldCache())
        XCTAssertEqual(own.cache, told, "as the kernel's own record of this process has it")
        let queue = NamesRig([]), memory = ImageMemory(ImageOwnMemory()), clock = ContinuousClock()
        let names = ProgramNames(modules: NamesOwnList(cache: told), memory: NoCache(memory: memory, queue: queue), own: own, run: { queue.add($0) })
        let first = clock.measure { XCTAssertEqual(names.look(), .known) }
        let list = try XCTUnwrap(names.modules)
        XCTAssertGreaterThan(list.modules(in: .system).count, 10)
        XCTAssertEqual(list.all.filter { $0.head == nil }.count, 0)
        XCTAssertNotNil(list.main)

        let paths = ["/usr/lib/system/libsystem_malloc.dylib", "/usr/lib/system/libsystem_c.dylib", "/usr/lib/libobjc.A.dylib"]
        let wanted = list.all.filter { paths.contains($0.path) }
        try XCTSkipUnless(wanted.count == 3 && wanted.allSatisfy(\.isInSharedCache), "this system has them as files")
        queue.set(isBusy: true)          // from here on a read of the cache over the program's memory is a mistake
        names.ask(for: wanted.map(\.id))
        let loading = clock.measure { XCTAssertEqual(queue.all(), 10, "one of them has classes") }
        for name in ["malloc", "calloc", "malloc_size", "qsort", "strtol", "objc_getClass", "class_getName"] {
            let place = UInt64(UInt(bitPattern: try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)))) & 0x7F_FFFF_FFFF
            let found = names.answer { $0.addresses(of: name) }.value.filter { !$0.isStub }
            XCTAssertTrue(found.contains { $0.address == place }, name)
            let near = names.answer { $0.names(of: [place, place + 4]) }.value
            XCTAssertEqual(near.map { $0.near?.offset }, [0, 4], name)
            XCTAssertEqual(names.answer { $0.function(at: place + 4) }.value?.start, place, name)
        }
        let code = try wanted.map { one in try XCTUnwrap(one.segments.flatMap(\.sections).first { $0.isCode }) }
        let addresses = (0..<100).map { code[$0 % 3].address + UInt64($0) * 0x40 }
        var answer: ProgramAnswer<[ProgramPlaceName]>?
        let asking = clock.measure { answer = names.answer { $0.names(of: addresses) } }
        XCTAssertGreaterThan(answer?.value.count { $0.near != nil } ?? 0, 90)
        print("#3415 measured: \(list.all.count) modules, first list \(first); 3 libraries \(loading), \(names.bytes) bytes; 100 addresses \(asking)")
    }

    /// Reads the program, but says when a library of the cache is asked for that ours should give.
    private struct NoCache: ImageSource {
        let memory: ImageMemory, queue: NamesRig
        func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
            if queue.busy { XCTFail("read in the program") }
            return try memory.read(offset, into: buffer)
        }
    }

    private static func toldCache() -> ProgramSharedCache? {
        var info = task_dyld_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_dyld_info_data_t>.size / MemoryLayout<natural_t>.size)
        let words = Int(count)
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) { task_info(mach_task_self_, task_flavor_t(TASK_DYLD_INFO), $0, &count) }
        }
        guard rc == KERN_SUCCESS, let all = UnsafePointer<dyld_all_image_infos>(bitPattern: UInt(info.all_image_info_addr)) else { return nil }
        return ProgramSharedCache(id: UUID(uuid: all.pointee.sharedCacheUUID), slide: UInt64(all.pointee.sharedCacheSlide))
    }
}

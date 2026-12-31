import Foundation
import MachO
import ObjectiveC
@testable import ProcessMemoryCore
import XCTest

/// Touched by one row only.
@objc(SmallClass3424) private class SmallClass3424: NSObject {
    @objc dynamic func one3424() -> Int { 1 }
    @objc dynamic class func two3424() -> Int { 2 }
}

extension SmallClass3424 {
    @objc dynamic func three3424() -> Int { 3 }
}

/// Of a class of the system, so no linker can make its methods some of the class itself.
extension NSNull {
    @objc dynamic func four3424() -> Int { 4 }
}

/// #3424: names of methods out of the data of Objective-C classes.
final class ProcessMemoryClassesTests: XCTestCase {
    // MARK: Made-up images

    /// Each kind of list, a class in use and not, both processors: the same names at the same places.
    func testClassesAndCategoriesInEachForm() throws {
        for cpu in [ImageMaker.arm, ImageMaker.intel] {
            for form in ClassMaker.Form.allCases {
                for use in ClassMaker.Use.allCases {
                    var maker = ClassMaker()
                    maker.cpu = cpu
                    let shape = maker.type("Shape", [("area", 0x480), ("moveTo:with:", 0x500)], [("shape", 0x440)], form: form, use: use)
                    maker.type("Empty", use: use)
                    maker.category("Extra", of: shape, [("draw", 0x5C0)], [("extra", 0x5C4)], form: form)
                    let found = try maker.read(), what = "\(cpu) \(form) \(use)"
                    XCTAssertEqual(maker.rows(found), ["440 +[Shape shape]", "480 -[Shape area]", "500 -[Shape moveTo:with:]",
                                                       "5c0 -[Shape(Extra) draw]", "5c4 +[Shape(Extra) extra]"], what)
                    XCTAssertEqual(found.damage, [], what)
                    XCTAssertEqual([found.classes, found.categories, found.inUse], [2, 1, use == .no ? 0 : 2], what)
                }
            }
        }
    }

    func testSignaturesAreTakenOffWhereThereAreSome() throws {
        var maker = ClassMaker()
        maker.sign = 0x2B3A_8000_0000_0000
        for (use, name) in zip(ClassMaker.Use.allCases, ["A", "B", "C"]) { maker.type(name, [("go", 0x480)], [("make", 0x4C0)], use: use) }
        maker.category("Extra", of: try XCTUnwrap(maker.classes.first), [("draw", 0x500)], form: .near)
        XCTAssertEqual(maker.rows(try maker.read()), ["480 -[A go]", "480 -[B go]", "480 -[C go]", "4c0 +[A make]", "4c0 +[B make]", "4c0 +[C make]",
                                                      "500 -[A(Extra) draw]"])
        XCTAssertEqual(try maker.read().damage, [])
        // Such a number is no address on Intel, and nothing is made of it.
        maker.cpu = ImageMaker.intel
        XCTAssertEqual(maker.rows(try maker.read()), [])
        XCTAssertEqual(try maker.read().damage, [ImageDamage(.classes, .outside)])
    }

    func testAClassInTwoListsCountsOnce() throws {
        var maker = ClassMaker()
        let one = maker.type("Early", [("go", 0x480)])
        maker.type("Late", [("go", 0x480), ("go", 0x480)])
        (maker.categories, maker.isEarly) = ([one], true)
        let found = try maker.read()
        XCTAssertEqual(maker.rows(found), ["480 -[Early go]", "480 -[Late go]"], "the same name at one place once")
        XCTAssertEqual(found.classes, 2)
    }

    func testNamesOfTheSharedCacheNeedTheirPlace() throws {
        var maker = ClassMaker()
        maker.type("Shape", [("area", 0x480)], form: .shared)
        maker.type("Other", [("near", 0x500)], form: .near)
        let found = try maker.read(shared: false)
        XCTAssertEqual(maker.rows(found), ["500 -[Other near]"], "no guessed name, and the other class is whole")
        XCTAssertEqual(found.damage, [ImageDamage(.classes, .unknownBase)])
        XCTAssertEqual(found.damage.map(ImageWords.damage), ["The list of classes has names that count from an unknown place."])
    }

    func testOfJoinedListsOnlyTheClassesOwn() throws {
        var maker = ClassMaker()
        let shape = maker.start                       // stands for a class until there is one
        let added = maker.category("Extra", of: shape, [("draw", 0x5C0)])
        let own = maker.list([("area", 0x480)], .near), strange = ImageMaker.base + maker.slide + 0x4000_0000
        let type = maker.type("Shape", list: maker.joined([strange, added, own]))
        maker.put(type, at: try XCTUnwrap(maker.categories.first) + 8)
        maker.type("Bare", list: maker.joined([strange, added]))
        let found = try maker.read()
        XCTAssertEqual(maker.rows(found), ["480 -[Shape area]", "5c0 -[Shape(Extra) draw]"])
        XCTAssertEqual(found.damage, [])
        // A category that cannot be read may be the one whose list this is.
        maker.categories.append(0x10)
        XCTAssertEqual(maker.rows(try maker.read()), ["5c0 -[Shape(Extra) draw]"])
        XCTAssertEqual(try maker.read().damage.map(\.reason), [.notCertain, .outside])
        maker.categories.removeLast()
        // Two that could be its own: neither is told.
        let second = maker.list([("size", 0x500)], .near)
        maker.type("Double", list: maker.joined([own, second]))
        XCTAssertEqual(maker.rows(try maker.read()).count, 2)
        XCTAssertEqual(try maker.read().damage, [ImageDamage(.classes, .notCertain)])
    }

    func testAMethodWhoseCodeIsElsewhereIsNotOfThisImage() throws {
        var maker = ClassMaker()
        maker.type("Shape", [("area", 0x480), ("taken", 0x90_0000), ("inData", 0x10_0010)])
        let found = try maker.read()
        XCTAssertEqual(maker.rows(found), ["480 -[Shape area]"])
        XCTAssertEqual(found.elsewhere, 2)
        XCTAssertEqual(found.damage, [], "a program may do that")
    }

    func testAFileSaysThatItCannot() throws {
        var maker = ClassMaker()
        maker.type("Shape", [("area", 0x480)])
        let file = ImageFile(Data(maker.file())), head = try ImageHead(file: file, part: ImageRig.whole)
        let found = try ImageClasses(head, from: file)
        XCTAssertEqual(found.entries.count, 0)
        XCTAssertEqual(found.damage.map(ImageWords.damage), ["The list of classes can only be read while the program runs."])
        let plain = ImageFile(Data(ImageMaker().build()))
        XCTAssertEqual(try ImageClasses(ImageHead(file: plain, part: ImageRig.whole), from: plain).damage, [], "without classes there is nothing to say")
    }

    func testAStrangersNameIsShownWithoutTricks() throws {
        var maker = ClassMaker()
        maker.type("Sha\u{202E}pe", [("a\nb", 0x480)])
        XCTAssertEqual(try maker.read().name(0).map { ImageReadable.shown(ImageReadable.text($0)) }, "-[Sha\\u{202E}pe a\\u{A}b]")
    }

    func testThePlaceOfTheSharedNamesIsOnlyToldWhenManyAgree() {
        let far = (0..<20).map { UInt64($0) * 0x111 }, same = [UInt64](repeating: 7, count: 16)
        XCTAssertEqual(ImageSelectorBase.certain(same + far), 7, "some methods come from elsewhere")
        XCTAssertNil(ImageSelectorBase.certain(Array(same.dropLast()) + far))
        XCTAssertNil(ImageSelectorBase.certain(same + [UInt64](repeating: 9, count: 16)))
        XCTAssertNil(ImageSelectorBase.certain([]))
    }

    // MARK: Our own process

    private struct Ours {
        let list: ProgramModules, memory = ImageMemory(ImageOwnMemory())

        init() throws {
            let names = ProgramNames(modules: NamesOwnList(cache: nil), memory: memory, run: { _ in })
            XCTAssertEqual(names.look(), .known)
            list = try XCTUnwrap(names.modules)
        }

        func read(_ path: String) throws -> ImageClasses? {
            guard let head = list.all.first(where: { $0.path == path })?.head else { return nil }
            return try ImageClasses(head, from: memory, selectors: head.isInSharedCache ? ImageSelectorBase.ours : nil)
        }
    }

    private static func code(_ method: Method) -> UInt64 {
        UInt64(UInt(bitPattern: unsafeBitCast(method_getImplementation(method), to: UnsafeRawPointer.self))) & ImageClassReader.places
    }

    /// What the running system says of the same classes; how many were compared.
    private func compare(_ found: ImageClasses, step: Int = 1) -> Int {
        var known: [String: Set<String>] = [:], count = 0
        for number in stride(from: 0, to: found.entries.count, by: step) {
            guard let name = found.name(number), let gap = name.firstIndex(of: " ") else { continue }
            let owner = String(name[..<gap].dropFirst(2).prefix { $0 != "(" }), sign = String(name.prefix(1))
            if known[sign + owner] == nil {
                guard let type = objc_lookUpClass(owner), let place = sign == "+" ? object_getClass(type) : type else { continue }
                var length: UInt32 = 0, all: Set<String> = []
                let list = class_copyMethodList(place, &length)
                for index in 0..<Int(length) {
                    if let one = list?[index] { all.insert("\(NSStringFromSelector(method_getName(one)))] \(Self.code(one))") }
                }
                free(list)
                known[sign + owner] = all
            }
            let mine = "\(name[name.index(after: gap)...]) \(found.entries[number].address)"
            XCTAssertTrue(known[sign + owner]?.contains(mine) ?? false, name)
            count += 1
        }
        return count
    }

    func testClassesOfTheTestItselfBeforeAndAfterTheirFirstUse() throws {
        let path = String(cString: try XCTUnwrap(class_getImageName(Self.self))), ours = try Ours()
        let before = try XCTUnwrap(try ours.read(path), path)
        let some = SmallClass3424()
        XCTAssertEqual(some.one3424() + SmallClass3424.two3424() + some.three3424() + NSNull().four3424(), 10)
        let after = try XCTUnwrap(try ours.read(path))
        let wanted: [(String, String, Method?)] = [
            ("-[SmallClass3424 ", " one3424]", class_getInstanceMethod(SmallClass3424.self, NSSelectorFromString("one3424"))),
            ("+[SmallClass3424 ", " two3424]", class_getClassMethod(SmallClass3424.self, NSSelectorFromString("two3424"))),
            // With the category, or without where the linker joined it to its class.
            ("-[SmallClass3424", " three3424]", class_getInstanceMethod(SmallClass3424.self, NSSelectorFromString("three3424"))),
            ("-[NSNull(", " four3424]", class_getInstanceMethod(NSNull.self, NSSelectorFromString("four3424"))),
        ]
        for found in [before, after] {
            XCTAssertEqual(found.damage, [])
            for (start, end, method) in wanted {
                let rows = found.entries.indices.filter { found.name($0).map { $0.hasPrefix(start) && $0.hasSuffix(end) } ?? false }
                XCTAssertEqual(rows.map { found.entries[$0].address }, [Self.code(try XCTUnwrap(method))], start + end)
            }
        }
        XCTAssertGreaterThan(after.inUse, 0)
        XCTAssertGreaterThan(compare(after, step: max(1, after.entries.count / 300)), 100, "and others of the test program")
        print("#3424 measured: the tests \(after.classes) classes, \(after.entries.count) methods; in use \(before.inUse), then \(after.inUse)")
    }

    /// A library that nobody here has used: its classes as they came, then as the running system has set them up.
    func testALibraryOfTheSystemBeforeAndAfterItsFirstUse() throws {
        let loaded = Set((0..<_dyld_image_count()).compactMap { _dyld_get_image_name($0).map { String(cString: $0) } })
        let some = ["PreferencePanes", "InstallerPlugins", "OSAKit"].map { "/System/Library/Frameworks/\($0).framework/Versions/A/\($0)" }
        let path = try XCTUnwrap(some.first { !loaded.contains($0) && dlopen($0, RTLD_NOW) != nil }, "all of them are in use already")
        XCTAssertNotNil(ImageSelectorBase.ours)
        let ours = try Ours(), before = try XCTUnwrap(try ours.read(path))
        XCTAssertGreaterThan(before.classes, before.inUse)
        XCTAssertGreaterThan(before.entries.count, 10)
        XCTAssertEqual(before.damage, [])
        XCTAssertEqual(compare(before), before.entries.count, "each as the system itself says")
        let after = try XCTUnwrap(try ours.read(path))
        XCTAssertGreaterThan(after.inUse, before.inUse)
        XCTAssertEqual(after.entries.indices.map(after.name), before.entries.indices.map(before.name))
        XCTAssertEqual(after.entries.map(\.address), before.entries.map(\.address))
        print("#3424 measured: \(path.split(separator: "/").last ?? "") \(before.classes) classes, in use \(before.inUse), then \(after.inUse)")
    }

    func testTheBiggestLibraryHere() throws {
        let ours = try Ours(), clock = ContinuousClock()
        let path = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"
        guard let head = ours.list.all.first(where: { $0.path == path })?.head else { throw XCTSkip("not in this process") }
        var found: ImageClasses?, table: ImageTable?, joined: ImageTable?
        let read = try clock.measure { found = try ours.read(path) }, classes = try XCTUnwrap(found)
        XCTAssertGreaterThan(classes.entries.count, 10_000)
        XCTAssertEqual(classes.damage, [])
        XCTAssertGreaterThan(compare(classes, step: 100), 100)
        let first = try clock.measure { table = try ImageTable(head, from: ours.memory) }, old = try XCTUnwrap(table)
        let join = try clock.measure { joined = try old.joined(classes, ImageWork { true }).table }, new = try XCTUnwrap(joined)
        XCTAssertGreaterThan(new.count, old.count)
        print("#3424 measured: AppKit \(classes.classes) classes, \(classes.categories) categories, \(classes.entries.count) methods, read \(read), "
            + "table \(first), joined \(join), \(old.bytes) bytes before, \(new.bytes) after, \(classes.elsewhere) elsewhere")
    }
}

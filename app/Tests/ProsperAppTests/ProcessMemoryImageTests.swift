import Foundation
import MachO
@testable import ProcessMemoryCore
import XCTest

/// #3398: what a program file says of itself, from its bytes and from memory.
final class ProcessMemoryImageTests: XCTestCase {
    private let base = ImageMaker.base

    /// The table from the file and from memory, and how far the second one lies off.
    private func both(_ maker: ImageMaker = ImageMaker()) throws -> [(table: ImageTable, slide: UInt64)] {
        let bytes = maker.build()
        return [(try ImageRig.file(bytes), 0), (try ImageRig.memory(bytes), ImageRig.slide)]
    }

    // MARK: Head

    func testTheHeadOfEachProcessor() throws {
        let kinds: [(UInt32, UInt32, ImageProcessor)] = [
            (ImageMaker.arm, 0, .arm64), (ImageMaker.arm, 0x8000_0002, .arm64e), (ImageMaker.arm, 0x8000_0003, .arm64e), (ImageMaker.intel, 3, .x86_64), (ImageMaker.intel, 8, .x86_64)]
        for (cpu, subtype, processor) in kinds {
            var maker = ImageMaker()
            (maker.cpu, maker.subtype) = (cpu, subtype)
            for (table, slide) in try both(maker) {
                let head = table.head
                XCTAssertEqual(head.processor, processor)
                XCTAssertEqual(head.kind, .library)
                XCTAssertEqual(head.slide, slide)
                XCTAssertEqual(head.buildID?.uuidString, "01020304-0506-0708-090A-0B0C0D0E0F10")
                XCTAssertEqual(head.platforms, [ImagePlatform(number: 1, lowest: ImageVersion(0x000E_0201))])
                XCTAssertEqual(head.platforms.first?.lowest.description, "14.2.1")
                XCTAssertFalse(head.isInSharedCache)
                XCTAssertEqual(table.damage, [])
            }
        }
        var maker = ImageMaker()
        (maker.kind, maker.flags) = (2, 0x8000_0085)
        for (table, _) in try both(maker) {
            XCTAssertEqual(table.head.kind, .program)
            XCTAssertTrue(table.head.isInSharedCache)
            XCTAssertTrue(table.head.placeInFile(of: base &+ table.head.slide) == nil, "a place in one of the cache's files")
        }
    }

    func testAFileWithSeveralParts() throws {
        var second = ImageMaker()
        second.cpu = ImageMaker.intel
        let made = [ImageMaker().build(), second.build()]
        for isWide in [false, true] {
            func big(_ value: Int) -> [UInt8] { withUnsafeBytes(of: UInt32(value).bigEndian) { Array($0) } }
            func place(_ value: Int) -> [UInt8] { isWide ? big(0) + big(value) : big(value) }
            var file = big(isWide ? 0xCAFE_BABF : 0xCAFE_BABE) + big(2)
            for (number, cpu) in [ImageMaker.arm, ImageMaker.intel].enumerated() {
                file += big(Int(cpu)) + big(0) + place(0x1000 * (number + 1)) + place(made[number].count) + big(12) + (isWide ? big(0) : [])
            }
            for (number, one) in made.enumerated() { file += [UInt8](repeating: 0, count: 0x1000 * (number + 1) - file.count) + one }
            let source = ImageFile(Data(file)), parts = try ImagePart.all(source)
            XCTAssertEqual(parts.map(\.processor), [.arm64, .x86_64])
            XCTAssertEqual(parts.map(\.offset), [0x1000, 0x2000])
            XCTAssertEqual(parts.map(\.size), made.map { UInt64($0.count) })
            for part in parts {
                let head = try ImageHead(file: source, part: part), table = try ImageTable(head, from: source)
                XCTAssertEqual(head.processor, part.processor)
                XCTAssertEqual(ImageRig.rows(table), ImageRig.rows(try ImageRig.file(made[0])))
                XCTAssertEqual(table.damage, [])
            }
            XCTAssertEqual(ImageRig.fault { _ = try ImageHead(file: source, part: ImageRig.whole) }, .severalParts)
        }
        XCTAssertEqual(try ImagePart.all(ImageFile(Data(made[1]))).map(\.processor), [.x86_64])
        XCTAssertEqual(ImageRig.fault { _ = try ImagePart.all(ImageFile(Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 52]))) }, .notAnImage, "a Java class")
    }

    func testWhatIsRefusedAndWhy() {
        func refusal(_ change: (inout [UInt8]) -> Void) -> ImageFault? {
            var bytes = ImageMaker().build()
            change(&bytes)
            return ImageRig.fault { _ = try ImageRig.file(bytes) }
        }
        XCTAssertEqual(refusal { $0[0] = 0xCE }, .bits32)
        XCTAssertEqual(refusal { $0[0] = 0 }, .notAnImage)
        XCTAssertEqual(refusal { $0 = [] }, .notAnImage)
        XCTAssertEqual(refusal { $0[4] = 18 }, .otherProcessor)
        XCTAssertEqual(refusal { $0[23] = 1 }, .tooLarge, "16 MB of load commands")
        XCTAssertEqual(refusal { $0[18] = 2 }, .tooLarge, "their number")
        let nowhere = ImageMemory(FakeTarget(pages: 1)), gone = FakeTarget(pages: 1)
        gone.end()
        XCTAssertEqual(ImageRig.fault { _ = try ImageHead(memory: nowhere, at: 0x9000_0000) }, .unreadable)
        XCTAssertEqual(ImageRig.fault { _ = try ImageHead(memory: nowhere, at: .max - 3) }, .notAnImage)
        XCTAssertEqual(ImageRig.fault { _ = try ImageHead(memory: ImageMemory(gone), at: 0x10000) }, .targetGone)
        var words = Set(ImageFault.allCases.map(ImageWords.fault))
        XCTAssertEqual(words.count, ImageFault.allCases.count)
        for part in ImageDamage.Part.allCases { for reason in ImageDamage.Reason.allCases { words.insert(ImageWords.damage(ImageDamage(part, reason))) } }
        XCTAssertEqual(words.count, ImageFault.allCases.count + ImageDamage.Part.allCases.count * ImageDamage.Reason.allCases.count)
        XCTAssertTrue(words.allSatisfy { $0.hasSuffix(".") && $0.count < 80 })
    }

    func testAnEncryptedPartIsSaidInTheFileOnly() throws {
        var maker = ImageMaker()
        maker.cryptID = 1
        let made = try both(maker)
        XCTAssertEqual(made.first?.table.head.segments.map(\.isEncrypted), [false, true, false, false])
        XCTAssertEqual(made.last?.table.head.segments.map(\.isEncrypted), [false, false, false, false])
        for (table, _) in made { XCTAssertEqual(table.addresses(of: "_main").count, 1, "its names are not encrypted") }
    }

    // MARK: Segments

    func testAnAddressBelongsToASegmentAndNotToTheRoomBetween() throws {
        for (table, slide) in try both() {
            let head = table.head
            XCTAssertEqual(head.segments.map(\.name), ["__PAGEZERO", "__TEXT", "__DATA", "__LINKEDIT"])
            XCTAssertEqual(head.segments.map(\.address), [0, base + slide, ImageMaker.data + slide, ImageMaker.tables + slide])
            XCTAssertEqual(head.segments.map(\.access), [[], [.read, .run], [.read, .write], .read])
            XCTAssertEqual(head.segments.map(\.mostAccess), [[], [.read, .run], [.read, .write, .run], .read])
            XCTAssertEqual(head.segments.flatMap(\.sections).map(\.name), ["__text", "__stubs", "__const", "__data"])
            XCTAssertEqual(head.segments.flatMap(\.sections).map(\.number), [1, 2, 3, 4])

            XCTAssertEqual(head.spot(of: base + slide), ImageSpot(segment: 1, offset: 0))
            XCTAssertEqual(head.spot(of: base + slide + 0x604), ImageSpot(segment: 1, section: 1, offset: 0x604))
            XCTAssertEqual(head.spot(of: ImageMaker.data + slide + 0x3F), ImageSpot(segment: 2, section: 0, offset: 0x3F))
            XCTAssertEqual(head.spot(of: ImageMaker.data + slide + 0x40), ImageSpot(segment: 2, offset: 0x40))
            // Another library lies between its segments.
            for foreign in [0, 0x1000, base + slide - 1, base + slide + 0x680, base + slide + 0x20_0010, ImageMaker.data + slide + 0x1000,
                            ImageMaker.tables + slide + 0x10_0000, .max] {
                XCTAssertTrue(head.spot(of: foreign) == nil, "\(String(foreign, radix: 16))")
                XCTAssertTrue(table.near(foreign, within: .max) == nil && table.function(at: foreign) == nil)
            }
            for address in [base + slide, base + slide + 0x67F, ImageMaker.data + slide + 0xFFF] {
                XCTAssertEqual(head.spot(of: address).flatMap(head.address), address)
            }
            XCTAssertTrue(head.address(of: ImageSpot(segment: 1, offset: 0x680)) == nil)
            XCTAssertTrue(head.address(of: ImageSpot(segment: 4, offset: 0)) == nil && head.address(of: ImageSpot(segment: -1, offset: 0)) == nil)
            XCTAssertEqual(head.placeInFile(of: ImageMaker.data + slide + 8), 0x688)
            XCTAssertTrue(head.placeInFile(of: ImageMaker.data + slide + 0x40) == nil, "only in memory")
        }
    }

    // MARK: Names

    func testNamesOfBothTablesAreJoined() throws {
        let wanted = [
            "400 _main function e", "400 _twin function ", "440 _hidden function ", "440 _only_exported function e", "480 _helper function ",
            "500 sub_500 function n", "5c0 _chosen function er", "5c0 _helper function ",
            "600 _free imported ", "60c _malloc imported ", "100008 _value data e", "100010 _each_thread data e",
            "- _moved function ep", "- _passed_on function ep",
        ]
        for (table, slide) in try both() {
            XCTAssertEqual(ImageRig.rows(table), wanted)
            XCTAssertEqual(table.damage, [])
            XCTAssertEqual(table.count, wanted.count)
            XCTAssertEqual(table.names(-3..<2).map(\.name), ["_main", "_twin"])
            XCTAssertEqual(table.names(12..<99).map(\.name), ["_moved", "_passed_on"])
            XCTAssertEqual(table.names(99..<120).count, 0)
            XCTAssertTrue(table.name(-1) == nil && table.name(wanted.count) == nil)

            XCTAssertEqual(table.addresses(of: "_helper"), [base + slide + 0x480, base + slide + 0x5C0])
            XCTAssertEqual(table.addresses(of: "_malloc"), [base + slide + 0x60C])
            XCTAssertEqual(table.addresses(of: "sub_500"), [base + slide + 0x500])
            for none in ["", "_help", "_helper2", "_passed_on", "_never_called", "_number", "sub_400", "sub_0500", "sub_", "sub_zz"] {
                XCTAssertEqual(table.addresses(of: none), [], none)
            }
        }
    }

    func testANameNearAnAddress() throws {
        for (table, slide) in try both() {
            func near(_ offset: UInt64, within: UInt64 = 1 << 20) -> String? { table.near(base + slide + offset, within: within)?.text }
            XCTAssertEqual(near(0x400), "_main", "the exported one of two")
            XCTAssertEqual(near(0x41C), "_main + 0x1c")
            XCTAssertEqual(near(0x41C, within: 0x1C), "_main + 0x1c")
            XCTAssertEqual(near(0x41C, within: 0x1B), nil)
            XCTAssertEqual(near(0x504), "sub_500 + 0x4")
            XCTAssertEqual(near(0x60C), "_malloc")
            XCTAssertEqual(near(0x10), nil, "the head: before the first name")
            XCTAssertEqual(near(0x648), nil, "another section")
            XCTAssertEqual(near(0x10_0009), "_value + 0x1")
        }
    }

    func testAFunctionReachesUpToTheNextStartOrTheEndOfItsSection() throws {
        for (table, slide) in try both() {
            XCTAssertEqual(table.starts, [0x400, 0x440, 0x480, 0x500, 0x5C0].map { base + slide + $0 })
            func function(_ offset: UInt64) -> [UInt64]? {
                table.function(at: base + slide + offset).map { [$0.start - base - slide, $0.upTo] }
            }
            XCTAssertEqual(function(0x400), [0x400, 0x40])
            XCTAssertEqual(function(0x4FF), [0x480, 0x80])
            XCTAssertEqual(function(0x5FF), [0x5C0, 0x40], "the last one")
            XCTAssertEqual(function(0x600), nil, "a stub")
            XCTAssertEqual(function(0x3FF), nil)
        }
        // Without that table the names of functions are all that is known.
        var maker = ImageMaker()
        maker.starts = []
        for (table, slide) in try both(maker) {
            XCTAssertEqual(table.starts, [0x400, 0x440, 0x480, 0x5C0].map { base + slide + $0 })
            XCTAssertFalse(ImageRig.rows(table).contains { $0.contains("sub_") })
        }
    }

    func testAFilterByText() throws {
        for (table, _) in try both() {
            func found(_ text: String) -> [String]? { table.numbers(holding: text)?.compactMap { table.name($0)?.name } }
            XCTAssertEqual(found("HELP"), ["_helper", "_helper"])
            XCTAssertEqual(found("sUb_5"), ["sub_500"])
            XCTAssertEqual(found("_"), table.names(0..<table.count).map(\.name))
            XCTAssertEqual(found(""), table.names(0..<table.count).map(\.name))
            XCTAssertEqual(found("ly_exported"), ["_only_exported"])
            XCTAssertEqual(found("nowhere"), [])
            XCTAssertEqual(found(String(repeating: "a", count: ImageTable.longestFilter + 1)), [])
        }
    }

    func testItStopsWhenItIsNoLongerWanted() throws {
        let file = ImageFile(Data(ImageMaker().build())), head = try ImageHead(file: file, part: ImageRig.whole)
        XCTAssertEqual(ImageRig.fault { _ = try ImageHead(file: file, part: ImageRig.whole, isWanted: { false }) }, .stopped)
        XCTAssertEqual(ImageRig.fault { _ = try ImageTable(head, from: file, isWanted: { false }) }, .stopped)
        XCTAssertTrue(try ImageTable(head, from: file).numbers(holding: "a", isWanted: { false }) == nil)
        // A program that ends meanwhile is no damage of its file.
        let target = ImageMaker.memory(ImageMaker().build(), slide: 0), memory = ImageMemory(target)
        let own = try ImageHead(memory: memory, at: base)
        target.end()
        XCTAssertEqual(ImageRig.fault { _ = try ImageTable(own, from: memory) }, .targetGone)
    }

    func testSortingInBlocks() throws {
        for count in [0, 1, 16_384, 16_385, 50_001] {
            var random = PointerMapSeed(state: 5), numbers = (0..<count).map { _ in Int.random(in: 0..<1_000, using: &random) }
            let wanted = numbers.sorted()
            try ImageSort.sort(&numbers, ImageWork { true }, by: <)
            XCTAssertTrue(numbers == wanted, "\(count)")
        }
    }

    // MARK: Readable names

    func testReadableNames() {
        XCTAssertEqual(ImageReadable.text("__ZN4game6Player4jumpEi"), "game::Player::jump(int)")
        XCTAssertEqual(ImageReadable.text("_$s4Game6PlayerC4jumpyyF"), "Game.Player.jump() -> ()")
        for raw in ["_main", "", "_", "__Z", "__Z!", "_$s", "_$s!!", "$s", "\u{0}", "__ZN\u{0}4game"] {
            XCTAssertEqual(ImageReadable.text(raw), raw)
        }
        // The longest that is asked for, and one letter more.
        let long = "__Z" + "2000" + String(repeating: "a", count: 2_000) + "v"
        XCTAssertEqual(ImageReadable.text(long), String(repeating: "a", count: 2_000) + "()")
        let over = "__Z" + "2041" + String(repeating: "a", count: 2_041) + "v"
        XCTAssertEqual(over.utf8.count, ImageReadable.longestName + 1)
        XCTAssertEqual(ImageReadable.text(over), over)
        XCTAssertEqual(ImageReadable.shown("a\u{202E}b\n"), "a\\u{202E}b\\u{A}")
        XCTAssertEqual(ImageReadable.shown("caf\u{E9}"), "caf\u{E9}")
    }

    /// Names of 80 to 210 letters whose readable form has from millions of letters up to more than any memory holds.
    func testANameThatWouldGrowWithoutEndStaysAsItIs() {
        func sign(_ number: Int) -> String { number == 0 ? "S_" : "S" + String(number - 1, radix: 36, uppercase: true) + "_" }
        var cxx = "1XIiiE"
        for level in 1...20 { cxx += "S_I\(sign(level))\(sign(level))E" }
        let packs = "__Z1fIJ" + String(repeating: "i", count: 30) + "EEv" + String(repeating: "Dp1XIJT_", count: 6) + String(repeating: "E", count: 12)
        var swift = "SaySiG"
        for level in 2...22 { swift = "SDy" + swift + "A" + String(UnicodeScalar(UInt8(65 + level))) + "G" }
        for name in ["__Z1f" + cxx, packs, "_$s1a1fyy" + swift + "F"] {
            let plain = Array(name.utf8.dropFirst())
            XCTAssertGreaterThan(ImageReadable.work(plain, isSwift: name.contains("$s")), ImageReadable.largestWork)
            XCTAssertEqual(ImageReadable.text(name), name)
        }
        // A small one of the same kind is worked out, and is no longer than was said.
        let small = "_Z1f1XIiiES_IS0_S0_ES_IS1_S1_E", made = ImageReadable.text("_" + small)
        XCTAssertTrue(made.hasPrefix("f(X<int, int>, X<X<int, int>, X<int, int>>"), made)
        XCTAssertLessThan(Double(made.utf8.count), 8 * ImageReadable.work(Array(small.utf8), isSwift: false))
    }

    // MARK: The code itself

    func testTheFilesNeedNoProcessAndSayNothing() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProcessMemoryCore")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("Image") }
        XCTAssertEqual(files.count, 8)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(ImportScan.modules(in: text), ["Foundation"], file.lastPathComponent)
            for word in ["print(", "NSLog", "Logger", "os_log", "dump(", "fatalError(", "try!", "mach_vm", "task_", "MachReader", "FileHandle", "Timer"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
        for (table, _) in try both() {
            let things: [Any] = [table, table.head, table.head.segments, table.head.segments[1].sections, table.names(0..<3), table.near(base + table.head.slide + 0x410) as Any,
                                 table.function(at: base + table.head.slide + 0x410) as Any, table.head.spot(of: base + table.head.slide) as Any]
            for thing in things {
                for text in ["\(thing)", String(reflecting: thing)] { XCTAssertNil(text.firstMatch(of: /\d|main|__/), text) }
            }
        }
    }

    // MARK: Real ones

    /// libsystem_malloc lies in the shared cache: its segments far apart, its texts among those of all libraries.
    func testALibraryOfTheSharedCacheInOwnMemory() throws {
        let number = try XCTUnwrap((0..<_dyld_image_count()).first {
            _dyld_get_image_name($0).map { String(cString: $0) } == "/usr/lib/system/libsystem_malloc.dylib"
        })
        let start = try XCTUnwrap(_dyld_get_image_header(number)), address = UInt64(UInt(bitPattern: start))
        let memory = ImageMemory(ImageOwnMemory()), head = try ImageHead(memory: memory, at: address)
        try XCTSkipUnless(head.isInSharedCache, "this system has it as a file")
        XCTAssertEqual(head.slide, UInt64(bitPattern: Int64(_dyld_get_image_vmaddr_slide(number))))
        let table = try ImageTable(head, from: memory)
        XCTAssertEqual(table.damage, [])
        for name in ["malloc", "calloc", "malloc_size", "malloc_default_zone"] {
            let place = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)), bits = UInt64(UInt(bitPattern: place)) & 0x7F_FFFF_FFFF
            let places = table.addresses(of: "_" + name)
            XCTAssertTrue(places.contains(bits), name)
            // It calls some of its own functions over stubs.
            for other in places where other != bits { XCTAssertTrue(head.spot(of: other).flatMap { spot in spot.section.map { head.segments[spot.segment].sections[$0].isStubs } } == true, name) }
            XCTAssertTrue(table.starts.contains(bits), name)
        }
        let first = try XCTUnwrap(head.segments.map(\.address).min()), last = try XCTUnwrap(head.segments.map { $0.address + $0.size }.max())
        XCTAssertGreaterThan(last - first, 1 << 28, "far apart")
        XCTAssertTrue(head.spot(of: UInt64(UInt(bitPattern: _dyld_get_image_header(0)))) == nil)
    }

    /// Xcode's own tools, found without asking for them: that could bring up a question of macOS.
    private static func tool(_ name: String) throws -> String {
        let chosen = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"))
        let path = (chosen ?? "/Applications/Xcode.app/Contents/Developer") + "/Toolchains/XcodeDefault.xctoolchain/usr/bin/" + name
        guard FileManager.default.isExecutableFile(atPath: path) else { throw XCTSkip("no \(name): it comes with Xcode") }
        return path
    }

    private static func lines(_ program: String, _ arguments: [String]) throws -> [String] {
        let run = Process(), out = Pipe()
        (run.executableURL, run.arguments, run.standardOutput, run.standardError) = (URL(fileURLWithPath: program), arguments, out, FileHandle.nullDevice)
        try run.run()
        let all = out.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        guard run.terminationStatus == 0 else { throw XCTSkip("\(program) ended with \(run.terminationStatus)") }
        return String(decoding: all, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    func testRealFilesAsXcodesToolsReadThem() throws {
        let nm = try Self.tool("nm"), info = try Self.tool("dyld_info")
        let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("MemoryPractice").path
        for path in ["/bin/ls", built] {
            let file = ImageFile(try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped))
            var seen: Set<String> = []
            for part in try ImagePart.all(file) {
                let names: [ImageProcessor: String] = [.arm64: "arm64", .arm64e: "arm64e", .x86_64: "x86_64"]
                guard let name = names[part.processor], seen.insert(name).inserted else { continue }
                let table = try ImageTable(ImageHead(file: file, part: part), from: file), label = "\(path) \(name)"
                XCTAssertEqual(table.damage, [], label)
                let own = Set(table.names(0..<table.count).filter { !$0.isNameless && $0.kind != .imported }.map { "\(String($0.address ?? 0, radix: 16)) \($0.name)" })
                var told: Set<String> = []
                for line in try Self.lines(nm, ["-arch", name, "-n", path]) {
                    let words = line.split(separator: " ", maxSplits: 2).map(String.init)
                    guard words.count == 3, let place = UInt64(words[0], radix: 16), !["-", "a", "A", "I", "U"].contains(words[1]) else { continue }
                    told.insert("\(String(place, radix: 16)) \(words[2])")
                }
                var starts: [UInt64] = [], isExports = false
                for line in try Self.lines(info, ["-arch", name, "-exports", "-function_starts", path]) {
                    let words = line.split(separator: " ").map(String.init)
                    if words.first?.hasSuffix(":") == true { isExports = words.first == "-exports:" }
                    guard words.count >= 2, words[0].hasPrefix("0x"), let place = UInt64(words[0].dropFirst(2), radix: 16) else { continue }
                    if isExports { told.insert("\(String(place + table.head.base, radix: 16)) \(words[1])") } else { starts.append(place) }
                }
                XCTAssertEqual(own.symmetricDifference(told), [], label)
                XCTAssertEqual(table.starts, starts, label)
                XCTAssertGreaterThan(starts.count, 10, label)
                XCTAssertTrue(table.names(0..<table.count).contains { $0.kind == .imported }, label)
            }
            XCTAssertFalse(seen.isEmpty, path)
        }
    }

    // MARK: Measured, not judged

    func testHowLongTheBiggestFilesTake() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy only") }
        let tools = URL(fileURLWithPath: try Self.tool("nm")).deletingLastPathComponent()
        let shared = tools.appendingPathComponent("../../../../../SharedFrameworks/LLDB.framework/Versions/A/LLDB").standardizedFileURL
        for url in [tools.appendingPathComponent("swift-frontend"), tools.appendingPathComponent("clang"), shared] where FileManager.default.fileExists(atPath: url.path) {
            let file = ImageFile(try Data(contentsOf: url, options: .alwaysMapped)), clock = ContinuousClock()
            guard let part = try ImagePart.all(file).first(where: { $0.processor == .arm64 }) else { continue }
            func most() -> Int { var use = rusage(); getrusage(RUSAGE_SELF, &use); return use.ru_maxrss }
            let before = most()
            var table: ImageTable?, found: [Int]?, last = clock.now, longest = Duration.zero
            let built = try clock.measure {
                table = try ImageTable(ImageHead(file: file, part: part), from: file) {
                    longest = max(longest, last.duration(to: clock.now))
                    last = clock.now
                    return true
                }
            }
            let filtered = clock.measure { found = table?.numbers(holding: "destroy") }
            let shown = clock.measure { for name in table?.names(50_000..<50_040) ?? [] { _ = ImageReadable.text(name.name) } }
            print("MEASURED \(url.lastPathComponent): \(table?.count ?? 0) rows, \(table?.starts.count ?? 0) starts, \(table?.bytes ?? 0) bytes kept, the most this process ever held grew by \(most() - before),",
                  "read \(built), longest between two questions \(longest), filter \(filtered) for \(found?.count ?? 0), 40 readable \(shown), damage \(table?.damage.count ?? -1)")
        }
    }
}

import Foundation
import MachO
@testable import ProcessMemoryCore
import XCTest

/// #3415: the list of a program's modules.
final class ProcessMemoryModulesTests: XCTestCase {
    private typealias Module = NamesRig.Module
    private let base = ImageMaker.base
    private let app = NamesRig.Module(path: "/Applications/Game.app/Contents/MacOS/Game", slide: 0, isMain: true, id: 1)

    private func list(_ modules: [Module]) throws -> ProgramModules {
        let names = NamesRig(modules).names()
        XCTAssertEqual(names.look(), .known)
        return try XCTUnwrap(names.modules)
    }

    func testWhatIsKnownOfAModule() throws {
        let list = try list([app, Module(path: "/opt/lib/libx.dylib", slide: 0x40_0000, id: 2)])
        XCTAssertEqual(list.all.map(\.name), ["Game", "libx.dylib"])
        let one = try XCTUnwrap(list.all.last)
        XCTAssertEqual(one.header, base + 0x40_0000)
        XCTAssertEqual(one.slide, 0x40_0000)
        XCTAssertEqual(one.buildID, UUID(uuid: (2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2)))
        XCTAssertEqual(one.processor, .arm64)
        XCTAssertFalse(one.isMain)
        XCTAssertFalse(one.isInSharedCache)
        XCTAssertEqual(one.segments.map(\.name), ["__PAGEZERO", "__TEXT", "__DATA", "__LINKEDIT"])
        XCTAssertEqual(one.codeSize, 0x200 + 36)
        XCTAssertEqual(list.main?.name, "Game")
        XCTAssertEqual(list.module(one.id), one)
    }

    /// Both are of the shared cache, and the second one's code lies between the first one's data and its tables.
    func testAnAddressBelongsToASegmentAndNotToStartAndSize() throws {
        let list = try list([Module(path: "/usr/lib/liba.dylib", slide: 0, id: 1, isCached: true),
                             Module(path: "/usr/lib/libb.dylib", slide: 0x40_0000, id: 2, isCached: true)])
        func at(_ address: UInt64) -> String? {
            list.spot(of: address).map { spot in
                let segment = list.all[spot.module].segments[spot.spot.segment]
                return "\(list.all[spot.module].name) \(segment.name) \(spot.spot.section.map { segment.sections[$0].name } ?? "-") \(spot.spot.offset)"
            }
        }
        XCTAssertEqual(at(base + 0x410), "liba.dylib __TEXT __text 1040")
        XCTAssertEqual(at(base + 0x10), "liba.dylib __TEXT - 16")
        XCTAssertEqual(at(base + 0x40_0410), "libb.dylib __TEXT __text 1040")
        XCTAssertEqual(at(ImageMaker.data + 8), "liba.dylib __DATA __data 8")
        XCTAssertNil(at(base + 0x20_0000), "room between two segments of one module")
        XCTAssertNil(at(base + 0x680), "the first byte behind a segment")
        XCTAssertNil(at(0x1000), "the empty room before a program")
        XCTAssertNil(at(.max))
        XCTAssertNil(at(ImageMaker.tables + 8), "the tables of the cache are nobody's")
        XCTAssertEqual(list.place(of: base + 0x20_0000), .address(base + 0x20_0000))
    }

    func testWhereTwoOverlapTheOneThatBeginsLastHasTheAddress() throws {
        // The second one's code begins in the middle of the first one's data, which goes on behind it.
        let list = try list([app, Module(path: "/opt/lib/libx.dylib", slide: 0x10_0800, id: 2)])
        XCTAssertEqual(list.module(at: ImageMaker.data + 0x7FF)?.name, "Game")
        XCTAssertEqual(list.module(at: ImageMaker.data + 0x800)?.name, "libx.dylib")
        XCTAssertEqual(list.module(at: ImageMaker.data + 0x800 + 0x67F)?.name, "libx.dylib")
        XCTAssertEqual(list.module(at: ImageMaker.data + 0x800 + 0x680)?.name, "Game")
        XCTAssertNil(list.module(at: ImageMaker.data + 0x1000))
    }

    func testGroupsAndTheirOrder() throws {
        let list = try list([
            Module(path: "/usr/lib/libSystem.B.dylib", slide: 0x100_0000, id: 9, isCached: true),
            Module(path: "/opt/lib/libz.dylib", slide: 0x40_0000, id: 2),
            Module(path: "/opt/lib/liba.dylib", slide: 0x80_0000, id: 3),
            Module(path: "/opt/lib/broken.dylib", slide: 0xC0_0000, id: 4, damage: { [0] + $0.dropFirst() }),
            Module(path: "/Applications/Game.app/Contents/Frameworks/libgame.dylib", slide: 0x140_0000, id: 5),
            app,
            Module(path: "/Applications/Game.app.old/libold.dylib", slide: 0x180_0000, id: 6),
            Module(path: "/System/Library/Extra.bundle/Extra", slide: 0x1C0_0000, id: 7),
        ])
        XCTAssertEqual(list.modules(in: .program).map(\.name), ["Game", "libgame.dylib"], "the main file first")
        XCTAssertEqual(list.modules(in: .others).map(\.name), ["liba.dylib", "libold.dylib", "libz.dylib", "broken.dylib"],
                       "by code size, then by name")
        XCTAssertEqual(list.modules(in: .system).map(\.name), ["Extra", "libSystem.B.dylib"])
        XCTAssertEqual(list.ordered.count, 8)
        XCTAssertEqual(list.all.first { $0.name == "broken.dylib" }?.fault, .notAnImage)
        XCTAssertEqual(ProgramModule.bundle(of: "/A.app/Contents/Frameworks/B.app/Contents/MacOS/B"), "/A.app/")
        XCTAssertNil(ProgramModule.bundle(of: "/usr/local/bin/tool"))
        XCTAssertNil(ProgramModule.bundle(of: "/tmp/tool.app"), "a file of that name")
    }

    func testModulesOfOneNameAndTheSameFileTwice() throws {
        let list = try list([app, Module(path: "/opt/a/libx.dylib", slide: 0x40_0000, id: 2), Module(path: "/opt/b/libx.dylib", slide: 0x80_0000, id: 3),
                             Module(path: "/opt/twice.dylib", slide: 0xC0_0000, id: 4), Module(path: "/opt/twice.dylib", slide: 0x100_0000, id: 4)])
        func text(_ address: UInt64) -> String { PlaceText.whole(list.place(of: address)) }
        XCTAssertEqual(text(base + 0x410), "program+410")
        XCTAssertEqual(text(ImageMaker.data + 8), "program+100008", "counted from the header, whatever the segment")
        XCTAssertEqual(text(base + 0x40_0410), "a/libx.dylib+410")
        XCTAssertEqual(text(base + 0x80_0410), "b/libx.dylib+410")
        XCTAssertEqual(text(base + 0xC0_0410), "100C00410", "no text tells the two apart")
        XCTAssertEqual(list.module(at: base + 0x100_0410)?.header, base + 0x100_0000)
        XCTAssertEqual(Set(list.all.map(\.id)).count, 5)
        XCTAssertEqual(list.modules(typed: "libx.dylib").count, 2)
        XCTAssertEqual(list.modules(typed: "b/libx.dylib").map(\.path), ["/opt/b/libx.dylib"])
        XCTAssertEqual(list.modules(typed: "x.dylib").count, 0)
        XCTAssertEqual(list.modules(typed: "program").map(\.name), ["Game"])
    }

    // MARK: A list that changes

    func testTheNumberRisesOnlyWithAnotherList() throws {
        let other = Module(path: "/opt/lib/libx.dylib", slide: 0x40_0000, id: 2), rig = NamesRig([app]), names = rig.names()
        XCTAssertEqual(names.listState, .notRead)
        XCTAssertNil(names.modules)
        XCTAssertEqual(names.look(), .known)
        let first = try XCTUnwrap(names.modules).number
        rig.forgetReads()
        XCTAssertEqual(names.look(), .known)
        XCTAssertEqual(rig.reads, [], "the stamp says that nothing changed")
        rig.touch()
        names.look()
        XCTAssertEqual(names.modules?.number, first, "read again, and it was the same")
        rig.load([app, other])
        names.look()
        let second = try XCTUnwrap(names.modules)
        XCTAssertGreaterThan(second.number, first)
        XCTAssertEqual(second.all.count, 2)
        XCTAssertEqual(rig.waiting, 0, "nobody asked for a name")
    }

    func testAListThatIsJustBeingChangedIsAState() throws {
        let rig = NamesRig([app]), names = rig.names()
        rig.set(isBusy: true)
        XCTAssertEqual(names.look(), .changing)
        XCTAssertNil(names.modules, "not an empty list")
        XCTAssertTrue(names.answer { $0.names(of: [0x1000]) }.isChanging)
        rig.set(isBusy: false)
        XCTAssertEqual(names.look(), .known)
        rig.touch()
        rig.set(isBusy: true)
        XCTAssertEqual(names.look(), .changing)
        XCTAssertEqual(names.modules?.all.count, 1, "the last one stays")
        rig.set(isBusy: false)
        XCTAssertEqual(names.look(), .known)
        // It changes between the first and the last byte.
        rig.touch()
        rig.onList = { [unowned rig] in rig.touch() }
        XCTAssertEqual(names.look(), .changing)
        rig.onList = {}
        XCTAssertEqual(names.look(), .known)
        XCTAssertFalse(names.answer { $0.names(of: [0x1000]) }.isChanging)
    }

    func testOfTwoLooksTheOneThatBeganLaterCounts() throws {
        let other = Module(path: "/opt/lib/libx.dylib", slide: 0x40_0000, id: 2), rig = NamesRig([app]), names = rig.names(), app = app
        rig.onList = { [unowned rig, unowned names] in
            rig.onList = {}
            rig.load([app, other])
            XCTAssertEqual(names.look(), .known)
        }
        XCTAssertEqual(names.look(), .known, "the older one says what the newer one found")
        XCTAssertEqual(names.modules?.all.count, 2)
    }

    func testAProgramThatCannotBeReadOrHasEnded() {
        let rig = NamesRig([app]), names = rig.names()
        rig.set(fault: .unreadable)
        XCTAssertEqual(names.look(), .unreadable)
        rig.set(fault: nil)
        XCTAssertEqual(names.look(), .known, "asked again it is there")
        XCTAssertEqual(names.look(isWanted: { false }), .known)
        rig.touch()
        rig.set(fault: .targetGone)
        XCTAssertEqual(names.look(), .gone)
        rig.set(fault: nil)
        XCTAssertEqual(names.look(), .gone, "for good")
        names.follow(inView: [])
        XCTAssertEqual(rig.waiting, 0)
    }

    // MARK: The code itself

    /// Every entry may name one head with as many load commands as a head may have.
    func testAllHeadsOfAListShareOneRoom() throws {
        final class Heads: ImageSource, @unchecked Sendable {   // one thread
            var read = 0
            func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) -> Int {
                read += buffer.count
                buffer.initializeMemory(as: UInt8.self, repeating: 0)
                // A library for arm64 without a command, so without __TEXT too, and 8 MB of room for them.
                let head: [UInt32] = [0xFEED_FACF, 0x0100_000C, 0, 6, 0, ImageLimit.commandBytes, 0, 0]
                if offset == 0x10000 { head.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[..<min($0.count, buffer.count)])) } }
                return buffer.count
            }
        }
        let heads = Heads(), entry = ProgramModuleFound(path: "/a", header: 0x10000), most = Int(ImageLimit.allCommandBytes)
        let all = try ProgramModules.read(Array(repeating: entry, count: 20), heads, isWanted: { true })
        XCTAssertEqual(all.map(\.fault), Array(repeating: .noText, count: 8) + Array(repeating: .tooLarge, count: 12))
        XCTAssertLessThanOrEqual(heads.read, most + 20 * 32)
        // The next look has all of it again.
        XCTAssertEqual(try ProgramModules.read([entry], heads, isWanted: { true })[0].fault, .noText)
    }

    func testTheFilesNeedNoProcessAndSayNothing() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProcessMemoryCore")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("Program") }
        XCTAssertEqual(files.count, 8)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(ImportScan.modules(in: text), ["Foundation"], file.lastPathComponent)
            for word in ["print(", "NSLog", "Logger", "os_log", "dump(", "fatalError(", "try!", "MachReader", "FileHandle", "Timer", "asyncAfter", "sleep"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
        let rig = NamesRig([app]), names = rig.names()
        names.look()
        names.follow(inView: [])
        rig.all()
        let view = names.view, list = try XCTUnwrap(names.modules), one = try XCTUnwrap(list.main)
        let hits = try XCTUnwrap(view.names(ProgramNameFilter("main")))
        let things: [Any] = [view, list, one, one.id, list.libraries, view.names(of: [base + 0x410]).value, hits.value, hits.value.page(0..<2),
                             view.addresses(of: "_main").value, ProgramNameFilter("main"), list.spot(of: base) as Any]
        for thing in things {
            for text in ["\(thing)", String(reflecting: thing)] { XCTAssertNil(text.firstMatch(of: /main|Game|__|410/), text) }
        }
    }
}

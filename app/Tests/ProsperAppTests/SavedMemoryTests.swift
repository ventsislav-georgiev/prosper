import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3531: the file of saved memory: what its reader takes and refuses, and that a writer leaves the old file whole.
final class SavedMemoryTests: XCTestCase {
    private static let page = 4_096
    private func name(_ dir: URL) -> URL { dir.appendingPathComponent("Memory.prospermemory") }
    private func names(_ dir: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }
    private func rights(_ url: URL) throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber).intValue }
    private func fault(_ body: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) -> SavedMemoryFault? {
        do { try body(); return nil } catch { return error as? SavedMemoryFault }
    }
    private func part(_ start: UInt64, _ count: UInt64) -> SavedMemoryPart { SavedMemoryPart(start: start, count: count) }
    private static let made = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: written and read back

    func testWhatIsWrittenIsReadBackTheSame() throws {
        let dir = tempDir(), url = name(dir), accents = "S\u{202E}ho\np\u{0}" + String(repeating: "\u{301}", count: 900)
        try Data("old".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        var heap = part(0x1_0000_0000, UInt64(3 * Self.page))
        (heap.region, heap.library, heap.protection) = ("MALLOC_SMALL", "\u{201C}lib one\u{201D}+1A20", 3)
        var head = SavedMemoryHead(made: Self.made.addingTimeInterval(0.7), parts: [heap, part(.max - 4_095, 4_096), part(0, 1)])
        (head.program, head.programVersion, head.bundleID, head.build) = (accents, "1.2 (3)", "com.example.shop", UUID(uuidString: "0F1E2D3C-0000-4000-8000-00000000000A"))
        let writer = try SavedMemoryWriter(head, to: url, isPlain: false)
        XCTAssertEqual(try rights(try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first { $0.lastPathComponent != url.lastPathComponent })), 0o600, "also while it is written")
        let one = (0..<Self.page).map { UInt8($0 & 255) }, last = [UInt8](repeating: 9, count: Self.page)
        try writer.add(one, count: Self.page)
        try writer.add(nil, count: Self.page)
        try writer.add(last, count: Self.page)
        try writer.add(one, count: Self.page)
        XCTAssertEqual(try Data(contentsOf: url), Data("old".utf8), "whole until the new one is")
        XCTAssertEqual(fault { try writer.finish() }, .cannotWrite, "a byte is missing")
        try writer.add([7], count: 1)
        try writer.finish()
        XCTAssertEqual(writer.unread, UInt64(Self.page))
        let file = try SavedMemoryFile(url)
        heap.unread = [4_096..<8_192]
        head.parts[0] = heap
        XCTAssertTrue(file.head == head, "the head is another one")
        XCTAssertEqual(file.head.program, accents)
        XCTAssertEqual(try file.bytes(part: 0, from: 0, count: 1 << 20), one + [UInt8](repeating: 0, count: Self.page) + last)
        XCTAssertEqual(try file.bytes(part: 1, from: 4_090, count: 100), Array(one.suffix(6)))
        XCTAssertEqual(try file.bytes(part: 2, from: 0, count: 5), [7])
        XCTAssertEqual([try file.bytes(part: 2, from: 1, count: 5), try file.bytes(part: 2, from: .max, count: 5), try file.bytes(part: 3, from: 0, count: 5), try file.bytes(part: 0, from: 0, count: -1)], [[], [], [], []])
        XCTAssertEqual(try rights(url), 0o600, "for this person alone, whatever the old one was")
        XCTAssertEqual(try names(dir), [url.lastPathComponent])
        XCTAssertEqual("\(file) \(head) \(heap) \(writer)", "SavedMemoryFile SavedMemoryHead SavedMemoryPart SavedMemoryWriter", "nothing of it is printed")
        // Cut since it was opened.
        XCTAssertEqual(truncate(url.path, 100), 0)
        XCTAssertEqual(fault { _ = try file.bytes(part: 0, from: 0, count: 10) }, .cutShort)
    }

    func testALongNameIsCut() throws {
        let dir = tempDir()
        var head = SavedMemoryHead(made: Self.made, parts: [part(1, 1)])
        head.program = String(repeating: "\u{202E}", count: 5_000)
        let writer = try SavedMemoryWriter(head, to: name(dir), isPlain: false)
        try writer.add([1], count: 1)
        try writer.finish()
        XCTAssertEqual(try SavedMemoryFile(name(dir)).head.program.unicodeScalars.count, 1_000)
    }

    func testThePlainFormIsTheBytesAlone() throws {
        let dir = tempDir(), url = dir.appendingPathComponent("Memory.bin")
        let writer = try SavedMemoryWriter(SavedMemoryHead(made: Self.made, parts: [part(0x1000, 6)]), to: url, isPlain: true)
        try writer.add([1, 2], count: 2)
        try writer.add(nil, count: 3)
        try writer.add([6], count: 1)
        try writer.finish()
        XCTAssertEqual([UInt8](try Data(contentsOf: url)), [1, 2, 0, 0, 0, 6])
        XCTAssertEqual(try rights(url), 0o600)
        XCTAssertEqual(fault { _ = try SavedMemoryWriter(SavedMemoryHead(made: Self.made, parts: [part(0, 1), part(5, 1)]), to: url, isPlain: true) }, .tooManyParts)
    }

    /// Every second page, from the middle of one: as many holes as there can be.
    func testTheHeadHasRoomForEachHole() throws {
        let dir = tempDir(), pages = 400, start: UInt64 = 0x1_0000_0FFF
        let writer = try SavedMemoryWriter(SavedMemoryHead(made: Self.made, parts: [part(start, UInt64(pages * Self.page + 2))]), to: name(dir), isPlain: false)
        try writer.add(nil, count: 1)
        for one in 0..<pages { try writer.add(one % 2 == 0 ? [UInt8](repeating: 1, count: Self.page) : nil, count: Self.page) }
        try writer.add([1], count: 1)
        try writer.finish()
        let holes = try XCTUnwrap(SavedMemoryFile(name(dir)).head.parts.first).unread
        XCTAssertEqual(holes.count, pages / 2 + 1)
        XCTAssertEqual(holes.first, 0..<1)
        let most = SavedMemoryHead(made: Self.made, parts: [part(0, SavedMemoryHead.mostBytes)])
        XCTAssertLessThan(try XCTUnwrap(most.room(page: SavedMemoryWriter.page)), SavedMemoryHead.most / 2)
    }

    // MARK: what the reader refuses

    private func read(_ bytes: [UInt8]) -> SavedMemoryFault? {
        let url = name(tempDir("refused"))
        do { try Data(bytes).write(to: url) } catch { XCTFail("\(error)") }
        return fault { _ = try SavedMemoryFile(url) }
    }
    private func file(_ parts: String, _ count: Int, version: String = "1", length: String? = nil, more: String = "") -> [UInt8] {
        let head = Array("{\"made\": 5, \"parts\": [\(parts)], \"program\": \"Shop\"\(more)}".utf8), size = String(head.count)
        return Array("Prosper memory \(version) \(length ?? String(repeating: "0", count: 8 - size.count) + size)\n".utf8) + head + [UInt8](repeating: 1, count: count)
    }
    private func one(_ address: String, _ length: String, _ unread: String = "", more: String = "") -> String { "{\"address\": \"\(address)\", \"length\": \(length), \"unread\": \"\(unread)\"\(more)}" }

    func testEachFileThatIsRefusedHasItsOwnReason() {
        let good = file(one("1000", "8"), 8)
        XCTAssertNil(read(good))
        XCTAssertEqual(read([]), .notOurs)
        XCTAssertEqual(read(Array("PNG, or anything else that is long enough".utf8)), .notOurs)
        // Cut anywhere.
        for count in [1, 14, 15, 16, 20, 25, 26, 27, good.count - 9] { XCTAssertEqual(read(Array(good.prefix(count))), .cutShort, "\(count) bytes") }
        for count in [good.count - 8, good.count - 1] { XCTAssertEqual(read(Array(good.prefix(count))), .longerThanFile, "\(count) bytes") }
        XCTAssertEqual(read(good + [0]), .tooMuch)
        XCTAssertEqual(read(file(one("1000", "9999"), 8)), .longerThanFile)
        XCTAssertEqual(read(file(one("1000", "8") + "," + one("2000", "8"), 15)), .cutShort)
        XCTAssertEqual(read(file(one("1000", "8") + "," + one("1007", "8"), 16)), .overlap)
        XCTAssertEqual(read(file(one("1000", "8") + "," + one("FFF", "2"), 10)), .overlap, "in any order")
        XCTAssertNil(read(file(one("1008", "8") + "," + one("1000", "8"), 16)), "side by side")
        for version in ["2", "10", "4294967296"] { XCTAssertEqual(read(file(one("1000", "8"), 8, version: version)), .newer) }
        for version in ["0", "-1", "x", ""] { XCTAssertEqual(read(file(one("1000", "8"), 8, version: version)), .damaged, version) }
        XCTAssertEqual(read(file(one("1000", "8"), 8, length: "99999999")), .headTooLong)
        XCTAssertEqual(read(file(one("1000", "8"), 8, length: "00009999")), .cutShort)
        XCTAssertEqual(read(file(one("1000", "8"), 8, length: "0000001x")), .damaged)
        XCTAssertEqual(read(file("", 0)), .noBytes)
        XCTAssertEqual(read(file(one("1000", "0"), 0)), .noBytes)
        let many = (0...SavedMemoryHead.mostParts).map { one(String($0 * 2, radix: 16), "1") }.joined(separator: ",")
        XCTAssertEqual(read(file(many, SavedMemoryHead.mostParts + 1)), .tooManyParts)
        for part in ["5", "{}", one("", "8"), one("0x10", "8"), one("10000000000000000", "8"), one("1000", "\"8\""), one("1000", "8", "0"), one("1000", "8", "0+0"), one("1000", "8", "0+9"), one("1000", "8", "0+1,1+1"),
                     one("1000", "8", "4+1,0+1"), one("1000", "8", "0+1,"), one("1000", "8", more: ", \"protection\": -1"), one("1000", "8", more: ", \"region\": 5"), one("1000", "8") + "]"] {
            XCTAssertEqual(read(file(part, 8)), .damaged, part)
        }
        XCTAssertEqual(read(file(one("1000", "8"), 8, more: ", \"build\": \"x\"")), .damaged)
        XCTAssertEqual(read(file(one("1000", "8"), 8, more: ", \"made\": 5")), .damaged, "said twice")
        XCTAssertNil(read(file(one("1000", "8"), 8, more: ", \"later\": [1]")), "of a later version that changed nothing else")
    }

    func testNumbersAtTheEndsOf64BitsTrapNowhere() {
        let end = "18446744073709551615", top = "FFFFFFFFFFFFFFFF"
        XCTAssertNil(read(file(one(top, "1"), 1)))
        XCTAssertEqual(read(file(one(top, "2"), 2)), .pastEnd)
        XCTAssertEqual(read(file(one("0", end), 8)), .longerThanFile)
        XCTAssertEqual(read(file(one(top, end) + "," + one(top, end), 8)), .longerThanFile)
        for number in ["18446744073709551616", "-1", "1e5", "1.0", "99999999999999999999999999"] { XCTAssertEqual(read(file(one("0", number), 8)), .damaged, number) }
        for hole in ["\(top)+\(top)", "1+\(top)", "\(top)+1"] { XCTAssertEqual(read(file(one("0", "8", hole), 8)), .damaged, hole) }
        XCTAssertEqual(SavedMemoryHead.fault([part(0, .max), part(1, .max)], rest: .max), .longerThanFile)
        XCTAssertEqual(SavedMemoryPart(0...UInt64.max).count, .max)
    }

    /// #3532: our own writer makes neither.
    func testAFileOfAStrangerKeepsToTheLimits() throws {
        func sized(_ count: UInt64) throws -> SavedMemoryFault? {
            let url = name(tempDir("sized")), head = file(one("1000", String(count)), 0)
            try Data(head).write(to: url)
            XCTAssertEqual(truncate(url.path, off_t(head.count) + off_t(count)), 0)
            return fault { _ = try SavedMemoryFile(url) }
        }
        XCTAssertNil(try sized(SavedMemoryHead.mostBytes))
        XCTAssertEqual(try sized(SavedMemoryHead.mostBytes + 1), .tooLarge)
        XCTAssertNil(read(file(one("1000", "8", "0+1,2+1"), 8)))
        XCTAssertEqual(read(file(one("1000", "8", "0+1,2+1,4+1"), 8)), .tooManyHoles)
        let many = (0..<400_000).map { String($0 * 2, radix: 16) + "+1" }.joined(separator: ",")
        XCTAssertEqual(read(file(one("1000", "800000", many), 800_000)), .tooManyHoles)
    }

    func testAFileIsAsItWasOpenedUntilSomebodyTouchesIt() throws {
        let url = name(tempDir()), bytes = file(one("1000", "8"), 8)
        try Data(bytes).write(to: url)
        let first = try SavedMemoryFile(url)
        XCTAssertTrue(first.isAsOpened)
        try Data(bytes).write(to: url, options: .atomic)
        XCTAssertFalse(first.isAsOpened, "the same bytes, another file")
        XCTAssertEqual(try first.bytes(part: 0, from: 0, count: 8).count, 8, "it is read from the one that was opened")
        let second = try SavedMemoryFile(url)
        XCTAssertEqual(utimes(url.path, [timeval(tv_sec: 5, tv_usec: 0), timeval(tv_sec: 5, tv_usec: 0)]), 0)
        XCTAssertFalse(second.isAsOpened)
    }

    /// Who may read the chosen folder may not read what was written in ours.
    func testTheUnfinishedFileLiesInOurOwnFolder() throws {
        let all = tempDir(), dir = all.appendingPathComponent("chosen", isDirectory: true), own = all.appendingPathComponent("own", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let chmod = Process()
        (chmod.executableURL, chmod.arguments) = (URL(fileURLWithPath: "/bin/chmod"), ["+a", "everyone allow read,file_inherit", dir.path])
        try chmod.run()
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)
        func hasEntry(_ url: URL) -> Bool {
            guard let list = acl_get_file(url.path, ACL_TYPE_EXTENDED) else { return false }
            acl_free(UnsafeMutableRawPointer(list))
            return true
        }
        func write(_ passing: URL?, _ middle: () throws -> Void) throws {
            let writer = try SavedMemoryWriter(SavedMemoryHead(made: Self.made, parts: [part(0x1000, 1)]), to: name(dir), isPlain: false, passing: passing)
            try writer.add([7], count: 1)
            try middle()
            try writer.finish()
            XCTAssertEqual(try SavedMemoryFile(name(dir)).bytes(part: 0, from: 0, count: 1), [7])
        }
        try write(nil) { XCTAssertEqual(try names(dir).count, 1) }
        XCTAssertTrue(hasEntry(name(dir)), "the folder hands it on")
        try FileManager.default.removeItem(at: name(dir))
        try write(own) {
            XCTAssertEqual(try names(dir), [])
            XCTAssertEqual(try names(own).first?.hasPrefix(PointerMapPassing.writing), true, "what a crash leaves is swept")
            XCTAssertEqual(try rights(own), 0o700)
        }
        XCTAssertFalse(hasEntry(name(dir)))
        XCTAssertEqual(try rights(name(dir)), 0o600)
        XCTAssertNotEqual(try name(dir).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "it is the person's: it belongs into backups")
        XCTAssertEqual(try names(own), [])
        // A folder that takes no file says so at once, and nothing stays in ours.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        XCTAssertEqual(fault { _ = try SavedMemoryWriter(SavedMemoryHead(made: Self.made, parts: [self.part(0, 1)]), to: self.name(dir), isPlain: false, passing: own) }, .folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertEqual(try names(own), [])
    }

    func testWhatIsNoFileIsNotRead() throws {
        let dir = tempDir()
        XCTAssertEqual(fault { _ = try SavedMemoryFile(self.name(dir)) }, .missing)
        XCTAssertEqual(fault { _ = try SavedMemoryFile(dir) }, .notAFile)
        XCTAssertEqual(mkfifo(name(dir).path, 0o600), 0)
        XCTAssertEqual(fault { _ = try SavedMemoryFile(self.name(dir)) }, .notAFile, "it waits for nobody")
    }

    func testEachReasonHasItsOwnWords() {
        XCTAssertEqual(Set(SavedMemoryFault.allCases.map(SavedMemoryWords.fault)).count, SavedMemoryFault.allCases.count)
    }

    // MARK: what may be saved

    func testTheLimitsCountRangesAndBytes() {
        let en = Locale(identifier: "en_US"), most = SavedMemoryHead.mostBytes
        func ranges(_ count: Int) -> [ClosedRange<UInt64>] { (0..<count).map { UInt64($0) * 2...UInt64($0) * 2 } }
        XCTAssertEqual(SavedMemoryHead.refusal([]), .nothing)
        XCTAssertNil(SavedMemoryHead.refusal(ranges(100)))
        XCTAssertEqual(SavedMemoryHead.refusal(ranges(101)), .tooMany(101))
        XCTAssertNil(SavedMemoryHead.refusal([0...most - 1]))
        XCTAssertEqual(SavedMemoryHead.refusal([0...most]), .tooLarge(most + 1))
        XCTAssertEqual(SavedMemoryHead.refusal([0...most / 2, most...most + most / 2]), .tooLarge(most + 2), "together")
        XCTAssertEqual(SavedMemoryHead.refusal([0...UInt64.max]), .tooLarge(.max))
        XCTAssertEqual(SavedMemoryHead.refusal([0...UInt64.max - 1, UInt64.max...UInt64.max]), .tooLarge(.max))
        XCTAssertEqual(SavedMemoryHead.refusal([5...9, 0...5]), .overlap)
        XCTAssertNil(SavedMemoryHead.refusal([UInt64.max...UInt64.max]))
        XCTAssertEqual(SavedMemoryWords.refusal(.tooLarge(most * 2), locale: en), "This is 2 GB (2,147,483,648 bytes). One file takes 1 GB at most.")
        XCTAssertEqual(SavedMemoryWords.refusal(.tooMany(1_234), locale: en), "These are 1,234 ranges. One file takes 100 at most.")
    }

    // MARK: each way a file is not written

    func testAnErrorLeavesTheOldFileAndNothingElse() throws {
        let dir = tempDir(), url = name(dir), head = SavedMemoryHead(made: Self.made, parts: [part(0x1000, 8)])
        try Data("old".utf8).write(to: url)
        func whole(_ what: String) throws {
            XCTAssertEqual(try names(dir), [url.lastPathComponent], what)
            XCTAssertEqual(try Data(contentsOf: url), Data("old".utf8), what)
        }
        func write(_ calls: PointerMapCalls) -> SavedMemoryFault? {
            fault {
                let writer = try SavedMemoryWriter(head, to: url, isPlain: false, calls: calls)
                try writer.add([1, 2, 3, 4], count: 4)
                try writer.add([5, 6, 7, 8], count: 4)
                try writer.finish()
            }
        }
        var calls = PointerMapCalls()
        calls.free = { _ in 7 }
        XCTAssertEqual(write(calls), .diskFull, "known before the first byte")
        try whole("no room")
        calls = PointerMapCalls()
        calls.file.write = { file, bytes, count, at in
            if bytes.load(as: UInt8.self) == 5 { errno = ENOSPC; return -1 }
            return pwrite(file, bytes, count, at)
        }
        XCTAssertEqual(write(calls), .diskFull, "in the middle")
        try whole("full in the middle")
        calls = PointerMapCalls()
        calls.sync = { _ in errno = EIO; return false }
        XCTAssertEqual(write(calls), .cannotWrite)
        try whole("the disk did not take it")
        calls = PointerMapCalls()
        calls.rename = { _, _ in errno = EACCES; return -1 }
        XCTAssertEqual(write(calls), .cannotWrite)
        try whole("no name")
        // Nobody may make a file here.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        XCTAssertEqual(write(PointerMapCalls()), .folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try whole("no rights")
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertEqual(fault { _ = try SavedMemoryWriter(head, to: link, isPlain: false) }, .link)
        XCTAssertEqual(fault { _ = try SavedMemoryWriter(head, to: dir, isPlain: false) }, .notAFile)
        XCTAssertNil(write(PointerMapCalls()))
        XCTAssertEqual(try SavedMemoryFile(url).bytes(part: 0, from: 0, count: 8), [1, 2, 3, 4, 5, 6, 7, 8])
    }

    // MARK: #3608: what a crash left beside it

    private static let id = "0F1E2D3C-0000-4000-8000-0000000000"
    private func left(_ number: Int) -> String { ".prosper-" + Self.id + String(format: "%02X", number) }
    /// Two days old, a link itself and not what it points to.
    private func age(_ url: URL, by seconds: Int = 2 * 86_400) {
        var times = [timespec(), timespec()]
        for index in times.indices { times[index].tv_sec = time(nil) - seconds }
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, times, AT_SYMLINK_NOFOLLOW), 0)
    }
    private func put(_ name: String, in dir: URL) throws {
        try Data("left".utf8).write(to: dir.appendingPathComponent(name))
        age(dir.appendingPathComponent(name))
    }
    private func saveMemory(_ dir: URL) throws {
        let writer = try SavedMemoryWriter(SavedMemoryHead(made: Self.made, parts: [part(0x1000, 1)]), to: name(dir), isPlain: false)
        try writer.add([7], count: 1)
        try writer.finish()
    }

    func testTheNextSaveTakesAwayWhatACrashLeft() throws {
        let dir = tempDir(), list = dir.appendingPathComponent("list")
        try put(left(1), in: dir)
        try saveMemory(dir)
        XCTAssertEqual(try names(dir), [name(dir).lastPathComponent], "by saved memory")
        try put(left(2), in: dir)
        try SavedListFile.write(KeptFile(KeptList()), to: list)
        XCTAssertEqual(try names(dir), [name(dir).lastPathComponent, "list"].sorted(), "by a list")
    }

    /// Each of these misses one condition only.
    func testWhatIsNotSurelyLeftByACrashStays() throws {
        let dir = tempDir(), files = FileManager.default
        try put(left(1), in: dir)
        age(dir.appendingPathComponent(left(1)), by: 86_400 - 600)
        try put("other", in: dir)
        try files.createSymbolicLink(atPath: dir.appendingPathComponent(left(2)).path, withDestinationPath: dir.appendingPathComponent("other").path)
        age(dir.appendingPathComponent(left(2)))
        let inside = dir.appendingPathComponent(left(3))
        try files.createDirectory(at: inside, withIntermediateDirectories: false)
        try put(left(4), in: inside)
        age(inside)
        try put(left(5), in: dir)
        XCTAssertEqual(link(dir.appendingPathComponent(left(5)).path, dir.appendingPathComponent("second").path), 0)
        for name in [".Shop.txt" + left(6), left(7) + ".part", left(8) + "0", "x" + left(9), ".prosper-kit", ".prosper-download-complete", ".prosper-", ".prosper-notes",
                     String(left(10).dropFirst()), String(left(11).dropLast()), PointerMapPassing.writing + Self.id + "0C"] { try put(name, in: dir) }
        let before = try names(dir)
        XCTAssertEqual(before.count, 17)
        try saveMemory(dir)
        try SavedListFile.write(KeptFile(KeptList()), to: dir.appendingPathComponent("list"))
        XCTAssertEqual(try names(dir), (before + [name(dir).lastPathComponent, "list"]).sorted())
        XCTAssertEqual(try names(inside), [left(4)], "it goes into no folder")
    }

    func testTheSaveUnderWayStays() throws {
        let dir = tempDir()
        // Another one in the same folder, and it gets its name.
        let writer = try SavedMemoryWriter(SavedMemoryHead(made: Self.made, parts: [part(0x1000, 1)]), to: name(dir), isPlain: false)
        try SavedListFile.write(KeptFile(KeptList()), to: dir.appendingPathComponent("list"))
        try writer.add([7], count: 1)
        try writer.finish()
        XCTAssertEqual(try SavedMemoryFile(name(dir)).bytes(part: 0, from: 0, count: 1), [7])
        // Its own, whatever the clock of the disk says.
        for number in 1...2 { try put(left(number), in: dir) }
        PointerMapPassing.sweepPersons(dir, keep: left(1))
        XCTAssertEqual(try names(dir), [left(1), name(dir).lastPathComponent, "list"].sorted())
    }

    func testItLooksAtSoManyNamesAndNoMore() throws {
        let dir = tempDir()
        for number in 0..<6 { try put(left(number), in: dir) }
        PointerMapPassing.sweepPersons(dir, keep: "", most: 3)
        XCTAssertGreaterThanOrEqual(try names(dir).count, 3)
        PointerMapPassing.sweepPersons(dir, keep: "")
        XCTAssertEqual(try names(dir), [])
    }

    func testAFolderThatCannotBeListedTakesTheFileAllTheSame() throws {
        let dir = tempDir()
        try put(left(1), in: dir)
        XCTAssertEqual(chmod(dir.path, 0o300), 0)
        defer { chmod(dir.path, 0o700) }
        XCTAssertNil(opendir(dir.path), "else this row shows nothing")
        try saveMemory(dir)
        try SavedListFile.write(KeptFile(KeptList()), to: dir.appendingPathComponent("list"))
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        XCTAssertEqual(try names(dir), [left(1), name(dir).lastPathComponent, "list"].sorted())
    }

    func testDroppedItIsGoneAtOnceAndTakesNothingMore() throws {
        let dir = tempDir(), head = SavedMemoryHead(made: Self.made, parts: [part(0x1000, 2)])
        let writer = try SavedMemoryWriter(head, to: name(dir), isPlain: false)
        try writer.add([1], count: 1)
        XCTAssertEqual(try names(dir).count, 1)
        XCTAssertTrue(writer.drop())
        XCTAssertEqual(try names(dir), [], "while somebody still holds the writer")
        XCTAssertEqual(fault { try writer.add([1], count: 1) }, .cancelled)
        XCTAssertEqual(fault { try writer.finish() }, .cancelled)
        XCTAssertTrue(writer.drop(), "twice")
        // While the disk is waited for: the name is not given any more.
        var calls = PointerMapCalls()
        let held = Shared<SavedMemoryWriter?>(nil)
        calls.sync = { _ in held.value?.drop(); return true }
        let late = try SavedMemoryWriter(head, to: name(dir), isPlain: false, calls: calls)
        held.value = late
        try late.add([1, 2], count: 2)
        XCTAssertEqual(fault { try late.finish() }, .cancelled)
        held.value = nil
        XCTAssertEqual(try names(dir), [])
        // Too late: it has its name.
        let whole = try SavedMemoryWriter(head, to: name(dir), isPlain: false)
        try whole.add([1, 2], count: 2)
        try whole.finish()
        XCTAssertFalse(whole.drop())
        XCTAssertEqual(try names(dir), [name(dir).lastPathComponent])
        // Let go of without a word.
        var left: SavedMemoryWriter? = try SavedMemoryWriter(head, to: dir.appendingPathComponent("other"), isPlain: false)
        XCTAssertEqual(try names(dir).count, 2)
        withExtendedLifetime(left) {}
        left = nil
        XCTAssertEqual(try names(dir).count, 1)
    }
}

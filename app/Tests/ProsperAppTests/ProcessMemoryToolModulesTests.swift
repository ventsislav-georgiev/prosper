import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import XCTest

/// #3422: a made-up program's list of loaded files, as its loader would keep it.
final class LoaderRig: Sendable {
    static let info: UInt64 = 0x10000, array: UInt64 = 0x100_0000, texts: UInt64 = 0x200_0000, heads: UInt64 = 0x300_0000, room = 0x80_0000
    static let id = UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
    let memory = FakeTarget([(LoaderRig.info, [UInt8](repeating: 0, count: 200)), (LoaderRig.array, [UInt8](repeating: 0, count: LoaderRig.room)),
                             (LoaderRig.texts, [UInt8](repeating: 0, count: LoaderRig.room)), (LoaderRig.heads, [UInt8](repeating: 0, count: 0x10000))])
    var reader: ProgramModuleReader { ProgramModuleReader(memory) { Self.info } }

    /// A library, the program itself, another library; the loader is not among them.
    init(_ files: [(path: String, kind: UInt32)] = [("/usr/lib/liba.dylib", 6), ("/Users/example/Shop", 2), ("/opt/libb.dylib", 6)], loader: UInt64 = LoaderRig.heads + 0x8000) {
        put(UInt32(17), 0)
        put(Self.array, 8)
        put(loader, 32)
        put(UInt64(0x4000), 152)
        put(Self.id.uuid, 160)
        put(UInt64(7), 184)
        put(Self.texts + 0x40_0000, 192)
        write("/usr/lib/dyld", at: Self.texts + 0x40_0000)
        set(files)
    }

    func set(_ files: [(path: String, kind: UInt32)]) {
        put(UInt32(files.count), 4)
        for (number, file) in files.enumerated() {
            memory.put(Self.head(number), at: Self.array + UInt64(number * 24))
            memory.put(Self.text(number), at: Self.array + UInt64(number * 24 + 8))
            write(file.path, at: Self.text(number))
            memory.put(UInt32(0xFEED_FACF), at: Self.head(number))
            memory.put(file.kind, at: Self.head(number) + 12)
        }
    }
    static func head(_ number: Int) -> UInt64 { heads + UInt64(number * 32) }
    static func text(_ number: Int) -> UInt64 { texts + UInt64(number * 64) }
    /// Into the loader's own numbers.
    func put<T: BitwiseCopyable>(_ value: T, _ at: UInt64) { memory.put(value, at: Self.info + at) }
    func write(_ text: String, at address: UInt64) { for (number, byte) in (Array(text.utf8) + [0]).enumerated() { memory.put(byte, at: address + UInt64(number)) } }

    /// The tool's work over this program.
    func work(_ folder: URL, loader: (kern_return_t, UInt64?) = (KERN_SUCCESS, LoaderRig.info)) throws -> LabWork {
        var calls = MachCalls()
        let one = TargetIdentity(pid: 4711, version: 1), memory = memory
        calls.identity = { _ in one }
        calls.pageSize = { _ in FakeTarget.page }
        calls.loader = { _ in loader }
        calls.read = { _, address, buffer in
            do { return (KERN_SUCCESS, UInt64(try memory.read(address, into: buffer))) } catch { return (KERN_INVALID_ADDRESS, 0) }
        }
        return LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: ScanSettings(folder: folder, workers: 1, freeSpace: { 1 << 50 })) { _ in }
    }
}

/// A made-up tool that answers one question after the other on a thread of its own, as the real one does.
final class LabServingTool: MemoryTool, @unchecked Sendable {   // all under `lock`
    typealias Answer = Result<MemoryAnswer, MemoryNo>
    private let lock = NSLock(), queue = DispatchQueue(label: "made-up-tool")
    private var asks: [MemoryAsk] = [], done: [MemoryAsk] = [], kept: [@Sendable (Answer) -> Void] = []
    private let reply: @Sendable (MemoryAsk) -> Answer?
    /// While a question is worked on.
    var onWork: @Sendable (MemoryAsk) -> Void = { _ in }

    /// nil: the question stays open.
    init(_ reply: @escaping @Sendable (MemoryAsk) -> Answer?) { self.reply = reply }

    var asked: [MemoryAsk] { lock.withLock { asks } }
    /// In the order in which they were answered.
    var answered: [MemoryAsk] { lock.withLock { done } }
    var held: [@Sendable (Answer) -> Void] { lock.withLock { kept } }
    func start() {}
    func stop() {}
    func cancel(set: Int?) {}
    func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Answer) -> Void) {
        lock.withLock { asks.append(question) }
        queue.async { [self] in
            onWork(question)
            guard let now = reply(question) else { return lock.withLock { kept.append(answer) } }
            lock.withLock { done.append(question) }
            answer(now)
        }
    }

    /// Each byte is the lowest one of its address; nothing from `end` on.
    static func bytes(_ spot: MemorySpot, end: UInt64 = .max) -> [UInt8]? {
        spot.address < end && UInt64(spot.count) <= end - spot.address ? (0..<spot.count).map { UInt8(truncatingIfNeeded: spot.address + UInt64($0)) } : nil
    }
    @discardableResult func waitFor(_ isTrue: (LabServingTool) -> Bool) -> Bool {
        let end = Date(timeIntervalSinceNow: 60)
        while !isTrue(self), Date() < end { usleep(1000) }
        return isTrue(self)
    }
}

private func fault<T>(_ body: () throws(ProgramModuleFault) -> T) -> ProgramModuleFault? {
    do throws(ProgramModuleFault) { _ = try body(); return nil } catch { return error }
}
private func fault<T>(_ body: () throws(ReadFault) -> T) -> ReadFault? {
    do throws(ReadFault) { _ = try body(); return nil } catch { return error }
}

final class ProcessMemoryToolModulesTests: XCTestCase {
    private typealias Page = ProgramModulePage
    private let heads = LoaderRig.heads

    // MARK: the list in the program's memory

    func testTheListHasTheMainFileMarkedAndTheLoaderItself() throws {
        let rig = LoaderRig(), list = try XCTUnwrap(rig.reader.list())
        XCTAssertEqual(list.files, [
            ProgramModuleFound(path: "/usr/lib/liba.dylib", header: heads), ProgramModuleFound(path: "/Users/example/Shop", header: heads + 32, isMain: true),
            ProgramModuleFound(path: "/opt/libb.dylib", header: heads + 64), ProgramModuleFound(path: "/usr/lib/dyld", header: heads + 0x8000),
        ])
        XCTAssertEqual(list.cache, ProgramSharedCache(id: LoaderRig.id, slide: 0x4000))
        XCTAssertEqual(list.stamp, 7)
        XCTAssertEqual(try rig.reader.stamp(), 7)
        // One that names itself is there once, and only the first program is the main one.
        let other = LoaderRig([("/a", 2), ("/usr/lib/dyld", 7), ("/b", 2)], loader: heads + 32)
        XCTAssertEqual(try other.reader.list()?.files.map(\.path), ["/a", "/usr/lib/dyld", "/b"])
        XCTAssertEqual(try other.reader.list()?.files.map(\.isMain), [true, false, false])
        for at in [UInt64(160), 168] { other.put(UInt64(0), at) }
        XCTAssertNil(try XCTUnwrap(other.reader.list()).cache, "it has none")
    }

    func testNumbersThatLieAreRefusedBeforeTheyAreUsed() throws {
        for count in [UInt32(Page.mostFiles), .max] {
            let rig = LoaderRig()
            rig.put(count, 4)
            XCTAssertEqual(fault { () throws(ProgramModuleFault) in try rig.reader.list() }, .tooMany)
            XCTAssertEqual(rig.memory.reads, 2, "the loader's numbers before and after, no array")
        }
        for array in [UInt64(1), LoaderRig.array + UInt64(LoaderRig.room) - 8, .max - 10] as [UInt64] {
            let rig = LoaderRig()
            rig.put(array, 8)
            XCTAssertEqual(fault { () throws(ProgramModuleFault) in try rig.reader.list() }, .unreadable)
        }
        let old = LoaderRig()
        old.put(UInt32(14), 0)
        XCTAssertEqual(fault { () throws(ProgramModuleFault) in try old.reader.stamp() }, .noList)
        let memory = old.memory
        XCTAssertEqual(fault { () throws(ProgramModuleFault) in try ProgramModuleReader(memory) { nil }.list() }, .noList)
        XCTAssertEqual(fault { () throws(ProgramModuleFault) in try ProgramModuleReader(memory) { 5 }.list() }, .unreadable)
        old.memory.end()
        XCTAssertEqual(fault { () throws(ProgramModuleFault) in try old.reader.list() }, .targetGone)
    }

    /// Each has its place in the list, whatever its path is.
    func testAPathEndsAtTheFirstNoughtAtTheLimitOrWhereNothingIs() throws {
        let page = UInt64(FakeTarget.page), long = LoaderRig.texts + 0x10_0000, border = LoaderRig.texts + 0x20_0000 + page
        func path(_ address: UInt64, _ change: (LoaderRig) -> Void = { _ in }) throws -> String? {
            let rig = LoaderRig()
            rig.memory.put(address, at: LoaderRig.array + 8)
            change(rig)
            let files = try XCTUnwrap(rig.reader.list()).files
            XCTAssertEqual(files.dropFirst().map(\.path), ["/Users/example/Shop", "/opt/libb.dylib", "/usr/lib/dyld"])
            return files.first?.path
        }
        XCTAssertEqual(try path(long) { rig in for at in 0..<UInt64(3000) { rig.memory.put(UInt8(ascii: "a"), at: long + at) } }, String(repeating: "a", count: 1024))
        XCTAssertEqual(try path(border - 3) { $0.write("/over/the/border", at: border - 3) }, "/over/the/border")
        XCTAssertEqual(try path(border - 3) { $0.write("/over/the/border", at: border - 3); $0.memory.spoil(page: border) }, "/ov")
        XCTAssertEqual(try path(border - 5) { $0.write("/end", at: border - 5); $0.memory.spoil(page: border) }, "/end")
        for nowhere in [0, 1, UInt64.max] { XCTAssertEqual(try path(nowhere), "") }
        let noText = try XCTUnwrap(path(long) { rig in for at in 0..<UInt64(1024) { rig.memory.put(UInt8(0xFF), at: long + at) } })
        XCTAssertEqual(noText.utf8.count, 1023, "341 marks of three bytes")
    }

    func testAllPathsTogetherHaveALimit() {
        let rig = LoaderRig(), long = LoaderRig.texts + 0x10_0000, most = Page.mostPathBytes / Page.longestPath
        for at in 0..<UInt64(1024) { rig.memory.put(UInt8(ascii: "a"), at: long + at) }
        for number in 0...most {
            rig.memory.put(heads, at: LoaderRig.array + UInt64(number * 24))
            rig.memory.put(long, at: LoaderRig.array + UInt64(number * 24 + 8))
        }
        rig.put(UInt64(0), 32)   // no loader: just the files
        rig.put(UInt32(most), 4)
        XCTAssertEqual(try rig.reader.list()?.files.count, most)
        rig.put(UInt32(most + 1), 4)
        XCTAssertEqual(fault { () throws(ProgramModuleFault) in try rig.reader.list() }, .tooMany)
    }

    func testAListThatChangesIsReadAgainAndNotForEver() throws {
        // A null array: nothing else is looked at.
        let busy = LoaderRig()
        busy.put(UInt64(0), 8)
        XCTAssertNil(try busy.reader.list())
        XCTAssertEqual(busy.memory.reads, 1)
        // Once, after the first look: the second list counts.
        let once = LoaderRig()
        once.memory.onRead = { [unowned once] in
            guard $0 == 2 else { return }
            once.set([("/new", 2)])
            once.put(UInt64(8), 184)
        }
        let list = try XCTUnwrap(once.reader.list())
        XCTAssertEqual(list.stamp, 8)
        XCTAssertEqual(list.files.map(\.path), ["/new", "/usr/lib/dyld"])
        // It cannot be read while it is moved, and that is no fault.
        let moved = LoaderRig()
        moved.put(UInt64(1), 8)
        moved.memory.onRead = { [unowned moved] in if $0 == 3 { moved.put(LoaderRig.array, 8) } }
        XCTAssertEqual(try moved.reader.list()?.files.count, 4)
        // Always.
        let ever = LoaderRig()
        ever.memory.onRead = { [unowned ever] in ever.put(UInt64($0), 184) }
        XCTAssertNil(try ever.reader.list())
        let perTry = 1 + 1 + 3 + 2 + 1 + 1   // numbers, array, three paths, two heads until the main file, the loader's path, numbers
        XCTAssertEqual(ever.memory.reads, ProgramModuleReader.tries * perTry)
    }

    // MARK: the tool's answers

    func testPagesGoOnInTheSameList() throws {
        let rig = LoaderRig(), work = try rig.work(tempDir())
        XCTAssertEqual(try work.answer(.modules(from: 1)), .changing, "nothing was read yet")
        for number in 0..<2500 {
            rig.memory.put(UInt64(number), at: LoaderRig.array + UInt64(number * 24))
            rig.memory.put(LoaderRig.text(1), at: LoaderRig.array + UInt64(number * 24 + 8))
        }
        rig.put(UInt32(2500), 4)
        XCTAssertEqual(try work.answer(.modulesStamp), .modulesStamp(7))
        var files: [ProgramModuleFound] = []
        for want in [1000, 1000, 501, 0] {
            guard case .modules(let page) = try work.answer(.modules(from: UInt32(files.count))) else { return XCTFail("no page") }
            XCTAssertEqual(page.files.count, want)
            XCTAssertEqual(page.count, 2501)
            XCTAssertEqual(page.stamp, 7)
            XCTAssertTrue(page.fits(from: files.count))
            files += page.files
            rig.put(UInt64(9), 184)   // the program loads something meanwhile
        }
        XCTAssertEqual(files.prefix(2500).map(\.header), Array(0..<2500))
        XCTAssertEqual(try work.answer(.modulesStamp), .modulesStamp(9))
        rig.put(UInt64(0), 8)
        XCTAssertEqual(try work.answer(.modules(from: 0)), .changing)
        XCTAssertEqual(try work.answer(.modules(from: 1000)), .changing, "the list before is no answer any more")
    }

    func testEachFaultHasItsAnswer() throws {
        let rig = LoaderRig(), work = try rig.work(tempDir())
        guard case .modules = try work.answer(.modules(from: 0)) else { return XCTFail("no page") }
        rig.put(UInt32.max, 4)
        XCTAssertEqual(try work.answer(.modules(from: 0)), .refused(.tooManyModules))
        XCTAssertEqual(try work.answer(.modules(from: 1)), .changing, "nothing is left of the list before")
        XCTAssertEqual(try rig.work(tempDir()).answer(.modules(from: 0)), .refused(.tooManyModules))
        XCTAssertEqual(try rig.work(tempDir(), loader: (KERN_SUCCESS, nil)).answer(.modulesStamp), .refused(.noModuleList))
        XCTAssertEqual(try rig.work(tempDir(), loader: (KERN_FAILURE, nil)).answer(.modulesStamp), .refused(.unreadable))
        XCTAssertEqual(try rig.work(tempDir(), loader: (KERN_SUCCESS, 1)).answer(.modules(from: 0)), .refused(.unreadable))
    }

    func testTheLimitsOfTheWire() throws {
        func back(_ message: LabMessage, _ longest: Int = LabWire.longestReply) -> LabMessage? {
            var decoder = LabDecoder(longest: longest)
            decoder.push(LabWire.frame(message))
            return try? decoder.next()
        }
        func page(_ files: Int, path: Int, of all: Int = Page.mostFiles) -> LabMessage {
            let file = ProgramModuleFound(path: String(repeating: "a", count: path), header: .max, isMain: true)
            return .reply(1, .modules(Page(stamp: .max, count: all, cache: ProgramSharedCache(id: UUID(), slide: .max), files: Array(repeating: file, count: files))))
        }
        let largest = page(Page.most, path: Page.longestPath)
        XCTAssertLessThanOrEqual(LabWire.frame(largest).count, LabWire.longestReply)
        XCTAssertEqual(back(largest), largest)
        for wrong in [page(Page.most + 1, path: 1), page(1, path: Page.longestPath + 1), page(1, path: 1, of: Page.mostFiles + 1)] { XCTAssertNil(back(wrong)) }
        let last = LabMessage.call(1, .modules(from: UInt32(Page.mostFiles)))
        XCTAssertEqual(back(last, LabWire.longestCall), last)
        XCTAssertNil(back(.call(1, .modules(from: UInt32(Page.mostFiles + 1))), LabWire.longestCall))
        XCTAssertFalse(Page(stamp: 1, count: Page.mostFiles + 1, cache: nil, files: []).fits(from: Page.mostFiles + 1))
    }

    // MARK: Prosper's side

    private func file(_ number: Int) -> ProgramModuleFound { ProgramModuleFound(path: "/\(number)", header: UInt64(number), isMain: number == 0) }
    private func page(_ from: Int, of all: Int, stamp: UInt64 = 7) -> Page {
        Page(stamp: stamp, count: all, cache: ProgramSharedCache(id: LoaderRig.id, slide: 1), files: (from..<min(all, from + Page.most)).map(file))
    }
    private func off<T: Sendable>(_ body: @escaping @Sendable () -> T, line: UInt = #line) throws -> T { try XCTUnwrap(Later(body).value(), "no answer in a minute", line: line) }
    private func modules(_ source: ProgramToolSource) throws -> Result<[ProgramModuleFound]?, ReadFault> {
        try off { Result { () throws(ReadFault) in try source.modules() } }
    }

    func testTheSourceJoinsThePages() throws {
        let pages = [page(0, of: 1500), page(1000, of: 1500)], other = page(1000, of: 1500, stamp: 8), wrong = page(0, of: 1500)
        func source(_ second: MemoryAnswer?) -> ProgramToolSource {
            ProgramToolSource(LabServingTool { $0 == .modulesStamp ? .success(.modulesStamp(7)) : $0 == .modules(from: 0) ? .success(.modules(pages[0])) : second.map { .success($0) } ?? .failure(.tooManyModules) })
        }
        let good = source(.modules(pages[1]))
        XCTAssertEqual(try off { Result { () throws(ReadFault) in try good.stamp() } }, .success(7))
        XCTAssertNil(good.sharedCache())
        XCTAssertEqual(try modules(good), .success((0..<1500).map(file)))
        XCTAssertEqual(good.sharedCache(), ProgramSharedCache(id: LoaderRig.id, slide: 1))
        XCTAssertEqual(try modules(source(.changing)), .success(nil))
        XCTAssertEqual(try modules(source(.modules(other))), .success(nil), "of another list")
        for answer in [.modules(wrong), .started, nil] as [MemoryAnswer?] { XCTAssertEqual(try modules(source(answer)), .failure(.unreadable)) }
    }

    /// 1 MB for the names, while the values on screen are asked for: the measure is how many questions, and how large, are answered before
    /// each of them.
    func testALargeReadIsCutAndTheValuesOnScreenWaitBehindOnePart() throws {
        let tool = LabServingTool { question in
            guard case .values(let spots) = question else { return nil }
            return .success(.values(spots.map { LabServingTool.bytes($0) }))
        }
        let screen = MemoryAsk.values([MemorySpot(address: 1, count: 4)]), shown = Shared(0)
        tool.onWork = { [unowned tool] in if $0 != screen { tool.ask(screen) { _ in shown.change { $0 += 1 } } } }
        let source = ProgramToolSource(tool), start: UInt64 = 0x1_0000_0123, size = 1 << 20
        let got = try off {
            var bytes = [UInt8](repeating: 0, count: size)
            let count = bytes.withUnsafeMutableBytes { room in try? source.read(start, into: room) }
            return (count, bytes)
        }
        XCTAssertEqual(got.0, size)
        XCTAssertTrue(got.1 == LabServingTool.bytes(MemorySpot(address: start, count: size)))
        XCTAssertTrue(tool.waitFor { _ in shown.value == 4 })
        let answered = tool.answered
        XCTAssertEqual(answered.count, 8, "four parts, and the screen's question after each")
        for (number, question) in answered.enumerated() {
            guard number % 2 == 0 else { XCTAssertEqual(question, screen); continue }
            guard case .values(let spots) = question else { return XCTFail("\(question)") }
            XCTAssertEqual(spots.reduce(0) { $0 + $1.count }, ProgramToolSource.mostBytes)
            XCTAssertLessThanOrEqual(spots.count, MemorySearch.most)
            for spot in spots { XCTAssertLessThanOrEqual(spot.address % 16_384 + UInt64(spot.count), 16_384, "within one page") }
        }
    }

    func testAPageThatIsNotThereEndsAReadInFrontOfIt() throws {
        let end: UInt64 = 0x8000
        let source = ProgramToolSource(LabServingTool { if case .values(let spots) = $0 { .success(.values(spots.map { LabServingTool.bytes($0, end: end) })) } else { nil } })
        func read(_ from: UInt64, _ count: Int) throws -> Result<Int, ReadFault> {
            try off {
                var bytes = [UInt8](repeating: 0, count: count)
                return bytes.withUnsafeMutableBytes { room in Result { () throws(ReadFault) in try source.read(from, into: room) } }
            }
        }
        XCTAssertEqual(try read(0x3000, 0x10000), .success(0x5000))
        XCTAssertEqual(try read(end, 1), .failure(.unreadable))
        XCTAssertEqual(try read(.max, 100), .failure(.unreadable), "and no address behind the last one")
        XCTAssertEqual(try read(0, 0), .success(0))
    }

    /// One waits for the tool and one for its turn.
    func testTheEndLetsEveryoneGoAtOnce() throws {
        let tool = LabServingTool { _ in nil }, source = ProgramToolSource(tool)
        let one = Later { fault { () throws(ReadFault) in try source.stamp() } }
        XCTAssertTrue(tool.waitFor { $0.held.count == 1 })
        let isThere = Shared(false)
        let two = Later {
            isThere.value = true
            return fault { () throws(ReadFault) in try source.stamp() }
        }
        XCTAssertTrue(tool.waitFor { _ in isThere.value })
        XCTAssertEqual("\(source)", "ProgramToolSource(asking)")
        source.end()
        XCTAssertEqual(one.value(), .some(.targetGone))
        XCTAssertEqual(two.value(), .some(.targetGone))
        tool.held.first?(.success(.modulesStamp(1)))   // late
        XCTAssertEqual(try off { fault { () throws(ReadFault) in try source.stamp() } }, .targetGone)
        XCTAssertEqual(tool.asked, [.modulesStamp], "a tool that is gone is asked nothing")
    }

    func testOnTheMainThreadNothingIsAskedAndNothingWaits() {
        let tool = LabServingTool { _ in nil }, source = ProgramToolSource(tool)
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertEqual(fault { () throws(ReadFault) in try source.stamp() }, .unreadable)
        XCTAssertEqual(tool.asked, [])
    }

    func testWhatTheToolAnswersInsteadOfAnAnswer() throws {
        let left = Shared(2)
        let busy = ProgramToolSource(LabServingTool { _ in left.change { $0 -= 1; return $0 >= 0 } ? .failure(.busy) : .success(.modulesStamp(3)) })
        XCTAssertEqual(try off { Result { () throws(ReadFault) in try busy.stamp() } }, .success(3), "others had all places")
        for (no, want) in [(MemoryNo.over, ReadFault.targetGone), (.unreadable, .unreadable), (.noModuleList, .unreadable)] {
            let source = ProgramToolSource(LabServingTool { _ in .failure(no) })
            XCTAssertEqual(try off { fault { () throws(ReadFault) in try source.stamp() } }, want)
        }
    }

    // MARK: the real tool on the practice program

    func testTheFilesAndNamesOfThePracticeProgramThroughTheRealTool() throws {
        let practice = try PracticeRig(), tool = LabRealTool()
        defer { practice.end() }
        let client = try tool.client("yes", on: practice, folder: tempDir())
        client.start()
        try tool.opened()
        let source = ProgramToolSource(client), own = try XCTUnwrap(ProgramOwnCache.ours())
        let names = ProgramNames(modules: source, memory: source, own: own)
        XCTAssertEqual(try off { names.look() }, .known)
        var list = try XCTUnwrap(names.modules)
        XCTAssertEqual(list.all.filter(\.isMain).map(\.name), ["MemoryPractice"])
        XCTAssertEqual(list.all.count { $0.path == "/usr/lib/dyld" }, 1)
        XCTAssertEqual(source.sharedCache(), own.cache, "the same cache as in this process, at the same place")
        let system = try XCTUnwrap(list.all.first { $0.path == "/usr/lib/libSystem.B.dylib" })
        XCTAssertTrue(system.isInSharedCache)
        XCTAssertTrue(own.holds(system, of: source.sharedCache()))

        // A name through the whole way.
        let main = try XCTUnwrap(list.main), answer = try practice.made("answer")
        XCTAssertEqual(list.module(at: answer)?.id, main.id)
        names.follow(inView: [])
        let end = Date(timeIntervalSinceNow: 60)
        func isWhole() -> Bool { if case .names(_, isAll: true, _) = names.state(of: main.id) { true } else { false } }
        while !isWhole(), Date() < end { usleep(1000) }
        XCTAssertTrue(isWhole(), "\(names.state(of: main.id))")
        XCTAssertEqual(names.answer { $0.names(of: [answer]) }.value.first?.shown, "_answer")

        // The program loads one more.
        let before = try off { try? source.stamp() }
        XCTAssertEqual(try off { try? source.stamp() }, before)
        XCTAssertEqual(try practice.child.ask("load"), "ok load /usr/lib/libbz2.1.0.dylib")
        XCTAssertNotEqual(try off { try? source.stamp() }, before)
        XCTAssertEqual(try off { names.look() }, .known)
        list = try XCTUnwrap(names.modules)
        XCTAssertTrue(list.all.contains { $0.path == "/usr/lib/libbz2.1.0.dylib" })

        // 1 MB of the shared cache, by its pieces; how long, for the report.
        let from = system.header & ~0x3FFF, start = Date()
        let count = try off {
            var bytes = [UInt8](repeating: 0, count: 1 << 20)
            return bytes.withUnsafeMutableBytes { room in try? source.read(from, into: room) }
        }
        print("#3422: \(count ?? -1) bytes through the real tool in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        XCTAssertGreaterThan(count ?? 0, 0)
        names.leave()
        source.end()
        XCTAssertEqual(try off { names.look() }, .gone)
        client.stop()
        XCTAssertEqual(tool.events.end, .ended(.stopped))
    }
}

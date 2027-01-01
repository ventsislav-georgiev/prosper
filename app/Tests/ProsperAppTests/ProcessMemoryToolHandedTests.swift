import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3614: a file that travels with a message of the memory tool: it arrives once, with its message, and whatever goes wrong nobody keeps it
/// open. Counted by the file itself, so whatever else this process opens does not disturb. All files are this test's own, never read.
final class ProcessMemoryToolHandedTests: XCTestCase {
    /// An open file without a name, and how many numbers of this process lead to it.
    private final class Paper {
        let descriptor: Int32, size: Int
        private let info: stat

        init(_ folder: URL, size: Int = 3, mode: Int32 = O_RDONLY, isNamed: Bool = false) throws {
            let url = folder.appendingPathComponent(UUID().uuidString)
            try Data(repeating: 7, count: size).write(to: url)
            descriptor = Darwin.open(url.path, mode | O_CLOEXEC)
            if !isNamed { unlink(url.path) }
            var info = stat()
            guard descriptor >= 0, fstat(descriptor, &info) == 0 else { throw MemoryPracticeTests.Trouble(description: "no file: \(errno)") }
            (self.size, self.info) = (size, info)
        }
        deinit { Darwin.close(descriptor) }

        var numbers: [Int32] {
            (0..<getdtablesize()).filter {
                var other = stat()
                return fstat($0, &other) == 0 && other.st_ino == info.st_ino && other.st_dev == info.st_dev
            }
        }
        /// 1: only this object has it.
        var open: Int { numbers.count }
        func handed() throws -> LabHanded { LabHanded(size: UInt64(size), file: try XCTUnwrap(StageFile(copying: descriptor))) }
    }

    private func wait(_ isTrue: () -> Bool) -> Bool {
        let end = Date(timeIntervalSinceNow: 60)
        while !isTrue(), Date() < end { usleep(1000) }
        return isTrue()
    }

    private func pair() throws -> (prosper: Int32, tool: Int32) {
        let ends = try XCTUnwrap(StagePipe.pair())
        addTeardownBlock { close(ends.prosper); close(ends.helper) }
        return (ends.prosper, ends.helper)
    }

    /// As any program could send: so many files in one message.
    @discardableResult
    private func send(_ bytes: [UInt8], _ files: [Int32] = [], to pipe: Int32) -> Int {
        guard !files.isEmpty else { return Darwin.send(pipe, bytes, bytes.count, 0) }
        var bytes = bytes, control = [UInt8](repeating: 0, count: 12 + 4 * files.count)
        let length = socklen_t(control.count)
        return control.withUnsafeMutableBytes { control in
            control.storeBytes(of: cmsghdr(cmsg_len: length, cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
            for (at, file) in files.enumerated() { control.storeBytes(of: file, toByteOffset: 12 + 4 * at, as: Int32.self) }
            return bytes.withUnsafeMutableBytes { bytes in
                var part = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                return withUnsafeMutablePointer(to: &part) {
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: $0, msg_iovlen: 1, msg_control: control.baseAddress, msg_controllen: length, msg_flags: 0)
                    return sendmsg(pipe, &message, 0)
                }
            }
        }
    }

    /// All that lies in the pipe, as an end of it reads: what came, how many reads had a file, and the problem that ended it.
    private func read(_ pipe: Int32, _ decoder: inout LabDecoder) -> (messages: [LabMessage], files: Int, problem: StageDecoder.Problem?) {
        var messages: [LabMessage] = [], files = 0
        while case .load(let load) = StagePipe.receiveLoad(pipe) {
            if case .one = load.cargo { files += 1 }
            decoder.push(load)
            do throws(StageDecoder.Problem) { while let message = try decoder.next() { messages.append(message) } } catch { return (messages, files, error) }
        }
        return (messages, files, nil)
    }

    private func size(_ message: LabMessage?) -> UInt64? { if case .reply(_, .handed(let handed))? = message { handed.size } else { nil } }

    /// The bytes of an answer with a file; the file itself is not in them.
    private func frame(_ size: Int, number: UInt8 = 1) -> [UInt8] { [0, 0, 0, 15, 21, 6, 0, 0, 0, number, 19, 0, 0, 0, 0, 0, 0, 0, UInt8(size)] }

    // MARK: the words

    func testTheWordsOnTheWire() throws {
        XCTAssertEqual(LabWire.frame(.call(7, .handMap(0x0102030405060708))), [0, 0, 0, 15, 21, 5, 0, 0, 0, 7, 25, 1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(LabWire.frame(.call(7, .handPaths)), [0, 0, 0, 7, 21, 5, 0, 0, 0, 7, 26])
        let paper = try Paper(tempDir())
        XCTAssertEqual(LabWire.frame(.reply(1, .handed(try paper.handed()))), frame(3))
        XCTAssertEqual([LabNo.notInMap, .noPaths, .cannotHand].map(\.rawValue), [31, 32, 33])
        XCTAssertEqual([LabNo.notInMap, .noPaths, .cannotHand].map { MemoryNo($0) }, [.notInMap, .noPaths, .cannotHand])
        for call in [LabCall.handMap(1), .handPaths] { XCTAssertFalse(call.isOnlyReading, "\(call)") }
        XCTAssertEqual("\(LabCall.handMap(0xABCDEF))", "LabCall(handMap)", "no address")
        XCTAssertEqual(MemoryAnswer.of(.success(.handed(try paper.handed()))), .failure(.cannotHand), "the window has no word for a file")
        XCTAssertEqual(paper.open, 1)
    }

    // MARK: what arrives

    func testAFileArrivesWithItsMessageAndOnlyOnce() throws {
        let ends = try pair(), paper = try Paper(tempDir()), out = LabOutbox()
        XCTAssertTrue(out.send(.reply(1, .started), to: ends.tool))
        XCTAssertTrue(out.send(.reply(2, .handed(try paper.handed())), to: ends.tool))
        XCTAssertEqual(paper.open, 1, "it went, so it is not held for that any more")
        XCTAssertTrue(out.send(.reply(3, .heard), to: ends.tool))
        XCTAssertTrue(out.send(.reply(4, .handed(try paper.handed())), to: ends.tool))
        var decoder = LabDecoder(longest: LabWire.longestReply)
        do {
            let got = read(ends.prosper, &decoder)
            XCTAssertEqual(got.problem, nil)
            XCTAssertEqual(got.files, 2)
            XCTAssertEqual(got.messages.count, 4)
            XCTAssertEqual(got.messages.first, .reply(1, .started))
            XCTAssertEqual(got.messages.dropFirst(2).first, .reply(3, .heard))
            for message in [got.messages.dropFirst().first, got.messages.last] {
                guard case .reply(_, .handed(let handed))? = message else { return XCTFail("\(String(describing: message))") }
                XCTAssertEqual(handed.size, 3)
                XCTAssertTrue(handed.isRight, "all of it, close-on-exec too")
            }
            XCTAssertEqual(paper.open, 3)
        }
        XCTAssertEqual(paper.open, 1)
    }

    /// Between two answers that each are more than the pipe holds, so that frames go out and come in in parts.
    func testAFrameInPartsBringsItsFileOnce() throws {
        let ends = try pair(), paper = try Paper(tempDir()), out = LabOutbox()
        let long = LabMessage.reply(1, .pieces([[UInt8](repeating: 7, count: 1 << 20)]))
        for first in [long, .reply(9, .started)] {
            XCTAssertTrue(out.send(first, to: ends.tool))
            XCTAssertTrue(out.send(.reply(2, .handed(try paper.handed())), to: ends.tool))
            XCTAssertTrue(out.send(long, to: ends.tool))
            XCTAssertFalse(out.isEmpty)
            var decoder = LabDecoder(longest: LabWire.longestReply), got: [LabMessage] = [], files = 0
            for _ in 0..<10_000 where got.count < 3 {
                let more = read(ends.prosper, &decoder)
                XCTAssertEqual(more.problem, nil)
                got += more.messages
                files += more.files
                XCTAssertTrue(out.push(to: ends.tool) != nil)
            }
            XCTAssertEqual(got.count, 3)
            XCTAssertTrue(got.first == first && got.last == long)
            XCTAssertEqual(size(got.dropFirst().first), 3)
            XCTAssertEqual(files, 1)
            XCTAssertTrue(out.isEmpty)
            got = []
            XCTAssertEqual(paper.open, 1)
        }
    }

    func testAFrameThatComesInTwoReadsHasItsFile() throws {
        let paper = try Paper(tempDir()), all = frame(3)
        for cut in 1..<all.count {
            var decoder = LabDecoder(longest: LabWire.longestReply)
            decoder.push(StageLoad(bytes: Array(all.prefix(cut)), cargo: .one(try paper.handed().file)))
            XCTAssertTrue(try decoder.next() == nil, "\(cut)")
            decoder.push(StageLoad(bytes: Array(all.dropFirst(cut)), cargo: .none))
            XCTAssertEqual(size(try decoder.next()), 3, "\(cut)")
            XCTAssertEqual(paper.open, 1, "\(cut)")
            // The pipe ends before the rest came.
            decoder.push(StageLoad(bytes: Array(all.prefix(cut)), cargo: .one(try paper.handed().file)))
            XCTAssertEqual(paper.open, 2)
            decoder.close()
            XCTAssertEqual(paper.open, 1)
        }
    }

    func testWithoutSuchACallNoControlMessageGoesOut() throws {
        let ends = try pair(), out = LabOutbox()
        let all: [LabMessage] = [.ask, .opened(pageSize: 16_384), .reply(1, .started), .news(.scanDone(LabHits(count: 1, notReadBytes: 0, dropped: 0))), .call(1, .mapStart(MemoryMapWish())),
                                 .call(2, .handMap(5)), .call(3, .handPaths), .reply(3, .refused(.noPaths)), .stopped]
        for message in all { XCTAssertTrue(out.send(message, to: ends.tool)) }
        var head = [UInt8](repeating: 0, count: 64), byte: UInt8 = 0, seen = 0
        while true {
            let (n, control) = head.withUnsafeMutableBytes { head in
                withUnsafeMutablePointer(to: &byte) { byte in
                    var part = iovec(iov_base: byte, iov_len: 1)
                    return withUnsafeMutablePointer(to: &part) {
                        var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: $0, msg_iovlen: 1, msg_control: head.baseAddress, msg_controllen: 64, msg_flags: 0)
                        return (recvmsg(ends.prosper, &message, MSG_DONTWAIT), message.msg_controllen)
                    }
                }
            }
            guard n == 1 else { break }
            XCTAssertEqual(control, 0)
            seen += 1
        }
        XCTAssertEqual(seen, all.flatMap(LabWire.frame).count)
    }

    // MARK: what does not

    func testWhatDoesNotGoTogetherIsAProblemAndNothingStaysOpen() throws {
        let paper = try Paper(tempDir()), one = [paper.descriptor], all = frame(3), heard = LabWire.frame(.reply(1, .heard))
        let most = [Int32](repeating: paper.descriptor, count: 254)
        let rows: [(String, [([UInt8], [Int32])])] = [
            ("a message without its file", [(all, [])]),
            ("a file with a message that has none", [(heard, one)]),
            ("a file before a call, which has none", [(LabWire.frame(.call(1, .handPaths)), one)]),
            ("two files", [(all, one + one)]),
            ("as many as macOS lets through", [(all, most)]),
            ("so many again and again", [(all, most), (all, most), (all, most)]),
            ("a file inside its frame", [(Array(all.prefix(3)), []), (Array(all.dropFirst(3)), one)]),
            ("a second one inside the frame", [(Array(all.prefix(9)), one), (Array(all.dropFirst(9)), one)]),
            ("one inside a frame that is not whole", [(Array(all.prefix(9)), one), (Array(all[9..<12]), one)]),
            ("the file of the next message, which has none", [(all, one), (heard, one)]),
        ]
        for (name, sent) in rows {
            let ends = try pair()
            for (bytes, files) in sent { XCTAssertEqual(send(bytes, files, to: ends.tool), bytes.count, name) }
            var decoder = LabDecoder(longest: LabWire.longestReply)
            XCTAssertEqual(read(ends.prosper, &decoder).problem, .payload, name)
            XCTAssertEqual(paper.open, 1, name)
            decoder.push(StageLoad(bytes: all, cargo: .one(try paper.handed().file)))
            XCTAssertEqual(paper.open, 1, "\(name): it stays broken and takes none")
        }
    }

    /// The buffer has room for more than macOS lets through, so this needs a smaller one. What had no room is open and nobody knows its number.
    func testFilesWithoutRoomEndThePipe() throws {
        let ends = try pair(), paper = try Paper(tempDir())
        XCTAssertEqual(send([1], [Int32](repeating: paper.descriptor, count: StagePipe.mostFiles), to: ends.tool), -1, "macOS lets fewer through than there is room for")
        XCTAssertEqual(send([1], [paper.descriptor, paper.descriptor], to: ends.tool), 1)
        guard case .load(let load) = StagePipe.receiveLoad(ends.prosper, room: 1) else { return XCTFail("nothing") }
        guard case .tooMuch = load.cargo else { return XCTFail("\(load.cargo)") }
        for number in paper.numbers where number != paper.descriptor { close(number) }   // the one without room
        XCTAssertEqual(paper.open, 1)
    }

    func testTheFileIsLookedAt() throws {
        let folder = tempDir(), right = try Paper(folder), file = try right.handed().file
        XCTAssertTrue(file.isAsTold(size: 3, limit: 3))
        XCTAssertFalse(file.isAsTold(size: 2, limit: 9), "shorter than it is")
        XCTAssertFalse(file.isAsTold(size: 4, limit: 9), "longer than it is")
        XCTAssertFalse(file.isAsTold(size: 3, limit: 2), "over the limit")
        XCTAssertFalse(file.isAsTold(size: 3, limit: 3, user: geteuid() &+ 1), "somebody else's")
        for mode in [O_RDWR, O_WRONLY] { XCTAssertFalse(try Paper(folder, mode: mode).handed().isRight, "\(mode)") }
        XCTAssertFalse(try Paper(folder, isNamed: true).handed().isRight)
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&ends), 0)
        defer { ends.forEach { close($0) } }
        for end in ends { XCTAssertFalse(try XCTUnwrap(StageFile(copying: end)).isAsTold(size: 0, limit: 9), "a pipe") }
        XCTAssertTrue(StageFile(copying: -1) == nil)
    }

    // MARK: who speaks

    func testAFileOfSomebodyElseIsClosedAndNothingOfItTaken() throws {
        let paper = try Paper(tempDir()), isOther = Shared(false)
        let rig = try LabToolRig(LabToolRig.system(), asker: nil, folder: tempDir(), peer: {
            let real = $0.token
            $0.token = { isOther.value ? Data(repeating: 1, count: 32) : real($0) }
        })
        XCTAssertEqual(try rig.next(), .ask)
        isOther.value = true
        send(LabWire.frame(.stop), [paper.descriptor], to: rig.prosper)
        XCTAssertEqual(rig.ended(), .foreign)
        XCTAssertTrue(wait { paper.open == 1 })

        // And from Prosper itself: no call has a file.
        let second = try LabToolRig(LabToolRig.system(), asker: nil, folder: tempDir())
        XCTAssertEqual(try second.next(), .ask)
        send(LabWire.frame(.stop), [paper.descriptor], to: second.prosper)
        XCTAssertEqual(second.ended(), .broken)
        XCTAssertTrue(wait { paper.open == 1 })
    }

    func testAToolThatEndsInTheMiddleOfACallKeepsNoFile() throws {
        let paper = try Paper(tempDir()), rig = try LabToolRig(LabToolRig.system(), asker: nil, folder: tempDir())
        XCTAssertEqual(try rig.next(), .ask)
        send(Array(LabWire.frame(.call(1, .handMap(5))).prefix(9)), [paper.descriptor], to: rig.prosper)
        XCTAssertTrue(wait { paper.open == 2 })
        rig.close()
        XCTAssertEqual(rig.ended(), .done)
        XCTAssertTrue(wait { paper.open == 1 })
    }

    /// Only its last words count, and the file it sent before them is for nobody.
    func testOfAToolThatIsGoneNoFileIsTaken() throws {
        let paper = try Paper(tempDir()), tool = ProcessMemoryToolClientTests.MadeUp(), reply = Shared<MemoryToolClient.Reply?>(nil)
        try tool.open()
        tool.client.call(.handMap(5)) { reply.value = $0 }
        XCTAssertEqual(try tool.next(), .call(1, .handMap(5)))
        tool.isGone.value = true
        send(frame(3), [paper.descriptor], to: tool.pipe.value)
        tool.say([.stopped])
        tool.close()
        XCTAssertEqual(tool.events.end, .ended(.stopped))
        XCTAssertEqual(reply.value, .failure(.ended(.stopped)))
        XCTAssertTrue(wait { paper.open == 1 })
    }

    // MARK: Prosper's side

    func testProsperTakesOnlyTheFileItAskedForAndAsItShouldBe() throws {
        let folder = tempDir(), right = try Paper(folder)
        for call in [LabCall.handMap(5), .handPaths] {
            let tool = ProcessMemoryToolClientTests.MadeUp(), reply = Shared<MemoryToolClient.Reply?>(nil)
            try tool.open()
            tool.client.call(call) { reply.value = $0 }
            XCTAssertEqual(try tool.next(), .call(1, call))
            send(frame(3), [right.descriptor], to: tool.pipe.value)
            XCTAssertTrue(wait { reply.value != nil })
            guard case .success(.handed(let handed))? = reply.value else { return XCTFail("\(call): \(String(describing: reply.value))") }
            XCTAssertTrue(handed.isRight)
            XCTAssertEqual(right.open, 2)
            XCTAssertTrue(tool.events.all.value.count == 1, "it goes on")
            tool.close()
            XCTAssertEqual(tool.events.end, .ended(.lost))
            XCTAssertTrue(handed.isRight, "it outlives the tool")
        }
        XCTAssertTrue(wait { right.open == 1 })

        let rows: [(String, Paper, Int, LabCall)] = [
            ("writable", try Paper(folder, mode: O_RDWR), 3, .handMap(5)), ("has a name", try Paper(folder, isNamed: true), 3, .handMap(5)),
            ("longer than told", try Paper(folder, size: 4), 3, .handMap(5)), ("shorter than told", try Paper(folder, size: 2), 3, .handPaths),
            ("another question", try Paper(folder), 3, .scanUndo()),
        ]
        for (name, paper, size, call) in rows {
            let tool = ProcessMemoryToolClientTests.MadeUp(), reply = Shared<MemoryToolClient.Reply?>(nil)
            try tool.open()
            tool.client.call(call) { reply.value = $0 }
            XCTAssertEqual(try tool.next(), .call(1, call), name)
            send(frame(size), [paper.descriptor], to: tool.pipe.value)
            XCTAssertEqual(tool.events.end, .ended(.broken), name)
            XCTAssertEqual(reply.value, .failure(.ended(.broken)), name)
            XCTAssertTrue(wait { paper.open == 1 }, name)
            tool.close()
        }
    }

    func testAProsperThatGaveUpKeepsNoFile() throws {
        let paper = try Paper(tempDir()), tool = ProcessMemoryToolClientTests.MadeUp(), reply = Shared<MemoryToolClient.Reply?>(nil)
        try tool.open()
        tool.client.call(.handMap(5)) { reply.value = $0 }
        XCTAssertEqual(try tool.next(), .call(1, .handMap(5)))
        // Half of the answer is there when it gives up.
        send(Array(frame(3).prefix(9)), [paper.descriptor], to: tool.pipe.value)
        XCTAssertTrue(wait { paper.open == 2 })
        tool.client.stop()
        XCTAssertEqual(tool.events.end, .ended(.stopped))
        XCTAssertEqual(reply.value, .failure(.ended(.stopped)))
        XCTAssertTrue(wait { paper.open == 1 })
        send(frame(3), [paper.descriptor], to: tool.pipe.value)   // late, for nobody
        XCTAssertEqual(paper.open, 1)
        tool.close()
    }

    // MARK: the tool's side

    func testAnOutboxThatClosesLetsGoOfWhatWaits() throws {
        let ends = try pair(), paper = try Paper(tempDir()), out = LabOutbox()
        XCTAssertTrue(out.send(.reply(1, .pieces([[UInt8](repeating: 7, count: 1 << 20)])), to: ends.tool))
        XCTAssertTrue(out.send(.reply(2, .handed(try paper.handed())), to: ends.tool))
        XCTAssertEqual(paper.open, 2, "it waits")
        out.close()
        XCTAssertEqual(paper.open, 1)
        XCTAssertTrue(out.isEmpty)

        // The same when the other end is gone.
        let others = try XCTUnwrap(StagePipe.pair())
        defer { close(others.helper) }
        XCTAssertTrue(out.send(.reply(1, .pieces([[UInt8](repeating: 7, count: 1 << 20)])), to: others.helper))
        XCTAssertTrue(out.send(.reply(2, .handed(try paper.handed())), to: others.helper))
        close(others.prosper)
        XCTAssertTrue(out.push(to: others.helper) == nil)
        XCTAssertEqual(paper.open, 1)
    }

    /// The whole server: a map of a made-up program, handed over, and then the end while two more files wait behind a full pipe.
    func testTheToolEndsWithFilesStillWaiting() throws {
        let practice = try PracticeRig(), port = try practice.readPort()
        defer { practice.end() }
        var facts = LabToolRig.facts
        (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
        let now = facts, inside = MapMakerRig.heap + 8, program = MapMakerRig(words: [(inside, MapMakerRig.heap + 0x100), (inside + 8, MapMakerRig.heap + 0x200), (inside + 16, MapMakerRig.heap)])
        let regions = program.regions
        let source = PointerMapJob.Source(memory: program.target, map: { _ in MachMap(regions: regions, isWhole: true) }, files: {
            ProgramModuleReader.List(stamp: 1, cache: nil, files: [ProgramModuleFound(path: "/Users/example/Secret", header: MapMakerRig.program, isMain: true)])
        }, stamp: { 1 })
        var system = LabToolRig.system { _ in (KERN_SUCCESS, port) }
        system.look = { _ in now }
        system.mapSource = { _ in source }
        let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: tempDir(), limits: { ($0.stuck, $0.leave) = (600, 60) })
        defer { rig.close() }
        try rig.open(LabTarget(pid: now.pid, unique: now.unique, version: now.version, path: LabToolRig.target.path), reach: .lab)
        guard case .opened? = try rig.next() else { return XCTFail("not opened") }
        rig.say(.call(1, .mapStart(MemoryMapWish())))
        XCTAssertEqual(try rig.next(), .reply(1, .started))
        var made: MemoryMapMade?
        while made == nil {
            switch try rig.next() {
            case .news(.mapProgress): continue
            case .news(.mapMade(let map)): made = map
            case let other: return XCTFail("\(String(describing: other))")
            }
        }
        let length = try XCTUnwrap(made).size
        /// Files without a name and as long as this map.
        func open() -> Int {
            (0..<getdtablesize()).filter {
                var info = stat()
                return fstat($0, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 0 && UInt64(exactly: info.st_size) == length
            }.count
        }
        let before = open()
        XCTAssertGreaterThan(before, 0, "the tool has its map open")
        rig.say(.call(2, .handMap(1)))
        XCTAssertEqual(try rig.next(), .reply(2, .refused(.notInMap)))
        rig.say(.call(3, .handMap(inside)))
        guard case .reply(3, .handed(let handed))? = try rig.next() else { return XCTFail("no file") }
        XCTAssertEqual(handed.size, length)
        XCTAssertTrue(handed.isRight)
        XCTAssertEqual(open(), before + 1)

        // #3616: a search and a check of its list, both told by the server; a list that does not say of which program it is comes back in vain.
        func heard(until end: LabNews) throws -> [LabMessage] {
            var all: [LabMessage] = []
            while all.last != .news(end), all.count < 5, let word = try rig.next() {
                switch word {
                case .news(.pathsProgress), .news(.checkProgress): continue
                default: all.append(word)
                }
            }
            return all
        }
        let none = LabNews.pathsFound(MemoryPathsFound(count: 0, end: .done)), checked = LabNews.pathsChecked(MemoryPathsChecked(before: 0, kept: 0, missing: 0, changed: 0))
        rig.say(.call(9, .pathsStart(MemoryPathsWish(target: inside))))
        XCTAssertEqual(try heard(until: none), [.reply(9, .started), .news(none)])
        rig.say(.call(10, .checkPaths(1)))
        XCTAssertEqual(try rig.next(), .reply(10, .refused(.notInMemory)))
        rig.say(.call(11, .checkPaths(inside)))
        XCTAssertEqual(try heard(until: checked), [.reply(11, .started), .news(checked)])
        rig.say(.call(12, .handPaths))
        guard case .reply(12, .handed(let list))? = try rig.next() else { return XCTFail("no list") }
        rig.say(.call(13, .takePaths(list)))
        XCTAssertEqual(try rig.next(), .reply(13, .refused(.otherProgram)))

        // #3615: and back, as a start. The program has not changed since.
        rig.say(.call(7, .takeStart(16, address: 1, handed)))
        XCTAssertEqual(try rig.next(), .reply(7, .refused(.notInMap)))
        rig.say(.call(8, .takeStart(16, address: inside, handed)))
        XCTAssertEqual(try rig.next(), .reply(8, .startTaken(isOtherBuild: false)))
        XCTAssertTrue(rig.waitFor { open() == before + 2 }, "a clone of its own, and nothing of what came: \(open()), before \(before)")
        let held = before + 1

        // A megabyte that nobody reads, and two files behind it.
        let place = try practice.address("i32") / 0x4000 * 0x4000
        rig.say(.call(4, .readMany([LabPiece](repeating: LabPiece(address: place, count: 1000), count: 1000))))
        for number in 5...6 as ClosedRange<UInt32> { rig.say(.call(number, .handMap(inside))) }
        XCTAssertTrue(rig.waitFor { open() == held + 3 }, "\(open()), before \(before)")
        rig.close()
        XCTAssertEqual(rig.ended(), .done)
        XCTAssertTrue(rig.waitFor { open() == before }, "only this row's own is left: \(open()), before \(before)")
        XCTAssertTrue(handed.isRight)
    }

    // MARK: the sources

    /// sec-1, H2 and H6. A file more in one of these lists needs a thought and a look by the security reviewer.
    func testOnlyTheseFilesComeNearAnOpenFile() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var all: [String: String] = [:]
        for file in try FileManager.default.subpathsOfDirectory(atPath: sources.path) where [".swift", ".lua", ".js", ".m", ".c", ".h"].contains(where: file.hasSuffix) {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            all[file] = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        }
        func naming(_ word: String) throws -> [String] {
            let whole = try Regex("\\b(?:\(word))\\b").wordBoundaryKind(.simple)
            let parts = word.split(separator: "|")
            return all.filter { file in parts.contains { file.value.contains($0) } && file.value.contains(whole) }.keys.sorted()
        }
        let tool = "ProcessMemoryToolCore/", app = "ProcessMemoryToolAppSide/", stage = "ProsperAppStageCore/"
        // #3617: the door of the session, the model of the saved starts, and the tool until there is one. Who has those: the window of the paths, and its two views that draw the line of the starts (#3618).
        let starts = "ProcessMemoryCore/MemoryStarts.swift", lab = ["ProcessLabSessionStarts", "ProcessLabStarts", "ProcessLabTool"].map { "ProsperApp/ProcessLab/" + $0 + ".swift" }
        XCTAssertEqual(try naming("ProcessLabStarts|ProcessLabStartsDoor|startsDoor|startsTool"), ["ProcessLabPaths", "ProcessLabPathsView", "ProcessLabSession", "ProcessLabSessionStarts", "ProcessLabStarts", "ProcessLabStartsLine"].map { "ProsperApp/ProcessLab/" + $0 + ".swift" }, "no ctl, no agent and no script")
        XCTAssertEqual(try naming("MemoryStartsTool|MemoryStartFile|MemoryHeldFile"), [starts, app + "MemoryToolClient+Starts.swift", "ProsperApp/ProcessLab/ProcessLabSession.swift"] + lab)
        XCTAssertEqual(try naming("StageFile"), [tool + "LabHanded.swift", tool + "LabWire.swift", stage + "StageFile.swift"])
        XCTAssertEqual(try naming("LabHanded"), [app + "MemoryToolClient+Session.swift", app + "MemoryToolClient+Starts.swift"] + ["LabCalls", "LabCheck", "LabHanded", "LabPaths", "LabSizes", "LabStarts", "LabWire", "LabWork"].map { tool + $0 + ".swift" })
        // #3615: the way back, from Prosper to the next tool. Only the tool gets a number of its own for the file.
        XCTAssertEqual(try naming("takeStart"), [starts] + ["MemoryToolClient+Session", "MemoryToolClient+Starts", "MemoryToolClient"].map { app + $0 + ".swift" } + ["LabCalls", "LabServer", "LabSizes", "LabWire", "LabWork"].map { tool + $0 + ".swift" } + lab, "no window, no ctl, no agent and no script")
        // #3616: and a list of paths. A check is a question of its own (MemoryAsk), which only the door of the session asks.
        XCTAssertEqual(try naming("takePaths"), [starts, "ProcessMemoryCore/PointerHanded.swift"] + ["MemoryToolClient+Session", "MemoryToolClient+Starts", "MemoryToolClient"].map { app + $0 + ".swift" } + ["LabCalls", "LabCheck", "LabServer", "LabSizes", "LabWire", "LabWork"].map { tool + $0 + ".swift" } + lab, "no window, no ctl, no agent and no script")
        XCTAssertEqual(try naming("checkPaths"), ["MemoryTool", "SizesOnly"].map { "ProcessMemoryCore/" + $0 + ".swift" } + ["MemoryToolClient+Session", "MemoryToolClient"].map { app + $0 + ".swift" } + ["LabCalls", "LabServer", "LabSizes", "LabWire", "LabWork"].map { tool + $0 + ".swift" } + lab.prefix(1), "no window, no ctl, no agent and no script")
        XCTAssertEqual(try naming("copyForTheTool"), [tool + "LabCheck.swift", tool + "LabStarts.swift", stage + "StageFile.swift"])
        XCTAssertEqual(try naming("receiveLoad|StageLoad|StageCargo"), [app + "MemoryToolClient.swift", tool + "LabServer.swift", tool + "LabWire.swift", stage + "StageFile.swift", stage + "StagePeer.swift"])
        XCTAssertEqual(try naming("handMap|handPaths"), [starts, app + "MemoryToolClient+Starts.swift", app + "MemoryToolClient.swift"] + ["LabCalls", "LabServer", "LabSizes", "LabWire", "LabWork"].map { tool + $0 + ".swift" } + lab, "no window, no ctl, no agent and no script")
        for (file, text) in all where file.hasPrefix(tool) || file.hasPrefix(app) {
            XCTAssertFalse(text.contains("StagePipe.receive(") || text.contains("recv("), "\(file): a plain read leaves a file open")
        }

        let type = try XCTUnwrap(all[stage + "StageFile.swift"])
        XCTAssertTrue(type.contains("    private let descriptor: Int32\n"))
        for word in ["mmap", "read(", "pread", "FileHandle", "Data(", "fclonefileat", "fcopyfile", "F_GETPATH"] { XCTAssertFalse(type.contains(word), "it is never read: \(word)") }
        let body = try XCTUnwrap(type.range(of: "package enum StageCargo")).lowerBound
        XCTAssertEqual(type[..<body].matches(of: /package (?:convenience |static )?(?:func|var|let|init)\??\W*(\w*)/).map { String($0.1) }, ["copying", "copyForTheTool", "isAsTold", "send"], "it can be made, looked at and sent, and gives its number to nobody; the tool gets another one")
    }
}

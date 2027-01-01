import Darwin
import Foundation
import ProsperControl
import XCTest
import os
@testable import ProsperApp
@testable import StatsCore

private func object(_ json: ControlJSON?) -> [String: ControlJSON] { if case .object(let all)? = json { all } else { [:] } }
private func array(_ json: ControlJSON?) -> [ControlJSON] { if case .array(let all)? = json { all } else { [] } }
private func number(_ json: ControlJSON?) -> Double? { if case .number(let number)? = json { number } else { nil } }
private let secret = "made-up-secret"

private final class Noted: Sendable {
    private let all = OSAllocatedUnfairLock<[String]>(initialState: [])
    func note(_ what: String) { all.withLock { $0.append(what) } }
    var list: [String] { all.withLock { $0 } }
}

/// As top writes it. `total`: what its first line says; nil: as many as there are.
private func top(_ rows: [String], total: Int? = nil) -> String {
    (["Processes: \(total ?? rows.count) total, 2 running, 9 threads ", "2027/01/01 12:00:00", "PhysMem: 47G used (5690M wired), 368M unused.", "",
      "PID    MEM   CMPRS COMMAND         "] + rows).joined(separator: "\n") + "\n"
}

/// #3643: the text of top, and the way it is run.
final class TopMemoryReaderTests: XCTestCase {
    private typealias Numbers = TopMemory.Numbers

    func testTheFormsOfANumber() {
        for (text, wanted) in [("0B", 0), ("912B", 912), ("512K", 524_288), ("4075M", 4_272_947_200), ("87G", 93_415_538_688), ("2T", 2_199_023_255_552), ("10M+", 10_485_760), ("10M-", 10_485_760)] as [(Substring, UInt64)] {
            XCTAssertEqual(TopMemoryReader.bytes(text), wanted, "\(text)")
        }
        for text in ["", "B", "12", "+", "M+", "1.5G", "-5M", "+5M", "5m", "5MB", "5M++", "5 M", "0x5K", "N/A", "٣M", "99999999999999999999K", "18446744073709551615T"] as [Substring] {
            XCTAssertTrue(TopMemoryReader.bytes(text) == nil, "\(text)")
        }
    }

    func testTheText() {
        let rows = ["99   5888K 2832K storagekitd     ", "0      10M+  0B    kernel_task", "7  1G 2M   A name with 3 4", "8  ?   1K    odd"]
        let wanted: [Int32: Numbers] = [99: Numbers(memory: 6_029_312, compressed: 2_899_968), 0: Numbers(memory: 10_485_760, compressed: 0),
                                        7: Numbers(memory: 1_073_741_824, compressed: 2_097_152), 8: Numbers(memory: nil, compressed: 1_024)]
        XCTAssertEqual(TopMemoryReader.parse(top(rows)), wanted)
        XCTAssertTrue(TopMemoryReader.parse(top(rows, total: 5)) == nil, "one is missing")
        let whole = top(rows)
        XCTAssertTrue(TopMemoryReader.parse(String(whole.prefix(whole.count / 2))) == nil, "half of it")
        for text in ["", "\n", "Processes: x total\n", "Processes: 0 total\n", whole.replacingOccurrences(of: "CMPRS", with: "RSIZE"), String(whole.dropFirst())] {
            XCTAssertTrue(TopMemoryReader.parse(text) == nil, text)
        }
        // A program that is called "x\n99 1B 1B y" writes a line of its own.
        XCTAssertEqual(TopMemoryReader.parse(top(rows + ["99 1B 1B y"], total: 4))?[99], Numbers(memory: nil, compressed: nil), "nobody knows which line is right")
        // A name of 16 characters fills the column, so its "\r" stands right before the end of the line.
        XCTAssertEqual(TopMemoryReader.parse(top(["5 1K 0B abcdefghijklmno\r", "6 2K 0B next"])),
                       [5: Numbers(memory: 1_024, compressed: 0), 6: Numbers(memory: 2_048, compressed: 0)], "the program behind it is lost")
    }

    func testTwoCallersAndOneTop() {
        let noted = Noted(), gate = DispatchSemaphore(value: 0), clock = OSAllocatedUnfairLock(initialState: 100.0), isBroken = OSAllocatedUnfairLock(initialState: false)
        let id = ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0)
        let reader = TopMemoryReader(.init(text: {
            noted.note("top")
            gate.wait()
            return isBroken.withLock { $0 } ? nil : top(["7 1K 0B tool", "8 1K 0B new"])
        }, list: { [id] }, now: { clock.withLock { $0 } }))
        let answers = OSAllocatedUnfairLock<[TopMemory?]>(initialState: []), group = DispatchGroup()
        for _ in 0..<2 {
            DispatchQueue.global().async(group: group) {
                let answer = reader.read()
                answers.withLock { $0.append(answer) }
            }
        }
        for _ in 0..<2 { gate.signal() }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        let wanted = TopMemory([id: Numbers(memory: 1_024, compressed: 0)])
        XCTAssertEqual(answers.withLock { $0 }, [wanted, wanted], "8 was not there before top")
        XCTAssertEqual(noted.list, ["top"])
        clock.withLock { $0 = 104.9 }
        XCTAssertEqual(reader.read(), wanted)
        XCTAssertEqual(noted.list, ["top"], "4.9 s old")
        clock.withLock { $0 = 105 }
        isBroken.withLock { $0 = true }
        XCTAssertTrue(reader.read() == nil, "an old answer does not stand for one that failed")     // the second signal
        isBroken.withLock { $0 = false }
        gate.signal()
        XCTAssertEqual(reader.read(), wanted, "a failure is not kept")
        XCTAssertEqual(noted.list.count, 3)
    }

    /// Only programs of macOS that this row starts itself.
    func testTheToolIsLimited() {
        XCTAssertEqual(TopMemoryReader.output("/bin/echo", ["a"], longest: 60), "a\n")
        XCTAssertEqual(TopMemoryReader.output("/usr/bin/env", [], longest: 60), "", "no variables")
        XCTAssertTrue(TopMemoryReader.output("/usr/bin/false", [], longest: 60) == nil)
        XCTAssertTrue(TopMemoryReader.output("/usr/bin/none", [], longest: 60) == nil)
        XCTAssertTrue(TopMemoryReader.output("/bin/echo", [String(repeating: "a", count: 500)], longest: 60, most: 100) == nil, "over the limit, and ended by itself")
        let start = ContinuousClock.now
        XCTAssertTrue(TopMemoryReader.output("/usr/bin/yes", [], longest: 600, most: 100_000) == nil, "without an end")
        XCTAssertTrue(TopMemoryReader.output("/bin/sleep", ["600"], longest: 0.1) == nil, "silent")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(300))
        XCTAssertEqual(TopMemoryReader.output("/bin/echo", ["b"], longest: 60), "b\n", "nothing is stuck")
    }

    func testTheRealTop() throws {
        func own() throws -> Double { Double(try XCTUnwrap(ProcessSource.live.usage(getpid())?.memory)) }
        let before = try own(), answer = try XCTUnwrap(TopMemoryReader(.init()).read()), after = try own()
        let id = try ProcessDetailSource.record(getpid()).get().id, told = Double(try XCTUnwrap(answer.numbers[id]?.memory))
        XCTAssertTrue((min(before, after) * 0.9...max(before, after) * 1.1).contains(told), "\(told), and \(before) to \(after)")
        let first = try XCTUnwrap(answer.numbers.first { $0.key.pid == 1 }, "a program of root")
        XCTAssertGreaterThan(first.value.memory ?? 0, 0)
        XCTAssertTrue(first.value.compressed != nil)
    }
}

/// #3643: which argument is a script.
final class ProcessScriptReaderTests: XCTestCase {
    func testWhichArgument() {
        for (program, arguments, wanted) in [
            ("/usr/bin/python3", ["run.py", "--password=x"], "run.py"), ("/opt/bin/python3.12", ["-u", "-Bs", "/opt/run.py"], "/opt/run.py"), ("/opt/Python", ["--", "-odd"], "-odd"),
            ("/opt/bin/node", ["--inspect=9229", "--require", secret, "-r", secret, "a.js"], "a.js"), ("/usr/bin/ruby", ["-w", "a.rb"], "a.rb"), ("/usr/bin/perl5.34", ["a.pl"], "a.pl"),
            ("/bin/bash", ["-x", "--login", "a.sh", secret], "a.sh"), ("/bin/sh", ["a"], "a"), ("/bin/zsh", ["-f", "a"], "a"), ("/usr/bin/osascript", ["-l", "JavaScript", "a.js"], "a.js"),
            ("/opt/bin/bun", ["run", "a.ts"], "a.ts"), ("/opt/bin/bun", ["a.ts"], "a.ts"), ("/opt/bin/deno", ["run", "-A", "--allow-net=example.com", "./a"], "./a"),
        ] as [(String, [String], String)] { XCTAssertEqual(ProcessScript.argument(program, arguments), wanted, "\(program) \(arguments)") }
        for (program, arguments) in [
            ("/usr/bin/python3", []), ("/usr/bin/python3", ["-c", secret]), ("/usr/bin/python3", ["-uc", secret]), ("/usr/bin/python3", ["-m", "http.server"]), ("/usr/bin/python3", ["-W", "ignore", "a.py"]),
            ("/usr/bin/python3", ["-", "a.py"]), ("/usr/bin/python3", ["--key=\(secret)", "a.py"]), ("/usr/bin/python3", [""]), ("/opt/bin/node", ["-e", secret]), ("/opt/bin/node", ["--eval=\(secret)", "a.js"]),
            ("/opt/bin/node", ["--token", secret]), ("/opt/bin/node", ["-r"]), ("/opt/bin/node", ["-r", "a.js"]), ("/opt/bin/node", ["--"]), ("/usr/bin/perl", ["-we", secret]), ("/usr/bin/ruby", ["-e", secret]),
            ("/bin/bash", ["-c", secret]), ("/bin/bash", ["-lc", secret]), ("/bin/bash", ["-o", secret]), ("/bin/zsh", ["-ic", secret]), ("/bin/sh", ["-s", secret]), ("/usr/bin/osascript", ["-e", secret]),
            ("/opt/bin/bun", ["install"]), ("/opt/bin/bun", ["run", "build"]), ("/opt/bin/deno", ["eval", secret]), ("/opt/bin/tool", ["a.py"]), ("/opt/bin/pythonista", ["a.py"]), ("", ["a.py"]),
        ] as [(String, [String])] { XCTAssertTrue(ProcessScript.argument(program, arguments) == nil, "\(program) \(arguments)") }
    }

    func testAnInterpreterInAnApp() {
        for path in ["/Applications/Example.app/Contents/MacOS/node", "/Applications/EXAMPLE.APP/Contents/python3", "/Applications/Example.app/Contents/Frameworks/Python.framework/Versions/3/Resources/Python.app/Contents/MacOS/Python",
                     "/opt/Python.app/Contents/MacOS/Python", "/Applications/Xcode.app/Contents/MacOS/node"] { XCTAssertTrue(ProcessScript.isInAnApp(path), path) }
        for path in ["/usr/bin/python3", "/opt/app/node", "/opt/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python",
                     "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"] { XCTAssertFalse(ProcessScript.isInAnApp(path), path) }
    }

    private func rows(_ paths: [String]) -> [ProcessRow] {
        let mac = ControlMadeUpPrograms()
        for (place, path) in paths.enumerated() { mac.add(Int32(20 + place), "tool", path: path) }
        return mac.rows
    }
    private func reader(_ noted: Noted, team: String? = nil, isTeamKnown: Bool = true) -> ProcessScriptReader {
        var reader = ProcessScriptReader()
        reader.arguments = { noted.note("arguments \($0.pid)"); return .given(ProcessArguments(["python3", "a.py", secret])) }
        reader.folder = { _ in .given("/Users/example/work") }
        reader.signing = { _ in ProcessSigning(flags: 1, team: team, isTeamKnown: isTeamKnown) }
        reader.isFile = { noted.note($0); return $0 == "/Users/example/work/a.py" }
        reader.protectedTeams = ["EXAMPLE123"]
        reader.patience = 60
        return reader
    }

    func testAProtectedProgramIsNotAsked() {
        let noted = Noted(), two = rows(["/opt/bin/python3", "/Applications/Example.app/Contents/MacOS/python3"])
        XCTAssertEqual(reader(noted, team: "EXAMPLE123").names(two).names, [:])
        XCTAssertEqual(reader(noted, isTeamKnown: false).names(two).names, [:])
        XCTAssertEqual(noted.list, [], "neither its arguments nor a file")
        XCTAssertEqual(reader(noted, team: "OTHER12345").names(two).names, [two[0].id: "a.py"])
        XCTAssertEqual(noted.list, ["arguments 20", "/Users/example/work/a.py"])
        XCTAssertTrue(ControlProcesses.Reader.protectedTeams.count > 10 && !ControlProcesses.Reader.protectedTeams.contains("Q6L2SF6YDW"), "makers of agents are none")
    }

    func testOnlyAFileThatIsThere() {
        let noted = Noted(), one = rows(["/opt/bin/python3"])
        var reader = reader(noted)
        reader.isFile = { _ in false }
        XCTAssertEqual(reader.names(one).names, [:])
        reader = self.reader(noted)
        reader.folder = { _ in .not(.refused) }
        XCTAssertEqual(reader.names(one).names, [:], "nobody knows where it is")
        reader.arguments = { _ in .given(ProcessArguments(["python3", "a.py"], isCut: true)) }
        reader.folder = { _ in .given("/Users/example/work") }
        XCTAssertEqual(reader.names(one).names, [:], "cut")
    }

    func testADiskThatDoesNotAnswer() {
        let noted = Noted(), one = rows(["/opt/bin/python3"]), gate = DispatchSemaphore(value: 0)
        var reader = reader(noted)
        reader.patience = 0.05
        reader.isFile = { _ in noted.note("disk"); gate.wait(); gate.signal(); return true }
        XCTAssertFalse(reader.names(one).isWhole)
        XCTAssertFalse(reader.names(one).isWhole, "one thread at most")
        reader.patience = 60
        gate.signal()
        var last = reader.names(one)
        for _ in 0..<3_000 where !last.isWhole {
            usleep(10_000)
            last = reader.names(one)
        }
        XCTAssertEqual(last.names, [one[0].id: "a.py"])
    }

    func testAFolderIsNotItsNeighbour() {
        for (folder, path, wanted) in [("/work/api", "/work/api", true), ("/work/api", "/work/api/src", true), ("/work/api", "/work/api-old", false), ("/work/api", "/work", false), ("/work/api/", "/work/api", true),
                                       ("/work/api", "/other/work/api", false), ("/", "/", true), ("/", "/work", true), ("/work/api", "/work/API", false)] {
            XCTAssertEqual(WorkFolder.contains(folder, path), wanted, "\(path) in \(folder)")
        }
    }
}

/// #3643: the command itself.
@MainActor
final class ControlProcessesMoreTests: XCTestCase {
    private typealias Saved = (isOn: @MainActor () -> Bool, names: @MainActor () -> Set<String>, reader: ControlProcesses.Reader, patience: Duration, log: @MainActor (Int, Int) -> Void, fileTime: Duration, tools: ControlProcesses.MacTools)
    private let mac = ControlMadeUpPrograms(), noted = Noted(), isOn = OSAllocatedUnfairLock(initialState: true)
    private var saved: Saved?

    override func setUp() async throws {
        saved = (ControlProcesses.isOn, ControlProcesses.knownNames, ControlProcesses.reader, ControlProcesses.patience, ControlProcesses.log, ControlProcesses.fileTime, ControlProcesses.macTools)
        let (mac, noted, isOn) = (mac, noted, isOn)
        ControlProcesses.isOn = { isOn.withLock { $0 } }
        ControlProcesses.knownNames = { [] }
        ControlProcesses.log = { _, _ in }
        (ControlProcesses.patience, ControlProcesses.fileTime) = (.seconds(60), .seconds(60))
        var reader = ControlProcesses.Reader(table: { noted.note("table"); return ProcessTable(source: mac.source) }, pause: {}, sessions: mac.sessions)
        reader.top = { noted.note("top"); return nil }
        reader.folder = { noted.note("folder \($0)"); return .at("/Users/example/work") }
        reader.workFolder = { noted.note("where \($0.pid)"); return .not(.refused) }
        ControlProcesses.reader = reader
    }

    override func tearDown() async throws {
        guard let saved else { return }
        (ControlProcesses.isOn, ControlProcesses.knownNames, ControlProcesses.reader, ControlProcesses.patience, ControlProcesses.log, ControlProcesses.fileTime, ControlProcesses.macTools) = saved
    }

    private func call(_ cmd: String = "procs.list", _ args: [String: ControlJSON] = [:]) async -> ControlReply {
        var r = ControlRegistry()
        r.sessionFolders = { [] }
        ControlRegistry.registerProcesses(&r)
        ControlRegistry.registerMacReads(&r)
        return await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args)))
    }
    private func rows(_ reply: ControlReply) -> [[String: ControlJSON]] { array(object(reply.result)["rows"]).map { object($0) } }
    private func pids(_ reply: ControlReply) -> [Int] { rows(reply).compactMap { number($0["pid"]).map { Int($0) } } }
    private func missing(_ json: ControlJSON?) -> [ControlJSON?] { array(object(json)["unknown"]).map { object($0)["what"] } }
    private func id(_ pid: Int32, start: Int = 10) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0) }

    // MARK: everyone

    func testTheMemoryOfEverybodysPrograms() async {
        mac.add(1, parent: 0, "launchd", user: 0)           // the 100 bytes are not from top, so nobody is told them
        mac.add(11, "mine", memory: 4_096)
        mac.add(12, "new", memory: 50)
        mac.add(13, start: 99, "se\u{202E}cond", user: 0)   // top told of the one that had the number before
        mac.add(14, "odd", user: 502)
        let top = TopMemory([id(1): .init(memory: 9_000, compressed: 7), id(11): .init(memory: 4_000, compressed: 1_000), id(13): .init(memory: 1 << 40, compressed: 5), id(14): TopMemory.Numbers(memory: nil, compressed: 3)])
        ControlProcesses.reader.top = { top }
        let reply = await call("procs.list", ["everyone": .bool(true)]), all = rows(reply)
        XCTAssertEqual(pids(reply), [1, 11, 12, 13, 14], "the largest first; \(reply)")
        XCTAssertEqual(all.first, ["pid": .number(1), "user": .string("root"), "name": .string("launchd"), "memoryBytes": .number(9_000), "compressedBytes": .number(7), "isOther": .bool(true)])
        XCTAssertEqual([all.dropFirst().first?["memoryBytes"], all.dropFirst().first?["compressedBytes"], all.dropFirst().first?["isOther"]], [.number(4_096), .number(1_000), nil], "the own number is the exact one")
        XCTAssertEqual(missing(all.dropFirst(2).first.map { .object($0) }), [.string("compressedBytes")])
        let second = all.dropFirst(3).first ?? [:], odd = all.last ?? [:]
        XCTAssertEqual(Set(second.keys), ["pid", "user", "name", "isOther", "unknown"], "another program with the number")
        XCTAssertEqual(second["name"], .string("second"))
        XCTAssertEqual([odd["memoryBytes"], odd["compressedBytes"]], [nil, .number(3)])
        XCTAssertEqual(missing(.object(odd)), [.string("memoryBytes")])
        XCTAssertEqual([object(reply.result)["total"], object(reply.result)["memoryBytes"]], [.number(5), .number(13_146)])
        let named = await call("procs.list", ["everyone": .bool(true), "sort": .string("name"), "name": .string("N")])
        XCTAssertEqual(pids(named), [1, 11, 12, 13])
        let usual = await call()
        XCTAssertEqual(pids(usual), [11, 12])
        XCTAssertTrue(rows(usual).allSatisfy { $0["compressedBytes"] == nil && $0["unknown"] == nil })
    }

    func testWhatDoesNotGoWithEveryone() async {
        for args in [["sort": .string("cpu")], ["sort": .string("pid")], ["sort": .string("age")], ["folder": .string("/Users/example/work")]] as [[String: ControlJSON]] {
            let reply = await call("procs.list", args.merging(["everyone": .bool(true)]) { first, _ in first })
            XCTAssertTrue(reply.error?.contains("macOS tells") == true, "\(reply)")
        }
        XCTAssertEqual(noted.list, [], "refused before anything is read")
        let none = await call("procs.list", ["everyone": .bool(true)])
        XCTAssertEqual(none, .failure(ControlProcesses.noTop, code: "busy"), "never a list with holes")
        isOn.withLock { $0 = false }
        let count = noted.list.count
        for args in [["everyone": .bool(true)], ["folder": .string("/Users/example/work")]] as [[String: ControlJSON]] {
            let off = await call("procs.list", args)
            XCTAssertEqual(off, .failure(ControlProcesses.off))
        }
        XCTAssertEqual(noted.list.count, count, "nothing is read while it is off")
    }

    func testTwoCallsAtOnceAskTopOnce() async {
        mac.add(1, parent: 0, "launchd", user: 0)
        let noted = noted, id = id(1)
        let reader = TopMemoryReader(.init(text: { noted.note("run"); usleep(50_000); return top(["1 5K 1K launchd"]) }, list: { [id] }, now: { 100 }))
        ControlProcesses.reader.top = { reader.read() }
        let first = Task { await call("procs.list", ["everyone": .bool(true)]) }
        let second = Task { await call("procs.list", ["everyone": .bool(true)]) }
        let answers = [await first.value, await second.value]
        XCTAssertEqual(answers.map { rows($0).first?["memoryBytes"] }, [.number(5_120), .number(5_120)])
        XCTAssertEqual(noted.list.filter { $0 == "run" }.count, 1)
    }

    // MARK: who works in a folder

    func testWhoWorksInAFolder() async {
        for pid in Int32(20)...24 { mac.add(pid, "tool\(pid)") }
        mac.add(25, "roots", user: 0)
        let noted = noted, places: [Int32: ProcessDetailAnswer<String>] = [20: .given("/Users/example/work"), 21: .given("/Users/example/work/src"), 22: .given("/Users/example/work-old"), 23: .not(.refused), 24: .not(.ended)]
        ControlProcesses.reader.workFolder = { noted.note("where \($0.pid)"); return places[$0.pid] ?? .not(.refused) }
        let reply = await call("procs.list", ["folder": .string("/link")])
        XCTAssertEqual(pids(reply), [20, 21], "\(reply)")
        XCTAssertEqual(missing(reply.result), [.string("rows")], "one did not say, and one has ended")
        XCTAssertFalse(String(decoding: reply.line, as: UTF8.self).contains("/Users/example/work"), "where a program works is not told")
        XCTAssertEqual(noted.list, ["folder /link", "table"] + (20...24).map { "where \($0)" }, "nobody asks where a program of root works")
        let usual = await call()
        XCTAssertEqual(pids(usual).count, 5)
        XCTAssertEqual(noted.list.count, 8, "only the list again")
        for (fault, word) in [(FileSignatureFault.missing, "no such folder"), (.notAFile, "no folder"), (.guarded, "guards"), (.refused, "cannot"), (.tooManyLinks, "links"), (.onANetwork, "network"), (.notAbsolute, "absolute")] {
            ControlProcesses.reader.folder = { _ in .not(fault) }
            let reply = await call("procs.list", ["folder": .string("/none")])
            XCTAssertTrue(reply.error?.contains(word) == true, "\(reply)")
        }
        for path in ["", "work", "~/work"] {
            let reply = await call("procs.list", ["folder": .string(path)])
            XCTAssertTrue(reply.error?.contains("absolute") == true, "\(reply)")
        }
    }

    // MARK: programs that this row starts itself

    /// Each waits for a line that never comes, and ends with its input.
    private func start(_ tool: String, _ arguments: [String], in folder: URL) throws -> Int32 {
        let child = Process(), input = Pipe(), output = Pipe()
        (child.executableURL, child.arguments, child.currentDirectoryURL) = (URL(fileURLWithPath: tool), arguments, folder)
        (child.standardInput, child.standardOutput, child.standardError) = (input, output, FileHandle.nullDevice)
        child.environment = [:]
        try child.run()
        addTeardownBlock {
            try? input.fileHandleForWriting.close()
            while child.isRunning { try? await Task.sleep(for: .milliseconds(5)) }
        }
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 1), Data("r".utf8), "\(tool) runs")
        return child.processIdentifier
    }

    func testRealPrograms() async throws {
        let home = tempDir(), work = home.appendingPathComponent("work"), old = home.appendingPathComponent("work-old"), inner = work.appendingPathComponent("src"), link = home.appendingPathComponent("link")
        for folder in [work, old, inner] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: work)
        let text = "echo ready; read line\n"
        try Data(text.utf8).write(to: work.appendingPathComponent("run me.sh"))
        try Data("$| = 1; print \"ready\"; <STDIN>;\n".utf8).write(to: old.appendingPathComponent("run.pl"))
        let script = try start("/bin/bash", ["-x", "run me.sh", "--password=\(secret)"], in: work)
        let command = try start("/bin/bash", ["-c", "echo ready; read line # \(secret)", secret], in: inner)
        let perl = try start("/usr/bin/perl", [old.path + "/run.pl", "--token", secret], in: old)
        let mine: Set<Int32> = [script, command, perl], real = try XCTUnwrap(saved?.reader)
        // As the app reads, but of these three programs alone.
        ControlProcesses.reader.table = {
            var source = ProcessSource.live
            source.list = { ProcessSource.liveList()?.filter { mine.contains($0.id.pid) } }
            return ProcessTable(source: source)
        }
        ControlProcesses.reader.sessions = ProcessSessions()
        (ControlProcesses.reader.folder, ControlProcesses.reader.workFolder, ControlProcesses.reader.scripts) = (real.folder, real.workFolder, real.scripts)
        ControlProcesses.reader.scripts.patience = 60

        let all = await call("procs.list", ["sort": .string("pid")])
        let scripts = Dictionary(rows(all).map { (number($0["pid"]).map { Int32($0) } ?? 0, $0["script"]) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(scripts, [script: .string("run me.sh"), command: nil, perl: .string("run.pl")], "\(all)")
        XCTAssertFalse(String(decoding: all.line, as: UTF8.self).contains(secret))
        for (pid, wanted) in [(script, .string("run me.sh")), (command, nil)] as [(Int32, ControlJSON?)] {
            let one = await call("procs.get", ["pid": .number(Double(pid))])
            XCTAssertEqual(object(one.result)["script"], wanted, "\(one)")
            XCTAssertEqual(missing(one.result).contains(.string("script")), wanted == nil)
            XCTAssertFalse(String(decoding: one.line, as: UTF8.self).contains(secret))
        }
        for folder in [work.path, link.path, work.path + "/", work.path + "/../link/."] {
            let reply = await call("procs.list", ["folder": .string(folder)])
            XCTAssertEqual(Set(pids(reply)), [Int(script), Int(command)], "\(folder): \(reply)")
        }
        let below = await call("procs.list", ["folder": .string(inner.path)])
        XCTAssertEqual(pids(below), [Int(command)])
        for (folder, word) in [(home.path + "/none", "no such folder"), (work.path + "/run me.sh", "no folder")] {
            let reply = await call("procs.list", ["folder": .string(folder)])
            XCTAssertTrue(reply.error?.contains(word) == true, "\(reply)")
        }
    }

    // MARK: space

    func testTheSpaceThatIsFreeNow() async throws {
        ControlProcesses.macTools.moment = {
            var now = MacMoment(), disk = DiskVolume(name: "Disk", mountPath: "/", bsdName: "disk3s1", fileSystem: "apfs", total: 500, free: 200, isInternal: true, isRemovable: false)
            now.volumes = [disk]
            for free in [140, 900] as [UInt64] {
                disk.freeNow = free
                now.volumes?.append(disk)
            }
            return now
        }
        let disks = array(object(await call("system.get").result)["disks"]).map { object($0) }
        XCTAssertEqual(disks.map { $0["freeBytes"] }, [.number(200), .number(200), .number(200)], "it means what it did")
        XCTAssertEqual(disks.map { $0["freeNowBytes"] }, [nil, .number(140), .number(500)], "not told, told, and never more than there is")
    }

    /// Others write on the same disk meanwhile.
    func testTheSpaceAsDfTellsIt() throws {
        let text = try XCTUnwrap(TopMemoryReader.output("/bin/df", ["-k", "/"], longest: 60)), now = Double(try XCTUnwrap(IOKitDiskSource.freeNow("/")))
        let words = try XCTUnwrap(text.split(separator: "\n").last).split(separator: " ")
        let told = try XCTUnwrap(words.dropFirst(3).first.flatMap { Double($0) }) * 1_024
        XCTAssertEqual(now, told, accuracy: 4e9, text)
        XCTAssertEqual(IOKitDiskSource.enumerateVolumes().first?.freeNow.map { Double($0) } ?? 0, told, accuracy: 4e9)
        XCTAssertTrue(IOKitDiskSource.freeNow("/none/of/these") == nil)
    }
}

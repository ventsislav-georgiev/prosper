import Foundation
import XCTest
@testable import StatsCore

/// #3162: reports in Tests/Fixtures/sample-reports. waits, swift and apple-sleep were written by `sample` of macOS 27.2.1 for
/// programs made for it, and shortened to a few images; waits-27.3 by that of macOS 27.3.1; made-up is made up.
private enum Reports {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/sample-reports/\(name).txt"))
    }
    static func read(_ name: String) throws -> SampleReport { try XCTUnwrap(SampleReport.read(data(name))) }
    static let english = Locale(identifier: "en_US")

    /// One thread; each step called the next.
    static func stack(_ steps: [(function: String, library: String)], number: Int = 1, samples: Int = 10) -> String {
        var text = "    \(samples) Thread_\(number)\n"
        for (depth, step) in steps.enumerated() {
            text += String(repeating: " ", count: 6 + 2 * depth) + "\(samples) \(step.function)  (in \(step.library)) + 8  [0x10]\n"
        }
        return text
    }
    static func whole(_ graph: String) -> String {
        "Analysis of sampling api (pid 7) every 1 millisecond\nPath:  /Users/example/api\nCall graph:\n" + graph + "\nBinary Images:\n"
    }
}

final class SampleReportTests: XCTestCase {
    func testHeaderAndImages() throws {
        let report = try Reports.read("waits")
        XCTAssertEqual([report.name, report.path, report.date, report.system, report.version, report.codeType, report.footprint, report.peakFootprint],
                       ["waits", "/Users/USER/*/waits", "2026-12-28 13:08:24.962 +0000", "macOS 27.2.1 (26B131)", "7", "ARM64", "2992K", "2992K"])
        XCTAssertEqual(report.pid, 90994)
        XCTAssertEqual(report.samples, 984)
        XCTAssertFalse(report.isCut)
        XCTAssertEqual(report.images.count, 16)
        XCTAssertEqual(report.images.first, .init(name: "waits", version: "0", path: "/Users/*/waits", start: 0x102230000, end: 0x1022310cf))
        XCTAssertEqual(report.images.map(\.isOfMacOS).filter { !$0 }.count, 1, "only the program itself")
    }

    func testThreadsAndTheirCalls() throws {
        let report = try Reports.read("waits")
        XCTAssertEqual(report.threads.count, 17)
        XCTAssertEqual(report.threads.filter(\.isMain).map(\.number), [894271070])
        XCTAssertEqual(report.main?.queue, .init(number: 1, name: "com.apple.main-thread", kind: .serial))
        XCTAssertEqual(report.threads.last?.queue, .init(number: 13, name: "com.apple.root.default-qos", kind: .concurrent))
        XCTAssertEqual(report.main?.calls.dropFirst().first, .init(function: "main", library: "waits", samples: 984, depth: 1, caller: 0, offsets: [460],
                                                                   addresses: [0x1022307d4], file: "waits.c", line: 39))
        // Three branches under one function: the signs + ! are only drawn.
        let syncs = try XCTUnwrap(report.threads.first { $0.number == 894271304 })
        XCTAssertEqual(syncs.calls.map(\.depth), [0, 1, 2, 3, 4, 5, 2, 3, 4, 2, 3])
        XCTAssertEqual(syncs.calls.map(\.caller), [nil, 0, 1, 2, 3, 4, 1, 6, 7, 1, 9])
        XCTAssertEqual(syncs.calls.map(\.samples), [984, 984, 778, 778, 778, 778, 175, 175, 175, 31, 31])
        XCTAssertEqual(syncs.heaviestPath, [5, 4, 3, 2, 1, 0])
        let busy = try XCTUnwrap(report.threads.first { $0.number == 894271306 }?.calls.last)
        XCTAssertEqual(busy.offsets, [20, 36])
        XCTAssertEqual(busy.addresses, [0x102230da8, 0x102230db8])
        XCTAssertTrue(busy.hasMorePlaces)
    }

    /// #3378: the same program, looked at by `sample` of macOS 27.3.1.
    func testAnotherVersionOfMacOSReadsTheSame() throws {
        let old = try Reports.read("waits"), new = try Reports.read("waits-27.3")
        XCTAssertEqual([new.name, new.date, new.system, new.version, new.codeType, new.footprint], ["waits", "2027-01-01 08:30:13.739 +0000", "macOS 27.3.1 (26C91)", "7", "ARM64", "2016K"])
        XCTAssertEqual(new.pid, 14281)
        XCTAssertEqual(new.samples, 728)
        XCTAssertFalse(new.isCut)
        XCTAssertEqual(new.images.map(\.name), old.images.map(\.name))
        XCTAssertEqual(new.images.map(\.isOfMacOS), old.images.map(\.isOfMacOS))
        XCTAssertEqual(new.threads.map { $0.queue?.name }, old.threads.map { $0.queue?.name })
        func own(_ report: SampleReport) -> [[String?]] { report.threads.map { $0.calls.filter { $0.library == "waits" }.map { "\($0.function) \($0.file ?? "?"):\($0.line ?? 0)" } } }
        XCTAssertEqual(own(new), own(old))
        // In this run `reads_the_disk` had no file to read and slept instead.
        var reasons = StuckExplanation(old).threads.map(\.reason)
        XCTAssertEqual(reasons[12], .disk)
        reasons[12] = .sleep
        XCTAssertEqual(StuckExplanation(new).threads.map(\.reason), reasons)
        XCTAssertEqual(StuckExplanation(new).sentence, StuckExplanation(old).sentence)
    }

    func testSwiftNamesAndTheNamesOfThreadAndQueue() throws {
        let report = try Reports.read("swift")
        XCTAssertEqual(report.threads.map(\.name), ["", "", "example.loader", ""])
        XCTAssertEqual(report.threads.map { $0.queue?.name }, ["com.apple.main-thread", "example.queue", nil, nil])
        let functions = report.threads.flatMap(\.calls).map(\.function)
        for name in ["Loader.waitForAnswer(_:)", "closure #2 in", "thunk for @escaping @callee_guaranteed @Sendable () -> ()", "-[NSRunLoop(NSRunLoop) runMode:beforeDate:]"] {
            XCTAssertTrue(functions.contains(name), name)
        }
    }

    func testAFunctionWithoutAName() throws {
        let call = try XCTUnwrap(Reports.read("apple-sleep").main?.calls.dropFirst().first)
        XCTAssertEqual(call, .init(function: "???", library: "sleep", samples: 812, depth: 1, caller: 0, libraryOffset: 0x740, addresses: [0x1024f4740]))
    }

    /// Made up: parts in another order, no first line, names with brackets, numbers that cannot be.
    func testAnotherOrderAndWhatCannotBeRead() throws {
        let report = try Reports.read("made-up")
        XCTAssertEqual([report.name, report.system, report.footprint, report.date], ["Example App (Renderer)", "macOS 99.0 (99A1)", "1.2G", nil])
        XCTAssertEqual(report.pid, 70)
        XCTAssertFalse(report.isCut)
        XCTAssertEqual(report.images.map(\.name), ["Example App (Renderer)", "com.example.engine", "libsystem_kernel.dylib"])
        XCTAssertEqual(report.images.map(\.version), ["2.1 (77)", "2.1 - 77", "1"])
        XCTAssertEqual(report.threads.map(\.number), [7, 8, 9])
        XCTAssertEqual(report.threads.map(\.isMain), [false, false, true])
        XCTAssertEqual(report.threads.map(\.name), ["worker: one", "", ""])
        XCTAssertEqual(report.threads.first?.queue, .init(number: 9, name: "com.example.queue (a)", kind: .serial))
        XCTAssertEqual(report.threads.dropFirst().first?.queue, .init(number: nil, name: "", kind: nil))
        XCTAssertEqual(report.threads.dropFirst().first?.calls.count, 1, "a count of 11 digits is left out, and so is what follows an unknown thread")
        let app = "Example App (Renderer)"
        XCTAssertEqual(report.threads.first?.calls, [
            .init(function: "void* std::__1::__thread_proxy<std::__1::tuple<void (*)(int)>>(void*)", library: app, samples: 100, depth: 0, offsets: [12], addresses: [0x100000010]),
            .init(function: "Example::Loop<int (int), (Kind)2>::run(char const*) const", library: app, samples: 60, depth: 1, caller: 0, offsets: [8, 4],
                  addresses: [0x100000020, 0x10000001c], file: "Loop (old).cpp", line: 12),
            .init(function: "-[EXView(Drawing) draw:in:]", library: "Engine", samples: 60, depth: 2, caller: 1, addresses: [0x200000020]),
            .init(function: "<deduplicated_symbol>", library: "Engine", samples: 60, depth: 3, caller: 2, offsets: [4], addresses: [0x200000030], file: "EXView.mm"),
            .init(function: "closure #1 (in Example) in run()", library: app, samples: 40, depth: 1, caller: 0, addresses: [0x100000040], hasMorePlaces: true),
            .init(function: "???", samples: 40, depth: 2, caller: 4, addresses: [0x7000]),
        ])
        let thread = try XCTUnwrap(StuckExplanation(report).threads.first)
        XCTAssertEqual(thread.path, [3, 2, 1, 0])
        XCTAssertEqual(thread.start, 1, "not the function that C++ itself puts there")
    }

    func testNoReport() {
        for text in ["", "\n", "Analysis of sampling waits (pid 1)", "sample cannot examine process 1 (api) because it no longer appears to be running.\n",
                     "Call graph:\n    12 apples\n", "\u{0}\u{1}\u{2}\n"] {
            XCTAssertTrue(SampleReport.read(text) == nil, text)
        }
        XCTAssertTrue(SampleReport.read(Data([0xFF, 0xFE, 0x0A, 0x80])) == nil)
        XCTAssertTrue(SampleReport.read("Analysis of sampling (pid 1)\n").map { $0.pid == nil && $0.name == nil } == true, "no name, no place for one")
        XCTAssertTrue(SampleReport.read("Analysis of sampling api (pid 1) every 1 millisecond\n")?.isCut == true)
    }

    /// What stands before the cut is read as in the whole report, and nothing else.
    private func check(cut length: Int, of all: Data, _ whole: SampleReport, line: UInt = #line) throws {
        let isBetweenLines = all[length - 1] == 10
        guard let report = SampleReport.read(all.prefix(length)) else {
            return XCTAssertFalse(all.prefix(length).contains(10), "\(length)", line: line)
        }
        let images = try XCTUnwrap(all.range(of: Data("Binary Images:\n".utf8))).upperBound
        XCTAssertEqual(report.isCut, length < images || !isBetweenLines, "\(length)", line: line)
        XCTAssertEqual(report.images, Array(whole.images.prefix(report.images.count)), "\(length)", line: line)
        XCTAssertEqual(report.threads.dropLast(), whole.threads.prefix(max(report.threads.count - 1, 0)), "\(length)", line: line)
        if let last = report.threads.last {
            let same = try XCTUnwrap(whole.threads.dropFirst(report.threads.count - 1).first)
            XCTAssertEqual(last.number, same.number, line: line)
            XCTAssertEqual(last.calls, Array(same.calls.prefix(last.calls.count)), "\(length)", line: line)
        }
        XCTAssertFalse(StuckExplanation(report).sentence.isEmpty, line: line)
    }
    func testACutReport() throws {
        let all = try Reports.data("waits"), whole = try Reports.read("waits")
        let ends = all.indices.filter { all[$0] == 10 }.map { $0 + 1 }
        for number in stride(from: 0, to: ends.count, by: 50) { try check(cut: ends[number], of: all, whole) }
        for length in stride(from: 1, to: all.count, by: 211) { try check(cut: length, of: all, whole) }
        let half = SampleReport.read(all.prefix(ends[21]))
        XCTAssertEqual(half?.threads.count, 0)
        XCTAssertEqual(half.map { StuckExplanation($0).sentence }, "It is not known what it waits for: the report does not show its main thread.")
    }

    /// Counted, not timed: every byte is looked at a fixed number of times.
    func testHostileTextsStayLinear() throws {
        let start = "Analysis of sampling api (pid 7) every 1 millisecond\nCall graph:\n    5 Thread_1\n      5 "
        let big = 10_000_000, small = 1_000_000
        func many(_ word: String, _ size: Int) -> String { String(repeating: word, count: size / word.utf8.count) }
        var deep = "Call graph:\n    5 Thread_1\n", depth = 0
        while deep.utf8.count < big, depth < 100_000 {
            depth += 1
            deep += String(repeating: " ", count: 4 + 2 * depth) + "5 f\n"
        }
        let texts: [(String, String, isCut: Bool)] = [
            ("signs, no line", "Call graph:\n    5 Thread_1\n" + many("+ ! : | ", big), true),
            ("lines of signs", "Call graph:\n    5 Thread_1\n" + many("    + ! : |\n", small) + "Binary Images:\n", false),
            ("one line", start + many("a", big), true),
            ("one long name", start + many("a", small) + "\nBinary Images:\n", false),
            ("blanks", start + "x" + many(" ", small) + "x\nBinary Images:\n", false),
            ("brackets", start + many("  (in (", small) + "\nBinary Images:\n", false),
            ("addresses", start + many("  [0x", small) + "]\nBinary Images:\n", false),
            ("places", start + "f  (in f) + " + many("1,", small) + "  [0x1," + many("0x1,", small) + "]\nBinary Images:\n", false),
            ("queues", "Call graph:\n    5 Thread_1: " + many("  DispatchQueue", small) + "\nBinary Images:\n", false),
            ("images", "Call graph:\n    5 Thread_1\nBinary Images:\n  0x1 - 0x2 " + many(") (", small) + ") <\n", false),
            ("deep", deep, true),
        ]
        for (name, text, isCut) in texts {
            var work = 0
            let bytes = Array(text.utf8), report = SampleReport.read(bytes, work: &work)
            XCTAssertEqual(report?.isCut, isCut, name)
            XCTAssertEqual(report?.threads.count, 1, name)
            XCTAssertLessThan(work, 12 * bytes.count, name)
            XCTAssertLessThanOrEqual(report?.threads.first?.calls.map(\.function.utf8.count).max() ?? 0, 1_003, name)
            if name == "deep" { XCTAssertEqual(report?.threads.first?.calls.count, 1_024, "the rest is over the limit") }
        }
    }

    func testLimits() throws {
        func read(_ text: String, _ change: (inout SampleReport.Limits) -> Void) -> SampleReport? {
            var limits = SampleReport.Limits(), work = 0
            change(&limits)
            return SampleReport.read(Array(text.utf8), limits, work: &work)
        }
        let two = Reports.whole(Reports.stack([("a", "api"), ("b", "api"), ("c", "api")]) + Reports.stack([("ééé", "api")], number: 2))
        XCTAssertEqual(read(two) { _ in }?.isCut, false)
        let one = read(two) { $0.threads = 1 }
        XCTAssertEqual(one?.threads.map(\.calls.count), [3], "the calls of the second do not go to the first")
        XCTAssertEqual(one?.isCut, true)
        let flat = read(two) { $0.depth = 2 }
        XCTAssertEqual(flat?.threads.first?.calls.map(\.function), ["a", "b"])
        XCTAssertEqual(flat?.isCut, true)
        XCTAssertEqual(read(two) { $0.name = 3 }?.threads.last?.calls.first?.function, "é…", "not in the middle of a character")
        XCTAssertEqual(read(two) { $0.lines = 5 }?.threads.first?.calls.count, 1)
        XCTAssertEqual(read(two) { $0.lines = 5 }?.isCut, true)
        XCTAssertEqual(read(two) { $0.bytes = two.utf8.count - 1 }?.isCut, true)
    }

    /// Names can be private: none may reach a log or an error.
    func testNoNameIsPrintedOrLogged() throws {
        for file in ["SampleReport", "StuckReason"] {
            let text = try String(contentsOf: Reports.root.appendingPathComponent("Sources/StatsCore/\(file).swift"), encoding: .utf8)
            XCTAssertTrue(text.contains("import Foundation"))
            for word in ["print(", "dump(", "NSLog", "os_log", "Logger", "import os", "fatalError", "precondition", "assert", "throw ", "Process()", "UserDefaults", "FileManager"] {
                XCTAssertFalse(text.contains(word), "\(file): \(word)")
            }
        }
    }

    func testSpeedOfAWholeReport() throws {
        let text = String(decoding: try Reports.data("waits"), as: UTF8.self)
        let graph = try XCTUnwrap(text.range(of: "Call graph:\n")).upperBound, end = try XCTUnwrap(text.range(of: "\nTotal number in stack")).lowerBound
        var whole = text
        while whole.utf8.count < 80_000 { whole.insert(contentsOf: text[graph..<end], at: try XCTUnwrap(whole.range(of: "\nTotal number in stack")).lowerBound) }
        let clock = ContinuousClock(), data = Data(whole.utf8)
        var threads = 0
        let time = clock.measure { threads = SampleReport.read(data).map { StuckExplanation($0).threads.count } ?? 0 }
        XCTAssertGreaterThan(threads, 17)
        print("#3162: \(data.count) bytes, \(threads) threads, read and explained in \(time)")
    }

    func testSearch() throws {
        let report = try Reports.read("swift")
        let hits = report.hits(" LÖADER ")
        XCTAssertEqual(hits.map(\.thread), [2, 2])
        XCTAssertEqual(hits.first, .init(thread: 2), "the thread's own name")
        let call = try XCTUnwrap(hits.last?.call), row = try XCTUnwrap(hits.last?.row)
        XCTAssertEqual(report.threads.last { $0.name != "" }?.calls.dropFirst(call).first?.function, "Loader.waitForAnswer(_:)")
        XCTAssertEqual(report.threads.last { $0.name != "" }?.heaviestPath.dropFirst(row).first, call)
        XCTAssertEqual(report.hits(" \n"), [])
        XCTAssertEqual(report.hits("nothing has this"), [])
        XCTAssertEqual(report.hits("coreFOUNDATION").map(\.thread), [0, 0, 0], "a library")
        let other = try Reports.read("waits").hits("fcntl")
        XCTAssertEqual(other.map(\.call), [7, 8])
        XCTAssertEqual(other.map(\.row), [nil, nil], "not on the heaviest path")
    }
}

final class StuckReasonTests: XCTestCase {
    /// Each thread's function names the wait it is in (the program was made for this).
    func testEveryThreadOfTheReport() throws {
        let report = try Reports.read("waits"), found = StuckExplanation(report)
        let rows: [(String, [StuckReason: Int])] = [
            ("main", [.idle: 984]), ("holds_the_lock", [.sleep: 984]), ("waits_for_mutex", [.lock: 984]), ("waits_for_unfair_lock", [.lock: 984]),
            ("waits_for_condition", [.signal: 984]), ("waits_for_semaphore", [.signal: 984]), ("waits_for_network_read", [.connection: 984]),
            ("waits_for_pipe", [.fileOrPipe: 984]), ("waits_in_poll", [.fileOrPipe: 984]),
            ("waits_in_select", [.fileOrPipe: 984]), ("waits_in_kevent", [.idle: 984]), ("waits_for_child", [.programEnd: 984]),
            ("reads_the_disk", [.disk: 984]), ("syncs_the_disk", [.sleep: 778, .disk: 175, .fileOrPipe: 31]), ("sleeps", [.sleep: 984]),
            ("is_busy", [.busy: 984]), ("__main_block_invoke", [.sleep: 984]),
        ]
        var seen: [String: [StuckReason: Int]] = [:]
        for (thread, found) in zip(report.threads, found.threads) {
            let start = try XCTUnwrap(found.start)
            seen[thread.calls[start].function] = Dictionary(uniqueKeysWithValues: found.shares.map { ($0.reason, $0.samples) })
            XCTAssertEqual(found.place.map { thread.calls[$0].function }, thread.calls[start].function)
            XCTAssertEqual(found.shares.map(\.samples), found.shares.map(\.samples).sorted(by: >))
        }
        for (function, shares) in rows { XCTAssertEqual(seen[function], shares, function) }
        // waits_for_accept is not in the report: its connection came. The call stands in the made-up stacks below.
        XCTAssertEqual(seen.count, rows.count)
        XCTAssertEqual(report.threads.count, rows.count)
    }

    func testTheProgram() throws {
        let report = try Reports.read("waits")
        XCTAssertEqual(StuckExplanation(report, state: .sleeping, locale: Reports.english).sentence,
                       "It is not stuck: it waits for something to do. But one of its other threads is busy, and 2 of its other threads wait for a lock.")
        XCTAssertEqual(StuckExplanation(report, state: .stopped).sentence, "It is paused: it does nothing until it is resumed.")
        let sleep = StuckExplanation(try Reports.read("apple-sleep"))
        XCTAssertEqual(sleep.sentence, "It sleeps until a set time has passed.")
        XCTAssertTrue(sleep.place == nil, "macOS has no name for it")
        XCTAssertEqual(sleep.threads.first?.start, 1)
    }

    func testTheSwiftProgram() throws {
        let report = try Reports.read("swift"), found = StuckExplanation(report)
        XCTAssertEqual(found.threads.map(\.reason), [.idle, .sleep, .signal, .lock])
        func names(_ place: KeyPath<StuckExplanation.Thread, Int?>) -> [String?] {
            zip(report.threads, found.threads).map { thread, found in found[keyPath: place].map { thread.calls[$0].function } }
        }
        XCTAssertEqual(names(\.start), ["main", "closure #3 in", "closure #2 in", "closure #4 in"])
        XCTAssertEqual(names(\.place), ["main", "closure #3 in", "Loader.waitForAnswer(_:)", "closure #4 in"])
        XCTAssertEqual(found.sentence, "It is not stuck: it waits for something to do. But one of its other threads waits for a lock.")
    }

    /// Made-up stacks, for the calls that no captured report has.
    func testReasonsByTheLastCallsAndWhoCalledThem() throws {
        let kernel = "libsystem_kernel.dylib", pthread = "libsystem_pthread.dylib", dispatch = "libdispatch.dylib", core = "CoreFoundation"
        let rows: [([(String, String)], StuckReason)] = [
            ([("work", "api")], .busy), ([("read", "api")], .busy), ([("memmove", "libsystem_platform.dylib")], .busy),
            ([("work", "api"), ("__psynch_rw_wrlock", kernel)], .lock),
            ([("_pthread_join", pthread), ("__ulock_wait", kernel)], .signal), ([("work", "api"), ("__ulock_wait", kernel)], .unknown),
            ([("_dispatch_group_wait_slow", dispatch), ("_dispatch_wait_on_address", dispatch), ("__ulock_wait", kernel)], .signal),
            ([("_dispatch_sync_f_slow", dispatch), ("_dispatch_thread_event_wait_slow", dispatch), ("semaphore_wait_trap", kernel)], .lock),
            ([("_dispatch_sync_f_slow", dispatch), ("_dispatch_client_callout", dispatch), ("work", "api"), ("semaphore_wait_trap", kernel)], .signal),
            ([("accept", kernel)], .connection), ([("sendto", kernel)], .connection), ([("__connect", kernel)], .connection), ([("__recvfrom_nocancel", kernel)], .connection),
            ([("open", kernel), ("__open_nocancel", kernel)], .disk), ([("fsync", kernel)], .disk), ([("stat$INODE64", kernel)], .disk), ([("__pwrite", kernel)], .disk),
            ([("read$NOCANCEL", kernel)], .fileOrPipe), ([("write", kernel)], .fileOrPipe),
            ([("xpc_connection_send_message_with_reply_sync", "libxpc.dylib"), ("_dispatch_mach_send_and_wait_for_reply", dispatch), ("mach_msg", kernel), ("mach_msg2_trap", kernel)], .answer),
            ([("work", "api"), ("SomeCall", "AppKit"), ("mach_msg", kernel), ("mach_msg2_trap", kernel)], .answer),
            ([("work", "api"), ("mach_msg", kernel), ("mach_msg2_trap", kernel)], .unknown),
            ([("__CFRunLoopRun", core), ("mach_msg2_trap", kernel)], .answer),
            ([("__CFRunLoopRun", core), ("__CFRunLoopServiceMachPort", core), ("mach_msg_trap", kernel)], .idle),
            ([("start_wqthread", pthread), ("__workq_kernreturn", kernel)], .idle),
            ([("_dispatch_sig_thread", dispatch), ("__sigsuspend_nocancel", kernel)], .idle), ([("pause", "libsystem_c.dylib"), ("__sigsuspend", kernel)], .unknown),
            ([("kevent_qos", kernel)], .idle), ([("a_call_nobody_knows", kernel)], .unknown),
        ]
        for (steps, reason) in rows {
            let report = try XCTUnwrap(SampleReport.read(Reports.whole(Reports.stack(steps.map { ($0.0, $0.1) }))))
            XCTAssertEqual(StuckExplanation(report).threads.map(\.reason), [reason], steps.map(\.0).joined(separator: " > "))
        }
    }

    /// #3103: the stack of a real program whose main thread waits for a child.
    func testARunLoopInsideAWaitingFunctionIsNotIdle() throws {
        let kernel = "libsystem_kernel.dylib", core = "CoreFoundation"
        let loop = [("_CFRunLoopRunSpecificWithOptions", core), ("__CFRunLoopRun", core), ("__CFRunLoopServiceMachPort", core), ("mach_msg", kernel), ("mach_msg2_trap", kernel)]
        func found(_ steps: [(String, String)]) throws -> StuckExplanation {
            let graph: String = Reports.stack(steps.map { ($0.0, $0.1) }).replacingOccurrences(of: "Thread_1\n", with: "Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)\n")
            return StuckExplanation(try XCTUnwrap(SampleReport.read(Reports.whole(graph))))
        }
        let child = try found([("main", "api"), ("-[NSConcreteTask waitUntilExit]", "Foundation")] + loop)
        XCTAssertEqual(child.sentence, "It waits for another program to end.")
        XCTAssertEqual(child.place?.function, "main")
        XCTAssertEqual(try found([("main", "api"), ("+[NSURLConnection sendSynchronousRequest:returningResponse:error:]", "CFNetwork")] + loop).threads.first?.reason, .connection)
        XCTAssertEqual(try found([("main", "api"), ("CFMessagePortSendRequest", core)] + loop).threads.first?.reason, .answer)
        XCTAssertTrue(try found([("main", "api"), ("-[NSApplication run]", "AppKit")] + loop).sentence.hasPrefix("It is not stuck"))
        XCTAssertTrue(try found([("main", "api"), ("-[MyTask waitUntilExit]", "api")] + loop).sentence.hasPrefix("It is not stuck"), "a function of its own only has the name")
        XCTAssertEqual(try found([("main", "api"), ("-[NSConcreteTask waitUntilExit]", "Foundation"), ("__CFRunLoopRun", core), ("work", "api"), ("fsync", kernel)]).threads.first?.reason, .disk,
                       "what it does meanwhile is what it does")
    }

    /// #3103: the name of the program was split off its path again for each call.
    func testALongPathCostsNothingForEachCall() {
        func time(_ path: String) -> Double {
            var calls = [SampleReport.Call(function: "main", library: "api", samples: 1, depth: 0)]
            for _ in 0..<40_000 { calls.append(SampleReport.Call(function: "work", library: "api", samples: 1, depth: 1, caller: 0)) }
            let report = SampleReport(path: path, threads: [SampleReport.Thread(number: 1, samples: 40_000, isMain: true, calls: calls)])
            return (0..<3).map { _ in
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                XCTAssertEqual(StuckExplanation(report).threads.first?.reason, .busy)
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
            }.min() ?? 0
        }
        let short = time("/api"), long = time("/" + String(repeating: "a/", count: 480) + "api")
        print("#3103: 40,000 calls explained in \(short) s, with a path of 964 bytes in \(long) s")
        XCTAssertLessThan(long, short * 1.5 + 0.05)
    }

    private func report(_ main: [(String, Int)], others: [String] = []) -> SampleReport {
        func thread(_ number: UInt64, _ ends: [(String, Int)]) -> SampleReport.Thread {
            let all = ends.reduce(0) { $0 + $1.1 }
            var calls = [SampleReport.Call(function: "main", library: "api", samples: all, depth: 0)]
            for (name, samples) in ends {
                calls.append(SampleReport.Call(function: name, library: name == "work" ? "api" : "libsystem_kernel.dylib", samples: samples, depth: 1, caller: 0))
            }
            return SampleReport.Thread(number: number, samples: all, isMain: number == 0, calls: calls)
        }
        return SampleReport(name: "api", threads: [thread(0, main)] + others.enumerated().map { thread(UInt64($0.offset + 1), [($0.element, 10)]) })
    }

    func testSeveralReasonsAndNumbers() {
        func sentence(_ main: [(String, Int)], _ others: [String] = [], _ locale: String = "en_US") -> String {
            StuckExplanation(report(main, others: others), locale: Locale(identifier: locale)).sentence
        }
        XCTAssertEqual(sentence([("pread", 70), ("work", 30)]), "It waits for a disk.")
        XCTAssertEqual(sentence([("pread", 69), ("work", 31)]), "Mostly it waits for a disk.")
        XCTAssertEqual(sentence([("work", 35), ("pread", 40), ("recvfrom", 25)]), "Most often it waits for a disk.", "less than half is not mostly")
        XCTAssertEqual(sentence([("nobody_knows", 10)]), "It is not known what it waits for: the report does not show it.")
        XCTAssertEqual(sentence([("kevent", 60), ("work", 40)]), "It is not stuck: mostly it waits for something to do.")
        XCTAssertEqual(sentence([("kevent", 10)], ["pread", "kevent"]), "It is not stuck: it waits for something to do.")
        XCTAssertEqual(sentence([("work", 10)], ["work"]), "It is busy with work of its own.")
        XCTAssertEqual(sentence([("kevent", 10)], Array(repeating: "work", count: 1_234), "de_DE"),
                       "It is not stuck: it waits for something to do. But 1.234 of its other threads are busy.")
        XCTAssertEqual(StuckExplanation(SampleReport()).sentence, "It is not known what it waits for: the report does not show its main thread.")
    }

    /// Plain words: no function, no sign of code, one full stop at the end.
    func testWordsHoldNoNames() {
        XCTAssertEqual(Set(StuckReason.allCases.map(\.phrase)).count, StuckReason.allCases.count)
        for reason in StuckReason.allCases {
            for text in [reason.phrase, reason.title] {
                XCTAssertTrue(text.allSatisfy { $0.isLetter || " ,:".contains($0) }, text)
                for word in ["mutex", "semaphore", "thread_", "kernel", "syscall", "mach"] { XCTAssertFalse(text.split(separator: " ").contains { $0 == word }, text) }
            }
        }
        // It works for a share of its samples: the path does not go on into the small rest.
        let half = report([("work", 1)]).threads.first.map { thread in
            var thread = thread
            thread.samples = 100
            thread.calls[0].samples = 100
            return thread.heaviestPath
        }
        XCTAssertEqual(half, [0])
    }

    func testTextToCopy() throws {
        let report = try Reports.read("waits")
        let lines = StuckExplanation(report, locale: Reports.english).text(report, locale: Reports.english).components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "It is not stuck: it waits for something to do. But one of its other threads is busy, and 2 of its other threads wait for a lock.")
        XCTAssertEqual(lines.dropFirst().first, "In its function: main")
        for line in ["Thread 894271070, main thread, com.apple.main-thread", "Has nothing to do (100%)", "Sleeps (79%), Waits for a disk (18%), Waits to read or write a file, a pipe or a connection (3%)",
                     "0  pread  libsystem_kernel.dylib + 8  0x198601648", "9  start  dyld + 6652  0x198570d7c", "1  reads_the_disk  waits + 144  0x102230cc0  waits.c:30"] {
            XCTAssertTrue(lines.contains(line), line)
        }
        XCTAssertFalse(lines.contains("The report is not complete."))
        let sleep = try Reports.read("apple-sleep")
        XCTAssertTrue(StuckExplanation(sleep).text(sleep).contains("\n2  ???  sleep + 0x740  0x1024f4740\n"))
    }
}

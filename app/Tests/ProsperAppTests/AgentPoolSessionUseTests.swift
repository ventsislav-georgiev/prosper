import Darwin
import Foundation
import os
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool
import ProsperDCH

// #2904: the use per session behind the agents map (AgentPoolSessionUse) and the map's plain values
// (AgentPoolRuntime+Map). Day files are literal rows under each row's own tempDir(), with fake sessions; the runtime rows
// build their own pool there with memory secrets, and bind and dial nothing. Of the five life cycle rows, "foreign
// signer" does not apply: nothing here loads or starts code.

private let suNow = 1_800_000_000.0   // 2027-01-15 08:00:00 UTC
private let suToday = "usage-2027-01-15.jsonl"
private let suYesterday = "usage-2027-01-14.jsonl"

private func suLine(_ sess: String?, t: Double = suNow - 600, agent: String = "", model: String = "claude-opus-5", harness: String? = "claude",
                    qc: Bool = false, input: Int = 0, output: Int? = 1000, cacheRead: Int = 0) -> String {
    var s = #"{"v":1,"t":\#(t),"acct":"acct-a","model":"\#(model)""#
    if let sess { s += #","sess":"\#(sess)","agent":"\#(agent)""# }
    s += #","path":"messages","st":200,"ms":10,"done":true,"qc":\#(qc),"att":1,"thr":0,"mv":false,"routed":"pin""#
    if let harness { s += #","harness":"\#(harness)""# }
    if let output { s += #","in":\#(input),"out":\#(output),"cr":\#(cacheRead),"cw5":0,"cw1":0"# }
    return s + "}\n"
}

/// Counts the pieces read, says whether one was read on the main thread, and runs `act` before piece `at`.
private final class SuProbe: Sendable {
    private struct State { var count = 0; var onMain = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let at: Int
    private let act: @Sendable () -> Void
    init(at: Int = 0, act: @escaping @Sendable () -> Void = {}) { self.at = at; self.act = act }
    var count: Int { state.withLock { $0.count } }
    var onMain: Bool { state.withLock { $0.onMain } }
    @Sendable func hit() {
        let main = pthread_main_np() != 0
        let n = state.withLock { s -> Int in s.count += 1; s.onMain = s.onMain || main; return s.count }
        if n == at { act() }
    }
}

/// Holds the reader for a probe that lets go of it or closes it.
private final class SuBox: Sendable {
    let use = OSAllocatedUnfairLock<AgentPoolSessionUse?>(initialState: nil)
}

/// SplitMix64: the same rows on every run.
private struct SuSeed: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class AgentPoolSessionUseTests: XCTestCase {
    private func folder(_ files: [String: String] = [:]) throws -> URL {
        let d = tempDir().appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        for (name, text) in files { try Data(text.utf8).write(to: d.appendingPathComponent(name)) }
        return d
    }

    private func add(_ text: String, to file: URL) throws {
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let h = try FileHandle(forWritingTo: file)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: Data(text.utf8))
    }

    /// The same bytes in the same file (not another one under its name).
    private func rewrite(_ text: String, in file: URL) throws {
        let h = try FileHandle(forWritingTo: file)
        defer { try? h.close() }
        try h.truncate(atOffset: 0)
        try h.write(contentsOf: Data(text.utf8))
    }

    /// One read with the reader held until its answer is there (letting go of it is a close).
    private func ask(_ use: AgentPoolSessionUse, _ now: Double) async -> AgentPoolSessionUseReading? {
        let got = await use.read(now: now).value
        return withExtendedLifetime(use) { got }
    }

    private func whole(_ dir: URL, now: Double = suNow) async -> AgentPoolSessionUseReading? {
        await ask(AgentPoolSessionUse(directory: dir), now)
    }

    // MARK: Life cycle

    func testClosingDuringTheFirstReadStopsItAndDropsEverything() async throws {
        let dir = try folder([suToday: String(repeating: suLine("s-1"), count: 2000)])   // over five pieces
        let box = SuBox()
        let probe = SuProbe(at: 2) { box.use.withLock { $0 }?.close() }
        let use = AgentPoolSessionUse(directory: dir, onChunk: probe.hit)
        box.use.withLock { $0 = use }
        weak let core = use.core
        XCTAssertTrue(core != nil)
        let got = await ask(use, suNow)
        XCTAssertTrue(got == nil, "a stopped read has no answer")
        XCTAssertEqual(probe.count, 2, "nothing is read after the close")
        try await gone { core == nil }
        let later = await ask(use, suNow)
        XCTAssertTrue(later == nil, "closed is for good")
        XCTAssertEqual(probe.count, 2)
    }

    func testLettingGoOfTheOwnerStopsTheRead() async throws {
        let dir = try folder([suToday: String(repeating: suLine("s-1"), count: 2000)])
        let box = SuBox()
        let probe = SuProbe(at: 2) {
            let last = box.use.withLock { held -> AgentPoolSessionUse? in defer { held = nil }; return held }
            _ = last
        }
        let ready = DispatchSemaphore(value: 0)
        let task = start(dir, box, probe, ready)
        ready.signal()   // only now: the box holds the one reference left
        let got = await task.value
        XCTAssertTrue(got == nil)
        XCTAssertEqual(probe.count, 2, "the running task does not keep the reader alive")
    }

    /// The box holds the only reference when this returns; the read waits for `ready`.
    private func start(_ dir: URL, _ box: SuBox, _ probe: SuProbe, _ ready: DispatchSemaphore) -> Task<AgentPoolSessionUseReading?, Never> {
        let hit = probe.hit
        let use = AgentPoolSessionUse(directory: dir) {
            if probe.count == 0 { _ = ready.wait(timeout: .now() + 10) }
            hit()
        }
        box.use.withLock { $0 = use }
        return use.read(now: suNow)
    }

    private func gone(_ check: () -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while !check(), Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(check(), "what was held is let go")
    }

    func testAFileThatGoesAwayDuringTheReadIsReadToItsEndAndThenGone() async throws {
        let dir = try folder([suToday: String(repeating: suLine("s-1"), count: 2000) + suLine("s-2")])
        let file = dir.appendingPathComponent(suToday)
        let probe = SuProbe(at: 2) { try? FileManager.default.removeItem(at: file) }
        let use = AgentPoolSessionUse(directory: dir, onChunk: probe.hit)
        let first = await ask(use, suNow)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(first?.seen, ["s-1", "s-2"], "the open file is read to its end")
        let second = await ask(use, suNow + 10)
        XCTAssertEqual(second, AgentPoolSessionUseReading(at: suNow + 10), "no file, no rows; not a failed read")
    }

    func testAFailedReadKeepsTheLastAnswerAndSaysItIsOld() async throws {
        let dir = try folder([suYesterday: suLine("s-1", t: suNow - 40_000), suToday: suLine("s-2")])
        let file = dir.appendingPathComponent(suToday), aside = dir.appendingPathComponent("aside")
        let use = AgentPoolSessionUse(directory: dir)
        let good = await ask(use, suNow)
        XCTAssertEqual(good?.isOld, false)
        XCTAssertEqual(good?.use, ["s-1": 0.5, "s-2": 0.5])
        try FileManager.default.moveItem(at: file, to: aside)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try add(suLine("s-1"), to: dir.appendingPathComponent(suYesterday))
        var kept = good
        kept?.isOld = true
        let bad = await ask(use, suNow + 10)
        XCTAssertEqual(bad, kept, "the whole last answer, with its own time")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: aside)
        let link = await ask(use, suNow + 20)
        XCTAssertEqual(link, kept, "a link is not followed")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: aside, to: file)
        let again = await ask(use, suNow + 30)
        let fresh = await whole(dir, now: suNow + 30)
        XCTAssertEqual(again, fresh, "it works again, with the row added meanwhile")
        XCTAssertEqual(again?.isOld, false)
    }

    func testAFirstReadThatFailsHasNoAnswer() async throws {
        let dir = try folder()
        let file = dir.appendingPathComponent(suToday)
        try Data().write(to: file)
        let h = try FileHandle(forWritingTo: file)
        try h.truncate(atOffset: UInt64(AgentPoolSessionUse.fileMax) + 1)   // a hole, not bytes on the disk
        try h.close()
        let probe = SuProbe()
        let got = await ask(AgentPoolSessionUse(directory: dir, onChunk: probe.hit), suNow)
        XCTAssertTrue(got == nil, "far over the writer's cap: not the pool's file")
        XCTAssertEqual(probe.count, 0)
        let time = await ask(AgentPoolSessionUse(directory: dir), .nan)
        XCTAssertTrue(time == nil)
    }

    // MARK: What counts

    func testRowsJoinBySessionWithTheirSubagentsByThePoolsWeights() async throws {
        let dir = try folder([suToday: suLine("s-1", input: 1000, output: 200) + suLine("s-1", agent: "a-1", output: 800)
            + suLine("s-2", output: 0, cacheRead: 500_000) + suLine("s-2", qc: true, output: 900_000) + suLine("s-3", output: nil)])
        let read = await whole(dir)
        let got = try XCTUnwrap(read)
        let one = try XCTUnwrap(AgentPoolCapacity.dollars(model: "claude-opus-5", usage: .init(input: 1000, output: 1000)))
        let two = try XCTUnwrap(AgentPoolCapacity.dollars(model: "claude-opus-5", usage: .init(cacheRead: 500_000)))
        XCTAssertEqual(got.use["s-1"] ?? 0, one / (one + two), accuracy: 1e-12)
        XCTAssertEqual(got.use["s-2"] ?? 0, two / (one + two), accuracy: 1e-12, "a quota check adds nothing")
        XCTAssertTrue(got.use["s-3"] == nil, "no counted reply: no use")
        XCTAssertEqual(got.seen, ["s-1", "s-2", "s-3"])
    }

    func testACodexRowNeverGivesANumber() async throws {
        let dir = try folder([suToday: suLine(nil, harness: "codex") + suLine("s-9", harness: "codex") + suLine("s-1", harness: nil)])
        let read = await whole(dir)
        let got = try XCTUnwrap(read)
        XCTAssertEqual(got.use, ["s-1": 1], "a row from before the key is Claude's")
        XCTAssertEqual(got.seen, ["s-1"])
        let asked = [AgentMapSession(id: "s-1", harness: "claude"), AgentMapSession(id: "s-9", harness: "codex", isPooled: true)]
        XCTAssertEqual(AgentMapUseSource.use(asked, reading: got, pinned: ["s-9"]), ["s-1": .share(1), "s-9": .notKnown])
    }

    // MARK: What dch counted (#3227)

    /// 0.02 on the scale of the weights, as one suLine of opus with 1,000 out is.
    private static let twenty = DchListRow.Usage(source: .claude, models: [.init(name: "claude-opus-5", output: 1000)])

    private func check(_ got: [String: AgentMapUse]?, _ want: [String: AgentMapUse], _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(got.map { Set($0.keys) }, Set(want.keys), message, line: line)
        for (id, use) in want {
            if case .share(let a)? = got?[id], case .share(let b) = use {
                XCTAssertEqual(a, b, accuracy: 1e-9, "\(message) \(id)", line: line)
            } else {
                XCTAssertEqual(got?[id], use, "\(message) \(id)", line: line)
            }
        }
    }

    func testAWeightIsOfTheTableOfItsAgent() throws {
        func weight(_ source: DchListRow.Usage.Source, _ models: [DchListRow.Usage.Model]) -> Double? {
            AgentPoolSessionUseReading.weight(DchListRow.Usage(source: source, models: models))
        }
        let mixed = DchListRow.Usage.Model(name: "claude-sonnet-5", input: 1000, output: 1000, cacheRead: 10_000, cacheWrite5m: 400, cacheWrite1h: 500)
        XCTAssertEqual(try XCTUnwrap(weight(.claude, [mixed])), 0.016, accuracy: 1e-12, "2000 + 10000 + 1000 + 1000 + 2000, by hand")
        XCTAssertEqual(try XCTUnwrap(weight(.claude, [mixed, .init(name: "claude-opus-5", output: 1000)])), 0.036, accuracy: 1e-12, "all its models")
        XCTAssertEqual(try XCTUnwrap(weight(.codex, [.init(name: "gpt-5", input: 1600, output: 200)])), 0.004, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(weight(.codex, [.init(name: "a later one", output: 1000)])), 0.01, accuracy: 1e-12, "Codex's own last row")
        XCTAssertEqual(weight(.claude, []), 0)
        XCTAssertTrue(weight(.claude, [mixed, .init(name: "claude-opus-5", output: -1)]) == nil, "a part of it is not its use")
        XCTAssertEqual(Double(DchListRow.Usage.window), AgentPoolSessionUse.window, "both sources are of one window")
        XCTAssertEqual(Double(DchListRow.Usage.maxCount), AgentPoolCapacity.maxTokens)
    }

    /// Files with a pooled session on show (0.02) and one that is not (0.18), beside sessions dch counted.
    func testPoolAndDchMakeOneSumAndNobodyCountsTwice() async throws {
        let dir = try folder([suYesterday: suLine("s-old", t: suNow - 100_000), suToday: suLine("s-pool") + suLine("s-hidden", output: 9000)])
        let read = await whole(dir)
        let got = try XCTUnwrap(read)
        let sonnet = DchListRow.Usage(source: .claude, models: [
            .init(name: "claude-sonnet-5", input: 1000, output: 1000, cacheRead: 10_000, cacheWrite5m: 400, cacheWrite1h: 500)])   // 0.016
        let codex = DchListRow.Usage(source: .codex, models: [.init(name: "gpt-5", input: 1600, output: 200)])   // 0.004
        let asked = [
            AgentMapSession(id: "s-pool", harness: "claude", usage: Self.twenty),   // both know it
            AgentMapSession(id: "s-old", harness: "claude", usage: Self.twenty),    // the pool knows it, and of no use
            AgentMapSession(id: "s-pin", harness: "claude", usage: Self.twenty),
            AgentMapSession(id: "s-told", harness: "claude", isPooled: true, usage: Self.twenty),
            AgentMapSession(id: "s-out", harness: "claude", usage: sonnet),
            AgentMapSession(id: "s-codex", harness: "codex", isPooled: true, usage: codex),
            AgentMapSession(id: "s-idle", harness: "codex", usage: .init(source: .codex, models: [])),
            AgentMapSession(id: "s-none", harness: "claude"),
        ]
        let want: [String: AgentMapUse] = [
            "s-pool": .share(0.5), "s-old": .noUseToday, "s-pin": .noUseToday, "s-told": .noUseToday, "s-out": .share(0.4),
            "s-codex": .share(0.1), "s-idle": .noUseToday, "s-none": .notKnown,
        ]
        check(AgentMapUseSource.use(asked, reading: got, pinned: ["s-pin"]), want)
        check(AgentMapUseSource.use(asked + asked.reversed(), reading: got, pinned: ["s-pin"]), want, "every id twice")
        var old = got
        old.isOld = true
        check(AgentMapUseSource.use(asked, reading: old, pinned: ["s-pin"]), want, "an old answer")
    }

    func testDchAloneAndAnIdGivenTwice() {
        let codex = AgentMapSession(id: "s-codex", harness: "codex", usage: .init(source: .codex, models: [.init(name: "gpt-5", output: 10)]))
        let empty = AgentPoolSessionUseReading(at: suNow)
        check(AgentMapUseSource.use([codex], reading: empty, pinned: []), ["s-codex": .share(1)], "no accounts")
        check(AgentMapUseSource.use([codex], reading: nil, pinned: []), ["s-codex": .share(1)], "the pool is off")
        // Off: what the pool once knew says nothing. One of two rows of a session may be without the key.
        let twice = [AgentMapSession(id: "s-1", harness: "claude", isPooled: true), AgentMapSession(id: "s-1", harness: "claude", isPooled: true, usage: Self.twenty),
                     AgentMapSession(id: "s-1", harness: "claude", usage: Self.twenty), AgentMapSession(id: "s-2", harness: "claude", usage: Self.twenty)]
        check(AgentMapUseSource.use(twice, reading: nil, pinned: ["s-1"]), ["s-1": .share(0.5), "s-2": .share(0.5)])
        XCTAssertEqual(AgentMapUseSource.use([], reading: nil, pinned: []), [:])
    }

    func testSharesAreAmongTheTilesOnShow() {
        let r = AgentPoolSessionUseReading(use: ["s-1": 0.2, "s-2": 0.3, "s-3": 0.5], at: suNow)
        XCTAssertEqual(r.shares(among: ["s-2", "s-1", "s-2", "s-4"]), ["s-1": 0.4, "s-2": 0.6])
        XCTAssertEqual(r.shares(among: ["s-4"]), [:])
        XCTAssertEqual(r.shares(among: []), [:])
    }

    // MARK: The file

    func testOnlyTheAddedBytesAreReadAndHalfALineWaits() async throws {
        let dir = try folder([suToday: String(repeating: suLine("s-1"), count: 2000)])
        let file = dir.appendingPathComponent(suToday)
        let probe = SuProbe()
        let use = AgentPoolSessionUse(directory: dir, onChunk: probe.hit)
        _ = await ask(use, suNow)
        let first = probe.count
        XCTAssertTrue(first > 5)
        _ = await ask(use, suNow)
        XCTAssertEqual(probe.count, first, "nothing added, nothing read")
        let line = suLine("s-2")
        try add(String(line.prefix(90)), to: file)
        let half = await ask(use, suNow)
        XCTAssertEqual(half?.seen, ["s-1"])
        XCTAssertEqual(half?.skipped, 0, "half a line is not a bad one")
        try add(String(line.dropFirst(90)), to: file)
        let full = await ask(use, suNow)
        XCTAssertEqual(full?.seen, ["s-1", "s-2"])
        XCTAssertEqual(probe.count, first + 2, "one small piece each")
    }

    func testACutAReplacedAndARewrittenFileAreReadWholeAgain() async throws {
        let dir = try folder([suToday: suLine("s-1") + suLine("s-2")])
        let file = dir.appendingPathComponent(suToday)
        let use = AgentPoolSessionUse(directory: dir)
        let before = await ask(use, suNow)
        XCTAssertEqual(before?.seen, ["s-1", "s-2"])
        try rewrite(suLine("s-3"), in: file)
        let cut = await ask(use, suNow)
        XCTAssertEqual(cut?.use, ["s-3": 1], "cut")
        try rewrite(suLine("s-4") + suLine("s-5") + suLine("s-6"), in: file)
        let anew = await ask(use, suNow)
        XCTAssertEqual(anew?.seen, ["s-4", "s-5", "s-6"], "written anew and longer than before")
        // Another file with the same bytes up to our place: only its identity says that it is not the one read.
        let other = dir.appendingPathComponent("other")
        try Data((suLine("s-7") + suLine("s-5") + suLine("s-6")).utf8).write(to: other)
        XCTAssertEqual(rename(other.path, file.path), 0)
        let replaced = await ask(use, suNow)
        XCTAssertEqual(replaced?.seen, ["s-5", "s-6", "s-7"], "replaced")
    }

    /// #2912 (QA on #2904): written anew in place, and longer, while it is read: no row of the old text may stay.
    func testAFileWrittenAnewDuringTheReadIsReadWholeAgain() async throws {
        let dir = try folder([suToday: String(repeating: suLine("s-old"), count: 2000)])   // over five pieces
        let file = dir.appendingPathComponent(suToday)
        let probe = SuProbe(at: 3) {
            // A row length of its own, so that no piece begins where one of the old text did.
            guard let h = try? FileHandle(forWritingTo: file) else { return XCTFail("the file is there") }
            defer { try? h.close() }
            do {
                try h.truncate(atOffset: 0)
                try h.write(contentsOf: Data(String(repeating: suLine("s-a-new-one"), count: 3000).utf8))
            } catch { XCTFail("\(error)") }
        }
        let use = AgentPoolSessionUse(directory: dir, onChunk: probe.hit)
        let during = await ask(use, suNow)
        XCTAssertTrue(during == nil, "two halves of two files are no answer")
        XCTAssertEqual(probe.count, 3, "it stops at the piece that does not follow")
        let after = await ask(use, suNow)
        XCTAssertEqual(after?.use, ["s-a-new-one": 1])
        XCTAssertEqual(after?.seen, ["s-a-new-one"])
        XCTAssertEqual(after?.isOld, false)
    }

    func testBadLinesAreSkippedAndCounted() async throws {
        let long = String(repeating: "x", count: 3 * AgentPoolSessionUse.chunkSize)
        let dir = try folder([suToday: "not json\n\n" + suLine("s-1") + long])
        let file = dir.appendingPathComponent(suToday)
        let use = AgentPoolSessionUse(directory: dir)
        let open = await ask(use, suNow)
        XCTAssertEqual(open?.use, ["s-1": 1])
        XCTAssertEqual(open?.skipped, 1)
        try add("x\n" + suLine("s-2") + "{\"v\":2}\n", to: file)
        let got = await ask(use, suNow)
        XCTAssertEqual(got?.use, ["s-1": 0.5, "s-2": 0.5], "the line after the long one counts")
        XCTAssertEqual(got?.skipped, 3)
        let fresh = await whole(dir)
        XCTAssertEqual(got, fresh)
    }

    func testMidnightAndTheMovingWindow() async throws {
        let midnight = 1_800_057_600.0   // 2027-01-16 00:00:00 UTC
        let dir = try folder([suYesterday: suLine("s-0", t: midnight - 86_400 - 5), suToday: suLine("s-1", t: midnight - 20)])
        let use = AgentPoolSessionUse(directory: dir)
        let before = await ask(use, midnight - 10)
        XCTAssertEqual(before?.use, ["s-0": 0.5, "s-1": 0.5])
        // The last rows of the old day come after midnight (the writer holds them up to 5 s).
        try add(suLine("s-2", t: midnight - 1), to: dir.appendingPathComponent(suToday))
        try add(suLine("s-3", t: midnight + 1), to: dir.appendingPathComponent("usage-2027-01-16.jsonl"))
        let after = await ask(use, midnight + 5)
        XCTAssertEqual(after?.seen, ["s-1", "s-2", "s-3"], "the day before yesterday's file is let go")
        XCTAssertEqual(after?.use.count, 3)
        let late = await ask(use, midnight + 86_390)
        XCTAssertEqual(late?.use, ["s-2": 0.5, "s-3": 0.5], "a row leaves after 24 hours with no change to the file")
        XCTAssertEqual(late?.seen, ["s-1", "s-2", "s-3"], "and its session is still known to be the pool's")
        let back = await ask(use, midnight - 10)
        XCTAssertEqual(back?.use, ["s-0": 0.5, "s-1": 0.5], "the clock set back: a let go file is read again, later rows wait")
    }

    func testAnEmptyPoolHasAnAnswerWithNothingInIt() async throws {
        let none = await whole(tempDir().appendingPathComponent("nope"))
        XCTAssertEqual(none, AgentPoolSessionUseReading(at: suNow))
        let empty = await whole(try folder([suToday: ""]))
        XCTAssertEqual(empty, AgentPoolSessionUseReading(at: suNow))
    }

    func testManySmallReadsEqualOneWholeRead() async throws {
        var seed = SuSeed(state: 2904)
        let dir = try folder()
        let use = AgentPoolSessionUse(directory: dir)
        var texts = [suYesterday: "", suToday: ""]
        for _ in 0..<600 {
            let today = Bool.random(using: &seed)
            let t = suNow - (today ? Double.random(in: -200...28_000, using: &seed) : Double.random(in: 30_000...110_000, using: &seed))
            let kind = Int.random(in: 0..<20, using: &seed)
            let line = kind == 0 ? "{\"v\":1,\n" : kind == 1 ? String(repeating: "y", count: 5000) + "\n"
                : suLine("s-\(Int.random(in: 0..<12, using: &seed))", t: t, model: Bool.random(using: &seed) ? "claude-opus-5" : "claude-haiku-4-5",
                         input: Int.random(in: 0...9000, using: &seed), output: Int.random(in: 0...9000, using: &seed))
            texts[today ? suToday : suYesterday, default: ""] += line
        }
        var steps = 0
        while texts.values.contains(where: { !$0.isEmpty }) {
            for name in [suYesterday, suToday] {
                let part = String((texts[name] ?? "").prefix(Int.random(in: 0...9000, using: &seed)))
                texts[name]?.removeFirst(part.count)
                try add(part, to: dir.appendingPathComponent(name))
            }
            let now = suNow + Double(steps)
            let small = await ask(use, now)
            let fresh = await whole(dir, now: now)
            XCTAssertEqual(small, fresh, "step \(steps)")
            steps += 1
        }
        XCTAssertTrue(steps > 10)
        // And the pool's own reader finds the same rows.
        let end = suNow + Double(steps)
        let last = await ask(use, end)
        var sums: [String: Double] = [:]
        for row in AgentPoolUsageReader.readNow(directory: dir, range: .day, now: end).rows {
            guard let id = row.sess, let k = row.tokens else { continue }
            sums[id, default: 0] += AgentPoolCapacity.dollars(model: row.model, usage: .init(input: Double(k.input), output: Double(k.output))) ?? 0
        }
        let total = sums.values.reduce(0, +)
        XCTAssertEqual(last?.use.count, sums.count)
        for (id, sum) in sums { XCTAssertEqual(last?.use[id] ?? -1, sum / total, accuracy: 1e-9, id) }
    }

    /// Budget: a full day file off main, then 100 rows more. Generous limits; the numbers are printed.
    func testBudgetOfAFullDayFileAndOfAHundredRowsMore() async throws {
        let line = suLine("s-1", input: 12_345, cacheRead: 678_901)
        let count = AgentPoolUsageRecord.dayMax / line.utf8.count - 100
        let dir = try folder([suToday: String(repeating: line, count: count)])
        let probe = SuProbe()
        let use = AgentPoolSessionUse(directory: dir, onChunk: probe.hit)
        let clock = ContinuousClock()
        let t0 = clock.now
        let first = await ask(use, suNow)
        let whole = clock.now - t0
        let pieces = probe.count
        try add(String(repeating: suLine("s-2"), count: 100), to: dir.appendingPathComponent(suToday))
        let t1 = clock.now
        let second = await ask(use, suNow)
        let added = clock.now - t1
        print("BUDGET #2904: \(count) rows, first read \(whole), 100 rows more \(added)")
        XCTAssertEqual(first?.use, ["s-1": 1])
        XCTAssertEqual(second?.seen, ["s-1", "s-2"])
        XCTAssertFalse(probe.onMain, "never on the main thread")
        XCTAssertEqual(probe.count, pieces + 1, "only the added bytes")
        XCTAssertLessThan(whole, .seconds(60))
        XCTAssertLessThan(added, .seconds(2))
    }

    // MARK: The map's values

    @MainActor private func runtime() -> AgentPoolRuntime {
        let dir = tempDir()
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        return AgentPoolRuntime(directory: dir.appendingPathComponent("ccpool"), secrets: AgentPoolMemorySecrets(), config: cfg,
                                vaultURL: dir.appendingPathComponent("old"), defaults: scratchDefaults("agents-map"), probeBase: cfg.upstream,
                                logger: AgentPoolCapturingLogger())
    }

    @MainActor private func week(_ rt: AgentPoolRuntime, _ id: String, _ used: String) {
        rt.store.recordUsage(id: id, limits: AgentPoolCore.parseLimits(["anthropic-ratelimit-unified-7d-utilization": used]).limits)
    }

    @MainActor func testTheUseOfEverySessionAskedAbout() async throws {
        let rt = runtime()
        let source = rt.mapUse()
        _ = try rt.store.addAccount(label: "alpha", token: "example-token-a", secrets: rt.secrets)
        _ = try rt.store.addAccount(label: "omega", token: "example-token-o", secrets: rt.secrets, harness: AgentPoolCodexHarness.id)
        rt.store.mutate {
            $0.pins["s-pin/a-1"] = .init(account: "alpha", seen: suNow)
            $0.pins["s-codex/"] = .init(account: "omega", seen: suNow)
        }
        let dir = rt.store.usageDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(suLine("s-old", t: suNow - 100_000).utf8).write(to: dir.appendingPathComponent(suYesterday))
        try Data((suLine("s-1", output: 3000) + suLine("s-2") + suLine("s-hidden", output: 90_000)).utf8).write(to: dir.appendingPathComponent(suToday))
        let asked = ["s-1", "s-2", "s-old", "s-pin", "s-else", "s-codex"].map { AgentMapSession(id: $0, harness: "claude") }
            + [AgentMapSession(id: "s-told", harness: "claude", isPooled: true), AgentMapSession(id: "s-x", harness: "codex", isPooled: true)]
        let read = await source.read(asked, now: suNow).value
        let got = try XCTUnwrap(read)
        XCTAssertEqual(got, AgentMapUseAnswer(use: [
            "s-1": .share(0.75), "s-2": .share(0.25), "s-old": .noUseToday, "s-pin": .noUseToday, "s-told": .noUseToday,
            "s-else": .notKnown, "s-codex": .notKnown, "s-x": .notKnown,
        ], at: suNow, isOld: false, byConversation: ["s-1", "s-2", "s-old", "s-pin", "s-told"]))
        source.close()
        let closed = await source.read(asked, now: suNow).value
        XCTAssertTrue(closed == nil)
    }

    @MainActor func testAnAccountWithoutAFreshSampleIsNotCountedAsFree() throws {
        let rt = runtime()
        XCTAssertEqual(rt.mapLevels(now: suNow), [], "an empty pool has no level")
        let a = try rt.store.addAccount(label: "alpha", token: "example-token-a", secrets: rt.secrets)
        let b = try rt.store.addAccount(label: "beta", token: "example-token-b", secrets: rt.secrets)
        _ = try rt.store.addAccount(label: "gamma", token: "example-token-c", secrets: rt.secrets)
        _ = try rt.store.addAccount(label: "omega", token: "example-token-o", secrets: rt.secrets, harness: AgentPoolCodexHarness.id)
        XCTAssertEqual(rt.mapLevels(now: suNow), [
            AgentMapLevel(harness: "claude", title: "Claude", free: nil, known: 0, accounts: 3, age: nil),
            AgentMapLevel(harness: "codex", title: "Codex", free: nil, known: 0, accounts: 1, age: nil),
        ], "no sample: not known, not free")
        week(rt, a, "0.5")
        week(rt, b, "0.75")
        let first = try XCTUnwrap(rt.store.usageSample("alpha")).at, second = try XCTUnwrap(rt.store.usageSample("beta")).at
        let now = max(first, second) + 7200
        let level = try XCTUnwrap(rt.mapLevels(now: now).first)
        XCTAssertEqual(level.free, 0.375, "the mean of the two that are known")
        XCTAssertEqual([level.known, level.accounts], [2, 3])
        XCTAssertEqual(level.age, now - min(first, second), "the oldest sample's age")
        // Alpha's week is over: what it has now is not known.
        rt.store.mutate { $0.accounts["alpha"]?.reset = ["seven_day": Int(now) - 1] }
        let after = try XCTUnwrap(rt.mapLevels(now: now).first)
        XCTAssertEqual(after.free, 0.25)
        XCTAssertEqual(after.known, 1)
        XCTAssertEqual(after.age, now - second)
    }

    @MainActor func testAnAccountBenchedForTheWeekIsKnownAndUsedUp() throws {
        let rt = runtime()
        let a = try rt.store.addAccount(label: "alpha", token: "example-token-a", secrets: rt.secrets)
        _ = try rt.store.addAccount(label: "beta", token: "example-token-b", secrets: rt.secrets)
        week(rt, a, "0.75")
        let at = try XCTUnwrap(rt.store.usageSample("alpha")).at
        let now = at + 60, later = Int(now) + 3600
        func level(_ alpha: [String: Int], _ beta: [String: Int], at time: Double) -> AgentMapLevel? {
            rt.store.mutate { $0.accounts["alpha"]?.cooldown = alpha; $0.accounts["beta"]?.cooldown = beta }
            return rt.mapLevels(now: time).first
        }
        func want(_ free: Double?, _ known: Int, _ age: Double?) -> AgentMapLevel {
            AgentMapLevel(harness: "claude", title: "Claude", free: free, known: known, accounts: 2, age: age)
        }
        XCTAssertEqual(level([:], ["seven_day": later], at: now), want(0.125, 2, now - at), "no sample: known, 0 free, no age of its own")
        XCTAssertEqual(level(["five_hour": later], ["five_hour": later], at: now), want(0.25, 1, now - at), "another bench: the sample counts")
        XCTAssertEqual(level(["seven_day": later], ["seven_day": later], at: now), want(0, 2, nil), "all benched")
        let over = Double(later)
        XCTAssertEqual(level(["seven_day": later], ["seven_day": later], at: over), want(0.25, 1, over - at), "the bench is over: the sample's rule")
        week(rt, a, "0.97")
        XCTAssertEqual(level(["seven_day": later], [:], at: now), want(0, 1, nil), "0.97 used and refused is 0 free, not 0.03")
    }

    /// #2912: an account whose token was rejected is out of routing: not free, not in the mean, but one of the accounts.
    @MainActor func testAnAccountWithARejectedTokenIsNotKnown() throws {
        let rt = runtime()
        let a = try rt.store.addAccount(label: "alpha", token: "example-token-a", secrets: rt.secrets)
        let b = try rt.store.addAccount(label: "beta", token: "example-token-b", secrets: rt.secrets)
        week(rt, a, "0.5")
        week(rt, b, "0")
        let at = try XCTUnwrap(rt.store.usageSample("alpha")).at
        let now = at + 60
        XCTAssertEqual(rt.mapLevels(now: now).first?.free, 0.75)
        rt.store.mutate { $0.accounts["beta"]?.refused = Int(now) }
        XCTAssertEqual(rt.mapLevels(now: now), [AgentMapLevel(harness: "claude", title: "Claude", free: 0.5, known: 1, accounts: 2, age: now - at)])
        // Benched for the week as well: still not known, not "used up".
        rt.store.mutate { $0.accounts["beta"]?.cooldown = ["seven_day": Int(now) + 3600] }
        XCTAssertEqual(rt.mapLevels(now: now).first?.known, 1)
        rt.store.mutate { $0.accounts["alpha"]?.refused = Int(now) }
        XCTAssertEqual(rt.mapLevels(now: now), [AgentMapLevel(harness: "claude", title: "Claude", free: nil, known: 0, accounts: 2, age: nil)])
    }

    /// #2912: the map's own reads of a pool: none while it is off, and one that works while it is on.
    @MainActor func testTheMapsPoolIsThereOnlyWhileThePoolIsOn() async throws {
        let rt = runtime()
        XCTAssertTrue(rt.mapPool() == nil, "off")
        rt.lifecycle.live = true
        let dir = rt.store.usageDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(suLine("s-1").utf8).write(to: dir.appendingPathComponent(suToday))
        let pool = try XCTUnwrap(rt.mapPool())
        XCTAssertEqual(pool.levels(suNow), [])
        let reader = pool.open()
        let got = await reader.read([AgentMapSession(id: "s-1", harness: "claude")], suNow).value
        XCTAssertEqual(got?.use, ["s-1": .share(1)])
        reader.close()
        let closed = await reader.read([AgentMapSession(id: "s-1", harness: "claude")], suNow).value
        XCTAssertTrue(closed == nil)
        rt.lifecycle.live = false
        XCTAssertTrue(rt.mapPool() == nil)
        XCTAssertTrue(AgentMapPool.current() == nil, "a test run has no pool of the app")
    }

    /// #3225: the limits at a vessel of the map: one kind of agent, and the pace from the usage files.
    @MainActor func testTheMapsPoolGivesTheLimitsOfOneKindAndThePace() async throws {
        let rt = runtime()
        rt.lifecycle.live = true
        let pool = try XCTUnwrap(rt.mapPool())
        XCTAssertTrue(pool.limits("claude", suNow) == nil, "no account")
        let a = try rt.store.addAccount(label: "alpha", token: "example-token-a", secrets: rt.secrets)
        _ = try rt.store.addAccount(label: "omega", token: "example-token-o", secrets: rt.secrets, harness: AgentPoolCodexHarness.id)
        let claude = try XCTUnwrap(pool.limits("claude", suNow)), codex = try XCTUnwrap(pool.limits("codex", suNow))
        XCTAssertEqual(claude.groups.map(\.harness), ["claude"])
        XCTAssertEqual(claude.groups.first, rt.planLimits(now: suNow).group("claude"), "as the plan usage line shows it")
        XCTAssertEqual(codex.groups.map(\.harness), ["codex"])
        XCTAssertTrue(pool.limits("shell", suNow) == nil)
        let dir = rt.store.usageDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let line = suLine("s-1").replacingOccurrences(of: #""acct":"acct-a""#, with: #""acct":"\#(a)","lim":{"seven_day":{"u":0.25,"r":1800100000}}"#)
        try Data(line.utf8).write(to: dir.appendingPathComponent(suToday))
        let pace = await pool.pace(suNow)
        XCTAssertEqual(pace, ["alpha": ["seven_day": [AgentPlanLimits.PaceSample(t: suNow - 600, u: 0.25, r: 1_800_100_000)]]])
    }
}

import Foundation
@testable import ProcessMemoryCore
@testable import ProsperApp
import ProsperShortcuts
import XCTest

/// #3561: the Process Inspector can only read, and only the person switches that on. The first layer, the tool's own list of calls, has
/// its rows in ProcessMemoryToolOnlyReadingTests.
final class ProcessMemoryReachTests: XCTestCase {
    private static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")

    /// By the path below Sources, without the lines that are comments.
    private func code(_ folder: String = "") throws -> [String: String] {
        let dir = Self.sources.appendingPathComponent(folder)
        var out: [String: String] = [:]
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) where [".swift", ".lua", ".js"].contains(where: file.hasSuffix) {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            out[file] = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        }
        return out
    }
    private func count(_ word: String, _ text: String) -> Int { text.components(separatedBy: word).count - 1 }

    // MARK: the second layer, the type

    func testTheReaderAsksFiveThingsAndNoOther() throws {
        final class Tool: MemoryTool, @unchecked Sendable {       // one thread
            var asked: [MemoryAsk] = []
            func start() {}
            func stop() {}
            func cancel(set: Int?) {}
            func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) { asked.append(question) }
        }
        let tool = Tool(), spot = MemorySpot(address: 0x1000, count: 4), wish = MemoryTextsWish(number: 3)
        let reading = try XCTUnwrap(MemoryReading(news: { _ in }, { _ in tool }))
        reading.regions(.usual, from: 2) { _ in }
        reading.values([spot]) { _ in }
        reading.findTexts(wish) { _ in }
        reading.texts(number: 3, from: 4, count: 5) { _ in }
        reading.stopTexts(keeps: true) { _ in }
        XCTAssertEqual(tool.asked, [.regions(.usual, from: 2), .values([spot]), .findTexts(wish), .texts(number: 3, from: 4, count: 5), .stopTexts(keeps: true)])
        XCTAssertTrue(MemoryReading(news: { _ in }, { _ in nil }) == nil)

        let text = try XCTUnwrap(code("ProcessMemoryCore")["MemoryReading.swift"])
        XCTAssertEqual(text.matches(of: /package (?:final )?(?:func|var|let|init|static|class|typealias)\??\W*(\w*)/).map { String($0.1) },
                       ["MemoryReading", "Answer", "news", "regions", "values", "findTexts", "stopTexts", "texts", "endAccess"], "a name more needs a thought")
        XCTAssertEqual(text.matches(of: /ask\(\.(\w+)/).map { String($0.1) }, ["regions", "values", "findTexts", "stopTexts", "texts"])
        XCTAssertTrue(text.contains("    private let tool: any MemoryTool\n"))
    }

    func testOnlyTheDoorMakesAReaderAndAsOnlyReading() throws {
        let all = try code()
        XCTAssertEqual(all.filter { $0.value.contains("MemoryReading(") }.keys.sorted(), ["ProsperApp/ProcessLab/ProcessLabTool.swift"])
        let door = try XCTUnwrap(all["ProsperApp/ProcessLab/ProcessLabTool.swift"])
        let from = try XCTUnwrap(door.range(of: "static func reader(")), to = try XCTUnwrap(door.range(of: "private func tool("))
        let reader = String(door[from.lowerBound..<to.lowerBound])
        XCTAssertEqual(reader.matches(of: /reach: \.\w+/).map { String($0.0) }, ["reach: .onlyReading"])
        XCTAssertEqual(door.matches(of: /reach: \.\w+/).map { String($0.0) }, ["reach: .lab", "reach: .onlyReading"], "control: the lab's maker says another")
        XCTAssertTrue(reader.contains("turns: ProcessLabTurns = .shared,"))
        XCTAssertTrue(reader.contains("turns: turns, owner: .inspector, taken: taken, news: news)"))
        XCTAssertEqual(all.filter { $0.value.contains("ProcessLabToolCalls.reader(") }.keys.sorted(), ["ProsperApp/ProcessWindow/ProcessMemoryDesk.swift"])
    }

    // MARK: the third, the words

    func testNoFileOfTheInspectorNamesATool() throws {
        let inspector = try code("ProsperApp/ProcessWindow"), lab = try code("ProsperApp/ProcessLab").values.joined(separator: "\n")
        XCTAssertGreaterThan(inspector.count, 50)
        for word in ["MemoryAsk", "MemoryTool", "MemoryChange", "MemoryHold", "askToChange", "ProcessLabSession", "mayType"] {
            let whole = try Regex("\\b\(word)\\b").wordBoundaryKind(.simple)
            XCTAssertEqual(inspector.filter { $0.value.contains(whole) }.keys.sorted(), [], word)
            XCTAssertTrue(lab.contains(whole), "control: \(word)")
        }
    }

    /// One call every ten minutes would keep the access for good (#3560). So no file that has the reader has a clock, and a file more that
    /// takes it from the desk comes in here by hand: only when it asks for nothing while its window is hidden or covered.
    @MainActor func testNothingAsksTheToolByAClockOrFromAHiddenWindow() async throws {
        let all = try code("ProsperApp"), clocks = #/Timer\b|TimelineView|asyncAfter|\.sleep\(|DispatchSource|CADisplayLink|ProcessLabClock|\.repeats|NSBackgroundActivityScheduler/#.wordBoundaryKind(.simple)
        let readers = all.filter { $0.value.contains(#/\bMemoryReading\b|(?:desk|memory)\??\.reading\b/#.wordBoundaryKind(.simple)) && $0.key != "ProcessLab/ProcessLabTool.swift" }
        XCTAssertEqual(readers.keys.sorted(), ["ProcessWindow/ProcessBytesModel.swift", "ProcessWindow/ProcessMemoryDesk.swift"])
        for (file, text) in readers { XCTAssertFalse(text.contains(clocks), file) }
        // #3565: who asks through the one line of questions (ProcessBytesLine) has the reader too. #3566: by its name, or taken from the windows of the bytes, however it is called there.
        let askers = all.filter { $0.value.contains(#/\bProcessBytesLine\b|\bbytes\??\.line\b|\bline\.(?:ask|askNow)\(/#.wordBoundaryKind(.simple)) }
        XCTAssertEqual(askers.keys.sorted(), ["ProcessBytesModel", "ProcessBytesWindow", "ProcessTextsFilter", "ProcessTextsModel", "ProcessTextsRows", "ProcessTextsWindow"].map { "ProcessWindow/\($0).swift" })
        for (file, text) in askers { XCTAssertFalse(text.contains(clocks), file) }
        XCTAssertTrue(try XCTUnwrap(all["ProcessLab/ProcessLabTool.swift"]).contains(clocks), "control: the door waits two seconds for the sessions, before there is a tool")
        // And the desk itself asks nothing, open and left alone.
        var tool: LabMadeUpTool?
        let desk = ProcessMemoryDesk()
        desk.use(ProcessMemoryDesk.Tools(make: { _, news, _ in
            MemoryReading(news: news) { news in
                tool = LabMadeUpTool(keepsRegions: true, news)
                return tool
            }.map { ProcessMemoryAccess(reading: $0, start: {}, stop: {}) }
        }), isOffered: true, isOn: true)
        desk.isLive = true
        XCTAssertTrue(desk.open(LabSessionRig.program(7)) == nil)
        tool?.news(.opened)
        await eventually("open") { desk.state == .open }
        desk.opened(tool ?? NSObject())
        for _ in 0..<10 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
        XCTAssertEqual(tool?.asked, [])
    }

    // MARK: the switch

    func testWhoReachesTheSwitch() throws {
        let all = try code(), window = "ProsperApp/ProcessWindow/"
        XCTAssertEqual(Set(all.filter { $0.value.contains(#/ProcessMemoryDesk|ProcessMemoryPanel|openMemory\(|memoryContents|processInspectorMemory\b/#.wordBoundaryKind(.simple)) }.keys),
                       Set(["ProcessMemoryDesk", "ProcessMemoryPanel", "ProcessBytesModel", "ProcessBytesWindow", "ProcessBytesWays", "ProcessTextsRows", "ProcessTextsWindow", "ProcessColumnChoice", "ProcessColumnChooser", "ProcessCommands", "ProcessFrame", "ProcessDetailWindow",
                            "ProcessInspectorWindow"].map { window + $0 + ".swift" }).union(["ProsperApp/Preferences.swift", "ProsperApp/ProcessLab/ProcessLabTool.swift"]))
        XCTAssertEqual(all.filter { $0.value.contains(#/(?:desk|memory)\??\.turn\(on:/#) }.keys.sorted(), [window + "ProcessMemoryPanel.swift"], "only the check box")
        XCTAssertEqual(all.filter { $0.value.contains("processInspectorMemory = $0") }.keys.sorted(), [window + "ProcessMemoryDesk.swift"])
        XCTAssertEqual(all.values.map { $0.matches(of: /Preferences\.processInspectorMemory\b/.wordBoundaryKind(.simple)).count }.reduce(0, +), 2, "read once, kept once")
    }

    @MainActor func testNoControlChannelAndNoShortcutHasIt() {
        let keys = ControlSettings.all().map(\.key)
        XCTAssertFalse(keys.isEmpty)
        XCTAssertFalse(keys.contains("processInspectorMemory"))
        XCTAssertEqual(ShortcutAction.allCases.map { "\($0)" }.filter { $0.lowercased().contains("memory") }, [])
    }

    @MainActor func testItIsOffAtFirstAndKept() {
        let key = "processInspectorMemory", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        Preferences.defaults.removeObject(forKey: key)
        XCTAssertFalse(Preferences.processInspectorMemory)
        ProcessMemoryDesk.Tools.live().keep(true)
        XCTAssertTrue(Preferences.processInspectorMemory)
        ProcessMemoryDesk.Tools.live().keep(false)
        XCTAssertFalse(Preferences.processInspectorMemory)
    }
}

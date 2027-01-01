import Foundation
import ProsperBlockCore
import ProsperControl
import XCTest

/// #3060: ProsperBlockCore, what a web block and an app block both need: its imports, its place in both manifests, and the
/// rows of its types that no web row covers.
final class BlockCoreTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testTheTargetsImportsAndNoPublicName() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/ProsperBlockCore")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertEqual(files.map(\.lastPathComponent).sorted(), ["BlockAnswers.swift", "BlockMarks.swift", "BlockReplies.swift", "BlockRuns.swift", "BlockTaking.swift", "BlockWords.swift"])
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8).replacing(#/(?m)(^|\s)\/\/[^\n]*/#, with: "")
            XCTAssertEqual(Set(ImportScan.modules(in: text)).subtracting(["ProsperControl", "ProsperEngineKernel"]), file.lastPathComponent == "BlockMarks.swift" ? ["AppKit"] : [], "\(file.lastPathComponent): #3448: only a number on a picture is text")
            XCTAssertFalse(text.contains(/\b(?:public|open)\s/.wordBoundaryKind(.simple)), "\(file.lastPathComponent) has a public name")
            // The page's text goes through here too: nothing of it may reach a log (WebBlockTargetTests has the same words).
            for word in ["logger", "Logger", "OSLog", "os_log", "NSLog", "print(", ".log.", "signpost"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent) contains \(word)")
            }
        }
    }

    func testBothManifestsDeclareItWithoutAProduct() throws {
        for path in ["Package.swift", "../Package.swift"] {
            let manifest = try String(contentsOf: Self.appDir.appendingPathComponent(path), encoding: .utf8)
            let own = try XCTUnwrap(manifest.firstMatch(of: /\.target\(\s*name: "ProsperBlockCore",\s*dependencies: \[([^\]]*)\]/), path)
            XCTAssertEqual(String(own.1), #""ProsperEngineKernel", "ProsperControl""#, path)
            let users = manifest.matches(of: /\.(?:target|executableTarget)\(\s*name: "(\w+)",\s*dependencies: \[([^\]]*)\]/)
                .filter { $0.2.contains(#""ProsperBlockCore""#) }.map { String($0.1) }
            XCTAssertEqual(users, ["ProsperWebBlock", "ProsperAppBlock"], path)
            XCTAssertFalse(manifest.contains(#".library(name: "ProsperBlockCore""#), path)
        }
    }
}

@MainActor final class BlockTakingTests: XCTestCase {
    func testWhoHasItAndWhoIsTold() {
        let taking = BlockTaking()
        var told: [String] = []
        taking.began = { told.append("began") }
        taking.changed = { [unowned taking] in told.append(taking.isOn ? "on" : "off") }
        XCTAssertTrue(taking.take())
        XCTAssertFalse(taking.take(), "they had it")
        XCTAssertEqual(told, ["on", "began"])
        XCTAssertFalse(taking.giveBack(as: 1), "an older press")
        XCTAssertTrue(taking.isOn)
        XCTAssertTrue(taking.giveBack(as: 2))
        XCTAssertFalse(taking.giveBack(as: nil), "it is free")
        taking.letGo()
        XCTAssertEqual(told, ["on", "began", "off"])
        XCTAssertTrue(taking.take())
        taking.letGo()
        XCTAssertEqual([taking.count, taking.given], [3, 1], "letting go is no giving back")
        XCTAssertEqual(told, ["on", "began", "off", "on", "began", "off"])
    }
}

@MainActor final class BlockRunsTests: XCTestCase {
    @MainActor private final class Command {}

    /// `command` runs for `time` unless it is ended.
    private func start(_ command: Command, in runs: BlockRuns<Command>, for time: Duration) async throws -> Task<String, any Error> {
        let caller = Task { try await runs.run(command) { try await Task.sleep(for: time); return "done" } }
        for _ in 0..<1000 where runs.present !== command { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(runs.present === command)
        return caller
    }

    private func isEnded(_ caller: Task<String, any Error>) async -> Bool {
        if case .failure(let error) = await caller.result { error is CancellationError } else { false }
    }

    func testTheCallersEndAndACancelEndTheWork() async throws {
        let runs = BlockRuns<Command>()
        let gone = try await start(Command(), in: runs, for: .seconds(2))
        gone.cancel()
        let isGone = await isEnded(gone)
        XCTAssertTrue(isGone)
        XCTAssertTrue(runs.present == nil)

        let cancelled = try await start(Command(), in: runs, for: .seconds(2))
        runs.cancel()
        XCTAssertTrue(runs.present == nil, "at once: the next command may begin")
        let isCancelled = await isEnded(cancelled)
        XCTAssertTrue(isCancelled)
    }

    func testTheEndOfAnOlderOneDoesNotEndTheNewOne() async throws {
        let runs = BlockRuns<Command>(), old = Command(), new = Command()
        let caller = try await start(old, in: runs, for: .milliseconds(100))
        runs.present = new
        let reply = try await caller.value
        XCTAssertEqual(reply, "done")
        XCTAssertTrue(runs.present === new)
        runs.end(new)
        XCTAssertTrue(runs.present == nil)
    }

    /// The new one has no work to cancel, and the old one's is not its.
    func testACancelMeansThePresentOneOnly() async throws {
        let runs = BlockRuns<Command>()
        let caller = try await start(Command(), in: runs, for: .milliseconds(100))
        runs.present = Command()
        runs.cancel()
        let wasEnded = await isEnded(caller)
        XCTAssertFalse(wasEnded)
    }

    func testTheCheckSaysWhyItIsOver() async {
        let runs = BlockRuns<Command>(), old = Command(), new = Command()
        runs.present = new
        XCTAssertNoThrow(try runs.check(new))
        XCTAssertThrowsError(try runs.check(old)) { XCTAssertEqual($0 as? ControlError, ControlError("the block was closed, or opened again", code: "gone")) }
        let caller = Task { try runs.check(new) }
        caller.cancel()
        guard case .failure(let error) = await caller.result else { return XCTFail("nobody waits for it") }
        XCTAssertEqual(error as? ControlError, ControlError("the caller went away", code: "gone"))
    }
}

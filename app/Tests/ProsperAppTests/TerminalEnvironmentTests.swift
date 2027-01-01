import Foundation
import XCTest
@testable import ProsperApp

/// #3548: libghostty keeps the address of the process's environment list from its first start and reads it for every
/// new controller. Without `TerminalLook.ownEnvironment` the second controller here reads freed memory (signal 11).
@MainActor final class TerminalEnvironmentTests: XCTestCase {
    func testANewTerminalAfterTheProcessSetNewNames() throws {
        _ = AgentTerminalLook.make(colours: [])
        let before = ProcessInfo.processInfo.environment
        let names = (0..<400).map { "PROSPER_MADE_UP_\($0)" }
        defer { names.forEach { unsetenv($0) } }
        // The list grows and moves; its old places are filled with numbers, as any other work would.
        var junk: [UnsafeMutableRawPointer] = []
        defer { junk.forEach { free($0) } }
        for name in names {
            setenv(name, "made up", 1)
            let size = (before.count + junk.count + 2) * 8, room = try XCTUnwrap(malloc(size))
            room.bindMemory(to: Double.self, capacity: size / 8).update(repeating: 12.1187, count: size / 8)
            junk.append(room)
        }
        _ = AgentTerminalLook.make(colours: [])
        let now = ProcessInfo.processInfo.environment
        XCTAssertEqual(now.filter { !names.contains($0.key) }.keys.sorted(), before.keys.sorted())
        XCTAssertTrue(before.allSatisfy { now[$0.key] == $0.value }, "a value changed")
        XCTAssertTrue(names.allSatisfy { getenv($0).map { String(cString: $0) } == "made up" })
    }
}

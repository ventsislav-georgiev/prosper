import Foundation
import ProsperControl
import XCTest
@testable import ProsperApp

/// #2728 (docs/prosper-as-library.md section 3 step 13): `ctl describe` is what an agent learns every command from, and
/// step 13 moves the commands' definitions out of the app phase by phase. Fixtures/ctl-describe.json is
/// `ControlRegistry.standard().describe` as it was before the first move (generated from the base tree, not typed), so a
/// move that retypes a name, a summary, an argument or `mutates` fails here. A phase that adds or changes a command
/// regenerates the fixture in its own diff and names the row.
final class ControlDescribeGoldenTests: XCTestCase {
    /// app/Tests/Fixtures (beside the claude-code fixtures), outside the test target's folder: no unhandled-file warning.
    private static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/ctl-describe.json")

    /// The fixture's encoding: sorted keys, pretty-printed, slashes as they are (a reviewable diff per changed row).
    private static func encoded(_ value: ControlJSON) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try e.encode(value) + Data("\n".utf8)
    }

    /// The whole list, byte for byte.
    @MainActor
    func testStandardDescribeMatchesTheGolden() throws {
        let golden = try Data(contentsOf: Self.fixture)
        XCTAssertTrue(golden.count > 1000, "the fixture was read")
        let now = try Self.encoded(ControlRegistry.standard().describe)
        guard now != golden else { return }
        let a = String(decoding: now, as: UTF8.self).split(separator: "\n"), b = String(decoding: golden, as: UTF8.self).split(separator: "\n")
        let first = Array(zip(a, b)).firstIndex { $0.0 != $0.1 } ?? min(a.count, b.count)
        XCTFail("describe changed at line \(first + 1): now \(a.dropFirst(first).first ?? "<end>"), golden \(b.dropFirst(first).first ?? "<end>")")
    }

    /// describe {"command"} answers one entry, the same as that command's element of the golden list.
    @MainActor
    func testDescribeOneCommandMatchesItsGoldenEntry() throws {
        let golden = try JSONDecoder().decode(ControlJSON.self, from: Data(contentsOf: Self.fixture))
        guard case .object(let o) = golden, case .array(let list)? = o["commands"] else { return XCTFail("no commands in the fixture") }
        var byName: [String: ControlJSON] = [:]
        for case .object(let e) in list { if case .string(let n)? = e["name"] { byName[n] = .object(e) } }
        XCTAssertTrue(byName.count > 50, "the fixture lists Prosper's commands")
        let r = ControlRegistry.standard()
        for name in ["describe", "sessions.say", "kits.install"] {
            let entry = try r.describe(command: name)
            XCTAssertEqual(try Self.encoded(entry), try Self.encoded(try XCTUnwrap(byName[name], name)), name)
        }
        XCTAssertThrowsError(try r.describe(command: "nope"))
    }
}

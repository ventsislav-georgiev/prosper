import SwiftUI
import XCTest
@testable import ProsperApp

/// #2367: the burn chart's series value is the row id ("s:<doc name>", #2355). VoiceOver must read each bar by the
/// session's title and its points, never by that id. Offscreen only: a never-shown window, this process's AX flags.
@MainActor
final class AgentStatsBurnChartA11yTests: XCTestCase {
    static let idA = "s:9f1c2a7e-0000-4000-8000-000000000001", idB = "s:9f1c2a7e-0000-4000-8000-000000000002"
    static let bars: [AgentStatsTable.BurnBar] = [("12-01", "api", 5, idA), ("12-02", "api-qa", 2, idB), ("12-03", "api", 3.5, idA),
                                                  ("12-03", "api-qa", 1, idB)]

    func testSpokenTextIsTheTitleAndPointsNeverTheId() {
        let b = Self.bars.first ?? ("", "", 0, "")
        XCTAssertEqual(AgentStatsBurnChart.spokenLabel(b), "api, 12-01")
        XCTAssertEqual(AgentStatsBurnChart.spokenValue(b), "5.0 points")
        for b in Self.bars { XCTAssertFalse(AgentStatsBurnChart.spokenLabel(b).contains("9f1c2a7e"), "\(b)") }
    }

    /// An AX client's walk of the hosted chart: Swift Charts serves one element per x value (run of 2026-12-03); a day
    /// with one bar reads that bar's label ("api, 12-01"), a stacked day reads its x alone ("12-03"), and the walk
    /// reaches no value text. So the row reads the single-bar days' labels, and that no element anywhere says the id.
    func testVoiceOverReadsEachBarByItsTitleNotItsId() {
        func says(_ n: AXTreeNode, _ s: String) -> Bool { !n.ignored && (n.names + [n.help]).contains { $0.contains(s) } }
        func bar(_ t: [AXTreeNode]) -> Bool { t.contains { $0.label == "api, 12-01" } }
        func leaked(_ t: [AXTreeNode]) -> Bool { t.contains { says($0, "9f1c2a7e") } }
        let tree = AXTreeSupport.tree(AgentStatsBurnChart(bars: Self.bars).frame(width: 600, height: 300),
                                      CGSize(width: 600, height: 300)) { t in bar(t) || leaked(t) }
        let dump = tree.filter { !$0.ignored }.map { "\($0.role) [\($0.label)|\($0.title)|\($0.value)|\($0.help)]" }.joined(separator: "\n")
        XCTAssertTrue(bar(tree), "no bar reads the title:\n" + dump)
        XCTAssertTrue(tree.contains { $0.label == "api-qa, 12-02" }, "second series:\n" + dump)
        XCTAssertFalse(leaked(tree), "an element speaks the row id:\n" + dump)
    }

    /// Source pin beside the walk (#1627: an unshown window's tree can come back empty on CI; and the walk reaches no
    /// value text, so this is the value's only pin): the BarMark carries the spoken label and value.
    func testBurnMarkCarriesTheSpokenLabel() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/AgentWindow/AgentStatsView.swift"), encoding: .utf8)
        let mark = try XCTUnwrap(source.range(of: "BarMark(x: .value(\"Time\""))
        let end = try XCTUnwrap(source.range(of: "\n                }\n", range: mark.upperBound..<source.endIndex))
        let chain = source[mark.upperBound..<end.lowerBound]
        XCTAssertTrue(chain.contains(".accessibilityLabel(Self.spokenLabel(b))"), String(chain))
        XCTAssertTrue(chain.contains(".accessibilityValue(Self.spokenValue(b))"), String(chain))
    }
}

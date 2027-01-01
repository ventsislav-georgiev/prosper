import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #3361: the classic look of the graphs.
@MainActor
final class ProcessGraphStyleTests: XCTestCase {
    private func usualAfter() {
        let palette = ThemeRuntime.palette
        addTeardownBlock { @MainActor in
            ThemeRuntime.palette = palette
            ProcessGraphStyle.take(.init())
        }
    }

    func testItIsTheChoiceOfTheMenuAndDrawsAnew() throws {
        usualAfter()
        let model = ProcessInspectorWindow().makeModel()        // the app's own; never started
        var kept: [ProcessFrame.Settings] = []
        model.frame.keep = { kept.append($0) }
        XCTAssertEqual(ProcessCommand.classicGraphs.look(in: model).isOn, false, "ours is the usual one")
        let before = ThemeStore.shared.generation, theirs = ProcessGraphLook(generation: 0)
        ProcessCommand.classicGraphs.run(in: model)
        XCTAssertTrue(ProcessGraphStyle.isClassic && ThemeStore.shared.generation == before + 1)
        XCTAssertEqual(kept.map(\.hasClassicGraphs), [true])
        XCTAssertEqual(ProcessCommand.classicGraphs.look(in: model).isOn, true)
        model.frame.change { $0.showsToolbar.toggle() }
        XCTAssertEqual(ThemeStore.shared.generation, before + 1, "another choice draws no graph anew")
        let classic = ProcessGraphLook(generation: 1)
        XCTAssertNotEqual(classic.background, theirs.background)
        XCTAssertEqual(classic.fill, [0.5, 0.5])
        XCTAssertNotEqual(classic.color(.cpuUser), theirs.color(.cpuUser))
        XCTAssertEqual(classic.color(.whole), theirs.color(.whole), "the original has none")
        ProcessCommand.classicGraphs.run(in: model)
        XCTAssertEqual(ProcessGraphLook(generation: 2).background, theirs.background)
        model.stop()
    }

    func testEveryClassicColourReadsOnEveryTheme() throws {
        usualAfter()
        ProcessGraphStyle.take(.init(hasClassicGraphs: true))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions")
        let themes = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("theme-") }
        var grounds = Set<NSColor>()
        for theme in themes {
            ThemeRuntime.palette = .resolve(try ThemeSpec.decode(Data(contentsOf: theme.appendingPathComponent("theme.json"))))
            let look = ProcessGraphLook(generation: 0), ground = Color(nsColor: look.background)
            grounds.insert(look.background)
            for color in ProcessGraphColor.allCases {
                for under in [ground, Neon.card, Neon.cardHi] {
                    XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(Color(nsColor: look.color(color)), under), 3, "\(theme.lastPathComponent) \(color)")
                }
            }
            XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(Color(nsColor: look.text), ground), 4.5, theme.lastPathComponent)
            XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(Color(nsColor: look.dim), ground), 3, theme.lastPathComponent)
            XCTAssertNotEqual(look.color(.cpuUser), look.color(.cpuSystem), theme.lastPathComponent)
        }
        XCTAssertEqual(grounds, [ProcessGraphStyle.color(ProcessGraphStyle.darkGround), ProcessGraphStyle.color(ProcessGraphStyle.lightGround)], "dark and light")
    }
}

import AppKit
@testable import ProsperApp
import SwiftUI
import XCTest

/// #3449: the list of the apps agents may use. The rule behind it is AppAskWindowTests' and AppAllowedTests'.
@MainActor final class AppLeavesTests: XCTestCase {
    private var answers: [AppLeaves.List] = [], reads = 0, taken: [String] = [], why: String?
    private var held: [CheckedContinuation<Void, Never>] = [], isHolding = false

    private func leaves() -> AppLeaves {
        AppLeaves(read: { [unowned self] in
            reads += 1
            let answer = answers.isEmpty ? .kept([]) : answers.removeFirst()
            if isHolding { await withCheckedContinuation { held.append($0) } }
            return answer
        }, takeBack: { [unowned self] in
            taken.append($0?.app ?? "all")
            return why
        }, end: { [unowned self] in taken.append("\($0.session) \($0.app)") }, icon: { _, _ in nil })
    }
    private let notes = AppLeaves.Kept(bundleID: "com.example.notes", maker: "MAKER00001", app: "Example Notes", since: Date(timeIntervalSince1970: 1_790_000_000))
    private func running(_ session: String, _ app: String = "Own") -> AppLeaves.Running {
        .init(session: session, appID: app, app: app, place: "/Users/example/build/\(app).app", maker: nil, sessionName: "api-qa")
    }

    func testItReadsOnlyWhileItIsShown() async {
        let leaves = leaves()
        await leaves.changed()
        XCTAssertEqual(reads, 0)
        await leaves.appeared()
        await leaves.changed()
        XCTAssertEqual(reads, 2)
        leaves.disappeared()
        await leaves.changed()
        XCTAssertEqual(reads, 2)
    }

    func testAnOlderReadThatComesLaterDoesNotCount() async {
        let leaves = leaves()
        answers = [.kept([notes]), .kept([])]
        isHolding = true
        let first = Task { await leaves.appeared() }
        while held.count < 1 { await Task.yield() }
        let second = Task { await leaves.changed() }
        while held.count < 2 { await Task.yield() }
        held.last?.resume()
        await second.value
        held.first?.resume()
        await first.value
        XCTAssertEqual(leaves.list, .kept([]))
    }

    func testTakeBackSaysWhatItCameTo() async {
        let leaves = leaves()
        await leaves.appeared()
        why = "The Keychain still holds it."
        await leaves.takeBack(notes)
        XCTAssertEqual(leaves.note, why)
        why = nil
        await leaves.takeBack(nil)
        XCTAssertTrue(leaves.note == nil)
        XCTAssertEqual(taken, ["Example Notes", "all"])
        XCTAssertEqual(reads, 3, "read again after each")
    }

    func testTheLeavesOfRunningSessions() {
        let leaves = leaves()
        leaves.allowed(running("1"))
        leaves.allowed(running("1"))
        leaves.allowed(running("1", "Other"))
        leaves.allowed(running("2"))
        XCTAssertEqual(leaves.running.map(\.id), ["1 Own", "1 Other", "2 Own"])
        leaves.stopped(session: "1", apps: ["Own"])
        XCTAssertEqual(leaves.running.map(\.id), ["1 Other", "2 Own"])
    }

    func testTheWords() {
        XCTAssertTrue(AppLeavesView.words(notes).hasPrefix("Maker: MAKER00001 · since "))
        XCTAssertTrue(AppLeavesView.words(notes).contains("2026"))
        XCTAssertEqual(AppLeavesView.words(running("1")), "Maker: nobody vouches for it · session “api-qa”")
    }

    /// Each state is drawn at a settings pane's width and asks for no more of it.
    func testEachStateIsDrawn() async {
        _ = ThemeStore.shared
        var heights: [CGFloat] = []
        for list in [AppLeaves.List.off, .kept([]), .kept([notes]), .unreadable("The Keychain is locked.")] {
            let leaves = leaves()
            answers = [list]
            await leaves.appeared()
            if list == .kept([notes]) { leaves.allowed(running("1")) }
            let host = NSHostingView(rootView: AppLeavesView(leaves: leaves).environment(\._accessibilityReduceMotion, true).frame(width: 560))
            XCTAssertLessThanOrEqual(host.fittingSize.width, 560)
            heights.append(host.fittingSize.height)
        }
        XCTAssertEqual(heights.count, 4)
        XCTAssertEqual(heights.max(), heights.dropFirst(2).first, "the full list is the tallest")
        XCTAssertGreaterThan(heights.min() ?? 0, 40)
    }
}

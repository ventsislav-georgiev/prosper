import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp

@MainActor private final class Tally { var n = 0 }

/// #2961. Every window here is AXTreeSupport's, which is never shown. The answers are made up: no row reads a session, History,
/// git, dch or the list of programs.
@MainActor
final class CleanupViewTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 2_000_000_000)
    private let wide = CGSize(width: 1400, height: 900), small = CGSize(width: 700, height: 450)

    // MARK: Made up

    private func row(_ id: String, _ group: CleanupRow.Group = .kept, path: String? = nil, facts: [String]? = nil, lost: String? = nil,
                     bytes: Int64 = 0) -> CleanupRow {
        let reasons = ["Reason one of \(id).", "Reason two of \(id).", "Reason three of \(id)."], found = ["Fact one of \(id).", "Fact two of \(id)."]
        let gone: String? = group == .unused ? "Only built files. The next build takes longer." : nil
        return CleanupRow(id: id, path: path ?? "/Users/example/projects/\(id)", kind: "Work copy", size: "about 1.2 GB",
                          lastChange: "last change 20 days ago", group: group, facts: facts ?? (group == .kept ? reasons : found),
                          lost: lost ?? gone, bytes: bytes)
    }

    /// 6 unused and 8 kept, with a long path, a long branch and 20 facts among them.
    private var sample: CleanupList {
        let long = "/Users/example/projects/" + (0..<12).map { "a-rather-long-folder-name-\($0)" }.joined(separator: "/")
        let git = "Git has everything in it, and nothing it began there is left half done."
        let usual: [String] = ["No running session was seen at work in it, or naming it in the last 14 days. No ended session that dch knows needs it to come back, and no conversation outside dch was seen that worked in it.",
                               "No running program was seen with something open in it. 2 open files of Apple's own programs could not be seen.",
                               "The last change in it was 20 days ago.", git]
        let twenty: [String] = (0..<20).map { (n: Int) -> String in "The ended session “api-\(n)” only listed it, \(n + 3) days ago." }
        let longBranch = String(repeating: "feature-without-a-space-", count: 12)
        let unused: [CleanupRow] = (0..<6).map { (i: Int) -> CleanupRow in
            let path: String? = i == 0 ? "/Users/example/projects/shop/.build" : i == 1 ? long : nil
            let branch: String = i == 3 ? longBranch : "fix-login"
            let lost: String? = i == 0 ? nil : "Nothing that is not in git. Branch \(branch) stays, with 1 commit not on any server."
            return row("shop-\(i)", .unused, path: path, facts: i == 2 ? twenty : usual, lost: lost, bytes: Int64(10 - i))
        }
        let reasons: [String] = ["The session “api” works in it.", "It has changes that are not committed: “a.swift”, “b.swift” and 4 more.",
                                 "Something in it changed less than a day ago. It has to be quiet for more than 14 days."]
        let kept: [CleanupRow] = (0..<8).map { (i: Int) -> CleanupRow in row("web-\(i)", facts: Array(reasons.prefix(1 + i % 3))) }
        return CleanupList(rows: unused + kept, skipped: ["/Volumes/Stick/x": .removableDisk, "/Users/example/Desktop/x": .privateFolder("Desktop")],
                           notes: [CleanupWords.noHistory])
    }

    private func page(_ state: CleanupModel.State, look: @escaping () -> Void = {}, stop: @escaping () -> Void = {},
                      close: @escaping () -> Void = {}, still: Bool = true) -> some View {
        CleanupPage(state: state, look: look, stop: stop, close: close).environment(\._accessibilityReduceMotion, still)
    }

    // MARK: Reading and pressing

    private func on<V: View>(_ view: V, _ size: CGSize? = nil, _ body: (NSHostingView<V>, NSWindow) async throws -> Void) async rethrows {
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let (win, host) = AXTreeSupport.hosted(view, size ?? wide)
        defer { win.contentView = nil; win.close() }
        try await body(host, win)
        XCTAssertFalse(win.isVisible, "never shown")
    }

    private func has(_ t: [AXTreeNode], _ text: String) -> Bool { t.contains { $0.reads(text) } }
    private func count(_ t: [AXTreeNode], containing text: String) -> Int { t.filter { n in !n.ignored && n.names.contains { $0.contains(text) } }.count }
    private func buttons(_ t: [AXTreeNode]) -> [String] {
        t.filter { !$0.ignored && $0.role == NSAccessibility.Role.button.rawValue }.compactMap(\.names.first)
    }

    private func pressable(_ e: Any, _ label: String, depth: Int = 0) -> NSObject? {
        guard depth < 60, let o = e as? NSObject else { return nil }
        if o.responds(to: Selector(("accessibilityLabel"))), o.value(forKey: "accessibilityLabel") as? String == label,
           o.responds(to: NSSelectorFromString("accessibilityPerformPress")) { return o }
        for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] {
            if let found = pressable(k, label, depth: depth + 1) { return found }
        }
        return nil
    }

    private func press(_ host: NSView, _ label: String, line: UInt = #line) {
        _ = AXTreeSupport.poll(host) { self.has($0, label) }
        guard let o = pressable(host, label) else { return XCTFail("no \(label)", line: line) }
        if let p = o as? NSAccessibilityProtocol { _ = p.accessibilityPerformPress() } else { _ = o.perform(NSSelectorFromString("accessibilityPerformPress")) }
    }

    private func scroller(_ v: NSView) -> NSScrollView? {
        if let s = v as? NSScrollView { return s }
        for sub in v.subviews { if let s = scroller(sub) { return s } }
        return nil
    }

    private func settle(_ host: NSView, _ passes: Int = 6) {
        for _ in 0..<passes {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
    }

    // MARK: The states

    func testEachStateHasItsWordsAndItsButton() async {
        let list = CleanupList(rows: [row("a", .unused)])
        let states: [(CleanupModel.State, [String], String)] = [
            (.notLooked, [CleanupPageWords.whatItDoes, CleanupPageWords.onlyReads], "Look"),
            (.looking(since: at), ["Looking since " + at.formatted(date: .omitted, time: .shortened)], "Stop"),
            (.stopped, [CleanupPageWords.stopped], "Look again"),
            (.looked(at: at, list), ["Looked: " + at.formatted(date: .abbreviated, time: .shortened), "Looks unused (1)"], "Look again")]
        for (state, words, button) in states {
            for still in [true, false] {
                await on(page(state, still: still), small) { host, win in
                    let t = AXTreeSupport.poll(host) { t in words.allSatisfy { self.has(t, $0) } }
                    for w in words + ["Unused folders"] { XCTAssertTrue(self.has(t, w), "\(button): \(w)") }
                    XCTAssertEqual(self.buttons(t), ["Back", button])
                    XCTAssertEqual(host.frame.size, self.small, "\(button): the page asks for no more room than it gets")
                    for w in words + ["Unused folders"] {
                        XCTAssertTrue(t.first { $0.reads(w) }.map { win.frame.insetBy(dx: -1, dy: -1).contains($0.frame) } ?? false, "in the window: \(w)")
                    }
                }
            }
        }
    }

    func testEachButtonAsksOnce() async {
        let states: [(CleanupModel.State, String, String)] = [
            (.notLooked, "Look", "look"), (.looking(since: at), "Stop", "stop"), (.stopped, "Look again", "look"),
            (.looked(at: at, CleanupList(rows: [])), "Look again", "look")]
        for (state, button, want) in states {
            var said: [String] = []
            await on(page(state, look: { said.append("look") }, stop: { said.append("stop") }, close: { said.append("close") })) { host, _ in
                self.press(host, button)
                XCTAssertEqual(said, [want], button)
                self.press(host, "Back")
                XCTAssertEqual(said, [want, "close"], button)
            }
        }
    }

    /// #2965. The events are made up and handed over; none is posted.
    func testTheSecondClickOfADoubleClickDoesNothing() async {
        let now = ProcessInfo.processInfo.systemUptime
        func click(_ n: Int, ago: TimeInterval = 0) -> NSEvent? {
            NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: now - ago, windowNumber: 0, context: nil,
                               eventNumber: 0, clickCount: n, pressure: 0)
        }
        let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: now, windowNumber: 0, context: nil,
                                     characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)
        XCTAssertEqual([click(1), click(2), click(3), click(2, ago: 5), space, nil].map { CleanupPage.isSecondClick($0, now: now) },
                       [false, true, true, false, false, false])
        let prior = CleanupPage.event
        defer { CleanupPage.event = prior }
        let asked = Tally()
        let model = CleanupModel(sessions: { asked.n += 1; return [] }, history: { nil }, find: { _ in
            try? await Task.sleep(for: .seconds(60))
            return CleanupLooked(verdicts: [], skipped: [:], stopped: true)
        }, now: { [at] in at })
        defer { model.stop() }
        func fresh(_ n: Int) -> () -> NSEvent? {
            { NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: 0, context: nil, eventNumber: 0, clickCount: n, pressure: 0) }
        }
        await on(CleanupView(model: model, close: {}).environment(\._accessibilityReduceMotion, true)) { host, _ in
            CleanupPage.event = fresh(2)
            self.press(host, "Look")
            XCTAssertEqual(model.state, .looking(since: self.at), "before the first look a second click counts: the first only woke the window")
            self.press(host, "Stop")
            XCTAssertEqual(model.state, .looking(since: self.at), "the same double click does not stop it")
            CleanupPage.event = fresh(1)
            self.press(host, "Stop")
            XCTAssertEqual(model.state, .stopped, "a single click does, at once")
            CleanupPage.event = fresh(2)
            self.press(host, "Look again")
            XCTAssertEqual(asked.n, 1, "a double click on Stop begins no new look")
            CleanupPage.event = { nil }
            self.press(host, "Look again")
            XCTAssertEqual(asked.n, 2, "VoiceOver has no event")
        }
    }

    /// #2965: the list is cut at 20, so of more than that only the least number is known.
    func testTheButtonNamesNoNumberThatIsTooLow() async {
        func lines(_ n: Int) -> [String] { CleanupWords.capped((0..<n).map { "Reason number \($0)." }) }
        for (n, name) in [(2, "1 more reason"), (20, "19 more reasons"), (21, "20 or more other reasons"), (90, "20 or more other reasons")] {
            await on(page(.looked(at: at, CleanupList(rows: [row("a", facts: lines(n))])))) { host, _ in
                XCTAssertEqual(self.buttons(AXTreeSupport.poll(host) { self.has($0, name) }), ["Back", "Look again", name], "\(n) reasons")
            }
        }
    }

    /// The real view over the real model, fed by hand.
    func testTheViewFollowsItsModel() async {
        let gate = AsyncStream<Void>.makeStream(), at = self.at
        let asked = Tally(); var closed = 0
        let model = CleanupModel(sessions: { asked.n += 1; return [] }, history: { nil }, find: { _ in
            for await _ in gate.stream { break }
            return CleanupLooked(verdicts: [], skipped: ["/Users/example/gone": .gone], stopped: false)
        }, now: { at })
        await on(CleanupView(model: model, close: { closed += 1 }).environment(\._accessibilityReduceMotion, true)) { host, _ in
            XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, "Look") }, "Look"))
            XCTAssertEqual(asked.n, 0, "drawing asks nothing")
            self.press(host, "Look")
            XCTAssertEqual(asked.n, 1)
            var t = AXTreeSupport.poll(host) { self.has($0, "Stop") }
            XCTAssertEqual(self.buttons(t), ["Back", "Stop"], "no second look while one runs")
            self.press(host, "Stop")
            XCTAssertEqual(model.state, .stopped)
            self.press(host, "Look again")
            XCTAssertEqual(asked.n, 2)
            gate.continuation.yield()
            gate.continuation.finish()
            for _ in 0..<500 {
                if case .looked = model.state { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let want = [CleanupWords.noHistory, CleanupPageWords.nothingFound, "1 folder was not searched", CleanupWords.unseen]
            t = AXTreeSupport.poll(host) { t in want.allSatisfy { self.has(t, $0) } }
            for w in want { XCTAssertTrue(self.has(t, w), w) }
            self.press(host, "Back")
            XCTAssertEqual(closed, 1)
            XCTAssertEqual(asked.n, 2)
        }
    }

    func testNothingTurnsUnderReduceMotion() async {
        func spinners(_ v: NSView) -> Int { (v is NSProgressIndicator ? 1 : 0) + v.subviews.map(spinners).reduce(0, +) }
        for still in [true, false] {
            await on(page(.looking(since: at), still: still)) { host, _ in
                let words = CleanupPageWords.since(self.at)
                XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, words) }, words))
                self.settle(host)
                XCTAssertEqual(spinners(host) > 0, !still, "Reduce Motion \(still)")
            }
        }
    }

    // MARK: The answer

    func testTheGroupsAndTheirRows() async {
        let list = CleanupList(rows: [row("a", .unused, bytes: 2), row("b", .unused, bytes: 1), row("c"), row("d", facts: ["Only one of d."])],
                               notes: ["A note."])
        await on(page(.looked(at: at, list))) { host, _ in
            let a = "/Users/example/projects/a, Work copy, about 1.2 GB, last change 20 days ago. Fact one of a. Fact two of a. Would be lost: Only built files. The next build takes longer."
            let c = "/Users/example/projects/c, Work copy, about 1.2 GB, last change 20 days ago. Reason one of c."
            let d = "/Users/example/projects/d, Work copy, about 1.2 GB, last change 20 days ago. Only one of d."
            let order = ["A note.", "Looks unused (2)", a, "Kept (2)", c, d, CleanupWords.unseen]
            let t = AXTreeSupport.poll(host) { t in order.allSatisfy { self.has(t, $0) } }
            let seen = t.filter { !$0.ignored }.compactMap { n in order.first { n.reads($0) } }
            XCTAssertEqual(seen, order, "each once, in this order: \(t.filter { !$0.ignored }.flatMap(\.names))")
            for h in ["Unused folders", "Looks unused (2)", "Kept (2)"] {
                XCTAssertEqual(t.first { $0.reads(h) }?.role, "AXHeading", h)
            }
            XCTAssertEqual(self.buttons(t), ["Back", "Look again", "2 more reasons"], "one row has more to say")
        }
    }

    func testEmptyAnswersSaySo() async {
        let cases: [(CleanupList, [String], [String])] = [
            (CleanupList(rows: []), [CleanupPageWords.nothingFound], [CleanupPageWords.nothingUnused, "Looks unused (0)", "Kept (0)"]),
            (CleanupList(rows: [row("c")]), ["Looks unused (0)", CleanupPageWords.nothingUnused, "Kept (1)"], [CleanupPageWords.nothingFound]),
            (CleanupList(rows: [row("a", .unused)]), ["Looks unused (1)"], [CleanupPageWords.nothingFound, CleanupPageWords.nothingUnused, "Kept (0)"])]
        for (list, want, not) in cases {
            await on(page(.looked(at: at, list))) { host, _ in
                let t = AXTreeSupport.poll(host) { t in (want + [CleanupWords.unseen]).allSatisfy { self.has(t, $0) } }
                for w in want { XCTAssertTrue(self.has(t, w), w) }
                for n in not { XCTAssertFalse(self.has(t, n), n) }
                XCTAssertEqual(self.count(t, containing: CleanupWords.unseen), 1)
            }
        }
    }

    func testMoreReasonsAndTheSkippedFoldersOpenAndShut() async {
        let skipped = Dictionary(uniqueKeysWithValues: (10..<35).map { ("/Users/example/skipped-\($0)", CleanupKept.gone) })
        await on(page(.looked(at: at, CleanupList(rows: [row("c")], skipped: skipped))), CGSize(width: 1400, height: 2000)) { host, _ in
            let more = "2 more reasons", line = "25 folders were not searched", first = "/Users/example/skipped-10: The folder is no longer there."
            var t = AXTreeSupport.poll(host) { self.has($0, more) && self.has($0, line) }
            XCTAssertEqual(self.count(t, containing: "Reason two of c."), 0)
            XCTAssertEqual(self.count(t, containing: "skipped-"), 0)
            self.press(host, more)
            t = AXTreeSupport.poll(host) { self.has($0, CleanupPageWords.fewer) }
            XCTAssertEqual(self.count(t, containing: "Reason one of c. Reason two of c. Reason three of c."), 1)
            XCTAssertFalse(self.has(t, more))
            self.press(host, CleanupPageWords.fewer)
            t = AXTreeSupport.poll(host) { self.has($0, more) }
            XCTAssertEqual(self.count(t, containing: "Reason two of c."), 0)

            self.press(host, line)
            t = AXTreeSupport.poll(host) { self.has($0, first) && self.has($0, "And 5 more.") }
            XCTAssertTrue(self.has(t, first))
            XCTAssertEqual(self.count(t, containing: "skipped-"), 20)
            XCTAssertTrue(self.has(t, "And 5 more."))
            self.press(host, line)
            t = AXTreeSupport.poll(host) { self.count($0, containing: "skipped-") == 0 }
            XCTAssertEqual(self.count(t, containing: "skipped-"), 0)
        }
    }

    func testANewAnswerShutsWhatWasOpen() async {
        let list = CleanupList(rows: [row("c")])
        await on(page(.looked(at: at, list))) { host, _ in
            self.press(host, "2 more reasons")
            XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, CleanupPageWords.fewer) }, CleanupPageWords.fewer))
            // The same answer drawn again keeps it, the next one with the same row does not.
            host.rootView = self.page(.looked(at: self.at, list))
            self.settle(host)
            XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, CleanupPageWords.fewer) }, CleanupPageWords.fewer))
            host.rootView = self.page(.looked(at: self.at.addingTimeInterval(60), list))
            let t = AXTreeSupport.poll(host) { self.has($0, "2 more reasons") }
            XCTAssertTrue(self.has(t, "2 more reasons"))
            XCTAssertFalse(self.has(t, CleanupPageWords.fewer))
        }
    }

    // MARK: Many rows, long texts

    func testOfManyRowsOnlyAPartIsBuiltAndWhatIsOpenStaysOpen() async throws {
        let rows: [CleanupRow] = (0..<200).map { (n: Int) -> CleanupRow in row(String(format: "r%03d", n), facts: n == 0 ? nil : ["Only one."]) }
        var built: [String] = []
        CleanupRowView.bodyProbe = { built.append($0) }
        defer { CleanupRowView.bodyProbe = nil }
        try await on(page(.looked(at: at, CleanupList(rows: rows)))) { host, _ in
            self.press(host, "2 more reasons")
            _ = AXTreeSupport.poll(host) { self.has($0, CleanupPageWords.fewer) }
            XCTAssertTrue(built.contains("r000"))
            XCTAssertLessThan(Set(built).count, 60, "only what is in view, and a little more")
            let scroll = try XCTUnwrap(self.scroller(host)), all = try XCTUnwrap(scroll.documentView)
            built = []
            for _ in 0..<4 {   // the height of a lazy list is a guess until its end was drawn
                all.scroll(NSPoint(x: 0, y: all.isFlipped ? all.bounds.height : 0))
                self.settle(host)
            }
            XCTAssertTrue(built.contains("r199"), "the end was reached: \(Set(built).sorted().suffix(3))")
            all.scroll(NSPoint(x: 0, y: all.isFlipped ? 0 : all.bounds.height))
            self.settle(host)
            let t = AXTreeSupport.poll(host) { self.has($0, CleanupPageWords.fewer) }
            XCTAssertTrue(self.has(t, CleanupPageWords.fewer), "still open")
        }
    }

    func testLongTextsStayInTheWindow() async {
        let path = "/Users/example/" + String(repeating: "x", count: 985)
        XCTAssertEqual(path.count, 1000)
        let words = String(repeating: "word ", count: 40), facts: [String] = (0..<20).map { (n: Int) -> String in "Fact \(n) \(words)" }
        let rows = [row("long", .unused, path: path, facts: facts,
                        lost: "Branch " + String(repeating: "b", count: 120) + " stays."),
                    row("marks", path: "/Users/example/**bold**/_a_/[x](y)", facts: ["*One* `two`."])]
        let list = CleanupList(rows: rows, skipped: ["/Users/example/" + String(repeating: "y", count: 900): .gone], notes: ["**Note** [x](y)"])
        for size in [CGSize(width: small.width, height: 3000), CGSize(width: wide.width, height: 3000)] {   // high: all of it is built
            await on(page(.looked(at: at, list)), size) { host, win in
                self.press(host, "1 folder was not searched")
                let t = AXTreeSupport.poll(host) { self.count($0, containing: "yyyy") == 1 }
                XCTAssertEqual(self.count(t, containing: path + ", Work copy"), 1, "whole for VoiceOver")
                XCTAssertEqual(self.count(t, containing: "/Users/example/**bold**/_a_/[x](y), Work copy"), 1)
                XCTAssertEqual(self.count(t, containing: "*One* `two`."), 1)
                XCTAssertTrue(self.has(t, "**Note** [x](y)"))
                XCTAssertEqual(self.count(t, containing: "yyyy"), 1)
                for n in t where !n.ignored && !n.names.isEmpty && n.frame.width > 0 {
                    XCTAssertGreaterThanOrEqual(n.frame.minX, win.frame.minX - 1, "\(size.width): \(n.name.prefix(40))")
                    XCTAssertLessThanOrEqual(n.frame.maxX, win.frame.maxX + 1, "\(size.width): \(n.name.prefix(40))")
                }
            }
        }
    }

    /// What was found is outside text: nothing on the page is read as markdown or as a key of a translation.
    func testEveryTextIsDrawnAsItIs() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/AgentCleanup/CleanupView.swift")
        let parts = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "Text(").dropFirst()
        XCTAssertGreaterThan(parts.count, 5)
        for p in parts { XCTAssertTrue(p.hasPrefix("verbatim: "), "Text(\(p.prefix(40))") }
    }

    // MARK: Pictures

    func testThePicturesOffScreen() async throws {
        let savedPalette = ThemeRuntime.palette, savedIC = ThemeRuntime.increaseContrast
        defer { ThemeRuntime.increaseContrast = savedIC; ThemeRuntime.palette = savedPalette }
        let daylight = ThemePalette.load(for: try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" }))
        let looks: [(String, ThemePalette, NSAppearance.Name, Bool)] = [
            ("dark", .default, .darkAqua, false), ("light", daylight, .aqua, false),
            ("light-contrast", daylight, .aqua, true), ("dark-contrast", .default, .darkAqua, true)]
        let folder = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        let bars = NSScroller.preferredScrollerStyle == .legacy ? "-bars" : ""
        let states: [(String, CleanupModel.State)] = [
            ("not-looked", .notLooked), ("looking", .looking(since: at)), ("stopped", .stopped), ("looked", .looked(at: at, sample)),
            ("nothing-found", .looked(at: at, CleanupList(rows: []))),
            ("nothing-unused", .looked(at: at, CleanupList(rows: sample.rows.filter { $0.group == .kept })))]
        for (name, state) in states {
            for size in name == "looked" ? [wide, small] : [small] {
                var pictures = Set<Data>()
                for (look, palette, appearance, contrast) in looks {
                    ThemeRuntime.palette = palette
                    ThemeRuntime.increaseContrast = contrast
                    let (win, host) = AXTreeSupport.hosted(page(state), size)
                    defer { win.contentView = nil; win.close() }
                    win.appearance = NSAppearance(named: appearance)
                    settle(host)
                    func draw(_ part: String) throws -> Data {
                        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                        rep.size = size
                        host.cacheDisplay(in: host.bounds, to: rep)
                        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                        if let folder { try png.write(to: folder.appendingPathComponent("cleanup-\(name)-\(Int(size.width))\(part)-\(look)\(bars).png")) }
                        return png
                    }
                    pictures.insert(try draw(""))
                    if folder != nil, name == "looked", let all = scroller(host)?.documentView {   // the kept ones and the end
                        for _ in 0..<4 {
                            all.scroll(NSPoint(x: 0, y: all.isFlipped ? all.bounds.height : 0))
                            settle(host)
                        }
                        _ = try draw("-end")
                    }
                    XCTAssertFalse(win.isVisible)
                }
                XCTAssertEqual(pictures.count, looks.count, "\(name): each look is drawn as its own")
            }
        }
    }
}

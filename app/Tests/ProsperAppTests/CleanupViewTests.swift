import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp

@MainActor private final class Tally { var n = 0 }

/// #2972: what the page asked for.
@MainActor private final class Presses {
    var asked: [String] = [], yes: [CleanupQuestion] = [], no = 0, read = 0, revealed: [String] = [], copied: [String] = [], told: [String] = [],
        stopped: [String] = []
}

/// #2961. Every window here is AXTreeSupport's, which is never shown. The answers are made up: no row reads a session, History,
/// git, dch or the list of programs.
@MainActor
final class CleanupViewTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 2_000_000_000)
    private let wide = CGSize(width: 1400, height: 900), small = CGSize(width: 700, height: 450)

    // MARK: Made up

    private func row(_ id: String, _ group: CleanupRow.Group = .kept, path: String? = nil, facts: [String]? = nil, lost: String? = nil,
                     bytes: Int64 = 0, size: String = "about 1.2 GB", last: String = "last change 20 days ago") -> CleanupRow {
        let reasons = ["Reason one of \(id).", "Reason two of \(id).", "Reason three of \(id)."], found = ["Fact one of \(id).", "Fact two of \(id)."]
        let gone: String? = group == .unused ? "Only built files. The next build takes longer." : nil
        return CleanupRow(id: id, path: path ?? "/Users/example/projects/\(id)", kind: "Work copy", size: size,
                          lastChange: last, group: group, facts: facts ?? (group == .unused ? found : reasons),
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
                      close: @escaping () -> Void = {}, still: Bool = true, canLook: Bool = true,
                      removing: CleanupRemoving = CleanupRemoving()) -> some View {
        CleanupPage(state: state, look: look, stop: stop, close: close, canLook: canLook, removing: removing).environment(\._accessibilityReduceMotion, still)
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
                    XCTAssertEqual(self.buttons(t), ["Back", button] + (state == .looked(at: self.at, list) ? [CleanupPageWords.past] : []))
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
        let model = CleanupModel(sessions: { asked.n += 1; return [] }, history: { nil }, find: { _, _ in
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
                XCTAssertEqual(self.buttons(AXTreeSupport.poll(host) { self.has($0, name) }), ["Back", "Look again", name, CleanupPageWords.past], "\(n) reasons")
            }
        }
    }

    /// The real view over the real model, fed by hand.
    func testTheViewFollowsItsModel() async {
        let gate = AsyncStream<Void>.makeStream(), at = self.at
        let asked = Tally(); var closed = 0
        let model = CleanupModel(sessions: { asked.n += 1; return [] }, history: { nil }, find: { _, _ in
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

    /// #3081: drawn with its numbers, spoken once for each phase, and nothing else on the page moves with it.
    func testTheProgressIsDrawnWithItsNumbersAndSpokenOncePerPhase() async throws {
        let told = CleanupPage.announce, log = Presses(), at = self.at
        defer { CleanupPage.announce = told }
        CleanupPage.announce = { log.told.append($0) }
        func shown(_ p: CleanupProgress?) -> some View {
            CleanupPage(state: .looking(since: at), progress: p, look: {}, stop: {}, close: {}).environment(\._accessibilityReduceMotion, true)
        }
        let (win, host) = AXTreeSupport.hosted(shown(nil), small)
        defer { win.contentView = nil; win.close() }
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        func picture() throws -> Data {
            settle(host)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        let since = CleanupPageWords.since(at)
        var pictures: [Data] = [], places: [CGRect] = []
        for p in [nil, .starts, .copies(1, of: 200), .copies(2, of: 200), .copies(200, of: 200), .sessions] as [CleanupProgress?] {
            host.rootView = shown(p)
            pictures.append(try picture())
            let words = p.map(CleanupWords.phase) ?? since
            let t = AXTreeSupport.poll(host) { self.has($0, words) }
            XCTAssertTrue(has(t, words), words)
            XCTAssertEqual(count(t, containing: "200"), 0, "the numbers are not spoken")
            places.append(try XCTUnwrap(t.first { $0.reads(since) }?.frame))
        }
        XCTAssertEqual(Set(pictures).count, pictures.count, "each is drawn, the numbers too")
        XCTAssertEqual(Set(places.map { "\($0)" }).count, 1, "\(places)")
        XCTAssertEqual(log.told, ["Finding work copies", "Asking git about each work copy", "Asking which sessions use them"])
        XCTAssertFalse(win.isVisible, "never shown")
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
            XCTAssertEqual(self.buttons(t), ["Back", "Look again", "2 more reasons", CleanupPageWords.past], "one row has more to say")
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

    // MARK: The main folders (#3079)

    private func mains(_ n: Int, facts: [String] = ["It is the main folder of its repository."]) -> [CleanupRow] {
        (0..<n).map { row(String(format: "main-%03d", $0), .mainFolder, facts: facts, size: "", last: "") }
    }

    /// 3 kept, of which one was not measured, and 12 main folders.
    private var mostlyMain: CleanupList {
        CleanupList(rows: [row("web", facts: ["The session “api” works in it."], bytes: 1_200_000_000),
                           row("shop", facts: ["It has changes that are not committed: “a.swift”."], bytes: 48_000_000, size: "about 48 MB", last: "last change 3 days ago"),
                           row("docs", facts: ["Somebody locked it in git."], size: "", last: "")] + mains(12))
    }

    private func value(_ t: [AXTreeNode], _ line: String) -> String? { t.first { $0.reads(line) }?.value }

    func testTheMainFoldersStandInOneFoldedLineAtTheEndOfKept() async {
        let one = "1 main folder of a repository, never offered here", twelve = "12 main folders of repositories, never offered here"
        XCTAssertEqual([1, 2, 12].map(CleanupPageWords.mainFolders), [one, "2 main folders of repositories, never offered here", twelve])
        let kept = [row("web", facts: ["Only one of web."]), row("shop", facts: ["Only one of shop."])]
        let cases: [([CleanupRow], String, String?, Int)] = [
            (kept, "Kept (2)", nil, 0), (kept + mains(1), "Kept (2)", one, 1), (kept + mains(12), "Kept (2)", twelve, 12),
            (mains(12), "Kept (0)", twelve, 12), ([row("a", .unused)] + mains(1), "Kept (0)", one, 1)]
        for still in [true, false] {
            for (rows, heading, line, n) in cases {
                await on(page(.looked(at: at, CleanupList(rows: rows, skipped: ["/Users/example/gone": .gone])), still: still), CGSize(width: 1400, height: 2400)) { host, _ in
                    let others = rows.filter { $0.group == .kept }.map(\.path).sorted(), after = "1 folder was not searched"
                    func order(_ t: [AXTreeNode]) -> [String] {
                        t.filter { !$0.ignored }.compactMap { node in
                            ([heading, after] + [line].compactMap { $0 }).first { node.reads($0) }
                                ?? rows.map(\.path).first { p in node.names.contains { $0.hasPrefix(p + ", ") } }
                        }.filter { !$0.hasSuffix("/a") }
                    }
                    var t = AXTreeSupport.poll(host) { self.has($0, after) && self.has($0, heading) }
                    XCTAssertEqual(order(t), [heading] + others + [line].compactMap { $0 } + [after], heading)
                    XCTAssertEqual(self.count(t, containing: "main folder"), line == nil ? 0 : 1, "one line, and none of its rows")
                    guard let line else { return }
                    XCTAssertEqual(self.value(t, line), "closed")
                    self.press(host, line)
                    t = AXTreeSupport.poll(host) { self.count($0, containing: "/main-") == n }
                    XCTAssertEqual(order(t), [heading] + others + [line] + self.mains(n).map(\.path) + [after], "opened, by path")
                    XCTAssertEqual(self.value(t, line), "open")
                    XCTAssertTrue(self.has(t, "/Users/example/projects/main-000, Work copy. It is the main folder of its repository."))
                    self.press(host, line)
                    t = AXTreeSupport.poll(host) { self.count($0, containing: "/main-") == 0 }
                    XCTAssertEqual(order(t), [heading] + others + [line, after], "and shut")
                }
            }
        }
    }

    func testAMainFolderWithThreeReasonsOpensInsideTheLine() async {
        let list = CleanupList(rows: mains(1, facts: ["It is the main folder of its repository.", "Reason two.", "Reason three."]))
        let line = CleanupPageWords.mainFolders(1), start = "/Users/example/projects/main-000, Work copy. It is the main folder of its repository."
        await on(page(.looked(at: at, list))) { host, _ in
            XCTAssertFalse(self.has(AXTreeSupport.poll(host) { self.has($0, line) }, "2 more reasons"))
            self.press(host, line)
            XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, start) }, start))
            self.press(host, "2 more reasons")
            let whole = start + " Reason two. Reason three."
            XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, whole) }, whole))
            self.press(host, line)
            XCTAssertEqual(self.count(AXTreeSupport.poll(host) { self.count($0, containing: start) == 0 }, containing: start), 0)
            self.press(host, line)
            XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, whole) }, whole), "what was open in it is open again")
        }
    }

    func testOfManyMainFoldersOnlyAPartIsBuiltAndNoneBeforeTheLineIsOpened() async throws {
        var built: [String] = []
        CleanupRowView.bodyProbe = { built.append($0) }
        defer { CleanupRowView.bodyProbe = nil }
        let line = CleanupPageWords.mainFolders(200)
        for still in [true, false] {
            built = []
            try await on(page(.looked(at: at, CleanupList(rows: mains(200))), still: still)) { host, _ in
                _ = AXTreeSupport.poll(host) { self.has($0, line) }
                XCTAssertEqual(built, [])
                self.press(host, line)
                _ = AXTreeSupport.poll(host) { _ in built.contains("main-000") }
                self.settle(host)
                XCTAssertTrue(built.contains("main-000"))
                XCTAssertLessThan(Set(built).count, 60, "only what is in view, and a little more")
                let scroll = try XCTUnwrap(self.scroller(host)), all = try XCTUnwrap(scroll.documentView)
                // In steps, as a person scrolls: a jump to the end right after opening stops short, at row 192 of 200.
                for _ in 0..<100 where !built.contains("main-199") {
                    all.scroll(NSPoint(x: 0, y: scroll.contentView.bounds.minY + (all.isFlipped ? 600 : -600)))
                    self.settle(host, 2)
                }
                XCTAssertTrue(built.contains("main-199"), "the end was reached: \(Set(built).sorted().suffix(3))")
                all.scroll(NSPoint(x: 0, y: all.isFlipped ? 0 : all.bounds.height))
                self.settle(host)
                XCTAssertEqual(self.value(AXTreeSupport.poll(host) { self.value($0, line) == "open" }, line), "open")
            }
        }
    }

    /// Of size and last change each known or not measured. Drawn: the same picture as one text without the missing piece.
    func testWhatWasNotMeasuredIsLeftOut() async throws {
        let size = "about 1.2 GB", last = "last change 20 days ago", none = "size not known", never = "last change not known"
        let cases = [(size, last, "Work copy  ·  about 1.2 GB  ·  last change 20 days ago", "Work copy, about 1.2 GB, last change 20 days ago."),
                     (size, "", "Work copy  ·  about 1.2 GB", "Work copy, about 1.2 GB."),
                     ("", last, "Work copy  ·  last change 20 days ago", "Work copy, last change 20 days ago."),
                     ("", "", "Work copy", "Work copy."),
                     (none, never, "Work copy  ·  size not known  ·  last change not known", "Work copy, size not known, last change not known.")]
        func picture(_ row: CleanupRow) throws -> Data {
            let (win, host) = AXTreeSupport.hosted(page(.looked(at: at, CleanupList(rows: [row]))), small)
            defer { win.contentView = nil; win.close() }
            settle(host)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        var pictures: [Data] = []
        for (size, last, drawn, spoken) in cases {
            let one = row("c", facts: ["Only one of c."], size: size, last: last)
            XCTAssertEqual(CleanupPageWords.pieces(one, "  ·  "), drawn)
            let sentence = "/Users/example/projects/c, " + spoken + " Only one of c."
            await on(page(.looked(at: at, CleanupList(rows: [one])))) { host, _ in
                XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, sentence) }, sentence), sentence)
            }
            let asOneText = CleanupRow(id: one.id, path: one.path, kind: drawn, size: "", lastChange: "", group: .kept, facts: one.facts, lost: nil, bytes: nil)
            pictures.append(try picture(one))
            XCTAssertTrue(pictures.last == (try picture(asOneText)), drawn)
        }
        XCTAssertEqual(Set(pictures).count, cases.count, "each is drawn as its own")
    }

    /// The same answer drawn again keeps the line open, the next one folds it.
    func testLookAgainFoldsTheMainFolders() async {
        let line = CleanupPageWords.mainFolders(12)
        await on(page(.looked(at: at, mostlyMain)), CGSize(width: 1400, height: 2400)) { host, _ in
            self.press(host, line)
            XCTAssertEqual(self.value(AXTreeSupport.poll(host) { self.value($0, line) == "open" }, line), "open")
            host.rootView = self.page(.looked(at: self.at, self.mostlyMain.with(Array(self.mostlyMain.rows.dropFirst()), notes: ["One went."])))
            var t = AXTreeSupport.poll(host) { self.has($0, "Kept (2)") }
            XCTAssertEqual(self.value(t, line), "open")
            XCTAssertEqual(self.count(t, containing: "/main-"), 12)
            host.rootView = self.page(.looked(at: self.at.addingTimeInterval(60), self.mostlyMain))
            t = AXTreeSupport.poll(host) { self.value($0, line) == "closed" }
            XCTAssertEqual(self.value(t, line), "closed")
            XCTAssertEqual(self.count(t, containing: "/main-"), 0)
        }
    }

    func testTheLineFitsTheSmallestWindowAtTheLargestSize() async throws {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = CGFloat(Preferences.uiScaleRange.upperBound)
        let line = CleanupPageWords.mainFolders(12)
        for still in [true, false] {
            try await on(page(.looked(at: at, CleanupList(rows: mains(12))), still: still), small) { host, win in
                self.press(host, line)
                let t = AXTreeSupport.poll(host) { self.count($0, containing: "/main-") > 0 }
                XCTAssertEqual(host.frame.size, self.small, "the page asks for no more room than it gets")
                let button = try XCTUnwrap(t.first { $0.reads(line) })
                XCTAssertGreaterThan(button.frame.height, 0)
                XCTAssertGreaterThan(self.count(t, containing: "/main-"), 0)
                for n in t where !n.ignored && !n.names.isEmpty && n.frame.width > 0 {
                    XCTAssertGreaterThanOrEqual(n.frame.minX, win.frame.minX - 1, "\(n.name.prefix(40))")
                    XCTAssertLessThanOrEqual(n.frame.maxX, win.frame.maxX + 1, "\(n.name.prefix(40))")
                }
            }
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
        for name in ["CleanupView.swift", "CleanupRemoveView.swift"] {
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/ProsperApp/AgentCleanup/" + name)
            let parts = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "Text(").dropFirst()
            XCTAssertGreaterThan(parts.count, 4, name)
            for p in parts { XCTAssertTrue(p.hasPrefix("verbatim: "), "Text(\(p.prefix(40))") }
        }
    }

    // MARK: A removal (#2972). Every value here is made up and every press is noted: no row has a model or a remover.

    private func question(_ id: Int, _ row: String, lines: [String]? = nil) -> CleanupQuestion {
        let path = "/Users/example/projects/\(row)"
        return CleanupQuestion(id: id, row: row, path: path,
                               lines: lines ?? [path, "Work copy, about 1.2 GB.", "Git removes this folder for good. It does NOT go to the Trash.",
                                                "Its branch and commits stay in the repository.", "Nothing is lost that is not in git."], yes: "Remove")
    }

    private func removing(_ log: Presses, _ removal: CleanupRemoval = .nothing, said: [String: CleanupSaid] = [:], past: CleanupPast? = nil,
                          offers: Set<String> = ["a", "b"]) -> CleanupRemoving {
        CleanupRemoving(removal: removal, said: said, past: past, offers: { offers.contains($0) }, ask: { log.asked.append($0) },
                        no: { log.no += 1 }, yes: { log.yes.append($0) }, stop: { log.stopped.append($0) }, readPast: { log.read += 1 },
                        outside: CleanupOutside(reveal: { log.revealed.append($0) }, copy: { log.copied.append($0) }))
    }

    private var three: CleanupModel.State {
        .looked(at: at, CleanupList(rows: [row("a", .unused, bytes: 2), row("b", .unused, bytes: 1), row("c", facts: ["Only one of c."])]))
    }

    private func keyViews(_ host: NSView) -> [String] { cleanupKeyViews(host).map { $0.spoken + ($0.isOn ? "" : " (off)") } }

    private func click(_ n: Int, _ type: NSEvent.EventType, _ v: NSView, ago: TimeInterval = 0) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil), modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime - ago, windowNumber: 0, context: nil,
                                         eventNumber: 0, clickCount: n, pressure: 0))
    }

    func testWhichRowsHaveAButtonInEachState() async {
        let a = "/Users/example/projects/a", b = "/Users/example/projects/b", log = Presses()
        let again = CleanupSaid(text: "It passes.", again: true), done = CleanupSaid(text: "It is there as before.", again: false)
        let cases: [(String, CleanupRemoving, [String])] = [
            ("nothing", removing(log), ["Remove… " + a, "Remove… " + b]),
            ("asked about a", removing(log, .asking(question(1, "a"))), ["Cancel. Do not remove " + a, "Remove: " + a, "Remove… " + b]),
            ("a runs", removing(log, .running(row: "a", since: at, stop: .can)), ["Stop removing " + a, "Remove… \(b) (off)"]),
            ("a runs and cannot be stopped", removing(log, .running(row: "a", since: at, stop: .tooLate)), ["Remove… \(b) (off)"]),
            ("a is being stopped", removing(log, .running(row: "a", since: at, stop: .asked)), ["Remove… \(b) (off)"]),
            ("a can be tried again", removing(log, said: ["a": again]), ["Try again… " + a, "Remove… " + b]),
            ("a is not offered any more", removing(log, said: ["a": done], offers: ["b"]), ["Remove… " + b]),
            ("none is offered", removing(log, offers: []), [])]
        for still in [true, false] {
            for (name, removing, want) in cases {
                await on(page(three, still: still, removing: removing)) { host, _ in
                    let t = AXTreeSupport.poll(host) { self.has($0, "Kept (1)") }
                    XCTAssertEqual(self.keyViews(host), want, name)
                    let spoken = self.buttons(t).filter { $0.contains("/Users/") }
                    XCTAssertEqual(spoken, want.map { $0.replacingOccurrences(of: " (off)", with: "") }, "\(name): each is a button for VoiceOver")
                    for v in cleanupKeyViews(host) { XCTAssertEqual(v.isAccessibilityEnabled(), v.isOn, name) }
                }
            }
        }
        await on(page(three, removing: removing(log))) { host, _ in
            self.press(host, "Remove… " + b)
            XCTAssertEqual(log.asked, ["b"])
        }
        await on(page(three, removing: removing(log, .running(row: "a", since: at, stop: .can)))) { host, _ in
            self.press(host, "Remove… " + b)
            XCTAssertEqual(log.asked, ["b"], "off while one runs")
            self.press(host, "Stop removing " + a)
            XCTAssertEqual(log.stopped, ["a"])
            XCTAssertEqual(log.asked, ["b"])
        }
    }

    func testTheQuestionIsDrawnWholeUnderItsRow() async throws {
        let log = Presses(), q = question(7, "a"), told = CleanupPage.announce, window = small
        defer { CleanupPage.announce = told }
        CleanupPage.announce = { log.told.append($0) }
        for still in [true, false] {
            var before = CGRect.zero
            log.yes = []; log.no = 0; log.told = []
            try await on(page(three, still: still, removing: removing(log)), window) { host, win in
                _ = AXTreeSupport.poll(host) { _ in !cleanupKeyViews(host).isEmpty }
                before = try XCTUnwrap(cleanupKeyViews(host).first.map { $0.convert($0.bounds, to: nil) })
                XCTAssertEqual(log.told, [])
                host.rootView = self.page(self.three, still: still, removing: self.removing(log, .asking(q)))
                let t = AXTreeSupport.poll(host) { t in q.lines.allSatisfy { self.has(t, $0) } }
                let drawn = t.filter { !$0.ignored }.compactMap { n in q.lines.first { n.reads($0) } }
                XCTAssertEqual(drawn, q.lines, "each once and in order")
                let heights = q.lines.compactMap { l in t.first { $0.reads(l) }?.frame.height }
                XCTAssertEqual(heights.count, q.lines.count)
                XCTAssertGreaterThan(heights.prefix(2).min() ?? 0, heights.dropFirst(2).max() ?? 0, "the first two are the largest: \(heights)")
                XCTAssertEqual(log.told, [q.lines.joined(separator: " ")], "VoiceOver is told once")
                let views = cleanupKeyViews(host)
                let no = try XCTUnwrap(views.first { $0.spoken.hasPrefix("Cancel") }), yes = try XCTUnwrap(views.first { $0.spoken.hasPrefix("Remove: ") })
                let place = yes.convert(yes.bounds, to: nil)
                XCTAssertLessThan(place.maxX, before.minX, "the yes is not over or under the place of Remove…, however the list scrolled")
                XCTAssertLessThan(no.convert(no.bounds, to: nil).maxX, place.minX)
                XCTAssertGreaterThanOrEqual(place.minX, 0)
                for _ in 0..<200 where win.firstResponder !== no {
                    self.settle(host, 1)
                    try? await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(win.firstResponder === no, "the keyboard is on Cancel: \(String(describing: win.firstResponder))")
                XCTAssertEqual(log.no + log.yes.count, 0, "drawing answers nothing")
                self.press(host, "Remove: " + q.path)
                XCTAssertEqual(log.yes, [q])
                self.press(host, "Cancel. Do not remove " + q.path)
                XCTAssertEqual(log.no, 1)
            }
        }
    }

    func testASecondClickSaysNoYes() async throws {
        let log = Presses(), prior = CleanupPage.event, q = question(1, "a")
        defer { CleanupPage.event = prior }
        try await on(page(three, removing: removing(log, .asking(q)))) { host, _ in
            _ = AXTreeSupport.poll(host) { _ in cleanupKeyViews(host).count == 3 }
            let yes = try XCTUnwrap(cleanupKeyViews(host).first { $0.spoken.hasPrefix("Remove: ") })
            for ago in [-6, -1] as [TimeInterval] {   // all of them later than #2982's half second
                yes.mouseDown(with: try self.click(2, .leftMouseDown, yes, ago: ago))
                yes.mouseUp(with: try self.click(2, .leftMouseUp, yes, ago: ago))
            }
            XCTAssertEqual(log.yes, [], "a double click")
            let second = try self.click(2, .leftMouseUp, yes)
            CleanupPage.event = { second }
            _ = yes.accessibilityPerformPress()
            XCTAssertEqual(log.yes, [], "a second click")
            yes.mouseUp(with: try self.click(1, .leftMouseUp, yes, ago: -1))
            XCTAssertEqual(log.yes, [], "a click that began somewhere else")
            yes.mouseDown(with: try self.click(1, .leftMouseDown, yes, ago: -1))
            yes.mouseUp(with: try self.click(1, .leftMouseUp, host, ago: -1))
            XCTAssertEqual(log.yes, [], "one that ended somewhere else")
            yes.mouseDown(with: try self.click(1, .leftMouseDown, yes, ago: -1))
            yes.mouseUp(with: try self.click(1, .leftMouseUp, yes, ago: -1))
            XCTAssertEqual(log.yes, [q], "a click of its own")
        }
    }

    // MARK: The first moment of a question (#2982). The events carry their own times and are handed over; none is posted.

    /// A click that goes down and up so many seconds after `v`'s question was drawn.
    private func click(_ v: CleanupKeyView, drawn: TimeInterval, _ down: TimeInterval, _ up: TimeInterval? = nil) throws {
        for (type, after) in [(.leftMouseDown, down), (.leftMouseUp, up ?? down)] as [(NSEvent.EventType, TimeInterval)] {
            v.mouseUpOrDown(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil), modifierFlags: [],
                timestamp: drawn + after, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)))
        }
    }

    private func answers(_ host: NSView) throws -> (no: CleanupKeyView, yes: CleanupKeyView) {
        _ = AXTreeSupport.poll(host) { _ in cleanupKeyViews(host).contains { $0.spoken.hasPrefix("Remove: ") } }
        let all = cleanupKeyViews(host)
        return (try XCTUnwrap(all.first { $0.spoken.hasPrefix("Cancel") }), try XCTUnwrap(all.first { $0.spoken.hasPrefix("Remove: ") }))
    }

    func testTheYesTakesNoClickInTheFirstMomentOfItsQuestion() async throws {
        for still in [true, false] {
            let log = Presses(), q = question(1, "a"), before = ProcessInfo.processInfo.systemUptime
            try await on(page(three, still: still, removing: removing(log, .asking(q)))) { host, _ in
                let (no, yes) = try self.answers(host), drawn = try XCTUnwrap(yes.drawnAt)
                XCTAssertGreaterThanOrEqual(drawn, before, "the time base of an event")
                XCTAssertLessThanOrEqual(drawn, ProcessInfo.processInfo.systemUptime)
                try self.click(yes, drawn: drawn, 0.3)
                XCTAssertEqual(log.yes, [], "0.3 s after the question")
                try self.click(yes, drawn: drawn, -0.2, 0.9)
                XCTAssertEqual(log.yes, [], "a press that began before the question")
                try self.click(yes, drawn: drawn, 0.3, 0.9)
                XCTAssertEqual(log.yes, [], "one that began too early and was held")
                XCTAssertTrue(yes.isOn && yes.isAccessibilityEnabled(), "it does not look switched off")
                try self.click(no, drawn: drawn, 0)
                XCTAssertEqual(log.no, 1, "Cancel acts at once")
                XCTAssertEqual(log.yes, [])
                try self.click(yes, drawn: drawn, 0.6)
                XCTAssertEqual(log.yes, [q], "0.6 s after it, once")
                XCTAssertEqual(log.no, 1)
            }
        }
    }

    func testOnlyANewQuestionStartsTheFirstMomentAgain() async throws {
        let memo = CleanupDrawn(), one = memo.since(question(1, "a"))
        try await Task.sleep(for: .milliseconds(2))
        XCTAssertEqual(memo.since(question(1, "a")), one, "the same question")
        XCTAssertGreaterThan(memo.since(question(2, "a")), one, "another one with the same words")
        let log = Presses(), many = CleanupList(rows: (0..<200).map { row(String(format: "r%03d", $0), .unused, facts: ["Only one."], bytes: Int64(200 - $0)) })
        func shown(_ q: CleanupQuestion) -> some View { page(.looked(at: at, many), removing: removing(log, .asking(q))) }
        let first = question(1, "r000"), second = question(2, "r000")
        try await on(shown(first)) { host, win in
            let old = try self.answers(host).yes, drawn = try XCTUnwrap(old.drawnAt)
            var bodies = 0
            CleanupRowView.bodyProbe = { if $0 == "r000" { bodies += 1 } }
            defer { CleanupRowView.bodyProbe = nil }
            ThemeStore.shared.objectWillChange.send()   // what reaches every view on the page
            for _ in 0..<50 where bodies == 0 { self.settle(host, 1) }
            self.settle(host)
            XCTAssertGreaterThan(bodies, 0, "drawn again")
            XCTAssertEqual(try self.answers(host).yes.drawnAt, drawn, "drawn again")
            win.setContentSize(self.small)
            self.settle(host)
            XCTAssertEqual(try self.answers(host).yes.drawnAt, drawn, "another size")
            let scroll = try XCTUnwrap(self.scroller(host)), all = try XCTUnwrap(scroll.documentView)
            for _ in 0..<4 {
                all.scroll(NSPoint(x: 0, y: all.isFlipped ? all.bounds.height : 0))
                self.settle(host)
            }
            bodies = 0
            all.scroll(NSPoint(x: 0, y: all.isFlipped ? 0 : all.bounds.height))
            self.settle(host)
            XCTAssertEqual(try self.answers(host).yes.drawnAt, drawn, "scrolled away and back; bodies run: \(bodies)")
            host.rootView = shown(second)
            _ = AXTreeSupport.poll(host) { _ in cleanupKeyViews(host).contains { $0.drawnAt.map { $0 > drawn } ?? false } }
            let yes = try self.answers(host).yes, anew = try XCTUnwrap(yes.drawnAt)
            XCTAssertGreaterThan(anew, drawn, "the same row and the same words, asked anew")
            try self.click(yes, drawn: anew, 0.3)
            XCTAssertEqual(log.yes, [])
            try self.click(yes, drawn: anew, 0.6)
            XCTAssertEqual(log.yes, [second])
        }
    }

    func testARowSaysHowItStands() async {
        let log = Presses(), since = "Removing it since " + at.formatted(date: .omitted, time: .shortened) + "."
        let start = "/Users/example/projects/a, Work copy, about 1.2 GB, last change 20 days ago. Fact one of a. Fact two of a. Would be lost: Only built files. The next build takes longer."
        let again = CleanupSaid(text: CleanupRemoveWords.keptStarting, again: true), left = CleanupSaid(text: "It is there as before.", again: false)
        let cases: [(CleanupRemoving, String)] = [
            (removing(log), start), (removing(log, .running(row: "a", since: at, stop: .can)), start + " " + since),
            (removing(log, .running(row: "a", since: at, stop: .tooLate)), start + " " + since + " It can no longer be stopped."),
            (removing(log, .running(row: "a", since: at, stop: .asked)), start + " Stopping…"),
            (removing(log, said: ["a": again]), start + " " + CleanupRemoveWords.keptStarting),
            (removing(log, said: ["a": left], offers: ["b"]), start + " It is there as before."),
            // A new try is under way: what the last one said is over.
            (removing(log, .running(row: "a", since: at, stop: .can), said: ["a": again]), start + " " + since)]
        for still in [true, false] {
            for (removing, want) in cases {
                await on(page(three, still: still, removing: removing)) { host, _ in
                    let t = AXTreeSupport.poll(host) { self.has($0, want) }
                    XCTAssertTrue(self.has(t, want), want)
                }
            }
        }
        await on(page(three, removing: removing(log, said: ["a": again]))) { host, _ in
            self.press(host, "Try again… /Users/example/projects/a")
            XCTAssertEqual(log.asked, ["a"], "the question anew, and no look")
        }
        let kept = "Only one of c."
        await on(page(three, removing: removing(log, said: ["c": CleanupSaid(text: kept, again: false)]))) { host, _ in
            let t = AXTreeSupport.poll(host) { self.count($0, containing: kept) > 0 }
            XCTAssertTrue(self.has(t, "/Users/example/projects/c, Work copy, about 1.2 GB, last change 20 days ago. Only one of c."), "not said twice")
        }
    }

    /// #2978: off only where it is a look that would do nothing; the Stop of a look and the first Look stay.
    func testLookAgainIsOffWhileItWouldDoNothing() async {
        let states: [(CleanupModel.State, String, Bool)] = [
            (.notLooked, "Look", true), (.looking(since: at), "Stop", true), (.stopped, "Look again", false), (three, "Look again", false)]
        for still in [true, false] {
            for (state, name, stays) in states {
                for can in [true, false] {
                    var n = 0
                    await on(page(state, look: { n += 1 }, stop: { n += 1 }, still: still, canLook: can)) { host, _ in
                        let t = AXTreeSupport.poll(host) { self.buttons($0).contains(name) }
                        let node = t.first { !$0.ignored && $0.role == NSAccessibility.Role.button.rawValue && $0.names.first == name }
                        XCTAssertEqual(node?.enabled, can || stays, "\(name), \(can): \(node?.enabledFacts ?? "none")")
                        self.press(host, name)
                        XCTAssertEqual(n, can || stays ? 1 : 0, "\(name), \(can)")
                    }
                }
            }
        }
    }

    /// The button that opens the question can come where Stop was: the second click of a double click on Stop opens none.
    func testTheSecondClickOnStopAsksNothing() async throws {
        let log = Presses(), again = CleanupSaid(text: CleanupRemoveWords.refused(.stopped), again: true)
        try await on(page(three, removing: removing(log, said: ["a": again]))) { host, _ in
            _ = AXTreeSupport.poll(host) { _ in cleanupKeyViews(host).count == 2 }
            let b = try XCTUnwrap(cleanupKeyViews(host).first { $0.spoken.hasPrefix("Try again… ") })
            for (n, want) in [(2, [String]()), (1, ["a"])] {
                b.mouseDown(with: try self.click(n, .leftMouseDown, b))
                b.mouseUp(with: try self.click(n, .leftMouseUp, b))
                XCTAssertEqual(log.asked, want, "click \(n)")
            }
        }
    }

    func testRemovedBefore() async throws {
        let log = Presses(), t0 = Date(timeIntervalSince1970: 1_800_000_000), there = tempDir().appendingPathComponent("Trash \u{202E}one")
        try FileManager.default.createDirectory(at: there, withIntermediateDirectories: true)
        let command = "git -C '/Users/example/repo' worktree add -- '/Users/example/a\u{00A0}copy' 'fix-login'"
        func entry(_ id: String, _ kind: String, _ result: String, trash: String? = nil, back: String? = nil) -> CleanupRecord.Entry {
            CleanupRecord.Entry(start: .init(step: .start, id: id, time: t0, path: "/Users/example/" + id, kind: kind, bytes: 2_000_000, back: back),
                                end: .init(step: .end, id: id, time: t0, result: result, trash: trash))
        }
        let read = CleanupRecord.Read(entries: [entry("one", "work copy", "removed", back: command), entry("two", ".build", "trashed", trash: there.path)]
            + (0..<51).map { entry("more-\($0)", "target", "trashed") }, passedOver: 2)
        let past = CleanupPast(read), when = CleanupRemoveWords.when(t0), first = try XCTUnwrap(past.rows.first), back = try XCTUnwrap(first.back)
        XCTAssertNotEqual(back.exact, back.shown)
        let name = CleanupPageWords.past, tall = CGSize(width: 1400, height: 1000)
        for still in [true, false] {
            log.read = 0; log.copied = []; log.revealed = []
            try await on(page(three, still: still, removing: removing(log)), tall) { host, _ in
                var t = AXTreeSupport.poll(host) { self.has($0, name) }
                XCTAssertEqual(t.first { $0.reads(name) }?.value, "closed")
                XCTAssertEqual(log.read, 0, "nothing is read before it is opened")
                self.press(host, name)
                XCTAssertEqual(log.read, 1)
                t = AXTreeSupport.poll(host) { self.has($0, CleanupPageWords.reading) }
                XCTAssertTrue(self.has(t, CleanupPageWords.reading))
                host.rootView = self.page(self.three, still: still, removing: self.removing(log, past: past))
                let want = ["2 lines of the log could not be read and are not shown here.", "And 3 more.", back.shown,
                            "Work copy: /Users/example/one, about 2 MB. \(when). Removed by git.",
                            "Build folder (Swift): /Users/example/two, about 2 MB. \(when). Moved to the Trash. No command brings a build folder back; the next build makes a new one."]
                t = AXTreeSupport.poll(host) { t in want.allSatisfy { self.has(t, $0) } }
                for w in want { XCTAssertTrue(self.has(t, w), w) }
                XCTAssertEqual(self.count(t, containing: "\u{00A0}copy"), 0, "the sign that is not seen is not drawn")
                let shown = there.path.replacingOccurrences(of: "\u{202E}", with: "")
                XCTAssertEqual(self.buttons(t).filter { $0.hasPrefix("Show in Finder") || $0.hasPrefix("Copy") },
                               ["Copy: " + first.what, "Show in Finder: " + shown], "each only where there is something")
                self.press(host, "Copy: " + first.what)
                XCTAssertEqual(log.copied, [command], "the command as it is, not as it is drawn")
                XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, "Copied: " + first.what) }, "Copied: " + first.what))
                self.press(host, "Show in Finder: " + shown)
                XCTAssertEqual(log.revealed, [there.path])
                // What a removal adds is drawn at once.
                let later = CleanupPast(.init(entries: [entry("newest", "target", "trashed")]))
                host.rootView = self.page(self.three, still: still, removing: self.removing(log, past: later))
                t = AXTreeSupport.poll(host) { self.count($0, containing: "/Users/example/newest") == 1 }
                XCTAssertEqual(self.count(t, containing: "/Users/example/newest"), 1)
                XCTAssertEqual(self.count(t, containing: "/Users/example/one"), 0)
                self.press(host, name)
                t = AXTreeSupport.poll(host) { self.count($0, containing: "/Users/example/newest") == 0 }
                XCTAssertEqual(self.count(t, containing: "/Users/example/newest"), 0, "shut")
                XCTAssertEqual(log.read, 1)
            }
        }
        await on(page(.looked(at: at, CleanupList(rows: [])), removing: removing(log, past: CleanupPast(.init())))) { host, _ in
            self.press(host, name)
            XCTAssertTrue(self.has(AXTreeSupport.poll(host) { self.has($0, CleanupPageWords.nothingRemoved) }, CleanupPageWords.nothingRemoved))
        }
    }

    func testThePageAndTheExtensionSayThatThePersonRemoves() throws {
        XCTAssertEqual(CleanupPageWords.onlyReads, "It removes nothing by itself, only what you remove here, one by one.")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/ProsperApp/Resources/extensions/agentscleanup/extension.toml"), encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "removes nothing by itself").count, 4)
        XCTAssertFalse(text.contains("removes nothing.") || text.contains("reads only") || text.contains("removes nothing;"))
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
            ("nothing-unused", .looked(at: at, CleanupList(rows: sample.rows.filter { $0.group == .kept }))),
            ("main-folders", .looked(at: at, mostlyMain)), ("asked", three), ("running", three), ("begun", three), ("stopping", three), ("said", three)]
        let presses = Presses(), again = CleanupSaid(text: CleanupRemoveWords.keptStarting, again: true)   // #2972
        let removals = ["asked": removing(presses, .asking(question(1, "a"))), "running": removing(presses, .running(row: "a", since: at, stop: .can)),
                        "begun": removing(presses, .running(row: "a", since: at, stop: .tooLate)),
                        "stopping": removing(presses, .running(row: "a", since: at, stop: .asked)),
                        "said": removing(presses, said: ["a": again])]
        for (name, state) in states {
            for size in name == "looked" ? [wide, small] : [small] {
                var pictures = Set<Data>()
                for (look, palette, appearance, contrast) in looks {
                    ThemeRuntime.palette = palette
                    ThemeRuntime.increaseContrast = contrast
                    let (win, host) = AXTreeSupport.hosted(page(state, canLook: !["running", "begun", "stopping"].contains(name),
                                                                     removing: removals[name] ?? CleanupRemoving()), size)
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
                    if folder != nil, ["looked", "main-folders"].contains(name), let all = scroller(host)?.documentView {   // the kept ones and the end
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

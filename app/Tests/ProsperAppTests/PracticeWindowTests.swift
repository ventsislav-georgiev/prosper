import AppKit
import PracticeValues
@testable import ProcessLabPractice
@testable import ProcessMemoryCore
@testable import ProsperApp
import SwiftUI
import XCTest

/// #3556: the window of the practice program. It is hosted in windows that are never shown, with a made-up clock; "from outside" is a
/// plain store of this test at the place of a value.
@MainActor
final class PracticeWindowTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let us = Locale(identifier: "en_US")
    private static let all: [PracticeHappened] = [.nothing, .right, .wrongValue, .wrongEnd, .onlyCopy, .oneOfTwo, .other, .notHeld, .broken]

    /// The clock, the time and the calls of one model.
    @MainActor private final class Rig {
        var time: UInt64 = 1_000_000
        var ticks: [Int: @MainActor () -> Void] = [:]
        var clocks = 0
        var looks: [Int] = [], said: [String] = []
        var canStart = true
        private(set) var model: PracticeModel!

        init(real: Bool = true, look: @escaping @MainActor () -> PracticeLook = { PracticeLook() }) {
            var source = PracticeSource()
            let trueStart = source.start, trueLook = source.look
            source.start = { [unowned self] in canStart && (!real || trueStart($0, $1)) }
            source.look = { [unowned self] in
                looks.append($0)
                return real ? trueLook($0, $1) : look()
            }
            if !real { source.press = { _, _, _ in true } }
            model = PracticeModel(source: source, locale: PracticeWindowTests.us, now: { [unowned self] in time }, every: { [unowned self] run in
                clocks += 1
                let mine = clocks
                ticks[mine] = run
                return { [weak self] in self?.ticks[mine] = nil }
            })
            model.say = { [unowned self] in said.append($0) }
        }

        func tick(after ms: UInt64 = 250) {
            time += ms
            for run in Array(ticks.values) { run() }
        }
    }

    private func write<T: BitwiseCopyable>(_ value: T, _ step: Int32, _ which: Int32 = 0, plus: UInt64 = 0) throws {
        let at = practice_place(step, which)
        try XCTUnwrap(at == 0 ? nil : UnsafeMutableRawPointer(bitPattern: UInt(at + plus))).storeBytes(of: value, as: T.self)
    }

    // MARK: the view, never shown

    private func host(_ model: PracticeModel, _ size: NSSize, dark: Bool = true, still: Bool = true) -> NSWindow {
        let (window, page) = AXTreeSupport.hosted(PracticeView(model: model).environment(\._accessibilityReduceMotion, still), size)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        page.layoutSubtreeIfNeeded()
        let back = AXTreeSupport.axOn()
        addTeardownBlock { @MainActor in
            back()
            XCTAssertFalse(window.isVisible)
            window.contentView = nil
            window.close()
        }
        return window
    }

    /// One element as VoiceOver meets it.
    private struct Element { let object: NSObject, label: String, value: String, frame: NSRect, isSelected: Bool }

    private func elements(_ window: NSWindow) -> [Element] {
        var all: [Element] = []
        func read(_ object: NSObject, _ key: String) -> Any? { object.responds(to: Selector(key)) ? object.value(forKey: key) : nil }
        func text(_ it: Any?) -> String { it as? String ?? (it as? NSAttributedString)?.string ?? "" }
        func walk(_ object: NSObject, _ depth: Int) {
            guard depth < 60 else { return }
            let label = text(read(object, "accessibilityLabel")), title = text(read(object, "accessibilityTitle"))
            all.append(Element(object: object, label: label.isEmpty ? title : label, value: text(read(object, "accessibilityValue")),
                               frame: (read(object, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero,
                               isSelected: object.responds(to: Selector(("isAccessibilitySelected"))) && (object.value(forKey: "accessibilitySelected") as? NSNumber)?.boolValue == true))
            for child in read(object, "accessibilityChildren") as? [Any] ?? [] { if let child = child as? NSObject { walk(child, depth + 1) } }
        }
        if let page = window.contentView { walk(page, 0) }
        return all
    }

    /// Waits for the view to show it, never for a time.
    private func element(_ label: String, value: String? = nil, in window: NSWindow, line: UInt = #line) throws -> Element {
        let end = Date(timeIntervalSinceNow: 20)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if let found = elements(window).first(where: { $0.label == label && (value == nil || $0.value == value) }) { return found }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        } while Date() < end
        XCTFail("no \(label) \(value ?? ""): \(elements(window).map { "\($0.label)=\($0.value)" })", line: line)
        throw MemoryPracticeTests.Trouble(description: "no \(label)")
    }

    private func press(_ label: String, in window: NSWindow, line: UInt = #line) throws {
        let object = try element(label, in: window, line: line).object
        XCTAssertTrue(object.responds(to: Selector(("accessibilityPerformPress"))), label, line: line)
        object.perform(Selector(("accessibilityPerformPress")))
    }

    // MARK: words

    func testTheWordsOfTheLabAreTheLabsOwn() throws {
        typealias Ours = PracticeLabWords
        func control(_ it: ScanControl, isNew: Bool = false) -> String { ScanWords.name(it, isNew: isNew, takesBackNew: false).title }
        func source(_ file: String) throws -> String { try String(contentsOf: Self.appDir.appendingPathComponent("Sources/ProsperApp/ProcessLab/\(file)"), encoding: .utf8) }
        var checked: [String] = []
        for (ours, labs) in [
            (Ours.exactly, ScanWords.name(RuleKind.exact)), (Ours.unknown, ScanWords.name(RuleKind.unknown)), (Ours.down, ScanWords.name(RuleKind.down)),
            (Ours.up, ScanWords.name(RuleKind.up)), (Ours.same, ScanWords.name(RuleKind.same)),
            (Ours.first, control(.search)), (Ours.new, control(.search, isNew: true)), (Ours.next, control(.next)),
            (Ours.kind, control(.kind)), (Ours.hex, control(.hex)), (Ours.rounding, control(.rounding)),
            (Ours.float, ScanWords.name(ValueShape.float)), (Ours.double, ScanWords.name(ValueShape.double)), (Ours.whole8, ScanWords.name(ValueShape.whole8)),
            (Ours.several, ScanWords.name(ValueShape.together)), (Ours.text, ScanWords.name(ValueShape.text)),
            (Ours.still, KeptHoldWay.still.title), (Ours.address, KeptAddressWindow.item), (Ours.follow, KeptAddressWindow.follow), (Ours.asType, KeptWords.show(.usual)),
            (Ours.structure, ProcessLabStructures.addTitle), (Ours.differences, ProcessLabStructuresView.differencesTitle),
        ] {
            XCTAssertEqual(ours, labs)
            checked.append(ours)
        }
        // These stand in the lab where they are used.
        for (ours, file, place) in [
            (Ours.keep, "ProcessLabHitsTable.swift", "ProcessMenuItem(title: \"Keep\")"), (Ours.change, "ProcessLabHitsTable.swift", "ProcessMenuItem(title: \"Change Value\\u{2026}\")"),
            (Ours.hold, "KeptTableView.swift", "ProcessHeaderCell(textCell: \"Hold\")"), (Ours.showValue, "KeptTableView.swift", "addMenu(\"Show Value\","), (Ours.addStep, "KeptAddressWindow.swift", "NSButton(title: \"Add Step\""),
            (Ours.addresses, "ProcessLabStructuresView.swift", "ProcessButton(title: \"Addresses \\u{25BE}\")"),
            (Ours.group, "ProcessLabStructuresActs.swift", "below(\"Group\","), (Ours.newGroup, "ProcessLabStructuresActs.swift", "item(\"New Group\\u{2026}\")"),
        ] {
            XCTAssertTrue(try source(file).contains(place), "\(file): \(place)")
            XCTAssertTrue(place.replacingOccurrences(of: "\\u{2026}", with: "\u{2026}").contains("\"" + ours), ours)
            checked.append(ours)
        }
        XCTAssertEqual(checked.sorted(), Ours.all.sorted(), "each of them is compared")
    }

    func testEachWordInQuotesIsAWordOfTheLabAndEachButtonIsNamed() {
        let words = PracticeWords(locale: Self.us)
        var quoted: Set<String> = []
        for step in PracticeModel.steps {
            let texts = [PracticeWords.title(step), words.task(step)] + words.hint(step)
                + Self.all.flatMap { it in [false, true].map { words.happened(it, step: step, isDone: $0) } } + PracticeWords.buttons(step).map(words.did)
            for text in texts {
                XCTAssertFalse(text.isEmpty)
                XCTAssertFalse(text.contains("\u{2014}"), text)
                for found in text.matches(of: /\u{201C}([^\u{201D}]*)\u{201D}/) { quoted.insert(String(found.1)) }
            }
            XCTAssertGreaterThan(words.hint(step).count, 2)
            let told = words.task(step) + words.hint(step).joined()
            for button in PracticeWords.buttons(step) where step != 3 { XCTAssertTrue(told.contains(PracticeWords.name(button)), PracticeWords.name(button)) }
        }
        XCTAssertEqual(quoted.sorted(), PracticeLabWords.all.sorted(), "every word of the list is used, and no other is in quotes")
        XCTAssertEqual(Set(PracticeModel.steps.map(PracticeWords.title)).count, Int(PRACTICE_STEPS))
        XCTAssertTrue(words.task(1).contains("1,000"))
        XCTAssertTrue(PracticeWords(locale: Locale(identifier: "de_DE")).task(1).contains("1.000"), "as this Mac writes numbers")
    }

    func testAnyNumberAndAnyBytesCanBeShown() {
        let words = PracticeWords(locale: Self.us)
        XCTAssertEqual([Double.nan, .signalingNaN, .infinity, -.infinity, 72.5, 0, 499.996, 1e300, -2.5e-9].map(words.decimal),
                       ["not a number", "not a number", "endless", "minus endless", "72.5", "0", "499.996", "1E300", "-2.5E-9"])
        for odd in [Double.greatestFiniteMagnitude, -.greatestFiniteMagnitude, .leastNonzeroMagnitude, -0.0, Double(Float.greatestFiniteMagnitude)] {
            XCTAssertTrue((1...12).contains(words.decimal(odd).count), words.decimal(odd))
        }
        XCTAssertEqual(words.number(.min), "-9,223,372,036,854,775,808")
        XCTAssertEqual([1, 2, 0, -5].map(words.group), ["Yours", "Not yours", "Group 0", "Group -5"])
        func text(_ text: String) -> String { PracticeWords.text(Array(text.utf8)) }
        XCTAssertEqual(text("opened\0closed"), "opened")
        XCTAssertEqual([text(""), text("   ")], ["(empty)", "(empty)"])
        XCTAssertEqual(text("a\nb\u{202E}c\u{200B}"), "a\u{FFFD}b\u{FFFD}c\u{FFFD}", "no new line, nothing that turns the line around")
        XCTAssertEqual(text("o" + String(repeating: "\u{301}", count: 15)).unicodeScalars.count, 3)
        XCTAssertEqual(PracticeWords.text([0xFF, 0x41]), "\u{FFFD}A")
        XCTAssertFalse(PracticeWords.text([UInt8](repeating: 0xFF, count: 33)).isEmpty)
    }

    /// Also through the model: what stands in memory can be anything.
    func testEachStepShowsWhateverItIsGiven() {
        var look = PracticeLook()
        let rig = Rig(real: false) { look }
        let wholes: [Int64] = [.min, -1, 0, .max], reals: [Double] = [.nan, .infinity, -.infinity, 1e-310]
        for step in PracticeModel.steps {
            rig.model.open(step)
            for (whole, real) in zip(wholes, reals) {
                look.whole = (whole, whole, whole, whole)
                look.real = (real, real, real, real)
                withUnsafeMutableBytes(of: &look.text) { $0.initializeMemory(as: UInt8.self, repeating: UInt8(truncatingIfNeeded: whole)) }
                for it in Self.all {
                    look.happened = it
                    rig.model.startAgain()
                    XCTAssertFalse(rig.model.shown.happened.isEmpty)
                    if step == 2, case .bar(let share, _) = rig.model.shown.thing { XCTAssertTrue((0...1).contains(share)) }
                }
            }
        }
    }

    // MARK: when it looks

    func testItLooksFourTimesASecondAndOnlyWhileItCanBeSeen() {
        let rig = Rig(real: false), model = rig.model!
        XCTAssertEqual(PracticeModel.pause, 0.25)
        XCTAssertEqual(rig.looks, [1], "once, so that there is something to show")
        XCTAssertEqual(rig.ticks.count, 0, "no clock before it is seen")
        let page = PracticeWindow(model: model)
        defer { page.window.close() }
        XCTAssertFalse(page.isSeen(page.window), "never shown")
        var isSeen = true
        page.isSeen = { _ in isSeen }
        func turn(_ now: Bool) {
            isSeen = now
            page.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification))
        }
        turn(true)
        XCTAssertEqual(rig.looks.count, 2, "at once")
        turn(true)
        XCTAssertEqual(rig.ticks.count, 1, "one clock")
        rig.tick(); rig.tick()
        XCTAssertEqual(rig.looks.count, 4)
        turn(false)
        for _ in 0..<5 { rig.tick() }
        XCTAssertEqual(rig.looks.count, 4, "covered, it does not look")
        XCTAssertEqual(rig.ticks.count, 0)
        turn(true)
        model.open(5)
        rig.looks = []
        rig.tick()
        XCTAssertEqual(rig.looks, [5], "the open step alone")
        page.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(rig.ticks.count, 0, "closed")
    }

    func testTheRealClockStops() async {
        var runs = 0
        let stop = PracticeModel.timer { runs += 1 }
        while runs < 2 { try? await Task.sleep(for: .milliseconds(20)) }
        stop()
        let then = runs
        try? await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(runs, then)
    }

    func testWhileNobodySeesItTheAirStaysWhereItIs() throws {
        let rig = Rig()
        rig.model.open(4)
        rig.model.isSeen = true
        for _ in 0..<3 { rig.tick(after: 1_000) }
        guard case .values(let before) = rig.model.shown.thing else { return XCTFail() }
        XCTAssertEqual(before.first, .init(name: "Air", text: "57"))
        rig.model.isSeen = false
        for _ in 0..<9 { rig.tick(after: 1_000) }
        rig.model.isSeen = true
        guard case .values(let after) = rig.model.shown.thing else { return XCTFail() }
        XCTAssertTrue(["57", "56"].contains(after.first?.text), "one second at most: \(after)")
        XCTAssertEqual(rig.said, [], "the air is not spoken")
        rig.model.isSeen = false
    }

    func testTheAirIsSpokenOnlyAtTheEnd() throws {
        let rig = Rig()
        rig.model.open(4)
        rig.model.isSeen = true
        defer { rig.model.isSeen = false }
        rig.tick(after: 1_000)   // 60 over 60 is no change
        try write(Int32(60), 4)
        rig.tick(after: 1_000)
        XCTAssertEqual(rig.model.shown.happened, "Changed from outside. Keep holding it.")
        rig.tick(after: 1_000)
        XCTAssertEqual(rig.model.shown.happened, "It went down again. Counting starts anew.")
        XCTAssertEqual(rig.said, [])
        for _ in 0..<12 {
            try write(Int32(60), 4)
            rig.tick(after: 1_000)
        }
        XCTAssertEqual(rig.said, ["Done. It was held ten times in a row."])
    }

    // MARK: each step, through the buttons of the view

    func testEachStepIsPressedDoneAndStartedAgainThroughTheView() throws {
        let rig = Rig(), model = rig.model!, window = host(model, PracticeSize.usual.usualWindow)
        model.isSeen = true
        defer { model.isSeen = false }
        // In another order than they stand.
        for step in [3, 1, 2, 4, 5, 6, 7, 8, 9] {
            let name = "Step \(step), \(PracticeWords.title(step))"
            try press(name, in: window)
            XCTAssertEqual(model.step, step)
            XCTAssertEqual(try element(name, value: "Not done", in: window).isSelected, true)
            for button in PracticeWords.buttons(step) where button != .moveFive {
                try press(PracticeWords.name(button), in: window)
                XCTAssertEqual(model.shown.happened, model.words.did(button))
                _ = try element("What happened, \(model.words.did(button))", in: window)
            }
            XCTAssertFalse(model.done.contains(step))
            switch step {
            case 1: try write(Int32(1_000), 1)
            case 2: try write(Int32(5_000), 2)
            case 3:
                try write(Float(500), 3)
                rig.tick()
                XCTAssertEqual(model.shown.happened, "One of the two is right. The other one is still missing.")
                try write(500.0, 3, 1)
            case 4:
                rig.tick(after: 1_000)   // 60 over 60 is no change
                for _ in 0..<9 {
                    try write(Int32(60), 4)
                    rig.tick(after: 1_000)
                }
                XCTAssertFalse(model.done.contains(4))
                try write(Int32(60), 4)
                rig.time += 1_000
            case 5: try write(Int32(99), 5, 0, plus: 4)
            case 6: for (at, byte) in "opened".utf8.enumerated() { try write(byte, 6, 0, plus: UInt64(at)) }
            case 7:
                for which: Int32 in [0, 1] { try write(Int32(9_000), 7, which) }
                rig.tick()
                XCTAssertFalse(model.done.contains(7), "only Check compares")
                try press("Check", in: window)
            case 8:
                try press("Move Five Times", in: window)
                try press("Move", in: window)
                XCTAssertEqual(model.shown.happened, PracticeWords.moving)
                for _ in 0..<4 {
                    try write(Int32(777), 8, 2)
                    rig.tick(after: 2_000)
                }
                XCTAssertFalse(model.done.contains(8))
                try write(Int32(777), 8, 2)
                rig.time += 2_000
            default: try write(Int32(1), 9, 2, plus: 16)
            }
            rig.tick()
            XCTAssertTrue(model.done.contains(step), "step \(step): \(model.shown)")
            XCTAssertEqual(model.shown.happened, model.words.happened(.right, step: step, isDone: true))
            XCTAssertEqual(rig.said.last?.hasPrefix("Done. "), true)
            _ = try element(name, value: "Done", in: window)
            try press("Show a Hint", in: window)
            _ = try element("Hide the Hint", in: window)
            try press("Start This Step Again", in: window)
            _ = try element(name, value: "Not done", in: window)
            XCTAssertEqual(model.shown.happened, "Nothing yet.")
            // Left as done, so that the tick is seen to stay.
            if step == 1 {
                try write(Int32(1_000), 1)
                rig.tick()
            }
        }
        XCTAssertEqual(model.done, [1], "another step takes no tick away")
        XCTAssertFalse(model.isHintOpen == false, "the hint of the open step stands open")
        model.open(1)
        XCTAssertFalse(model.isHintOpen, "closed at first")
        XCTAssertTrue(model.shown.isDone)
    }

    func testABrokenWayAndAStepThatCannotStartHaveTheirSentence() throws {
        let rig = Rig(), window = host(rig.model, PracticeSize.usual.usualWindow)
        rig.model.open(8)
        try write(UInt64(8), 8)
        try press("Move", in: window)
        XCTAssertEqual(rig.model.shown.happened, "The way to the value is broken. Choose Start This Step Again.")
        XCTAssertEqual(rig.said.last, rig.model.shown.happened)
        rig.canStart = false
        try press("Start This Step Again", in: window)
        XCTAssertEqual(rig.model.shown.happened, "This step could not be started. Choose Start This Step Again.")
        rig.canStart = true
        try press("Start This Step Again", in: window)
        XCTAssertEqual(rig.model.shown.happened, "Nothing yet.")
    }

    // MARK: VoiceOver

    func testTheBarSaysWhichWayItWentAndNeverItsNumber() throws {
        let rig = Rig(), model = rig.model!, window = host(model, PracticeSize.usual.usualWindow)
        model.open(2)
        _ = try element("Bar, not changed yet", in: window)
        try write(Int32(200), 2)
        rig.model.startAgain()
        for (button, value) in [("Hit", "lower than before"), ("Nothing", "same as before"), ("Rest", "higher than before")] {
            try press(button, in: window)
            _ = try element("Bar, \(value)", in: window)
            XCTAssertEqual(rig.said.last, "Bar, \(value).")
        }
        model.isSeen = true
        try write(Int32(5_000), 2)
        rig.tick()
        model.isSeen = false
        _ = try element("Bar, higher than before", in: window)
        XCTAssertTrue(model.done.contains(2))
        let task = model.words.task(2)
        let told = elements(window).flatMap { [$0.label, $0.value] }.filter { !$0.contains(task) && !$0.hasPrefix("Step ") } + rig.said
        XCTAssertGreaterThan(told.filter { !$0.isEmpty }.count, 8)
        for text in told { XCTAssertFalse(text.contains(where: \.isNumber), text) }
    }

    func testVoiceOverHearsEachValue() throws {
        let rig = Rig(), window = host(rig.model, PracticeSize.usual.usualWindow)
        for (step, label, value) in [(1, "Points", "100"), (3, "Fuel", "41.25"), (4, "Held", "0 of 10"), (5, "Middle", "30"), (6, "Sign", "closed"), (7, "Coins", "184,250"),
                                     (8, "Moves", "0 of 5"), (9, "Cleo", "Energy 97.75, Not yours")] {
            rig.model.open(step)
            _ = try element("\(label), \(value)", in: window)
            _ = try element(PracticeWords.title(step), in: window)
        }
    }

    // MARK: looks

    func testEachPairOfColoursCanBeRead() {
        for (name, colors) in [("dark", PracticeColors.dark), ("light", .light)] {
            for pair in colors.pairs {
                XCTAssertGreaterThanOrEqual(ThemeContrastTests.contrast(NSColor(pair.front.color), on: NSColor(pair.back.color)), pair.least, "\(name): \(pair.name)")
            }
        }
        XCTAssertEqual(PracticeColors.of(.light).ground, PracticeColors.light.ground)
        XCTAssertEqual(PracticeColors.of(.dark).ground, PracticeColors.dark.ground)
    }

    /// At the smallest window of each text size, with the hint open: nothing leaves its side, and the step scrolls.
    func testNothingIsCutAtFiveSizes() throws {
        for size in PracticeSize.allCases {
            let rig = Rig(), model = rig.model!, room = size.smallestWindow
            model.set(size)
            let window = host(model, room, dark: size.rawValue.isMultiple(of: 2), still: size != .usual), page = window.convertToScreen(NSRect(origin: .zero, size: room))
            let border = page.minX + 200 * size.scale
            for step in PracticeModel.steps {
                model.open(step)
                model.switchHint()
                _ = try element("Hide the Hint", in: window)
                _ = try element("Step \(step), \(PracticeWords.title(step))", in: window)
                let all = elements(window).filter { !$0.label.isEmpty || !$0.value.isEmpty }
                XCTAssertGreaterThan(all.count, 15)
                for one in all where one.frame.width > 0 {
                    let side = one.label.hasPrefix("Step ") ? page.minX...border : page.minX...page.maxX
                    XCTAssertTrue(side.contains(one.frame.minX) && one.frame.maxX <= side.upperBound + 0.5, "\(size) \(step) \(one.label) \(one.frame) in \(side)")
                }
                var scrolls: [NSScrollView] = []
                func find(_ view: NSView) { if let it = view as? NSScrollView { scrolls.append(it) } else { view.subviews.forEach(find) } }
                find(try XCTUnwrap(window.contentView))
                XCTAssertEqual(scrolls.count, 2)
                for scroll in scrolls {
                    XCTAssertLessThanOrEqual(scroll.documentView?.frame.width ?? .infinity, scroll.contentView.bounds.width + 0.5, "\(size) \(step)")
                }
                XCTAssertTrue(scrolls.contains { ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height }, "\(size) \(step) scrolls")
            }
        }
    }

    // MARK: window, menus, program

    private func run(_ item: NSMenuItem?, line: UInt = #line) throws {
        let item = try XCTUnwrap(item, line: line)
        _ = (item.target as? NSObject)?.perform(try XCTUnwrap(item.action), with: item)
    }

    func testEverythingIsInTheMenusToo() throws {
        let rig = Rig(), page = PracticeWindow(model: rig.model)
        defer { page.window.close() }
        let bar = page.menus()
        func menu(_ title: String) throws -> NSMenu {
            let menu = try XCTUnwrap(bar.items.first { $0.submenu?.title == title }?.submenu)
            if menu.delegate != nil { page.menuNeedsUpdate(menu) }
            return menu
        }
        func item(_ title: String, in name: String) throws -> NSMenuItem? { try menu(name).items.first { $0.title == title } }
        XCTAssertEqual(try ["1", "9"].map { key in try menu("Step").items.last { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command }?.title },
                       ["1. A number you can see", "9. Two groups"])
        for step in PracticeModel.steps {
            try run(item("\(step). \(PracticeWords.title(step))", in: "Step"))
            XCTAssertEqual(rig.model.step, step)
            XCTAssertEqual(try item("\(step). \(PracticeWords.title(step))", in: "Step")?.state, .on)
            for button in PracticeWords.buttons(step) {
                try run(item(PracticeWords.name(button), in: "Step"))
                XCTAssertEqual(rig.model.shown.happened, rig.model.words.did(button))
            }
            try run(item("Start This Step Again", in: "Step"))
            XCTAssertEqual(rig.model.shown.happened, "Nothing yet.")
        }
        try run(item("Show a Hint", in: "Step"))
        XCTAssertTrue(rig.model.isHintOpen)

        XCTAssertEqual(rig.model.size, .usual)
        XCTAssertEqual(try menu("View").items.filter { !$0.keyEquivalent.isEmpty }.map(\.keyEquivalent), ["+", "=", "-"])
        let top = page.window.frame.maxY
        for size in [PracticeSize.large, .larger, .largest, .largest] {
            try run(item("Larger Text", in: "View"))
            XCTAssertEqual(rig.model.size, size)
            XCTAssertEqual(page.window.contentMinSize, size.smallestWindow)
            XCTAssertGreaterThanOrEqual(page.window.contentLayoutRect.width, size.smallestWindow.width)
        }
        XCTAssertLessThanOrEqual(page.window.frame.maxY, top + 1, "whole points")
        for size in [PracticeSize.larger, .large, .usual, .small, .small] {
            try run(item("Smaller Text", in: "View"))
            XCTAssertEqual(rig.model.size, size)
        }
        for size in PracticeSize.allCases {
            try run(item("\(size.title) Text Size", in: "View"))
            XCTAssertEqual(rig.model.size, size)
            XCTAssertEqual(try item("\(size.title) Text Size", in: "View")?.state, .on)
        }
        XCTAssertEqual(try item("Close", in: "Window")?.keyEquivalent, "w")
        XCTAssertEqual(try item("Quit Process Lab Practice", in: "Process Lab Practice")?.keyEquivalent, "q")
    }

    func testItOpensOneWindowWithoutTakingTheKeyboardAndEndsWithIt() {
        let program = PracticeProgram()
        var shown: [NSWindow] = []
        program.show = { shown.append($0) }
        let page = program.open()
        defer { page.window.close() }
        XCTAssertEqual(shown.count, 1)
        XCTAssertTrue(shown.first === page.window)
        XCTAssertFalse(page.window.isVisible)
        XCTAssertFalse(page.window.isRestorable)
        XCTAssertEqual(page.window.frameAutosaveName, "")
        XCTAssertTrue(program.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
        page.place(in: NSRect(x: 10, y: 20, width: 1_400, height: 400))
        XCTAssertEqual([page.window.frame.maxX, page.window.frame.height], [1_410, 400], "at the right edge, whole on the screen")
        for (bundle, may) in [("eu.illegible.processlab-practice", true), ("eu.illegible.prosper", false), ("", false), (nil, false)] as [(String?, Bool)] {
            XCTAssertEqual(PracticeProgram.mayRun(bundle), may)
        }
    }

    // MARK: what it is made of

    private static let targets = ["ProcessLabPractice", "ProcessLabPracticeApp"]

    func testItLinksNothingOfProsperAndIsInNoOtherManifest() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name: "ProcessLabPractice",\s*dependencies: \["PracticeValues"\]\s*\)/#))
        XCTAssertNotNil(app.firstMatch(of: #/\.executableTarget\(\s*name: "ProcessLabPracticeApp",\s*dependencies: \["ProcessLabPractice"\]\s*\)/#))
        XCTAssertEqual(app.components(separatedBy: #""ProcessLabPractice""#).count - 1, 3, "its own name, the program and the tests")
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessLabPractice") || root.contains("PracticeValues"))
    }

    func testItsSourcesNameNoFileNetworkClipboardOrSetting() throws {
        var files = 0
        for target in Self.targets {
            for file in try FileManager.default.contentsOfDirectory(at: Self.appDir.appendingPathComponent("Sources/\(target)"), includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
                files += 1
                let code = try String(contentsOf: file, encoding: .utf8)
                XCTAssertEqual(Set(ImportScan.modules(in: code)).subtracting(["AppKit", "Foundation", "PracticeValues", "ProcessLabPractice", "SwiftUI"]), [], file.lastPathComponent)
                for word in ["Pasteboard", "UserDefaults", "AppStorage", "SceneStorage", "FileManager", "FileHandle", "URL", "Process(", "CommandLine", "arguments", "environment[", "readLine",
                             "dlopen", "TextField", "TextEditor", "onDrop", "registerForDraggedTypes", "textSelection", "NSWorkspace", "AppleScript", "AppleEvent", "servicesProvider", "print(",
                             "NSLog", "Logger", "AutosaveName", "activate(", "makeKey", "orderFrontRegardless", ".preferredColorScheme", "NSAppearance("] {
                    XCTAssertFalse(code.contains(word), "\(file.lastPathComponent): \(word)")
                }
            }
        }
        XCTAssertEqual(files, 6)
    }

    private var program: URL { Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ProcessLabPracticeApp") }

    /// What the built program takes from macOS. A release build is for the one who bundles it.
    func testTheBuiltProgramTakesNothingForbiddenFromMacOS() throws {
        let child = Process(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/nm")
        child.arguments = ["-u", "-j", program.path]
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        let names = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertTrue(names.contains("_OBJC_CLASS_$_NSWindow") && names.contains { $0.hasPrefix("_mach_vm_read") }, "the list was read: \(names.count)")
        let exact: Set<String> = ["_open", "_openat", "_fopen", "_creat", "_read", "_write", "_mmap", "_unlink", "_rename", "_mkdir", "_socket", "_connect", "_bind", "_listen", "_sendto", "_getaddrinfo",
                                  "_fork", "_execve", "_execv", "_execvp", "_system", "_popen", "_dlopen", "_dlsym", "_getenv", "_task_for_pid", "_task_read_for_pid", "_mach_msg", "_mach_msg_overwrite",
                                  "_mach_vm_write", "_mach_port_allocate", "_mach_port_insert_right", "_bootstrap_look_up", "_bootstrap_check_in", "_bootstrap_register", "_ptrace", "_kill", "_CFPreferencesSetValue"]
        let begins = ["_posix_spawn", "_xpc_", "_nw_", "_CFSocket", "_CFStream", "_CFPreferences", "_CGEvent", "_AXUIElement", "_AEDesc", "_AESend", "_Sec", "_shm_", "_sem_open"]
        let classes = ["NSPasteboard", "NSUserDefaults", "NSTask", "NSWorkspace", "NSFileManager", "NSFileHandle", "NSURL", "NSXPC", "NSAppleScript", "NSAppleEvent", "NSOpenPanel", "NSSavePanel", "NSTextField",
                       "NSTextView", "NSDistributedNotificationCenter", "NSNetService"]
        let found = names.filter { name in exact.contains(name) || begins.contains { name.hasPrefix($0) } || classes.contains { name.hasPrefix("_OBJC_CLASS_$_" + $0) } }
        XCTAssertEqual(found, [])
    }

    /// Alone, and beside another program in a bundle that is not its own. It gets words it does not know, and says nothing.
    func testWithoutItsOwnBundleItEndsAtOnce() throws {
        let app = tempDir().appendingPathComponent("Example.app/Contents"), inside = app.appendingPathComponent("MacOS/ProcessLabPractice")
        try FileManager.default.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: program, to: inside)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.shop", "CFBundleExecutable": "Shop", "CFBundlePackageType": "APPL"], format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        for file in [program, inside] {
            let child = Process(), output = Pipe(), ended = DispatchSemaphore(value: 0)
            (child.executableURL, child.arguments) = (file, ["lesson", "1"])
            (child.standardInput, child.standardOutput, child.standardError) = (FileHandle.nullDevice, output, output)
            child.terminationHandler = { _ in ended.signal() }
            try child.run()
            if ended.wait(timeout: .now() + 60) == .timedOut {
                child.terminate()
                XCTFail("\(file.lastPathComponent) did not end")
            }
            XCTAssertEqual(child.terminationStatus, 0)
            XCTAssertEqual(output.fileHandleForReading.readDataToEndOfFile().count, 0)
        }
    }
}

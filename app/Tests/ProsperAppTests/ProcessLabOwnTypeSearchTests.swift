import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import SwiftUI
import XCTest

/// #3589: a value type of one's own as the kind of a search: what goes out, what can be chosen, and how the results stand there.
@MainActor
final class ProcessLabOwnTypeSearchTests: XCTestCase {
    private static let us = Locale(identifier: "en_US"), german = Locale(identifier: "de_DE"), plain = Locale(identifier: "en_US_POSIX")

    private func made(_ name: String, _ type: ValueType = .int32, _ formula: String = "value / 8", isTurned: Bool = false, id: UUID = UUID()) throws -> OwnType {
        try OwnType(id: id, name: name, type: type, isTurned: isTurned, formula: formula)
    }
    private func opened(_ types: [OwnType], _ events: ScanEvent..., locale: Locale = us) -> ScanPanel {
        var panel = ScanPanel(locale: locale)
        for event in [.program(.opened), .ownTypes(types)] + (types.first.map { [.ownType($0.id)] } ?? []) + events { _ = panel.handle(event) }
        return panel
    }
    /// The search that is running has found so many.
    private func finish(_ panel: inout ScanPanel, _ found: Int = 9) {
        guard case .searching(let search) = panel.phase else { return XCTFail("no search runs") }
        _ = panel.handle(.finished(search.number, .done(found: found)))
    }
    private func bytes<T>(_ values: [T]) -> [UInt8] { values.withUnsafeBytes(Array.init) }

    // MARK: what goes out

    /// The rule as the tool reads it out of the texts that are sent.
    private func heard(_ order: ScanOrder?, _ panel: ScanPanel) throws -> ScanRule {
        let rule: ScanRule
        switch order {
        case .first(_, let one, _, _), .next(_, let one, _, _, _, _): rule = one
        default: throw XCTSkip("no order")
        }
        let sent = MemorySearch(rule, step: rule.type.size, area: try panel.fields.area(), fields: panel.fields, locale: panel.locale)
        if rule.kind == .formula { return try ScanRule(formula: sent.first, for: .number(rule.type)) }
        return try ScanRule(rule.kind, type: rule.type, text: sent.first, secondText: sent.second, isNot: rule.isNot, rounding: rule.rounding, locale: Self.plain)
    }

    private struct Ask {
        let rule: RuleKind, first: Double?, second: Double?, isNot: Bool
        func fits(_ now: Double?, _ old: Double?, isSame: Bool) -> Bool {
            switch rule {
            case .unknown: return true
            case .same: return isSame
            case .changed: return !isSame
            default: break
            }
            guard let now else { return false }
            if rule == .up || rule == .down {
                guard let old else { return false }
                return (rule == .up ? now > old : now < old) != isNot
            }
            guard let first else { return false }
            let second = second ?? first
            let fits = switch rule {
            case .exact: now == first
            case .more: now > first
            case .less: now < first
            default: now >= min(first, second) && now <= max(first, second)
            }
            return fits != isNot
        }
    }

    /// Each rule that is offered, by way of the panel and of the texts that are sent, against a plain loop over the shown values.
    private func compare<T: FixedWidthInteger>(_ type: OwnType, _ now: [T], _ old: [T], _ first: String, _ second: String, locale: Locale) throws {
        func lie(_ values: [T]) -> [UInt8] { bytes(type.isTurned ? values.map(\.byteSwapped) : values) }
        func shown(_ values: [T]) -> [Double?] {
            values.map { one in (try? type.text(lie([one]), locale: Self.plain)).flatMap(Double.init) }
        }
        func number(_ text: String) -> Double? { Double(text.replacingOccurrences(of: ",", with: ".")) }
        let nowBytes = lie(now), oldBytes = lie(old), nowShown = shown(now), oldShown = shown(old)
        for isFirst in [true, false] {
            var start = opened([type], .rule(.unknown), locale: locale)
            if !isFirst {
                XCTAssertNotNil(start.handle(.search))
                finish(&start)
            }
            XCTAssertEqual(start.rules, isFirst ? [.exact, .more, .less, .between, .unknown] : [.exact, .more, .less, .between, .same, .changed, .up, .down])
            for rule in start.rules {
                for isNot in rule.takesNot ? [false, true] : [false] {
                    var panel = start
                    for event in [.rule(rule), .value(first), .secondValue(second), .not(isNot)] as [ScanEvent] { _ = panel.handle(event) }
                    XCTAssertEqual(panel.fields.isNot, isNot)
                    let what = "\(type.formula), turned \(type.isTurned), \(rule), not \(isNot), first \(isFirst)"
                    let order = panel.handle(isFirst ? .search : .next)
                    XCTAssertNotNil(order, "\(what): \(panel.look(isFirst ? .search : .next).reason ?? "")")
                    guard order != nil else { continue }
                    let asked = try heard(order, panel), ask = Ask(rule: rule, first: number(first), second: rule == .between ? number(second) : nil, isNot: isNot)
                    var hits = PieceHits()
                    try nowBytes.withUnsafeBytes { now in try oldBytes.withUnsafeBytes { try PieceCompare.run(asked, piece: now, old: $0, step: nil, into: &hits) } }
                    let wanted = now.indices.filter { ask.fits(nowShown[$0], oldShown[$0], isSame: now[$0] == old[$0]) }
                    XCTAssertEqual(hits.offsets().map { $0 / MemoryLayout<T>.size }, wanted, what)
                }
            }
        }
    }

    func testEachRuleFindsWhatAPlainLoopOverTheShownValuesFinds() throws {
        let now: [Int16] = [0, 1, 7, 8, 28, 56, 57, 63, 64, 96, 97, 103, 104, -1, -8, -96, 800, 1000, .max, .min, 12, 24]
        let old: [Int16] = [0, 2, 7, 0, 29, 48, 64, 63, 60, 96, 90, 96, 112, 1, -16, -96, 0, 2000, .min, .max, 12, 25]
        for isTurned in [false, true] {
            try compare(made("Health", .int16, "value / 8", isTurned: isTurned), now, old, "12", "7", locale: Self.us)
            // Nought has no answer; goes both up and down.
            try compare(made("Share", .int16, "1000 / value", isTurned: isTurned), now, old, "125", "17", locale: Self.us)
            try compare(made("Half", .int16, "value / 2.0", isTurned: isTurned), now, old, "3,5", "48,5", locale: Self.german)
        }
    }

    func testWhatIsTypedIsReadAsThePersonTypesItAndSentForEveryMac() throws {
        let type = try made("Litres", .double, "value * 2")
        var panel = opened([type], .rule(.between), .value("1,5"), .secondValue("3,5"), locale: Self.german)
        let order = panel.handle(.search)
        guard case .first(_, let rule, let step, let area)? = order else { return XCTFail("no search") }
        XCTAssertEqual(rule.own?.type, type)
        XCTAssertEqual(step, 8)
        let sent = MemorySearch(rule, step: step, area: area, fields: panel.fields, locale: panel.locale)
        XCTAssertEqual([sent.first, sent.second], ["0.75", "1.75"])
        XCTAssertEqual(rule.subject, .number(.double), "the tool hears of no type")
        _ = panel.handle(.program(.opened))
        for event in [.rule(.exact), .value("1.5x")] as [ScanEvent] { _ = panel.handle(event) }
        XCTAssertEqual(panel.note(.value)?.text, "This is not a number.")
    }

    // MARK: what can be chosen

    func testARuleThatTheTypeCannotIsGreyWithItsReason() throws {
        let type = try made("Health")
        var panel = opened([type], .value("12"))
        XCTAssertEqual(panel.allRules.filter { !panel.rules.contains($0) }, [.formula])
        XCTAssertNil(panel.handle(.rule(.formula)))
        XCTAssertEqual(panel.fields.rule, .exact)
        XCTAssertEqual(panel.ownHelp, panel.whyNot(.formula))
        XCTAssertEqual(panel.look(.hex).reason, OwnTypeWords.notHex)
        XCTAssertEqual(panel.look(.sign).reason, OwnTypeWords.hasSign)
        XCTAssertFalse(panel.look(.percent).isThere)
        XCTAssertNotNil(panel.handle(.search))
        finish(&panel)
        XCTAssertEqual(panel.allRules.filter { !panel.rules.contains($0) }, [.upBy, .downBy, .formula])
        XCTAssertEqual(panel.whyNot(.upBy), panel.whyNot(.downBy))
        XCTAssertNil(panel.handle(.rule(.between)))
        XCTAssertEqual(panel.look(.percent).reason, OwnTypeWords.notPercent)
        XCTAssertEqual(panel.ownHelp?.components(separatedBy: "do not work").count, 2, "said once: \(panel.ownHelp ?? "")")
        // With the usual kinds nothing is grey.
        let usual = opened([])
        XCTAssertEqual(usual.rules, usual.allRules)
        XCTAssertNil(usual.ownHelp)
        // Comparing with another search goes as with numbers.
        XCTAssertNil(panel.handle(.rule(.up)))
        XCTAssertTrue(panel.look(.base).isOn)
    }

    func testATurnedDecimalCanOnlyBeLookedAtAsAWhole() throws {
        let type = try made("Speed", .float, "value * 2", isTurned: true)
        var panel = opened([type])
        XCTAssertEqual(panel.rules, [.unknown])
        XCTAssertEqual(panel.fields.rule, .unknown, "the first that can be chosen")
        XCTAssertEqual(panel.whyNot(.exact), OwnTypeWords.search(.turnedDecimal))
        XCTAssertNotNil(panel.handle(.search))
        finish(&panel)
        XCTAssertEqual(panel.rules, [.same, .changed])
        XCTAssertNotNil(panel.handle(.next))
    }

    func testAFaultStandsUnderItsField() throws {
        let type = try made("Eight", .int8, "value * 8")
        var panel = opened([type], .rule(.between), .value("12"), .secondValue("x"))
        XCTAssertNil(panel.note(.value))
        XCTAssertEqual(panel.note(.secondValue)?.text, "This is not a number.")
        XCTAssertNil(panel.note(.secondValue)?.offer)
        for event in [.value("9"), .secondValue("10")] as [ScanEvent] { XCTAssertNil(panel.handle(event)) }
        XCTAssertEqual(panel.note(.value)?.text, OwnTypeWords.search(.neverShown, .between))
        XCTAssertNil(panel.note(.secondValue))
        XCTAssertNil(panel.handle(.rule(.exact)))
        XCTAssertEqual(panel.note(.value)?.text, OwnTypeWords.search(.neverShown))
        XCTAssertEqual(panel.look(.search).reason, panel.note(.value)?.text)
        XCTAssertNil(panel.handle(.search))
        XCTAssertNil(panel.handle(.value("16")))
        XCTAssertNil(panel.note(.value))
        XCTAssertNotNil(panel.handle(.search))
        // A short range that reads, though a byte holds no 1,000.
        var wide = opened([try made("More", .int8, "value + 1000")], .value("1005"))
        XCTAssertNil(wide.note(.value))
        XCTAssertNotNil(wide.handle(.search))
    }

    // MARK: the type goes or changes

    func testATypeThatGoesOrIsRenamedWhileChosenGivesTheUsualKindBack() throws {
        let type = try made("Health", .uint8), renamed = try made("Life", .uint8, id: type.id)
        for (now, words) in [([], "\u{201C}Health\u{201D} was deleted, so the kind is \u{201C}Whole number, 4 bytes\u{201D} again."),
                             ([renamed], "\u{201C}Health\u{201D} is called \u{201C}Life\u{201D} now, so the kind is \u{201C}Whole number, 4 bytes\u{201D} again.")] {
            var panel = opened([type], .value("12"))
            XCTAssertNil(panel.handle(.ownTypes(now)))
            XCTAssertNil(panel.fields.own)
            XCTAssertEqual(panel.fields.type, .int32)
            XCTAssertEqual(panel.fields.value, "12")
            XCTAssertEqual(panel.note(.kind)?.text, words)
            XCTAssertNil(panel.handle(.shape(.whole2)))
            XCTAssertNil(panel.note(.kind), "said until the next choice")
        }
        var panel = opened([type])
        XCTAssertNil(panel.handle(.ownTypes([type])))
        XCTAssertEqual(panel.fields.own, type, "the same once more changes nothing")
    }

    func testResultsKeepTheTypeTheyWereFoundWith() throws {
        let type = try made("Health"), changed = try made("Health", .int32, "value / 4", id: type.id), renamed = try made("Life", id: type.id)
        for (now, words) in [([changed], "as it was then"), ([renamed], "is called \u{201C}Life\u{201D} now"), ([], "was deleted since")] as [([OwnType], String)] {
            for isSearching in [false, true] {
                var panel = opened([type], .value("12"))
                XCTAssertNotNil(panel.handle(.search))
                if !isSearching { finish(&panel) }
                XCTAssertNil(panel.handle(.ownTypes(now)))
                if isSearching { finish(&panel) }
                XCTAssertEqual(panel.fields.own, type)
                XCTAssertTrue(panel.ownHelp?.contains(words) == true, panel.ownHelp ?? "")
                // The next search goes on with the old formula.
                guard case .next(_, let rule, _, _, _, _)? = panel.handle(.next) else { return XCTFail("no search") }
                XCTAssertEqual(rule.own?.type, type)
                finish(&panel)
                // From New Search on the settings count, and Undo brings back what was.
                XCTAssertNil(panel.handle(.search))
                XCTAssertEqual(panel.fields.own, now.first { $0.name == "Health" })
                XCTAssertEqual(panel.note(.kind) == nil, now == [changed])
                XCTAssertNil(panel.handle(.undo))
                XCTAssertEqual(panel.fields.own, type)
                XCTAssertNil(panel.note(.kind))
            }
        }
        // A first search that comes to nothing leaves no results to keep it for.
        var panel = opened([type], .value("12"))
        XCTAssertNotNil(panel.handle(.search))
        XCTAssertNil(panel.handle(.ownTypes([])))
        XCTAssertNil(panel.handle(.finished(1, .stopped(.cancelled))))
        XCTAssertNil(panel.fields.own)
        XCTAssertNotNil(panel.note(.kind))
    }

    func testTheRestOfThePanelGoesAsWithNumbers() throws {
        let type = try made("Health")
        var panel = opened([type], .value("12"), .ending("8"), .changedOnly(true), .start("1000"), .end("2000"))
        guard case .first(_, _, let step, let area)? = panel.handle(.search) else { return XCTFail("no search") }
        XCTAssertNil(step)
        XCTAssertEqual(area.ending, ScanEnding(8, digits: 1))
        XCTAssertEqual(area.range, ScanRange(start: 0x1000, end: 0x2000))
        XCTAssertTrue(area.pages.changedOnly)
        finish(&panel)
        XCTAssertNotNil(panel.handle(.next))
        finish(&panel)
        for event in [.rule(.up), .base(.first), .repeats(true)] as [ScanEvent] { XCTAssertNil(panel.handle(event)) }
        guard case .next(_, let rule, _, _, let base, let repeats)? = panel.handle(.next) else { return XCTFail("no search") }
        XCTAssertTrue(rule.needsOldBytes)
        XCTAssertEqual(base, 1)
        XCTAssertTrue(repeats)
        XCTAssertEqual(panel.baseSought?.own, type)
        var paused = opened([type], .value("12"))
        paused.still = .paused
        _ = paused.handle(.search)
        finish(&paused)
        XCTAssertEqual(paused.look(.repeats).reason, ScanWords.still(.paused))
    }

    // MARK: in the window

    @MainActor private struct Stage {
        let rig: LabHandRig, model: ProcessLabModel, lab: ProcessLabWindow, window: NSWindow
        var session: ProcessLabSession { rig.session }
    }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func stage() async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabHandRig(), model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: rig.kept,
                                                        icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        let lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.begin = { _, _ in }
        lab.end = { _, _ in }
        lab.quitting = NotificationCenter()
        lab.show()
        let window = try XCTUnwrap(lab.window)
        window.setContentSize(ProcessLabView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in lab.close() }
        let stage = Stage(rig: rig, model: model, lab: lab, window: window)
        await draw(stage)
        for pane in Self.views(ProcessLabHitsPane.self, in: window.contentView) { pane.isSeen = { _ in true } }
        return stage
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<4 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.serve()
        }
    }
    private func pane(_ s: Stage) throws -> ProcessLabHitsPane { try XCTUnwrap(Self.views(ProcessLabHitsPane.self, in: s.window.contentView).first) }
    /// Four results: 0, 1, 2 and 3 lie at 0x1000 and on.
    private func found(_ s: Stage, _ type: OwnType, others: [OwnType] = []) async {
        await s.rig.open()
        for n in 0..<4 { s.rig.memory[0x1000 + UInt64(n) * 4] = LabSessionRig.bytes(Int32(n)) }
        s.model.setOwnTypes([type] + others)
        for event in [.ownType(type.id), .rule(.unknown), .search] as [ScanEvent] { s.session.send(event) }
        await s.rig.lab.answer(.success(.started))
        await s.rig.lab.say(.done(found: 4))
        await draw(s)
    }

    func testResultsAreShownCopiedAndKeptWithTheType() async throws {
        let s = try await stage(), type = try made("Share", .int32, "96 / value")
        await found(s, type)
        let pane = try pane(s)
        XCTAssertEqual((0..<4).map { pane.text($0, .now).text }, [KeptTableWords.noNumber, "96", "48", "32"])
        XCTAssertEqual((0..<4).map { pane.text($0, .old).text }, [KeptTableWords.noNumber, "96", "48", "32"])
        XCTAssertEqual(pane.text(0, .now).hint, OwnTypeWords.miss(.noAnswer))
        XCTAssertTrue(pane.text(0, .now).isDim)
        XCTAssertNil(pane.text(1, .now).hint)
        let why = OwnTypeWords.miss(.noAnswer).dropLast()
        XCTAssertEqual(pane.spoken(0), "0x1000, \(why), at the search \(why)")
        XCTAssertEqual(pane.spoken(2), "0x1008, 48, at the search 48")
        // A type that goes changes nothing of them.
        s.model.setOwnTypes([])
        await draw(s)
        XCTAssertEqual(pane.text(2, .now).text, "48")

        Pasteboard.general.clearContents()
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        let copy = s.model.copy([0, 2])
        await s.rig.serve()
        await copy?.value
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "0x1000\t\(KeptTableWords.noNumber)\n0x1008\t48")

        let keep = s.model.keep([2])
        await s.rig.serve()
        await keep?.value
        let row = try XCTUnwrap(s.model.kept.list.shown.first?.id)
        XCTAssertEqual(s.model.kept.list[row]?.data?.kind, .ownType(type))
        await draw(s)
        s.model.hand.change([row], to: "24")
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x1008], LabSessionRig.bytes(4), "kept, and then changed the type's way back")
    }

    func testAResultIsChangedTheWayBack() async throws {
        let s = try await stage(), type = try made("Eight", .int32, "value * 8")
        await found(s, type)
        XCTAssertNil(s.model.whyNotChange)
        let first = s.model.change([1, 2], to: "80")
        await s.rig.serve()
        await first?.value
        await s.rig.serve()
        XCTAssertEqual([0x1004, 0x1008, 0x100C].map { s.rig.memory[$0] }, [10, 10, 3].map { LabSessionRig.bytes($0) })
        let second = s.model.change([1], to: "12")
        await s.rig.serve()
        await second?.value
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x1004], LabSessionRig.bytes(10), "nothing in memory is shown as 12")
        XCTAssertEqual(s.model.note, OwnTypeWords.miss(.neverShown))
    }

    func testWithoutAWayBackTheReasonIsSaid() async throws {
        let s = try await stage(), type = try made("Size", .int32, "abs(value)")
        await found(s, type)
        XCTAssertEqual(s.model.whyNotChange, OwnTypeWords.noWayBack)
        XCTAssertEqual(try pane(s).menu(at: 1)?.items.first?.toolTip, OwnTypeWords.noWayBack)
        XCTAssertNil(s.model.change([1], to: "5"))
        XCTAssertEqual(s.model.note, OwnTypeWords.noWayBack)
    }

    func testTheKindsEndWithTheOwnTypesUnderALine() async throws {
        let hebrew = "\u{05D7}\u{05D9}\u{05D9}\u{05DD} 2", long = String(repeating: "Long ", count: 20) + "name"
        XCTAssertThrowsError(try made("Health\u{202E}"), "a sign that turns the text round is in no name")
        var types = try [made(hebrew), made(long)]
        for n in 3...OwnTypes.limit { types.append(try made("Type \(n)")) }
        let panel = opened(types)
        guard case .choice(let options) = ProcessLabItem(.kind, panel).form else { return XCTFail("no list") }
        XCTAssertEqual(options.count, ValueShape.allCases.count + 64)
        XCTAssertEqual(options.indices.filter { options[$0].beginsPart }, [ValueShape.allCases.count])
        XCTAssertEqual(options.filter(\.isOn).map(\.title), [hebrew])
        XCTAssertEqual(options.map(\.title).filter { $0.hasPrefix("Long") }.map(\.count), [40])
        guard case .choice(let none) = ProcessLabItem(.kind, opened([])).form else { return XCTFail("no list") }
        XCTAssertEqual(none.map(\.beginsPart), ValueShape.allCases.map { _ in false })
        // Results keep a type that the settings have no more, and the list still says which one is chosen.
        var gone = opened([types[0]], .value("1"))
        _ = gone.handle(.search)
        _ = gone.handle(.ownTypes([]))
        guard case .choice(let left) = ProcessLabItem(.kind, gone).form else { return XCTFail("no list") }
        XCTAssertEqual(left.filter(\.isOn).map(\.title), [hebrew])

        // As it is drawn: the first own type shows its name, and not the line above it. (macOS fills the list itself only as it opens.)
        let s = try await stage()
        await s.rig.open()
        var drawn: [Data] = []
        for name in ["Ill", "Wide MMMM WWWW"] {
            let type = try made(name)
            s.model.setOwnTypes([type])
            s.session.send(.ownType(type.id))
            await draw(s)
            let page = try XCTUnwrap(s.window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            drawn.append(try XCTUnwrap(picture.tiffRepresentation))
        }
        XCTAssertNotEqual(drawn.first, drawn.last, "the name of the chosen type is not to be seen")
    }

    /// For the eye.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua), s = try await stage()
            NSApp?.appearance = look
            s.window.appearance = look
            let type = try made("Share of the health that is left over", .int32, "96 / value")
            await found(s, type, others: [try made("Other")])
            s.session.send(.value("48"))
            await draw(s)
            let page = try XCTUnwrap(s.window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("own-\(isDark ? "dark" : "light").png"))
            s.lab.close()
        }
    }
}

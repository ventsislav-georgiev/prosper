import AppKit
import MachO
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3531: the sheet that saves memory, over a made-up program. It writes in the row's own folder only; no panel, no window on screen.
@MainActor
final class ProcessLabSaveMemoryTests: XCTestCase {
    /// Stands still after so many questions, until it is let go.
    private final class Program: ProcessLabBytesMemory, @unchecked Sendable {       // all under `lock`
        private let lock = NSLock(), memory: [UInt64: [UInt8]]
        private var asked: [[MemorySpot]] = [], onMain = 0, stopAt: Int, held: [CheckedContinuation<Void, Never>] = [], isOver = false
        init(_ memory: [UInt64: [UInt8]], stopAt: Int = .max) { (self.memory, self.stopAt) = (memory, stopAt) }
        var reads: [[MemorySpot]] { lock.withLock { asked } }
        var readsOnMain: Int { lock.withLock { onMain } }
        var isWaitedFor: Bool { lock.withLock { !held.isEmpty } }
        func go(ends: Bool = false) {
            let all = lock.withLock { stopAt = .max; isOver = isOver || ends; defer { held = [] }; return held }
            for one in all { one.resume() }
        }
        private func note(_ spots: [MemorySpot]) { lock.withLock { asked.append(spots); if Thread.isMainThread { onMain += 1 } } }
        func build(at start: UInt64) async -> UUID? { start == base ? ProcessLabSaveMemoryTests.build : nil }
        func regions() async -> ByteRegions? { lock.withLock { isOver ? nil : ByteRegions(memory.map { ByteFindTests.region($0.key, UInt64($0.value.count)) }) } }
        func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? {
            note(spots)
            await withCheckedContinuation { one in
                let isHeld = lock.withLock { if asked.count > stopAt { held.append(one) }; return asked.count > stopAt }
                if !isHeld { one.resume() }
            }
            return lock.withLock {
                isOver ? nil : spots.map { spot in
                    guard let part = memory.first(where: { spot.address >= $0.key && spot.address - $0.key < UInt64($0.value.count) }) else { return nil }
                    let from = Int(spot.address - part.key)
                    return from + spot.count > part.value.count ? nil : Array(part.value[from..<from + spot.count])
                }
            }
        }
    }
    private final class Hands {
        var asked: [Bool] = [], url: URL?, log: [String] = [], said: [String] = [], shown: [URL] = [], closed = 0
    }
    private struct Stage {
        let rig: LabSessionRig, program: Program, model: ProcessLabSaveMemory, hands: Hands, dir: URL
        var url: URL { dir.appendingPathComponent("Memory.prospermemory") }
    }
    private nonisolated static let base: UInt64 = 0x1_0000_0000, far = base + 0xC000, build = UUID(uuidString: "0F1E2D3C-0000-4000-8000-00000000000A")
    private nonisolated static func numbers(_ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) } }
    /// Two regions with a hole of 0x4000 bytes between them.
    private static let memory: [UInt64: [UInt8]] = [base: numbers(0x8000), far: numbers(0x4000)]
    private static let large: [UInt64: [UInt8]] = [base: numbers(3 << 20)]
    private static let whole: ClosedRange<UInt64> = base...base + UInt64(3 << 20) - 1
    private static let en = Locale(identifier: "en_US")
    private func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .memory).locale(Self.en)) }

    private func make(_ ranges: [ClosedRange<UInt64>], _ rig: LabSessionRig, _ program: Program, _ told: ProcessLabSaveMemoryTold, dir: URL) -> Stage {
        let hands = Hands(), libraries = PlaceLibraries([PlaceEntry(name: "Shop", path: "/Applications/Shop.app/Contents/MacOS/Shop", start: Self.base, size: 0x8000, isProgram: true)], number: 1)
        let model = ProcessLabSaveMemory(ranges, session: rig.session, told: told, libraries: { libraries }, source: { _ in program })
        let s = Stage(rig: rig, program: program, model: model, hands: hands, dir: dir)
        hands.url = s.url
        model.askWhere = { isPlain, answer in
            hands.asked.append(isPlain)
            answer(hands.url)
        }
        model.now = { Date(timeIntervalSince1970: 1_700_000_000) }
        (model.log, model.announce) = ({ hands.log.append($0) }, { hands.said.append($0) })
        (model.reveal, model.close) = ({ hands.shown.append($0) }, { hands.closed += 1 })
        model.version = { $0.hasSuffix("/Shop") ? "1.2" : nil }
        addTeardownBlock { @MainActor in
            program.go()
            model.end()
        }
        return s
    }
    private func stage(_ ranges: [ClosedRange<UInt64>], _ memory: [UInt64: [UInt8]] = ProcessLabSaveMemoryTests.memory, stopAt: Int = .max, name: String = "Shop", label: String = #function) async -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig()
        await rig.open(LabSessionRig.program(7, name: name))
        let s = make(ranges, rig, Program(memory, stopAt: stopAt), ProcessLabSaveMemoryTold(), dir: tempDir(label))
        await eventually(s, "the regions are known") { s.model.lines != nil || s.model.wrong != nil }
        return s
    }
    private func eventually(_ s: Stage, _ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(60)
        repeat {
            await s.rig.settle()
            if isSo() { return }
            try? await Task.sleep(for: .milliseconds(2))
        } while ContinuousClock.now < end
        XCTFail(what, file: file, line: line)
    }
    private func names(_ s: Stage) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: s.dir.path).sorted() }

    // MARK: what the sheet says

    func testTheSheetSaysWhatWillBeWritten() async {
        let s = await stage([Self.base...Self.far + 0x3FFF]), m = s.model
        XCTAssertEqual(m.from, "0x100000000")
        XCTAssertEqual(m.to, "0x10000FFFF")
        XCTAssertEqual(m.sum, "\(size(0x10000)) (65,536 bytes)")
        XCTAssertEqual(m.lines?.map(\.range), ["0x100000000 to 0x10000FFFF"])
        XCTAssertEqual(m.lines?.first?.what.components(separatedBy: " \u{B7} ").first, size(0x10000))
        XCTAssertEqual(m.lines?.first?.what.hasSuffix("program \u{B7} read, write"), true, m.lines?.first?.what ?? "")
        XCTAssertEqual(m.lines?.first?.gap, "\(size(0x4000)) of it cannot be read and will be zero: 0x100008000 to 0x10000BFFF.")
        XCTAssertEqual(m.moment, ProcessLabSaveMemory.goesOn)
        XCTAssertTrue(m.canSave)
        // Typed.
        m.to = "program+FF"
        XCTAssertEqual(m.sum, "\(size(256)) (256 bytes)")
        XCTAssertNil(m.lines?.first?.gap)
        m.to = m.from
        XCTAssertEqual(m.sum, "\(size(1)) (1 byte)")
        for (from, to, wrong) in [("0x200", "0x100", "To is before From."), ("", "0x100", "From is empty."), ("0x100", " ", "To is empty."), ("0x200000000", "0x2000000FF", "Nothing in this range can be read."),
                                  ("0x0", "0xFFFFFFFFFFFFFFFF", "This is far more than the 1 GB that one file takes."), ("0x0", "0x40000000", "This is 1 GB (1,073,741,825 bytes). One file takes 1 GB at most.")] {
            (m.from, m.to) = (from, to)
            XCTAssertEqual(m.wrong, wrong)
            XCTAssertFalse(m.canSave)
            m.save()
        }
        XCTAssertEqual(s.hands.asked, [], "no panel for what cannot be saved")
        m.from = "zz zz"
        XCTAssertEqual(m.wrong?.hasPrefix("From: "), true)
        (m.from, m.to) = ("0x10000FFFF", "0x10000FFFF")
        XCTAssertTrue(m.canSave)
    }

    func testRangesThatWereChosenAreNotTypedAndHaveALimit() async {
        let s = await stage([Self.base...Self.base + 0x7FFF, Self.far...Self.far + 0x3FFF])
        XCTAssertFalse(s.model.isOne)
        XCTAssertEqual(s.model.sum, "\(size(0xC000)) (49,152 bytes) in 2 ranges")
        XCTAssertEqual(s.model.lines?.count, 2)
        let many = await stage((0..<101).map { Self.base + UInt64($0) * 2...Self.base + UInt64($0) * 2 })
        XCTAssertEqual(many.model.wrong, "These are 101 ranges. One file takes 100 at most.")
        XCTAssertFalse(many.model.canSave)
        let none = await stage([])
        XCTAssertEqual(none.model.wrong, "There is nothing to save.")
    }

    func testANameOfAStrangerIsCleaned() async throws {
        let s = await stage([Self.base...Self.base], name: "S\u{202E}ho\np" + String(repeating: "\u{301}", count: 1_000))
        XCTAssertFalse(s.model.program.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\n" })
        XCTAssertLessThan(s.model.program.unicodeScalars.count, 20)
        let sheet = ProcessLabSaveMemorySheet(s.model)
        XCTAssertEqual(sheet.title, "Save Memory")
    }

    // MARK: the whole way

    func testAChosenRangeIsSavedWithItsHole() async throws {
        let before = Preferences.defaults.dictionaryRepresentation().mapValues { "\($0)" }
        let s = await stage([Self.base...Self.far + 0x3FFF])
        try Data("old".utf8).write(to: s.url)
        s.model.save()
        await eventually(s, "it is saved") { s.model.phase == .done }
        let file = try SavedMemoryFile(s.url), part = try XCTUnwrap(file.head.parts.first), all = try file.bytes(part: 0, from: 0, count: 0x10000)
        XCTAssertEqual([part.start, part.count], [Self.base, 0x10000])
        XCTAssertEqual(part.unread, [0x8000..<0xC000])
        XCTAssertTrue(all == Self.numbers(0x8000) + [UInt8](repeating: 0, count: 0x4000) + Self.numbers(0x4000), "other bytes")
        XCTAssertEqual([file.head.program, file.head.programVersion, file.head.bundleID, part.library], ["Shop", "1.2", "com.example.shop", "program"])
        XCTAssertEqual(file.head.build, Self.build)
        XCTAssertEqual(part.protection, 3)
        XCTAssertFalse(part.region.isEmpty)
        XCTAssertEqual(file.head.made, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: s.url.path)[.posixPermissions] as? NSNumber, 0o600)
        XCTAssertEqual(s.model.result, "Saved \(size(0x10000)). \(size(0x4000)) of it could not be read and is marked in the file and is zero there.")
        XCTAssertEqual(s.hands.log, ["memory saved: 65536 bytes"], "no name, no path, no address")
        XCTAssertEqual(s.hands.said, [s.model.result])
        XCTAssertEqual(try names(s), [s.url.lastPathComponent])
        XCTAssertEqual(s.program.readsOnMain, 0)
        s.model.showInFinder()
        XCTAssertEqual(s.hands.shown, [s.url])
        s.model.enter()
        XCTAssertEqual(s.hands.closed, 1)
        XCTAssertEqual(Preferences.defaults.dictionaryRepresentation().mapValues { "\($0)" }, before, "nothing of it is in the settings")
    }

    func testThePlainFormAndTheSizeOfAQuestion() async throws {
        let s = await stage([Self.whole], Self.large)
        s.model.isPlain = true
        s.model.save()
        await eventually(s, "it is saved") { s.model.phase == .done }
        XCTAssertEqual(s.hands.asked, [true])
        XCTAssertTrue(try Data(contentsOf: s.url) == Data(Self.numbers(3 << 20)), "other bytes")
        XCTAssertEqual(s.model.result, "Saved \(size(3 << 20)).")
        XCTAssertEqual(s.program.reads.map { $0.reduce(0) { $0 + $1.count } }.max(), ProgramToolSource.mostBytes)
        // Several ranges have no plain form.
        let two = await stage([Self.base...Self.base, Self.far...Self.far])
        two.model.isPlain = true
        two.model.save()
        await eventually(two, "they are saved") { two.model.phase == .done }
        XCTAssertEqual(two.hands.asked, [false])
        XCTAssertEqual(try SavedMemoryFile(two.url).head.parts.map(\.count), [1, 1])
    }

    func testNoPlaceIsNoWork() async throws {
        let s = await stage([Self.base...Self.base])
        s.hands.url = nil
        s.model.save()
        await s.rig.settle()
        XCTAssertEqual(s.model.phase, .form)
        XCTAssertEqual(s.program.reads.count, 0)
        XCTAssertEqual(try names(s), [])
    }

    func testTheQuestionComesOnceForEachProgram() async {
        let rig = LabSessionRig(), told = ProcessLabSaveMemoryTold(), dir = tempDir(), range = [Self.base...Self.base]
        func sheet() -> Stage { make(range, rig, Program(Self.memory), told, dir: dir) }
        await rig.open()
        XCTAssertTrue(sheet().model.isFirst)
        let first = sheet()
        XCTAssertTrue(first.model.isFirst, "it was closed without Save")
        await eventually(first, "the regions are known") { first.model.canSave }
        first.model.save()
        XCTAssertFalse(sheet().model.isFirst, "once for a program")
        await rig.open(LabSessionRig.program(8, name: "Other"))
        let other = sheet()
        XCTAssertTrue(other.model.isFirst, "another program")
        await eventually(other, "the regions are known") { other.model.canSave }
        other.model.save()
        await rig.open(LabSessionRig.program(8, start: 11, name: "Other"))
        XCTAssertTrue(sheet().model.isFirst, "started again")
        await rig.open()
        XCTAssertTrue(sheet().model.isFirst, "after another one was opened")
    }

    // MARK: each way it can end in the middle

    func testEndedInTheMiddleTheOldFileStaysAndNothingElse() async throws {
        enum Way: CaseIterable { case cancel, escape, ends, closed, other, sheet, gone }
        for way in Way.allCases {
            // Two of three pieces are written.
            let s = await stage([Self.whole], Self.large, stopAt: 9, label: "\(way)")
            try Data("old".utf8).write(to: s.url)
            s.model.save()
            await eventually(s, "it is in the middle") { s.program.isWaitedFor }
            XCTAssertEqual(s.model.done, 2 << 20)
            XCTAssertEqual(s.model.progress, "\(size(2 << 20)) of \(size(3 << 20))")
            XCTAssertEqual(try names(s).count, 2, "\(way)")
            switch way {
            case .cancel: s.model.cancel()
            case .escape: s.model.escape()
            case .ends: await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
            case .closed: s.rig.session.close()
            case .other: await s.rig.open(LabSessionRig.program(8, name: "Other"))
            case .sheet: s.model.end()
            case .gone:
                s.program.go(ends: true)
                await eventually(s, "it is over") { s.model.phase == .form }
            }
            XCTAssertEqual(try names(s), [s.url.lastPathComponent], "\(way): at once, while the last piece is still read")
            s.program.go()
            for _ in 0..<20 { await s.rig.settle(); try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertEqual(try names(s), [s.url.lastPathComponent], "\(way)")
            XCTAssertEqual(try Data(contentsOf: s.url), Data("old".utf8), "\(way)")
            XCTAssertEqual(s.model.phase, .form, "\(way)")
            XCTAssertEqual(s.hands.log, [], "\(way)")
            XCTAssertEqual(s.hands.closed, 0)
            switch way {
            case .cancel, .escape:
                XCTAssertEqual(s.model.note, ProcessLabSaveMemory.cancelled)
                XCTAssertTrue(s.model.canSave, "once more")
                s.model.save()
                await eventually(s, "the second try is saved") { s.model.phase == .done }
                XCTAssertTrue(try SavedMemoryFile(s.url).bytes(part: 0, from: 0, count: 3 << 20) == Self.numbers(3 << 20))
            case .ends, .closed, .other, .gone:
                XCTAssertEqual(s.model.wrong, ProcessLabSaveMemory.gone)
                XCTAssertNil(s.model.note, "said once")
                XCTAssertFalse(s.model.canSave)
            case .sheet: break
            }
        }
    }

    func testAFullDiskAndAFolderWithoutRightsAreSaid() async throws {
        let s = await stage([Self.whole], Self.large)
        try Data("old".utf8).write(to: s.url)
        let usual = s.model.write
        s.model.write = { _, _, _ in .failure(.folder) }
        s.model.save()
        await eventually(s, "it is refused") { s.model.note != nil }
        XCTAssertEqual(s.model.note, "No file can be made in this folder.")
        s.model.write = { head, url, isPlain in
            var calls = PointerMapCalls()
            calls.file.write = { file, bytes, count, at in
                if at > 1 << 20 { errno = ENOSPC; return -1 }
                return pwrite(file, bytes, count, at)
            }
            do throws(SavedMemoryFault) { return .success(try SavedMemoryWriter(head, to: url, isPlain: isPlain, calls: calls)) } catch { return .failure(error) }
        }
        s.model.save()
        await eventually(s, "the disk is full") { s.model.phase == .form && s.model.note != nil }
        XCTAssertEqual(s.model.note, "There is not enough free space for this file.")
        XCTAssertEqual(try names(s), [s.url.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: s.url), Data("old".utf8))
        s.model.write = usual
        s.model.save()
        await eventually(s, "then it goes") { s.model.phase == .done }
    }

    func testNothingIsReadWhileASearchRuns() async throws {
        let s = await stage([Self.whole], Self.large)
        func search() async {
            s.rig.session.send(.value("5"))
            s.rig.session.send(.search)
            await s.rig.answer(.success(.started))
        }
        await search()
        s.model.save()
        await eventually(s, "it waits") { s.model.isWaiting }
        XCTAssertEqual(s.program.reads.count, 0)
        // Cancelled while it waits.
        s.model.cancel()
        XCTAssertEqual(try names(s), [])
        XCTAssertFalse(s.model.isWaiting)
        s.model.save()
        await eventually(s, "it waits again") { s.model.isWaiting }
        await s.rig.say(.done(found: 0))
        await eventually(s, "it goes on by itself") { s.model.phase == .done }
        XCTAssertEqual(try SavedMemoryFile(s.url).head.parts.count, 1)
    }

    /// #3601: also one that is not on screen.
    func testNothingIsReadWhileAnotherTabSearches() async throws {
        let s = await stage([Self.whole], Self.large), session = s.rig.session
        session.send(.value("5"))
        session.send(.search)
        await s.rig.answer(.success(.started))
        session.show(tab: session.newTab())
        s.model.save()
        await eventually(s, "it waits") { s.model.isWaiting }
        XCTAssertEqual(s.program.reads.count, 0)
        await s.rig.say(.done(found: 0))
        await eventually(s, "it goes on by itself") { s.model.phase == .done }
    }

    func testAPausedProgramIsSavedAsOneMoment() async {
        let s = await stage([Self.base...Self.base])
        await s.rig.say(.mayChange(.yes))
        s.rig.session.pressPause()
        await s.rig.answer(.success(.paused(true)))
        XCTAssertEqual(s.model.moment, ProcessLabSaveMemory.standsStill)
        s.rig.session.pressPause()
        await s.rig.answer(.success(.paused(false)))
        XCTAssertEqual(s.model.moment, ProcessLabSaveMemory.goesOn)
    }

    /// The head of this test's own file, as it stands in this very process.
    func testTheToolTellsTheBuildOfALoadedFile() async throws {
        let start = UInt64(UInt(bitPattern: #dsohandle)), room: UInt64 = 0x4000
        var at = start + UInt64(MemoryLayout<mach_header_64>.size), own: UUID?
        for _ in 0..<(try XCTUnwrap(UnsafePointer<mach_header_64>(bitPattern: UInt(start))).pointee.ncmds) {
            let command = try XCTUnwrap(UnsafePointer<load_command>(bitPattern: UInt(at))).pointee
            if command.cmd == UInt32(LC_UUID) { own = UUID(uuid: try XCTUnwrap(UnsafePointer<uuid_command>(bitPattern: UInt(at))).pointee.uuid) }
            at += UInt64(command.cmdsize)
        }
        XCTAssertLessThan(at, start + room)
        let source = ProcessLabBytesSource(ProgramToolSource(LabServingTool { ask in
            guard case .values(let spots) = ask else { return nil }
            return .success(.values(spots.map { spot in
                guard spot.address >= start, spot.address - start + UInt64(spot.count) <= room else { return nil }
                return UnsafeRawPointer(bitPattern: UInt(spot.address)).map { [UInt8](UnsafeRawBufferPointer(start: $0, count: spot.count)) }
            }))
        }))
        let found = await source.build(at: start), none = await source.build(at: start + 8)
        XCTAssertNotNil(own)
        XCTAssertEqual(found, own)
        XCTAssertNil(none)
    }

    // MARK: the sheet and the windows

    private func lab(_ rig: LabSessionRig, _ hands: LabHands) -> (ProcessLabWindow, ProcessLabModel) {
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, libraries: { _, _ in PlaceLibraries([], number: 1) }), lab = ProcessLabWindow { model }
        (lab.present, lab.rememberFrame, lab.isCovered, lab.quitting) = ({ _ in }, { _ in }, { _ in false }, NotificationCenter())
        lab.begin = { hands.begun.append(($0, $1)) }
        lab.makeRegions = { session in
            let held = ProcessLabRegionsWindow(ProcessLabRegions(session: session, map: { _, _ in nil }))
            (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in true })
            return held
        }
        lab.makeBytes = { lab in
            let held = ProcessLabBytesWindow(ProcessLabBytes(session: lab.session, libraries: { nil }, source: { _ in hands.program }, own: lab.own))
            (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in true })
            hands.bytes = held
            return held
        }
        lab.makeSaving = { ranges, model in
            hands.ranges.append(ranges)
            return ProcessLabSaveMemorySheet(ProcessLabSaveMemory(ranges, session: model.session, told: model.toldOfMemory, libraries: { nil }, source: { _ in hands.program }))
        }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        return (lab, model)
    }
    @MainActor private final class LabHands { var begun: [(NSWindow, NSWindow)] = [], ranges: [[ClosedRange<UInt64>]] = [], program = Program(ProcessLabSaveMemoryTests.memory), bytes: ProcessLabBytesWindow? }

    func testBothWindowsOpenItAndEndIt() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = LabHands(), (lab, model) = lab(rig, hands)
        await rig.open()
        model.showRegions()
        let regions = try XCTUnwrap(lab.regions), window = try XCTUnwrap(regions.window)
        regions.model.saveMemory?([5...9, 20...30])
        let sheet = try XCTUnwrap(lab.saving?.sheet)
        XCTAssertTrue(hands.begun.last?.0 === sheet && hands.begun.last?.1 === window)
        XCTAssertEqual(hands.ranges, [[5...9, 20...30]])
        XCTAssertTrue(sheet.isExcludedFromWindowsMenu)
        XCTAssertFalse(sheet.isRestorable)
        regions.model.saveMemory?([5...9])
        XCTAssertEqual(hands.begun.count, 1, "one at a time")
        // From the bytes: what is selected there.
        model.showBytes(Self.base + 0x40)
        let bytes = try XCTUnwrap(hands.bytes), end = ContinuousClock.now + .seconds(60)
        while bytes.model.view?.selection == nil, ContinuousClock.now < end { await rig.settle(); try await Task.sleep(for: .milliseconds(2)) }
        let view = try XCTUnwrap(bytes.model.view)
        view.go(to: Self.base + 0x10...Self.base + 0x1F)
        func item() throws -> ProcessMenuItem { try XCTUnwrap(ByteViewMenu.menu(view).items.first { $0.title == "Save Memory\u{2026}" } as? ProcessMenuItem) }
        sheet.cancelOperation(nil)
        XCTAssertTrue(lab.saving == nil, "Escape closes it")
        try item().press()
        XCTAssertEqual(hands.ranges.last, [Self.base + 0x10...Self.base + 0x1F])
        regions.close()
        XCTAssertTrue(lab.saving != nil, "it stands over the other window")
        bytes.close()
        XCTAssertTrue(lab.saving == nil)
        model.showRegions()
        try XCTUnwrap(lab.regions).model.saveMemory?([5...9])
        XCTAssertTrue(lab.saving != nil)
        lab.close()
        XCTAssertTrue(lab.saving == nil, "it ends with the lab")
    }

    /// #3532: all is read, and the disk is waited for.
    func testQuittingInTheLastStepLeavesNothing() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = LabHands(), (lab, model) = lab(rig, hands), dir = tempDir(), isLast = Shared(false), go = DispatchSemaphore(value: 0)
        await rig.open()
        let s = make([Self.base...Self.base + 0xFF], rig, Program(Self.memory), ProcessLabSaveMemoryTold(), dir: dir)
        s.model.write = { head, url, isPlain in
            var calls = PointerMapCalls()
            calls.sync = { _ in
                isLast.value = true
                return go.wait(timeout: .now() + 60) == .success
            }
            do throws(SavedMemoryFault) { return .success(try SavedMemoryWriter(head, to: url, isPlain: isPlain, calls: calls)) } catch { return .failure(error) }
        }
        lab.makeSaving = { _, _ in
            let sheet = ProcessLabSaveMemorySheet(s.model)
            sheet.askWhere = { _, _, answer in answer(s.url) }
            return sheet
        }
        model.showRegions()
        try XCTUnwrap(lab.regions).model.saveMemory?([Self.base...Self.base + 0xFF])
        await eventually(s, "the regions are known") { s.model.canSave }
        s.model.save()
        await eventually(s, "it is in the last step") { isLast.value }
        XCTAssertEqual(try names(s).count, 1)
        lab.quitting.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(try names(s), [], "at once: nothing runs after it")
        XCTAssertTrue(lab.saving == nil)
        go.signal()
        for _ in 0..<20 { await rig.settle(); try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(try names(s), [])
    }

    func testReturnSavesAndEscapeEndsTheWorkBeforeTheSheet() async throws {
        let s = await stage([Self.whole], Self.large, stopAt: 1), sheet = ProcessLabSaveMemorySheet(s.model)
        var left = 0
        sheet.onLeave = { left += 1 }
        sheet.askWhere = { _, _, answer in answer(s.url) }
        func key(_ code: UInt16, _ text: String) throws { sheet.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))) }
        try key(36, "\r")
        XCTAssertEqual(s.model.phase, .working)
        await eventually(s, "it reads") { s.program.isWaitedFor }
        try key(36, "\r")
        XCTAssertEqual(s.model.phase, .working, "Return does nothing now")
        sheet.cancelOperation(nil)
        XCTAssertEqual(s.model.phase, .form)
        XCTAssertEqual(left, 0)
        sheet.cancelOperation(nil)
        XCTAssertEqual(left, 1)
        XCTAssertEqual(try names(s), [])
    }

    func testEverythingFitsIntoTheSheet() async throws {
        _ = ThemeStore.shared
        let before = ThemeRuntime.scale
        defer { ThemeRuntime.scale = before }
        for scale in [1, 1.5] as [CGFloat] {
            ThemeRuntime.scale = scale
            let s = await stage([Self.base...Self.far + 0x3FFF], name: String(repeating: "W", count: 300)), size = ProcessLabSaveMemoryView.size(scale: scale)
            s.model.write = { _, _, _ in .failure(.diskFull) }
            s.model.save()
            await eventually(s, "it is refused") { s.model.note != nil }
            let needed = NSHostingController(rootView: ProcessLabSaveMemoryView(model: s.model)).sizeThatFits(in: NSSize(width: size.width, height: 10))
            XCTAssertLessThanOrEqual(needed.width, size.width, "\(scale)")
            // The list of the ranges scrolls; two lines of it are always there.
            XCTAssertLessThanOrEqual(needed.height, size.height - 40 * scale, "\(scale)")
        }
    }
}

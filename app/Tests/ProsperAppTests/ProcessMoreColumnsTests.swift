import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3232: the background role, a broken signature, the service, the disk total, protected by macOS, and the cycles. Made-up
/// programs and services: nothing here reaches launchd.
@MainActor
final class ProcessMoreColumnsTests: XCTestCase {
    private func content(_ row: ProcessRow, _ column: ProcessColumn) -> ProcessCellContent {
        ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), column, ownUser: 501)
    }
    /// A program with these numbers.
    private func program(_ numbers: ProcessNumbers?, user: UInt32 = 501, pid: Int32 = 7) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: user, user: nil, state: nil, nice: 0,
                   name: "tool", path: nil, numbers: numbers, rates: nil)
    }

    func testTheyAreOffAtFirstAndSayWhatTheyAre() {
        let new: [ProcessColumn] = [.diskTotal, .background, .cycles, .protected, .service]
        for column in new {
            XCTAssertFalse(column.spec.isUsual, "\(column)")
            XCTAssertTrue(column.spec.about?.hasSuffix(".") == true, "\(column)")
        }
        XCTAssertEqual(new.map(\.group), [.disk, .cpu, .cpu, .signing, .process])
        XCTAssertTrue(ProcessColumn.reads(ProcessColumn.usual, sort: nil).isDisjoint(with: [.services, .signing]))
    }

    func testTheDiskTotal() {
        XCTAssertEqual(content(program(ProcessNumbers(cpuSeconds: 1, memory: 1, diskRead: 3 << 20, diskWritten: 4 << 20)), .diskTotal).text, "7 MB")
        XCTAssertEqual(content(program(ProcessNumbers(cpuSeconds: 1, memory: 1, diskRead: .max, diskWritten: .max)), .diskTotal).hint, nil, "no overflow")
        let half = content(program(ProcessNumbers(cpuSeconds: 1, memory: nil, diskRead: 3 << 20, diskWritten: nil)), .diskTotal)
        XCTAssertEqual([half.text, half.hint], [ProcessCellContent.dash, ProcessColumnSpec.refused], "half of it is not the total")
        XCTAssertEqual(content(program(nil, user: 0), .diskTotal).hint, ProcessColumnSpec.refusedOther)
    }

    func testTheCycles() {
        func shown(_ cycles: UInt64?, peak: UInt64? = 0) -> ProcessCellContent {
            content(program(ProcessNumbers(cpuSeconds: 1, memory: 1, diskRead: 1, diskWritten: 1, peakMemory: peak, cycles: cycles)), .cycles)
        }
        XCTAssertEqual([1, 999_999, 1_500_000, 2_340_000_000, 7_000_000_000_000].map { shown($0).text }, ["1", "999999", "1.50 M", "2.34 G", "7.00 T"])
        // #3381: the unit after the rounding.
        XCTAssertEqual([999_994_999, 999_995_000, 999_994_999_999, 999_995_000_000].map { shown($0).text }, ["999.99 M", "1.00 G", "999.99 G", "1.00 T"])
        XCTAssertEqual([999_999.4, 999_999.5, 1_000_000].map { ProcessFormat.count($0) }, ["999999", "1.00 M", "1.00 M"])
        XCTAssertEqual([shown(nil).text, shown(nil).hint], [ProcessCellContent.dash, ProcessColumnSpec.noCycles], "a Mac that does not count is not 0")
        XCTAssertEqual(shown(nil, peak: nil).hint, ProcessColumnSpec.refused, "from the root helper")
        XCTAssertEqual(content(program(nil, user: 0), .cycles).hint, ProcessColumnSpec.refusedOther)
        XCTAssertEqual(ProcessTable.numbers(ProcessUsage(cpuTicks: 1, memory: 1, diskRead: 1, diskWritten: 1, cycles: 42)).cycles, 42)
    }

    func testTheBackgroundRole() {
        var on = program(nil, pid: 1), off = program(nil, pid: 2)
        (on.isBackground, off.isBackground) = (true, false)
        let refused = program(nil, user: 0, pid: 3)
        XCTAssertEqual([on, off, refused].map { content($0, .background).text }, ["Yes", "No", ProcessCellContent.dash])
        XCTAssertEqual(content(refused, .background).hint, ProcessColumnSpec.noRole)
        XCTAssertEqual(ProcessColumn.background.spec.sorted([refused, off, on], true).map(\.id.pid), [1, 2, 3])
        XCTAssertEqual(ProcessColumn.background.spec.sorted([refused, on, off], false).map(\.id.pid), [2, 1, 3], "a dash goes last both ways")
    }

    func testABrokenSignatureIsNotAMissingOne() {
        func cells(_ flags: UInt32) -> [ProcessCellContent] {
            var row = program(nil)
            row.facts.signing = .given(ProcessSigning(flags: flags, team: "ABCDE12345"))
            return [content(row, .signer), content(row, .protected)]
        }
        let broken = cells(0x2000_0800), none = cells(0), good = cells(0x2000_0001)
        XCTAssertEqual([broken, none, good].map { $0[0].text }, ["Broken signature", "Not signed", "Developer (ABCDE12345)"])
        XCTAssertEqual([broken, none, good].map { $0[0].note }, [ProcessColumnSpec.broken, nil, nil])
        XCTAssertEqual([broken, none, good].map { $0[1].text }, ["Yes", "No", "No"], "protected")
        XCTAssertEqual(content(program(nil), .protected).hint, ProcessColumnSpec.tooEarly)
    }

    // MARK: the service

    private func look(began: Double = 100, untold: Set<LaunchDomain> = []) -> ProcessServiceLook {
        let job = ServiceStage.job("com.example.sync", ["ProgramArguments": ["/bin/ls", "--password=secret"]], loaded: LaunchLoaded(label: "com.example.sync", pid: 412))
        return ProcessServiceLook(ServiceBook.Reading(jobs: [job], untold: untold, unread: [], isRefused: false, began: Date(timeIntervalSince1970: began), at: .now))
    }

    func testTheServiceOfAProgram() {
        var rows = [fakeProcess(412), fakeProcess(413), fakeProcess(412, parent: 1, start: 101), fakeProcess(412, parent: 9, start: 101)]
        look().fill(&rows)
        XCTAssertEqual(rows.map(\.service), [.label("com.example.sync"), .notListed, .newer, .notListed], "a number that was given out again is another program")
        XCTAssertEqual(content(rows[0], .service).text, "com.example.sync")
        XCTAssertEqual(rows.dropFirst().map { content($0, .service).text }, Array(repeating: ProcessCellContent.dash, count: 3))
        XCTAssertEqual(content(rows[1], .service).hint, ProcessColumnSpec.noService)
        XCTAssertTrue(content(rows[2], .service).hint?.hasPrefix("This program started after") == true)
        XCTAssertEqual(look(untold: [.system]).service(of: rows[1]), .untold)
        XCTAssertEqual(content(fakeProcess(1), .service).hint, ProcessColumnSpec.tooEarly, "not read yet")
    }

    func testTheTooltipOfTheNameSaysTheService() {
        let row = fakeProcess(412), tip = ProcessNameTip.text(row, nil, service: look().service(of: row).label)
        XCTAssertEqual(tip, "User: example\nService: com.example.sync")
        XCTAssertEqual(ProcessNameTip.text(row, nil, service: look().service(of: fakeProcess(9)).label), "User: example")
    }

    func testInTheWindow() async throws {
        let r = try ServiceStage(tempDir("3232"), tab: .processes) { try $0.fill() }
        addTeardownBlock { @MainActor in r.done() }
        await eventually("both lists") { r.s.processes.reads == 1 && r.book.last != nil }
        let model = r.s.model, asked = r.feed.asked
        func service() -> ProcessRowService? { model.rows.first { $0.id.pid == 412 }?.row.service }
        XCTAssertTrue(service() == nil, "the column is off")
        XCTAssertEqual(model.services()?.service(of: fakeProcess(412)).label, "com.example.sync", "for the tooltip")

        model.setShown(.service, true)
        XCTAssertEqual(service(), .label("com.example.sync"), "at once: the services were read already")
        await eventually("the next reading") { r.s.processes.waits.count >= 2 }
        XCTAssertEqual(service(), .label("com.example.sync"))
        XCTAssertEqual(r.feed.asked, asked, "and nothing was read again for it")

        // Another reading of the services reaches the table by itself.
        r.feed.loaded[.user] = [LaunchLoaded(label: "com.example.moved", pid: 412)]
        r.book.read(isFull: true)
        await eventually("another label") { service() == .label("com.example.moved") }

        model.setShown(.service, false)
        XCTAssertTrue(r.book.made != nil)
        r.s.window.close()
        XCTAssertTrue(r.book.last == nil && r.book.made == nil, "nothing is kept for a closed window")
    }

    func testTheServicesAreReadAgainOnlyWhenLaunchdStartedAProgram() async throws {
        let feed = ServiceFeed(tempDir("3232b")), launchctl = FakeLaunchctl(feed), book = ServiceBook()
        feed.loaded = [.user: [LaunchLoaded(label: "com.example.new", pid: 50)], .system: []]
        book.make = {
            let reader = LaunchJobReader(feed.source)
            return (reader, LaunchDoer(reader: reader, uid: 501, pause: { _ in }, refusal: { _, _ in nil }, run: { await launchctl.run($0) }))
        }
        let model = ProcessFeed().model(columns: [.name]), now = Int(Date().timeIntervalSince1970)
        book.follow(launchctl) { _ in }
        book.take(LaunchReading(), began: Date(timeIntervalSince1970: Double(now - 100)), at: .now - .seconds(3))
        let new = fakeProcess(50, parent: 1, start: now - 50)
        book.serve(model, [new])
        XCTAssertEqual(book.programs?.service(of: new), .newer)
        model.setShown(.service, true)
        book.serve(model, [fakeProcess(51, parent: 1), fakeProcess(52, parent: 7, start: now - 50), fakeProcess(53, parent: 1, start: now + 9_000)])
        model.isCovered = true
        book.serve(model, [new])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(feed.asked, 0, "off, an old program, a child of another, a clock that was set back, a covered window")
        model.isCovered = false
        book.serve(model, [new])
        await eventually("read again") { book.programs?.service(of: new) == .label("com.example.new") }
        XCTAssertEqual(feed.asked, 1)
        model.stop()
    }
}

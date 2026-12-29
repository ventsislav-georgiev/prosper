import Darwin
import Foundation
@testable import ProtectedPrograms
import Security
import XCTest

/// #3072: the reader, on copies of our practice program that the test signs ad hoc in its own folder and starts as its own
/// children, and on the test process itself. No other program is read.
final class ProgramReaderTests: XCTestCase {
    private struct Trouble: Error, CustomStringConvertible { let description: String }

    private func reader(limit: TimeInterval = 10, installed: @escaping @Sendable (String) -> [URL] = { _ in [] }) -> ProgramReader {
        ProgramReader(ourTeam: nil, person: getuid(), limit: limit, installed: installed)
    }

    // MARK: programs of the test

    /// Starts a child; what it gives back is signalled when the child has ended. A run once stood still in this class, so
    /// every step here has a deadline: the start itself, the end (no waitUntilExit), the first line and the reader.
    private static func launch(_ child: Process) throws -> DispatchSemaphore {
        let ended = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in ended.signal() }
        DispatchQueue(label: "program-reader-tests").async {
            try? child.run()
            started.signal()
        }
        guard started.wait(timeout: .now() + 10) == .success else { throw Trouble(description: "the start stands still") }
        guard child.processIdentifier != 0 else { throw Trouble(description: "the child did not start") }
        return ended
    }

    private static func finish(_ child: Process, _ input: Pipe, _ ended: DispatchSemaphore) {
        try? input.fileHandleForWriting.close()
        if ended.wait(timeout: .now() + 5) != .success { child.terminate() }
    }

    private func sign(_ file: URL, as identifier: String) throws {
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-s", "-", "-f", "-i", identifier, file.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        guard try Self.launch(sign).wait(timeout: .now() + 10) == .success else {
            sign.terminate()
            throw Trouble(description: "codesign did not end")
        }
        guard sign.terminationStatus == 0 else { throw Trouble(description: "codesign ended with \(sign.terminationStatus)") }
    }

    private func copyPractice(to file: URL) throws {
        let practice = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("MemoryPractice")
        try FileManager.default.copyItem(at: practice, to: file)
    }

    /// `<folder>/<name>.app` with the practice program as its main program and, if named, as a part.
    private func makeApp(_ folder: URL, name: String = "Practice", id: String, part: String? = nil, links: [String] = []) throws -> URL {
        let app = folder.appendingPathComponent("\(name).app"), programs = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        var plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleExecutable": "Practice", "CFBundlePackageType": "APPL"]
        if !links.isEmpty { plist["CFBundleURLTypes"] = [["CFBundleURLSchemes": links]] }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try copyPractice(to: programs.appendingPathComponent("Practice"))
        if let part {
            let helpers = app.appendingPathComponent("Contents/Helpers")
            try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
            try copyPractice(to: helpers.appendingPathComponent("helper"))
            try sign(helpers.appendingPathComponent("helper"), as: part)
        }
        try sign(app, as: id)
        return app
    }

    /// Starts it and waits for its first line; it ends when its input closes, or by itself after 20 s.
    private func start(_ program: URL) throws -> Data {
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = program
        child.arguments = ["--limit", "20"]
        child.standardInput = input
        child.standardOutput = output
        let ended = try Self.launch(child)
        addTeardownBlock { Self.finish(child, input, ended) }
        var ready = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 10_000) == 1, !output.fileHandleForReading.availableData.isEmpty else {
            throw Trouble(description: "no line from the child")
        }
        return try token(of: child.processIdentifier)
    }

    private func token(of pid: pid_t) throws -> Data {
        var name = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { throw Trouble(description: "no name port") }
        defer { mach_port_deallocate(mach_task_self_, name) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &token) { place in
            place.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        guard result == KERN_SUCCESS else { throw Trouble(description: "no audit token: \(result)") }
        return withUnsafeBytes(of: token) { Data($0) }
    }

    private func practice(_ app: URL) -> URL { app.appendingPathComponent("Contents/MacOS/Practice") }

    // MARK: rows

    func testARunningAppAndItsFileGiveTheSameFacts() async throws {
        let app = try makeApp(tempDir(), id: "com.example.practice", part: "org.example.engine")
        let running = await reader().facts(running: try start(practice(app)), session: .none)
        XCTAssertEqual(running.signature, .valid)
        XCTAssertTrue(running.maker == nil)
        XCTAssertFalse(running.isPlatform)
        XCTAssertFalse(running.isReplaced)
        XCTAssertEqual(running.bundleID, "com.example.practice")
        XCTAssertEqual(running.identifier, "com.example.practice")
        XCTAssertEqual(running.user, getuid())
        XCTAssertEqual(running.path?.hasSuffix("/Practice.app"), true)
        XCTAssertEqual(running.codeHash?.isEmpty, false)
        XCTAssertEqual(running.parts, [.init(identifier: "org.example.engine", team: nil)], "the main program is no part")
        XCTAssertEqual(running.makersCopyInstalled, false)
        XCTAssertEqual(ProgramVerdict.of(running), .ask(lines: [.noMaker], ownBuildBox: false))
        let file = await reader().facts(file: app, session: .none)
        XCTAssertEqual(file, running)
    }

    func testARunningCopyWithAPasswordManagersIdIsNever() async throws {
        let app = try makeApp(tempDir(), id: "com.lastpass.lastpassmacdesktop")
        let facts = await reader().facts(running: try start(practice(app)), session: .none)
        XCTAssertEqual(ProgramVerdict.of(facts), .never(.listed(.passwords)))
    }

    /// Another app now lies at its path, both ways round; the running one was moved away and is read there.
    func testAnotherAppAtItsPathTheVerdictFollowsTheRunningProgram() async throws {
        for (runs, lies) in [("com.lastpass.lastpassmacdesktop", "com.example.practice"), ("com.example.practice", "com.lastpass.lastpassmacdesktop")] {
            let folder = tempDir()
            let app = try makeApp(folder, id: runs)
            let token = try start(practice(app))
            let other = try makeApp(folder, name: "Other", id: lies)
            try FileManager.default.moveItem(at: app, to: folder.appendingPathComponent("Old.app"))
            try FileManager.default.moveItem(at: other, to: app)
            let facts = await reader().facts(running: token, session: .none)
            let expected: ProgramVerdict = runs == "com.example.practice" ? .ask(lines: [.noMaker], ownBuildBox: false) : .never(.listed(.passwords))
            XCTAssertEqual(ProgramVerdict.of(facts), expected, "\(facts)")
        }
    }

    func testAProgramRebuiltInPlaceWhileItRuns() async throws {
        for (runs, lies, reason) in [("com.example.practice", "com.lastpass.lastpassmacdesktop", ProgramVerdict.Reason.unreadable),
                                     ("com.lastpass.lastpassmacdesktop", "com.example.practice", .listed(.passwords))] {
            let app = try makeApp(tempDir(), id: runs)
            let token = try start(practice(app))
            try FileManager.default.removeItem(at: practice(app))
            try copyPractice(to: practice(app))
            try sign(app, as: lies)
            let facts = await reader().facts(running: token, session: .none)
            XCTAssertTrue(facts.isReplaced, "\(facts)")
            XCTAssertEqual(facts.identifier, runs)
            XCTAssertTrue(facts.codeHash == nil)
            XCTAssertTrue(facts.bundleID == nil)
            XCTAssertEqual(ProgramVerdict.of(facts), .never(reason), "\(facts)")
        }
    }

    func testAnotherStartOfTheSameNumberAndABrokenTokenAreUnreadable() async throws {
        let app = try makeApp(tempDir(), id: "com.example.practice")
        var token = try start(practice(app))
        token[28] ^= 1   // the pid's version, the token's last value
        let reused = await reader().facts(running: token, session: .none)
        XCTAssertEqual(reused.signature, .unreadable)
        for bad in [Data(), Data(count: 31), Data(count: 33)] {
            let facts = await reader().facts(running: bad, session: .none)
            XCTAssertEqual(ProgramVerdict.of(facts), .never(.unreadable))
        }
    }

    func testTheTestProcessItself() async throws {
        let facts = await reader().facts(running: try token(of: getpid()), session: .none)
        XCTAssertEqual(facts.user, getuid())
        XCTAssertTrue(facts.path != nil)
        XCTAssertTrue(facts.identifier != nil)
    }

    func testFilesThatAreNoProgram() async throws {
        let folder = tempDir()
        let missing = await reader().facts(file: folder.appendingPathComponent("none"), session: .none)
        XCTAssertEqual(ProgramVerdict.of(missing), .never(.unreadable))
        let bare = folder.appendingPathComponent("tool")
        try Data("#!/bin/sh\n".utf8).write(to: bare)
        let unsigned = await reader().facts(file: bare, session: .none)
        XCTAssertEqual(unsigned.signature, .unsigned)
        XCTAssertEqual(unsigned.parts, [])
        XCTAssertEqual(unsigned.user, getuid())
    }

    func testAPartThatCannotBeReadMakesThePartsUnreadable() async throws {
        let app = try makeApp(tempDir(), id: "com.example.practice", part: "org.example.engine")
        let part = app.appendingPathComponent("Contents/Helpers/helper")
        XCTAssertEqual(chmod(part.path, 0), 0)
        defer { chmod(part.path, 0o755) }
        let facts = await reader().facts(running: try start(practice(app)), session: .none)
        XCTAssertTrue(facts.parts == nil)
        XCTAssertEqual(ProgramVerdict.of(facts), .never(.unreadable))
    }

    /// #3085: a step hangs: the answer still comes at the limit, and names what was missing by then.
    func testAStepThatHangsBeforeTheSignatureAndDuringTheParts() async throws {
        let folder = tempDir()
        let plain = try makeApp(folder, id: "com.example.practice"), listed = try makeApp(folder, name: "Listed", id: "com.lastpass.lastpassmacdesktop")
        for (app, step, expected) in [(plain, ProgramReader.Step.signature, ProgramVerdict.Reason.unreadable), (plain, .part, .tookTooLong),
                                      (listed, .part, .listed(.passwords))] {
            let go = DispatchSemaphore(value: 0), hangs = expectation(description: "the step was reached")
            hangs.assertForOverFulfill = false
            var slow = reader(limit: 3)
            slow.before = {
                guard $0 == step else { return }
                hangs.fulfill()
                _ = go.wait(timeout: .now() + 20)
                go.signal()   // for the next file
            }
            let began = Date()
            let facts = await slow.facts(file: app, session: .none)
            XCTAssertLessThan(Date().timeIntervalSince(began), 15)
            go.signal()
            await fulfillment(of: [hangs], timeout: 5)
            XCTAssertEqual(facts.signature, step == .signature ? .unreadable : .valid)
            XCTAssertEqual(facts.tookTooLong, step == .part)
            XCTAssertTrue(facts.parts == nil)
            XCTAssertEqual(ProgramVerdict.of(facts), .never(expected), "\(facts)")
        }
    }

    /// #3085: the scan that stops itself at the end says what the clock says, and opens nothing more; one that ends in time
    /// or meets a file it cannot read does not blame the time.
    func testTheScansOwnEndSaysWhatTheClockSays() throws {
        let folder = tempDir()
        let file = folder.appendingPathComponent("notes.txt")
        try Data("a line of text\n".utf8).write(to: file)
        var known = ProgramFacts(ourTeam: nil, person: getuid(), session: .none)
        (known.signature, known.user, known.path) = (.unsigned, getuid(), folder.path)
        let opened = Counter(), looked = Counter()
        var scan = reader { _ in looked.add(); return [] }
        scan.before = { _ in opened.add() }
        known.identifier = "com.example.practice"

        var noted: [ProgramFacts] = []
        let stopped = scan.further(known, main: nil, until: .now()) { noted.append($0) }
        XCTAssertEqual(noted, [stopped])
        XCTAssertEqual(ProgramVerdict.of(stopped), .never(.tookTooLong))
        XCTAssertEqual(opened.value, 0)
        XCTAssertEqual(looked.value, 0)

        let whole = scan.further(known, main: nil, until: .now() + 20) { _ in }
        XCTAssertEqual(whole.parts, [])
        XCTAssertFalse(whole.tookTooLong)
        XCTAssertEqual(opened.value, 1)
        XCTAssertEqual(looked.value, 1)

        XCTAssertEqual(chmod(file.path, 0), 0)
        defer { chmod(file.path, 0o644) }
        XCTAssertEqual(ProgramVerdict.of(scan.further(known, main: nil, until: .now() + 20) { _ in }), .never(.unreadable))
    }

    /// #3299. Its main program is a script, so nothing here is signed. It has the name of the bundle: macOS finds it by that
    /// when there is no usable property list.
    private func makeUnsigned(_ folder: URL, files: Int = 0) throws -> URL {
        let app = folder.appendingPathComponent("Practice.app"), programs = app.appendingPathComponent("Contents/MacOS")
        let resources = app.appendingPathComponent("Contents/Resources")
        for place in [programs, resources] { try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true) }
        try plist("com.example.practice").write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("#!/bin/sh\n".utf8).write(to: programs.appendingPathComponent("Practice"))
        for number in 0..<files { try Data("x".utf8).write(to: resources.appendingPathComponent("\(number).txt")) }
        return app
    }

    private func plist(_ id: String, size: Int = 0) throws -> Data {
        var data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleExecutable": "Practice"], format: .xml, options: 0)
        data.append(Data(repeating: 10, count: max(0, size - data.count)))   // empty lines after its end: whole without them
        return data
    }

    func testWithoutTheFurtherLookNoOtherFileIsOpened() async throws {
        let app = try makeUnsigned(tempDir(), files: 300)
        for looksFurther in [true, false] {
            let opened = Counter(), looked = Counter()
            var reader = reader { _ in looked.add(); return [] }
            XCTAssertTrue(reader.looksFurther, "on for everybody who does not say")
            reader.looksFurther = looksFurther
            reader.before = { if $0 == .part { opened.add() } }
            let facts = await reader.facts(file: app, session: .none)
            XCTAssertEqual(facts.signature, .unsigned)
            XCTAssertEqual(facts.bundleID, "com.example.practice")
            XCTAssertEqual(facts.user, getuid())
            XCTAssertFalse(facts.tookTooLong)
            XCTAssertEqual(facts.parts?.count, looksFurther ? 0 : nil)
            XCTAssertEqual(opened.value >= 300, looksFurther, "\(opened.value)")
            XCTAssertEqual(looked.value, looksFurther ? 1 : 0)
            if !looksFurther { XCTAssertEqual(opened.value, 0) }
        }
    }

    func testOnlyASmallRegularFileGivesTheBundleID() throws {
        let app = try makeUnsigned(tempDir()), first = app.appendingPathComponent("Contents/Info.plist"), second = app.appendingPathComponent("Info.plist")
        let other = app.appendingPathComponent("Contents/other.plist")
        try plist("com.example.other").write(to: other)
        let files = FileManager.default, most = 1 << 20
        let rows: [(name: String, put: () throws -> Void, id: String?)] = [
            ("a file", { try self.plist("com.example.first").write(to: first) }, "com.example.first"),
            ("1 MB", { try self.plist("com.example.first", size: most).write(to: first) }, "com.example.first"),
            ("1 MB and 1 byte", { try self.plist("com.example.first", size: most + 1).write(to: first) }, nil),
            ("a link", { try files.createSymbolicLink(at: first, withDestinationURL: other) }, nil),
            ("a folder", { try files.createDirectory(at: first, withIntermediateDirectories: false) }, nil),
            ("absent", {}, nil),
            ("empty", { try Data().write(to: first) }, nil),
            ("no property list", { try Data("x".utf8).write(to: first) }, nil),
            ("without an id", { try PropertyListSerialization.data(fromPropertyList: ["a": 1], format: .xml, options: 0).write(to: first) }, nil),
        ]
        for (name, put, id) in rows {
            for hasSecond in [false, true] {
                try? files.removeItem(at: first)
                try? files.removeItem(at: second)
                if hasSecond { try plist("com.example.second").write(to: second) }
                try put()
                XCTAssertEqual(ProgramReader.bundleID(at: app.path), id ?? (hasSecond ? "com.example.second" : nil), "\(name) \(hasSecond)")
            }
        }
    }

    /// Nobody writes into the pipe. The reader's own limit ends a wait for one.
    func testAPipeAsThePropertyListIsNotWaitedFor() async throws {
        let app = try makeUnsigned(tempDir()), pipe = app.appendingPathComponent("Contents/Info.plist").path
        try FileManager.default.removeItem(atPath: pipe)
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        let facts = await reader(limit: 5).facts(file: app, session: .none)
        let writer = open(pipe, O_WRONLY | O_NONBLOCK)   // lets go of a reader that does wait
        if writer >= 0 { close(writer) }
        XCTAssertEqual(facts.signature, .unsigned, "not the answer of the clock")
        XCTAssertTrue(facts.bundleID == nil)
    }

    private final class Counter: @unchecked Sendable {   // `count` only under the lock
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    func testTheTimeALookMayTake() {
        XCTAssertEqual(ProgramReader(ourTeam: nil, person: 501) { _ in [] }.limit, 15)
    }

    /// The host's lookup hangs: the answer still comes, as one that took too long, and the late one is dropped.
    func testTheTimeLimit() async throws {
        let app = try makeApp(tempDir(), id: "com.example.practice")
        let go = DispatchSemaphore(value: 0), late = expectation(description: "the lookup went on")
        let slow = reader(limit: 1) { id in
            XCTAssertEqual(id, "com.example.practice")
            _ = go.wait(timeout: .now() + 20)
            late.fulfill()
            return []
        }
        let began = Date()
        let facts = await slow.facts(file: app, session: .none)
        XCTAssertLessThan(Date().timeIntervalSince(began), 15)
        XCTAssertEqual(ProgramVerdict.of(facts), .never(.tookTooLong))
        go.signal()
        await fulfillment(of: [late], timeout: 20)
    }

    /// Copies without a maker, and one that cannot be read.
    func testTheInstalledCopies() async throws {
        let folder = tempDir()
        let app = try makeApp(folder, id: "com.example.practice"), other = try makeApp(folder, name: "Other", id: "com.example.practice")
        let without = await reader { _ in [other] }.facts(file: app, session: .none)
        XCTAssertEqual(without.makersCopyInstalled, false)
        let gone = folder.appendingPathComponent("Gone.app")
        let unknown = await reader { _ in [other, gone] }.facts(file: app, session: .none)
        XCTAssertTrue(unknown.makersCopyInstalled == nil)
        XCTAssertEqual(ProgramVerdict.of(unknown), .ask(lines: [.noMaker], ownBuildBox: true))
    }

    /// #3085: a new bundle id over the old signed identifier: `installed` is asked for both, and for one name once.
    func testTheInstalledCopiesUnderBothNames() async throws {
        let folder = tempDir()
        let app = try makeApp(folder, id: "com.example.new")
        let gone = folder.appendingPathComponent("Gone.app")   // cannot be read: the box, as a maker's copy would give it
        for (identifier, asked, box) in [("com.example.old", 2, true), ("COM.example.New", 1, false)] {
            try sign(app, as: identifier)
            let calls = Counter()
            let facts = await reader { id in
                calls.add()
                return id == "com.example.old" ? [gone] : []
            }.facts(file: app, session: .none)
            XCTAssertEqual(facts.bundleID, "com.example.new")
            XCTAssertEqual(facts.identifier, identifier)
            XCTAssertEqual(calls.value, asked, identifier)
            XCTAssertEqual(ProgramVerdict.of(facts), .ask(lines: [.noMaker], ownBuildBox: box), identifier)
        }
    }

    /// #3085: a file with the setuid bit runs as its owner.
    func testTheUserAFileWouldRunAs() throws {
        XCTAssertEqual(ProgramReader.user(mode: 0o100755, owner: 0, person: 501), 501)
        XCTAssertEqual(ProgramReader.user(mode: 0o104755, owner: 0, person: 501), 0)
        XCTAssertEqual(ProgramReader.user(mode: 0o104755, owner: 501, person: 501), 501)
        XCTAssertEqual(ProgramReader.user(mode: 0o102755, owner: 0, person: 501), 501, "setgid gives no other user")
        let folder = tempDir()
        XCTAssertEqual(ProgramReader.user(ofFile: folder.path, person: 501), 501)
        XCTAssertTrue(ProgramReader.user(ofFile: folder.path + "/none", person: 501) == nil)
        XCTAssertTrue(ProgramReader.user(ofFile: nil, person: 501) == nil)
    }

    /// #3085: the file's own owner is asked for, not only worked out: with the setuid bit it is not the person who starts it.
    func testASetuidFileIsReadAsItsOwners() async throws {
        let file = tempDir().appendingPathComponent("practice")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: file)
        let other = ProgramReader(ourTeam: nil, person: getuid() + 1) { _ in [] }   // someone else than the file's owner
        for (mode, user) in [(mode_t(0o755), getuid() + 1), (0o4755, getuid())] {
            XCTAssertEqual(chmod(file.path, mode), 0)
            let facts = await other.facts(file: file, session: .none)
            XCTAssertEqual(facts.user, user, String(mode, radix: 8))
        }
    }

    // MARK: the pieces a real maker's signature would be needed for

    func testWhatASignatureCheckMeans() {
        let fits: (SecRequirement) -> OSStatus = { _ in errSecSuccess }
        func meaning(_ check: OSStatus, _ team: String?, _ fit: OSStatus = errSecSuccess) -> ProgramFacts.Signature {
            ProgramReader.signature(check, team: team) { _ in fit }
        }
        XCTAssertEqual(ProgramReader.signature(errSecSuccess, team: "ABCDE12345", fits: fits), .valid)
        XCTAssertEqual(meaning(errSecSuccess, nil, errSecCSReqFailed), .valid)
        XCTAssertEqual(meaning(errSecSuccess, "ABCDE12345", errSecCSReqFailed), .invalid, "a team that did not sign it")
        XCTAssertEqual(meaning(errSecSuccess, "ABCDE12345", errSecCSSignatureNotVerifiable), .unreadable)
        XCTAssertEqual(meaning(errSecSuccess, "A\" or anchor apple"), .invalid)
        XCTAssertEqual(meaning(errSecCSUnsigned, nil), .unsigned)
        XCTAssertEqual(meaning(errSecCSSignatureFailed, "ABCDE12345"), .invalid)
        XCTAssertEqual(meaning(errSecCSGuestInvalid, "ABCDE12345"), .invalid)
        XCTAssertEqual(meaning(errSecCSSignatureNotVerifiable, nil), .unreadable)
        XCTAssertEqual(meaning(errSecCSNoSuchCode, nil), .unreadable)
    }

    /// #3085: a certificate from Apple with the team, without the Developer ID mark. The verdict by the parts stands in
    /// ProgramVerdictTests.
    func testADevelopmentCertificateIsNoMaker() throws {
        func meaning(maker: OSStatus, account: OSStatus) -> ProgramFacts.Signature {
            ProgramReader.signature(errSecSuccess, team: "ABCDE12345") { requirement in
                var text: CFString?
                SecRequirementCopyString(requirement, [], &text)
                return (text as String? ?? "").contains("100.6.1.13]") ? maker : account
            }
        }
        XCTAssertEqual(meaning(maker: errSecCSReqFailed, account: errSecSuccess), .development)
        XCTAssertEqual(meaning(maker: errSecCSReqFailed, account: errSecCSReqFailed), .invalid)
        XCTAssertEqual(meaning(maker: errSecCSReqFailed, account: errSecCSSignatureNotVerifiable), .unreadable)
        XCTAssertEqual(meaning(maker: errSecCSSignatureNotVerifiable, account: errSecSuccess), .unreadable)
        XCTAssertEqual(meaning(maker: errSecSuccess, account: errSecCSReqFailed), .valid, "the App Store's")
        let account = try XCTUnwrap(ProgramReader.accountsRequirement("ABCDE12345"))
        var text: CFString?
        XCTAssertEqual(SecRequirementCopyString(account, [], &text), errSecSuccess)
        XCTAssertEqual(text as String?, "anchor apple generic and certificate leaf[subject.OU] = ABCDE12345")
    }

    /// By the text macOS gives back: it writes the brackets only where "or" stands under "and", so Apple's anchor holds for
    /// all three, and the Developer ID mark ("and" binds first) for the team's.
    func testAMakerIsATeamsCertificateOrTheAppStoresBothUnderApple() throws {
        let requirement = try XCTUnwrap(ProgramReader.makersRequirement("ABCDE12345"))
        var text: CFString?
        XCTAssertEqual(SecRequirementCopyString(requirement, [], &text), errSecSuccess)
        XCTAssertEqual(text as String?, "anchor apple generic and (certificate leaf[subject.OU] = ABCDE12345"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */"
            + " or certificate leaf[field.1.2.840.113635.100.6.1.9] /* exists */"
            + " or certificate leaf[field.1.2.840.113635.100.6.1.3] /* exists */)")
        for bad in ["", "A\" or anchor apple", "ABCDE 2345"] { XCTAssertTrue(ProgramReader.makersRequirement(bad) == nil, bad) }
    }

    func testTheEntitlementsOfSecurityPrograms() {
        let network = "com.apple.developer.networking.networkextension"
        XCTAssertEqual(ProgramReader.entitlements(["com.apple.developer.endpoint-security.client": true]), [.endpointSecurity])
        XCTAssertEqual(ProgramReader.entitlements(["com.apple.developer.endpoint-security.client": false]), [])
        XCTAssertEqual(ProgramReader.entitlements([network: ["packet-tunnel-provider", "content-filter-provider-systemextension"]]), [.networkFilter])
        XCTAssertEqual(ProgramReader.entitlements([network: ["packet-tunnel-provider"]]), [])
    }

    /// #3152: of the running program and of its file, also through a link to it, which is judged as the real one.
    func testTheLinksAreReadWithTheSignature() async throws {
        let folder = tempDir(), app = try makeApp(folder, id: "com.example.practice", links: ["HTTPS", "mailto", "practice"])
        let running = await reader().facts(running: try start(practice(app)), session: .none)
        XCTAssertEqual(running.links, [.web, .mail])
        let link = folder.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        let linked = await reader().facts(file: link, session: .none)
        XCTAssertEqual(linked, running)
    }

    func testGarbageForLinksIsNoLinkAndHidesNone() {
        func links(_ types: Any) -> Set<ProgramFacts.Link> { ProgramReader.links(["CFBundleURLTypes": types]) }
        func type(_ schemes: Any) -> [String: Any] { ["CFBundleURLSchemes": schemes] }
        XCTAssertEqual(ProgramReader.links([:]), [])
        let garbage: [Any] = ["http", 7, ["http"], type(["http"]), [type("http")], [type([1, Data(), ["http"]] as [Any])],
                              [type(["httpx", "", " http", "http:"])], Array(repeating: type(["example", 3] as [Any]), count: 1000)]
        for (row, types) in garbage.enumerated() { XCTAssertEqual(links(types), [], "row \(row)") }
        XCTAssertEqual(links([type(["http"])]), [.web])
        XCTAssertEqual(links([type(["Https"])]), [.web])
        XCTAssertEqual(links([type(["MAILTO"])]), [.mail])
        let hidden: [Any] = [7, type("x")] + Array(repeating: type([3, "example"] as [Any]), count: 1000) + [type([3, "http"] as [Any])]
        XCTAssertEqual(links(hidden), [.web])
    }

    func testTheUserOfAToken() {
        func token(effective: UInt32, real: UInt32) -> Data {
            [0, effective, 0, real, 0, 0, 0, 0].withUnsafeBytes { Data($0) }
        }
        XCTAssertEqual(ProgramReader.user(of: token(effective: 501, real: 501), person: 501), 501)
        XCTAssertEqual(ProgramReader.user(of: token(effective: 0, real: 501), person: 501), 0)
        XCTAssertEqual(ProgramReader.user(of: token(effective: 501, real: 0), person: 501), 0)
        XCTAssertTrue(ProgramReader.user(of: Data(count: 8), person: 501) == nil)
    }
}

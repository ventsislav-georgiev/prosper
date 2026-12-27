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
    private func makeApp(_ folder: URL, name: String = "Practice", id: String, part: String? = nil) throws -> URL {
        let app = folder.appendingPathComponent("\(name).app"), programs = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": id, "CFBundleExecutable": "Practice", "CFBundlePackageType": "APPL"]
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

    /// The host's lookup hangs: the answer still comes, unreadable, and the late one is dropped.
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
        XCTAssertEqual(ProgramVerdict.of(facts), .never(.unreadable))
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

    /// By the text macOS gives back: it writes the brackets only where "or" stands under "and", so Apple's anchor holds for
    /// both halves.
    func testAMakerIsATeamsCertificateOrTheAppStoresBothUnderApple() throws {
        let requirement = try XCTUnwrap(ProgramReader.makersRequirement("ABCDE12345"))
        var text: CFString?
        XCTAssertEqual(SecRequirementCopyString(requirement, [], &text), errSecSuccess)
        XCTAssertEqual(text as String?, "anchor apple generic and (certificate leaf[subject.OU] = ABCDE12345"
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

import Darwin
import Security
import XCTest
@testable import StatsCore

/// #3236: the signatures of the programs of services: made-up files, and made-up bundles that are signed here by nobody in particular.
final class LaunchSignersTests: XCTestCase {
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var _paths: [String] = [], _answer = ProcessSignature.apple
        var paths: [String] { lock.withLock { _paths } }
        var answer: ProcessSignature { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }
        func store(most: Int = LaunchSignerStore.most) -> LaunchSignerStore {
            LaunchSignerStore(most: most) { path in self.lock.withLock { self._paths.append(path); return self._answer } }
        }
    }
    private func file(_ name: String, in dir: URL, _ text: String = "made up") throws -> String {
        let file = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file.path
    }

    func testAFileIsReadOnceUntilItChanges() throws {
        let dir = tempDir(), reads = Reads(), store = reads.store(), one = try file("one", in: dir)
        XCTAssertEqual([store.signer(one), store.signer(one)], [.signed(.apple), .signed(.apple)])
        XCTAssertEqual(reads.paths.count, 1)
        // The same length: only the times and the number of the file tell it.
        _ = try file("one", in: dir, "MADE UP")
        reads.answer = .notSigned
        XCTAssertEqual(store.signer(one), .signed(.notSigned))
        XCTAssertEqual(reads.paths.count, 2)
    }

    /// #3381: the signature of the main program covers the property list too.
    func testAChangedListOfItsBundleIsReadAgain() throws {
        let dir = tempDir(), reads = Reads(), store = reads.store(), inside = dir.appendingPathComponent("Example.app/Contents")
        try FileManager.default.createDirectory(at: inside.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let tool = try file("tool", in: inside.appendingPathComponent("MacOS")), list = try file("Info.plist", in: inside)
        XCTAssertEqual([store.signer(tool), store.signer(tool)], [.signed(.apple), .signed(.apple)])
        XCTAssertEqual(reads.paths.count, 1)
        _ = try file("Info.plist", in: inside, "MADE UP")
        reads.answer = .notSigned
        XCTAssertEqual(store.signer(tool), .signed(.notSigned))
        try FileManager.default.removeItem(atPath: list)
        _ = [store.signer(tool), store.signer(tool)]
        XCTAssertEqual(reads.paths.count, 3, "once for each state")
    }

    func testWhatCouldNotBeReadIsAskedAgain() throws {
        let reads = Reads(), store = reads.store(), one = try file("one", in: tempDir())
        reads.answer = .notRead("busy")
        XCTAssertEqual(store.signer(one), .signed(.notRead("busy")))
        reads.answer = .adHoc
        XCTAssertEqual(store.signer(one), .signed(.adHoc))
    }

    func testItKeepsNoMoreThanItsLimit() throws {
        let dir = tempDir(), reads = Reads(), store = reads.store(most: 2)
        for name in ["a", "b", "c", "d", "e"] {
            _ = store.signer(try file(name, in: dir))
            XCTAssertLessThanOrEqual(store.count, 2)
        }
        XCTAssertEqual(reads.paths.count, 5)
    }

    func testNoFileIsMissingAndAGuardedOneIsNotOpened() throws {
        let dir = tempDir(), reads = Reads(), store = reads.store()
        func link(_ name: String, to path: String) throws -> String {
            let link = dir.appendingPathComponent(name).path
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
            return link
        }
        XCTAssertEqual(store.signer("/nowhere/to/be/found"), .missing)
        XCTAssertEqual(store.signer(try link("dangling", to: "/nowhere/to/be/found")), .missing)
        let guarded = LaunchSigner.signed(.notRead(LaunchSignerStore.guarded))
        for path in ["/Users/example/Documents/tool", "/users/example/documents/tool", "/Users/example/Pictures/tool", "/Users/example/.Trash/tool", "/net/example/tool"] {
            XCTAssertEqual(store.signer(path), guarded, "\(path): also when it is not there: nobody looked")
        }
        XCTAssertEqual(store.signer(try link("away", to: "/Volumes")), guarded, "by where its link leads")
        guard case .signed(.notRead) = store.signer(dir.path) else { return XCTFail("a folder is no program") }
        XCTAssertEqual(reads.paths, [])
    }

    /// #3442: a hole in a file takes no room on the disk.
    func testAVeryLargeProgramIsNotRead() throws {
        let dir = tempDir(), reads = Reads(), store = reads.store(), path = try file("large", in: dir), handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(LaunchSignerStore.largest) + 1)
        XCTAssertEqual(store.signer(path), .signed(.notRead("it is too large")))
        XCTAssertEqual(reads.paths, [])
        try handle.truncate(atOffset: UInt64(LaunchSignerStore.largest))
        XCTAssertEqual(store.signer(path), .signed(.apple))
    }

    func testWhatIsBad() {
        let bad: [LaunchSigner] = [.missing, .signed(.notSigned), .signed(.notValid("changed"))]
        let good: [LaunchSigner] = [.signed(.apple), .signed(.appStore(team: nil)), .signed(.developer(name: nil, team: nil)), .signed(.other(name: nil)), .signed(.adHoc), .signed(.notRead("busy"))]
        XCTAssertEqual(bad.map(\.isBad), [true, true, true])
        XCTAssertFalse(good.contains(where: \.isBad), "not read is not bad")
    }

    func testWhichFileCounts() {
        func path(_ written: String?, _ loaded: String?) -> String? {
            var plist = LaunchPlist(path: "/made/up/com.example.one.plist", place: .own)
            plist.take(["Label": "com.example.one"].merging(written.map { ["Program": $0] } ?? [:]) { $1 })
            return LaunchJobReader.joined([plist], [.user: [LaunchLoaded(label: "com.example.one", program: loaded)], .system: []], [:]).jobs.first?.signedPath
        }
        XCTAssertEqual(path("/usr/bin/a", "/usr/bin/b"), "/usr/bin/a")
        XCTAssertEqual(path("tool", "/usr/bin/b"), "/usr/bin/b", "launchd knows where it is")
        XCTAssertTrue(path("tool", nil) == nil && path(nil, nil) == nil)
    }

    // MARK: real signatures on made-up bundles

    private func makeBundle(_ name: String, in dir: URL, megabytes: Int, isSigned: Bool) throws -> URL {
        let programs = dir.appendingPathComponent("\(name).app/Contents/MacOS"), program = programs.appendingPathComponent("tool")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.\(name)", "CFBundleExecutable": "tool", "CFBundlePackageType": "APPL"], format: .xml, options: 0)
            .write(to: programs.deletingLastPathComponent().appendingPathComponent("Info.plist"))
        try Data(count: megabytes << 20).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        guard isSigned else { return program }
        let sign = Process(), ended = DispatchSemaphore(value: 0)
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-s", "-", "-f", programs.deletingLastPathComponent().deletingLastPathComponent().path]
        (sign.standardOutput, sign.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        sign.terminationHandler = { _ in ended.signal() }
        try sign.run()
        guard ended.wait(timeout: .now() + 30) == .success else { sign.terminate(); throw CocoaError(.fileReadUnknown) }
        XCTAssertEqual(sign.terminationStatus, 0)
        return program
    }

    func testRealSignatures() throws {
        let dir = tempDir(), store = LaunchSignerStore()
        XCTAssertEqual(store.signer("/bin/ls"), .signed(.apple))
        XCTAssertEqual(store.signer(try makeBundle("unsigned", in: dir, megabytes: 1, isSigned: false).path), .signed(.notSigned))
        let program = try makeBundle("signed", in: dir, megabytes: 1, isSigned: true)
        XCTAssertEqual(store.signer(program.path), .signed(.adHoc))
        let file = try FileHandle(forWritingTo: program)
        try file.seek(toOffset: 5_000)
        try file.write(contentsOf: Data([1]))
        try file.close()
        guard case .signed(.notValid) = store.signer(program.path) else { return XCTFail("changed after it was signed: \(store.signer(program.path))") }
    }

    /// Only a number for a person: how long the first look at large programs takes, and the second.
    func testMeasureLargePrograms() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy") }
        let dir = tempDir(), store = LaunchSignerStore()
        let programs = try (0..<8).map { try makeBundle("large\($0)", in: dir, megabytes: 64, isSigned: true) }
        for round in ["first", "second"] {
            let clock = ContinuousClock(), time = clock.measure { for one in programs { XCTAssertEqual(store.signer(one.path), .signed(.adHoc)) } }
            print("SIGNERS \(round): 8 programs of 64 MB in \(time)")
        }
    }
}

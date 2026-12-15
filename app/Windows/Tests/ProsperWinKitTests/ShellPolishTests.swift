import Foundation
import XCTest

/// #2585 (QA q1566 n1-n3): the shell's loop releases its handlers when run() returns, every struct size handed to
/// Win32 is the stride (C's sizeof), and CONOUT$ is opened read-write, shared both ways, with the console set to UTF-8.
/// The code is Windows-only (ProsperWin and the Win32 parts of ProsperWinKit), so its source is checked; the checkout
/// is CRLF on Windows, so lines are split with isNewline.
final class WindowsShellPolishTests: XCTestCase {
    private var bound: TestBound?
    override func setUp() {
        super.setUp()
        bound = TestBound.arm(name)
    }
    override func tearDown() {
        bound?.cancel()
        bound = nil
        super.tearDown()
    }

    func testThisClassRunsUnderTheBound() {
        assertRunsUnderTheBound { bound }
    }

    /// app/Windows/Sources.
    private var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
    }

    /// The trimmed lines of `file` under Sources.
    private func lines(_ file: String) throws -> [String] {
        try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Every .swift file under Sources, by path relative to it.
    private func swiftFiles() throws -> [String] {
        let root = sources.standardizedFileURL.path
        guard let walk = FileManager.default.enumerator(atPath: root) else { return [] }
        return walk.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }
            .map { $0.replacingOccurrences(of: "\\", with: "/") }.sorted()
    }

    /// n2: no struct size handed to Win32 is `MemoryLayout.size` (which leaves out the trailing padding C's sizeof
    /// counts); every cbSize is set from `.stride`.
    func testEveryStructSizeHandedToWin32IsTheStride() throws {
        let files = try swiftFiles()
        XCTAssertTrue(files.contains("ProsperWin/MessageLoop.swift"), "the walk missed ProsperWin: \(files)")
        XCTAssertTrue(files.contains("ProsperWinKit/SecureFocus.swift"), "the walk missed ProsperWinKit: \(files)")
        var sized: [String] = []
        var cbSizes: [String] = []
        for file in files {
            for line in try lines(file) where !line.hasPrefix("//") {
                if line.range(of: #"MemoryLayout<[^>]+>\.size\b"#, options: .regularExpression) != nil
                    || line.contains(".size(ofValue:") {
                    sized.append("\(file): \(line)")
                }
                if line.contains(".cbSize = ") { cbSizes.append("\(file): \(line)") }
            }
        }
        XCTAssertEqual(sized, [], "a Win32 size is MemoryLayout.size, not .stride")
        XCTAssertEqual(cbSizes.count, 11, "the cbSize sites moved: \(cbSizes)")
        XCTAssertEqual(cbSizes.filter { !$0.contains(">.stride)") }, [], "a cbSize is not set from .stride")
        let tray = try lines("ProsperWin/Tray.swift")
        XCTAssertTrue(tray.contains("data.cbSize = DWORD(MemoryLayout<NOTIFYICONDATAW>.stride)"))
        let loop = try lines("ProsperWin/MessageLoop.swift")
        XCTAssertTrue(loop.contains { $0.hasPrefix("wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.stride)") })
    }

    /// n1: run() releases the handlers, onTurn and MessageLoop.current on every return (a defer, first thing), so the
    /// closures that capture the loop stop keeping it alive and its deinit (DestroyWindow) runs.
    func testTheLoopReleasesItsHandlersWhenRunReturns() throws {
        let loop = try lines("ProsperWin/MessageLoop.swift")
        guard let run = loop.firstIndex(of: "func run() -> Int32 {"), run + 1 < loop.count else {
            return XCTFail("MessageLoop.run() not found")
        }
        XCTAssertEqual(loop[run + 1], "defer { releaseHandlers() }", "run() does not release its handlers first")
        guard let release = loop.firstIndex(of: "func releaseHandlers() {"),
              let end = loop[release...].firstIndex(of: "}") else {
            return XCTFail("MessageLoop.releaseHandlers() not found")
        }
        XCTAssertEqual(Array(loop[(release + 1)..<end]), [
            "handlers = [:]",
            "onTurn = nil",
            "if MessageLoop.current === self { MessageLoop.current = nil }",
        ])
    }

    /// n3: inside the AttachConsole branch, the console's output code page is set to CP_UTF8 (the text is UTF-8)
    /// and CONOUT$ is opened GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, OPEN_EXISTING.
    func testTheParentConsoleIsOpenedReadWriteSharedAndUTF8() throws {
        let loop = try lines("ProsperWin/MessageLoop.swift")
        guard let attach = loop.firstIndex(of: "if AttachConsole(DWORD(bitPattern: -1)) {"),
              let end = loop[attach...].firstIndex(of: "}") else {
            return XCTFail("the AttachConsole branch not found")
        }
        let branch = Array(loop[(attach + 1)..<end])
        XCTAssertEqual(branch.filter { $0.contains("SetConsoleOutputCP(") }, ["_ = SetConsoleOutputCP(UINT(65001))  // CP_UTF8"])
        XCTAssertEqual(branch.filter { $0.contains("CreateFileW(") },
                       ["CreateFileW($0, DWORD(0xC000_0000), DWORD(0x0000_0003), nil, DWORD(3), 0, nil)"])
        XCTAssertEqual(loop.filter { $0.contains("SetConsoleOutputCP(") }.count, 1, "the code page is set outside the branch")
        XCTAssertEqual(loop.filter { $0.contains("CreateFileW(") }.count, 1)
    }
}

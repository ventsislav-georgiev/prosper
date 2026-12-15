import Foundation
import XCTest

#if os(Windows)
import WinSDK
#endif

/// #2579: a wall-clock bound on one test. When it expires before `cancel()`, `expire` gets one line naming the test.
/// The runner's `swift test` output is buffered, so a hung test showed only as the job timeout, with no name (#2579
/// r1). A class arms one per test in setUp (`TestBound.arm`) and cancels it in tearDown, which XCTest runs after the
/// teardown blocks, so a hang in one of those is bounded too. Each class does it itself, not through a shared base
/// class, so test discovery on the runner only ever sees direct XCTestCase subclasses.
final class TestBound {
    /// Every row of the classes that arm one takes milliseconds; a minute is far past any slow runner.
    static let seconds: Double = 60

    let name: String
    let seconds: Double
    private let item: DispatchWorkItem

    init(name: String, seconds: Double, expire: @escaping @Sendable (String) -> Void) {
        self.name = name
        self.seconds = seconds
        let line = "TEST BOUND: \(name) still running after \(seconds) s; ending the test process\n"
        item = DispatchWorkItem { expire(line) }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
    }

    /// The production bound for the test `name`: `seconds`, then `endTestProcess`.
    static func arm(_ name: String) -> TestBound {
        TestBound(name: name, seconds: seconds, expire: { TestBound.endTestProcess($0) })
    }

    var isCancelled: Bool { item.isCancelled }

    func cancel() {
        item.cancel()
    }

    /// The production `expire`: the line to stderr (unbuffered), then the process ends at once. No atexit handler or
    /// static destructor runs, since the hung thread may hold a lock one of them takes.
    static func endTestProcess(_ line: String) {
        FileHandle.standardError.write(Data(line.utf8))
        #if os(Windows)
        _ = TerminateProcess(GetCurrentProcess(), 1)
        #else
        _exit(1)
        #endif
    }
}

extension XCTestCase {
    /// The class's setUp armed a production bound for this test and its tearDown cancels it (then setUp arms it again
    /// for XCTest's own tearDown).
    func assertRunsUnderTheBound(_ bound: () -> TestBound?, file: StaticString = #filePath, line: UInt = #line) {
        guard let armed = bound() else { return XCTFail("setUp armed no bound", file: file, line: line) }
        XCTAssertEqual(armed.name, name, file: file, line: line)
        XCTAssertEqual(armed.seconds, TestBound.seconds, file: file, line: line)
        XCTAssertFalse(armed.isCancelled, file: file, line: line)
        tearDown()
        XCTAssertTrue(armed.isCancelled, "tearDown did not cancel the bound", file: file, line: line)
        XCTAssertTrue(bound() == nil, "tearDown kept the bound", file: file, line: line)
        setUp()
    }
}

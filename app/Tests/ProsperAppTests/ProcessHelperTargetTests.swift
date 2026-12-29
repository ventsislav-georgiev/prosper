import Foundation
import XCTest

/// #3199: the core of the root helper is reads and rules only, and no program holds it yet.
final class ProcessHelperTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func sources() throws -> [(name: String, text: String)] {
        let dir = Self.appDir.appendingPathComponent("Sources/ProcessHelperCore", isDirectory: true)
        let files = try FileManager.default.subpathsOfDirectory(atPath: dir.path).filter { $0.contains(".") }
        XCTAssertGreaterThanOrEqual(files.count, 7)
        return try files.map { ($0, try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) }
    }

    func testNoProductAndNoProgramLinksIt() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessHelperCore",\s*dependencies:\s*\["ProtectedPrograms"\]\s*\)/#))
        XCTAssertEqual(app.matches(of: #/"ProcessHelperCore"/#).count, 2, "its own declaration and the tests")
        let tests = try XCTUnwrap(app.range(of: #"name: "ProsperAppTests""#))
        XCTAssertTrue(app[tests.upperBound...].contains(#""ProcessHelperCore""#), "the second one is the tests' own")
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessHelperCore"))
    }

    func testItImportsFoundationDarwinAndTheListsOnly() throws {
        for (name, text) in try sources() {
            XCTAssertTrue(name.hasSuffix(".swift"), name)
            XCTAssertTrue(Set(ImportScan.modules(in: text)).isSubset(of: ["Darwin", "Foundation", "ProtectedPrograms"]), name)
        }
    }

    /// Whole words, in comments too: what is not named here is not done here.
    func testNoActionNoMemoryAndNoLogOfItsOwn() throws {
        let words = ["mach_vm_\\w+", "vm_read\\w*", "vm_write", "\\w*_for_pid", "processor_set\\w*", "thread_get_state", "ptrace",
                     "kill", "killpg", "SIG[A-Z]+", "proc_signal\\w*", "task_suspend\\w*", "pid_suspend", "pid_resume", "setpriority",
                     "proc_setpriority", "proc_terminate", "posix_spawn\\w*", "Process", "fork", "exec[lv]\\w*", "dlopen", "dlsym",
                     "Logger", "NSLog", "os_log", "syslog", "print", "debugPrint", "dump", "NSXPC\\w*", "xpc_\\w+", "SMAppService",
                     "unlink", "rename", "write", "O_WRONLY", "O_RDWR", "O_CREAT"]
        let any = try NSRegularExpression(pattern: "(?<![A-Za-z0-9_])(?:\(words.joined(separator: "|")))(?![A-Za-z0-9_])")
        func first(_ text: String) -> String? {
            any.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).map { (text as NSString).substring(with: $0.range) }
        }
        XCTAssertEqual(first("x = kill(pid, SIGSTOP)"), "kill", "control")
        XCTAssertEqual(first("a SIGSTOP"), "SIGSTOP", "control")
        XCTAssertEqual(first("task_for_pid(a)"), "task_for_pid", "control")
        XCTAssertEqual(first("Logger("), "Logger", "control")
        XCTAssertEqual(first("p = Process()"), "Process", "control")
        XCTAssertNil(first("skill writes HelperFrame.Writer"), "control")
        for (name, text) in try sources() { XCTAssertNil(first(text), name) }
    }

    /// A line is made of numbers and closed lists; `text` is the only text in the file, and it is what comes out.
    func testTheLogTakesNoText() throws {
        let log = try XCTUnwrap(try sources().first { $0.name == "HelperLog.swift" }).text
        let code = log.split(separator: "\n").filter { !$0.drop { $0 == " " }.hasPrefix("//") }.joined(separator: "\n")
        XCTAssertEqual(code.matches(of: /\b(?:String|Substring|Character|Data|Any|Error|URL|StaticString|CustomStringConvertible)\b/).count, 1)
        XCTAssertTrue(code.contains("var text: String {"))
    }
}

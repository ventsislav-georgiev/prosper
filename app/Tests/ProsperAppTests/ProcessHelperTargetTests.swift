import Foundation
import ProcessHelperService
import XCTest

/// #3199, #3200: the root helper is reads and rules only, and nobody registers it yet.
final class ProcessHelperTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func sources() throws -> [(name: String, text: String)] {
        let dir = Self.appDir.appendingPathComponent("Sources/ProcessHelperCore", isDirectory: true)
        let files = try FileManager.default.subpathsOfDirectory(atPath: dir.path).filter { $0.contains(".") }
        XCTAssertGreaterThanOrEqual(files.count, 7)
        return try files.map { ($0, try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) }
    }

    func testOnlyTheHelperLinksIt() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessHelperCore",\s*dependencies:\s*\["ProtectedPrograms"\]\s*\)/#))
        XCTAssertEqual(app.matches(of: #/"ProcessHelperCore"/#).count, 3, "its own declaration, the service and the tests")
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessHelperService",\s*dependencies:\s*\["ProcessHelperCore", "ProtectedPrograms"\],/#))
        XCTAssertNotNil(app.firstMatch(of: #/\.executableTarget\(\s*name:\s*"ProsperProcessHelper",\s*dependencies:\s*\["ProcessHelperService"\]\s*\)/#))
        XCTAssertEqual(app.matches(of: #/"ProcessHelperService"/#).count, 3, "its own declaration, the program and the tests")
        let tests = try XCTUnwrap(app.range(of: #"name: "ProsperAppTests""#))
        XCTAssertTrue(app[tests.upperBound...].contains(#""ProcessHelperCore""#), "the last one is the tests' own")
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessHelper"))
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

/// #3200: the same for its service and its program.
final class ProcessHelperServiceSourceTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func sources(_ target: String) throws -> [String: String] {
        let dir = Self.appDir.appendingPathComponent("Sources/" + target, isDirectory: true)
        let files = try FileManager.default.subpathsOfDirectory(atPath: dir.path).filter { $0.contains(".") }
        return Dictionary(uniqueKeysWithValues: try files.map { ($0, try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) })
    }
    private func words(_ pattern: String, _ text: String) throws -> Set<String> {
        let any = try NSRegularExpression(pattern: "(?<![A-Za-z0-9_])(?:\(pattern))(?![A-Za-z0-9_])")
        return Set(any.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { (text as NSString).substring(with: $0.range) })
    }

    func testImports() throws {
        XCTAssertEqual(try sources("ProsperProcessHelper").mapValues(ImportScan.modules), ["main.swift": ["ProcessHelperService"]])
        let service = try sources("ProcessHelperService")
        XCTAssertGreaterThanOrEqual(service.count, 6)
        XCTAssertEqual(Set(service.values.flatMap(ImportScan.modules)),
                       ["Darwin", "Dispatch", "Foundation", "os", "SystemConfiguration", "ProcessHelperCore", "ProtectedPrograms"])
    }

    /// In comments too. What a file needs is named with it.
    func testNoActionsAndNoMemory() throws {
        let never = ["mach_vm_\\w+", "vm_\\w+", "\\w*_for_pid", "processor_set\\w*", "thread_\\w+_state", "ptrace", "kill", "killpg", "SIG[A-Z_]+",
                     "proc_signal\\w*", "task_suspend\\w*", "pid_suspend", "pid_resume", "setpriority", "proc_set\\w+", "proc_terminate",
                     "proc_listpidspath", "posix_spawn\\w*", "Process", "fork", "exec[lv]\\w*", "dlopen", "dlsym", "Logger", "NSLog", "os_log",
                     "syslog", "print", "debugPrint", "dump", "SMAppService", "launchctl", "chown", "fchown", "fchownat", "FileManager",
                     "rename\\w*", "unlink\\w*", "mkdir\\w*", "chmod", "fchmod", "write", "O_WRONLY", "O_RDWR", "O_CREAT"].joined(separator: "|")
        let allowed: [String: Set<String>] = [
            "ProcessHelperServer.swift": ["SIGTERM"], "ProcessHelperDaemon.swift": ["SIGTERM", "SIG_IGN", "Logger"],
            "ProcessHelperReads.swift": ["task_name_for_pid"],
            "HelperSwitchFile.swift": ["mkdir", "fchmod", "unlinkat", "renameat", "write", "O_WRONLY", "O_CREAT"]]
        XCTAssertEqual(try words(never, "x = kill(pid, SIGSTOP); task_for_pid(a)"), ["kill", "SIGSTOP", "task_for_pid"], "control")
        for (name, text) in try sources("ProcessHelperService").merging(sources("ProsperProcessHelper"), uniquingKeysWith: { a, _ in a }) {
            XCTAssertEqual(try words(never, text), allowed[name] ?? [], name)
        }
    }

    /// Every function of the kernel the calls use, and the empty records they hand over.
    func testTheKernelCallsAreTheseOnly() throws {
        let reads = try XCTUnwrap(try sources("ProcessHelperService")["ProcessHelperReads.swift"])
        XCTAssertEqual(try words("(?:proc_|task_|mach_|sysctl|csops)\\w*(?=\\()", reads),
                       ["proc_pidinfo", "proc_pidfdinfo", "proc_listpids", "proc_pid_rusage", "sysctl", "sysctlbyname", "task_name_for_pid", "task_info",
                        "mach_port_deallocate", "mach_port_name_t", "mach_msg_type_number_t", "task_flavor_t", "proc_taskinfo", "proc_threadinfo",
                        "proc_fdinfo", "proc_vnodepathinfo", "proc_regionwithpathinfo"])
    }

    func testOneLoggerThatTakesALineOnly() throws {
        let all = try sources("ProcessHelperService").values.joined(separator: "\n")
        XCTAssertEqual(all.components(separatedBy: "logger").count, 3, "made once and used once")
        XCTAssertTrue(all.contains(#"func log(_ line: HelperLogLine) { logger.notice("\(line.text, privacy: .public)") }"#))
    }

    /// The bundle's job has the program's name, and neither the app nor its engine knows it.
    func testNobodyRegistersIt() throws {
        let repo = Self.appDir.deletingLastPathComponent()
        let bundle = try String(contentsOf: repo.appendingPathComponent("scripts/bundle.sh"), encoding: .utf8)
        XCTAssertTrue(bundle.contains("PROCESS_HELPER_LABEL=\"\(ProcessHelper.label)\"\n"))
        let dir = Self.appDir.appendingPathComponent("Sources")
        var seen = 0
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") && !file.hasPrefix("ProcessHelper") {
            seen += 1
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(text.contains(ProcessHelper.label), file)
        }
        XCTAssertGreaterThan(seen, 500)
    }
}

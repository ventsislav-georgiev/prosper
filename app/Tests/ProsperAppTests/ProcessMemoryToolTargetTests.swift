import Foundation
import XCTest

/// #3053: what the memory tool's sources may and may not hold. Read as text only.
final class ProcessMemoryToolTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func sources(_ target: String) throws -> [String: String] {
        let dir = Self.appDir.appendingPathComponent("Sources/\(target)")
        var out: [String: String] = [:]
        for case let f as URL in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) ?? .init() where f.pathExtension == "swift" {
            out[f.lastPathComponent] = try String(contentsOf: f, encoding: .utf8)
        }
        XCTAssertFalse(out.isEmpty, target)
        return out
    }

    /// Without what stands between `#if DEBUG` and its `#endif`. No other `#` line may be in these sources.
    private func release(_ text: String, _ file: String) -> String {
        var out: [Substring] = [], isDebug = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let word = line.trimmingCharacters(in: .whitespaces)
            if word.hasPrefix("#") {
                XCTAssertEqual(word, isDebug ? "#endif" : "#if DEBUG", file)
                isDebug.toggle()
            } else if !isDebug {
                out.append(line)
            }
        }
        XCTAssertFalse(isDebug, file)
        return out.joined(separator: "\n")
    }

    private func count(_ word: String, _ text: String) -> Int { text.components(separatedBy: word).count - 1 }

    func testTheImportsHaveNoWindowCode() throws {
        let allowed: [String: Set<String>] = [
            "ProcessMemoryToolCore": ["CCPoolKeeperCore", "Darwin", "Foundation", "ProcessMemoryCore", "ProsperAppStageCore", "ProtectedPrograms"],
            "ProsperMemoryTool": ["Darwin", "Foundation", "ProcessMemoryToolCore", "ProsperAppStageCore"],
            "ProcessMemoryToolAppSide": ["Darwin", "Foundation", "ProcessMemoryCore", "ProcessMemoryToolCore", "ProsperAppBlock", "ProsperAppStageCore"],
        ]
        for (target, modules) in allowed {
            for (file, text) in try sources(target) { XCTAssertEqual(Set(ImportScan.modules(in: text)).subtracting(modules), [], file) }
        }
    }

    /// The control port is never asked for, and the read port in one place, reached by one call after the yes.
    func testOnlyTheReadPortIsAskedForAndInOnePlace() throws {
        var all = ""
        for target in ["ProcessMemoryToolCore", "ProsperMemoryTool", "ProcessMemoryToolAppSide"] {
            for (file, text) in try sources(target) {
                for word in ["task_for_pid", "processor_set", "TASK_KERNEL_PORT", "mach_vm_", "MachWriter", "ptrace", "task_suspend", "thread_"] {
                    XCTAssertFalse(text.contains(word), "\(file): \(word)")
                }
                if file != "LabPort.swift" { XCTAssertFalse(text.contains("_for_pid") || text.contains("LabPort.system("), file) }
                all += text
            }
        }
        XCTAssertEqual(count("\"task_read_for_pid\"", all), 1)
        XCTAssertEqual(count("task_name_for_pid(", all), 1)
        XCTAssertEqual(count("task_get_special_port(", all), 1, "the tests' LabPort.gift; no release path has it, see below")
        XCTAssertEqual(count("task_get_special_port(whole, TASK_READ_PORT, &port)", all), 1)
        XCTAssertEqual(count("LabPort.system", all), 1, "the default of LabSystem")
        XCTAssertEqual(count(".readPort(", all), 1, "one call, not repeated")
        let server = try XCTUnwrap(sources("ProcessMemoryToolCore")["LabServer.swift"])
        let yes = try XCTUnwrap(server.range(of: "guard answer == .read else { return leave(.failed(.no)) }")), call = try XCTUnwrap(server.range(of: "system.readPort("))
        XCTAssertLessThan(yes.lowerBound, call.lowerBound)
    }

    /// The shipped program has nobody to ask, so its answer is no.
    func testNoReleasePathMakesAnAsker() throws {
        for target in ["ProcessMemoryToolCore", "ProsperMemoryTool", "ProcessMemoryToolAppSide"] {
            for (file, text) in try sources(target) {
                let code = release(text, file)
                for word in [": LabAsking {", "LabMadeUpAsker", "skipsSignature", "LabPort.gift", "func gift", "giftWord", "task_get_special_port", "TASK_READ_PORT",
                             "mach_msg(", "mach_msg_header_t", "mach_ports_", "mach_port_allocate", "--"] {
                    let found = code.split(separator: "\n").filter { $0.contains(word) && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    XCTAssertEqual(found, [], "\(file): \(word)")
                }
            }
        }
        let program = release(try XCTUnwrap(sources("ProcessMemoryToolCore")["LabProgram.swift"]), "LabProgram.swift")
        XCTAssertEqual(count("LabProgram(", program), 1)
        XCTAssertTrue(program.contains("LabProgram(peer: .parent(), system: LabSystem(), asker: nil,"))
        let main = try XCTUnwrap(sources("ProsperMemoryTool")["main.swift"])
        XCTAssertTrue(main.contains("asker: program.asker"))
    }

    /// sec-1, M7: nothing of a target goes to a log, to the output or to a file of ours but the one of old values.
    func testTheToolWritesNoLogAndNoFile() throws {
        for target in ["ProcessMemoryToolCore", "ProsperMemoryTool"] {
            for (file, text) in try sources(target) {
                for word in ["Logger", "os_log", "NSLog", "print(", "debugPrint", "dump(", "FileHandle", "write(to", "createFile", "fatalError", "precondition", "syslog", "UserDefaults"] {
                    XCTAssertFalse(text.contains(word), "\(file): \(word)")
                }
            }
        }
    }

    func testNothingInProsperUsesItAndTheRootDoesNotOfferIt() throws {
        for (file, text) in try sources("ProsperApp") {
            for word in ["ProcessMemoryTool", "ProsperMemoryTool", "MemoryToolClient"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
        }
        let repo = Self.appDir.deletingLastPathComponent()
        let root = try String(contentsOf: repo.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessMemoryTool") || root.contains("ProsperMemoryTool"))
        for script in ["bundle.sh", "build.sh", "nested-entitlements.sh"] {
            let text = try String(contentsOf: repo.appendingPathComponent("scripts/\(script)"), encoding: .utf8)
            XCTAssertFalse(text.contains("ProsperMemoryTool"), "\(script): part B takes it along, with its row in nested-entitlements.sh")
        }
    }

    func testItsOneRightIsTheDebuggers() throws {
        let file = Self.appDir.deletingLastPathComponent().appendingPathComponent("scripts/ProsperMemoryTool.entitlements")
        let rights = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Bool]
        XCTAssertEqual(rights, ["com.apple.security.cs.debugger": true])
    }
}

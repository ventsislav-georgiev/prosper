import Foundation
import XCTest

/// #3053: what the memory tool's sources may and may not hold. Read as text only.
final class ProcessMemoryToolTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private static let targets = ["ProcessMemoryToolCore", "ProcessMemoryToolQuestion", "ProsperMemoryTool", "ProcessMemoryToolAppSide"]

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

    /// #3392: window code is in the target of the question alone, and the program that starts its run loop.
    func testTheImportsHaveWindowCodeOnlyInTheQuestion() throws {
        let allowed: [String: Set<String>] = [
            "ProcessMemoryToolCore": ["CCPoolKeeperCore", "Darwin", "Foundation", "ProcessMemoryCore", "ProsperAppStageCore", "ProtectedPrograms"],
            "ProcessMemoryToolQuestion": ["AppKit", "Foundation", "ProcessMemoryToolCore", "ProtectedPrograms"],
            "ProsperMemoryTool": ["AppKit", "Darwin", "Foundation", "ProcessMemoryToolCore", "ProcessMemoryToolQuestion", "ProsperAppStageCore"],
            "ProcessMemoryToolAppSide": ["Darwin", "Foundation", "ProcessMemoryCore", "ProcessMemoryToolCore", "ProsperAppBlock", "ProsperAppStageCore"],
        ]
        for (target, modules) in allowed {
            for (file, text) in try sources(target) { XCTAssertEqual(Set(ImportScan.modules(in: text)).subtracting(modules), [], file) }
        }
    }

    /// Each port is asked for in one place, reached by one call: the read port after the yes, the control port (#3411) by the hand that
    /// changes values. One writer is made, of the port in hand.
    func testEachPortIsAskedForInOnePlace() throws {
        var all = ""
        for target in Self.targets {
            for (file, text) in try sources(target) {
                for word in ["processor_set", "TASK_KERNEL_PORT", "mach_vm_", "mach_vm_protect", "vm_protect", "ptrace", "task_suspend", "thread_"] {
                    XCTAssertFalse(text.contains(word), "\(file): \(word)")
                }
                if file != "LabPort.swift" { XCTAssertFalse(text.contains("_for_pid") || text.contains("LabPort.system(") || text.contains("LabPort.control("), file) }
                if file != "LabHand.swift" { XCTAssertFalse(text.contains(".controlPort("), file) }
                all += text
            }
        }
        XCTAssertEqual(count("\"task_read_for_pid\"", all), 1)
        XCTAssertEqual(count("task_name_for_pid(", all), 1)
        XCTAssertEqual(count("task_get_special_port(", all), 1, "the tests' LabPort.gift; no release path has it, see below")
        XCTAssertEqual(count("task_get_special_port(whole, TASK_READ_PORT, &port)", all), 1)
        XCTAssertEqual(count("LabPort.system", all), 1, "the default of LabSystem")
        XCTAssertEqual(count(".readPort(", all), 1, "one call, not repeated")
        XCTAssertEqual(count("task_for_pid(", all), 1)
        XCTAssertEqual(count("LabPort.control)", all), 1, "the default of LabSystem")
        XCTAssertEqual(count(".controlPort(", all), 1)
        XCTAssertEqual(count("MachWriter(", all), 1)
        XCTAssertEqual(count("LabHand(", all), 1)
        let server = try XCTUnwrap(sources("ProcessMemoryToolCore")["LabServer.swift"])
        let yes = try XCTUnwrap(server.range(of: "guard case .yes(let yes) = answer, yes.about == about else { return leave(.failed(.no)) }")), call = try XCTUnwrap(server.range(of: "system.readPort(yes)"))
        XCTAssertLessThan(yes.lowerBound, call.lowerBound)
    }

    /// sec-1, M8: no way to a port without the yes of the button. What asks macOS takes a LabYes; a release makes one in the
    /// handler of Allow Reading alone, and that is run by the button alone. #3411: this yes is for reading, and nothing in a release makes
    /// one for changing yet, so a release cannot change anything yet. The button that does goes into this list.
    func testOnlyTheButtonsHandlerMakesAYes() throws {
        var made: [String] = [], answered: [String] = []
        for target in Self.targets {
            for (file, text) in try sources(target) {
                for line in release(text, file).split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    if line.contains("LabYes(") || line.contains("LabYes.init") { made.append("\(file): \(line.trimmingCharacters(in: .whitespaces))") }
                    if line.contains(".yes(") { answered.append(file) }
                }
            }
        }
        XCTAssertEqual(made.sorted(), ["LabQuestionWindow.swift: end(.yes(LabYes(panel.about, .read)))"])
        XCTAssertEqual(answered.sorted(), ["LabQuestionWindow.swift", "LabServer.swift", "LabServer.swift"], "the server only looks at them")

        let port = try XCTUnwrap(sources("ProcessMemoryToolCore")["LabPort.swift"]), system = try XCTUnwrap(sources("ProcessMemoryToolCore")["LabSystem.swift"])
        XCTAssertTrue(port.contains("static func system(_ yes: LabYes) -> (kern_return_t, mach_port_t) {"))
        XCTAssertTrue(port.contains("call(mach_task_self_, yes.about.target.pid, &port)"))
        XCTAssertTrue(port.contains("static func control(_ yes: LabYes) -> (kern_return_t, mach_port_t) {\n        guard yes.right == .change else { return (KERN_NO_ACCESS, 0) }\n"))
        XCTAssertTrue(port.contains("task_for_pid(mach_task_self_, yes.about.target.pid, &port)"))
        XCTAssertTrue(system.contains("var controlPort: @Sendable (LabYes) -> (kern_return_t, mach_port_t)"))
        XCTAssertTrue(system.contains("var readPort: @Sendable (LabYes) -> (kern_return_t, mach_port_t)"))

        let window = try XCTUnwrap(sources("ProcessMemoryToolQuestion")["LabQuestionWindow.swift"])
        XCTAssertEqual(count("allowReading", window), 2, "the handler, and the button it belongs to")
        XCTAssertEqual(count("panel.read.action = #selector(allowReading)", window), 1)
        let handler = try XCTUnwrap(window.firstMatch(of: /@objc private func allowReading\(_ sender: NSButton\) \{\n(.*)\n(.*)\n    \}/)), lines = [handler.1, handler.2].map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(lines, ["guard let panel, sender === panel.read, panel.isBoxTicked, hasStood(panel) else { return }", "end(.yes(LabYes(panel.about, .read)))"])
        for word in ["performClick", "sendAction", "makeKey", "NSApp", "addGlobalMonitor", "addLocalMonitor", "asyncAfter"] { XCTAssertFalse(window.contains(word), word) }
    }

    /// #3407: whose a window is comes from the kernel, by its program's number. What a program calls itself or its window is not
    /// read (the second would need the person's leave), and no picture of the screen is taken.
    func testNoNameOfAWindowIsReadAndNoPictureTaken() throws {
        var all = ""
        for (file, text) in try sources("ProcessMemoryToolQuestion") {
            for word in ["kCGWindowName", "kCGWindowOwnerName", "CGWindowListCreateImage", "ScreenCaptureKit", "CGPreflightScreenCapture", "CGRequestScreenCapture", "NSRunningApplication",
                         "localizedName", "proc_name"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
            all += text
        }
        XCTAssertEqual(count("kCGWindowOwnerPID", all), 1)
    }

    /// The tool alone has the window.
    func testOnlyTheToolLinksTheQuestion() throws {
        let manifest = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let targets = manifest.matches(of: /\.(?:target|executableTarget|testTarget)\(\s*name: "(\w+)",\s*dependencies: \[([^\]]*)\]/)
        XCTAssertEqual(targets.filter { $0.2.contains(#""ProcessMemoryToolQuestion""#) }.map { String($0.1) }, ["ProsperMemoryTool", "ProsperAppTests"])
        XCTAssertEqual(targets.first { $0.1 == "ProcessMemoryToolQuestion" }.map { String($0.2) }, #""ProcessMemoryToolCore", "ProtectedPrograms""#)
    }

    /// The program: no Dock, no menu bar, not in front, and the run loop only after the server started.
    func testTheProgramStartsWithoutAWindow() throws {
        let main = try XCTUnwrap(sources("ProsperMemoryTool")["main.swift"])
        XCTAssertEqual(main.matches(of: /NSApplication[^\n]*/).map { String($0.0) }, ["NSApplication.shared.setActivationPolicy(.accessory)", "NSApplication.shared.run()"])
        XCTAssertTrue(main.hasSuffix("server.start()\nNSApplication.shared.setActivationPolicy(.accessory)\nNSApplication.shared.run()\n"))
        XCTAssertTrue(main.contains("\nlet awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,"))
        for word in ["activate", "NSWindow", "NSPanel", "orderFront", ".environment", "getenv"] { XCTAssertFalse(main.contains(word), word) }
    }

    /// No word of a start makes an asker in a release: the only one is the window that main.swift hands over.
    func testNoReleasePathMakesAnAsker() throws {
        for target in Self.targets {
            for (file, text) in try sources(target) {
                let code = release(text, file)
                for word in ["struct LabMadeUpAsker", "LabMadeUpAsker", "skipsSignature", "LabPort.gift", "func gift", "controlGift", "whole()", "giftWord", "task_get_special_port", "TASK_READ_PORT",
                             "mach_msg(", "mach_msg_header_t", "mach_ports_", "mach_port_allocate", "--"] {
                    let found = code.split(separator: "\n").filter { $0.contains(word) && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    XCTAssertEqual(found, [], "\(file): \(word)")
                }
            }
        }
        let program = release(try XCTUnwrap(sources("ProcessMemoryToolCore")["LabProgram.swift"]), "LabProgram.swift")
        XCTAssertEqual(count("LabProgram(", program), 1)
        XCTAssertTrue(program.contains("LabProgram(peer: .parent(), system: LabSystem(), asker: person,"))
        let main = try XCTUnwrap(sources("ProsperMemoryTool")["main.swift"])
        XCTAssertTrue(main.contains("person: LabQuestionWindow())"))
        XCTAssertTrue(main.contains("asker: program.asker"))
    }

    /// sec-1, M7: nothing of a target goes to a log, to the output or to a file of ours but the one of old values.
    func testTheToolWritesNoLogAndNoFile() throws {
        for target in ["ProcessMemoryToolCore", "ProcessMemoryToolQuestion", "ProsperMemoryTool"] {
            for (file, text) in try sources(target) {
                for word in ["Logger", "os_log", "NSLog", "print(", "debugPrint", "dump(", "FileHandle", "write(to", "createFile", "fatalError", "precondition", "syslog", "UserDefaults"] {
                    XCTAssertFalse(text.contains(word), "\(file): \(word)")
                }
            }
        }
    }

    /// #3400: one file makes the tool, through the one door of ProcessMemoryToolAppSide; it names nothing of the wire. And nothing makes
    /// that file's window: neither a menu nor a command, a shortcut, a setting or the control channel (#3210 does).
    func testOneFileInProsperUsesItNothingOpensItAndTheRootDoesNotOfferIt() throws {
        let app = try sources("ProsperApp")
        XCTAssertGreaterThan(app.count, 100)
        for (file, text) in app where file != "ProcessLabTool.swift" {
            for word in ["ProcessMemoryTool", "ProsperMemoryTool", "MemoryToolClient", "MemoryToolStart"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
        }
        let door = try XCTUnwrap(app["ProcessLabTool.swift"])
        XCTAssertEqual(Set(ImportScan.modules(in: door)), ["Foundation", "ProcessMemoryCore", "ProcessMemoryToolAppSide", "ProsperEngineKernel", "StatsCore"])
        XCTAssertEqual(count("MemoryToolStart.make(", door), 1)
        XCTAssertFalse(door.contains("MemoryToolClient"))
        for (file, text) in app where file != "ProcessLabWindow.swift" { XCTAssertFalse(text.contains("ProcessLabWindow"), "\(file) opens the window") }
        XCTAssertFalse(try XCTUnwrap(app["ProcessLabWindow.swift"]).contains("static let shared"))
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

import Foundation
import ProcessMemoryToolAppSide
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
            "ProcessMemoryToolQuestion": ["AppKit", "Foundation", "LocalAuthentication", "ProcessMemoryCore", "ProcessMemoryToolCore", "ProtectedPrograms", "notify"],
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

    /// #3559 (sec-1, M2): nobody gets a reach without having said which: no default value, and no fallback for an unknown one.
    func testWhatAToolMayDoHasNoDefault() throws {
        var found = 0
        for target in Self.targets {
            // LabTaps has a Reach of its own, of the event taps.
            for (file, text) in try sources(target) where file != "LabTaps.swift" {
                found += text.matches(of: /: (Lab)?Reach\b/.wordBoundaryKind(.simple)).count
                XCTAssertTrue(text.firstMatch(of: /: (Lab)?Reach\??[ ]*=/) == nil, "\(file): a default value")
                XCTAssertTrue(text.firstMatch(of: /LabReach\(rawValue:.*\?\?/) == nil, "\(file): a fallback")
            }
        }
        XCTAssertGreaterThan(found, 4, "the sources were read")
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
        XCTAssertEqual(made.sorted(), ["LabQuestionWindow.swift: end(.yes(LabYes(panel.about, right)))"])
        XCTAssertEqual(answered.sorted(), ["LabQuestionWindow.swift", "LabServer.swift", "LabServer.swift"], "the server only looks at them")

        let port = try XCTUnwrap(sources("ProcessMemoryToolCore")["LabPort.swift"]), system = try XCTUnwrap(sources("ProcessMemoryToolCore")["LabSystem.swift"])
        XCTAssertTrue(port.contains("static func system(_ yes: LabYes) -> (kern_return_t, mach_port_t) {"))
        XCTAssertTrue(port.contains("call(mach_task_self_, yes.about.target.pid, &port)"))
        XCTAssertTrue(port.contains("static func control(_ yes: LabYes) -> (kern_return_t, mach_port_t) {\n        guard yes.right == .change else { return (KERN_NO_ACCESS, 0) }\n"))
        XCTAssertTrue(port.contains("task_for_pid(mach_task_self_, yes.about.target.pid, &port)"))
        XCTAssertTrue(system.contains("var controlPort: @Sendable (LabYes) -> (kern_return_t, mach_port_t)"))
        XCTAssertTrue(system.contains("var readPort: @Sendable (LabYes) -> (kern_return_t, mach_port_t)"))

        let window = try XCTUnwrap(sources("ProcessMemoryToolQuestion")["LabQuestionWindow.swift"])
        XCTAssertEqual(count("#selector(allow)", window), 1, "one handler for all buttons")
        XCTAssertEqual(count("for yes in panel.yeses { (yes.button.target, yes.button.action) = (self, #selector(allow)) }", window), 1)
        XCTAssertEqual(count("func right(of button: NSButton) -> LabYes.Right? { yeses.first { $0.button === button }?.right }", window), 1)
        let handler = try XCTUnwrap(window.firstMatch(of: /@objc private func allow\(_ sender: LabYesButton\) \{\n(.*)\n(.*)\n(.*)\n    \}/)), lines = [handler.1, handler.2, handler.3].map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(lines, ["guard check == nil, let panel, let right = panel.right(of: sender), panel.isBoxTicked, hasStood(panel) else { return }",
                               "guard !sender.isByKey || clock() - keysSince >= Self.wait else { return }",
                               "if sender.isByHand { allowed(panel, right) } else if !panel.isOnlyByHand || sender.isByDevice { askMacOS(panel, right, isByDevice: sender.isByDevice) }"])
        // #3425: the other way there is behind macOS' yes, with the same guards.
        XCTAssertEqual(count("allowed(panel, ", window), 2)
        XCTAssertEqual(count("        if hasStood(panel) { allowed(panel, check.right) }\n", window), 1)
        XCTAssertEqual(count("confirmed = clock()", window), 1)
        let press = try XCTUnwrap(sources("ProcessMemoryToolQuestion")["LabPress.swift"])
        XCTAssertEqual(count("isByHand = ", press) - count("var isByHand = false", press), 2, "set and taken back around one action")
        XCTAssertEqual(count("isByDevice = ", press) - count("var isByDevice = false", press), 2, "#3483: so is this one, which only brings the question of macOS")
        XCTAssertEqual(count("press(byHand: ", press), 3, "the function, the mouse and Space")
        XCTAssertEqual(count("evaluatePolicy(.deviceOwnerAuthentication", press), 1)
        XCTAssertFalse(press.contains("ReuseDuration"), "no success is used twice")
        for (file, text) in try sources("ProcessMemoryToolQuestion") { XCTAssertFalse(text.contains("currentEvent"), "\(file): the event is the one the button was given") }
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
        XCTAssertEqual(targets.first { $0.1 == "ProcessMemoryToolQuestion" }.map { String($0.2) }, #""ProcessMemoryCore", "ProcessMemoryToolCore", "ProtectedPrograms""#)
    }

    /// The program: no Dock, no menu bar, not in front, and the run loop only after the server started.
    func testTheProgramStartsWithoutAWindow() throws {
        let main = try XCTUnwrap(sources("ProsperMemoryTool")["main.swift"])
        XCTAssertEqual(main.matches(of: /NSApplication[^\n]*/).map { String($0.0) }, ["NSApplication.shared.setActivationPolicy(.accessory)", "NSApplication.shared.run()"])
        XCTAssertTrue(main.hasSuffix("server.start()\nNSApplication.shared.setActivationPolicy(.accessory)\nNSApplication.shared.run()\n"))
        XCTAssertTrue(main.contains("\nlet awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,"))
        for word in ["activate", "NSWindow", "NSPanel", "orderFront", ".environment", "getenv"] { XCTAssertFalse(main.contains(word), word) }
    }

    /// #3560: the limit is set in one place, by the program itself and before its server, and the ten minutes go on in sleep: no row can put
    /// the Mac to sleep, so the two clocks are read here.
    func testTheProgramGivesUpCoreFilesFirstAndItsClockGoesOnInSleep() throws {
        let main = try XCTUnwrap(sources("ProsperMemoryTool")["main.swift"]), core = try sources("ProcessMemoryToolCore")
        let limit = try XCTUnwrap(main.range(of: "noCoreFile: LabProgram.noCoreFile, person:")), server = try XCTUnwrap(main.range(of: "LabServer(pipe:"))
        XCTAssertLessThan(limit.lowerBound, server.lowerBound)
        XCTAssertEqual(try Self.targets.map { try sources($0).values.map { count("setrlimit(", $0) }.reduce(0, +) }, [1, 0, 0, 0])
        XCTAssertTrue(try XCTUnwrap(core["LabSystem.swift"]).contains("{ clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }"))
        XCTAssertTrue(try XCTUnwrap(core["LabAlarm.swift"]).contains("fflags: UInt32(NOTE_NSECONDS | NOTE_MACH_CONTINUOUS_TIME)"))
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

    /// #3400: one file makes the tool, through the one door of ProcessMemoryToolAppSide; it names nothing of the wire. #3210:
    /// its window is made in one file, the gate, which the runner, the shortcut and the menu of a process call, and nothing else does.
    func testOneFileInProsperUsesItOneOpensItAndTheRootDoesNotOfferIt() throws {
        let app = try sources("ProsperApp")
        XCTAssertGreaterThan(app.count, 100)
        for (file, text) in app where file != "ProcessLabTool.swift" {
            for word in ["ProcessMemoryTool", "ProsperMemoryTool", "MemoryToolClient", "MemoryToolStart"] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
        }
        let door = try XCTUnwrap(app["ProcessLabTool.swift"])
        XCTAssertEqual(Set(ImportScan.modules(in: door)), ["Foundation", "ProcessMemoryCore", "ProcessMemoryToolAppSide", "ProsperEngineKernel", "StatsCore"])
        XCTAssertEqual(count("MemoryToolStart.make(", door), 1)
        XCTAssertFalse(door.contains("MemoryToolClient"))
        // #3561: the door makes two kinds, and each maker says which: the lab's, and the one of the memory windows, which can only read.
        for reach in [".lab", ".onlyReading"] { XCTAssertEqual(count("calls.tool(choice, session, reach: \(reach), program: program, news, gone)", door), 1, "#3559: what it may do is said here") }
        let start = try XCTUnwrap(sources("ProcessMemoryToolAppSide")["MemoryToolStart.swift"])
        XCTAssertEqual(count("            news(said(event, session))\n", start), 1, "#3426: every word of the tool goes through it")
        // "ProcessLabWindowButtons" opens nothing. Simple: the usual \b sees one word in "ProcessLabWindow.themedIdentifier".
        let whole = /\bProcessLabWindow\b/.wordBoundaryKind(.simple)
        for (file, text) in app where !["ProcessLabWindow.swift", "ProcessLabGate.swift"].contains(file) {
            XCTAssertEqual(text.matches(of: whole).count, file == "AppDelegate.swift" ? count("ProcessLabWindow.themedIdentifier", text) : 0, "\(file) opens the window")
        }
        XCTAssertEqual(count("ProcessLabWindow()", try XCTUnwrap(app["ProcessLabGate.swift"])), 1)
        let callers = app.filter { file, text in
            file != "ProcessLabGate.swift" && text.split(separator: "\n").contains { $0.contains("ProcessLabGate") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        }.keys.sorted()
        XCTAssertEqual(callers, ["AppDelegate.swift", "ControlExtensions.swift", "ProcessInspectorWindow.swift", "RunnerPanel.swift"])
        XCTAssertEqual(count("ProcessLabGate", try XCTUnwrap(app["ControlExtensions.swift"])), 1, "its id, to keep agents out")
        XCTAssertEqual(app.values.map { count("ProcessLabToolCalls.isThere(", $0) }.reduce(0, +), 1, "asked in one place")
        XCTAssertEqual(app.values.map { count("ProcessLabGate.isOffered", $0) }.reduce(0, +), 3, "at the start, in a comment, and #3561: for the menu entry of the memory windows, which need the same tool")
        XCTAssertFalse(try XCTUnwrap(app["ProcessLabWindow.swift"]).contains("static let shared"))
        let repo = Self.appDir.deletingLastPathComponent()
        let root = try String(contentsOf: repo.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessMemoryTool") || root.contains("ProsperMemoryTool"))
    }

    /// #3419: a bundle has the tool only when the switch asks for it, and is not made when the tool cannot be had. The lines
    /// themselves run in scripts/ci/nested_entitlements_test.py.
    func testABundleHasItOnlyWhenTheSwitchAsksForIt() throws {
        let bundle = try script("bundle.sh")
        let from = try XCTUnwrap(bundle.range(of: "\nif [[ \"${PROSPER_MEMORY_TOOL:-}\" == 1 ]]; then\n"))
        let to = try XCTUnwrap(bundle.range(of: "\nfi\n", range: from.upperBound..<bundle.endIndex))
        let block = String(bundle[from.upperBound..<to.lowerBound])
        XCTAssertTrue(block.contains(#"[[ -x "$MEMORY_TOOL_BIN" ]] || { echo "#))
        XCTAssertTrue(block.contains("exit 1; }\n  cp \"$MEMORY_TOOL_BIN\" "))
        XCTAssertTrue(block.contains("codesign \"${SIGN_FLAGS[@]}\" --identifier \(MemoryToolClient.identifier) \"$APP/Contents/MacOS/ProsperMemoryTool\""))
        XCTAssertTrue(block.hasSuffix("\n    exit 1\n  fi"))
        XCTAssertFalse(block.contains("warn"))
        XCTAssertEqual(count("/ProsperMemoryTool\"", bundle), count("/ProsperMemoryTool\"", block) + 1, "the other one: the look after the last signature")
        XCTAssertTrue(try script("build.sh").contains(" ProsperMemoryTool; do\n"))
    }

    /// #3363: the look at the finished bundle, by the very rule of the app, and the one before a release goes to Apple. The parts of the
    /// scripts themselves, with a made-up codesign (its words as macOS prints them); no file is signed here. With real ad hoc
    /// signatures they run in scripts/ci/nested_entitlements_test.py.
    func testTheFinishedToolIsCheckedAsProsperProvesIt() throws {
        let bundle = try script("bundle.sh"), app = tempDir().appendingPathComponent("Prosper.app"), tool = app.appendingPathComponent("Contents/MacOS/ProsperMemoryTool")
        let from = try XCTUnwrap(bundle.range(of: "check_memory_tool() {")), to = try XCTUnwrap(bundle.range(of: "\n}\n", range: from.upperBound..<bundle.endIndex))
        let keeper = try String(contentsOf: Self.appDir.appendingPathComponent("Sources/CCPoolKeeperCore/PortKeeper.swift"), encoding: .utf8)
        let text = try XCTUnwrap(keeper.firstMatch(of: /let text = "(anchor apple generic .*)"\n/)).1
        let rule = String(text).replacing("\\\"", with: "\"").replacing("\\(team)", with: "TEAM123456").replacing("\\(identifier)", with: MemoryToolClient.identifier)
        func check(flags: String = "0x10000(runtime)", meets: String? = nil, switched: String = "") throws -> (status: Int32, said: String) {
            try bash("""
                set -euo pipefail
                APP='\(app.path)'; TEAM_ID=TEAM123456; PROSPER_MEMORY_TOOL=\(switched)
                codesign() {
                  if [[ "$1" == --verify ]]; then [[ "$2" == '-R=\(meets ?? rule)' && -e "$3" ]]; return; fi
                  [[ "$1 $2" == "-dv $APP/Contents/MacOS/ProsperMemoryTool" ]] || return 1
                  echo 'CodeDirectory v=20500 size=280 flags=\(flags) hashes=3+2 location=embedded' >&2; echo 'Runtime Version=26.0.0' >&2
                }
                \(bundle[from.lowerBound..<to.upperBound])
                check_memory_tool release || exit 1
                """)
        }
        XCTAssertEqual(try check().status, 0, "it is not there")
        XCTAssertEqual(try check(switched: "1").status, 1, "asked for and not there")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: tool)
        let good = try check(), foreign = try check(meets: "another rule"), soft = try check(flags: "0x2000(library-validation)")
        XCTAssertEqual(good.status, 0, good.said)
        XCTAssertEqual(foreign.status, 1)
        XCTAssertTrue(foreign.said.contains("error: ProsperMemoryTool does not meet the rule"), foreign.said)
        XCTAssertEqual(soft.status, 1)
        XCTAssertTrue(soft.said.contains("error: ProsperMemoryTool lacks the hardened runtime."), soft.said)
        XCTAssertEqual(count("\n  check_memory_tool release || exit 1\n", bundle), 1)
        XCTAssertEqual(count("\n  check_memory_tool plain || exit 1\n", bundle), 1)
    }

    func testThePreflightOfAReleaseLooksAtTheTool() throws {
        let release = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent(".github/workflows/release.yml"), encoding: .utf8)
        let from = try XCTUnwrap(release.range(of: "          # #3363: the memory tool")), to = try XCTUnwrap(release.range(of: "          KEYFILE=\"$RUNNER_TEMP"))
        let app = tempDir().appendingPathComponent("Prosper.app"), tool = app.appendingPathComponent("Contents/MacOS/ProsperMemoryTool")
        func look(_ rights: [String], name: String = "ProsperMemoryTool", flags: String = "0x10000(runtime)") throws -> (status: Int32, said: String) {
            let keys = rights.map { "<key>\($0)</key><true/>" }.joined()
            return try bash("""
                set -e
                APP='\(app.path)'
                codesign() {
                  if [[ "$1" == -dv ]]; then echo 'Identifier=\(name)' >&2; echo 'CodeDirectory v=20500 size=280 flags=\(flags) hashes=3+2 location=embedded' >&2; return; fi
                  printf '%s' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>\(keys)</dict></plist>'
                }
                \(release[from.lowerBound..<to.lowerBound])
                """)
        }
        let debugger = "com.apple.security.cs.debugger"
        XCTAssertEqual(try look([], name: "none").status, 0, "nothing is asked while it is not there")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: tool)
        let good = try look([debugger])
        XCTAssertEqual(good.status, 0, good.said)
        for rights in [[], [debugger, "com.apple.security.get-task-allow"], ["com.apple.security.cs.allow-jit", debugger], ["com.apple.security.cs.allow-jit"]] {
            let red = try look(rights)
            XCTAssertEqual(red.status, 1, "\(rights)")
            XCTAssertTrue(red.said.contains("::error::ProsperMemoryTool must carry the debugger right and no other"), red.said)
        }
        XCTAssertEqual(try look([debugger], name: "other").status, 1)
        XCTAssertEqual(try look([debugger], flags: "0x0(none)").status, 1)
    }

    private func bash(_ text: String) throws -> (status: Int32, said: String) {
        let shell = Process(), out = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/bash")
        shell.arguments = ["-c", text]
        (shell.standardOutput, shell.standardError) = (out, out)
        try shell.run()
        let said = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shell.waitUntilExit()
        return (shell.terminationStatus, said)
    }

    /// #3419: the check of a release on a made-up file, which is no program and is never started (as AppBlockTargetTests').
    func testAReleaseWithItsDebugWordsIsRefused() throws {
        let app = tempDir().appendingPathComponent("Prosper.app"), tool = app.appendingPathComponent("Contents/MacOS/ProsperMemoryTool")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        for (word, isRefused) in [("--any-parent", true), ("--made-up-memory-asker", true), ("--other", false)] {
            try (Data([0xCF, 0xFA, 0xED, 0xFE, 0]) + Data(word.utf8) + Data([0])).write(to: tool)
            let check = Process(), errors = Pipe()
            check.executableURL = URL(fileURLWithPath: "/bin/bash")
            check.arguments = [Self.scripts.appendingPathComponent("nested-entitlements.sh").path, "check", app.path]
            check.standardOutput = FileHandle.nullDevice
            check.standardError = errors
            try check.run()
            let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            check.waitUntilExit()
            XCTAssertNotEqual(check.terminationStatus, 0, "it is not signed either")
            XCTAssertEqual(said.contains("ProsperMemoryTool contains \(word): a debug build of it must not ship."), isRefused, said)
        }
        let words = try XCTUnwrap(sources("ProcessMemoryToolCore")["LabProgram.swift"])
        XCTAssertTrue(words.contains(#""--any-parent""#) && words.contains(#""--made-up-memory-asker""#), "the script looks for these two")
    }

    func testItsOneRightIsTheDebuggers() throws {
        let file = Self.scripts.appendingPathComponent("ProsperMemoryTool.entitlements")
        let rights = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Bool]
        XCTAssertEqual(rights, ["com.apple.security.cs.debugger": true])
        // #3419: the script signs by its own row, and no other row has the right.
        let table = try script("nested-entitlements.sh")
        XCTAssertTrue(table.contains("\nDEBUGGER=com.apple.security.cs.debugger\n"))
        XCTAssertEqual(count("cs.debugger", table), 1)
        XCTAssertEqual(table.split(separator: "\n").filter { $0.contains("$DEBUGGER") }, ["Contents/MacOS/ProsperMemoryTool|Contents/MacOS/ProsperMemoryTool|$DEBUGGER"])
    }

    private static let scripts = appDir.deletingLastPathComponent().appendingPathComponent("scripts")
    private func script(_ name: String) throws -> String { try String(contentsOf: Self.scripts.appendingPathComponent(name), encoding: .utf8) }
}

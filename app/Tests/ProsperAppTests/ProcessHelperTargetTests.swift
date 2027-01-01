import Foundation
import ProcessHelperCore
import XCTest

/// #3199, #3200, #3305: the root helper is reads and rules only, the app has its own end of the wire, and one file registers the helper.
final class ProcessHelperTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func sources() throws -> [(name: String, text: String)] {
        let dir = Self.appDir.appendingPathComponent("Sources/ProcessHelperCore", isDirectory: true)
        let files = try FileManager.default.subpathsOfDirectory(atPath: dir.path).filter { $0.contains(".") }
        XCTAssertGreaterThanOrEqual(files.count, 9)
        return try files.map { ($0, try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) }
    }

    /// The app's program holds nothing of the helper, and the helper nothing of the app's end.
    func testWhoLinksWhat() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessHelperCore",\s*dependencies:\s*\["ProtectedPrograms"\]\s*\)/#))
        XCTAssertEqual(app.matches(of: #/"ProcessHelperCore"/#).count, 4, "its own declaration, the two sides and the tests")
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessHelperAppSide",\s*dependencies:\s*\["ProcessHelperCore"\]\s*\)/#))
        XCTAssertEqual(app.matches(of: #/"ProcessHelperAppSide"/#).count, 3, "its own declaration, ProsperApp and the tests")
        let program = try XCTUnwrap(app.firstMatch(of: #/\.executableTarget\(\s*name:\s*"ProsperApp",\s*dependencies:\s*\[(?s:.*?)\n            \]/#)).output
        XCTAssertTrue(program.contains(#""CCPoolKeeperCore""#), "control: the whole list")
        XCTAssertEqual(program.matches(of: #/"ProcessHelper\w*"/#).map { String($0.output) }, [#""ProcessHelperAppSide""#])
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
            // #3655: a job is named by the SHA-256 of its label.
            let more: Set<String> = name == "HelperJobsLive.swift" ? ["CryptoKit"] : []
            XCTAssertTrue(Set(ImportScan.modules(in: text)).isSubset(of: more.union(["Darwin", "Foundation", "ProtectedPrograms"])), name)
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
        // #3655: two words of launchctl's own, in the one line that has them, and launchd's list, which is looked up by its name.
        let allowed = ["HelperJobs.swift": [#"[Self.tool, "kill", "SIGTERM", target]"#],
                       "HelperJobsLive.swift": ["dlopen(\"/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement\", RTLD_LAZY)",
                                                "dlsym(library, \"SMCopyAllJobDictionaries\")", "dlsym(library, \"kSMDomainSystemLaunchd\")"]]
        for (name, text) in try sources() {
            var rest = text
            for line in allowed[name] ?? [] {
                XCTAssertEqual(rest.components(separatedBy: line).count, 2, "\(name): \(line)")
                rest = rest.replacingOccurrences(of: line, with: "")
            }
            XCTAssertNil(first(rest), name)
        }
    }

    /// #3648: the actions are books and words in the core: nothing that could ask macOS for an administrator. #3662: the service uses them (it
    /// was nobody before). #3667: and the app's end of the wire, in two files: the line and the run. #3670, #3677, #3678: in the app the files of
    /// single windows name the run: no command of the control channel, no extension, no notification and no agent.
    func testTheActionsAreConnectedToTheServiceAlone() throws {
        let files = Dictionary(uniqueKeysWithValues: try sources().map { ($0.name, $0.text) })
        let want = ["HelperAction.swift": ["ProtectedPrograms"], "HelperGrants.swift": ["Darwin", "Foundation", "ProtectedPrograms"], "HelperPrompt.swift": ["Darwin", "Foundation"],
                    "HelperJobs.swift": ["Foundation", "ProtectedPrograms"], "HelperActCall.swift": ["Foundation"], "HelperConnection.swift": []]
        for (name, modules) in want {
            let text = try XCTUnwrap(files[name])
            XCTAssertEqual(ImportScan.modules(in: text), modules, name)
            for word in ["AuthorizationC", "AuthorizationR", "Dispatch", "Task {", "async", "sleep", "URL", "FileManager", "FileHandle", " open("] {
                XCTAssertFalse(text.contains(word), "\(name): \(word)")
            }
        }
        let names = /\b(?:HelperGrants|HelperGrant|HelperAction|HelperPrompt|HelperEyes|HelperCaller|HelperActCall|HelperActAnswer|HelperJob\w*|HelperPathF\w+)\b/.wordBoundaryKind(.simple)
        let dir = Self.appDir.appendingPathComponent("Sources")
        let run = /\bHelperAct(?:Run|Program|Outcome|Refusal|Done|Told)\b|\b(?:takeActing|leaveActing|actInfo)\b/.wordBoundaryKind(.simple)
        var seen = 0, ends: Set<String> = [], runs: Set<String> = [], closers: Set<String> = []
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") || file.hasSuffix(".lua") || file.hasSuffix(".js") {
            guard !file.hasPrefix("ProcessHelperCore/") else { continue }
            seen += 1
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            if ["HelperJobRun", "ProcessHelperActs", "ProcessHelperEyes", "ProcessHelperServer", "ProcessHelperDaemon"].contains(where: { file == "ProcessHelperService/\($0).swift" }) {
                XCTAssertTrue(text.contains(names), "control")
                continue
            }
            if text.contains(run) { runs.insert(file) }
            if text.contains("ConnectionClosing") { closers.insert(file) }
            if file.hasPrefix("ProcessHelperAppSide/") {
                if text.contains(names) { ends.insert(file) }
                continue
            }
            XCTAssertFalse(text.contains(names) || text.contains(/\bProcessHelper(?:Acts|Eyes|Acting)\b|\.act\(groups:/.wordBoundaryKind(.simple)), file)
        }
        XCTAssertGreaterThan(seen, 500)
        let wireEnds: Set = ["ProcessHelperAppSide/ProcessHelperClient.swift", "ProcessHelperAppSide/HelperActing.swift"]
        XCTAssertEqual(ends, wireEnds.union(["ProcessHelperAppSide/HelperActJob.swift"]))
        // #3670: the questions of the windows. #3677: the button of the page Memory. #3678: one file for a press in the tab Network; its run is
        // named nowhere else. #3679: the jobs of the whole Mac in the tab Services.
        XCTAssertEqual(runs, wireEnds.union(["ProcessOthersEnd", "ProcessConnectionClose", "SystemCaches", "ProcessServicesRoot"].map { "ProsperApp/ProcessWindow/\($0).swift" }), "who may ask for an action")
        XCTAssertEqual(closers, ["ProsperApp/ProcessWindow/ProcessConnectionClose.swift", "ProsperApp/ProcessWindow/ProcessNetworkTab.swift"], "no command of the control channel, no extension, no notification and no agent")
        XCTAssertTrue(try XCTUnwrap(files["HelperGrants.swift"]).contains(names), "control")
        let wire = try XCTUnwrap(files["ProcessHelperProtocol.swift"])
        XCTAssertEqual(wire.matches(of: /\bfunc (\w+)/.wordBoundaryKind(.simple)).map { String($0.1) }, ["helperInfo", "ask", "setReads", "act"])
        XCTAssertEqual(HelperAction.group, 2)
    }

    /// A line is made of numbers and closed lists; `text` is the only text in the file, and it is what comes out.
    func testTheLogTakesNoText() throws {
        let log = try XCTUnwrap(try sources().first { $0.name == "HelperLog.swift" }).text
        let code = log.split(separator: "\n").filter { !$0.drop { $0 == " " }.hasPrefix("//") }.joined(separator: "\n")
        XCTAssertEqual(code.matches(of: /\b(?:String|Substring|Character|Data|Any|Error|URL|StaticString|CustomStringConvertible)\b/.wordBoundaryKind(.simple)).count, 1)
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
        XCTAssertEqual(Set(service.keys), ["HelperSwitchFile.swift", "ProcessHelperClientRule.swift", "ProcessHelperDaemon.swift",
                                           "ProcessHelperReads.swift", "ProcessHelperServer.swift", "ReadsRight.swift", "ProcessHelperActs.swift", "ProcessHelperEyes.swift", "ReadsRightLive.swift", "DiskTraceRun.swift", "HelperReset.swift", "PurgeRun.swift", "HelperJobRun.swift"])
        XCTAssertEqual(Set(service.values.flatMap(ImportScan.modules)),
                       ["Darwin", "Dispatch", "Foundation", "os", "Security", "SystemConfiguration", "ProcessHelperCore", "ProtectedPrograms"])
        XCTAssertEqual(service.filter { ImportScan.modules(in: $0.value).contains("Security") }.keys.sorted(), ["ReadsRight.swift", "ReadsRightLive.swift"])
        let client = try sources("ProcessHelperAppSide")
        XCTAssertEqual(Set(client.keys), ["HelperActJob.swift", "HelperActing.swift", "HelperPermit.swift", "ProcessHelperClient.swift", "ProcessHelperFlag.swift"])
        XCTAssertEqual(Set(client.values.flatMap(ImportScan.modules)), ["Dispatch", "Foundation", "ProcessHelperCore", "Security"])
        XCTAssertEqual(client.filter { ImportScan.modules(in: $0.value).contains("Security") }.keys.sorted(), ["HelperPermit.swift"])
        XCTAssertEqual(client["ProcessHelperFlag.swift"].map(ImportScan.modules), ["Foundation"], "it asks macOS nothing")
    }

    /// In comments too. What a file needs is named with it.
    func testNoActionsAndNoMemory() throws {
        let never = ["mach_vm_\\w+", "vm_\\w+", "\\w*_for_pid", "processor_set\\w*", "thread_\\w+_state", "ptrace", "kill", "killpg", "SIG[A-Z_]+",
                     "proc_signal\\w*", "task_suspend\\w*", "pid_suspend", "pid_resume", "setpriority", "proc_set\\w+", "proc_terminate",
                     "proc_listpidspath", "posix_spawn\\w*", "Process", "fork", "exec[lv]\\w*", "dlopen", "dlsym", "Logger", "NSLog", "os_log",
                     "syslog", "print", "debugPrint", "dump", "SMAppService", "launchctl", "chown", "fchown", "fchownat", "FileManager",
                     "rename\\w*", "unlink\\w*", "mkdir\\w*", "chmod", "fchmod", "write", "O_WRONLY", "O_RDWR", "O_CREAT"].joined(separator: "|")
        let allowed: [String: Set<String>] = [
            "ProcessHelperServer.swift": ["SIGTERM"], "ProcessHelperDaemon.swift": ["SIGTERM", "SIG_IGN", "Logger", "write"],
            "ProcessHelperReads.swift": ["task_name_for_pid"],
            // #3666: one program with fixed words; only its own child gets a signal.
            "DiskTraceRun.swift": ["posix_spawn", "posix_spawn_file_actions_t", "posix_spawn_file_actions_init", "posix_spawn_file_actions_destroy",
                                   "posix_spawn_file_actions_addopen", "posix_spawn_file_actions_adddup2", "posix_spawnattr_t", "posix_spawnattr_init",
                                   "posix_spawnattr_destroy", "posix_spawnattr_setsigmask", "posix_spawnattr_setsigdefault", "posix_spawnattr_setflags",
                                   "kill", "SIGINT", "SIGKILL", "SIGSTOP", "O_WRONLY"],
            "PurgeRun.swift": ["kill", "SIGINT", "SIGKILL"],       // #3677: its own child only; the start is that of DiskTraceRun
            // #3679: the word of the tool that only reads, and a signal to its own child.
            "HelperJobRun.swift": ["kill", "SIGKILL", "print"],
            "ProcessHelperActs.swift": ["SIGTERM", "SIGKILL", "proc_signal_with_audittoken", "setpriority"],   // #3654: no signal by number
            "HelperSwitchFile.swift": ["mkdir", "fchmod", "unlinkat", "renameat", "write", "O_WRONLY", "O_CREAT"]]
        XCTAssertEqual(try words(never, "x = kill(pid, SIGSTOP); task_for_pid(a)"), ["kill", "SIGSTOP", "task_for_pid"], "control")
        for (name, text) in try sources("ProcessHelperService").merging(sources("ProsperProcessHelper"), uniquingKeysWith: { a, _ in a }) {
            XCTAssertEqual(try words(never, text), allowed[name] ?? [], name)
        }
        // #3305: the app's end: no log, no file, no other program; one connection, to the helper, which always names whom it wants.
        let client = try sources("ProcessHelperAppSide")
        for (name, text) in client { XCTAssertEqual(try words(never + "|os|FileHandle|URL\\w*|UserDefaults|contentsOf", text), [], name) }
        let line = try XCTUnwrap(client["ProcessHelperClient.swift"])
        XCTAssertEqual(client.values.joined().components(separatedBy: "NSXPCConnection(").count, 2)
        XCTAssertTrue(line.contains("        over(NSXPCConnection(machServiceName: ProcessHelper.label, options: .privileged), ProcessHelperSignature.helper, lost)\n"))
        XCTAssertTrue(line.contains("        connection.setCodeSigningRequirement(requirement)\n        connection.resume()\n"), "before the first message")
    }

    /// #3310: macOS' dialog and its rules are asked for in one file of the helper; the app only makes an empty reference.
    func testWhoAsksMacOSForAnAdministrator() throws {
        func calls(_ target: String) throws -> [String: Set<String>] {
            try sources(target).mapValues { try words("Authorization[A-Z]\\w*(?=\\()", $0) }.filter { !$0.value.isEmpty }
        }
        XCTAssertEqual(try calls("ProcessHelperService"), ["ReadsRightLive.swift": [
            "AuthorizationCreate", "AuthorizationFree", "AuthorizationRightSet", "AuthorizationRightGet", "AuthorizationRightRemove",
            "AuthorizationCreateFromExternalForm", "AuthorizationCopyRights", "AuthorizationExternalForm", "AuthorizationItem", "AuthorizationRights",
            "AuthorizationEnvironment"]])
        XCTAssertEqual(try calls("ProcessHelperAppSide"), ["HelperPermit.swift": [
            "AuthorizationCreate", "AuthorizationFree", "AuthorizationMakeExternalForm", "AuthorizationExternalForm"]])
        XCTAssertEqual(try calls("ProcessHelperCore"), [:])
        let live = try XCTUnwrap(try sources("ProcessHelperService")["ReadsRightLive.swift"])
        XCTAssertTrue(live.contains("defer { AuthorizationFree(made, [.destroyRights]) }"))
        XCTAssertTrue(live.contains("AuthorizationCopyRights(made, &rights, &environment, [.interactionAllowed, .extendRights], nil)"))
    }

    /// #3310: no command, no extension, no notification and no window turns the reads on or off. #3202: but the one file of its switch.
    func testNobodyInTheAppTurnsTheReadsOn() throws {
        let dir = Self.appDir.appendingPathComponent("Sources")
        var found: Set<String> = []
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) where !file.hasPrefix("ProcessHelper") {
            guard file.hasSuffix(".swift") || file.hasSuffix(".lua") || file.hasSuffix(".js") else { continue }
            if try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8).contains("setReads") { found.insert(file) }
        }
        XCTAssertEqual(found, ["ProsperApp/ProcessWindow/ProcessHelperSwitch.swift"])
        let ends = try sources("ProcessHelperAppSide").filter { $0.value.contains("setReads") }
        XCTAssertEqual(ends.keys.sorted(), ["ProcessHelperClient.swift"], "control: the word is right")
    }

    /// #3202: only the window of the Process Inspector knows the switch, and only its panel turns it on: no control channel, no agent tool
    /// and no extension call does.
    func testWhoReachesTheSwitch() throws {
        let dir = Self.appDir.appendingPathComponent("Sources"), window = "ProsperApp/ProcessWindow/"
        var knows: Set<String> = [], turnsOn: Set<String> = []
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) {
            guard file.hasSuffix(".swift") || file.hasSuffix(".lua") || file.hasSuffix(".js") else { continue }
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            if text.contains(#/ProcessHelperSwitch|allFacts|openHelper\(|processInspectorHelper/#) { knows.insert(file) }
            if text.contains("helper.turnOn()") || text.contains("allFacts.turnOn") { turnsOn.insert(file) }
        }
        XCTAssertEqual(knows, Set(["ProcessHelperSwitch", "ProcessHelperPanel", "ProcessColumnChoice", "ProcessCommands", "ProcessFrame", "ProcessFrameViews",
                                   "ProcessDetailWindow", "ProcessInspectorWindow", "ProcessNetworkTab", "ProcessDiskTab", "SystemCaches", "ProcessServicesRoot"].map { window + $0 + ".swift" }).union(["ProsperApp/Preferences.swift"]))
        XCTAssertEqual(turnsOn, [window + "ProcessHelperPanel.swift"])
    }

    /// Every function of the kernel the calls use, and the empty records they hand over.
    func testTheKernelCallsAreTheseOnly() throws {
        let reads = try XCTUnwrap(try sources("ProcessHelperService")["ProcessHelperReads.swift"])
        XCTAssertEqual(try words("(?:proc_|task_|mach_|sysctl|csops)\\w*(?=\\()", reads),
                       ["proc_pidinfo", "proc_pidfdinfo", "proc_listpids", "proc_pid_rusage", "sysctl", "sysctlbyname", "task_name_for_pid", "task_info",
                        "mach_port_deallocate", "mach_port_name_t", "mach_msg_type_number_t", "task_flavor_t", "proc_taskinfo", "proc_threadinfo",
                        "proc_fdinfo", "proc_vnodepathinfo", "proc_regionwithpathinfo", "proc_bsdinfo"])
    }

    /// #3678: one file makes a raw socket, binds it to lo0 before it sends, and sends in one place.
    func testWhoSendsAPacket() throws {
        let all = try sources("ProcessHelperService")
        XCTAssertEqual(all.filter { $0.value.contains("SOCK_RAW") || $0.value.contains("sendto(") }.keys.sorted(), ["HelperReset.swift"])
        let text = try XCTUnwrap(all["HelperReset.swift"])
        XCTAssertEqual(text.components(separatedBy: "sendto(").count, 2)
        XCTAssertEqual(text.components(separatedBy: "socket(AF_INET, SOCK_RAW, IPPROTO_RAW)").count, 2)
        let bound = try XCTUnwrap(text.range(of: "guard setsockopt(raw, IPPROTO_IP, IP_BOUND_IF, &way")), sent = try XCTUnwrap(text.range(of: "sendto("))
        XCTAssertLessThan(bound.lowerBound, sent.lowerBound)
        XCTAssertTrue(text.contains("if_nametoindex(\"lo0\")"))
    }

    func testOneLoggerThatTakesALineOnly() throws {
        let all = try sources("ProcessHelperService").values.joined(separator: "\n")
        XCTAssertEqual(all.components(separatedBy: "logger").count, 3, "made once and used once")
        XCTAssertTrue(all.contains(#"func log(_ line: HelperLogLine) { logger.notice("\(line.text, privacy: .public)") }"#))
    }

    /// The bundle's job has the program's name, and so has its signature. #3202: one file of the app registers it, by the client's constant.
    func testOneFileRegistersIt() throws {
        let repo = Self.appDir.deletingLastPathComponent()
        let bundle = try String(contentsOf: repo.appendingPathComponent("scripts/bundle.sh"), encoding: .utf8)
        XCTAssertTrue(bundle.contains("PROCESS_HELPER_LABEL=\"\(ProcessHelper.label)\"\n"))
        XCTAssertTrue(bundle.contains(#"  codesign "${SIGN_FLAGS[@]}" --identifier "$PROCESS_HELPER_LABEL" "$APP/Contents/MacOS/ProsperProcessHelper" "#))
        XCTAssertTrue(ProcessHelperSignature.helper.hasPrefix("identifier \"\(ProcessHelper.label)\" and "))
        // #3322: a release is checked by the rule the app uses, and the script has its text once.
        XCTAssertTrue(bundle.contains("  PROCESS_HELPER_RULE='\(ProcessHelperSignature.helper)'\n"))
        // The others are the rules of ProsperMemoryTool and (#3557) of ProcessLabPractice, which are signed by themselves.
        XCTAssertEqual(bundle.components(separatedBy: "\n").filter { $0.contains("anchor apple generic") && !$0.contains(#"identifier \"ProsperMemoryTool\""#) && !$0.contains(#"identifier \"ProcessLabPractice\""#) }.count, 1)
        XCTAssertEqual(bundle.components(separatedBy: "\n").filter { $0.contains("--deep") && $0.contains("codesign ") && $0.contains(#""$APP" "#) && !$0.contains("--preserve-metadata=identifier") }, [],
                       "a later pass over the whole app keeps it")
        let dir = Self.appDir.appendingPathComponent("Sources")
        let own = "ProsperApp/ProcessWindow/ProcessHelperSwitch.swift"
        var seen = 0, makers: Set<String> = [], names: Set<String> = [], sources: Set<String> = []
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") && !file.hasPrefix("ProcessHelper") {
            seen += 1
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(text.contains(ProcessHelper.label) || text.contains("ProcessHelper.label"), file)
            if text.contains(#/ProcessHelper(?:Client|Flag)\(/#) { makers.insert(file) }
            if text.contains("ProcessHelperClient.label") { names.insert(file) }
            if text.contains(#/ProcessHelperSource\.of\(|\.of\([\w.]*client\)/#) { sources.insert(file) }
        }
        XCTAssertEqual(makers, [own], "one flag and one client")
        XCTAssertEqual(names, [own])
        XCTAssertEqual(sources, ["ProsperApp/ProcessWindow/ProcessDetailWindow.swift"])
        let text = try String(contentsOf: dir.appendingPathComponent(own), encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "SMAppService.daemon(").count, 2)
        XCTAssertEqual(text.components(separatedBy: "SMAppServiceProcessHelper()").count, 2, "made in goLive, which does nothing under XCTest")
        XCTAssertGreaterThan(seen, 500)
        let windows = try String(contentsOf: dir.appendingPathComponent("ProsperApp/ProcessWindow/ProcessDetailWindow.swift"), encoding: .utf8)
        XCTAssertTrue(windows.contains("        helper = ProcessHelperPages(.of(allFacts.client))\n"))
    }
}

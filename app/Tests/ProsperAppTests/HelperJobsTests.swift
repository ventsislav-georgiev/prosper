import Darwin
@testable import ProcessHelperCore
import ProtectedPrograms
@testable import StatsCore
import XCTest

/// #3655: the jobs of the whole Mac as the root helper picks them. The list, the files, the programs and the clock are made up; no
/// row starts launchctl or asks launchd to change anything.
final class HelperJobsTests: XCTestCase {
    private static let label = "com.example.backup", tool = "/usr/local/example/backupd", folder = "/Library/LaunchDaemons/"
    private let second: UInt64 = 1_000_000_000

    private final class Mac {
        var loaded: [HelperJobLoaded]? = [], files: [HelperJobFile]? = []
        var paths: [String: HelperPathFacts] = [:], programs: [String: ProgramFacts] = [:]
        var refs: [Int32: ProcessRef] = [:], running: [Int32: ProgramFacts] = [:]
        var off: [String: Bool]? = [:], teams: Set<String>? = []

        func facts(_ path: String) -> ProgramFacts {
            var made = ProgramFacts(ourTeam: "OURTEAM001", person: 501, session: .none)
            (made.signature, made.team, made.user, made.path, made.codeHash) = (.valid, "STRANGER01", 0, path, Data(path.utf8))
            return made
        }
        func put(path: String) {
            var place = ""
            paths["/"] = HelperPathFacts(.folder, owner: 0, mode: 0o755)
            let parts = path.split(separator: "/")
            for (number, part) in parts.enumerated() {
                place += "/" + part
                paths[place] = HelperPathFacts(number == parts.count - 1 ? .file : .folder, owner: 0, mode: 0o755)
            }
        }
        func put(program: String) {
            put(path: program)
            programs[program] = facts(program)
        }
        func put(file label: String, program: String? = HelperJobsTests.tool, keeps: HelperJobFile.KeepAlive = .no) {
            let path = HelperJobsTests.folder + label + ".plist"
            var file = HelperJobFile(path: path, label: label, program: program, digest: Data([1]))
            file.keepAlive = keeps
            files?.append(file)
            put(path: path)
        }
        func start(_ pid: Int32, unique: UInt64, program: String = HelperJobsTests.tool) {
            refs[pid] = ProcessRef(pid: pid, uniqueID: unique, pidVersion: Int32(unique))
            running[pid] = facts(program)
        }
        var eyes: HelperJobEyes {
            HelperJobEyes(programs: HelperEyes(ours: 9, look: { self.refs[$0].map { .found($0) } ?? .none }, facts: { self.running[$0.pid] }, teams: { self.teams }),
                          file: { self.programs[$0] }, loaded: { self.loaded }, files: { self.files }, isOff: { self.off.map { [label = $0] in $0[label] ?? false } },
                          path: { self.paths[$0] })
        }
    }

    /// The job has a file; `pid`: it is loaded and runs, 0: loaded only, nil: not loaded.
    private func mac(pid: Int32?, file: Bool = true, keeps: HelperJobFile.KeepAlive = .no) -> Mac {
        let mac = Mac()
        mac.put(program: Self.tool)
        if file { mac.put(file: Self.label, keeps: keeps) }
        if let pid {
            mac.loaded = [HelperJobLoaded(label: Self.label, pid: pid == 0 ? nil : pid, program: Self.tool, isOnDemand: keeps != .always)]
            if pid != 0 { mac.start(pid, unique: 70) }
        }
        return mac
    }
    private func find(_ mac: Mac, _ act: HelperJobAct = .stop, _ label: String = HelperJobsTests.label) -> Result<HelperJobAsk, HelperJobRefusal> {
        HelperJobAsk.find(HelperJobKey(label: label), act, mac.eyes, digest: HelperJobKey.init(label:))
    }
    private func refusal(_ mac: Mac, _ act: HelperJobAct = .stop, _ label: String = HelperJobsTests.label) -> HelperJobRefusal? {
        if case .failure(let why) = find(mac, act, label) { why } else { nil }
    }
    private func words(_ ask: HelperJobAsk, _ mac: Mac) -> [String]? { ask.words(mac.eyes, digest: HelperJobKey.init(label:)) }

    // MARK: which job

    func testTheKeyIsTheSHA256OfTheLabel() {
        // FIPS 180-2's own example.
        XCTAssertEqual(HelperJobKey(label: "abc"), HelperJobKey(0xba7816bf_8f01cfea, 0x414140de_5dae2223, 0xb00361a3_96177a9c, 0xb410ff61_f20015ad))
    }

    func testAJobIsFoundInTheOwnListOnly() {
        XCTAssertNil(refusal(mac(pid: 100)))
        XCTAssertEqual(refusal(mac(pid: 100), .stop, "com.example.other"), .noSuchJob)
        let twice = mac(pid: 100)
        twice.loaded = twice.loaded.map { $0 + $0 }
        XCTAssertEqual(refusal(twice), .twoJobs)
        let files = mac(pid: 100)
        files.files?.append(HelperJobFile(path: Self.folder + "second.plist", label: Self.label, digest: Data([2])))
        XCTAssertEqual(refusal(files), .twoJobs)
        for change: (Mac) -> Void in [{ $0.loaded = nil }, { $0.files = nil }] {
            let untold = mac(pid: 100)
            change(untold)
            XCTAssertEqual(refusal(untold), .notTold)
        }
    }

    func testLabelsThatAreNotPassedOn() {
        for label in ["com.example/backup", "com.example\nbackup", "com.example backup", "-k", "com.example.\u{202E}x", "com.example.\u{0}", "...", String(repeating: "a", count: 300),
                      String(repeating: "a", count: 256)] {
            let mac = mac(pid: nil, file: false)
            mac.loaded = [HelperJobLoaded(label: label, program: Self.tool)]
            XCTAssertEqual(refusal(mac, .start, label), .label, label.debugDescription)
        }
        let long = mac(pid: nil, file: false), label = String(repeating: "a", count: 255)
        long.loaded = [HelperJobLoaded(label: label, program: Self.tool)]
        XCTAssertNil(refusal(long, .start, label))
    }

    // MARK: what is refused

    func testMacOSAndProsperAreLeftAlone() {
        for (label, want) in [("com.apple.example", HelperJobRefusal.system), ("COM.apple.example", .system), ("eu.illegible.prosper.processhelper", .prosper)] {
            let mac = mac(pid: nil, file: false)
            mac.put(file: label)
            for act in HelperJobAct.allCases { XCTAssertEqual(refusal(mac, act, label), want, "\(act) \(label)") }
        }
        let place = mac(pid: 0, file: false), path = "/System/Library/LaunchDaemons/example.plist"
        place.files = [HelperJobFile(path: path, label: Self.label, program: Self.tool, digest: Data([1]))]
        place.put(path: path)
        XCTAssertEqual(refusal(place, .start), .system, "by the place of its file")

        // By the signature, whatever the label is; also the few that ActionVerdict lets an administrator end.
        for path in ["/bin/sh", "/usr/sbin/cfprefsd"] {
            let program = mac(pid: nil, file: false)
            program.put(program: path)
            program.programs[path]?.isPlatform = true
            program.put(file: Self.label, program: path)
            XCTAssertEqual(refusal(program, .load), .programOfMacOS, path)
        }
        // #3688: another maker's script, which a shell of macOS runs: whose the job is, nobody knows.
        let script = mac(pid: 0)
        script.start(100, unique: 70, program: "/bin/sh")
        script.running[100]?.isPlatform = true
        script.loaded = [HelperJobLoaded(label: Self.label, pid: 100, program: Self.tool)]
        XCTAssertEqual(refusal(script), .programOfMacOS, "the process")
        XCTAssertEqual(HelperJobRefusal.programOfMacOS.sentence, "This job runs a program of macOS, so Prosper cannot tell whose job it is and leaves it alone.")
        let ours = mac(pid: nil)
        ours.programs[Self.tool]?.team = "OURTEAM001"
        XCTAssertEqual(refusal(ours, .load), .prosper)
        let helper = mac(pid: 9)
        XCTAssertEqual(refusal(helper), .prosper)
    }

    func testAProgramIsRefusedByItsSignature() {
        let rows: [(HelperJobRefusal, (inout ProgramFacts) -> Void)] = [
            (.program(.security), { $0.entitlements = [.endpointSecurity] }), (.program(.changed), { $0.signature = .invalid }),
            (.program(.unreadable), { $0.signature = .unreadable }), (.program(.security), { $0.team = "WATCHER001" }),
        ]
        for (want, change) in rows {
            for act in HelperJobAct.allCases {
                let isLoad = act == .load, isStart = act == .start
                let file = mac(pid: isLoad ? nil : isStart ? 0 : 100)
                file.teams = ["WATCHER001"]
                XCTAssertNil(refusal(file, act), "control \(act)")
                change(&file.programs[Self.tool]!)
                XCTAssertEqual(refusal(file, act), want, "\(act), the file")
            }
            // What runs can be another program than the file that started it.
            let process = mac(pid: 100)
            process.teams = ["WATCHER001"]
            change(&process.running[100]!)
            XCTAssertEqual(refusal(process), want, "the process")
        }
        let teams = mac(pid: 100)
        teams.teams = nil
        XCTAssertEqual(refusal(teams), .program(.protectorsUnknown))
        let session = mac(pid: 100)
        session.running[100]?.session = .master
        XCTAssertEqual(refusal(session), .program(.liveSession))
        let gone = mac(pid: 100)
        gone.refs = [:]
        XCTAssertEqual(refusal(gone), .processNotTold)
        let none = mac(pid: 100)
        none.programs = [:]
        XCTAssertEqual(refusal(none), .program(.unreadable))
    }

    /// Loaded from an older file: what launchd has and what the file says are both looked at.
    func testBothProgramsCount() {
        let mac = mac(pid: 0), old = "/usr/local/example/old"
        mac.put(program: old)
        mac.loaded = [HelperJobLoaded(label: Self.label, program: old)]
        XCTAssertNil(refusal(mac, .start))
        mac.programs[Self.tool]?.signature = .invalid
        XCTAssertEqual(refusal(mac, .start), .program(.changed), "the file's")
        mac.programs[Self.tool]?.signature = .valid
        mac.programs[old]?.signature = .invalid
        XCTAssertEqual(refusal(mac, .start), .program(.changed), "launchd's")
        for program in [nil, "backupd", "Contents/MacOS/backupd"] {
            mac.loaded = [HelperJobLoaded(label: Self.label, program: program)]
            XCTAssertEqual(refusal(mac, .start), .programNotTold)
        }
    }

    func testWhoElseCouldHaveChangedIt() {
        let changes: [((Bool) -> HelperPathFault, (inout HelperPathFacts) -> Void)] = [
            ({ .owner(inFolder: $0) }, { $0.owner = 501 }), ({ .mode(inFolder: $0) }, { $0.mode = 0o775 }), ({ .mode(inFolder: $0) }, { $0.mode = 0o757 }),
            ({ .link(inFolder: $0) }, { $0.kind = .link }), ({ .grants(inFolder: $0) }, { $0.hasGrants = true }), ({ .volume(inFolder: $0) }, { $0.ignoresOwners = true }),
            ({ _ in .unclear }, { $0.kind = .other }),
        ]
        let places: [(HelperJobRefusal.Part, String, Bool)] = [
            (.file, Self.folder + Self.label + ".plist", false), (.file, "/Library/LaunchDaemons", true), (.file, "/Library", true), (.file, "/", true),
            (.program, Self.tool, false), (.program, "/usr/local/example", true), (.program, "/usr/local", true)]
        for (part, path, inFolder) in places {
            for (why, change) in changes {
                let mac = mac(pid: 0)
                change(&mac.paths[path]!)
                XCTAssertEqual(refusal(mac, .start), .changeable(part, why(inFolder)), path)
            }
            let missing = mac(pid: 0)
            missing.paths[path] = nil
            XCTAssertEqual(refusal(missing, .start), .changeable(part, .unclear), path)
        }
        for path in ["/usr/local/../example/backupd", "/usr//backupd", "/usr/./backupd", "/usr/backupd/", "/"] {
            let mac = mac(pid: nil, file: false)
            mac.programs[path] = mac.facts(path)
            mac.loaded = [HelperJobLoaded(label: Self.label, program: path)]
            for place in ["/", "/usr", "/usr/", "/usr/local", "/usr/local/.."] { mac.paths[place] = HelperPathFacts(.folder, owner: 0, mode: 0o755) }
            XCTAssertEqual(refusal(mac, .start), .changeable(.program, .unclear), path)
        }
        let unreadable = mac(pid: 0)
        unreadable.files = [HelperJobFile(path: Self.folder + Self.label + ".plist", label: Self.label)]
        XCTAssertEqual(refusal(unreadable, .start), .fileUnreadable)
    }

    /// #3679, sec-1's R1: a file that the job is started with is as good as its program.
    func testTheFilesAJobIsStartedWith() throws {
        let script = "/usr/local/example/run.sh", later = "/usr/local/example/later", folder = "/usr/local/example"
        func make(_ act: HelperJobAct) -> Mac {
            let mac = mac(pid: act == .load ? nil : act == .start ? 0 : 100)
            mac.put(path: script)
            mac.paths[later] = HelperPathFacts(.missing, owner: 0, mode: 0)
            mac.files = mac.files?.map { var file = $0; file.arguments = [Self.tool, "-v", script, later, folder]; return file }
            mac.loaded = mac.loaded?.map { var job = $0; job.arguments = [Self.tool, script]; return job }
            return mac
        }
        for act in HelperJobAct.allCases {
            let mac = make(act), ask = try find(mac, act).get(), isStarting = [.start, .restart, .load, .switchOn].contains(act)
            XCTAssertNotNil(words(ask, mac), "control \(act)")
            mac.paths[script]?.mark.inode = 7
            XCTAssertEqual(words(ask, mac) == nil, isStarting, "another file: \(act)")
            mac.paths[script]?.mark.inode = 0
            mac.put(path: later)
            XCTAssertEqual(words(ask, mac) == nil, isStarting, "one appeared: \(act)")
            for (why, change): (HelperPathFault, (inout HelperPathFacts) -> Void) in [(.owner(inFolder: false), { $0.owner = 501 }), (.link(inFolder: false), { $0.kind = .link })] {
                let open = make(act)
                change(&open.paths[script]!)
                XCTAssertEqual(refusal(open, act), isStarting ? .changeable(.argument, why) : nil, "\(act)")
            }
            let unseen = make(act)
            unseen.paths[script] = nil
            XCTAssertEqual(refusal(unseen, act), isStarting ? .changeable(.argument, .unclear) : nil, "\(act)")
        }
        let loaded = make(.start)
        loaded.files = loaded.files?.map { var file = $0; file.arguments = []; return file }
        loaded.paths[script]?.mode = 0o777
        XCTAssertEqual(refusal(loaded, .start), .changeable(.argument, .mode(inFolder: false)), "what launchd has counts too")
    }

    /// /etc and /var are links that come with macOS; no other link is followed.
    func testAnArgumentBehindTheLinksOfMacOS() throws {
        func make(_ argument: String, _ real: String, link: uid_t = 0) -> Mac {
            let mac = mac(pid: 100)
            mac.put(path: real)
            for top in ["/etc", "/var", "/tmp", "/opt"] { mac.paths[top] = HelperPathFacts(.link, owner: link, mode: 0o755) }
            mac.loaded = mac.loaded?.map { var job = $0; job.arguments = [Self.tool, argument]; return job }
            return mac
        }
        for (argument, real) in [("/etc/x.conf", "/private/etc/x.conf"), ("/var/log/x/x.log", "/private/var/log/x/x.log")] {
            XCTAssertNil(refusal(make(argument, real), .restart), argument)
            XCTAssertEqual(refusal(make(argument, real, link: 501), .restart), .changeable(.argument, .link(inFolder: true)), "somebody else's link")
            let changes: [(HelperPathFault, (inout HelperPathFacts) -> Void)] = [
                (.owner(inFolder: false), { $0.owner = 501 }), (.mode(inFolder: false), { $0.mode = 0o664 }), (.link(inFolder: false), { $0.kind = .link })]
            for (why, change) in changes {
                let open = make(argument, real)
                change(&open.paths[real]!)
                XCTAssertEqual(refusal(open, .restart), .changeable(.argument, why), argument)
            }
            let below = make(argument, real), folder = (real as NSString).deletingLastPathComponent
            below.paths[folder]?.kind = .link
            XCTAssertEqual(refusal(below, .restart), .changeable(.argument, .link(inFolder: true)), "a link further down")

            let mac = make(argument, real), ask = try find(mac, .restart).get()
            mac.paths[real]?.mark.size = 4_096
            mac.paths[real]?.mark.seconds = 1_800_000_000
            XCTAssertNotNil(words(ask, mac), "it grew")
            mac.paths[real]?.mark.inode = 7
            XCTAssertNil(words(ask, mac), "another file")
        }
        for argument in ["/tmp/x", "/opt/x", "//etc/x.conf", "/etcetera/x"] {
            let mac = make(argument, "/private" + argument)
            mac.paths["/etcetera"] = HelperPathFacts(.link, owner: 0, mode: 0o755)
            XCTAssertNotNil(refusal(mac, .restart), argument)
        }
    }

    func testWhenAnActHasNothingToDo() {
        let want: [(HelperJobAct, notLoaded: HelperJobRefusal?, loaded: HelperJobRefusal?, runs: HelperJobRefusal?)] = [
            (.start, .notLoaded, nil, .runs), (.restart, .notLoaded, .runsNot, nil), (.stop, .notLoaded, .runsNot, nil), (.load, nil, .isLoaded, .isLoaded),
            (.unload, .notLoaded, nil, nil), (.switchOn, nil, nil, nil), (.switchOff, nil, nil, nil)]
        XCTAssertEqual(want.map(\.0), HelperJobAct.allCases)
        for (act, notLoaded, loaded, runs) in want {
            XCTAssertEqual([refusal(mac(pid: nil), act), refusal(mac(pid: 0), act), refusal(mac(pid: 100), act)], [notLoaded, loaded, runs], "\(act)")
        }
        let off = mac(pid: nil)
        off.off = [Self.label: true]
        XCTAssertEqual(refusal(off, .load), .isOff)
        XCTAssertNil(refusal(off, .switchOn))
        // Without a file it can be stopped. Once it is unloaded there is nothing to load it from.
        XCTAssertNil(refusal(mac(pid: 100, file: false)))
        XCTAssertEqual(refusal(mac(pid: 100, file: false), .load), .noFile)
        XCTAssertEqual(refusal(mac(pid: nil, file: false), .load), .noSuchJob)
    }

    func testEachRefusalHasASentence() {
        let all: [HelperJobRefusal] = [.notTold, .noSuchJob, .twoJobs, .label, .system, .prosper, .program(.security), .programNotTold, .processNotTold, .fileUnreadable,
                                       .changeable(.file, .owner(inFolder: true)), .changeable(.program, .mode(inFolder: false)), .changeable(.argument, .mode(inFolder: false)), .noFile, .isLoaded, .notLoaded, .runs, .runsNot, .isOff, .programOfMacOS]
        XCTAssertEqual(Set(all.map(\.sentence)).count, all.count)
        XCTAssertTrue(all.allSatisfy { $0.sentence.hasSuffix(".") })
        XCTAssertEqual(HelperJobRefusal.changeable(.program, .link(inFolder: true)).sentence,
                       "Not only an administrator could have changed the program of this job: a folder above it is a link.")
    }

    // MARK: the words and the dialog

    func testTheWordsOfEachAct() throws {
        let target = "system/com.example.backup"
        let want: [(HelperJobAct, Int32?, [String])] = [
            (.start, 0, ["kickstart", target]), (.restart, 100, ["kickstart", "-k", target]), (.stop, 100, ["kill", "SIGTERM", target]),
            (.load, nil, ["bootstrap", "system", "/Library/LaunchDaemons/com.example.backup.plist"]), (.unload, 100, ["bootout", target]),
            (.switchOn, 0, ["enable", target]), (.switchOff, 0, ["disable", target])]
        XCTAssertEqual(want.map(\.0), HelperJobAct.allCases)
        for (act, pid, words) in want {
            let mac = mac(pid: pid), ask = try find(mac, act).get()
            XCTAssertEqual(self.words(ask, mac), ["/bin/launchctl"] + words, "\(act)")
            XCTAssertEqual(ask.pid, pid ?? 0)
        }
    }

    func testTheDialog() throws {
        let mac = mac(pid: 100)
        XCTAssertEqual(try find(mac).get().text, "Prosper wants to stop this job of the whole Mac:\ncom.example.backup\nProgram: backupd")
        XCTAssertEqual(Set(try HelperJobAct.allCases.map { try find(self.mac(pid: $0 == .load ? nil : $0 == .start ? 0 : 100), $0).get().text }).count, HelperJobAct.allCases.count)
        // The maker chose the program's name: nothing in it turns, hides or moves the rest.
        let odd = "/usr/local/example/back\u{202E}up\n\u{200B}d " + String(repeating: "x", count: 60)
        let strange = self.mac(pid: nil, file: false)
        strange.put(program: odd)
        strange.loaded = [HelperJobLoaded(label: "com.example.app", program: odd)]
        XCTAssertEqual(try find(strange, .start, "com.example.app").get().text,
                       "Prosper wants to start this job of the whole Mac:\ncom.example.app\nProgram: backupd " + String(repeating: "x", count: 31) + "…")
    }

    // MARK: changed between the question and the act

    func testChangedMeanwhileIsGone() throws {
        let changes: [(String, (Mac) -> Void)] = [
            ("another file", { $0.files?[0].digest = Data([2]) }), ("the file was changed", { $0.paths[Self.folder + Self.label + ".plist"]?.mark.nanoseconds = 5 }),
            ("another program", { $0.put(program: "/usr/local/example/other"); $0.files?[0].program = "/usr/local/example/other" }),
            ("the program was changed", { $0.paths[Self.tool]?.mark.inode = 5 }), ("another signature", { $0.programs[Self.tool]?.codeHash = Data([5]) }),
            ("another process", { $0.start(101, unique: 71); $0.loaded?[0].pid = 101 }), ("the same number, another process", { $0.start(100, unique: 71) }),
            ("it ended", { $0.loaded?[0].pid = nil }), ("not loaded", { $0.loaded = [] }), ("no list", { $0.loaded = nil }),
            ("a second file", { $0.files?.append(HelperJobFile(path: Self.folder + "b.plist", label: Self.label, digest: Data([1]))) }),
        ]
        for act in [HelperJobAct.stop, .unload, .switchOff] {
            for (name, change) in changes {
                let mac = mac(pid: 100), ask = try find(mac, act).get()
                XCTAssertNotNil(words(ask, mac), "control")
                change(mac)
                XCTAssertNil(words(ask, mac), "\(act): \(name)")
            }
        }
    }

    /// Before root starts something, nobody else may have been able to change it since.
    func testOpenToOthersMeanwhileIsGone() throws {
        for act in [HelperJobAct.start, .restart, .load, .switchOn] {
            let mac = mac(pid: act == .load ? nil : act == .restart ? 100 : 0), ask = try find(mac, act).get()
            XCTAssertNotNil(words(ask, mac), "control")
            mac.paths["/usr/local"]?.owner = 501
            XCTAssertNil(words(ask, mac), "\(act)")
        }
    }

    // MARK: stopping is allowed where starting is not

    private static let takesAway: Set<HelperJobAct> = [.stop, .unload, .switchOff]
    private func fitting(_ act: HelperJobAct) -> Mac { mac(pid: act == .load ? nil : act == .stop || act == .restart ? 100 : 0) }

    func testWhatOthersMayChangeCanOnlyBeStopped() throws {
        for act in HelperJobAct.allCases {
            for (part, path) in [(HelperJobRefusal.Part.program, Self.tool), (.file, Self.folder + Self.label + ".plist")] {
                let mac = fitting(act)
                mac.paths[path]?.mode = 0o775
                XCTAssertEqual(refusal(mac, act), Self.takesAway.contains(act) ? nil : .changeable(part, .mode(inFolder: false)), "\(act) \(path)")
                guard Self.takesAway.contains(act) else { continue }
                let ask = try find(mac, act).get()
                XCTAssertNotNil(words(ask, mac), "\(act)")
                mac.paths[path]?.mark.nanoseconds = 5
                XCTAssertNil(words(ask, mac), "\(act): changed meanwhile")
            }
            // All other refusals stay.
            let changed = fitting(act), unreadable = fitting(act), teams = fitting(act)
            for mac in [changed, unreadable, teams] { mac.paths[Self.tool]?.mode = 0o775 }
            changed.programs[Self.tool]?.signature = .invalid
            unreadable.files?[0].digest = nil
            teams.teams = nil
            XCTAssertEqual([refusal(changed, act), refusal(unreadable, act), refusal(teams, act)], [.program(.changed), .fileUnreadable, .program(.protectorsUnknown)], "\(act)")
        }
    }

    func testAProgramThatIsNotThereAnyMore() throws {
        func remove(_ mac: Mac, _ path: String = HelperJobsTests.tool) {
            mac.paths[path] = HelperPathFacts(.missing, owner: 0, mode: 0)
            mac.programs[path] = nil
        }
        for act in HelperJobAct.allCases {
            let mac = fitting(act)
            remove(mac)
            guard Self.takesAway.contains(act) else {
                XCTAssertEqual(refusal(mac, act), .program(.unreadable), "\(act)")
                continue
            }
            let ask = try find(mac, act).get()
            XCTAssertTrue(ask.text.hasSuffix(":\ncom.example.backup\nProgram: backupd"), "\(act)")
            XCTAssertNotNil(words(ask, mac), "\(act)")
            // From nothing to one, and from one to nothing.
            mac.put(program: Self.tool)
            XCTAssertNil(words(ask, mac), "\(act): it is there again")
            let back = try find(mac, act).get()
            remove(mac)
            XCTAssertNil(words(back, mac), "\(act): it is gone again")
            XCTAssertNotNil(words(ask, mac), "\(act): as it was when the person was asked")

            // There, and not to be read; or not to be seen.
            mac.paths[Self.tool] = HelperPathFacts(.file, owner: 0, mode: 0o755)
            XCTAssertEqual(refusal(mac, act), .program(.unreadable), "\(act)")
            mac.paths[Self.tool] = nil
            XCTAssertEqual(refusal(mac, act), .program(.unreadable), "\(act)")
        }
        // A stop goes by the process alone. The other two wait until none runs.
        let stop = mac(pid: 100)
        remove(stop)
        XCTAssertEqual([refusal(stop, .unload), refusal(stop, .switchOff)], [.program(.unreadable), .program(.unreadable)])
        stop.running[100]?.signature = .unreadable
        XCTAssertEqual(refusal(stop), .program(.unreadable))
        stop.running[100]?.signature = .valid
        stop.running[100]?.entitlements = [.endpointSecurity]
        XCTAssertEqual(refusal(stop), .program(.security))
        // What was in a place of macOS stays refused.
        let apple = mac(pid: nil, file: false), path = "/usr/libexec/exampled"
        apple.put(file: Self.label, program: path)
        apple.loaded = [HelperJobLoaded(label: Self.label, program: path)]
        remove(apple, path)
        XCTAssertEqual(refusal(apple, .unload), .programOfMacOS)
    }

    // MARK: what came of it

    private func outcome(_ ask: HelperJobAsk, _ mac: Mac, after seconds: UInt64 = 1, hasEnded: Bool = true) -> HelperJobOutcome? {
        ask.outcome(mac.eyes, since: 50 * second, now: (50 + seconds) * second, hasEnded: hasEnded)
    }

    func testEachResultIsReadFromTheList() throws {
        let loaded = HelperJobLoaded(label: Self.label, program: Self.tool)
        var runs = loaded, other = loaded
        (runs.pid, other.pid) = (100, 101)
        // What the list says afterwards: at once, and when the time is over.
        let rows: [(HelperJobAct, Int32?, [HelperJobLoaded]?, HelperJobOutcome?, HelperJobOutcome)] = [
            (.start, 0, [runs], .runs, .runs), (.start, 0, [loaded], nil, .loaded), (.start, 0, [], nil, .notLoaded),
            (.restart, 100, [other], .anotherProcess, .anotherProcess), (.restart, 100, [runs], nil, .sameProcess), (.restart, 100, [loaded], nil, .loaded),
            (.stop, 100, [loaded], .loaded, .loaded), (.stop, 100, [runs], nil, .sameProcess), (.stop, 100, [other], .startsAgain, .startsAgain),
            (.stop, 100, [], .notLoaded, .notLoaded), (.load, nil, [loaded], .loaded, .loaded), (.load, nil, [runs], .runs, .runs), (.load, nil, [], nil, .notLoaded),
            (.unload, 100, [], .notLoaded, .notLoaded), (.unload, 100, [runs], nil, .sameProcess), (.unload, 0, [loaded], nil, .loaded),
            (.start, 0, nil, nil, .notKnownYet), (.unload, 100, nil, nil, .notKnownYet)]
        for (act, pid, list, atOnce, atLast) in rows {
            let mac = mac(pid: pid), ask = try find(mac, act).get()
            mac.start(100, unique: 70)
            mac.start(101, unique: 71)
            mac.loaded = list
            XCTAssertEqual(outcome(ask, mac), atOnce, "\(act) \(atLast)")
            XCTAssertEqual(outcome(ask, mac, after: 100), atLast, "\(act)")
            // Cut off: what is there counts, what is not there yet is not known.
            XCTAssertEqual(outcome(ask, mac, hasEnded: false), atOnce, "\(act) \(atLast), cut off")
            XCTAssertEqual(outcome(ask, mac, after: 100, hasEnded: false), atOnce ?? .notKnownYet, "\(act), cut off")
        }
        // The number was used again.
        let mac = mac(pid: 100), ask = try find(mac, .restart).get()
        mac.start(100, unique: 71)
        XCTAssertEqual(outcome(ask, mac), .anotherProcess)
        mac.refs = [:]
        XCTAssertNil(outcome(ask, mac), "it cannot be looked at")
    }

    func testTheSwitch() throws {
        for (act, want, other) in [(HelperJobAct.switchOn, HelperJobOutcome.isOn, HelperJobOutcome.isOff), (.switchOff, .isOff, .isOn)] {
            let mac = mac(pid: 100), ask = try find(mac, act).get()
            mac.off = [Self.label: act == .switchOff]
            XCTAssertEqual(outcome(ask, mac), want)
            mac.off = [Self.label: act != .switchOff]
            XCTAssertNil(outcome(ask, mac))
            XCTAssertEqual(outcome(ask, mac, after: 100), other)
            mac.off = nil
            XCTAssertEqual(outcome(ask, mac, after: 100), .notKnownYet)
        }
    }

    func testOneThatIsKeptStartsAgainByItself() throws {
        for (keeps, atOnce) in [(HelperJobFile.KeepAlive.always, HelperJobOutcome?.some(.startsAgain)), (.sometimes, nil), (.no, .loaded)] {
            let mac = mac(pid: 100, keeps: keeps), ask = try find(mac).get()
            XCTAssertNil(outcome(ask, mac), "it still runs")
            mac.loaded?[0].pid = nil
            XCTAssertEqual(outcome(ask, mac), atOnce, "\(keeps)")
            XCTAssertEqual(outcome(ask, mac, after: 100), atOnce ?? .loaded, "\(keeps)")
            mac.start(101, unique: 71)
            mac.loaded?[0].pid = 101
            XCTAssertEqual(outcome(ask, mac), .startsAgain, "\(keeps)")
        }
        // Without a file launchd's own word counts.
        let bare = mac(pid: 100, file: false, keeps: .always), ask = try find(bare).get()
        bare.loaded?[0].pid = nil
        XCTAssertEqual(outcome(ask, bare), .startsAgain)
    }

    /// launchd starts a job once in 10 s, or as its file says.
    func testARestartIsGivenMoreThanTenSeconds() throws {
        for (throttle, seconds) in [(nil, 15), (3, 15), (30, 35), (Int.max, 65), (Int.min, 15)] as [(Int?, UInt64)] {
            let mac = mac(pid: 100)
            mac.files?[0].throttle = throttle
            XCTAssertEqual(try find(mac, .restart).get().patience, seconds * second)
        }
        let mac = mac(pid: 100), ask = try find(mac, .restart).get()
        XCTAssertNil(outcome(ask, mac, after: 14, hasEnded: false))
        XCTAssertEqual(outcome(ask, mac, after: 15, hasEnded: false), .notKnownYet)
        XCTAssertEqual(try find(mac, .unload).get().patience, 25 * second)
    }

    // MARK: this Mac, only looked at

    /// J1: a wrong domain gives a list too, and no error.
    func testTheListIsTheOneOfTheWholeMac() throws {
        let labels = Set(try XCTUnwrap(HelperJobsLive.loaded()).map(\.label))
        XCTAssertTrue(labels.contains("com.apple.logd"))
        XCTAssertFalse(labels.contains("com.apple.Finder"))
        let whole = Set(try XCTUnwrap(LaunchJobSource.live(home: "/Users/example", disabledText: { _ in nil }).loaded(.system)).map(\.label))
        XCTAssertGreaterThan(labels.intersection(whole).count, whole.count / 2, "as the app reads it")
    }

    func testOneEntryOfTheList() throws {
        let full = try XCTUnwrap(HelperJobsLive.job(["Label": "a", "PID": NSNumber(value: 5), "ProgramArguments": ["/b", "c"], "OnDemand": false]))
        func job(_ made: HelperJobLoaded, _ arguments: [String]) -> HelperJobLoaded { var made = made; made.arguments = arguments; return made }
        XCTAssertEqual(full, job(HelperJobLoaded(label: "a", pid: 5, program: "/b", isOnDemand: false), ["/b", "c"]))
        XCTAssertEqual(HelperJobsLive.job(["Label": "a", "PID": NSNumber(value: 0), "Program": "/p", "ProgramArguments": ["b"]]), job(HelperJobLoaded(label: "a", program: "/p"), ["b"]))
        XCTAssertTrue(HelperJobsLive.job(["PID": 5]) == nil)
    }

    func testPropertyListsAreRead() throws {
        let folder = tempDir("3655")
        func put(_ name: String, _ all: Any) throws {
            try PropertyListSerialization.data(fromPropertyList: all, format: .xml, options: 0).write(to: folder.appendingPathComponent(name))
        }
        try put("a.plist", ["Label": "com.example.a", "ProgramArguments": ["/usr/local/a", "-x"], "KeepAlive": true, "ThrottleInterval": 30] as [String: Any])
        try put("b.plist", ["Label": "com.example.b", "Program": "/usr/local/b", "ProgramArguments": ["c"], "KeepAlive": ["Crashed": true]] as [String: Any])
        try put("c.plist", ["Program": "/usr/local/c"])
        try Data("no list".utf8).write(to: folder.appendingPathComponent("d.plist"))
        try Data(count: HelperJobsLive.largest + 1).write(to: folder.appendingPathComponent("e.plist"))
        try put("f.txt", ["Label": "com.example.f"])
        XCTAssertEqual(mkfifo(folder.appendingPathComponent("g.plist").path, 0o600), 0)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("h.plist").path, withDestinationPath: "a.plist")
        let files = try XCTUnwrap(HelperJobsLive.files([folder.path]))
        XCTAssertEqual(files.map(\.label), ["com.example.a", "com.example.b", "c", "d", "e", "g", "com.example.a"], "a link makes a second one")
        XCTAssertEqual(files.map { $0.digest != nil }, [true, true, false, false, false, false, true])
        XCTAssertEqual(files.map(\.program).prefix(2), ["/usr/local/a", "/usr/local/b"])
        XCTAssertEqual(files.map(\.keepAlive).prefix(2), [.always, .sometimes])
        XCTAssertEqual(files.first?.throttle, 30)
        XCTAssertEqual(files.first?.digest?.count, 32)
        XCTAssertNil(HelperJobsLive.files([folder.path, folder.path + "/none"]), "a folder that cannot be listed")
    }

    func testWhoOwnsWhat() throws {
        let folder = tempDir("3655"), file = folder.appendingPathComponent("a")
        try Data("one".utf8).write(to: file)
        XCTAssertEqual(chmod(file.path, 0o664), 0)
        let before = try XCTUnwrap(HelperJobsLive.facts(file.path))
        XCTAssertEqual([before.kind == .file, before.owner == getuid(), before.mode == 0o664, before.hasGrants, before.ignoresOwners], [true, true, true, false, false])
        try Data("other".utf8).write(to: file)
        XCTAssertNotEqual(HelperJobsLive.facts(file.path)?.mark, before.mark)

        // A right beside the mode counts; one that is taken away does not.
        for (line, gives) in [("group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete", false),
                              ("group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:write", true)] {
            let list = try XCTUnwrap(acl_from_text("!#acl 1\n" + line + "\n"))
            defer { acl_free(UnsafeMutableRawPointer(list)) }
            XCTAssertEqual(acl_set_file(file.path, ACL_TYPE_EXTENDED, list), 0)
            XCTAssertEqual(HelperJobsLive.facts(file.path)?.hasGrants, gives, line)
        }
        let link = folder.appendingPathComponent("b").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "a")
        XCTAssertEqual(HelperJobsLive.facts(link)?.kind, .link)
        XCTAssertEqual([folder.path + "/none", file.path + "/none"].map { HelperJobsLive.facts($0)?.kind }, [.missing, .missing])
        // The folder that macOS takes the jobs from is root's alone.
        for place in ["/", "/Library", "/Library/LaunchDaemons"] {
            let facts = try XCTUnwrap(HelperJobsLive.facts(place))
            XCTAssertEqual([facts.kind == .folder, facts.owner == 0, facts.mode & 0o022 == 0, !facts.hasGrants], [true, true, true, true], place)
        }
    }
}

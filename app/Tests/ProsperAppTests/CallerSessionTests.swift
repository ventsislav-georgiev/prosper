import Foundation
import Network
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperControl
@testable import ProsperWebBlock

/// #3046: stands for the caller's process in rows whose caller is the test itself.
extension ControlRegistry {
    /// Every caller through a socket is found in the session `name` of `folder`.
    mutating func finds(_ name: String, in folder: String = "/Users/example/dch") {
        let entry = CallerSession.Entry(seconds: 1, microseconds: 0, parent: 1, isOurs: true)
        sessionFolders = { [folder] }
        callerSession = CallerSession(caller: { _ in .init(pid: 7, token: Data()) }, isRunning: { _ in true }, entry: { _ in entry },
                                      arguments: { _ in ["dch", "--master-of", "\(folder)/\(name).sock", "--", "agent"] }, owner: { _ in 7 }, plain: { $0 })
    }

    /// No caller is in a session.
    mutating func findsNone() { finds("api"); callerSession.arguments = { _ in ["zsh"] } }
}

/// Processes of a row: nothing of this Mac is read. One thread at a time uses it.
private final class Tree: @unchecked Sendable {
    static let folder = "/Users/example/dch"
    struct Row { var start = 0, parent: pid_t, arguments: [String]? = ["zsh", "-c", "x"], isOurs = true }
    var rows: [pid_t: Row] = [:], owners: [String: pid_t] = [:], folders = [Tree.folder], runs = true
    /// Told before each read; it may change the rows.
    var before: (String, pid_t) -> Void = { _, _ in }
    var walks = 0, asked: [String] = []

    static func master(_ name: String, in folder: String = folder) -> [String] { ["/opt/dch", "--master-of", "\(folder)/\(name).sock", "--", "claude"] }

    /// 50 is the ctl command, 40 the agent's shell, 30 the agent, 20 the master of "api". 10 is a shell that has nothing to do with it.
    init() {
        rows = [50: Row(start: 5, parent: 40, arguments: ["ProsperApp", "ctl", "web.list"]), 40: Row(start: 4, parent: 30), 30: Row(start: 3, parent: 20, arguments: ["claude"]),
                20: Row(start: 2, parent: 10, arguments: Self.master("api")), 10: Row(start: 1, parent: 1)]
        owners = ["\(Self.folder)/api.sock": 20]
    }

    var unit: CallerSession {
        CallerSession(caller: { _ in .init(pid: 50, token: Data([1])) },
                      isRunning: { [self] _ in walks += 1; return runs },
                      entry: { [self] pid in
                          before("entry", pid)
                          return rows[pid].map { .init(seconds: 1_800_000_000, microseconds: Int32($0.start), parent: $0.parent, isOurs: $0.isOurs) }
                      },
                      arguments: { [self] pid in before("arguments", pid); return rows[pid]?.arguments.map { Array($0.prefix(5)) } },
                      allArguments: { [self] pid in before("arguments", pid); return rows[pid]?.arguments },
                      owner: { [self] path in before("owner", 0); asked.append(path); return owners[path] },
                      plain: { $0.replacingOccurrences(of: "/private/", with: "/") })
    }

    func find() -> Result<CallerSession.Session, CallerSession.Refusal> { unit.session(of: 3, in: folders) }
}

private typealias Found = Result<CallerSession.Session, CallerSession.Refusal>

/// The master is number 20 of `Tree`.
private func found(_ name: String, in folder: String = Tree.folder) -> Found {
    .success(.init(name: name, folder: folder, master: .init(pid: 20, start: 1_800_000_000_000_002)))
}

/// A made-up master in perl, which writes the arguments of a master over its own, listens on the socket `$ARGV[0]` and starts a
/// shell with the rest. It ends with that shell.
private let madeUpMaster = """
    use Socket; my ($path, @child) = @ARGV; alarm 20;
    $0 = join("\\0", "dch", "--master-of", $path, "--", "agent");
    socket(my $l, PF_UNIX, SOCK_STREAM, 0) or die; bind($l, pack_sockaddr_un($path)) or die; listen($l, 128) or die;
    $SIG{CHLD} = sub { exit }; if (!fork()) { exec "/bin/sh", "-c", @child }
    my %open;   # as dch: wait for any of them, take one, close it once its caller has
    while (1) {
      my $r = ""; vec($r, fileno($_), 1) = 1 for $l, values %open;
      select($r, undef, undef, undef) > 0 or next;
      for (keys %open) { if (vec($r, $_, 1)) { close(delete $open{$_}) } }
      if (vec($r, fileno($l), 1) && accept(my $c, $l)) { $open{fileno($c)} = $c }
    }
    """

final class CallerSessionTests: XCTestCase {
    /// #3126: the paths are 7, 8 and 9 bytes, on both sides of the multiple of 8 the arguments begin at.
    func testAnEmptyFirstArgumentTakesNoVariable() {
        func answer(_ path: String, _ rest: String, _ most: Int = .max) -> [String]? {
            var padded = Array(path.utf8) + [0]
            while padded.count % 8 != 0 { padded.append(0) }
            return CallerSession.firstArguments(in: withUnsafeBytes(of: Int32(2)) { Array($0) } + padded + Array(rest.utf8), most)
        }
        for path in ["/bin/ab", "/bin/abc", "/bin/abcd"] {
            XCTAssertEqual(answer(path, "\0five\0SECRET=1\0"), ["", "five"], path)
            XCTAssertEqual(answer(path, "\0five\0SECRET=1\0", 1), [""], path)
        }
        XCTAssertEqual(answer("/x", ""), [], "cut after the path")
        XCTAssertEqual(CallerSession.firstArguments(in: [2, 0, 0, 0, 47, 120], 5), [], "a path without its end")
        XCTAssertNil(CallerSession.firstArguments(in: [2, 0, 0, 0], 5))
    }

    // MARK: Processes that end meanwhile

    func testTheCallerEndsDuringTheWalk() {
        let t = Tree()
        t.before = { what, pid in if what == "arguments", pid == 40 { t.rows[50] = nil; t.rows[40] = nil; t.runs = false } }
        XCTAssertEqual(t.find(), .failure(.changed))
        let early = Tree()
        early.runs = false   // its number may be another's by now
        XCTAssertEqual(early.find(), .failure(.changed))
        XCTAssertEqual(early.asked, [])
    }

    func testAParentEndsDuringTheWalk() {
        let once = Tree()
        once.before = { what, pid in
            guard what == "arguments", pid == 50, once.walks == 1 else { return }
            once.rows[40] = nil
            once.rows[50]?.parent = 30
        }
        XCTAssertEqual(once.find(), found("api"))
        XCTAssertEqual(once.walks, 2)

        let twice = Tree()
        twice.before = { what, pid in if what == "arguments", pid == 40 { twice.rows[40]?.parent = twice.walks == 1 ? 20 : 30 } }
        XCTAssertEqual(twice.find(), .failure(.changed))
        XCTAssertEqual(twice.walks, 2, "it does not start over for ever")

        let orphan = Tree()   // what macOS does: the child of a process that ended belongs to pid 1
        orphan.before = { what, pid in if what == "arguments", pid == 50 { orphan.rows[40] = nil; orphan.rows[50]?.parent = 1 } }
        XCTAssertEqual(orphan.find(), .failure(.outside))
    }

    func testAnotherProcessHasThePidOnTheNextRead() {
        let t = Tree()
        t.before = { what, pid in if what == "arguments", pid == 30 { t.rows[30]?.start += 10 } }
        XCTAssertEqual(t.find(), .failure(.changed))

        let master = Tree()
        master.before = { what, _ in if what == "owner" { master.rows[20]?.start += 10 } }
        XCTAssertEqual(master.find(), .failure(.noAnswer))
    }

    // MARK: The master

    func testTheSocketIsNotTheMasters() {
        let t = Tree()
        t.owners = ["\(Tree.folder)/api.sock": 21]   // a session of the same name was started since
        XCTAssertEqual(t.find(), .failure(.noAnswer))
        t.owners = [:]
        XCTAssertEqual(t.find(), .failure(.noAnswer))
    }

    func testAMasterInAnotherFolder() {
        let t = Tree()
        t.rows[20]?.arguments = Tree.master("api", in: "/Users/example/other")
        t.owners = ["/Users/example/other/api.sock": 20]
        XCTAssertEqual(t.find(), .failure(.otherFolder))
        XCTAssertEqual(t.asked, [], "nobody connects to it")
        t.folders = []
        XCTAssertEqual(t.find(), .failure(.otherFolder))
        t.folders = [Tree.folder, "/Users/example/other"]
        XCTAssertEqual(t.find(), found("api", in: "/Users/example/other"))
    }

    /// The folder is told as the host spells it, which is how its sessions are kept.
    func testAFolderBehindALink() {
        let t = Tree()
        t.rows[20]?.arguments = Tree.master("api", in: "/private/tmp/dch-501")
        (t.owners, t.folders) = (["/private/tmp/dch-501/api.sock": 20], ["/tmp/dch-501"])
        XCTAssertEqual(t.find(), found("api", in: "/tmp/dch-501"))
    }

    func testTheNearestOfTwoMasters() {
        let t = Tree()
        t.rows[10]?.arguments = Tree.master("outer")
        t.owners["\(Tree.folder)/outer.sock"] = 10
        XCTAssertEqual(t.find(), found("api"))
        t.owners["\(Tree.folder)/api.sock"] = nil
        XCTAssertEqual(t.find(), .failure(.noAnswer), "and not on to the outer one")
    }

    func testAMastersParentNeedNotBePid1() {
        let t = Tree()
        XCTAssertEqual(t.find(), found("api"))
        t.rows[20]?.parent = 1
        XCTAssertEqual(t.find(), found("api"))
    }

    func testALongNameIsTheSocketsName() {
        let t = Tree(), name = "a-very-long-session-name-9f86d081884c7d65"
        t.rows[20]?.arguments = Tree.master(name)
        t.owners = ["\(Tree.folder)/\(name).sock": 20]
        XCTAssertEqual(t.find(), found(name))
    }

    func testNoMasterAbove() {
        let t = Tree()
        t.rows[20]?.arguments = ["zsh"]
        XCTAssertEqual(t.find(), .failure(.outside))
    }

    func testArgumentsThatOnlyLookLikeAMaster() {
        let path = "\(Tree.folder)/api.sock"
        XCTAssertEqual(CallerSession.masterPath(["dch", "--master-of", path, "--", "claude", "-c"]), path)
        for arguments in [[], ["dch"], ["dch", "--master-of"], ["dch", "--master-of", path], ["dch", "--master-of", path, "--"], ["dch", "--master-of", path, "claude", "-c"],
                          ["dch", "--", "--master-of", path, "--", "claude"], ["rg", "x", "--master-of", path, "--", "claude"], ["dch", "--master-of", "--", "claude", "x"],
                          ["dch", "--master-of", "api.sock", "--", "claude"], ["dch", "--master-of", "\(Tree.folder)/api", "--", "claude"],
                          ["dch", "--master-of", "\(Tree.folder)/.sock", "--", "claude"], ["dch", "--master-of", "", "--", "claude"]] {
            XCTAssertTrue(CallerSession.masterPath(arguments) == nil, "\(arguments)")
            let t = Tree()
            t.rows[40]?.arguments = arguments
            XCTAssertEqual(t.find(), found("api"), "\(arguments): the walk goes on")
        }
    }

    func testArgumentsThatCannotBeRead() {
        let t = Tree()
        t.rows[40]?.arguments = nil
        t.rows[40]?.isOurs = false   // sudo, login
        XCTAssertEqual(t.find(), found("api"))
        t.rows[40]?.isOurs = true   // it may be a master, so the one above is not taken for it
        XCTAssertEqual(t.find(), .failure(.changed))
    }

    func testALoopOfParents() {
        let t = Tree()
        t.rows[20]?.arguments = ["zsh"]
        t.rows[20]?.parent = 50
        XCTAssertEqual(t.find(), .failure(.changed))
        t.rows[50]?.parent = 50
        XCTAssertEqual(t.find(), .failure(.changed))
    }

    func testNoTokenNoSession() {
        let t = Tree()
        var unit = t.unit
        unit.caller = { _ in nil }
        XCTAssertEqual(unit.session(of: 3, in: t.folders), .failure(.changed))
        XCTAssertTrue(CallerSession.live.caller(-1) == nil)
    }

    func testTheRefusalsAreOneSentenceEach() {
        let words = CallerSession.Refusal.allCases.map(\.error)
        XCTAssertEqual(Set(words.map(\.message)).count, CallerSession.Refusal.allCases.count)
        for word in words {
            XCTAssertEqual(word.code, "invalid")
            XCTAssertFalse(word.message.contains(". ") || word.message.contains("DCH_SESSION"), word.message)
        }
    }

    // MARK: The registry

    /// The app's sessions are looked for where its list reads them, and a registry that names no folder serves none.
    func testTheFoldersAreThoseOfTheList() {
        XCTAssertEqual(ControlRegistry.standard().sessionFolders(), AgentIsland.liveSocketDirs())
        XCTAssertEqual(ControlRegistry().sessionFolders(), [])
    }

    /// The commands that act as a session. A new web command is one too: it stands here by its name.
    func testWhichCommandsAreChecked() {
        let all = ControlRegistry.standard().commands.values
        XCTAssertEqual(all.filter(\.provesSession).map(\.name).sorted(),
                       (all.map(\.name).filter { $0.hasPrefix("web.") } + ["remote.reply", "remote.wait"]).sorted())
        XCTAssertGreaterThan(all.filter(\.provesSession).count, 14)
    }

    /// The found session goes to the command and to the log; any other command still gets the name as it was sent.
    func testTheFoundSessionIsTheCaller() async {
        final class Seen: @unchecked Sendable { var onMain: Bool? }
        let seen = Seen()
        var r = ControlRegistry()
        for proves in [true, false] {
            var c = ControlCommand(name: proves ? "mine" : "any", summary: "", args: [:], mutates: false) { reg, _ in .string("\(reg.from ?? "-") \(reg.fromFolder ?? "-")") }
            c.provesSession = proves
            r.register(c)
        }
        r.finds("api", in: "/Users/example/dch")
        let usual = r.callerSession.caller
        r.callerSession.caller = { seen.onMain = Thread.isMainThread; return usual($0) }
        for from in [#","from":"api-qa""#, "", #","from":"api""#] {
            let mine = await r.reply(to: Data("{\"cmd\":\"mine\"\(from)}".utf8), caller: 3)
            XCTAssertEqual(mine.result, .string("api /Users/example/dch"), from)
        }
        XCTAssertEqual(seen.onMain, false)
        let any = await r.reply(to: Data(#"{"cmd":"any","from":"api-qa"}"#.utf8), caller: 3)
        XCTAssertEqual(any.result, .string("api-qa -"))
        r.findsNone()
        let still = await r.reply(to: Data(#"{"cmd":"any","from":"api-qa"}"#.utf8), caller: 3)
        XCTAssertEqual(still.result, .string("api-qa -"))
        let refused = await r.reply(to: Data(#"{"cmd":"mine","from":"api"}"#.utf8), caller: 3)
        XCTAssertEqual(refused, .failure(CallerSession.Refusal.outside.error.message, code: "invalid"))
    }

    // MARK: Real processes

    /// A made-up master of this row in a temporary folder: perl, which writes the arguments of a master over its own, listens on
    /// the socket and starts four shells, the last of which starts the caller. No dch, no real folder, no real session.
    func testRealProcesses() async throws {
        let dir = tempDir("caller"), socket = dir.appendingPathComponent("api.sock").path, link = tempDir("link").appendingPathComponent("l").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: dir.path)
        final class Times: @unchecked Sendable { var all: [Duration] = [], misses: [String] = [], chain: [pid_t] = [] }
        let times = Times(), live = CallerSession.live
        var r = ControlRegistry()
        var who = ControlCommand(name: "who", summary: "", args: [:], mutates: false) { reg, _ in .string("\(reg.from ?? "-") \(reg.fromFolder ?? "-")") }
        who.provesSession = true
        r.register(who)
        r.sessionFolders = { [link] }
        r.callerSession.caller = { fd in
            var pid = live.caller(fd)?.pid ?? 0
            while pid > 1, times.chain.count < 50 {
                times.chain.append(pid)
                if CallerSession.masterPath(live.arguments(pid) ?? []) != nil { break }
                pid = live.entry(pid)?.parent ?? 0
            }
            let master = live.entry(pid).flatMap { CallerSession.Master(pid: pid, entry: $0) } ?? .init(pid: 0, start: 0)
            for _ in 0..<100 {   // macOS refuses connection 129 while the listener has not taken the first
                let start = ContinuousClock.now, answer = live.session(of: fd, in: [link])
                times.all.append(ContinuousClock.now - start)
                if answer != .success(.init(name: "api", folder: link, master: master)) { times.misses.append("\(answer)") }
            }
            return live.caller(fd)
        }
        let server = ControlServer(path: dir.appendingPathComponent("c.sock").path, registry: r)
        XCTAssertTrue(server.start())
        addTeardownBlock { server.stop() }

        let client = """
        use IO::Socket::UNIX; alarm 20; my $s = IO::Socket::UNIX->new(Peer => $ARGV[0]) or die;
        print $s qq({"cmd":"who","from":"api-qa"}\\n); $s->flush; print <$s>;
        """
        let shell = #"if [ "$1" -gt 1 ]; then n=$1; shift; /bin/sh -c "$0" "$0" $((n-1)) "$@"; else shift; /usr/bin/perl -e "$1" "$2"; fi; :"#
        func run(_ arguments: [String]) async throws -> ControlReply? {
            let p = Process(), out = Pipe(), end = out.fileHandleForReading
            p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            p.arguments = arguments
            p.standardOutput = out
            try p.run()
            let data = await Task.detached { end.readDataToEndOfFile() }.value
            while p.isRunning { try await Task.sleep(for: .milliseconds(5)) }   // waitUntilExit after an await can stand still for good
            return try? JSONDecoder().decode(ControlReply.self, from: data)
        }

        let inside = try await run(["-e", madeUpMaster, socket, shell, shell, "4", client, server.path])
        XCTAssertEqual(inside?.result, .string("api \(link)"), inside?.error ?? "no reply")
        XCTAssertEqual(times.chain.count, 6, "caller, four shells, master: \(times.chain)")
        XCTAssertEqual(times.misses, [])
        XCTAssertEqual(times.all.count, 100)
        let median = times.all.sorted().dropFirst(50).first ?? .seconds(9)
        print("#3046 the whole proof, 6 processes, median of 100: \(median)")
        XCTAssertLessThan(median, .milliseconds(20))   // far above the aim of 2 ms, for a busy Mac

        // The same caller with no master above it.
        r.callerSession = live
        // Its parents end where the row's processes do, also when a person runs the rows inside a session.
        let test = getpid()
        r.callerSession.entry = { pid in live.entry(pid).map { .init(seconds: $0.seconds, microseconds: $0.microseconds, parent: $0.parent == test ? 1 : $0.parent, isOurs: $0.isOurs) } }
        let cut = ControlServer(path: dir.appendingPathComponent("e.sock").path, registry: r)
        XCTAssertTrue(cut.start())
        addTeardownBlock { cut.stop() }
        let outside = try await run(["-e", client, cut.path])
        XCTAssertEqual(outside?.error, CallerSession.Refusal.outside.error.message)
        XCTAssertEqual(outside?.code, "invalid")
    }

    /// The real reads by themselves, on this process.
    func testTheRealReads() throws {
        let live = CallerSession.live, me = try XCTUnwrap(live.entry(getpid()))
        XCTAssertEqual(me.parent, getppid())
        XCTAssertTrue(me.isOurs)
        XCTAssertEqual(live.entry(getpid()), me)
        XCTAssertEqual(live.arguments(getpid()), Array(CommandLine.arguments.prefix(5)))
        XCTAssertEqual(live.entry(1)?.isOurs, false)
        XCTAssertTrue(live.arguments(1) == nil, "launchd is not ours")
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
        defer { ends.forEach { close($0) } }
        let caller = try XCTUnwrap(live.caller(ends.first ?? -1))
        XCTAssertEqual(caller.pid, getpid())
        XCTAssertTrue(live.isRunning(caller))
        var other = caller.token
        if let last = other.indices.last { other[last] ^= 0x55 }   // the last word is the version of the pid
        XCTAssertFalse(live.isRunning(.init(pid: caller.pid, token: other)))
        XCTAssertFalse(live.isRunning(.init(pid: caller.pid, token: Data())))
        XCTAssertTrue(live.owner("/nonexistent/api.sock") == nil)
    }
}

/// #3070: who the session is, the end of its master, and the commands that need more proof.
final class CallerMasterTests: XCTestCase {
    /// Stands for the kernel. A row says itself when the registration is done and when the process ends.
    private final class Kernel: @unchecked Sendable {
        struct Ask { let registered: @Sendable () -> Void, ended: @Sendable () -> Void }
        let queue = DispatchQueue(label: "caller-master-rows")
        var asks: [Ask] = [], pids: [pid_t] = [], withdrawn = 0, told = 0, endsAtOnce = false

        func watch(_ t: Tree, _ tell: (@Sendable () -> Void)? = nil) -> CallerSession.MasterWatch {
            .init(.init(pid: 20, start: 1_800_000_000_000_002), on: queue, entry: t.unit.entry, kernel: { [self] pid, _, registered, ended in
                pids.append(pid)
                asks.append(Ask(registered: registered, ended: ended))
                if endsAtOnce { ended() }
                return { [self] in withdrawn += 1 }
            }, tell: tell ?? { [self] in told += 1 })
        }
        func registered() { queue.sync { asks.forEach { $0.registered() } } }
        func ended() { queue.sync { asks.forEach { $0.ended() } } }
    }

    // MARK: The end of a master

    func testAMasterThatEndedBeforeTheWatch() {
        let t = Tree(), k = Kernel()
        t.rows[20] = nil
        let watch = k.watch(t)
        XCTAssertEqual(k.told, 0, "never from inside the call that starts it")
        k.registered()
        XCTAssertEqual([k.told, k.withdrawn], [1, 1])
        k.ended()   // the kernel says it as well
        k.registered()
        XCTAssertEqual([k.told, k.withdrawn], [1, 1])
        withExtendedLifetime(watch) {}
    }

    func testAMasterThatEndsBetweenTheLookAndTheRegistration() {
        let t = Tree(), k = Kernel(), watch = k.watch(t)
        XCTAssertEqual(k.pids, [20])
        t.rows[20] = nil
        k.registered()
        XCTAssertEqual([k.told, k.withdrawn], [1, 1])
        withExtendedLifetime(watch) {}
    }

    /// The event comes before the watch has what it needs to withdraw its question.
    func testAMasterThatEndsDuringTheRegistration() {
        let t = Tree(), k = Kernel()
        k.endsAtOnce = true
        let watch = k.watch(t)
        XCTAssertEqual([k.told, k.withdrawn], [1, 1])
        k.registered()
        k.ended()
        XCTAssertEqual([k.told, k.withdrawn], [1, 1])
        withExtendedLifetime(watch) {}
    }

    /// The same name, folder and number, and another start: a new session.
    func testAnotherProcessHasTheNumberAtTheSecondRead() {
        let t = Tree(), k = Kernel()
        XCTAssertEqual(t.find(), found("api"))
        t.rows[20]?.start += 1
        let watch = k.watch(t)
        k.registered()
        XCTAssertEqual(k.told, 1)
        k.ended()   // the end of that other process
        XCTAssertEqual([k.told, k.withdrawn], [1, 1])
        withExtendedLifetime(watch) {}
    }

    func testAMasterThatEndsLater() {
        let t = Tree(), k = Kernel(), watch = k.watch(t)
        k.registered()
        XCTAssertEqual([k.told, k.withdrawn], [0, 0], "it still runs")
        k.ended()
        k.ended()
        XCTAssertEqual([k.told, k.withdrawn], [1, 1])
        withExtendedLifetime(watch) {}
    }

    func testAWatchStoppedBeforeTheEnd() {
        let t = Tree(), k = Kernel(), watch = k.watch(t)
        watch.stop()
        watch.stop()
        t.rows[20] = nil
        k.registered()
        k.ended()
        XCTAssertEqual([k.told, k.withdrawn], [0, 1])
    }

    func testAWatchStoppedFromInsideItsAnswer() {
        final class Held: @unchecked Sendable { var watch: CallerSession.MasterWatch?, told = 0 }
        let t = Tree(), k = Kernel(), held = Held()
        held.watch = k.watch(t) {
            held.told += 1
            held.watch?.stop()
            held.watch = nil
        }
        k.ended()
        k.ended()
        XCTAssertEqual([held.told, k.withdrawn], [1, 1])
        XCTAssertTrue(held.watch == nil)
    }

    func testTwoWatchesOnOneMaster() {
        let t = Tree(), k = Kernel(), one = k.watch(t), two = k.watch(t), three = k.watch(t)
        k.registered()
        two.stop()
        k.ended()
        XCTAssertEqual([k.told, k.withdrawn], [2, 3])
        withExtendedLifetime((one, three)) {}
    }

    /// What the answer holds is let go at the end, at a stop, and with the watch itself, which then says nothing any more.
    func testAWatchHoldsNothingAfterItsEnd() {
        final class Thing: Sendable {}
        for way in ["end", "stop", "let go"] {
            let t = Tree(), k = Kernel()
            weak var thing: Thing?
            var watch: CallerSession.MasterWatch?
            do {
                let made = Thing()
                thing = made
                watch = k.watch(t) { k.told += 1; withExtendedLifetime(made) {} }
            }
            XCTAssertTrue(thing != nil, way)
            switch way {
            case "end": k.ended()
            case "stop": watch?.stop()
            default: watch = nil
            }
            XCTAssertTrue(thing == nil, way)
            k.ended()
            XCTAssertEqual([k.told, k.withdrawn], [way == "end" ? 1 : 0, 1], way)
            withExtendedLifetime(watch) {}
        }
    }

    /// The one row with real processes: a made-up master, its real start and the kernel's own event.
    func testTheEndOfARealMaster() async throws {
        let live = CallerSession.live, socket = tempDir("master").appendingPathComponent("api.sock").path
        let p = Process(), input = Pipe(), output = Pipe(), end = output.fileHandleForReading
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", madeUpMaster, socket, "echo $$; read x", "sh", "a", "b", "c", "app-server"]
        (p.standardInput, p.standardOutput) = (input, output)
        try p.run()
        let line = await Task.detached { String(decoding: end.availableData, as: UTF8.self) }.value
        let shell = try XCTUnwrap(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)), "the shell runs")
        XCTAssertEqual(live.arguments(shell)?.count, 5)
        XCTAssertEqual(live.allArguments?(shell)?.last, "app-server")
        let pid = p.processIdentifier
        XCTAssertEqual(CallerSession.masterPath(live.arguments(pid) ?? []), socket)
        let master = try XCTUnwrap(live.entry(pid).flatMap { CallerSession.Master(pid: pid, entry: $0) })

        let queue = DispatchQueue(label: "caller-master-real")
        let early = expectation(description: "told while it runs")
        early.isInverted = true
        let first = CallerSession.MasterWatch(master, on: queue) { early.fulfill() }
        await fulfillment(of: [early], timeout: 0.3)
        first.stop()

        let told = expectation(description: "told within a second")   // a second answer fails the row
        let watch = CallerSession.MasterWatch(master, on: queue) {
            XCTAssertEqual(String(cString: __dispatch_queue_get_label(nil)), "caller-master-real", "on the queue it was given")
            told.fulfill()
        }
        try input.fileHandleForWriting.close()   // the shell reads its end, and the master ends with it
        await fulfillment(of: [told], timeout: 1)
        while p.isRunning { try await Task.sleep(for: .milliseconds(5)) }   // waitUntilExit after an await can stand still for good
        let late = expectation(description: "told of a master that is gone")
        let after = CallerSession.MasterWatch(master, on: queue) { late.fulfill() }
        await fulfillment(of: [late], timeout: 1)
        withExtendedLifetime((watch, after)) {}
    }

    // MARK: Who the session is

    func testTheSessionIsItsMaster() throws {
        let t = Tree(), first = try t.find().get()
        XCTAssertEqual([first.name, first.folder], ["api", Tree.folder])
        XCTAssertEqual(first.master, .init(pid: 20, start: 1_800_000_000_000_002))
        t.rows[20]?.start = 7   // a new session with the same name, folder and number
        let second = try t.find().get()
        t.rows[21] = t.rows[20]
        t.rows[30]?.parent = 21
        t.owners = ["\(Tree.folder)/api.sock": 21]
        let third = try t.find().get()
        XCTAssertEqual(Set([first, second, third].map(\.name)), ["api"])
        XCTAssertEqual(Set([first, second, third].map(\.folder)), [Tree.folder])
        XCTAssertFalse(first == second || second == third)
        XCTAssertEqual(Set([first, second, third, first].map(\.master)).count, 3)
    }

    func testAStartThatIsNoTime() {
        func master(_ seconds: Int, _ microseconds: Int32) -> CallerSession.Master? {
            .init(pid: 20, entry: .init(seconds: seconds, microseconds: microseconds, parent: 1, isOurs: true))
        }
        XCTAssertEqual(master(1, 2)?.start, 1_000_002)
        for (seconds, microseconds) in [(Int.max, Int32(0)), (Int(UInt64.max / 1_000_000), 999_999), (-1, 0), (1, -1)] {
            XCTAssertTrue(master(seconds, microseconds) == nil, "\(seconds) \(microseconds)")
        }
    }

    // MARK: The commands

    /// "any" proves nothing, "mine" is as web.*, "own" is the stricter kind.
    private func registry(_ t: Tree) -> ControlRegistry {
        var r = ControlRegistry()
        for name in ["any", "mine", "own", "told"] {
            var c = ControlCommand(name: name, summary: "", args: [:], mutates: false) { reg, _ in
                .string("\(reg.from ?? "-") \(reg.fromFolder ?? "-") \(reg.fromMaster.map { "\($0.pid) \($0.start)" } ?? "-")")
            }
            c.provesSession = name == "mine"
            c.provesUnsharedSession = name == "own"
            c.namesCaller = name == "told"
            r.register(c)
        }
        r.sessionFolders = { [Tree.folder] }
        r.callerSession = t.unit
        return r
    }

    private func ask(_ t: Tree, _ name: String, socket: Int32? = 3) async -> ControlReply {
        await registry(t).reply(to: Data(#"{"cmd":"\#(name)","from":"api-qa"}"#.utf8), caller: socket)
    }

    func testTheCommandGetsTheIdentity() async {
        for name in ["mine", "own"] {
            let reply = await ask(Tree(), name)
            XCTAssertEqual(reply.result, .string("api \(Tree.folder) 20 1800000000000002"), name)
        }
        let any = await ask(Tree(), "any")
        XCTAssertEqual(any.result, .string("api-qa - -"))
    }

    /// #3632: told who calls; what the request says of itself is never it, and nobody is refused.
    func testToldWhoCalls() async {
        let found = await ask(Tree(), "told"), none = await ask(Tree(), "told", socket: nil)
        XCTAssertEqual(found.result, .string("api \(Tree.folder) 20 1800000000000002"))
        XCTAssertEqual(none.result, .string("- - -"))
        for arguments in [["zsh"], ["codex", "app-server"]] {
            let t = Tree()
            t.rows[arguments == ["zsh"] ? 20 : 30]?.arguments = arguments
            let unproven = await ask(t, "told")
            XCTAssertEqual(unproven.result, .string("- - -"), "\(arguments)")
        }
    }

    func testTheStricterKindNeedsASocket() async {
        let own = await ask(Tree(), "own", socket: nil)
        XCTAssertEqual(own, .failure(CallerSession.Refusal.noSocket.error.message, code: "invalid"))
        for name in ["any", "mine"] {
            let reply = await ask(Tree(), name, socket: nil)
            XCTAssertEqual(reply.result, .string("api-qa - -"), "\(name): as before")
        }
    }

    func testTheStricterKindRefusesASharedCodex() async {
        let words = "this Codex is shared by several agent sessions, so nobody can tell which one runs the command: start Codex with --no-daemon"
        for arguments in [["codex", "app-server"], ["/opt/codex/bin/codex", "-c", "a=b", "-c", "c=d", "--listen", "app-server"]] {
            let t = Tree()
            t.rows[30]?.arguments = arguments
            let own = await ask(t, "own"), mine = await ask(t, "mine")
            XCTAssertEqual(own, .failure(words, code: "invalid"), "\(arguments)")
            XCTAssertEqual(mine.result, .string("api \(Tree.folder) 20 1800000000000002"), "\(arguments): as before")
            t.rows[30]?.parent = 1   // left behind by the session that started it
            let left = await ask(t, "own"), before = await ask(t, "mine")
            XCTAssertEqual(left, .failure(words, code: "invalid"))
            XCTAssertEqual(before, .failure(CallerSession.Refusal.outside.error.message, code: "invalid"))
        }
    }

    func testACodexOfOneSessionIsServed() async {
        for arguments in [["codex"], ["codex", "exec", "x"], ["codex", "app-server-x"], ["node", "app-server"], []] {
            let t = Tree()
            t.rows[30]?.arguments = arguments
            let own = await ask(t, "own")
            XCTAssertEqual(own.result, .string("api \(Tree.folder) 20 1800000000000002"), "\(arguments)")
        }
        let above = Tree()   // the session itself was started from one
        above.rows[10]?.arguments = ["codex", "app-server"]
        let own = await ask(above, "own")
        XCTAssertEqual(own.result, .string("api \(Tree.folder) 20 1800000000000002"))
    }

    /// The stricter kind refuses what the usual one does, and no command of the app asks for it yet.
    func testTheStricterKindRefusesTheRestToo() async {
        let t = Tree()
        t.rows[20]?.arguments = ["zsh"]
        let own = await ask(t, "own")
        XCTAssertEqual(own, .failure(CallerSession.Refusal.outside.error.message, code: "invalid"))
        XCTAssertEqual(ControlRegistry.standard().commands.values.filter(\.provesUnsharedSession).map(\.name), [])
    }
}

@MainActor private final class TwoSessions: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .notShown(reason: "no-room") }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { ["api", "api-qa"].contains(session) }
}

/// #3046: every web command, over a socket: the session its caller was found in counts, and the name it gives does not.
@MainActor final class WebCallerSessionTests: WebBlockTestCase {
    /// Arguments with which a command gets as far as the block. A new command needs its own here.
    private static let arguments: [String: [String: ControlJSON]] = [
        "web.open": ["url": .string("http://localhost:9/")], "web.reload": [:], "web.snapshot": [:], "web.screenshot": [:],
        "web.choose": ["ref": .string("s1:e1"), "options": .array([.string("a")])], "web.click": ["ref": .string("s1:e1")], "web.type": ["key": .string("enter")],
        "web.steps": ["steps": .array([.object(["click": .string("s1:e1")])])], "web.wait": ["timeout": .number(1)], "web.console": [:],
        "web.point": ["ref": .string("s1:e1"), "note": .string("here")], "web.picked": ["pick": .string("p-000000")], "web.close": [:], "web.list": [:], "web.sign_in": ["id": .string("si-theirs")],
    ]

    func testEveryWebCommandGoesByTheFoundSession() async throws {
        let key = EngineSettings.Key.agentControlEnabled, defaults = EngineHost.current.defaults
        defaults.removeObject(forKey: key)
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: EngineSettings.Key.agentControlEnabled) }
        let host = TwoSessions()
        let commands = WebBlockCommands(blocks: blocks(WebBlockProxy(endpoint: .hostPort(host: "127.0.0.1", port: 9), user: "nobody", password: "asks")), host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        XCTAssertEqual(r.commands.keys.sorted(), Self.arguments.keys.sorted())
        commands.seat(WebOwner(id: "w-theirs", session: "api-qa"))
        commands.signIns.isOn = { true }   // #3253
        commands.signIns.newID = { $0 + "theirs" }
        (commands.signIns.load, commands.signIns.save) = ({ nil }, { _ in })
        _ = try commands.signIns.ask(for: "work-vault", session: "api-qa", folder: nil)
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
        defer { ends.forEach { close($0) } }
        let fd = ends.first ?? -1

        func send(_ name: String, from: String?) async throws -> ControlReply {
            var args = Self.arguments[name] ?? [:]
            if name != "web.list", name != "web.sign_in" { args["block"] = .string("w-theirs") }
            return await r.reply(to: try JSONEncoder().encode(ControlRequest(cmd: name, args: args, from: from)), caller: fd)
        }
        let none: ControlJSON = .object(["blocks": .array([])])
        for name in Self.arguments.keys.sorted() {
            for from in ["api-qa", "api", nil] {
                r.finds("api")
                let theirs = try await send(name, from: from)
                if name == "web.list" { XCTAssertEqual(theirs.result, none, from ?? "-") } else { XCTAssertEqual(theirs.code, "gone", "\(name) from \(from ?? "-"): \(theirs)") }
                r.findsNone()
                let outside = try await send(name, from: from)
                XCTAssertEqual(outside, .failure(CallerSession.Refusal.outside.error.message, code: "invalid"), name)
            }
            r.finds("ended")
            let ended = try await send(name, from: "api-qa")
            XCTAssertEqual(ended.error, "only a live agent session has a web block: run this inside one", name)
            XCTAssertEqual(ended.code, "invalid", name)
        }
        XCTAssertEqual(commands.owners.keys.sorted(), ["w-theirs"])

        r.finds("api-qa")
        let own = try await send("web.list", from: "api")
        guard case .object(let o)? = own.result, case .array(let rows)? = o["blocks"] else { return XCTFail("\(own)") }
        XCTAssertEqual(rows.count, 1, "the found session has its block, whatever name was sent")

        defaults.set(false, forKey: key)
        r.findsNone()
        let off = try await send("web.list", from: "api")
        XCTAssertEqual(off.error, r.offMessage, "agent control off is said first")
        withExtendedLifetime(host) {}
    }
}

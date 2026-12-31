import AppKit
import SwiftUI
import ProsperCore
import XCTest
@testable import ProsperApp
@testable import StatsCore

final class ProcessEnvironmentReadingTests: XCTestCase {
    /// As KERN_PROCARGS2 gives it: the count, the path, zeros up to a multiple of 8, the arguments, the variables.
    private func parse(_ count: Int32, _ rest: String) -> ProcessEnvironmentReading? { parse(count, Array(rest.utf8)) }
    private func parse(_ count: Int32, _ rest: [UInt8]) -> ProcessEnvironmentReading? {
        let bytes = withUnsafeBytes(of: count) { Array($0) } + Array("/opt/example/tool".utf8) + Array(repeating: 0, count: 7) + rest
        return bytes.withUnsafeBytes { ProcessEnvironmentReading.parse(whole: $0) }
    }
    private func lines(_ reading: ProcessEnvironmentReading?) -> [String]? { reading?.variables.map { $0.name + ($0.value.map { " is " + $0 } ?? "") } }

    func testVariablesFromBytes() {
        XCTAssertEqual(lines(parse(2, "tool\0--x\0A=1\0B=two words\0")), ["A is 1", "B is two words"])
        XCTAssertEqual(lines(parse(2, "\0five\0A=1\0")), ["A is 1"], "the first argument is empty")
        XCTAssertEqual(lines(parse(3, "tool\0\0\0A=1\0")), ["A is 1"], "empty ones at the end")
        XCTAssertEqual(lines(parse(1, "tool\0A=\0\0B=1\0=C:=x\0=\0NOTHING\0A=2=3\0")), ["A is ", "B is 1", "=C: is x", "=", "NOTHING", "A is 2=3"], "an empty variable is none")
        XCTAssertEqual(parse(1, "tool\0"), ProcessEnvironmentReading())
        XCTAssertEqual(parse(1, "tool\0" + String(repeating: "\0", count: 90)), ProcessEnvironmentReading(), "only zeros")
        XCTAssertEqual(parse(0, "A=1\0")?.variables, [ProcessVariable("A", "1")])
        XCTAssertEqual(parse(1, Array("tool\0A=".utf8) + [0xFF, 0x41, 0, 0xC3, UInt8(ascii: "="), 0])?.variables, [ProcessVariable("A", "\u{FFFD}A"), ProcessVariable("\u{FFFD}", "")], "no UTF-8")
        for bytes in [[], [1, 0], [1, 0, 0, 0], [1, 0, 0, 0, 65]] as [[UInt8]] { XCTAssertTrue(bytes.withUnsafeBytes { ProcessEnvironmentReading.parse(whole: $0) } == nil) }
    }

    /// A half value could be half a password; and an address without its end is not known as one with a password.
    func testAnAnswerThatEndsInsideAVariable() {
        for rest in ["tool\0A=1\0DB=redis://me:exam", "tool\0A=1\0DB"] {
            XCTAssertEqual(parse(1, rest), ProcessEnvironmentReading([ProcessVariable("A", "1")], isCut: true))
        }
        XCTAssertEqual(parse(3, "tool\0A=1\0"), ProcessEnvironmentReading(isCut: true), "inside the arguments: what is there is none for certain")
    }

    /// The shapes that the kernel gave for a child: before its first instruction, and once it had wiped two of them.
    func testApplesOwnTextsAreNotShown() {
        let mine = "tool\0A=1\0B=2\0", rest = "main_stack=0x1,0x2\0\0\0executable_file=0x1a,0x2b\0th_port=0x103\0\0\0security_config=0x0\0\0\0"
        for text in [mine + "\0\0pfz=0x0\0stack_guard=0x11\0malloc_entropy=0x1,0x2\0ptr_munge=0x22\0" + rest, mine + String(repeating: "\0", count: 104) + "ptr_munge=\0\0\0\0" + rest,
                     mine + "ptr_munge=0x1\0" + rest, mine + String(repeating: "\0", count: 104) + "a_newer_one=0x1\0" + rest, mine + "\0executable_path=/opt/example/tool\0" + rest] {
            XCTAssertEqual(lines(parse(1, text)), ["A is 1", "B is 2"])
        }
        XCTAssertEqual(lines(parse(1, "tool\0\0\0pfz=0x0\0" + rest)), [], "a program without variables")
        XCTAssertEqual(lines(parse(1, "tool\0STACK_GUARD=1\0th_port\0A=1\0")), ["STACK_GUARD is 1", "th_port", "A is 1"], "another name, and no value")
    }

    func testAReadingPrintsOnlyItsCount() {
        let reading = ProcessEnvironmentReading([ProcessVariable("A_TOKEN", "example-value")])
        var dumped = ""
        dump(reading, to: &dumped)
        for text in ["\(reading)", String(reflecting: reading), dumped] {
            XCTAssertTrue(text.contains("1 variables") && !text.contains("example-value") && !text.contains("A_TOKEN"), text)
        }
    }

    /// Started suspended: none of its code runs, and all of the kernel's own texts are still there.
    func testALiveChildWithMadeUpVariables() throws {
        let run = Process()
        (run.executableURL, run.arguments) = (URL(fileURLWithPath: "/usr/bin/xcrun"), ["-f", "xctest"])
        let out = Pipe()
        run.standardOutput = out
        try run.run()
        let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        run.waitUntilExit()
        func child(_ path: String) throws -> ProcessEnvironmentReading {
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED))
            var arguments: [UnsafeMutablePointer<CChar>?] = (["tool", "", "x"] as [String]).map { strdup($0) } + [nil]
            var variables: [UnsafeMutablePointer<CChar>?] = (["EXAMPLE_ONE=1", "", "NOTHING", "EXAMPLE_ONE=a b", "EXAMPLE_LAST="] as [String]).map { strdup($0) } + [nil]
            defer { for text in arguments + variables { free(text) } }
            var pid: pid_t = 0
            XCTAssertEqual(posix_spawn(&pid, path, nil, &attributes, &arguments, &variables), 0, path)
            guard pid > 0 else { return ProcessEnvironmentReading() }
            defer { kill(pid, SIGKILL); waitpid(pid, nil, 0) }
            let id = try ProcessDetailSource.record(pid).get().id, source = ProcessDetailSource.live { _, _ in nil }
            XCTAssertEqual(source.arguments(id).value, ProcessArguments(["tool", "", "x"]))
            XCTAssertEqual(source.environment(ProcessIdentity(pid: pid, startSeconds: id.startSeconds - 1, startMicroseconds: 0)), .not(.ended), "the pid is another program's by now")
            return try XCTUnwrap(source.environment(id).value)
        }
        let all = ["EXAMPLE_ONE is 1", "NOTHING", "EXAMPLE_ONE is a b", "EXAMPLE_LAST is "], protected = try child("/bin/sleep")
        XCTAssertEqual(lines(try child(path)), all)
        // A Mac whose system protection is off, as one of CI may be, tells them.
        XCTAssertTrue(protected == ProcessEnvironmentReading() || lines(protected) == all, "macOS leaves out those of a protected program, and says nothing")
        XCTAssertTrue(ProcessDetailSource.liveEnvironment(1) == nil, "launchd is root's")
        XCTAssertTrue(getppid() == 1 || ProcessEnvironmentReading.liveLogin() == nil, "not known when launchd did not start this")
    }
}

final class ProcessEnvironmentLineTests: XCTestCase {
    func testWhatMayBeSecret() {
        for name in ["API_TOKEN", "TOKEN", "github_token", "AWS_SECRET_ACCESS_KEY", "PGPASSWORD", "DB_PASS", "MYSQL_PWD", "SSH_AUTH_SOCK_KEY", "A-KEY", "SESSION", "PRIVATE_X", "COOKIE", "MY_CREDENTIALS", "npm_config__authToken",
                     "GH_PAT", "JWT", "SENTRY_DSN", "ACCESSKEY", "SSHKEY", "OTP", "PASSCODE", "APP_PASSCODES", "HMAC", "BEARER"] {
            XCTAssertEqual(ProcessSecret(name, "x"), .name, name)
        }
        for name in ["PATH", "PWD", "OLDPWD", "MONKEY", "KEYBOARD", "AUTHOR", "PASSENGER", "COMPASS", "LANG", "", "OPTIONS", "PATTERN", "NODE_OPTIONS", "SSH_AUTH_SOCK", "TERM_SESSION_ID", "XDG_SESSION_TYPE", "XDG_SESSION_ID", "SECURITYSESSIONID", "TOKENIZERS_PARALLELISM", "ssh_auth_sock"] { XCTAssertTrue(ProcessSecret(name, "x") == nil, name) }
        XCTAssertTrue(ProcessSecret("API_TOKEN", "") == nil, "an empty one hides nothing")
        for value in ["postgres://me:pw@db.example/x", "redis://:pw@db.example", "a b http://me:p:w@h", "x=http://a.example,amqp://me:pw@b", "https://me:p%40/w@h", "h://a:é@h"] {
            XCTAssertEqual(ProcessSecret("URL", value), .address, value)
        }
        // #3145: a token alone before the "@", from 20 characters on; a folder or a question before the "@" is none.
        let long = String(repeating: "a", count: 20)
        for value in ["https://\(long)@example.com/x", "see http://a.example https://\(long)@h", "https://\(String(repeating: "é", count: 20))@h"] {
            XCTAssertEqual(ProcessSecret("URL", value), .address, value)
        }
        for value in ["https://\(long.dropLast())@example.com", "https://\(String(repeating: "é", count: 19))@h", "git@host", "ssh://git@host", "https://name@host", "https://h/\(long)@1.2.3", "https://h?\(long)@x", "https://h#\(long)@x",
                      "https://a@\(long)@h", "\(long)@h", "http://\(long):@h", "https://\(long) @h"] { XCTAssertTrue(ProcessSecret("URL", value) == nil, value) }
        XCTAssertEqual(ProcessSecret("SSH_AUTH_SOCK", "https://me:pw@h"), .address, "the name excuses only itself")
        XCTAssertTrue(ProcessSecret.address.hint.contains("a password or a token"))
        XCTAssertTrue(ProcessEnvironmentOption.all(hasGroups: false).last?.hint.contains("a long token") == true)
        for value in ["https://example.com:443/a", "ssh://git@example.com/x", "http://me:@h", "me:pw@h", "http://h:80 me@h", "://", "@", "a:/b:c@d"] { XCTAssertTrue(ProcessSecret("URL", value) == nil, value) }
    }

    func testTextsGroupsAndColours() {
        let reading = ProcessEnvironmentReading([.init("LANG", "en"), .init("PATH", "/opt"), .init("PATH", "/usr"), .init("A\nB", "x\ty\u{1B}[1m"), .init("NONE", nil), .init("EMPTY", "")])
        let login = ["LANG": "en", "PATH": "/usr", "NONE": ""], rows = ProcessEnvironmentRows(reading, login: login, [.highlightLogin, .highlightProgram])
        XCTAssertEqual(rows.rows.map { $0.cells.map(\.text) }, [["LANG", "en", "Login"], ["PATH", "/opt", "This program"], ["PATH", "/usr", "Login"], ["A B", "x y [1m", "This program"],
                                                               ["NONE", "", "This program"], ["EMPTY", "", "This program"]])
        XCTAssertEqual(Set(rows.rows.map(\.id)).count, 6, "the same name twice is two rows")
        XCTAssertEqual(rows.rows.map(\.kind), [.system, .job, .system, .job, .job, .job])
        XCTAssertEqual(rows.rows.map(\.option), ["hideLogin", nil, "hideLogin", nil, nil, nil])
        XCTAssertEqual(rows.rows.map(\.spoken), ["LANG, en, Login", "PATH, /opt, This program", "PATH, /usr, Login", "A B, x y [1m, This program", "NONE, no value, This program", "EMPTY, empty, This program"])
        XCTAssertEqual(rows.state.status, "6 variables; 4 special to this program")
        let plain = ProcessEnvironmentRows(reading, login: nil, [.highlightLogin, .highlightProgram])
        XCTAssertTrue(plain.rows.allSatisfy { $0.kind == nil && $0.option == nil && $0.cells.last?.text == "" })
        XCTAssertEqual(plain.state.status, "6 variables", "nothing is said of groups")
        XCTAssertEqual([ProcessEnvironmentColumn.all(hasGroups: false).count, ProcessEnvironmentOption.all(hasGroups: false).count], [2, 1])
        XCTAssertEqual(ProcessEnvironmentOption.all(hasGroups: true).map(\.title), ["Hide Login Variables", "Highlight This Program's", "Highlight Login", "Hide Values That May Be Secret"])
        XCTAssertEqual(ProcessEnvironmentOption.all(hasGroups: true).map(\.isUsual), [false, false, false, true])
        let none = ProcessEnvironmentRows(ProcessEnvironmentReading(), login: login, []).state
        XCTAssertEqual([none.status, none.instead], ["", "macOS does not tell the environment of this program, or it has none."])
        XCTAssertEqual(ProcessEnvironmentRows(ProcessEnvironmentReading([.init("A_KEY", "x")], isCut: true), login: nil, [.hideSecrets]).state.status, "1 variable. 1 value is hidden. The answer broke off: there may be more.")
    }
}

@MainActor
final class ProcessEnvironmentPageTests: XCTestCase {
    private typealias Files = ProcessFilesPageTests
    struct Stage { let r: ProcessFilesPageTests.Rig, map = ProcessFilesPageTests.Answers(ProcessEnvironmentReading()) }

    static func stage(_ all: [ProcessVariable], login: [String: String]? = nil, _ page: ProcessPage = .environment) -> Stage {
        let s = Stage(r: Files.Rig())
        s.map.answer = .given(ProcessEnvironmentReading(all))
        s.r.page = page
        s.r.answers = { [map = s.map] in
            $0.environment = { _ in map.read() }
            $0.login = { login }
        }
        return s
    }
    private func stage(_ all: [ProcessVariable], login: [String: String]? = nil, _ page: ProcessPage = .environment) -> Stage {
        let s = Self.stage(all, login: login, page)
        addTeardownBlock { @MainActor in
            s.map.held = false
            s.r.done()
        }
        return s
    }
    private let path = ProcessVariable("PATH", "/usr/bin"), token = ProcessVariable("example_token", "made-up-1"), address = ProcessVariable("DB", "redis://me:made-up-2@db.example")
    private func names(_ list: PlainList) -> [String] { list.visible.map { $0.cells.first?.text ?? "" } }
    private func values(_ list: PlainList) -> [String] { list.visible.map { $0.cells.dropFirst().first?.text ?? "" } }
    private func cover(_ s: Stage, _ window: NSWindow, _ isCovered: Bool) {
        s.r.covered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }
    private func controller(_ window: NSWindow) async throws -> PlainListController {
        await Files.settle(window)
        return try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first?.delegate as? PlainListController)
    }
    private func press(_ title: String, _ menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.items.first { $0.title == title }, title)
        XCTAssertTrue(item.isEnabled, title)
        try XCTUnwrap(item as? ProcessMenuItem).press()
    }
    private func copied(_ title: String, _ menu: NSMenu) throws -> String? {
        Pasteboard.general.clearContents()
        try press(title, menu)
        return Pasteboard.general.string(forType: .string)
    }

    func testAHiddenValueIsNowhere() async throws {
        defer { Pasteboard.general.clearContents() }
        let s = stage([path, token, address]), (model, window) = try await Files.opened(s.r), list = model.environment, table = try await controller(window)
        XCTAssertEqual(names(list), ["DB", "example_token", "PATH"], "by name, without regard to case")
        XCTAssertEqual(values(list), ["Hidden", "Hidden", "/usr/bin"])
        XCTAssertEqual(model.live.environment.status, "3 variables. 2 values are hidden")
        XCTAssertFalse(String(reflecting: list.rows).contains("made-up"), "not in a tooltip, not in what is spoken, not in what the filter looks in")
        XCTAssertTrue(list.visible.prefix(2).allSatisfy { $0.spoken.hasSuffix(", value hidden") && $0.cells[1].isDim && $0.cells[1].hint?.contains("Show Value") == true })
        XCTAssertNotEqual(list.visible.first?.cells[1].hint, list.visible.dropFirst().first?.cells[1].hint, "each says why")
        for word in ["made-up", "made-up-1", "db.example"] {
            list.filter = word
            XCTAssertTrue(list.visible.isEmpty, word)
        }
        list.filter = "token"
        XCTAssertEqual(names(list), ["example_token"])
        list.filter = ""
        list.click("value")
        XCTAssertEqual(names(list).last.map { $0 != "PATH" }, true, "the order does not tell it")
        list.set(sort: nil)
        table.update()

        let menu = table.menu(row: 1, column: 1)
        XCTAssertEqual(menu.items.map(\.title), ["Show Value", "Copy Name", "Copy Value", "", "Copy", "Copy \"Value\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
        XCTAssertEqual(try copied("Copy", menu), "example_token\tHidden")
        XCTAssertEqual(try copied("Copy \"Value\"", menu), "Hidden")
        XCTAssertEqual(try copied("Copy All", menu), "Name\tValue\nDB\tHidden\nexample_token\tHidden\nPATH\t/usr/bin")
        XCTAssertEqual(try copied("Copy Name", menu), "example_token")
        XCTAssertEqual(try copied("Copy Value", menu), "made-up-1", "asked for by its name")
        XCTAssertEqual(table.menu(row: 2, column: 0).items.first?.title, "Copy Name", "nothing is hidden there")
        XCTAssertFalse(String(reflecting: s.r.kept).contains("made-up"), "only the order of the columns is stored")
    }

    /// #3145: clipboard histories, our own too, pass over what has this mark.
    func testACopiedSecretIsMarked() async throws {
        defer { Pasteboard.general.clearContents() }
        let s = stage([path, token, address]), (model, window) = try await Files.opened(s.r), list = model.environment, table = try await controller(window)
        func isMarked(_ title: String, _ row: Int, _ column: Int = 1) throws -> Bool {
            XCTAssertTrue(try copied(title, table.menu(row: row, column: column))?.isEmpty == false, title)
            XCTAssertEqual(Pasteboard.general.pasteboardItems?.count, 1)
            return ClipboardCapture.isConcealed(Set((Pasteboard.general.types ?? []).map(\.rawValue)))
        }
        XCTAssertTrue(try isMarked("Copy Value", 1), "hidden on the page")
        for title in ["Copy Name", "Copy", "Copy \"Value\"", "Copy All"] { XCTAssertFalse(try isMarked(title, 1), "\(title): the value is not in it") }
        for title in ["Copy Value", "Copy"] { XCTAssertFalse(try isMarked(title, 2), "\(title): no secret") }
        try press("Show Value", table.menu(row: 1, column: 0))
        await eventually("shown") { self.values(list) == ["Hidden", "made-up-1", "/usr/bin"] && model.environmentReader.isIdle }
        table.update()
        for title in ["Copy Value", "Copy", "Copy \"Value\"", "Copy All"] { XCTAssertTrue(try isMarked(title, 1), title) }
        XCTAssertFalse(try isMarked("Copy \"Name\"", 1, 0))
        XCTAssertFalse(try isMarked("Copy", 2), "another row")
        table.table.selectRowIndexes([1, 2], byExtendingSelection: false)
        table.table.onCopy?()
        XCTAssertTrue(ClipboardCapture.isConcealed(Set((Pasteboard.general.types ?? []).map(\.rawValue))), "Command-C, one of two")
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "example_token\tmade-up-1\nPATH\t/usr/bin")
        list.toggle("value")
        table.update()
        XCTAssertFalse(try isMarked("Copy All", 1, 0), "the values are not in it")
        list.toggle("value")
        list.turn("hideSecrets")
        await eventually("all are shown") { self.values(list).first == "redis://me:made-up-2@db.example" && model.environmentReader.isIdle }
        table.update()
        XCTAssertTrue(try isMarked("Copy", 0), "shown by the option")
    }

    func testShowValueIsForOneRowAndUntilThePageIsLeft() async throws {
        let s = stage([path, token, address]), (model, window) = try await Files.opened(s.r), list = model.environment, table = try await controller(window)
        try press("Show Value", table.menu(row: 1, column: 0))
        await eventually("shown") { self.values(list) == ["Hidden", "made-up-1", "/usr/bin"] && model.environmentReader.isIdle }
        XCTAssertEqual(model.live.environment.status, "3 variables. 1 value is hidden")
        list.filter = "made-up"
        XCTAssertEqual(names(list), ["example_token"], "now it is a text as any other")
        list.filter = ""
        model.environmentReader.refresh()
        await eventually("read again") { s.map.reads == 2 && model.environmentReader.isIdle }
        XCTAssertEqual(values(list), ["Hidden", "made-up-1", "/usr/bin"], "it stays")
        model.turn(to: .general)
        XCTAssertTrue(list.rows.isEmpty && model.environmentReader.shown.isEmpty, "at once")
        model.turn(to: .environment)
        XCTAssertTrue(list.visible.isEmpty)
        await eventually("back") { self.values(list) == ["Hidden", "Hidden", "/usr/bin"] && model.environmentReader.isIdle }

        // Left while the rows with the value are made.
        list.visible.first { $0.canOpen }.map { list.opening?.run($0) }
        model.turn(to: .general)
        model.turn(to: .environment)
        await eventually("back again") { s.map.reads == 4 && model.environmentReader.isIdle }
        XCTAssertEqual(values(list), ["Hidden", "Hidden", "/usr/bin"])

        list.turn("hideSecrets")
        await eventually("all") { self.values(list) == ["redis://me:made-up-2@db.example", "made-up-1", "/usr/bin"] && model.environmentReader.isIdle }
        XCTAssertEqual(s.map.reads, 4, "no option reads")
        XCTAssertEqual(s.r.kept["environment"]?.turned, ["hideSecrets"])
        XCTAssertFalse(String(reflecting: s.r.kept).contains("made-up"))
    }

    func testItReadsOnceAndWhenAsked() async throws {
        let s = stage([path], .general), (model, window) = try await Files.opened(s.r)
        await Files.next(s.r, model)
        XCTAssertEqual(s.map.reads, 0, "another page")
        XCTAssertEqual(model.live.environment.instead, "Reading the environment\u{2026}")
        model.turn(to: .environment)
        await eventually("at once") { model.live.environment.status == "1 variable" && model.environmentReader.isIdle }
        for _ in 0..<3 { await Files.next(s.r, model) }
        XCTAssertEqual(s.map.reads, 1, "not with each look at the program")
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15))
        XCTAssertTrue(window.performKeyEquivalent(with: key))
        await eventually("Command-R") { s.map.reads == 2 && model.environmentReader.isIdle }
        s.map.held = true
        model.environmentReader.refresh()
        XCTAssertTrue(model.live.isReadingEnvironment)
        await eventually("it reads") { s.map.reads == 3 }
        model.environmentReader.refresh()
        s.map.held = false
        await eventually("done") { !model.live.isReadingEnvironment && model.environmentReader.isIdle }
        XCTAssertEqual(s.map.reads, 3, "pressed again while it reads: the same reading")
        cover(s, window, true)
        cover(s, window, false)
        await eventually("seen again") { s.map.reads == 4 && model.environmentReader.isIdle }
        XCTAssertEqual(ProcessPage(stored: "environment"), .environment)
    }

    func testLeftCoveredClosedOrAnotherProgramDuringTheCall() async throws {
        for step in ["left", "covered", "closed", "another program"] {
            let s = stage([path, token])
            s.map.held = true
            XCTAssertTrue(s.r.windows.open(s.r.row) == nil)
            await eventually(step) { s.map.reads == 1 }
            let window = try XCTUnwrap(s.r.windows.window(s.r.row.id))
            weak var gone = s.r.windows.model(s.r.row.id)
            if step == "closed" {
                XCTAssertTrue(gone != nil)
                window.close()
                await eventually("no model is left, though the call has not come back") { gone == nil }
                s.map.held = false
                continue
            }
            let model = try XCTUnwrap(gone)
            switch step {
            case "left": model.turn(to: .general)
            case "covered": cover(s, window, true)
            default:
                s.r.fake.look = .there(other(s.r.row), parent: nil)
                s.r.fake.go()
                await eventually("seen") { model.state.row.path == "/opt/example/other" }
                s.map.answer = .given(ProcessEnvironmentReading([ProcessVariable("NEW", "1")]))
            }
            s.map.held = false
            await eventually("it came back") { model.environmentReader.isIdle && (step != "another program" || s.map.reads == 2) }
            if step == "another program" { XCTAssertEqual(names(model.environment), ["NEW"], "asked anew") } else { XCTAssertTrue(model.environment.rows.isEmpty, step) }
        }
    }
    private func other(_ row: ProcessRow) -> ProcessRow {
        ProcessRow(id: row.id, parentPID: 1, userID: row.userID, user: row.user, state: .running, nice: 0, name: "other", path: "/opt/example/other", numbers: nil, rates: nil, age: 100)
    }

    func testAnotherProgramInItsPlaceRefusedAndEnded() async throws {
        let s = stage([path, token]), (model, window) = try await Files.opened(s.r), list = model.environment
        list.visible.first { $0.canOpen }.map { list.opening?.run($0) }
        await eventually("shown") { self.values(list) == ["made-up-1", "/usr/bin"] && model.environmentReader.isIdle }
        s.map.held = true
        s.r.fake.look = .there(other(s.r.row), parent: nil)
        s.r.fake.go()
        await eventually("another program") { s.map.reads == 2 }
        XCTAssertTrue(list.rows.isEmpty && model.environmentReader.shown.isEmpty, "the first one's are gone")
        s.map.held = false
        await eventually("read") { self.values(list) == ["Hidden", "/usr/bin"] && model.environmentReader.isIdle }

        s.map.answer = .not(.belongsTo("root"))
        model.environmentReader.refresh()
        await eventually("refused") { model.live.environment.instead == "Not told: it belongs to root" }
        XCTAssertTrue(list.visible.isEmpty)
        s.map.answer = .given(ProcessEnvironmentReading([path, token]))
        model.environmentReader.refresh()
        await eventually("told") { list.visible.count == 2 && model.environmentReader.isIdle }

        s.r.fake.look = .ended
        await Files.next(s.r, model)
        XCTAssertTrue(model.ended != nil)
        XCTAssertEqual(values(list), ["Hidden", "/usr/bin"], "the last list stays")
        list.visible.first { $0.canOpen }.map { list.opening?.run($0) }
        await eventually("Show Value still works") { self.values(list) == ["made-up-1", "/usr/bin"] && model.environmentReader.isIdle }
        let reads = s.map.reads
        model.turn(to: .files)
        XCTAssertTrue(list.rows.isEmpty)
        model.turn(to: .environment)
        await eventually("the last list, and hidden") { self.values(list) == ["Hidden", "/usr/bin"] && model.live.environment.instead == nil }
        XCTAssertEqual(s.map.reads, reads)
        window.close()
        XCTAssertTrue(list.rows.isEmpty, "closed: nothing is kept")

        let late = stage([path], .general), (gone, _) = try await Files.opened(late.r)
        late.r.fake.look = .ended
        await Files.next(late.r, gone)
        gone.turn(to: .environment)
        XCTAssertEqual(gone.live.environment.instead, "Not known: it ended before this was read")
    }

    func testLoginVariablesCanBeHiddenAndLit() async throws {
        let s = stage([path, token, ProcessVariable("LANG", "en")], login: ["PATH": "/usr/bin", "LANG": "en"]), (model, window) = try await Files.opened(s.r), list = model.environment
        XCTAssertEqual(model.live.environment.status, "3 variables; 1 special to this program. 1 value is hidden")
        list.turn("highlightLogin")
        await eventually("lit") { list.visible.map(\.kind) == [nil, .system, .system] && model.environmentReader.isIdle }
        list.turn("hideLogin")
        await eventually("left out") { self.names(list) == ["example_token"] && model.environmentReader.isIdle }
        XCTAssertEqual([list.counts.unnamed, list.rows.count], [2, 3])
        XCTAssertTrue(PlainListView.options(list).items.allSatisfy { $0.toolTip?.isEmpty == false })
        let table = try await controller(window)
        XCTAssertEqual(table.columnMenu().items.map(\.title), ["Name", "Value", "Group", "", "Column Sets", "Usual Columns"])
        XCTAssertEqual(table.columnMenu().items.prefix(3).map(\.state), [.on, .on, .off])
        XCTAssertTrue(list.columns.allSatisfy { !$0.hint.isEmpty })

        let unknown = stage([path]), (plain, _) = try await Files.opened(unknown.r)
        XCTAssertEqual(PlainListView.options(plain.environment).items.map(\.title), ["Hide Values That May Be Secret"])
        XCTAssertEqual(plain.environment.columns.map(\.title), ["Name", "Value"])
    }

    func testAVeryLongValue() async throws {
        defer { Pasteboard.general.clearContents() }
        let long = String(repeating: "abcdefg ", count: 25_000) + "needle"
        let s = stage([ProcessVariable("LONG", long), path]), (model, window) = try await Files.opened(s.r), list = model.environment
        let cell = try XCTUnwrap(list.visible.first?.cells.dropFirst().first)
        XCTAssertEqual([cell.text.count, cell.hint?.count, list.visible.first.map { $0.spoken.count < 300 ? 1 : 0 }], [1_001, 2_001, 1])
        let start = ContinuousClock.now
        list.filter = "needle"
        let table = try await controller(window)
        list.click("value")
        table.update()
        print("LONG VALUE filter, sort and draw on the main thread, with 30 ms of waiting: \(ContinuousClock.now - start)")
        XCTAssertEqual(names(list), ["LONG"], "the filter looks in all of it")
        let menu = table.menu(row: 0, column: 1)
        XCTAssertEqual(try copied("Copy", menu)?.count, long.count + 5)
        XCTAssertEqual(try copied("Copy Value", menu)?.count, long.count)
    }

    /// Eleven tabs, and nine as before the last two: less space inside each, and past that they scroll. No word is ever cut.
    func testTheTabsFitOrScrollAtEachSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let all = ProcessPage.allCases.map(\.title), nine = all.filter { $0 != "What It May Do" && $0 != "Services" }
        XCTAssertEqual([nine.count, all.count], [9, 11])
        for size in [0.85, 1, 1.45] as [CGFloat] {
            ThemeRuntime.scale = size
            let least = ProcessDetailWindows.contentMinSize(scale: size).width
            for titles in [nine, all] {
                func wide(_ space: CGFloat) -> CGFloat { NSHostingView(rootView: ProcessTabs(titles: titles, chosen: 0) { _ in }.tabs(space)).fittingSize.width }
                let needed = ProcessTabs.spaces.map(wide)
                print("TABS \(titles.count) at \(size): \(needed) of \(least)")
                // The measure rounds each word up to a whole point, a window with two pixels per point does not: it can need less by up to one per tab.
                for width in [least, (needed.last ?? 0) + 1, (needed.last ?? 0) - CGFloat(titles.count + 1), (needed.first ?? 0) + 1] {
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 60), styleMask: [.borderless], backing: .buffered, defer: true)
                    window.isReleasedWhenClosed = false
                    for chosen in [0, titles.count - 1, 4] {
                        window.contentView = NSHostingView(rootView: ProcessTabs(titles: titles, chosen: chosen) { _ in }.frame(width: width).environment(\._accessibilityReduceMotion, true))
                        await Files.settle(window)
                        let scrolls = Files.views(NSScrollView.self, in: window.contentView), what = "\(titles.count) at \(size), \(width) wide, \(chosen) open"
                        XCTAssertEqual(scrolls.isEmpty, (needed.last ?? 0) <= width, what)
                        guard let scroll = scrolls.first else { continue }
                        let seen = scroll.documentVisibleRect, all = scroll.documentView?.frame.width ?? 0
                        XCTAssertEqual(scroll.frame.height, scroll.contentView.frame.height, accuracy: 0.5, "no scroll bar over the words: \(what)")
                        if chosen == 0 { XCTAssertLessThan(seen.minX, 1, what) }
                        if chosen == titles.count - 1 { XCTAssertGreaterThan(seen.maxX, all - 1, what) }
                    }
                    window.close()
                }
                if titles.count == 9 { XCTAssertLessThanOrEqual(needed.last ?? .infinity, least, "all nine at \(size)") }
            }
        }
    }

    func testAllFitsAtEachSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(0.85, true), (1, false), (1.45, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            let s = stage((0..<80).map { ProcessVariable("EXAMPLE_VARIABLE_\($0)", String(repeating: "/opt/example/bin:", count: 9)) }), (model, window) = try await Files.opened(s.r)
            window.contentView = NSHostingView(rootView: ProcessDetailView(model: model).environment(\._accessibilityReduceMotion, still))
            window.setContentSize(ProcessDetailWindows.contentMinSize(scale: size))
            await Files.settle(window)
            let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
            XCTAssertEqual(table.numberOfRows, 80)
            XCTAssertEqual(table.tableColumns.map(\.headerCell.stringValue), ["Name \u{2191}", "Value"])
            XCTAssertEqual(table.tableColumns.map(\.width).reduce(0, +), clip.bounds.width, accuracy: 1, "no horizontal scroller at \(size)")
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: 79, makeIfNecessary: true) as? PlainListCellView)
            cell.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width, cell.label.frame.width + 1, "a usual name at \(size)")
            s.r.done()
        }
    }
}

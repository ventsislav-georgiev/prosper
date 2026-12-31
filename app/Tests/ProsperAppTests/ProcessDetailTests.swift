import AppKit
import Security
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3122: the reader for one program. Made-up records and bytes; one row reads the test program itself.
final class ProcessDetailReaderTests: XCTestCase {
    /// As KERN_PROCARGS2 gives it: the count, the path, zeros up to a multiple of 8, the arguments, the environment.
    private func bytes(_ count: Int32, path: String, _ rest: String) -> [UInt8] {
        var path = Array(path.utf8) + [0]
        while path.count % 8 != 0 { path.append(0) }
        return withUnsafeBytes(of: count) { Array($0) } + path + Array(rest.utf8)
    }
    private func parse(_ bytes: [UInt8]) -> ProcessArguments? { bytes.withUnsafeBytes { ProcessArguments.parse($0) } }

    func testArgumentsFromBytes() {
        for path in ["/a", "/bin/ab", "/bin/abc", "/bin/abcdefgh"] {
            XCTAssertEqual(parse(bytes(3, path: path, "tool\0--name\0a b\0SECRET=1\0")), ProcessArguments(["tool", "--name", "a b"]), path)
            XCTAssertEqual(parse(bytes(2, path: path, "\0five\0SECRET=1\0")), ProcessArguments(["", "five"]), "the first is empty: \(path)")
        }
        XCTAssertEqual(parse(bytes(3, path: "/a", "tool\0\0\0SECRET=1\0")), ProcessArguments(["tool", "", ""]))
        XCTAssertEqual(parse(bytes(2, path: "/a", "tool\0one\ntwo\0")), ProcessArguments(["tool", "one\ntwo"]))
        XCTAssertEqual(parse(bytes(2, path: "/a", "tool\0cut he")), ProcessArguments(["tool", "cut he"], isCut: true))
        XCTAssertEqual(parse(bytes(3, path: "/a", "tool\0")), ProcessArguments(["tool"], isCut: true))
        XCTAssertEqual(parse(bytes(0, path: "/a", "SECRET=1\0")), ProcessArguments([]), "none, and no variable in their place")
        XCTAssertTrue(parse([]) == nil && parse([1, 0, 0, 0]) == nil)
        XCTAssertTrue(parse([1, 0, 0, 0, 47, 97]) == nil, "cut in the path")
        XCTAssertTrue(parse(bytes(-1, path: "/a", "tool\0")) == nil)
    }

    private func record(_ pid: Int32, parent: Int32 = 1, start: Int = 10, user: UInt32 = geteuid(), state: ProcessState = .running) -> ProcessRecord {
        ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: user, state: state,
                      nice: 0, shortName: "p\(pid)")
    }
    private func fixed(_ records: [ProcessRecord]) -> ProcessDetailSource.Record {
        { pid in records.first { $0.id.pid == pid }.map { .success($0) } ?? .failure(POSIXError(.ESRCH)) }
    }
    private let none = ProcessSource(now: { 0 }, list: { nil }, usage: { _ in nil }, path: { _ in nil }, userName: { _ in "example" })

    func testOnlyTheSameStartIsTheSameProgram() {
        let id = record(7).id
        func look(_ records: [ProcessRecord]) -> ProcessLook { ProcessDetailSource.look(id, record: fixed(records), source: none) }
        guard case .there(let row, let parent) = look([record(7), record(1, parent: 0, start: 5)]) else { return XCTFail("it is there") }
        XCTAssertEqual(row.id, id)
        XCTAssertEqual(parent?.id.pid, 1)
        XCTAssertEqual(look([]), .ended)
        XCTAssertEqual(look([record(7, start: 11)]), .ended, "its number is another program's")
        XCTAssertEqual(look([record(7, state: .zombie)]), .ended)
        guard case .there(_, let younger) = look([record(7), record(1, start: 20)]) else { return XCTFail("it is there") }
        XCTAssertTrue(younger == nil, "the parent's number is another program's")
        XCTAssertEqual(ProcessDetailSource.look(id, record: { _ in .failure(POSIXError(.EPERM)) }, source: none), .failed)
    }

    func testAnAnswerCountsOnlyWhileTheProgramIsTheSame() {
        let id = record(7).id
        func ask(_ now: ProcessRecord?, _ value: String?) -> ProcessDetailAnswer<String> {
            ProcessDetailSource.ask(id, fixed([now].compactMap { $0 })) { value }
        }
        XCTAssertEqual(ask(record(7), "mine"), .given("mine"))
        XCTAssertEqual(ask(record(7, start: 11), "another's"), .not(.ended))
        XCTAssertEqual(ask(nil, "another's"), .not(.ended))
        XCTAssertEqual(ask(record(7), nil), .not(.refused))
        XCTAssertEqual(ask(record(7, user: 0), nil), .not(.belongsTo("root")))
        XCTAssertEqual(ask(record(7, user: 3_999_999_999), nil), .not(.belongsTo("user 3999999999")))
    }

    func testTheSignatureInWords() throws {
        func judge(_ check: OSStatus, adHoc: Bool = false, _ rules: Set<String> = []) -> ProcessSignature {
            ProcessSignature.judge(check, isAdHoc: adHoc, name: "Example", team: "ABCDE12345") { rule in rules.contains { rule == $0 } }
        }
        let store = "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists"
        XCTAssertEqual(judge(errSecSuccess, ["anchor apple", "anchor apple generic"]), .apple)
        XCTAssertEqual(judge(errSecSuccess, [store, "anchor apple generic"]), .appStore(team: "ABCDE12345"))
        XCTAssertEqual(judge(errSecSuccess, ["anchor apple generic"]), .developer(name: "Example", team: "ABCDE12345"))
        XCTAssertEqual(judge(errSecSuccess), .other(name: "Example"))
        XCTAssertEqual(judge(errSecSuccess, adHoc: true), .adHoc)
        XCTAssertEqual(judge(errSecCSUnsigned), .notSigned)
        guard case .notValid(let why) = judge(errSecCSSignatureFailed, adHoc: true, ["anchor apple"]) else { return XCTFail("changed") }
        XCTAssertFalse(why.isEmpty)
        guard case .notRead = judge(errSecCSStaticCodeNotFound) else { return XCTFail("no file") }
        let file = tempDir("detail-signature").appendingPathComponent("plain")
        try Data("text".utf8).write(to: file)
        XCTAssertEqual(ProcessSignature.read(file.path), .notSigned)
        guard case .notRead = ProcessSignature.read(file.path + "-gone") else { return XCTFail("a file that is gone") }
    }

    /// Arguments and folder of this test program, and of no other.
    func testTheTestProgramItself() throws {
        let live = ProcessDetailSource.live { _, _ in nil }
        let id = try ProcessDetailSource.record(getpid()).get().id
        guard case .there(let row, _) = live.look(id) else { return XCTFail("it runs") }
        XCTAssertEqual(row.id, id)
        XCTAssertTrue(live.arguments(id) == .given(ProcessArguments(CommandLine.arguments)))
        XCTAssertEqual(live.folder(id).value.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path)
        XCTAssertTrue(live.facts(id) != nil)
        let other = ProcessIdentity(pid: id.pid, startSeconds: id.startSeconds - 1, startMicroseconds: 0)
        XCTAssertEqual(live.look(other), .ended)
        XCTAssertTrue(live.arguments(other) == .not(.ended))
        XCTAssertTrue(live.facts(other) == nil)
        XCTAssertEqual(ProcessDetailSource.record(.max).code, .ESRCH)
    }
}

private extension Result where Failure == POSIXError {
    var code: POSIXErrorCode? { if case .failure(let error) = self { error.code } else { nil } }
}

/// One made-up program's answers, and how often each was asked for.
final class DetailFake: @unchecked Sendable {
    private let lock = NSLock()
    private var _look = ProcessLook.failed, _held = false, _calls: [String] = [], _arguments = ProcessDetailAnswer<ProcessArguments>.given(ProcessArguments(["tool", "--password", "hunter2"]))
    private var _folder = ProcessDetailAnswer<String>.given("/Users/example"), _waits = 0, _going = 0
    var look: ProcessLook { get { lock.withLock { _look } } set { lock.withLock { _look = newValue } } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var arguments: ProcessDetailAnswer<ProcessArguments> { get { lock.withLock { _arguments } } set { lock.withLock { _arguments = newValue } } }
    var folder: ProcessDetailAnswer<String> { get { lock.withLock { _folder } } set { lock.withLock { _folder = newValue } } }
    var waits: Int { lock.withLock { _waits } }
    func go() { lock.withLock { _going += 1 } }
    func count(_ call: String) -> Int { lock.withLock { _calls.filter { $0 == call }.count } }

    private func called(_ call: String) {
        lock.withLock { _calls.append(call) }
        while held { usleep(1_000) }
    }
    func wait() async throws {
        lock.withLock { _waits += 1 }
        while !lock.withLock({ if _going > 0 { _going -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
    }

    static let facts = ProcessDetailFacts(signing: .given(ProcessSigning(flags: 0x2001_0001, team: "ABCDE12345")), isSandboxed: .given(false),
                                          responsible: .given(ProcessResponsible(pid: 7, name: "tool")))
    static let bundle: ProcessBundle = {
        var bundle = ProcessBundle()
        (bundle.name, bundle.version, bundle.identifier) = ("Example Tool", "1.2.3", "com.example.tool")
        return bundle
    }()
    var source: ProcessDetailSource {
        ProcessDetailSource(look: { id in
                                self.called("look")
                                if case .there(let row, _) = self.look, row.id != id { return .failed }
                                return self.look
                            }, facts: { _ in self.called("facts"); return Self.facts },
                            folder: { _ in self.called("folder"); return self.folder },
                            arguments: { _ in self.called("arguments"); return self.arguments },
                            signature: { _ in self.called("signature"); return .developer(name: "Developer ID Application: Example Inc (ABCDE12345)", team: "ABCDE12345") },
                            bundle: { _ in self.called("bundle"); return Self.bundle })
    }
}

/// #3122: the windows of single programs. None is shown, no saved frame is touched, no real process is read.
@MainActor
final class ProcessDetailWindowTests: XCTestCase {

    private let tool = fakeProcess(7, parent: 1, name: "tool", path: "/opt/example/tool"), launcher = fakeProcess(1, name: "launcher", path: "/opt/example/launcher")

    @MainActor private final class Rig {
        let main = ProcessInspectorWindow(), feed: ProcessFeed, fake = DetailFake()
        var windows: ProcessDetailWindows { main.details }
        var presented: [NSWindow] = [], kept = 0, covered = false, clock = Date(timeIntervalSince1970: 190)
        init(_ rows: [ProcessRow]) {
            feed = ProcessFeed(rows)
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            main.makeModel = { [unowned self] in feed.model() }
            windows.present = { [unowned self] in presented.append($0) }
            windows.rememberFrame = { _, _ in }
            windows.keepFrame = { [unowned self] _ in kept += 1 }
            windows.isCovered = { [unowned self] _ in covered }
            windows.makeModel = { [unowned self] row, reading in
                let fake = fake
                return ProcessDetailModel(row: row, reading: reading, source: fake.source, icon: { _, _ in nil },
                                          signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { _ in nil }, list: { nil }),
                                          isFed: { [weak self] in self?.windows.isFed() ?? false }, now: { [weak self] in self?.clock ?? .distantPast },
                                          pause: { _ in try await fake.wait() }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
            }
            main.extLive = true
        }
        func done() { main.extLive = false }
    }

    private func rig(_ rows: [ProcessRow]? = nil) -> Rig {
        let r = Rig(rows ?? [launcher, tool])
        r.fake.look = .there(tool, parent: launcher)
        addTeardownBlock { @MainActor in r.fake.held = false; r.done() }
        return r
    }
    /// The window of `tool` alone, without the main one.
    private func opened(_ r: Rig) throws -> (ProcessDetailModel, NSWindow) {
        XCTAssertTrue(r.windows.open(tool, [launcher, tool]) == nil)
        return (try XCTUnwrap(r.windows.model(tool.id)), try XCTUnwrap(r.windows.window(tool.id)))
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func field(_ title: String, in window: NSWindow) -> ProcessValueField? {
        window.contentView?.layoutSubtreeIfNeeded()
        return views(ProcessValueField.self, in: window.contentView).first { $0.accessibilityLabel() == title }
    }
    private func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], held: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code))
    }

    // MARK: opening

    func testDoubleClickReturnAndTheMenuOpenTheProgramsWindow() async throws {
        let other = fakeProcess(8, parent: 1, name: "other"), r = rig([launcher, tool, other])
        r.main.show()
        await eventually("first") { r.feed.waits.count == 1 }
        r.main.window?.contentView?.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(views(ProcessNSTableView.self, in: r.main.window?.contentView).first)
        let controller = try XCTUnwrap(table.delegate as? ProcessTableController)
        func place(_ row: ProcessRow) throws -> Int { try XCTUnwrap(controller.shown.firstIndex { $0.id == row.id }) }

        let action = try XCTUnwrap(table.doubleAction)
        XCTAssertTrue(table.target === controller && controller.responds(to: action))
        controller.perform(action)
        XCTAssertEqual(r.windows.count, 0, "the header, or no row")
        table.selectRowIndexes([try place(other)], byExtendingSelection: false)
        controller.open(at: try place(tool))
        XCTAssertTrue(r.windows.window(tool.id) != nil && r.windows.count == 1, "a row that is not selected")
        let first = r.windows.window(tool.id)
        XCTAssertEqual(first?.title, "tool (7)")

        table.keyDown(with: try key(36, "\r", held: true))
        XCTAssertEqual(r.windows.count, 1, "held since before")
        table.keyDown(with: try key(36, "\r"))
        XCTAssertTrue(r.windows.window(other.id) != nil && r.windows.count == 2, "the selected one")

        let menu = try XCTUnwrap(controller.menu(at: try place(tool)))
        XCTAssertEqual(menu.items.first?.title, "Properties\u{2026}")
        (menu.items.first as? ProcessMenuItem)?.press()
        XCTAssertEqual(r.windows.count, 2, "it is open already")
        XCTAssertTrue(r.presented.count == 3 && r.presented.last === first, "and comes to the front")

        table.selectRowIndexes([try place(launcher), try place(tool)], byExtendingSelection: false)
        XCTAssertEqual(controller.menu(at: try place(tool))?.items.first?.isEnabled, false, "two are selected")
        table.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(r.windows.count, 2)
        controller.open(at: try place(launcher))
        XCTAssertEqual(r.windows.count, 3, "a double click is about its own row")
        XCTAssertEqual(r.main.model?.actions.notes, [])
    }

    func testTwentyAreEnoughAndItSaysSo() async throws {
        let rows = (1...21).map { fakeProcess($0, name: "p\($0)") }, r = rig(rows)
        r.main.show()
        await eventually("first") { r.feed.waits.count == 1 }
        let actions = try XCTUnwrap(r.main.model?.actions)
        rows.forEach(actions.open)
        XCTAssertEqual(r.windows.count, 20)
        XCTAssertEqual(actions.notes.map(\.text), [ProcessDetailWindows.full])
        rows.last.map(actions.open)
        XCTAssertEqual(r.presented.count, 20)
    }

    func testTheExtensionGoesOffWithThreeOpen() async throws {
        let r = rig()
        for row in [tool, launcher, fakeProcess(8)] { XCTAssertTrue(r.windows.open(row) == nil) }
        weak var model = r.windows.model(tool.id)
        await eventually("they wait") { r.fake.waits == 3 }
        r.main.extLive = false
        XCTAssertEqual(r.windows.count, 0)
        XCTAssertEqual(r.kept, 3)
        XCTAssertEqual(r.windows.open(tool), "The Process Inspector is off.")
        await eventually("no model is left") { model == nil }
        let asked = r.fake.count("look")
        r.fake.go()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(r.fake.count("look"), asked)
    }

    // MARK: life cycle

    func testClosedDuringAReading() async throws {
        let r = rig()
        r.fake.held = true
        let (_, window) = try opened(r)
        weak var model = r.windows.model(tool.id)
        await eventually("reading") { r.fake.count("look") == 1 }
        window.close()
        XCTAssertEqual(r.windows.count, 0)
        r.fake.held = false
        await eventually("no model is left") { model == nil }
        XCTAssertEqual(r.fake.waits, 0)
        XCTAssertTrue(r.windows.open(tool) == nil && r.windows.count == 1, "it opens again")
    }

    func testItEndsBeforeTheFirstReadingAndItsNumberIsAnothers() async throws {
        let r = rig()
        r.fake.look = .ended
        let (model, window) = try opened(r)
        await eventually("ended") { model.ended != nil }
        await eventually("the file is still read") { model.general.version == "1.2.3" }
        XCTAssertTrue(window.title.hasPrefix("tool (7), Ended "), window.title)
        XCTAssertEqual(model.general.path, "/opt/example/tool")
        XCTAssertFalse(model.general.canOpenParent || model.general.canReveal || model.general.canAskArguments)
        XCTAssertEqual(model.menu().items.map(\.title), ["End (it has ended)", "Force End (it has ended)", "Why Is It Stuck\u{2026}"])
        XCTAssertTrue(model.menu().items.allSatisfy { !$0.isEnabled })
        XCTAssertFalse(model.actions.selection.canEnd)
        XCTAssertEqual(r.fake.waits, 0, "nothing more is read")
        model.take([fakeProcess(7, start: 99, name: "stranger", path: "/opt/example/stranger")])
        model.showArguments()
        XCTAssertEqual(model.arguments, .hidden)
        XCTAssertEqual(model.general.name, "Example Tool")
        XCTAssertEqual(r.windows.count, 1, "the window stays")
    }

    func testAnotherProgramWithItsNumberInTheMainWindowsReading() async throws {
        let r = rig()
        r.main.show()
        await eventually("first") { r.feed.waits.count == 1 }
        r.main.model?.actions.open(tool)
        let model = try XCTUnwrap(r.windows.model(tool.id))
        await eventually("filled") { r.fake.waits == 1 && model.general.version == "1.2.3" }
        let before = model.general
        r.feed.rows = [launcher, fakeProcess(7, start: 99, name: "stranger", path: "/opt/example/stranger", user: "stranger")]
        r.feed.go()
        await eventually("ended") { model.ended != nil }
        XCTAssertEqual([model.general.name, model.general.path, model.general.user], [before.name, before.path, before.user])
        XCTAssertEqual(r.fake.count("look"), 0, "the main window read for it")
    }

    func testAReaderThatFailsSaysNothingAndTriesAgain() async throws {
        let r = rig()
        r.fake.look = .failed
        let (model, _) = try opened(r)
        await eventually("first") { r.fake.waits == 1 }
        XCTAssertTrue(model.ended == nil)
        XCTAssertEqual(model.general.path, "/opt/example/tool")
        r.fake.look = .ended
        r.fake.go()
        await eventually("ended") { model.ended != nil }
    }

    func testWhoReads() async throws {
        let r = rig()
        r.main.show()
        await eventually("first") { r.feed.waits.count == 1 }
        r.main.model?.actions.open(tool)
        let model = try XCTUnwrap(r.windows.model(tool.id)), window = try XCTUnwrap(r.windows.window(tool.id))
        await eventually("one round") { r.fake.waits == 1 && r.fake.count("folder") == 1 }
        XCTAssertEqual(r.fake.count("look"), 0, "the main window reads")
        r.main.model?.togglePause()
        r.fake.go()
        await eventually("paused: it reads itself") { r.fake.waits == 2 && r.fake.count("look") == 1 }
        r.main.model?.togglePause()
        r.main.model?.isCovered = true
        r.fake.go()
        await eventually("covered, it reads seldom: too") { r.fake.waits == 3 && r.fake.count("look") == 2 }
        r.main.window?.close()
        r.fake.go()
        await eventually("closed: too") { r.fake.waits == 4 && r.fake.count("look") == 3 }

        r.covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(model.isCovered)
        r.fake.go()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(r.fake.count("look"), 3, "covered: nothing")
        model.take([launcher])
        XCTAssertTrue(model.ended == nil, "nor is a reading of the main window looked at")
        r.covered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        await eventually("seen again: at once") { r.fake.count("look") >= 4 }
    }

    // MARK: arguments

    func testArgumentsAreReadOnlyWhenAskedForAndGoWithTheWindow() async throws {
        let r = rig(), (model, window) = try opened(r)
        await eventually("filled") { r.fake.waits == 1 && model.general.version == "1.2.3" }
        XCTAssertEqual(r.fake.count("arguments"), 0)
        XCTAssertEqual(field("Arguments", in: window)?.stringValue, "Not shown: they can hold passwords")
        model.showArguments()
        await eventually("shown") { model.arguments == .shown(["tool", "--password", "hunter2"], isCut: false) }
        model.hideArguments()
        XCTAssertEqual(model.arguments, .hidden)
        // #3233: a title over all of them: the variables that follow are not shown. As the helper tells it.
        r.fake.arguments = .given(ProcessArguments(["tool: worker 3 of 8", "x", "TOKEN=hunter2", "HOME=/"]))
        model.showArguments()
        await eventually("cut") { model.arguments == .shown(["tool: worker 3 of 8", "x"], isCut: true) }
        r.fake.arguments = .not(.belongsTo("root"))
        model.showArguments()
        await eventually("refused") { model.arguments == .not("Not told: it belongs to root") }
        r.fake.arguments = .given(ProcessArguments(["late"]))
        r.fake.held = true
        model.showArguments()
        await eventually("asked") { r.fake.count("arguments") == 4 }
        window.close()
        r.fake.held = false
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(model.arguments, .hidden, "one that comes after the close is dropped")
    }

    func testAnotherProgramInTheSameProcessHidesTheArguments() async throws {
        let r = rig(), (model, window) = try opened(r)
        await eventually("filled") { r.fake.waits == 1 && r.fake.count("bundle") == 1 }
        model.showArguments()
        await eventually("shown") { model.arguments != .hidden && model.arguments != .late }
        r.fake.look = .there(fakeProcess(7, parent: 1, name: "next", path: "/opt/example/next"), parent: launcher)
        r.fake.go()
        await eventually("asked again") { r.fake.count("bundle") == 2 }
        XCTAssertEqual(model.arguments, .hidden)
        XCTAssertEqual(window.title, "next (7)")
    }

    func testTheShownArgumentsAreNotCutUpToEightLines() async throws {
        let r = rig(), (model, window) = try opened(r), long = "/opt/example/" + String(repeating: "a folder/", count: 20)
        for (list, isWhole) in [([long, "x"], true), (["x"], true), ([long, long, long, long, long], false)] {
            r.fake.arguments = .given(ProcessArguments(list))
            model.showArguments()
            await eventually("shown") { if case .shown = model.arguments { true } else { false } }
            for _ in 0..<5 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            let view = try XCTUnwrap(views(NSTextView.self, in: window.contentView).first { $0.string == list.joined(separator: "\n") })
            let scroll = try XCTUnwrap(view.enclosingScrollView), layout = try XCTUnwrap(view.layoutManager), box = try XCTUnwrap(view.textContainer)
            layout.ensureLayout(for: box)
            let high = layout.usedRect(for: box).height + 2 * view.textContainerInset.height
            XCTAssertEqual(high <= scroll.contentSize.height + 0.5, isWhole, "\(high) in \(scroll.contentSize.height)")
            XCTAssertLessThan(scroll.contentSize.height, high + sz(14), "no empty line either")
            model.hideArguments()
        }
    }

    func testArgumentsAsLines() {
        XCTAssertEqual(["", "a b", "one\ntwo\t", "x\u{202E}y"].map(ProcessGeneralContent.line), ["\"\"", "a b", "one\\ntwo\\t", "x\\u{202E}y"])
        XCTAssertEqual(ProcessGeneralPage.text(.shown([], isCut: false)), "None")
        XCTAssertEqual(ProcessGeneralPage.text(.shown(["a"], isCut: true)), "1 argument, cut short")
    }

    // MARK: texts

    func testEachFieldSaysWhy() {
        var state = ProcessDetailState(row: fakeProcess(7, parent: 3, start: 36_067, name: "tool\nx", path: nil))
        let zone = TimeZone(identifier: "UTC") ?? .current, locale = Locale(identifier: "en_GB")
        func now(_ seconds: Double = 180) -> ProcessGeneralContent {
            ProcessGeneralContent(state, now: Date(timeIntervalSince1970: 36_067 + seconds), locale: locale, zone: zone)
        }
        XCTAssertEqual([now().version, now().sandboxed, now().folder, now().parent], Array(repeating: "Reading\u{2026}", count: 4))
        XCTAssertEqual(now().path, "macOS does not tell its file")
        XCTAssertEqual(now().name, "tool x")
        XCTAssertEqual(now().started, "3 minutes ago (10:01:07 01/01/1970)")
        XCTAssertEqual([now(0.5).started, now(1).started, now(3_700).started, now(-5).started],
                       ["Just now", "1 second ago", "1 hour ago"].map { $0 + " (10:01:07 01/01/1970)" } + ["10:01:07 01/01/1970"])
        state.isParentKnown = true
        XCTAssertEqual(now().parent, "No longer there (3)")
        XCTAssertFalse(now().canOpenParent)
        state.parent = fakeProcess(3, name: "shell")
        XCTAssertEqual(now().parent, "shell (3)")
        XCTAssertTrue(now().canOpenParent)
        state.folder = .not(.belongsTo("root"))
        state.bundle = .not(.refused)
        state.facts = .not(.ended)
        XCTAssertEqual([now().folder, now().version, now().hardened],
                       ["Not told: it belongs to root", "Not told: macOS refuses", "Not known: it ended before this was read"])
        state.facts = .given(ProcessDetailFacts(signing: .missing, isSandboxed: .given(true), responsible: .given(ProcessResponsible(pid: 7, name: nil))))
        XCTAssertEqual([now().hardened, now().sandboxed, now().responsible], ["This macOS does not tell", "Yes", "Itself"])
        for (problem, text) in [(ProcessBundle.Problem.noBundle, "None: it is in no bundle"), (.guarded, "Not read: macOS guards its folder"),
                                (.unreadable, "Its bundle cannot be read")] {
            state.bundle = .given(ProcessBundle(problem: problem))
            XCTAssertEqual(now().version, text)
        }
        state.bundle = .given(ProcessBundle(name: "Example"))
        XCTAssertEqual([now().name, now().bundleID], ["Example", "Its bundle does not say"])
        state.row.architecture = .rosetta
        XCTAssertEqual(now().kind, "Intel, under Rosetta")
        let signatures: [(ProcessSignature, String)] = [
            (.apple, "Apple"), (.appStore(team: "T1"), "Mac App Store, team T1"),
            (.developer(name: "Developer ID Application: Example Inc (T1)", team: "T1"), "Developer: Example Inc (T1)"),
            (.developer(name: "Apple Development: Jane (X)", team: "T1"), "Developer: Apple Development: Jane (X), team T1"),
            (.other(name: "Mine"), "Signed, but not with a certificate from Apple: Mine"),
            (.adHoc, "Ad hoc: signed, but by nobody in particular"), (.notSigned, "Not signed"),
            (.notValid("changed"), "Not valid: changed"), (.notRead("gone"), "Not known: gone"),
        ]
        for (signature, text) in signatures { XCTAssertEqual(ProcessGeneralContent.text(signature), text) }
    }

    func testAGuardedFolderIsNotTouched() async throws {
        let r = rig(), row = fakeProcess(9, path: "/Users/example/Downloads/tool")
        r.fake.look = .there(row, parent: nil)
        XCTAssertTrue(r.windows.open(row) == nil)
        await eventually("filled") { r.fake.count("bundle") == 1 && r.fake.waits == 1 }
        XCTAssertEqual(r.fake.count("signature"), 0)
        XCTAssertEqual(r.windows.model(row.id)?.general.signature, "Not known: macOS guards this file's folder")
    }

    // MARK: the window

    func testARefreshNeverTakesASelectionAway() async throws {
        let r = rig(), (model, window) = try opened(r)
        await eventually("filled") { r.fake.waits == 1 && model.general.version == "1.2.3" }
        let started = try XCTUnwrap(field("Started", in: window)), before = started.stringValue
        XCTAssertTrue(before.hasPrefix("3 minutes ago"), before)
        XCTAssertTrue(window.makeFirstResponder(started))
        await eventually("the keyboard selects it") { (window.firstResponder as? NSTextView)?.selectedRange().length == before.utf16.count }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.selectedRange = NSRange(location: 2, length: 7)
        r.clock = Date(timeIntervalSince1970: 400)
        r.fake.go()
        await eventually("refreshed") { model.general.started.hasPrefix("6 minutes ago") && r.fake.waits == 2 }
        for _ in 0..<5 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 7))
        XCTAssertEqual(editor.string, before)
        window.makeFirstResponder(nil)
        await eventually("the new text comes after it") { started.stringValue.hasPrefix("6 minutes ago") }
    }

    /// macOS gives the keyboard to the first value when it shows a new window; `present` stands in for that here.
    func testNothingIsSelectedInANewWindowSoTheNameComes() async throws {
        let r = rig()
        r.fake.held = true
        r.windows.present = { [unowned self] window in
            XCTAssertTrue(window.makeFirstResponder(field("Name", in: window)))
        }
        let (model, window) = try opened(r)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(window.firstResponder === window)
        r.fake.held = false
        await eventually("read") { model.general.name == "Example Tool" }
        await eventually("on screen") { self.field("Name", in: window)?.stringValue == "Example Tool" }
    }

    func testEscapeAndCommandWClose() async throws {
        let r = rig()
        for (event, isInField) in [(try key(53, "\u{1B}"), false), (try key(53, "\u{1B}"), true), (try key(13, "w", .command), false)] {
            let (model, window) = try opened(r)
            if isInField {
                XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(field("Path", in: window))))
                await eventually("in it") { window.firstResponder is NSTextView }
            }
            (model.menu().items.first as? ProcessMenuItem)?.press()
            XCTAssertEqual(model.actions.question?.title, "End tool (7)?")
            if event.keyCode == 53 {
                window.sendEvent(event)
                XCTAssertEqual(r.windows.count, 1, "a question takes Escape")
            }
            model.actions.answer(false)
            if event.keyCode == 53 { window.sendEvent(event) } else { XCTAssertTrue(window.performKeyEquivalent(with: event)) }
            XCTAssertEqual(r.windows.count, 0)
        }
    }

    func testTheParentsWindowAndItsRefusal() async throws {
        let r = rig(), (model, _) = try opened(r)
        XCTAssertEqual(model.general.parent, "launcher (1)")
        model.openParent()
        XCTAssertTrue(r.windows.window(launcher.id) != nil)
        XCTAssertEqual(model.menu().items.map(\.title), ["End\u{2026}", "Force End\u{2026}", "Why Is It Stuck\u{2026}"])
        for pid in Int32(100)..<118 { XCTAssertTrue(r.windows.open(fakeProcess(pid)) == nil) }
        r.windows.window(launcher.id)?.close()
        XCTAssertTrue(r.windows.open(fakeProcess(118)) == nil)
        model.openParent()
        XCTAssertEqual(model.actions.notes.map(\.text), [ProcessDetailWindows.full])
    }

    func testThePageIsKeptByName() {
        let key = "processInspectorPage", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for damaged in [nil, 5, "from-the-future"] as [Any?] { XCTAssertEqual(ProcessPage(stored: damaged), .general) }
        Preferences.processInspectorPage = .general
        XCTAssertEqual(Preferences.defaults.object(forKey: key) as? String, "general")
        XCTAssertEqual(ProcessPage.allCases, [.general, .statistics, .performance, .threads, .libraries, .memory, .environment, .rights, .files, .connections, .services])
        XCTAssertEqual([ProcessPage.general.turned(-1), ProcessPage.general.turned(1), ProcessPage.services.turned(1)], [.services, .statistics, .general])
        XCTAssertEqual(ProcessPage.general.turned(1, in: []), .general)
    }

    func testTheWindowFollowsTheInterfaceSize() throws {
        let r = rig(), (_, window) = try opened(r)
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, ProcessDetailWindows.contentMinSize(scale: 1.5))
    }
}

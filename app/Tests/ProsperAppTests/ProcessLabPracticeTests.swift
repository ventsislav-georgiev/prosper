import AppKit
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3558: the copy of the practice program and the button "Practice". The shipped file, its check, the signer, macOS and the running programs
/// are made up, and the folder is one of this test. One row signs a file with the real codesign, and starts nothing.
@MainActor
final class ProcessLabPracticeTests: XCTestCase {
    private typealias Copy = ProcessLabPracticeCopy
    private typealias Words = ProcessLabPracticeWords

    /// What the made-up outside says and was asked.
    private struct World: Sendable {
        var said: [String] = []
        var isOurs = true, signs = true, puts = true, moves = true, holdsSign = false
        /// What a folder that was just signed says, and one that is in its place.
        var new: Copy.Signed? = .init(), old: Copy.Signed? = .init()
        var unlinked: [String] = []
    }
    @MainActor private final class Mac {
        var running: [Int32] = [], paths: [Int32: String] = [:], launched: [URL] = [], launch: () async throws -> Int32 = { 70 }
        var isTold = true, isFree = true, asked = 0, endedAsking = 0, opened: [ProcessLabChoice] = []
    }
    @MainActor private final class Rig {
        let support: URL, shipped: URL, world = Shared(World()), mac = Mac(), copy: Copy, start: ProcessLabPracticeStart
        /// As the kernel names it.
        let program: String
        var hands: ProcessLabPracticeStart.Hands

        init(_ dir: URL) throws {
            (support, shipped) = (dir.appendingPathComponent("Support", isDirectory: true), dir.appendingPathComponent("shipped"))
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            try Data("one".utf8).write(to: shipped)
            let world = world, mac = mac
            var copy = Copy(support: support, shipped: shipped)
            copy.check = { _ in world.change { $0.said.append("check"); return $0.isOurs } }
            copy.read = { file in
                world.change { $0.said.append("read") }
                return try? Data(contentsOf: file)
            }
            copy.put = { file, bytes, count in
                guard world.value.puts else { errno = ENOSPC; return -1 }
                return Darwin.write(file, bytes, min(count, 2))     // in small pieces, as a disk may
            }
            copy.sign = { _ in
                world.change { $0.said.append("sign") }
                while world.value.holdsSign, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
                return world.value.signs
            }
            copy.look = { file in
                let isNew = file.lastPathComponent == Copy.half
                return world.change { $0.said.append(isNew ? "look" : "look at the old one"); return isNew ? $0.new : $0.old }
            }
            let move = copy.move, unlink = copy.unlink
            copy.move = { folder, from, to in
                guard world.change({ $0.said.append("rename \(from) to \(to)"); return $0.moves }) else { errno = EIO; return -1 }
                return move(folder, from, to)
            }
            copy.unlink = { folder, name, flags in
                var room = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                _ = fcntl(folder, F_GETPATH, &room)
                let path = String(decoding: room.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                world.change { $0.unlinked.append(path + "/" + name) }
                return unlink(folder, name, flags)
            }
            self.copy = copy
            program = try XCTUnwrap(copy.place())
            hands = ProcessLabPracticeStart.Hands(
                isOffered: true, copy: copy, running: { mac.running },
                launch: { url in
                    world.change { $0.said.append("launch") }
                    mac.launched.append(url)
                    return try await mac.launch()
                },
                path: { mac.paths[$0] }, started: { mac.paths[$0] == nil ? nil : 12_000_005 }, isTold: { mac.isTold }, tell: { mac.isTold = true })
            start = ProcessLabPracticeStart(hands)
            mac.paths[70] = program
            start.mayStart = { mac.isFree }
            start.ask = { mac.asked += 1 }
            start.endAsking = { mac.endedAsking += 1 }
            start.onReady = { mac.opened.append($0) }
        }

        var folder: URL { Copy.folders.reduce(support) { $0.appendingPathComponent($1, isDirectory: true) } }
        var app: URL { folder.appendingPathComponent(Copy.app, isDirectory: true) }
        var half: URL { folder.appendingPathComponent(Copy.half, isDirectory: true) }
        /// What stands in the one folder.
        var there: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["no folder"]).sorted() }
        var bytes: String? { (try? Data(contentsOf: URL(fileURLWithPath: program))).map { String(decoding: $0, as: UTF8.self) } }
        func ship(_ text: String) throws { try Data(text.utf8).write(to: shipped) }
    }

    private func rig(_ label: String = #function) throws -> Rig { try Rig(tempDir(label)) }
    private func eventually(_ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo(), what)
    }
    private func press(_ r: Rig) async {
        r.start.press()
        await eventually("it is over") { !r.start.isAtWork }
    }
    private static let whole = [ProcessLabPracticeCopy.stamp, ProcessLabPracticeCopy.app].sorted()
    private func mode(_ url: URL) throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) }

    // MARK: the copy

    func testTheStepsInTheirOrder() async throws {
        let r = try rig()
        await press(r)
        XCTAssertEqual(r.world.value.said, ["check", "read", "sign", "look", "rename New.app to Process Lab Practice.app", "launch"])
        XCTAssertEqual(r.there, Self.whole)
        XCTAssertEqual(r.bytes, "one")
        for url in [r.folder, r.app, URL(fileURLWithPath: r.program)] { XCTAssertEqual(try mode(url), 0o700, url.path) }
        let plist = try Data(contentsOf: r.app.appendingPathComponent("Contents/Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "eu.illegible.processlab-practice")
        XCTAssertEqual(info["CFBundleExecutable"] as? String, "ProcessLabPractice")
        XCTAssertEqual(r.mac.launched.map(\.path), [String(r.program.dropLast("/Contents/MacOS/ProcessLabPractice".count))])
        let id = ProcessIdentity(pid: 70, startSeconds: 12, startMicroseconds: 5)
        XCTAssertEqual(r.mac.opened, [ProcessLabChoice(id: id, path: r.program, bundleID: "eu.illegible.processlab-practice", name: "Process Lab Practice")])
        XCTAssertEqual(r.start.problem, nil)
    }

    func testAShippedFileThatIsNotOursIsNotCopied() async throws {
        let r = try rig()
        r.world.change { $0.isOurs = false }
        await press(r)
        XCTAssertEqual(r.world.value.said, ["check"])
        XCTAssertEqual(r.start.problem, Words.notPrepared)
        XCTAssertEqual(r.there, [])
    }

    func testAHardenedCopyIsNotTaken() async throws {
        let r = try rig()
        r.world.change { $0.new = .init(isHardened: true) }
        await press(r)
        XCTAssertEqual(r.start.problem, Words.notPrepared)
        XCTAssertEqual(r.there, [])
        XCTAssertEqual(r.mac.launched, [])
    }

    /// Nothing is left behind and nothing is started, whichever step it is.
    func testEachStepThatFails() async throws {
        let faults: [(String, (inout World) -> Void)] = [
            ("write", { $0.puts = false }), ("sign", { $0.signs = false }), ("rename", { $0.moves = false }), ("no signature", { $0.new = nil }),
            ("damaged", { $0.new?.isValid = false }), ("a team", { $0.new?.team = "ABCDE12345" }), ("a right", { $0.new?.rights = 1 }),
            ("not by this Mac", { $0.new?.isAdHoc = false }), ("another name", { $0.new?.identifier = "com.example.other" }),
        ]
        for (name, fault) in faults {
            let r = try rig("fails-" + name)
            r.world.change(fault)
            await press(r)
            XCTAssertEqual(r.start.problem, Words.notPrepared, name)
            XCTAssertEqual(r.there, [], name)
            XCTAssertEqual(r.mac.launched, [], name)
            XCTAssertEqual(r.mac.opened, [], name)
            // The next press starts from nothing.
            r.world.value = World()
            await press(r)
            XCTAssertEqual(r.start.problem, nil, name)
            XCTAssertEqual(r.mac.opened.count, 1, name)
        }
        let r = try rig("fails-nothing-shipped")
        try FileManager.default.removeItem(at: r.shipped)
        await press(r)
        XCTAssertEqual(r.start.problem, Words.notPrepared)
        XCTAssertEqual(r.there, [])
        let other = try rig("fails-start")
        other.mac.launch = { throw CocoaError(.executableLoad) }
        await press(other)
        XCTAssertEqual(other.start.problem, Words.notStarted)
        XCTAssertEqual(other.mac.opened, [])
    }

    func testAnotherHashMakesItAnewAndTheSameDoesNot() async throws {
        let r = try rig()
        await press(r)
        r.world.change { $0.said = [] }
        await press(r)
        XCTAssertEqual(r.world.value.said, ["check", "read", "look at the old one", "launch"])
        try r.ship("two")
        await press(r)
        XCTAssertEqual(r.bytes, "two")
        XCTAssertEqual(r.there, Self.whole)
        // One that was changed since is made anew too.
        r.world.change { ($0.said, $0.old) = ([], nil) }
        await press(r)
        XCTAssertTrue(r.world.value.said.contains("sign"))
        XCTAssertEqual(r.mac.opened.count, 4)
    }

    /// An own file next to the copy, and what a link in the half-made folder leads to, stay.
    func testAHalfMadeFolderFromBeforeGoesFirst() async throws {
        let r = try rig(), files = FileManager.default, outside = r.support.appendingPathComponent("mine", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: outside.appendingPathComponent("letter"))
        try files.createDirectory(at: r.half.appendingPathComponent("Contents/deep"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: r.half.appendingPathComponent("Contents/deep/rest"))
        try files.createSymbolicLink(at: r.half.appendingPathComponent("Contents/way"), withDestinationURL: outside)
        try Data("note".utf8).write(to: r.folder.appendingPathComponent("note"))
        await press(r)
        XCTAssertEqual(r.start.problem, nil)
        XCTAssertEqual(r.there, (Self.whole + ["note"]).sorted())
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), ["letter"])
        let root = try XCTUnwrap(r.program.range(of: "/" + Copy.app)).lowerBound, folder = String(r.program[..<root])
        XCTAssertGreaterThan(r.world.value.unlinked.count, 4)
        for path in r.world.value.unlinked {
            XCTAssertTrue(path == "\(folder)/\(Copy.stamp)" || path == "\(folder)/\(Copy.half)" || path.hasPrefix("\(folder)/\(Copy.half)/"), path)
        }
    }

    /// At every level: refused, not followed, and left as it is.
    func testALinkInTheWayIsNotFollowed() async throws {
        let places = (1...Copy.folders.count).map { Array(Copy.folders.prefix($0)) } + [Copy.folders + [Copy.app], Copy.folders + [Copy.half]]
        for parts in places {
            let name = parts.last ?? "", r = try rig("link-\(name)"), files = FileManager.default
            let place = parts.reduce(r.support) { $0.appendingPathComponent($1) }, outside = r.support.appendingPathComponent("mine", isDirectory: true)
            if files.fileExists(atPath: place.path) { try files.removeItem(at: place) }
            try files.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data("mine".utf8).write(to: outside.appendingPathComponent("letter"))
            try files.createSymbolicLink(at: place, withDestinationURL: outside)
            await press(r)
            XCTAssertEqual(r.start.problem, Words.notPrepared, name)
            XCTAssertEqual(r.mac.launched, [], name)
            XCTAssertFalse(r.copy.takeAway(), name)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), ["letter"], name)
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: place.path), outside.path, name)
        }
    }

    func testTheMarkForDownloadedFilesDoesNotComeAlong() async throws {
        let r = try rig(), key = "com.apple.quarantine", mark = Array("0081;00000000;Example;".utf8)
        XCTAssertEqual(setxattr(r.shipped.path, key, mark, mark.count, 0, 0), 0)
        XCTAssertGreaterThan(getxattr(r.shipped.path, key, nil, 0, 0, 0), 0)
        await press(r)
        XCTAssertEqual(r.bytes, "one")
        XCTAssertEqual(getxattr(r.program, key, nil, 0, 0, 0), -1)
        XCTAssertEqual(getxattr(r.app.path, key, nil, 0, 0, 0), -1)
    }

    // MARK: which program is opened

    func testOneThatRunsIsTakenAndNotMadeAnew() async throws {
        let r = try rig()
        await press(r)
        try r.ship("two")
        r.world.change { $0.said = [] }
        (r.mac.running, r.mac.paths[5]) = ([4, 5], r.program)       // 4 has ended
        await press(r)
        XCTAssertEqual(r.world.value.said, [])
        XCTAssertEqual(r.bytes, "one")
        XCTAssertEqual(r.mac.opened.map(\.id.pid), [70, 5])
    }

    func testOneThatRunsAtAnotherPlaceIsNotOpened() async throws {
        let r = try rig()
        (r.mac.running, r.mac.paths[5]) = ([5], "/Users/example/Practice.app/Contents/MacOS/ProcessLabPractice")
        await press(r)
        XCTAssertEqual(r.start.problem, Words.other)
        XCTAssertEqual(r.mac.opened, [])
        XCTAssertEqual(r.mac.launched, [])
    }

    func testThePidThatCameBackIsOpenedOnlyAtThePathOfTheCopy() async throws {
        let r = try rig()
        r.mac.paths[70] = "/Users/example/Practice.app/Contents/MacOS/ProcessLabPractice"
        await press(r)
        XCTAssertEqual(r.mac.launched.count, 1)
        XCTAssertEqual(r.mac.opened, [])
        XCTAssertEqual(r.start.problem, Words.other)
        r.mac.paths[70] = nil
        await press(r)
        XCTAssertEqual(r.start.problem, Words.ended)
        r.mac.launch = { 0 }
        await press(r)
        XCTAssertEqual(r.start.problem, Words.ended)
        XCTAssertEqual(r.mac.opened, [])
    }

    // MARK: pressed twice, and left in between

    func testASecondPressDoesNothing() async throws {
        let r = try rig()
        r.world.change { $0.holdsSign = true }
        r.start.press()
        XCTAssertTrue(r.start.isAtWork)
        r.start.press()
        r.start.agree()
        await eventually("it signs") { r.world.value.said.contains("sign") }
        r.start.press()
        r.world.change { $0.holdsSign = false }
        await eventually("it is over") { !r.start.isAtWork && r.mac.opened.count > 0 }
        // Whatever a second one began is at work behind the first, and this waits for it.
        await ProcessLabPracticeStart.takeAway(r.hands) { false }?.value
        XCTAssertEqual(r.mac.launched.count, 1)
        XCTAssertEqual(r.mac.opened.count, 1)
    }

    func testTheWindowClosedInBetweenStartsNothing() async throws {
        let r = try rig()
        r.world.change { $0.holdsSign = true }
        r.start.press()
        await eventually("it signs") { r.world.value.said.contains("sign") }
        r.start.stop()
        await eventually("it is over") { !r.start.isAtWork }
        XCTAssertEqual(r.mac.launched, [])
        XCTAssertEqual(r.there, [])
        XCTAssertEqual(r.start.problem, nil)
        r.start.press()
        XCTAssertFalse(r.start.isAtWork)
        // While macOS starts it: it stays, and is not opened.
        let other = try rig("closed-at-the-start")
        other.mac.launch = { [start = other.start] in start.stop(); return 70 }
        await press(other)
        XCTAssertEqual(other.mac.launched.count, 1)
        XCTAssertEqual(other.mac.opened, [])
        // Another program was opened meanwhile.
        let third = try rig("another-meanwhile")
        third.world.change { $0.holdsSign = true }
        third.start.press()
        await eventually("it signs") { third.world.value.said.contains("sign") }
        third.mac.isFree = false
        third.world.change { $0.holdsSign = false }
        await eventually("it is over") { !third.start.isAtWork }
        XCTAssertEqual(third.mac.launched, [])
        XCTAssertEqual(third.start.problem, nil)
    }

    // MARK: the copy goes

    func testTheCopyIsTakenAwayOnlyIfItDoesNotRun() async throws {
        let r = try rig()
        await ProcessLabPracticeStart.takeAway(r.hands) { true }?.value
        XCTAssertEqual(r.there, [])
        await press(r)
        try Data("note".utf8).write(to: r.folder.appendingPathComponent("note"))
        (r.mac.running, r.mac.paths[5]) = ([5], r.program)
        await ProcessLabPracticeStart.takeAway(r.hands) { true }?.value
        XCTAssertEqual(r.bytes, "one", "it runs")
        r.mac.running = []
        await ProcessLabPracticeStart.takeAway(r.hands) { false }?.value
        XCTAssertEqual(r.bytes, "one", "switched on again")
        await ProcessLabPracticeStart.takeAway(r.hands) { true }?.value
        XCTAssertEqual(r.there, ["note"])
        // Without the folder none is made.
        try FileManager.default.removeItem(at: r.support.appendingPathComponent("Prosper"))
        await ProcessLabPracticeStart.takeAway(r.hands) { true }?.value
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: r.support.path), [])
    }

    func testSwitchedOffTheGateAsksForItOnce() {
        let gate = ProcessLabGate()
        var dropped = 0
        gate.dropPractice = { dropped += 1 }
        gate.isOn = false
        gate.isOn = true
        gate.isOn = true
        XCTAssertEqual(dropped, 0)
        gate.isOn = false
        gate.isOn = false
        XCTAssertEqual(dropped, 1)
    }

    // MARK: in the lab

    private func lab(_ r: Rig) -> (model: ProcessLabModel, tools: LabSessionRig, picker: LabRig) {
        _ = ThemeStore.shared
        let tools = LabSessionRig(), picker = LabRig()
        let model = ProcessLabModel(session: tools.session, picker: picker.picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil },
                                    practice: ProcessLabPracticeStart(r.hands))
        addTeardownBlock { @MainActor in model.close() }
        return (model, tools, picker)
    }

    /// The first time the text comes, and Cancel starts nothing. Then the question of the tool comes, and nothing answers it.
    func testFromTheFirstPressToTheQuestion() async throws {
        let r = try rig(), (model, tools, picker) = lab(r)
        r.mac.isTold = false
        XCTAssertTrue(ProcessLabBarMenu(model.session, model.practice).hasPractice)
        model.run(.practice)
        XCTAssertEqual(model.sheet, .practice)
        XCTAssertFalse(model.choose(labID(7), isMine: true), "the text stays")
        model.close(.practice)
        await tools.settle()
        XCTAssertFalse(model.practice.isAtWork || r.mac.isTold)
        XCTAssertEqual(r.world.value.said, [])
        model.run(.practice)
        model.practice.agree()
        XCTAssertEqual(model.sheet, nil)
        XCTAssertTrue(r.mac.isTold)
        await eventually("it is asked for") { model.session.program != nil }
        XCTAssertEqual(model.session.program?.path, r.program)
        XCTAssertEqual(model.session.state, .opening)
        XCTAssertEqual(tools.tools.map(\.said), [["start"]])
        XCTAssertEqual(picker.hands.kept.map(\.path), [r.program], "one of the last programs, for Open Again")
        XCTAssertFalse(ProcessLabBarMenu(model.session, model.practice).hasPractice)
        await eventually("it is over") { !model.practice.isAtWork }
        model.run(.practice)
        XCTAssertFalse(model.practice.isAtWork, "a program is open")
        XCTAssertEqual(r.mac.launched.count, 1)
    }

    func testTheLabClosedEndsIt() async throws {
        let r = try rig(), (model, _, _) = lab(r)
        r.world.change { $0.holdsSign = true }
        model.run(.practice)
        await eventually("it signs") { r.world.value.said.contains("sign") }
        model.close()
        await eventually("it is over") { !model.practice.isAtWork }
        XCTAssertEqual(r.mac.launched, [])
        XCTAssertEqual(r.there, [])
    }

    func testWithoutTheShippedProgramThereIsNoButton() throws {
        let r = try rig(), session = LabSessionRig().session, none = ProcessLabPracticeStart(.live())
        _ = ThemeStore.shared
        XCTAssertFalse(none.isOffered, "never under XCTest")
        XCTAssertFalse(ProcessLabBarMenu(session, none).hasPractice)
        none.mayStart = { true }
        none.press()
        none.agree()
        XCTAssertFalse(none.isAtWork)
        func width(_ practice: ProcessLabPracticeStart) -> CGFloat { NSHostingView(rootView: ProcessLabPracticeButton(practice: practice)).fittingSize.width }
        XCTAssertEqual(width(none), 0)
        XCTAssertGreaterThan(width(r.start), sz(40))
    }

    func testTheTextBeforeTheFirstTime() throws {
        XCTAssertTrue(Words.second == "After a yes to macOS, other programs with the same right can open your unprotected programs until you log out.")
        XCTAssertTrue(Words.first.contains("Tick it only for programs that were made on this Mac."))
        let (model, _, _) = lab(try rig()), size = ProcessLabPracticeSheet.size(scale: ThemeRuntime.scale)
        for still in [true, false] {
            let page = NSHostingController(rootView: ProcessLabPracticeSheet(model: model).environment(\._accessibilityReduceMotion, still))
            let needed = page.sizeThatFits(in: NSSize(width: size.width, height: 0)).height
            XCTAssertGreaterThan(needed, sz(100))
            XCTAssertLessThanOrEqual(needed + 1, size.height)
        }
    }

    // MARK: never a child, and never by an agent

    func testTheSourcesStartNoChildAndNobodyElsePresses() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let own = try String(contentsOf: sources.appendingPathComponent("ProsperApp/ProcessLab/ProcessLabPractice.swift"), encoding: .utf8)
        for word in ["Process()", "posix_spawn", "OpenConfiguration", "fatalError", "precondition", "Logger", "NSLog", "stdout", "stderr", "copyItem", "removeItem"] {
            XCTAssertFalse(own.contains(word), word)
        }
        XCTAssertEqual(own.components(separatedBy: "ProcessRun.run(").count, 2, "codesign alone")
        XCTAssertTrue(own.contains("launch: ProcessLabStarter.live.launch"))
        let picker = try String(contentsOf: sources.appendingPathComponent("ProsperApp/ProcessLab/ProcessLabPicker.swift"), encoding: .utf8)
        for word in ["how.arguments", "how.environment"] { XCTAssertFalse(picker.contains(word), word) }
        XCTAssertEqual(Copy.signing(URL(fileURLWithPath: "/x/New.app")), ["/usr/bin/codesign", "--force", "--sign", "-", "--identifier", "eu.illegible.processlab-practice", "/x/New.app"])
        let all = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var users: [String] = []
        for case let file as URL in all where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("ProcessLabPracticeStart") || text.contains("practice.press") { users.append(file.lastPathComponent) }
        }
        XCTAssertEqual(users.sorted(), ["ProcessLabGate.swift", "ProcessLabModel.swift", "ProcessLabOwnNamesGoTo.swift", "ProcessLabPractice.swift", "ProcessLabWindow.swift"])
    }

    // MARK: the real codesign

    /// On a program of these tests, in a folder of this row. Nothing is started but codesign.
    func testTheRealSignerTakesTheHardenedMarkAway() async throws {
        let r = try rig(), files = FileManager.default, rights = r.support.appendingPathComponent("rights.plist")
        try files.removeItem(at: r.shipped)
        try Data(contentsOf: MemoryPracticeTests.Practice.program).write(to: r.shipped)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: r.shipped.path)
        try PropertyListSerialization.data(fromPropertyList: ["com.example.right": true], format: .xml, options: 0).write(to: rights)
        let hard = await ProcessRun.run(argv: ["/usr/bin/codesign", "--force", "--sign", "-", "--options", "runtime", "--entitlements", rights.path, "--identifier", Copy.identifier, r.shipped.path],
                                        cwd: r.support, timeout: 60, longest: 60, isCounted: false)
        XCTAssertTrue(hard.ok, hard.stderr)
        XCTAssertEqual(Copy.signed(r.shipped), Copy.Signed(isHardened: true, rights: 1))
        var copy = Copy(support: r.support, shipped: r.shipped)
        XCTAssertFalse(copy.check(r.shipped), "no team signed it")
        copy.check = { _ in true }
        let made = await copy.make()
        XCTAssertEqual(made, r.program)
        XCTAssertEqual(Copy.signed(r.app), Copy.Signed())
        XCTAssertEqual(r.there, Self.whole)
        // Changed afterwards, it is not taken for whole.
        try Data("x".utf8).write(to: r.app.appendingPathComponent("Contents/Info.plist"))
        XCTAssertNotEqual(Copy.signed(r.app)?.isPlain, true)
    }
}

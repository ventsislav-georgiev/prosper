import Darwin
import Foundation
@testable import ProcessHelperCore
import ProtectedPrograms
@testable import StatsCore
import XCTest

/// #3199: the frame of an answer, the cut of the argument block, and the switch file. Made-up bytes; folders of the test.
final class ProcessHelperDataTests: XCTestCase {
    private let small = HelperLimits(entries: 3, bytes: 30, gap: 0)

    private func frame(_ entries: [String], _ limits: HelperLimits) -> Data {
        var writer = HelperFrame.Writer(limits)
        for entry in entries { _ = Array(entry.utf8).withUnsafeBytes { writer.add($0) } }
        return writer.data
    }
    private func texts(_ answer: HelperFrame.Answer?) -> [String]? { answer?.entries.map { String(decoding: $0, as: UTF8.self) } }
    private func number(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }

    // MARK: the frame

    func testAFrameComesBack() {
        let data = frame(["ab", "", "c"], small)
        XCTAssertEqual(Array(data), number(1) + number(3) + number(0) + number(15) + number(2) + [97, 98] + number(0) + number(1) + [99])
        XCTAssertEqual(texts(HelperFrame.read(data, small)), ["ab", "", "c"])
        XCTAssertEqual(HelperFrame.read(data, small)?.isCut, false)
        let middle = (Data([9, 9, 9]) + data).dropFirst(3)
        XCTAssertEqual(texts(HelperFrame.read(middle, small)), ["ab", "", "c"], "a piece of other data starts elsewhere")
        XCTAssertEqual(texts(HelperFrame.read(frame([], small), small)), [])
    }

    func testTheCapsCut() {
        let many = HelperFrame.read(frame(["a", "b", "c", "d"], small), small)
        XCTAssertEqual(texts(many), ["a", "b", "c"])
        XCTAssertEqual(many?.isCut, true)
        let full = String(repeating: "x", count: 26)
        XCTAssertEqual(HelperFrame.read(frame([full], small), small), .init(entries: [Data(full.utf8)], isCut: false), "30 bytes fit")
        XCTAssertEqual(HelperFrame.read(frame([full + "x"], small), small), .init(entries: [], isCut: true))
        XCTAssertEqual(HelperFrame.read(frame(["a", full, "b"], small), small), .init(entries: [Data("a".utf8)], isCut: true),
                       "nothing comes after a gap")
    }

    func testAFrameThatIsNotOne() {
        let good = Array(frame(["ab", "c"], small))   // 16 + 11 bytes
        XCTAssertNotNil(HelperFrame.read(Data(good), small), "control")
        func with(_ at: Int, _ value: UInt32) -> Data {
            var bytes = good
            bytes.replaceSubrange(at..<at + 4, with: number(value))
            return Data(bytes)
        }
        for size in 0..<good.count { XCTAssertNil(HelperFrame.read(Data(good.prefix(size)), small), "\(size) bytes") }
        XCTAssertNil(HelperFrame.read(Data(good + [0]), small), "one byte more")
        for value: UInt32 in [0, 2, .max] { XCTAssertNil(HelperFrame.read(with(0, value), small), "format \(value)") }
        for value: UInt32 in [0, 1, 3, 4, .max] { XCTAssertNil(HelperFrame.read(with(4, value), small), "count \(value)") }
        for value: UInt32 in [2, .max] { XCTAssertNil(HelperFrame.read(with(8, value), small), "cut \(value)") }
        for value: UInt32 in [0, 10, 12, .max] { XCTAssertNil(HelperFrame.read(with(12, value), small), "length \(value)") }
        for value: UInt32 in [0, 1, 3, 8, .max] { XCTAssertNil(HelperFrame.read(with(16, value), small), "first entry \(value)") }
    }

    func testAFrameOverTheCapsIsRefused() {
        let wide = HelperLimits(entries: 100, bytes: 1_000, gap: 0)
        XCTAssertNil(HelperFrame.read(frame(["a", "b", "c", "d"], wide), small), "4 entries")
        XCTAssertNil(HelperFrame.read(frame([String(repeating: "x", count: 27)], wide), small), "31 bytes")
    }

    // MARK: the arguments

    /// As KERN_PROCARGS2 gives it: the count, the path, zeros up to a multiple of 8, the arguments, the environment.
    private func block(_ count: Int32, path: String = "/a", _ rest: String) -> [UInt8] {
        var path = Array(path.utf8) + [0]
        while path.count % 8 != 0 { path.append(0) }
        return withUnsafeBytes(of: count) { Array($0) } + path + Array(rest.utf8)
    }
    private func cut(_ bytes: [UInt8], _ limits: HelperLimits = HelperCall.Name.processArguments.limits) -> HelperFrame.Answer? {
        bytes.withUnsafeBytes { HelperArguments.frame(of: $0, limits) }.flatMap { HelperFrame.read($0, limits) }
    }

    /// Each row also against the app's own parser (StatsCore), which the helper cannot link.
    func testArgumentsWithoutTheEnvironment() {
        let rows: [(Int32, String, [String], Bool)] = [
            (3, "tool\0--name\0a b\0SECRET=1\0", ["tool", "--name", "a b"], false),
            (2, "\0five\0SECRET=1\0", ["", "five"], false),
            (3, "tool\0\0\0SECRET=1\0", ["tool", "", ""], false),
            (2, "tool\0A=1\0SECRET=1\0", ["tool", "A=1"], false),
            (2, "tool\0one\0--secret\0SECRET=1\0", ["tool", "one"], false),
            (0, "SECRET=1\0", [], false),
            (2, "tool\0cut he", ["tool", "cut he"], true),
            (3, "tool\0", ["tool"], true),
            (.max, "tool\0", ["tool"], true),
            (1, "", [], true),
        ]
        for path in ["/a", "/bin/ab", "/bin/abc", "/bin/abcdefgh"] {
            for (count, rest, want, isCut) in rows {
                let bytes = block(count, path: path, rest), answer = cut(bytes)
                XCTAssertEqual(texts(answer), want, "\(count) \(rest) \(path)")
                XCTAssertEqual(answer?.isCut, isCut, "\(count) \(rest) \(path)")
                XCTAssertEqual(bytes.withUnsafeBytes { ProcessArguments.parse($0) }, ProcessArguments(want, isCut: isCut), "the app says the same")
            }
        }
        for bytes in [[], [1, 0, 0, 0], [1, 0, 0, 0, 47, 97], block(-1, "tool\0")] { XCTAssertTrue(cut(bytes) == nil, "\(bytes)") }
    }

    func testOneMegabyteOfArguments() {
        let word = String(repeating: "x", count: 1_019), lines = String(repeating: word + "\0", count: 1_028)
        let answer = cut(block(1_028, lines + "SECRET=1\0"))
        XCTAssertEqual(answer?.entries.count, 256, "each with its length is 1,023 bytes")
        XCTAssertEqual(answer?.isCut, true)
        XCTAssertEqual(texts(cut(block(9, "a\0b\0c\0d\0"), small)), ["a", "b", "c"])
    }

    func testTheArgumentsOfAProtectedProgramAreNotAskedFor() {
        let ref = ProcessRef(pid: 70, uniqueID: 7, pidVersion: 3), bytes = block(2, "tool\0one\0SECRET=1\0")
        var asked = 0
        func answer(_ change: (inout ProgramFacts) -> Void, now: ProcessRef? = nil) -> (HelperResult, [String]?) {
            var facts = ProgramFacts(ourTeam: "OURTEAM", person: 501, session: .none)
            facts.signature = .valid
            facts.user = 0
            change(&facts)
            let (result, data) = HelperArguments.answer(ref, facts, ours: 9, look: { _ in .found(now ?? ref) }) { pid, use in
                asked += 1
                XCTAssertEqual(pid, 70)
                return bytes.withUnsafeBytes { use($0) }
            }
            return (result, texts(data.flatMap { HelperFrame.read($0, HelperCall.Name.processArguments.limits) }))
        }
        func refused(_ why: String, _ change: (inout ProgramFacts) -> Void) {
            asked = 0
            let (result, texts) = answer(change)
            XCTAssertEqual(result, .protectedProgram, why)
            XCTAssertTrue(texts == nil && asked == 0, why)
        }
        refused("a password program whose signature cannot be read") { $0.bundleID = "com.bitwarden.desktop"; $0.signature = .unreadable }
        refused("a password program") { $0.bundleID = "com.bitwarden.desktop" }
        refused("Apple's") { $0.isPlatform = true; $0.identifier = "com.apple.Passwords" }
        refused("an authenticator") { $0.team = "LQA3CS5MM7" }
        refused("a wallet") { $0.team = "X6LFS5BQKN" }
        refused("a security program, by its team") { $0.team = "X9E956P446" }
        refused("a management program") { $0.team = "483DWKW443"; $0.signature = .invalid }
        refused("a security program, by its right") { $0.team = "OTHERTEAM1"; $0.entitlements = [.endpointSecurity] }
        for session in [ProgramFacts.Session.agent, .master, .unknown] {
            refused("whatever its session") { $0.bundleID = "com.bitwarden.desktop"; $0.session = session }
        }
        for (why, change) in [("another user's", { _ in }), ("macOS' own", { $0.isPlatform = true; $0.identifier = "com.apple.syslogd" }),
                              ("unsigned", { $0.signature = .unsigned }), ("updated while it runs", { $0.signature = .unreadable })] as [(String, (inout ProgramFacts) -> Void)] {
            asked = 0
            let (result, texts) = answer(change)
            XCTAssertEqual(result, .done, why)
            XCTAssertEqual(texts, ["tool", "one"], why)
            XCTAssertEqual(asked, 1)
        }
        XCTAssertEqual(answer({ _ in }, now: ProcessRef(pid: 70, uniqueID: 7, pidVersion: 4)).0, .gone)
    }

    /// #3299: why the helper's reader leaves both out: whatever they say, the answer is the one without them.
    func testPartsAndInstalledCopiesNeverChangeTheAnswer() {
        typealias Part = ProgramFacts.Part
        var programs: [(name: String, change: (inout ProgramFacts) -> Void)] = [
            ("plain", { _ in }), ("without a team", { $0.team = nil }), ("another user's", { $0.user = 0 }), ("of no known user", { $0.user = nil }),
            ("macOS' own", { $0.isPlatform = true }), ("security, by its right", { $0.entitlements = [.endpointSecurity] }),
            ("a filter, by its right", { $0.entitlements = [.networkFilter] }), ("Prosper's team", { $0.team = "OURTEAM" }),
        ]
        var listed: [Part] = []
        for entry in ProtectedTable.entries + ProtectedTable.usingEntries {
            var team: String?
            if case .team(let known) = entry.maker { team = known }
            listed.append(Part(identifier: entry.id ?? "org.example.part", team: team ?? "OTHERTEAM1"))
            programs.append((entry.id ?? team ?? "", { [team] facts in
                facts.identifier = entry.id ?? facts.identifier
                facts.team = team
                facts.isPlatform = entry.maker == .apple
            }))
        }
        let parts: [[Part]?] = [[], [Part(identifier: "org.example.engine", team: "OTHERTEAM1")],
                                [Part(identifier: "com.example.practice.helper", team: "OTHERTEAM1")], listed, nil]
        var groups: Set<ProtectedTable.Group> = [], answers: Set<Bool> = []
        for (name, change) in programs {
            for signature in [.valid, .development, .unsigned, .invalid, .unreadable] as [ProgramFacts.Signature] {
                var facts = ProgramFacts(ourTeam: "OURTEAM", person: 501, session: .none)
                (facts.signature, facts.user, facts.team, facts.identifier) = (signature, 501, "OTHERTEAM1", "com.example.practice")
                change(&facts)
                if case .never(.listed(let group)) = ProgramVerdict.of(facts) { groups.insert(group) }
                let without = HelperArguments.mayShow(facts)
                answers.insert(without)
                for part in parts {
                    for copy in [nil, true, false] as [Bool?] {
                        for late in [true, false] {
                            (facts.parts, facts.makersCopyInstalled, facts.tookTooLong) = (part, copy, late)
                            XCTAssertEqual(HelperArguments.mayShow(facts), without, "\(name) \(signature) \(part?.count ?? -1)")
                        }
                    }
                }
            }
        }
        XCTAssertEqual(groups, Set(ProtectedTable.Group.allCases).subtracting([.phone]), "that one is asked for `.using` only")
        XCTAssertEqual(answers, [true, false])
    }

    // MARK: random bytes

    /// SplitMix64: the same numbers each time.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64 = 3_199
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// No trap and nothing over the caps, whatever comes. Half of the frames are good ones with one to three bytes changed.
    func testRandomBytesIntoTheFrameReader() {
        var dice = Dice(), read = 0
        let good = Array(frame(["ab", "", "c"], small)), start = Date()
        for round in 0..<20_000 {
            var bytes = good
            if round % 2 == 0 {
                bytes = (0..<Int.random(in: 0...48, using: &dice)).map { _ in UInt8.random(in: 0...255, using: &dice) }
                if round % 4 == 0, bytes.count >= 4 { bytes.replaceSubrange(0..<4, with: number(1)) }
            } else {
                for _ in 0..<Int.random(in: 1...3, using: &dice) { bytes[Int.random(in: 0..<bytes.count, using: &dice)] = UInt8.random(in: 0...4, using: &dice) }
            }
            guard let answer = HelperFrame.read(Data(bytes), small) else { continue }
            read += 1
            guard answer.entries.count <= 3, answer.entries.reduce(0, { $0 + $1.count + 4 }) == bytes.count - 16 else { return XCTFail("round \(round): \(bytes)") }
        }
        XCTAssertGreaterThan(read, 100, "some were still frames")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    /// Few different bytes, so that zeros and small counts come often. What comes out are whole pieces of the block, in order,
    /// never more than it counts; and with a real start and a marked environment, never a byte of that.
    func testRandomBytesIntoTheArgumentCut() {
        var dice = Dice(), parsed = 0
        let start = Date()
        for round in 0..<20_000 {
            if round % 2 == 0 {
                let bytes = (0..<Int.random(in: 0...64, using: &dice)).map { at in
                    at > 0 && at < 4 && round % 4 == 0 ? 0 : [0, 0, 1, 2, 47, 61, 128, 255][Int.random(in: 0..<8, using: &dice)] as UInt8
                }
                guard let answer = cut(bytes) else { continue }
                parsed += 1
                let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
                guard answer.entries.count <= count, answer.isCut || answer.entries.count == count,
                      answer.entries.reduce(0, { $0 + $1.count }) <= bytes.count - 4, !answer.entries.contains(where: { $0.contains(0) }) else {
                    return XCTFail("round \(round): \(bytes)")
                }
            } else {
                let words = (0..<Int.random(in: 0...5, using: &dice)).map { _ in String(repeating: "A=", count: Int.random(in: 0...3, using: &dice)) }
                let path = "/" + String(repeating: "p", count: Int.random(in: 0...9, using: &dice))
                let bytes = block(Int32(words.count), path: path, words.map { $0 + "\0" }.joined() + "!=!\0!\0")
                guard let answer = cut(bytes), texts(answer) == words, !answer.isCut else { return XCTFail("round \(round): \(words)") }
            }
        }
        XCTAssertGreaterThan(parsed, 1_000, "some were blocks")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    // MARK: the switch file

    /// A folder of the test by its real path: the temporary folder's usual one goes through a link.
    private func folder() throws -> String {
        let real = try XCTUnwrap(realpath(tempDir("helper-switch").path, nil))
        defer { free(real) }
        let place = String(cString: real) + "/Prosper"
        XCTAssertEqual(mkdir(place, 0o755), 0)
        return place
    }
    private let on = #"{"format":1,"user":501,"reads":true}"#
    private func put(_ text: String, _ path: String, mode: mode_t = 0o600) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(chmod(path, mode), 0)
    }

    func testTheSwitchFile() throws {
        let folder = try folder(), file = folder + "/process-helper.json"
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .off, "no file")
        try put(on, file)
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .on(user: 501))
        XCTAssertEqual(HelperSwitch.read(folder: folder + "/none", owner: getuid()), .off)
        XCTAssertEqual(HelperSwitch.read(folder: file, owner: getuid()), .off, "no folder")
        XCTAssertEqual(HelperSwitch.systemFolder, "/Library/Application Support/Prosper")
    }

    func testASwitchFileOfAnotherOwnerIsOff() throws {
        let folder = try folder()
        try put(on, folder + "/process-helper.json")
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid() + 1), .off)
    }

    func testAFileOrFolderOthersCanWriteIsOff() throws {
        let folder = try folder(), file = folder + "/process-helper.json"
        try put(on, file)
        for mode: mode_t in [0o620, 0o602, 0o666] {
            XCTAssertEqual(chmod(file, mode), 0)
            XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .off, String(mode, radix: 8))
        }
        XCTAssertEqual(chmod(file, 0o644), 0)
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .on(user: 501), "others may read it")
        for mode: mode_t in [0o775, 0o757, 0o777] {
            XCTAssertEqual(chmod(folder, mode), 0)
            XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .off, String(mode, radix: 8))
        }
    }

    func testALinkIsNotFollowed() throws {
        let folder = try folder(), file = folder + "/process-helper.json", real = folder + "/real.json"
        try put(on, real)
        XCTAssertEqual(symlink(real, file), 0)
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .off, "the file")
        XCTAssertEqual(unlink(file), 0)
        try put(on, file)
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .on(user: 501), "control")
        let other = folder + "-link"
        XCTAssertEqual(symlink(folder, other), 0)
        XCTAssertEqual(HelperSwitch.read(folder: other, owner: getuid()), .off, "the folder")
        let above = (folder as NSString).deletingLastPathComponent, aboveLink = folder + "/up"
        XCTAssertEqual(symlink(above, aboveLink), 0)
        XCTAssertEqual(HelperSwitch.read(folder: aboveLink + "/Prosper", owner: getuid()), .off, "a folder above")
    }

    func testWhatIsNoFileIsOff() throws {
        let folder = try folder(), file = folder + "/process-helper.json"
        XCTAssertEqual(mkfifo(file, 0o600), 0)
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .off, "a pipe, and nobody waits for it")
        XCTAssertEqual(unlink(file), 0)
        XCTAssertEqual(mkdir(file, 0o700), 0)
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .off, "a folder")
    }

    func testADamagedSwitchFileIsOff() throws {
        let folder = try folder(), file = folder + "/process-helper.json"
        for text in ["", "{", "[]", "true", #"{"format":1,"user":501}"#, #"{"format":1,"reads":true}"#, #"{"user":501,"reads":true}"#,
                     #"{"format":2,"user":501,"reads":true}"#, #"{"format":1,"user":501,"reads":false}"#, #"{"format":1,"user":0,"reads":true}"#,
                     #"{"format":1,"user":-1,"reads":true}"#, #"{"format":1,"user":4294967296,"reads":true}"#, #"{"format":1,"user":"501","reads":true}"#,
                     #"{"format":1,"user":501,"reads":1}"#, String(repeating: " ", count: 512 - on.utf8.count) + on] {
            try put(text, file)
            XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .off, text)
        }
        try put(String(repeating: " ", count: 511 - on.utf8.count) + on, file)
        XCTAssertEqual(HelperSwitch.read(folder: folder, owner: getuid()), .on(user: 501), "511 bytes are read whole")
    }
}

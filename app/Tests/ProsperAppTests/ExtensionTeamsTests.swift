import Foundation
@testable import ProtectedPrograms
import XCTest

/// #3638: in a folder of the test's own, laid out as macOS does it; no extension of this Mac is read.
final class ExtensionTeamsTests: XCTestCase {
    /// `<folder>/<a number>/<name>`, an empty file.
    @discardableResult
    private func add(_ name: String, to folder: URL, in parent: String = UUID().uuidString) throws -> URL {
        let parent = folder.appendingPathComponent(parent, isDirectory: true), file = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try Data().write(to: file)
        return file
    }

    private func teams(_ folder: URL, _ facts: @escaping @Sendable (_ name: String, inout ProgramFacts) -> Void = { _, _ in }) async -> Set<String>? {
        var teams = ExtensionTeams(folder: folder)
        teams.facts = { file in
            var found = ProgramFacts(ourTeam: nil, person: 501, session: .none)
            (found.signature, found.team, found.entitlements) = (.valid, "MAKER00001", [.endpointSecurity])
            facts(file.lastPathComponent, &found)
            return found
        }
        return await teams.read()
    }

    func testTheTeamsComeFromTheSignaturesOfWhatWatchesOrFilters() async throws {
        let folder = tempDir()
        try add("com.example.watch.systemextension", to: folder)
        try add("com.example.filter.systemextension", to: folder)
        try add("com.example.camera.systemextension", to: folder)
        try add("com.example.driver.dext", to: folder)
        try add("com.example.apples.systemextension", to: folder)
        try add("com.example.notes.plist", to: folder, in: "EndpointSecurity")
        try add("com.example.coming.systemextension", to: folder, in: ".staging")
        try Data().write(to: folder.appendingPathComponent("db.plist"))
        let found = await teams(folder) { name, facts in
            switch name {
            case "com.example.watch.systemextension": break
            case "com.example.filter.systemextension": (facts.team, facts.entitlements, facts.signature) = ("MAKER00002", [.networkFilter], .development)
            case "com.example.camera.systemextension": (facts.team, facts.entitlements) = ("MAKER00003", [])
            case "com.example.driver.dext": facts.team = "MAKER00004"
            case "com.example.apples.systemextension": (facts.team, facts.isPlatform) = (nil, true)
            default: facts.team = "WRONG00001"
            }
        }
        XCTAssertEqual(found, ["MAKER00001", "MAKER00002", "MAKER00004"])
    }

    func testOneThatDoesNotHoldMakesAllUnknown() async throws {
        let folder = tempDir()
        try add("com.example.watch.systemextension", to: folder)
        try add("com.example.broken.systemextension", to: folder)
        for signature in [.unreadable, .invalid, .unsigned] as [ProgramFacts.Signature] {
            let found = await teams(folder) { name, facts in
                // Nothing else is known of it, as when it cannot be read at all.
                if name.contains("broken") { (facts.signature, facts.entitlements, facts.team) = (signature, [], nil) }
            }
            XCTAssertTrue(found == nil, "\(signature)")
        }
        for team in [nil, ""] as [String?] {
            let found = await teams(folder) { name, facts in if name.contains("broken") { facts.team = team } }
            XCTAssertTrue(found == nil, "a protecting one whose maker is not named")
        }
    }

    func testAFolderThatCannotBeReadIsNotAnEmptyOne() async throws {
        let folder = tempDir()
        let empty = await teams(folder)
        XCTAssertEqual(empty, [])
        let missing = await teams(folder.appendingPathComponent("none"))
        XCTAssertTrue(missing == nil)
        let inner = try add("com.example.watch.systemextension", to: folder).deletingLastPathComponent()
        for closed in [inner, folder] {
            XCTAssertEqual(chmod(closed.path, 0), 0)
            let found = await teams(folder)
            chmod(closed.path, 0o755)
            XCTAssertTrue(found == nil, closed.lastPathComponent)
        }
        let again = await teams(folder)
        XCTAssertEqual(again, ["MAKER00001"], "read anew each time")
    }

    // MARK: #3648: macOS' own list, where the signature does not tell

    private let broken = "11111111-AAAA"

    /// A folder with a whole extension and a broken one (in `broken`), by its real path, and the list beside them.
    private func listed(_ list: Any?) throws -> URL {
        let real = try XCTUnwrap(realpath(tempDir("listed").path, nil))
        defer { free(real) }
        let folder = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        try add("com.example.watch.systemextension", to: folder)
        try add("com.example.broken.systemextension", to: folder, in: broken)
        if let list { try put(PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0), folder) }
        return folder
    }
    private func put(_ data: Data, _ folder: URL) throws {
        let file = folder.appendingPathComponent("db.plist")
        try data.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
    }
    private func entry(_ id: String, _ team: Any?) -> [String: Any] {
        var entry: [String: Any] = ["uniqueID": id, "state": "activated_enabled", "categories": ["com.apple.system_extension.driver_extension"]]
        entry["teamID"] = team
        return entry
    }
    private func found(_ folder: URL, owner: uid_t = getuid(), _ signature: ProgramFacts.Signature = .unreadable, team: String? = nil,
                       _ entitlements: Set<ProgramFacts.Entitlement> = []) async -> Set<String>? {
        var teams = ExtensionTeams(folder: folder)
        teams.owner = owner
        teams.facts = { file in
            var facts = ProgramFacts(ourTeam: nil, person: 501, session: .none)
            (facts.signature, facts.team, facts.entitlements) = (.valid, "MAKER00001", [.endpointSecurity])
            if file.lastPathComponent.contains("broken") { (facts.signature, facts.team, facts.entitlements) = (signature, team, entitlements) }
            return facts
        }
        return await teams.read()
    }

    func testABrokenOneCountsByTheListOfMacOS() async throws {
        let folder = try listed(["extensions": [entry("22222222-BBBB", "MAKER00009"), entry(broken, "MAKER00002")], "version": 3])
        for signature in [.unreadable, .invalid, .unsigned] as [ProgramFacts.Signature] {
            let teams = await found(folder, signature)
            XCTAssertEqual(teams, ["MAKER00001", "MAKER00002"], "\(signature): that maker alone, whatever the extension is")
        }
        let claimed = await found(folder, .invalid, team: "CLAIMED001", [.endpointSecurity])
        XCTAssertEqual(claimed, ["MAKER00001", "MAKER00002"], "what it says itself does not count")
        let nameless = await found(folder, .valid, [.endpointSecurity])
        XCTAssertEqual(nameless, ["MAKER00001", "MAKER00002"])
        let camera = await found(folder, .valid, team: "MAKER00003")
        XCTAssertEqual(camera, ["MAKER00001"], "one whose signature holds is not looked up")
        XCTAssertEqual(ExtensionTeams().owner, 0)
    }

    func testAListWithoutItsTeamTellsNothing() async throws {
        let good = entry(broken, "MAKER00002")
        var lists: [(String, Any?)] = [
            ("no file", nil), ("no list", ["version": 3]), ("another form", [good]), ("empty", ["extensions": [[String: Any]]()]),
            ("not a list", ["extensions": good]), ("something else in it", ["extensions": [good, "x"] as [Any]]),
            ("another folder", ["extensions": [entry("22222222-BBBB", "MAKER00002")]]), ("small letters", ["extensions": [entry(broken.lowercased(), "MAKER00002")]]),
            ("no team", ["extensions": [entry(broken, nil)]]), ("a number", ["extensions": [entry(broken, 1_234_567_890)]]),
            ("two teams", ["extensions": [good, entry(broken, "MAKER00003")]]), ("one without", ["extensions": [good, entry(broken, nil)]]),
        ]
        for team in ["", "MAKER0002", "MAKER000002", "maker00002", "MAKER 0002", "MAKER0000\u{E9}"] { lists.append((team, ["extensions": [entry(broken, team)]])) }
        for (what, list) in lists {
            let teams = await found(try listed(list))
            XCTAssertTrue(teams == nil, what)
        }
        let twice = await found(try listed(["extensions": [good, good]]))
        XCTAssertEqual(twice, ["MAKER00001", "MAKER00002"], "an update, by the same maker")
    }

    func testAListThatOthersCouldHaveMade() async throws {
        let list: [String: Any] = ["extensions": [entry(broken, "MAKER00002")]], folder = try listed(list), file = folder.appendingPathComponent("db.plist")
        let others = await found(folder, owner: getuid() + 1)
        XCTAssertTrue(others == nil, "another owner")
        for mode: mode_t in [0o664, 0o646, 0] {
            XCTAssertEqual(chmod(file.path, mode), 0)
            let teams = await found(folder)
            XCTAssertTrue(teams == nil, String(mode, radix: 8))
        }
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        let again = await found(folder)
        XCTAssertEqual(again, ["MAKER00001", "MAKER00002"])

        let other = folder.appendingPathComponent("other.plist")
        try FileManager.default.moveItem(at: file, to: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        let link = await found(folder)
        XCTAssertTrue(link == nil, "a link")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o644), 0)
        let pipe = await found(folder)
        XCTAssertTrue(pipe == nil, "a pipe, and nobody waits for it")
        try FileManager.default.removeItem(at: file)

        // Exactly 1 MB, and one byte more.
        var full = try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
        full.append(Data(repeating: 0x20, count: (1 << 20) - full.count))
        try put(full, folder)
        let most = await found(folder)
        XCTAssertEqual(most, ["MAKER00001", "MAKER00002"])
        try put(full + Data([0x20]), folder)
        let more = await found(folder)
        XCTAssertTrue(more == nil, "too large")
        try put(Data("no list".utf8), folder)
        let text = await found(folder)
        XCTAssertTrue(text == nil)
    }

    /// The true reader, on copies of our practice program; they are not started.
    func testTheTrueReaderOnAWholeAndABrokenFile() async throws {
        let folder = tempDir(), place = try add("com.example.practice.systemextension", to: folder)
        let practice = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("MemoryPractice")
        var program = try Data(contentsOf: practice)
        try program.write(to: place)
        let whole = await ExtensionTeams(folder: folder, limit: 20).read()
        XCTAssertEqual(whole, [])
        let middle = program.count / 4
        guard program.indices.contains(middle) else { return XCTFail("the practice program is empty") }
        program[middle] ^= 0xff
        // A new file: macOS remembers the old one's signature by its file.
        try FileManager.default.removeItem(at: place)
        try program.write(to: place)
        let broken = await ExtensionTeams(folder: folder, limit: 20).read()
        XCTAssertTrue(broken == nil)
        XCTAssertEqual(ExtensionTeams().folder.path, "/Library/SystemExtensions")
    }
}

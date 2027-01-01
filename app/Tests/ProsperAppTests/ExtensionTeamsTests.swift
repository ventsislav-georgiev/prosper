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

import Foundation
import XCTest
@testable import StatsCore

/// #3651: a made-up list in the form of macOS' own: objects that name each other by their numbers.
final class LoginItemList {
    static let person = "00000000-1111-2222-3333-444444444444", secret = "made-up-secret"
    private(set) var objects: [Any] = ["$null"]
    private var records: [Any] = []

    static func ref(_ number: Int) -> [String: Any] { ["CF$UID": number] }
    func add(_ object: Any) -> [String: Any] {
        objects.append(object)
        return Self.ref(objects.count - 1)
    }
    func text(_ text: String?) -> [String: Any] { text.map { add($0) } ?? Self.ref(0) }

    /// `more`: fields as they are, over the usual ones.
    func put(_ id: String, _ type: Int, _ disposition: Int = 0xB, name: String? = nil, maker: String? = nil, url: String? = nil, container: String? = nil, used: Double? = nil, _ more: [String: Any] = [:]) {
        let base = url?.hasPrefix("file:") == false ? add(["NS.base": Self.ref(0), "NS.relative": add("file:///")]) : Self.ref(0)
        let all: [String: Any] = [
            "identifier": add(id), "type": type, "disposition": disposition, "name": text(name), "developerName": text(maker), "container": text(container),
            "bundleIdentifier": Self.ref(0), "url": url.map { add(["NS.base": base, "NS.relative": add($0)]) } ?? Self.ref(0),
            "lastUseDate": used.map { add(["NS.time": $0]) } ?? Self.ref(0), "flags": 0,
            "programArguments": add(["NS.objects": [add("/bin/x"), add("--token=\(Self.secret)")]]), "bookmark": add(Data(Self.secret.utf8)), "designatedRequirement": add(Self.secret),
        ]
        records.append(add(all.merging(more) { $1 }))
    }
    func putRecord(_ value: Any) { records.append(value) }

    func data(top: String = "userStore", archiver: String = "NSKeyedArchiver") throws -> Data {
        let store = add(["records": add(["NS.objects": records]), "userIdentifier": add(Self.person)])
        let all: [String: Any] = ["$version": 100_000, "$archiver": archiver, "$top": [top: store], "$objects": objects]
        // Read from XML, {CF$UID: 5} is a reference, as NSKeyedArchiver writes it.
        let xml = try PropertyListSerialization.data(fromPropertyList: all, format: .xml, options: 0)
        return try PropertyListSerialization.data(fromPropertyList: PropertyListSerialization.propertyList(from: xml, format: nil), format: .binary, options: 0)
    }
    func items() throws -> [LoginItem] { try XCTUnwrap(LoginItemFile(data())?.items()).items }

    static func name(_ version: Int, _ person: String? = LoginItemList.person) -> String { "BackgroundItems-v\(version)" + (person.map { "-" + $0 } ?? "") + ".btm" }
    static func reader(_ folder: URL) -> LoginItemReader { LoginItemReader(LoginItemSource(folder: folder.path) { person }, limit: .seconds(60)) }
}

final class LoginItemsTests: XCTestCase {
    private func folder() throws -> URL {
        let folder = tempDir("3651")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func testEachFieldOfARecord() throws {
        let list = LoginItemList()
        list.put("4.com.example.helper", 4, 9, name: "Helper", maker: "Example Ltd", url: "Contents/Library/LoginItems/The%20Helper.app/", container: "2.com.example.app")
        list.put("2.com.example.app", 2, 2, name: "Example", url: "file:///Applications/Example.app/", used: 800_000_000)
        list.put("8.com.example.sync", 0x1_0008, 0xB, url: "file:///Library/LaunchAgents/com.example.sync.plist")
        list.put("16.com.example.root", 0x10, 3, url: "Contents/../../x.plist", container: "2.com.example.app")
        list.put("Example Ltd", 0x20, 2, name: "Example Ltd")
        let items = try list.items()
        XCTAssertEqual(items.map(\.id), ["4.com.example.helper", "2.com.example.app", "8.com.example.sync", "16.com.example.root"], "a maker alone is no item")
        XCTAssertEqual(items.map(\.label), ["com.example.helper", "com.example.app", "com.example.sync", "com.example.root"])
        XCTAssertEqual(items.map(\.kind), [.loginItem, .app, .agent, .daemon])
        XCTAssertEqual(items.map(\.state), [.needsApproval, .off, .on, .on])
        XCTAssertEqual(items.map(\.file), ["/Applications/Example.app/Contents/Library/LoginItems/The Helper.app", "/Applications/Example.app", "/Library/LaunchAgents/com.example.sync.plist", nil])
        XCTAssertEqual(items.map(\.isLegacy), [false, false, true, false])
        XCTAssertEqual(items.map(\.parts), [0, 2, 0, 0])
        XCTAssertEqual(items.map(\.lastUsed), [nil, Date(timeIntervalSinceReferenceDate: 800_000_000), nil, nil])
        XCTAssertEqual(items.first?.name, "Helper")
        XCTAssertEqual(items.first?.maker, "Example Ltd")
        XCTAssertFalse("\(items)".contains(LoginItemList.secret), "nothing of the arguments, the bookmark and the requirement is kept")
    }

    func testABitThatIsNotKnownIsNeverOff() {
        XCTAssertEqual((0..<16).map { LoginItem.state($0) }, (0..<16).map { $0 & 1 == 0 ? .off : $0 & 2 == 0 ? .needsApproval : .on })
        XCTAssertEqual([0x2B, 0x22, 0x10, -1, nil].map(LoginItem.state), Array(repeating: .notKnown, count: 5))
        XCTAssertEqual([0x2000, 0x40, 0x6, 0x1_0000, 0x2_0008, 0, nil].map(LoginItem.kind), Array(repeating: .other, count: 7))
    }

    func testAFieldOfAnotherKindIsNotKnown() throws {
        let list = LoginItemList()
        list.put("2.a", 2, name: "A", ["type": "2", "disposition": 11.5, "name": 7, "developerName": ["x": 1], "url": "file:///x", "lastUseDate": true, "container": [1]])
        list.put("2.b", 2, name: "B", ["type": true, "disposition": LoginItemList.ref(0), "name": LoginItemList.ref(99_999), "developerName": String(repeating: "x", count: 5_000)])
        list.put("2.c", 2, name: "C", url: "https://example.com/x.app", used: -5)
        list.put("2.d", 2, name: "D", url: "file://server/x.app", used: .infinity)
        list.put("2.e", 2, 0xB, ["identifier": 5])
        list.putRecord(["identifier": "2.f"])
        list.putRecord(list.add("a text"))
        list.putRecord(list.add(["type": 2]))
        list.put("2.g", 2, name: "G")
        let items = try list.items()
        XCTAssertEqual(items.map(\.id), ["2.a", "2.b", "2.c", "2.d", "2.g"])
        XCTAssertEqual(items.map(\.name), [nil, nil, "C", "D", "G"])
        XCTAssertEqual(items.map(\.kind), [.other, .other, .app, .app, .app])
        XCTAssertEqual(items.map(\.state), [.notKnown, .notKnown, .on, .on, .on])
        for item in items { XCTAssertTrue(item.file == nil && item.maker == nil && item.lastUsed == nil, item.id) }
    }

    func testRingsAndRepeats() throws {
        let list = LoginItemList(), next = list.objects.count
        _ = list.add(["identifier": "2.ring", "type": 2, "name": LoginItemList.ref(next), "url": LoginItemList.ref(next + 1), "container": "2.ring"])
        _ = list.add(["NS.relative": LoginItemList.ref(next + 1), "NS.base": LoginItemList.ref(next + 1)])
        for _ in 0..<3 { list.putRecord(LoginItemList.ref(next)) }
        list.put("2.ring", 2, name: "the same id")
        let items = try list.items()
        XCTAssertEqual(items.map(\.id), ["2.ring"])
        XCTAssertTrue(items.first?.name == nil && items.first?.file == nil)
    }

    func testWhatCannotBeReadSaysWhy() async throws {
        let good = LoginItemList()
        good.put("2.a", 2)
        let whole = try good.data(), other = LoginItemList(), strange = LoginItemList()
        func problem(_ data: Data?, _ fill: (URL) throws -> Void = { _ in }) async throws -> LoginItemReading {
            let folder = try folder(), file = folder.appendingPathComponent(LoginItemList.name(18))
            try data?.write(to: file)
            try fill(file)
            return await LoginItemList.reader(folder).read()
        }
        let right = try await problem(whole)
        XCTAssertEqual(right.items.count, 1)
        XCTAssertTrue(right.problem == nil)
        let xml = try PropertyListSerialization.data(fromPropertyList: PropertyListSerialization.propertyList(from: whole, format: nil), format: .xml, options: 0)
        for (name, data) in [("cut", whole.prefix(whole.count / 2)), ("empty", Data()), ("text", Data("hello".utf8)), ("xml", xml), ("another top", try other.data(top: "store")), ("another writer", try strange.data(archiver: "x"))] {
            let reading = try await problem(data)
            XCTAssertEqual(reading.problem, .unknownForm, name)
            XCTAssertEqual(reading.items, [], name)
        }
        let large = try await problem(whole) { try FileHandle(forWritingTo: $0).truncate(atOffset: UInt64(LoginItemFile.largest) + 1) }
        XCTAssertEqual(large.problem, .tooLarge)
        let link = try await problem(nil) { try FileManager.default.createSymbolicLink(at: $0, withDestinationURL: URL(fileURLWithPath: "/etc/hosts")) }
        XCTAssertEqual(link.problem, .unreadable)
        let none = try await problem(nil)
        XCTAssertEqual(none.problem, .noList)
        let nowhere = await LoginItemList.reader(tempDir("3651-none").appendingPathComponent("x")).read()
        XCTAssertEqual(nowhere.problem, .noList)
    }

    func testAVeryLongListIsCut() throws {
        let list = LoginItemList()
        for n in 0...LoginItemFile.mostRecords { list.putRecord(list.add(["identifier": "2.\(n)", "type": 2])) }
        let found = try XCTUnwrap(LoginItemFile(list.data())?.items())
        XCTAssertEqual(found.items.count, LoginItemFile.mostRecords)
        XCTAssertTrue(found.isCut)
    }

    func testOnlyTheNewestFilesOfThisPersonAndOfAll() async throws {
        let all = LoginItemSource.everybody, mine = LoginItemList.person, other = "00000000-1111-2222-3333-555555555555"
        let names = [LoginItemList.name(16, nil), LoginItemList.name(9), LoginItemList.name(18, nil), LoginItemList.name(18, other), LoginItemList.name(18, all), LoginItemList.name(18), "BackgroundItems-vx.btm", "BackgroundItems-v99999999.btm", "other.btm"]
        XCTAssertEqual(LoginItemSource.wanted(names, user: mine.lowercased()), [LoginItemList.name(18), LoginItemList.name(18, all)])
        XCTAssertEqual(LoginItemSource.wanted(names + [LoginItemList.name(19, nil)], user: mine), [LoginItemList.name(19, nil)], "an unknown version is looked at, and no older one in its place")
        XCTAssertEqual(LoginItemSource.wanted(["x"], user: mine), [])

        let folder = try folder()
        func put(_ name: String, _ ids: [String], _ disposition: Int = 0xB) throws {
            let list = LoginItemList()
            for id in ids { list.put(id, 2, disposition) }
            try list.data().write(to: folder.appendingPathComponent(name))
        }
        try put(LoginItemList.name(17), ["2.old"])
        try put(LoginItemList.name(18), ["2.mine", "2.both"])
        try put(LoginItemList.name(18, all), ["2.both", "2.all"], 2)
        try put(LoginItemList.name(18, other), ["2.other"])
        let reader = LoginItemList.reader(folder), reading = await reader.read()
        XCTAssertEqual(reading.items.map(\.id), ["2.mine", "2.both", "2.all"])
        XCTAssertEqual(reading.items.map(\.state), [.on, .on, .off], "what it is for this person counts")

        // One of the two broken: the other still counts.
        try Data("x".utf8).write(to: folder.appendingPathComponent(LoginItemList.name(18, all)))
        let half = await reader.read()
        XCTAssertEqual(half.items.map(\.id), ["2.mine", "2.both"])
        XCTAssertEqual(half.problem, .unknownForm)
    }

    func testItIsReadAgainOnlyWhenAFileChanged() async throws {
        let folder = try folder(), file = folder.appendingPathComponent(LoginItemList.name(18)), list = LoginItemList()
        list.put("2.a", 2)
        try list.data().write(to: file)
        let reader = LoginItemList.reader(folder)
        for _ in 0..<3 { _ = await reader.read() }
        var reads = await reader.filesRead
        XCTAssertEqual(reads, 1)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        let same = await reader.read()
        reads = await reader.filesRead
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(same.items.count, 1)
        try FileManager.default.removeItem(at: file)
        let gone = await reader.read()
        XCTAssertEqual(gone.items, [])
        XCTAssertEqual(gone.problem, .noList)
    }

    func testTwoWhoAskAtOnceHaveTheSameAnswer() async throws {
        for _ in 0..<20 {
            let folder = try folder(), list = LoginItemList()
            list.put("2.a", 2)
            try list.data().write(to: folder.appendingPathComponent(LoginItemList.name(18)))
            let reader = LoginItemList.reader(folder)
            async let one = reader.read()
            async let two = reader.read()
            let both = await [one, two]
            XCTAssertEqual(both.map(\.items.count), [1, 1])
            XCTAssertTrue(both.allSatisfy { $0.problem == nil })
        }
    }

    func testAnItemThatIsAJobHasNoPlaceOfItsOwn() throws {
        let list = LoginItemList()
        list.put("8.by.file", 0x1_0008, url: "file:///Library/LaunchAgents/other%20name.plist")
        list.put("8.by.label", 8)
        list.put("16.by.label", 0x10)
        list.put("4.by.label", 4, 9)
        list.put("2.by.label", 2)
        list.put("8.nowhere", 8)
        var reading = LoginItemReading()
        reading.items = try list.items()
        var plist = LaunchPlist(path: "/Library/LaunchAgents/other name.plist", place: .agents)
        plist.take(["Label": "the.label"])
        let jobs = LaunchJobReader.joined([plist], [.user: [LaunchLoaded(label: "by.label")], .system: []], [:]).jobs, found = reading.joined(jobs)
        XCTAssertEqual(found.ofJobs.mapValues(\.id), ["/Library/LaunchAgents/other name.plist": "8.by.file", "user by.label": "8.by.label"])
        XCTAssertEqual(found.others.map(\.id), ["16.by.label", "2.by.label", "8.nowhere"], "a daemon is no agent, and an app is not its agent")
    }

    /// Only looking. No name is printed.
    func testTheListOfThisMac() async throws {
        let reading = await LoginItemReader(.live, limit: .seconds(60)).read()
        if let problem = reading.problem, problem == .noList || problem == .unreadable { throw XCTSkip("this Mac has no list to read") }
        XCTAssertTrue(reading.problem == nil, "it can be read")
        XCTAssertTrue(reading.items.count > 0, "no records")
    }
}

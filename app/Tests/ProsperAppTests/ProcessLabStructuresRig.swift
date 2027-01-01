import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3453: the window of structures over a made-up tool whose memory lies here. Nothing real is read.
@MainActor
final class LabStructuresRig {
    static let first: UInt64 = 0x1_0000_1000
    let lab = LabSessionRig()
    let model: ProcessLabStructures
    /// What can be read. All else cannot.
    var memory: [UInt64: UInt8] = [:]
    var kept: [KeptContent] = []
    /// #3567: what else can be read, and what is loaded. Nil: nobody looks for the kinds of objects.
    var other: (MemorySpot) -> [UInt8]? = { _ in nil }
    var files: ProcessLabKinds.Files?
    private(set) var filesAsked = 0
    /// Spots of each question that was answered.
    private(set) var questions: [[MemorySpot]] = []
    private final class Beats { var all: [() -> LabSessionRig.Beat?] = [] }
    private let made = Beats()

    init() {
        let made = made
        model = ProcessLabStructures(session: lab.session, clock: ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            made.all.append { [weak beat] in beat }
            return beat
        }, once: { _, _ in NSObject() }))
        model.keep = { [weak self] in self?.kept += $0; return true }
        model.kindFiles = { [weak self] _ in
            self?.filesAsked += 1
            return self?.files
        }
    }

    var beats: [LabSessionRig.Beat] { made.all.compactMap { $0() } }

    func put(_ bytes: [UInt8], at address: UInt64) { for (at, byte) in bytes.enumerated() { memory[address + UInt64(at)] = byte } }
    func put(_ number: some FixedWidthInteger, at address: UInt64) { put(withUnsafeBytes(of: number.littleEndian) { Array($0) }, at: address) }

    func read(_ spot: MemorySpot) -> [UInt8]? {
        let bytes = (0..<spot.count).compactMap { memory[spot.address + UInt64($0)] }
        return bytes.count == spot.count ? bytes : other(spot)
    }
    /// The oldest question. false: there is none, or another kind of one.
    func answerOne() -> Bool {
        guard case .values(let spots)? = lab.tool.open.first?.ask else { return false }
        questions.append(spots)
        lab.tool.answer(.success(.values(spots.map(read))))
        return true
    }

    /// Answers until nothing is asked any more.
    func feed(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<60 {
            await lab.settle()
            guard answerOne() else { return }
        }
        XCTFail("it never stops asking", file: file, line: line)
    }
    func beat() async {
        beats.forEach { $0.body() }
        await feed()
    }
    func forgetQuestions() { questions = [] }
    /// #3472: until the search along pointers has ended. It counts beside the main thread, so it waits for its word.
    func feedWays() async {
        while model.isFindingWays {
            await feed()
            await Task.yield()
        }
        await feed()
    }

    /// An open program, a window that is seen, and one structure of these fields at these addresses, all of it on screen.
    @discardableResult
    func start(_ fields: [StructureField], _ addresses: [UInt64], groups: [Int] = []) async throws -> StructureID {
        await lab.open()
        (model.isFront, model.isVisible) = (true, true)
        var id: StructureID?
        model.act { list throws(StructureRefusal) in id = try list.addStructure(named: "Player", fields) }
        model.groups = (0...(groups.max() ?? 0)).map { .init(id: $0, name: "Group \($0 + 1)") }
        model.objects = addresses.enumerated().map { model.newObject($1, group: groups.isEmpty ? 0 : groups[$0]) }
        model.choose(try XCTUnwrap(id))
        model.show(0..<50)
        await feed()
        return try XCTUnwrap(id)
    }
    func cell(_ row: Int, _ object: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws -> ProcessLabStructures.Cell {
        let found = try XCTUnwrap(model.row(row), file: file, line: line)
        guard model.objects.indices.contains(object) else { throw CocoaError(.featureUnsupported) }
        return model.cell(found, model.objects[object])
    }
    var names: [String] { (0..<model.fieldRows).map { model.row($0)?.field.name ?? "-" } }
}

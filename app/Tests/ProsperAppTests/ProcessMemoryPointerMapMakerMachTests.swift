import Darwin
import Foundation
@testable import ProcessMemoryCore
import XCTest

/// Where the known way through this process begins: in the data of the test bundle.
nonisolated(unsafe) private var mapMakerStart: UInt64 = 0

/// #3463: the map of real memory: this test process by its own port, and the practice program by the port it handed over.
final class ProcessMemoryPointerMapMakerMachTests: XCTestCase {
    private func modules(_ reader: MachReader) throws -> ProgramModules {
        let files = try XCTUnwrap(try reader.modules.list()).files
        return ProgramModules(try ProgramModules.read(files, ImageMemory(reader), isWanted: { true }), number: 1)
    }

    private func holds(_ region: MachRegion, _ address: UInt64) -> Bool {
        address >= region.memory.start && address - region.memory.start < region.memory.size
    }

    private func room(_ length: Int, _ flags: Int32, _ file: Int32 = -1) throws -> UInt64 {
        let start = try XCTUnwrap(mmap(nil, length, PROT_READ | PROT_WRITE, flags, file, 0))
        guard start != MAP_FAILED else { throw MemoryPracticeTests.Trouble(description: "no memory") }
        addTeardownBlock { [address = UInt(bitPattern: start)] in munmap(UnsafeMutableRawPointer(bitPattern: address), length) }
        return UInt64(UInt(bitPattern: start))
    }

    func testAWayThroughThisProcessIsFoundInItsMap() throws {
        let page = Int(getpagesize()), folder = tempDir()
        let identity = try XCTUnwrap(MachCalls().identity(mach_task_self_))
        XCTAssertEqual(identity.pid, getpid())
        XCTAssertEqual(mach_port_mod_refs(mach_task_self_, mach_task_self_, MACH_PORT_RIGHT_SEND, 1), KERN_SUCCESS)
        let reader = try MachReader(port: mach_task_self_, expecting: identity)

        let own = try room(4 * page, MAP_PRIVATE | MAP_ANON)
        func put(_ value: UInt64, _ address: UInt64) { UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))?.pointee = value }
        put(own + UInt64(2 * page), own + 0x20)
        put(own + UInt64(3 * page), own + UInt64(2 * page) + 0x18)
        let goal = own + UInt64(3 * page) + 0x30
        mapMakerStart = own
        defer { mapMakerStart = 0 }
        let start = withUnsafeMutablePointer(to: &mapMakerStart) { UInt64(UInt(bitPattern: $0)) }

        let path = folder.appendingPathComponent("mapped").path
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data(count: page)))
        let descriptor = open(path, O_RDWR)
        defer { close(descriptor) }
        let mapped = try room(page, MAP_SHARED, descriptor)

        let list = try modules(reader), libraries = PointerMapLibrary.all(in: list)
        XCTAssertFalse(libraries.contains { library in library.segments.contains { $0.start < library.entry.start } }, "__PAGEZERO")
        var settings = PointerMapSettings(for: list)
        settings.workers = 2
        settings.freeSpace = { 1 << 50 }
        // Only what the row put there: all of a test process is large, and this build is slow.
        let regions = try reader.map(settings.filter).regions.filter { one in [own, start, mapped].contains { holds(one, $0) } }
        XCTAssertTrue(regions.first { holds($0, mapped) }?.isOutside == true, "a file, though nobody else has it")
        XCTAssertTrue(regions.first { holds($0, own) }?.isOutside == false)

        let file = folder.appendingPathComponent("maps/own")
        let maker = PointerMapMaker(memory: reader, regions: regions, libraries: libraries, file: file, settings: settings)
        guard case .done(let numbers) = maker.run() else { return XCTFail("no map") }
        XCTAssertEqual(numbers.notRead, 0)
        let map = try PointerMap(opening: file)
        XCTAssertTrue(map.region(of: mapped) == nil, "a mapped file is left out")
        XCTAssertTrue(map.region(of: own) != nil && map.region(of: start) != nil)
        var paths: [PointerPath] = []
        let search = try PointerSearch(map, from: PointerSearchBranch(address: goal))
        XCTAssertEqual(search.run { paths.append($0); return true }.end, .done)
        XCTAssertTrue(paths.contains { map.address(of: $0.start) == start && $0.offsets == [0x20, 0x18, 0x30] })
    }

    func testAStartedProgramIsMappedWhileItRuns() throws {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        let reader = try rig.reader(), at = try rig.addresses(), base = try XCTUnwrap(at["base"]), chain = try XCTUnwrap(at["chain"])
        let list = try modules(reader), file = tempDir().appendingPathComponent("maps/practice")
        var settings = PointerMapSettings(for: list)
        settings.freeSpace = { 1 << 50 }
        func pointer(_ address: UInt64) throws -> UInt64 {
            try reader.bytes(address, 8).withUnsafeBytes { try XCTUnwrap($0.count == 8 ? $0.loadUnaligned(as: UInt64.self) : nil) }
        }
        let middle = try pointer(base), known = [base, chain, middle]
        // Without the large empty rooms the system sets aside for small pieces: this build is slow.
        let regions = try reader.map(settings.filter).regions.filter { one in one.memory.size < 32 << 20 || known.contains { holds(one, $0) } }
        let maker = PointerMapMaker(memory: reader, regions: regions, libraries: PointerMapLibrary.all(in: list), file: file, settings: settings)
        guard case .done = maker.run() else { return XCTFail("no map") }
        let map = try PointerMap(opening: file)
        XCTAssertTrue(map.value(at: base) == middle)
        XCTAssertTrue(map.value(at: middle + 0x10).map { $0 + 0x18 } == chain)
        XCTAssertTrue(map.libraries.first?.entry.isProgram == true)
        XCTAssertEqual(rig.allHolds.count, 0, "it was never held")
        XCTAssertTrue(try rig.secondThreadGoesOn())

        // The same again, and it ends midway: the old map stays, and there is no half one.
        let old = try Data(contentsOf: file), reads = Shared(0)
        var calls = rig.calls()
        let read = calls.read
        calls.read = { port, address, buffer in
            if reads.change({ $0 += 1; return $0 }) == 3 {
                rig.child.kill()
                _ = rig.child.ends()
            }
            return read(port, address, buffer)
        }
        let dying = try rig.reader(RegionFilter(), calls)
        let second = PointerMapMaker(memory: dying, regions: regions, libraries: PointerMapLibrary.all(in: list), file: file, settings: settings)
        XCTAssertEqual(second.run(), .stopped(.targetGone))
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["practice"])
        XCTAssertTrue(try Data(contentsOf: file) == old)
    }
}

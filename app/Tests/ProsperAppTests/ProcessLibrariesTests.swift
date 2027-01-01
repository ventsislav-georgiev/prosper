import AppKit
import Darwin
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private func file(_ path: String, _ object: UInt64, disk: UInt32 = 1, size: Int64 = 4_096, modified: Double = 1_700_000_000) -> MemoryRegion.File {
    MemoryRegion.File(path: path, disk: disk, object: object, size: size, modified: modified)
}
private func library(_ path: String, _ object: UInt64, base: UInt64? = nil, size: UInt64 = 16_384, canRun: Bool = true, isProgram: Bool = false) -> ProcessLibrary {
    ProcessLibrary(file(path, object), base: base ?? 0x1_0000_0000 + object * 0x10_000, size: size, isProgram: isProgram, canRun: canRun)
}
private func bundle(_ name: String, _ version: String? = nil) -> ProcessBundle {
    var bundle = ProcessBundle()
    (bundle.name, bundle.version) = (name, version)
    return bundle
}
private func little(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
private func big(_ value: UInt32) -> [UInt8] { little(value).reversed() }
/// A library's head with its version, behind another command.
private func dylib(cpu: UInt32 = 0x0100_000C, type: UInt32 = 6, version: UInt32 = 0x0002_0A03, commands: UInt32 = 2) -> [UInt8] {
    let id = [0xD, 32, 24, 0, version, 0, 0, 0] as [UInt32], other = [0x1B, 24, 1, 2, 3, 4] as [UInt32]
    var all: [UInt32] = [0xFEED_FACF, cpu, 0, type, commands, 56, 0, 0]
    all += other
    all += id
    return all.flatMap(little)
}
private func parse(_ bytes: [UInt8]) -> MachOFile? {
    MachOFile.read { from, count in from < UInt64(bytes.count) ? Array(bytes[Int(from)...].prefix(count)) : [] }
}

/// #3131: the walk over the regions, with made-up answers and one of this process.
final class MemoryMapReadingTests: XCTestCase {
    private func region(_ address: UInt64, _ size: UInt64 = 0x1000, _ path: String? = nil, object: UInt64 = 1, run: Bool = false) -> MemoryRegion {
        MemoryRegion(address: address, size: size, protection: run ? 5 : 1, offset: address, file: path.map { file($0, object) })
    }
    private func calls(_ all: [MemoryRegion], short: [MemoryRegion]? = nil, last: MemoryMapCalls.Answer = .end) -> MemoryMapCalls {
        @Sendable func next(_ all: [MemoryRegion], _ from: UInt64) -> MemoryMapCalls.Answer { all.first { $0.address >= from }.map { .region($0) } ?? last }
        return MemoryMapCalls(now: { 5 }, next: { next(all, $1) }, nextFile: { next(short ?? all.filter { $0.file != nil }, $1) })
    }

    func testTheWalkAndItsEnds() throws {
        let all = [region(0x1000, 0x1000, "/a"), region(0x5000), region(0x6000, 0x1000, "/b", object: 2)]
        let whole = try XCTUnwrap(MemoryMapReading.read(7, onlyFiles: false, calls(all)))
        XCTAssertEqual(whole, MemoryMapReading(all, time: 5))
        XCTAssertEqual(MemoryMapReading.read(7, onlyFiles: true, calls(all))?.regions.map(\.address), [0x1000, 0x6000])
        XCTAssertEqual(MemoryMapReading.read(7, onlyFiles: true, calls(all, short: []))?.regions.map(\.address), [0x1000, 0x6000], "a macOS without the short way")
        let broken = try XCTUnwrap(MemoryMapReading.read(7, onlyFiles: false, calls(all, last: .failed)))
        XCTAssertTrue(broken.regions == all && !broken.isWhole, "what was read, and that it is not all")
        XCTAssertTrue(MemoryMapReading.read(7, onlyFiles: false, calls([], last: .failed)) == nil, "refused or gone")
        XCTAssertTrue(MemoryMapReading.read(7, onlyFiles: true, calls([], last: .failed)) == nil)
        let most = try XCTUnwrap(MemoryMapReading.read(7, onlyFiles: false, calls(all), most: 2))
        XCTAssertTrue(most.regions.count == 2 && !most.isWhole)
        // An address that does not grow, a size of 0 at the start, and one past the end of all numbers.
        for odd in [region(0x1000, 0x1000), region(0, 0), region(.max - 1, 5)] {
            let same = MemoryMapCalls(now: { 0 }, next: { _, _ in .region(odd) }, nextFile: { _, _ in .region(odd) })
            let found = try XCTUnwrap(MemoryMapReading.read(7, onlyFiles: false, same, most: 100))
            XCTAssertTrue(found.regions.count <= 1 && !found.isWhole)
        }
        // #3140: a guard of no size, then the region at the same address: two rows would have one identity.
        let guarded = MemoryMapCalls(now: { 5 }, next: { [region = region(0x5000), none = region(0x5000, 0)] in $1 < 0x5000 ? .region(none) : $1 < 0x6000 ? .region(region) : .end },
                                     nextFile: { _, _ in .end })
        XCTAssertEqual(MemoryMapReading.read(7, onlyFiles: false, guarded), MemoryMapReading([region(0x5000)], time: 5))
        var asked = 0
        XCTAssertTrue(MemoryMapReading.read(7, onlyFiles: false, calls(all), isWanted: { asked += 1; return asked < 3 }) == nil)
        XCTAssertEqual(asked, 3, "asked between two calls")
    }

    func testARegionFromTheKernelsNumbers() {
        var info = proc_regionwithpathinfo()
        (info.prp_prinfo.pri_address, info.prp_prinfo.pri_size, info.prp_prinfo.pri_offset) = (0x1000, 0x4000, 0xC000)
        (info.prp_prinfo.pri_protection, info.prp_prinfo.pri_max_protection, info.prp_prinfo.pri_share_mode, info.prp_prinfo.pri_user_tag) = (5, 7, UInt32(SM_COW), 35)
        (info.prp_prinfo.pri_pages_resident, info.prp_prinfo.pri_pages_dirtied, info.prp_prinfo.pri_pages_swapped_out) = (3, 2, 1)
        var region = MemoryRegion(info)
        XCTAssertTrue(region.file == nil && region.canRun && region.share == .copyOnWrite)
        XCTAssertEqual([region.address, region.size, region.offset], [0x1000, 0x4000, 0xC000])
        XCTAssertEqual([region.protection, region.mostProtection, region.tag, region.resident, region.dirtied, region.swapped], [5, 7, 35, 3, 2, 1])
        info.prp_vip.vip_vi.vi_stat.vst_ino = 9
        XCTAssertTrue(MemoryRegion(info).file?.isPath == false, "a file whose path is not told")
        withUnsafeMutableBytes(of: &info.prp_vip.vip_path) { $0.copyBytes(from: Array("/opt/example/a".utf8)) }
        region = MemoryRegion(info)
        XCTAssertTrue(region.file?.path == "/opt/example/a" && region.file?.isPath == true && region.file?.object == 9)
        XCTAssertEqual((UInt32(0)...9).map(MemoryRegion.Share.init), [.none, .copyOnWrite, .own, .empty, .shared, .trulyShared, .ownAliased, .sharedAliased, .largePage, .other(9)])
    }

    func testFilesFromRegions() {
        let shared = MemoryRegion(address: 0x1_8000_0000, size: 1 << 31)            // the shared cache: a region without a path
        let regions = [region(0x9000, 0x1000, "/opt/x/libz.dylib", object: 3), region(0x1000, 0x2000, "/opt/x/tool", object: 1, run: true), shared,
                       region(0x5000, 0x3000, "/opt/x/libz.dylib", object: 3, run: true), region(0x3000, .max, "/opt/x/tool", object: 1),
                       region(0xB000, 0x1000, "/opt/y/libz.dylib", object: 4), region(0xC000, 0x1000, "/opt/x/libz.dylib", object: 5), region(0xD000, 0x1000, "/opt/x/none", object: 0)]
        let all = ProcessLibrary.of(regions, program: "/opt/x/tool")
        XCTAssertEqual(all.map(\.file.object), [3, 1, 4, 5, 0], "two of one name, and one path with another file behind it, are rows of their own")
        XCTAssertEqual(Set(all.map(\.id)).count, 5)
        XCTAssertEqual(all.map(\.isProgram), [false, true, false, false, false])
        XCTAssertTrue(all[0].base == 0x5000 && all[0].offset == 0x5000 && all[0].size == 0x4000 && all[0].regions == 2 && all[0].canRun)
        XCTAssertEqual(all[1].size, .max, "never a trap")
        let many = MemoryMapReading((0..<4_097).map { region(UInt64($0) * 0x1000, 0x1000, "/f\($0)", object: UInt64($0) + 1) }, isWhole: false)
        let most = ProcessLibraryReading(many, program: nil)
        XCTAssertTrue(most.libraries.count == 4_096 && most.total == 4_097 && !most.isWhole)
        XCTAssertTrue(ProcessLibraryRows(most, ProcessLibraryStore(), [.highlightUnsigned]).state.status.hasPrefix("The first \(4_096.formatted()) of \(4_097.formatted()) files. The reading broke off"))
    }

    func testAHeadCutAnywhere() throws {
        let one = dylib(), slice = try XCTUnwrap(parse(one)?.slices.first)
        XCTAssertEqual([slice.architecture, slice.versionText], ["arm64", "2.10.3"])
        for length in 0..<one.count { XCTAssertTrue(parse(Array(one.prefix(length)))?.slices.first?.versionText == nil || length >= 32 + 24 + 20, "\(length)") }
        XCTAssertTrue(parse(Array(one.prefix(23))) == nil && parse(Array(one.prefix(32))) != nil)
        XCTAssertNil(parse(dylib(type: 2))?.slices.first?.versionText)
        XCTAssertTrue(parse(Array("%PDF-1.7 and so on, a mapped file".utf8)) == nil)
        for bad in [0, 7, UInt32.max] {         // the length of a command: never a loop without an end
            var bytes = one
            bytes.replaceSubrange(36..<40, with: little(bad))
            XCTAssertTrue(parse(bytes)?.slices.first?.version == nil)
        }
        XCTAssertTrue(parse(dylib(commands: .max))?.slices.first?.version != nil)

        let intel = dylib(cpu: 0x0100_0007, version: 0x0001_0000), start = 48
        func entry(_ cpu: UInt32, _ offset: Int, _ size: Int) -> [UInt8] {
            let all: [UInt32] = [cpu, 0, UInt32(offset), UInt32(size), 14]
            return all.flatMap(big)
        }
        func fatHead(_ magic: UInt32, _ count: UInt32) -> [UInt8] { big(magic) + big(count) }
        var fat = fatHead(0xCAFE_BABE, 2)
        for part in [entry(0x0100_0007, start, intel.count), entry(0x0100_000C, start + intel.count, one.count), intel, one] { fat += part }
        let both = try XCTUnwrap(parse(fat))
        XCTAssertEqual(both.slices.map(\.architecture), ["x86_64", "arm64"])
        XCTAssertEqual(both.slice(at: UInt64(start + intel.count))?.versionText, "2.10.3")
        XCTAssertEqual(both.slice(at: UInt64(start + 5))?.versionText, "1.0")
        XCTAssertTrue(both.slice(at: 1 << 40) == nil)
        for length in 0..<fat.count { _ = parse(Array(fat.prefix(length))) }
        let entries: [UInt32] = [0x0100_000C, 0, .max, .max, .max, .max, 0, 0, 0x0100_000C, 0, 0, 72, 0, 200, 0, 0]
        var wide = fatHead(0xCAFE_BABF, 2)
        wide += entries.flatMap(big)
        wide += one
        XCTAssertEqual(parse(wide)?.slices.map(\.offset), [72], "an offset past all files")
        XCTAssertTrue(parse(fatHead(0xCAFE_BABE, 52) + one) == nil, "a Java class")
    }

    /// Real files in a folder of its own: pipes, bundles, and one that was written over.
    @MainActor func testWhatStandsInTheFiles() throws {
        let home = URL(fileURLWithPath: try XCTUnwrap(realpath(tempDir().path, nil).map { String(cString: $0) })), frame = home.appendingPathComponent("Example.framework"), files = ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }.libraryFiles
        let resources = frame.appendingPathComponent("Resources"), list = resources.appendingPathComponent("Info.plist"), code = frame.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(dylib()).write(to: code)
        func mapped(_ path: String) throws -> MemoryRegion.File {
            var info = stat()
            XCTAssertEqual(stat(path, &info), 0)
            return MemoryRegion.File(path: path, disk: UInt32(bitPattern: info.st_dev), object: info.st_ino, size: info.st_size)
        }
        let one = try mapped(code.path)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "Example Kit", "CFBundleShortVersionString": "4.5"], format: .xml, options: 0).write(to: list)
        var found = files.contents(one)
        XCTAssertTrue(found.code?.slices.first?.versionText == "2.10.3" && found.bundle?.name == "Example Kit" && found.bundle?.version == "4.5" && !found.isUnread)
        for bad in [Data("<plist><dict>".utf8), Data(), Data(count: ProcessBundle.largestList + 1)] {
            try bad.write(to: list)
            found = files.contents(one)
            XCTAssertTrue(found.bundle?.problem == .unreadable && found.code != nil, "broken, empty, huge")
        }
        let way = home.appendingPathComponent("way").path
        XCTAssertEqual(symlink(frame.path, way), 0)
        XCTAssertTrue(files.contents(try mapped(way + "/Example")).isUnread, "the same file, behind a link")
        XCTAssertEqual(files.place(one, []), .there)
        XCTAssertEqual(files.place(one, [one.disk]), .remote)
        XCTAssertEqual(files.place(file("/Users/example/Documents/a.dylib", 5), []), .guarded)
        XCTAssertEqual(files.place(MemoryRegion.File(path: "", object: 5), []), .noPath)
        try FileManager.default.removeItem(at: code)
        XCTAssertEqual(files.place(one, []), .gone)
        let other = home.appendingPathComponent("other")
        try Data(dylib()).write(to: other)
        XCTAssertEqual(link(other.path, code.path), 0)
        if one.object != (try mapped(code.path)).object { XCTAssertEqual(files.place(one, []), .replaced) }
        XCTAssertTrue(files.contents(MemoryRegion.File(path: code.path, disk: one.disk, object: 1)).isUnread, "not the one that was mapped")

        let pipe = home.appendingPathComponent("pipe").path
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        XCTAssertTrue(files.contents(try mapped(pipe)).isUnread, "and it did not wait for the other end")
    }

    /// The only row that asks macOS, and only about this process.
    func testTheLibrariesOfThisProcess() throws {
        let me = try ProcessDetailSource.record(getpid()).get().id, source = ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }
        let reading = try XCTUnwrap(source.libraries(me) { true }.value), all = try XCTUnwrap(MemoryMapReading.read(getpid(), onlyFiles: false))
        print("LIBRARIES live: \(reading.libraries.count) files in \(reading.cost * 1e3) ms; all \(all.regions.count) regions in \(all.cost * 1e3) ms (debug build)")
        XCTAssertTrue(reading.isWhole && all.isWhole && all.regions.contains { $0.file == nil } && all.regions.contains { $0.resident > 0 })
        let program = try XCTUnwrap(reading.libraries.first(where: \.isProgram)), own = try XCTUnwrap(reading.libraries.first { $0.file.path.contains(".xctest/") && $0.canRun })
        XCTAssertEqual(program.file.path, ProcessSource.livePath(getpid()))
        XCTAssertTrue(program.base > 0 && program.size > 0)
        for one in [program, own] {
            XCTAssertTrue(ProcessLibraryFiles.disks().contains { $0.id == one.file.disk && $0.isLocal }, "the numbers of the disks are the kernel's")
            XCTAssertEqual(source.libraryFiles.place(one.file, source.libraryFiles.remoteDisks()), .there)
        }
        // #3306: each one that macOS opens is opened without following a link too.
        let remote = source.libraryFiles.remoteDisks()
        let ours = reading.libraries.filter { $0.canRun && source.libraryFiles.place($0.file, remote) == .there }
        XCTAssertGreaterThan(ours.count, 1)
        for one in ours {
            let number = Darwin.open(one.file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard number >= 0 else { continue }
            close(number)
            XCTAssertFalse(source.libraryFiles.contents(one.file).isUnread, one.file.path)
        }
        let store = ProcessLibraryStore()
        store.look([program, own], source.libraryFiles) { true }
        XCTAssertEqual([program, own].map { ProcessLibraryLine(library: $0, facts: store.facts($0)).kind }, [.program, .bundle])
        #if arch(arm64)
        XCTAssertTrue(ProcessLibraryLine(library: own, facts: store.facts(own)).cell(.architecture).text.hasPrefix("arm64"))
        #endif
        XCTAssertEqual(source.libraries(ProcessIdentity(pid: getpid(), startSeconds: 1, startMicroseconds: 0)) { true }, .not(.ended), "another program with this number")
        XCTAssertTrue(source.libraries(me) { false }.value == nil)
    }
}

/// #3131: what the numbers become.
final class ProcessLibraryLineTests: XCTestCase {
    private typealias Column = ProcessLibraryColumn
    private func line(_ one: ProcessLibrary, _ place: ProcessLibraryPlace? = .there, _ contents: ProcessLibraryContents? = nil, _ signature: ProcessSignature? = nil) -> ProcessLibraryLine {
        ProcessLibraryLine(library: one, facts: .init(place: place, contents: contents, signature: signature))
    }
    private func code(_ type: UInt32 = 6, _ bundle: ProcessBundle? = ProcessBundle(problem: .noBundle), version: UInt32? = 0x0002_0A03) -> ProcessLibraryContents {
        ProcessLibraryContents(code: MachOFile([.init(type: type, version: version)]), bundle: bundle)
    }

    func testEachColumn() {
        let plain = line(library("/opt/example/libexample.dylib", 2, base: 0x1_0002_0000, size: 1_258_291), .there, code(), .adHoc)
        XCTAssertEqual(Column.allCases.filter { $0 != .modified }.map { plain.cell($0).text },
                       ["libexample.dylib", "0x100020000", "1.2 MB", "", "2.10.3", "/opt/example/libexample.dylib", "Library", ProcessGeneralContent.text(.adHoc), "arm64", StatsFormat.bytes(4_096)])
        XCTAssertEqual(plain.spoken, "libexample.dylib, library, 1.2 MB")
        XCTAssertFalse(plain.cell(.modified).text.isEmpty)
        let kit = line(library("/Library/Frameworks/Example.framework/Versions/A/Example", 3), .there, code(6, bundle("Example Kit", "4.5")))
        XCTAssertEqual([Column.description, .version, .type, .signedBy].map { kit.cell($0).text }, ["Example Kit", "4.5", "Framework", ProcessCellContent.dash])
        XCTAssertEqual(kit.cell(.signedBy).hint, "Not looked at yet")
        let inner = line(library("/Library/Frameworks/Example.framework/Versions/A/Libraries/libinner.dylib", 3), .there, code(6, bundle("Example Kit", "4.5")))
        XCTAssertEqual([Column.description, .version].map { inner.cell($0).text }, ["Example Kit", "2.10.3"], "a part of it with a version of its own")
        XCTAssertEqual([2, 7, 8].map { line(library("/opt/x", 1), .there, code($0)).cell(.type).text }, ["Program", "Dynamic linker", "Bundle"])
        let font = line(library("/opt/Example.ttf", 4, canRun: false), .there, ProcessLibraryContents(bundle: ProcessBundle(problem: .noBundle)))
        XCTAssertEqual(font.cell(.type).text, "Mapped file")
        // What a file does not have is empty, and says why; what is not known is a dash, and says why.
        for column in [Column.description, .version, .signedBy, .architecture] { XCTAssertTrue(font.cell(column).text.isEmpty && font.cell(column).hint?.isEmpty == false, column.rawValue) }
        for place in [nil, .gone, .replaced, .guarded, .remote, .noPath] as [ProcessLibraryPlace?] {
            for column in [Column.version, .signedBy, .architecture] {
                let cell = line(library("/opt/x", 1), place).cell(column)
                XCTAssertTrue(cell.text == ProcessCellContent.dash && cell.hint?.isEmpty == false)
            }
        }
        XCTAssertEqual([ProcessLibraryPlace.gone, .replaced].map { line(library("/opt/x", 1), $0).cell(.description).text }, ["Deleted, still in use", "Replaced since"])
        XCTAssertTrue(line(library("/opt/x", 1), .gone).spoken.hasSuffix(", Deleted, still in use"))
        XCTAssertEqual(line(library("/opt/x", 1), .there, ProcessLibraryContents(isUnread: true)).cell(.version).hint, "macOS refuses to open the file.")
        XCTAssertEqual(line(library("/opt/a\n\u{202E}b", 1)).cell(.path).text, "/opt/a b")
        XCTAssertLessThan(ProcessLibraryLine.key("1.9"), ProcessLibraryLine.key("1.10"))
    }

    /// #3645: an archive of programs for the graphics chip has the form of a library and is none.
    func testAFileForTheGraphicsChipIsNoLibrary() throws {
        let chip: UInt32 = 0x0100_0013, arm = dylib()
        /// Each part with its processor, in a file of several; as macOS ships them: type 13 and no version.
        func fat(_ parts: [(UInt32, [UInt8])]) -> [UInt8] {
            var head = big(0xCAFE_BABE) + big(UInt32(parts.count)), rest: [UInt8] = []
            for (cpu, bytes) in parts {
                let entry: [UInt32] = [cpu, 0, UInt32(8 + 20 * parts.count + rest.count), UInt32(bytes.count), 4]
                head += entry.flatMap(big)
                rest += bytes
            }
            return head + rest
        }
        let gpu = dylib(cpu: chip, type: 13), odd = dylib(cpu: 0x0100_0017, type: 13), all = Set(ProcessLibraryOption.allCases)
        let files: [(name: String, bytes: [UInt8], title: String, isCode: Bool)] = [
            ("all.metallib", fat([(chip, gpu), (chip, gpu), (chip, gpu)]), "GPU programs", false), ("thin.metallib", gpu, "GPU programs", false),
            ("both", fat([(chip, gpu), (0x0100_000C, arm)]), "Framework", true), ("real.dylib", arm, "Framework", true),
            ("intel.dylib", dylib(cpu: 0x0100_0007), "Framework", true), ("old.dylib", dylib(cpu: 7), "Framework", true), ("older.dylib", dylib(cpu: 12), "Framework", true), ("watch.dylib", dylib(cpu: 0x0200_000C), "Framework", true),
            ("odd", fat([(chip, gpu), (0x0100_0017, odd)]), "Mapped file", false), ("thinodd", odd, "Mapped file", false),
        ]
        let own = library("/opt/tool", 1, isProgram: true), store = ProcessLibraryStore()
        let made = files.enumerated().map { library("/opt/Example.framework/Resources/\($1.name)", UInt64($0) + 2, canRun: false) }
        var disk = ProcessLibraryFiles(), signed: [String] = []
        let bytes = Dictionary(uniqueKeysWithValues: zip(made.map(\.file.path), files.map(\.bytes)))
        disk.contents = { file in ProcessLibraryContents(code: bytes[file.path].map { parse($0) } ?? MachOFile([.init(type: 2)]), bundle: bundle("Example Kit", "4.5")) }
        store.look([own] + made, disk) { true }
        for one in made { store.check(one) { signed.append(($0 as NSString).lastPathComponent); return .notSigned } }
        XCTAssertEqual(signed, files.filter(\.isCode).map(\.name), "no signature is asked for what never has one")
        let rows = ProcessLibraryRows(ProcessLibraryReading([own] + made), store, all)
        for (one, file) in zip(made, files) {
            let line = ProcessLibraryLine(library: one, facts: store.facts(one)), row = try XCTUnwrap(rows.rows.first { $0.id == one.id })
            XCTAssertEqual(line.cell(.type).text, file.title, file.name)
            XCTAssertEqual(row.kind, file.isCode ? .unsigned : .debugged, file.name)
            XCTAssertEqual(line.row([.highlightUnsigned, .highlightOther], program: 0x0100_000C).kind, file.isCode ? .unsigned : nil, file.name)
            XCTAssertEqual(row.spoken.contains("no valid signature"), file.isCode, file.name)
            XCTAssertEqual(line.cell(.description).text, "Example Kit", "what it is a part of is known")
            guard !file.isCode else { continue }
            XCTAssertTrue(line.processor == nil && !line.isVerified && !line.isUnsigned, file.name)
            XCTAssertEqual(row.spoken, "\(file.name), \(file.title == "GPU programs" ? "GPU programs" : "mapped file"), \(ProcessLibraryLine.bytes(16_384))")
            for column in [Column.version, .signedBy, .architecture] { XCTAssertTrue(line.cell(column).text.isEmpty && line.cell(column).hint?.hasPrefix("Only programs and libraries") == true, "\(file.name) \(column)") }
        }
        XCTAssertEqual(rows.state.status, "11 files: 1 program, 6 libraries, 4 mapped files. Apple's own libraries are in one shared cache and not listed.")
    }

    /// #3645: in the row itself, not only in the hover.
    func testARowSaysWhyItsFileCannotBeRead() {
        let data = library("/opt/x", 1, canRun: false), unread = ProcessLibraryContents(isUnread: true)
        let each: [(ProcessLibraryPlace, ProcessLibraryContents?, String, String)] = [
            (.gone, nil, "Deleted, still in use", "no longer on the disk"), (.replaced, nil, "Replaced since", "Another file is in its place"), (.guarded, nil, "Guarded by macOS", "guards this file"),
            (.there, unread, "macOS refuses access", "refuses to open"), (.remote, nil, "On a network", "on a network"), (.noPath, nil, "No path", "does not tell its path"),
        ]
        for (place, contents, words, why) in each {
            let one = line(data, place, contents), cell = one.cell(.description), row = one.row([], program: nil)
            XCTAssertEqual(cell.text, words)
            XCTAssertTrue(cell.isDim && cell.hint?.contains(why) == true, words)
            XCTAssertNotEqual(cell.order, .unknown, "it is sorted by its words")
            XCTAssertTrue(row.words.contains(RowMatcher.Form.folded.of(words)), "the filter finds \(words)")
            XCTAssertEqual(row.spoken, "x, \(ProcessLibraryLine.bytes(16_384)), \(words)")
        }
        // Not looked at yet: where it lies, or what stands in it.
        for late in [line(data, nil), line(data, .there), line(data, .personal)] {
            XCTAssertTrue(late.isLate && late.cell(.description).text == ProcessCellContent.dash && late.cell(.description).hint == "Not looked at yet")
            XCTAssertEqual(late.spoken, "x, \(ProcessLibraryLine.bytes(16_384))")
        }
    }

    func testTheStatusCountsWhatCannotBeRead() {
        let font = ProcessLibraryContents(), places: [ProcessLibraryPlace] = [.gone, .guarded, .remote]
        func status(_ count: Int, late: Bool = false) -> String {
            var lines = [line(library("/opt/a.ttf", 1, canRun: false), .there, font)]
            lines += places.prefix(count).enumerated().map { line(library("/opt/\($0)", UInt64($0) + 2, canRun: false), $1) }
            if late { lines.append(line(library("/opt/late", 9, canRun: false), nil)) }
            return ProcessLibrariesState(lines, of: ProcessLibraryReading(lines.map(\.library))).status
        }
        XCTAssertEqual([0, 1, 3].map { status($0).replacingOccurrences(of: " " + ProcessLibrariesState.shared, with: "") },
                       ["1 file: 1 mapped file.", "2 files: 1 mapped file, 1 cannot be read.", "4 files: 1 mapped file, 3 cannot be read."])
        XCTAssertTrue(status(3, late: true).hasPrefix("5 files. "), "the parts come when each was looked at")
    }

    func testOptionsStatusAndColours() {
        let own = library("/opt/tool", 1, isProgram: true), one = library("/opt/a.dylib", 2), font = library("/opt/b.ttf", 3, canRun: false), system = library("/usr/lib/dyld", 4), store = ProcessLibraryStore()
        let reading = ProcessLibraryReading([own, one, font, system])
        XCTAssertEqual(ProcessLibraryRows(reading, store, [.highlightUnsigned]).state.status, "4 files. Apple's own libraries are in one shared cache and not listed.", "nothing was looked at yet")
        var files = ProcessLibraryFiles()
        files.contents = { file in file.path.hasSuffix("ttf") ? ProcessLibraryContents() : ProcessLibraryContents(code: MachOFile([.init()])) }
        store.look(reading.libraries, files) { true }
        store.check(one) { _ in .notSigned }
        store.check(font) { _ in XCTFail("it has no signature"); return .notSigned }
        store.check(own) { _ in .apple }
        store.check(system) { _ in .notValid("changed") }
        let rows = ProcessLibraryRows(reading, store, [.highlightUnsigned])
        XCTAssertEqual(rows.state.status, "4 files: 1 program, 2 libraries, 1 mapped file. Apple's own libraries are in one shared cache and not listed.")
        XCTAssertEqual(rows.rows.map(\.kind), [nil, .unsigned, nil, .unsigned])
        XCTAssertEqual(rows.rows.map { $0.option != nil }, [false, false, false, true], "the program itself is never hidden")
        XCTAssertTrue(rows.rows[1].spoken.hasSuffix("no valid signature"))
        XCTAssertEqual(ProcessLibraryRows(reading, store, []).rows.map(\.kind), [nil, nil, nil, nil])
        XCTAssertEqual(ProcessLibraryRows(ProcessLibraryReading(), store, [.highlightUnsigned]).state.instead, "There are no libraries to display.")
        // Data in a person's folder is never opened: macOS could ask for the photos or the contacts. Code there is.
        let photos = library("/Users/example/Pictures/Example.photoslibrary/database/a.sqlite-shm", 5, canRun: false), tool = library("/Users/example/bin/tool", 6), personal = ProcessLibraryStore()
        files.contents = { file in XCTAssertEqual(file.path, tool.file.path); return ProcessLibraryContents(code: MachOFile([.init()])) }
        personal.look([photos, tool], files) { true }
        XCTAssertEqual([photos, tool].map { ProcessLibraryLine(library: $0, facts: personal.facts($0)).kind }, [.mapped, .library])
        XCTAssertFalse(personal.facts(photos).canCheck)
        files.contents = { _ in ProcessLibraryContents(code: MachOFile([.init()])) }
        // A file is read once for its path, size and date.
        var changed = one, reads = 0
        store.check(one) { _ in reads += 1; return .apple }
        changed.file.size = 5
        store.look([changed], files) { true }
        store.check(changed) { _ in reads += 1; return .apple }
        XCTAssertEqual(reads, 1)
        let small = ProcessLibraryStore(most: 2)
        small.look(reading.libraries, files) { true }
        XCTAssertLessThanOrEqual(reading.libraries.count { small.facts($0).contents != nil }, 2, "a limit")
        var left = 2
        let stopped = ProcessLibraryStore()
        stopped.look(reading.libraries, files) { left -= 1; return left >= 0 }
        XCTAssertEqual(reading.libraries.map { stopped.facts($0).place != nil }, [true, true, false, false])
    }
}

/// #3131: the page in its window. None is shown, no real process and no real file is read.
@MainActor
final class ProcessLibrariesPageTests: XCTestCase {
    private typealias Files = ProcessFilesPageTests
    /// The files behind the made-up regions. A call for a path in `held` does not come back.
    final class Disk: @unchecked Sendable {
        private let lock = NSLock()
        private var _held: Set<String> = [], _calls: [String] = [], _places: [String: ProcessLibraryPlace] = [:]
        var held: Set<String> { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        var places: [String: ProcessLibraryPlace] { get { lock.withLock { _places } } set { lock.withLock { _places = newValue } } }
        func count(_ word: String) -> Int { lock.withLock { _calls.count { $0.hasPrefix(word) } } }
        func call(_ name: String) {
            lock.withLock { _calls.append(name) }
            while held.contains(name) { usleep(1_000) }
        }
        func put(in source: inout ProcessDetailSource, _ regions: ProcessFilesPageTests.Answers<ProcessLibraryReading>) {
            source.libraries = { _, _ in regions.read() }
            source.libraryFiles.place = { file, _ in self.places[file.path] ?? .there }
            source.libraryFiles.contents = { file in
                self.call("read \(file.path)")
                if file.path.hasSuffix(".ttf") { return ProcessLibraryContents(bundle: ProcessBundle(problem: .noBundle)) }
                let parts = file.path.split(separator: "/"), frame = parts.first { $0.hasSuffix(".framework") }
                let made = frame.map { bundle(String($0.dropLast(10)) + " Kit", "4.5") } ?? ProcessBundle(problem: .noBundle)
                return ProcessLibraryContents(code: MachOFile([.init(type: file.path == "/opt/example/browser" ? 2 : 6, version: 0x0001_0200)]), bundle: made)
            }
            source.signature = { path in
                self.call("sign \(path)")
                return path.contains("unsigned") ? .notSigned : path.contains("apple") ? .apple : .developer(name: "Example Inc (ABCDE12345)", team: "ABCDE12345")
            }
        }
    }
    struct Stage { let r: ProcessFilesPageTests.Rig, disk = Disk(), regions = ProcessFilesPageTests.Answers(ProcessLibraryReading()) }

    static func stage(_ all: [ProcessLibrary], _ page: ProcessPage = .libraries) -> Stage {
        let s = Stage(r: Files.Rig())
        s.regions.answer = .given(ProcessLibraryReading(all))
        s.r.page = page
        s.r.answers = { [disk = s.disk, regions = s.regions] in disk.put(in: &$0, regions) }
        return s
    }
    private func stage(_ all: [ProcessLibrary], _ page: ProcessPage = .libraries) -> Stage {
        let s = Self.stage(all, page)
        addTeardownBlock { @MainActor in
            s.disk.held = []
            s.regions.held = false
            s.r.done()
        }
        return s
    }
    static func next(_ s: Stage, _ model: ProcessDetailModel, _ all: [ProcessLibrary], at time: Double) async {
        s.regions.answer = .given(ProcessLibraryReading(all, time: time))
        await Files.next(s.r, model)
    }
    private func seen(_ model: ProcessDetailModel) -> [String] {
        model.libraries.visible.map { ($0.cells.first?.text ?? "-") + ($0.mark == .new ? "+" : $0.mark == .ended ? "-" : "") }
    }
    private func cell(_ model: ProcessDetailModel, _ name: String, _ column: ProcessLibraryColumn) -> String? {
        guard let row = model.libraries.visible.first(where: { $0.cells.first?.text == name }), let at = ProcessLibraryColumn.allCases.firstIndex(of: column) else { return nil }
        return row.cells.indices.contains(at) ? row.cells[at].text : nil
    }
    private func cover(_ s: Stage, _ window: NSWindow, _ isCovered: Bool) {
        s.r.covered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }
    private let own = library("/opt/example/browser", 9, isProgram: true), b = library("/opt/example/libb.dylib", 2, base: 0xF000), a = library("/opt/example/liba.dylib", 3, base: 0x1_0000)

    func testItReadsOnlyWhileItIsOnScreen() async throws {
        let s = stage([b, own], .general), (model, window) = try await Files.opened(s.r)
        await Files.next(s.r, model)
        XCTAssertEqual([s.regions.reads, s.disk.count("read"), s.disk.count("sign /opt/example/lib")], [0, 0, 0], "another page")
        model.turn(to: .libraries)
        await eventually("at once") { model.live.libraries.status.hasPrefix("2 files: 1 program, 1 library.") && model.libraryReader.isIdle }
        XCTAssertEqual(seen(model), ["browser", "libb.dylib"], "the program itself is the first")
        await Self.next(s, model, [b, own, a], at: 1)
        XCTAssertEqual(seen(model), ["browser", "liba.dylib+", "libb.dylib"])
        await Self.next(s, model, [own, a], at: 2)
        XCTAssertEqual(seen(model), ["browser", "liba.dylib+", "libb.dylib-"])
        XCTAssertEqual(s.disk.count("read"), 3, "each file once")
        XCTAssertEqual([s.r.files.reads, s.r.sockets.reads], [0, 0])
        model.turn(to: .files)
        XCTAssertEqual(seen(model), ["browser", "liba.dylib"], "no mark waits on another page")
        var reads = s.regions.reads
        await Files.next(s.r, model)
        XCTAssertEqual(s.regions.reads, reads)
        s.regions.answer = .given(ProcessLibraryReading([own, b], time: 3))
        model.turn(to: .libraries)
        await eventually("back") { s.regions.reads > reads && model.libraryReader.isIdle }
        XCTAssertEqual(seen(model), ["browser", "libb.dylib"], "nothing is marked after a gap")
        cover(s, window, true)
        reads = s.regions.reads
        s.r.fake.go()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(s.regions.reads, reads, "covered")
        cover(s, window, false)
        await eventually("seen again") { s.regions.reads > reads && model.libraryReader.isIdle }
        window.close()
        reads = s.regions.reads
        s.r.fake.go()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(s.regions.reads, reads, "closed")
    }

    func testClosedDuringEachStep() async throws {
        for step in 0..<3 {
            let s = stage([own, b])
            if step == 0 { s.regions.held = true } else { s.disk.held = [step == 1 ? "read /opt/example/browser" : "sign /opt/example/libb.dylib"] }
            XCTAssertTrue(s.r.windows.open(s.r.row) == nil)
            await eventually("step \(step)") { step == 0 ? s.regions.reads == 1 : step == 1 ? s.disk.count("read") == 1 : s.disk.count("sign /opt/example/libb") == 1 }
            weak var model = s.r.windows.model(s.r.row.id)
            XCTAssertTrue(model != nil)
            s.r.windows.window(s.r.row.id)?.close()
            await eventually("no model is left in step \(step), though the call has not come back") { model == nil }
            let signed = s.disk.count("sign")
            s.disk.held = []
            s.regions.held = false
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertLessThanOrEqual(s.disk.count("read"), 2)
            XCTAssertLessThanOrEqual(s.disk.count("sign /opt/example/libb"), 1, "\(signed)")
        }
    }

    func testAStuckDiskHoldsOnlyItsOwn() async throws {
        let s = stage([own, b, a])
        s.disk.held = ["read /opt/example/libb.dylib"]
        XCTAssertTrue(s.r.windows.open(s.r.row) == nil)
        let model = try XCTUnwrap(s.r.windows.model(s.r.row.id))
        await eventually("names, addresses and sizes") { self.seen(model) == ["browser", "liba.dylib", "libb.dylib"] }
        XCTAssertEqual([cell(model, "libb.dylib", .base), cell(model, "libb.dylib", .type), cell(model, "libb.dylib", .version)], ["0xf000", "Library", ProcessCellContent.dash])
        s.regions.answer = .given(ProcessLibraryReading([own, b, a, library("/opt/example/libc.dylib", 4)], time: 1))
        await eventually("the list goes on, with what was read before") {
            s.r.fake.go()
            return self.seen(model).count == 4 && self.cell(model, "browser", .architecture) == "arm64"
        }
        XCTAssertEqual(s.disk.count("read /opt/example/libb"), 1, "it is not asked again")
        XCTAssertTrue(model.libraryReader.isLooking)
        model.turn(to: .files)
        await eventually("other pages too") { s.r.fake.go(); return model.live.files.instead == "There are no open files to display." }
        model.turn(to: .libraries)
        s.disk.held = []
        await eventually("it came back") { s.r.fake.go(); return self.cell(model, "libb.dylib", .version) == "1.2" && self.cell(model, "libc.dylib", .version) == "1.2" }
    }

    func testSignaturesOnlyWhenNeeded() async throws {
        let bad = library("/opt/example/libunsigned.dylib", 5), theirs = library("/opt/example/libapple.dylib", 6), font = library("/opt/example/a.ttf", 7, canRun: false)
        let s = stage([own, b, bad, theirs, font])
        s.disk.places = ["/opt/example/libb.dylib": .gone]
        var layout = PlainListLayout()
        layout.turned = [ProcessLibraryOption.highlightUnsigned.rawValue]
        s.r.layouts = ["libraries": layout]
        let (model, window) = try await Files.opened(s.r), list = model.libraries
        await Files.next(s.r, model)
        XCTAssertEqual(s.disk.count("sign /opt/example/lib"), 0)
        XCTAssertTrue(list.rows.allSatisfy { $0.kind == nil })
        list.turn(ProcessLibraryOption.highlightUnsigned.rawValue)
        await eventually("coloured") { list.visible.first { $0.kind == .unsigned }?.cells.first?.text == "libunsigned.dylib" && model.libraryReader.isIdle }
        XCTAssertEqual([s.disk.count("sign /opt/example/lib"), s.disk.count("sign /opt/example/a.ttf")], [2, 0], "neither the one that is gone nor a font")
        XCTAssertEqual(s.r.kept["libraries"]?.turned, [])
        list.turn(ProcessLibraryOption.hideApples.rawValue)
        XCTAssertEqual(seen(model), ["browser", "a.ttf", "libb.dylib", "libunsigned.dylib"])
        XCTAssertEqual(list.counts, PlainListCounts(whole: 4, fits: 4, unnamed: 1))
        XCTAssertEqual(PlainListLayout(stored: s.r.kept["libraries"]?.kept), list.layout)
        let menu = PlainListView.options(list)
        XCTAssertEqual(menu.items.map(\.title), ["Hide Apple's", "Hide Verified", "Highlight Unsigned", "Highlight Other Architecture", "Highlight Mapped Files", "Highlight Apple's"])
        XCTAssertTrue(menu.items.allSatisfy { $0.toolTip?.isEmpty == false })
        XCTAssertEqual(menu.items.map { $0.state == .on }, [true, false, true, false, false, false])
        await Files.next(s.r, model)
        XCTAssertEqual(s.disk.count("sign /opt/example/lib"), 2, "once each")
        list.filter = "example inc"
        XCTAssertEqual(seen(model), ["browser"], "the filter finds a signer")
        window.close()

        // Left while one is checked: the next one is not, until the page is back.
        let t = stage([own, a, b])
        t.disk.held = ["sign /opt/example/liba.dylib"]
        XCTAssertTrue(t.r.windows.open(t.r.row) == nil)
        let other = try XCTUnwrap(t.r.windows.model(t.r.row.id))
        await eventually("it checks") { t.disk.count("sign /opt/example/liba") == 1 }
        other.turn(to: .general)
        t.disk.held = []
        await eventually("it stops") { !other.libraryReader.isChecking }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(t.disk.count("sign /opt/example/libb"), 0)
        other.turn(to: .libraries)
        await eventually("and goes on") { t.r.fake.go(); return t.disk.count("sign /opt/example/libb") == 1 }
    }

    /// #3645
    func testTheFilterFindsWhyAFileCannotBeRead() async throws {
        let s = stage([own, b, a])
        s.disk.places = ["/opt/example/liba.dylib": .gone, "/opt/example/libb.dylib": .guarded]
        let (model, _) = try await Files.opened(s.r), list = model.libraries
        await eventually("looked at") { self.cell(model, "liba.dylib", .description) == "Deleted, still in use" && model.libraryReader.isIdle }
        list.filter = "still in use"
        XCTAssertEqual(seen(model), ["liba.dylib"])
        list.filter = "guarded"
        XCTAssertEqual(seen(model), ["libb.dylib"])
        list.filter = ""
        list.click("description")
        XCTAssertEqual(seen(model).filter { $0 != "browser" }, list.sort?.ascending == false ? ["libb.dylib", "liba.dylib"] : ["liba.dylib", "libb.dylib"], "sorted by these words")
        XCTAssertTrue(ProcessListFile.csv(list.shot().table(false)).contains(",\"Deleted, still in use\"\r\n"), "saved as the column")
    }

    func testADearReadingIsMadeEveryTenthTime() async throws {
        let s = stage([])
        s.regions.answer = .given(ProcessLibraryReading([own, b], cost: 0.03))
        let (model, window) = try await Files.opened(s.r), first = s.regions.reads
        XCTAssertTrue(model.live.libraries.hint.contains("30 ms"))
        var steps = 0
        while s.regions.reads == first, steps < 20 {
            await Files.next(s.r, model)
            steps += 1
        }
        XCTAssertTrue((8...10).contains(steps), "\(steps), beside the ones of the start")
        let second = s.regions.reads
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "r", charactersIgnoringModifiers: "\u{440}", isARepeat: false, keyCode: 15))
        XCTAssertTrue(window.performKeyEquivalent(with: key), "also on a Cyrillic keyboard")
        await eventually("Command-R") { s.regions.reads > second && model.libraryReader.isIdle }
    }

    /// #3140
    func testAListThatCameDuringALookIsLookedAtAtOnce() async throws {
        let s = stage([]), c = library("/opt/example/libc.dylib", 4)
        s.regions.answer = .given(ProcessLibraryReading([own, b], cost: 0.03))
        s.disk.held = ["read /opt/example/libb.dylib"]
        XCTAssertTrue(s.r.windows.open(s.r.row) == nil)
        let model = try XCTUnwrap(s.r.windows.model(s.r.row.id))
        await eventually("it looks") { s.disk.count("read /opt/example/libb") == 1 && s.r.fake.waits >= 1 }
        s.regions.answer = .given(ProcessLibraryReading([own, b, c], time: 1, cost: 0.03))
        model.refreshNow()
        await eventually("another list") { self.seen(model).count == 3 }
        let reads = s.regions.reads
        s.disk.held = []
        await eventually("its new file too") { self.cell(model, "libc.dylib", .version) == "1.2" }
        XCTAssertEqual(s.regions.reads, reads, "without another reading")
    }

    func testRefusedNoneAndEnded() async throws {
        let s = stage([]), (model, _) = try await Files.opened(s.r)
        XCTAssertEqual([model.live.libraries.instead, model.live.libraries.status], ["There are no libraries to display.", ""])
        s.regions.answer = .not(.belongsTo("root"))
        await Files.next(s.r, model)
        XCTAssertEqual(model.live.libraries.instead, "Not told: it belongs to root")
        await Self.next(s, model, [own, b], at: 1)
        XCTAssertEqual(seen(model), ["browser", "libb.dylib"])
        s.regions.answer = .not(.ended)
        s.r.fake.look = .ended
        await Files.next(s.r, model)
        XCTAssertTrue(model.ended != nil && model.live.libraries.instead == nil)
        XCTAssertEqual(seen(model), ["browser", "libb.dylib"], "the last list stays")

        let late = stage([own], .general), (gone, _) = try await Files.opened(late.r)
        late.r.fake.look = .ended
        await Files.next(late.r, gone)
        gone.turn(to: .libraries)
        XCTAssertEqual(gone.live.libraries.instead, "Not known: it ended before this was read")
    }

    func testTheRowsAndTheirMenu() async throws {
        let s = stage([own, b, a]), (model, window) = try await Files.opened(s.r)
        await Files.settle(window)
        let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController), list = model.libraries
        XCTAssertEqual(table.tableColumns.map(\.headerCell.stringValue), ["Name \u{2191}", "Base address", "Size", "Description"])
        XCTAssertEqual(controller.columnMenu().items.map(\.title), ["Name", "Base address", "Size", "Description", "Version", "File name", "Type", "Signed by", "Architecture", "File modified", "File size", "", "Column Sets", "Usual Columns"])
        XCTAssertTrue(list.columns.allSatisfy { !$0.hint.isEmpty })
        XCTAssertEqual((table.rowView(atRow: 1, makeIfNecessary: true) as? ProcessRowView)?.accessibilityLabel(), "liba.dylib, library, \(StatsFormat.bytes(16_384))")
        let bold = try (0..<2).map { try XCTUnwrap((table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? PlainListCellView)?.label.font) }
        XCTAssertNotEqual(bold.first, bold.last, "the program itself is in bold")
        list.click("base")
        XCTAssertEqual(seen(model), ["browser", "liba.dylib", "libb.dylib"], "the highest first")
        list.click("base")
        XCTAssertEqual(seen(model), ["libb.dylib", "liba.dylib", "browser"], "0xf000 before 0x10000: by the number")
        await Files.settle(window)
        let menu = controller.menu(row: 0, column: 0)
        XCTAssertEqual(menu.items.map(\.title), ["Show in Finder", "Copy Path", "Get Info", "", "Copy", "Copy \"Name\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
        XCTAssertTrue(menu.items.prefix(2).allSatisfy(\.isEnabled))
        XCTAssertEqual(ProcessPage(stored: "libraries"), .libraries)
    }

    func testAllFitsAtEachSize() async throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(0.85, true), (1, false), (1.5, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            var all = [library("/opt/example/libwith-a-very-long-name-that-does-not-fit-at-all.dylib", 1, base: 0x7FFF_FFFF_F000, size: 1_023 << 20)]
            for n in UInt64(2)..<80 { all.append(library("/opt/example/lib\(n).dylib", n, base: 0x7FFF_0000_0000 + n * 0x10_000)) }
            let s = stage(all), (model, window) = try await Files.opened(s.r)
            window.contentView = NSHostingView(rootView: ProcessDetailView(model: model).environment(\._accessibilityReduceMotion, still))
            let least = ProcessDetailWindows.contentMinSize(scale: size)
            for smallest in [false, true] {
                if smallest { window.setContentSize(least) }
                await Files.settle(window)
                let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
                XCTAssertEqual(table.tableColumns.map(\.width).reduce(0, +), clip.bounds.width, accuracy: 1, "no horizontal scroller at \(size)")
                XCTAssertGreaterThan(clip.bounds.height, sz(200))
                XCTAssertEqual(table.numberOfRows, 79)
                for row in [0, 40, 78] {
                    for column in 1...2 {
                        let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true) as? PlainListCellView)
                        cell.layoutSubtreeIfNeeded()
                        XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width + 1, cell.label.frame.width, "\(cell.label.stringValue) at \(size)")
                    }
                }
            }
            for column in ProcessLibraryColumn.all {
                XCTAssertLessThanOrEqual(ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width, sz(column.width) - sz(12), "\(column.title) with its arrow at \(size)")
            }
            s.r.done()
        }
    }
}

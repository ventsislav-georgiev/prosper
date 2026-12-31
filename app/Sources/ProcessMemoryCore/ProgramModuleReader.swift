import Foundation

/// #3422: a part of the list of a program's loaded files, as it goes from the memory tool to Prosper.
package struct ProgramModulePage: Equatable, Sendable {
    /// Files of one page, and of a whole list; bytes of a path, and of all paths of a list. The system's shared cache has
    /// about 4,000 files, and few programs load a thousand.
    package static let most = 1000, mostFiles = 16_384, longestPath = 1024, mostPathBytes = 4 << 20

    package let stamp: UInt64
    /// Files of the whole list.
    package let count: Int
    package let cache: ProgramSharedCache?
    package let files: [ProgramModuleFound]

    package init(stamp: UInt64, count: Int, cache: ProgramSharedCache?, files: [ProgramModuleFound]) {
        (self.stamp, self.count, self.cache, self.files) = (stamp, count, cache, files)
    }

    /// Whether it can be the page that begins at this place: full, or the last one.
    package func fits(from: Int) -> Bool {
        (0...Self.mostFiles).contains(count) && (0...Self.mostFiles).contains(from) && files.count == min(Self.most, max(0, count - from))
    }
}

/// Why there is no list.
package enum ProgramModuleFault: Error, Equatable, CaseIterable, Sendable {
    case unreadable, targetGone
    /// The system knows of none, or it is of a kind that no Mac of today makes.
    case noList
    /// Over a limit of `ProgramModulePage`.
    case tooMany
}

/// Reads the loader's own list of loaded files out of a program's memory, in the memory tool. Every number and every text in
/// it is the program's word and may be a lie: each has a limit, and a wrong address is an answer of the kernel.
package struct ProgramModuleReader: Sendable {
    /// A list at one moment.
    package struct List: Equatable, Sendable {
        let stamp: UInt64, cache: ProgramSharedCache?, files: [ProgramModuleFound]

        package func page(from: Int) -> ProgramModulePage {
            ProgramModulePage(stamp: stamp, count: files.count, cache: cache, files: Array(files.dropFirst(max(0, from)).prefix(ProgramModulePage.most)))
        }
    }

    /// The fields of `dyld_all_image_infos` (mach-o/dyld_images.h) that are used, by their places in it.
    private struct Info: Equatable {
        static let size = 200, oldest: UInt32 = 15     // the version that has all of them
        let count: UInt32, array: UInt64, loader: UInt64, loaderPath: UInt64, cache: ProgramSharedCache?, stamp: UInt64

        init?(_ bytes: [UInt8]) {
            guard let version = bytes.image32(0), version >= Self.oldest, let count = bytes.image32(4), let array = bytes.image64(8), let loader = bytes.image64(32),
                  let slide = bytes.image64(152), let stamp = bytes.image64(184), let loaderPath = bytes.image64(192) else { return nil }
            let id = bytes[160..<176]
            (self.count, self.array, self.loader, self.loaderPath, self.stamp) = (count, array, loader, loaderPath, stamp)
            cache = id.contains { $0 != 0 } ? ProgramSharedCache(id: id.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }, slide: slide) : nil
        }
    }

    /// How often a list that changes while it is read is read again.
    static let tries = 3
    /// Of an entry: header, path, time of the file.
    private static let entry = 24

    private let memory: any TargetMemory
    private let place: @Sendable () throws(ReadFault) -> UInt64?

    /// `place`: where the loader keeps its list; nil when the system does not know. Asked each time.
    package init(_ memory: any TargetMemory, place: @escaping @Sendable () throws(ReadFault) -> UInt64?) { (self.memory, self.place) = (memory, place) }

    /// Another number whenever the program loaded or unloaded something.
    package func stamp() throws(ProgramModuleFault) -> UInt64 { try info().stamp }

    /// The files in the program's order, then the loader itself. Nil while the program is just changing them.
    package func list() throws(ProgramModuleFault) -> List? {
        for _ in 0..<Self.tries {
            let before = try info()
            guard before.array != 0 else { return nil }
            // What cannot be read may only have been moved: that counts when nothing has changed.
            let files: Result<[ProgramModuleFound], ProgramModuleFault>
            do throws(ProgramModuleFault) { files = .success(try self.files(before)) } catch { files = .failure(error) }
            if try info() == before { return List(stamp: before.stamp, cache: before.cache, files: try files.get()) }
        }
        return nil
    }

    private func files(_ info: Info) throws(ProgramModuleFault) -> [ProgramModuleFound] {
        // One place is left for the loader.
        guard info.count < ProgramModulePage.mostFiles else { throw .tooMany }
        let count = Int(info.count)
        guard let entries = try bytes(info.array, count * Self.entry) else { throw .unreadable }
        var files: [ProgramModuleFound] = [], room = ProgramModulePage.mostPathBytes, hasMain = false, hasLoader = info.loader == 0
        func add(_ header: UInt64, _ name: UInt64) throws(ProgramModuleFault) {
            let path = try path(name), isMain = hasMain ? false : try isProgram(header)
            room -= path.utf8.count
            guard room >= 0 else { throw .tooMany }
            hasMain = hasMain || isMain
            hasLoader = hasLoader || header == info.loader
            files.append(ProgramModuleFound(path: path, header: header, isMain: isMain))
        }
        for at in stride(from: 0, to: count * Self.entry, by: Self.entry) {
            guard let header = entries.image64(at), let name = entries.image64(at + 8) else { throw .unreadable }
            try add(header, name)
        }
        if !hasLoader { try add(info.loader, info.loaderPath) }
        return files
    }

    /// Whether a program begins there, not a library.
    private func isProgram(_ header: UInt64) throws(ProgramModuleFault) -> Bool {
        guard let head = try bytes(header, 16) else { return false }
        return head.image32(0) == 0xFEED_FACF && head.image32(12) == 2
    }

    /// Up to the first nought, `longestPath` bytes at most, and what can be read of it. Asked for up to the end of a page
    /// first: the next one may not be there.
    private func path(_ address: UInt64) throws(ProgramModuleFault) -> String {
        let page = UInt64(max(memory.pageSize, ProgramModulePage.longestPath))
        var found: [UInt8] = [], at = address
        while found.count < ProgramModulePage.longestPath {
            let count = min(ProgramModulePage.longestPath - found.count, Int(min(page - at % page, UInt64(ProgramModulePage.longestPath))))
            guard let part = try bytes(at, count) else { break }
            found += part.prefix { $0 != 0 }
            let (next, isOver) = at.addingReportingOverflow(UInt64(count))
            if part.contains(0) || isOver { break }
            at = next
        }
        let text = String(decoding: found, as: UTF8.self)
        guard text.utf8.count > ProgramModulePage.longestPath else { return text }
        // Bytes that are no text became longer ones.
        var kept = String.UnicodeScalarView(), room = ProgramModulePage.longestPath
        for scalar in text.unicodeScalars {
            room -= UTF8.width(scalar)
            guard room >= 0 else { break }
            kept.append(scalar)
        }
        return String(kept)
    }

    private func info() throws(ProgramModuleFault) -> Info {
        let at: UInt64?
        do throws(ReadFault) { at = try place() } catch { throw error == .targetGone ? .targetGone : .unreadable }
        guard let at else { throw .noList }
        guard let bytes = try bytes(at, Info.size) else { throw .unreadable }
        guard let info = Info(bytes) else { throw .noList }
        return info
    }

    /// Nil when not all of them can be read. `count` is one of the limits above, never the program's own number.
    private func bytes(_ address: UInt64, _ count: Int) throws(ProgramModuleFault) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count), got = 0, fault: ReadFault?
        bytes.withUnsafeMutableBytes { room in
            do throws(ReadFault) { got = try memory.read(address, into: room) } catch { fault = error }
        }
        if fault == .targetGone { throw .targetGone }
        return fault == nil && got == count ? bytes : nil
    }
}

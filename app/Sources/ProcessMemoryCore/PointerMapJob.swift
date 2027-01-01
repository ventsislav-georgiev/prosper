import Foundation

/// #3467: the folder of the maps that nobody has asked to keep. A map has a name there for as long as it is
/// written and until it is open: from then on the open one is all there is of it, and its room on the disk is free when that goes, also in a crash.
/// What a crash leaves before that, `sweep` takes away: at the start of the tool, and by Prosper (#3690).
package struct PointerMapRoom: Sendable {
    package let folder: URL
    package init(folder: URL) { self.folder = folder }

    /// Takes away what a crash left, once it is a minute old: a younger one may be another tool's.
    package func sweep(now: Date = Date()) { PointerMapPassing.sweep(folder, now: now) }

    /// A name that `sweep` knows.
    package func newFile() -> URL { PointerMapPassing.name(PointerMapPassing.writing, beside: folder.appendingPathComponent("map")) }

    /// The file has no name after this, also when it is no map.
    package func open(_ file: URL) throws(PointerMapFault) -> PointerMap {
        defer { unlink(file.path) }
        return try PointerMap(opening: file)
    }
}

/// #3467: one map of a running program, from the look at its memory to the open map. `run` works on the caller's thread
/// until it ends, once; the rest is for any thread.
package final class PointerMapJob: @unchecked Sendable, PointerMapPrivate {
    /// The program. A seam: a test replaces single calls.
    package struct Source: Sendable, PointerMapPrivate {
        var memory: any TargetMemory
        /// The regions as the kernel tells them: those that go over the wire do not say which are files (isOutside).
        var map: @Sendable (RegionFilter) throws(ReadFault) -> MachMap
        var files: @Sendable () throws(ProgramModuleFault) -> ProgramModuleReader.List?
        var stamp: @Sendable () throws(ProgramModuleFault) -> UInt64

        package init(_ reader: MachReader) {
            memory = reader
            map = { filter throws(ReadFault) in try reader.map(filter) }
            files = { () throws(ProgramModuleFault) in try reader.modules.list() }
            stamp = { () throws(ProgramModuleFault) in try reader.modules.stamp() }
        }

        init(memory: any TargetMemory, map: @escaping @Sendable (RegionFilter) throws(ReadFault) -> MachMap,
             files: @escaping @Sendable () throws(ProgramModuleFault) -> ProgramModuleReader.List?,
             stamp: @escaping @Sendable () throws(ProgramModuleFault) -> UInt64) {
            (self.memory, self.map, self.files, self.stamp) = (memory, map, files, stamp)
        }
    }

    package struct Made: Sendable, PointerMapPrivate {
        package let map: PointerMap
        package let hasGaps: Bool
        /// The program loaded or unloaded a file during the work.
        package let hasLoaded: Bool
    }

    private let source: Source, room: PointerMapRoom, settings: PointerMapSettings
    private let lock = NSLock()
    // Both under `lock`.
    private var isCancelled = false
    private var maker: PointerMapMaker?

    package init(_ source: Source, room: PointerMapRoom, settings: PointerMapSettings) {
        (self.source, self.room, self.settings) = (source, room, settings)
    }

    package var progress: PointerMapProgress { lock.withLock { maker }?.progress ?? PointerMapProgress() }

    /// Nothing is left of the map, at whatever step it comes before the end of `run`.
    package func cancel() {
        let maker = lock.withLock {
            isCancelled = true
            return self.maker
        }
        maker?.cancel()
    }

    private func check() throws(PointerMapStop) { if lock.withLock({ isCancelled }) { throw .cancelled } }

    package func run() throws(PointerMapStop) -> Made {
        guard PointerMapSettings.steps.contains(settings.step) else { throw .badStep }
        try check()
        let regions = try look(), files = try listed(), modules = try read(files)
        var settings = settings
        settings.hasSignatures = PointerMapSettings(for: modules).hasSignatures
        let file = room.newFile()
        let maker = PointerMapMaker(memory: source.memory, regions: regions.regions, libraries: PointerMapLibrary.all(in: modules), file: file, settings: settings)
        lock.withLock { self.maker = maker }
        // One that came before the line above did not know the maker.
        try check()
        let numbers: PointerMapProgress
        switch maker.run() {
        case .done(let last): numbers = last
        case .stopped(let why): throw why
        }
        let map: PointerMap
        do throws(PointerMapFault) { map = try room.open(file) } catch { throw .file(error) }
        let hasLoaded = try hasLoaded(since: files.stamp)
        try check()
        return Made(map: map, hasGaps: numbers.hasGaps || !regions.isWhole, hasLoaded: hasLoaded)
    }

    private func look() throws(PointerMapStop) -> MachMap {
        do throws(ReadFault) { return try source.map(settings.filter) } catch { throw error == .targetGone ? .targetGone : .unreadable }
    }

    private func listed() throws(PointerMapStop) -> ProgramModuleReader.List {
        let list: ProgramModuleReader.List?
        do throws(ProgramModuleFault) { list = try source.files() } catch {
            switch error {
            case .targetGone: throw .targetGone
            case .unreadable: throw .unreadable
            case .noList: throw .noList
            case .tooMany: throw .tooManyFiles
            }
        }
        guard let list else { throw .changing }
        return list
    }

    private func read(_ files: ProgramModuleReader.List) throws(PointerMapStop) -> ProgramModules {
        do throws(ImageFault) {
            return ProgramModules(try ProgramModules.read(files.files, ImageMemory(source.memory)) { [self] in !lock.withLock { isCancelled } }, number: files.stamp)
        } catch {
            switch error {
            case .targetGone: throw .targetGone
            case .stopped: throw .cancelled
            default: throw .unreadable
            }
        }
    }

    /// Also when nobody can tell any more.
    private func hasLoaded(since stamp: UInt64) throws(PointerMapStop) -> Bool {
        do throws(ProgramModuleFault) { return try source.stamp() != stamp } catch {
            if error == .targetGone { throw .targetGone }
            return true
        }
    }
}

/// #3615: the file of the program that is open, to compare a saved map with.
package struct PointerMapProgram: Sendable, PointerMapPrivate {
    package let path: String
    package let uuid: UUID?
}

extension PointerMapJob.Source {
    /// From the list and by the reader a map is made with, so the same file has the same path in both. nil: the list is just changing, or names
    /// no file as the program's own.
    package func program() throws(ProgramModuleFault) -> PointerMapProgram? {
        guard let own = try files()?.files.first(where: \.isMain) else { return nil }
        do throws(ImageFault) {
            return PointerMapProgram(path: own.path, uuid: try ProgramModules.read([own], ImageMemory(memory)) { true }.first?.buildID)
        } catch { throw error == .targetGone ? .targetGone : .unreadable }
    }
}

/// #3616: where a list of paths is followed again: the program as it runs now.
package struct PointerPathsGround: Sendable, PointerMapPrivate {
    package let program: PointerMapProgram
    /// The program and those the list names, as they lie now. One that is not loaded is not in here.
    package let libraries: [PointerMapLibrary]
    package let place: PointerCheckGround
}

extension PointerMapJob.Source {
    /// nil as in `program`. Of a program with hundreds of loaded files only those of the list are read.
    package func ground(for results: PointerResults, isCancelled: @escaping () -> Bool) throws(ProgramModuleFault) -> PointerPathsGround? {
        guard let files = try files()?.files, let own = files.first(where: \.isMain) else { return nil }
        let paths = Set(results.libraries.map(\.path))
        let modules: ProgramModules
        do throws(ImageFault) {
            // Each of a path that is there twice: then nobody can tell which one is meant, and it counts as missing.
            modules = ProgramModules(try ProgramModules.read(files.filter { $0.isMain || paths.contains($0.path) }, ImageMemory(memory)) { !isCancelled() }, number: 0)
        } catch { throw error == .targetGone ? .targetGone : .unreadable }
        let libraries = PointerMapLibrary.all(in: modules)
        return PointerPathsGround(program: PointerMapProgram(path: own.path, uuid: modules.main?.buildID), libraries: libraries,
                                  place: .program(memory, libraries: libraries, hasSignatures: PointerMapSettings(for: modules).hasSignatures))
    }

    /// Whether something can be read at this address now.
    package func isThere(_ address: UInt64) throws(ReadFault) -> Bool {
        var byte: UInt8 = 0, fault: ReadFault?, got = 0
        withUnsafeMutableBytes(of: &byte) { room in
            do throws(ReadFault) { got = try memory.read(address, into: room) } catch { fault = error }
        }
        if fault == .targetGone { throw .targetGone }
        return fault == nil && got == 1
    }
}

extension PointerResults {
    /// #3616: whether this is a list of that program: by the path of the program's own file, as a saved start (LabStarts). A list tells of its
    /// own file only when a path starts in it. Without one the file must be the same build, as nothing else says whose list it is.
    package func isOf(_ program: PointerMapProgram) -> Bool {
        let own = libraries.filter(\.isProgram)
        return own.isEmpty ? self.program != nil && self.program == program.uuid : own.allSatisfy { $0.path == program.path }
    }
}

import Foundation
import ProcessMemoryCore

/// #3443: the files a program has loaded, put in order once for questions by name.
struct ProcessLabFilesByName: Sendable, PointerMapPrivate {
    struct File: Sendable, PointerMapPrivate {
        let module: ProgramModule
        /// Nil: no text tells it from another one.
        let library: PlaceLibrary?
        /// With as many folders as tell it from others.
        let name: String
    }
    let files: [File]
    private let byName: [String: [Int]], byID: [ProgramModule.ID: Int]

    init(_ modules: ProgramModules) {
        files = modules.all.map { one in
            var library: PlaceLibrary?
            if case .library(let found) = modules.libraries.place(of: one.header).base { library = found }
            var name = one.name
            if case .named(let found)? = library { name = found }
            return File(module: one, library: library, name: name)
        }
        byName = Dictionary(grouping: files.indices) { [files] in files[$0].module.name.lowercased() }
        byID = Dictionary(files.enumerated().map { ($1.module.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    subscript(id: ProgramModule.ID) -> File? { byID[id].map { files[$0] } }

    /// In any case of letters, with folders in front or without.
    func files(of library: PlaceLibrary) -> [File] {
        guard case .named(let typed) = library else { return files.filter(\.module.isMain) }
        let name = typed.lowercased(), last = name.split(separator: "/").last.map(String.init) ?? name
        return (byName[last] ?? []).map { files[$0] }.filter { one in
            let path = one.module.path.lowercased()
            return path == name || path.hasSuffix("/" + name)
        }
    }
}

/// #3443: answers for an address text from what is known of the program at one moment. It reads nothing and never waits: what it
/// would need is written down in `open`, for whoever reads it and asks again.
struct ProcessLabAddressNames: AddressNames, Sendable, PointerMapPrivate {
    /// Filled while the question is worked out, on whatever thread.
    final class Open: @unchecked Sendable {
        static let most = 200_000
        private let lock = NSLock()
        private var asked: (places: Set<UInt64>, files: Set<ProgramModule.ID>) = ([], [])
        var places: Set<UInt64> { lock.withLock { asked.places } }
        var files: Set<ProgramModule.ID> { lock.withLock { asked.files } }
        func add(_ place: UInt64) { lock.withLock { if asked.places.count < Self.most { asked.places.insert(place) } } }
        func add(_ file: ProgramModule.ID) { lock.withLock { _ = asked.files.insert(file) } }
    }
    static let mostNames = 500, mostSimilar = 200

    /// A program is open whose files are still to come.
    var isComing = false
    var files: ProcessLabFilesByName?
    var view: ProgramNamesView?
    var pointers: [UInt64: AddressPointer] = [:]
    /// False once nobody waits for the answer: the search through all names then ends early.
    var isWanted: @Sendable () -> Bool = { true }
    let open = Open()

    private var nothing: AddressFound { isComing ? .loading : .none }

    /// Never asked: `OwnNames` puts itself before this.
    func own(_ name: String) -> AddressFound { .none }

    func modules(_ library: PlaceLibrary) -> AddressFound {
        guard let files else { return nothing }
        return AddressFound(files.files(of: library).map(Self.match))
    }

    func symbols(_ name: String, in library: PlaceLibrary?) -> AddressFound {
        guard let files, let view else { return nothing }
        var found: [ProgramNamePlace] = [], isLoading = false
        if let library {
            for file in files.files(of: library) {
                let answer = view.addresses(of: file.module.path + "!" + name)
                found += answer.value.filter { $0.module == file.module.id }
                if answer.loading > 0 { isLoading = true }
                if answer.missing > 0 { open.add(file.module.id) }
            }
        } else {
            let answer = view.addresses(of: name)
            (found, isLoading) = (answer.value, answer.loading > 0)
        }
        // The way to a function that is elsewhere counts only when the function itself is not known.
        let real = found.filter { !$0.isStub }
        return AddressFound((real.isEmpty ? found : real).map {
            AddressMatch(kind: .symbol, name: name, library: files[$0.module]?.library, value: $0.address)
        }, isLoading: isLoading)
    }

    func segments(_ name: String, of library: PlaceLibrary) -> AddressFound {
        guard let files else { return nothing }
        let word = name.lowercased()
        return AddressFound(files.files(of: library).flatMap { file in Self.segments(file).filter { $0.name.lowercased() == word } })
    }

    func pointer(at address: UInt64) -> AddressPointer {
        if let known = pointers[address] { return known }
        guard isComing || files != nil else { return .unreadable }
        open.add(address)
        return .loading
    }

    func similar(to word: String, in library: PlaceLibrary?) -> [AddressMatch] {
        guard let files, let view, !word.isEmpty else { return [] }
        let count = word.count, beginning = String(word.prefix(max(2, count / 2))), inside = library.map(files.files)
        let modules = inside != nil ? [] : files.files.filter { abs($0.module.name.count - count) <= 4 }.map(Self.match)
        let segments = (inside ?? []).flatMap(Self.segments)
        return segments + modules.prefix(Self.mostSimilar / 2) + names(beginning, inside, view, files, most: Self.mostSimilar)
    }

    func candidates(for typed: String, in library: PlaceLibrary?) -> [AddressMatch] {
        guard let files, let view else { return [] }
        let word = typed.lowercased()
        guard let library else {
            return files.files.filter { word.isEmpty || $0.name.lowercased().contains(word) }.map(Self.match) + names(typed, nil, view, files, most: Self.mostNames)
        }
        let inside = files.files(of: library)
        return inside.flatMap(Self.segments).filter { word.isEmpty || $0.name.lowercased().contains(word) } + names(typed, inside, view, files, most: Self.mostNames)
    }

    // MARK: matches

    private func names(_ text: String, _ inside: [ProcessLabFilesByName.File]?, _ view: ProgramNamesView, _ files: ProcessLabFilesByName, most: Int) -> [AddressMatch] {
        guard inside?.isEmpty != true else { return [] }
        guard let hits = view.names(ProgramNameFilter(text, kinds: [.function, .data], module: inside?.first?.module.id), isWanted: isWanted)?.value else { return [] }
        return hits.page(0..<most).compactMap { row in
            row.name.address.map { AddressMatch(kind: .symbol, name: ImageReadable.text(row.name.name), library: files[row.module]?.library, value: $0) }
        }
    }

    private static func match(_ file: ProcessLabFilesByName.File) -> AddressMatch {
        AddressMatch(kind: .module, name: file.name, library: file.library, value: file.module.header)
    }

    private static func segments(_ file: ProcessLabFilesByName.File) -> [AddressMatch] {
        // The empty room before a program is no place to go to.
        file.module.segments.filter { !($0.mostAccess.isEmpty && $0.fileSize == 0) }.map {
            AddressMatch(kind: .segment, name: $0.name, library: file.library, value: $0.address)
        }
    }
}

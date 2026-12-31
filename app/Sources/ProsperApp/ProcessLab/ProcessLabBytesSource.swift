import Foundation
import os
import ProcessMemoryCore

/// #3445: all that the window of the bytes asks of the program. It can only read. nil: the program is gone.
protocol ProcessLabBytesMemory: ByteViewSource {
    func regions() async -> ByteRegions?
    /// One question, `ProgramToolSource.mostBytes` at most. A nil inside: this spot cannot be read.
    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]?
}

extension ProcessLabBytesMemory {
    /// Cut where pages end, so that one which cannot be read costs only itself.
    static func spots(_ range: ClosedRange<UInt64>, page: UInt64) -> [MemorySpot] {
        var spots: [MemorySpot] = [], at = range.lowerBound
        while true {
            let last = min(range.upperBound, at | (page - 1))
            spots.append(MemorySpot(address: at, count: Int(last - at) + 1))
            guard last < range.upperBound else { return spots }
            at = last + 1
        }
    }

    /// `SeenBytes.limit` bytes at most, a hole for each page that cannot be read.
    func read(_ range: ClosedRange<UInt64>) async -> SeenBytes? {
        let range = range.lowerBound...range.lowerBound + min(range.upperBound - range.lowerBound, UInt64(SeenBytes.limit - 1))
        let spots = Self.spots(range, page: 4_096), most = ProgramToolSource.mostBytes / 4_096
        var bytes: [UInt8?] = []
        for start in stride(from: 0, to: spots.count, by: most) {
            let part = Array(spots[start..<min(start + most, spots.count)])
            guard !Task.isCancelled, let values = await values(part) else { return nil }
            for (spot, value) in zip(part, values) {
                if let value, value.count == spot.count { bytes += value.map(Optional.some) } else { bytes += [UInt8?](repeating: nil, count: spot.count) }
            }
        }
        return SeenBytes(start: range.lowerBound, bytes: bytes)
    }
}

/// The memory tool. Its calls wait, so they have a queue of their own, where one is under way at a time: the view waits
/// behind one question of a find at most.
struct ProcessLabBytesSource: ProcessLabBytesMemory {
    let tool: ProgramToolSource
    private let queue = DispatchQueue(label: "process-lab-bytes", qos: .userInitiated)
    init(_ tool: ProgramToolSource) { self.tool = tool }

    func regions() async -> ByteRegions? { await ask { () throws(ReadFault) in try tool.regions() } ?? .some(ByteRegions([], isWhole: false)) }
    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? {
        await ask { () throws(ReadFault) in try tool.values(spots) } ?? .some([[UInt8]?](repeating: nil, count: spots.count))
    }

    /// The outer nil: it could not be read now. The inner one: the program is gone, or nobody waits any more.
    private func ask<T: Sendable>(_ call: @escaping @Sendable () throws(ReadFault) -> T) async -> T?? {
        let isEnded = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<T??, Never>) in
                queue.async {
                    if isEnded.withLock({ $0 }) { return done.resume(returning: .some(nil)) }
                    do throws(ReadFault) { done.resume(returning: .some(.some(try call()))) } catch {
                        done.resume(returning: error == .targetGone ? .some(nil) : nil)
                    }
                }
            }
        } onCancel: { isEnded.withLock { $0 = true } }
    }
}

/// Names for the field "Go to": the loaded files, and the names in them as far as the window of the files has read them.
struct ProcessLabBytesNames: AddressNames, Sendable, PointerMapPrivate {
    let libraries: PlaceLibraries?, names: ProgramNamesView?
    let pointers: [UInt64: AddressPointer]
    /// What has to be read before the text can be worked out.
    let wanted = OSAllocatedUnfairLock(initialState: Set<UInt64>())

    private func match(_ entry: PlaceEntry) -> AddressMatch {
        let library: PlaceLibrary = if case .library(let one)? = libraries?.place(of: entry.start).base { one } else { entry.isProgram ? .program : .named(entry.name) }
        let name = if case .named(let name) = library { name } else { entry.name }
        return AddressMatch(kind: .module, name: name, library: library, value: entry.start)
    }

    func own(_ name: String) -> AddressFound { .none }
    func modules(_ library: PlaceLibrary) -> AddressFound {
        guard let entries = libraries?.entries else { return .none }
        switch library {
        case .program: return AddressFound(entries.filter(\.isProgram).map(match))
        case .named(let text):
            let small = text.lowercased()
            return AddressFound(entries.filter { $0.name.lowercased() == small || $0.path.lowercased().hasSuffix("/" + small) }.map(match))
        }
    }
    func symbols(_ name: String, in library: PlaceLibrary?) -> AddressFound {
        guard let names else { return .none }
        let files = library.map { Set(modules($0).matches.map(\.value)) }, answer = names.addresses(of: name)
        let all = answer.value.filter { files?.contains($0.module.header) ?? true }
        return AddressFound(all.prefix(AddressText.similarLimit).map { place in
            AddressMatch(kind: .symbol, name: name, library: libraries?.entries.first { $0.start == place.module.header }.flatMap { match($0).library }, value: place.address)
        }, isLoading: answer.loading > 0)
    }
    func segments(_ name: String, of library: PlaceLibrary) -> AddressFound { .none }
    func pointer(at address: UInt64) -> AddressPointer {
        if let known = pointers[address] { return known }
        wanted.withLock { _ = $0.insert(address) }
        return .loading
    }
    func similar(to word: String, in library: PlaceLibrary?) -> [AddressMatch] { library == nil ? (libraries?.entries ?? []).map(match) : [] }
    func candidates(for typed: String, in library: PlaceLibrary?) -> [AddressMatch] { [] }
}

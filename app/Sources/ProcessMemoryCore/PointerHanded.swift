import Foundation

/// #3613: the open file of a map or of a list of paths, to be handed to another program of ours. It has no name, so a crash
/// leaves nothing behind, and it is open for reading only, so nobody can change or cut it.
///
/// The map may go meanwhile: the file is open for as long as one of the two is there, and closed once.
package struct PointerHandedFile: Sendable, PointerMapPrivate {
    private let mapping: PointerMapMapping
    private let descriptor: Int32

    init(_ mapping: PointerMapMapping) throws(PointerHandFault) {
        guard let descriptor = mapping.handed else { throw .cannotHand }
        (self.mapping, self.descriptor) = (mapping, descriptor)
    }

    /// Bytes: to be told with it, as `take` asks for them.
    package var size: UInt64 { UInt64(mapping.bytes.count) }

    /// `work` borrows the descriptor: it never closes it, and has no use for the number afterwards.
    package func use<Gives>(_ work: (Int32) throws -> Gives) rethrows -> Gives {
        try withExtendedLifetime(mapping) { try work(descriptor) }
    }
}

/// #3613: why an open file is not handed on or not taken.
package enum PointerHandFault: Error, Equatable, Sendable {
    /// Only for a file that is to be handed on: it is no clone, so it is open for writing; or names a person gave are in it.
    case cannotHand, hasOwnNames
    /// Of one that was given: no regular file, open for writing too, somebody else's, one that has a name, not as long as was
    /// said, over the limit.
    case notAFile, isWritable, notOurs, hasName, otherSize, tooLarge
    case cannotRead, cannotClone
    /// It is a file as it should be, but what is in it is not, or our own folder cannot be used.
    case file(PointerMapFault)
}

extension PointerMapRoom {
    /// #3613: a map somebody else has open. `size`: as they say. The descriptor belongs to this call, also when it throws: see
    /// `PointerMapMapping.init(taking:)`. The map has a clone of its own.
    package func takeMap(_ descriptor: Int32, size: UInt64, limit: UInt64) throws(PointerHandFault) -> PointerMap {
        try takeMap(descriptor, size: size, limit: limit, calls: PointerMapCalls())
    }

    func takeMap(_ descriptor: Int32, size: UInt64, limit: UInt64, calls: PointerMapCalls) throws(PointerHandFault) -> PointerMap {
        let mapping = try PointerMapMapping(taking: descriptor, size: size, limit: limit, in: folder, calls: calls)
        do throws(PointerMapFault) { return try PointerMap(mapping) } catch { throw .file(error) }
    }

    /// #3613: as `takeMap`, for a list of paths.
    package func takePaths(_ descriptor: Int32, size: UInt64, limit: UInt64) throws(PointerHandFault) -> PointerResults {
        try takePaths(descriptor, size: size, limit: limit, calls: PointerMapCalls())
    }

    func takePaths(_ descriptor: Int32, size: UInt64, limit: UInt64, calls: PointerMapCalls) throws(PointerHandFault) -> PointerResults {
        let mapping = try PointerMapMapping(taking: descriptor, size: size, limit: limit, in: folder, calls: calls)
        do throws(PointerMapFault) { return try PointerResults(mapping) } catch { throw .file(error) }
    }
}
